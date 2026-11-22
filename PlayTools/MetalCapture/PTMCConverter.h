//
//  PTMCConverter.h
//  PlayTools
//

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

@class PTMCSlot;

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    BOOL supported;
    BOOL isSRGB;
    BOOL is10Bit;
} PTMCPixelFormatInfo;

FOUNDATION_EXPORT PTMCPixelFormatInfo PTMCInspectPixelFormat(MTLPixelFormat format);

@interface PTMCConverter : NSObject

@property (nonatomic, readonly) NSUInteger sourceWidth;
@property (nonatomic, readonly) NSUInteger sourceHeight;
@property (nonatomic, readonly) NSUInteger outputWidth;
@property (nonatomic, readonly) NSUInteger outputHeight;
@property (nonatomic, readonly, copy) NSString *codecName;
@property (nonatomic, readonly) uint64_t linearViewFrames;

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                            sourceWidth:(NSUInteger)sourceWidth
                           sourceHeight:(NSUInteger)sourceHeight
                            outputWidth:(NSUInteger)outputWidth
                           outputHeight:(NSUInteger)outputHeight
                              codecName:(NSString *)codecName;

- (BOOL)encodeConversionFromTexture:(id<MTLTexture>)texture
                         sourceSRGB:(BOOL)sourceSRGB
                           intoSlot:(PTMCSlot *)slot
                      commandBuffer:(id<MTLCommandBuffer>)commandBuffer;

- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
