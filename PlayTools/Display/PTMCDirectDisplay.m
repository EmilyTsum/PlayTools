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

@implementation PTMCDirectDisplay

+ (void)initializeIfEnabled {
    PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
    BOOL enabled = cfg.directDisplay;
    atomic_store_explicit(&g_directDisplayEnabled, enabled, memory_order_release);
    if (!enabled) return;

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method m = class_getInstanceMethod([CAMetalLayer class], @selector(layoutSublayers));
        if (m) {
            g_origLayoutSublayers = method_setImplementation(m, (IMP)ptmc_direct_layout_sublayers);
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
    [self walkAndOptimizeLayer:window.layer];
}

+ (void)walkAndOptimizeLayer:(CALayer *)layer {
    if (!layer) return;
    if ([layer isKindOfClass:[CAMetalLayer class]]) {
        [self applyToLayer:(CAMetalLayer *)layer
                  recording:atomic_load_explicit(&g_directDisplayRecording, memory_order_acquire)];
    }
    for (CALayer *sub in layer.sublayers) {
        [self walkAndOptimizeLayer:sub];
    }
}
#endif

@end
