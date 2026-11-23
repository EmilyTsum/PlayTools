//
//  PTMCDirectDisplay.m
//  PlayTools
//

#import "PTMCDirectDisplay.h"
#import "../MetalCapture/PTMCConfig.h"
#import "../MetalHUD/PTMCRecordingHUD.h"
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif
#import <objc/runtime.h>
#import <os/lock.h>
#import <stdatomic.h>

static atomic_bool g_directDisplayEnabled = false;
static atomic_bool g_directDisplayRecording = false;
static os_unfair_lock g_directLock = OS_UNFAIR_LOCK_INIT;
__weak static CAMetalLayer *g_primaryLayer = nil;
static PTMCWindowDiagnosticsProvider g_windowDiagProvider = nil;
static NSDictionary<NSString *, id> *g_cachedWindowDiag = nil;

static IMP g_origLayoutSublayers = NULL;
static IMP g_origSetFramebufferOnly = NULL;
static IMP g_origSetOpaque = NULL;
static IMP g_origSetPresentsWithTransaction = NULL;

@interface PTMCDirectDisplay ()
+ (void)installHooksIfNeeded;
+ (void)refreshCachedWindowDiagnosticsOnMain;
#if TARGET_OS_IPHONE
+ (void)optimizeWindow:(nullable UIWindow *)window;
+ (void)walkAndOptimizeLayer:(CALayer *)layer;
#endif
@end

static void ptmc_direct_record_layer(CAMetalLayer *layer) {
    if (!layer) return;
    os_unfair_lock_lock(&g_directLock);
    g_primaryLayer = layer;
    os_unfair_lock_unlock(&g_directLock);
}

static void ptmc_direct_layout_sublayers(id self, SEL _cmd) {
    if (g_origLayoutSublayers) {
        ((void (*)(id, SEL))g_origLayoutSublayers)(self, _cmd);
    }
    if ([self isKindOfClass:[CAMetalLayer class]]) {
        ptmc_direct_record_layer((CAMetalLayer *)self);
        if (atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire)) {
            [PTMCDirectDisplay applyToLayer:(CAMetalLayer *)self
                                   recording:atomic_load_explicit(&g_directDisplayRecording, memory_order_acquire)];
        }
    }
}

static void ptmc_direct_set_framebuffer_only(id self, SEL _cmd, BOOL flag) {
    if ([self isKindOfClass:[CAMetalLayer class]]) {
        ptmc_direct_record_layer((CAMetalLayer *)self);
        if (atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire) &&
            !atomic_load_explicit(&g_directDisplayRecording, memory_order_acquire)) {
            flag = YES;
        }
    }
    if (g_origSetFramebufferOnly) {
        ((void (*)(id, SEL, BOOL))g_origSetFramebufferOnly)(self, _cmd, flag);
    }
}

static void ptmc_direct_set_opaque(id self, SEL _cmd, BOOL flag) {
    if ([self isKindOfClass:[CAMetalLayer class]]) {
        ptmc_direct_record_layer((CAMetalLayer *)self);
        if (atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire)) {
            flag = YES;
        }
    }
    if (g_origSetOpaque) {
        ((void (*)(id, SEL, BOOL))g_origSetOpaque)(self, _cmd, flag);
    }
}

static void ptmc_direct_set_presents_with_transaction(id self, SEL _cmd, BOOL flag) {
    if ([self isKindOfClass:[CAMetalLayer class]]) {
        ptmc_direct_record_layer((CAMetalLayer *)self);
        if (atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire)) {
            flag = NO;
        }
    }
    if (g_origSetPresentsWithTransaction) {
        ((void (*)(id, SEL, BOOL))g_origSetPresentsWithTransaction)(self, _cmd, flag);
    }
}

@implementation PTMCDirectDisplay

+ (void)installHooksIfNeeded {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = [CAMetalLayer class];
        Method mLayout = class_getInstanceMethod(cls, @selector(layoutSublayers));
        if (mLayout) {
            g_origLayoutSublayers = method_setImplementation(mLayout, (IMP)ptmc_direct_layout_sublayers);
        }
        Method mFbo = class_getInstanceMethod(cls, @selector(setFramebufferOnly:));
        if (mFbo) {
            g_origSetFramebufferOnly = method_setImplementation(mFbo, (IMP)ptmc_direct_set_framebuffer_only);
        }
        Method mOpaque = class_getInstanceMethod(cls, @selector(setOpaque:));
        if (mOpaque) {
            g_origSetOpaque = method_setImplementation(mOpaque, (IMP)ptmc_direct_set_opaque);
        }
        Method mTxn = class_getInstanceMethod(cls, @selector(setPresentsWithTransaction:));
        if (mTxn) {
            g_origSetPresentsWithTransaction = method_setImplementation(
                mTxn, (IMP)ptmc_direct_set_presents_with_transaction);
        }
#if TARGET_OS_IPHONE
        [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeKeyNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            UIWindow *window = [note.object isKindOfClass:[UIWindow class]] ? (UIWindow *)note.object : nil;
            [self refreshCachedWindowDiagnosticsOnMain];
            if (atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire)) {
                [self optimizeWindow:window];
            }
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            (void)note;
            [self optimizeAllWindows];
        }];
#endif
    });
}

+ (void)initializeIfEnabled {
    PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
    BOOL enabled = cfg.directDisplay;
    atomic_store_explicit(&g_directDisplayEnabled, enabled, memory_order_release);
    if (enabled) {
        [self installHooksIfNeeded];
    }
}

+ (void)reloadFromConfig {
    PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
    BOOL enabled = cfg.directDisplay;
    atomic_store_explicit(&g_directDisplayEnabled, enabled, memory_order_release);
    if (enabled) {
        [self installHooksIfNeeded];
        [self optimizeAllWindows];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshCachedWindowDiagnosticsOnMain];
        });
    }
}

+ (BOOL)isEnabled {
    return atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire);
}

+ (void)setWindowDiagnosticsProvider:(nullable PTMCWindowDiagnosticsProvider)provider {
    os_unfair_lock_lock(&g_directLock);
    g_windowDiagProvider = [provider copy];
    os_unfair_lock_unlock(&g_directLock);
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshCachedWindowDiagnosticsOnMain];
    });
}

+ (void)refreshCachedWindowDiagnosticsOnMain {
    PTMCWindowDiagnosticsProvider provider = nil;
    os_unfair_lock_lock(&g_directLock);
    provider = g_windowDiagProvider;
    os_unfair_lock_unlock(&g_directLock);
    if (!provider) return;

    NSDictionary<NSString *, id> *snapshot = provider();
    if ([snapshot isKindOfClass:[NSDictionary class]]) {
        os_unfair_lock_lock(&g_directLock);
        g_cachedWindowDiag = [snapshot copy];
        os_unfair_lock_unlock(&g_directLock);
    }
}

+ (void)applyToLayer:(nullable CAMetalLayer *)layer recording:(BOOL)isRecording {
    atomic_store_explicit(&g_directDisplayRecording, isRecording, memory_order_release);
    if (layer) {
        ptmc_direct_record_layer(layer);
    }
    if (!layer || !atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire)) return;

    if (!layer.opaque) {
        layer.opaque = YES;
    }
    if (layer.presentsWithTransaction) {
        layer.presentsWithTransaction = NO;
    }
    if (layer.cornerRadius != 0.0) {
        layer.cornerRadius = 0.0;
    }
    if (layer.masksToBounds) {
        layer.masksToBounds = NO;
    }
    if (layer.shadowOpacity != 0.0f) {
        layer.shadowOpacity = 0.0f;
    }
    if (layer.opacity < 1.0f) {
        layer.opacity = 1.0f;
    }
    if (!isRecording && !layer.framebufferOnly) {
        layer.framebufferOnly = YES;
    }
}

+ (void)optimizeAllWindows {
#if TARGET_OS_IPHONE
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshCachedWindowDiagnosticsOnMain];
        if (!atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire)) return;
        for (UIWindowScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *win in scene.windows) {
                if (!win.hidden) {
                    [self optimizeWindow:win];
                }
            }
        }
    });
#else
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshCachedWindowDiagnosticsOnMain];
    });
#endif
}

+ (NSDictionary<NSString *, id> *)currentDiagnostics {
    BOOL enabled = atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire);
    BOOL recording = atomic_load_explicit(&g_directDisplayRecording, memory_order_acquire);
    BOOL hudAttached = [PTMCRecordingHUD sharedHUD].isAttachedToWindow;

    CAMetalLayer *layer = nil;
    NSDictionary<NSString *, id> *winDiag = nil;
    os_unfair_lock_lock(&g_directLock);
    layer = g_primaryLayer;
    winDiag = g_cachedWindowDiag;
    os_unfair_lock_unlock(&g_directLock);

    BOOL fbo = layer ? layer.framebufferOnly : NO;
    BOOL opaque = layer ? layer.opaque : NO;
    BOOL txn = layer ? layer.presentsWithTransaction : NO;

    NSString *winMode = [winDiag[@"windowMode"] isKindOfClass:[NSString class]]
        ? winDiag[@"windowMode"]
        : @"windowed";
    BOOL coversScreen = [winDiag[@"windowCoversScreen"] boolValue];
    BOOL isScaled = [winDiag[@"isScaledDisplay"] boolValue];
    NSInteger safeTop = [winDiag[@"safeAreaTop"] integerValue];
    BOOL inFullscreen = [winMode isEqualToString:@"borderless_fs"] || [winMode isEqualToString:@"space_fs"];

    NSString *blocker = @"Direct Ready";
    if (!enabled) {
        blocker = @"Disabled";
    } else if (recording || (layer && !fbo)) {
        blocker = @"Rec (FBO=NO)";
    } else if (hudAttached) {
        blocker = @"HUD Overlay";
    } else if (!inFullscreen) {
        blocker = @"Windowed";
    } else if (!coversScreen || isScaled || ([winMode isEqualToString:@"space_fs"] && safeTop > 0)) {
        blocker = @"Notch/Scaled";
    }

    NSMutableDictionary<NSString *, id> *result = [NSMutableDictionary dictionaryWithDictionary:@{
        @"enabled": @(enabled),
        @"recording": @(recording),
        @"framebufferOnly": @(fbo),
        @"opaque": @(opaque),
        @"presentsWithTransaction": @(txn),
        @"hudOverlayAttached": @(hudAttached),
        @"blocker": blocker,
        @"windowMode": winMode,
        @"windowCoversScreen": @(coversScreen),
        @"isScaledDisplay": @(isScaled),
        @"safeAreaTop": @(safeTop)
    }];
    if (winDiag) {
        for (NSString *k in @[@"windowWidth", @"windowHeight", @"screenWidth", @"screenHeight",
                              @"hasShadow", @"isOpaque", @"backingScaleFactor"]) {
            if (winDiag[k]) result[k] = winDiag[k];
        }
    }
    return [result copy];
}

#if TARGET_OS_IPHONE
+ (void)optimizeWindow:(nullable UIWindow *)window {
    if (!window) return;
    if (!window.opaque) {
        window.opaque = YES;
    }
    window.backgroundColor = [UIColor blackColor];
    [self walkAndOptimizeLayer:window.layer];
}

+ (void)walkAndOptimizeLayer:(CALayer *)layer {
    if (!layer) return;
    if ([layer isKindOfClass:[CAMetalLayer class]]) {
        [self applyToLayer:(CAMetalLayer *)layer
                  recording:atomic_load_explicit(&g_directDisplayRecording, memory_order_acquire)];
        for (CALayer *anc = layer.superlayer; anc; anc = anc.superlayer) {
            if (!anc.opaque) anc.opaque = YES;
            if (anc.cornerRadius != 0.0) anc.cornerRadius = 0.0;
            if (anc.masksToBounds) anc.masksToBounds = NO;
            if (anc.shadowOpacity != 0.0f) anc.shadowOpacity = 0.0f;
            if (anc.opacity < 1.0f) anc.opacity = 1.0f;
            if (anc.allowsGroupOpacity) anc.allowsGroupOpacity = NO;
        }
    }
    for (CALayer *sub in layer.sublayers) {
        [self walkAndOptimizeLayer:sub];
    }
}
#endif

@end
