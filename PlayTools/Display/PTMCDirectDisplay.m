//
//  PTMCDirectDisplay.m
//  PlayTools
//

#import "PTMCDirectDisplay.h"
#import "../MetalCapture/PTMCConfig.h"
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif
#import <objc/runtime.h>
#import <stdatomic.h>

static atomic_bool g_directDisplayEnabled = false;
static atomic_bool g_directDisplayRecording = false;
static IMP g_origLayoutSublayers = NULL;
static IMP g_origSetFramebufferOnly = NULL;
static IMP g_origSetOpaque = NULL;
static IMP g_origSetPresentsWithTransaction = NULL;

static void ptmc_direct_layout_sublayers(id self, SEL _cmd) {
    if (g_origLayoutSublayers) {
        ((void (*)(id, SEL))g_origLayoutSublayers)(self, _cmd);
    }
    if (atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire) &&
        [self isKindOfClass:[CAMetalLayer class]]) {
        [PTMCDirectDisplay applyToLayer:(CAMetalLayer *)self
                               recording:atomic_load_explicit(&g_directDisplayRecording, memory_order_acquire)];
    }
}

static void ptmc_direct_set_framebuffer_only(id self, SEL _cmd, BOOL flag) {
    if (atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire) &&
        !atomic_load_explicit(&g_directDisplayRecording, memory_order_acquire) &&
        [self isKindOfClass:[CAMetalLayer class]]) {
        flag = YES;
    }
    if (g_origSetFramebufferOnly) {
        ((void (*)(id, SEL, BOOL))g_origSetFramebufferOnly)(self, _cmd, flag);
    }
}

static void ptmc_direct_set_opaque(id self, SEL _cmd, BOOL flag) {
    if (atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire) &&
        [self isKindOfClass:[CAMetalLayer class]]) {
        flag = YES;
    }
    if (g_origSetOpaque) {
        ((void (*)(id, SEL, BOOL))g_origSetOpaque)(self, _cmd, flag);
    }
}

static void ptmc_direct_set_presents_with_transaction(id self, SEL _cmd, BOOL flag) {
    if (atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire) &&
        [self isKindOfClass:[CAMetalLayer class]]) {
        flag = NO;
    }
    if (g_origSetPresentsWithTransaction) {
        ((void (*)(id, SEL, BOOL))g_origSetPresentsWithTransaction)(self, _cmd, flag);
    }
}

@implementation PTMCDirectDisplay

+ (void)initializeIfEnabled {
    PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
    BOOL enabled = cfg.directDisplay;
    atomic_store_explicit(&g_directDisplayEnabled, enabled, memory_order_release);
    if (!enabled) return;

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
            [self optimizeWindow:window];
        }];
#endif
    });
}

+ (BOOL)isEnabled {
    return atomic_load_explicit(&g_directDisplayEnabled, memory_order_acquire);
}

+ (void)applyToLayer:(nullable CAMetalLayer *)layer recording:(BOOL)isRecording {
    atomic_store_explicit(&g_directDisplayRecording, isRecording, memory_order_release);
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
    if (!isRecording && !layer.framebufferOnly) {
        layer.framebufferOnly = YES;
    }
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
        }
    }
    for (CALayer *sub in layer.sublayers) {
        [self walkAndOptimizeLayer:sub];
    }
}
#endif

@end
