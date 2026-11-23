//
//  PTMCMetalHUD.h
//  PlayTools
//

#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const kPTMCHUDElementsMinimal;
FOUNDATION_EXPORT NSString *const kPTMCHUDElementsStandard;
FOUNDATION_EXPORT NSString *const kPTMCHUDElementsDetailed;
FOUNDATION_EXPORT NSString *const kPTMCHUDElementsFull;

@interface PTMCMetalHUD : NSObject

+ (void)bootstrapEarlyEnvironment;
+ (void)reloadFromConfig;
+ (NSString *)currentHUDMode;
+ (NSString *)elementsForMode:(NSString *)mode customElements:(nullable NSString *)customElements;
+ (void)setRuntimeHUDMode:(NSString *)mode;
+ (void)applyCurrentModeToLayer:(CAMetalLayer *)layer;

+ (nullable NSDictionary *)capturePropertiesForLayer:(CAMetalLayer *)layer supported:(BOOL * _Nullable)outSupported;
+ (void)applyCapturePolicyToLayer:(CAMetalLayer *)layer
                       includeHUD:(BOOL)includeHUD
               originalProperties:(nullable NSDictionary *)originalProperties;
+ (void)restorePropertiesOnLayer:(CAMetalLayer *)layer originalProperties:(nullable NSDictionary *)originalProperties;

@end

NS_ASSUME_NONNULL_END
