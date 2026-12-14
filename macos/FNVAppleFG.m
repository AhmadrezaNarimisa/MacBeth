// Native Apple frame generation (2x) for the "Apple Frame Gen" LSFG mode.
//
// Two free Apple engines, chosen automatically:
//
//   * VideoToolbox's low-latency frame interpolator (macOS 26), which runs a neural network on the
//     ANE and leaves the GPU to the game. It takes video-range 4:2:0, so the frame is converted on
//     the way in and the generated image is turned into colour and enlarged inside the blend.
//   * MetalFX's frame interpolator, fed from VTMotionEstimationSession's motion field (the Media
//     Engine), for when the ANE is unavailable or cannot keep up. It works in BGRA at any size.
//
// Both need the two frames of a pair already rendered, so the pipeline runs one frame behind: at
// the present of frame N it shows the image generated for the pair (N-2, N-1) and then the real
// frame N-1, while the pair (N-1, N) is generated in the background. Output order stays monotonic
// and a turn of the generator (a scene cut, a busy engine) only drops a generated image.
//
// The engine design and the Metal shaders are adapted from MetalGoose (GPL-3.0): its Stability,
// Convert and MotionField kernels, NeuralSizes and MotionAnalysis ladders, SceneCutDetector and
// StabilityBlend all reappear here, under the same licence.

#import "FNVAppleFG.h"

#import <Availability.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#if defined(__MAC_26_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_26_0

#import <MetalFX/MetalFX.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <IOSurface/IOSurface.h>

#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <math.h>
#include <time.h>

#define FG_API API_AVAILABLE(macos(26.0))

#define FG_RING_SLOTS 6
#define FG_ANE_OUTPUTS 9
#define FG_MFX_OUTPUTS 3

enum {
    FG_ENGINE_NONE = 0,
    FG_ENGINE_ANE = 1,
    FG_ENGINE_METALFX = 2,
};

// ---- State --------------------------------------------------------------------------------------

static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static dispatch_queue_t g_fg_dq;             // serial: every generation decision and submission
static dispatch_queue_t g_ane_dq;            // serial: session build and teardown
static id<MTLCommandQueue> g_cmd_queue;
static id<MTLDevice> g_dev;
static int g_epoch;
static int g_ready;
static int g_init_done;
static int g_supported;
static int g_ane_supported;
static int g_mfx_supported;

static NSUInteger g_w, g_h;
static MTLPixelFormat g_drawable_fmt;

typedef struct {
    int valid;
    double pos[3];
    float cam[15];
} FGCameraSnap;

static id<MTLTexture> g_ring[FG_RING_SLOTS];
static id<MTLTexture> g_ring_depth[FG_RING_SLOTS];
static id<MTLTexture> g_ring_scene[FG_RING_SLOTS];
static int g_ring_has_ui[FG_RING_SLOTS];
static id g_ring_scaler[FG_RING_SLOTS];
static NSUInteger g_ring_in_w[FG_RING_SLOTS], g_ring_in_h[FG_RING_SLOTS];
static float g_ring_jitter_x[FG_RING_SLOTS], g_ring_jitter_y[FG_RING_SLOTS];
static FGCameraSnap g_ring_cam[FG_RING_SLOTS];
static int g_ring_head;
static uint64_t g_cap_seq;
static int g_cap_slot = -1;
static uint64_t g_pres_seq;
static int g_pres_slot = -1;
static uint64_t g_frame_no;
static int g_active;
static int g_miss_streak;

static id<MTLTexture> g_weight_tex;
static id<MTLBuffer> g_cut_buf[4];

// Pipelines
static id<MTLLibrary> g_lib;
static id<MTLComputePipelineState> g_pso_420, g_pso_420_scaled, g_pso_luma;
static id<MTLComputePipelineState> g_pso_copy_motion, g_pso_global_motion, g_pso_despeckle;
static id<MTLComputePipelineState> g_pso_copy_depth, g_pso_cam_motion, g_pso_prepare_scene;
static id<MTLComputePipelineState> g_pso_weight, g_pso_cut;
static id<MTLRenderPipelineState> g_pso_blend_bgra, g_pso_blend_yuv, g_pso_copy;
static id<MTLRenderPipelineState> g_pso_blend_bgra_srgb, g_pso_blend_yuv_srgb, g_pso_copy_srgb;
static id<MTLSamplerState> g_samp_linear, g_samp_nearest;
static _Atomic int g_pipelines_started;
static _Atomic int g_pipelines_ready;
static _Atomic int g_pipelines_failed;
static dispatch_queue_t g_init_dq;

// Target frame multiplier (2 or 4). Only ANE produces 4x; MetalFX always produces 2x.
static _Atomic int g_multiplier = 2;
static _Atomic int g_prefer_metalfx;
static _Atomic int g_mfx_cam_active;
static _Atomic int g_mfx_ui_active;
static _Atomic int g_mfx_coupled_active;

// Ready result, published by an engine and consumed by the next present.
static int g_res_valid;
static int g_res_epoch;
static int g_res_engine;
static int g_res_count;
static int g_res_ui_composited;
static uint64_t g_res_prev_seq, g_res_curr_seq;
static int g_res_prev_slot, g_res_curr_slot;
static int g_res_out_index[3];
static id<MTLTexture> g_res_tex;
static id<MTLTexture> g_res_luma[3], g_res_chroma[3];
static CVPixelBufferRef g_res_yuv[3];

// Extra generated frames for 4x mode, held across phase 0 -> phase 1.
static int g_ext_count;
static int g_ext_epoch;
static int g_ext_prev_slot = -1, g_ext_curr_slot = -1;
static int g_ext_out_index[2] = {-1, -1};
static id<MTLTexture> g_ext_luma[2], g_ext_chroma[2];
static CVPixelBufferRef g_ext_yuv[2];

// In-flight pair + 1-deep pending slot (g_fg_dq only)
static _Atomic int g_engine_ok;
static _Atomic double g_resume_at;   // after this, frame generation is tried again
static _Atomic int g_inflight;
static double g_inflight_since;
static int g_pair_prev_slot = -1, g_pair_curr_slot = -1;
static int g_pend_valid;
static int g_pend_epoch;
static uint64_t g_pend_prev_seq, g_pend_curr_seq;
static int g_pend_prev_slot, g_pend_curr_slot;
static double g_pend_interval, g_pend_change;

// Scene cut
static struct {
    int have;
    double mean;
    double variance;
    int warmup;
} g_cut;

// Neural Engine
static _Atomic int g_ane_ready;
static _Atomic int g_ane_calls;
static _Atomic int g_ane_building;
static _Atomic double g_ane_disabled_until;
static double g_ane_time;
static int g_ane_samples;
static int g_ane_next_rung;
static VTFrameProcessor *g_ane_processor FG_API;
static int g_ane_size_valid;
static int g_ane_w, g_ane_h;
static id<MTLTexture> g_ane_in_luma[2], g_ane_in_chroma[2];
static CVPixelBufferRef g_ane_in_pb[2];
static id<MTLTexture> g_ring_yuv_luma[FG_RING_SLOTS], g_ring_yuv_chroma[FG_RING_SLOTS];
static CVPixelBufferRef g_ring_yuv_pb[FG_RING_SLOTS];
static int g_ring_yuv_epoch[FG_RING_SLOTS];
static int g_ane_pool_epoch;
static id<MTLTexture> g_ane_out_luma[FG_ANE_OUTPUTS], g_ane_out_chroma[FG_ANE_OUTPUTS];
static CVPixelBufferRef g_ane_out_pb[FG_ANE_OUTPUTS];
static _Atomic int g_ane_out_busy[FG_ANE_OUTPUTS];

// MetalFX + Media Engine
static _Atomic int g_mfx_ready;
static _Atomic double g_mfx_disabled_until;
static id<MTLFXFrameInterpolator> g_mfx FG_API;
static id g_mfx_scaler; // strong id<MTLFXFrameInterpolatableScaler> coupled to g_mfx (nil when uncoupled)
static NSUInteger g_mfx_in_w, g_mfx_in_h;
static id<MTLTexture> g_mfx_out[FG_MFX_OUTPUTS];
static _Atomic int g_mfx_out_busy[FG_MFX_OUTPUTS];
static id<MTLTexture> g_mfx_depth, g_mfx_motion, g_mfx_raw, g_mfx_vectors, g_mfx_dense;
static id<MTLBuffer> g_mfx_global;
static int g_mfx_size_valid;
static int g_mfx_depth_clear;
static int g_mfx_first = 1;
static int g_mfx_last_ui;
static uint64_t g_mfx_last_curr;
static int g_mfx_warmup;
static int g_mfx_samples;
static double g_mfx_time;

static VTMotionEstimationSessionRef g_me_session API_AVAILABLE(macos(26.0));
static int g_me_rung = -1;
static int g_me_w = -1, g_me_h = -1;
static int g_me_divisor = 2;
static int g_me_vec_w, g_me_vec_h;
static int g_me_refused[3];
static int g_me_refused_count;
static id<MTLTexture> g_me_luma[2];
static CVPixelBufferRef g_me_luma_pb[2];

static _Atomic int g_status_engine;
static _Atomic int g_status_w, g_status_h;

// Everything below is macOS 26 implementation: the entry points guard with @available, and this
// context lets the bodies use the newer frameworks without a check at every use.
#pragma clang attribute push(__attribute__((availability(macos,introduced=26.0))), apply_to = function)

// ---- Helpers ------------------------------------------------------------------------------------

static double fg_now(void) {
    return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}

// Condition variable so fg_present_impl can wait briefly (a few ms) when the async engine
// is about to finish the exact pair (prev_seq) needed for this present, avoiding 1-10 ms
// races when GPU render latency + ANE/MetalFX time slightly exceeds one base interval.
static pthread_mutex_t g_wait_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_wait_cv = PTHREAD_COND_INITIALIZER;
static uint64_t g_wait_expect_seq;
static uint64_t g_wait_done_seq;
static int g_wait_epoch;

static void fg_wait_expect(uint64_t seq, int epoch) {
    pthread_mutex_lock(&g_wait_mu);
    g_wait_expect_seq = seq;
    g_wait_epoch = epoch;
    pthread_mutex_unlock(&g_wait_mu);
}

static void fg_wait_notify(uint64_t seq, int epoch) {
    pthread_mutex_lock(&g_wait_mu);
    if (epoch == g_wait_epoch && seq >= g_wait_done_seq) {
        g_wait_done_seq = seq;
        pthread_cond_broadcast(&g_wait_cv);
    }
    pthread_mutex_unlock(&g_wait_mu);
}

static void fg_wait_reset(int epoch) {
    pthread_mutex_lock(&g_wait_mu);
    g_wait_expect_seq = 0;
    g_wait_done_seq = 0;
    g_wait_epoch = epoch;
    pthread_cond_broadcast(&g_wait_cv);
    pthread_mutex_unlock(&g_wait_mu);
}

static void fg_wait_for_seq(uint64_t seq, int epoch, double max_sec) {
    if (seq == 0 || max_sec <= 0.0) return;
    double deadline = fg_now() + max_sec;
    pthread_mutex_lock(&g_wait_mu);
    while (g_wait_epoch == epoch && g_wait_expect_seq == seq && g_wait_done_seq < seq) {
        double rem = deadline - fg_now();
        if (rem <= 0.0002) break;
        struct timespec rel;
        rel.tv_sec = (time_t)rem;
        rel.tv_nsec = (long)((rem - (double)rel.tv_sec) * 1e9);
        if (rel.tv_nsec < 0) rel.tv_nsec = 0;
        if (rel.tv_nsec >= 1000000000L) { rel.tv_sec++; rel.tv_nsec -= 1000000000L; }
        pthread_cond_timedwait_relative_np(&g_wait_cv, &g_wait_mu, &rel);
    }
    pthread_mutex_unlock(&g_wait_mu);
}

static int fg_env_engine(void) {
    const char *env = getenv("FNV_APPLE_FG_ENGINE");
    if (!env || !env[0]) return FG_ENGINE_NONE;
    if (!strcasecmp(env, "ane") || !strcasecmp(env, "neural")) return FG_ENGINE_ANE;
    if (!strcasecmp(env, "metalfx") || !strcasecmp(env, "mfx")) return FG_ENGINE_METALFX;
    if (!strcasecmp(env, "vision")) return -1;
    return FG_ENGINE_NONE;
}

static int fg_preferred_engine(void) {
    int env = fg_env_engine();
    if (env != FG_ENGINE_NONE) return env;
    return atomic_load(&g_prefer_metalfx) ? FG_ENGINE_METALFX : FG_ENGINE_NONE;
}

static float fg_cam_mv_sign(void) {
    static int inited = 0;
    static float sign = 1.0f;
    if (!inited) {
        const char *env = getenv("FNV_APPLE_FG_MVSIGN");
        if (env && env[0]) {
            float v = strtof(env, NULL);
            if (v == -1.0f || v == 1.0f) sign = v;
        }
        inited = 1;
    }
    return sign;
}

static int fg_blend_enabled(void) {
    static int value = -1;
    if (value < 0) {
        const char *env = getenv("FNV_APPLE_FG_BLEND");
        value = !(env && env[0] == '0');
    }
    return value;
}

static int fg_debug(void) {
    static int value = -1;
    if (value < 0) {
        const char *env = getenv("FNV_APPLE_FG_DEBUG");
        value = (env && env[0] && env[0] != '0');
    }
    return value;
}

static id<MTLTexture> fg_texture(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w, NSUInteger h,
                                 MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = usage;
    return [dev newTextureWithDescriptor:d];
}

// ---- Shaders (MetalGoose's Convert.metal, MotionField.metal, Stability.metal, adapted) ----------

static NSString *const kFGShaderSource =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "\n"
    "constant float3 kLumaW = float3(0.2126f, 0.7152f, 0.0722f);\n"
    "constant float kYScale = 219.0f / 255.0f;\n"
    "constant float kYOffset = 16.0f / 255.0f;\n"
    "constant float kCbScale = (224.0f / 255.0f) / 1.8556f;\n"
    "constant float kCrScale = (224.0f / 255.0f) / 1.5748f;\n"
    "constant float kCOffset = 128.0f / 255.0f;\n"
    "\n"
    "static inline half3 yuvToRgb(half y, half2 c) {\n"
    "  float yy = fma(float(y), 255.0f / 219.0f, -16.0f / 219.0f);\n"
    "  float2 cc = fma(float2(c), 255.0f / 224.0f, -128.0f / 224.0f);\n"
    "  float3 rgb = float3(fma(1.5748f, cc.y, yy),\n"
    "                      fma(-0.4681f, cc.y, fma(-0.1873f, cc.x, yy)),\n"
    "                      fma(1.8556f, cc.x, yy));\n"
    "  return half3(clamp(rgb, 0.0f, 1.0f));\n"
    "}\n"
    "\n"
    "static inline uint2 clampCoord(int2 p, uint w, uint h) {\n"
    "  return uint2(clamp(p, int2(0), int2(int(w) - 1, int(h) - 1)));\n"
    "}\n"
    "\n"
    "static inline void writeBlock(const thread half3 (&rgb)[4],\n"
    "                             texture2d<half, access::write> luma,\n"
    "                             texture2d<half, access::write> chroma, uint2 gid) {\n"
    "  const uint2 base = gid * 2;\n"
    "  float3 average = float3(0.0f);\n"
    "  for (uint k = 0; k < 4; ++k) {\n"
    "    const float3 c = float3(rgb[k]);\n"
    "    luma.write(half4(half(fma(dot(c, kLumaW), kYScale, kYOffset))), base + uint2(k & 1, k >> 1));\n"
    "    average += c * 0.25f;\n"
    "  }\n"
    "  const float y = dot(average, kLumaW);\n"
    "  const float cb = fma(average.b - y, kCbScale, kCOffset);\n"
    "  const float cr = fma(average.r - y, kCrScale, kCOffset);\n"
    "  chroma.write(half4(half(cb), half(cr), 0.0h, 1.0h), gid);\n"
    "}\n"
    "\n"
    "kernel void fg_bgra_to_420(texture2d<half, access::read> input [[texture(0)]],\n"
    "                           texture2d<half, access::write> luma [[texture(1)]],\n"
    "                           texture2d<half, access::write> chroma [[texture(2)]],\n"
    "                           uint2 gid [[thread_position_in_grid]]) {\n"
    "  if (gid.x >= chroma.get_width() || gid.y >= chroma.get_height()) return;\n"
    "  const uint2 base = gid * 2;\n"
    "  half3 rgb[4];\n"
    "  for (uint k = 0; k < 4; ++k) rgb[k] = input.read(base + uint2(k & 1, k >> 1)).rgb;\n"
    "  writeBlock(rgb, luma, chroma, gid);\n"
    "}\n"
    "\n"
    "static inline half3 footprintMean(texture2d<half, access::sample> input, float2 pixel, float2 ratio, uint2 taps) {\n"
    "  constexpr sampler s(filter::linear, address::clamp_to_edge, coord::normalized);\n"
    "  const float2 size = float2(input.get_width(), input.get_height());\n"
    "  const float2 spacing = ratio / float2(taps);\n"
    "  float3 sum = 0.0f;\n"
    "  for (uint y = 0; y < taps.y; ++y) {\n"
    "    for (uint x = 0; x < taps.x; ++x) {\n"
    "      const float2 position = pixel * ratio + (float2(x, y) + 0.5f) * spacing;\n"
    "      sum += float3(input.sample(s, position / size).rgb);\n"
    "    }\n"
    "  }\n"
    "  return half3(sum / float(taps.x * taps.y));\n"
    "}\n"
    "\n"
    "kernel void fg_bgra_to_420_scaled(texture2d<half, access::sample> input [[texture(0)]],\n"
    "                                  texture2d<half, access::write> luma [[texture(1)]],\n"
    "                                  texture2d<half, access::write> chroma [[texture(2)]],\n"
    "                                  uint2 gid [[thread_position_in_grid]]) {\n"
    "  if (gid.x >= chroma.get_width() || gid.y >= chroma.get_height()) return;\n"
    "  const float2 ratio = float2(input.get_width(), input.get_height()) / float2(luma.get_width(), luma.get_height());\n"
    "  const uint2 taps = uint2(max(ceil(ratio * 0.5f), float2(1.0f)));\n"
    "  const uint2 base = gid * 2;\n"
    "  half3 rgb[4];\n"
    "  for (uint k = 0; k < 4; ++k) rgb[k] = footprintMean(input, float2(base + uint2(k & 1, k >> 1)), ratio, taps);\n"
    "  writeBlock(rgb, luma, chroma, gid);\n"
    "}\n"
    "\n"
    "kernel void fg_bgra_to_luma(texture2d<half, access::sample> input [[texture(0)]],\n"
    "                            texture2d<half, access::write> output [[texture(1)]],\n"
    "                            constant uint& divisor [[buffer(0)]],\n"
    "                            uint2 gid [[thread_position_in_grid]]) {\n"
    "  if (gid.x >= output.get_width() || gid.y >= output.get_height()) return;\n"
    "  if (divisor <= 1) {\n"
    "    half3 c = input.read(clampCoord(int2(gid), input.get_width(), input.get_height())).rgb;\n"
    "    output.write(half4(dot(c, half3(0.299h, 0.587h, 0.114h))), gid);\n"
    "    return;\n"
    "  }\n"
    "  if (divisor == 2) {\n"
    "    constexpr sampler s(filter::linear, address::clamp_to_edge, coord::normalized);\n"
    "    float2 uv = (float2(gid) * 2.0f + 1.0f) / float2(input.get_width(), input.get_height());\n"
    "    output.write(half4(dot(input.sample(s, uv).rgb, half3(0.299h, 0.587h, 0.114h))), gid);\n"
    "    return;\n"
    "  }\n"
    "  float sum = 0.0f;\n"
    "  for (uint dy = 0; dy < divisor; dy++) {\n"
    "    for (uint dx = 0; dx < divisor; dx++) {\n"
    "      uint2 p = clampCoord(int2(gid * divisor + uint2(dx, dy)), input.get_width(), input.get_height());\n"
    "      sum += float(dot(input.read(p).rgb, half3(0.299h, 0.587h, 0.114h)));\n"
    "    }\n"
    "  }\n"
    "  output.write(half4(half(sum / float(divisor * divisor))), gid);\n"
    "}\n"
    "\n"
    "kernel void fg_copy_motion(texture2d<half, access::sample> input [[texture(0)]],\n"
    "                           texture2d<half, access::write> output [[texture(1)]],\n"
    "                           constant float& scale [[buffer(0)]],\n"
    "                           constant float2& coverage [[buffer(1)]],\n"
    "                           uint2 gid [[thread_position_in_grid]]) {\n"
    "  uint w = output.get_width(), h = output.get_height();\n"
    "  if (gid.x >= w || gid.y >= h) return;\n"
    "  constexpr sampler s(filter::linear, address::clamp_to_edge, coord::normalized);\n"
    "  float2 uv = (float2(gid) + 0.5f) / float2(w, h) * coverage;\n"
    "  float2 mv = float2(input.sample(s, uv).xy) * scale;\n"
    "  output.write(half4(half(mv.x), half(mv.y), 0.0h, 1.0h), gid);\n"
    "}\n"
    "\n"
    "static inline float4 threadgroupSum(float4 value, threadgroup float4* scratch,\n"
    "                                    uint lane, uint simdIndex, uint simdCount) {\n"
    "  float4 partial = simd_sum(value);\n"
    "  if (lane == 0) scratch[simdIndex] = partial;\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  float4 total = 0.0f;\n"
    "  for (uint i = 0; i < simdCount; ++i) total += scratch[i];\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  return total;\n"
    "}\n"
    "\n"
    "[[max_total_threads_per_threadgroup(256)]]\n"
    "kernel void fg_global_motion(texture2d<half, access::sample> motion [[texture(0)]],\n"
    "                             device float2& result [[buffer(0)]],\n"
    "                             uint tid [[thread_index_in_threadgroup]],\n"
    "                             uint lane [[thread_index_in_simdgroup]],\n"
    "                             uint simdIndex [[simdgroup_index_in_threadgroup]],\n"
    "                             uint simdCount [[simdgroups_per_threadgroup]]) {\n"
    "  constexpr sampler s(filter::linear, address::clamp_to_edge, coord::normalized);\n"
    "  threadgroup float4 scratch[32];\n"
    "  const uint2 tile = uint2(tid % 16u, tid / 16u);\n"
    "  const int taps = 4;\n"
    "  float2 sum = 0.0f;\n"
    "  for (int y = 0; y < taps; ++y)\n"
    "    for (int x = 0; x < taps; ++x)\n"
    "      sum += float2(motion.sample(s, (float2(tile) + (float2(x, y) + 0.5f) / float(taps)) / 16.0f).xy);\n"
    "  const float2 tileMean = sum / float(taps * taps);\n"
    "  const float4 total = threadgroupSum(float4(tileMean, 1.0f, 0.0f), scratch, lane, simdIndex, simdCount);\n"
    "  const float2 mean = total.xy / total.z;\n"
    "  const float2 offset = tileMean - mean;\n"
    "  const float variance = threadgroupSum(float4(dot(offset, offset), 0.0f, 0.0f, 0.0f), scratch, lane, simdIndex, simdCount).x;\n"
    "  const float spread = sqrt(variance / total.z);\n"
    "  const bool keep = length(offset) <= spread;\n"
    "  const float4 trimmed = threadgroupSum(keep ? float4(tileMean, 1.0f, 0.0f) : float4(0.0f), scratch, lane, simdIndex, simdCount);\n"
    "  if (tid == 0) result = trimmed.z > 0.0f ? trimmed.xy / trimmed.z : mean;\n"
    "}\n"
    "\n"
    "static inline void sortPair(thread float& a, thread float& b) {\n"
    "  float lower = min(a, b);\n"
    "  b = max(a, b);\n"
    "  a = lower;\n"
    "}\n"
    "\n"
    "static inline float medianOfNine(thread float (&v)[9]) {\n"
    "  sortPair(v[1], v[2]); sortPair(v[4], v[5]); sortPair(v[7], v[8]);\n"
    "  sortPair(v[0], v[1]); sortPair(v[3], v[4]); sortPair(v[6], v[7]);\n"
    "  sortPair(v[1], v[2]); sortPair(v[4], v[5]); sortPair(v[7], v[8]);\n"
    "  sortPair(v[0], v[3]); sortPair(v[5], v[8]); sortPair(v[4], v[7]);\n"
    "  sortPair(v[3], v[6]); sortPair(v[1], v[4]); sortPair(v[2], v[5]);\n"
    "  sortPair(v[4], v[7]); sortPair(v[4], v[2]); sortPair(v[6], v[4]);\n"
    "  sortPair(v[4], v[2]);\n"
    "  return v[4];\n"
    "}\n"
    "\n"
    "kernel void fg_despeckle(texture2d<half, access::read> input [[texture(0)]],\n"
    "                         texture2d<half, access::write> output [[texture(1)]],\n"
    "                         device const float2& globalMotion [[buffer(0)]],\n"
    "                         constant float& frameWidth [[buffer(1)]],\n"
    "                         uint2 gid [[thread_position_in_grid]]) {\n"
    "  uint w = input.get_width(), h = input.get_height();\n"
    "  if (gid.x >= w || gid.y >= h) return;\n"
    "  float xs[9];\n"
    "  float ys[9];\n"
    "  int n = 0;\n"
    "  for (int dy = -1; dy <= 1; ++dy) {\n"
    "    for (int dx = -1; dx <= 1; ++dx) {\n"
    "      float2 v = float2(input.read(clampCoord(int2(gid) + int2(dx, dy), w, h)).xy);\n"
    "      xs[n] = v.x;\n"
    "      ys[n] = v.y;\n"
    "      ++n;\n"
    "    }\n"
    "  }\n"
    "  float2 v = float2(xs[4], ys[4]);\n"
    "  const float2 median = float2(medianOfNine(xs), medianOfNine(ys));\n"
    "  const float2 frame = globalMotion;\n"
    "  const float slack = 0.02f * frameWidth;\n"
    "  if (length(v - median) > max(slack, length(median))) v = median;\n"
    "  if (length(v - frame) > 2.0f * max(length(frame), slack)) v = frame;\n"
    "  output.write(half4(half(v.x), half(v.y), 0.0h, 1.0h), gid);\n"
    "}\n"
    "\n"
    "kernel void fg_weight(texture2d<half, access::read> prev [[texture(0)]],\n"
    "                      texture2d<half, access::read> next [[texture(1)]],\n"
    "                      texture2d<half, access::write> out [[texture(2)]],\n"
    "                      constant float& motion [[buffer(0)]],\n"
    "                      uint2 gid [[thread_position_in_grid]]) {\n"
    "  if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;\n"
    "  int w = int(prev.get_width()), h = int(prev.get_height());\n"
    "  int2 c = clamp(int2(gid) * 2, int2(0), int2(w - 1, h - 1));\n"
    "  half3 a0 = prev.read(uint2(c)).rgb;\n"
    "  half3 b0 = next.read(uint2(c)).rgb;\n"
    "  half3 d0 = abs(b0 - a0);\n"
    "  half change0 = max(d0.r, max(d0.g, d0.b));\n"
    "  half nearest = change0;\n"
    "  half largest = change0;\n"
    "  half contrast = 0.0h;\n"
    "  const int step = max(2, (h + 540) / 540);\n"
    "  const int2 offs[4] = { int2(step, 0), int2(-step, 0), int2(0, step), int2(0, -step) };\n"
    "  for (int k = 0; k < 4; ++k) {\n"
    "    int2 p = clamp(c + offs[k], int2(0), int2(w - 1, h - 1));\n"
    "    half3 ap = prev.read(uint2(p)).rgb;\n"
    "    half3 bp = next.read(uint2(p)).rgb;\n"
    "    half3 dp = abs(bp - ap);\n"
    "    half ch = max(dp.r, max(dp.g, dp.b));\n"
    "    largest = max(largest, ch);\n"
    "    if (k < 2) nearest = max(nearest, ch);\n"
    "    half3 da = abs(a0 - ap);\n"
    "    half3 db = abs(b0 - bp);\n"
    "    half3 dm = max(da, db);\n"
    "    contrast = max(contrast, max(dm.r, max(dm.g, dm.b)));\n"
    "  }\n"
    "  float weight;\n"
    "  if (nearest <= 1.0h / 255.0h) {\n"
    "    weight = 1.0f;\n"
    "  } else {\n"
    "    float remaining = saturate(1.0f - (float(largest) / (float(contrast) + 4.0f / 255.0f)) / max(motion, 0.05f));\n"
    "    weight = remaining * remaining;\n"
    "  }\n"
    "  out.write(half4(half(weight)), gid);\n"
    "}\n"
    "\n"
    "struct FGVary { float4 pos [[position]]; float2 uv; };\n"
    "\n"
    "vertex FGVary fg_vs(uint i [[vertex_id]]) {\n"
    "  float2 q = float2((i << 1) & 2, i & 2);\n"
    "  FGVary v;\n"
    "  v.pos = float4(q * 2.0 - 1.0, 0.0, 1.0);\n"
    "  v.pos.y = -v.pos.y;\n"
    "  v.uv = q;\n"
    "  return v;\n"
    "}\n"
    "\n"
    "static inline float4 sampleCatmullRom(texture2d<half, access::sample> tex, sampler s, float2 uv, float2 size) {\n"
    "  const float2 position = uv * size;\n"
    "  const float2 center = floor(position - 0.5f) + 0.5f;\n"
    "  const float2 f = position - center;\n"
    "  const float2 f2 = f * f;\n"
    "  const float2 f3 = f2 * f;\n"
    "  const float2 w0 = f2 - 0.5f * (f3 + f);\n"
    "  const float2 w1 = 1.5f * f3 - 2.5f * f2 + 1.0f;\n"
    "  const float2 w3 = 0.5f * (f3 - f2);\n"
    "  const float2 w2 = 1.0f - w0 - w1 - w3;\n"
    "  const float2 w12 = w1 + w2;\n"
    "  const float2 nearp = (center - 1.0f) / size;\n"
    "  const float2 farp = (center + 2.0f) / size;\n"
    "  const float2 middle = (center + w2 / w12) / size;\n"
    "  const float4 sum = float4(tex.sample(s, float2(middle.x, nearp.y))) * (w12.x * w0.y)\n"
    "                   + float4(tex.sample(s, float2(nearp.x, middle.y))) * (w0.x * w12.y)\n"
    "                   + float4(tex.sample(s, float2(middle.x, middle.y))) * (w12.x * w12.y)\n"
    "                   + float4(tex.sample(s, float2(farp.x, middle.y))) * (w3.x * w12.y)\n"
    "                   + float4(tex.sample(s, float2(middle.x, farp.y))) * (w12.x * w3.y);\n"
    "  const float total = w12.x * w0.y + w0.x * w12.y + w12.x * w12.y + w3.x * w12.y + w12.x * w3.y;\n"
    "  return clamp(sum / total, 0.0f, 1.0f);\n"
    "}\n"
    "\n"
    "static inline half3 clampColor(half3 c) {\n"
    "  return clamp(c, half3(0.0h), half3(1.0h));\n"
    "}\n"
    "\n"
    "static inline half3 stabilized(half3 image, half3 a, half3 b, half w) {\n"
    "  half3 captured = mix(a, b, 0.5h);\n"
    "  return clampColor(w >= 1.0h ? captured : mix(image, captured, w));\n"
    "}\n"
    "\n"
    "fragment float4 fg_blend_bgra(FGVary v [[stage_in]],\n"
    "                              texture2d<half> gen [[texture(0)]],\n"
    "                              texture2d<half> prev [[texture(1)]],\n"
    "                              texture2d<half> next [[texture(2)]],\n"
    "                              texture2d<half> weight [[texture(3)]],\n"
    "                              sampler sL [[sampler(0)]]) {\n"
    "  const half w = weight.sample(sL, v.uv).r;\n"
    "  const half3 a = prev.sample(sL, v.uv).rgb;\n"
    "  const half3 b = next.sample(sL, v.uv).rgb;\n"
    "  const half3 g = gen.sample(sL, v.uv).rgb;\n"
    "  return float4(float3(stabilized(g, a, b, w)), 1.0f);\n"
    "}\n"
    "\n"
    "fragment float4 fg_blend_yuv(FGVary v [[stage_in]],\n"
    "                             texture2d<half> genLuma [[texture(0)]],\n"
    "                             texture2d<half> genChroma [[texture(1)]],\n"
    "                             texture2d<half> prev [[texture(2)]],\n"
    "                             texture2d<half> next [[texture(3)]],\n"
    "                             texture2d<half> weight [[texture(4)]],\n"
    "                             sampler sL [[sampler(0)]]) {\n"
    "  const half w = weight.sample(sL, v.uv).r;\n"
    "  const half3 a = prev.sample(sL, v.uv).rgb;\n"
    "  const half3 b = next.sample(sL, v.uv).rgb;\n"
    "  if (w >= 0.999h) return float4(float3(mix(a, b, 0.5h)), 1.0f);\n"
    "  const half y = half(sampleCatmullRom(genLuma, sL, v.uv, float2(genLuma.get_width(), genLuma.get_height())).x);\n"
    "  const half2 c = half2(genChroma.sample(sL, v.uv).rg);\n"
    "  return float4(float3(stabilized(yuvToRgb(y, c), a, b, w)), 1.0f);\n"
    "}\n"
    "\n"
    "fragment float4 fg_copy_bgra(FGVary v [[stage_in]], texture2d<half> gen [[texture(0)]], sampler sL [[sampler(0)]]) {\n"
    "  return float4(float3(gen.sample(sL, v.uv).rgb), 1.0f);\n"
    "}\n"
    "\n"
    "kernel void fg_cut(texture2d<half, access::read> a [[texture(0)]],\n"
    "                   texture2d<half, access::read> b [[texture(1)]],\n"
    "                   device float* out [[buffer(0)]],\n"
    "                   uint tid [[thread_index_in_threadgroup]],\n"
    "                   uint lane [[thread_index_in_simdgroup]],\n"
    "                   uint sid [[simdgroup_index_in_threadgroup]],\n"
    "                   uint sc [[simdgroups_per_threadgroup]]) {\n"
    "  threadgroup float scratch[32];\n"
    "  uint w = a.get_width(), h = a.get_height();\n"
    "  uint2 p = min(uint2((tid % 16u) * w / 16u + w / 32u, (tid / 16u) * h / 16u + h / 32u), uint2(w - 1, h - 1));\n"
    "  float la = dot(float3(a.read(p).rgb), kLumaW);\n"
    "  float lb = dot(float3(b.read(p).rgb), kLumaW);\n"
    "  float s = simd_sum(abs(la - lb));\n"
    "  if (lane == 0) scratch[sid] = s;\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  if (tid == 0) {\n"
    "    float total = 0.0f;\n"
    "    for (uint i = 0; i < sc; ++i) total += scratch[i];\n"
    "    out[0] = total / 256.0f;\n"
    "  }\n"
    "}\n"
    "\n"
    "kernel void fg_copy_depth_r32f(depth2d<float, access::read> src [[texture(0)]],\n"
    "                               texture2d<float, access::write> dst [[texture(1)]],\n"
    "                               uint2 gid [[thread_position_in_grid]]) {\n"
    "  uint dw = dst.get_width(), dh = dst.get_height();\n"
    "  if (gid.x >= dw || gid.y >= dh) return;\n"
    "  uint sw = src.get_width(), sh = src.get_height();\n"
    "  uint2 q = uint2((uint64_t(gid.x) * uint64_t(sw)) / uint64_t(dw),\n"
    "                  (uint64_t(gid.y) * uint64_t(sh)) / uint64_t(dh));\n"
    "  q = min(q, uint2(sw - 1u, sh - 1u));\n"
    "  float z = src.read(q);\n"
    "  dst.write(float4(z, 0.0f, 0.0f, 1.0f), gid);\n"
    "}\n"
    "\n"
    "struct FGCamMotionUniforms {\n"
    "  float c[15];\n"
    "  float p[15];\n"
    "  float d[3];\n"
    "  float mv_sign;\n"
    "};\n"
    "\n"
    "kernel void fg_camera_motion(texture2d<float, access::read> dep [[texture(0)]],\n"
    "                             texture2d<half, access::write> mv [[texture(1)]],\n"
    "                             constant FGCamMotionUniforms& k [[buffer(0)]],\n"
    "                             uint2 p [[thread_position_in_grid]]) {\n"
    "  uint w = mv.get_width(), h = mv.get_height();\n"
    "  if (p.x >= w || p.y >= h) return;\n"
    "  float2 uv = (float2(p) + 0.5f) / float2(w, h);\n"
    "  uint2 q = min(p, uint2(dep.get_width() - 1u, dep.get_height() - 1u));\n"
    "  float z = dep.read(q).r;\n"
    "  float3 D = float3(k.c[0], k.c[1], k.c[2]);\n"
    "  float3 U = float3(k.c[3], k.c[4], k.c[5]);\n"
    "  float3 R = float3(k.c[6], k.c[7], k.c[8]);\n"
    "  float l = k.c[9], r = k.c[10], t = k.c[11], b = k.c[12], n = k.c[13], f = k.c[14];\n"
    "  float ff = f / (f - n);\n"
    "  float den = 1.0f - z / ff;\n"
    "  float dv = den > (n / f) * 0.5f ? (n / den) : f;\n"
    "  float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);\n"
    "  float tx = l + (ndc.x + 1.0f) * 0.5f * (r - l);\n"
    "  float ty = b + (ndc.y + 1.0f) * 0.5f * (t - b);\n"
    "  float3 v = dv * D + dv * tx * R + dv * ty * U + float3(k.d[0], k.d[1], k.d[2]);\n"
    "  float3 D2 = float3(k.p[0], k.p[1], k.p[2]);\n"
    "  float3 U2 = float3(k.p[3], k.p[4], k.p[5]);\n"
    "  float3 R2 = float3(k.p[6], k.p[7], k.p[8]);\n"
    "  float l2 = k.p[9], r2 = k.p[10], t2 = k.p[11], b2 = k.p[12];\n"
    "  float d2 = dot(v, D2);\n"
    "  if (d2 < 1e-4f) {\n"
    "    mv.write(half4(0.0h), p);\n"
    "    return;\n"
    "  }\n"
    "  float2 n2 = float2(\n"
    "      2.0f * (dot(v, R2) / d2 - l2) / (r2 - l2) - 1.0f,\n"
    "      2.0f * (dot(v, U2) / d2 - b2) / (t2 - b2) - 1.0f);\n"
    "  float2 prev = float2(n2.x * 0.5f + 0.5f, 0.5f - n2.y * 0.5f);\n"
    "  float2 delta_px = (prev - uv) * float2(w, h) * k.mv_sign;\n"
    "  mv.write(half4(half2(delta_px), 0.0h, 0.0h), p);\n"
    "}\n"
    "\n"
    "kernel void fg_prepare_scene_color(texture2d<half, access::read> post_tex [[texture(0)]],\n"
    "                                   texture2d<half, access::sample> raw_bb [[texture(1)]],\n"
    "                                   texture2d<half, access::sample> raw_scene [[texture(2)]],\n"
    "                                   texture2d<half, access::write> out_scene [[texture(3)]],\n"
    "                                   uint2 gid [[thread_position_in_grid]]) {\n"
    "  uint w = out_scene.get_width(), h = out_scene.get_height();\n"
    "  if (gid.x >= w || gid.y >= h) return;\n"
    "  constexpr sampler s_near(filter::nearest, address::clamp_to_edge, coord::normalized);\n"
    "  constexpr sampler s_lin(filter::linear, address::clamp_to_edge, coord::normalized);\n"
    "  float2 uv = (float2(gid) + 0.5f) / float2(w, h);\n"
    "  half3 r = raw_bb.sample(s_near, uv).rgb;\n"
    "  half3 sc_near = raw_scene.sample(s_near, uv).rgb;\n"
    "  half3 d = abs(r - sc_near);\n"
    "  half diff = max(d.r, max(d.g, d.b));\n"
    "  if (diff > (1.5h / 255.0h)) {\n"
    "    half3 sc = raw_scene.sample(s_lin, uv).rgb;\n"
    "    out_scene.write(half4(sc, 1.0h), gid);\n"
    "  } else {\n"
    "    out_scene.write(post_tex.read(gid), gid);\n"
    "  }\n"
    "}\n";

// ---- Pipelines ----------------------------------------------------------------------------------

static int fg_build_pipelines(id<MTLDevice> dev) {
    if (g_pso_weight && g_pso_blend_bgra) return 1;
    if (atomic_load(&g_pipelines_failed)) return 0;
    NSError *err = nil;
    double t0 = fg_now();
    g_lib = [dev newLibraryWithSource:kFGShaderSource options:nil error:&err];
    if (!g_lib) {
        fprintf(stderr, "[apple-fg] shader compile failed: %s\n", err.localizedDescription.UTF8String);
        atomic_store(&g_pipelines_failed, 1);
        return 0;
    }
    struct { __strong id<MTLComputePipelineState> *slot; const char *name; } computes[] = {
        { &g_pso_420, "fg_bgra_to_420" },
        { &g_pso_420_scaled, "fg_bgra_to_420_scaled" },
        { &g_pso_luma, "fg_bgra_to_luma" },
        { &g_pso_copy_motion, "fg_copy_motion" },
        { &g_pso_global_motion, "fg_global_motion" },
        { &g_pso_despeckle, "fg_despeckle" },
        { &g_pso_copy_depth, "fg_copy_depth_r32f" },
        { &g_pso_cam_motion, "fg_camera_motion" },
        { &g_pso_prepare_scene, "fg_prepare_scene_color" },
        { &g_pso_weight, "fg_weight" },
        { &g_pso_cut, "fg_cut" },
    };
    for (size_t i = 0; i < sizeof(computes) / sizeof(computes[0]); i++) {
        id<MTLFunction> fn = [g_lib newFunctionWithName:@(computes[i].name)];
        if (!fn) {
            fprintf(stderr, "[apple-fg] missing shader %s\n", computes[i].name);
            atomic_store(&g_pipelines_failed, 1);
            return 0;
        }
        id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
        if (!pso) {
            fprintf(stderr, "[apple-fg] pipeline %s failed: %s\n", computes[i].name,
                    err.localizedDescription.UTF8String);
            atomic_store(&g_pipelines_failed, 1);
            return 0;
        }
        *computes[i].slot = pso;
    }
    id<MTLFunction> vs = [g_lib newFunctionWithName:@"fg_vs"];
    id<MTLFunction> blend_bgra = [g_lib newFunctionWithName:@"fg_blend_bgra"];
    id<MTLFunction> blend_yuv = [g_lib newFunctionWithName:@"fg_blend_yuv"];
    id<MTLFunction> copy = [g_lib newFunctionWithName:@"fg_copy_bgra"];
    if (!vs || !blend_bgra || !blend_yuv || !copy) { atomic_store(&g_pipelines_failed, 1); return 0; }
    MTLPixelFormat formats[2] = { MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm_sRGB };
    for (int i = 0; i < 2; i++) {
        MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
        rd.vertexFunction = vs;
        rd.colorAttachments[0].pixelFormat = formats[i];
        rd.fragmentFunction = blend_bgra;
        id<MTLRenderPipelineState> bgra = [dev newRenderPipelineStateWithDescriptor:rd error:&err];
        rd.fragmentFunction = blend_yuv;
        id<MTLRenderPipelineState> yuv = [dev newRenderPipelineStateWithDescriptor:rd error:&err];
        rd.fragmentFunction = copy;
        id<MTLRenderPipelineState> cp = [dev newRenderPipelineStateWithDescriptor:rd error:&err];
        if (!bgra || !yuv || !cp) {
            fprintf(stderr, "[apple-fg] blend pipeline failed: %s\n", err.localizedDescription.UTF8String);
            atomic_store(&g_pipelines_failed, 1);
            return 0;
        }
        if (i == 0) {
            g_pso_blend_bgra = bgra;
            g_pso_blend_yuv = yuv;
            g_pso_copy = cp;
        } else {
            g_pso_blend_bgra_srgb = bgra;
            g_pso_blend_yuv_srgb = yuv;
            g_pso_copy_srgb = cp;
        }
    }
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    g_samp_linear = [dev newSamplerStateWithDescriptor:sd];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
    g_samp_nearest = [dev newSamplerStateWithDescriptor:sd];
    fprintf(stderr, "[apple-fg] shaders ready in %.0f ms\n", (fg_now() - t0) * 1000.0);
    return g_samp_linear && g_samp_nearest;
}

// Starts the one-time shader compilation. It takes seconds on a machine that has never compiled
// these shaders before, so it runs beside the present thread: frame generation reports Inactive
// until it is done, and the game never waits for it.
static void fg_start_compiling(id<MTLDevice> dev) {
    if (atomic_exchange(&g_pipelines_started, 1)) return;
    if (!g_init_dq) g_init_dq = dispatch_queue_create("fnv.apple-fg.init", DISPATCH_QUEUE_SERIAL);
    dispatch_async(g_init_dq, ^{
        @autoreleasepool {
            if (fg_build_pipelines(dev)) {
                atomic_store_explicit(&g_pipelines_ready, 1, memory_order_release);
            } else {
                atomic_store(&g_pipelines_failed, 1);
            }
        }
    });
}

static id<MTLRenderPipelineState> fg_blend_pso(int yuv) {
    int srgb = (g_drawable_fmt == MTLPixelFormatBGRA8Unorm_sRGB);
    if (yuv) return srgb ? g_pso_blend_yuv_srgb : g_pso_blend_yuv;
    return srgb ? g_pso_blend_bgra_srgb : g_pso_blend_bgra;
}

static id<MTLRenderPipelineState> fg_copy_pso(void) {
    return (g_drawable_fmt == MTLPixelFormatBGRA8Unorm_sRGB) ? g_pso_copy_srgb : g_pso_copy;
}

// ---- Scene cut (MetalGoose's SceneCutDetector) --------------------------------------------------

static void fg_cut_reset(void) {
    g_cut.have = 0;
    g_cut.mean = 0;
    g_cut.variance = 0;
    g_cut.warmup = 0;
}

static int fg_cut_is_cut(double change, double alpha) {
    if (!g_cut.have) {
        g_cut.have = 1;
        g_cut.mean = change;
        g_cut.variance = 0;
        g_cut.warmup = 30;
        return 0;
    }
    const double threshold = fmax(0.22, g_cut.mean + 6.0 * sqrt(g_cut.variance));
    const int cut = (g_cut.warmup == 0) && (change > threshold);
    if (g_cut.warmup > 0) g_cut.warmup--;
    const double observed = fmin(change, threshold);
    const double deviation = observed - g_cut.mean;
    g_cut.variance += (deviation * deviation - g_cut.variance) * alpha;
    g_cut.mean += alpha * deviation;
    return cut;
}

// ---- Neural Engine size ladder ------------------------------------------------------------------

// The shapes VideoToolbox's interpolator ships a model for. Measured on an M1 with macOS 27: these
// four run in 2-6 ms; 1920x1080 (its slower mode) takes 350 ms there, and a size that is not one of
// the shipped shapes either refuses every call or spends seconds compiling a model that then
// fails. So the ladder is the shipped shapes only, largest first, and everything a frame needs
// beyond them is done by resampling the conversion and the blend.
typedef struct { int w, h; } FGSize;

static int fg_ne_ladder(int frame_w, int frame_h, FGSize *out, int max) {
    if (max < 1) return 0;
    double aspect = (double)frame_w / (double)(frame_h > 0 ? frame_h : 1);
    const double r43 = 4.0 / 3.0;
    FGSize list[3];
    int n = 0;
    if (fmax(r43 / aspect, aspect / r43) <= 1.16) {
        list[n++] = (FGSize){832, 624};
        list[n++] = (FGSize){640, 480};
    } else {
        list[n++] = (FGSize){1280, 720};
        list[n++] = (FGSize){960, 540};
        list[n++] = (FGSize){640, 360};
    }
    int count = 0;
    for (int i = 0; i < n && count < max; i++) out[count++] = list[i];
    return count;
}

// ---- Neural Engine ------------------------------------------------------------------------------

static void fg_release_res_locked(void) {
    if (!g_res_valid) return;
    if (g_res_epoch == g_epoch) {
        if (g_res_engine == FG_ENGINE_ANE) {
            for (int i = 0; i < g_res_count; i++) atomic_store(&g_ane_out_busy[g_res_out_index[i]], 0);
        } else {
            atomic_store(&g_mfx_out_busy[g_res_out_index[0]], 0);
        }
    }
    g_res_valid = 0;
    g_res_count = 0;
    g_res_tex = nil;
    for (int i = 0; i < 3; i++) {
        g_res_out_index[i] = -1;
        g_res_luma[i] = nil;
        g_res_chroma[i] = nil;
        if (g_res_yuv[i]) { CVPixelBufferRelease(g_res_yuv[i]); g_res_yuv[i] = NULL; }
    }
}

static void fg_release_ext_locked(void) {
    for (int i = 0; i < 2; i++) {
        if (g_ext_out_index[i] >= 0) {
            if (g_ext_epoch == g_epoch) atomic_store(&g_ane_out_busy[g_ext_out_index[i]], 0);
            g_ext_out_index[i] = -1;
        }
        g_ext_luma[i] = nil;
        g_ext_chroma[i] = nil;
        if (g_ext_yuv[i]) { CVPixelBufferRelease(g_ext_yuv[i]); g_ext_yuv[i] = NULL; }
    }
    g_ext_count = 0;
    g_ext_prev_slot = -1;
    g_ext_curr_slot = -1;
}

static void fg_ane_release_pool(void) {
    for (int i = 0; i < 2; i++) {
        g_ane_in_luma[i] = nil;
        g_ane_in_chroma[i] = nil;
        if (g_ane_in_pb[i]) { CVPixelBufferRelease(g_ane_in_pb[i]); g_ane_in_pb[i] = NULL; }
    }
    for (int i = 0; i < FG_RING_SLOTS; i++) {
        g_ring_yuv_luma[i] = nil;
        g_ring_yuv_chroma[i] = nil;
        if (g_ring_yuv_pb[i]) { CVPixelBufferRelease(g_ring_yuv_pb[i]); g_ring_yuv_pb[i] = NULL; }
        g_ring_yuv_epoch[i] = 0;
    }
    for (int i = 0; i < FG_ANE_OUTPUTS; i++) {
        g_ane_out_luma[i] = nil;
        g_ane_out_chroma[i] = nil;
        if (g_ane_out_pb[i]) { CVPixelBufferRelease(g_ane_out_pb[i]); g_ane_out_pb[i] = NULL; }
        atomic_store(&g_ane_out_busy[i], 0);
    }
    g_ane_size_valid = 0;
}

static void fg_tag_709(CVPixelBufferRef buffer) {
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
}

static int fg_ane_make_yuv(id<MTLDevice> dev, NSDictionary *attributes, int w, int h,
                           CVPixelBufferRef *out_buffer, __strong id<MTLTexture> *out_luma, __strong id<MTLTexture> *out_chroma) {
    if (w < 16 || h < 16) return 0;
    NSMutableDictionary *attrs = attributes ? [attributes mutableCopy] : [NSMutableDictionary dictionary];
    attrs[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    attrs[(id)kCVPixelBufferMetalCompatibilityKey] = @YES;
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess || !pb) {
        return 0;
    }
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(pb);
    if (!surface) { CVPixelBufferRelease(pb); return 0; }
    MTLTextureDescriptor *ld = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                  width:w height:h mipmapped:NO];
    ld.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm
                                                                                  width:w / 2 height:h / 2 mipmapped:NO];
    cd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> luma = [dev newTextureWithDescriptor:ld iosurface:surface plane:0];
    id<MTLTexture> chroma = [dev newTextureWithDescriptor:cd iosurface:surface plane:1];
    if (!luma || !chroma) { CVPixelBufferRelease(pb); return 0; }
    fg_tag_709(pb);
    *out_buffer = pb;
    *out_luma = luma;
    *out_chroma = chroma;
    return 1;
}

static void fg_ane_end_later(VTFrameProcessor *processor, int attempt) FG_API;
static void fg_ane_end_later(VTFrameProcessor *processor, int attempt) {
    if (!processor) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), g_ane_dq ?: dispatch_get_main_queue(), ^{
        if (atomic_load(&g_ane_calls) != 0 && attempt < 20) {
            fg_ane_end_later(processor, attempt + 1);
            return;
        }
        [processor endSession];
    });
}

static void fg_ane_set_ready(id<MTLDevice> dev, VTFrameProcessor *processor,
                             VTLowLatencyFrameInterpolationConfiguration *config, int w, int h) {
    os_unfair_lock_lock(&g_lock);
    fg_ane_release_pool();
    int ok = 1;
    for (int i = 0; i < 2 && ok; i++) {
        if (!fg_ane_make_yuv(dev, config.sourcePixelBufferAttributes, w, h,
                             &g_ane_in_pb[i], &g_ane_in_luma[i], &g_ane_in_chroma[i])) ok = 0;
    }
    for (int i = 0; i < FG_RING_SLOTS && ok; i++) {
        if (!fg_ane_make_yuv(dev, config.sourcePixelBufferAttributes, w, h,
                             &g_ring_yuv_pb[i], &g_ring_yuv_luma[i], &g_ring_yuv_chroma[i])) ok = 0;
        g_ring_yuv_epoch[i] = 0;
    }
    for (int i = 0; i < FG_ANE_OUTPUTS && ok; i++) {
        if (!fg_ane_make_yuv(dev, config.destinationPixelBufferAttributes, w, h,
                             &g_ane_out_pb[i], &g_ane_out_luma[i], &g_ane_out_chroma[i])) ok = 0;
    }
    VTFrameProcessor *old = nil;
    if (ok) {
        old = g_ane_processor;
        g_ane_processor = processor;
        g_ane_w = w;
        g_ane_h = h;
        g_ane_pool_epoch++;
        g_ane_size_valid = 1;
        atomic_store(&g_ane_ready, 1);
        atomic_store(&g_ane_disabled_until, 0.0);
        g_ane_next_rung = 0;
    } else {
        fg_ane_release_pool();
        atomic_store(&g_ane_ready, 0);
        atomic_store(&g_ane_disabled_until, fg_now() + 120.0);
        fg_ane_end_later(processor, 0);
    }
    os_unfair_lock_unlock(&g_lock);
    if (old && old != processor) fg_ane_end_later(old, 0);
}

// Builds a session for the rung `rung` of the ladder, off the present thread: the model compiles for
// the size and that takes far longer than a frame.
static void fg_ane_build(id<MTLDevice> dev, int w, int h, int rung) {
    int expected = 0;
    if (!atomic_compare_exchange_strong(&g_ane_building, &expected, 1)) return;
    dispatch_async(g_ane_dq, ^{
        @autoreleasepool {
            FGSize ladder[4];
            int count = fg_ne_ladder(w, h, ladder, 4);
            if (rung < 0 || rung >= count) {
                atomic_store(&g_ane_building, 0);
                atomic_store(&g_ane_disabled_until, fg_now() + 120.0);
                return;
            }
            FGSize size = ladder[rung];
            double t0 = fg_now();
            // numberOfInterpolatedFrames:2 enables both 2x ([0.5]) and 4x ([0.25, 0.5, 0.75])
            // on the same VideoToolbox session without rebuilding.
            VTLowLatencyFrameInterpolationConfiguration *config =
                [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:size.w
                                                                            frameHeight:size.h
                                                               numberOfInterpolatedFrames:2];
            int ok420 = 0;
            if (config) {
                for (NSNumber *f in config.frameSupportedPixelFormats) {
                    if (f.unsignedIntValue == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) ok420 = 1;
                }
            }
            if (!config || !ok420) {
                fprintf(stderr, "[apple-fg] Neural Engine takes no 420v frames; using MetalFX\n");
                atomic_store(&g_ane_building, 0);
                atomic_store(&g_ane_disabled_until, fg_now() + 1e9);
                return;
            }
            VTFrameProcessor *processor = [VTFrameProcessor new];
            NSError *err = nil;
            if (![processor startSessionWithConfiguration:config error:&err]) {
                fprintf(stderr, "[apple-fg] ANE session at %dx%d failed: %s\n", size.w, size.h,
                        err.localizedDescription.UTF8String);
                atomic_store(&g_ane_building, 0);
                atomic_store(&g_ane_disabled_until, fg_now() + 600.0);
                return;
            }
            double model_time = fg_now() - t0;

            // A call that comes back at once with -19730 is a size the processor will not take even
            // though it started a session for it; one that never comes back is given up on.
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            __block int refused = 0;
            __block int failed = 0;
            CVPixelBufferRef a = NULL, b = NULL, d = NULL;
            id<MTLTexture> al = nil, ac = nil, bl = nil, bc = nil, dl = nil, dc = nil;
            int made = fg_ane_make_yuv(dev, config.sourcePixelBufferAttributes, size.w, size.h, &a, &al, &ac) &&
                       fg_ane_make_yuv(dev, config.sourcePixelBufferAttributes, size.w, size.h, &b, &bl, &bc) &&
                       fg_ane_make_yuv(dev, config.destinationPixelBufferAttributes, size.w, size.h, &d, &dl, &dc);
            if (!made) {
                if (a) CVPixelBufferRelease(a);
                if (b) CVPixelBufferRelease(b);
                if (d) CVPixelBufferRelease(d);
                fg_ane_end_later(processor, 0);
                atomic_store(&g_ane_building, 0);
                atomic_store(&g_ane_disabled_until, fg_now() + 120.0);
                return;
            }
            VTFrameProcessorFrame *fp = [[VTFrameProcessorFrame alloc] initWithBuffer:a presentationTimeStamp:CMTimeMake(0, 600)];
            VTFrameProcessorFrame *fc = [[VTFrameProcessorFrame alloc] initWithBuffer:b presentationTimeStamp:CMTimeMake(1, 600)];
            VTFrameProcessorFrame *fd = [[VTFrameProcessorFrame alloc] initWithBuffer:d presentationTimeStamp:CMTimeMake(1, 1200)];
            VTLowLatencyFrameInterpolationParameters *params =
                (fp && fc && fd) ? [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:fc
                                                                                        previousFrame:fp
                                                                                   interpolationPhase:@[@0.5]
                                                                                    destinationFrames:@[fd]]
                                 : nil;
            if (params) {
                [processor processWithParameters:params completionHandler:^(id<VTFrameProcessorParameters> p, NSError *e) {
                    if (e) {
                        NSError *ne = e;
                        if (ne.domain == VTFrameProcessorErrorDomain && ne.code == -19730) refused = 1;
                        else failed = 1;
                    }
                    dispatch_semaphore_signal(done);
                }];
            } else {
                failed = 1;
                dispatch_semaphore_signal(done);
            }
            long waited = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)));
            CVPixelBufferRelease(a);
            CVPixelBufferRelease(b);
            CVPixelBufferRelease(d);
            if (waited != 0) {
                // The probe has not come back: the session cannot be used and must not be ended
                // while that call is still on it. It goes away with the call's own reference.
                fprintf(stderr, "[apple-fg] ANE probe at %dx%d did not return; leaving the engine alone\n",
                        size.w, size.h);
                atomic_store(&g_ane_building, 0);
                atomic_store(&g_ane_disabled_until, fg_now() + 300.0);
                return;
            }
            if (failed) {
                fg_ane_end_later(processor, 0);
                atomic_store(&g_ane_building, 0);
                atomic_store(&g_ane_disabled_until, fg_now() + 120.0);
                return;
            }
            if (refused) {
                fprintf(stderr, "[apple-fg] ANE refuses %dx%d; trying a smaller size\n", size.w, size.h);
                fg_ane_end_later(processor, 0);
                atomic_store(&g_ane_building, 0);
                dispatch_async(g_fg_dq, ^{
                    if (rung + 1 < 3) {
                        g_ane_next_rung = rung + 1;
                        if (g_w && g_h) fg_ane_build(g_dev, (int)g_w, (int)g_h, rung + 1);
                    } else {
                        atomic_store(&g_ane_disabled_until, fg_now() + 1e9);
                    }
                });
                return;
            }
            fg_ane_set_ready(dev, processor, config, size.w, size.h);
            fprintf(stderr, "[apple-fg] Neural Engine ready at %dx%d (model %.2f s)\n",
                    size.w, size.h, model_time);
            atomic_store(&g_ane_building, 0);
        }
    });
}

static int fg_ane_available_now(void) {
    return g_ane_supported && atomic_load(&g_ane_ready) && g_ane_processor != nil &&
           fg_now() >= atomic_load(&g_ane_disabled_until);
}

static int fg_ane_take_output(void) {
    for (int i = 0; i < FG_ANE_OUTPUTS; i++) {
        int expected = 0;
        if (atomic_compare_exchange_strong(&g_ane_out_busy[i], &expected, 1)) return i;
    }
    if (fg_debug()) {
        fprintf(stderr, "[apple-fg] no free ANE output\n");
    }
    return -1;
}

static void fg_ane_publish(int count, const int out_index[3],
                           id<MTLTexture> __strong luma[3], id<MTLTexture> __strong chroma[3],
                           CVPixelBufferRef yuv[3], uint64_t prev_seq, uint64_t curr_seq,
                           int prev_slot, int curr_slot, int epoch) {
    os_unfair_lock_lock(&g_lock);
    if (epoch != g_epoch) {
        os_unfair_lock_unlock(&g_lock);
        for (int i = 0; i < count; i++) atomic_store(&g_ane_out_busy[out_index[i]], 0);
        fg_wait_notify(curr_seq, epoch);
        return;
    }
    fg_release_res_locked();
    g_res_valid = 1;
    g_res_epoch = g_epoch;
    g_res_engine = FG_ENGINE_ANE;
    g_res_count = count;
    g_res_prev_seq = prev_seq;
    g_res_curr_seq = curr_seq;
    g_res_prev_slot = prev_slot;
    g_res_curr_slot = curr_slot;
    g_res_tex = nil;
    for (int i = 0; i < count; i++) {
        g_res_out_index[i] = out_index[i];
        g_res_luma[i] = luma[i];
        g_res_chroma[i] = chroma[i];
        g_res_yuv[i] = yuv[i];
        if (g_res_yuv[i]) CVPixelBufferRetain(g_res_yuv[i]);
    }
    os_unfair_lock_unlock(&g_lock);
    fg_wait_notify(curr_seq, epoch);
}

static void fg_after_capture(uint64_t prev_seq, uint64_t curr_seq, int prev_slot, int curr_slot,
                             double interval, double change) FG_API;

static void fg_finish_inflight(void) {
    atomic_store(&g_inflight, 0);
    if (g_pend_valid && g_pend_epoch == g_epoch) {
        g_pend_valid = 0;
        fg_after_capture(g_pend_prev_seq, g_pend_curr_seq, g_pend_prev_slot, g_pend_curr_slot,
                         g_pend_interval, g_pend_change);
    }
}

static void fg_ane_submit(id<MTLDevice> dev, uint64_t prev_seq, uint64_t curr_seq, int prev_slot, int curr_slot) {
    if (!atomic_load(&g_ane_ready) || !fg_ane_available_now()) {
        if (fg_debug()) fprintf(stderr, "[apple-fg] ANE not ready for %llu-%llu\n",
                                (unsigned long long)prev_seq, (unsigned long long)curr_seq);
        atomic_store(&g_inflight, 0);
        fg_wait_notify(curr_seq, g_epoch);
        return;
    }
    int expected = 0;
    if (!atomic_compare_exchange_strong(&g_ane_calls, &expected, 1)) { atomic_store(&g_inflight, 0); fg_wait_notify(curr_seq, g_epoch); return; }
    int want = (atomic_load(&g_multiplier) == 4) ? 3 : 1;
    int out_idx[3] = {-1, -1, -1};
    for (int i = 0; i < want; i++) {
        out_idx[i] = fg_ane_take_output();
        if (out_idx[i] < 0) {
            for (int j = 0; j < i; j++) atomic_store(&g_ane_out_busy[out_idx[j]], 0);
            atomic_store(&g_ane_calls, 0);
            atomic_store(&g_inflight, 0);
            fg_wait_notify(curr_seq, g_epoch);
            return;
        }
    }
    if (fg_debug()) fprintf(stderr, "[apple-fg] ANE submit %llu-%llu count=%d out=%d\n",
                            (unsigned long long)prev_seq, (unsigned long long)curr_seq, want, out_idx[0]);

    os_unfair_lock_lock(&g_lock);
    int epoch = g_epoch;
    VTFrameProcessor *processor = g_ane_processor;
    int w = g_ane_w, h = g_ane_h;
    int use_preconv = (g_ane_pool_epoch > 0 &&
                       g_ring_yuv_epoch[prev_slot] == g_ane_pool_epoch &&
                       g_ring_yuv_epoch[curr_slot] == g_ane_pool_epoch &&
                       g_ring_yuv_pb[prev_slot] && g_ring_yuv_pb[curr_slot]);
    id<MTLTexture> in_luma[2] = { g_ane_in_luma[0], g_ane_in_luma[1] };
    id<MTLTexture> in_chroma[2] = { g_ane_in_chroma[0], g_ane_in_chroma[1] };
    CVPixelBufferRef in_pb0 = use_preconv ? g_ring_yuv_pb[prev_slot] : g_ane_in_pb[0];
    CVPixelBufferRef in_pb1 = use_preconv ? g_ring_yuv_pb[curr_slot] : g_ane_in_pb[1];
    if (in_pb0) CVPixelBufferRetain(in_pb0);
    if (in_pb1) CVPixelBufferRetain(in_pb1);
    id<MTLTexture> out_luma[3] = {nil, nil, nil};
    id<MTLTexture> out_chroma[3] = {nil, nil, nil};
    CVPixelBufferRef out_pb[3] = {NULL, NULL, NULL};
    int outs_ok = 1;
    for (int i = 0; i < want; i++) {
        out_luma[i] = g_ane_out_luma[out_idx[i]];
        out_chroma[i] = g_ane_out_chroma[out_idx[i]];
        out_pb[i] = g_ane_out_pb[out_idx[i]];
        if (out_pb[i]) CVPixelBufferRetain(out_pb[i]);
        if (!out_pb[i] || !out_luma[i] || !out_chroma[i]) outs_ok = 0;
    }
    id<MTLTexture> ring_prev = g_ring[prev_slot];
    id<MTLTexture> ring_curr = g_ring[curr_slot];
    os_unfair_lock_unlock(&g_lock);

    int inputs_ok = (processor && w > 0 && h > 0 && in_pb0 && in_pb1 && outs_ok &&
                     (use_preconv || (ring_prev && ring_curr)));
    id<MTLCommandBuffer> cb = (!use_preconv && inputs_ok) ? [g_cmd_queue commandBuffer] : nil;
    if (!inputs_ok || (!use_preconv && !cb)) {
        if (in_pb0) CVPixelBufferRelease(in_pb0);
        if (in_pb1) CVPixelBufferRelease(in_pb1);
        for (int i = 0; i < want; i++) {
            if (out_pb[i]) CVPixelBufferRelease(out_pb[i]);
            atomic_store(&g_ane_out_busy[out_idx[i]], 0);
        }
        atomic_store(&g_ane_calls, 0);
        atomic_store(&g_inflight, 0);
        fg_wait_notify(curr_seq, epoch);
        return;
    }

    VTFrameProcessorFrame *previous = [[VTFrameProcessorFrame alloc] initWithBuffer:in_pb0
                                                               presentationTimeStamp:CMTimeMake(0, 2400)];
    VTFrameProcessorFrame *source = [[VTFrameProcessorFrame alloc] initWithBuffer:in_pb1
                                                             presentationTimeStamp:CMTimeMake(4, 2400)];
    VTLowLatencyFrameInterpolationParameters *params = nil;
    if (want == 3) {
        VTFrameProcessorFrame *d0 = [[VTFrameProcessorFrame alloc] initWithBuffer:out_pb[0] presentationTimeStamp:CMTimeMake(1, 2400)];
        VTFrameProcessorFrame *d1 = [[VTFrameProcessorFrame alloc] initWithBuffer:out_pb[1] presentationTimeStamp:CMTimeMake(2, 2400)];
        VTFrameProcessorFrame *d2 = [[VTFrameProcessorFrame alloc] initWithBuffer:out_pb[2] presentationTimeStamp:CMTimeMake(3, 2400)];
        if (previous && source && d0 && d1 && d2) {
            params = [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:source
                                                                            previousFrame:previous
                                                                       interpolationPhase:@[@0.25, @0.5, @0.75]
                                                                        destinationFrames:@[d0, d1, d2]];
        }
    } else {
        VTFrameProcessorFrame *d0 = [[VTFrameProcessorFrame alloc] initWithBuffer:out_pb[0] presentationTimeStamp:CMTimeMake(2, 2400)];
        if (previous && source && d0) {
            params = [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:source
                                                                            previousFrame:previous
                                                                       interpolationPhase:@[@0.5]
                                                                        destinationFrames:@[d0]];
        }
    }
    if (!params) {
        if (in_pb0) CVPixelBufferRelease(in_pb0);
        if (in_pb1) CVPixelBufferRelease(in_pb1);
        for (int i = 0; i < want; i++) {
            if (out_pb[i]) CVPixelBufferRelease(out_pb[i]);
            atomic_store(&g_ane_out_busy[out_idx[i]], 0);
        }
        atomic_store(&g_ane_calls, 0);
        atomic_store(&g_inflight, 0);
        fg_wait_notify(curr_seq, epoch);
        return;
    }
    int idx0 = out_idx[0], idx1 = out_idx[1], idx2 = out_idx[2];
    id<MTLTexture> l0 = out_luma[0], l1 = out_luma[1], l2 = out_luma[2];
    id<MTLTexture> c0 = out_chroma[0], c1 = out_chroma[1], c2 = out_chroma[2];
    CVPixelBufferRef p0 = out_pb[0], p1 = out_pb[1], p2 = out_pb[2];
    void (^finish_ane)(BOOL, double) = ^(BOOL ok, double spent) {
        dispatch_async(g_fg_dq, ^{
            if (in_pb0) CVPixelBufferRelease(in_pb0);
            if (in_pb1) CVPixelBufferRelease(in_pb1);
            int idxs[3] = {idx0, idx1, idx2};
            id<MTLTexture> ls[3] = {l0, l1, l2};
            id<MTLTexture> cs[3] = {c0, c1, c2};
            CVPixelBufferRef ps[3] = {p0, p1, p2};
            atomic_store(&g_ane_calls, 0);
            if (!ok || epoch != g_epoch) {
                if (fg_debug()) fprintf(stderr, "[apple-fg] ANE %llu-%llu failed (ok=%d epoch=%d/%d)\n",
                                        (unsigned long long)prev_seq, (unsigned long long)curr_seq, ok, epoch, g_epoch);
                for (int i = 0; i < want; i++) {
                    if (ps[i]) CVPixelBufferRelease(ps[i]);
                    atomic_store(&g_ane_out_busy[idxs[i]], 0);
                }
                fg_wait_notify(curr_seq, epoch);
                fg_finish_inflight();
                return;
            }
            g_ane_samples++;
            g_ane_time = (g_ane_samples == 1) ? spent : (g_ane_time * 0.8 + spent * 0.2);
            fg_ane_publish(want, idxs, ls, cs, ps, prev_seq, curr_seq, prev_slot, curr_slot, epoch);
            for (int i = 0; i < want; i++) {
                if (ps[i]) CVPixelBufferRelease(ps[i]);
            }
            fg_finish_inflight();
        });
    };

    double t0 = fg_now();
    if (use_preconv) {
        // Fast path: both frames were already converted to 4:2:0 inside their capture command
        // buffers, so submit directly to the Neural Engine with zero GPU queue contention.
        [processor processWithParameters:params completionHandler:^(id<VTFrameProcessorParameters> p, NSError *e) {
            (void)p;
            finish_ane(e == nil, fg_now() - t0);
        }];
        return;
    }

    // Cold-start fallback for the first pair right after ANE session creation: convert both
    // frames on a separate command buffer before running the frame processor.
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:(g_w == (NSUInteger)w && g_h == (NSUInteger)h) ? g_pso_420 : g_pso_420_scaled];
    [e setTexture:ring_prev atIndex:0];
    [e setTexture:in_luma[0] atIndex:1];
    [e setTexture:in_chroma[0] atIndex:2];
    [e dispatchThreadgroups:MTLSizeMake(((NSUInteger)w / 2 + 15) / 16, ((NSUInteger)h / 2 + 15) / 16, 1)
     threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [e setTexture:ring_curr atIndex:0];
    [e setTexture:in_luma[1] atIndex:1];
    [e setTexture:in_chroma[1] atIndex:2];
    [e dispatchThreadgroups:MTLSizeMake(((NSUInteger)w / 2 + 15) / 16, ((NSUInteger)h / 2 + 15) / 16, 1)
     threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [e endEncoding];
    [processor processWithCommandBuffer:cb parameters:params];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
        finish_ane(b.status == MTLCommandBufferStatusCompleted, fg_now() - t0);
    }];
    [cb commit];
}

// ---- MetalFX and the Media Engine ---------------------------------------------------------------

static double fg_motion_cost(int rung, int w, int h) {
    static const int divisors[3] = {2, 1, 2};
    static const double ns_per_pixel[3] = {11.9, 0.8, 0.8};
    int r = rung < 0 ? 0 : (rung > 2 ? 2 : rung);
    double searched = (double)(w / divisors[r]) * (double)(h / divisors[r]);
    return 0.0017 + 0.65e-9 * (double)w * (double)h + ns_per_pixel[r] * 1e-9 * searched;
}

static int fg_motion_choose(int current, int w, int h, double interval) {
    double t = fmin(interval, 1.0 / 24.0);
    if (t <= 0.0) t = 1.0 / 30.0;
    double time[3];
    for (int r = 0; r < 3; r++) {
        int skip = 0;
        for (int i = 0; i < g_me_refused_count; i++) if (g_me_refused[i] == r) skip = 1;
        time[r] = skip ? 1e9 : fg_motion_cost(r, w, h);
    }
    if (current < 0) {
        for (int r = 0; r < 3; r++) if (time[r] <= 0.6 * t) return r;
        return 2;
    }
    if (time[current] > 0.75 * t) {
        for (int r = current + 1; r < 3; r++) if (time[r] <= 0.6 * t) return r;
        return 2;
    }
    if (current > 0 && time[current - 1] <= 0.5 * t) return current - 1;
    return current;
}

static int fg_me_ensure(id<MTLDevice> dev, int w, int h, int rung) {
    if (g_me_session && g_me_rung == rung && g_me_w == w && g_me_h == h) return 1;
    if (g_me_session) {
        VTMotionEstimationSessionInvalidate(g_me_session);
        CFRelease(g_me_session);
        g_me_session = NULL;
    }
    g_me_rung = -1;
    for (int i = 0; i < 2; i++) {
        g_me_luma[i] = nil;
        if (g_me_luma_pb[i]) { CVPixelBufferRelease(g_me_luma_pb[i]); g_me_luma_pb[i] = NULL; }
    }
    static const int divisors[3] = {2, 1, 2};
    static const int blocks[3] = {4, 16, 16};
    int divisor = divisors[rung], block = blocks[rung];
    int sw = w / divisor, sh = h / divisor;
    if (sw < 16 || sh < 16) return 0;
    NSDictionary *options = @{
        (__bridge NSString *)kVTMotionEstimationSessionCreationOption_UseMultiPassSearch: @YES,
        (__bridge NSString *)kVTMotionEstimationSessionCreationOption_MotionVectorSize: @(block),
    };
    VTMotionEstimationSessionRef session = NULL;
    if (VTMotionEstimationSessionCreate(kCFAllocatorDefault, (__bridge CFDictionaryRef)options,
                                        (uint32_t)sw, (uint32_t)sh, &session) != noErr || !session) {
        return 0;
    }
    CFDictionaryRef attrs = NULL;
    if (VTMotionEstimationSessionCopySourcePixelBufferAttributes(session, &attrs) != noErr || !attrs) {
        VTMotionEstimationSessionInvalidate(session);
        CFRelease(session);
        return 0;
    }
    NSMutableDictionary *pb_attrs = [(__bridge NSDictionary *)attrs mutableCopy];
    CFRelease(attrs);
    pb_attrs[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    pb_attrs[(id)kCVPixelBufferMetalCompatibilityKey] = @YES;
    pb_attrs[(id)kCVPixelBufferPixelFormatTypeKey] = @(kCVPixelFormatType_OneComponent8);
    for (int i = 0; i < 2; i++) {
        CVPixelBufferRef pb = NULL;
        if (CVPixelBufferCreate(kCFAllocatorDefault, sw, sh, kCVPixelFormatType_OneComponent8,
                                (__bridge CFDictionaryRef)pb_attrs, &pb) != kCVReturnSuccess || !pb) {
            VTMotionEstimationSessionInvalidate(session);
            CFRelease(session);
            return 0;
        }
        IOSurfaceRef surface = CVPixelBufferGetIOSurface(pb);
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                     width:sw height:sh mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        g_me_luma[i] = surface ? [dev newTextureWithDescriptor:d iosurface:surface plane:0] : nil;
        if (!g_me_luma[i]) {
            CVPixelBufferRelease(pb);
            VTMotionEstimationSessionInvalidate(session);
            CFRelease(session);
            return 0;
        }
        g_me_luma_pb[i] = pb;
    }
    g_me_session = session;
    g_me_rung = rung;
    g_me_w = w;
    g_me_h = h;
    g_me_divisor = divisor;
    g_me_vec_w = (sw + block - 1) / block;
    g_me_vec_h = (sh + block - 1) / block;
    return 1;
}

static void fg_mfx_ensure_resources(id<MTLDevice> dev, NSUInteger in_w, NSUInteger in_h,
                                    NSUInteger out_w, NSUInteger out_h, id scaler) {
    if (in_w < 64 || in_h < 64 || in_w > out_w || in_h > out_h) {
        in_w = out_w;
        in_h = out_h;
        scaler = nil;
    }
    if (g_mfx && g_mfx_size_valid && g_mfx_in_w == in_w && g_mfx_in_h == in_h && g_mfx_scaler == scaler) return;
    g_mfx = nil;
    g_mfx_scaler = nil;
    g_mfx_in_w = 0;
    g_mfx_in_h = 0;
    for (int i = 0; i < FG_MFX_OUTPUTS; i++) { g_mfx_out[i] = nil; atomic_store(&g_mfx_out_busy[i], 0); }
    MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
    d.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
    d.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
    d.depthTextureFormat = MTLPixelFormatR32Float;
    d.motionTextureFormat = MTLPixelFormatRG16Float;
    d.uiTextureFormat = MTLPixelFormatBGRA8Unorm;
    d.inputWidth = in_w;
    d.inputHeight = in_h;
    d.outputWidth = out_w;
    d.outputHeight = out_h;
    if (scaler) d.scaler = (id<MTLFXFrameInterpolatableScaler>)scaler;
    g_mfx = [d newFrameInterpolatorWithDevice:dev];
    if (!g_mfx && scaler) {
        // Fallback cleanly to uncoupled interpolator if the coupled scaler was rejected.
        scaler = nil;
        in_w = out_w;
        in_h = out_h;
        d.scaler = nil;
        d.inputWidth = in_w;
        d.inputHeight = in_h;
        g_mfx = [d newFrameInterpolatorWithDevice:dev];
    }
    if (!g_mfx) {
        fprintf(stderr, "[apple-fg] MetalFX frame interpolator unavailable\n");
        atomic_store(&g_mfx_disabled_until, fg_now() + 1e9);
        return;
    }
    for (int i = 0; i < FG_MFX_OUTPUTS; i++) {
        g_mfx_out[i] = fg_texture(dev, MTLPixelFormatBGRA8Unorm, out_w, out_h,
                                  MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    }
    g_mfx_depth = fg_texture(dev, MTLPixelFormatR32Float, in_w, in_h,
                             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    g_mfx_motion = fg_texture(dev, MTLPixelFormatRG16Float, in_w, in_h,
                              MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    g_mfx_dense = fg_texture(dev, MTLPixelFormatRG16Float, in_w, in_h,
                             MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    if (!g_mfx_global) g_mfx_global = [dev newBufferWithLength:16 options:MTLResourceStorageModePrivate];
    g_mfx_raw = nil;
    g_mfx_vectors = nil;
    g_mfx_size_valid = (g_mfx_out[0] && g_mfx_depth && g_mfx_motion && g_mfx_dense && g_mfx_global) ? 1 : 0;
    if (!g_mfx_size_valid) {
        fprintf(stderr, "[apple-fg] MetalFX resources could not be allocated\n");
        atomic_store(&g_mfx_disabled_until, fg_now() + 1e9);
        return;
    }
    g_mfx_scaler = scaler;
    g_mfx_in_w = in_w;
    g_mfx_in_h = in_h;
    g_mfx_first = 1;
    g_mfx_last_ui = 0;
    g_mfx_warmup = 0;
    g_mfx_depth_clear = 1;
    atomic_store(&g_mfx_ready, 1);
    atomic_store(&g_mfx_disabled_until, 0.0);
    if (scaler) {
        fprintf(stderr, "[apple-fg] MetalFX ready (%lux%lu -> %lux%lu, coupled MTLFXTemporalScaler)\n",
                (unsigned long)in_w, (unsigned long)in_h, (unsigned long)out_w, (unsigned long)out_h);
    } else {
        fprintf(stderr, "[apple-fg] MetalFX ready (%lux%lu)\n", (unsigned long)out_w, (unsigned long)out_h);
    }
}

static int fg_mfx_available_now(void) {
    return g_mfx_supported && atomic_load(&g_mfx_ready) && g_mfx != nil &&
           fg_now() >= atomic_load(&g_mfx_disabled_until);
}

static int fg_mfx_take_output(void) {
    for (int i = 0; i < FG_MFX_OUTPUTS; i++) {
        int expected = 0;
        if (atomic_compare_exchange_strong(&g_mfx_out_busy[i], &expected, 1)) return i;
    }
    return -1;
}

static id<MTLTexture> fg_wrap_motion(id<MTLDevice> dev, CVPixelBufferRef pb) {
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(pb);
    if (!surface) return nil;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                                                                 width:CVPixelBufferGetWidth(pb)
                                                                                height:CVPixelBufferGetHeight(pb)
                                                                              mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:d iosurface:surface plane:0];
}

static void fg_mfx_publish(id<MTLTexture> out, int out_index, uint64_t prev_seq, uint64_t curr_seq,
                           int prev_slot, int curr_slot, int epoch, int ui_composited) {
    os_unfair_lock_lock(&g_lock);
    if (epoch != g_epoch) {
        os_unfair_lock_unlock(&g_lock);
        atomic_store(&g_mfx_out_busy[out_index], 0);
        fg_wait_notify(curr_seq, epoch);
        return;
    }
    fg_release_res_locked();
    g_res_valid = 1;
    g_res_epoch = epoch;
    g_res_engine = FG_ENGINE_METALFX;
    g_res_count = 1;
    g_res_ui_composited = ui_composited;
    g_res_prev_seq = prev_seq;
    g_res_curr_seq = curr_seq;
    g_res_prev_slot = prev_slot;
    g_res_curr_slot = curr_slot;
    g_res_out_index[0] = out_index;
    g_res_tex = out;
    os_unfair_lock_unlock(&g_lock);
    fg_wait_notify(curr_seq, epoch);
}

static void fg_mfx_encode(id<MTLDevice> dev, CVPixelBufferRef vectors, uint64_t prev_seq, uint64_t curr_seq,
                          int prev_slot, int curr_slot, double interval, int epoch) {
    if (epoch != g_epoch || !g_mfx || !g_mfx_size_valid) { fg_wait_notify(curr_seq, epoch); fg_finish_inflight(); return; }
    id<MTLTexture> field = fg_wrap_motion(dev, vectors);
    if (!field) { fg_wait_notify(curr_seq, epoch); fg_finish_inflight(); return; }
    CVPixelBufferRetain(vectors);

    int vec_w = g_me_vec_w, vec_h = g_me_vec_h;
    if (!g_mfx_raw || g_mfx_raw.width != (NSUInteger)vec_w || g_mfx_raw.height != (NSUInteger)vec_h) {
        g_mfx_raw = fg_texture(dev, MTLPixelFormatRG16Float, (NSUInteger)vec_w, (NSUInteger)vec_h,
                               MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        g_mfx_vectors = fg_texture(dev, MTLPixelFormatRG16Float, (NSUInteger)vec_w, (NSUInteger)vec_h,
                                   MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    }
    if (!g_mfx_vectors) { CVPixelBufferRelease(vectors); fg_wait_notify(curr_seq, epoch); fg_finish_inflight(); return; }
    int out_index = fg_mfx_take_output();
    if (out_index < 0) { CVPixelBufferRelease(vectors); fg_wait_notify(curr_seq, epoch); fg_finish_inflight(); return; }

    // History: a pair that was not fed leaves the interpolator's multi-frame history stale, so
    // reset history for that pass. Only suppress output on initial cold-start (g_mfx_first);
    // when a pair was skipped under GPU load, prevColorTexture and colorTexture are still two
    // consecutive frames of the same scene, so discarding the output would feed a reset loop.
    int reset = g_mfx_first || (g_mfx_last_curr != prev_seq);
    if (g_mfx_first) { g_mfx_warmup = 2; g_mfx_first = 0; }
    g_mfx_last_curr = curr_seq;
    int produces = (g_mfx_warmup == 0);
    if (!produces) g_mfx_warmup--;

    id<MTLCommandBuffer> cb = [g_cmd_queue commandBuffer];
    if (!cb) { CVPixelBufferRelease(vectors); atomic_store(&g_mfx_out_busy[out_index], 0); fg_wait_notify(curr_seq, epoch); fg_finish_inflight(); return; }
    if (g_mfx_depth_clear) {
        // Captured content has no depth: a plane at the far plane is the honest answer, and MetalFX
        // refuses a depth texture whose contents were never written.
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = g_mfx_depth;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 0, 0);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re endEncoding];
        g_mfx_depth_clear = 0;
    }
    float scale = (float)g_me_divisor;
    float coverage[2] = { (float)vec_w / (float)field.width, (float)vec_h / (float)field.height };
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:g_pso_copy_motion];
    [e setTexture:field atIndex:0];
    [e setTexture:g_mfx_raw atIndex:1];
    [e setBytes:&scale length:4 atIndex:0];
    [e setBytes:coverage length:8 atIndex:1];
    [e dispatchThreadgroups:MTLSizeMake(((NSUInteger)vec_w + 15) / 16, ((NSUInteger)vec_h + 15) / 16, 1)
     threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [e setComputePipelineState:g_pso_global_motion];
    [e setTexture:g_mfx_raw atIndex:0];
    [e setBuffer:g_mfx_global offset:0 atIndex:0];
    [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
    float frame_width = (float)g_w;
    [e setComputePipelineState:g_pso_despeckle];
    [e setTexture:g_mfx_raw atIndex:0];
    [e setTexture:g_mfx_vectors atIndex:1];
    [e setBuffer:g_mfx_global offset:0 atIndex:0];
    [e setBytes:&frame_width length:4 atIndex:1];
    [e dispatchThreadgroups:MTLSizeMake(((NSUInteger)vec_w + 15) / 16, ((NSUInteger)vec_h + 15) / 16, 1)
     threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    // One vector per input pixel, expanded from the block field.
    float one = 1.0f;
    float full[2] = { 1.0f, 1.0f };
    NSUInteger in_w = g_mfx_in_w ? g_mfx_in_w : g_w;
    NSUInteger in_h = g_mfx_in_h ? g_mfx_in_h : g_h;
    [e setComputePipelineState:g_pso_copy_motion];
    [e setTexture:g_mfx_vectors atIndex:0];
    [e setTexture:g_mfx_dense atIndex:1];
    [e setBytes:&one length:4 atIndex:0];
    [e setBytes:full length:8 atIndex:1];
    [e dispatchThreadgroups:MTLSizeMake((in_w + 15) / 16, (in_h + 15) / 16, 1)
     threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [e endEncoding];

    g_mfx.colorTexture = g_ring[curr_slot];
    g_mfx.prevColorTexture = g_ring[prev_slot];
    g_mfx.outputTexture = g_mfx_out[out_index];
    g_mfx.depthTexture = g_mfx_depth;
    g_mfx.motionTexture = g_mfx_dense;
    g_mfx.uiTexture = nil;
    g_mfx.uiTextureComposited = NO;
    g_mfx.jitterOffsetX = 0.0f;
    g_mfx.jitterOffsetY = 0.0f;
    g_mfx_last_ui = 0;
    atomic_store(&g_mfx_ui_active, 0);
    atomic_store(&g_mfx_coupled_active, 0);
    g_mfx.motionVectorScaleX = (float)in_w / (float)(g_w ? g_w : 1);
    g_mfx.motionVectorScaleY = (float)in_h / (float)(g_h ? g_h : 1);
    g_mfx.depthReversed = NO;
    g_mfx.nearPlane = 0.1f;
    g_mfx.farPlane = 1000.0f;
    g_mfx.fieldOfView = 1.0f;
    g_mfx.aspectRatio = (float)g_w / (float)(g_h ? g_h : 1);
    g_mfx.deltaTime = (float)fmax(0.0001, interval);
    g_mfx.shouldResetHistory = reset ? YES : NO;
    [g_mfx encodeToCommandBuffer:cb];

    double t0 = fg_now();
    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
        CVPixelBufferRelease(vectors);
        double spent = fg_now() - t0;
        BOOL ok = (b.status == MTLCommandBufferStatusCompleted);
        dispatch_async(g_fg_dq, ^{
            if (!ok) {
                atomic_store(&g_mfx_out_busy[out_index], 0);
                fg_wait_notify(curr_seq, epoch);
                fg_finish_inflight();
                return;
            }
            g_mfx_samples++;
            g_mfx_time = (g_mfx_samples == 1) ? spent : (g_mfx_time * 0.9 + spent * 0.1);
            if (produces) fg_mfx_publish(g_mfx_out[out_index], out_index, prev_seq, curr_seq, prev_slot, curr_slot, epoch, 0);
            else { atomic_store(&g_mfx_out_busy[out_index], 0); fg_wait_notify(curr_seq, epoch); }
            fg_finish_inflight();
        });
    }];
    if (!produces) fg_wait_notify(curr_seq, epoch);
    [cb commit];
}

typedef struct {
    float c[15];
    float p[15];
    float d[3];
    float mv_sign;
} FGCamMotionUniforms;

static void fg_mfx_encode_camera(id<MTLDevice> dev, id<MTLTexture> ring_prev, id<MTLTexture> ring_curr,
                                 id<MTLTexture> scene_prev, id<MTLTexture> scene_curr,
                                 int prev_has_ui, int curr_has_ui,
                                 float curr_jx, float curr_jy,
                                 id<MTLTexture> depth_curr, const FGCameraSnap *prev_cam, const FGCameraSnap *curr_cam,
                                 uint64_t prev_seq, uint64_t curr_seq, int prev_slot, int curr_slot,
                                 double interval, int epoch) {
    (void)dev;
    if (epoch != g_epoch || !g_mfx || !g_mfx_size_valid || !g_pso_cam_motion || !g_mfx_dense) {
        fg_wait_notify(curr_seq, epoch);
        fg_finish_inflight();
        return;
    }
    NSUInteger in_w = g_mfx_in_w ? g_mfx_in_w : g_w;
    NSUInteger in_h = g_mfx_in_h ? g_mfx_in_h : g_h;
    if (depth_curr.width != in_w || depth_curr.height != in_h ||
        g_mfx_dense.width != in_w || g_mfx_dense.height != in_h) {
        fg_wait_notify(curr_seq, epoch);
        fg_finish_inflight();
        return;
    }
    int out_index = fg_mfx_take_output();
    if (out_index < 0) { fg_wait_notify(curr_seq, epoch); fg_finish_inflight(); return; }

    double dx = curr_cam->pos[0] - prev_cam->pos[0];
    double dy = curr_cam->pos[1] - prev_cam->pos[1];
    double dz = curr_cam->pos[2] - prev_cam->pos[2];
    double dist2 = dx * dx + dy * dy + dz * dz;
    float dot_d = curr_cam->cam[0] * prev_cam->cam[0] +
                  curr_cam->cam[1] * prev_cam->cam[1] +
                  curr_cam->cam[2] * prev_cam->cam[2];
    float near_p = curr_cam->cam[13];
    float far_p = curr_cam->cam[14];
    int cam_cut = (dist2 > 500.0 * 500.0) || (dot_d < 0.7f) || !(near_p > 0.0f && far_p > near_p);
    if (near_p < 0.001f) near_p = 0.001f;
    if (far_p <= near_p + 1.0f) far_p = near_p + 1000.0f;

    float rl = fabsf(curr_cam->cam[10] - curr_cam->cam[9]);
    float tb = fabsf(curr_cam->cam[11] - curr_cam->cam[12]);
    float fov_deg = (tb > 1e-4f) ? (2.0f * atanf(0.5f * tb) * (180.0f / 3.14159265f)) : 75.0f;
    if (fov_deg < 10.0f || fov_deg > 170.0f) fov_deg = 75.0f;
    float aspect = (rl > 1e-4f && tb > 1e-4f) ? (rl / tb) : ((float)g_w / (float)(g_h ? g_h : 1));

    int use_ui = (prev_has_ui && curr_has_ui && scene_prev && scene_curr) ? 1 : 0;
    int ui_changed = (use_ui != g_mfx_last_ui);
    int reset = g_mfx_first || (g_mfx_last_curr != prev_seq) || cam_cut || ui_changed;
    if (g_mfx_first) { g_mfx_warmup = 2; g_mfx_first = 0; }
    else if (cam_cut) { g_mfx_warmup = 1; }
    g_mfx_last_ui = use_ui;
    g_mfx_last_curr = curr_seq;
    int produces = (g_mfx_warmup == 0);
    if (!produces) g_mfx_warmup--;

    id<MTLCommandBuffer> cb = [g_cmd_queue commandBuffer];
    if (!cb) {
        atomic_store(&g_mfx_out_busy[out_index], 0);
        fg_wait_notify(curr_seq, epoch);
        fg_finish_inflight();
        return;
    }

    FGCamMotionUniforms u;
    memcpy(u.c, curr_cam->cam, sizeof(u.c));
    memcpy(u.p, prev_cam->cam, sizeof(u.p));
    u.d[0] = (float)dx;
    u.d[1] = (float)dy;
    u.d[2] = (float)dz;
    u.mv_sign = fg_cam_mv_sign();

    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:g_pso_cam_motion];
    [ce setTexture:depth_curr atIndex:0];
    [ce setTexture:g_mfx_dense atIndex:1];
    [ce setBytes:&u length:sizeof(u) atIndex:0];
    [ce dispatchThreadgroups:MTLSizeMake((in_w + 15) / 16, (in_h + 15) / 16, 1)
       threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [ce endEncoding];

    if (use_ui) {
        g_mfx.colorTexture = scene_curr;
        g_mfx.prevColorTexture = scene_prev;
        g_mfx.uiTexture = ring_curr;
        g_mfx.uiTextureComposited = YES;
    } else {
        g_mfx.colorTexture = ring_curr;
        g_mfx.prevColorTexture = ring_prev;
        g_mfx.uiTexture = nil;
        g_mfx.uiTextureComposited = NO;
    }
    int coupled = (g_mfx_scaler != nil) ? 1 : 0;
    g_mfx.jitterOffsetX = coupled ? curr_jx : 0.0f;
    g_mfx.jitterOffsetY = coupled ? curr_jy : 0.0f;
    g_mfx.outputTexture = g_mfx_out[out_index];
    g_mfx.depthTexture = depth_curr;
    g_mfx.motionTexture = g_mfx_dense;
    g_mfx.motionVectorScaleX = 1.0f;
    g_mfx.motionVectorScaleY = 1.0f;
    g_mfx.depthReversed = NO;
    g_mfx.nearPlane = near_p;
    g_mfx.farPlane = far_p;
    g_mfx.fieldOfView = fov_deg;
    g_mfx.aspectRatio = aspect;
    g_mfx.deltaTime = (float)fmax(0.0001, interval);
    g_mfx.shouldResetHistory = reset ? YES : NO;
    [g_mfx encodeToCommandBuffer:cb];

    static int logged_cam_motion;
    if (!logged_cam_motion) {
        logged_cam_motion = 1;
        fprintf(stderr, "[apple-fg] MetalFX using real NiCamera motion + depth (%lux%lu -> %lux%lu, fov=%.1f deg, near=%.2f, far=%.0f)\n",
                (unsigned long)in_w, (unsigned long)in_h, (unsigned long)g_w, (unsigned long)g_h, fov_deg, near_p, far_p);
    }
    static int logged_ui_sep;
    if (use_ui && !logged_ui_sep) {
        logged_ui_sep = 1;
        fprintf(stderr, "[apple-fg] MetalFX native HUD separation active (uiTextureComposited=YES)\n");
    }
    atomic_store(&g_mfx_cam_active, 1);
    atomic_store(&g_mfx_ui_active, use_ui);
    atomic_store(&g_mfx_coupled_active, coupled);

    double t0 = fg_now();
    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
        double spent = fg_now() - t0;
        BOOL ok = (b.status == MTLCommandBufferStatusCompleted);
        dispatch_async(g_fg_dq, ^{
            if (!ok) {
                atomic_store(&g_mfx_out_busy[out_index], 0);
                fg_wait_notify(curr_seq, epoch);
                fg_finish_inflight();
                return;
            }
            g_mfx_samples++;
            g_mfx_time = (g_mfx_samples == 1) ? spent : (g_mfx_time * 0.9 + spent * 0.1);
            if (produces) fg_mfx_publish(g_mfx_out[out_index], out_index, prev_seq, curr_seq, prev_slot, curr_slot, epoch, use_ui);
            else { atomic_store(&g_mfx_out_busy[out_index], 0); fg_wait_notify(curr_seq, epoch); }
            fg_finish_inflight();
        });
    }];
    if (!produces) fg_wait_notify(curr_seq, epoch);
    [cb commit];
}

static void fg_mfx_submit(id<MTLDevice> dev, uint64_t prev_seq, uint64_t curr_seq, int prev_slot, int curr_slot,
                          double interval, int motion_rung) {
    os_unfair_lock_lock(&g_lock);
    int epoch = g_epoch;
    id<MTLTexture> ring_prev = g_ring[prev_slot];
    id<MTLTexture> ring_curr = g_ring[curr_slot];
    id<MTLTexture> scene_prev = g_ring_scene[prev_slot];
    id<MTLTexture> scene_curr = g_ring_scene[curr_slot];
    int prev_has_ui = g_ring_has_ui[prev_slot];
    int curr_has_ui = g_ring_has_ui[curr_slot];
    id curr_scaler = g_ring_scaler[curr_slot];
    NSUInteger curr_in_w = g_ring_in_w[curr_slot];
    NSUInteger curr_in_h = g_ring_in_h[curr_slot];
    float curr_jx = g_ring_jitter_x[curr_slot];
    float curr_jy = g_ring_jitter_y[curr_slot];
    id<MTLTexture> depth_curr = g_ring_depth[curr_slot];
    FGCameraSnap prev_cam = g_ring_cam[prev_slot];
    FGCameraSnap curr_cam = g_ring_cam[curr_slot];
    os_unfair_lock_unlock(&g_lock);
    if (epoch != g_epoch || !ring_prev || !ring_curr) { fg_wait_notify(curr_seq, epoch); fg_finish_inflight(); return; }

    // Fast path: when both frames have valid 3D NiCamera snapshots and real hardware scene depth,
    // compute exact analytical pixel motion vectors on the GPU and skip VideoToolbox optical flow.
    if (depth_curr && prev_cam.valid && curr_cam.valid && g_pso_cam_motion) {
        NSUInteger target_in_w = (curr_scaler && curr_in_w >= 64) ? curr_in_w : g_w;
        NSUInteger target_in_h = (curr_scaler && curr_in_h >= 64) ? curr_in_h : g_h;
        if (depth_curr.width == target_in_w && depth_curr.height == target_in_h) {
            fg_mfx_ensure_resources(dev, target_in_w, target_in_h, g_w, g_h, curr_scaler);
        }
        fg_mfx_encode_camera(dev, ring_prev, ring_curr, scene_prev, scene_curr, prev_has_ui, curr_has_ui,
                             curr_jx, curr_jy, depth_curr, &prev_cam, &curr_cam,
                             prev_seq, curr_seq, prev_slot, curr_slot, interval, epoch);
        return;
    }
    atomic_store(&g_mfx_cam_active, 0);
    atomic_store(&g_mfx_ui_active, 0);
    atomic_store(&g_mfx_coupled_active, 0);

    if (!fg_me_ensure(dev, (int)g_w, (int)g_h, motion_rung)) {
        // A rung the Media Engine will not build for this frame is not asked for again.
        if (motion_rung < 2 && g_me_refused_count < 3) g_me_refused[g_me_refused_count++] = motion_rung;
        fg_wait_notify(curr_seq, epoch);
        fg_finish_inflight();
        return;
    }
    int sw = (int)g_w / g_me_divisor, sh = (int)g_h / g_me_divisor;
    int divisor = g_me_divisor;
    id<MTLTexture> luma_prev = g_me_luma[0];
    id<MTLTexture> luma_curr = g_me_luma[1];
    if (!luma_prev || !luma_curr) { fg_wait_notify(curr_seq, epoch); fg_finish_inflight(); return; }
    id<MTLCommandBuffer> cb = [g_cmd_queue commandBuffer];
    if (!cb) { fg_wait_notify(curr_seq, epoch); fg_finish_inflight(); return; }
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:g_pso_luma];
    [e setTexture:ring_prev atIndex:0];
    [e setTexture:luma_prev atIndex:1];
    [e setBytes:&divisor length:4 atIndex:0];
    [e dispatchThreadgroups:MTLSizeMake(((NSUInteger)sw + 15) / 16, ((NSUInteger)sh + 15) / 16, 1)
     threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [e setTexture:ring_curr atIndex:0];
    [e setTexture:luma_curr atIndex:1];
    [e setBytes:&divisor length:4 atIndex:0];
    [e dispatchThreadgroups:MTLSizeMake(((NSUInteger)sw + 15) / 16, ((NSUInteger)sh + 15) / 16, 1)
     threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [e endEncoding];

    VTMotionEstimationSessionRef session = g_me_session;
    CVPixelBufferRef prev_pb = g_me_luma_pb[0];
    CVPixelBufferRef curr_pb = g_me_luma_pb[1];
    if (session) CFRetain(session);
    if (prev_pb) CVPixelBufferRetain(prev_pb);
    if (curr_pb) CVPixelBufferRetain(curr_pb);

    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
        if (b.status != MTLCommandBufferStatusCompleted) {
            if (session) CFRelease(session);
            if (prev_pb) CVPixelBufferRelease(prev_pb);
            if (curr_pb) CVPixelBufferRelease(curr_pb);
            dispatch_async(g_fg_dq, ^{ fg_wait_notify(curr_seq, epoch); fg_finish_inflight(); });
            return;
        }
        dispatch_async(g_fg_dq, ^{
            if (!session || !prev_pb || !curr_pb || epoch != g_epoch) {
                if (session) CFRelease(session);
                if (prev_pb) CVPixelBufferRelease(prev_pb);
                if (curr_pb) CVPixelBufferRelease(curr_pb);
                fg_wait_notify(curr_seq, epoch);
                fg_finish_inflight();
                return;
            }
            VTMotionEstimationSessionEstimateMotionVectors(
                session, prev_pb, curr_pb, 0, NULL,
                ^(OSStatus status, VTMotionEstimationInfoFlags flags, CFDictionaryRef extra, CVPixelBufferRef vectors) {
                    (void)flags; (void)extra;
                    if (status != noErr || !vectors) {
                        if (session) CFRelease(session);
                        if (prev_pb) CVPixelBufferRelease(prev_pb);
                        if (curr_pb) CVPixelBufferRelease(curr_pb);
                        dispatch_async(g_fg_dq, ^{ fg_wait_notify(curr_seq, epoch); fg_finish_inflight(); });
                        return;
                    }
                    CVPixelBufferRetain(vectors);
                    dispatch_async(g_fg_dq, ^{
                        @autoreleasepool {
                            fg_mfx_encode(dev, vectors, prev_seq, curr_seq, prev_slot, curr_slot, interval, epoch);
                            CVPixelBufferRelease(vectors);
                            if (session) CFRelease(session);
                            if (prev_pb) CVPixelBufferRelease(prev_pb);
                            if (curr_pb) CVPixelBufferRelease(curr_pb);
                        }
                    });
                });
        });
    }];
    [cb commit];
}

// ---- Engine choice and pair launching -----------------------------------------------------------

static int fg_choose_engine(void) {
    int forced = fg_preferred_engine();
    // Wait for ANE compilation (~0.5-1s) instead of allocating ~130 MB of MetalFX textures
    // on 8 GB Macs while ANE is still building.
    int ane_pending = g_ane_supported && forced != FG_ENGINE_METALFX &&
                      (atomic_load(&g_ane_building) ||
                       (!atomic_load(&g_ane_ready) && fg_now() >= atomic_load(&g_ane_disabled_until)));
    int need_mfx = (forced == FG_ENGINE_METALFX) ||
                   (forced != -1 && !fg_ane_available_now() && !ane_pending);
    if (need_mfx && g_mfx_supported && !g_mfx_size_valid && g_w && g_h &&
        fg_now() >= atomic_load(&g_mfx_disabled_until)) {
        fg_mfx_ensure_resources(g_dev, g_w, g_h, g_w, g_h, nil);
    }
    int result = FG_ENGINE_NONE;
    if (forced == -1) {
        result = FG_ENGINE_NONE;
    } else if (forced == FG_ENGINE_METALFX) {
        result = fg_mfx_available_now() ? FG_ENGINE_METALFX : FG_ENGINE_NONE;
    } else if (fg_ane_available_now()) {
        // Always prefer the Neural Engine first (matches MetalGoose): it runs off-GPU in 2-6 ms
        // and leaves the GPU free for the game even on 2560x1600 Retina panels.
        result = FG_ENGINE_ANE;
    } else if (fg_mfx_available_now()) {
        result = FG_ENGINE_METALFX;
    }
    atomic_store(&g_engine_ok, result != FG_ENGINE_NONE);
    return result;
}

static void fg_launch_pair(int engine, uint64_t prev_seq, uint64_t curr_seq, int prev_slot, int curr_slot,
                           double interval, int motion_rung) {
    int expected = 0;
    if (!atomic_compare_exchange_strong(&g_inflight, &expected, 1)) return;
    g_pair_prev_slot = prev_slot;
    g_pair_curr_slot = curr_slot;
    g_inflight_since = fg_now();
    atomic_store(&g_status_engine, engine);
    atomic_store(&g_status_w, engine == FG_ENGINE_ANE ? g_ane_w : (int)g_w);
    atomic_store(&g_status_h, engine == FG_ENGINE_ANE ? g_ane_h : (int)g_h);
    if (engine == FG_ENGINE_ANE) {
        fg_ane_submit(g_dev, prev_seq, curr_seq, prev_slot, curr_slot);
    } else if (engine == FG_ENGINE_METALFX) {
        if (!g_mfx_size_valid) fg_mfx_ensure_resources(g_dev, g_w, g_h, g_w, g_h, nil);
        if (!g_mfx || !g_mfx_size_valid) { fg_wait_notify(curr_seq, g_epoch); fg_finish_inflight(); return; }
        fg_mfx_submit(g_dev, prev_seq, curr_seq, prev_slot, curr_slot, interval, motion_rung);
    } else {
        fg_wait_notify(curr_seq, g_epoch);
        fg_finish_inflight();
    }
}

// Runs on the generation queue after the game's command buffer has completed: the ring holds the
// pair and the GPU has measured how much of the frame changed.
static void fg_after_capture(uint64_t prev_seq, uint64_t curr_seq, int prev_slot, int curr_slot,
                             double interval, double change) {
    if (atomic_load(&g_inflight)) {
        if (fg_now() - g_inflight_since > 0.75) {
            atomic_store(&g_inflight, 0);
        } else {
            // Keep the newest pair so it launches immediately when the in-flight call finishes.
            if (g_pend_valid) fg_wait_notify(g_pend_curr_seq, g_pend_epoch);
            g_pend_valid = 1;
            g_pend_epoch = g_epoch;
            g_pend_prev_seq = prev_seq;
            g_pend_curr_seq = curr_seq;
            g_pend_prev_slot = prev_slot;
            g_pend_curr_slot = curr_slot;
            g_pend_interval = interval;
            g_pend_change = change;
            return;
        }
    }
    if (fg_now() < atomic_load(&g_resume_at)) { fg_wait_notify(curr_seq, g_epoch); return; }
    if (curr_seq != prev_seq + 1) fg_cut_reset();
    // A session that is not there yet (or was replaced by a resize) is built beside the frames
    // MetalFX carries.
    if (g_ane_supported && fg_preferred_engine() != FG_ENGINE_METALFX && !atomic_load(&g_ane_ready) &&
        !atomic_load(&g_ane_building) && fg_now() >= atomic_load(&g_ane_disabled_until)) {
        fg_ane_build(g_dev, (int)g_w, (int)g_h, g_ane_next_rung);
    }
    int engine = fg_choose_engine();
    if (engine == FG_ENGINE_NONE) {
        if (fg_debug()) fprintf(stderr, "[apple-fg] no engine for %llu-%llu\n",
                                (unsigned long long)prev_seq, (unsigned long long)curr_seq);
        fg_wait_notify(curr_seq, g_epoch);
        return;
    }
    if (engine == FG_ENGINE_ANE && !fg_ane_available_now()) { fg_wait_notify(curr_seq, g_epoch); return; }

    double alpha = 1.0 / fmax(8.0, 1.0 / fmax(interval, 1.0 / 240.0));
    if (fg_cut_is_cut(change, alpha)) {
        if (fg_debug()) fprintf(stderr, "[apple-fg] scene cut (%.3f)\n", change);
        fg_wait_notify(curr_seq, g_epoch);
        return;
    }
    // The Neural Engine is given a few frames to show it keeps up; if it does not, MetalFX takes
    // over for a while and the ANE is tried again later. Floor the budget at a 60 Hz frame interval
    // so fast Macs running 100-140+ FPS do not falsely evict a healthy 5-7 ms ANE session.
    double ane_budget = fmax(interval, 1.0 / 60.0);
    if (engine == FG_ENGINE_ANE && g_ane_samples >= 24 && interval > 0.002 && g_ane_time > 0.85 * ane_budget) {
        fprintf(stderr, "[apple-fg] ANE calls take %.1f ms of a %.1f ms budget; using MetalFX for 30 s\n",
                g_ane_time * 1000.0, ane_budget * 1000.0);
        atomic_store(&g_ane_disabled_until, fg_now() + 30.0);
        g_ane_samples = 0;
        engine = fg_mfx_available_now() ? FG_ENGINE_METALFX : FG_ENGINE_NONE;
        if (engine == FG_ENGINE_NONE) { fg_wait_notify(curr_seq, g_epoch); return; }
    }
    int motion_rung = 0;
    if (engine == FG_ENGINE_METALFX) {
        motion_rung = g_me_rung < 0 ? fg_motion_choose(-1, (int)g_w, (int)g_h, interval)
                                    : fg_motion_choose(g_me_rung, (int)g_w, (int)g_h, interval);
        if (g_me_rung >= 0 && motion_rung != g_me_rung && motion_rung > g_me_rung) {
            // A rung the engine will not build for this size is not asked for again.
            for (int r = g_me_rung; r < motion_rung && g_me_refused_count < 3; r++) g_me_refused[g_me_refused_count++] = r;
        }
    }
    if (fg_debug()) fprintf(stderr, "[apple-fg] generate %llu-%llu (%s)\n",
                            (unsigned long long)prev_seq, (unsigned long long)curr_seq,
                            engine == FG_ENGINE_ANE ? "ANE" : "MetalFX");
    fg_launch_pair(engine, prev_seq, curr_seq, prev_slot, curr_slot, interval, motion_rung);
}

// ---- Presentation -------------------------------------------------------------------------------

static void fg_encode_blend_resolved(id<MTLCommandBuffer> cmd, id<MTLTexture> gen_tex, id<MTLTexture> gen_luma,
                                     id<MTLTexture> gen_chroma, id<MTLTexture> prev_tex, id<MTLTexture> curr_tex,
                                     id<MTLTexture> weight_tex, id<MTLComputePipelineState> pso_weight,
                                     id<MTLRenderPipelineState> copy_pso, id<MTLRenderPipelineState> blend_pso,
                                     id<MTLSamplerState> samp, NSUInteger w, NSUInteger h,
                                     int ui_composited, int reuse_weight, id<MTLTexture> drawable) {
    // The Neural Engine's image is 4:2:0 and has to be turned into colour either way; only MetalFX's
    // BGRA image can be shown without the blend. When MetalFX already composited the HUD natively
    // via uiTextureComposited=YES, copy it directly without heuristic diff-blending.
    int blend = (ui_composited && gen_tex && !gen_luma) ? 0 : (fg_blend_enabled() || gen_luma != nil);
    if (blend && !reuse_weight && pso_weight && weight_tex) {
        // Keep static HUD/background locked to crisp full-res frames, but drop weight rapidly on
        // genuine motion so moving edges do not get double-exposure ghosting from mix(prev, curr, 0.5).
        float motion = 0.45f;
        id<MTLComputeCommandEncoder> ce = [cmd computeCommandEncoder];
        if (ce) {
            [ce setComputePipelineState:pso_weight];
            [ce setTexture:prev_tex atIndex:0];
            [ce setTexture:curr_tex atIndex:1];
            [ce setTexture:weight_tex atIndex:2];
            [ce setBytes:&motion length:4 atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(((w + 1) / 2 + 15) / 16, ((h + 1) / 2 + 15) / 16, 1)
             threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [ce endEncoding];
        }
    }
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = drawable;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cmd renderCommandEncoderWithDescriptor:rp];
    if (!e) return;
    if (!blend && gen_tex) {
        [e setRenderPipelineState:copy_pso];
        [e setFragmentTexture:gen_tex atIndex:0];
    } else {
        [e setRenderPipelineState:blend_pso];
        if (gen_luma) {
            [e setFragmentTexture:gen_luma atIndex:0];
            [e setFragmentTexture:gen_chroma atIndex:1];
            [e setFragmentTexture:prev_tex atIndex:2];
            [e setFragmentTexture:curr_tex atIndex:3];
            [e setFragmentTexture:weight_tex atIndex:4];
        } else {
            [e setFragmentTexture:gen_tex atIndex:0];
            [e setFragmentTexture:prev_tex atIndex:1];
            [e setFragmentTexture:curr_tex atIndex:2];
            [e setFragmentTexture:weight_tex atIndex:3];
        }
    }
    [e setFragmentSamplerState:samp atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

static void fg_encode_blend(id<MTLCommandBuffer> cmd, id<MTLTexture> gen_tex, id<MTLTexture> gen_luma,
                            id<MTLTexture> gen_chroma, int prev_slot, int curr_slot,
                            int ui_composited, id<MTLTexture> drawable) {
    fg_encode_blend_resolved(cmd, gen_tex, gen_luma, gen_chroma, g_ring[prev_slot], g_ring[curr_slot],
                             g_weight_tex, g_pso_weight, fg_copy_pso(), fg_blend_pso(gen_luma != nil),
                             g_samp_linear, g_w, g_h, ui_composited, 0, drawable);
}

static void fg_pipeline_resync(void) {
    g_active = 0;
    g_miss_streak = 0;
    g_cap_seq = 0;
    g_cap_slot = -1;
    g_pres_seq = 0;
    g_pres_slot = -1;
    g_ring_head = 0;
    g_pend_valid = 0;
    for (int i = 0; i < FG_RING_SLOTS; i++) g_ring_yuv_epoch[i] = 0;
    fg_release_res_locked();
    fg_release_ext_locked();
    fg_cut_reset();
    fg_wait_reset(g_epoch);
    g_mfx_first = 1;
    g_mfx_last_ui = 0;
    g_mfx_warmup = 0;
    g_mfx_last_curr = 0;
}

static void fg_release_all(void) {
    // An image waiting to be shown holds one of the engine's output slots; the pool survives a
    // frame-size change, so its lease has to be given back here.
    fg_release_res_locked();
    fg_release_ext_locked();
    g_epoch++;
    fg_wait_reset(g_epoch);
    g_ready = 0;
    for (int i = 0; i < FG_RING_SLOTS; i++) {
        g_ring[i] = nil;
        g_ring_yuv_epoch[i] = 0;
        g_ring_depth[i] = nil;
        g_ring_scene[i] = nil;
        g_ring_has_ui[i] = 0;
        g_ring_scaler[i] = nil;
        g_ring_in_w[i] = 0;
        g_ring_in_h[i] = 0;
        g_ring_jitter_x[i] = 0.0f;
        g_ring_jitter_y[i] = 0.0f;
        memset(&g_ring_cam[i], 0, sizeof(g_ring_cam[i]));
    }
    atomic_store(&g_mfx_cam_active, 0);
    atomic_store(&g_mfx_ui_active, 0);
    atomic_store(&g_mfx_coupled_active, 0);
    g_mfx_scaler = nil;
    g_mfx_in_w = 0;
    g_mfx_in_h = 0;
    g_mfx_last_ui = 0;
    g_res_ui_composited = 0;
    for (int i = 0; i < 4; i++) g_cut_buf[i] = nil;
    g_weight_tex = nil;
    g_active = 0;
    g_miss_streak = 0;
    g_cap_seq = 0;
    g_cap_slot = -1;
    g_pres_seq = 0;
    g_pres_slot = -1;
    g_pair_prev_slot = -1;
    g_pair_curr_slot = -1;
    g_pend_valid = 0;
    g_frame_no = 0;
    g_ring_head = 0;
    g_w = g_h = 0;
    g_drawable_fmt = MTLPixelFormatInvalid;
    atomic_store(&g_inflight, 0);
    g_mfx = nil;
    g_mfx_size_valid = 0;
    for (int i = 0; i < FG_MFX_OUTPUTS; i++) { g_mfx_out[i] = nil; atomic_store(&g_mfx_out_busy[i], 0); }
    g_mfx_depth = nil;
    g_mfx_motion = nil;
    g_mfx_dense = nil;
    g_mfx_raw = nil;
    g_mfx_vectors = nil;
    g_mfx_global = nil;
    atomic_store(&g_mfx_ready, 0);
    if (g_me_session) {
        VTMotionEstimationSessionInvalidate(g_me_session);
        CFRelease(g_me_session);
        g_me_session = NULL;
    }
    g_me_rung = -1;
    for (int i = 0; i < 2; i++) {
        g_me_luma[i] = nil;
        if (g_me_luma_pb[i]) { CVPixelBufferRelease(g_me_luma_pb[i]); g_me_luma_pb[i] = NULL; }
    }
    g_mfx_first = 1;
    g_mfx_warmup = 0;
    g_mfx_last_curr = 0;
    fg_cut_reset();
    atomic_store(&g_status_engine, FG_ENGINE_NONE);
    atomic_store(&g_engine_ok, 0);
    atomic_store(&g_resume_at, 0.0);
}

// Drops the Neural Engine session. The session works at one size; a frame-size change keeps it when
// that size is unchanged, so a window resize within a ladder rung does not stop generation.
static void fg_ane_drop(void) {
    VTFrameProcessor *old = g_ane_processor;
    if (!old) return;
    g_ane_processor = nil;
    g_ane_size_valid = 0;
    atomic_store(&g_ane_ready, 0);
    fg_ane_release_pool();
    fg_ane_end_later(old, 0);
}

static int fg_setup_locked(id<MTLDevice> dev, NSUInteger w, NSUInteger h, MTLPixelFormat drawable_fmt) {
    fg_release_all();
    g_dev = dev;
    if (!g_cmd_queue) g_cmd_queue = [dev newCommandQueue];
    if (!g_fg_dq) g_fg_dq = dispatch_queue_create("fnv.apple-fg", DISPATCH_QUEUE_SERIAL);
    if (!g_ane_dq) g_ane_dq = dispatch_queue_create("fnv.apple-fg.ane", DISPATCH_QUEUE_SERIAL);
    if (!g_cmd_queue || !g_fg_dq || !g_ane_dq) return 0;
    if (!atomic_load_explicit(&g_pipelines_ready, memory_order_acquire)) return 0;
    for (int i = 0; i < FG_RING_SLOTS; i++) {
        g_ring[i] = fg_texture(dev, MTLPixelFormatBGRA8Unorm, w, h, MTLTextureUsageShaderRead);
        if (!g_ring[i]) return 0;
    }
    g_weight_tex = fg_texture(dev, MTLPixelFormatR8Unorm, (w + 1) / 2, (h + 1) / 2,
                              MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    for (int i = 0; i < 4; i++) g_cut_buf[i] = [dev newBufferWithLength:4 options:MTLResourceStorageModeShared];
    if (!g_weight_tex || !g_cut_buf[0]) return 0;
    g_w = w;
    g_h = h;
    g_drawable_fmt = drawable_fmt;
    g_ready = 1;
    g_mfx_size_valid = 0;
    g_mfx = nil;
    atomic_store(&g_mfx_ready, 0);
    // The Neural Engine session is for one size; a new frame size builds a new one.
    g_ane_next_rung = 0;
    if (g_ane_supported && fg_preferred_engine() != FG_ENGINE_METALFX) {
        FGSize ladder[4];
        int rungs = fg_ne_ladder((int)w, (int)h, ladder, 4);
        int keep = (rungs > 0 && g_ane_size_valid && g_ane_w == ladder[0].w && g_ane_h == ladder[0].h);
        if (!keep) {
            fg_ane_drop();
            if (rungs > 0) {
                fg_ane_build(dev, (int)w, (int)h, 0);
            } else {
                atomic_store(&g_ane_disabled_until, fg_now() + 1e9);
            }
        }
    }
    fprintf(stderr, "[apple-fg] pipeline ready at %lux%lu (%s)\n", (unsigned long)w, (unsigned long)h,
            g_ane_supported ? "Neural Engine + MetalFX" : "MetalFX");
    return 1;
}

static FNVAppleFGOutput fg_present_impl(id<MTLDevice> dev, id<MTLCommandBuffer> cmd, id<MTLTexture> currTex,
                                        id<MTLTexture> drawableTex, double interval,
                                        const FNVAppleFGSceneData *scene) FG_API;

static FNVAppleFGOutput fg_present_impl(id<MTLDevice> dev, id<MTLCommandBuffer> cmd, id<MTLTexture> currTex,
                                        id<MTLTexture> drawableTex, double interval,
                                        const FNVAppleFGSceneData *scene) {
    FNVAppleFGOutput out = { FNVAppleFGInactive, nil, 0 };
    os_unfair_lock_lock(&g_lock);
    fg_release_ext_locked();
    if (!g_ready || g_dev != dev || g_w != currTex.width || g_h != currTex.height ||
        g_drawable_fmt != drawableTex.pixelFormat) {
        if (!fg_setup_locked(dev, currTex.width, currTex.height, drawableTex.pixelFormat)) {
            os_unfair_lock_unlock(&g_lock);
            return out;
        }
    }
    int epoch = g_epoch;
    uint64_t prev_seq = g_cap_seq;
    if (atomic_load(&g_engine_ok) && fg_now() >= atomic_load(&g_resume_at) && prev_seq > 0 &&
        !(g_res_valid && g_res_epoch == epoch && g_res_curr_seq == prev_seq && g_res_count > 0)) {
        // Wait long enough for a healthy async ANE/MetalFX pass (~5-8 ms at 4K) to land even when
        // the base game runs at 100-140+ FPS (short interval). Back off rapidly during a miss
        // streak so sustained GPU contention never stalls the presenter thread by 9-14 ms/frame.
        double wait_sec = (g_miss_streak < 3) ? fmin(0.014, fmax(0.009, interval * 0.55))
                        : (g_miss_streak < 6) ? 0.002
                        : 0.0;
        if (wait_sec > 0.0) {
            os_unfair_lock_unlock(&g_lock);
            fg_wait_for_seq(prev_seq, epoch, wait_sec);
            os_unfair_lock_lock(&g_lock);
            if (!g_ready || g_epoch != epoch) {
                os_unfair_lock_unlock(&g_lock);
                return out;
            }
        }
    }
    g_frame_no++;
    uint64_t frame = g_frame_no;
    prev_seq = g_cap_seq;
    int prev_slot = g_cap_slot;

    // 1. An image (or 3 images in 4x mode) for the pair ending at the last captured frame.
    int have = 0;
    int res_engine = 0, res_count = 0, res_prev_slot = 0, res_curr_slot = 0, res_ui_composited = 0;
    int res_out[3] = {-1, -1, -1};
    id<MTLTexture> gen_tex = nil;
    id<MTLTexture> gen_luma[3] = {nil, nil, nil};
    id<MTLTexture> gen_chroma[3] = {nil, nil, nil};
    CVPixelBufferRef gen_yuv[3] = {NULL, NULL, NULL};
    if (g_res_valid && g_res_epoch == epoch && prev_seq > 0 && g_res_curr_seq == prev_seq && g_res_count > 0) {
        have = 1;
        res_engine = g_res_engine;
        res_count = g_res_count;
        res_ui_composited = g_res_ui_composited;
        res_prev_slot = g_res_prev_slot;
        res_curr_slot = g_res_curr_slot;
        gen_tex = g_res_tex;
        for (int i = 0; i < res_count; i++) {
            res_out[i] = g_res_out_index[i];
            gen_luma[i] = g_res_luma[i];
            gen_chroma[i] = g_res_chroma[i];
            gen_yuv[i] = g_res_yuv[i];
            g_res_out_index[i] = -1;
            g_res_luma[i] = nil;
            g_res_chroma[i] = nil;
            g_res_yuv[i] = NULL;
        }
        g_res_valid = 0;
        g_res_count = 0;
        g_res_tex = nil;
    } else if (g_res_valid) {
        if (fg_debug()) {
            fprintf(stderr, "[apple-fg] drop image %llu-%llu (last capture %llu)\n",
                    (unsigned long long)g_res_prev_seq, (unsigned long long)g_res_curr_seq,
                    (unsigned long long)prev_seq);
        }
        fg_release_res_locked();
    }

    // 2. Show the previous real frame, with the generated image(s) in front of it when ready.
    int captured = 1;
    int stashed_extras = 0;
    if (have && prev_seq >= g_pres_seq) {
        static int logged_active_mult;
        int active_mult = (res_count == 3) ? 4 : 2;
        if (logged_active_mult != active_mult) {
            logged_active_mult = active_mult;
            const char *eng_name = (res_engine == FG_ENGINE_ANE)
                ? "ANE"
                : (atomic_load(&g_mfx_cam_active)
                    ? (atomic_load(&g_mfx_coupled_active)
                        ? (atomic_load(&g_mfx_ui_active) ? "MetalFX-Cam+TAA+UI" : "MetalFX-Cam+TAA")
                        : (atomic_load(&g_mfx_ui_active) ? "MetalFX-Cam+UI" : "MetalFX-Cam"))
                    : "MetalFX");
            fprintf(stderr, "[apple-fg] active: %s %dx%d %dx (avg %.1f ms)\n",
                    eng_name,
                    res_engine == FG_ENGINE_ANE ? g_ane_w : (int)g_w,
                    res_engine == FG_ENGINE_ANE ? g_ane_h : (int)g_h,
                    active_mult,
                    (res_engine == FG_ENGINE_ANE ? g_ane_time : g_mfx_time) * 1000.0);
        }
        fg_encode_blend(cmd, gen_tex, gen_luma[0], gen_chroma[0], res_prev_slot, res_curr_slot, res_ui_composited, drawableTex);
        out.status = FNVAppleFGGenerated;
        out.realTex = g_ring[res_curr_slot];
        if (res_count > 1) {
            stashed_extras = 1;
            g_ext_count = res_count - 1;
            g_ext_epoch = epoch;
            g_ext_prev_slot = res_prev_slot;
            g_ext_curr_slot = res_curr_slot;
            for (int i = 0; i < g_ext_count; i++) {
                g_ext_out_index[i] = res_out[i + 1];
                g_ext_luma[i] = gen_luma[i + 1];
                g_ext_chroma[i] = gen_chroma[i + 1];
                g_ext_yuv[i] = gen_yuv[i + 1];
                gen_yuv[i + 1] = NULL;
            }
            out.extraGenCount = g_ext_count;
        }
        g_active = 1;
        g_pres_seq = prev_seq;
        g_pres_slot = res_curr_slot;
        g_miss_streak = 0;
    } else if (atomic_load(&g_engine_ok) && fg_now() >= atomic_load(&g_resume_at) &&
               prev_seq > 0 && prev_seq > g_pres_seq) {
        out.status = FNVAppleFGReal;
        out.realTex = g_ring[prev_slot];
        g_active = 1;
        g_pres_seq = prev_seq;
        g_pres_slot = prev_slot;
        if (have) {
            g_miss_streak = 0;
        } else if (++g_miss_streak > 180) {
            // The engine cannot hold the frame rate at this size: stop briefly rather than
            // showing one frame of added latency with no image to show for it.
            if (fg_debug()) fprintf(stderr, "[apple-fg] %d intervals without an image; pausing for 3 s\n", g_miss_streak);
            atomic_store(&g_resume_at, fg_now() + 3.0);
            g_miss_streak = 0;
        }
    } else if (atomic_load(&g_engine_ok) && fg_now() >= atomic_load(&g_resume_at) &&
               !g_active && prev_seq > 0 && prev_seq >= g_pres_seq) {
        // Starting the one-frame pipeline: the frame already shown goes out once more, so that the
        // first generated image lands between two real ones.
        out.status = FNVAppleFGReal;
        out.realTex = g_ring[prev_slot];
        g_active = 1;
        g_pres_seq = prev_seq;
        g_pres_slot = prev_slot;
    } else {
        // No engine can produce an image (yet, or any more): show the frame itself, with no delay.
        if (g_active) fg_pipeline_resync();
        out.status = FNVAppleFGInactive;
        g_pres_slot = -1;
    }

    // 3. Take this frame into the ring and, unless it is a cut, generate the pair it completes.
    // Pick any ring slot not referenced by the in-flight engine, pending pair, phase 1 presentation, or last capture.
    int slot = -1;
    int busy_inflight = atomic_load(&g_inflight);
    for (int k = 0; k < FG_RING_SLOTS; k++) {
        int cand = (g_ring_head + k) % FG_RING_SLOTS;
        if (cand == g_cap_slot || cand == g_pres_slot) continue;
        if (cand == g_ext_prev_slot || cand == g_ext_curr_slot) continue;
        if (busy_inflight && (cand == g_pair_prev_slot || cand == g_pair_curr_slot)) continue;
        if (g_pend_valid && (cand == g_pend_prev_slot || cand == g_pend_curr_slot)) continue;
        slot = cand;
        break;
    }
    if (slot < 0) {
        captured = 0;
    }
    if (captured) {
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        if (!blit) {
            captured = 0;
        } else {
            [blit copyFromTexture:currTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                      sourceSize:MTLSizeMake(g_w, g_h, 1)
                        toTexture:g_ring[slot] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
        }
        // Pre-convert this frame once into the slot's 4:2:0 YUV buffer inside cmd so ANE
        // can run directly off-GPU on completion without contending with the next frame's GPU queue.
        g_ring_yuv_epoch[slot] = 0;
        if (captured && g_ane_size_valid && g_ane_w > 0 && g_ane_h > 0 &&
            g_ring_yuv_luma[slot] && g_ring_yuv_chroma[slot] &&
            fg_preferred_engine() != FG_ENGINE_METALFX &&
            g_pso_420 && g_pso_420_scaled) {
            id<MTLComputeCommandEncoder> yce = [cmd computeCommandEncoder];
            if (yce) {
                [yce setComputePipelineState:(g_w == (NSUInteger)g_ane_w && g_h == (NSUInteger)g_ane_h) ? g_pso_420 : g_pso_420_scaled];
                [yce setTexture:g_ring[slot] atIndex:0];
                [yce setTexture:g_ring_yuv_luma[slot] atIndex:1];
                [yce setTexture:g_ring_yuv_chroma[slot] atIndex:2];
                [yce dispatchThreadgroups:MTLSizeMake(((NSUInteger)g_ane_w / 2 + 15) / 16, ((NSUInteger)g_ane_h / 2 + 15) / 16, 1)
                    threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                [yce endEncoding];
                g_ring_yuv_epoch[slot] = g_ane_pool_epoch;
            }
        }
        // Capture optional real 3D scene depth + NiCamera + coupled MetalFX Temporal scaler metadata.
        g_ring_cam[slot].valid = 0;
        g_ring_scaler[slot] = nil;
        g_ring_in_w[slot] = g_w;
        g_ring_in_h[slot] = g_h;
        g_ring_jitter_x[slot] = 0.0f;
        g_ring_jitter_y[slot] = 0.0f;
        if (captured && scene && scene->depthTex && scene->depthTex.sampleCount == 1 && g_pso_copy_depth) {
            NSUInteger dw = g_w, dh = g_h;
            if (scene->temporalScaler && scene->temporalInputW >= 64 && scene->temporalInputH >= 64 &&
                scene->temporalInputW <= g_w && scene->temporalInputH <= g_h) {
                dw = scene->temporalInputW;
                dh = scene->temporalInputH;
                g_ring_scaler[slot] = scene->temporalScaler;
                g_ring_in_w[slot] = dw;
                g_ring_in_h[slot] = dh;
                g_ring_jitter_x[slot] = scene->jitterX;
                g_ring_jitter_y[slot] = scene->jitterY;
            }
            if (!g_ring_depth[slot] || g_ring_depth[slot].width != dw || g_ring_depth[slot].height != dh) {
                g_ring_depth[slot] = fg_texture(dev, MTLPixelFormatR32Float, dw, dh,
                                                MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
            }
            if (g_ring_depth[slot]) {
                id<MTLComputeCommandEncoder> dce = [cmd computeCommandEncoder];
                if (dce) {
                    [dce setComputePipelineState:g_pso_copy_depth];
                    [dce setTexture:scene->depthTex atIndex:0];
                    [dce setTexture:g_ring_depth[slot] atIndex:1];
                    [dce dispatchThreadgroups:MTLSizeMake((dw + 15) / 16, (dh + 15) / 16, 1)
                        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    [dce endEncoding];
                    if (scene->hasCamera) {
                        g_ring_cam[slot].valid = 1;
                        memcpy(g_ring_cam[slot].pos, scene->pos, sizeof(g_ring_cam[slot].pos));
                        memcpy(g_ring_cam[slot].cam, scene->cam, sizeof(g_ring_cam[slot].cam));
                    }
                }
            }
        }
        // Capture optional pre-HUD clean 3D scene color for native MTLFXFrameInterpolator uiTextureComposited=YES.
        g_ring_has_ui[slot] = 0;
        if (captured && scene && scene->sceneColorTex && scene->sceneColorTex.sampleCount == 1) {
            id<MTLTexture> sc = scene->sceneColorTex;
            if (sc.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB && (sc.usage & MTLTextureUsagePixelFormatView)) {
                sc = [sc newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm];
            }
            id<MTLTexture> raw_bb = scene->rawBackbufTex;
            if (raw_bb && raw_bb.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB &&
                (raw_bb.usage & MTLTextureUsagePixelFormatView)) {
                raw_bb = [raw_bb newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm];
            }
            if (sc && sc.pixelFormat == MTLPixelFormatBGRA8Unorm) {
                if (!g_ring_scene[slot]) {
                    g_ring_scene[slot] = fg_texture(dev, MTLPixelFormatBGRA8Unorm, g_w, g_h,
                                                    MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
                }
                if (g_ring_scene[slot]) {
                    if ((!raw_bb || raw_bb == currTex) && sc.width == g_w && sc.height == g_h) {
                        id<MTLBlitCommandEncoder> sblit = [cmd blitCommandEncoder];
                        if (sblit) {
                            [sblit copyFromTexture:sc sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                                        sourceSize:MTLSizeMake(g_w, g_h, 1)
                                         toTexture:g_ring_scene[slot] destinationSlice:0 destinationLevel:0
                                 destinationOrigin:MTLOriginMake(0, 0, 0)];
                            [sblit endEncoding];
                            g_ring_has_ui[slot] = 1;
                        }
                    } else if (raw_bb && g_pso_prepare_scene) {
                        id<MTLComputeCommandEncoder> sce = [cmd computeCommandEncoder];
                        if (sce) {
                            [sce setComputePipelineState:g_pso_prepare_scene];
                            [sce setTexture:g_ring[slot] atIndex:0];
                            [sce setTexture:raw_bb atIndex:1];
                            [sce setTexture:sc atIndex:2];
                            [sce setTexture:g_ring_scene[slot] atIndex:3];
                            [sce dispatchThreadgroups:MTLSizeMake((g_w + 15) / 16, (g_h + 15) / 16, 1)
                                threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                            [sce endEncoding];
                            g_ring_has_ui[slot] = 1;
                        }
                    }
                }
            }
        }
    }
    if (captured) {
        uint64_t old_seq = g_cap_seq;
        int old_slot = g_cap_slot;
        g_cap_seq = frame;
        g_cap_slot = slot;
        g_ring_head = (slot + 1) % FG_RING_SLOTS;
        if (old_seq > 0 && old_seq + 1 == frame) {
            id<MTLComputeCommandEncoder> ce = [cmd computeCommandEncoder];
            id<MTLBuffer> cut_buf = g_cut_buf[frame % 4];
            if (ce && cut_buf) {
                [ce setComputePipelineState:g_pso_cut];
                [ce setTexture:g_ring[old_slot] atIndex:0];
                [ce setTexture:g_ring[slot] atIndex:1];
                [ce setBuffer:cut_buf offset:0 atIndex:0];
                [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
                [ce endEncoding];
            }
            uint64_t pseq = old_seq, cseq = frame;
            int pslot = old_slot, cslot = slot;
            if (atomic_load(&g_engine_ok) && fg_now() >= atomic_load(&g_resume_at)) {
                fg_wait_expect(cseq, epoch);
            }
            [cmd addCompletedHandler:^(id<MTLCommandBuffer> b) {
                float change = 1.0f;
                if (b.status == MTLCommandBufferStatusCompleted && cut_buf) change = ((const float *)cut_buf.contents)[0];
                BOOL ok = (b.status == MTLCommandBufferStatusCompleted);
                dispatch_async(g_fg_dq, ^{
                    if (!ok || epoch != g_epoch) {
                        if (ok) atomic_store(&g_inflight, 0);
                        fg_wait_notify(cseq, epoch);
                        return;
                    }
                    fg_after_capture(pseq, cseq, pslot, cslot, interval, change);
                });
            }];
        }
        if (out.status == FNVAppleFGInactive) g_pres_seq = frame;
    } else {
        if (fg_debug()) {
            fprintf(stderr, "[apple-fg] no free ring slot (head=%d slot pair %d/%d, inflight=%d)\n",
                    slot, g_pair_prev_slot, g_pair_curr_slot, atomic_load(&g_inflight));
        }
        fg_pipeline_resync();
        out.status = FNVAppleFGInactive;
        out.realTex = nil;
        out.extraGenCount = 0;
    }

    // 4. The engine's first image is read by this command buffer; its slot goes back when that has run.
    if (have) {
        int out_index = res_out[0];
        int engine = res_engine;
        [cmd addCompletedHandler:^(id<MTLCommandBuffer> b) {
            (void)b;
            if (fg_debug()) fprintf(stderr, "[apple-fg] release out %d (%s) after present\n",
                                    out_index, engine == FG_ENGINE_ANE ? "ANE" : "MetalFX");
            dispatch_async(g_fg_dq, ^{
                if (engine == FG_ENGINE_ANE) atomic_store(&g_ane_out_busy[out_index], 0);
                else atomic_store(&g_mfx_out_busy[out_index], 0);
            });
        }];
        if (!stashed_extras && res_count > 1) {
            for (int i = 1; i < res_count; i++) {
                if (res_out[i] >= 0) atomic_store(&g_ane_out_busy[res_out[i]], 0);
            }
        }
    }
    for (int i = 0; i < 3; i++) {
        if (gen_yuv[i]) CVPixelBufferRelease(gen_yuv[i]);
    }
    os_unfair_lock_unlock(&g_lock);
    return out;
}

static BOOL fg_encode_extra_impl(id<MTLCommandBuffer> cmd, int extraIndex, id<MTLTexture> drawableTex) FG_API;
static BOOL fg_encode_extra_impl(id<MTLCommandBuffer> cmd, int extraIndex, id<MTLTexture> drawableTex) {
    if (!cmd || !drawableTex || extraIndex < 0 || extraIndex >= 2) return NO;
    os_unfair_lock_lock(&g_lock);
    if (extraIndex >= g_ext_count || g_ext_epoch != g_epoch ||
        !g_ext_luma[extraIndex] || !g_ext_chroma[extraIndex] ||
        g_ext_prev_slot < 0 || g_ext_curr_slot < 0 ||
        !g_ring[g_ext_prev_slot] || !g_ring[g_ext_curr_slot]) {
        os_unfair_lock_unlock(&g_lock);
        return NO;
    }
    id<MTLTexture> luma = g_ext_luma[extraIndex];
    id<MTLTexture> chroma = g_ext_chroma[extraIndex];
    CVPixelBufferRef yuv = g_ext_yuv[extraIndex];
    int out_index = g_ext_out_index[extraIndex];
    id<MTLTexture> prev_tex = g_ring[g_ext_prev_slot];
    id<MTLTexture> curr_tex = g_ring[g_ext_curr_slot];
    id<MTLTexture> weight_tex = g_weight_tex;
    id<MTLRenderPipelineState> blend_pso = fg_blend_pso(1);
    id<MTLSamplerState> samp = g_samp_linear;
    NSUInteger w = g_w, h = g_h;
    g_ext_luma[extraIndex] = nil;
    g_ext_chroma[extraIndex] = nil;
    g_ext_yuv[extraIndex] = NULL;
    g_ext_out_index[extraIndex] = -1;
    // Release the pinned ring slots immediately on the last extra frame instead of waiting
    // for fnv_apple_fg_finish_extras(), and unlock g_lock before encoding Metal commands.
    if (extraIndex == g_ext_count - 1) {
        g_ext_count = 0;
        g_ext_prev_slot = -1;
        g_ext_curr_slot = -1;
    }
    os_unfair_lock_unlock(&g_lock);

    // reuse_weight=1: g_weight_tex was already computed in phase 0 for this exact (prev, curr) pair.
    fg_encode_blend_resolved(cmd, nil, luma, chroma, prev_tex, curr_tex, weight_tex, nil,
                             nil, blend_pso, samp, w, h, 0, 1, drawableTex);
    if (out_index >= 0) {
        [cmd addCompletedHandler:^(id<MTLCommandBuffer> b) {
            (void)b;
            dispatch_async(g_fg_dq, ^{
                atomic_store(&g_ane_out_busy[out_index], 0);
            });
        }];
    }
    if (yuv) CVPixelBufferRelease(yuv);
    return YES;
}

#pragma clang attribute pop

// ---- Public API ---------------------------------------------------------------------------------

static void fg_init(id<MTLDevice> dev) {
    if (g_init_done || !dev) return;
    g_init_done = 1;
    if (@available(macOS 26.0, *)) {
        int forced = fg_env_engine();
        if (forced == -1) {
            g_ane_supported = 0;
            g_mfx_supported = 0;
        } else {
            g_ane_supported = [VTLowLatencyFrameInterpolationConfiguration isSupported] ? 1 : 0;
            g_mfx_supported = [MTLFXFrameInterpolatorDescriptor supportsDevice:dev] ? 1 : 0;
        }
        g_supported = g_ane_supported || g_mfx_supported;
        if (g_supported) {
            fprintf(stderr, "[apple-fg] native frame generation available (NE=%s, MetalFX=%s)\n",
                    g_ane_supported ? "yes" : "no", g_mfx_supported ? "yes" : "no");
        }
    }
}

BOOL fnv_apple_fg_is_available(id<MTLDevice> dev) {
    if (!dev) return NO;
    if (!g_init_done) fg_init(dev);
    if (@available(macOS 26.0, *)) {
        if (atomic_load(&g_pipelines_failed)) return NO;
        if (g_supported && !atomic_load(&g_pipelines_ready)) fg_start_compiling(dev);
    }
    return g_supported ? YES : NO;
}

void fnv_apple_fg_set_multiplier(int multiplier) {
    atomic_store(&g_multiplier, (multiplier >= 4) ? 4 : 2);
}

void fnv_apple_fg_set_prefer_metalfx(int prefer) {
    atomic_store(&g_prefer_metalfx, prefer ? 1 : 0);
}

FNVAppleFGOutput fnv_apple_fg_present(id<MTLDevice> dev, id<MTLCommandBuffer> cmd, id<MTLTexture> currTex,
                                      id<MTLTexture> drawableTex, double interval) {
    return fnv_apple_fg_present_with_scene(dev, cmd, currTex, drawableTex, interval, NULL);
}

FNVAppleFGOutput fnv_apple_fg_present_with_scene(id<MTLDevice> dev, id<MTLCommandBuffer> cmd, id<MTLTexture> currTex,
                                                 id<MTLTexture> drawableTex, double interval,
                                                 const FNVAppleFGSceneData *scene) {
    FNVAppleFGOutput none = { FNVAppleFGInactive, nil, 0 };
    if (!dev || !cmd || !currTex || !drawableTex) return none;
    if (!g_init_done) fg_init(dev);
    if (!g_supported) return none;
    if (currTex.pixelFormat != MTLPixelFormatBGRA8Unorm || currTex.sampleCount > 1) {
        static int warned;
        if (!warned) {
            warned = 1;
            fprintf(stderr, "[apple-fg] frame format %lu is not supported; frame generation stays off\n",
                    (unsigned long)currTex.pixelFormat);
        }
        return none;
    }
    if (currTex.width < 64 || currTex.height < 64) return none;
    if (drawableTex.pixelFormat != MTLPixelFormatBGRA8Unorm &&
        drawableTex.pixelFormat != MTLPixelFormatBGRA8Unorm_sRGB) return none;
    if (@available(macOS 26.0, *)) {
        if (!atomic_load(&g_pipelines_failed) &&
            !atomic_load_explicit(&g_pipelines_ready, memory_order_acquire)) {
            fg_start_compiling(dev);
            return none;
        }
        if (atomic_load(&g_pipelines_failed)) return none;
        return fg_present_impl(dev, cmd, currTex, drawableTex, interval, scene);
    }
    return none;
}

BOOL fnv_apple_fg_encode_extra(id<MTLCommandBuffer> cmd, int extraIndex, id<MTLTexture> drawableTex) {
    if (@available(macOS 26.0, *)) {
        return fg_encode_extra_impl(cmd, extraIndex, drawableTex);
    }
    return NO;
}

void fnv_apple_fg_finish_extras(void) {
    if (@available(macOS 26.0, *)) {
        os_unfair_lock_lock(&g_lock);
        fg_release_ext_locked();
        os_unfair_lock_unlock(&g_lock);
    }
}

void fnv_apple_fg_reset(void) {
    if (@available(macOS 26.0, *)) {
        os_unfair_lock_lock(&g_lock);
        fg_release_all();
        fg_ane_drop();
        os_unfair_lock_unlock(&g_lock);
    }
}

const char *fnv_apple_fg_status(void) {
    static _Thread_local char line[64];
    int engine = atomic_load(&g_status_engine);
    int mult = (engine == FG_ENGINE_ANE && atomic_load(&g_multiplier) == 4) ? 4 : 2;
    const char *name = "inactive";
    if (engine == FG_ENGINE_ANE) {
        name = "ANE";
    } else if (engine == FG_ENGINE_METALFX) {
        int cam = atomic_load(&g_mfx_cam_active);
        int ui = atomic_load(&g_mfx_ui_active);
        int taa = atomic_load(&g_mfx_coupled_active);
        if (cam && taa && ui) name = "MetalFX-Cam+TAA+UI";
        else if (cam && taa) name = "MetalFX-Cam+TAA";
        else if (cam && ui) name = "MetalFX-Cam+UI";
        else if (cam) name = "MetalFX-Cam";
        else name = "MetalFX";
    }
    snprintf(line, sizeof(line), "%s %dx%d %dx", name, atomic_load(&g_status_w), atomic_load(&g_status_h), mult);
    return line;
}

#else

// Built with a macOS SDK older than 26.0 (e.g. Xcode 16 / MacOSX15.x SDK on macOS 14/15):
// VTFrameProcessor, VTMotionEstimationSession, and MTLFXFrameInterpolator are unavailable.
// Returning NO from fnv_apple_fg_is_available() falls back cleanly to Apple Vision 2x.

BOOL fnv_apple_fg_is_available(id<MTLDevice> dev) {
    (void)dev;
    return NO;
}

void fnv_apple_fg_set_multiplier(int multiplier) {
    (void)multiplier;
}

void fnv_apple_fg_set_prefer_metalfx(int prefer) {
    (void)prefer;
}

FNVAppleFGOutput fnv_apple_fg_present(id<MTLDevice> dev, id<MTLCommandBuffer> cmd, id<MTLTexture> currTex,
                                      id<MTLTexture> drawableTex, double interval) {
    (void)dev; (void)cmd; (void)currTex; (void)drawableTex; (void)interval;
    FNVAppleFGOutput none = { FNVAppleFGInactive, nil, 0 };
    return none;
}

FNVAppleFGOutput fnv_apple_fg_present_with_scene(id<MTLDevice> dev, id<MTLCommandBuffer> cmd, id<MTLTexture> currTex,
                                                 id<MTLTexture> drawableTex, double interval,
                                                 const FNVAppleFGSceneData *scene) {
    (void)dev; (void)cmd; (void)currTex; (void)drawableTex; (void)interval; (void)scene;
    FNVAppleFGOutput none = { FNVAppleFGInactive, nil, 0 };
    return none;
}

BOOL fnv_apple_fg_encode_extra(id<MTLCommandBuffer> cmd, int extraIndex, id<MTLTexture> drawableTex) {
    (void)cmd; (void)extraIndex; (void)drawableTex;
    return NO;
}

void fnv_apple_fg_finish_extras(void) {}

void fnv_apple_fg_reset(void) {}

const char *fnv_apple_fg_status(void) {
    return "inactive 0x0 2x";
}

#endif
