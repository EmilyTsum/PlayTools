//
//  PTMCAudioCapture.m
//  PlayTools
//

#import "PTMCAudioCapture.h"
#import "PTMCConfig.h"
#import <mach/mach_time.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>

#ifndef PTMC_DYLD_INTERPOSE
#define PTMC_DYLD_INTERPOSE(_replacement, _replacee) \
    __attribute__((used)) static struct { \
        const void *replacement; \
        const void *replacee; \
    } _ptmc_interpose_##_replacee __attribute__((section("__DATA,__interpose"))) = { \
        (const void *)(unsigned long)&_replacement, \
        (const void *)(unsigned long)&_replacee \
    };
#endif

enum {
    kPTMCAudioMaxUnits = 16,
    kPTMCAudioRingCapacity = 64,      // power of 2 (~2.7s at 48kHz / 2048-frame chunks)
    kPTMCAudioMaxChunkFrames = 2048,
    kPTMCAudioMaxChannels = 8
};

typedef struct {
    AudioUnit unit;
    AudioStreamBasicDescription asbd;
    BOOL active;
    BOOL notifyInstalled;
} PTMCAudioUnitSlot;

typedef struct {
    uint64_t hostTime;
    uint32_t frameCount;
    uint32_t channels;
    double sampleRate;
    float samples[kPTMCAudioMaxChunkFrames * kPTMCAudioMaxChannels];
} PTMCAudioRingChunk;

typedef struct {
    atomic_uint_fast64_t writeIdx;
    atomic_uint_fast64_t readIdx;
    PTMCAudioRingChunk chunks[kPTMCAudioRingCapacity];
} PTMCAudioRing;

static os_unfair_lock g_unitLock = OS_UNFAIR_LOCK_INIT;
static PTMCAudioUnitSlot g_unitSlots[kPTMCAudioMaxUnits];

static atomic_bool g_audioRecording = false;
static atomic_uint_fast64_t g_videoOriginHostTime = 0;
static atomic_uint_fast64_t g_capturedBuffers = 0;
static atomic_uint_fast64_t g_droppedAudioChunks = 0;
static PTMCAudioRing *g_activeRing = NULL;

static BOOL ptmc_convert_pcm_to_interleaved_f32(const AudioBufferList *ioData,
                                                const AudioStreamBasicDescription *asbd,
                                                UInt32 frameOffset,
                                                UInt32 frameCount,
                                                UInt32 channels,
                                                float *dst) {
    if (!ioData || !asbd || frameCount == 0 || channels == 0 || channels > kPTMCAudioMaxChannels) return NO;
    BOOL isFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    BOOL nonInterleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0 ||
                          (ioData->mNumberBuffers == channels && channels > 1);
    UInt32 bits = asbd->mBitsPerChannel;

    if (isFloat && bits == 32) {
        if (nonInterleaved) {
            if (ioData->mNumberBuffers < channels) return NO;
            for (UInt32 c = 0; c < channels; c++) {
                const float *src = (const float *)ioData->mBuffers[c].mData;
                if (!src || ioData->mBuffers[c].mDataByteSize < (frameOffset + frameCount) * sizeof(float)) return NO;
                src += frameOffset;
                for (UInt32 i = 0; i < frameCount; i++) {
                    dst[i * channels + c] = src[i];
                }
            }
            return YES;
        }
        const float *src = (const float *)ioData->mBuffers[0].mData;
        if (!src || ioData->mBuffers[0].mDataByteSize < (frameOffset + frameCount) * channels * sizeof(float)) return NO;
        memcpy(dst, src + (size_t)frameOffset * channels, (size_t)frameCount * channels * sizeof(float));
        return YES;
    }

    if (!isFloat && bits == 16) {
        const float scale = 1.0f / 32768.0f;
        if (nonInterleaved) {
            if (ioData->mNumberBuffers < channels) return NO;
            for (UInt32 c = 0; c < channels; c++) {
                const int16_t *src = (const int16_t *)ioData->mBuffers[c].mData;
                if (!src || ioData->mBuffers[c].mDataByteSize < (frameOffset + frameCount) * sizeof(int16_t)) return NO;
                src += frameOffset;
                for (UInt32 i = 0; i < frameCount; i++) {
                    dst[i * channels + c] = (float)src[i] * scale;
                }
            }
            return YES;
        }
        const int16_t *src = (const int16_t *)ioData->mBuffers[0].mData;
        if (!src || ioData->mBuffers[0].mDataByteSize < (frameOffset + frameCount) * channels * sizeof(int16_t)) return NO;
        src += (size_t)frameOffset * channels;
        for (size_t i = 0; i < (size_t)frameCount * channels; i++) {
            dst[i] = (float)src[i] * scale;
        }
        return YES;
    }

    if (!isFloat && bits == 32) {
        const float scale = 1.0f / 2147483648.0f;
        if (nonInterleaved) {
            if (ioData->mNumberBuffers < channels) return NO;
            for (UInt32 c = 0; c < channels; c++) {
                const int32_t *src = (const int32_t *)ioData->mBuffers[c].mData;
                if (!src || ioData->mBuffers[c].mDataByteSize < (frameOffset + frameCount) * sizeof(int32_t)) return NO;
                src += frameOffset;
                for (UInt32 i = 0; i < frameCount; i++) {
                    dst[i * channels + c] = (float)src[i] * scale;
                }
            }
            return YES;
        }
        const int32_t *src = (const int32_t *)ioData->mBuffers[0].mData;
        if (!src || ioData->mBuffers[0].mDataByteSize < (frameOffset + frameCount) * channels * sizeof(int32_t)) return NO;
        src += (size_t)frameOffset * channels;
        for (size_t i = 0; i < (size_t)frameCount * channels; i++) {
            dst[i] = (float)src[i] * scale;
        }
        return YES;
    }

    return NO;
}

// Real-time CoreAudio render notify callback: strictly zero allocations, zero locks, zero ObjC.
static OSStatus ptmc_audio_render_notify(void *inRefCon,
                                         AudioUnitRenderActionFlags *ioActionFlags,
                                         const AudioTimeStamp *inTimeStamp,
                                         UInt32 inBusNumber,
                                         UInt32 inNumberFrames,
                                         AudioBufferList *ioData) {
    if (!atomic_load_explicit(&g_audioRecording, memory_order_acquire)) {
        return noErr;
    }
    if (!ioActionFlags || !(*ioActionFlags & kAudioUnitRenderAction_PostRender)) {
        return noErr;
    }
    if (*ioActionFlags & kAudioUnitRenderAction_OutputIsSilence) {
        // Still record digital silence if valid PCM buffer is present so A/V duration stays continuous.
    }
    if (inBusNumber != 0 || !ioData || ioData->mNumberBuffers == 0 || inNumberFrames == 0) {
        return noErr;
    }

    PTMCAudioRing *ring = g_activeRing;
    PTMCAudioUnitSlot *slot = (PTMCAudioUnitSlot *)inRefCon;
    if (!ring || !slot || !slot->active) {
        return noErr;
    }

    AudioStreamBasicDescription asbd = slot->asbd;
    if (asbd.mFormatID != kAudioFormatLinearPCM || asbd.mSampleRate <= 0 || asbd.mChannelsPerFrame == 0) {
        return noErr;
    }
    UInt32 channels = MIN(asbd.mChannelsPerFrame, (UInt32)kPTMCAudioMaxChannels);
    uint64_t baseHostTime = (inTimeStamp && (inTimeStamp->mFlags & kAudioTimeStampHostTimeValid))
        ? inTimeStamp->mHostTime
        : mach_absolute_time();

    UInt32 offset = 0;
    while (offset < inNumberFrames) {
        UInt32 chunkFrames = MIN(inNumberFrames - offset, (UInt32)kPTMCAudioMaxChunkFrames);
        uint64_t writeIdx = atomic_load_explicit(&ring->writeIdx, memory_order_relaxed);
        uint64_t readIdx = atomic_load_explicit(&ring->readIdx, memory_order_acquire);
        if ((writeIdx - readIdx) >= kPTMCAudioRingCapacity) {
            atomic_fetch_add_explicit(&g_droppedAudioChunks, 1, memory_order_relaxed);
            break;
        }

        PTMCAudioRingChunk *chunk = &ring->chunks[writeIdx & (kPTMCAudioRingCapacity - 1)];
        if (!ptmc_convert_pcm_to_interleaved_f32(ioData, &asbd, offset, chunkFrames, channels, chunk->samples)) {
            break;
        }

        uint64_t offsetNs = (uint64_t)(((double)offset / asbd.mSampleRate) * 1000000000.0);
        chunk->hostTime = baseHostTime + PTMCNsToTicks(offsetNs);
        chunk->frameCount = chunkFrames;
        chunk->channels = channels;
        chunk->sampleRate = asbd.mSampleRate;
        atomic_store_explicit(&ring->writeIdx, writeIdx + 1, memory_order_release);
        offset += chunkFrames;
    }

    return noErr;
}

static BOOL ptmc_is_output_audio_unit(AudioUnit unit) {
    if (!unit) return NO;
    AudioComponent comp = AudioComponentInstanceGetComponent(unit);
    if (!comp) return NO;
    AudioComponentDescription desc = {0};
    if (AudioComponentGetDescription(comp, &desc) != noErr) return NO;
    return desc.componentType == kAudioUnitType_Output;
}

static BOOL ptmc_read_output_asbd(AudioUnit unit, AudioStreamBasicDescription *outASBD) {
    if (!unit || !outASBD) return NO;
    UInt32 size = sizeof(AudioStreamBasicDescription);
    OSStatus err = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                        kAudioUnitScope_Input, 0, outASBD, &size);
    if (err == noErr && outASBD->mFormatID == kAudioFormatLinearPCM && outASBD->mSampleRate > 0) {
        return YES;
    }
    size = sizeof(AudioStreamBasicDescription);
    err = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                               kAudioUnitScope_Output, 0, outASBD, &size);
    return err == noErr && outASBD->mFormatID == kAudioFormatLinearPCM && outASBD->mSampleRate > 0;
}

static void ptmc_register_unit(AudioUnit unit) {
    if (!ptmc_is_output_audio_unit(unit)) return;
    AudioStreamBasicDescription asbd = {0};
    if (!ptmc_read_output_asbd(unit, &asbd)) return;

    PTMCAudioUnitSlot *targetSlot = NULL;
    BOOL needNotify = NO;

    os_unfair_lock_lock(&g_unitLock);
    for (int i = 0; i < kPTMCAudioMaxUnits; i++) {
        if (g_unitSlots[i].unit == unit) {
            targetSlot = &g_unitSlots[i];
            break;
        }
        if (!targetSlot && g_unitSlots[i].unit == NULL) {
            targetSlot = &g_unitSlots[i];
        }
    }
    if (targetSlot) {
        targetSlot->unit = unit;
        targetSlot->asbd = asbd;
        targetSlot->active = YES;
        if (!targetSlot->notifyInstalled) {
            targetSlot->notifyInstalled = YES;
            needNotify = YES;
        }
    }
    os_unfair_lock_unlock(&g_unitLock);

    if (needNotify && targetSlot) {
        OSStatus err = AudioUnitAddRenderNotify(unit, ptmc_audio_render_notify, targetSlot);
        if (err != noErr) {
            os_unfair_lock_lock(&g_unitLock);
            targetSlot->notifyInstalled = NO;
            os_unfair_lock_unlock(&g_unitLock);
        }
    }
}

static void ptmc_unregister_unit(AudioUnit unit, BOOL disposing) {
    if (!unit) return;
    PTMCAudioUnitSlot *found = NULL;
    BOOL removeNotify = NO;

    os_unfair_lock_lock(&g_unitLock);
    for (int i = 0; i < kPTMCAudioMaxUnits; i++) {
        if (g_unitSlots[i].unit == unit) {
            found = &g_unitSlots[i];
            found->active = NO;
            if (disposing) {
                removeNotify = found->notifyInstalled;
                found->notifyInstalled = NO;
                found->unit = NULL;
            }
            break;
        }
    }
    os_unfair_lock_unlock(&g_unitLock);

    if (disposing && removeNotify && found) {
        AudioUnitRemoveRenderNotify(unit, ptmc_audio_render_notify, found);
    }
}

static OSStatus ptmc_AudioOutputUnitStart(AudioUnit ci) {
    ptmc_register_unit(ci);
    return AudioOutputUnitStart(ci);
}

static OSStatus ptmc_AudioOutputUnitStop(AudioUnit ci) {
    ptmc_unregister_unit(ci, NO);
    return AudioOutputUnitStop(ci);
}

static OSStatus ptmc_AudioComponentInstanceDispose(AudioComponentInstance inInstance) {
    ptmc_unregister_unit(inInstance, YES);
    return AudioComponentInstanceDispose(inInstance);
}

PTMC_DYLD_INTERPOSE(ptmc_AudioOutputUnitStart, AudioOutputUnitStart)
PTMC_DYLD_INTERPOSE(ptmc_AudioOutputUnitStop, AudioOutputUnitStop)
PTMC_DYLD_INTERPOSE(ptmc_AudioComponentInstanceDispose, AudioComponentInstanceDispose)

@interface PTMCAudioCapture () {
    dispatch_queue_t _drainQueue;
    dispatch_source_t _drainTimer;
    PTMCAudioRing *_ring;
    PTMCAudioSampleHandler _sampleHandler;
    PTMCAudioFormatHandler _formatHandler;
    CMFormatDescriptionRef _formatDesc;
    double _formatSampleRate;
    UInt32 _formatChannels;
    BOOL _hasSampleClock;
    int64_t _nextSampleIndex;
    uint64_t _expectedNextHostTime;
    BOOL _notifiedFormat;
}
@end

@implementation PTMCAudioCapture

+ (instancetype)sharedCapture {
    static PTMCAudioCapture *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[PTMCAudioCapture alloc] init];
    });
    return instance;
}

+ (void)registerOutputAudioUnit:(AudioUnit)unit {
    ptmc_register_unit(unit);
}

+ (void)unregisterOutputAudioUnit:(AudioUnit)unit {
    ptmc_unregister_unit(unit, NO);
}

- (instancetype)init {
    self = [super init];
    if (self) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        _drainQueue = dispatch_queue_create("io.playcover.ptmc.audio", attr);
    }
    return self;
}

- (BOOL)isCapturing {
    return atomic_load_explicit(&g_audioRecording, memory_order_acquire);
}

- (uint64_t)capturedBuffers {
    return atomic_load_explicit(&g_capturedBuffers, memory_order_relaxed);
}

- (uint64_t)droppedChunks {
    return atomic_load_explicit(&g_droppedAudioChunks, memory_order_relaxed);
}

- (double)activeSampleRate {
    os_unfair_lock_lock(&g_unitLock);
    double sr = 48000.0;
    for (int i = 0; i < kPTMCAudioMaxUnits; i++) {
        if (g_unitSlots[i].active && g_unitSlots[i].asbd.mSampleRate > 0) {
            sr = g_unitSlots[i].asbd.mSampleRate;
            break;
        }
    }
    os_unfair_lock_unlock(&g_unitLock);
    return sr;
}

- (UInt32)activeChannels {
    os_unfair_lock_lock(&g_unitLock);
    UInt32 ch = 2;
    for (int i = 0; i < kPTMCAudioMaxUnits; i++) {
        if (g_unitSlots[i].active && g_unitSlots[i].asbd.mChannelsPerFrame > 0) {
            ch = MIN(g_unitSlots[i].asbd.mChannelsPerFrame, (UInt32)kPTMCAudioMaxChannels);
            break;
        }
    }
    os_unfair_lock_unlock(&g_unitLock);
    return ch;
}

- (void)startWithSampleHandler:(PTMCAudioSampleHandler)sampleHandler
                 formatHandler:(nullable PTMCAudioFormatHandler)formatHandler {
    [self stopAndDrain];

    dispatch_sync(_drainQueue, ^{
        self->_sampleHandler = [sampleHandler copy];
        self->_formatHandler = [formatHandler copy];
        self->_hasSampleClock = NO;
        self->_nextSampleIndex = 0;
        self->_expectedNextHostTime = 0;
        self->_notifiedFormat = NO;

        PTMCAudioRing *ring = (PTMCAudioRing *)calloc(1, sizeof(PTMCAudioRing));
        atomic_init(&ring->writeIdx, 0);
        atomic_init(&ring->readIdx, 0);
        self->_ring = ring;
        g_activeRing = ring;

        atomic_store_explicit(&g_videoOriginHostTime, 0, memory_order_release);
        atomic_store_explicit(&g_capturedBuffers, 0, memory_order_relaxed);
        atomic_store_explicit(&g_droppedAudioChunks, 0, memory_order_relaxed);
        atomic_store_explicit(&g_audioRecording, true, memory_order_release);

        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_drainQueue);
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_MSEC),
                                  5 * NSEC_PER_MSEC, 1 * NSEC_PER_MSEC);
        __weak PTMCAudioCapture *weakSelf = self;
        dispatch_source_set_event_handler(timer, ^{
            [weakSelf drainRingChunks];
        });
        self->_drainTimer = timer;
        dispatch_resume(timer);
    });
}

- (void)setVideoOriginHostTime:(uint64_t)hostTimeTicks {
    uint64_t expected = 0;
    atomic_compare_exchange_strong_explicit(&g_videoOriginHostTime, &expected, hostTimeTicks,
                                            memory_order_acq_rel, memory_order_relaxed);
}

- (BOOL)ensureFormatDescriptionForSampleRate:(double)sampleRate channels:(UInt32)channels {
    if (_formatDesc && _formatSampleRate == sampleRate && _formatChannels == channels) {
        return YES;
    }
    if (_formatDesc) {
        CFRelease(_formatDesc);
        _formatDesc = NULL;
    }
    AudioStreamBasicDescription outASBD = {0};
    outASBD.mSampleRate = sampleRate;
    outASBD.mFormatID = kAudioFormatLinearPCM;
    outASBD.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    outASBD.mBitsPerChannel = 32;
    outASBD.mChannelsPerFrame = channels;
    outASBD.mFramesPerPacket = 1;
    outASBD.mBytesPerFrame = channels * sizeof(float);
    outASBD.mBytesPerPacket = outASBD.mBytesPerFrame;

    AudioChannelLayout acl = {0};
    acl.mChannelLayoutTag = (channels == 1) ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo;
    OSStatus err = CMAudioFormatDescriptionCreate(kCFAllocatorDefault,
                                                  &outASBD,
                                                  (channels <= 2) ? sizeof(acl) : 0,
                                                  (channels <= 2) ? &acl : NULL,
                                                  0, NULL, NULL, &_formatDesc);
    if (err != noErr || !_formatDesc) {
        return NO;
    }
    _formatSampleRate = sampleRate;
    _formatChannels = channels;
    if (!_notifiedFormat && _formatHandler) {
        _notifiedFormat = YES;
        _formatHandler(sampleRate, channels);
    }
    return YES;
}

- (void)drainRingChunks {
    PTMCAudioRing *ring = _ring;
    if (!ring) return;

    uint64_t origin = atomic_load_explicit(&g_videoOriginHostTime, memory_order_acquire);
    uint64_t writeIdx = atomic_load_explicit(&ring->writeIdx, memory_order_acquire);
    uint64_t readIdx = atomic_load_explicit(&ring->readIdx, memory_order_relaxed);

    if (origin == 0) {
        // Wait for the first admitted video frame unless ring nears capacity.
        while ((writeIdx - readIdx) > (kPTMCAudioRingCapacity / 2)) {
            readIdx++;
        }
        atomic_store_explicit(&ring->readIdx, readIdx, memory_order_release);
        return;
    }

    while (readIdx < writeIdx) {
        PTMCAudioRingChunk *chunk = &ring->chunks[readIdx & (kPTMCAudioRingCapacity - 1)];
        uint32_t frames = chunk->frameCount;
        uint32_t channels = chunk->channels;
        double sampleRate = chunk->sampleRate;
        uint64_t chunkHostTime = chunk->hostTime;
        uint32_t trimFrames = 0;

        if (frames > 0 && channels > 0 && sampleRate > 0) {
            uint64_t chunkDurationTicks = PTMCNsToTicks((uint64_t)(((double)frames / sampleRate) * 1e9));
            if (chunkHostTime < origin) {
                if (chunkHostTime + chunkDurationTicks <= origin) {
                    readIdx++;
                    atomic_store_explicit(&ring->readIdx, readIdx, memory_order_release);
                    continue;
                }
                uint64_t deltaNs = PTMCTicksToNs(origin - chunkHostTime);
                trimFrames = (uint32_t)llround(((double)deltaNs * sampleRate) / 1e9);
                if (trimFrames >= frames) {
                    readIdx++;
                    atomic_store_explicit(&ring->readIdx, readIdx, memory_order_release);
                    continue;
                }
                chunkHostTime = origin;
            }

            uint32_t emitFrames = frames - trimFrames;
            if ([self ensureFormatDescriptionForSampleRate:sampleRate channels:channels] && _sampleHandler) {
                int64_t hostSampleOffset = (int64_t)llround(
                    ((double)PTMCTicksToNs(chunkHostTime - origin) * sampleRate) / 1e9);

                // Keep continuous sample clock across adjacent CoreAudio callbacks unless real drift > 20ms.
                uint64_t driftNs = _hasSampleClock && chunkHostTime > _expectedNextHostTime
                    ? PTMCTicksToNs(chunkHostTime - _expectedNextHostTime)
                    : (_hasSampleClock && _expectedNextHostTime > chunkHostTime
                       ? PTMCTicksToNs(_expectedNextHostTime - chunkHostTime) : 0);
                if (!_hasSampleClock || driftNs > 20000000ull) {
                    _nextSampleIndex = MAX(hostSampleOffset, _hasSampleClock ? _nextSampleIndex : 0);
                    _hasSampleClock = YES;
                }

                size_t byteSize = (size_t)emitFrames * channels * sizeof(float);
                CMBlockBufferRef blockBuf = NULL;
                OSStatus err = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, byteSize,
                                                                  kCFAllocatorDefault, NULL, 0, byteSize, 0, &blockBuf);
                if (err == noErr && blockBuf) {
                    const float *srcPtr = chunk->samples + (size_t)trimFrames * channels;
                    err = CMBlockBufferReplaceDataBytes(srcPtr, blockBuf, 0, byteSize);
                    if (err == noErr) {
                        CMSampleBufferRef sb = NULL;
                        CMTime pts = CMTimeMake(_nextSampleIndex, (int32_t)llround(sampleRate));
                        err = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                            kCFAllocatorDefault, blockBuf, _formatDesc,
                            (CMItemCount)emitFrames, pts, NULL, &sb);
                        if (err == noErr && sb) {
                            _sampleHandler(sb);
                            CFRelease(sb);
                            atomic_fetch_add_explicit(&g_capturedBuffers, 1, memory_order_relaxed);
                            _nextSampleIndex += emitFrames;
                            _expectedNextHostTime = chunkHostTime + PTMCNsToTicks(
                                (uint64_t)(((double)emitFrames / sampleRate) * 1e9));
                        }
                    }
                    CFRelease(blockBuf);
                }
            }
        }

        readIdx++;
        atomic_store_explicit(&ring->readIdx, readIdx, memory_order_release);
    }
}

- (void)stopAndDrain {
    atomic_store_explicit(&g_audioRecording, false, memory_order_release);
    dispatch_sync(_drainQueue, ^{
        if (self->_drainTimer) {
            dispatch_source_cancel(self->_drainTimer);
            self->_drainTimer = nil;
        }
        [self drainRingChunks];
        g_activeRing = NULL;
        if (self->_ring) {
            free(self->_ring);
            self->_ring = NULL;
        }
        if (self->_formatDesc) {
            CFRelease(self->_formatDesc);
            self->_formatDesc = NULL;
        }
        self->_sampleHandler = nil;
        self->_formatHandler = nil;
    });
}

@end
