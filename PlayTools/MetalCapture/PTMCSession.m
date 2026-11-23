//
//  PTMCSession.m
//  PlayTools
//

#import "PTMCSession.h"
#import "PTMCAudioCapture.h"
#import "PTMCConverter.h"
#import "PTMCPool.h"
#import "PTMCVideoEncoder.h"
#import "PTMCWriter.h"
#import <mach/mach_time.h>
#import <stdatomic.h>
#import <unistd.h>

@interface PTMCSession () <PTMCVideoEncoderDelegate, PTMCWriterDelegate> {
    id<MTLDevice> _device;
    id<MTLCommandQueue> _fallbackQueue;
    PTMCPool *_pool;
    PTMCConverter *_converter;
    PTMCVideoEncoder *_encoder;
    PTMCWriter *_writer;

    uint64_t _captureIntervalTicks;
    atomic_bool _accepting;
    atomic_bool _stopped;
    atomic_int_fast64_t _inFlight;
    atomic_uint_fast64_t _firstTick;
    atomic_uint_fast64_t _firstHostTime;
    atomic_uint_fast64_t _nextCaptureTick;
    atomic_uint_fast64_t _lastPresentTick;
    atomic_uint_fast64_t _presentEWMATicks;
    atomic_int_fast64_t _lastPTSUnits;

    atomic_uint _presentPath;
    atomic_uint_fast64_t _capturedFrames;
    atomic_uint_fast64_t _droppedGPU;
    atomic_uint_fast64_t _droppedResidency;
    atomic_uint_fast64_t _droppedEncoder;
    atomic_uint_fast64_t _skippedRate;
    atomic_uint_fast64_t _unsupportedFormats;
}
@end

@implementation PTMCSession

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                            sourceWidth:(NSUInteger)sourceWidth
                           sourceHeight:(NSUInteger)sourceHeight
                                 config:(PTMCConfig *)config
                             generation:(uint64_t)generation {
    self = [super init];
    if (!self) return nil;
    if (!device || sourceWidth < 2 || sourceHeight < 2 || !config) return nil;

    _device = device;
    _config = config;
    _generation = generation;
    _sourceWidth = sourceWidth;
    _sourceHeight = sourceHeight;

    NSUInteger outW = sourceWidth;
    NSUInteger outH = sourceHeight;
    PTMCResolveOutputSize(sourceWidth, sourceHeight, config.resolutionMode,
                          config.customWidth, config.customHeight, &outW, &outH);
    _outputWidth = outW;
    _outputHeight = outH;
    _outputPath = [config nextOutputPath];
    _captureIntervalTicks = PTMCNsToTicks(1000000000ull / (uint64_t)MAX(config.fps, 1));

    _fallbackQueue = [device newCommandQueue];
    _fallbackQueue.label = @"PTMC Fallback Queue";

    _pool = [[PTMCPool alloc] initWithDevice:device
                                       width:outW
                                      height:outH
                                   codecName:config.codec
                                         fps:config.fps
                                    gpuLimit:config.bufferCount
                                       owner:self
                                  generation:generation];
    if (!_pool) return nil;

    _converter = [[PTMCConverter alloc] initWithDevice:device
                                           sourceWidth:sourceWidth
                                          sourceHeight:sourceHeight
                                           outputWidth:outW
                                          outputHeight:outH
                                             codecName:config.codec];
    if (!_converter) {
        [_pool invalidate];
        return nil;
    }

    _encoder = [[PTMCVideoEncoder alloc] initWithWidth:outW
                                                height:outH
                                             codecName:config.codec
                                                   fps:config.fps
                                               bitrate:config.bitrate
                                              delegate:self];
    if (!_encoder) {
        [_converter invalidate];
        [_pool invalidate];
        return nil;
    }

    PTMCAudioCapture *audio = [PTMCAudioCapture sharedCapture];
    _writer = [[PTMCWriter alloc] initWithOutputPath:_outputPath
                                        audioEnabled:config.audioEnabled
                                         audioFormat:config.audioFormat
                                        audioBitrate:config.audioBitrate
                                   initialSampleRate:audio.activeSampleRate
                                     initialChannels:audio.activeChannels];
    _writer.delegate = self;

    atomic_init(&_accepting, true);
    atomic_init(&_stopped, false);
    atomic_init(&_inFlight, 0);
    atomic_init(&_firstTick, 0);
    atomic_init(&_firstHostTime, 0);
    atomic_init(&_nextCaptureTick, 0);
    atomic_init(&_lastPresentTick, 0);
    atomic_init(&_presentEWMATicks, 0);
    atomic_init(&_lastPTSUnits, -1);
    atomic_init(&_presentPath, PTMCPresentPathNone);
    atomic_init(&_capturedFrames, 0);
    atomic_init(&_droppedGPU, 0);
    atomic_init(&_droppedResidency, 0);
    atomic_init(&_droppedEncoder, 0);
    atomic_init(&_skippedRate, 0);
    atomic_init(&_unsupportedFormats, 0);

    if (config.audioEnabled) {
        __weak PTMCSession *weakSelf = self;
        [audio startWithSampleHandler:^(CMSampleBufferRef sampleBuffer) {
            PTMCSession *strongSelf = weakSelf;
            if (!strongSelf || !atomic_load_explicit(&strongSelf->_accepting, memory_order_acquire)) return;
            [strongSelf->_writer enqueueAudioSampleBuffer:sampleBuffer];
        } formatHandler:^(double sampleRate, UInt32 channels) {
            PTMCSession *strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf->_writer updateAudioFormatSampleRate:sampleRate channels:channels];
        }];
    }

    return self;
}

- (PTMCPresentPath)presentPath { return (PTMCPresentPath)atomic_load_explicit(&_presentPath, memory_order_relaxed); }
- (uint64_t)capturedFrames { return atomic_load_explicit(&_capturedFrames, memory_order_relaxed); }
- (uint64_t)encodedVideoFrames { return _writer.encodedVideoFrames; }
- (uint64_t)encodedAudioBuffers { return _writer.encodedAudioBuffers; }
- (uint64_t)droppedGPU { return atomic_load_explicit(&_droppedGPU, memory_order_relaxed); }
- (uint64_t)droppedResidency { return atomic_load_explicit(&_droppedResidency, memory_order_relaxed); }
- (uint64_t)droppedEncoder { return atomic_load_explicit(&_droppedEncoder, memory_order_relaxed) + _writer.droppedVideoFrames; }
- (uint64_t)skippedRate { return atomic_load_explicit(&_skippedRate, memory_order_relaxed); }
- (uint64_t)unsupportedFormats { return atomic_load_explicit(&_unsupportedFormats, memory_order_relaxed); }
- (uint64_t)linearViewFrames { return _converter.linearViewFrames; }
- (uint64_t)pendingWrites { return _writer.pendingWrites; }
- (uint64_t)pendingWriteBytes { return _writer.pendingWriteBytes; }
- (uint64_t)pendingWritesHighWater { return _writer.pendingWritesHighWater; }
- (uint64_t)lastEncoderQueueUs { return _encoder.lastQueueUs; }
- (uint64_t)maxEncoderQueueUs { return _encoder.maxQueueUs; }
- (uint64_t)lastVTCallbackUs { return _encoder.lastCallbackUs; }
- (uint64_t)maxVTCallbackUs { return _encoder.maxCallbackUs; }
- (NSUInteger)allocatedBufferCount { return _pool.slotCount; }
- (NSUInteger)allocatedRawBytes { return _pool.allocatedBytes; }
- (NSInteger)encoderResidencyBuffers { return _pool.residencyCount; }

- (void)captureTexture:(id<MTLTexture>)texture
         commandBuffer:(nullable id<MTLCommandBuffer>)existingCommandBuffer
          commandQueue:(nullable id<MTLCommandQueue>)gameCommandQueue
           presentPath:(PTMCPresentPath)presentPath
             tickTicks:(uint64_t)tick
      retainedDrawable:(nullable id<CAMetalDrawable>)retainedDrawable {
    if (!texture || !atomic_load_explicit(&_accepting, memory_order_acquire)) return;

    PTMCPixelFormatInfo fmtInfo = PTMCInspectPixelFormat(texture.pixelFormat);
    if (!fmtInfo.supported) {
        atomic_fetch_add_explicit(&_unsupportedFormats, 1, memory_order_relaxed);
        return;
    }

    if (texture.width != _sourceWidth || texture.height != _sourceHeight) {
        if (atomic_exchange_explicit(&_accepting, false, memory_order_acq_rel)) {
            [self.delegate sessionDidRequestSizeRestart:self newWidth:texture.width newHeight:texture.height];
        }
        return;
    }

    uint32_t expectedPath = PTMCPresentPathNone;
    atomic_compare_exchange_strong_explicit(&_presentPath, &expectedPath, (uint32_t)presentPath,
                                            memory_order_acq_rel, memory_order_relaxed);

    uint64_t prevPresent = atomic_exchange_explicit(&_lastPresentTick, tick, memory_order_relaxed);
    uint64_t presentEWMA = atomic_load_explicit(&_presentEWMATicks, memory_order_relaxed);
    if (prevPresent != 0 && tick > prevPresent) {
        uint64_t sample = tick - prevPresent;
        presentEWMA = (presentEWMA == 0) ? sample : ((presentEWMA * 7 + sample) / 8);
        atomic_store_explicit(&_presentEWMATicks, presentEWMA, memory_order_relaxed);
    }

    // Engage rate limiter only when source rate is genuinely faster (>6%) than target FPS.
    BOOL sourceClearlyFaster = presentEWMA != 0 && presentEWMA * 100 < _captureIntervalTicks * 94;
    uint64_t nextTick = atomic_load_explicit(&_nextCaptureTick, memory_order_relaxed);
    if (!sourceClearlyFaster) {
        atomic_store_explicit(&_nextCaptureTick, tick + _captureIntervalTicks, memory_order_relaxed);
    } else {
        uint64_t tolerance = MIN(_captureIntervalTicks / 16, PTMCNsToTicks(250000ull));
        if (nextTick == 0) {
            atomic_store_explicit(&_nextCaptureTick, tick + _captureIntervalTicks, memory_order_relaxed);
        } else if (tick + tolerance < nextTick) {
            atomic_fetch_add_explicit(&_skippedRate, 1, memory_order_relaxed);
            return;
        } else {
            uint64_t advanced = nextTick;
            if (tick > nextTick + _captureIntervalTicks * 4) {
                advanced = tick + _captureIntervalTicks;
            } else {
                do { advanced += _captureIntervalTicks; } while (advanced <= tick);
            }
            atomic_store_explicit(&_nextCaptureTick, advanced, memory_order_relaxed);
        }
    }

    if (![_pool acquireGPUPermit]) {
        atomic_fetch_add_explicit(&_droppedGPU, 1, memory_order_relaxed);
        return;
    }

    PTMCSlot *slot = [_pool acquireSlot];
    if (!slot) {
        [_pool releaseGPUPermit];
        atomic_fetch_add_explicit(&_droppedResidency, 1, memory_order_relaxed);
        return;
    }

    id<MTLCommandBuffer> cmdBuf = existingCommandBuffer;
    BOOL ownsCmdBuf = NO;
    if (!cmdBuf) {
        id<MTLCommandQueue> queue = gameCommandQueue ?: _fallbackQueue;
        cmdBuf = [queue commandBuffer];
        cmdBuf.label = @"PTMC SameQueue Convert";
        ownsCmdBuf = YES;
    }
    if (!cmdBuf) {
        [_pool releaseSlot:slot];
        [_pool releaseGPUPermit];
        atomic_fetch_add_explicit(&_droppedEncoder, 1, memory_order_relaxed);
        return;
    }

    if (![_converter encodeConversionFromTexture:texture sourceSRGB:fmtInfo.isSRGB intoSlot:slot commandBuffer:cmdBuf]) {
        [_pool releaseSlot:slot];
        [_pool releaseGPUPermit];
        atomic_fetch_add_explicit(&_droppedEncoder, 1, memory_order_relaxed);
        return;
    }

    uint64_t zeroTick = 0;
    if (atomic_compare_exchange_strong_explicit(&_firstTick, &zeroTick, tick,
                                                memory_order_acq_rel, memory_order_relaxed)) {
        uint64_t hostNow = mach_absolute_time();
        uint64_t elapsed = mach_continuous_time() - tick;
        uint64_t hostAtPresent = hostNow > elapsed ? hostNow - elapsed : hostNow;
        atomic_store_explicit(&_firstHostTime, hostAtPresent, memory_order_release);
        if (_config.audioEnabled) {
            [[PTMCAudioCapture sharedCapture] setVideoOriginHostTime:hostAtPresent];
        }
    }

    uint64_t baseTick = atomic_load_explicit(&_firstTick, memory_order_acquire);
    uint64_t ns = PTMCTicksToNs(tick > baseTick ? tick - baseTick : 0);
    int64_t units = (int64_t)(((__uint128_t)ns * 60000u) / 1000000000u);
    int64_t lastUnits = atomic_load_explicit(&_lastPTSUnits, memory_order_relaxed);
    while (units <= lastUnits || !atomic_compare_exchange_weak_explicit(
               &_lastPTSUnits, &lastUnits, units, memory_order_acq_rel, memory_order_relaxed)) {
        if (units <= lastUnits) units = lastUnits + 1;
    }
    CMTime pts = CMTimeMake(units, 60000);
    CMTime duration = CMTimeMake(1, (int32_t)MAX(_config.fps, 1));

    atomic_fetch_add_explicit(&_inFlight, 1, memory_order_acq_rel);
    atomic_fetch_add_explicit(&_capturedFrames, 1, memory_order_relaxed);

    __weak PTMCSession *weakSelf = self;
    [cmdBuf addCompletedHandler:^(id<MTLCommandBuffer> completedBuf) {
        (void)retainedDrawable;
        PTMCSession *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf->_pool releaseGPUPermit];
        if (completedBuf.status == MTLCommandBufferStatusCompleted &&
            atomic_load_explicit(&strongSelf->_accepting, memory_order_acquire)) {
            [strongSelf->_encoder encodeSlot:slot pts:pts duration:duration submitTicks:mach_continuous_time()];
        } else {
            [strongSelf->_pool releaseSlot:slot];
            atomic_fetch_sub_explicit(&strongSelf->_inFlight, 1, memory_order_acq_rel);
            atomic_fetch_add_explicit(&strongSelf->_droppedEncoder, 1, memory_order_relaxed);
        }
    }];

    if (ownsCmdBuf) {
        [cmdBuf commit];
    }
}

#pragma mark - PTMCVideoEncoderDelegate

- (void)videoEncoder:(PTMCVideoEncoder *)encoder
     didEncodeSample:(nullable CMSampleBufferRef)sampleBuffer
              status:(OSStatus)status
           infoFlags:(VTEncodeInfoFlags)infoFlags
             forSlot:(PTMCSlot *)slot
     callbackLatencyUs:(uint64_t)callbackLatencyUs {
    (void)encoder;
    (void)callbackLatencyUs;

    BOOL ok = (status == noErr && sampleBuffer != NULL && !(infoFlags & kVTEncodeInfo_FrameDropped));
    BOOL enqueued = NO;
    if (ok) {
        enqueued = [_writer enqueueVideoSampleBuffer:sampleBuffer];
    } else {
        [_writer recordDroppedVideoFrame];
    }

    [_pool releaseSlot:slot];
    atomic_fetch_sub_explicit(&_inFlight, 1, memory_order_acq_rel);

    if (!ok && status != noErr && !atomic_load_explicit(&_stopped, memory_order_acquire)) {
        NSLog(@"[PlayTools] [PTMC] VT encode error: %d", (int)status);
    }
    (void)enqueued;
}

#pragma mark - PTMCWriterDelegate

- (void)writerDidStart {
    [self.delegate sessionDidStartWriter:self];
}

- (void)writerDidFailWithMessage:(NSString *)message {
    atomic_store_explicit(&_accepting, false, memory_order_release);
    [self.delegate session:self didFailWithMessage:message];
}

#pragma mark - Stop

- (void)stopWithCompletion:(void (^)(BOOL, NSString * _Nullable, NSString * _Nullable))completion {
    atomic_store_explicit(&_accepting, false, memory_order_release);
    atomic_store_explicit(&_stopped, true, memory_order_release);

    // Wait briefly for any committed Metal command buffers in flight to hand off to encoder/pool.
    uint64_t waitDeadline = mach_continuous_time() + PTMCNsToTicks(300000000ull);
    while (atomic_load_explicit(&_inFlight, memory_order_acquire) > 0 &&
           mach_continuous_time() < waitDeadline) {
        usleep(2000);
    }

    if (_config.audioEnabled) {
        [[PTMCAudioCapture sharedCapture] stopAndDrain];
    }
    [_encoder finishAndInvalidate];

    [_writer finishWithCompletion:^(BOOL success, NSString * _Nullable finalPath, NSString * _Nullable errorMessage) {
        [self->_converter invalidate];
        [self->_pool invalidate];
        if (completion) completion(success, finalPath, errorMessage);
    }];
}

@end
