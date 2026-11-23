//
//  PTMCDirectDisplay.h
//  PlayTools
//

#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>

NS_ASSUME_NONNULL_BEGIN

typedef NSDictionary<NSString *, id> * _Nullable (^PTMCWindowDiagnosticsProvider)(void);

@interface PTMCDirectDisplay : NSObject

+ (void)initializeIfEnabled;
+ (void)reloadFromConfig;
+ (BOOL)isEnabled;
+ (void)applyToLayer:(nullable CAMetalLayer *)layer recording:(BOOL)isRecording;
+ (void)setWindowDiagnosticsProvider:(nullable PTMCWindowDiagnosticsProvider)provider;
+ (void)optimizeAllWindows;
+ (NSDictionary<NSString *, id> *)currentDiagnostics;

@end

NS_ASSUME_NONNULL_END
