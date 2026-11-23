//
//  PTMCController.m
//  PlayTools
//

#import "PTMCController.h"
#import "PTMCAudioCapture.h"
#import "PTMCMetalHook.h"
#import "PTMCSession.h"
#import "../Display/PTMCDirectDisplay.h"
#import "../MetalHUD/PTMCMetalHUD.h"
#import "../MetalHUD/PTMCRecordingHUD.h"
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif
#import <mach/mach_time.h>
#import <notify.h>
#import <stdatomic.h>

@interface PTMCController () <PTMCMetalHookDelegate, PTMCSessionDelegate> {
    dispatch_queue_t _controlQueue;
    dispatch_queue_t _statusQueue;
    dispatch_source_t _heartbeatTimer;
    PTMCMetalHook *_metalHook;
    PTMCSession *_session;
    PTMCConfig *_activeConfig;
    atomic_bool _requested;
    atomic_bool _preparing;
    atomic_uint_fast64_t _generation;
    atomic_uint_fast64_t _maxHookUs;
    atomic_uint_fast64_t _maxPresentCallUs;
    uint64_t _sessionStartTick;
    NSUInteger _heartbeatCount;
}
@property (nonatomic, copy, readwrite) NSString *phase;
@property (nonatomic, copy, readwrite) NSString *statusMessage;
@property (nonatomic, copy, nullable, readwrite) NSString *lastOutputPath;
@end

static void ptmc_max_u64(atomic_uint_fast64_t *target, uint64_t value) {
    uint64_t prev = atomic_load_explicit(target, memory_order_relaxed);
    while (value > prev && !atomic_compare_exchange_weak_explicit(
               target, &prev, value, memory_order_relaxed, memory_order_relaxed)) {}
}

@implementation PTMCController

+ (instancetype)sharedController {
    static PTMCController *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[PTMCController alloc] init];
    });
    return instance;
}

+ (void)initializeRuntime {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        PTMCController *ctrl = [self sharedController];
        [ctrl registerDarwinNotifications];
        PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
        if (cfg.enabled && cfg.autostart) {
            [ctrl startRecordingWithConfig:cfg];
        } else {
            [ctrl publishStatusWithPhase:@"idle" message:@"Ready (hooks dormant until recording starts)"];
        }
    });
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;

    _controlQueue = dispatch_queue_create("io.playcover.ptmc.control", DISPATCH_QUEUE_SERIAL);
    _statusQueue = dispatch_queue_create("io.playcover.ptmc.status", DISPATCH_QUEUE_SERIAL);
    _metalHook = [[PTMCMetalHook alloc] init];
    _metalHook.delegate = self;
    _phase = @"idle";
    _statusMessage = @"Ready";

    atomic_init(&_requested, false);
    atomic_init(&_preparing, false);
    atomic_init(&_generation, 0);
    atomic_init(&_maxHookUs, 0);
    atomic_init(&_maxPresentCallUs, 0);
    return self;
}

- (BOOL)isRecording {
    return atomic_load_explicit(&_requested, memory_order_acquire);
}

- (void)registerDarwinNotifications {
    NSString *bundleID = PTMCBundleIdentifier();
    NSString *startName = [NSString stringWithFormat:@"io.playcover.ptmc.start.%@", bundleID];
    NSString *stopName = [NSString stringWithFormat:@"io.playcover.ptmc.stop.%@", bundleID];
    NSString *toggleName = [NSString stringWithFormat:@"io.playcover.ptmc.toggle.%@", bundleID];
    NSString *cfgChanged = [NSString stringWithFormat:@"io.playcover.ptmc.configChanged.%@", bundleID];

    int token = 0;
    __weak PTMCController *weakSelf = self;
    notify_register_dispatch(startName.UTF8String, &token, _controlQueue, ^(int t) {
        (void)t;
        [weakSelf startRecording];
    });
    notify_register_dispatch(stopName.UTF8String, &token, _controlQueue, ^(int t) {
        (void)t;
        [weakSelf stopRecording];
    });
    notify_register_dispatch(toggleName.UTF8String, &token, _controlQueue, ^(int t) {
        (void)t;
        [weakSelf toggleRecording];
    });
    notify_register_dispatch(cfgChanged.UTF8String, &token, _controlQueue, ^(int t) {
        (void)t;
        [PTMCMetalHUD reloadFromConfig];
        [[PTMCRecordingHUD sharedHUD] reloadFromConfig];
        [PTMCDirectDisplay reloadFromConfig];
        PTMCController *strongSelf = weakSelf;
        if (strongSelf) {
            PTMCConfig *fresh = [PTMCConfig loadCurrentConfig];
            if (!atomic_load_explicit(&strongSelf->_requested, memory_order_acquire)) {
                strongSelf->_activeConfig = fresh;
            }
        }
        BOOL directEnabled = [PTMCDirectDisplay isEnabled];
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:@"io.playcover.ptmc.directDisplayChanged"
                                                                object:@(directEnabled)];
            [[NSNotificationCenter defaultCenter] postNotificationName:@"io.playcover.ptmc.menuRebuild" object:nil];
        });
    });
}

- (void)startRecording {
    [self startRecordingWithConfig:[PTMCConfig loadCurrentConfig]];
}

- (void)startRecordingWithConfig:(PTMCConfig *)config {
    dispatch_async(_controlQueue, ^{
        if (atomic_load_explicit(&self->_requested, memory_order_acquire)) {
            return;
        }
        PTMCConfig *cfg = config ?: [PTMCConfig loadCurrentConfig];
        if (!cfg.enabled) {
            [self publishStatusWithPhase:@"idle" message:@"Capture is disabled in settings"];
            return;
        }

        self->_activeConfig = cfg;
        self->_sessionStartTick = mach_continuous_time();
        self->_heartbeatCount = 0;
        atomic_store_explicit(&self->_maxHookUs, 0, memory_order_relaxed);
        atomic_store_explicit(&self->_maxPresentCallUs, 0, memory_order_relaxed);
        atomic_store_explicit(&self->_requested, true, memory_order_release);

        self->_metalHook.includeMetalHUDInCapture = cfg.includeMetalHUDInCapture;
        self->_metalHook.disableDisplaySync = cfg.disableDisplaySync;
        self->_metalHook.forceSDRDisplay = cfg.forceSDRDisplay;
        self->_metalHook.spoofMaxFPS = cfg.spoofMaxFPS;
        [PTMCDirectDisplay applyToLayer:self->_metalHook.captureLayer recording:YES];
        [self->_metalHook installHooks];
        [self startHeartbeatTimer];

        [self publishStatusWithPhase:@"arming" message:@"Waiting for next Metal drawable"];
    });
}

- (void)stopRecording {
    [self stopRecordingWithCompletion:nil];
}

- (void)stopRecordingWithCompletion:(nullable void (^)(BOOL, NSString * _Nullable, NSString * _Nullable))completion {
    dispatch_async(_controlQueue, ^{
        CAMetalLayer *layer = self->_metalHook.captureLayer;
        if (!atomic_exchange_explicit(&self->_requested, false, memory_order_acq_rel) && !self->_session) {
            [self stopHeartbeatTimer];
            [self->_metalHook uninstallHooks];
            [PTMCDirectDisplay applyToLayer:layer recording:NO];
            [PTMCDirectDisplay optimizeAllWindows];
            if (completion) completion(NO, self.lastOutputPath, @"No active recording");
            return;
        }

        [self stopHeartbeatTimer];
        [self->_metalHook uninstallHooks];
        [PTMCDirectDisplay applyToLayer:layer recording:NO];
        [PTMCDirectDisplay optimizeAllWindows];

        PTMCSession *ending = self->_session;
        self->_session = nil;
        atomic_store_explicit(&self->_preparing, false, memory_order_release);
        atomic_fetch_add_explicit(&self->_generation, 1, memory_order_acq_rel);

        if (!ending) {
            [self publishStatusWithPhase:@"stopped" message:@"Stopped before first frame"];
            if (completion) completion(NO, nil, @"Stopped before first frame");
            return;
        }

        [self publishStatusWithPhase:@"stopping" message:@"Finalizing video & audio"];
        [ending stopWithCompletion:^(BOOL success, NSString * _Nullable finalPath, NSString * _Nullable errorMessage) {
            dispatch_async(self->_controlQueue, ^{
                if (finalPath.length > 0) {
                    self.lastOutputPath = finalPath;
                }
                if (success) {
                    [self publishStatusWithPhase:@"stopped"
                                         message:[NSString stringWithFormat:@"Saved %@", finalPath.lastPathComponent ?: @"recording"]
                                         session:ending];
                } else {
                    [self publishStatusWithPhase:@"error"
                                         message:(errorMessage ?: @"Recording failed")
                                         session:ending];
                }
                if (completion) completion(success, finalPath, errorMessage);
            });
        }];
    });
}

- (void)toggleRecording {
    if (self.isRecording) {
        [self stopRecording];
    } else {
        [self startRecording];
    }
}

#pragma mark - PTMCMetalHookDelegate

- (void)metalHook:(PTMCMetalHook *)hook
  captureDrawableTexture:(id<MTLTexture>)texture
                   layer:(nullable CAMetalLayer *)layer
           commandBuffer:(nullable id<MTLCommandBuffer>)existingCommandBuffer
            commandQueue:(nullable id<MTLCommandQueue>)gameCommandQueue
             presentPath:(PTMCPresentPath)presentPath
               tickTicks:(uint64_t)tickTicks
        retainedDrawable:(nullable id<CAMetalDrawable>)retainedDrawable {
    (void)hook;
    (void)layer;
    if (!atomic_load_explicit(&_requested, memory_order_acquire) || !texture) return;

    PTMCSession *session = _session;
    if (!session) {
        [self prepareSessionForTexture:texture];
        return;
    }

    [session captureTexture:texture
              commandBuffer:existingCommandBuffer
               commandQueue:gameCommandQueue
                presentPath:presentPath
                  tickTicks:tickTicks
           retainedDrawable:retainedDrawable];
}

- (void)metalHook:(PTMCMetalHook *)hook didUpdateMaxPresentCallUs:(uint64_t)presentUs {
    (void)hook;
    ptmc_max_u64(&_maxPresentCallUs, presentUs);
}

- (void)metalHook:(PTMCMetalHook *)hook didUpdateMaxHookUs:(uint64_t)hookUs {
    (void)hook;
    ptmc_max_u64(&_maxHookUs, hookUs);
}

- (void)prepareSessionForTexture:(id<MTLTexture>)texture {
    bool expected = false;
    if (!atomic_compare_exchange_strong_explicit(&_preparing, &expected, true,
                                                memory_order_acq_rel, memory_order_relaxed)) {
        return;
    }
    NSUInteger srcW = texture.width;
    NSUInteger srcH = texture.height;
    id<MTLDevice> device = texture.device;

    dispatch_async(_controlQueue, ^{
        if (!atomic_load_explicit(&self->_requested, memory_order_acquire)) {
            atomic_store_explicit(&self->_preparing, false, memory_order_release);
            return;
        }
        PTMCConfig *cfg = self->_activeConfig ?: [PTMCConfig loadCurrentConfig];
        uint64_t gen = atomic_fetch_add_explicit(&self->_generation, 1, memory_order_acq_rel) + 1;
        PTMCSession *s = [[PTMCSession alloc] initWithDevice:device
                                                 sourceWidth:srcW
                                                sourceHeight:srcH
                                                      config:cfg
                                                  generation:gen];
        if (s && atomic_load_explicit(&self->_requested, memory_order_acquire)) {
            s.delegate = self;
            self->_session = s;
            self->_sessionStartTick = mach_continuous_time();
            [self publishStatusWithPhase:@"recording"
                                 message:[NSString stringWithFormat:@"Recording %lux%lu (%@ + %@)",
                                          (unsigned long)s.outputWidth, (unsigned long)s.outputHeight,
                                          cfg.codec.uppercaseString,
                                          cfg.audioEnabled ? cfg.audioFormat.uppercaseString : @"NO AUDIO"]
                                 session:s];
        } else {
            atomic_store_explicit(&self->_requested, false, memory_order_release);
            [self->_metalHook uninstallHooks];
            [self publishStatusWithPhase:@"error" message:@"Failed to initialize capture session"];
        }
        atomic_store_explicit(&self->_preparing, false, memory_order_release);
    });
}

#pragma mark - PTMCSessionDelegate

- (void)sessionDidStartWriter:(PTMCSession *)session {
    dispatch_async(_controlQueue, ^{
        if (self->_session == session) {
            [self publishStatusWithPhase:@"recording" message:@"Writing unified MOV (video + audio)" session:session];
        }
    });
}

- (void)session:(PTMCSession *)session didFailWithMessage:(NSString *)message {
    dispatch_async(_controlQueue, ^{
        if (self->_session != session) return;
        [self stopRecordingWithCompletion:nil];
        [self publishStatusWithPhase:@"error" message:message session:session];
    });
}

- (void)sessionDidRequestSizeRestart:(PTMCSession *)session newWidth:(NSUInteger)width newHeight:(NSUInteger)height {
    (void)width;
    (void)height;
    dispatch_async(_controlQueue, ^{
        if (self->_session != session || !atomic_load_explicit(&self->_requested, memory_order_acquire)) return;
        PTMCSession *oldSession = self->_session;
        self->_session = nil;
        [oldSession stopWithCompletion:^(BOOL success, NSString * _Nullable finalPath, NSString * _Nullable errorMessage) {
            (void)success;
            (void)errorMessage;
            if (finalPath.length > 0) self.lastOutputPath = finalPath;
        }];
    });
}

#pragma mark - Heartbeat & Status

- (void)startHeartbeatTimer {
    if (_heartbeatTimer) return;
    _heartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _controlQueue);
    dispatch_source_set_timer(_heartbeatTimer, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                              250 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC);
    __weak PTMCController *weakSelf = self;
    dispatch_source_set_event_handler(_heartbeatTimer, ^{
        PTMCController *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_heartbeatCount++;
        BOOL writeDisk = (strongSelf->_heartbeatCount % 4) == 0;
        if (strongSelf->_session || atomic_load_explicit(&strongSelf->_requested, memory_order_acquire)) {
            [strongSelf publishStatusWithPhase:strongSelf.phase
                                       message:strongSelf.statusMessage
                                       session:strongSelf->_session
                                     writeDisk:writeDisk];
        }
    });
    dispatch_resume(_heartbeatTimer);
}

- (void)stopHeartbeatTimer {
    if (_heartbeatTimer) {
        dispatch_source_cancel(_heartbeatTimer);
        _heartbeatTimer = nil;
    }
}

- (void)publishStatusWithPhase:(NSString *)phase message:(NSString *)message {
    [self publishStatusWithPhase:phase message:message session:_session writeDisk:YES];
}

- (void)publishStatusWithPhase:(NSString *)phase message:(NSString *)message session:(nullable PTMCSession *)session {
    [self publishStatusWithPhase:phase message:message session:session writeDisk:YES];
}

- (NSDictionary<NSString *, id> *)buildStatusPayloadWithPhase:(NSString *)phase
                                                   message:(NSString *)message
                                                   session:(nullable PTMCSession *)session {
    PTMCConfig *cfg = _activeConfig ?: [PTMCConfig loadCurrentConfig];
    uint64_t nowTick = mach_continuous_time();
    double elapsedSec = (_sessionStartTick > 0 && nowTick > _sessionStartTick)
        ? (double)PTMCTicksToNs(nowTick - _sessionStartTick) / 1e9
        : 0.0;
    PTMCAudioCapture *audioCap = [PTMCAudioCapture sharedCapture];
    NSDictionary *displayDiag = [PTMCDirectDisplay currentDiagnostics];

    return @{
        @"bundleIdentifier": PTMCBundleIdentifier(),
        @"phase": phase ?: @"idle",
        @"message": message ?: @"",
        @"recording": @(self.isRecording),
        @"elapsedSeconds": @(elapsedSec),
        @"outputPath": session.outputPath ?: self.lastOutputPath ?: @"",
        @"presentPath": [PTMCMetalHook nameForPresentPath:session.presentPath],
        @"sourceWidth": @(session.sourceWidth),
        @"sourceHeight": @(session.sourceHeight),
        @"outputWidth": @(session.outputWidth),
        @"outputHeight": @(session.outputHeight),
        @"fps": @(cfg.fps),
        @"codec": cfg.codec ?: @"hevc",
        @"bitrateMbps": @(MAX(1L, (long)(cfg.bitrate / 1000000))),
        @"includeMetalHUDInCapture": @(cfg.includeMetalHUDInCapture),
        @"audioFormat": cfg.audioEnabled ? (cfg.audioFormat ?: @"pcm") : @"off",
        @"audioEngine": @"AUHAL",
        @"audioSampleRate": @(audioCap.activeSampleRate),
        @"audioChannels": @(audioCap.activeChannels),
        @"hudMode": [PTMCMetalHUD currentHUDMode],
        @"recordingOverlayMode": [PTMCRecordingHUD sharedHUD].overlayMode,
        @"capturedFrames": @(session.capturedFrames),
        @"encodedVideoFrames": @(session.encodedVideoFrames),
        @"encodedAudioBuffers": @(session.encodedAudioBuffers),
        @"audioUnitsActive": @(audioCap.activeUnitCount),
        @"audioNonZeroBuffers": @(audioCap.nonZeroBuffers),
        @"droppedGPU": @(session.droppedGPU),
        @"droppedResidency": @(session.droppedResidency),
        @"droppedEncoder": @(session.droppedEncoder),
        @"skippedRate": @(session.skippedRate),
        @"unsupportedFormats": @(session.unsupportedFormats),
        @"linearViewFrames": @(session.linearViewFrames),
        @"allocatedBufferCount": @(session.allocatedBufferCount),
        @"allocatedRawBytes": @(session.allocatedRawBytes),
        @"encoderResidencyBuffers": @(session.encoderResidencyBuffers),
        @"pendingWrites": @(session.pendingWrites),
        @"pendingWriteBytes": @(session.pendingWriteBytes),
        @"pendingWritesHighWater": @(session.pendingWritesHighWater),
        @"maxCaptureHookUs": @(atomic_load_explicit(&_maxHookUs, memory_order_relaxed)),
        @"maxPresentCallUs": @(atomic_load_explicit(&_maxPresentCallUs, memory_order_relaxed)),
        @"maxEncoderQueueUs": @(session.maxEncoderQueueUs),
        @"maxVTCallbackUs": @(session.maxVTCallbackUs),
        @"directDisplay": @([PTMCDirectDisplay isEnabled]),
        @"displayDiagnostics": displayDiag ?: @{},
        @"timestamp": @([[NSDate date] timeIntervalSince1970])
    };
}

- (NSDictionary<NSString *, id> *)currentStatusSnapshot {
    __block NSDictionary<NSString *, id> *snapshot = nil;
    dispatch_sync(_controlQueue, ^{
        snapshot = [self buildStatusPayloadWithPhase:self.phase
                                             message:self.statusMessage
                                             session:self->_session];
    });
    return snapshot ?: @{};
}

- (void)publishStatusWithPhase:(NSString *)phase
                       message:(NSString *)message
                       session:(nullable PTMCSession *)session
                     writeDisk:(BOOL)writeDisk {
    self.phase = phase;
    self.statusMessage = message;
    PTMCConfig *cfg = _activeConfig ?: [PTMCConfig loadCurrentConfig];
    NSString *statusPath = cfg.statusFilePath;
    NSDictionary *payload = [self buildStatusPayloadWithPhase:phase message:message session:session];

    [[PTMCRecordingHUD sharedHUD] updateWithStatusPayload:payload];
    if (!writeDisk || statusPath.length == 0) return;

    dispatch_async(_statusQueue, ^{
        NSError *err = nil;
        NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingPrettyPrinted error:&err];
        if (!json || err) return;
        NSString *dir = [statusPath stringByDeletingLastPathComponent];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *tmpPath = [statusPath stringByAppendingString:@".tmp"];
        if ([json writeToFile:tmpPath atomically:NO]) {
            [[NSFileManager defaultManager] removeItemAtPath:statusPath error:nil];
            [[NSFileManager defaultManager] moveItemAtPath:tmpPath toPath:statusPath error:nil];
        }
    });
}

@end
