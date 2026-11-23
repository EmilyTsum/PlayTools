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
#import <notify.h>
#import <objc/message.h>
#import <stdlib.h>

NSString *const kPTMCHUDElementsMinimal = @"fps,gputime";
NSString *const kPTMCHUDElementsStandard =
    @"device,layersize,fps,fpsgraph,gputime,presentdelay,memory,thermal,gamemode";
NSString *const kPTMCHUDElementsDetailed =
    @"device,layersize,layerscale,memory,refreshrate,thermal,gamemode,framenumber,fps,fpsgraph,"
    @"gputime,presentdelay,frameinterval,frameintervalgraph,frameintervalhistogram,shaders";
NSString *const kPTMCHUDElementsFull =
    @"device,layersize,layerscale,memory,refreshrate,thermal,gamemode,framenumber,fps,fpsgraph,"
    @"gputime,presentdelay,frameinterval,frameintervalgraph,frameintervalhistogram,"
    @"shaders,metalcpu,gputimeline,disk,toplabeledcommandbuffers,toplabeledencoders";

static NSString *g_currentHUDMode = @"off";
static double g_currentHUDScale = 0.15;

@interface PTMCMetalHUD ()
+ (void)applyMode:(NSString *)mode onLayer:(CAMetalLayer *)layer;
#if TARGET_OS_IPHONE
+ (void)walkLayerTree:(CALayer *)layer mode:(NSString *)mode;
#endif
@end

static double ptmc_effective_scale(PTMCConfig *cfg) {
    if (cfg && cfg.hudScale >= 0.05 && cfg.hudScale <= 1.0) return cfg.hudScale;
    return (g_currentHUDScale >= 0.05 && g_currentHUDScale <= 1.0) ? g_currentHUDScale : 0.15;
}

static void ptmc_apply_env_for_hud(NSString *mode, PTMCConfig *cfg) {
    double scale = ptmc_effective_scale(cfg);
    g_currentHUDScale = scale;
    if ([mode isEqualToString:@"off"]) {
        setenv("MTL_HUD_ENABLED", "0", 1);
        [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"MetalForceHudEnabled"];
    } else {
        NSString *elems = [PTMCMetalHUD elementsForMode:mode customElements:cfg.hudElements];
        NSString *scaleStr = [NSString stringWithFormat:@"%.2f", scale];
        setenv("MTL_HUD_ENABLED", "1", 1);
        setenv("MTL_HUD_ALIGNMENT", "topright", 1);
        setenv("MTL_HUD_DISABLE_MENU_BAR", "0", 1);
        setenv("MTL_HUD_SCALE", scaleStr.UTF8String, 1);
        unsetenv("MTL_HUD_SHOW_VALUE_RANGE");
        unsetenv("MTL_HUD_SHOW_METRICS_RANGE");
        if (elems.length > 0) {
            setenv("MTL_HUD_ELEMENTS", elems.UTF8String, 1);
        }
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"MetalForceHudEnabled"];
    }
}

static void ptmc_apply_to_all_scenes(NSString *mode) {
#if TARGET_OS_IPHONE
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIWindowScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *win in scene.windows) {
                [PTMCMetalHUD walkLayerTree:win.layer mode:mode];
            }
        }
    });
#else
    (void)mode;
#endif
}

@implementation PTMCMetalHUD

+ (NSString *)elementsForMode:(NSString *)mode customElements:(nullable NSString *)customElements {
    NSString *norm = mode.lowercaseString ?: @"off";
    if ([norm isEqualToString:@"minimal"]) return kPTMCHUDElementsMinimal;
    if ([norm isEqualToString:@"standard"]) return kPTMCHUDElementsStandard;
    if ([norm isEqualToString:@"detailed"]) return kPTMCHUDElementsDetailed;
    if ([norm isEqualToString:@"full"]) return kPTMCHUDElementsFull;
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
    double scale = ptmc_effective_scale(cfg);
    g_currentHUDScale = scale;

    const char *envEnabled = getenv("MTL_HUD_ENABLED");
    if ([mode isEqualToString:@"off"] && envEnabled && strcmp(envEnabled, "1") == 0) {
        const char *envElems = getenv("MTL_HUD_ELEMENTS");
        if (envElems && *envElems) {
            NSString *elems = [NSString stringWithUTF8String:envElems];
            if ([elems isEqualToString:kPTMCHUDElementsMinimal]) mode = @"minimal";
            else if ([elems isEqualToString:kPTMCHUDElementsStandard]) mode = @"standard";
            else if ([elems isEqualToString:kPTMCHUDElementsFull]) mode = @"full";
            else mode = @"detailed";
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
    NSString *scaleStr = [NSString stringWithFormat:@"%.2f", scale];
    setenv("MTL_HUD_ENABLED", "1", 1);
    setenv("MTL_HUD_ALIGNMENT", "topright", 1);
    setenv("MTL_HUD_DISABLE_MENU_BAR", "0", 1);
    setenv("MTL_HUD_SCALE", scaleStr.UTF8String, 1);
    unsetenv("MTL_HUD_SHOW_VALUE_RANGE");
    unsetenv("MTL_HUD_SHOW_METRICS_RANGE");
    if (elements.length > 0) {
        setenv("MTL_HUD_ELEMENTS", elements.UTF8String, 1);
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
    PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
    double scale = ptmc_effective_scale(cfg);
    g_currentHUDScale = scale;

    if ([mode isEqualToString:@"off"]) {
        ((void (*)(id, SEL, id))objc_msgSend)(layer, setter, @{ @"mode": @"disabled" });
        return;
    }

    NSMutableDictionary *props = [NSMutableDictionary dictionary];
    props[@"mode"] = @"default";
    props[@"scale"] = @(scale);
    props[@"alignment"] = @"topright";
    NSString *elems = [self elementsForMode:mode customElements:cfg.hudElements];
    if (elems.length > 0) {
        props[@"elements"] = [elems componentsSeparatedByString:@","];
    }
    ((void (*)(id, SEL, id))objc_msgSend)(layer, setter, props);
}

+ (void)applyCurrentModeToLayer:(CAMetalLayer *)layer {
    [self applyMode:[self currentHUDMode] onLayer:layer];
}

+ (void)reloadFromConfig {
    PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
    NSString *mode = cfg.hudMode.lowercaseString ?: @"off";
    g_currentHUDMode = mode;
    ptmc_apply_env_for_hud(mode, cfg);
    ptmc_apply_to_all_scenes(mode);
}

+ (void)setRuntimeHUDMode:(NSString *)mode {
    NSString *norm = mode.lowercaseString ?: @"off";
    g_currentHUDMode = norm;
    PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
    ptmc_apply_env_for_hud(norm, cfg);
    [PTMCConfig updateRuntimeConfigKey:@"hudMode" value:norm];
    NSString *noteName = [NSString stringWithFormat:@"io.playcover.ptmc.hudChanged.%@", PTMCBundleIdentifier()];
    notify_post(noteName.UTF8String);
    ptmc_apply_to_all_scenes(norm);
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
        return;
    }
    NSMutableDictionary *props = originalProperties ? [originalProperties mutableCopy] : [NSMutableDictionary dictionary];
    props[@"mode"] = @"disabled";
    ((void (*)(id, SEL, id))objc_msgSend)(layer, setter, props);
}

+ (void)restorePropertiesOnLayer:(CAMetalLayer *)layer originalProperties:(nullable NSDictionary *)originalProperties {
    SEL setter = NSSelectorFromString(@"setDeveloperHUDProperties:");
    if (!layer || ![layer respondsToSelector:setter]) return;
    if (originalProperties) {
        ((void (*)(id, SEL, id))objc_msgSend)(layer, setter, originalProperties);
    } else {
        [self applyCurrentModeToLayer:layer];
    }
}

@end
