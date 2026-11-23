//
//  PTMCConfig.h
//  PlayTools
//

#import <Foundation/Foundation.h>
#import <stdint.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *PTMCRealUserHomeDirectory(void);
FOUNDATION_EXPORT NSString *PTMCSharedContainerDirectory(void);
FOUNDATION_EXPORT NSString *PTMCBundleIdentifier(void);
FOUNDATION_EXPORT NSString *PTMCRuntimeConfigPath(void);
FOUNDATION_EXPORT uint64_t PTMCNsToTicks(uint64_t ns);
FOUNDATION_EXPORT uint64_t PTMCTicksToNs(uint64_t ticks);
FOUNDATION_EXPORT void PTMCResolveOutputSize(NSUInteger sourceWidth,
                                             NSUInteger sourceHeight,
                                             NSString *resolutionMode,
                                             NSInteger customWidth,
                                             NSInteger customHeight,
                                             NSUInteger *outWidth,
                                             NSUInteger *outHeight);

FOUNDATION_EXPORT BOOL PTMCCodecIsHEVC(NSString *codecName);
FOUNDATION_EXPORT BOOL PTMCCodecIsHEVC422(NSString *codecName);
FOUNDATION_EXPORT BOOL PTMCCodecIsAllIntra(NSString *codecName);
FOUNDATION_EXPORT NSString *PTMCNormalizeCodecName(NSString * _Nullable raw);

@interface PTMCConfig : NSObject

@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) BOOL autostart;
@property (nonatomic, copy) NSString *codec;
@property (nonatomic, copy) NSString *resolutionMode;
@property (nonatomic, assign) NSInteger customWidth;
@property (nonatomic, assign) NSInteger customHeight;
@property (nonatomic, assign) NSInteger fps;
@property (nonatomic, assign) NSInteger bitrate;
@property (nonatomic, assign) NSInteger bufferCount;

@property (nonatomic, assign) BOOL audioEnabled;
@property (nonatomic, copy) NSString *audioFormat;
@property (nonatomic, assign) NSInteger audioBitrate;

@property (nonatomic, copy) NSString *outputDirectory;
@property (nonatomic, copy, nullable) NSString *explicitOutputFile;
@property (nonatomic, copy) NSString *statusFilePath;

@property (nonatomic, assign) BOOL includeMetalHUDInCapture;
@property (nonatomic, assign) BOOL disableDisplaySync;
@property (nonatomic, assign) BOOL forceSDRDisplay;
@property (nonatomic, assign) NSInteger spoofMaxFPS;

@property (nonatomic, copy) NSString *hudMode;
@property (nonatomic, copy) NSString *hudElements;
@property (nonatomic, assign) double hudScale;
@property (nonatomic, copy) NSString *recordingOverlayMode;

@property (nonatomic, assign) BOOL directDisplay;
@property (nonatomic, assign) BOOL matchMacDisplay;

+ (instancetype)loadCurrentConfig;
+ (BOOL)updateRuntimeConfigKey:(NSString *)key value:(id)value;
- (NSString *)nextOutputPath;

@end

NS_ASSUME_NONNULL_END
