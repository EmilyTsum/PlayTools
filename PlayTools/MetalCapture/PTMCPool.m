//
//  PTMCPool.m
//  PlayTools
//

#import "PTMCPool.h"
#import "PTMCConfig.h"
#import <stdlib.h>

@implementation PTMCSlot

- (void)releaseResources {
    self.yTexture = nil;
    self.uvTexture = nil;
    self.bgraTexture = nil;
    if (yTextureRef) { CFRelease(yTextureRef); yTextureRef = NULL; }
    if (uvTextureRef) { CFRelease(uvTextureRef); uvTextureRef = NULL; }
    if (bgraTextureRef) { CFRelease(bgraTextureRef); bgraTextureRef = NULL; }
    if (pixelBuffer) { CVPixelBufferRelease(pixelBuffer); pixelBuffer = NULL; }
}

- (void)dealloc {
    [self releaseResources];
}

@end

@interface PTMCPool () {
    CVMetalTextureCacheRef _textureCache;
    NSArray<PTMCSlot *> *_slots;
    atomic_int_fast64_t _gpuInFlight;
    atomic_uint_fast64_t _cursor;
}
@end

@implementation PTMCPool

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                                  width:(NSUInteger)width
                                 height:(NSUInteger)height
                              codecName:(NSString *)codecName
                                    fps:(NSInteger)fps
                               gpuLimit:(NSInteger)gpuLimit
                                  owner:(nullable id)owner
                             generation:(uint64_t)generation {
    self = [super init];
    if (!self) return nil;
    if (!device || width < 2 || height < 2) return nil;

    _width = width;
    _height = height;
    _gpuLimit = MAX(2, gpuLimit);
    NSInteger defaultResidency = MAX(3, (fps * 75 + 999) / 1000);
    const char *envRes = getenv("PTMC_ENCODER_RESIDENCY_BUFFERS");
    if (envRes && *envRes) {
        NSInteger parsed = strtol(envRes, NULL, 10);
        if (parsed >= 3 && parsed <= 24) defaultResidency = parsed;
    }
    _residencyCount = MIN(24, defaultResidency);
    NSUInteger totalSlots = (NSUInteger)MIN(24, _gpuLimit + _residencyCount);
    atomic_init(&_gpuInFlight, 0);
    atomic_init(&_cursor, 0);

    CVReturn rv = CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, device, NULL, &_textureCache);
    if (rv != kCVReturnSuccess || !_textureCache) {
        return nil;
    }

    BOOL hevc = PTMCCodecIsHEVC(codecName);
    BOOL hevc422 = PTMCCodecIsHEVC422(codecName);
    OSType pixelFormat = kCVPixelFormatType_32BGRA;
    if (hevc) {
        pixelFormat = hevc422
            ? kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    }

    NSDictionary *poolAttrs = @{
        (__bridge NSString *)kCVPixelBufferPoolMinimumBufferCountKey: @(totalSlots)
    };
    NSDictionary *pbAttrs = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(pixelFormat),
        (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    CVPixelBufferPoolRef pbPool = NULL;
    rv = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                 (__bridge CFDictionaryRef)poolAttrs,
                                 (__bridge CFDictionaryRef)pbAttrs,
                                 &pbPool);
    if (rv != kCVReturnSuccess || !pbPool) {
        [self invalidate];
        return nil;
    }

    NSMutableArray<PTMCSlot *> *built = [NSMutableArray arrayWithCapacity:totalSlots];
    for (NSUInteger i = 0; i < totalSlots; i++) {
        CVPixelBufferRef pb = NULL;
        rv = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pbPool, &pb);
        if (rv != kCVReturnSuccess || !pb) break;

        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);

        PTMCSlot *slot = [[PTMCSlot alloc] init];
        slot->pixelBuffer = pb;
        slot->generation = generation;
        slot.owner = owner;
        atomic_init(&slot->inUse, false);
        _allocatedBytes += CVPixelBufferGetDataSize(pb);

        if (hevc) {
            rv = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _textureCache, pb, NULL,
                                                           MTLPixelFormatR8Unorm, width, height, 0,
                                                           &slot->yTextureRef);
            if (rv != kCVReturnSuccess || !slot->yTextureRef) {
                [slot releaseResources];
                break;
            }
            rv = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _textureCache, pb, NULL,
                                                           MTLPixelFormatRG8Unorm,
                                                           width / 2, hevc422 ? height : height / 2, 1,
                                                           &slot->uvTextureRef);
            if (rv != kCVReturnSuccess || !slot->uvTextureRef) {
                [slot releaseResources];
                break;
            }
            slot.yTexture = CVMetalTextureGetTexture(slot->yTextureRef);
            slot.uvTexture = CVMetalTextureGetTexture(slot->uvTextureRef);
            if (!slot.yTexture || !slot.uvTexture) {
                [slot releaseResources];
                break;
            }
        } else {
            rv = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _textureCache, pb, NULL,
                                                           MTLPixelFormatBGRA8Unorm, width, height, 0,
                                                           &slot->bgraTextureRef);
            if (rv != kCVReturnSuccess || !slot->bgraTextureRef) {
                [slot releaseResources];
                break;
            }
            slot.bgraTexture = CVMetalTextureGetTexture(slot->bgraTextureRef);
            if (!slot.bgraTexture) {
                [slot releaseResources];
                break;
            }
        }
        [built addObject:slot];
    }
    CFRelease(pbPool);

    if (built.count != totalSlots) {
        for (PTMCSlot *slot in built) [slot releaseResources];
        [self invalidate];
        return nil;
    }

    _slots = [built copy];
    _slotCount = _slots.count;
    return self;
}

- (BOOL)acquireGPUPermit {
    int64_t current = atomic_load_explicit(&_gpuInFlight, memory_order_relaxed);
    while (current < _gpuLimit) {
        if (atomic_compare_exchange_weak_explicit(&_gpuInFlight, &current, current + 1,
                                                  memory_order_acq_rel, memory_order_relaxed)) {
            return YES;
        }
    }
    return NO;
}

- (void)releaseGPUPermit {
    atomic_fetch_sub_explicit(&_gpuInFlight, 1, memory_order_acq_rel);
}

- (nullable PTMCSlot *)acquireSlot {
    NSUInteger count = _slots.count;
    if (count == 0) return nil;
    uint64_t start = atomic_fetch_add_explicit(&_cursor, 1, memory_order_relaxed);
    for (NSUInteger i = 0; i < count; i++) {
        PTMCSlot *slot = _slots[(start + i) % count];
        bool expected = false;
        if (atomic_compare_exchange_strong_explicit(&slot->inUse, &expected, true,
                                                    memory_order_acq_rel, memory_order_relaxed)) {
            return slot;
        }
    }
    return nil;
}

- (void)releaseSlot:(PTMCSlot *)slot {
    if (!slot) return;
    atomic_store_explicit(&slot->inUse, false, memory_order_release);
}

- (void)invalidate {
    for (PTMCSlot *slot in _slots) {
        [slot releaseResources];
    }
    _slots = nil;
    if (_textureCache) {
        CVMetalTextureCacheFlush(_textureCache, 0);
        CFRelease(_textureCache);
        _textureCache = NULL;
    }
}

- (void)dealloc {
    [self invalidate];
}

@end
