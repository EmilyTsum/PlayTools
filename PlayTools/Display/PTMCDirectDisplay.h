//
//  PTMCDirectDisplay.h
//  PlayTools
//

#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>

NS_ASSUME_NONNULL_BEGIN

@interface PTMCDirectDisplay : NSObject

+ (void)initializeIfEnabled;
+ (BOOL)isEnabled;
+ (void)applyToLayer:(nullable CAMetalLayer *)layer recording:(BOOL)isRecording;

@end

NS_ASSUME_NONNULL_END
