//
//  PTMCWriter.h
//  PlayTools
//

#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@protocol PTMCWriterDelegate <NSObject>
- (void)writerDidFailWithMessage:(NSString *)message;
- (void)writerDidStart;
@end

@interface PTMCWriter : NSObject

@property (nonatomic, weak, nullable) id<PTMCWriterDelegate> delegate;
@property (nonatomic, readonly, copy) NSString *outputPath;
@property (nonatomic, readonly, copy) NSString *partialPath;
@property (nonatomic, readonly) BOOL audioEnabled;
@property (nonatomic, readonly, copy) NSString *audioFormat;
@property (nonatomic, readonly) NSInteger audioBitrate;
@property (nonatomic, readonly) uint64_t encodedVideoFrames;
@property (nonatomic, readonly) uint64_t droppedVideoFrames;
@property (nonatomic, readonly) uint64_t encodedAudioBuffers;
@property (nonatomic, readonly) uint64_t droppedAudioBuffers;
@property (nonatomic, readonly) uint64_t pendingWrites;
@property (nonatomic, readonly) uint64_t pendingWriteBytes;
@property (nonatomic, readonly) uint64_t pendingWritesHighWater;
@property (nonatomic, readonly) BOOL overflowed;
@property (nonatomic, readonly, copy, nullable) NSString *failureMessage;

- (instancetype)initWithOutputPath:(NSString *)outputPath
                      audioEnabled:(BOOL)audioEnabled
                       audioFormat:(NSString *)audioFormat
                      audioBitrate:(NSInteger)audioBitrate
                 initialSampleRate:(double)sampleRate
                   initialChannels:(UInt32)channels;

- (BOOL)enqueueVideoSampleBuffer:(CMSampleBufferRef)sampleBuffer;
- (void)enqueueAudioSampleBuffer:(CMSampleBufferRef)sampleBuffer;
- (void)recordDroppedVideoFrame;
- (void)updateAudioFormatSampleRate:(double)sampleRate channels:(UInt32)channels;

- (void)finishWithCompletion:(void (^)(BOOL success, NSString * _Nullable finalPath, NSString * _Nullable errorMessage))completion;

@end

NS_ASSUME_NONNULL_END
