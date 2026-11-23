#import "../PlayTools/Display/PTMCDirectDisplay.h"
#import "../PlayTools/MetalCapture/PTMCConfig.h"
#import "../PlayTools/MetalCapture/PTMCController.h"
#import "../PlayTools/MetalHUD/PTMCHUDTheme.h"
#import "../PlayTools/MetalHUD/PTMCMetalHUD.h"
#import "../PlayTools/MetalHUD/PTMCRecordingHUD.h"
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <assert.h>
#import <mach/mach_time.h>
#import <math.h>
#import <stdio.h>
#import <stdlib.h>
#import <unistd.h>

typedef struct {
    double sampleRate;
    double phase;
    float amplitude;
} SineGenState;

static OSStatus sine_render_cb(void *inRefCon,
                               AudioUnitRenderActionFlags *ioActionFlags,
                               const AudioTimeStamp *inTimeStamp,
                               UInt32 inBusNumber,
                               UInt32 inNumberFrames,
                               AudioBufferList *ioData) {
    (void)ioActionFlags;
    (void)inTimeStamp;
    (void)inBusNumber;
    SineGenState *st = (SineGenState *)inRefCon;
    double phase = st->phase;
    double step = (2.0 * M_PI * 440.0) / st->sampleRate;
    float amp = st->amplitude;
    for (UInt32 i = 0; i < inNumberFrames; i++) {
        float val = amp > 0.0f ? (float)(amp * sin(phase)) : 0.0f;
        for (UInt32 c = 0; c < ioData->mNumberBuffers; c++) {
            float *dst = (float *)ioData->mBuffers[c].mData;
            if (dst) dst[i] = val;
        }
        phase += step;
        if (phase >= 2.0 * M_PI) phase -= 2.0 * M_PI;
    }
    st->phase = phase;
    return noErr;
}

static AudioUnit create_test_audio_unit(OSType subType, SineGenState *state) {
    AudioComponentDescription desc = {0};
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = subType;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;

    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    assert(comp != NULL);
    AudioUnit unit = NULL;
    assert(AudioComponentInstanceNew(comp, &unit) == noErr);
    assert(unit != NULL);

    AudioStreamBasicDescription asbd = {0};
    asbd.mSampleRate = state->sampleRate;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
    asbd.mFramesPerPacket = 1;
    asbd.mChannelsPerFrame = 2;
    asbd.mBitsPerChannel = 32;
    asbd.mBytesPerFrame = sizeof(float);
    asbd.mBytesPerPacket = sizeof(float);

    assert(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                                kAudioUnitScope_Input, 0, &asbd, sizeof(asbd)) == noErr);
    if (subType == kAudioUnitSubType_GenericOutput) {
        assert(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                                    kAudioUnitScope_Output, 0, &asbd, sizeof(asbd)) == noErr);
    }

    AURenderCallbackStruct cb = {0};
    cb.inputProc = sine_render_cb;
    cb.inputProcRefCon = state;
    assert(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                                kAudioUnitScope_Input, 0, &cb, sizeof(cb)) == noErr);
    assert(AudioUnitInitialize(unit) == noErr);
    assert(AudioOutputUnitStart(unit) == noErr);
    return unit;
}

static void pump_audio_frames(AudioUnit unit, UInt32 frames, Float64 *sampleCursor, float *ch0, float *ch1) {
    AudioBufferList *abl = (AudioBufferList *)alloca(offsetof(AudioBufferList, mBuffers) + 2 * sizeof(AudioBuffer));
    abl->mNumberBuffers = 2;
    abl->mBuffers[0].mNumberChannels = 1;
    abl->mBuffers[0].mDataByteSize = frames * sizeof(float);
    abl->mBuffers[0].mData = ch0;
    abl->mBuffers[1].mNumberChannels = 1;
    abl->mBuffers[1].mDataByteSize = frames * sizeof(float);
    abl->mBuffers[1].mData = ch1;

    AudioUnitRenderActionFlags flags = 0;
    AudioTimeStamp ts = {0};
    ts.mFlags = kAudioTimeStampHostTimeValid | kAudioTimeStampSampleTimeValid;
    ts.mHostTime = mach_absolute_time();
    ts.mSampleTime = *sampleCursor;
    *sampleCursor += frames;

    OSStatus err = AudioUnitRender(unit, &flags, &ts, 0, frames, abl);
    assert(err == noErr);
}

static NSDictionary *read_status_json(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

static void run_capture_trial(NSString *audioFmt,
                              BOOL includeHUD,
                              NSString *outputPath,
                              CAMetalLayer *layer,
                              id<MTLCommandQueue> queue,
                              AudioUnit unit) {
    [[NSFileManager defaultManager] removeItemAtPath:outputPath error:nil];

    PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
    cfg.enabled = YES;
    cfg.codec = @"hevc";
    cfg.resolutionMode = @"source";
    cfg.fps = 60;
    cfg.bitrate = 20000000;
    cfg.bufferCount = 4;
    cfg.audioEnabled = YES;
    cfg.audioFormat = audioFmt;
    cfg.audioBitrate = 192000;
    cfg.outputDirectory = [outputPath stringByDeletingLastPathComponent];
    cfg.explicitOutputFile = outputPath;
    cfg.includeMetalHUDInCapture = includeHUD;

    PTMCController *ctrl = [PTMCController sharedController];
    [ctrl startRecordingWithConfig:cfg];

    // Wait briefly until arming status/hooks are installed
    NSDate *armDeadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while ([armDeadline timeIntervalSinceNow] > 0) {
        if ([ctrl.phase isEqualToString:@"arming"]) break;
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    assert([ctrl.phase isEqualToString:@"arming"]);

    const UInt32 audioFrames = 512;
    float *ch0 = (float *)calloc(audioFrames, sizeof(float));
    float *ch1 = (float *)calloc(audioFrames, sizeof(float));
    assert(ch0 && ch1);
    Float64 sampleCursor = 0.0;

    uint64_t startNs = PTMCTicksToNs(mach_absolute_time());
    uint64_t durationNs = 1700000000ull; // ~1.7s
    uint64_t nextVideoNs = 0;
    uint64_t nextAudioNs = 0;
    uint64_t frameIndex = 0;

    while (1) {
        uint64_t elapsedNs = PTMCTicksToNs(mach_absolute_time()) - startNs;
        if (elapsedNs >= durationNs) break;

        if (elapsedNs >= nextAudioNs) {
            pump_audio_frames(unit, audioFrames, &sampleCursor, ch0, ch1);
            nextAudioNs += (uint64_t)(((double)audioFrames / 48000.0) * 1e9);
        }

        if (elapsedNs >= nextVideoNs) {
            @autoreleasepool {
                id<CAMetalDrawable> drawable = [layer nextDrawable];
                if (drawable) {
                    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpd.colorAttachments[0].texture = drawable.texture;
                    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                    double t = (double)(frameIndex % 60) / 60.0;
                    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.15 + 0.7 * t, 0.25, 0.85 - 0.5 * t, 1.0);

                    id<MTLCommandBuffer> cmdBuf = [queue commandBuffer];
                    id<MTLRenderCommandEncoder> enc = [cmdBuf renderCommandEncoderWithDescriptor:rpd];
                    [enc endEncoding];
                    [cmdBuf presentDrawable:drawable];
                    [cmdBuf commit];
                    frameIndex++;
                }
            }
            nextVideoNs += 16666667ull; // 60Hz
        }

        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.002]];
    }

    free(ch0);
    free(ch1);

    // Wait a moment so in-flight GPU work completes cleanly before stopping
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.15]];

    __block BOOL stopDone = NO;
    __block BOOL stopOK = NO;
    __block NSString *finalPath = nil;
    __block NSString *stopErr = nil;
    [ctrl stopRecordingWithCompletion:^(BOOL success, NSString * _Nullable outPath, NSString * _Nullable errMsg) {
        stopOK = success;
        finalPath = outPath;
        stopErr = errMsg;
        stopDone = YES;
    }];

    NSDate *stopDeadline = [NSDate dateWithTimeIntervalSinceNow:10.0];
    while (!stopDone && [stopDeadline timeIntervalSinceNow] > 0) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    assert(stopDone);
    if (!stopOK) {
        fprintf(stderr, "Stop failed (%s): %s\n", audioFmt.UTF8String, stopErr.UTF8String);
    }
    assert(stopOK);
    assert([[NSFileManager defaultManager] fileExistsAtPath:finalPath]);

    NSDictionary *status = read_status_json(cfg.statusFilePath);
    assert(status != nil);
    NSNumber *encVideo = status[@"encodedVideoFrames"];
    NSNumber *encAudio = status[@"encodedAudioBuffers"];
    NSNumber *nonZeroAudio = status[@"audioNonZeroBuffers"];
    NSNumber *unitsActive = status[@"audioUnitsActive"];
    NSNumber *dropGPU = status[@"droppedGPU"];
    NSNumber *dropRes = status[@"droppedResidency"];
    NSNumber *dropEnc = status[@"droppedEncoder"];
    NSString *presentPath = status[@"presentPath"];

    printf("TRIAL audio=%s path=%s encodedVideo=%lld encodedAudio=%lld nonZeroAudio=%lld units=%lld presentPath=%s drops=(%lld,%lld,%lld)\n",
           audioFmt.UTF8String, finalPath.UTF8String,
           encVideo.longLongValue, encAudio.longLongValue,
           nonZeroAudio.longLongValue, unitsActive.longLongValue,
           presentPath.UTF8String,
           dropGPU.longLongValue, dropRes.longLongValue, dropEnc.longLongValue);

    assert(encVideo.longLongValue >= 50);
    assert(encAudio.longLongValue >= 40);
    assert(nonZeroAudio.longLongValue >= 20);
    assert(unitsActive.longLongValue >= 2);
    assert(dropGPU.longLongValue == 0);
    assert(dropRes.longLongValue == 0);
    assert(dropEnc.longLongValue == 0);
    NSString *expectedPath = includeHUD ? @"post_present_hud" : @"same_command_buffer";
    assert([presentPath isEqualToString:expectedPath]);

    assert(layer.framebufferOnly == YES);
    NSDictionary *diag = [PTMCDirectDisplay currentDiagnostics];
    assert([diag[@"enabled"] boolValue] == YES);
    assert([diag[@"recording"] boolValue] == NO);
    assert([diag[@"framebufferOnly"] boolValue] == YES);

    NSDictionary *snap = [[PTMCController sharedController] currentStatusSnapshot];
    assert([snap[@"audioEngine"] isEqualToString:@"AUHAL"]);
    assert([snap[@"includeMetalHUDInCapture"] boolValue] == includeHUD);
    assert([snap[@"displayDiagnostics"] isKindOfClass:[NSDictionary class]]);
}

int main(void) {
    @autoreleasepool {
        setenv("PTMC_STATUS_FILE", "/tmp/ptmc_v2_build/e2e_status.json", 1);
        setenv("PTMC_DIRECT_DISPLAY", "1", 1);
        setenv("PTMC_HUD_MODE", "off", 1);

        [PTMCMetalHUD bootstrapEarlyEnvironment];
        [PTMCDirectDisplay initializeIfEnabled];
        [PTMCController initializeRuntime];

        assert(fabs([PTMCHUDTheme effectiveScaleForConfig:nil] - 0.15) < 0.001);
        assert([[PTMCHUDTheme displayNameForPresentPath:@"post_present_hud"] isEqualToString:@"Post-Present HUD"]);
        assert([[PTMCHUDTheme displayNameForPresentPath:@"same_command_buffer"] isEqualToString:@"Same CmdBuf"]);
        assert([PTMCRecordingHUD sharedHUD].isAttachedToWindow == NO);

        [NSApplication sharedApplication];

        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        assert(device != nil);
        id<MTLCommandQueue> queue = [device newCommandQueue];
        assert(queue != nil);

        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.device = device;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.drawableSize = CGSizeMake(1280, 720);
        layer.frame = CGRectMake(0, 0, 1280, 720);
        layer.displaySyncEnabled = NO;
        layer.maximumDrawableCount = 3;

        NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect(-4000, -4000, 640, 360)
                                                    styleMask:NSWindowStyleMaskBorderless
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        win.releasedWhenClosed = NO;
        win.alphaValue = 0.0;
        NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 640, 360)];
        view.wantsLayer = YES;
        view.layer = layer;
        win.contentView = view;
        [win orderBack:nil];

        // Concurrent multi-unit setup:
        // 1. Silent AUHAL DefaultOutput with non-interleaved client format (simulates idle Unity FMOD)
        // 2. GenericOutput generating 440Hz sine wave with non-interleaved client format (simulates CriWare ADX2)
        SineGenState silentState = { .sampleRate = 48000.0, .phase = 0.0, .amplitude = 0.0f };
        SineGenState toneState = { .sampleRate = 48000.0, .phase = 0.0, .amplitude = 0.25f };
        AudioUnit silentUnit = create_test_audio_unit(kAudioUnitSubType_DefaultOutput, &silentState);
        AudioUnit toneUnit = create_test_audio_unit(kAudioUnitSubType_GenericOutput, &toneState);

        run_capture_trial(@"pcm", NO, @"/tmp/ptmc_v2_build/e2e_pcm.mov", layer, queue, toneUnit);
        run_capture_trial(@"aac", NO, @"/tmp/ptmc_v2_build/e2e_aac.mov", layer, queue, toneUnit);
        run_capture_trial(@"aac", YES, @"/tmp/ptmc_v2_build/e2e_hud.mov", layer, queue, toneUnit);

        AudioOutputUnitStop(toneUnit);
        AudioOutputUnitStop(silentUnit);
        AudioComponentInstanceDispose(toneUnit);
        AudioComponentInstanceDispose(silentUnit);
        [win close];
        printf("ALL test_ptmc_e2e_av PASSED\n");
    }
    return 0;
}
