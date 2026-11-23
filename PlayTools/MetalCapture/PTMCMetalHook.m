//
//  PTMCMetalHook.m
//  PlayTools
//

#import "PTMCMetalHook.h"
#import "PTMCConfig.h"
#import "../MetalHUD/PTMCMetalHUD.h"
#import <QuartzCore/QuartzCore.h>
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif
#import <mach-o/dyld.h>
#import <mach/mach_time.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <stdatomic.h>

enum {
    kPTMCMaxHooks = 512,
    kPTMCTrackTableSize = 32,
    kPTMCCmdBufTableSize = 32
};

typedef enum {
    PTMCHookKindNextDrawable = 0,
    PTMCHookKindRenderEncoder,
    PTMCHookKindCmdBufPresent,
    PTMCHookKindCmdBufPresentAtTime,
    PTMCHookKindCmdBufPresentAfterDuration,
    PTMCHookKindCmdBufCommit,
    PTMCHookKindDrawablePresent,
    PTMCHookKindDrawablePresentAtTime,
    PTMCHookKindDrawablePresentAfterDuration,
} PTMCHookKind;

typedef struct {
    Class cls;
    SEL selector;
    IMP original;
    IMP replacement;
    PTMCHookKind kind;
    BOOL active;
} PTMCHookEntry;

typedef struct {
    uintptr_t texturePtr;
    uintptr_t drawablePtr;
    __unsafe_unretained id<CAMetalDrawable> drawable;
    __unsafe_unretained CAMetalLayer *layer;
    __unsafe_unretained id<MTLCommandQueue> renderQueue;
    BOOL captured;
    uint64_t seq;
} PTMCTrackedDrawable;

typedef struct {
    uintptr_t cmdBufPtr;
    uintptr_t drawablePtr;
    uintptr_t texturePtr;
    __unsafe_unretained id<CAMetalDrawable> drawable;
    __unsafe_unretained CAMetalLayer *layer;
    __unsafe_unretained id<MTLCommandQueue> queue;
    uint64_t seq;
} PTMCCmdBufPresentEntry;

static PTMCMetalHook *__weak g_activeHook = nil;
static atomic_bool g_hooksActive = false;

static PTMCHookEntry g_hooks[kPTMCMaxHooks];
static uint32_t g_hookCount = 0;
static os_unfair_lock g_hookLock = OS_UNFAIR_LOCK_INIT;
static atomic_bool g_imageScanPending = false;
static dispatch_once_t g_dyldRegisterOnce;

static os_unfair_lock g_trackLock = OS_UNFAIR_LOCK_INIT;
static PTMCTrackedDrawable g_trackedDrawables[kPTMCTrackTableSize];
static uint64_t g_trackSeq = 1;

static PTMCCmdBufPresentEntry g_cmdBufPresents[kPTMCCmdBufTableSize];
static uint64_t g_cmdBufSeq = 1;

static __unsafe_unretained id<MTLCommandQueue> g_lastKnownGameQueue = nil;

#if TARGET_OS_IPHONE
static IMP g_spoofMaxFPSOriginal = NULL;
static NSInteger g_spoofMaxFPSValue = 0;
#endif

static _Thread_local unsigned g_presentDepth = 0;
static _Thread_local unsigned g_commitDepth = 0;

static BOOL ptmc_conforms_to_protocol(Class cls, Protocol *proto) {
    if (!cls || !proto) return NO;
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        if (class_conformsToProtocol(c, proto)) return YES;
    }
    return NO;
}

static BOOL ptmc_is_subclass(Class cls, Class baseClass) {
    if (!cls || !baseClass) return NO;
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        if (c == baseClass) return YES;
    }
    return NO;
}

static BOOL ptmc_class_implements_selector(Class cls, SEL selector, Method *methodOut) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (!methods) return NO;
    BOOL found = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == selector) {
            if (methodOut) *methodOut = methods[i];
            found = YES;
            break;
        }
    }
    free(methods);
    return found;
}

static IMP ptmc_make_replacement(PTMCHookKind kind, SEL selector, IMP orig);

static void ptmc_install_hook_locked(Class cls, SEL selector, PTMCHookKind kind) {
    if (!cls || !selector) return;
    Method m = NULL;
    if (!ptmc_class_implements_selector(cls, selector, &m) || !m) return;

    for (uint32_t i = 0; i < g_hookCount; i++) {
        if (g_hooks[i].cls == cls && g_hooks[i].selector == selector) {
            if (!g_hooks[i].active) {
                IMP current = method_getImplementation(m);
                if (current != g_hooks[i].replacement) {
                    g_hooks[i].original = current;
                    g_hooks[i].replacement = ptmc_make_replacement(kind, selector, current);
                    method_setImplementation(m, g_hooks[i].replacement);
                }
                g_hooks[i].active = YES;
            }
            return;
        }
    }
    if (g_hookCount >= kPTMCMaxHooks) return;

    IMP current = method_getImplementation(m);
    IMP replacement = ptmc_make_replacement(kind, selector, current);
    if (!replacement) return;
    IMP prev = method_setImplementation(m, replacement);
    g_hooks[g_hookCount++] = (PTMCHookEntry){ cls, selector, prev, replacement, kind, YES };
}

static void ptmc_install_hook_hierarchy_locked(Class leafClass, SEL selector, PTMCHookKind kind) {
    Class rootClass = [NSObject class];
    for (Class c = leafClass; c && c != rootClass; c = class_getSuperclass(c)) {
        ptmc_install_hook_locked(c, selector, kind);
    }
}

static void ptmc_uninstall_all_hooks(void) {
    os_unfair_lock_lock(&g_hookLock);
    for (uint32_t i = 0; i < g_hookCount; i++) {
        Method m = NULL;
        if (g_hooks[i].active && g_hooks[i].cls && g_hooks[i].original &&
            ptmc_class_implements_selector(g_hooks[i].cls, g_hooks[i].selector, &m) && m) {
            if (method_getImplementation(m) == g_hooks[i].replacement) {
                method_setImplementation(m, g_hooks[i].original);
            }
        }
        g_hooks[i].active = NO;
    }
    os_unfair_lock_unlock(&g_hookLock);

    os_unfair_lock_lock(&g_trackLock);
    memset(g_trackedDrawables, 0, sizeof(g_trackedDrawables));
    memset(g_cmdBufPresents, 0, sizeof(g_cmdBufPresents));
    g_lastKnownGameQueue = nil;
    os_unfair_lock_unlock(&g_trackLock);
}

static void ptmc_track_drawable(id<CAMetalDrawable> drawable, CAMetalLayer *layer) {
    if (!drawable) return;
    id<MTLTexture> tex = drawable.texture;
    if (!tex) return;
    uintptr_t texPtr = (uintptr_t)(__bridge void *)tex;
    uintptr_t drawPtr = (uintptr_t)(__bridge void *)drawable;

    os_unfair_lock_lock(&g_trackLock);
    int victim = 0;
    uint64_t oldest = UINT64_MAX;
    for (int i = 0; i < kPTMCTrackTableSize; i++) {
        if (g_trackedDrawables[i].texturePtr == texPtr ||
            g_trackedDrawables[i].drawablePtr == drawPtr ||
            g_trackedDrawables[i].texturePtr == 0) {
            victim = i;
            break;
        }
        if (g_trackedDrawables[i].seq < oldest) {
            oldest = g_trackedDrawables[i].seq;
            victim = i;
        }
    }
    g_trackedDrawables[victim] = (PTMCTrackedDrawable){
        .texturePtr = texPtr,
        .drawablePtr = drawPtr,
        .drawable = drawable,
        .layer = layer,
        .renderQueue = nil,
        .captured = NO,
        .seq = g_trackSeq++
    };
    os_unfair_lock_unlock(&g_trackLock);
}

static void ptmc_associate_render_texture(id<MTLTexture> tex, id<MTLCommandQueue> queue) {
    if (!tex || !queue) return;
    uintptr_t texPtr = (uintptr_t)(__bridge void *)tex;
    os_unfair_lock_lock(&g_trackLock);
    g_lastKnownGameQueue = queue;
    for (int i = 0; i < kPTMCTrackTableSize; i++) {
        if (g_trackedDrawables[i].texturePtr == texPtr) {
            g_trackedDrawables[i].renderQueue = queue;
            break;
        }
    }
    os_unfair_lock_unlock(&g_trackLock);
}

static void ptmc_record_cmdbuf_present(id<MTLCommandBuffer> cmdBuf, id<CAMetalDrawable> drawable) {
    if (!cmdBuf || !drawable || g_presentDepth > 0) return;
    id<MTLTexture> tex = drawable.texture;
    if (!tex) return;
    uintptr_t cmdPtr = (uintptr_t)(__bridge void *)cmdBuf;
    uintptr_t drawPtr = (uintptr_t)(__bridge void *)drawable;
    uintptr_t texPtr = (uintptr_t)(__bridge void *)tex;
    CAMetalLayer *layer = drawable.layer;
    id<MTLCommandQueue> queue = cmdBuf.commandQueue;

    os_unfair_lock_lock(&g_trackLock);
    for (int i = 0; i < kPTMCTrackTableSize; i++) {
        if (g_trackedDrawables[i].drawablePtr == drawPtr && g_trackedDrawables[i].captured) {
            os_unfair_lock_unlock(&g_trackLock);
            return;
        }
    }
    if (queue) g_lastKnownGameQueue = queue;
    int victim = 0;
    uint64_t oldest = UINT64_MAX;
    for (int i = 0; i < kPTMCCmdBufTableSize; i++) {
        if (g_cmdBufPresents[i].cmdBufPtr == cmdPtr || g_cmdBufPresents[i].cmdBufPtr == 0) {
            victim = i;
            break;
        }
        if (g_cmdBufPresents[i].seq < oldest) {
            oldest = g_cmdBufPresents[i].seq;
            victim = i;
        }
    }
    g_cmdBufPresents[victim] = (PTMCCmdBufPresentEntry){
        .cmdBufPtr = cmdPtr,
        .drawablePtr = drawPtr,
        .texturePtr = texPtr,
        .drawable = drawable,
        .layer = layer,
        .queue = queue,
        .seq = g_cmdBufSeq++
    };
    os_unfair_lock_unlock(&g_trackLock);
}

static BOOL ptmc_pop_cmdbuf_present(id<MTLCommandBuffer> cmdBuf, PTMCCmdBufPresentEntry *outEntry) {
    if (!cmdBuf) return NO;
    uintptr_t cmdPtr = (uintptr_t)(__bridge void *)cmdBuf;
    BOOL found = NO;
    os_unfair_lock_lock(&g_trackLock);
    for (int i = 0; i < kPTMCCmdBufTableSize; i++) {
        if (g_cmdBufPresents[i].cmdBufPtr == cmdPtr) {
            if (outEntry) *outEntry = g_cmdBufPresents[i];
            g_cmdBufPresents[i].cmdBufPtr = 0;
            uintptr_t drawPtr = g_cmdBufPresents[i].drawablePtr;
            for (int j = 0; j < kPTMCTrackTableSize; j++) {
                if (g_trackedDrawables[j].drawablePtr == drawPtr) {
                    g_trackedDrawables[j].captured = YES;
                    break;
                }
            }
            found = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&g_trackLock);
    return found;
}

static BOOL ptmc_claim_drawable_for_present(id<CAMetalDrawable> drawable, id<MTLCommandQueue> *outQueue) {
    if (!drawable) return NO;
    uintptr_t drawPtr = (uintptr_t)(__bridge void *)drawable;
    id<MTLTexture> tex = drawable.texture;
    uintptr_t texPtr = (uintptr_t)(__bridge void *)tex;
    id<MTLCommandQueue> queue = nil;
    BOOL shouldCapture = YES;

    os_unfair_lock_lock(&g_trackLock);
    for (int i = 0; i < kPTMCTrackTableSize; i++) {
        if (g_trackedDrawables[i].drawablePtr == drawPtr ||
            (texPtr && g_trackedDrawables[i].texturePtr == texPtr)) {
            if (g_trackedDrawables[i].captured) {
                shouldCapture = NO;
            } else {
                g_trackedDrawables[i].captured = YES;
                queue = g_trackedDrawables[i].renderQueue;
            }
            break;
        }
    }
    if (shouldCapture && !queue) {
        queue = g_lastKnownGameQueue;
    }
    os_unfair_lock_unlock(&g_trackLock);

    if (outQueue) *outQueue = queue;
    return shouldCapture;
}

// MARK: - Hook Replacements

static void ptmc_schedule_post_present_hud(id<CAMetalDrawable> drawable,
                                           CAMetalLayer *layer,
                                           id<MTLCommandQueue> gameQueue) {
    if (!drawable || !atomic_load_explicit(&g_hooksActive, memory_order_acquire)) return;
    PTMCMetalHook *hook = g_activeHook;
    if (!hook) return;
    [hook prepareLayerIfNeeded:layer];
    if (![drawable respondsToSelector:@selector(addPresentedHandler:)]) return;

    [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
        if (!atomic_load_explicit(&g_hooksActive, memory_order_acquire)) return;
        PTMCMetalHook *activeHook = g_activeHook;
        id<CAMetalDrawable> camDrawable = [presented conformsToProtocol:@protocol(CAMetalDrawable)]
            ? (id<CAMetalDrawable>)presented : nil;
        id<MTLTexture> tex = camDrawable.texture;
        if (!activeHook || !camDrawable || !tex) return;
        uint64_t tick = mach_continuous_time();
        [activeHook.delegate metalHook:activeHook
                captureDrawableTexture:tex
                                 layer:camDrawable.layer
                         commandBuffer:nil
                          commandQueue:gameQueue
                           presentPath:PTMCPresentPathPostPresentHUD
                             tickTicks:tick
                      retainedDrawable:camDrawable];
        [activeHook.delegate metalHook:activeHook
                    didUpdateMaxHookUs:PTMCTicksToNs(mach_continuous_time() - tick) / 1000u];
    }];
}

static void ptmc_capture_on_drawable_present(id<CAMetalDrawable> drawable) {
    if (!drawable || !atomic_load_explicit(&g_hooksActive, memory_order_acquire)) return;
    id<MTLCommandQueue> gameQueue = nil;
    if (!ptmc_claim_drawable_for_present(drawable, &gameQueue)) {
        return; // Already captured inside [MTLCommandBuffer commit].
    }

    PTMCMetalHook *hook = g_activeHook;
    id<MTLTexture> tex = drawable.texture;
    if (!hook || !tex) return;

    CAMetalLayer *layer = drawable.layer;
    if (hook.includeMetalHUDInCapture) {
        ptmc_schedule_post_present_hud(drawable, layer, gameQueue);
        return;
    }

    uint64_t tick = mach_continuous_time();
    [hook prepareLayerIfNeeded:layer];
    PTMCPresentPath path = gameQueue ? PTMCPresentPathSameQueueDrawable : PTMCPresentPathFallbackDrawable;
    [hook.delegate metalHook:hook
      captureDrawableTexture:tex
                       layer:layer
               commandBuffer:nil
                commandQueue:gameQueue
                 presentPath:path
                   tickTicks:tick
            retainedDrawable:nil];
    [hook.delegate metalHook:hook
        didUpdateMaxHookUs:PTMCTicksToNs(mach_continuous_time() - tick) / 1000u];
}

static void ptmc_record_present_timing(BOOL outermost, uint64_t start) {
    if (!outermost) return;
    PTMCMetalHook *hook = g_activeHook;
    if (hook) {
        [hook.delegate metalHook:hook
         didUpdateMaxPresentCallUs:PTMCTicksToNs(mach_continuous_time() - start) / 1000u];
    }
}

static IMP ptmc_make_replacement(PTMCHookKind kind, SEL selector, IMP orig) {
    switch (kind) {
    case PTMCHookKindNextDrawable:
        return imp_implementationWithBlock(^id<CAMetalDrawable>(id selfObj) {
            CAMetalLayer *layer = (CAMetalLayer *)selfObj;
            if (atomic_load_explicit(&g_hooksActive, memory_order_acquire)) {
                if (layer.maximumDrawableCount < 3) {
                    layer.maximumDrawableCount = 3;
                }
                PTMCMetalHook *hook = g_activeHook;
                if (hook) [hook prepareLayerIfNeeded:layer];
            }
            id<CAMetalDrawable> drawable = orig
                ? ((id<CAMetalDrawable> (*)(id, SEL))orig)(selfObj, selector) : nil;
            if (drawable && atomic_load_explicit(&g_hooksActive, memory_order_acquire)) {
                ptmc_track_drawable(drawable, layer);
            }
            return drawable;
        });

    case PTMCHookKindRenderEncoder:
        return imp_implementationWithBlock(
            ^id<MTLRenderCommandEncoder>(id selfObj, MTLRenderPassDescriptor *descriptor) {
                if (atomic_load_explicit(&g_hooksActive, memory_order_acquire) && descriptor) {
                    id<MTLCommandBuffer> cmdBuf = (id<MTLCommandBuffer>)selfObj;
                    id<MTLTexture> colorTex = descriptor.colorAttachments[0].texture;
                    if (colorTex && cmdBuf.commandQueue) {
                        ptmc_associate_render_texture(colorTex, cmdBuf.commandQueue);
                    }
                }
                return orig
                    ? ((id<MTLRenderCommandEncoder> (*)(id, SEL, MTLRenderPassDescriptor *))orig)(
                          selfObj, selector, descriptor)
                    : nil;
            });

    case PTMCHookKindCmdBufPresent:
        return imp_implementationWithBlock(^void(id selfObj, id<CAMetalDrawable> drawable) {
            if (atomic_load_explicit(&g_hooksActive, memory_order_acquire) && drawable) {
                ptmc_record_cmdbuf_present((id<MTLCommandBuffer>)selfObj, drawable);
            }
            if (orig) ((void (*)(id, SEL, id<CAMetalDrawable>))orig)(selfObj, selector, drawable);
        });

    case PTMCHookKindCmdBufPresentAtTime:
        return imp_implementationWithBlock(^void(id selfObj, id<CAMetalDrawable> drawable, CFTimeInterval time) {
            if (atomic_load_explicit(&g_hooksActive, memory_order_acquire) && drawable) {
                ptmc_record_cmdbuf_present((id<MTLCommandBuffer>)selfObj, drawable);
            }
            if (orig) ((void (*)(id, SEL, id<CAMetalDrawable>, CFTimeInterval))orig)(selfObj, selector, drawable, time);
        });

    case PTMCHookKindCmdBufPresentAfterDuration:
        return imp_implementationWithBlock(
            ^void(id selfObj, id<CAMetalDrawable> drawable, CFTimeInterval duration) {
                if (atomic_load_explicit(&g_hooksActive, memory_order_acquire) && drawable) {
                    ptmc_record_cmdbuf_present((id<MTLCommandBuffer>)selfObj, drawable);
                }
                if (orig) {
                    ((void (*)(id, SEL, id<CAMetalDrawable>, CFTimeInterval))orig)(
                        selfObj, selector, drawable, duration);
                }
            });

    case PTMCHookKindCmdBufCommit:
        return imp_implementationWithBlock(^void(id selfObj) {
            BOOL outermost = g_commitDepth++ == 0;
            if (outermost && atomic_load_explicit(&g_hooksActive, memory_order_acquire)) {
                id<MTLCommandBuffer> cmdBuf = (id<MTLCommandBuffer>)selfObj;
                PTMCCmdBufPresentEntry entry = {0};
                if (ptmc_pop_cmdbuf_present(cmdBuf, &entry)) {
                    PTMCMetalHook *hook = g_activeHook;
                    id<CAMetalDrawable> drawable = entry.drawable;
                    id<MTLTexture> tex = (__bridge id<MTLTexture>)(void *)entry.texturePtr;
                    if (hook && hook.includeMetalHUDInCapture && drawable) {
                        ptmc_schedule_post_present_hud(drawable, entry.layer, entry.queue);
                    } else if (hook && tex) {
                        uint64_t tick = mach_continuous_time();
                        [hook prepareLayerIfNeeded:entry.layer];
                        // Primary anti-stutter path: encode directly on the game's open command buffer before commit.
                        [hook.delegate metalHook:hook
                          captureDrawableTexture:tex
                                           layer:entry.layer
                                   commandBuffer:cmdBuf
                                    commandQueue:entry.queue
                                     presentPath:PTMCPresentPathSameCommandBuffer
                                       tickTicks:tick
                                retainedDrawable:nil];
                        [hook.delegate metalHook:hook
                            didUpdateMaxHookUs:PTMCTicksToNs(mach_continuous_time() - tick) / 1000u];
                    }
                }
            }
            uint64_t start = mach_continuous_time();
            if (orig) ((void (*)(id, SEL))orig)(selfObj, selector);
            ptmc_record_present_timing(outermost, start);
            g_commitDepth--;
        });

    case PTMCHookKindDrawablePresent:
        return imp_implementationWithBlock(^void(id selfObj) {
            BOOL outermost = g_presentDepth++ == 0;
            if (outermost) ptmc_capture_on_drawable_present((id<CAMetalDrawable>)selfObj);
            uint64_t start = mach_continuous_time();
            if (orig) ((void (*)(id, SEL))orig)(selfObj, selector);
            ptmc_record_present_timing(outermost, start);
            g_presentDepth--;
        });

    case PTMCHookKindDrawablePresentAtTime:
        return imp_implementationWithBlock(^void(id selfObj, CFTimeInterval time) {
            BOOL outermost = g_presentDepth++ == 0;
            if (outermost) ptmc_capture_on_drawable_present((id<CAMetalDrawable>)selfObj);
            uint64_t start = mach_continuous_time();
            if (orig) ((void (*)(id, SEL, CFTimeInterval))orig)(selfObj, selector, time);
            ptmc_record_present_timing(outermost, start);
            g_presentDepth--;
        });

    case PTMCHookKindDrawablePresentAfterDuration:
        return imp_implementationWithBlock(^void(id selfObj, CFTimeInterval duration) {
            BOOL outermost = g_presentDepth++ == 0;
            if (outermost) ptmc_capture_on_drawable_present((id<CAMetalDrawable>)selfObj);
            uint64_t start = mach_continuous_time();
            if (orig) ((void (*)(id, SEL, CFTimeInterval))orig)(selfObj, selector, duration);
            ptmc_record_present_timing(outermost, start);
            g_presentDepth--;
        });
    }
    return NULL;
}

#if TARGET_OS_IPHONE
static NSInteger ptmc_spoofed_max_fps(id self, SEL _cmd) {
    if (g_spoofMaxFPSValue > 0) return g_spoofMaxFPSValue;
    return g_spoofMaxFPSOriginal ? ((NSInteger (*)(id, SEL))g_spoofMaxFPSOriginal)(self, _cmd) : 60;
}
#endif

static void ptmc_dyld_image_added(const struct mach_header *mh, intptr_t vmaddr_slide) {
    (void)mh;
    (void)vmaddr_slide;
    if (!atomic_load_explicit(&g_hooksActive, memory_order_acquire)) return;
    bool expected = false;
    if (!atomic_compare_exchange_strong_explicit(&g_imageScanPending, &expected, true,
                                                memory_order_acq_rel, memory_order_relaxed)) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        atomic_store_explicit(&g_imageScanPending, false, memory_order_release);
        if (atomic_load_explicit(&g_hooksActive, memory_order_acquire)) {
            [g_activeHook discoverRuntimeClasses];
        }
    });
}

// MARK: - Helpers for Layer State

static CGColorSpaceRef ptmc_srgb_colorspace(void) {
    static CGColorSpaceRef sRGB = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    });
    return sRGB;
}

static NSString *ptmc_colorspace_name(CGColorSpaceRef cs) {
    if (!cs) return @"default";
    CFStringRef name = CGColorSpaceGetName(cs);
    return name ? (__bridge NSString *)name : @"custom";
}

static BOOL ptmc_read_bool_prop(id obj, SEL getter, BOOL *outVal) {
    if (!obj || ![obj respondsToSelector:getter]) return NO;
    BOOL val = ((BOOL (*)(id, SEL))objc_msgSend)(obj, getter);
    if (outVal) *outVal = val;
    return YES;
}

static void ptmc_write_bool_prop(id obj, SEL setter, BOOL val) {
    if (!obj || ![obj respondsToSelector:setter]) return;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(obj, setter, val);
}

// MARK: - PTMCMetalHook Implementation

@interface PTMCMetalHook () {
    uintptr_t _captureLayerAddr;
    BOOL _originalFramebufferOnly;
    NSUInteger _originalMaxDrawableCount;
    BOOL _hasOriginalDisplaySync;
    BOOL _originalDisplaySync;
    BOOL _modifiedDisplaySync;
    BOOL _hasOriginalEDR;
    BOOL _originalEDR;
    BOOL _modifiedEDR;
    CGColorSpaceRef _originalColorSpace;
    BOOL _modifiedColorSpace;
    BOOL _hasDeveloperHUDProperties;
    BOOL _hudPolicyApplied;
    NSDictionary *_originalHUDProperties;
}
@property (nonatomic, strong, nullable, readwrite) CAMetalLayer *captureLayer;
@property (nonatomic, copy, nullable, readwrite) NSString *colorSpaceName;
@property (nonatomic, assign, readwrite) PTMCPresentPath activePresentPath;
@property (nonatomic, assign, readwrite) BOOL metalHUDSuppressed;
@end

@implementation PTMCMetalHook

+ (NSString *)nameForPresentPath:(PTMCPresentPath)path {
    switch (path) {
        case PTMCPresentPathSameCommandBuffer: return @"same_command_buffer";
        case PTMCPresentPathSameQueueDrawable: return @"same_queue_drawable";
        case PTMCPresentPathFallbackDrawable:  return @"fallback_drawable";
        case PTMCPresentPathPostPresentHUD:    return @"post_present_hud";
        default: return @"none";
    }
}

- (void)installHooks {
    g_activeHook = self;
    dispatch_once(&g_dyldRegisterOnce, ^{
        _dyld_register_func_for_add_image(ptmc_dyld_image_added);
    });
    atomic_store_explicit(&g_hooksActive, true, memory_order_release);
    [self discoverRuntimeClasses];
    [self updateSpoofMaxFPS:self.spoofMaxFPS];
}

- (void)uninstallHooks {
    atomic_store_explicit(&g_hooksActive, false, memory_order_release);
    [self restoreLayerState];
    [self updateSpoofMaxFPS:0];
    ptmc_uninstall_all_hooks();
    if (g_activeHook == self) {
        g_activeHook = nil;
    }
}

- (void)discoverRuntimeClasses {
    if (!atomic_load_explicit(&g_hooksActive, memory_order_acquire)) return;

    int initialCount = objc_getClassList(NULL, 0);
    if (initialCount <= 0) return;
    int capacity = initialCount + 128;
    Class *classes = (Class *)calloc((size_t)capacity, sizeof(Class));
    if (!classes) return;
    int actual = objc_getClassList(classes, capacity);
    int limit = MIN(actual, capacity);

    Protocol *cmdProto = @protocol(MTLCommandBuffer);
    Protocol *drawProto = @protocol(CAMetalDrawable);
    Class metalLayerClass = [CAMetalLayer class];

    os_unfair_lock_lock(&g_hookLock);
    for (int i = 0; i < limit; i++) {
        Class cls = classes[i];
        if (!cls) continue;
        if (metalLayerClass && ptmc_is_subclass(cls, metalLayerClass)) {
            ptmc_install_hook_hierarchy_locked(cls, @selector(nextDrawable), PTMCHookKindNextDrawable);
        }
        if (cmdProto && ptmc_conforms_to_protocol(cls, cmdProto)) {
            ptmc_install_hook_hierarchy_locked(cls, @selector(renderCommandEncoderWithDescriptor:),
                                               PTMCHookKindRenderEncoder);
            ptmc_install_hook_hierarchy_locked(cls, @selector(presentDrawable:), PTMCHookKindCmdBufPresent);
            ptmc_install_hook_hierarchy_locked(cls, @selector(presentDrawable:atTime:),
                                               PTMCHookKindCmdBufPresentAtTime);
            ptmc_install_hook_hierarchy_locked(cls, @selector(presentDrawable:afterMinimumDuration:),
                                               PTMCHookKindCmdBufPresentAfterDuration);
            ptmc_install_hook_hierarchy_locked(cls, @selector(commit), PTMCHookKindCmdBufCommit);
        }
        if (drawProto && ptmc_conforms_to_protocol(cls, drawProto)) {
            ptmc_install_hook_hierarchy_locked(cls, @selector(present), PTMCHookKindDrawablePresent);
            ptmc_install_hook_hierarchy_locked(cls, @selector(presentAtTime:), PTMCHookKindDrawablePresentAtTime);
            ptmc_install_hook_hierarchy_locked(cls, @selector(presentAfterMinimumDuration:),
                                               PTMCHookKindDrawablePresentAfterDuration);
        }
    }
    os_unfair_lock_unlock(&g_hookLock);
    free(classes);
}

- (void)prepareLayerIfNeeded:(nullable CAMetalLayer *)layer {
    if (!layer) return;
    uintptr_t addr = (uintptr_t)(__bridge void *)layer;
    BOOL sameLayer = (_captureLayerAddr == addr);

    SEL syncGetter = NSSelectorFromString(@"displaySyncEnabled");
    SEL syncSetter = NSSelectorFromString(@"setDisplaySyncEnabled:");
    SEL edrGetter = NSSelectorFromString(@"wantsExtendedDynamicRangeContent");
    SEL edrSetter = NSSelectorFromString(@"setWantsExtendedDynamicRangeContent:");

    if (!sameLayer) {
        if (self.captureLayer) {
            [self restoreLayerState];
        }
        _captureLayerAddr = addr;
        self.captureLayer = layer;
        _originalFramebufferOnly = layer.framebufferOnly;
        _originalMaxDrawableCount = layer.maximumDrawableCount;
        _hasOriginalDisplaySync = ptmc_read_bool_prop(layer, syncGetter, &_originalDisplaySync);
        _modifiedDisplaySync = NO;
        _hasOriginalEDR = ptmc_read_bool_prop(layer, edrGetter, &_originalEDR);
        _modifiedEDR = NO;
        CGColorSpaceRef origCS = layer.colorspace;
        _originalColorSpace = origCS ? CGColorSpaceRetain(origCS) : NULL;
        _modifiedColorSpace = NO;
        _originalHUDProperties = [PTMCMetalHUD capturePropertiesForLayer:layer
                                                               supported:&_hasDeveloperHUDProperties];
        _hudPolicyApplied = NO;
        _metalHUDSuppressed = NO;
    }

    if (layer.maximumDrawableCount < 3) {
        layer.maximumDrawableCount = 3;
    }
    if (layer.framebufferOnly) {
        layer.framebufferOnly = NO;
    }
    if (_hasOriginalDisplaySync) {
        BOOL desiredSync = self.disableDisplaySync ? NO : _originalDisplaySync;
        BOOL curSync = _originalDisplaySync;
        ptmc_read_bool_prop(layer, syncGetter, &curSync);
        if (curSync != desiredSync) {
            ptmc_write_bool_prop(layer, syncSetter, desiredSync);
            _modifiedDisplaySync = YES;
        }
    }
    if (self.forceSDRDisplay) {
        if (_hasOriginalEDR) {
            BOOL curEDR = NO;
            ptmc_read_bool_prop(layer, edrGetter, &curEDR);
            if (curEDR) {
                ptmc_write_bool_prop(layer, edrSetter, NO);
                _modifiedEDR = YES;
            }
        }
        CGColorSpaceRef sRGB = ptmc_srgb_colorspace();
        CGColorSpaceRef cur = layer.colorspace;
        if (sRGB && (!cur || !CFEqual(cur, sRGB))) {
            layer.colorspace = sRGB;
            _modifiedColorSpace = YES;
        }
    }
    // Apply Metal HUD capture policy ONCE per session/layer to prevent per-frame HUD overlay flicker.
    if (_hasDeveloperHUDProperties && !_hudPolicyApplied) {
        _hudPolicyApplied = YES;
        if (!self.includeMetalHUDInCapture) {
            [PTMCMetalHUD applyCapturePolicyToLayer:layer
                                         includeHUD:NO
                                 originalProperties:_originalHUDProperties];
            _metalHUDSuppressed = YES;
        } else {
            _metalHUDSuppressed = NO;
        }
    }
    self.colorSpaceName = ptmc_colorspace_name(layer.colorspace);
}

- (void)restoreLayerState {
    CAMetalLayer *layer = self.captureLayer;
    BOOL restoreSync = _modifiedDisplaySync && _hasOriginalDisplaySync;
    BOOL origSync = _originalDisplaySync;
    BOOL restoreEDR = _modifiedEDR && _hasOriginalEDR;
    BOOL origEDR = _originalEDR;
    BOOL restoreCS = _modifiedColorSpace && (_originalColorSpace != NULL);
    CGColorSpaceRef origCS = restoreCS ? CGColorSpaceRetain(_originalColorSpace) : NULL;
    BOOL restoreHUD = (_hasDeveloperHUDProperties && _metalHUDSuppressed);
    NSDictionary *origHUD = _originalHUDProperties;

    if (_originalColorSpace) {
        CGColorSpaceRelease(_originalColorSpace);
        _originalColorSpace = NULL;
    }
    self.captureLayer = nil;
    _captureLayerAddr = 0;
    _hasOriginalDisplaySync = NO;
    _modifiedDisplaySync = NO;
    _hasOriginalEDR = NO;
    _modifiedEDR = NO;
    _modifiedColorSpace = NO;
    _hasDeveloperHUDProperties = NO;
    _hudPolicyApplied = NO;
    _originalHUDProperties = nil;
    _metalHUDSuppressed = NO;

    // Keep framebufferOnly = NO and maximumDrawableCount >= 3 to avoid swapchain reallocation blackouts.
    // Restore only properties actually modified during capture, on main queue without implicit CA animations.
    if (layer && (restoreSync || restoreEDR || restoreCS || restoreHUD)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            if (restoreSync) {
                ptmc_write_bool_prop(layer, NSSelectorFromString(@"setDisplaySyncEnabled:"), origSync);
            }
            if (restoreEDR) {
                ptmc_write_bool_prop(layer, NSSelectorFromString(@"setWantsExtendedDynamicRangeContent:"), origEDR);
            }
            if (restoreCS && origCS) {
                layer.colorspace = origCS;
            }
            if (restoreHUD) {
                [PTMCMetalHUD restorePropertiesOnLayer:layer originalProperties:origHUD];
            }
            [CATransaction commit];
            if (origCS) {
                CGColorSpaceRelease(origCS);
            }
        });
    } else if (origCS) {
        CGColorSpaceRelease(origCS);
    }
}

- (void)updateSpoofMaxFPS:(NSInteger)fps {
#if TARGET_OS_IPHONE
    g_spoofMaxFPSValue = MAX(0, fps);
    SEL sel = @selector(maximumFramesPerSecond);
    Class cls = [UIScreen class];
    if (g_spoofMaxFPSValue > 0 && !g_spoofMaxFPSOriginal) {
        Method m = class_getInstanceMethod(cls, sel);
        if (m) g_spoofMaxFPSOriginal = method_setImplementation(m, (IMP)ptmc_spoofed_max_fps);
    } else if (g_spoofMaxFPSValue == 0 && g_spoofMaxFPSOriginal) {
        Method m = class_getInstanceMethod(cls, sel);
        if (m) method_setImplementation(m, g_spoofMaxFPSOriginal);
        g_spoofMaxFPSOriginal = NULL;
    }
#else
    (void)fps;
#endif
}

- (void)dealloc {
    [self uninstallHooks];
}

@end
