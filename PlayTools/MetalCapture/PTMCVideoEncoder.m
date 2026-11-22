//
//  PTMCVideoEncoder.m
//  PlayTools
//

#import "PTMCVideoEncoder.h"
#import "PTMCConfig.h"
#import "PTMCPool.h"
#import <mach/mach_time.h>
#import <stdatomic.h>

static void ptmc_atomic_max_u64(atomic_uint_fast64_t *target, uint64_t value) {
    uint64_t prev = atomic_load_explicit(target, memory_order_relaxed);
    while (value > prev && !atomic_compare_exchange_weak_explicit(
               target, &prev, value, memory_order_relaxed, memory_order_relaxed)) {}
}

static CMVideoCodecType ptmc_vt_codec_type(NSString *codecName) {
    NSString *norm = PTMCNormalizeCodecName(codecName);
    if ([norm isEqualToString:@"prores_lt"]) return kCMVideoCodecType_AppleProRes422LT;
    if ([norm isEqualToString:@"prores_422"]) return kCMVideoCodecType_AppleProRes422;
    if ([norm isEqualToString:@"prores_hq"]) return kCMVideoCodecType_AppleProRes422HQ;
    return kCMVideoCodecType_HEVC;
}

@interface PTMCVideoEncoder () {
    VTCompressionSessionRef _vtSession;
    dispatch_queue_t _encoderQueue;
    atomic_bool _invalidated;
    atomic_uint_fast64_t _lastQueueUs;
    atomic_uint_fast64_t _maxQueueUs;
    atomic_uint_fast64_t _lastCallbackUs;
    atomic_uint_fast64_t _maxCallbackUs;
}
- (void)handleVTOutputStatus:(OSStatus)status
                   infoFlags:(VTEncodeInfoFlags)infoFlags
                sampleBuffer:(nullable CMSampleBufferRef)sampleBuffer
                        slot:(PTMCSlot *)slot;
@end

static void ptmc_vt_output_callback(void *outputCallbackRefCon,
                                    void *sourceFrameRefCon,
                                    OSStatus status,
                                    VTEncodeInfoFlags infoFlags,
                                    CMSampleBufferRef sampleBuffer) {
    if (!outputCallbackRefCon || !sourceFrameRefCon) return;
    PTMCVideoEncoder *encoder = (__bridge PTMCVideoEncoder *)outputCallbackRefCon;
    PTMCSlot *slot = (__bridge PTMCSlot *)sourceFrameRefCon;
    [encoder handleVTOutputStatus:status infoFlags:infoFlags sampleBuffer:sampleBuffer slot:slot];
}

@implementation PTMCVideoEncoder

- (nullable instancetype)initWithWidth:(NSUInteger)width
                                height:(NSUInteger)height
                             codecName:(NSString *)codecName
                                   fps:(NSInteger)fps
                               bitrate:(NSInteger)bitrate
                              delegate:(nullable id<PTMCVideoEncoderDelegate>)delegate {
    self = [super init];
    if (!self) return nil;

    _width = width;
    _height = height;
    _codecName = [PTMCNormalizeCodecName(codecName) copy];
    _fps = MAX(1, fps);
    _bitrate = bitrate;
    _delegate = delegate;
    atomic_init(&_invalidated, false);
    atomic_init(&_lastQueueUs, 0);
    atomic_init(&_maxQueueUs, 0);
    atomic_init(&_lastCallbackUs, 0);
    atomic_init(&_maxCallbackUs, 0);

    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    _encoderQueue = dispatch_queue_create("io.playcover.ptmc.encoder", attr);

    NSDictionary *encoderSpec = @{
        @"EnableHardwareAcceleratedVideoEncoder": @YES,
        @"RequireHardwareAcceleratedVideoEncoder": @YES
    };
    BOOL hevc = PTMCCodecIsHEVC(_codecName);
    BOOL hevc422 = PTMCCodecIsHEVC422(_codecName);
    OSType sourcePixelFormat = kCVPixelFormatType_32BGRA;
    if (hevc) {
        sourcePixelFormat = hevc422
            ? kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    }
    NSDictionary *sourceAttrs = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(sourcePixelFormat),
        (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };

    VTCompressionSessionRef vt = NULL;
    OSStatus err = VTCompressionSessionCreate(kCFAllocatorDefault,
                                               (int32_t)width,
                                               (int32_t)height,
                                               ptmc_vt_codec_type(_codecName),
                                               (__bridge CFDictionaryRef)encoderSpec,
                                               (__bridge CFDictionaryRef)sourceAttrs,
                                               NULL,
                                               ptmc_vt_output_callback,
                                               (__bridge void *)self,
                                               &vt);
    if (err != noErr || !vt) {
        NSLog(@"[PlayTools] [PTMC] %@ hardware VTCompressionSessionCreate failed: %d",
              _codecName.uppercaseString, (int)err);
        return nil;
    }

    VTSessionSetProperty(vt, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(vt, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    NSInteger expectedFPS = _fps;
    CFNumberRef fpsNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberNSIntegerType, &expectedFPS);
    if (fpsNum) { VTSessionSetProperty(vt, kVTCompressionPropertyKey_ExpectedFrameRate, fpsNum); CFRelease(fpsNum); }

    if (hevc) {
        VTSessionSetProperty(vt, kVTCompressionPropertyKey_ProfileLevel,
                             hevc422 ? CFSTR("HEVC_Main42210_AutoLevel") : kVTProfileLevel_HEVC_Main_AutoLevel);
        NSInteger avgBitrate = _bitrate;
        CFNumberRef brNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberNSIntegerType, &avgBitrate);
        if (brNum) { VTSessionSetProperty(vt, kVTCompressionPropertyKey_AverageBitRate, brNum); CFRelease(brNum); }
        NSInteger keyInterval = PTMCCodecIsAllIntra(_codecName) ? 1 : MAX(_fps * 2, 1);
        CFNumberRef keyNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberNSIntegerType, &keyInterval);
        if (keyNum) { VTSessionSetProperty(vt, kVTCompressionPropertyKey_MaxKeyFrameInterval, keyNum); CFRelease(keyNum); }
    }

    VTSessionSetProperty(vt, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2);
    VTSessionSetProperty(vt, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2);
    VTSessionSetProperty(vt, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2);

    err = VTCompressionSessionPrepareToEncodeFrames(vt);
    if (err != noErr) {
        NSLog(@"[PlayTools] [PTMC] VT prepare failed for %@: %d", _codecName, (int)err);
        VTCompressionSessionInvalidate(vt);
        CFRelease(vt);
        return nil;
    }

    _vtSession = vt;
    return self;
}

- (uint64_t)lastQueueUs { return atomic_load_explicit(&_lastQueueUs, memory_order_relaxed); }
- (uint64_t)maxQueueUs { return atomic_load_explicit(&_maxQueueUs, memory_order_relaxed); }
- (uint64_t)lastCallbackUs { return atomic_load_explicit(&_lastCallbackUs, memory_order_relaxed); }
- (uint64_t)maxCallbackUs { return atomic_load_explicit(&_maxCallbackUs, memory_order_relaxed); }

- (void)encodeSlot:(PTMCSlot *)slot
               pts:(CMTime)pts
          duration:(CMTime)duration
       submitTicks:(uint64_t)submitTicks {
    if (!slot) return;
    dispatch_async(_encoderQueue, ^{
        uint64_t queueUs = PTMCTicksToNs(mach_continuous_time() - submitTicks) / 1000u;
        atomic_store_explicit(&self->_lastQueueUs, queueUs, memory_order_relaxed);
        ptmc_atomic_max_u64(&self->_maxQueueUs, queueUs);

        if (atomic_load_explicit(&self->_invalidated, memory_order_acquire) || !self->_vtSession || !slot->pixelBuffer) {
            [self.delegate videoEncoder:self
                        didEncodeSample:NULL
                                 status:kVTInvalidSessionErr
                              infoFlags:kVTEncodeInfo_FrameDropped
                                forSlot:slot
                      callbackLatencyUs:0];
            return;
        }

        slot->encodeSubmitTick = mach_continuous_time();
        OSStatus status = VTCompressionSessionEncodeFrame(self->_vtSession,
                                                          slot->pixelBuffer,
                                                          pts,
                                                          duration,
                                                          NULL,
                                                          (__bridge void *)slot,
                                                          NULL);
        if (status != noErr) {
            [self.delegate videoEncoder:self
                        didEncodeSample:NULL
                                 status:status
                              infoFlags:kVTEncodeInfo_FrameDropped
                                forSlot:slot
                      callbackLatencyUs:0];
        }
    });
}

- (void)handleVTOutputStatus:(OSStatus)status
                   infoFlags:(VTEncodeInfoFlags)infoFlags
                sampleBuffer:(nullable CMSampleBufferRef)sampleBuffer
                        slot:(PTMCSlot *)slot {
    uint64_t cbUs = PTMCTicksToNs(mach_continuous_time() - slot->encodeSubmitTick) / 1000u;
    atomic_store_explicit(&_lastCallbackUs, cbUs, memory_order_relaxed);
    ptmc_atomic_max_u64(&_maxCallbackUs, cbUs);
    [self.delegate videoEncoder:self
                didEncodeSample:sampleBuffer
                         status:status
                      infoFlags:infoFlags
                        forSlot:slot
              callbackLatencyUs:cbUs];
}

- (void)finishAndInvalidate {
    bool expected = false;
    if (!atomic_compare_exchange_strong_explicit(&_invalidated, &expected, true,
                                                memory_order_acq_rel, memory_order_relaxed)) {
        return;
    }
    dispatch_sync(_encoderQueue, ^{
        if (self->_vtSession) {
            VTCompressionSessionCompleteFrames(self->_vtSession, kCMTimeInvalid);
            VTCompressionSessionInvalidate(self->_vtSession);
            CFRelease(self->_vtSession);
            self->_vtSession = NULL;
        }
    });
}

- (void)dealloc {
    if (_vtSession) {
        VTCompressionSessionInvalidate(_vtSession);
        CFRelease(_vtSession);
        _vtSession = NULL;
    }
}

@end
