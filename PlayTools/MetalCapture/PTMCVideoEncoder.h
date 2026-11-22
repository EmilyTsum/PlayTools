//
//  PTMCVideoEncoder.h
//  PlayTools
//

#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>

@class PTMCSlot;
@class PTMCVideoEncoder;

NS_ASSUME_NONNULL_BEGIN

@protocol PTMCVideoEncoderDelegate <NSObject>
- (void)videoEncoder:(PTMCVideoEncoder *)encoder
     didEncodeSample:(nullable CMSampleBufferRef)sampleBuffer
              status:(OSStatus)status
           infoFlags:(VTEncodeInfoFlags)infoFlags
             forSlot:(PTMCSlot *)slot
     callbackLatencyUs:(uint64_t)callbackLatencyUs;
@end

@interface PTMCVideoEncoder : NSObject

@property (nonatomic, weak, nullable) id<PTMCVideoEncoderDelegate> delegate;
@property (nonatomic, readonly) NSUInteger width;
@property (nonatomic, readonly) NSUInteger height;
@property (nonatomic, readonly) NSInteger fps;
@property (nonatomic, readonly) NSInteger bitrate;
@property (nonatomic, readonly, copy) NSString *codecName;
@property (nonatomic, readonly) uint64_t lastQueueUs;
@property (nonatomic, readonly) uint64_t maxQueueUs;
@property (nonatomic, readonly) uint64_t lastCallbackUs;
@property (nonatomic, readonly) uint64_t maxCallbackUs;

- (nullable instancetype)initWithWidth:(NSUInteger)width
                                height:(NSUInteger)height
                             codecName:(NSString *)codecName
                                   fps:(NSInteger)fps
                               bitrate:(NSInteger)bitrate
                              delegate:(nullable id<PTMCVideoEncoderDelegate>)delegate;

- (void)encodeSlot:(PTMCSlot *)slot
               pts:(CMTime)pts
          duration:(CMTime)duration
       submitTicks:(uint64_t)submitTicks;

- (void)finishAndInvalidate;

@end

NS_ASSUME_NONNULL_END
