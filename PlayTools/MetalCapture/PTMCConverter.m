//
//  PTMCConverter.m
//  PlayTools
//

#import "PTMCConverter.h"
#import "PTMCConfig.h"
#import "PTMCPool.h"
#import <os/lock.h>
#import <stdatomic.h>

PTMCPixelFormatInfo PTMCInspectPixelFormat(MTLPixelFormat format) {
    switch (format) {
        case MTLPixelFormatBGRA8Unorm:
            return (PTMCPixelFormatInfo){ .supported = YES, .isSRGB = NO, .is10Bit = NO };
        case MTLPixelFormatBGRA8Unorm_sRGB:
            return (PTMCPixelFormatInfo){ .supported = YES, .isSRGB = YES, .is10Bit = NO };
        default:
            return (PTMCPixelFormatInfo){ .supported = NO, .isSRGB = NO, .is10Bit = NO };
    }
}

static const char *const kPTMCShaderSource =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "\n"
    "inline float3 linear_to_srgb(float3 x) {\n"
    "    float3 lo = x * 12.92;\n"
    "    float3 hi = 1.055 * pow(max(x, float3(0.0)), float3(1.0 / 2.4)) - 0.055;\n"
    "    return select(hi, lo, x <= float3(0.0031308));\n"
    "}\n"
    "\n"
    "inline float3 load_rgb(texture2d<float, access::read> src, uint2 p, bool sourceIsSRGB) {\n"
    "    float3 rgb = src.read(p).rgb;\n"
    "    return sourceIsSRGB ? linear_to_srgb(rgb) : rgb;\n"
    "}\n"
    "\n"
    "inline float luma709(float3 rgb) {\n"
    "    return (16.0/255.0) + (219.0/255.0) * dot(rgb, float3(0.2126, 0.7152, 0.0722));\n"
    "}\n"
    "\n"
    "kernel void ptmc_bgra_to_nv12(texture2d<float, access::read> src [[texture(0)]],\n"
    "                              texture2d<float, access::write> yPlane [[texture(1)]],\n"
    "                              texture2d<float, access::write> uvPlane [[texture(2)]],\n"
    "                              constant uint &sourceIsSRGB [[buffer(0)]],\n"
    "                              uint2 cid [[thread_position_in_grid]]) {\n"
    "    const uint width = src.get_width();\n"
    "    const uint height = src.get_height();\n"
    "    uint2 p0 = cid * 2u;\n"
    "    if (p0.x >= width || p0.y >= height) return;\n"
    "    uint2 p1 = uint2(min(p0.x + 1u, width - 1u), p0.y);\n"
    "    uint2 p2 = uint2(p0.x, min(p0.y + 1u, height - 1u));\n"
    "    uint2 p3 = uint2(p1.x, p2.y);\n"
    "    bool srgb = sourceIsSRGB != 0;\n"
    "    float3 r0 = load_rgb(src, p0, srgb);\n"
    "    float3 r1 = load_rgb(src, p1, srgb);\n"
    "    float3 r2 = load_rgb(src, p2, srgb);\n"
    "    float3 r3 = load_rgb(src, p3, srgb);\n"
    "    yPlane.write(float4(clamp(luma709(r0), 0.0, 1.0)), p0);\n"
    "    if (p1.x != p0.x) yPlane.write(float4(clamp(luma709(r1), 0.0, 1.0)), p1);\n"
    "    if (p2.y != p0.y) yPlane.write(float4(clamp(luma709(r2), 0.0, 1.0)), p2);\n"
    "    if (p3.x != p0.x && p3.y != p0.y) yPlane.write(float4(clamp(luma709(r3), 0.0, 1.0)), p3);\n"
    "    float3 avg = (r0 + r1 + r2 + r3) * 0.25;\n"
    "    float cb = (128.0/255.0) + (224.0/255.0) * dot(avg, float3(-0.114572, -0.385428, 0.5));\n"
    "    float cr = (128.0/255.0) + (224.0/255.0) * dot(avg, float3(0.5, -0.454153, -0.045847));\n"
    "    uvPlane.write(float4(clamp(cb, 0.0, 1.0), clamp(cr, 0.0, 1.0), 0.0, 1.0), cid);\n"
    "}\n"
    "\n"
    "kernel void ptmc_bgra_to_nv16(texture2d<float, access::read> src [[texture(0)]],\n"
    "                              texture2d<float, access::write> yPlane [[texture(1)]],\n"
    "                              texture2d<float, access::write> uvPlane [[texture(2)]],\n"
    "                              constant uint &sourceIsSRGB [[buffer(0)]],\n"
    "                              uint2 cid [[thread_position_in_grid]]) {\n"
    "    const uint width = src.get_width();\n"
    "    const uint height = src.get_height();\n"
    "    uint2 p0 = uint2(cid.x * 2u, cid.y);\n"
    "    if (p0.x >= width || p0.y >= height) return;\n"
    "    uint2 p1 = uint2(min(p0.x + 1u, width - 1u), p0.y);\n"
    "    bool srgb = sourceIsSRGB != 0;\n"
    "    float3 r0 = load_rgb(src, p0, srgb);\n"
    "    float3 r1 = load_rgb(src, p1, srgb);\n"
    "    yPlane.write(float4(clamp(luma709(r0), 0.0, 1.0)), p0);\n"
    "    if (p1.x != p0.x) yPlane.write(float4(clamp(luma709(r1), 0.0, 1.0)), p1);\n"
    "    float3 avg = (r0 + r1) * 0.5;\n"
    "    float cb = (128.0/255.0) + (224.0/255.0) * dot(avg, float3(-0.114572, -0.385428, 0.5));\n"
    "    float cr = (128.0/255.0) + (224.0/255.0) * dot(avg, float3(0.5, -0.454153, -0.045847));\n"
    "    uvPlane.write(float4(clamp(cb, 0.0, 1.0), clamp(cr, 0.0, 1.0), 0.0, 1.0), cid);\n"
    "}\n"
    "\n"
    "inline float3 sample_rgb(texture2d<float, access::sample> src, sampler smp, float2 uv, bool sourceIsSRGB) {\n"
    "    float3 rgb = src.sample(smp, uv).rgb;\n"
    "    return sourceIsSRGB ? linear_to_srgb(rgb) : rgb;\n"
    "}\n"
    "\n"
    "kernel void ptmc_bgra_to_nv12_scaled(texture2d<float, access::sample> src [[texture(0)]],\n"
    "                                     texture2d<float, access::write> yPlane [[texture(1)]],\n"
    "                                     texture2d<float, access::write> uvPlane [[texture(2)]],\n"
    "                                     constant uint &sourceIsSRGB [[buffer(0)]],\n"
    "                                     uint2 cid [[thread_position_in_grid]]) {\n"
    "    const uint width = yPlane.get_width();\n"
    "    const uint height = yPlane.get_height();\n"
    "    uint2 p0 = cid * 2u;\n"
    "    if (p0.x >= width || p0.y >= height) return;\n"
    "    uint2 p1 = uint2(min(p0.x + 1u, width - 1u), p0.y);\n"
    "    uint2 p2 = uint2(p0.x, min(p0.y + 1u, height - 1u));\n"
    "    uint2 p3 = uint2(p1.x, p2.y);\n"
    "    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);\n"
    "    float2 dims = float2(width, height);\n"
    "    bool srgb = sourceIsSRGB != 0;\n"
    "    float3 r0 = sample_rgb(src, smp, (float2(p0) + 0.5) / dims, srgb);\n"
    "    float3 r1 = sample_rgb(src, smp, (float2(p1) + 0.5) / dims, srgb);\n"
    "    float3 r2 = sample_rgb(src, smp, (float2(p2) + 0.5) / dims, srgb);\n"
    "    float3 r3 = sample_rgb(src, smp, (float2(p3) + 0.5) / dims, srgb);\n"
    "    yPlane.write(float4(clamp(luma709(r0), 0.0, 1.0)), p0);\n"
    "    if (p1.x != p0.x) yPlane.write(float4(clamp(luma709(r1), 0.0, 1.0)), p1);\n"
    "    if (p2.y != p0.y) yPlane.write(float4(clamp(luma709(r2), 0.0, 1.0)), p2);\n"
    "    if (p3.x != p0.x && p3.y != p0.y) yPlane.write(float4(clamp(luma709(r3), 0.0, 1.0)), p3);\n"
    "    float3 avg = (r0 + r1 + r2 + r3) * 0.25;\n"
    "    float cb = (128.0/255.0) + (224.0/255.0) * dot(avg, float3(-0.114572, -0.385428, 0.5));\n"
    "    float cr = (128.0/255.0) + (224.0/255.0) * dot(avg, float3(0.5, -0.454153, -0.045847));\n"
    "    uvPlane.write(float4(clamp(cb, 0.0, 1.0), clamp(cr, 0.0, 1.0), 0.0, 1.0), cid);\n"
    "}\n"
    "\n"
    "kernel void ptmc_bgra_to_nv16_scaled(texture2d<float, access::sample> src [[texture(0)]],\n"
    "                                     texture2d<float, access::write> yPlane [[texture(1)]],\n"
    "                                     texture2d<float, access::write> uvPlane [[texture(2)]],\n"
    "                                     constant uint &sourceIsSRGB [[buffer(0)]],\n"
    "                                     uint2 cid [[thread_position_in_grid]]) {\n"
    "    const uint width = yPlane.get_width();\n"
    "    const uint height = yPlane.get_height();\n"
    "    uint2 p0 = uint2(cid.x * 2u, cid.y);\n"
    "    if (p0.x >= width || p0.y >= height) return;\n"
    "    uint2 p1 = uint2(min(p0.x + 1u, width - 1u), p0.y);\n"
    "    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);\n"
    "    float2 dims = float2(width, height);\n"
    "    bool srgb = sourceIsSRGB != 0;\n"
    "    float3 r0 = sample_rgb(src, smp, (float2(p0) + 0.5) / dims, srgb);\n"
    "    float3 r1 = sample_rgb(src, smp, (float2(p1) + 0.5) / dims, srgb);\n"
    "    yPlane.write(float4(clamp(luma709(r0), 0.0, 1.0)), p0);\n"
    "    if (p1.x != p0.x) yPlane.write(float4(clamp(luma709(r1), 0.0, 1.0)), p1);\n"
    "    float3 avg = (r0 + r1) * 0.5;\n"
    "    float cb = (128.0/255.0) + (224.0/255.0) * dot(avg, float3(-0.114572, -0.385428, 0.5));\n"
    "    float cr = (128.0/255.0) + (224.0/255.0) * dot(avg, float3(0.5, -0.454153, -0.045847));\n"
    "    uvPlane.write(float4(clamp(cb, 0.0, 1.0), clamp(cr, 0.0, 1.0), 0.0, 1.0), cid);\n"
    "}\n"
    "\n"
    "kernel void ptmc_bgra_scale_copy(texture2d<float, access::sample> src [[texture(0)]],\n"
    "                                 texture2d<float, access::write> dst [[texture(1)]],\n"
    "                                 constant uint &sourceIsSRGB [[buffer(0)]],\n"
    "                                 uint2 gid [[thread_position_in_grid]]) {\n"
    "    const uint width = dst.get_width();\n"
    "    const uint height = dst.get_height();\n"
    "    if (gid.x >= width || gid.y >= height) return;\n"
    "    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);\n"
    "    float2 uv = (float2(gid) + 0.5) / float2(width, height);\n"
    "    float3 rgb = sample_rgb(src, smp, uv, sourceIsSRGB != 0);\n"
    "    dst.write(float4(rgb, 1.0), gid);\n"
    "}\n";

@interface PTMCConverter () {
    id<MTLComputePipelineState> _pipeline;
    BOOL _hevc;
    BOOL _hevc422;
    BOOL _scaling;
    os_unfair_lock _viewLock;
    NSMutableDictionary<NSNumber *, id<MTLTexture>> *_linearViewCache;
    atomic_uint_fast64_t _linearViewFrames;
}
@end

@implementation PTMCConverter

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                            sourceWidth:(NSUInteger)sourceWidth
                           sourceHeight:(NSUInteger)sourceHeight
                            outputWidth:(NSUInteger)outputWidth
                           outputHeight:(NSUInteger)outputHeight
                              codecName:(NSString *)codecName {
    self = [super init];
    if (!self) return nil;
    if (!device) return nil;

    _sourceWidth = sourceWidth;
    _sourceHeight = sourceHeight;
    _outputWidth = outputWidth;
    _outputHeight = outputHeight;
    _codecName = [PTMCNormalizeCodecName(codecName) copy];
    _hevc = PTMCCodecIsHEVC(_codecName);
    _hevc422 = PTMCCodecIsHEVC422(_codecName);
    _scaling = (sourceWidth != outputWidth || sourceHeight != outputHeight);
    _viewLock = OS_UNFAIR_LOCK_INIT;
    _linearViewCache = [NSMutableDictionary dictionaryWithCapacity:4];
    atomic_init(&_linearViewFrames, 0);

    if (!_hevc && !_scaling) {
        return self;
    }

    NSError *error = nil;
    NSString *source = [NSString stringWithUTF8String:kPTMCShaderSource];
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    if (!library) {
        NSLog(@"[PlayTools] [PTMC] Metal shader compile failed: %@", error);
        return nil;
    }

    NSString *fnName = nil;
    if (_hevc) {
        fnName = _hevc422
            ? (_scaling ? @"ptmc_bgra_to_nv16_scaled" : @"ptmc_bgra_to_nv16")
            : (_scaling ? @"ptmc_bgra_to_nv12_scaled" : @"ptmc_bgra_to_nv12");
    } else {
        fnName = @"ptmc_bgra_scale_copy";
    }

    id<MTLFunction> fn = [library newFunctionWithName:fnName];
    if (!fn) return nil;

    _pipeline = [device newComputePipelineStateWithFunction:fn error:&error];
    if (!_pipeline) {
        NSLog(@"[PlayTools] [PTMC] Compute pipeline creation failed (%@): %@", fnName, error);
        return nil;
    }
    return self;
}

- (uint64_t)linearViewFrames {
    return atomic_load_explicit(&_linearViewFrames, memory_order_relaxed);
}

- (nullable id<MTLTexture>)nativeLinearViewForTexture:(id<MTLTexture>)texture {
    if (!texture) return nil;
    NSNumber *key = @((uintptr_t)(__bridge void *)texture);

    if (!os_unfair_lock_trylock(&_viewLock)) {
        return nil;
    }
    id<MTLTexture> cached = _linearViewCache[key];
    if (cached) {
        os_unfair_lock_unlock(&_viewLock);
        return cached;
    }
    if (_linearViewCache.count >= 4) {
        os_unfair_lock_unlock(&_viewLock);
        return nil;
    }
    id<MTLTexture> view = [texture newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm];
    if (view) {
        _linearViewCache[key] = view;
    }
    os_unfair_lock_unlock(&_viewLock);
    return view;
}

- (BOOL)encodeConversionFromTexture:(id<MTLTexture>)texture
                         sourceSRGB:(BOOL)sourceSRGB
                           intoSlot:(PTMCSlot *)slot
                      commandBuffer:(id<MTLCommandBuffer>)commandBuffer {
    if (!texture || !slot || !commandBuffer) return NO;

    id<MTLTexture> sourceTex = texture;
    BOOL needsLinearToSRGB = sourceSRGB;
    if (needsLinearToSRGB && !_scaling && _hevc) {
        // Non-sRGB texture view reads raw sRGB storage bytes directly, skipping decode+re-encode.
        id<MTLTexture> view = [self nativeLinearViewForTexture:texture];
        if (view) {
            sourceTex = view;
            needsLinearToSRGB = NO;
            atomic_fetch_add_explicit(&_linearViewFrames, 1, memory_order_relaxed);
        }
    }

    if (_hevc) {
        if (!_pipeline || !slot.yTexture || !slot.uvTexture) return NO;
        id<MTLComputeCommandEncoder> encoder = [commandBuffer computeCommandEncoder];
        if (!encoder) return NO;
        encoder.label = @"PTMC HEVC Convert";
        [encoder setComputePipelineState:_pipeline];
        [encoder setTexture:sourceTex atIndex:0];
        [encoder setTexture:slot.yTexture atIndex:1];
        [encoder setTexture:slot.uvTexture atIndex:2];
        uint32_t srgbFlag = needsLinearToSRGB ? 1u : 0u;
        [encoder setBytes:&srgbFlag length:sizeof(srgbFlag) atIndex:0];
        NSUInteger w = _pipeline.threadExecutionWidth;
        NSUInteger h = MAX(1, _pipeline.maxTotalThreadsPerThreadgroup / w);
        MTLSize tg = MTLSizeMake(w, MIN(h, 16), 1);
        MTLSize grid = MTLSizeMake((_outputWidth + 1) / 2,
                                   _hevc422 ? _outputHeight : (_outputHeight + 1) / 2,
                                   1);
        [encoder dispatchThreads:grid threadsPerThreadgroup:tg];
        [encoder endEncoding];
        return YES;
    }

    if (_scaling) {
        if (!_pipeline || !slot.bgraTexture) return NO;
        id<MTLComputeCommandEncoder> encoder = [commandBuffer computeCommandEncoder];
        if (!encoder) return NO;
        encoder.label = @"PTMC ProRes Scale";
        [encoder setComputePipelineState:_pipeline];
        [encoder setTexture:sourceTex atIndex:0];
        [encoder setTexture:slot.bgraTexture atIndex:1];
        uint32_t srgbFlag = needsLinearToSRGB ? 1u : 0u;
        [encoder setBytes:&srgbFlag length:sizeof(srgbFlag) atIndex:0];
        NSUInteger w = _pipeline.threadExecutionWidth;
        NSUInteger h = MAX(1, _pipeline.maxTotalThreadsPerThreadgroup / w);
        [encoder dispatchThreads:MTLSizeMake(_outputWidth, _outputHeight, 1)
           threadsPerThreadgroup:MTLSizeMake(w, MIN(h, 16), 1)];
        [encoder endEncoding];
        return YES;
    }

    if (!slot.bgraTexture) return NO;
    id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
    if (!blit) return NO;
    blit.label = @"PTMC ProRes Copy";
    [blit copyFromTexture:sourceTex
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(_outputWidth, _outputHeight, 1)
                toTexture:slot.bgraTexture
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    return YES;
}

- (void)invalidate {
    os_unfair_lock_lock(&_viewLock);
    [_linearViewCache removeAllObjects];
    os_unfair_lock_unlock(&_viewLock);
    _pipeline = nil;
}

@end
