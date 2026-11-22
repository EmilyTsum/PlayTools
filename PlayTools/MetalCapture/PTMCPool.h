//
//  PTMCPool.h
//  PlayTools
//

#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <stdatomic.h>

NS_ASSUME_NONNULL_BEGIN

@class PTMCSession;

@interface PTMCSlot : NSObject {
@public
    CVPixelBufferRef _Nullable pixelBuffer;
    CVMetalTextureRef _Nullable yTextureRef;
    CVMetalTextureRef _Nullable uvTextureRef;
    CVMetalTextureRef _Nullable bgraTextureRef;
    atomic_bool inUse;
    uint64_t generation;
    uint64_t encodeSubmitTick;
}

@property (nonatomic, strong, nullable) id<MTLTexture> yTexture;
@property (nonatomic, strong, nullable) id<MTLTexture> uvTexture;
@property (nonatomic, strong, nullable) id<MTLTexture> bgraTexture;
@property (nonatomic, weak, nullable) id owner;

- (void)releaseResources;

@end

@interface PTMCPool : NSObject

@property (nonatomic, readonly) NSUInteger width;
@property (nonatomic, readonly) NSUInteger height;
@property (nonatomic, readonly) NSInteger gpuLimit;
@property (nonatomic, readonly) NSInteger residencyCount;
@property (nonatomic, readonly) NSUInteger allocatedBytes;
@property (nonatomic, readonly) NSUInteger slotCount;

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                                  width:(NSUInteger)width
                                 height:(NSUInteger)height
                              codecName:(NSString *)codecName
                                    fps:(NSInteger)fps
                               gpuLimit:(NSInteger)gpuLimit
                                  owner:(nullable id)owner
                             generation:(uint64_t)generation;

- (BOOL)acquireGPUPermit;
- (void)releaseGPUPermit;
- (nullable PTMCSlot *)acquireSlot;
- (void)releaseSlot:(PTMCSlot *)slot;
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
