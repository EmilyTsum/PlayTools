//
//  PTMCRecordingHUD.h
//  PlayTools
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface PTMCRecordingHUD : NSObject

@property (nonatomic, readonly, copy) NSString *overlayMode;

+ (instancetype)sharedHUD;

- (void)reloadFromConfig;
- (void)setOverlayMode:(NSString *)mode persist:(BOOL)persist;
- (void)updateWithStatusPayload:(NSDictionary *)payload;

@end

NS_ASSUME_NONNULL_END
