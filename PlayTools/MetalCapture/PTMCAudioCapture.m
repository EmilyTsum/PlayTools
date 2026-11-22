//
//  PTMCAudioCapture.m
//  PlayTools
//

#import "PTMCAudioCapture.h"
#import "PTMCConfig.h"
#import <mach/mach_time.h>
#import <math.h>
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
    kPTMCAudioMaxUnits = 8,
    kPTMCAudioMaxQueues = 8,
    kPTMCAudioMaxSources = kPTMCAudioMaxUnits + kPTMCAudioMaxQueues,
    kPTMCAudioRingCapacity = 32,       // power of 2 (~1.36s at 48kHz / 2048-frame chunks per source)
    kPTMCAudioMaxChunkFrames = 2048,
    kPTMCAudioOutChannels = 2,
    kPTMCAudioOutSampleRate = 48000,
    kPTMCAudioEmitPacketFrames = 1024,
    kPTMCAudioMixBufferFrames = 262144 // ~5.46s circular mix timeline at 48kHz
};

typedef struct {
    uint64_t hostTime;
    uint32_t frameCount;
    uint32_t channels;
    double sampleRate;
    float samples[kPTMCAudioMaxChunkFrames * kPTMCAudioOutChannels];
} PTMCAudioRingChunk;

typedef struct {
    atomic_uint_fast64_t writeIdx;
    atomic_uint_fast64_t readIdx;
    PTMCAudioRingChunk chunks[kPTMCAudioRingCapacity];
} PTMCAudioRing;

typedef struct {
    AudioUnit unit;
    AudioStreamBasicDescription asbd;
    BOOL active;
    BOOL notifyInstalled;
    PTMCAudioRing *ring;
} PTMCAudioUnitSlot;

typedef struct {
    AudioQueueRef queue;
    AudioStreamBasicDescription asbd;
    BOOL active;
    uint64_t nextHostTime;
    PTMCAudioRing *ring;
} PTMCAudioQueueSlot;

typedef struct {
    BOOL hasClock;
    int64_t nextSampleIndex;
    uint64_t expectedNextHostTime;
} PTMCSourceClock;

static os_unfair_lock g_unitLock = OS_UNFAIR_LOCK_INIT;
static PTMCAudioUnitSlot g_unitSlots[kPTMCAudioMaxUnits];
static PTMCAudioQueueSlot g_queueSlots[kPTMCAudioMaxQueues];
static PTMCAudioRing g_staticRings[kPTMCAudioMaxSources];
static BOOL g_ringsInitialized = NO;

static atomic_bool g_audioRecording = false;
static atomic_uint_fast64_t g_videoOriginHostTime = 0;
static atomic_uint_fast64_t g_capturedBuffers = 0;
static atomic_uint_fast64_t g_nonZeroBuffers = 0;
static atomic_uint_fast64_t g_droppedAudioChunks = 0;

static void ptmc_ensure_static_rings(void) {
    if (g_ringsInitialized) return;
    for (int i = 0; i < kPTMCAudioMaxUnits; i++) {
        atomic_init(&g_staticRings[i].writeIdx, 0);
        atomic_init(&g_staticRings[i].readIdx, 0);
        g_unitSlots[i].ring = &g_staticRings[i];
    }
    for (int i = 0; i < kPTMCAudioMaxQueues; i++) {
        atomic_init(&g_staticRings[kPTMCAudioMaxUnits + i].writeIdx, 0);
        atomic_init(&g_staticRings[kPTMCAudioMaxUnits + i].readIdx, 0);
        g_queueSlots[i].ring = &g_staticRings[kPTMCAudioMaxUnits + i];
    }
    g_ringsInitialized = YES;
}

/// Converts any PCM AudioBufferList (interleaved or non-interleaved, f32/s16/s32) into stereo Float32 interleaved.
/// Physical layout is inferred directly from `ioData->mNumberBuffers` and `mDataByteSize` so AUHAL
/// output buffers are never misrejected due to client Input-scope non-interleaved flags.
static BOOL ptmc_convert_pcm_to_stereo_f32(const AudioBufferList *ioData,
                                           const AudioStreamBasicDescription *asbd,
                                           UInt32 frameOffset,
                                           UInt32 frameCount,
                                           UInt32 totalFramesInBuffer,
                                           float *dstStereo) {
    if (!ioData || !asbd || ioData->mNumberBuffers == 0 || frameCount == 0 || totalFramesInBuffer == 0) {
        return NO;
    }

    UInt32 bits = asbd->mBitsPerChannel;
    if (bits != 16 && bits != 32) {
        return NO;
    }
    BOOL isFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    UInt32 bytesPerSample = bits / 8;

    // Non-interleaved only if multiple separate buffers actually exist in AudioBufferList.
    BOOL nonInterleaved = (ioData->mNumberBuffers > 1);

    if (nonInterleaved) {
        const void *buf0 = ioData->mBuffers[0].mData;
        const void *buf1 = ioData->mBuffers[1].mData;
        if (!buf0 || !buf1) return NO;
        UInt32 reqBytes = (frameOffset + frameCount) * bytesPerSample;
        if (ioData->mBuffers[0].mDataByteSize < reqBytes || ioData->mBuffers[1].mDataByteSize < reqBytes) {
            return NO;
        }
        if (isFloat && bits == 32) {
            const float *s0 = (const float *)buf0 + frameOffset;
            const float *s1 = (const float *)buf1 + frameOffset;
            for (UInt32 i = 0; i < frameCount; i++) {
                dstStereo[i * 2 + 0] = s0[i];
                dstStereo[i * 2 + 1] = s1[i];
            }
            return YES;
        }
        if (!isFloat && bits == 16) {
            const float scale = 1.0f / 32768.0f;
            const int16_t *s0 = (const int16_t *)buf0 + frameOffset;
            const int16_t *s1 = (const int16_t *)buf1 + frameOffset;
            for (UInt32 i = 0; i < frameCount; i++) {
                dstStereo[i * 2 + 0] = (float)s0[i] * scale;
                dstStereo[i * 2 + 1] = (float)s1[i] * scale;
            }
            return YES;
        }
        if (!isFloat && bits == 32) {
            const float scale = 1.0f / 2147483648.0f;
            const int32_t *s0 = (const int32_t *)buf0 + frameOffset;
            const int32_t *s1 = (const int32_t *)buf1 + frameOffset;
            for (UInt32 i = 0; i < frameCount; i++) {
                dstStereo[i * 2 + 0] = (float)s0[i] * scale;
                dstStereo[i * 2 + 1] = (float)s1[i] * scale;
            }
            return YES;
        }
        return NO;
    }

    // Single buffer (interleaved multi-channel or mono)
    const AudioBuffer *buf = &ioData->mBuffers[0];
    if (!buf->mData || buf->mDataByteSize == 0) return NO;

    UInt32 physicalChannels = (UInt32)(buf->mDataByteSize / (totalFramesInBuffer * bytesPerSample));
    if (physicalChannels == 0) {
        physicalChannels = buf->mNumberChannels > 0 ? buf->mNumberChannels : asbd->mChannelsPerFrame;
    }
    if (physicalChannels == 0) return NO;
    UInt32 reqBytes = (frameOffset + frameCount) * physicalChannels * bytesPerSample;
    if (buf->mDataByteSize < reqBytes) return NO;

    if (isFloat && bits == 32) {
        const float *src = (const float *)buf->mData + (size_t)frameOffset * physicalChannels;
        if (physicalChannels == 1) {
            for (UInt32 i = 0; i < frameCount; i++) {
                dstStereo[i * 2 + 0] = src[i];
                dstStereo[i * 2 + 1] = src[i];
            }
        } else {
            for (UInt32 i = 0; i < frameCount; i++) {
                dstStereo[i * 2 + 0] = src[i * physicalChannels + 0];
                dstStereo[i * 2 + 1] = src[i * physicalChannels + 1];
            }
        }
        return YES;
    }

    if (!isFloat && bits == 16) {
        const float scale = 1.0f / 32768.0f;
        const int16_t *src = (const int16_t *)buf->mData + (size_t)frameOffset * physicalChannels;
        if (physicalChannels == 1) {
            for (UInt32 i = 0; i < frameCount; i++) {
                float v = (float)src[i] * scale;
                dstStereo[i * 2 + 0] = v;
                dstStereo[i * 2 + 1] = v;
            }
        } else {
            for (UInt32 i = 0; i < frameCount; i++) {
                dstStereo[i * 2 + 0] = (float)src[i * physicalChannels + 0] * scale;
                dstStereo[i * 2 + 1] = (float)src[i * physicalChannels + 1] * scale;
            }
        }
        return YES;
    }

    if (!isFloat && bits == 32) {
        const float scale = 1.0f / 2147483648.0f;
        const int32_t *src = (const int32_t *)buf->mData + (size_t)frameOffset * physicalChannels;
        if (physicalChannels == 1) {
            for (UInt32 i = 0; i < frameCount; i++) {
                float v = (float)src[i] * scale;
                dstStereo[i * 2 + 0] = v;
                dstStereo[i * 2 + 1] = v;
            }
        } else {
            for (UInt32 i = 0; i < frameCount; i++) {
                dstStereo[i * 2 + 0] = (float)src[i * physicalChannels + 0] * scale;
                dstStereo[i * 2 + 1] = (float)src[i * physicalChannels + 1] * scale;
            }
        }
        return YES;
    }

    return NO;
}

static void ptmc_push_audio_to_ring(PTMCAudioRing *ring,
                                    const AudioStreamBasicDescription *asbd,
                                    const AudioBufferList *ioData,
                                    UInt32 inNumberFrames,
                                    uint64_t baseHostTime) {
    if (!ring || !asbd || !ioData || inNumberFrames == 0 || asbd->mSampleRate <= 0) return;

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
        if (!ptmc_convert_pcm_to_stereo_f32(ioData, asbd, offset, chunkFrames, inNumberFrames, chunk->samples)) {
            break;
        }

        uint64_t offsetNs = (uint64_t)(((double)offset / asbd->mSampleRate) * 1000000000.0);
        chunk->hostTime = baseHostTime + PTMCNsToTicks(offsetNs);
        chunk->frameCount = chunkFrames;
        chunk->channels = kPTMCAudioOutChannels;
        chunk->sampleRate = asbd->mSampleRate;
        atomic_store_explicit(&ring->writeIdx, writeIdx + 1, memory_order_release);
        offset += chunkFrames;
    }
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
    if (inBusNumber != 0 || !ioData || ioData->mNumberBuffers == 0 || inNumberFrames == 0) {
        return noErr;
    }

    PTMCAudioUnitSlot *slot = (PTMCAudioUnitSlot *)inRefCon;
    if (!slot || !slot->active || !slot->ring) {
        return noErr;
    }
    if (slot->asbd.mFormatID != kAudioFormatLinearPCM || slot->asbd.mSampleRate <= 0) {
        return noErr;
    }

    uint64_t baseHostTime = (inTimeStamp && (inTimeStamp->mFlags & kAudioTimeStampHostTimeValid))
        ? inTimeStamp->mHostTime
        : mach_absolute_time();
    ptmc_push_audio_to_ring(slot->ring, &slot->asbd, ioData, inNumberFrames, baseHostTime);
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
    // Query Output scope bus 0 FIRST because AUHAL PostRender ioData always uses the hardware/output layout.
    UInt32 size = sizeof(AudioStreamBasicDescription);
    OSStatus err = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                        kAudioUnitScope_Output, 0, outASBD, &size);
    if (err == noErr && outASBD->mFormatID == kAudioFormatLinearPCM && outASBD->mSampleRate > 0) {
        return YES;
    }
    size = sizeof(AudioStreamBasicDescription);
    err = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                               kAudioUnitScope_Input, 0, outASBD, &size);
    return err == noErr && outASBD->mFormatID == kAudioFormatLinearPCM && outASBD->mSampleRate > 0;
}

static void ptmc_register_unit(AudioUnit unit) {
    if (!ptmc_is_output_audio_unit(unit)) return;
    AudioStreamBasicDescription asbd = {0};
    if (!ptmc_read_output_asbd(unit, &asbd)) return;

    os_unfair_lock_lock(&g_unitLock);
    ptmc_ensure_static_rings();
    PTMCAudioUnitSlot *targetSlot = NULL;
    BOOL needNotify = NO;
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

static void ptmc_register_audio_queue(AudioQueueRef aq, const AudioStreamBasicDescription *fmt) {
    if (!aq || !fmt || fmt->mFormatID != kAudioFormatLinearPCM || fmt->mSampleRate <= 0) return;
    os_unfair_lock_lock(&g_unitLock);
    ptmc_ensure_static_rings();
    PTMCAudioQueueSlot *slot = NULL;
    for (int i = 0; i < kPTMCAudioMaxQueues; i++) {
        if (g_queueSlots[i].queue == aq) {
            slot = &g_queueSlots[i];
            break;
        }
        if (!slot && g_queueSlots[i].queue == NULL) {
            slot = &g_queueSlots[i];
        }
    }
    if (slot) {
        slot->queue = aq;
        slot->asbd = *fmt;
        slot->active = YES;
        slot->nextHostTime = 0;
    }
    os_unfair_lock_unlock(&g_unitLock);
}

static void ptmc_enqueue_audio_queue_buffer(AudioQueueRef aq, AudioQueueBufferRef buf) {
    if (!atomic_load_explicit(&g_audioRecording, memory_order_acquire) || !aq || !buf) return;
    if (buf->mAudioDataByteSize == 0 || !buf->mAudioData) return;

    PTMCAudioRing *ring = NULL;
    AudioStreamBasicDescription asbd = {0};
    uint64_t scheduledTick = 0;

    os_unfair_lock_lock(&g_unitLock);
    for (int i = 0; i < kPTMCAudioMaxQueues; i++) {
        if (g_queueSlots[i].queue == aq && g_queueSlots[i].active) {
            ring = g_queueSlots[i].ring;
            asbd = g_queueSlots[i].asbd;
            uint32_t frameBytes = asbd.mBytesPerFrame > 0
                ? asbd.mBytesPerFrame
                : (MAX(asbd.mChannelsPerFrame, 1u) * (MAX(asbd.mBitsPerChannel, 16u) / 8u));
            UInt32 frames = frameBytes > 0 ? buf->mAudioDataByteSize / frameBytes : 0;
            uint64_t now = mach_absolute_time();
            if (g_queueSlots[i].nextHostTime < now) {
                g_queueSlots[i].nextHostTime = now;
            }
            scheduledTick = g_queueSlots[i].nextHostTime;
            if (frames > 0 && asbd.mSampleRate > 0) {
                uint64_t durNs = (uint64_t)(((double)frames / asbd.mSampleRate) * 1e9);
                g_queueSlots[i].nextHostTime += PTMCNsToTicks(durNs);
            }
            break;
        }
    }
    os_unfair_lock_unlock(&g_unitLock);

    if (!ring || asbd.mSampleRate <= 0) return;
    uint32_t frameBytes = asbd.mBytesPerFrame > 0
        ? asbd.mBytesPerFrame
        : (MAX(asbd.mChannelsPerFrame, 1u) * (MAX(asbd.mBitsPerChannel, 16u) / 8u));
    if (frameBytes == 0) return;
    UInt32 totalFrames = buf->mAudioDataByteSize / frameBytes;
    if (totalFrames == 0) return;

    AudioBufferList abl = {0};
    abl.mNumberBuffers = 1;
    abl.mBuffers[0].mNumberChannels = asbd.mChannelsPerFrame;
    abl.mBuffers[0].mDataByteSize = buf->mAudioDataByteSize;
    abl.mBuffers[0].mData = buf->mAudioData;
    ptmc_push_audio_to_ring(ring, &asbd, &abl, totalFrames, scheduledTick);
}

static void ptmc_unregister_audio_queue(AudioQueueRef aq, BOOL disposing) {
    if (!aq) return;
    os_unfair_lock_lock(&g_unitLock);
    for (int i = 0; i < kPTMCAudioMaxQueues; i++) {
        if (g_queueSlots[i].queue == aq) {
            if (disposing) {
                g_queueSlots[i].active = NO;
                g_queueSlots[i].queue = NULL;
                g_queueSlots[i].nextHostTime = 0;
            } else {
                g_queueSlots[i].nextHostTime = 0;
            }
            break;
        }
    }
    os_unfair_lock_unlock(&g_unitLock);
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

static OSStatus ptmc_AudioQueueNewOutput(const AudioStreamBasicDescription *inFormat,
                                         AudioQueueOutputCallback inCallbackProc,
                                         void *inUserData,
                                         CFRunLoopRef inCallbackRunLoop,
                                         CFStringRef inCallbackRunLoopMode,
                                         UInt32 inFlags,
                                         AudioQueueRef *outAQ) {
    OSStatus err = AudioQueueNewOutput(inFormat, inCallbackProc, inUserData,
                                       inCallbackRunLoop, inCallbackRunLoopMode, inFlags, outAQ);
    if (err == noErr && outAQ && *outAQ) {
        ptmc_register_audio_queue(*outAQ, inFormat);
    }
    return err;
}

static OSStatus ptmc_AudioQueueEnqueueBuffer(AudioQueueRef inAQ,
                                             AudioQueueBufferRef inBuffer,
                                             UInt32 inNumPacketDescs,
                                             const AudioStreamPacketDescription *inPacketDescs) {
    ptmc_enqueue_audio_queue_buffer(inAQ, inBuffer);
    return AudioQueueEnqueueBuffer(inAQ, inBuffer, inNumPacketDescs, inPacketDescs);
}

static OSStatus ptmc_AudioQueueEnqueueBufferWithParameters(
    AudioQueueRef inAQ,
    AudioQueueBufferRef inBuffer,
    UInt32 inNumPacketDescs,
    const AudioStreamPacketDescription *inPacketDescs,
    UInt32 inTrimFramesAtStart,
    UInt32 inTrimFramesAtEnd,
    UInt32 inNumParamValues,
    const AudioQueueParameterEvent *inParamValues,
    const AudioTimeStamp *inStartTime,
    AudioTimeStamp *outActualStartTime) {
    ptmc_enqueue_audio_queue_buffer(inAQ, inBuffer);
    return AudioQueueEnqueueBufferWithParameters(inAQ, inBuffer, inNumPacketDescs, inPacketDescs,
                                                 inTrimFramesAtStart, inTrimFramesAtEnd,
                                                 inNumParamValues, inParamValues,
                                                 inStartTime, outActualStartTime);
}

static OSStatus ptmc_AudioQueueStop(AudioQueueRef inAQ, Boolean inImmediate) {
    ptmc_unregister_audio_queue(inAQ, NO);
    return AudioQueueStop(inAQ, inImmediate);
}

static OSStatus ptmc_AudioQueueDispose(AudioQueueRef inAQ, Boolean inImmediate) {
    ptmc_unregister_audio_queue(inAQ, YES);
    return AudioQueueDispose(inAQ, inImmediate);
}

PTMC_DYLD_INTERPOSE(ptmc_AudioOutputUnitStart, AudioOutputUnitStart)
PTMC_DYLD_INTERPOSE(ptmc_AudioOutputUnitStop, AudioOutputUnitStop)
PTMC_DYLD_INTERPOSE(ptmc_AudioComponentInstanceDispose, AudioComponentInstanceDispose)
PTMC_DYLD_INTERPOSE(ptmc_AudioQueueNewOutput, AudioQueueNewOutput)
PTMC_DYLD_INTERPOSE(ptmc_AudioQueueEnqueueBuffer, AudioQueueEnqueueBuffer)
PTMC_DYLD_INTERPOSE(ptmc_AudioQueueEnqueueBufferWithParameters, AudioQueueEnqueueBufferWithParameters)
PTMC_DYLD_INTERPOSE(ptmc_AudioQueueStop, AudioQueueStop)
PTMC_DYLD_INTERPOSE(ptmc_AudioQueueDispose, AudioQueueDispose)

@interface PTMCAudioCapture () {
    dispatch_queue_t _drainQueue;
    dispatch_source_t _drainTimer;
    PTMCAudioSampleHandler _sampleHandler;
    PTMCAudioFormatHandler _formatHandler;
    CMFormatDescriptionRef _formatDesc;
    BOOL _notifiedFormat;
    PTMCSourceClock _sourceClocks[kPTMCAudioMaxSources];
    float *_mixBuffer;
    int64_t _emittedSamplePos;
    int64_t _maxWrittenSample;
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
        os_unfair_lock_lock(&g_unitLock);
        ptmc_ensure_static_rings();
        os_unfair_lock_unlock(&g_unitLock);
    }
    return self;
}

- (BOOL)isCapturing {
    return atomic_load_explicit(&g_audioRecording, memory_order_acquire);
}

- (uint64_t)capturedBuffers {
    return atomic_load_explicit(&g_capturedBuffers, memory_order_relaxed);
}

- (uint64_t)nonZeroBuffers {
    return atomic_load_explicit(&g_nonZeroBuffers, memory_order_relaxed);
}

- (uint64_t)droppedChunks {
    return atomic_load_explicit(&g_droppedAudioChunks, memory_order_relaxed);
}

- (NSUInteger)activeUnitCount {
    NSUInteger count = 0;
    os_unfair_lock_lock(&g_unitLock);
    for (int i = 0; i < kPTMCAudioMaxUnits; i++) {
        if (g_unitSlots[i].active) count++;
    }
    for (int i = 0; i < kPTMCAudioMaxQueues; i++) {
        if (g_queueSlots[i].active) count++;
    }
    os_unfair_lock_unlock(&g_unitLock);
    return count;
}

- (double)activeSampleRate {
    return (double)kPTMCAudioOutSampleRate;
}

- (UInt32)activeChannels {
    return (UInt32)kPTMCAudioOutChannels;
}

- (void)startWithSampleHandler:(PTMCAudioSampleHandler)sampleHandler
                 formatHandler:(nullable PTMCAudioFormatHandler)formatHandler {
    [self stopAndDrain];

    dispatch_sync(_drainQueue, ^{
        os_unfair_lock_lock(&g_unitLock);
        ptmc_ensure_static_rings();
        for (int i = 0; i < kPTMCAudioMaxSources; i++) {
            uint64_t w = atomic_load_explicit(&g_staticRings[i].writeIdx, memory_order_acquire);
            atomic_store_explicit(&g_staticRings[i].readIdx, w, memory_order_release);
        }
        os_unfair_lock_unlock(&g_unitLock);

        memset(self->_sourceClocks, 0, sizeof(self->_sourceClocks));
        if (!self->_mixBuffer) {
            self->_mixBuffer = (float *)calloc((size_t)kPTMCAudioMixBufferFrames * kPTMCAudioOutChannels,
                                               sizeof(float));
        } else {
            memset(self->_mixBuffer, 0,
                   (size_t)kPTMCAudioMixBufferFrames * kPTMCAudioOutChannels * sizeof(float));
        }
        self->_emittedSamplePos = 0;
        self->_maxWrittenSample = 0;
        self->_notifiedFormat = NO;
        self->_sampleHandler = [sampleHandler copy];
        self->_formatHandler = [formatHandler copy];

        atomic_store_explicit(&g_videoOriginHostTime, 0, memory_order_release);
        atomic_store_explicit(&g_capturedBuffers, 0, memory_order_relaxed);
        atomic_store_explicit(&g_nonZeroBuffers, 0, memory_order_relaxed);
        atomic_store_explicit(&g_droppedAudioChunks, 0, memory_order_relaxed);
        atomic_store_explicit(&g_audioRecording, true, memory_order_release);

        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_drainQueue);
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_MSEC),
                                  5 * NSEC_PER_MSEC, 1 * NSEC_PER_MSEC);
        __weak PTMCAudioCapture *weakSelf = self;
        dispatch_source_set_event_handler(timer, ^{
            [weakSelf drainAndMixFinalFlush:NO];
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

- (BOOL)ensureFormatDescription {
    if (_formatDesc) return YES;

    AudioStreamBasicDescription outASBD = {0};
    outASBD.mSampleRate = (double)kPTMCAudioOutSampleRate;
    outASBD.mFormatID = kAudioFormatLinearPCM;
    outASBD.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    outASBD.mBitsPerChannel = 32;
    outASBD.mChannelsPerFrame = kPTMCAudioOutChannels;
    outASBD.mFramesPerPacket = 1;
    outASBD.mBytesPerFrame = kPTMCAudioOutChannels * sizeof(float);
    outASBD.mBytesPerPacket = outASBD.mBytesPerFrame;

    AudioChannelLayout acl = {0};
    acl.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
    OSStatus err = CMAudioFormatDescriptionCreate(kCFAllocatorDefault,
                                                  &outASBD,
                                                  sizeof(acl),
                                                  &acl,
                                                  0, NULL, NULL, &_formatDesc);
    if (err != noErr || !_formatDesc) {
        return NO;
    }
    if (!_notifiedFormat && _formatHandler) {
        _notifiedFormat = YES;
        _formatHandler((double)kPTMCAudioOutSampleRate, (UInt32)kPTMCAudioOutChannels);
    }
    return YES;
}

- (void)accumulateRing:(PTMCAudioRing *)ring
           sourceClock:(PTMCSourceClock *)clock
                origin:(uint64_t)origin {
    if (!ring || !clock || !_mixBuffer) return;

    uint64_t writeIdx = atomic_load_explicit(&ring->writeIdx, memory_order_acquire);
    uint64_t readIdx = atomic_load_explicit(&ring->readIdx, memory_order_relaxed);

    if (origin == 0) {
        while ((writeIdx - readIdx) > (kPTMCAudioRingCapacity / 2)) {
            readIdx++;
        }
        atomic_store_explicit(&ring->readIdx, readIdx, memory_order_release);
        return;
    }

    while (readIdx < writeIdx) {
        PTMCAudioRingChunk *chunk = &ring->chunks[readIdx & (kPTMCAudioRingCapacity - 1)];
        uint32_t frames = chunk->frameCount;
        double srcRate = chunk->sampleRate;
        uint64_t chunkHostTime = chunk->hostTime;
        uint32_t trimFrames = 0;

        if (frames > 0 && srcRate > 0) {
            uint64_t chunkDurationTicks = PTMCNsToTicks((uint64_t)(((double)frames / srcRate) * 1e9));
            if (chunkHostTime < origin) {
                if (chunkHostTime + chunkDurationTicks <= origin) {
                    readIdx++;
                    atomic_store_explicit(&ring->readIdx, readIdx, memory_order_release);
                    continue;
                }
                uint64_t deltaNs = PTMCTicksToNs(origin - chunkHostTime);
                trimFrames = (uint32_t)llround(((double)deltaNs * srcRate) / 1e9);
                if (trimFrames >= frames) {
                    readIdx++;
                    atomic_store_explicit(&ring->readIdx, readIdx, memory_order_release);
                    continue;
                }
                chunkHostTime = origin;
            }

            uint32_t srcEmitFrames = frames - trimFrames;
            int64_t hostSampleOffset = (int64_t)llround(
                ((double)PTMCTicksToNs(chunkHostTime - origin) * (double)kPTMCAudioOutSampleRate) / 1e9);

            uint64_t driftNs = clock->hasClock
                ? (chunkHostTime > clock->expectedNextHostTime
                   ? PTMCTicksToNs(chunkHostTime - clock->expectedNextHostTime)
                   : PTMCTicksToNs(clock->expectedNextHostTime - chunkHostTime))
                : 0;
            // Keep sample-accurate continuity per source; re-sync only on real >= 25ms gap.
            if (!clock->hasClock || driftNs > 25000000ull) {
                clock->nextSampleIndex = MAX(hostSampleOffset, _emittedSamplePos);
                clock->hasClock = YES;
            }
            if (clock->nextSampleIndex < _emittedSamplePos) {
                clock->nextSampleIndex = _emittedSamplePos;
            }

            double rateRatio = (double)kPTMCAudioOutSampleRate / srcRate;
            uint32_t dstFrames = (fabs(rateRatio - 1.0) < 1e-6)
                ? srcEmitFrames
                : (uint32_t)llround((double)srcEmitFrames * rateRatio);
            int64_t maxMixEnd = _emittedSamplePos + (int64_t)kPTMCAudioMixBufferFrames - 1;
            if (clock->nextSampleIndex + (int64_t)dstFrames > maxMixEnd) {
                dstFrames = (uint32_t)MAX(0, maxMixEnd - clock->nextSampleIndex);
            }

            const float *srcBase = chunk->samples + (size_t)trimFrames * kPTMCAudioOutChannels;
            if (fabs(rateRatio - 1.0) < 1e-6) {
                for (uint32_t i = 0; i < dstFrames; i++) {
                    size_t dstIdx = ((size_t)(clock->nextSampleIndex + (int64_t)i) % kPTMCAudioMixBufferFrames)
                                  * kPTMCAudioOutChannels;
                    _mixBuffer[dstIdx + 0] += srcBase[i * 2 + 0];
                    _mixBuffer[dstIdx + 1] += srcBase[i * 2 + 1];
                }
            } else {
                for (uint32_t i = 0; i < dstFrames; i++) {
                    double srcPos = ((double)i / (double)MAX(dstFrames, 1u)) * (double)(srcEmitFrames - 1);
                    uint32_t idx0 = (uint32_t)srcPos;
                    uint32_t idx1 = MIN(idx0 + 1, srcEmitFrames - 1);
                    float frac = (float)(srcPos - (double)idx0);
                    float l = srcBase[idx0 * 2 + 0] * (1.0f - frac) + srcBase[idx1 * 2 + 0] * frac;
                    float r = srcBase[idx0 * 2 + 1] * (1.0f - frac) + srcBase[idx1 * 2 + 1] * frac;
                    size_t dstIdx = ((size_t)(clock->nextSampleIndex + (int64_t)i) % kPTMCAudioMixBufferFrames)
                                  * kPTMCAudioOutChannels;
                    _mixBuffer[dstIdx + 0] += l;
                    _mixBuffer[dstIdx + 1] += r;
                }
            }

            clock->nextSampleIndex += (int64_t)dstFrames;
            clock->expectedNextHostTime = chunkHostTime + PTMCNsToTicks(
                (uint64_t)(((double)srcEmitFrames / srcRate) * 1e9));
            if (clock->nextSampleIndex > _maxWrittenSample) {
                _maxWrittenSample = clock->nextSampleIndex;
            }
        }

        readIdx++;
        atomic_store_explicit(&ring->readIdx, readIdx, memory_order_release);
    }
}

- (void)emitMixedFrames:(uint32_t)frames interleavedTemp:(float *)tmp {
    if (frames == 0 || !_mixBuffer || !_sampleHandler || ![self ensureFormatDescription]) return;

    float peak = 0.0f;
    for (uint32_t i = 0; i < frames; i++) {
        size_t idx = ((size_t)(_emittedSamplePos + (int64_t)i) % kPTMCAudioMixBufferFrames) * kPTMCAudioOutChannels;
        float l = _mixBuffer[idx + 0];
        float r = _mixBuffer[idx + 1];
        _mixBuffer[idx + 0] = 0.0f;
        _mixBuffer[idx + 1] = 0.0f;
        if (l > 1.0f) l = 1.0f; else if (l < -1.0f) l = -1.0f;
        if (r > 1.0f) r = 1.0f; else if (r < -1.0f) r = -1.0f;
        float absL = fabsf(l);
        float absR = fabsf(r);
        if (absL > peak) peak = absL;
        if (absR > peak) peak = absR;
        tmp[i * 2 + 0] = l;
        tmp[i * 2 + 1] = r;
    }

    size_t byteSize = (size_t)frames * kPTMCAudioOutChannels * sizeof(float);
    CMBlockBufferRef blockBuf = NULL;
    OSStatus err = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, byteSize,
                                                      kCFAllocatorDefault, NULL, 0, byteSize, 0, &blockBuf);
    if (err == noErr && blockBuf) {
        err = CMBlockBufferReplaceDataBytes(tmp, blockBuf, 0, byteSize);
        if (err == noErr) {
            CMSampleBufferRef sb = NULL;
            CMTime pts = CMTimeMake(_emittedSamplePos, kPTMCAudioOutSampleRate);
            err = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                kCFAllocatorDefault, blockBuf, _formatDesc, (CMItemCount)frames, pts, NULL, &sb);
            if (err == noErr && sb) {
                _sampleHandler(sb);
                CFRelease(sb);
                atomic_fetch_add_explicit(&g_capturedBuffers, 1, memory_order_relaxed);
                if (peak > 1e-5f) {
                    atomic_fetch_add_explicit(&g_nonZeroBuffers, 1, memory_order_relaxed);
                }
            }
        }
        CFRelease(blockBuf);
    }

    _emittedSamplePos += (int64_t)frames;
}

- (void)drainAndMixFinalFlush:(BOOL)finalFlush {
    uint64_t origin = atomic_load_explicit(&g_videoOriginHostTime, memory_order_acquire);
    for (int i = 0; i < kPTMCAudioMaxSources; i++) {
        [self accumulateRing:&g_staticRings[i] sourceClock:&_sourceClocks[i] origin:origin];
    }
    if (origin == 0 || !_mixBuffer) return;

    int64_t emitUpTo = _maxWrittenSample;
    if (!finalFlush) {
        // Hold 40ms behind wall-clock so concurrent AudioUnits (Unity + CriWare) overlap into the mix.
        uint64_t elapsedNs = PTMCTicksToNs(mach_absolute_time() - origin);
        int64_t wallSamples = (int64_t)llround(((double)elapsedNs * (double)kPTMCAudioOutSampleRate) / 1e9);
        int64_t safeHorizon = MAX(0, wallSamples - (int64_t)(kPTMCAudioOutSampleRate / 25)); // -40ms
        emitUpTo = MIN(_maxWrittenSample, safeHorizon);
    }

    float tmp[kPTMCAudioEmitPacketFrames * kPTMCAudioOutChannels];
    while ((emitUpTo - _emittedSamplePos) >= (int64_t)kPTMCAudioEmitPacketFrames) {
        [self emitMixedFrames:kPTMCAudioEmitPacketFrames interleavedTemp:tmp];
    }
    if (finalFlush && _maxWrittenSample > _emittedSamplePos) {
        uint32_t rem = (uint32_t)MIN(_maxWrittenSample - _emittedSamplePos, (int64_t)kPTMCAudioEmitPacketFrames);
        [self emitMixedFrames:rem interleavedTemp:tmp];
    }
}

- (void)stopAndDrain {
    atomic_store_explicit(&g_audioRecording, false, memory_order_release);
    dispatch_sync(_drainQueue, ^{
        if (self->_drainTimer) {
            dispatch_source_cancel(self->_drainTimer);
            self->_drainTimer = nil;
        }
        [self drainAndMixFinalFlush:YES];
        if (self->_formatDesc) {
            CFRelease(self->_formatDesc);
            self->_formatDesc = NULL;
        }
        self->_sampleHandler = nil;
        self->_formatHandler = nil;
    });
}

@end
