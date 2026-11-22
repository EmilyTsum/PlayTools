//
//  PTMCMetalHUD.m
//  PlayTools
//

#import "PTMCMetalHUD.h"
#import "../MetalCapture/PTMCConfig.h"
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif
#import <objc/message.h>
#import <stdlib.h>

NSString *const kPTMCHUDElementsStandard = @"device,layersize,fps,gputime,memory,thermal";
NSString *const kPTMCHUDElementsDetailed =
    @"device,layersize,layerscale,memory,fps,fpsgraph,frameinterval,frameintervalgraph,"
    @"frameintervalhistogram,presentdelay,gputime,gputimeline,metalcpu,shaders,thermal,"
    @"framenumber,disk,toplabeledcommandbuffers,toplabeledencoders";

static NSString *g_currentHUDMode = @"off";

@implementation PTMCMetalHUD

+ (NSString *)elementsForMode:(NSString *)mode customElements:(nullable NSString *)customElements {
    NSString *norm = mode.lowercaseString ?: @"off";
    if ([norm isEqualToString:@"standard"]) return kPTMCHUDElementsStandard;
    if ([norm isEqualToString:@"detailed"]) return kPTMCHUDElementsDetailed;
    if ([norm isEqualToString:@"custom"]) {
        NSString *trimmed = [customElements stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        return trimmed.length > 0 ? trimmed : kPTMCHUDElementsDetailed;
    }
    return @"";
}

+ (void)bootstrapEarlyEnvironment {
    PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
    NSString *mode = cfg.hudMode.lowercaseString ?: @"off";

    const char *envEnabled = getenv("MTL_HUD_ENABLED");
    if ([mode isEqualToString:@"off"] && envEnabled && strcmp(envEnabled, "1") == 0) {
        const char *envElems = getenv("MTL_HUD_ELEMENTS");
        if (envElems && *envElems) {
            NSString *elems = [NSString stringWithUTF8String:envElems];
            mode = [elems isEqualToString:kPTMCHUDElementsStandard] ? @"standard" : @"detailed";
        } else {
            mode = @"detailed";
        }
    }

    g_currentHUDMode = mode;
    if ([mode isEqualToString:@"off"]) {
        unsetenv("MTL_HUD_ENABLED");
        [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"MetalForceHudEnabled"];
        return;
    }

    NSString *elements = [self elementsForMode:mode customElements:cfg.hudElements];
    setenv("MTL_HUD_ENABLED", "1", 1);
    setenv("MTL_HUD_DISABLE_MENU_BAR", "0", 1);
    setenv("MTL_HUD_SHOW_VALUE_RANGE", "1", 1);
    setenv("MTL_HUD_SHOW_METRICS_RANGE", "1", 1);
    if (elements.length > 0) {
        setenv("MTL_HUD_ELEMENTS", elements.UTF8String, 1);
    }
    if (cfg.hudScale > 0.05) {
        NSString *scaleStr = [NSString stringWithFormat:@"%.2f", cfg.hudScale];
        setenv("MTL_HUD_SCALE", scaleStr.UTF8String, 1);
    }
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"MetalForceHudEnabled"];
}

+ (NSString *)currentHUDMode {
    return g_currentHUDMode ?: @"off";
}

+ (void)applyMode:(NSString *)mode onLayer:(CAMetalLayer *)layer {
    if (!layer) return;
    SEL setter = NSSelectorFromString(@"setDeveloperHUDProperties:");
    if (![layer respondsToSelector:setter]) return;
    NSDictionary *existing = [self capturePropertiesForLayer:layer supported:NULL];
    NSMutableDictionary *props = existing ? [existing mutableCopy] : [NSMutableDictionary dictionary];
    if ([mode isEqualToString:@"off"]) {
        props[@"mode"] = @"disabled";
    } else {
        props[@"mode"] = @"default";
        NSString *elems = [self elementsForMode:mode customElements:[PTMCConfig loadCurrentConfig].hudElements];
        if (elems.length > 0) {
            props[@"elements"] = [elems componentsSeparatedByString:@","];
        }
    }
    ((void (*)(id, SEL, id))objc_msgSend)(layer, setter, props);
}

+ (void)setRuntimeHUDMode:(NSString *)mode {
    NSString *norm = mode.lowercaseString ?: @"off";
    g_currentHUDMode = norm;
    PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
    if ([norm isEqualToString:@"off"]) {
        setenv("MTL_HUD_ENABLED", "0", 1);
        [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"MetalForceHudEnabled"];
    } else {
        NSString *elems = [self elementsForMode:norm customElements:cfg.hudElements];
        setenv("MTL_HUD_ENABLED", "1", 1);
        setenv("MTL_HUD_DISABLE_MENU_BAR", "0", 1);
        setenv("MTL_HUD_SHOW_VALUE_RANGE", "1", 1);
        setenv("MTL_HUD_SHOW_METRICS_RANGE", "1", 1);
        if (elems.length > 0) {
            setenv("MTL_HUD_ELEMENTS", elems.UTF8String, 1);
        }
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"MetalForceHudEnabled"];
    }

#if TARGET_OS_IPHONE
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIWindowScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *win in scene.windows) {
                [self walkLayerTree:win.layer mode:norm];
            }
        }
    });
#endif
}

#if TARGET_OS_IPHONE
+ (void)walkLayerTree:(CALayer *)layer mode:(NSString *)mode {
    if (!layer) return;
    if ([layer isKindOfClass:[CAMetalLayer class]]) {
        [self applyMode:mode onLayer:(CAMetalLayer *)layer];
    }
    for (CALayer *sub in layer.sublayers) {
        [self walkLayerTree:sub mode:mode];
    }
}
#endif

+ (nullable NSDictionary *)capturePropertiesForLayer:(CAMetalLayer *)layer supported:(BOOL * _Nullable)outSupported {
    SEL getter = NSSelectorFromString(@"developerHUDProperties");
    SEL setter = NSSelectorFromString(@"setDeveloperHUDProperties:");
    BOOL supported = layer && [layer respondsToSelector:getter] && [layer respondsToSelector:setter];
    if (outSupported) *outSupported = supported;
    if (!supported) return nil;
    id value = ((id (*)(id, SEL))objc_msgSend)(layer, getter);
    return [value isKindOfClass:[NSDictionary class]] ? [value copy] : nil;
}

+ (void)applyCapturePolicyToLayer:(CAMetalLayer *)layer
                       includeHUD:(BOOL)includeHUD
               originalProperties:(nullable NSDictionary *)originalProperties {
    SEL setter = NSSelectorFromString(@"setDeveloperHUDProperties:");
    if (!layer || ![layer respondsToSelector:setter]) return;
    if (includeHUD) {
        ((void (*)(id, SEL, id))objc_msgSend)(layer, setter, originalProperties);
        return;
    }
    NSMutableDictionary *props = originalProperties ? [originalProperties mutableCopy] : [NSMutableDictionary dictionary];
    props[@"mode"] = @"disabled";
    ((void (*)(id, SEL, id))objc_msgSend)(layer, setter, props);
}

+ (void)restorePropertiesOnLayer:(CAMetalLayer *)layer originalProperties:(nullable NSDictionary *)originalProperties {
    SEL setter = NSSelectorFromString(@"setDeveloperHUDProperties:");
    if (!layer || ![layer respondsToSelector:setter]) return;
    ((void (*)(id, SEL, id))objc_msgSend)(layer, setter, originalProperties);
}

@end
