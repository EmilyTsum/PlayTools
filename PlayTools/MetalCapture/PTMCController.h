//
//  PTMCController.h
//  PlayTools
//

#import "PTMCConfig.h"
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface PTMCController : NSObject

@property (nonatomic, readonly) BOOL isRecording;
@property (nonatomic, readonly, copy) NSString *phase;
@property (nonatomic, readonly, copy) NSString *statusMessage;
@property (nonatomic, readonly, copy, nullable) NSString *lastOutputPath;

+ (instancetype)sharedController;
+ (void)initializeRuntime;

- (void)startRecording;
- (void)stopRecording;
- (void)toggleRecording;
- (void)startRecordingWithConfig:(PTMCConfig *)config;
- (void)stopRecordingWithCompletion:(nullable void (^)(BOOL success, NSString * _Nullable outputPath, NSString * _Nullable error))completion;
- (NSDictionary<NSString *, id> *)currentStatusSnapshot;

@end

NS_ASSUME_NONNULL_END
