//
//  PTMCAudioCapture.h
//  PlayTools
//

#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^PTMCAudioSampleHandler)(CMSampleBufferRef sampleBuffer);
typedef void (^PTMCAudioFormatHandler)(double sampleRate, UInt32 channels);

@interface PTMCAudioCapture : NSObject

@property (nonatomic, readonly) BOOL isCapturing;
@property (nonatomic, readonly) uint64_t capturedBuffers;
@property (nonatomic, readonly) uint64_t nonZeroBuffers;
@property (nonatomic, readonly) uint64_t droppedChunks;
@property (nonatomic, readonly) NSUInteger activeUnitCount;
@property (nonatomic, readonly) double activeSampleRate;
@property (nonatomic, readonly) UInt32 activeChannels;

+ (instancetype)sharedCapture;

/// Optional explicit hook helpers in addition to automatic DYLD_INTERPOSE on AudioOutputUnitStart/Stop.
+ (void)registerOutputAudioUnit:(AudioUnit)unit;
+ (void)unregisterOutputAudioUnit:(AudioUnit)unit;

- (void)startWithSampleHandler:(PTMCAudioSampleHandler)sampleHandler
                 formatHandler:(nullable PTMCAudioFormatHandler)formatHandler;
- (void)setVideoOriginHostTime:(uint64_t)hostTimeTicks;
- (void)stopAndDrain;

@end

NS_ASSUME_NONNULL_END
