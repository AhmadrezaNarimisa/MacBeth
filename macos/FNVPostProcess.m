// Shared Metal post-processing present hook for mtld3d (Stage 4):
// SMAA 1x, FXAA, MetalFX Spatial upscaling, LSFG 3.1 frame generation, and FNV_RECORD.
// Keeps all product post-processing inside this repo while mtld3d carries
// only a tiny optional C present callback.
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include "FNVAppleFG.h"
#include "FNVDisplay.h"
#include "FNVLSFG.h"
#include "FNVPostProcess.h"

extern int fnv_display_refresh(void);
extern int fnv_display_vsync(void) __attribute__((weak));
extern int fnv_display_max_fps(void) __attribute__((weak));
extern unsigned fnv_display_scale_percent(void) __attribute__((weak));
extern int fnv_graphics_upscaler(void);
extern int fnv_graphics_aa(void);
extern int fnv_graphics_sharpness(void) __attribute__((weak));
extern int d3d9_mtld3d_scene_cas_active(void) __attribute__((weak));
// SceneFX cache teardown (macos/FNVSceneFX.m). Weak so probe builds, which do not link it, still work.
extern void fnv_scene_fx_reset(void) __attribute__((weak));

// Native ReShade runtime (Stage R1B / R2B). Weak so probe builds, which do not
// link macos/FNVReShade.m, keep working unchanged.
extern void fnv_reshade_reset(void) __attribute__((weak));
extern int fnv_reshade_is_enabled(void) __attribute__((weak));
extern int fnv_reshade_effects_toggled(void) __attribute__((weak));
extern void *fnv_reshade_apply(void *device, void *cmd_buf, void *source_tex, double dt_seconds) __attribute__((weak));
extern int fnv_reshade_overlay_is_visible(void) __attribute__((weak));
extern int fnv_reshade_overlay_wants_present(void) __attribute__((weak));
extern void fnv_reshade_draw_overlay(void *device, void *cmd_buf, void *target_tex,
                                     float display_w, float display_h, float scale_factor, float dt_sec) __attribute__((weak));

// Scene depth (Stage R3B): mtld3d captures the scene depth on request; ReShade
// binds it to DEPTH textures and drives the DisplayDepth preview. Weak: older
// libmtld3d.dylib builds and ABI < 3 bridges lack these entry points.
extern void d3d9_mtld3d_set_depth_capture(int enabled) __attribute__((weak));
extern void *d3d9_mtld3d_get_present_depth(void) __attribute__((weak));
extern void d3d9_mtld3d_set_scene_color_capture(int enabled) __attribute__((weak));
extern void *d3d9_mtld3d_get_present_scene_color(void) __attribute__((weak));
typedef struct {
    void *scaler;
    uint32_t input_width;
    uint32_t input_height;
    uint32_t output_width;
    uint32_t output_height;
    float jitter_x;
    float jitter_y;
} PPPresentTemporalInfo;
extern int d3d9_mtld3d_get_present_temporal_info(PPPresentTemporalInfo *out) __attribute__((weak));
extern int fnv_reshade_needs_depth(void) __attribute__((weak));
extern int fnv_reshade_depth_preview(void) __attribute__((weak));
extern void *fnv_reshade_apply_with_depth(void *device, void *cmd_buf, void *source_tex, void *depth_tex,
                                          double dt_seconds) __attribute__((weak));

// Scene camera snapshots for Apple Frame Gen MetalFX Camera mode (Stage 1).
// Mirrors Mtld3dSceneCamera layout in upstream/recomp/host/scene_camera.h; weak so probe builds link.
typedef struct {
    float view_proj[16];
    double pos[3];
    float cam[15];
    uint32_t has_vp;
    uint32_t has_cam;
    uint32_t scene_w;
    uint32_t scene_h;
} PPSceneCamera;
extern int macbeth_scene_camera_supported(void) __attribute__((weak));
extern int macbeth_scene_camera_consume_present(PPSceneCamera *out) __attribute__((weak));

// ---- Per-device cached pipelines & render targets (presenter thread only) ----------------------
static id<MTLDevice> pp_dev;
static id<MTLRenderPipelineState> pp_blit_pso;
static id<MTLSamplerState> pp_nearest_samp, pp_linear_samp;

static id<MTLRenderPipelineState> pp_smaa_edge_pso, pp_smaa_weight_pso, pp_smaa_blend_pso;
static id<MTLTexture> pp_smaa_edges, pp_smaa_weights, pp_smaa_out;
static int pp_smaa_failed;

static id<MTLRenderPipelineState> pp_fxaa_pso;
static id<MTLTexture> pp_fxaa_out;
static int pp_fxaa_failed;

static id<MTLRenderPipelineState> pp_cas_pso;
static id<MTLTexture> pp_cas_out;
static int pp_cas_failed;

static id<MTLFXSpatialScaler> pp_mfx_scaler;
static id<MTLTexture> pp_mfx_out;
static NSUInteger pp_mfx_in_w, pp_mfx_in_h, pp_mfx_out_w, pp_mfx_out_h;
static MTLPixelFormat pp_mfx_in_fmt;

// Stashed across phase 0 -> phase 1 when Frame Generation presents extra drawable(s)
static os_unfair_lock pp_p1_lock = OS_UNFAIR_LOCK_INIT;
static uint32_t pp_p1_gen;
static id<MTLTexture> pp_lsfg_real_tex;
static id<MTLTexture> pp_lsfg_real_copy;
static int pp_lsfg_extra_count;
static double pp_lsfg_second_min_dur;
static uint64_t pp_lsfg_last_ns;
static double pp_lsfg_ema_dt = 1.0 / 60.0;
static int pp_logged_active;
static uint64_t pp_reshade_last_ns;
static uint64_t pp_overlay_last_ns;
// Last scene depth / pre-HUD scene color capture state sent to mtld3d (-1: not sent since device changed).
static int pp_depth_capture_sent = -1;
static int pp_scene_color_capture_sent = -1;

// FNV_TRACE_PP=1 logs which passes went straight into the drawable (see the test harness).
static int pp_trace(void) { static int t = -1; if (t < 0) t = getenv("FNV_TRACE_PP") != NULL; return t; }

static void pp_reset_device(id<MTLDevice> dev) {
    if (pp_dev == dev) return;
    pp_dev = dev;
    pp_depth_capture_sent = -1;
    pp_scene_color_capture_sent = -1;
    if (d3d9_mtld3d_set_depth_capture) d3d9_mtld3d_set_depth_capture(0);
    if (d3d9_mtld3d_set_scene_color_capture) d3d9_mtld3d_set_scene_color_capture(0);
    pp_blit_pso = nil;
    pp_nearest_samp = nil;
    pp_linear_samp = nil;
    pp_smaa_edge_pso = nil; pp_smaa_weight_pso = nil; pp_smaa_blend_pso = nil;
    pp_smaa_edges = nil; pp_smaa_weights = nil; pp_smaa_out = nil;
    pp_smaa_failed = 0;
    pp_fxaa_pso = nil; pp_fxaa_out = nil; pp_fxaa_failed = 0;
    pp_cas_pso = nil; pp_cas_out = nil; pp_cas_failed = 0;
    pp_mfx_scaler = nil; pp_mfx_out = nil;
    pp_mfx_in_w = pp_mfx_in_h = pp_mfx_out_w = pp_mfx_out_h = 0;
    os_unfair_lock_lock(&pp_p1_lock);
    pp_p1_gen++;
    pp_lsfg_real_tex = nil;
    pp_lsfg_extra_count = 0;
    os_unfair_lock_unlock(&pp_p1_lock);
    pp_lsfg_real_copy = nil;
    pp_lsfg_last_ns = 0;
    fnv_lsfg_reset();
    fnv_apple_fg_reset();
    if (fnv_reshade_reset) fnv_reshade_reset();
    // SceneFX caches its library, pipelines and intermediates per device: drop them with the device
    // so a new one cannot keep an old MTLDevice alive (macos/FNVSceneFX.m). Weak for probe builds.
    if (fnv_scene_fx_reset) fnv_scene_fx_reset();
}

static id<MTLTexture> pp_make_rt(id<MTLDevice> dev, MTLPixelFormat pf, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf
                                                                                  width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:td];
}

static int pp_ensure_common(id<MTLDevice> dev, MTLPixelFormat dstFmt) {
    if (!pp_nearest_samp) {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
        pp_nearest_samp = [dev newSamplerStateWithDescriptor:sd];
        sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
        pp_linear_samp = [dev newSamplerStateWithDescriptor:sd];
    }
    if (pp_blit_pso) return 1;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct BV { float4 p [[position]]; float2 uv; };\n"
        "vertex BV pp_vs(uint i [[vertex_id]]) {\n"
        "  float2 q = float2((i << 1) & 2, i & 2);\n"
        "  BV v; v.p = float4(q * 2.0 - 1.0, 0.0, 1.0); v.p.y = -v.p.y; v.uv = q; return v;\n"
        "}\n"
        "fragment float4 pp_blit_fs(BV v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n"
        "  return t.sample(s, v.uv);\n"
        "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) {
        fprintf(stderr, "[mtld3d-pp] blit shader error: %s\n", err.localizedDescription.UTF8String);
        return 0;
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"pp_vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"pp_blit_fs"];
    d.colorAttachments[0].pixelFormat = dstFmt;
    pp_blit_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pp_blit_pso) {
        fprintf(stderr, "[mtld3d-pp] blit PSO error: %s\n", err.localizedDescription.UTF8String);
        return 0;
    }
    return 1;
}

static void pp_blit(id<MTLCommandBuffer> cb, id<MTLTexture> src, id<MTLTexture> dst, int linear) {
    // Identical single-sample targets with no framebuffer restriction: a blit encoder copy is the
    // cheapest way to move the pixels (no render pass, no pipeline, no sample round-trip). A
    // CAMetalLayer drawable is framebufferOnly by default, so it never takes this path.
    if (src && dst && src != dst && src.width == dst.width && src.height == dst.height &&
        src.pixelFormat == dst.pixelFormat && src.sampleCount == 1 && dst.sampleCount == 1 &&
        !src.framebufferOnly && !dst.framebufferOnly) {
        id<MTLBlitCommandEncoder> bc = [cb blitCommandEncoder];
        if (bc) {
            [bc copyFromTexture:src sourceSlice:0 sourceLevel:0
                   sourceOrigin:MTLOriginMake(0, 0, 0)
                     sourceSize:MTLSizeMake(src.width, src.height, 1)
                      toTexture:dst destinationSlice:0 destinationLevel:0
              destinationOrigin:MTLOriginMake(0, 0, 0)];
            [bc endEncoding];
            return;
        }
    }
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    if (!e) return;
    [e setRenderPipelineState:pp_blit_pso];
    [e setFragmentTexture:src atIndex:0];
    [e setFragmentSamplerState:(linear ? pp_linear_samp : pp_nearest_samp) atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

// ---- CPU frame pacer (VSync Off + explicit FPS cap) --------------------------------------------
// A deadline pacer that sleeps with mach_wait_until() and finishes the last stretch with a
// sub-millisecond yield-spin. CoreAnimation's presentDrawable:afterMinimumDuration: snaps to
// hardware vblanks and adds compositor latency, so with VSync off the frame rate has to be held on
// the CPU instead.
static void pp_pace_cpu(int target_fps) {
    if (target_fps <= 0) return;
    static mach_timebase_info_data_t tb;
    static uint64_t prev_ns;
    static int prev_fps;
    if (tb.denom == 0) mach_timebase_info(&tb);
    const uint64_t step_ns = 1000000000ull / (uint64_t)target_fps;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    // A new target FPS, the first frame, or a long stall (alt-tab, level load) re-anchors the pacer
    // instead of trying to catch up: a burst of frames after a hitch is worse than a dropped one.
    if (!prev_ns || target_fps != prev_fps || now > prev_ns + 2ull * step_ns) {
        prev_ns = now;
        prev_fps = target_fps;
        return;
    }
    const uint64_t target = prev_ns + step_ns;
    if (now < target) {
        const uint64_t rem = target - now;
        if (rem > 1500000ull) {
            const uint64_t sleep_ns = rem - 1500000ull;
            const uint64_t sleep_ticks = (uint64_t)((double)sleep_ns * (double)tb.denom / (double)tb.numer);
            mach_wait_until(mach_absolute_time() + sleep_ticks);
        }
        while (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < target) {
#if defined(__aarch64__)
            __asm__ __volatile__("yield");
#endif
        }
        prev_ns = target;
    } else {
        prev_ns = now;                               // late: never accumulate a debt
    }
}

// ---- Recorder (FNV_RECORD=<file.mov>, FNV_RECORD_SIZE=WxH) ------------------------------------
static AVAssetWriter *pp_rec_writer;
static AVAssetWriterInput *pp_rec_input;
static AVAssetWriterInputPixelBufferAdaptor *pp_rec_adaptor;
static CVMetalTextureCacheRef pp_rec_cache;
static dispatch_queue_t pp_rec_q;
static uint64_t pp_rec_t0, pp_rec_frames, pp_rec_dropped;
static int pp_rec_w, pp_rec_h, pp_rec_on, pp_rec_tried;

static void pp_rec_finish(void) {
    if (!pp_rec_on) return;
    pp_rec_on = 0;
    dispatch_sync(pp_rec_q, ^{});
    [pp_rec_input markAsFinished];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [pp_rec_writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
    fprintf(stderr, "[rec] finished %s: %llu frames, %llu dropped, status %ld\n",
            pp_rec_writer.outputURL.path.UTF8String,
            (unsigned long long)pp_rec_frames, (unsigned long long)pp_rec_dropped,
            (long)pp_rec_writer.status);
}

static void pp_rec_init(id<MTLDevice> dev) {
    if (pp_rec_tried) return;
    pp_rec_tried = 1;
    const char *path = getenv("FNV_RECORD");
    if (!path || !path[0]) return;
    pp_rec_w = 1920; pp_rec_h = 1080;
    const char *sz = getenv("FNV_RECORD_SIZE");
    if (sz) sscanf(sz, "%dx%d", &pp_rec_w, &pp_rec_h);
    NSURL *url = [NSURL fileURLWithPath:@(path)];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    NSError *err = nil;
    pp_rec_writer = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeQuickTimeMovie error:&err];
    if (!pp_rec_writer) { fprintf(stderr, "[rec] %s\n", err.localizedDescription.UTF8String); return; }
    pp_rec_writer.movieFragmentInterval = CMTimeMake(5, 1);
    NSDictionary *vs = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(pp_rec_w),
        AVVideoHeightKey: @(pp_rec_h),
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(16000000),
            AVVideoExpectedSourceFrameRateKey: @60,
            AVVideoMaxKeyFrameIntervalKey: @120,
        },
    };
    pp_rec_input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:vs];
    pp_rec_input.expectsMediaDataInRealTime = YES;
    pp_rec_adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:pp_rec_input
        sourcePixelBufferAttributes:@{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey: @(pp_rec_w),
            (id)kCVPixelBufferHeightKey: @(pp_rec_h),
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        }];
    [pp_rec_writer addInput:pp_rec_input];
    if (![pp_rec_writer startWriting]) {
        fprintf(stderr, "[rec] startWriting: %s\n", pp_rec_writer.error.localizedDescription.UTF8String);
        return;
    }
    [pp_rec_writer startSessionAtSourceTime:kCMTimeZero];
    CVMetalTextureCacheCreate(NULL, NULL, dev, NULL, &pp_rec_cache);
    pp_rec_q = dispatch_queue_create("fnv.mtld3d.rec", DISPATCH_QUEUE_SERIAL);
    pp_rec_on = 1;
    atexit(pp_rec_finish);
    fprintf(stderr, "[rec] recording %dx%d to %s (mtld3d)\n", pp_rec_w, pp_rec_h, path);
}

static void pp_rec_frame(id<MTLDevice> dev, id<MTLCommandBuffer> cb, id<MTLTexture> src) {
    if (!pp_rec_tried) pp_rec_init(dev);
    if (!pp_rec_on || !src || src.sampleCount > 1) return;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!pp_rec_t0) pp_rec_t0 = now;
    if (!pp_rec_input.readyForMoreMediaData || !pp_rec_adaptor.pixelBufferPool) { pp_rec_dropped++; return; }
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, pp_rec_adaptor.pixelBufferPool, &pb) != kCVReturnSuccess) {
        pp_rec_dropped++; return;
    }
    CVMetalTextureRef mt = NULL;
    CVMetalTextureCacheCreateTextureFromImage(NULL, pp_rec_cache, pb, NULL, MTLPixelFormatBGRA8Unorm,
                                              (size_t)pp_rec_w, (size_t)pp_rec_h, 0, &mt);
    id<MTLTexture> dst = mt ? CVMetalTextureGetTexture(mt) : nil;
    if (!dst) { if (mt) CFRelease(mt); CVPixelBufferRelease(pb); pp_rec_dropped++; return; }
    pp_blit(cb, src, dst, 1);
    CMTime t = CMTimeMake((int64_t)((now - pp_rec_t0) / 1000), 1000000);
    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
        (void)b;
        dispatch_async(pp_rec_q, ^{
            if (pp_rec_on && pp_rec_input.readyForMoreMediaData &&
                [pp_rec_adaptor appendPixelBuffer:pb withPresentationTime:t]) pp_rec_frames++;
            else pp_rec_dropped++;
            CFRelease(mt); CVPixelBufferRelease(pb);
        });
    }];
}

// ---- SMAA 1x -----------------------------------------------------------------------------------
static int pp_smaa_ensure(id<MTLDevice> dev) {
    if (pp_smaa_failed) return 0;
    if (pp_smaa_edge_pso) return 1;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct SV { float4 p [[position]]; float2 uv; };\n"
        "vertex SV smaa_vs(uint i [[vertex_id]]) {\n"
        "  float2 q = float2((i << 1) & 2, i & 2);\n"
        "  SV v; v.p = float4(q * 2.0 - 1.0, 0.0, 1.0); v.p.y = -v.p.y; v.uv = q; return v;\n"
        "}\n"
        "static inline float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }\n"
        "static inline float edge_delta(float3 a, float3 b) {\n"
        "  float3 d = abs(a - b);\n"
        "  return max(abs(luma(a) - luma(b)), 0.5 * max(d.r, max(d.g, d.b)));\n"
        "}\n"
        "fragment float2 smaa_edge_fs(SV v [[stage_in]], texture2d<float> col [[texture(0)]], sampler sN [[sampler(0)]]) {\n"
        "  float2 px = 1.0 / float2(col.get_width(), col.get_height());\n"
        "  float3 c = col.sample(sN, v.uv).rgb;\n"
        "  float3 cL = col.sample(sN, v.uv + float2(-px.x, 0.0)).rgb;\n"
        "  float3 cT = col.sample(sN, v.uv + float2(0.0, -px.y)).rgb;\n"
        "  float dL = edge_delta(c, cL);\n"
        "  float dT = edge_delta(c, cT);\n"
        "  if (dL < 0.08 && dT < 0.08) return float2(0.0);\n"
        "  float3 cR = col.sample(sN, v.uv + float2(px.x, 0.0)).rgb;\n"
        "  float3 cB = col.sample(sN, v.uv + float2(0.0, px.y)).rgb;\n"
        "  float3 cLL = col.sample(sN, v.uv + float2(-2.0 * px.x, 0.0)).rgb;\n"
        "  float3 cTT = col.sample(sN, v.uv + float2(0.0, -2.0 * px.y)).rgb;\n"
        "  float dR = edge_delta(c, cR), dB = edge_delta(c, cB);\n"
        "  float dLL = edge_delta(cL, cLL), dTT = edge_delta(cT, cTT);\n"
        "  float maxCross = max(max(dL, dR), max(dT, dB));\n"
        "  float eH = (dT >= 0.08 && dT >= 0.5 * max(maxCross, dTT)) ? 1.0 : 0.0;\n"
        "  float eV = (dL >= 0.08 && dL >= 0.5 * max(maxCross, dLL)) ? 1.0 : 0.0;\n"
        "  return float2(eH, eV);\n"
        "}\n"
        "fragment float4 smaa_weight_fs(SV v [[stage_in]], texture2d<float> edges [[texture(0)]], sampler sN [[sampler(0)]]) {\n"
        "  float2 px = 1.0 / float2(edges.get_width(), edges.get_height());\n"
        "  float2 e = edges.sample(sN, v.uv).rg;\n"
        "  float4 w = float4(0.0);\n"
        "  if (e.r > 0.5) {\n"
        "    float d1 = 0.0, d2 = 0.0;\n"
        "    for (int k = 1; k < 16; k++) {\n"
        "      if (edges.sample(sN, v.uv + float2(-float(k) * px.x, 0.0)).r <= 0.5) break;\n"
        "      d1 += 1.0;\n"
        "    }\n"
        "    for (int k = 1; k < 16; k++) {\n"
        "      if (edges.sample(sN, v.uv + float2(float(k) * px.x, 0.0)).r <= 0.5) break;\n"
        "      d2 += 1.0;\n"
        "    }\n"
        "    float cTL = edges.sample(sN, v.uv + float2(-d1 * px.x, -px.y)).g;\n"
        "    float cBL = edges.sample(sN, v.uv + float2(-d1 * px.x, 0.0)).g;\n"
        "    float cTR = edges.sample(sN, v.uv + float2((d2 + 1.0) * px.x, -px.y)).g;\n"
        "    float cBR = edges.sample(sN, v.uv + float2((d2 + 1.0) * px.x, 0.0)).g;\n"
        "    float y1 = (cBL > 0.5 && cTL < 0.5) ? 0.5 : ((cTL > 0.5 && cBL < 0.5) ? -0.5 : 0.0);\n"
        "    float y2 = (cBR > 0.5 && cTR < 0.5) ? 0.5 : ((cTR > 0.5 && cBR < 0.5) ? -0.5 : 0.0);\n"
        "    float len = d1 + d2 + 1.0;\n"
        "    float y = mix(y1, y2, (d1 + 0.5) / len);\n"
        "    if (y1 * y2 > 0.0) y *= 0.25;\n"
        "    w.r = max(y, 0.0); w.g = max(-y, 0.0);\n"
        "  }\n"
        "  if (e.g > 0.5) {\n"
        "    float d1 = 0.0, d2 = 0.0;\n"
        "    for (int k = 1; k < 16; k++) {\n"
        "      if (edges.sample(sN, v.uv + float2(0.0, -float(k) * px.y)).g <= 0.5) break;\n"
        "      d1 += 1.0;\n"
        "    }\n"
        "    for (int k = 1; k < 16; k++) {\n"
        "      if (edges.sample(sN, v.uv + float2(0.0, float(k) * px.y)).g <= 0.5) break;\n"
        "      d2 += 1.0;\n"
        "    }\n"
        "    float cLT = edges.sample(sN, v.uv + float2(-px.x, -d1 * px.y)).r;\n"
        "    float cRT = edges.sample(sN, v.uv + float2(0.0, -d1 * px.y)).r;\n"
        "    float cLB = edges.sample(sN, v.uv + float2(-px.x, (d2 + 1.0) * px.y)).r;\n"
        "    float cRB = edges.sample(sN, v.uv + float2(0.0, (d2 + 1.0) * px.y)).r;\n"
        "    float x1 = (cRT > 0.5 && cLT < 0.5) ? 0.5 : ((cLT > 0.5 && cRT < 0.5) ? -0.5 : 0.0);\n"
        "    float x2 = (cRB > 0.5 && cLB < 0.5) ? 0.5 : ((cLB > 0.5 && cRB < 0.5) ? -0.5 : 0.0);\n"
        "    float len = d1 + d2 + 1.0;\n"
        "    float x = mix(x1, x2, (d1 + 0.5) / len);\n"
        "    if (x1 * x2 > 0.0) x *= 0.25;\n"
        "    w.b = max(x, 0.0); w.a = max(-x, 0.0);\n"
        "  }\n"
        "  return w;\n"
        "}\n"
        "fragment float4 smaa_blend_fs(SV v [[stage_in]], texture2d<float> col [[texture(0)]],\n"
        "                              texture2d<float> weights [[texture(1)]],\n"
        "                              sampler sN [[sampler(0)]], sampler sL [[sampler(1)]]) {\n"
        "  float2 px = 1.0 / float2(col.get_width(), col.get_height());\n"
        "  float2 w0 = weights.sample(sN, v.uv).rb;\n"
        "  float wTop = w0.x, wLeft = w0.y;\n"
        "  float wBot = weights.sample(sN, v.uv + float2(0.0, px.y)).g;\n"
        "  float wRight = weights.sample(sN, v.uv + float2(px.x, 0.0)).a;\n"
        "  float hMax = max(wTop, wBot), vMax = max(wLeft, wRight);\n"
        "  if (hMax < 1e-5 && vMax < 1e-5) return col.sample(sN, v.uv);\n"
        "  if (hMax > vMax) {\n"
        "    float s = wTop + wBot;\n"
        "    float4 c1 = col.sample(sL, v.uv + float2(0.0, -wTop * px.y));\n"
        "    float4 c2 = col.sample(sL, v.uv + float2(0.0, wBot * px.y));\n"
        "    return (c1 * wTop + c2 * wBot) / s;\n"
        "  } else {\n"
        "    float s = wLeft + wRight;\n"
        "    float4 c1 = col.sample(sL, v.uv + float2(-wLeft * px.x, 0.0));\n"
        "    float4 c2 = col.sample(sL, v.uv + float2(wRight * px.x, 0.0));\n"
        "    return (c1 * wLeft + c2 * wRight) / s;\n"
        "  }\n"
        "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) {
        fprintf(stderr, "[mtld3d-pp] SMAA shader error: %s\n", err.localizedDescription.UTF8String);
        pp_smaa_failed = 1;
        return 0;
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"smaa_vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"smaa_edge_fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRG8Unorm;
    pp_smaa_edge_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pp_smaa_edge_pso) { pp_smaa_failed = 1; return 0; }
    d.fragmentFunction = [lib newFunctionWithName:@"smaa_weight_fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    pp_smaa_weight_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pp_smaa_weight_pso) { pp_smaa_edge_pso = nil; pp_smaa_failed = 1; return 0; }
    d.fragmentFunction = [lib newFunctionWithName:@"smaa_blend_fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pp_smaa_blend_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pp_smaa_blend_pso) { pp_smaa_edge_pso = nil; pp_smaa_weight_pso = nil; pp_smaa_failed = 1; return 0; }
    return 1;
}

// dst != nil renders the final SMAA pass straight into that texture (no intermediate, no blit).
static id<MTLTexture> pp_run_smaa_to(id<MTLDevice> dev, id<MTLCommandBuffer> cb, id<MTLTexture> src,
                                     id<MTLTexture> dst) {
    if (!src || src.pixelFormat != MTLPixelFormatBGRA8Unorm || !pp_smaa_ensure(dev)) return src;
    NSUInteger w = src.width, h = src.height;
    if (!pp_smaa_edges || pp_smaa_edges.width != w || pp_smaa_edges.height != h) {
        pp_smaa_edges = pp_make_rt(dev, MTLPixelFormatRG8Unorm, w, h);
        pp_smaa_weights = pp_make_rt(dev, MTLPixelFormatRGBA8Unorm, w, h);
    }
    if (!dst && (!pp_smaa_out || pp_smaa_out.width != w || pp_smaa_out.height != h)) {
        pp_smaa_out = pp_make_rt(dev, MTLPixelFormatBGRA8Unorm, w, h);
    }
    if (!pp_smaa_edges || !pp_smaa_weights || (!pp_smaa_out && !dst)) return src;
    id<MTLTexture> out_tex = dst ?: pp_smaa_out;

    MTLRenderPassDescriptor *rp1 = [MTLRenderPassDescriptor renderPassDescriptor];
    rp1.colorAttachments[0].texture = pp_smaa_edges;
    rp1.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp1.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e1 = [cb renderCommandEncoderWithDescriptor:rp1];
    [e1 setRenderPipelineState:pp_smaa_edge_pso];
    [e1 setFragmentTexture:src atIndex:0];
    [e1 setFragmentSamplerState:pp_nearest_samp atIndex:0];
    [e1 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e1 endEncoding];

    MTLRenderPassDescriptor *rp2 = [MTLRenderPassDescriptor renderPassDescriptor];
    rp2.colorAttachments[0].texture = pp_smaa_weights;
    rp2.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp2.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e2 = [cb renderCommandEncoderWithDescriptor:rp2];
    [e2 setRenderPipelineState:pp_smaa_weight_pso];
    [e2 setFragmentTexture:pp_smaa_edges atIndex:0];
    [e2 setFragmentSamplerState:pp_nearest_samp atIndex:0];
    [e2 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e2 endEncoding];

    MTLRenderPassDescriptor *rp3 = [MTLRenderPassDescriptor renderPassDescriptor];
    rp3.colorAttachments[0].texture = out_tex;
    rp3.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp3.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e3 = [cb renderCommandEncoderWithDescriptor:rp3];
    [e3 setRenderPipelineState:pp_smaa_blend_pso];
    [e3 setFragmentTexture:src atIndex:0];
    [e3 setFragmentTexture:pp_smaa_weights atIndex:1];
    [e3 setFragmentSamplerState:pp_nearest_samp atIndex:0];
    [e3 setFragmentSamplerState:pp_linear_samp atIndex:1];
    [e3 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e3 endEncoding];

    return out_tex;
}

// ---- FXAA --------------------------------------------------------------------------------------
static int pp_fxaa_ensure(id<MTLDevice> dev) {
    if (pp_fxaa_failed) return 0;
    if (pp_fxaa_pso) return 1;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct SV { float4 p [[position]]; float2 uv; };\n"
        "vertex SV fxaa_vs(uint i [[vertex_id]]) {\n"
        "  float2 q = float2((i << 1) & 2, i & 2);\n"
        "  SV v; v.p = float4(q * 2.0 - 1.0, 0.0, 1.0); v.p.y = -v.p.y; v.uv = q; return v;\n"
        "}\n"
        "static inline float fxaa_luma(float3 c) { return dot(c, float3(0.299, 0.587, 0.114)); }\n"
        "fragment float4 fxaa_fs(SV v [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {\n"
        "  float2 rcp = 1.0 / float2(tex.get_width(), tex.get_height());\n"
        "  float3 rgbM  = tex.sample(s, v.uv).rgb;\n"
        "  float3 rgbNW = tex.sample(s, v.uv + float2(-1.0, -1.0) * rcp).rgb;\n"
        "  float3 rgbNE = tex.sample(s, v.uv + float2( 1.0, -1.0) * rcp).rgb;\n"
        "  float3 rgbSW = tex.sample(s, v.uv + float2(-1.0,  1.0) * rcp).rgb;\n"
        "  float3 rgbSE = tex.sample(s, v.uv + float2( 1.0,  1.0) * rcp).rgb;\n"
        "  float lM = fxaa_luma(rgbM), lNW = fxaa_luma(rgbNW), lNE = fxaa_luma(rgbNE);\n"
        "  float lSW = fxaa_luma(rgbSW), lSE = fxaa_luma(rgbSE);\n"
        "  float lMin = min(lM, min(min(lNW, lNE), min(lSW, lSE)));\n"
        "  float lMax = max(lM, max(max(lNW, lNE), max(lSW, lSE)));\n"
        "  if (lMax - lMin < max(0.0312, lMax * 0.125)) return float4(rgbM, 1.0);\n"
        "  float2 dir = float2(-((lNW + lNE) - (lSW + lSE)), ((lNW + lSW) - (lNE + lSE)));\n"
        "  float dirReduce = max((lNW + lNE + lSW + lSE) * (0.25 * (1.0 / 8.0)), 1.0 / 128.0);\n"
        "  float rcpDirMin = 1.0 / (min(abs(dir.x), abs(dir.y)) + dirReduce);\n"
        "  dir = clamp(dir * rcpDirMin, float2(-8.0), float2(8.0)) * rcp;\n"
        "  float3 rgbA = 0.5 * (tex.sample(s, v.uv + dir * (1.0 / 3.0 - 0.5)).rgb +\n"
        "                      tex.sample(s, v.uv + dir * (2.0 / 3.0 - 0.5)).rgb);\n"
        "  float3 rgbB = rgbA * 0.5 + 0.25 * (tex.sample(s, v.uv + dir * -0.5).rgb +\n"
        "                                     tex.sample(s, v.uv + dir *  0.5).rgb);\n"
        "  float lB = fxaa_luma(rgbB);\n"
        "  return float4((lB < lMin || lB > lMax) ? rgbA : rgbB, 1.0);\n"
        "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) { pp_fxaa_failed = 1; return 0; }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"fxaa_vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"fxaa_fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pp_fxaa_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pp_fxaa_pso) { pp_fxaa_failed = 1; return 0; }
    return 1;
}

// dst != nil renders FXAA straight into that texture (no intermediate, no blit).
static id<MTLTexture> pp_run_fxaa_to(id<MTLDevice> dev, id<MTLCommandBuffer> cb, id<MTLTexture> src,
                                     id<MTLTexture> dst) {
    if (!src || src.pixelFormat != MTLPixelFormatBGRA8Unorm || !pp_fxaa_ensure(dev)) return src;
    NSUInteger w = src.width, h = src.height;
    if (!dst && (!pp_fxaa_out || pp_fxaa_out.width != w || pp_fxaa_out.height != h)) {
        pp_fxaa_out = pp_make_rt(dev, MTLPixelFormatBGRA8Unorm, w, h);
    }
    if (!pp_fxaa_out && !dst) return src;
    id<MTLTexture> out_tex = dst ?: pp_fxaa_out;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = out_tex;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:pp_fxaa_pso];
    [e setFragmentTexture:src atIndex:0];
    [e setFragmentSamplerState:pp_linear_samp atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    return out_tex;
}

// ---- FidelityFX CAS (Contrast Adaptive Sharpening) ---------------------------------------------
static int pp_cas_ensure(id<MTLDevice> dev) {
    if (pp_cas_failed) return 0;
    if (pp_cas_pso) return 1;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct CV { float4 p [[position]]; float2 uv; };\n"
        "vertex CV cas_vs(uint i [[vertex_id]]) {\n"
        "  float2 q = float2((i << 1) & 2, i & 2);\n"
        "  CV v; v.p = float4(q * 2.0 - 1.0, 0.0, 1.0); v.p.y = -v.p.y; v.uv = q; return v;\n"
        "}\n"
        "static inline uint2 cas_clamp(int2 p, int2 sz) {\n"
        "  return uint2(clamp(p.x, 0, sz.x - 1), clamp(p.y, 0, sz.y - 1));\n"
        "}\n"
        "fragment half4 cas_fs(CV v [[stage_in]], texture2d<half> tex [[texture(0)]], constant float &sharpParam [[buffer(0)]]) {\n"
        "  int2 sz = int2(tex.get_width(), tex.get_height());\n"
        "  int2 p = int2(v.p.xy);\n"
        "  half4 center = tex.read(cas_clamp(p, sz));\n"
        "  half3 a = tex.read(cas_clamp(p + int2(-1, -1), sz)).rgb;\n"
        "  half3 b = tex.read(cas_clamp(p + int2( 0, -1), sz)).rgb;\n"
        "  half3 c = tex.read(cas_clamp(p + int2( 1, -1), sz)).rgb;\n"
        "  half3 d = tex.read(cas_clamp(p + int2(-1,  0), sz)).rgb;\n"
        "  half3 e = center.rgb;\n"
        "  half3 f = tex.read(cas_clamp(p + int2( 1,  0), sz)).rgb;\n"
        "  half3 g = tex.read(cas_clamp(p + int2(-1,  1), sz)).rgb;\n"
        "  half3 h = tex.read(cas_clamp(p + int2( 0,  1), sz)).rgb;\n"
        "  half3 i = tex.read(cas_clamp(p + int2( 1,  1), sz)).rgb;\n"
        "  half3 mnRGB = min(min(min(d, e), min(f, b)), h);\n"
        "  half3 mnRGB2 = min(mnRGB, min(min(a, c), min(g, i)));\n"
        "  mnRGB += mnRGB2;\n"
        "  half3 mxRGB = max(max(max(d, e), max(f, b)), h);\n"
        "  half3 mxRGB2 = max(mxRGB, max(max(a, c), max(g, i)));\n"
        "  mxRGB += mxRGB2;\n"
        "  half3 rcpMRGB = 1.0h / max(mxRGB, half3(1e-4h));\n"
        "  half3 ampRGB = sqrt(saturate(min(mnRGB, 2.0h - mxRGB) * rcpMRGB));\n"
        "  half sharpness = saturate(half(sharpParam));\n"
        "  half peak = -1.0h / mix(8.0h, 5.0h, sharpness);\n"
        "  half3 wRGB = ampRGB * peak;\n"
        "  half3 rcpW = 1.0h / (1.0h + 4.0h * wRGB);\n"
        "  half3 outRGB = clamp(((b + d + f + h) * wRGB + e) * rcpW, mnRGB2, mxRGB2);\n"
        "  return half4(saturate(outRGB), center.a);\n"
        "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) {
        fprintf(stderr, "[mtld3d-pp] CAS shader error: %s\n", err.localizedDescription.UTF8String);
        pp_cas_failed = 1;
        return 0;
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"cas_vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"cas_fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pp_cas_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pp_cas_pso) {
        fprintf(stderr, "[mtld3d-pp] CAS PSO error: %s\n", err.localizedDescription.UTF8String);
        pp_cas_failed = 1;
        return 0;
    }
    return 1;
}

// dst != nil renders CAS straight into that texture (no intermediate, no blit).
static id<MTLTexture> pp_run_cas_to(id<MTLDevice> dev, id<MTLCommandBuffer> cb, id<MTLTexture> src,
                                    id<MTLTexture> dst, int level) {
    if (level <= 0 || level > 3 || !src || src.pixelFormat != MTLPixelFormatBGRA8Unorm || !pp_cas_ensure(dev)) return src;
    NSUInteger w = src.width, h = src.height;
    if (!dst && (!pp_cas_out || pp_cas_out.width != w || pp_cas_out.height != h)) {
        pp_cas_out = pp_make_rt(dev, MTLPixelFormatBGRA8Unorm, w, h);
    }
    if (!pp_cas_out && !dst) return src;
    id<MTLTexture> out_tex = dst ?: pp_cas_out;
    static const float kStrength[4] = { 0.0f, 0.50f, 0.75f, 1.00f };
    float sharp = kStrength[level];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = out_tex;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:pp_cas_pso];
    [e setFragmentTexture:src atIndex:0];
    [e setFragmentBytes:&sharp length:sizeof(sharp) atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    return out_tex;
}

// ---- MetalFX Spatial ---------------------------------------------------------------------------
// dst != nil lets MetalFX Spatial write straight into that texture (no intermediate, no blit);
// the caller has to guarantee the texture is not framebufferOnly and carries
// pp_mfx_scaler.outputTextureUsage.
static id<MTLTexture> pp_run_metalfx_to(id<MTLDevice> dev, id<MTLCommandBuffer> cb,
                                       id<MTLTexture> src, NSUInteger outW, NSUInteger outH,
                                       id<MTLTexture> dst) {
    if (!src || !outW || !outH) return nil;
    if (![MTLFXSpatialScalerDescriptor supportsDevice:dev]) return nil;
    if (!pp_mfx_scaler || pp_mfx_in_w != src.width || pp_mfx_in_h != src.height ||
        pp_mfx_out_w != outW || pp_mfx_out_h != outH || pp_mfx_in_fmt != src.pixelFormat) {
        MTLFXSpatialScalerDescriptor *desc = [MTLFXSpatialScalerDescriptor new];
        desc.colorTextureFormat = src.pixelFormat;
        desc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
        desc.inputWidth = src.width;
        desc.inputHeight = src.height;
        desc.outputWidth = outW;
        desc.outputHeight = outH;
        desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        pp_mfx_scaler = [desc newSpatialScalerWithDevice:dev];
        if (!pp_mfx_scaler) return nil;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:outW height:outH mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = pp_mfx_scaler.outputTextureUsage | MTLTextureUsageShaderRead;
        pp_mfx_out = [dev newTextureWithDescriptor:td];
        if (!pp_mfx_out) { pp_mfx_scaler = nil; return nil; }
        pp_mfx_in_w = src.width; pp_mfx_in_h = src.height;
        pp_mfx_out_w = outW; pp_mfx_out_h = outH;
        pp_mfx_in_fmt = src.pixelFormat;
        fprintf(stderr, "[mtld3d-pp] MetalFX spatial %lux%lu -> %lux%lu\n",
                (unsigned long)pp_mfx_in_w, (unsigned long)pp_mfx_in_h,
                (unsigned long)pp_mfx_out_w, (unsigned long)pp_mfx_out_h);
    }
    MTLTextureUsage req = pp_mfx_scaler.colorTextureUsage;
    if ((src.usage & req) != req) return nil;
    id<MTLTexture> out_tex = dst ?: pp_mfx_out;
    if (!out_tex) return nil;
    pp_mfx_scaler.colorTexture = src;
    pp_mfx_scaler.inputContentWidth = src.width;
    pp_mfx_scaler.inputContentHeight = src.height;
    pp_mfx_scaler.outputTexture = out_tex;
    [pp_mfx_scaler encodeToCommandBuffer:cb];
    return out_tex;
}

// ---- Entry point called by mtld3d presenter thread ---------------------------------------------
int fnv_mtld3d_present_hook(
    uint32_t phase,
    void *device_p,
    void *queue_p,
    void *cb_p,
    void *layer_p,
    void *drawable_p,
    void *source_p,
    uint64_t seq,
    void *userdata)
{
    (void)seq; (void)userdata;
    @autoreleasepool {
        if (phase == 1) {
            // Post-commit phase for Frame Generation: present any extra 4x generated frames
            // within the frame's latency budget, then present the real frame on the final drawable.
            os_unfair_lock_lock(&pp_p1_lock);
            id<MTLTexture> realTex = pp_lsfg_real_tex;
            int extraCount = pp_lsfg_extra_count;
            double secondMinDur = pp_lsfg_second_min_dur;
            uint32_t gen = pp_p1_gen;
            pp_lsfg_real_tex = nil;
            pp_lsfg_extra_count = 0;
            os_unfair_lock_unlock(&pp_p1_lock);
            if (!realTex || !queue_p || !layer_p) {
                if (extraCount > 0) fnv_apple_fg_finish_extras();
                return 0;
            }
            id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)queue_p;
            CAMetalLayer *layer = (__bridge CAMetalLayer *)layer_p;
            const uint64_t p1_start_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if (extraCount > 0) {
                const uint64_t slot_ns = (secondMinDur > 0.0) ? (uint64_t)(secondMinDur * 1e9) : 0ull;
                const uint64_t budget_ns = slot_ns * (uint64_t)(extraCount + 1);
                int shed = 0;
                for (int i = 0; i < extraCount; i++) {
                    os_unfair_lock_lock(&pp_p1_lock);
                    uint32_t cur_gen = pp_p1_gen;
                    os_unfair_lock_unlock(&pp_p1_lock);
                    if (cur_gen != gen) break;
                    if (i > 0 && slot_ns > 0) {
                        uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - p1_start_ns;
                        if (elapsed + (slot_ns * 3ull) / 4ull > budget_ns) {
                            shed = extraCount - i;
                            break;
                        }
                    }
                    id<CAMetalDrawable> dExtra = [layer nextDrawable];
                    if (!dExtra) break;
                    id<MTLCommandBuffer> cbExtra = [queue commandBuffer];
                    if (!cbExtra) break;
                    if (fnv_apple_fg_encode_extra(cbExtra, i, dExtra.texture)) {
                        if (secondMinDur > 0.0) {
                            [cbExtra presentDrawable:dExtra afterMinimumDuration:secondMinDur];
                        } else {
                            [cbExtra presentDrawable:dExtra];
                        }
                        [cbExtra commit];
                    }
                }
                fnv_apple_fg_finish_extras();
                if (shed > 0 && pp_trace()) {
                    double el_ms = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - p1_start_ns) / 1e6;
                    fprintf(stderr, "[mtld3d-pp] phase1 shed %d stale extra frame(s) (elapsed %.2f ms > budget %.2f ms)\n",
                            shed, el_ms, (double)budget_ns / 1e6);
                }
            }
            os_unfair_lock_lock(&pp_p1_lock);
            uint32_t cur_gen = pp_p1_gen;
            os_unfair_lock_unlock(&pp_p1_lock);
            if (cur_gen != gen) return 0;
            id<CAMetalDrawable> drawable2 = [layer nextDrawable];
            if (!drawable2) return 0;
            id<MTLCommandBuffer> cb2 = [queue commandBuffer];
            if (!cb2) return 0;
            pp_blit(cb2, realTex, drawable2.texture, 1);
            if (secondMinDur > 0.0) {
                [cb2 presentDrawable:drawable2 afterMinimumDuration:secondMinDur];
            } else {
                [cb2 presentDrawable:drawable2];
            }
            [cb2 commit];
            return 1;
        }

        if (!device_p || !cb_p || !drawable_p || !source_p) return 0;
        id<MTLDevice> dev = (__bridge id<MTLDevice>)device_p;
        id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)cb_p;
        CAMetalLayer *layer = layer_p ? (__bridge CAMetalLayer *)layer_p : nil;
        id<CAMetalDrawable> drawable = (__bridge id<CAMetalDrawable>)drawable_p;
        id<MTLTexture> src = (__bridge id<MTLTexture>)source_p;

        int upscaler = fnv_graphics_upscaler();
        int temporal_on = (upscaler == 2 && (!fnv_display_scale_percent || fnv_display_scale_percent() < 100u));
        int raw_aa = fnv_graphics_aa();
        // MetalFX Temporal replaces post-process AA; running SMAA/FXAA degrades subpixel jitter.
        int aa = (!temporal_on && (raw_aa == 1 || raw_aa == 2)) ? raw_aa : 0;
        // Skip Present-hook CAS when mtld3d already ran scene-only CAS mid-frame (keeps HUD unsharpened).
        int scene_cas_ran = (d3d9_mtld3d_scene_cas_active && d3d9_mtld3d_scene_cas_active()) ? 1 : 0;
        int cas = (!scene_cas_ran && fnv_graphics_sharpness) ? fnv_graphics_sharpness() : 0;
        if (cas < 0 || cas > 3) cas = 0;
        int lsfg_mode_now = fnv_lsfg_mode();
        int lsfg_on = (lsfg_mode_now > 0);
        // ReShade: both entry points must be linked AND report an active preset
        // with effects toggled on. Weak-linked, so absent in probe builds.
        // The DisplayDepth preview is a ReShade output of its own: it runs with no effects active.
        int depth_preview = (fnv_reshade_depth_preview && fnv_reshade_depth_preview()) ? 1 : 0;
        int reshade_want_depth = (fnv_reshade_needs_depth && fnv_reshade_needs_depth()) ? 1 : 0;
        const char *fg_eng_env = getenv("FNV_APPLE_FG_ENGINE");
        int fg_forces_mfx = (fg_eng_env && (!strcasecmp(fg_eng_env, "metalfx") || !strcasecmp(fg_eng_env, "mfx")));
        int cam_supported = (macbeth_scene_camera_supported && macbeth_scene_camera_supported()) ? 1 : 0;
        int fg_want_depth = cam_supported && (lsfg_mode_now == 5 || ((lsfg_mode_now == 3 || lsfg_mode_now == 4) && fg_forces_mfx));
        int want_depth = (reshade_want_depth || fg_want_depth) ? 1 : 0;
        int reshade_on = 0;
        if (fnv_reshade_is_enabled && fnv_reshade_effects_toggled) {
            reshade_on = fnv_reshade_is_enabled() && fnv_reshade_effects_toggled();
        }
        reshade_on = (reshade_on || depth_preview) ? 1 : 0;
        int overlay_visible = (fnv_reshade_overlay_is_visible && fnv_reshade_overlay_is_visible()) ? 1 : 0;
        int overlay_wants = (fnv_reshade_overlay_wants_present && fnv_reshade_overlay_wants_present()) ? 1 : 0;
        const char *rec_env = getenv("FNV_RECORD");
        int want_rec = (rec_env && rec_env[0] != '\0');
        NSUInteger outW = drawable.texture.width;
        NSUInteger outH = drawable.texture.height;
        int want_mfx = (upscaler == 1 && (src.width != outW || src.height != outH));

        // Per-device state first, so a device change resets the depth capture before it is synced.
        pp_reset_device(dev);
        if (want_depth != pp_depth_capture_sent && d3d9_mtld3d_set_depth_capture) {
            d3d9_mtld3d_set_depth_capture(want_depth);
            pp_depth_capture_sent = want_depth;
        }
        int want_scene_color = fg_want_depth ? 1 : 0;
        if (want_scene_color != pp_scene_color_capture_sent && d3d9_mtld3d_set_scene_color_capture) {
            d3d9_mtld3d_set_scene_color_capture(want_scene_color);
            pp_scene_color_capture_sent = want_scene_color;
        }

        // Fast-path: nothing active -> let mtld3d run its own native present route.
        if (!aa && !cas && !lsfg_on && !want_mfx && !want_rec && !reshade_on && !overlay_wants) {
            if (pp_lsfg_last_ns) { pp_lsfg_last_ns = 0; fnv_lsfg_reset(); fnv_apple_fg_reset(); }
            return 0;
        }

        if (!pp_ensure_common(dev, drawable.texture.pixelFormat)) return 0;

        if (!pp_logged_active) {
            pp_logged_active = 1;
            static const char *kCasNames[4] = { "off", "light", "balanced", "strong" };
            fprintf(stderr, "[mtld3d-pp] present hook active (AA=%s, upscaler=%s, CAS=%s, LSFG=%s, rec=%s, ReShade=%s, %lux%lu -> %lux%lu)\n",
                    aa == 1 ? "smaa" : (aa == 2 ? "fxaa" : "off"),
                    want_mfx ? "metalfx-spatial" : (temporal_on ? "metalfx-temporal" : "native"),
                    scene_cas_ran ? "scene-only" : kCasNames[cas],
                    lsfg_on ? "on" : "off",
                    want_rec ? "on" : "off",
                    reshade_on ? "on" : "off",
                    (unsigned long)src.width, (unsigned long)src.height,
                    (unsigned long)outW, (unsigned long)outH);
        }

        // Can the last active pass render straight into the drawable? That needs BGRA8, nothing
        // that reads the frame back afterwards (ReShade / recorder / LSFG) and a pass chain whose
        // last stage would produce exactly the drawable's contents. The drawable is then written
        // once, so both the intermediate target and the final full-screen blit disappear. The
        // overlay is not such a reader: it draws onto the drawable itself, after this.
        id<MTLTexture> drawableTex = drawable.texture;
        int direct_ok = (!reshade_on && !want_rec && !lsfg_on &&
                         drawableTex.pixelFormat == MTLPixelFormatBGRA8Unorm) ? 1 : 0;
        // The chain runs AA -> MetalFX Spatial -> CAS, so the last active pass is CAS when it is on,
        // else MetalFX, else the AA pass that is actually enabled. A pass may only write into the
        // drawable when it would not resize: CAS never rescales its input, and FXAA/SMAA write a
        // full-screen quad, so those only qualify at the drawable's own resolution.
        const int same_size = (src.width == outW && src.height == outH);
        int pass_fxaa = 0, pass_smaa = 0, pass_cas = 0, pass_mfx = 0;
        if (direct_ok) {
            if (cas > 0) pass_cas = 1;                       // its input is already outW x outH
            else if (want_mfx) pass_mfx = 1;
            else if (aa == 2 && same_size) pass_fxaa = 1;
            else if (aa == 1 && same_size) pass_smaa = 1;
        }
        int rendered_to_drawable = 0;

        id<MTLTexture> final_tex = src;
        if (aa == 1) final_tex = pp_run_smaa_to(dev, cb, final_tex, pass_smaa ? drawableTex : nil) ?: final_tex;
        else if (aa == 2) final_tex = pp_run_fxaa_to(dev, cb, final_tex, pass_fxaa ? drawableTex : nil) ?: final_tex;
        if (pass_smaa && final_tex == drawableTex) rendered_to_drawable = 1;
        if (pass_fxaa && final_tex == drawableTex) rendered_to_drawable = 1;

        if (want_mfx && (final_tex.width != outW || final_tex.height != outH)) {
            id<MTLTexture> up = nil;
            if (pass_mfx && !drawableTex.framebufferOnly && pp_mfx_scaler &&
                (drawableTex.usage & pp_mfx_scaler.outputTextureUsage) == pp_mfx_scaler.outputTextureUsage) {
                up = pp_run_metalfx_to(dev, cb, final_tex, outW, outH, drawableTex);
                if (up == drawableTex) rendered_to_drawable = 1;
            }
            if (!up) up = pp_run_metalfx_to(dev, cb, final_tex, outW, outH, nil);
            if (up) final_tex = up;
        }
        if (cas > 0) {
            int cas_direct = (pass_cas && final_tex.width == outW && final_tex.height == outH);
            final_tex = pp_run_cas_to(dev, cb, final_tex, cas_direct ? drawableTex : nil, cas) ?: final_tex;
            if (cas_direct && final_tex == drawableTex) rendered_to_drawable = 1;
        }
        if (rendered_to_drawable && pp_trace()) {
            static unsigned logged;
            unsigned bit = pass_cas ? 1u : pass_mfx ? 2u : pass_fxaa ? 4u : 8u;
            if (!(logged & bit)) {
                logged |= bit;
                fprintf(stderr, "[mtld3d-pp] direct-to-drawable %s (no intermediate, no blit)\n",
                        pass_cas ? "CAS" : pass_mfx ? "MetalFX" : pass_fxaa ? "FXAA" : "SMAA");
            }
        }
        if (reshade_on && (fnv_reshade_apply_with_depth || fnv_reshade_apply)) {
            // Frame delta for the ReShade dynamic uniforms (frametime/timer).
            uint64_t rs_now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            double rs_dt = 0.0;
            if (pp_reshade_last_ns && rs_now > pp_reshade_last_ns) {
                rs_dt = (double)(rs_now - pp_reshade_last_ns) / 1e9;
            }
            pp_reshade_last_ns = rs_now;
            if (rs_dt < 0.0001) rs_dt = 0.0001;
            if (rs_dt > 0.25) rs_dt = 0.25;
            // The scene depth of this present, only while a DEPTH consumer is active
            // (mtld3d returns it only inside this phase-0 hook call).
            void *depth_tex = (want_depth && d3d9_mtld3d_get_present_depth) ? d3d9_mtld3d_get_present_depth() : NULL;
            void *rs = fnv_reshade_apply_with_depth
                ? fnv_reshade_apply_with_depth((__bridge void *)dev, (__bridge void *)cb,
                                               (__bridge void *)final_tex, depth_tex, rs_dt)
                : fnv_reshade_apply((__bridge void *)dev, (__bridge void *)cb,
                                    (__bridge void *)final_tex, rs_dt);
            if (rs) final_tex = (__bridge id<MTLTexture>)rs;
        }
        if (want_rec) pp_rec_frame(dev, cb, final_tex);

        // mtld3d always keeps layer.displaySyncEnabled = NO and paces via
        // presentDrawable:afterMinimumDuration: + returning paced (2 or 4).
        int vsync_on = fnv_display_vsync ? fnv_display_vsync() : (getenv("FNV_NOVSYNC") ? 0 : 1);
        int max_fps = fnv_display_max_fps ? fnv_display_max_fps() : (getenv("FNV_NOVSYNC") ? 0 : 60);
        int ref_hz = fnv_display_refresh(); if (ref_hz < 60) ref_hz = 60;
        double vsync_dur = (vsync_on && ref_hz > 0) ? (1.0 / (double)ref_hz) : 0.0;
        double cap_dur = (max_fps > 0) ? (1.0 / (double)max_fps) : 0.0;
        double min_dur = (cap_dur > vsync_dur) ? cap_dur : vsync_dur;

        // When the cap lands exactly on a hardware cadence (60 / 80 / 120 Hz on a 60 / 120 / 240 Hz
        // panel, i.e. ref_hz % fps == 0, or on a half-rate divisor such as 90 fps on 240 Hz), a
        // duration of exactly 1/fps sits right on the VSync boundary and a little scheduling jitter
        // makes the driver hold the drawable for a second scanout. Subtract a proportional margin
        // (0.7 ms at 60 Hz, 0.58 ms at 120 Hz, 0.29 ms at 240 Hz) so those presents always land
        // inside the intended frame.
        //
        // This is *not* gated on vsync_on: CoreAnimation's presentDrawable:afterMinimumDuration:
        // still snaps to hardware vblanks on fixed-refresh and ProMotion panels even when
        // displaySyncEnabled == NO, so a VSync Off + explicit FPS cap (e.g. 60 FPS on a 60 Hz panel)
        // overshoots into a 2-VSync hold exactly the same way. A fixed 0.5 ms margin was also wrong
        // for high refresh: it became a runaway small fraction of 8.33 ms at 120 Hz and 4.17 ms at
        // 240 Hz, so the margin is now proportional to the slot.
        double present_dur = min_dur;
        if (ref_hz > 0 && min_dur > 0.002) {
            int eff_fps = (max_fps > 0 && (!vsync_on || max_fps < ref_hz)) ? max_fps : ref_hz;
            if (eff_fps > 0 && ((ref_hz % eff_fps) == 0 || ((2 * ref_hz) % eff_fps) == 0)) {
                double margin = fmin(0.0007, min_dur * 0.07);
                present_dur = (min_dur > margin) ? (min_dur - margin) : min_dur;
            }
        }

        // VSync Off + an explicit FPS cap: hold the cadence on the CPU with a precise deadline
        // pacer and present immediately. presentDrawable:afterMinimumDuration: would snap the
        // present to a hardware vblank and add compositor latency even with displaySyncEnabled ==
        // NO, which is exactly the frame-rate cap that feels sluggish. VSync On and Frame
        // Generation keep the afterMinimumDuration: cadence below, margins intact.
        int cpu_paced = (!vsync_on && max_fps > 0 && !lsfg_on) ? 1 : 0;

        // Draw ReShade Dear ImGui overlay (or fading startup banner) directly onto
        // drawable.texture right before presentDrawable:. Frame Gen is paused while
        // the interactive overlay is open so text is crisp and sliders respond 1:1.
        void (^drawOverlayIfNeeded)(void) = ^{
            if (!overlay_wants || !fnv_reshade_draw_overlay) return;
            uint64_t ov_now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            float ov_dt = 1.0f / 60.0f;
            if (pp_overlay_last_ns && ov_now > pp_overlay_last_ns) {
                double d = (double)(ov_now - pp_overlay_last_ns) / 1e9;
                if (d >= 0.0001 && d <= 0.25) ov_dt = (float)d;
            }
            pp_overlay_last_ns = ov_now;
            float scale = (layer && layer.contentsScale > 0.0) ? (float)layer.contentsScale : 1.0f;
            float dispW = (float)outW / scale;
            float dispH = (float)outH / scale;
            fnv_reshade_draw_overlay((__bridge void *)dev, (__bridge void *)cb,
                                     (__bridge void *)drawable.texture, dispW, dispH, scale, ov_dt);
        };

        if (lsfg_on && !overlay_visible) {
            uint64_t fnow = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if (pp_lsfg_last_ns && fnow > pp_lsfg_last_ns) {
                double dt = (double)(fnow - pp_lsfg_last_ns) / 1e9;
                if (dt > 0.002 && dt < 0.10) pp_lsfg_ema_dt = pp_lsfg_ema_dt * 0.8 + dt * 0.2;
            }
            pp_lsfg_last_ns = fnow;

            int lsfg_mode = fnv_lsfg_mode();
            int fg_mult = (lsfg_mode == 4) ? 4 : 2;
            double slot_dur = 0.0;
            if (min_dur > 0.0) {
                // Paced path (VSync On, or VSync Off with an explicit FPS cap): each generated slot
                // gets exactly one present_dur, which already carries the proportional cadence
                // margin (~0.70 ms at 60 Hz, ~0.58 ms at 120 Hz, ~0.29 ms at 240 Hz).
                slot_dur = present_dur;
            } else {
                // VSync Off + Unlocked (min_dur == 0): present immediately, with zero artificial
                // hold. This is critical.
                //
                // The old code fed pp_lsfg_ema_dt / fg_mult into afterMinimumDuration:. But
                // pp_lsfg_ema_dt is measured from *this* present loop, which is itself paced by
                // that same afterMinimumDuration: value. That is a closed feedback loop: any
                // small stall inflates the measured dt, which inflates slot_dur, which stretches
                // the next measured dt further, monotonically, until the clamp (1/30 for a 2x
                // slot) locks the game at 30 FPS with only 15 real frames/s -- exactly the
                // sluggish death spiral users hit with Frame Gen + Unlocked frame rate.
                // With slot_dur == 0 we take the [cb presentDrawable:drawable] path below and
                // let the compositor free-run.
                slot_dur = 0.0;
            }

            // Modes 3 (ANE 2x), 4 (ANE 4x) and 5 (MetalFX Camera 2x) use the native Apple engines on macOS 26+;
            // the Vision path below stays the fallback for older systems and for FNV_APPLE_FG_ENGINE=vision.
            if ((lsfg_mode == 3 || lsfg_mode == 4 || lsfg_mode == 5) && fnv_apple_fg_is_available(dev)) {
                fnv_apple_fg_set_multiplier(fg_mult);
                fnv_apple_fg_set_prefer_metalfx(lsfg_mode == 5 ? 1 : 0);
                FNVAppleFGSceneData fg_scene;
                const FNVAppleFGSceneData *fg_scene_ptr = NULL;
                if (fg_want_depth) {
                    memset(&fg_scene, 0, sizeof(fg_scene));
                    void *depth_p = d3d9_mtld3d_get_present_depth ? d3d9_mtld3d_get_present_depth() : NULL;
                    void *scene_color_p = d3d9_mtld3d_get_present_scene_color ? d3d9_mtld3d_get_present_scene_color() : NULL;
                    PPPresentTemporalInfo tinfo;
                    int has_tinfo = (d3d9_mtld3d_get_present_temporal_info && d3d9_mtld3d_get_present_temporal_info(&tinfo)) ? 1 : 0;
                    PPSceneCamera cam;
                    int has_cam = (macbeth_scene_camera_consume_present && macbeth_scene_camera_consume_present(&cam)) ? 1 : 0;
                    if (depth_p || scene_color_p) {
                        fg_scene.depthTex = (__bridge id<MTLTexture>)depth_p;
                        fg_scene.sceneColorTex = (__bridge id<MTLTexture>)scene_color_p;
                        fg_scene.rawBackbufTex = src;
                        if (has_tinfo && tinfo.scaler && tinfo.output_width == final_tex.width && tinfo.output_height == final_tex.height) {
                            fg_scene.temporalScaler = (__bridge id)tinfo.scaler;
                            fg_scene.temporalInputW = tinfo.input_width;
                            fg_scene.temporalInputH = tinfo.input_height;
                            fg_scene.jitterX = tinfo.jitter_x;
                            fg_scene.jitterY = tinfo.jitter_y;
                        }
                        fg_scene.hasCamera = has_cam;
                        if (has_cam) {
                            memcpy(fg_scene.pos, cam.pos, sizeof(fg_scene.pos));
                            memcpy(fg_scene.cam, cam.cam, sizeof(fg_scene.cam));
                        }
                        fg_scene_ptr = &fg_scene;
                    }
                }
                FNVAppleFGOutput fg = fnv_apple_fg_present_with_scene(dev, cb, final_tex, drawable.texture,
                                                                      pp_lsfg_ema_dt, fg_scene_ptr);
                if (fg.status == FNVAppleFGGenerated) {
                    // The engine drew the first generated image into the drawable and holds any
                    // extra 4x images plus the real frame for phase 1.
                    drawOverlayIfNeeded();
                    if (slot_dur > 0.0) {
                        [cb presentDrawable:drawable afterMinimumDuration:slot_dur];
                    } else {
                        [cb presentDrawable:drawable];
                    }
                    os_unfair_lock_lock(&pp_p1_lock);
                    pp_lsfg_real_tex = fg.realTex;
                    pp_lsfg_extra_count = fg.extraGenCount;
                    pp_lsfg_second_min_dur = slot_dur;
                    os_unfair_lock_unlock(&pp_p1_lock);
                    return (min_dur > 0.0) ? 4 : 3;
                }
                if (fg.status == FNVAppleFGReal && fg.realTex) {
                    // No generated image this interval (the engine is warming up, the pair was a
                    // cut, or it is still busy): show the real frame the pipeline owes next, while
                    // preserving the base cadence (fg_mult slots) so the async engine keeps its
                    // full budget instead of collapsing into a 1-frame-late drop loop. When
                    // min_dur == 0.0 (VSync Off + Unlocked) real_dur is 0.0 and the drawable is
                    // presented immediately.
                    pp_blit(cb, fg.realTex, drawable.texture, 1);
                    drawOverlayIfNeeded();
                    double real_dur = (min_dur > 0.0 && slot_dur > 0.0)
                        ? (slot_dur * (double)fg_mult) : present_dur;
                    if (real_dur > 0.0) {
                        [cb presentDrawable:drawable afterMinimumDuration:real_dur];
                        return 2;
                    }
                    [cb presentDrawable:drawable];
                    return 1;
                }
                pp_blit(cb, final_tex, drawable.texture, 1);
                drawOverlayIfNeeded();
                if (present_dur > 0.0) {
                    [cb presentDrawable:drawable afterMinimumDuration:present_dur];
                    return 2;
                }
                [cb presentDrawable:drawable];
                return 1;
            }

            id<MTLTexture> genTex = fnv_lsfg_encode(dev, cb, final_tex);
            if (genTex) {
                // Snapshot final_tex inside cb BEFORE mtld3d commits cb and wakes
                // the submit thread; otherwise when AA/MetalFX are off (e.g. MSAA),
                // final_tex is mtld3d's live backbuffer and frame N+1 overwrites it
                // before phase 1 presents frame N, causing N-0.5 -> N+1 -> N+0.5 tremor.
                NSUInteger fw = final_tex.width, fh = final_tex.height;
                if (!pp_lsfg_real_copy || pp_lsfg_real_copy.width != fw ||
                    pp_lsfg_real_copy.height != fh || pp_lsfg_real_copy.pixelFormat != final_tex.pixelFormat) {
                    pp_lsfg_real_copy = pp_make_rt(dev, final_tex.pixelFormat, fw, fh);
                }
                id<MTLTexture> snap = final_tex;
                if (pp_lsfg_real_copy) {
                    id<MTLBlitCommandEncoder> bc = [cb blitCommandEncoder];
                    if (bc) {
                        [bc copyFromTexture:final_tex sourceSlice:0 sourceLevel:0
                               sourceOrigin:MTLOriginMake(0, 0, 0)
                                 sourceSize:MTLSizeMake(fw, fh, 1)
                                  toTexture:pp_lsfg_real_copy destinationSlice:0 destinationLevel:0
                          destinationOrigin:MTLOriginMake(0, 0, 0)];
                        [bc endEncoding];
                        snap = pp_lsfg_real_copy;
                    }
                }
                pp_blit(cb, genTex, drawable.texture, 1);
                drawOverlayIfNeeded();
                if (slot_dur > 0.0) {
                    [cb presentDrawable:drawable afterMinimumDuration:slot_dur];
                } else {
                    [cb presentDrawable:drawable];
                }
                os_unfair_lock_lock(&pp_p1_lock);
                pp_lsfg_real_tex = snap;
                pp_lsfg_extra_count = 0;
                pp_lsfg_second_min_dur = slot_dur;
                os_unfair_lock_unlock(&pp_p1_lock);
                return (min_dur > 0.0) ? 4 : 3;
            }
            pp_blit(cb, final_tex, drawable.texture, 1);
            drawOverlayIfNeeded();
            if (present_dur > 0.0) {
                [cb presentDrawable:drawable afterMinimumDuration:present_dur];
                return 2;
            }
            [cb presentDrawable:drawable];
            return 1;
        }

        if (pp_lsfg_last_ns) { pp_lsfg_last_ns = 0; fnv_lsfg_reset(); fnv_apple_fg_reset(); }
        if (!rendered_to_drawable) pp_blit(cb, final_tex, drawable.texture, 1);
        drawOverlayIfNeeded();   // always onto drawable.texture, right before presenting
        if (cpu_paced) {
            pp_pace_cpu(max_fps);
            [cb presentDrawable:drawable];
            return 2;            // paced here, so mtld3d must not pace again
        }
        if (present_dur > 0.0) {
            [cb presentDrawable:drawable afterMinimumDuration:present_dur];
            return 2;
        }
        [cb presentDrawable:drawable];
        return 1;
    }
}
