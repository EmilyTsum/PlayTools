//
//  PTMCRecordingHUD.h
//  PlayTools
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface PTMCRecordingHUD : NSObject

@property (nonatomic, readonly, copy) NSString *overlayMode;
@property (nonatomic, readonly) BOOL isAttachedToWindow;

+ (instancetype)sharedHUD;

- (void)reloadFromConfig;
- (void)setOverlayMode:(NSString *)mode persist:(BOOL)persist;
- (void)updateWithStatusPayload:(NSDictionary *)payload;
- (void)showTransientStatusTitle:(NSString *)title
                          detail:(nullable NSString *)detail
                          accent:(nullable NSString *)accent
                        duration:(NSTimeInterval)duration;
- (void)showCaptureStatusSnapshot:(NSDictionary *)payload duration:(NSTimeInterval)duration;

@end

NS_ASSUME_NONNULL_END
