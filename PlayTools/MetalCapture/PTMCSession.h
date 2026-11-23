//
//  PTMCSession.h
//  PlayTools
//

#import "PTMCConfig.h"
#import "PTMCMetalHook.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

NS_ASSUME_NONNULL_BEGIN

@class PTMCSession;

@protocol PTMCSessionDelegate <NSObject>
- (void)sessionDidStartWriter:(PTMCSession *)session;
- (void)session:(PTMCSession *)session didFailWithMessage:(NSString *)message;
- (void)sessionDidRequestSizeRestart:(PTMCSession *)session newWidth:(NSUInteger)width newHeight:(NSUInteger)height;
@end

@interface PTMCSession : NSObject

@property (nonatomic, weak, nullable) id<PTMCSessionDelegate> delegate;
@property (nonatomic, readonly) uint64_t generation;
@property (nonatomic, readonly) PTMCConfig *config;
@property (nonatomic, readonly) NSUInteger sourceWidth;
@property (nonatomic, readonly) NSUInteger sourceHeight;
@property (nonatomic, readonly) NSUInteger outputWidth;
@property (nonatomic, readonly) NSUInteger outputHeight;
@property (nonatomic, readonly, copy) NSString *outputPath;

@property (nonatomic, readonly) PTMCPresentPath presentPath;
@property (nonatomic, readonly) uint64_t capturedFrames;
@property (nonatomic, readonly) uint64_t encodedVideoFrames;
@property (nonatomic, readonly) uint64_t encodedAudioBuffers;
@property (nonatomic, readonly) uint64_t droppedGPU;
@property (nonatomic, readonly) uint64_t droppedResidency;
@property (nonatomic, readonly) uint64_t droppedEncoder;
@property (nonatomic, readonly) uint64_t skippedRate;
@property (nonatomic, readonly) uint64_t unsupportedFormats;
@property (nonatomic, readonly) uint64_t linearViewFrames;
@property (nonatomic, readonly) uint64_t pendingWrites;
@property (nonatomic, readonly) uint64_t pendingWriteBytes;
@property (nonatomic, readonly) uint64_t pendingWritesHighWater;
@property (nonatomic, readonly) uint64_t lastEncoderQueueUs;
@property (nonatomic, readonly) uint64_t maxEncoderQueueUs;
@property (nonatomic, readonly) uint64_t lastVTCallbackUs;
@property (nonatomic, readonly) uint64_t maxVTCallbackUs;
@property (nonatomic, readonly) NSUInteger allocatedBufferCount;
@property (nonatomic, readonly) NSUInteger allocatedRawBytes;
@property (nonatomic, readonly) NSInteger encoderResidencyBuffers;

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                            sourceWidth:(NSUInteger)sourceWidth
                           sourceHeight:(NSUInteger)sourceHeight
                                 config:(PTMCConfig *)config
                             generation:(uint64_t)generation;

- (void)captureTexture:(id<MTLTexture>)texture
         commandBuffer:(nullable id<MTLCommandBuffer>)existingCommandBuffer
          commandQueue:(nullable id<MTLCommandQueue>)gameCommandQueue
           presentPath:(PTMCPresentPath)presentPath
             tickTicks:(uint64_t)tickTicks
      retainedDrawable:(nullable id<CAMetalDrawable>)retainedDrawable;

- (void)stopWithCompletion:(void (^)(BOOL success, NSString * _Nullable finalPath, NSString * _Nullable errorMessage))completion;

@end

NS_ASSUME_NONNULL_END
