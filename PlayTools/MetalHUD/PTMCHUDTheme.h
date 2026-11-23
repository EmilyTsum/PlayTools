//
//  PTMCHUDTheme.h
//  PlayTools
//

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif

@class PTMCConfig;

NS_ASSUME_NONNULL_BEGIN

/// Shared design tokens and formatting helpers used by both Metal HUD presets and the Recording HUD.
@interface PTMCHUDTheme : NSObject

+ (double)defaultHUDScale;
+ (double)effectiveScaleForConfig:(nullable PTMCConfig *)cfg;
+ (NSString *)defaultHUDAlignment;

+ (CGFloat)cornerRadius;
+ (CGFloat)borderWidth;
+ (CGFloat)dividerHeight;
+ (CGFloat)panelMargin;
+ (CGFloat)fontSizeForHUDScale:(double)hudScale;
+ (CGFloat)panelWidthForWindowWidth:(CGFloat)windowWidth hudScale:(double)hudScale;

+ (NSString *)displayNameForPresentPath:(nullable NSString *)presentPath;
+ (NSString *)displayNameForHUDMode:(nullable NSString *)mode;

#if TARGET_OS_IPHONE
+ (UIColor *)panelBackgroundColor;
+ (UIColor *)panelBorderColor;
+ (UIColor *)dividerColor;
+ (UIColor *)primaryTextColor;
+ (UIColor *)labelTextColor;
+ (UIColor *)mutedTextColor;
+ (UIColor *)goodColor;
+ (UIColor *)warnColor;
+ (UIColor *)errorColor;
+ (UIColor *)accentColor;

+ (UIFont *)headerFontForHUDScale:(double)hudScale;
+ (UIFont *)labelFontForHUDScale:(double)hudScale;
+ (UIFont *)valueFontForHUDScale:(double)hudScale;
#endif

@end

NS_ASSUME_NONNULL_END
