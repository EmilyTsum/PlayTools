//
//  PTMCHUDTheme.m
//  PlayTools
//

#import "PTMCHUDTheme.h"
#import "../MetalCapture/PTMCConfig.h"

@implementation PTMCHUDTheme

+ (double)defaultHUDScale {
    return 0.15;
}

+ (double)effectiveScaleForConfig:(nullable PTMCConfig *)cfg {
    if (cfg && cfg.hudScale >= 0.05 && cfg.hudScale <= 1.0) {
        return cfg.hudScale;
    }
    return [self defaultHUDScale];
}

+ (NSString *)defaultHUDAlignment {
    return @"topright";
}

+ (CGFloat)cornerRadius {
    return 6.0;
}

+ (CGFloat)borderWidth {
    return 0.5;
}

+ (CGFloat)dividerHeight {
    return 0.5;
}

+ (CGFloat)panelMargin {
    return 10.0;
}

+ (CGFloat)fontSizeForHUDScale:(double)hudScale {
    double clamped = MAX(0.05, MIN(0.40, hudScale));
    double norm = (clamped - 0.05) / 0.35;
    return (CGFloat)(9.5 + norm * 2.5);
}

+ (CGFloat)panelWidthForWindowWidth:(CGFloat)windowWidth hudScale:(double)hudScale {
    CGFloat baseWidth = windowWidth > 0.0 ? windowWidth : 1470.0;
    double scale = (hudScale >= 0.05 && hudScale <= 1.0) ? hudScale : [self defaultHUDScale];
    CGFloat raw = baseWidth * (CGFloat)scale;
    return MAX(220.0, MIN(340.0, raw));
}

+ (NSString *)displayNameForPresentPath:(nullable NSString *)presentPath {
    NSString *lower = presentPath.lowercaseString ?: @"";
    if ([lower isEqualToString:@"same_command_buffer"]) return @"Same CmdBuf";
    if ([lower isEqualToString:@"post_present_hud"]) return @"Post-Present HUD";
    if ([lower isEqualToString:@"blit_fallback"]) return @"Blit Fallback";
    if ([lower isEqualToString:@"dedicated_command_buffer"]) return @"Dedicated CmdBuf";
    return @"Dormant";
}

+ (NSString *)displayNameForHUDMode:(nullable NSString *)mode {
    NSString *lower = mode.lowercaseString ?: @"off";
    if ([lower isEqualToString:@"off"]) return @"Off";
    if ([lower isEqualToString:@"minimal"]) return @"Minimal (FPS)";
    if ([lower isEqualToString:@"standard"]) return @"Compact (Stable)";
    if ([lower isEqualToString:@"detailed"]) return @"Detailed (Stable)";
    if ([lower isEqualToString:@"full"]) return @"Full (All Elements)";
    if ([lower isEqualToString:@"custom"]) return @"Custom";
    return lower.capitalizedString ?: @"Off";
}

#if TARGET_OS_IPHONE
+ (UIColor *)panelBackgroundColor {
    return [UIColor colorWithRed:0.05 green:0.05 blue:0.07 alpha:0.78];
}

+ (UIColor *)panelBorderColor {
    return [UIColor colorWithWhite:1.0 alpha:0.12];
}

+ (UIColor *)dividerColor {
    return [UIColor colorWithWhite:1.0 alpha:0.18];
}

+ (UIColor *)primaryTextColor {
    return [UIColor colorWithWhite:1.0 alpha:0.94];
}

+ (UIColor *)labelTextColor {
    return [UIColor colorWithWhite:1.0 alpha:0.74];
}

+ (UIColor *)mutedTextColor {
    return [UIColor colorWithWhite:1.0 alpha:0.50];
}

+ (UIColor *)goodColor {
    return [UIColor colorWithRed:0.24 green:0.85 blue:0.42 alpha:1.0];
}

+ (UIColor *)warnColor {
    return [UIColor colorWithRed:1.00 green:0.72 blue:0.22 alpha:1.0];
}

+ (UIColor *)errorColor {
    return [UIColor colorWithRed:1.00 green:0.30 blue:0.28 alpha:1.0];
}

+ (UIColor *)accentColor {
    return [UIColor colorWithRed:0.26 green:0.66 blue:1.00 alpha:1.0];
}

+ (UIFont *)headerFontForHUDScale:(double)hudScale {
    return [UIFont monospacedDigitSystemFontOfSize:[self fontSizeForHUDScale:hudScale] + 0.5
                                            weight:UIFontWeightSemibold];
}

+ (UIFont *)labelFontForHUDScale:(double)hudScale {
    return [UIFont systemFontOfSize:[self fontSizeForHUDScale:hudScale]
                             weight:UIFontWeightRegular];
}

+ (UIFont *)valueFontForHUDScale:(double)hudScale {
    return [UIFont monospacedDigitSystemFontOfSize:[self fontSizeForHUDScale:hudScale]
                                            weight:UIFontWeightMedium];
}
#endif

@end
