#import "PTMCConfig.h"
#import "PTMCConverter.h"
#import "PTMCPool.h"
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <assert.h>
#import <math.h>
#import <stdio.h>
#import <stdlib.h>

static uint8_t clamp_u8(double v) {
    if (v < 0.0) return 0;
    if (v > 255.0) return 255;
    return (uint8_t)llround(v);
}

static void expected_bt709_video(uint8_t r8, uint8_t g8, uint8_t b8,
                                  uint8_t *outY, uint8_t *outCb, uint8_t *outCr) {
    double r = (double)r8 / 255.0;
    double g = (double)g8 / 255.0;
    double b = (double)b8 / 255.0;
    double y  = 16.0 + 219.0 * (0.2126 * r + 0.7152 * g + 0.0722 * b);
    double cb = 128.0 + 224.0 * (-0.1145721060573399 * r - 0.3854278939426601 * g + 0.5 * b);
    double cr = 128.0 + 224.0 * (0.5 * r - 0.4541529083058166 * g - 0.0458470916941834 * b);
    *outY = clamp_u8(y);
    *outCb = clamp_u8(cb);
    *outCr = clamp_u8(cr);
}

static id<MTLTexture> make_solid_texture(id<MTLDevice> device,
                                         NSUInteger width,
                                         NSUInteger height,
                                         MTLPixelFormat format,
                                         uint8_t b, uint8_t g, uint8_t r, uint8_t a) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                    width:width
                                                                                   height:height
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex = [device newTextureWithDescriptor:desc];
    assert(tex != nil);

    size_t rowBytes = width * 4;
    uint8_t *buf = (uint8_t *)malloc(rowBytes * height);
    assert(buf != NULL);
    for (size_t i = 0; i < width * height; i++) {
        buf[i * 4 + 0] = b;
        buf[i * 4 + 1] = g;
        buf[i * 4 + 2] = r;
        buf[i * 4 + 3] = a;
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, width, height)
           mipmapLevel:0
             withBytes:buf
           bytesPerRow:rowBytes];
    free(buf);
    return tex;
}

static void run_conversion_case(id<MTLDevice> device,
                                id<MTLCommandQueue> queue,
                                NSUInteger srcW, NSUInteger srcH,
                                NSUInteger dstW, NSUInteger dstH,
                                NSString *codec,
                                MTLPixelFormat srcFormat) {
    uint8_t b = 40, g = 180, r = 220, a = 255;
    id<MTLTexture> srcTex = make_solid_texture(device, srcW, srcH, srcFormat, b, g, r, a);

    PTMCPool *pool = [[PTMCPool alloc] initWithDevice:device
                                                width:dstW
                                               height:dstH
                                            codecName:codec
                                                  fps:60
                                             gpuLimit:4
                                                owner:nil
                                           generation:1];
    assert(pool != nil);
    assert(pool.width == dstW);
    assert(pool.height == dstH);

    PTMCConverter *converter = [[PTMCConverter alloc] initWithDevice:device
                                                         sourceWidth:srcW
                                                        sourceHeight:srcH
                                                         outputWidth:dstW
                                                        outputHeight:dstH
                                                           codecName:codec];
    assert(converter != nil);

    PTMCSlot *slot = [pool acquireSlot];
    assert(slot != nil);
    assert(slot->pixelBuffer != NULL);

    PTMCPixelFormatInfo info = PTMCInspectPixelFormat(srcTex.pixelFormat);
    assert(info.supported);

    id<MTLCommandBuffer> cmdBuf = [queue commandBuffer];
    assert(cmdBuf != nil);
    BOOL ok = [converter encodeConversionFromTexture:srcTex
                                          sourceSRGB:info.isSRGB
                                            intoSlot:slot
                                       commandBuffer:cmdBuf];
    assert(ok);
    [cmdBuf commit];
    [cmdBuf waitUntilCompleted];
    assert(cmdBuf.status == MTLCommandBufferStatusCompleted);

    if (info.isSRGB) {
        assert(converter.linearViewFrames == 1);
    }

    CVReturn lockRet = CVPixelBufferLockBaseAddress(slot->pixelBuffer, kCVPixelBufferLock_ReadOnly);
    assert(lockRet == kCVReturnSuccess);

    OSType cvFmt = CVPixelBufferGetPixelFormatType(slot->pixelBuffer);
    if ([codec isEqualToString:@"prores_hq"]) {
        assert(cvFmt == kCVPixelFormatType_32BGRA);
        assert(CVPixelBufferGetWidth(slot->pixelBuffer) == dstW);
        assert(CVPixelBufferGetHeight(slot->pixelBuffer) == dstH);
        const uint8_t *base = (const uint8_t *)CVPixelBufferGetBaseAddress(slot->pixelBuffer);
        size_t stride = CVPixelBufferGetBytesPerRow(slot->pixelBuffer);
        const uint8_t *px = base + (dstH / 2) * stride + (dstW / 2) * 4;
        assert(abs((int)px[0] - (int)b) <= 2);
        assert(abs((int)px[1] - (int)g) <= 2);
        assert(abs((int)px[2] - (int)r) <= 2);
        assert(px[3] == 255);
    } else {
        BOOL is422 = PTMCCodecIsHEVC422(codec);
        OSType expectedCV = is422
            ? kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        assert(cvFmt == expectedCV);
        assert(CVPixelBufferGetPlaneCount(slot->pixelBuffer) == 2);
        assert(CVPixelBufferGetWidthOfPlane(slot->pixelBuffer, 0) == dstW);
        assert(CVPixelBufferGetHeightOfPlane(slot->pixelBuffer, 0) == dstH);
        assert(CVPixelBufferGetWidthOfPlane(slot->pixelBuffer, 1) == dstW / 2);
        assert(CVPixelBufferGetHeightOfPlane(slot->pixelBuffer, 1) == (is422 ? dstH : dstH / 2));

        uint8_t expY = 0, expCb = 0, expCr = 0;
        expected_bt709_video(r, g, b, &expY, &expCb, &expCr);

        const uint8_t *yBase = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(slot->pixelBuffer, 0);
        size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(slot->pixelBuffer, 0);
        uint8_t gotY = yBase[(dstH / 2) * yStride + (dstW / 2)];

        const uint8_t *uvBase = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(slot->pixelBuffer, 1);
        size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(slot->pixelBuffer, 1);
        size_t uvRow = is422 ? (dstH / 2) : (dstH / 4);
        size_t uvCol = (dstW / 4) * 2;
        uint8_t gotCb = uvBase[uvRow * uvStride + uvCol + 0];
        uint8_t gotCr = uvBase[uvRow * uvStride + uvCol + 1];

        assert(abs((int)gotY - (int)expY) <= 2);
        assert(abs((int)gotCb - (int)expCb) <= 2);
        assert(abs((int)gotCr - (int)expCr) <= 2);
    }

    CVPixelBufferUnlockBaseAddress(slot->pixelBuffer, kCVPixelBufferLock_ReadOnly);
    [pool releaseSlot:slot];
    [converter invalidate];
    [pool invalidate];
    printf("PASS %s %lux%lu -> %lux%lu (fmt=%lu)\n",
           codec.UTF8String,
           (unsigned long)srcW, (unsigned long)srcH,
           (unsigned long)dstW, (unsigned long)dstH,
           (unsigned long)srcFormat);
}

int main(void) {
    @autoreleasepool {
        assert([PTMCNormalizeCodecName(@"hevc") isEqualToString:@"hevc"]);
        assert([PTMCNormalizeCodecName(@"hevc422_alli") isEqualToString:@"hevc422_alli"]);
        assert([PTMCNormalizeCodecName(@"prores_hq") isEqualToString:@"prores_hq"]);
        assert([PTMCNormalizeCodecName(@"unknown") isEqualToString:@"hevc"]);

        NSUInteger w = 0, h = 0;
        PTMCResolveOutputSize(2560, 1440, @"source", 0, 0, &w, &h);
        assert(w == 2560 && h == 1440);
        PTMCResolveOutputSize(2560, 1440, @"720p", 0, 0, &w, &h);
        assert(w == 1280 && h == 720);
        PTMCResolveOutputSize(1921, 1081, @"source", 0, 0, &w, &h);
        assert((w % 2) == 0 && (h % 2) == 0);
        PTMCResolveOutputSize(2560, 1440, @"custom", 1000, 1000, &w, &h);
        assert(w == 1000 && h == 562);

        assert(PTMCInspectPixelFormat(MTLPixelFormatBGRA8Unorm).supported);
        assert(!PTMCInspectPixelFormat(MTLPixelFormatBGRA8Unorm).isSRGB);
        assert(PTMCInspectPixelFormat(MTLPixelFormatBGRA8Unorm_sRGB).supported);
        assert(PTMCInspectPixelFormat(MTLPixelFormatBGRA8Unorm_sRGB).isSRGB);
        assert(!PTMCInspectPixelFormat(MTLPixelFormatR8Unorm).supported);

        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        assert(device != nil);
        id<MTLCommandQueue> queue = [device newCommandQueue];
        assert(queue != nil);

        run_conversion_case(device, queue, 1280, 720, 1280, 720, @"hevc", MTLPixelFormatBGRA8Unorm);
        run_conversion_case(device, queue, 1280, 720, 640, 360, @"hevc", MTLPixelFormatBGRA8Unorm);
        run_conversion_case(device, queue, 1280, 720, 1280, 720, @"hevc422", MTLPixelFormatBGRA8Unorm);
        run_conversion_case(device, queue, 1280, 720, 640, 360, @"hevc422", MTLPixelFormatBGRA8Unorm);
        run_conversion_case(device, queue, 1280, 720, 1280, 720, @"prores_hq", MTLPixelFormatBGRA8Unorm);
        run_conversion_case(device, queue, 1280, 720, 640, 360, @"prores_hq", MTLPixelFormatBGRA8Unorm);
        run_conversion_case(device, queue, 1280, 720, 1280, 720, @"hevc", MTLPixelFormatBGRA8Unorm_sRGB);

        printf("ALL test_ptmc_converter PASSED\n");
    }
    return 0;
}
