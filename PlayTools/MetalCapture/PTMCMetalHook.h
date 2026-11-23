//
//  PTMCMetalHook.h
//  PlayTools
//

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, PTMCPresentPath) {
    PTMCPresentPathNone = 0,
    PTMCPresentPathSameCommandBuffer = 1,
    PTMCPresentPathSameQueueDrawable = 2,
    PTMCPresentPathFallbackDrawable = 3,
    PTMCPresentPathPostPresentHUD = 4
};

@class PTMCMetalHook;

@protocol PTMCMetalHookDelegate <NSObject>
- (void)metalHook:(PTMCMetalHook *)hook
  captureDrawableTexture:(id<MTLTexture>)texture
                   layer:(nullable CAMetalLayer *)layer
           commandBuffer:(nullable id<MTLCommandBuffer>)existingCommandBuffer
            commandQueue:(nullable id<MTLCommandQueue>)gameCommandQueue
             presentPath:(PTMCPresentPath)presentPath
               tickTicks:(uint64_t)tickTicks
        retainedDrawable:(nullable id<CAMetalDrawable>)retainedDrawable;

- (void)metalHook:(PTMCMetalHook *)hook didUpdateMaxPresentCallUs:(uint64_t)presentUs;
- (void)metalHook:(PTMCMetalHook *)hook didUpdateMaxHookUs:(uint64_t)hookUs;
@end

@interface PTMCMetalHook : NSObject

@property (nonatomic, weak, nullable) id<PTMCMetalHookDelegate> delegate;
@property (nonatomic, assign) BOOL includeMetalHUDInCapture;
@property (nonatomic, assign) BOOL disableDisplaySync;
@property (nonatomic, assign) BOOL forceSDRDisplay;
@property (nonatomic, assign) NSInteger spoofMaxFPS;
@property (nonatomic, readonly, strong, nullable) CAMetalLayer *captureLayer;
@property (nonatomic, readonly, copy, nullable) NSString *colorSpaceName;
@property (nonatomic, readonly) PTMCPresentPath activePresentPath;
@property (nonatomic, readonly) BOOL metalHUDSuppressed;

+ (NSString *)nameForPresentPath:(PTMCPresentPath)path;

- (void)installHooks;
- (void)uninstallHooks;
- (void)discoverRuntimeClasses;
- (void)prepareLayerIfNeeded:(nullable CAMetalLayer *)layer;
- (void)restoreLayerState;
- (void)updateSpoofMaxFPS:(NSInteger)fps;

@end

NS_ASSUME_NONNULL_END
