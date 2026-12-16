// Native Metal SceneFX for the pre-HUD scene hook: half-resolution GTAO with a first-person / sky
// mask, an LDR-safe 4-level pyramidal bloom, and LDR-safe filmic grading + tone mapping.
//
// Order of operations, per frame (all inside mtld3d's pre-HUD scene hook, before the HUD is drawn):
//   0. blit scene_color_tex -> private colour copy (the scene colour is RenderTarget|ShaderRead
//      only: it can never be a compute write target, so every compute pass reads private textures).
//      The same blit encoder also clears the private sun / DoF state buffers on the first frame.
//   1. fx_linearize_depth -> R32Float meters (half res) + R8Unorm sky/FP mask, then a 4-level
//      discontinuity-preserving mip pyramid for the far GTAO taps.
//   2. fx_gtao -> R8Unorm half res, then fx_gtao_blur_h / fx_gtao_blur_v
//   3. fx_bloom_prefilter + fx_bloom_down x3 + fx_bloom_up x3 (RG11B10Float pyramid)
//   3a. fx_godrays_mask -> quarter res 2x2-AA bright-sky pixels + a threadgroup-atomic sun probe
//   3b. fx_sun_resolve -> 1 thread: sky coverage, exterior fade, projected/fallback sun UV
//   3c. fx_godrays_blur -> quarter res noise-free 3-pass geometric cascaded radial blur (512 taps)
//   3d. fx_contact_shadows -> half res R8 short screen-space raymarch along the sun direction
//   4a. fx_dof_focus -> 1 thread: 5-tap masked focus resolve + EMA into a 16-byte private buffer
//   4b. fx_dof_blur -> half res RGBA16Float: 16-tap golden-angle disc gather, alpha = CoC weight
//   5. one fused fullscreen render pass back into scene_color_tex: DoF mix (linear, FP-masked pixel
//      untouched), AO + contact shadows with distance fade, Jimenez multi-bounce, emissive
//      preservation, god-ray add, bloom add, grading + tone map, sRGB encode, dither.
//
// Everything in steps 0..4b is encoded into ONE MTLDispatchTypeConcurrent compute encoder and
// separated by targeted memoryBarrierWithResources calls, so independent passes overlap on the GPU.
// Step 5 is a single render pass whose fragment shader is specialised per frame on Metal function
// constants: a disabled effect is not branched over, it is absent from the compiled pipeline.
//
// The sun direction comes from the engine across all four Bethesda titles (macbeth_scene_sun_get,
// RTTI-verified Sky -> Sun -> NiDirectionalLight, with TES -> Sky fallback) and is never read back
// from the GPU: the probe and the smoothed sun state live in two 64-byte private buffers that only
// compute shaders touch, so there are no CPU/GPU sync stalls. If an unrecognized build has no sun
// object, god rays and contact shadows fail closed instead of firing on random bright clouds.
//
// The optional subtle depth of field (Phase 4) uses the same rules: the smoothed focus distance lives in
// a private 16-byte buffer written only by fx_dof_focus, so no frame ever reads it back, and both of its
// passes are skipped entirely when cfg.dof == 0. First-person pixels always get a CoC of exactly 0, so
// the hands and the weapon stay razor sharp.
//
// Per-frame allocations: none. The device-lifetime objects (library, pipelines, samplers, private
// state buffers, the disk MTLBinaryArchive cache) are built once per device; only the
// resolution-dependent textures are rebuilt, and only when the extent / format / MSAA count changes.
// A resize therefore never recompiles a shader or a pipeline.

#import <Metal/Metal.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "FNVDisplay.h"
#include "FNVSceneFX.h"
#include "scene_camera.h"

// The sun direction comes from the engine (Skyrim LE only). Weak so this file still links into the
// standalone post-process / Metal test builds, which do not compile scene_camera.c; the stub reports
// "no engine sun", which is exactly the Fallout 3 / New Vegas / Oblivion behaviour.
extern int macbeth_scene_sun_get(MacBethSunState *) __attribute__((weak));
static int sfx_sun_get(MacBethSunState *out) {
    if (!out) return 0;
    memset(out, 0, sizeof *out);
    if (!macbeth_scene_sun_get) return 0;
    return macbeth_scene_sun_get(out) ? 1 : 0;
}

// Mirrors `struct SFXU` in the shader source below: same field order, 4-byte scalars only, so both
// layouts are identical with no packing attributes. 224 bytes, asserted below.
typedef struct {
    float half_texel[2];   // 1/half width, 1/half height
    float quarter_texel[2];// 1/quarter width, 1/quarter height (god-ray probe + blur)
    float l, r, t, b;      // NiFrustum tangents
    float near_z, far_z;   // game units
    float ff;              // far / (far - near)
    float near_half_k;     // (near / far) * 0.5
    float u2m;             // 1/70: game units -> meters
    float radius;          // GTAO radius, meters
    float intensity;       // GTAO strength
    float proj_scale;      // half-res pixels per meter at unit view depth
    float bloom_intensity, bloom_threshold, bloom_knee;
    float tonemap_mode, debug_mode, fade_start, fade_end;
    float ao_max_px;       // screen-space sample radius clamp, half-res pixels
    // Sun / camera basis for god rays + screen-space contact shadows. Scalars, never float3: MSL
    // gives float3 a 16-byte alignment, which would silently diverge from the C layout.
    float sun_dx, sun_dy, sun_dz, has_sun;              // world lighting direction towards the sun (SSCS)
    float vis_sun_dx, vis_sun_dy, vis_sun_dz, vis_sun_above; // visible sun disc direction & visibility (god rays)
    float cam_dx, cam_dy, cam_dz, sun_above;
    float cam_ux, cam_uy, cam_uz, godrays_on;
    float cam_rx, cam_ry, cam_rz, contact_on;
    float godray_intensity, contact_strength, qw, qh; // exact quarter-res dimensions
    uint32_t has_cam, has_fp, dirs, steps, color_srgb, depth_ok;
    float dof_on;          // Phase 4: 1 when the subtle depth-of-field passes ran this frame
    uint32_t pad_tail;     // keeps the struct a multiple of 8, as it always was
} SFXUniforms;
// sizeof(SFXU) in MSL, given the same field order and 8-byte float2 alignment.
_Static_assert(sizeof(SFXUniforms) == 224, "SFXUniforms must match struct SFXU in the shader");

// Per-frame sun state that survives across frames (sfx_sun_state_buf). Written only by
// fx_sun_resolve and read by the blur, the contact-shadow pass and the debug view, so the temporal
// smoothing costs no readback; the CPU never touches it after the cache is built.
typedef struct {
    float sun_uv[2];  // smoothed screen-space sun position
    float exterior;   // 0 indoors .. 1 outdoors
    float facing;     // god-ray strength gate
    float sky_frac;   // last sky coverage
    float initialized;
    float pad[10];
} SFXSunState;
_Static_assert(sizeof(SFXSunState) == 64, "SFXSunState must match struct SFXSun in the shader");
// The probe holds four atomically accumulated uints; 64 bytes so a single blit fillBuffer clears it.
#define SFX_SUN_PROBE_BYTES 64u
#define SFX_SUN_STATE_BYTES 64u

// Phase 4 depth-of-field focus state (sfx_dof_state_buf). fx_dof_focus is the only writer, and only
// fx_dof_blur and the fused pass read it, so smoothing the focus distance costs neither a CPU readback
// nor a per-frame allocation. The buffer is cleared by the first frame's blit encoder, so the first
// frame snaps the focus instead of easing in from a stale value.
typedef struct {
    float focus_m;     // smoothed focus distance, meters
    float initialized; // 0 on frame 1, then 1
    float pad[2];
} SFXDofState;
_Static_assert(sizeof(SFXDofState) == 16, "SFXDofState must match struct SFXDof in the shader");
#define SFX_DOF_STATE_BYTES 16u
// Maximum half-resolution gather radius of the DoF blur, in pixels.
#define SFX_DOF_MAX_RADIUS_PX 2.6f

// Game units per meter for both Fallout and The Elder Scrolls.
#define SFX_UNITS_PER_METER 70.0f
// NiFrustum fallbacks when the frame carried no camera: 75 deg vertical FOV, 15 / 200000 units.
#define SFX_FALLBACK_NEAR 15.0f
#define SFX_FALLBACK_FAR 200000.0f
#define SFX_FALLBACK_FOV_Y_DEG 75.0f
// GTAO: meters of sample radius, and the half-res pixel clamp that keeps close interiors rich and foliage clean.
#define SFX_AO_RADIUS_M 1.45f
#define SFX_AO_MAX_PIXELS 96.0f
// Distance / fog fade of the AO term.
#define SFX_AO_FADE_START 35.0f
#define SFX_AO_FADE_END 105.0f
// LDR-linear soft-knee threshold: fire and magic exceed it, midday snow and sky do not.
#define SFX_BLOOM_THRESHOLD 0.72f
#define SFX_BLOOM_KNEE 0.25f
// God rays: linear radiance added at the brightest shaft pixel. Each of the three blur passes divides
// by its 8 taps, so a fully-facing sun still lands around 0.15 linear before this scale (the 512-tap
// cascade is normalised to the same range as the old single-pass 14-tap version).
#define SFX_GODRAY_INTENSITY 0.65f
// Screen-space contact shadows: occlusion strength (the pass clamps the result to >= 0.60).
#define SFX_CONTACT_STRENGTH 1.0f

// ---- Shader source -------------------------------------------------------------------------------

static NSString *const kSFXShaderSource =
    @"#include <metal_stdlib>\n"
    @"using namespace metal;\n"
    @"\n"
    @"// Uniforms mirror SFXUniforms in macos/FNVSceneFX.m: same field order, same size, so the two\n"
    @"// layouts are identical without any packing attributes.\n"
    @"struct SFXU {\n"
    @"    float2 half_texel;     // 1/half_width, 1/half_height\n"
    @"    float2 quarter_texel;  // 1/quarter_width, 1/quarter_height (god-ray probe / blur)\n"
    @"    float l, r, t, b;      // frustum tangents (NiFrustum l, r, t, b)\n"
    @"    float near_z, far_z;   // game units\n"
    @"    float ff;              // far / (far - near)\n"
    @"    float near_half_k;     // (near / far) * 0.5\n"
    @"    float u2m;             // 1/70: game units -> meters\n"
    @"    float radius;          // GTAO radius, meters\n"
    @"    float intensity;       // GTAO strength\n"
    @"    float proj_scale;      // half-res pixels per meter at unit view depth\n"
    @"    float bloom_intensity, bloom_threshold, bloom_knee;\n"
    @"    float tonemap_mode, debug_mode, fade_start, fade_end;\n"
    @"    float ao_max_px;       // screen-space sample radius clamp, half-res pixels\n"
    @"    // Sun and camera basis, scalars only: MSL aligns float3 to 16 bytes, which would make the\n"
    @"    // layout diverge from the C struct for no gain.\n"
    @"    float sun_dx, sun_dy, sun_dz, has_sun;                   // world lighting direction (SSCS)\n"
    @"    float vis_sun_dx, vis_sun_dy, vis_sun_dz, vis_sun_above; // visible sun disc direction (god rays)\n"
    @"    float cam_dx, cam_dy, cam_dz, sun_above; // camera dir + sun-above-horizon flag\n"
    @"    float cam_ux, cam_uy, cam_uz, godrays_on;\n"
    @"    float cam_rx, cam_ry, cam_rz, contact_on;\n"
    @"    float godray_intensity, contact_strength, qw, qh; // exact quarter-res dimensions\n"
    @"    uint has_cam, has_fp, dirs, steps, color_srgb, depth_ok;\n"
    @"    float dof_on;      // Phase 4: 1 when the subtle depth-of-field passes ran this frame\n"
    @"    uint pad_tail;     // keeps the struct a multiple of 8, as the C struct is\n"
    @"};\n"
    @"// Must match sizeof(SFXUniforms) in macos/FNVSceneFX.m.\n"
    @"static_assert(sizeof(SFXU) == 224, \"SFXU must match SFXUniforms\");\n"
    @"\n"
    @"// God-ray sun probe: threadgroup-reduced and atomically accumulated per frame. The big zeroed\n"
    @"// tail keeps it at 64 bytes so a blit fillBuffer() can clear it in one call.\n"
    @"struct SFXProbe {\n"
    @"    atomic_uint sky_count;  // every sky pixel at quarter res\n"
    @"    atomic_uint bright_w;   // weight (x1000) of the bright sky pixels\n"
    @"    atomic_uint bright_x;   // weighted sum of their x, in quarter-res pixels\n"
    @"    atomic_uint bright_y;   // weighted sum of their y, in quarter-res pixels\n"
    @"    atomic_uint lit_count;  // number of sky pixels above the brightness threshold\n"
    @"    uint pad[11];\n"
    @"};\n"
    @"static_assert(sizeof(SFXProbe) == 64, \"SFXProbe must stay a single 64-byte fill\");\n"
    @"\n"
    @"// Smoothed sun state, written by fx_sun_resolve only; it persists across frames inside a\n"
    @"// MTLStorageModePrivate buffer, so the temporal smoothing never needs a CPU readback.\n"
    @"struct SFXSun {\n"
    @"    float2 sun_uv;     // smoothed screen-space sun position\n"
    @"    float exterior;    // 0 indoors .. 1 outdoors\n"
    @"    float facing;      // god-ray strength gate\n"
    @"    float sky_frac;    // last sky coverage (0..1)\n"
    @"    float initialized;\n"
    @"    float pad[10];\n"
    @"};\n"
    @"static_assert(sizeof(SFXSun) == 64, \"SFXSun must match SFXSunState in macos/FNVSceneFX.m\");\n"
    @"\n"
    @"// Phase 4 depth-of-field focus state. fx_dof_focus is the only writer; it persists across frames\n"
    @"// inside a MTLStorageModePrivate buffer, so the EMA smoothing costs no CPU readback.\n"
    @"struct SFXDof {\n"
    @"    float focus_m;     // smoothed focus distance, meters\n"
    @"    float initialized; // 0 on frame 1, then 1\n"
    @"    float pad[2];\n"
    @"};\n"
    @"static_assert(sizeof(SFXDof) == 16, \"SFXDof must match SFXDofState in macos/FNVSceneFX.m\");\n"
    @"\n"
    @"// ---- Metal function constants --------------------------------------------------------------------\n"
    @"// Every toggle of the fused pass is a compile-time specialisation constant, so a disabled effect is\n"
    @"// not merely branched over: its texture fetches and math are absent from the compiled shader. The\n"
    @"// PSO cache in macos/FNVSceneFX.m keys the specialised fx_final_fs pipeline on this exact bit set.\n"
    @"constant bool kFC_AO            [[function_constant(0)]];\n"
    @"constant bool kFC_Bloom         [[function_constant(1)]];\n"
    @"constant bool kFC_GodRays       [[function_constant(2)]];\n"
    @"constant bool kFC_SSCS          [[function_constant(3)]];\n"
    @"constant bool kFC_DoF           [[function_constant(4)]];\n"
    @"constant uint kFC_Tonemap       [[function_constant(5)]]; // 0 none, 1 subtle, 2 filmic\n"
    @"constant bool kFC_ColorSRGB     [[function_constant(6)]];\n"
    @"constant bool kFC_Debug         [[function_constant(7)]];\n"
    @"constant bool kFC_GtaoHigh      [[function_constant(8)]]; // 3 dirs x 6 steps vs 2 dirs x 5 steps\n"
    @"constant bool kFC_PrecompNormals [[function_constant(9)]]; // shared view-space normal buffer\n"
    @"\n"
    @"// Maximum half-resolution gather radius of the depth-of-field blur, in pixels.\n"
    @"#define SFX_DOF_MAX_RADIUS_PX 2.6f\n"
    @"constexpr sampler sfx_s_near(filter::nearest, address::clamp_to_edge, coord::normalized);\n"
    @"constexpr sampler sfx_s_lin(filter::linear, address::clamp_to_edge, coord::normalized);\n"
    @"\n"
    @"// ---- color space -------------------------------------------------------------------------------\n"
    @"\n"
    @"static inline float3 sfx_srgb_to_linear(float3 c) {\n"
    @"    c = clamp(c, 0.0f, 1.0f);\n"
    @"    return select(c / 12.92f, pow((c + 0.055f) / 1.055f, 2.4f), c > 0.04045f);\n"
    @"}\n"
    @"\n"
    @"static inline float3 sfx_linear_to_srgb(float3 c) {\n"
    @"    c = clamp(c, 0.0f, 1.0f);\n"
    @"    return select(c * 12.92f, 1.055f * pow(c, 1.0f / 2.4f) - 0.055f, c > 0.0031308f);\n"
    @"}\n"
    @"\n"
    @"// half-precision variants for the fused pass: 8-bit delivery never needs more, and half math is\n"
    @"// twice the ALU rate of fp32 on every Apple GPU.\n"
    @"static inline half3 sfx_srgb_to_linear_h(half3 c) {\n"
    @"    return half3(sfx_srgb_to_linear(float3(c)));\n"
    @"}\n"
    @"\n"
    @"static inline half3 sfx_linear_to_srgb_h(half3 c) {\n"
    @"    return half3(sfx_linear_to_srgb(float3(c)));\n"
    @"}\n"
    @"\n"
    @"// Subtle 1-LSB triangular dither: two interleaved-gradient-noise taps give a triangular PDF, which\n"
    @"// keeps 8-bit LDR output from banding on the graded sky and fog gradients without visible grain.\n"
    @"static inline half sfx_dither(uint2 p) {\n"
    @"    float a = fract(52.9829189f * fract(0.06711056f * float(p.x) + 0.00583715f * float(p.y)));\n"
    @"    float b = fract(52.9829189f * fract(0.06711056f * float(p.x + 17.0f) + 0.00583715f * float(p.y + 29.0f)));\n"
    @"    return half(a + b - 1.0f);\n"
    @"}\n"
    @"\n"
    @"// ---- depth -------------------------------------------------------------------------------------\n"
    @"\n"
    @"// NiFrustum's exact D3D depth expansion (see macos/FNVSceneFX.m: same formula on the host).\n"
    @"static inline float sfx_linearize(float z, constant SFXU &u) {\n"
    @"    float den = 1.0f - z / u.ff;\n"
    @"    return (den > u.near_half_k) ? (u.near_z / den) : u.far_z;\n"
    @"}\n"
    @"\n"
    @"// View-space position of a pixel at `dv` meters along the camera direction.\n"
    @"static inline float3 sfx_view_pos(float2 uv, float dv, constant SFXU &u) {\n"
    @"    float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);\n"
    @"    float tx = u.l + (ndc.x + 1.0f) * 0.5f * (u.r - u.l);\n"
    @"    float ty = u.b + (ndc.y + 1.0f) * 0.5f * (u.t - u.b);\n"
    @"    return float3(dv * tx, dv * ty, dv);\n"
    @"}\n"
    @"\n"
    @"// The 1st-person / sky mask is stored in an R8Unorm as 0.25 (sky) + 0.5 (first person): bit 0 and\n"
    @"// bit 1 in the only normalized format every Mac GPU can blend and filter. 8-bit quantisation keeps\n"
    @"// the two bits unambiguous (64 and 128 out of 255).\n"
    @"static inline float sfx_mask_fp(float m) { return m > 0.4f ? 1.0f : 0.0f; }\n"
    @"static inline float sfx_mask_sky(float m) { return (m - sfx_mask_fp(m) * 0.5f) > 0.15f ? 1.0f : 0.0f; }\n"
    @"\n"
    @"// ---- Phase 1: GTAO -----------------------------------------------------------------------------\n"
    @"\n"
    @"kernel void fx_linearize_depth(depth2d<float, access::sample> scene_depth [[texture(0)]],\n"
    @"                               depth2d<float, access::sample> fp_depth [[texture(1)]],\n"
    @"                               texture2d<float, access::write> out_depth [[texture(2)]],\n"
    @"                               texture2d<float, access::write> out_mask [[texture(3)]],\n"
    @"                               constant SFXU &u [[buffer(0)]],\n"
    @"                               uint2 gid [[thread_position_in_grid]]) {\n"
    @"    uint w = out_depth.get_width(), h = out_depth.get_height();\n"
    @"    if (gid.x >= w || gid.y >= h) return;\n"
    @"    float2 uv = (float2(gid) + 0.5f) * u.half_texel;\n"
    @"    float z = scene_depth.sample(sfx_s_near, uv);\n"
    @"    // Meters, not half: the far plane is 200000+ units (~2857+ m), which overflows fp16.\n"
    @"    float dv = sfx_linearize(z, u) * u.u2m;\n"
    @"    float sky = z >= 0.9995f ? 1.0f : 0.0f;\n"
    @"    float fp = 0.0f;\n"
    @"    if (u.has_fp != 0u) {\n"
    @"        // Check all four full-resolution pixels in this half-res cell so thin first-person\n"
    @"        // geometry (sword blades, edges) never falls between sample centres and picks up\n"
    @"        // background grass/world AO or contact shadows.\n"
    @"        float2 q = u.half_texel * 0.25f;\n"
    @"        float fz0 = fp_depth.sample(sfx_s_near, uv + float2(-q.x, -q.y));\n"
    @"        float fz1 = fp_depth.sample(sfx_s_near, uv + float2( q.x, -q.y));\n"
    @"        float fz2 = fp_depth.sample(sfx_s_near, uv + float2(-q.x,  q.y));\n"
    @"        float fz3 = fp_depth.sample(sfx_s_near, uv + float2( q.x,  q.y));\n"
    @"        bool hit = (fz0 < 1.0f && fz0 > 0.0f) || (fz1 < 1.0f && fz1 > 0.0f) ||\n"
    @"                   (fz2 < 1.0f && fz2 > 0.0f) || (fz3 < 1.0f && fz3 > 0.0f);\n"
    @"        fp = hit ? 1.0f : 0.0f;\n"
    @"    }\n"
    @"    out_depth.write(float4(dv, dv, dv, 1.0f), gid);\n"
    @"    out_mask.write(float4(sky * 0.25f + fp * 0.5f, 0.0f, 0.0f, 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"// MSAA counterpart for 2x/4x/8x multisampled scene depth (e.g. Skyrim MSAA 2x/4x): reads sample 0\n"
    @"// directly via depth2d_ms without requiring a full-res depth resolve pass.\n"
    @"kernel void fx_linearize_depth_ms(depth2d_ms<float, access::read> scene_depth [[texture(0)]],\n"
    @"                                  depth2d_ms<float, access::read> fp_depth [[texture(1)]],\n"
    @"                                  texture2d<float, access::write> out_depth [[texture(2)]],\n"
    @"                                  texture2d<float, access::write> out_mask [[texture(3)]],\n"
    @"                                  constant SFXU &u [[buffer(0)]],\n"
    @"                                  uint2 gid [[thread_position_in_grid]]) {\n"
    @"    uint w = out_depth.get_width(), h = out_depth.get_height();\n"
    @"    if (gid.x >= w || gid.y >= h) return;\n"
    @"    float2 uv = (float2(gid) + 0.5f) * u.half_texel;\n"
    @"    uint dw = scene_depth.get_width(), dh = scene_depth.get_height();\n"
    @"    uint2 sp = min(uint2(uv * float2(dw, dh)), uint2(dw - 1u, dh - 1u));\n"
    @"    float z = scene_depth.read(sp, 0u);\n"
    @"    float dv = sfx_linearize(z, u) * u.u2m;\n"
    @"    float sky = z >= 0.9995f ? 1.0f : 0.0f;\n"
    @"    float fp = 0.0f;\n"
    @"    if (u.has_fp != 0u) {\n"
    @"        uint fw = fp_depth.get_width(), fh = fp_depth.get_height();\n"
    @"        uint2 fhi = uint2(fw - 1u, fh - 1u);\n"
    @"        float2 q = u.half_texel * 0.25f;\n"
    @"        float2 fsz = float2(fw, fh);\n"
    @"        float fz0 = fp_depth.read(min(uint2(max(uv + float2(-q.x, -q.y), 0.0f) * fsz), fhi), 0u);\n"
    @"        float fz1 = fp_depth.read(min(uint2(max(uv + float2( q.x, -q.y), 0.0f) * fsz), fhi), 0u);\n"
    @"        float fz2 = fp_depth.read(min(uint2(max(uv + float2(-q.x,  q.y), 0.0f) * fsz), fhi), 0u);\n"
    @"        float fz3 = fp_depth.read(min(uint2(max(uv + float2( q.x,  q.y), 0.0f) * fsz), fhi), 0u);\n"
    @"        bool hit = (fz0 < 1.0f && fz0 > 0.0f) || (fz1 < 1.0f && fz1 > 0.0f) ||\n"
    @"                   (fz2 < 1.0f && fz2 > 0.0f) || (fz3 < 1.0f && fz3 > 0.0f);\n"
    @"        fp = hit ? 1.0f : 0.0f;\n"
    @"    }\n"
    @"    out_depth.write(float4(dv, dv, dv, 1.0f), gid);\n"
    @"    out_mask.write(float4(sky * 0.25f + fp * 0.5f, 0.0f, 0.0f, 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"// Discontinuity-preserving 2x2 gather that builds the depth/mask mip pyramid used by the far GTAO\n"
    @"// taps. Continuous grazing terrain (a tiny spread across the 2x2 block) is averaged, which erases\n"
    @"// the 24-bit D3D9 Z quantisation staircase that otherwise stripes distant ground at 4K. A real\n"
    @"// discontinuity instead writes the farthest unmasked depth, so a thin foreground prop can never\n"
    @"// dilate its silhouette into a fake halo on the wall behind it.\n"
    @"kernel void fx_depth_mip(texture2d<float, access::read> src_depth [[texture(0)]],\n"
    @"                         texture2d<float, access::read> src_mask [[texture(1)]],\n"
    @"                         texture2d<float, access::write> dst_depth [[texture(2)]],\n"
    @"                         texture2d<float, access::write> dst_mask [[texture(3)]],\n"
    @"                         uint2 gid [[thread_position_in_grid]]) {\n"
    @"    uint dw = dst_depth.get_width(), dh = dst_depth.get_height();\n"
    @"    if (gid.x >= dw || gid.y >= dh) return;\n"
    @"    uint2 phi = uint2(src_depth.get_width() - 1u, src_depth.get_height() - 1u);\n"
    @"    float d[4];\n"
    @"    float m[4];\n"
    @"    uint unmasked = 0u;\n"
    @"    for (uint i = 0u; i < 4u; i++) {\n"
    @"        uint2 p = min(gid * 2u + uint2(i & 1u, i >> 1u), phi);\n"
    @"        d[i] = src_depth.read(p).r;\n"
    @"        m[i] = src_mask.read(p).r;\n"
    @"        if (m[i] <= 0.15f) unmasked++;\n"
    @"    }\n"
    @"    float out_d, out_m;\n"
    @"    if (unmasked == 0u) {\n"
    @"        // Fully masked block (sky / first person): keep the strongest mask bit and the far depth.\n"
    @"        out_d = max(max(d[0], d[1]), max(d[2], d[3]));\n"
    @"        out_m = max(max(m[0], m[1]), max(m[2], m[3]));\n"
    @"    } else {\n"
    @"        float d_min = 1e30f, d_max = -1e30f, sum = 0.0f;\n"
    @"        for (uint i = 0u; i < 4u; i++) {\n"
    @"            if (m[i] > 0.15f) continue;\n"
    @"            d_min = min(d_min, d[i]);\n"
    @"            d_max = max(d_max, d[i]);\n"
    @"            sum += d[i];\n"
    @"        }\n"
    @"        // Smooth within a 8% / 5 cm band: averages the quantisation staircase on continuous\n"
    @"        // surfaces. Anything larger is a real silhouette, so take the farthest surface, which is\n"
    @"        // the one a background pixel can legitimately be occluded by.\n"
    @"        out_d = ((d_max - d_min) <= max(d_min * 0.08f, 0.05f)) ? (sum / float(unmasked)) : d_max;\n"
    @"        out_m = 0.0f;\n"
    @"    }\n"
    @"    dst_depth.write(float4(out_d, out_d, out_d, 1.0f), gid);\n"
    @"    dst_mask.write(float4(out_m, 0.0f, 0.0f, 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"// Shared view-space normal reconstruction: edge-preserving central differences on continuous\n"
    @"// surfaces (prevents 24-bit D3D9 Z-buffer quantization staircase striping on grazing overworld\n"
    @"// ground at 4K), falling back to the smaller one-sided difference strictly at real depth\n"
    @"// discontinuities (silhouettes) so edges never smear into halos. The result points outward\n"
    @"// toward the camera (n.z <= 0), so dot(n, ray) is positive for a sunlit surface.\n"
    @"static inline float3 sfx_reconstruct_normal(texture2d<float, access::read> lin_depth,\n"
    @"                                            texture2d<float, access::read> mask,\n"
    @"                                            uint2 gid, uint2 hi, float2 uv, float d0,\n"
    @"                                            float3 p0, constant SFXU &u) {\n"
    @"    uint2 gl = uint2(gid.x > 0u ? gid.x - 1u : 0u, gid.y);\n"
    @"    uint2 gr = min(gid + uint2(1u, 0u), hi);\n"
    @"    uint2 gu = uint2(gid.x, gid.y > 0u ? gid.y - 1u : 0u);\n"
    @"    uint2 gd = min(gid + uint2(0u, 1u), hi);\n"
    @"    float dl = lin_depth.read(gl).r, dr = lin_depth.read(gr).r;\n"
    @"    float du = lin_depth.read(gu).r, dn = lin_depth.read(gd).r;\n"
    @"    bool edge = mask.read(gl).r > 0.15f || mask.read(gr).r > 0.15f ||\n"
    @"                mask.read(gu).r > 0.15f || mask.read(gd).r > 0.15f;\n"
    @"    float3 n = float3(0.0f, 0.0f, -1.0f);\n"
    @"    if (!edge) {\n"
    @"        float3 pl = sfx_view_pos(uv - float2(u.half_texel.x, 0.0f), dl, u);\n"
    @"        float3 pr = sfx_view_pos(uv + float2(u.half_texel.x, 0.0f), dr, u);\n"
    @"        float3 pu = sfx_view_pos(uv - float2(0.0f, u.half_texel.y), du, u);\n"
    @"        float3 pd = sfx_view_pos(uv + float2(0.0f, u.half_texel.y), dn, u);\n"
    @"        float tol = max(0.03f, d0 * 0.025f);\n"
    @"        float3 dx;\n"
    @"        if (abs((dr - d0) - (d0 - dl)) <= tol) {\n"
    @"            dx = 0.5f * (pr - pl);\n"
    @"            if (abs(dr - dl) < 1e-4f) {\n"
    @"                uint2 gl2 = uint2(gid.x > 1u ? gid.x - 2u : 0u, gid.y);\n"
    @"                uint2 gr2 = min(gid + uint2(2u, 0u), hi);\n"
    @"                if (mask.read(gl2).r <= 0.15f && mask.read(gr2).r <= 0.15f) {\n"
    @"                    float dl2 = lin_depth.read(gl2).r, dr2 = lin_depth.read(gr2).r;\n"
    @"                    if (abs((dr2 - d0) - (d0 - dl2)) <= tol * 2.0f) {\n"
    @"                        float3 pl2 = sfx_view_pos(uv - float2(2.0f * u.half_texel.x, 0.0f), dl2, u);\n"
    @"                        float3 pr2 = sfx_view_pos(uv + float2(2.0f * u.half_texel.x, 0.0f), dr2, u);\n"
    @"                        dx = 0.25f * (pr2 - pl2);\n"
    @"                    }\n"
    @"                }\n"
    @"            }\n"
    @"        } else {\n"
    @"            dx = (abs(dr - d0) < abs(d0 - dl)) ? (pr - p0) : (p0 - pl);\n"
    @"        }\n"
    @"        float3 dy;\n"
    @"        if (abs((dn - d0) - (d0 - du)) <= tol) {\n"
    @"            dy = 0.5f * (pd - pu);\n"
    @"            if (abs(dn - du) < 1e-4f) {\n"
    @"                uint2 gu2 = uint2(gid.x, gid.y > 1u ? gid.y - 2u : 0u);\n"
    @"                uint2 gd2 = min(gid + uint2(0u, 2u), hi);\n"
    @"                if (mask.read(gu2).r <= 0.15f && mask.read(gd2).r <= 0.15f) {\n"
    @"                    float du2 = lin_depth.read(gu2).r, dn2 = lin_depth.read(gd2).r;\n"
    @"                    if (abs((dn2 - d0) - (d0 - du2)) <= tol * 2.0f) {\n"
    @"                        float3 pu2 = sfx_view_pos(uv - float2(0.0f, 2.0f * u.half_texel.y), du2, u);\n"
    @"                        float3 pd2 = sfx_view_pos(uv + float2(0.0f, 2.0f * u.half_texel.y), dn2, u);\n"
    @"                        dy = 0.25f * (pd2 - pu2);\n"
    @"                    }\n"
    @"                }\n"
    @"            }\n"
    @"        } else {\n"
    @"            dy = (abs(dn - d0) < abs(d0 - du)) ? (pd - p0) : (p0 - pu);\n"
    @"        }\n"
    @"        float3 c = cross(dx, dy);\n"
    @"        float len = length(c);\n"
    @"        if (len > 1e-7f) {\n"
    @"            n = c / len;\n"
    @"            if (n.z > 0.0f) n = -n;\n"
    @"        }\n"
    @"    }\n"
    @"    return n;\n"
    @"}\n"
    @"\n"
    @"// Shared view-space normal prepass (only when GTAO and the contact shadows are both on): the\n"
    @"// reconstruction above costs ~12 depth taps per pixel, so computing it once at half res and\n"
    @"// reading the packed result from both passes halves that work and keeps the two effects perfectly\n"
    @"// consistent. RGB10A2Unorm: 10 bits per axis is ample for a unit vector.\n"
    @"kernel void fx_reconstruct_normals(texture2d<float, access::read> lin_depth [[texture(0)]],\n"
    @"                                   texture2d<float, access::read> mask [[texture(1)]],\n"
    @"                                   texture2d<float, access::write> out_normals [[texture(2)]],\n"
    @"                                   constant SFXU &u [[buffer(0)]],\n"
    @"                                   uint2 gid [[thread_position_in_grid]]) {\n"
    @"    uint w = out_normals.get_width(), h = out_normals.get_height();\n"
    @"    if (gid.x >= w || gid.y >= h) return;\n"
    @"    if (mask.read(gid).r > 0.15f) {\n"
    @"        out_normals.write(float4(0.5f, 0.5f, 0.0f, 1.0f), gid);\n"
    @"        return;\n"
    @"    }\n"
    @"    uint2 hi = uint2(w - 1u, h - 1u);\n"
    @"    float2 uv = (float2(gid) + 0.5f) * u.half_texel;\n"
    @"    float d0 = lin_depth.read(gid).r;\n"
    @"    float3 p0 = sfx_view_pos(uv, d0, u);\n"
    @"    float3 n = sfx_reconstruct_normal(lin_depth, mask, gid, hi, uv, d0, p0, u);\n"
    @"    out_normals.write(float4(n * 0.5f + 0.5f, 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"// Screen-space GTAO at half resolution, built on the shared normal reconstruction above. The\n"
    @"// distance-dependent depth pyramid (fx_depth_mip) keeps distant grazing terrain stripe-free while\n"
    @"// every near tap (dist_px < 8) still reads mip 0, so 90-degree corners stay sharp and accurate.\n"
    @"kernel void fx_gtao(texture2d<float, access::read> lin_depth [[texture(0)]],\n"
    @"                    texture2d<float, access::read> mask [[texture(1)]],\n"
    @"                    texture2d<float, access::write> out_ao [[texture(2)]],\n"
    @"                    texture2d<float, access::read> normals_tex [[texture(3)]],\n"
    @"                    constant SFXU &u [[buffer(0)]],\n"
    @"                    uint2 gid [[thread_position_in_grid]]) {\n"
    @"    uint w = out_ao.get_width(), h = out_ao.get_height();\n"
    @"    if (gid.x >= w || gid.y >= h) return;\n"
    @"    uint2 hi = uint2(w - 1u, h - 1u);\n"
    @"    float m0 = mask.read(gid).r;\n"
    @"    if (m0 > 0.15f) {                       // sky and first-person geometry never self-occlude\n"
    @"        out_ao.write(float4(1.0f, 1.0f, 1.0f, 1.0f), gid);\n"
    @"        return;\n"
    @"    }\n"
    @"    float2 uv = (float2(gid) + 0.5f) * u.half_texel;\n"
    @"    float d0 = lin_depth.read(gid).r;\n"
    @"    float3 p0 = sfx_view_pos(uv, d0, u);\n"
    @"    float3 n = kFC_PrecompNormals\n"
    @"        ? normalize(normals_tex.read(gid).xyz * 2.0f - 1.0f)\n"
    @"        : sfx_reconstruct_normal(lin_depth, mask, gid, hi, uv, d0, p0, u);\n"
    @"\n"
    @"    half occ = 0.0h;\n"
    @"    float ign = fract(52.9829189f * fract(0.06711056f * float(gid.x) + 0.00583715f * float(gid.y)));\n"
    @"    float ign2 = fract(52.9829189f * fract(0.06711056f * float(gid.x + 11u) + 0.00583715f * float(gid.y + 19u)));\n"
    @"    float radius_px = clamp(u.radius / max(d0, 0.25f) * u.proj_scale, 3.0f, u.ao_max_px);\n"
    @"    uint dirs = kFC_GtaoHigh ? 3u : 2u;\n"
    @"    uint steps = kFC_GtaoHigh ? 6u : 5u;\n"
    @"    half inv_steps = half(1.0f / float(steps));\n"
    @"    half inv_r2 = half(1.0f / max(u.radius * u.radius * 1.15f, 1e-3f));\n"
    @"    half bias = half(0.12f + min(d0 * 0.002f, 0.08f));\n"
    @"    half inv_bias = half(1.0f / max(1.0f - float(bias), 0.1f));\n"
    @"    uint levels = lin_depth.get_num_mip_levels();\n"
    @"    // True dual-horizon slice GTAO: each slice spans [0, pi) and marches both +dir and -dir.\n"
    @"    // Integrating both opposing horizons catches 90-degree corners, furniture undersides and\n"
    @"    // mug/table contacts strongly without darkening open flat walls or freestanding props.\n"
    @"    for (uint d = 0u; d < 3u; d++) {\n"
    @"        if (d >= dirs) break;\n"
    @"        float ang = 3.14159265359f * (float(d) + ign) / float(dirs);\n"
    @"        float2 dir = float2(cos(ang), sin(ang));\n"
    @"        half slice_occ = 0.0h;\n"
    @"        for (int side = -1; side <= 1; side += 2) {\n"
    @"            float2 sdir = dir * float(side);\n"
    @"            half best = 0.0h;\n"
    @"            for (uint s = 1u; s <= 6u; s++) {\n"
    @"                if (s > steps) break;\n"
    @"                float frac = (float(s) - 0.5f + (ign2 - 0.5f) * 0.4f) * float(inv_steps);\n"
    @"                // Blended linear+quadratic distribution covers both close contacts and mid-radius\n"
    @"                // without leaving wide gaps that make narrow props (e.g. trash cans) pop.\n"
    @"                float dist_px = max(1.0f, radius_px * frac * (0.35f + 0.65f * frac));\n"
    @"                float2 suv = uv + sdir * dist_px * u.half_texel;\n"
    @"                float2 st = clamp(suv * float2(w, h), float2(0.0f), float2(w, h) - 1.0f);\n"
    @"                // Far taps read an averaged 2x2 / 4x4 / 8x8 block: the quantisation staircase on\n"
    @"                // continuous grazing ground averages out instead of striping. Near taps stay on\n"
    @"                // mip 0 so 90-degree corners keep their full precision.\n"
    @"                uint mip = (dist_px >= 32.0f) ? 3u : (dist_px >= 16.0f) ? 2u : (dist_px >= 8.0f) ? 1u : 0u;\n"
    @"                mip = min(mip, levels - 1u);\n"
    @"                uint mw = max(w >> mip, 1u), mh = max(h >> mip, 1u);\n"
    @"                uint2 sp = min(uint2(st) >> mip, uint2(mw - 1u, mh - 1u));\n"
    @"                if (mask.read(sp, mip).r > 0.15f) continue;\n"
    @"                float2 muv = (float2(sp) + 0.5f) / float2(mw, mh);\n"
    @"                float3 delta = sfx_view_pos(muv, lin_depth.read(sp, mip).r, u) - p0;\n"
    @"                float len2 = dot(delta, delta);\n"
    @"                if (len2 < 0.0004f) continue;\n"
    @"                half inv_len = half(rsqrt(len2));\n"
    @"                half cos_a = dot(half3(delta) * inv_len, half3(n));\n"
    @"                if (cos_a <= bias) continue;\n"
    @"                half falloff = saturate(1.0h - half(len2) * inv_r2);\n"
    @"                falloff *= falloff;\n"
    @"                // Foreground thin-occluder rejection: a freestanding prop standing 1-2 m in front\n"
    @"                // of a wall/ground fades out smoothly instead of casting a floating dark halo,\n"
    @"                // while real contacts (< ~0.65 m depth step) keep full occlusion.\n"
    @"                float fg_jump = max(-delta.z, 0.0f);\n"
    @"                half thin = half(1.0f - smoothstep(u.radius * 0.55f, u.radius * 1.05f, fg_jump));\n"
    @"                best = max(best, (cos_a - bias) * inv_bias * falloff * thin);\n"
    @"            }\n"
    @"            slice_occ += best;\n"
    @"        }\n"
    @"        occ += slice_occ * 0.5h;\n"
    @"    }\n"
    @"    float ao = pow(saturate(1.0f - float(occ / half(dirs)) * u.intensity), 1.35f);\n"
    @"    out_ao.write(float4(ao, ao, ao, 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"// Separable edge-aware bilateral blur: a neighbour only contributes when its relative depth and its\n"
    @"// sky / first-person bit match the centre, which keeps grass and foliage from dissolving.\n"
    @"static inline float sfx_blur_axis(texture2d<float, access::read> lin_depth,\n"
    @"                                  texture2d<float, access::read> mask,\n"
    @"                                  texture2d<float, access::read> ao_in,\n"
    @"                                  uint2 gid, uint2 step, uint2 hi, float m0, float d0) {\n"
    @"    // Compile-time exp2(-k*k/9) weights: the per-tap transcendental is gone, and the accumulation\n"
    @"    // fits comfortably in fp16 because every weight is <= 1 and the sum is normalised.\n"
    @"    constexpr half kBlurW[4] = { 0.92587h, 0.73487h, 0.50000h, 0.29164h };\n"
    @"    bool centre_protected = m0 > 0.15f;\n"
    @"    half sum = half(ao_in.read(gid).r);\n"
    @"    half wsum = 1.0h;\n"
    @"    for (int dir = -1; dir <= 1; dir += 2) {\n"
    @"        for (uint k = 1u; k <= 4u; k++) {\n"
    @"            int2 p = int2(gid) + int2(step) * (dir * int(k));\n"
    @"            if (p.x < 0 || p.y < 0 || p.x > int(hi.x) || p.y > int(hi.y)) continue;\n"
    @"            uint2 pu = uint2(p);\n"
    @"            if ((mask.read(pu).r > 0.15f) != centre_protected) continue;\n"
    @"            float d1 = lin_depth.read(pu).r;\n"
    @"            float rel = abs(d0 - d1) / max(d0, 0.75f);\n"
    @"            half w = kBlurW[k - 1u] / (1.0h + half(rel * 28.0f));\n"
    @"            sum += half(ao_in.read(pu).r) * w;\n"
    @"            wsum += w;\n"
    @"        }\n"
    @"    }\n"
    @"    return float(sum / max(wsum, 0.0001h));\n"
    @"}\n"
    @"\n"
    @"kernel void fx_gtao_blur_h(texture2d<float, access::read> ao_in [[texture(0)]],\n"
    @"                           texture2d<float, access::read> lin_depth [[texture(1)]],\n"
    @"                           texture2d<float, access::read> mask [[texture(2)]],\n"
    @"                           texture2d<float, access::write> ao_out [[texture(3)]],\n"
    @"                           uint2 gid [[thread_position_in_grid]]) {\n"
    @"    uint w = ao_out.get_width(), h = ao_out.get_height();\n"
    @"    if (gid.x >= w || gid.y >= h) return;\n"
    @"    float v = sfx_blur_axis(lin_depth, mask, ao_in, gid, uint2(1u, 0u),\n"
    @"                            uint2(w - 1u, h - 1u), mask.read(gid).r, lin_depth.read(gid).r);\n"
    @"    ao_out.write(float4(v, v, v, 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"kernel void fx_gtao_blur_v(texture2d<float, access::read> ao_in [[texture(0)]],\n"
    @"                           texture2d<float, access::read> lin_depth [[texture(1)]],\n"
    @"                           texture2d<float, access::read> mask [[texture(2)]],\n"
    @"                           texture2d<float, access::write> ao_out [[texture(3)]],\n"
    @"                           uint2 gid [[thread_position_in_grid]]) {\n"
    @"    uint w = ao_out.get_width(), h = ao_out.get_height();\n"
    @"    if (gid.x >= w || gid.y >= h) return;\n"
    @"    float v = sfx_blur_axis(lin_depth, mask, ao_in, gid, uint2(0u, 1u),\n"
    @"                            uint2(w - 1u, h - 1u), mask.read(gid).r, lin_depth.read(gid).r);\n"
    @"    ao_out.write(float4(v, v, v, 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"// ---- Phase 2: pyramidal bloom ----------------------------------------------------------------\n"
    @"\n"
    @"static inline float3 sfx_ldr_linear(float3 c, constant SFXU &u) {\n"
    @"    // sRGB targets are decoded by the sampler; plain BGRA8 (the common D3D9 case) is not.\n"
    @"    return u.color_srgb != 0u ? c : sfx_srgb_to_linear(c);\n"
    @"}\n"
    @"\n"
    @"// Karis-weighted 4x4 box downsample + soft-knee threshold, calibrated for LDR linear input: fire,\n"
    @"// torches and magic exceed the ~0.72 knee while midday snow on the sky (weighted down to 0.35) does not.\n"
    @"kernel void fx_bloom_prefilter(texture2d<float, access::read> color [[texture(0)]],\n"
    @"                               texture2d<float, access::read> mask [[texture(1)]],\n"
    @"                               texture2d<float, access::write> out_tex [[texture(2)]],\n"
    @"                               constant SFXU &u [[buffer(0)]],\n"
    @"                               uint2 gid [[thread_position_in_grid]]) {\n"
    @"    uint dw = out_tex.get_width(), dh = out_tex.get_height();\n"
    @"    uint sw = color.get_width(), sh = color.get_height();\n"
    @"    if (gid.x >= dw || gid.y >= dh) return;\n"
    @"    uint2 base = gid * 2u;\n"
    @"    half3 acc = half3(0.0h);\n"
    @"    half wacc = 0.0h;\n"
    @"    for (uint y = 0u; y < 2u; y++) {\n"
    @"        for (uint x = 0u; x < 2u; x++) {\n"
    @"            uint2 p = min(base + uint2(x * 2u, y * 2u), uint2(sw - 2u, sh - 2u));\n"
    @"            half3 c = half3(sfx_ldr_linear(color.read(p).rgb, u));\n"
    @"            c += half3(sfx_ldr_linear(color.read(min(p + uint2(1u, 0u), uint2(sw - 1u, sh - 1u))).rgb, u));\n"
    @"            c += half3(sfx_ldr_linear(color.read(min(p + uint2(0u, 1u), uint2(sw - 1u, sh - 1u))).rgb, u));\n"
    @"            c += half3(sfx_ldr_linear(color.read(min(p + uint2(1u, 1u), uint2(sw - 1u, sh - 1u))).rgb, u));\n"
    @"            c *= 0.25h;\n"
    @"            half w = 1.0h / (1.0h + dot(c, half3(0.2126h, 0.7152h, 0.0722h)));\n"
    @"            acc += c * w;\n"
    @"            wacc += w;\n"
    @"        }\n"
    @"    }\n"
    @"    half3 c = acc / max(wacc, 0.0001h);\n"
    @"    // Gentle saturation boost so a warm torch reads as fire instead of grey haze.\n"
    @"    half lum = dot(c, half3(0.2126h, 0.7152h, 0.0722h));\n"
    @"    c = max(mix(half3(lum), c, 1.35h), 0.0h);\n"
    @"\n"
    @"    // Sky attenuation: midday snow on the skyline should not glow, but keep reading the depth only\n"
    @"    // when the frame actually carried one.\n"
    @"    half skyw = 1.0h;\n"
    @"    if (u.depth_ok != 0u) {\n"
    @"        uint mw = mask.get_width(), mh = mask.get_height();\n"
    @"        float m = mask.read(min(gid, uint2(mw - 1u, mh - 1u))).r;\n"
    @"        skyw = sfx_mask_sky(m) > 0.5f ? 0.35h : 1.0h;\n"
    @"    }\n"
    @"\n"
    @"    half br = max(c.r, max(c.g, c.b));\n"
    @"    half knee = half(u.bloom_threshold * u.bloom_knee);\n"
    @"    half thr = half(u.bloom_threshold);\n"
    @"    half rq = clamp(br - thr + knee, 0.0h, 2.0h * knee);\n"
    @"    rq = rq * rq / (4.0h * knee + 0.00001h);\n"
    @"    half contrib = max(rq, br - thr) / max(br, 0.00001h);\n"
    @"    out_tex.write(float4(float3(c * contrib * skyw), 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"// 13-tap downsample (Jimenez/CoD style tent + box), read() only so it works on every Mac GPU\n"
    @"// without relying on RG11B10Float filtering.\n"
    @"kernel void fx_bloom_down(texture2d<float, access::read> src [[texture(0)]],\n"
    @"                          texture2d<float, access::write> dst [[texture(1)]],\n"
    @"                          uint2 gid [[thread_position_in_grid]]) {\n"
    @"    uint dw = dst.get_width(), dh = dst.get_height();\n"
    @"    uint sw = src.get_width(), sh = src.get_height();\n"
    @"    if (gid.x >= dw || gid.y >= dh) return;\n"
    @"    int2 c = int2(gid) * 2;\n"
    @"    int2 hi = int2(sw - 1u, sh - 1u);\n"
    @"    half3 a = half3(src.read(uint2(clamp(c + int2(-2, -2), int2(0), hi))).rgb);\n"
    @"    half3 b = half3(src.read(uint2(clamp(c + int2(0, -2), int2(0), hi))).rgb);\n"
    @"    half3 d = half3(src.read(uint2(clamp(c + int2(2, -2), int2(0), hi))).rgb);\n"
    @"    half3 e = half3(src.read(uint2(clamp(c + int2(-1, -1), int2(0), hi))).rgb);\n"
    @"    half3 f = half3(src.read(uint2(clamp(c + int2(1, -1), int2(0), hi))).rgb);\n"
    @"    half3 g = half3(src.read(uint2(clamp(c + int2(-2, 0), int2(0), hi))).rgb);\n"
    @"    half3 h = half3(src.read(uint2(clamp(c + int2(0, 0), int2(0), hi))).rgb);\n"
    @"    half3 i = half3(src.read(uint2(clamp(c + int2(2, 0), int2(0), hi))).rgb);\n"
    @"    half3 j = half3(src.read(uint2(clamp(c + int2(-1, 1), int2(0), hi))).rgb);\n"
    @"    half3 k = half3(src.read(uint2(clamp(c + int2(1, 1), int2(0), hi))).rgb);\n"
    @"    half3 l = half3(src.read(uint2(clamp(c + int2(-2, 2), int2(0), hi))).rgb);\n"
    @"    half3 m = half3(src.read(uint2(clamp(c + int2(0, 2), int2(0), hi))).rgb);\n"
    @"    half3 n = half3(src.read(uint2(clamp(c + int2(2, 2), int2(0), hi))).rgb);\n"
    @"    half3 o = (e + f + j + k) * 0.125h;\n"
    @"    half3 p = (a + b + g + h) * 0.03125h;\n"
    @"    half3 q = (b + d + h + i) * 0.03125h;\n"
    @"    half3 r = (g + h + l + m) * 0.03125h;\n"
    @"    half3 s = (h + i + m + n) * 0.03125h;\n"
    @"    dst.write(float4(float3(o + p + q + r + s), 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"// 3x3 tent upsample, additive with the matching pyramid level so the result is a sum of scales.\n"
    @"kernel void fx_bloom_up(texture2d<float, access::read> small [[texture(0)]],\n"
    @"                        texture2d<float, access::read> base [[texture(1)]],\n"
    @"                        texture2d<float, access::write> dst [[texture(2)]],\n"
    @"                        uint2 gid [[thread_position_in_grid]]) {\n"
    @"    uint dw = dst.get_width(), dh = dst.get_height();\n"
    @"    uint sw = small.get_width(), sh = small.get_height();\n"
    @"    if (gid.x >= dw || gid.y >= dh) return;\n"
    @"    int2 c = int2(gid.x / 2u, gid.y / 2u);\n"
    @"    int2 hi = int2(sw - 1u, sh - 1u);\n"
    @"    half3 acc = half3(small.read(uint2(clamp(c, int2(0), hi))).rgb) * 4.0h;\n"
    @"    acc += (half3(small.read(uint2(clamp(c + int2(-1, 0), int2(0), hi))).rgb) +\n"
    @"            half3(small.read(uint2(clamp(c + int2(1, 0), int2(0), hi))).rgb) +\n"
    @"            half3(small.read(uint2(clamp(c + int2(0, -1), int2(0), hi))).rgb) +\n"
    @"            half3(small.read(uint2(clamp(c + int2(0, 1), int2(0), hi))).rgb)) * 2.0h;\n"
    @"    acc += half3(small.read(uint2(clamp(c + int2(-1, -1), int2(0), hi))).rgb) +\n"
    @"           half3(small.read(uint2(clamp(c + int2(1, -1), int2(0), hi))).rgb) +\n"
    @"           half3(small.read(uint2(clamp(c + int2(-1, 1), int2(0), hi))).rgb) +\n"
    @"           half3(small.read(uint2(clamp(c + int2(1, 1), int2(0), hi))).rgb);\n"
    @"    acc *= 1.0h / 16.0h;\n"
    @"    half3 base_c = half3(base.read(gid).rgb);\n"
    @"    dst.write(float4(float3(base_c + acc), 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"// ---- Phase 3: sun probe, screen-space god rays, screen-space contact shadows ---------------------\n"
    @"\n"
    @"// Screen-space projection of a view-space point, the exact inverse of sfx_view_pos().\n"
    @"static inline float2 sfx_project_uv(float3 p, constant SFXU &u) {\n"
    @"    float inv = 1.0f / max(p.z, 1e-4f);\n"
    @"    float tx = p.x * inv;\n"
    @"    float ty = p.y * inv;\n"
    @"    return float2((tx - u.l) / max(u.r - u.l, 1e-4f), 1.0f - (ty - u.b) / max(u.t - u.b, 1e-4f));\n"
    @"}\n"
    @"\n"
    @"// 3a. Quarter-res bright-sky mask + sun probe. Only sky pixels above the luminance threshold emit\n"
    @"// light, which filters dark clouds and makes the contribution exactly 0.0 in interiors (the sky mask\n"
    @"// is empty there). Per-threadgroup sums are folded with four device atomics, so the probe costs one\n"
    @"// atomic per 16x16 tile instead of one per pixel.\n"
    @"kernel void fx_godrays_mask(texture2d<float, access::read> color [[texture(0)]],\n"
    @"                            texture2d<float, access::read> mask [[texture(1)]],\n"
    @"                            texture2d<float, access::write> out_tex [[texture(2)]],\n"
    @"                            device SFXProbe &probe [[buffer(0)]],\n"
    @"                            constant SFXU &u [[buffer(1)]],\n"
    @"                            uint2 gid [[thread_position_in_grid]],\n"
    @"                            uint2 lsize2 [[threads_per_threadgroup]],\n"
    @"                            uint lid [[thread_index_in_threadgroup]]) {\n"
    @"    threadgroup uint4 red[256];\n"
    @"    threadgroup uint red_lit[256];\n"
    @"    uint sw = color.get_width(), sh = color.get_height();\n"
    @"    uint mw = mask.get_width(), mh = mask.get_height();\n"
    @"    uint qw = out_tex.get_width(), qh = out_tex.get_height();\n"
    @"    uint4 v = uint4(0u);\n"
    @"    uint v_lit = 0u;\n"
    @"    float3 lit_sum = float3(0.0f);\n"
    @"    if (gid.x < qw && gid.y < qh) {\n"
    @"        // Anti-aliased 2x2 sky test: every quarter-res pixel averages the four half-res mask pixels\n"
    @"        // it covers, so a silhouette against the sky fades instead of stair-stepping.\n"
    @"        uint2 base_m = gid * 2u;\n"
    @"        uint2 hi_m = uint2(mw - 1u, mh - 1u);\n"
    @"        float lum_avg = 0.0f;\n"
    @"        uint bright_n = 0u;\n"
    @"        for (uint sj = 0u; sj < 2u; sj++) {\n"
    @"            for (uint si = 0u; si < 2u; si++) {\n"
    @"                uint2 mp = min(base_m + uint2(si, sj), hi_m);\n"
    @"                if (sfx_mask_sky(mask.read(mp).r) <= 0.5f) continue;\n"
    @"                v.x = 1u;   // every sky sub-sample counts towards the coverage test\n"
    @"                uint2 sp = min(uint2(((float2(mp) + 0.5f) / float2(mw, mh)) * float2(sw, sh)),\n"
    @"                               uint2(sw - 1u, sh - 1u));\n"
    @"                float3 c = sfx_ldr_linear(color.read(sp).rgb, u);\n"
    @"                float lum = dot(c, float3(0.2126f, 0.7152f, 0.0722f));\n"
    @"                if (lum > 0.55f) {\n"
    @"                    // Reject thin bright UI/subtitle strokes sitting on a black void (loading screens)\n"
    @"                    // by requiring at least a 2x2 neighborhood to carry sky luminance.\n"
    @"                    uint2 sp2 = min(sp + uint2(2u, 2u), uint2(sw - 1u, sh - 1u));\n"
    @"                    float lum2 = dot(sfx_ldr_linear(color.read(sp2).rgb, u), float3(0.2126f, 0.7152f, 0.0722f));\n"
    @"                    if (lum2 > 0.35f) {\n"
    @"                        lit_sum += c;\n"
    @"                        lum_avg += lum;\n"
    @"                        bright_n++;\n"
    @"                    }\n"
    @"                }\n"
    @"            }\n"
    @"        }\n"
    @"        if (bright_n > 0u) {\n"
    @"            // The probe stays on the original 0-or-1 per-quarter-pixel scale: one weight from the\n"
    @"            // average bright luminance, weighted by this pixel coordinate, so fx_sun_resolve\n"
    @"            // thresholds exactly as before.\n"
    @"            uint wgt = uint(saturate(((lum_avg / float(bright_n)) - 0.55f) / 1.45f) * 1000.0f) + 1u;\n"
    @"            v.y = wgt;\n"
    @"            v.z = wgt * gid.x;\n"
    @"            v.w = wgt * gid.y;\n"
    @"            v_lit = 1u;\n"
    @"        }\n"
    @"        out_tex.write(float4(lit_sum * 0.25f, 1.0f), gid);\n"
    @"    }\n"
    @"    uint n = min(lsize2.x * lsize2.y, 256u);\n"
    @"    if (lid < 256u) { red[lid] = v; red_lit[lid] = v_lit; }\n"
    @"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    @"    for (uint stride = 128u; stride > 0u; stride >>= 1u) {\n"
    @"        if (n > stride && lid < stride) { red[lid] += red[lid + stride]; red_lit[lid] += red_lit[lid + stride]; }\n"
    @"        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    @"    }\n"
    @"    if (lid == 0u && red[0].x > 0u) {\n"
    @"        uint4 t = red[0];\n"
    @"        atomic_fetch_add_explicit(&probe.sky_count, t.x, memory_order_relaxed);\n"
    @"        if (t.y > 0u) {\n"
    @"            atomic_fetch_add_explicit(&probe.bright_w, t.y, memory_order_relaxed);\n"
    @"            atomic_fetch_add_explicit(&probe.bright_x, t.z, memory_order_relaxed);\n"
    @"            atomic_fetch_add_explicit(&probe.bright_y, t.w, memory_order_relaxed);\n"
    @"            atomic_fetch_add_explicit(&probe.lit_count, red_lit[0], memory_order_relaxed);\n"
    @"        }\n"
    @"    }\n"
    @"}\n"
    @"\n"
    @"// 3b. Single-thread resolve: sky coverage, the outdoor fade, and the screen-space sun position.\n"
    @"// Everything it writes stays in GPU memory (sfx_sun_state_buf), so no frame ever waits on a readback.\n"
    @"kernel void fx_sun_resolve(device SFXSun &sun [[buffer(0)]],\n"
    @"                           device SFXProbe &probe [[buffer(1)]],\n"
    @"                           constant SFXU &u [[buffer(2)]]) {\n"
    @"    uint sky_cnt = atomic_load_explicit(&probe.sky_count, memory_order_relaxed);\n"
    @"    uint lit_cnt = atomic_load_explicit(&probe.lit_count, memory_order_relaxed);\n"
    @"    float sky_frac = float(sky_cnt) / max(u.qw * u.qh, 1.0f);\n"
    @"    // On a pitch-black loading screen with white text, sky_frac is ~0.85 while lit_ratio is <0.01.\n"
    @"    // Real outdoor skies always have a meaningful fraction of bright sky pixels.\n"
    @"    // When Skyrim reports an active exterior sun above the horizon (and an outdoor far plane),\n"
    @"    // keep exterior = 1 even if the player looks straight down at the ground (0% sky in view).\n"
    @"    float lit_ratio = float(lit_cnt) / max(float(sky_cnt), 1.0f);\n"
    @"    bool real_sky = (sky_frac > 0.004f) && (lit_ratio > 0.025f);\n"
    @"    bool outdoor_sun = (u.has_sun > 0.5f) && ((u.sun_above > 0.5f) || (u.vis_sun_above > 0.5f)) && (u.far_z > 60000.0f);\n"
    @"\n"
    @"    bool init = sun.initialized < 0.5f;\n"
    @"    float ext = init ? (outdoor_sun ? 1.0f : 0.0f) : sun.exterior;\n"
    @"    if (real_sky || outdoor_sun) {\n"
    @"        ext = mix(ext, 1.0f, 0.25f);\n"
    @"    } else {\n"
    @"        ext *= 0.94f;\n"
    @"        if (ext < 0.01f) ext = 0.0f;\n"
    @"    }\n"
    @"    sun.exterior = saturate(ext);\n"
    @"    sun.initialized = 1.0f;\n"
    @"\n"
    @"    float2 uv = init ? float2(0.5f, 0.5f) : sun.sun_uv;\n"
    @"    float facing = 0.0f;\n"
    @"    if (u.has_sun > 0.5f && u.has_cam > 0.5f) {\n"
    @"        float3 D = float3(u.cam_dx, u.cam_dy, u.cam_dz);\n"
    @"        float3 U = float3(u.cam_ux, u.cam_uy, u.cam_uz);\n"
    @"        float3 R = float3(u.cam_rx, u.cam_ry, u.cam_rz);\n"
    @"        float3 sd = float3(u.vis_sun_dx, u.vis_sun_dy, u.vis_sun_dz);\n"
    @"        float vz = dot(sd, D);\n"
    @"        facing = smoothstep(0.10f, 0.55f, vz) * (u.vis_sun_above > 0.5f ? 1.0f : 0.0f);\n"
    @"        if (vz > 1e-3f) {\n"
    @"            float2 t = float2((dot(sd, R) / vz - u.l) / max(u.r - u.l, 1e-4f),\n"
    @"                              1.0f - (dot(sd, U) / vz - u.b) / max(u.t - u.b, 1e-4f));\n"
    @"            // Soft clamp plus an edge fade, so turning away from the sun fades the shafts out instead\n"
    @"            // of pinning them to the screen border.\n"
    @"            t = clamp(t, float2(-0.4f), float2(1.4f));\n"
    @"            float2 d = max(-t, t - 1.0f);\n"
    @"            facing *= 1.0f - saturate((max(d.x, d.y) + 0.05f) / 0.45f);\n"
    @"            uv = init ? t : mix(uv, t, 0.5f);\n"
    @"        }\n"
    @"    } else {\n"
    @"        // Fail closed when no verified 3D engine sun is available (main menu, loading screen, or\n"
    @"        // unrecognized executable): never project fake god rays onto random bright clouds.\n"
    @"        facing = 0.0f;\n"
    @"    }\n"
    @"    sun.sun_uv = clamp(uv, float2(-0.4f), float2(1.4f));\n"
    @"    sun.facing = real_sky ? (saturate(facing) * sun.exterior) : 0.0f;\n"
    @"    sun.sky_frac = sky_frac;\n"
    @"}\n"
    @"\n"
    @"// 3c. Quarter-res noise-free geometric cascaded radial blur towards the sun. Three ping-pong passes\n"
    @"// of 8 hardware-bilinear taps each give 512 effective taps for only 24 texture samples per pixel\n"
    @"// (the old single-pass 14-tap IGN-jittered version needed 56 manual reads), and the per-pixel\n"
    @"// jitter that caused the grainy/stippled shafts is gone: every pass walks a smooth geometric\n"
    @"// progression that hardware bilinear filtering resolves exactly.\n"
    @"// gp = { rho step, per-tap decay, facing gate, unused }; one gp per cascade pass.\n"
    @"kernel void fx_godrays_blur(texture2d<float, access::sample> src [[texture(0)]],\n"
    @"                            texture2d<float, access::write> dst [[texture(1)]],\n"
    @"                            device SFXSun &sun [[buffer(0)]],\n"
    @"                            constant SFXU &u [[buffer(1)]],\n"
    @"                            constant float4 &gp [[buffer(2)]],\n"
    @"                            uint2 gid [[thread_position_in_grid]]) {\n"
    @"    uint w = dst.get_width(), h = dst.get_height();\n"
    @"    if (gid.x >= w || gid.y >= h) return;\n"
    @"    // clamp_to_zero (not clamp_to_edge): rays stay full brightness against the top sky border and\n"
    @"    // fade smoothly to zero when sun_uv is slightly off-screen, with no border-clamp streaks.\n"
    @"    constexpr sampler s_gr(filter::linear, address::clamp_to_zero);\n"
    @"    float2 uv = (float2(gid) + 0.5f) * u.quarter_texel;\n"
    @"    float2 delta = uv - sun.sun_uv;\n"
    @"    half3 acc = half3(0.0h);\n"
    @"    float rho = 1.0f;\n"
    @"    half decay = 1.0h;\n"
    @"    for (uint i = 0u; i < 8u; i++) {\n"
    @"        float2 su = sun.sun_uv + delta * rho;\n"
    @"        acc += half3(src.sample(s_gr, su).rgb) * decay;\n"
    @"        rho *= gp.x;\n"
    @"        decay *= half(gp.y);\n"
    @"    }\n"
    @"    half scale = (1.0h / 8.0h) * half(gp.z > 0.5f ? sun.facing : 1.0f);\n"
    @"    dst.write(float4(float3(acc * scale), 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"// 3d. Half-res screen-space contact shadows: a 12-step raymarch towards the sun in view space with a\n"
    @"// tight occlusion window, so a distant silhouette behind the ray can never paint a false dark halo.\n"
    @"// The march is gated by the reconstructed normal: a backlit surface (dot(n, ray) <= 0) receives no\n"
    @"// direct sunlight at all and is skipped outright, so a character can never cast its own head/torso\n"
    @"// shadow onto its already-shadowed face. The origin is pushed out along the normal and the depth\n"
    @"// bias grows with distance and grazing angle, which kills the self-intersection acne that made\n"
    @"// foreheads, noses and brows crawl on curved meshes.\n"
    @"kernel void fx_contact_shadows(texture2d<float, access::read> lin_depth [[texture(0)]],\n"
    @"                               texture2d<float, access::read> mask [[texture(1)]],\n"
    @"                               texture2d<float, access::write> dst [[texture(2)]],\n"
    @"                               texture2d<float, access::read> normals_tex [[texture(3)]],\n"
    @"                               device SFXSun &sun [[buffer(0)]],\n"
    @"                               constant SFXU &u [[buffer(1)]],\n"
    @"                               uint2 gid [[thread_position_in_grid]]) {\n"
    @"    uint w = dst.get_width(), h = dst.get_height();\n"
    @"    if (gid.x >= w || gid.y >= h) return;\n"
    @"    float m = mask.read(gid).r;\n"
    @"    float d0 = lin_depth.read(gid).r;\n"
    @"    if (sfx_mask_sky(m) > 0.5f || sfx_mask_fp(m) > 0.5f || d0 > 45.0f || sun.exterior < 0.05f) {\n"
    @"        dst.write(float4(1.0f, 1.0f, 1.0f, 1.0f), gid);\n"
    @"        return;\n"
    @"    }\n"
    @"    uint2 hi = uint2(w - 1u, h - 1u);\n"
    @"    float2 uv = (float2(gid) + 0.5f) * u.half_texel;\n"
    @"    float3 p0 = sfx_view_pos(uv, d0, u);\n"
    @"    float3 sd = float3(u.sun_dx, u.sun_dy, u.sun_dz);\n"
    @"    float3 R = float3(u.cam_rx, u.cam_ry, u.cam_rz);\n"
    @"    float3 U = float3(u.cam_ux, u.cam_uy, u.cam_uz);\n"
    @"    float3 D = float3(u.cam_dx, u.cam_dy, u.cam_dz);\n"
    @"    float3 ray = float3(dot(sd, R), dot(sd, U), dot(sd, D));\n"
    @"\n"
    @"    // A surface the sun direction leaves is sunlit (ndotl > 0); a backlit face or body is already\n"
    @"    // inside its own shadow, so contacting it again with screen-space depth only adds acne.\n"
    @"    float3 n = kFC_PrecompNormals\n"
    @"        ? normalize(normals_tex.read(gid).xyz * 2.0f - 1.0f)\n"
    @"        : sfx_reconstruct_normal(lin_depth, mask, gid, hi, uv, d0, p0, u);\n"
    @"    float ndotl = dot(n, ray);\n"
    @"    float sun_facing = smoothstep(0.12f, 0.45f, ndotl);\n"
    @"    if (sun_facing <= 0.001f) {\n"
    @"        dst.write(float4(1.0f, 1.0f, 1.0f, 1.0f), gid);\n"
    @"        return;\n"
    @"    }\n"
    @"\n"
    @"    // The contact-shadow family lives within about a metre of the surface; the length grows gently\n"
    @"    // with distance so close props (cobblestones, chicken feet, grass, wheels) get crisp grounding.\n"
    @"    float ray_len = clamp(0.45f + d0 * 0.035f, 0.45f, 1.25f);\n"
    @"    // Start the march off the surface so curvature (foreheads, noses, brows, rounded props) never\n"
    @"    // re-finds its own depth in the first taps.\n"
    @"    float3 p_start = p0 + n * (0.018f + d0 * 0.003f);\n"
    @"    float bias = 0.028f + d0 * 0.0045f + (1.0f - saturate(ndotl)) * 0.020f;\n"
    @"    float far_bias = max(0.42f - bias, 0.10f);\n"
    @"    float ign = fract(52.9829189f * fract(0.06711056f * float(gid.x) + 0.00583715f * float(gid.y)));\n"
    @"    float occ = 0.0f;\n"
    @"    for (uint s = 1u; s <= 12u; s++) {\n"
    @"        float3 ps = p_start + ray * (ray_len * (float(s) - 0.5f + (ign - 0.5f) * 0.7f) / 12.0f);\n"
    @"        if (ps.z <= u.near_z * u.u2m) break;\n"
    @"        float2 suv = sfx_project_uv(ps, u);\n"
    @"        if (suv.x <= 0.0f || suv.x >= 1.0f || suv.y <= 0.0f || suv.y >= 1.0f) break;\n"
    @"        uint2 sp = min(uint2(suv * float2(w, h)), uint2(w - 1u, h - 1u));\n"
    @"        float sm = mask.read(sp).r;\n"
    @"        if (sfx_mask_sky(sm) > 0.5f || sfx_mask_fp(sm) > 0.5f) break;\n"
    @"        float dz = ps.z - lin_depth.read(sp).r;\n"
    @"        if (dz > bias && dz < 0.45f) {\n"
    @"            float fall = 1.0f - (float(s) - 1.0f) / 12.0f;\n"
    @"            occ = max(occ, saturate(1.0f - (dz - bias) / far_bias) * fall);\n"
    @"            break;\n"
    @"        }\n"
    @"    }\n"
    @"    float fade = 1.0f - saturate((d0 - 28.0f) / 17.0f);   // 28 m .. 45 m\n"
    @"    float sh = max(1.0f - occ * sun_facing * u.contact_strength * fade * sun.exterior, 0.60f);\n"
    @"    dst.write(float4(sh, sh, sh, 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"// ---- Phase 4: optional subtle depth of field ---------------------------------------------------\n"
    @"\n"
    @"// 4a. Focus resolve: one thread, 3x3 grid covering the central portrait/dialogue zone (+/-8% X,\n"
    @"// +/-6% Y). Using the near-biased 30th percentile locks cleanly onto an off-centre NPC in dialogue\n"
    @"// or a foreground prop instead of slipping past their shoulder into the distant street.\n"
    @"kernel void fx_dof_focus(texture2d<float, access::read> lin_depth [[texture(0)]],\n"
    @"                         texture2d<float, access::read> mask [[texture(1)]],\n"
    @"                         device SFXDof &dof [[buffer(0)]]) {\n"
    @"    uint w = lin_depth.get_width(), h = lin_depth.get_height();\n"
    @"    if (w == 0u || h == 0u) return;\n"
    @"    uint2 c = uint2(w / 2u, h / 2u);\n"
    @"    uint2 hi = uint2(w - 1u, h - 1u);\n"
    @"    int ox = max(1, int(0.08f * float(w) + 0.5f));\n"
    @"    int oy = max(1, int(0.06f * float(h) + 0.5f));\n"
    @"    float val[9];\n"
    @"    uint n = 0u;\n"
    @"    for (int iy = -1; iy <= 1; iy++) {\n"
    @"        for (int ix = -1; ix <= 1; ix++) {\n"
    @"            uint2 p = uint2(clamp(int2(c) + int2(ix * ox, iy * oy), int2(0), int2(hi)));\n"
    @"            float m = mask.read(p).r;\n"
    @"            if (m > 0.15f) continue; // ignore sky and first-person weapon\n"
    @"            float x = lin_depth.read(p).r;\n"
    @"            if (x <= 0.05f) continue;\n"
    @"            uint j = n;\n"
    @"            while (j > 0u && val[j - 1u] > x) { val[j] = val[j - 1u]; j--; }\n"
    @"            val[j] = x;\n"
    @"            n++;\n"
    @"        }\n"
    @"    }\n"
    @"    // 30th percentile prefers the foreground subject (e.g. NPC in dialogue) over a background gap.\n"
    @"    float target = (n > 0u) ? val[n / 3u] : 250.0f;\n"
    @"    target = clamp(target, 0.8f, 300.0f);\n"
    @"\n"
    @"    bool init = dof.initialized < 0.5f;\n"
    @"    dof.focus_m = init ? target : mix(dof.focus_m, target, 0.12f);\n"
    @"    dof.initialized = 1.0f;\n"
    @"}\n"
    @"\n"
    @"// Optical thin-lens circle of confusion (diopter space: |1/d - 1/focus|), gated by a hyperfocal\n"
    @"// fade. Outdoor landscapes (focus > 26 m) have CoC = 0 so vistas stay 100% razor sharp, while\n"
    @"// close subjects (NPC dialogues, nearby props) receive clear, cinematic background softening.\n"
    @"static inline float sfx_coc(float d, float focus) {\n"
    @"    if (d < 0.05f) return 0.0f;\n"
    @"    float near_gate = 1.0f - smoothstep(14.0f, 26.0f, focus);\n"
    @"    if (near_gate <= 0.001f) return 0.0f;\n"
    @"    float inv_f = 1.0f / max(focus, 0.5f);\n"
    @"    float inv_d = 1.0f / max(d, 0.25f);\n"
    @"    float coc = 0.0f;\n"
    @"    if (d >= focus) {\n"
    @"        float diopter = max(inv_f - inv_d - 0.025f, 0.0f);\n"
    @"        coc = saturate(diopter * 3.4f);\n"
    @"    } else {\n"
    @"        float diopter = max(inv_d - inv_f - 0.14f, 0.0f);\n"
    @"        coc = saturate(diopter * 0.35f) * 0.30f;\n"
    @"    }\n"
    @"    return coc * near_gate * 0.62f;\n"
    @"}\n"
    @"\n"
    @"// 4b. Half-res silky 16-tap Vogel golden-angle disc gather using hardware bilinear sampling on the\n"
    @"// full-res colour copy (eliminating point-sampled pixel-skipping grain). Depth-edge rejection drops\n"
    @"// taps clearly in front of the centre so foreground silhouettes (NPCs, props, hands) stay crisp.\n"
    @"kernel void fx_dof_blur(texture2d<float, access::sample> color_copy [[texture(0)]],\n"
    @"                        texture2d<float, access::read> lin_depth [[texture(1)]],\n"
    @"                        texture2d<float, access::read> mask [[texture(2)]],\n"
    @"                        texture2d<float, access::write> dst [[texture(3)]],\n"
    @"                        device SFXDof &dof [[buffer(0)]],\n"
    @"                        constant SFXU &u [[buffer(1)]],\n"
    @"                        uint2 gid [[thread_position_in_grid]]) {\n"
    @"    uint w = dst.get_width(), h = dst.get_height();\n"
    @"    if (gid.x >= w || gid.y >= h) return;\n"
    @"    uint2 hi = uint2(w - 1u, h - 1u);\n"
    @"    float m0 = mask.read(gid).r;\n"
    @"    float d0 = lin_depth.read(gid).r;\n"
    @"    float coc = sfx_coc(d0, dof.focus_m);\n"
    @"    // First person stays perfectly sharp, and nothing outside the CoC pays for a gather.\n"
    @"    if (sfx_mask_fp(m0) > 0.5f || coc <= 0.001f) {\n"
    @"        dst.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);\n"
    @"        return;\n"
    @"    }\n"
    @"\n"
    @"    float2 uv0 = (float2(gid) + 0.5f) * u.half_texel;\n"
    @"    half3 acc = half3(sfx_ldr_linear(color_copy.sample(sfx_s_lin, uv0).rgb, u));\n"
    @"    half wsum = 1.0h;\n"
    @"    float radius = coc * SFX_DOF_MAX_RADIUS_PX;\n"
    @"    float ign = fract(52.9829189f * fract(0.06711056f * float(gid.x) + 0.00583715f * float(gid.y)));\n"
    @"    const float kGolden = 2.39996323f;\n"
    @"    for (uint i = 0u; i < 16u; i++) {\n"
    @"        float a = kGolden * float(i) + ign * 6.2831853f;\n"
    @"        float r = sqrt((float(i) + 0.5f) / 16.0f);\n"
    @"        float2 off_px = float2(cos(a), sin(a)) * (r * radius);\n"
    @"        float2 suv = clamp(uv0 + off_px * u.half_texel, float2(0.0f), float2(1.0f));\n"
    @"        uint2 sp = min(uint2(suv * float2(w, h)), hi);\n"
    @"        float sm = mask.read(sp).r;\n"
    @"        if (sfx_mask_fp(sm) > 0.5f) continue;\n"
    @"        float sd = lin_depth.read(sp).r;\n"
    @"        float scoc = sfx_coc(sd, dof.focus_m);\n"
    @"        if (sd < d0 * 0.9f - 0.35f && scoc < coc * 0.75f) continue;\n"
    @"        half tw = half(1.0f - r * 0.25f); // gentle Gaussian-like falloff towards disc rim\n"
    @"        acc += half3(sfx_ldr_linear(color_copy.sample(sfx_s_lin, suv).rgb, u)) * tw;\n"
    @"        wsum += tw;\n"
    @"    }\n"
    @"    float3 blurred = float3(acc / max(wsum, 0.0001h));\n"
    @"    float weight = coc * saturate((float(wsum) - 1.0f) / 12.0f) * 0.80f + coc * 0.20f;\n"
    @"    dst.write(float4(blurred, saturate(weight)), gid);\n"
    @"}\n"
    @"\n"
    @"// ---- Fused composite + grading + tone map (single render pass into the scene colour) ----------\n"
    @"\n"
    @"struct SFXVertex {\n"
    @"    float4 pos [[position]];\n"
    @"    float2 uv;\n"
    @"};\n"
    @"\n"
    @"vertex SFXVertex fx_final_vs(uint vid [[vertex_id]]) {\n"
    @"    float2 q = float2(float((vid << 1) & 2u), float(vid & 2u));\n"
    @"    SFXVertex v;\n"
    @"    v.pos = float4(q * 2.0f - 1.0f, 0.0f, 1.0f);\n"
    @"    v.pos.y = -v.pos.y;\n"
    @"    v.uv = q;\n"
    @"    return v;\n"
    @"}\n"
    @"\n"
    @"// Jimenez' multi-bounce AO approximation: a single-bounce AO would over-darken, so the occlusion is\n"
    @"// re-projected through the pixel's own albedo. At ao == 1 the polynomial returns 1.\n"
    @"static inline half3 sfx_ao_multibounce(half3 albedo, half ao) {\n"
    @"    half3 x = half3(ao);\n"
    @"    half3 a = 2.0404h * albedo - 0.3324h;\n"
    @"    half3 b = -4.7951h * albedo + 0.6417h;\n"
    @"    half3 c = 2.7552h * albedo + 0.6903h;\n"
    @"    return max(x, ((x * a + b) * x + c) * x);\n"
    @"}\n"
    @"\n"
    @"// LDR-safe filmic S-curve. Applying raw HDR ACES to an LDR [0..1] image would crush the blacks and\n"
    @"// turn white into ~0.80 grey, so the grading uses an endpoint-exact curve instead:\n"
    @"//   f(x) = x - (s / 2pi) * sin(2pi x),  f(0) = 0, f(1) = 1, f' = 1 - s*cos(2pi x)\n"
    @"// It steepens the midtones and flattens both ends, which is the part of a filmic curve that reads as\n"
    @"// \"graded\", and it is monotonic for s < 1 so nothing inverts.\n"
    @"static inline half3 sfx_scurve(half3 c, half s) {\n"
    @"    half3 x = clamp(c, 0.0h, 1.0h);\n"
    @"    return saturate(x - (s * 0.15915494h) * sin(6.28318531h * x));\n"
    @"}\n"
    @"\n"
    @"// Toe rise: opens up deep shadow detail (dark ELFX interiors, caves, night exteriors) with a term\n"
    @"// that is exactly 0 at black and at white and peaks well below the midtones, so the black level\n"
    @"// stays black and white stays white.\n"
    @"static inline half3 sfx_toe_lift(half3 c, half lift) {\n"
    @"    half3 x = clamp(c, 0.0h, 1.0h);\n"
    @"    half3 one_minus = 1.0h - x;\n"
    @"    return saturate(x + lift * sqrt(max(x, 0.0h)) * one_minus * one_minus * one_minus);\n"
    @"}\n"
    @"\n"
    @"// kFC_Tonemap is a compile-time uint (0 = off, 1 = subtle, 2 = filmic warm), so the untaken grades\n"
    @"// are not merely skipped: they are absent from the shader.\n"
    @"static inline half3 sfx_grading(half3 c) {\n"
    @"    // Gentle highlight soft-expansion for bloom overshoot: keeps 1.0 at 1.0 and bounds the top end.\n"
    @"    half3 over = max(c - 1.0h, 0.0h);\n"
    @"    c = min(c, 1.0h) + over / (1.0h + over * 4.0h);\n"
    @"\n"
    @"    if (kFC_Tonemap == 0u) return saturate(c);\n"
    @"\n"
    @"    const bool rich = (kFC_Tonemap > 1u);\n"
    @"    c = sfx_scurve(c, rich ? 0.28h : 0.17h);\n"
    @"    c = sfx_toe_lift(c, rich ? 0.055h : 0.035h);\n"
    @"\n"
    @"    half lum = dot(c, half3(0.2126h, 0.7152h, 0.0722h));\n"
    @"    c = mix(half3(lum), c, rich ? 1.075h : 1.02h);\n"
    @"    // Subtle Skyrim SE white balance: warm the highlights, leave the shadows neutral.\n"
    @"    half3 warm = rich ? half3(1.035h, 1.0h, 0.952h) : half3(1.012h, 1.0h, 0.988h);\n"
    @"    c *= mix(half3(1.0h), warm, half(0.35f) + half(0.65f) * saturate(lum * 1.6h));\n"
    @"    return clamp(c, 0.0h, 1.0h);\n"
    @"}\n"
    @"\n"
    @"// Debug views are display-space values: on an sRGB target they are converted back to linear so the\n"
    @"// bytes the encoder writes are exactly the requested grey, not its sRGB encoding.\n"
    @"static inline half3 sfx_debug_out(half3 v) {\n"
    @"    return kFC_ColorSRGB ? sfx_srgb_to_linear_h(v) : v;\n"
    @"}\n"
    @"\n"
    @"fragment float4 fx_resolve_ms_fs(SFXVertex in [[stage_in]],\n"
    @"                                 texture2d_ms<float, access::read> src [[texture(0)]]) {\n"
    @"    uint2 p = min(uint2(in.pos.xy), uint2(src.get_width() - 1u, src.get_height() - 1u));\n"
    @"    uint n = src.get_num_samples();\n"
    @"    float4 sum = float4(0.0f);\n"
    @"    for (uint i = 0u; i < n; i++) sum += src.read(p, i);\n"
    @"    return sum / float(max(n, 1u));\n"
    @"}\n"
    @"\n"
    @"static inline half3 sfx_sample_linear(texture2d<float, access::sample> tex, float2 uv) {\n"
    @"    half3 s = half3(tex.sample(sfx_s_lin, uv).rgb);\n"
    @"    return kFC_ColorSRGB ? s : sfx_srgb_to_linear_h(s);\n"
    @"}\n"
    @"\n"
    @"// The fused composite. Every effect is a compile-time Function Constant, so the PSO that actually\n"
    @"// runs on the GPU contains exactly the fetches and math of the enabled effects: no runtime branch,\n"
    @"// no dead texture sample, no wasted bandwidth. Colour, AO, SSCS, god rays, bloom, grading, the sRGB\n"
    @"// transfer and the dither all run in fp16 (Apple GPUs execute fp16 at twice the fp32 rate and the\n"
    @"// output is 8 bits); depth and the interpolated UVs/positions stay fp32 for precision.\n"
    @"fragment float4 fx_final_fs(SFXVertex in [[stage_in]],\n"
    @"                            texture2d<float, access::sample> color [[texture(0)]],\n"
    @"                            texture2d<float, access::sample> ao_tex [[texture(1)]],\n"
    @"                            texture2d<float, access::sample> lin_depth [[texture(2)]],\n"
    @"                            texture2d<float, access::sample> mask_tex [[texture(3)]],\n"
    @"                            texture2d<float, access::sample> bloom [[texture(4)]],\n"
    @"                            texture2d<float, access::sample> gr_tex [[texture(5)]],\n"
    @"                            texture2d<float, access::sample> sscs_tex [[texture(6)]],\n"
    @"                            texture2d<float, access::sample> dof_tex [[texture(7)]],\n"
    @"                            constant SFXU &u [[buffer(0)]],\n"
    @"                            device SFXSun &sun [[buffer(1)]]) {\n"
    @"    // mask / depth are only fetched by the pipeline variants that consume them.\n"
    @"    float m = 0.0f;\n"
    @"    float fp = 0.0f;\n"
    @"    float sky = 0.0f;\n"
    @"    if (kFC_AO || kFC_SSCS || kFC_DoF || kFC_Debug) {\n"
    @"        m = mask_tex.sample(sfx_s_near, in.uv).r;\n"
    @"        fp = sfx_mask_fp(m);\n"
    @"        sky = sfx_mask_sky(m);\n"
    @"    }\n"
    @"    float depth_m = 0.0f;\n"
    @"    if (kFC_AO || kFC_Debug) depth_m = lin_depth.sample(sfx_s_near, in.uv).r;\n"
    @"\n"
    @"    // Debug 3: the Phase 3 buffers on their own, so god rays and contact shadows can be validated\n"
    @"    // in-game without the rest of the composite. Magenta marks a contact-shadowed pixel, the\n"
    @"    // emissive shafts and the crosshair mark where the resolved sun position sits.\n"
    @"    if (kFC_Debug) {\n"
    @"        if (u.debug_mode > 2.5f) {\n"
    @"            half3 vis = half3(0.0h);\n"
    @"            if (kFC_GodRays) vis = half3(gr_tex.sample(sfx_s_lin, in.uv).rgb) * half(u.godray_intensity * 6.0f);\n"
    @"            if (kFC_SSCS) {\n"
    @"                half cs = saturate((1.0h - half(sscs_tex.sample(sfx_s_lin, in.uv).r)) / 0.40h);\n"
    @"                vis += half3(cs * 0.9h, cs * 0.1h, cs * 0.8h);\n"
    @"            }\n"
    @"            float2 d = abs(in.uv - sun.sun_uv);\n"
    @"            if ((d.x < 0.003f && d.y < 0.02f) || (d.y < 0.003f && d.x < 0.02f)) vis = half3(1.0h, 0.9h, 0.1h);\n"
    @"            return float4(float3(sfx_debug_out(saturate(vis))), 1.0f);\n"
    @"        }\n"
    @"\n"
    @"        // Debug views: raw AO, or log-mapped linear depth with the mask highlighted.\n"
    @"        if (u.debug_mode > 1.5f) {\n"
    @"            half t = half(log2(1.0f + max(depth_m, 0.0f)) / log2(1.0f + 105.0f));\n"
    @"            half3 vis = half3(t, t, 1.0h - t);\n"
    @"            if (sky > 0.5f) vis = half3(0.0h, 1.0h, 1.0h);\n"
    @"            if (fp > 0.5f) vis = half3(1.0h, 0.0h, 1.0h);\n"
    @"            return float4(float3(sfx_debug_out(vis)), 1.0f);\n"
    @"        }\n"
    @"        half3 aod = half3(1.0h);\n"
    @"        if (kFC_AO) aod = half3(ao_tex.sample(sfx_s_lin, in.uv).r);\n"
    @"        return float4(float3(sfx_debug_out(aod)), 1.0f);\n"
    @"    }\n"
    @"\n"
    @"    float4 src = color.sample(sfx_s_lin, in.uv);\n"
    @"    half3 col = kFC_ColorSRGB ? half3(src.rgb) : sfx_srgb_to_linear_h(half3(src.rgb));\n"
    @"\n"
    @"    // Phase 4: subtle depth of field, mixed in linear space before bloom and grading so the blur\n"
    @"    // never softens an occlusion term. First person is never blurred: hands and weapon stay razor\n"
    @"    // sharp, and fx_dof_blur already wrote a zero weight for every FP-masked pixel.\n"
    @"    if (kFC_DoF && fp < 0.5f) {\n"
    @"        half4 dof = half4(dof_tex.sample(sfx_s_lin, in.uv));\n"
    @"        col = mix(col, dof.rgb, saturate(dof.a));\n"
    @"    }\n"
    @"\n"
    @"    // Guard against fullscreen fade/whiteout overlays (e.g. Vault 101 birth cutscene flash and blood\n"
    @"    // blotches on white): 5 fixed-UV L1-broadcast probes detect either a solid fullscreen fade quad\n"
    @"    // (near-zero screen-wide sRGB spread — measured in perceptual sRGB, NOT linear, so dark interiors\n"
    @"    // with e.g. sRGB 8/255 vs 39/255 never false-trigger and flicker GTAO) or a whiteout (at least\n"
    @"    // 3 of 4 corners near white).\n"
    @"    half screen_fade = 0.0h;\n"
    @"    if (kFC_AO || kFC_SSCS) {\n"
    @"        half3 s0 = half3(color.sample(sfx_s_lin, float2(0.15f, 0.15f)).rgb);\n"
    @"        half3 s1 = half3(color.sample(sfx_s_lin, float2(0.85f, 0.15f)).rgb);\n"
    @"        half3 s2 = half3(color.sample(sfx_s_lin, float2(0.15f, 0.85f)).rgb);\n"
    @"        half3 s3 = half3(color.sample(sfx_s_lin, float2(0.85f, 0.85f)).rgb);\n"
    @"        half3 s4 = half3(color.sample(sfx_s_lin, float2(0.50f, 0.50f)).rgb);\n"
    @"        half3 q0 = kFC_ColorSRGB ? sfx_linear_to_srgb_h(s0) : s0;\n"
    @"        half3 q1 = kFC_ColorSRGB ? sfx_linear_to_srgb_h(s1) : s1;\n"
    @"        half3 q2 = kFC_ColorSRGB ? sfx_linear_to_srgb_h(s2) : s2;\n"
    @"        half3 q3 = kFC_ColorSRGB ? sfx_linear_to_srgb_h(s3) : s3;\n"
    @"        half3 q4 = kFC_ColorSRGB ? sfx_linear_to_srgb_h(s4) : s4;\n"
    @"        half3 qmin = min(min(min(q0, q1), min(q2, q3)), q4);\n"
    @"        half3 qmax = max(max(max(q0, q1), max(q2, q3)), q4);\n"
    @"        half3 qdiff = qmax - qmin;\n"
    @"        half srgb_spread = max(qdiff.r, max(qdiff.g, qdiff.b));\n"
    @"        half flat_fade = 1.0h - saturate((srgb_spread - 0.008h) / 0.010h);\n"
    @"        half l0 = dot(q0, half3(0.2126h, 0.7152h, 0.0722h));\n"
    @"        half l1 = dot(q1, half3(0.2126h, 0.7152h, 0.0722h));\n"
    @"        half l2 = dot(q2, half3(0.2126h, 0.7152h, 0.0722h));\n"
    @"        half l3 = dot(q3, half3(0.2126h, 0.7152h, 0.0722h));\n"
    @"        half lo01 = min(l0, l1), hi01 = max(l0, l1);\n"
    @"        half lo23 = min(l2, l3), hi23 = max(l2, l3);\n"
    @"        half second_lo = min(max(lo01, lo23), min(hi01, hi23));\n"
    @"        half whiteout = saturate((second_lo - 0.935h) / 0.040h);\n"
    @"        screen_fade = max(flat_fade, whiteout);\n"
    @"    }\n"
    @"\n"
    @"    if (kFC_AO) {\n"
    @"        // Distance and fog fade: full AO up to 35 m, gone by 105 m. Sky and first person get none.\n"
    @"        float fade = saturate((depth_m - u.fade_start) / max(u.fade_end - u.fade_start, 1e-3f));\n"
    @"        half ao = half(ao_tex.sample(sfx_s_lin, in.uv).r);\n"
    @"        ao = mix(ao, 1.0h, half(fade));\n"
    @"        ao = mix(ao, 1.0h, half(max(sky, fp)));\n"
    @"\n"
    @"        // Emissive preservation + fullscreen fade guard: pure white / flashes resist 100% of AO.\n"
    @"        half lum = dot(col, half3(0.2126h, 0.7152h, 0.0722h));\n"
    @"        half emissive = max(saturate((lum - 0.72h) / 0.25h), screen_fade);\n"
    @"        ao = mix(ao, 1.0h, emissive);\n"
    @"        col *= sfx_ao_multibounce(max(col, 0.001h), ao);\n"
    @"    }\n"
    @"\n"
    @"    if (kFC_SSCS) {\n"
    @"        // Contact shadows (SSCS) represent direct sunlight occlusion, so apply them directly after\n"
    @"        // GTAO without lifting them through multi-bounce. Only preserve saturated bright emissives\n"
    @"        // (fire / spells), and surfaces already sitting deep inside the engine shadow map (an NPC\n"
    @"        // under a roof or gatehouse) keep their shading untouched instead of being darkened twice.\n"
    @"        half lum = dot(col, half3(0.2126h, 0.7152h, 0.0722h));\n"
    @"        half sscs = half(sscs_tex.sample(sfx_s_lin, in.uv).r);\n"
    @"        half sat = max(col.r, max(col.g, col.b)) - min(col.r, min(col.g, col.b));\n"
    @"        half fire_guard = saturate((lum - 0.88h) / 0.12h) * saturate((sat - 0.25h) / 0.25h);\n"
    @"        half sunlit_guard = half(smoothstep(0.025f, 0.14f, float(lum)));\n"
    @"        sscs = mix(sscs, 1.0h, max(half(max(sky, fp)), screen_fade));\n"
    @"        col *= mix(1.0h, mix(sscs, 1.0h, fire_guard), sunlit_guard);\n"
    @"    }\n"
    @"\n"
    @"    // God rays are additive light, so they land in linear space right before grading and stay\n"
    @"    // under the tone curve instead of clipping to white.\n"
    @"    if (kFC_GodRays) col += half3(gr_tex.sample(sfx_s_lin, in.uv).rgb) * half(u.godray_intensity);\n"
    @"    if (kFC_Bloom) col += half3(bloom.sample(sfx_s_lin, in.uv).rgb) * half(u.bloom_intensity);\n"
    @"\n"
    @"    col = sfx_grading(col);\n"
    @"\n"
    @"    if (!kFC_ColorSRGB) col = sfx_linear_to_srgb_h(col);\n"
    @"    // 1-LSB triangular dither, applied after the transfer function so it lands in output space.\n"
    @"    half d = sfx_dither(uint2(in.pos.xy)) * (1.0h / 255.0h);\n"
    @"    return float4(float3(saturate(col + d)), src.a);\n"
    @"}\n";

// ---- Cached Metal objects (single submit thread; reset() takes the lock) --------------------------
//
// Two lifetimes, deliberately separate:
//   * device cache (sfx_ensure_device): the MSL library, every compute / render pipeline, the
//     samplers, the 1x1 placeholder textures, the private sun / DoF state buffers and the on-disk
//     MTLBinaryArchive. Built once per id<MTLDevice> and never touched by a resize.
//   * target cache (sfx_ensure_targets): every resolution-dependent intermediate texture. Rebuilt
//     on a resize, and a resize never recompiles a shader or a pipeline.
// The only thing the very first frame does that a later frame does not is clear the two private
// state buffers - and it does that inside the frame's own blit encoder, so building the cache never
// opens a second command buffer and never waits on the GPU.

static pthread_mutex_t sfx_mu = PTHREAD_MUTEX_INITIALIZER;

static id<MTLDevice> sfx_dev;
static int sfx_build_failed;
static int sfx_logged;

static id<MTLLibrary> sfx_lib;
static id<MTLComputePipelineState> sfx_pso_linearize, sfx_pso_linearize_ms, sfx_pso_depth_mip;
static id<MTLComputePipelineState> sfx_pso_normals, sfx_pso_blur_h, sfx_pso_blur_v;
// fx_gtao is specialised on (High, PrecompNormals), so Metal can fully unroll the march and drop the
// inline normal reconstruction when the shared normal buffer is bound.
static id<MTLComputePipelineState> sfx_pso_gtao[4];
static id<MTLComputePipelineState> sfx_pso_prefilter, sfx_pso_down, sfx_pso_up;
static id<MTLComputePipelineState> sfx_pso_gr_mask, sfx_pso_sun_resolve, sfx_pso_gr_blur;
// fx_contact_shadows is specialised on PrecompNormals so the normal reconstruction (and its depth
// taps) can be compiled out when the shared normal buffer is available.
static id<MTLComputePipelineState> sfx_pso_sscs[2];
static id<MTLComputePipelineState> sfx_pso_dof_focus, sfx_pso_dof_blur;
static id<MTLRenderPipelineState> sfx_pso_resolve_ldr, sfx_pso_resolve_srgb;
static id<MTLSamplerState> sfx_samp_near, sfx_samp_lin;

// Lazily specialised fx_final_fs pipelines, keyed by (function-constant mask, sRGB, sample count).
#define SFX_FINAL_CACHE_MAX 64
static struct { uint32_t key; id<MTLRenderPipelineState> pso; } sfx_final_cache[SFX_FINAL_CACHE_MAX];
static int sfx_final_cache_n;

// On-disk MTLBinaryArchive cache: an FNV-1a-64 hash of the shader source plus the device name names
// the file, so a driver / shader change never loads a stale archive. Absent, read-only or hostile
// cache locations fail open: the process just compiles from source, exactly as before.
static id<MTLBinaryArchive> sfx_archive;
static NSURL *sfx_archive_url;
// 1 while sfx_archive was created in memory (nothing loaded from disk yet), so the first persist
// writes it out and thereby permanently records which pipeline *kinds* it holds.
static int sfx_archive_fresh;
// 1 when a pipeline has been added to sfx_archive since the last successful disk write.
static int sfx_archive_dirty;

#define SFX_BLOOM_LEVELS 4
#define SFX_DEPTH_MIPS 4

// Resolution lifetime.
static NSUInteger sfx_w, sfx_h;
static MTLPixelFormat sfx_fmt;
static NSUInteger sfx_depth_levels;
static id<MTLTexture> sfx_color_copy;
static id<MTLTexture> sfx_depth_m, sfx_mask_m;      // half-res linear depth (R32Float) + mask (R8), mip chains
static id<MTLTexture> sfx_depth_mip_views[SFX_DEPTH_MIPS], sfx_mask_mip_views[SFX_DEPTH_MIPS];
static id<MTLTexture> sfx_normals;                  // half-res packed view-space normals (RGB10A2)
static id<MTLTexture> sfx_ao_half, sfx_ao_tmp;      // half-res R8Unorm AO ping-pong
static id<MTLTexture> sfx_bloom[SFX_BLOOM_LEVELS];  // half, quarter, eighth, sixteenth (RG11B10)
static id<MTLTexture> sfx_bloom_up[SFX_BLOOM_LEVELS - 1]; // additive upsample results
static id<MTLTexture> sfx_gr_bright, sfx_gr_out;    // quarter-res god-ray mask / blurred shafts
static id<MTLTexture> sfx_sscs_out, sfx_sscs_tmp;   // half-res contact shadows + own blur scratch
static id<MTLTexture> sfx_dof_out;                  // half-res RGBA16Float blurred colour + CoC weight

// Device lifetime: 1x1 neutral pixels.
static id<MTLTexture> sfx_tex_white, sfx_tex_black, sfx_tex_depth_zero, sfx_tex_mask_zero;
static id<MTLTexture> sfx_tex_dof_zero;   // 1x1 RGBA16Float (0,0,0,0): DoF mixed at weight 0
// 64-byte private buffers for the sun probe and the smoothed sun state. Both are GPU-only: the probe
// is cleared with a blit fill, and fx_sun_resolve is the only writer of the state, so there is no
// readback and therefore no CPU/GPU sync stall anywhere in the god-ray path.
static id<MTLBuffer> sfx_sun_probe_buf, sfx_sun_state_buf;
// 16-byte private buffer holding the smoothed DoF focus distance. Written by fx_dof_focus, read by
// fx_dof_blur, cleared by the first frame's blit encoder: same no-readback, no-allocation rules.
static id<MTLBuffer> sfx_dof_state_buf;
// 0 until the first frame's blit encoder has cleared the two state buffers above.
static int sfx_state_cleared;

static void sfx_release_targets(void) {
    sfx_color_copy = nil;
    sfx_depth_m = sfx_mask_m = nil;
    for (int i = 0; i < SFX_DEPTH_MIPS; i++) {
        sfx_depth_mip_views[i] = nil;
        sfx_mask_mip_views[i] = nil;
    }
    sfx_normals = nil;
    sfx_ao_half = sfx_ao_tmp = nil;
    for (int i = 0; i < SFX_BLOOM_LEVELS; i++) sfx_bloom[i] = nil;
    for (int i = 0; i < SFX_BLOOM_LEVELS - 1; i++) sfx_bloom_up[i] = nil;
    sfx_gr_bright = sfx_gr_out = nil;
    sfx_sscs_out = sfx_sscs_tmp = nil;
    sfx_dof_out = nil;
    sfx_w = sfx_h = 0;
    sfx_fmt = MTLPixelFormatInvalid;
    sfx_depth_levels = 0;
}

static void sfx_release_device(void) {
    sfx_lib = nil;
    sfx_pso_linearize = sfx_pso_linearize_ms = sfx_pso_depth_mip = nil;
    sfx_pso_normals = sfx_pso_blur_h = sfx_pso_blur_v = nil;
    for (int i = 0; i < 4; i++) sfx_pso_gtao[i] = nil;
    sfx_pso_prefilter = sfx_pso_down = sfx_pso_up = nil;
    sfx_pso_gr_mask = sfx_pso_sun_resolve = sfx_pso_gr_blur = nil;
    sfx_pso_sscs[0] = sfx_pso_sscs[1] = nil;
    sfx_pso_dof_focus = sfx_pso_dof_blur = nil;
    sfx_pso_resolve_ldr = sfx_pso_resolve_srgb = nil;
    sfx_samp_near = sfx_samp_lin = nil;
    for (int i = 0; i < sfx_final_cache_n; i++) sfx_final_cache[i].pso = nil;
    sfx_final_cache_n = 0;
    sfx_archive = nil;
    sfx_archive_url = nil;
    sfx_archive_fresh = sfx_archive_dirty = 0;
    sfx_tex_white = sfx_tex_black = sfx_tex_depth_zero = sfx_tex_mask_zero = nil;
    sfx_tex_dof_zero = nil;
    sfx_sun_probe_buf = sfx_sun_state_buf = sfx_dof_state_buf = nil;
    sfx_state_cleared = 0;
    sfx_dev = nil;
    sfx_logged = 0;
}

void fnv_scene_fx_reset(void) {
    pthread_mutex_lock(&sfx_mu);
    sfx_release_targets();
    sfx_release_device();
    sfx_build_failed = 0;
    pthread_mutex_unlock(&sfx_mu);
}

static int sfx_is_srgb(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatBGRA8Unorm_sRGB || fmt == MTLPixelFormatRGBA8Unorm_sRGB;
}

// A 1x1 shared-storage texture with `bytes` per pixel, filled from `fill` (NULL = zeroes).
static id<MTLTexture> sfx_make_1x1(id<MTLDevice> dev, MTLPixelFormat fmt, int bytes, const void *fill) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:1 height:1 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (!tex) return nil;
    uint8_t zeros[4] = {0, 0, 0, 0};
    [tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:(fill ? fill : zeros) bytesPerRow:bytes];
    return tex;
}

static id<MTLTexture> sfx_make_tex_mips(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w, NSUInteger h,
                                        NSUInteger levels, MTLTextureUsage usage) {
    if (!w || !h) return nil;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:w height:h
                                                                               mipmapped:(levels > 1u)];
    if (levels > 1u) td.mipmapLevelCount = levels;
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    return [dev newTextureWithDescriptor:td];
}

static id<MTLTexture> sfx_make_tex(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w, NSUInteger h,
                                   MTLTextureUsage usage) {
    return sfx_make_tex_mips(dev, fmt, w, h, 1u, usage);
}

// ---- Disk-backed binary archive --------------------------------------------------------------

// 64-bit FNV-1a over the shader source and the device name: the archive filename is derived from
// exactly the inputs that invalidate a cached pipeline binary.
static uint64_t sfx_fnv1a(const void *data, size_t len, uint64_t h) {
    const uint8_t *p = (const uint8_t *)data;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)p[i];
        h *= 0x100000001b3ull;
    }
    return h;
}

// Bump when the set of pipelines (not just the shader text) changes, so an old archive is not reused.
static NSString *const kSFXCacheVersion = @"scenefx-cache-2";

static NSURL *sfx_archive_url_for(id<MTLDevice> dev) {
    uint64_t h = 0xcbf29ce484222325ull;
    const char *src = kSFXShaderSource.UTF8String;
    if (src) h = sfx_fnv1a(src, strlen(src), h);
    const char *ver = kSFXCacheVersion.UTF8String;
    if (ver) h = sfx_fnv1a(ver, strlen(ver), h);
    const char *name = dev.name.UTF8String;
    if (name) h = sfx_fnv1a(name, strlen(name), h);
    const char *env = getenv("FNV_SCENEFX_CACHE_DIR");
    NSString *dir = (env && env[0]) ? [NSString stringWithUTF8String:env]
                                    : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/fnv-macos/scenefx"];
    if (!dir || !dir.length) return nil;
    NSString *file = [NSString stringWithFormat:@"scenefx-%016llx.mtlarc", (unsigned long long)h];
    return [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:file]];
}

// Loads the archive for this device, or creates a fresh one. Entirely fail-open: any error leaves
// sfx_archive nil and every pipeline compiles from source as it always did.
static void sfx_archive_open(id<MTLDevice> dev) {
    sfx_archive = nil;
    sfx_archive_url = nil;
    sfx_archive_fresh = sfx_archive_dirty = 0;
    // Binary archives are only populated for the Apple GPU families; ask before paying for them.
    // (Every Mac this build targets reports Apple7 or newer, including Intel Macs via Mac2's alias.)
    if (![dev supportsFamily:MTLGPUFamilyApple7]) return;
    NSURL *url = sfx_archive_url_for(dev);
    if (!url) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:url.URLByDeletingLastPathComponent.path
  withIntermediateDirectories:YES attributes:nil error:NULL];
    MTLBinaryArchiveDescriptor *ad = [MTLBinaryArchiveDescriptor new];
    BOOL fromDisk = [fm fileExistsAtPath:url.path];
    if (fromDisk) ad.url = url;
    NSError *err = nil;
    sfx_archive = [dev newBinaryArchiveWithDescriptor:ad error:&err];
    if (!sfx_archive && fromDisk) {
        // Corrupt, truncated or foreign-architecture archive: start over rather than failing the frame.
        ad.url = nil;
        fromDisk = NO;
        err = nil;
        sfx_archive = [dev newBinaryArchiveWithDescriptor:ad error:&err];
    }
    if (!sfx_archive) return;
    sfx_archive_url = url;
    sfx_archive_fresh = !fromDisk;
}

// Serialises the archive into a sibling temp file and renames it over the cache entry, so a crash
// mid-write can never leave a half-written .mtlarc behind. Returns 1 on success.
//
// The serialiser can also legitimately fail: Metal's binary archiver refuses to pack an archive that
// mixes pipeline kinds in a way it does not support (on this toolchain, "expecting 'fragment' stage
// in pipeline no. N" once a loaded archive that holds compute pipelines is given a render one).
// Passing a NULL NSError there faults inside Metal, so the error out-parameter is always supplied.
static int sfx_archive_write(id<MTLBinaryArchive> arc) {
    if (!arc || !sfx_archive_url) return 0;
    NSString *path = sfx_archive_url.path;
    if (!path.length) return 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *tmp = [path stringByAppendingString:@".tmp"];
    [fm removeItemAtPath:tmp error:NULL];
    NSError *err = nil;
    if (![arc serializeToURL:[NSURL fileURLWithPath:tmp] error:&err]) {
        [fm removeItemAtPath:tmp error:NULL];
        return 0;
    }
    if (rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) != 0) {
        [fm removeItemAtPath:tmp error:NULL];
        return 0;
    }
    return 1;
}

static int sfx_archive_rebuild_from_scratch(void);

// Persists the archive whenever new pipelines have been added, self-healing if a loaded archive
// cannot absorb a newly added pipeline (e.g. Metal's mixed compute/render re-serialisation quirk).
static int sfx_archive_persist(void) {
    if (!sfx_archive || !sfx_archive_url || !sfx_archive_dirty) return 0;
    if (sfx_archive_write(sfx_archive)) {
        sfx_archive_fresh = 0;
        sfx_archive_dirty = 0;
        return 1;
    }
    if (!sfx_archive_fresh && sfx_archive_rebuild_from_scratch()) {
        sfx_archive_fresh = 0;
        sfx_archive_dirty = 0;
        return 1;
    }
    sfx_archive = nil;
    sfx_archive_url = nil;
    sfx_archive_dirty = 0;
    return 0;
}

// Every pipeline the device cache needs, described declaratively so a cache rebuild can replay the
// exact same set (and so the code that adds one to the archive and the code that re-adds it after a
// rebuild can never drift apart).
typedef struct {
    const char *name;
    int kind;               // 0 = plain compute, 1 = fx_gtao, 2 = fx_contact_shadows, 3 = render
    int variant_high;       // fx_gtao only: the High GTAO variant
    int variant_pre;        // fx_gtao / fx_contact_shadows: shared normal buffer variant
    MTLPixelFormat fmt;     // only for render pipelines
    NSUInteger samples;     // only for render pipelines
} SFXPsoSpec;

// Specialised fx_gtao / fx_contact_shadows variants, in the order their function constants are set:
// bit 1 of `variant` is High, bit 0 is PrecompNormals.
static const SFXPsoSpec kSFXCompute[] = {
    { "fx_linearize_depth",       0, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_linearize_depth_ms",    0, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_depth_mip",             0, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_reconstruct_normals",   0, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_gtao",                  1, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_gtao",                  1, 1, 0, MTLPixelFormatInvalid, 0 },
    { "fx_gtao",                  1, 0, 1, MTLPixelFormatInvalid, 0 },
    { "fx_gtao",                  1, 1, 1, MTLPixelFormatInvalid, 0 },
    { "fx_contact_shadows",       2, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_contact_shadows",       2, 0, 1, MTLPixelFormatInvalid, 0 },
    { "fx_gtao_blur_h",           0, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_gtao_blur_v",           0, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_bloom_prefilter",       0, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_bloom_down",            0, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_bloom_up",              0, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_godrays_mask",          0, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_sun_resolve",           0, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_godrays_blur",          0, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_dof_focus",             0, 0, 0, MTLPixelFormatInvalid, 0 },
    { "fx_dof_blur",              0, 0, 0, MTLPixelFormatInvalid, 0 },
};
static const SFXPsoSpec kSFXResolve[] = {
    { "fx_resolve_ms_fs", 3, 0, 0, MTLPixelFormatBGRA8Unorm,      1 },
    { "fx_resolve_ms_fs", 3, 0, 0, MTLPixelFormatBGRA8Unorm_sRGB, 1 },
};

// The destination of the pipeline build below: either the live cache (installing as well as
// archiving) or a throwaway binary archive used to rebuild the on-disk entry from scratch.
typedef struct {
    id<MTLBinaryArchive> archive;   // nil = do not touch any archive
    int install;                    // 1 = also store into the static pipeline slots
    int failures;
} SFXBuildCtx;

static id<MTLFunction> sfx_spec_function(SFXBuildCtx *ctx, id<MTLLibrary> lib, const SFXPsoSpec *spec) {
    MTLFunctionConstantValues *cv = nil;
    if (spec->kind == 1 || spec->kind == 2) {
        cv = [MTLFunctionConstantValues new];
        BOOL high = (spec->kind == 1 && spec->variant_high) ? YES : NO;
        BOOL pre = spec->variant_pre ? YES : NO;
        [cv setConstantValue:&high type:MTLDataTypeBool atIndex:8];
        [cv setConstantValue:&pre type:MTLDataTypeBool atIndex:9];
    }
    NSError *err = nil;
    id<MTLFunction> fn = cv ? [lib newFunctionWithName:@(spec->name) constantValues:cv error:&err]
                            : [lib newFunctionWithName:@(spec->name)];
    if (!fn) {
        fprintf(stderr, "[scene-fx] missing shader %s\n", spec->name);
        ctx->failures++;
    }
    return fn;
}

static id<MTLComputePipelineState> sfx_build_compute(id<MTLDevice> dev, SFXBuildCtx *ctx,
                                                     const SFXPsoSpec *spec) {
    id<MTLFunction> fn = sfx_spec_function(ctx, sfx_lib, spec);
    if (!fn) return nil;
    MTLComputePipelineDescriptor *d = [MTLComputePipelineDescriptor new];
    d.computeFunction = fn;
    if (ctx->archive) d.binaryArchives = @[ctx->archive];
    NSError *err = nil;
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithDescriptor:d
                                                                        options:0 reflection:nil error:&err];
    if (!pso) {
        fprintf(stderr, "[scene-fx] pipeline %s failed: %s\n", spec->name,
                err.localizedDescription.UTF8String);
        ctx->failures++;
        return nil;
    }
    if (ctx->archive) {
        NSError *aerr = nil;
        [ctx->archive addComputePipelineFunctionsWithDescriptor:d error:&aerr];
    }
    return pso;
}

static id<MTLRenderPipelineState> sfx_build_render(id<MTLDevice> dev, SFXBuildCtx *ctx,
                                                   const SFXPsoSpec *spec) {
    id<MTLFunction> vs = [sfx_lib newFunctionWithName:@"fx_final_vs"];
    id<MTLFunction> fs = [sfx_lib newFunctionWithName:@(spec->name)];
    if (!vs || !fs) { ctx->failures++; return nil; }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = vs;
    d.fragmentFunction = fs;
    d.colorAttachments[0].pixelFormat = spec->fmt;
    d.rasterSampleCount = spec->samples ? spec->samples : 1u;
    if (ctx->archive) d.binaryArchives = @[ctx->archive];
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pso) {
        fprintf(stderr, "[scene-fx] resolve pipeline (fmt=%lu) failed: %s\n",
                (unsigned long)spec->fmt, err.localizedDescription.UTF8String);
        ctx->failures++;
        return nil;
    }
    if (ctx->archive) {
        NSError *aerr = nil;
        [ctx->archive addRenderPipelineFunctionsWithDescriptor:d error:&aerr];
    }
    return pso;
}

// Function-constant mask bits, mirroring the indices in the shader: AO 0, Bloom 1, GodRays 2, SSCS 3,
// DoF 4, Tonemap 5-6 (uint), ColorSRGB 7, Debug 8.
#define SFX_FC_AO       (1u << 0)
#define SFX_FC_BLOOM    (1u << 1)
#define SFX_FC_GODRAYS  (1u << 2)
#define SFX_FC_SSCS     (1u << 3)
#define SFX_FC_DOF      (1u << 4)
#define SFX_FC_TONEMAP_SHIFT 5
#define SFX_FC_SRGB     (1u << 7)
#define SFX_FC_DEBUG    (1u << 8)
#define SFX_FC_KEY_MASK 0x1FFu

static MTLRenderPipelineDescriptor *sfx_make_final_desc(uint32_t mask, NSUInteger samples) {
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
    BOOL ao = (mask & SFX_FC_AO) ? YES : NO;
    BOOL bloom = (mask & SFX_FC_BLOOM) ? YES : NO;
    BOOL gr = (mask & SFX_FC_GODRAYS) ? YES : NO;
    BOOL sscs = (mask & SFX_FC_SSCS) ? YES : NO;
    BOOL dof = (mask & SFX_FC_DOF) ? YES : NO;
    BOOL srgb = (mask & SFX_FC_SRGB) ? YES : NO;
    BOOL dbg = (mask & SFX_FC_DEBUG) ? YES : NO;
    uint32_t tonemap = (mask >> SFX_FC_TONEMAP_SHIFT) & 3u;
    [cv setConstantValue:&ao type:MTLDataTypeBool atIndex:0];
    [cv setConstantValue:&bloom type:MTLDataTypeBool atIndex:1];
    [cv setConstantValue:&gr type:MTLDataTypeBool atIndex:2];
    [cv setConstantValue:&sscs type:MTLDataTypeBool atIndex:3];
    [cv setConstantValue:&dof type:MTLDataTypeBool atIndex:4];
    [cv setConstantValue:&tonemap type:MTLDataTypeUInt atIndex:5];
    [cv setConstantValue:&srgb type:MTLDataTypeBool atIndex:6];
    [cv setConstantValue:&dbg type:MTLDataTypeBool atIndex:7];

    NSError *err = nil;
    id<MTLFunction> fn = [sfx_lib newFunctionWithName:@"fx_final_fs" constantValues:cv error:&err];
    if (!fn) {
        fprintf(stderr, "[scene-fx] final fragment specialisation failed: %s\n",
                err.localizedDescription.UTF8String);
        return nil;
    }
    id<MTLFunction> vs = [sfx_lib newFunctionWithName:@"fx_final_vs"];
    if (!vs) return nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = vs;
    d.fragmentFunction = fn;
    d.colorAttachments[0].pixelFormat = srgb ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm;
    d.rasterSampleCount = samples ? samples : 1u;
    return d;
}

static int sfx_archive_rebuild_from_scratch(void) {
    if (!sfx_dev || !sfx_lib || !sfx_archive_url) return 0;
    MTLBinaryArchiveDescriptor *ad = [MTLBinaryArchiveDescriptor new];
    NSError *err = nil;
    id<MTLBinaryArchive> fresh = [sfx_dev newBinaryArchiveWithDescriptor:ad error:&err];
    if (!fresh) return 0;

    SFXBuildCtx ctx = { fresh, 0, 0 };
    for (size_t i = 0; i < sizeof kSFXCompute / sizeof kSFXCompute[0]; i++) {
        id<MTLFunction> fn = sfx_spec_function(&ctx, sfx_lib, &kSFXCompute[i]);
        if (!fn) return 0;
        MTLComputePipelineDescriptor *d = [MTLComputePipelineDescriptor new];
        d.computeFunction = fn;
        NSError *aerr = nil;
        [fresh addComputePipelineFunctionsWithDescriptor:d error:&aerr];
    }
    id<MTLFunction> vs = [sfx_lib newFunctionWithName:@"fx_final_vs"];
    if (!vs) return 0;
    for (size_t i = 0; i < sizeof kSFXResolve / sizeof kSFXResolve[0]; i++) {
        id<MTLFunction> fs = [sfx_lib newFunctionWithName:@(kSFXResolve[i].name)];
        if (!fs) return 0;
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = vs;
        d.fragmentFunction = fs;
        d.colorAttachments[0].pixelFormat = kSFXResolve[i].fmt;
        d.rasterSampleCount = kSFXResolve[i].samples ? kSFXResolve[i].samples : 1u;
        NSError *aerr = nil;
        [fresh addRenderPipelineFunctionsWithDescriptor:d error:&aerr];
    }
    for (int i = 0; i < sfx_final_cache_n; i++) {
        uint32_t k = sfx_final_cache[i].key;
        uint32_t mask = k & SFX_FC_KEY_MASK;
        NSUInteger samples = (k >> 12) & 7u;
        MTLRenderPipelineDescriptor *d = sfx_make_final_desc(mask, samples);
        if (!d) return 0;
        NSError *aerr = nil;
        [fresh addRenderPipelineFunctionsWithDescriptor:d error:&aerr];
    }
    if (!sfx_archive_write(fresh)) return 0;
    sfx_archive = fresh;
    return 1;
}

// Lazily builds (and archives) the specialised fused-composite pipeline for this exact mask. A
// disabled effect is absent from the shader, so its texture fetch and its math cost nothing at all.
static id<MTLRenderPipelineState> sfx_final_pso(id<MTLDevice> dev, uint32_t mask, NSUInteger samples) {
    uint32_t key = (mask & SFX_FC_KEY_MASK) | ((uint32_t)(samples & 7u) << 12);
    for (int i = 0; i < sfx_final_cache_n; i++) {
        if (sfx_final_cache[i].key == key) return sfx_final_cache[i].pso;
    }
    if (sfx_final_cache_n >= SFX_FINAL_CACHE_MAX) return nil;

    MTLRenderPipelineDescriptor *d = sfx_make_final_desc(mask, samples);
    if (!d) return nil;
    if (sfx_archive) d.binaryArchives = @[sfx_archive];
    NSError *perr = nil;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:d error:&perr];
    if (!pso) {
        fprintf(stderr, "[scene-fx] final pipeline (mask=0x%x ms=%lu) failed: %s\n", mask,
                (unsigned long)samples, perr.localizedDescription.UTF8String);
        return nil;
    }
    sfx_final_cache[sfx_final_cache_n].key = key;
    sfx_final_cache[sfx_final_cache_n].pso = pso;
    sfx_final_cache_n++;
    if (sfx_archive) {
        NSError *aerr = nil;
        [sfx_archive addRenderPipelineFunctionsWithDescriptor:d error:&aerr];
        sfx_archive_dirty = 1;
        sfx_archive_persist();
    }
    return pso;
}

// Builds (or rebuilds) the device-lifetime objects. Caller holds sfx_mu.
static int sfx_ensure_device(id<MTLDevice> dev) {
    if (sfx_dev == dev && sfx_lib) return 1;
    sfx_release_targets();
    sfx_release_device();
    if (sfx_build_failed) return 0;
    sfx_dev = dev;

    NSError *err = nil;
    sfx_lib = [dev newLibraryWithSource:kSFXShaderSource options:nil error:&err];
    if (!sfx_lib) {
        fprintf(stderr, "[scene-fx] shader compile failed: %s\n", err.localizedDescription.UTF8String);
        sfx_build_failed = 1;
        sfx_release_device();
        return 0;
    }
    sfx_archive_open(dev);

    SFXBuildCtx ctx = { sfx_archive, 1, 0 };
    __strong id<MTLComputePipelineState> *slots[] = {
        &sfx_pso_linearize,
        &sfx_pso_linearize_ms,
        &sfx_pso_depth_mip,
        &sfx_pso_normals,
        &sfx_pso_gtao[0],
        &sfx_pso_gtao[2],
        &sfx_pso_gtao[1],
        &sfx_pso_gtao[3],
        &sfx_pso_sscs[0],
        &sfx_pso_sscs[1],
        &sfx_pso_blur_h,
        &sfx_pso_blur_v,
        &sfx_pso_prefilter,
        &sfx_pso_down,
        &sfx_pso_up,
        &sfx_pso_gr_mask,
        &sfx_pso_sun_resolve,
        &sfx_pso_gr_blur,
        &sfx_pso_dof_focus,
        &sfx_pso_dof_blur,
    };
    _Static_assert(sizeof slots / sizeof slots[0] == sizeof kSFXCompute / sizeof kSFXCompute[0],
                   "kSFXCompute and slots must stay in sync");
    for (size_t i = 0; i < sizeof kSFXCompute / sizeof kSFXCompute[0]; i++) {
        *slots[i] = sfx_build_compute(dev, &ctx, &kSFXCompute[i]);
        if (!*slots[i]) { sfx_build_failed = 1; sfx_release_targets(); sfx_release_device(); return 0; }
    }

    // Both scene-colour formats are pre-built so a format change never falls back to a slow path.
    sfx_pso_resolve_ldr = sfx_build_render(dev, &ctx, &kSFXResolve[0]);
    sfx_pso_resolve_srgb = sfx_build_render(dev, &ctx, &kSFXResolve[1]);
    if (!sfx_pso_resolve_ldr || !sfx_pso_resolve_srgb) {
        sfx_build_failed = 1;
        sfx_release_targets();
        sfx_release_device();
        return 0;
    }

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
    sd.mipFilter = MTLSamplerMipFilterNotMipmapped;
    sfx_samp_near = [dev newSamplerStateWithDescriptor:sd];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    sfx_samp_lin = [dev newSamplerStateWithDescriptor:sd];
    if (!sfx_samp_near || !sfx_samp_lin) {
        sfx_build_failed = 1;
        sfx_release_targets();
        sfx_release_device();
        return 0;
    }

    uint8_t white = 255, zero = 0;
    sfx_tex_white = sfx_make_1x1(dev, MTLPixelFormatR8Unorm, 1, &white);
    sfx_tex_black = sfx_make_1x1(dev, MTLPixelFormatRG11B10Float, 4, NULL);
    sfx_tex_depth_zero = sfx_make_1x1(dev, MTLPixelFormatR32Float, 4, NULL);
    sfx_tex_mask_zero = sfx_make_1x1(dev, MTLPixelFormatR8Unorm, 1, &zero);
    // 8 bytes of zeroes: RGBA16Float at weight 0, so the fused pass mixes nothing when DoF is off.
    sfx_tex_dof_zero = sfx_make_1x1(dev, MTLPixelFormatRGBA16Float, 8, NULL);
    if (!sfx_tex_white || !sfx_tex_black || !sfx_tex_depth_zero || !sfx_tex_mask_zero ||
        !sfx_tex_dof_zero) {
        sfx_build_failed = 1;
        sfx_release_targets();
        sfx_release_device();
        return 0;
    }

    // Private, GPU-only state. They are cleared by the first frame's blit encoder (never by a
    // throwaway command buffer followed by waitUntilCompleted), so building the cache has no GPU
    // stall at all.
    sfx_sun_probe_buf = [dev newBufferWithLength:SFX_SUN_PROBE_BYTES options:MTLResourceStorageModePrivate];
    sfx_sun_state_buf = [dev newBufferWithLength:SFX_SUN_STATE_BYTES options:MTLResourceStorageModePrivate];
    sfx_dof_state_buf = [dev newBufferWithLength:SFX_DOF_STATE_BYTES options:MTLResourceStorageModePrivate];
    if (!sfx_sun_probe_buf || !sfx_sun_state_buf || !sfx_dof_state_buf) {
        sfx_build_failed = 1;
        sfx_release_targets();
        sfx_release_device();
        return 0;
    }
    sfx_state_cleared = 0;
    // A brand-new archive is written immediately; one loaded from disk is only rewritten when a
    // lazily specialised fused pipeline is added.
    if (sfx_archive && sfx_archive_fresh) sfx_archive_dirty = 1;
    sfx_archive_persist();
    return 1;
}

// Builds (or rebuilds) only the resolution-dependent targets. Caller holds sfx_mu.
static int sfx_ensure_targets(id<MTLDevice> dev, NSUInteger w, NSUInteger h, MTLPixelFormat fmt,
                              NSUInteger samples) {
    (void)samples;
    if (sfx_w == w && sfx_h == h && sfx_fmt == fmt &&
        sfx_color_copy && sfx_depth_m && sfx_mask_m && sfx_normals && sfx_sscs_tmp && sfx_bloom[0] &&
        sfx_bloom_up[0]) {
        return 1;
    }
    sfx_release_targets();
    sfx_w = w;
    sfx_h = h;
    sfx_fmt = fmt;

    // Every intermediate is compute-written and then sampled by the fused pass. The scene colour
    // texture itself is only ever a blit source and a render target: it never enters this path.
    const MTLTextureUsage fx_usage =
        MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    NSUInteger hw = w / 2u, hh = h / 2u;
    // RenderTarget | ShaderRead allows hardware MSAA resolve into sfx_color_copy (for both linear
    // and sRGB formats) when the pre-HUD backbuffer is multisampled (e.g. Skyrim MSAA 2x/4x).
    sfx_color_copy = sfx_make_tex(dev, fmt, w, h, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    // Depth in meters: R32Float, never half. The far plane is 200000 units (~2857 m) and fp16 would
    // overflow into inf, which poisons every derivative the AO uses. The mip chain is the GTAO
    // far-tap pyramid: each level is a 2x2 discontinuity-preserving gather of the level above.
    NSUInteger levels = 1;
    while (levels < SFX_DEPTH_MIPS && (hw >> levels) > 0u && (hh >> levels) > 0u) levels++;
    sfx_depth_m = sfx_make_tex_mips(dev, MTLPixelFormatR32Float, hw, hh, levels,
                                    fx_usage | MTLTextureUsagePixelFormatView);
    sfx_mask_m = sfx_make_tex_mips(dev, MTLPixelFormatR8Unorm, hw, hh, levels,
                                   fx_usage | MTLTextureUsagePixelFormatView);
    sfx_depth_levels = levels;
    if (sfx_depth_m && sfx_mask_m) {
        for (NSUInteger i = 0; i < levels && i < SFX_DEPTH_MIPS; i++) {
            // Per-level views so fx_linearize_depth and fx_depth_mip can write one level each
            // through a plain texture2d<..., access::write>.
            sfx_depth_mip_views[i] = [sfx_depth_m newTextureViewWithPixelFormat:MTLPixelFormatR32Float
                                                                    textureType:MTLTextureType2D
                                                                         levels:NSMakeRange(i, 1)
                                                                         slices:NSMakeRange(0, 1)];
            sfx_mask_mip_views[i] = [sfx_mask_m newTextureViewWithPixelFormat:MTLPixelFormatR8Unorm
                                                                  textureType:MTLTextureType2D
                                                                       levels:NSMakeRange(i, 1)
                                                                       slices:NSMakeRange(0, 1)];
        }
    }
    // Shared view-space normals (GTAO + contact shadows feeding on one reconstruction).
    sfx_normals = sfx_make_tex(dev, MTLPixelFormatRGB10A2Unorm, hw, hh,
                               MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    sfx_ao_half = sfx_make_tex(dev, MTLPixelFormatR8Unorm, hw, hh, fx_usage);
    sfx_ao_tmp = sfx_make_tex(dev, MTLPixelFormatR8Unorm, hw, hh, fx_usage);
    sfx_sscs_out = sfx_make_tex(dev, MTLPixelFormatR8Unorm, hw, hh, fx_usage);
    // Its own scratch, so the GTAO and SSCS bilateral blurs can run concurrently instead of
    // serialising on one shared temp.
    sfx_sscs_tmp = sfx_make_tex(dev, MTLPixelFormatR8Unorm, hw, hh, fx_usage);
    // Half-res RGBA16Float: linear colour in rgb and the CoC blend weight in alpha. Half res is plenty
    // for a subtle background blur and keeps the 16-tap gather cheap.
    sfx_dof_out = sfx_make_tex(dev, MTLPixelFormatRGBA16Float, hw, hh, fx_usage);
    // God rays run at quarter resolution: the shafts are a wide, low-frequency signal, and half res
    // would cost four times as much for no visible gain. RGBA16Float (not RG11B10Float) so hardware
    // bilinear filtering is guaranteed on every Mac GPU: the 3-pass geometric cascaded blur relies on
    // it to turn 8 taps per pass into 512 effective taps.
    NSUInteger qw = w / 4u, qh = h / 4u;
    sfx_gr_bright = sfx_make_tex(dev, MTLPixelFormatRGBA16Float, qw, qh, fx_usage);
    sfx_gr_out = sfx_make_tex(dev, MTLPixelFormatRGBA16Float, qw, qh, fx_usage);

    NSUInteger bw = hw, bh = hh;
    for (int i = 0; i < SFX_BLOOM_LEVELS; i++) {
        if (bw < 2u || bh < 2u) {
            sfx_build_failed = 1;
            sfx_release_targets();
            return 0;
        }
        sfx_bloom[i] = sfx_make_tex(dev, MTLPixelFormatRG11B10Float, bw, bh, fx_usage);
        if (i < SFX_BLOOM_LEVELS - 1) {
            sfx_bloom_up[i] = sfx_make_tex(dev, MTLPixelFormatRG11B10Float, bw, bh, fx_usage);
            bw /= 2u;
            bh /= 2u;
        }
    }
    if (!sfx_color_copy || !sfx_depth_m || !sfx_mask_m || !sfx_depth_mip_views[0] ||
        !sfx_mask_mip_views[0] || !sfx_normals || !sfx_ao_half || !sfx_ao_tmp || !sfx_sscs_out ||
        !sfx_sscs_tmp || !sfx_dof_out || !sfx_gr_bright || !sfx_gr_out || !sfx_bloom[0] ||
        !sfx_bloom_up[0]) {
        sfx_build_failed = 1;
        sfx_release_targets();
        return 0;
    }
    if (!sfx_logged) {
        sfx_logged = 1;
        fprintf(stderr, "[scene-fx] ready %lux%lu (%s, GTAO @ %lux%lu x%lu mips, god rays @ %lux%lu, "
                        "DoF @ %lux%lu, archive %s)\n",
                (unsigned long)w, (unsigned long)h, sfx_is_srgb(fmt) ? "sRGB" : "linear",
                (unsigned long)hw, (unsigned long)hh, (unsigned long)levels,
                (unsigned long)qw, (unsigned long)qh, (unsigned long)hw, (unsigned long)hh,
                sfx_archive ? "ready" : "off");
    }
    return 1;
}

static inline NSUInteger sfx_dim(NSUInteger v) { return v ? v : 1u; }

// ---- Frame encoding ------------------------------------------------------------------------------

// One compute pass inside the caller's already-open encoder: no per-pass encoder creation.
static void sfx_pass(id<MTLComputeCommandEncoder> ce, id<MTLComputePipelineState> pso,
                     NSUInteger w, NSUInteger h, void (^bind)(id<MTLComputeCommandEncoder>)) {
    if (!pso || !ce) return;
    [ce setComputePipelineState:pso];
    bind(ce);
    NSUInteger tg = 16u;
    [ce dispatchThreadgroups:MTLSizeMake((w + tg - 1u) / tg, (h + tg - 1u) / tg, 1)
        threadsPerThreadgroup:MTLSizeMake(tg, tg, 1)];
}

void fnv_mtld3d_scene_hook(void *device_p, void *cb_p,
                           void *scene_color_p, void *scene_depth_p, void *fp_depth_p,
                           const Mtld3dSceneHookInfo *info, void *userdata) {
    (void)userdata;
    if (!device_p || !cb_p || !scene_color_p || !info) return;
    if (info->width < 64u || info->height < 64u) return;

    @autoreleasepool {
        id<MTLDevice> dev = (__bridge id<MTLDevice>)device_p;
        id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)cb_p;
        id<MTLTexture> color = (__bridge id<MTLTexture>)scene_color_p;
        id<MTLTexture> depth = scene_depth_p ? (__bridge id<MTLTexture>)scene_depth_p : nil;
        id<MTLTexture> fpdepth = fp_depth_p ? (__bridge id<MTLTexture>)fp_depth_p : nil;
        if (color.sampleCount < 1u) return;
        NSUInteger w = color.width, h = color.height;
        if (w < 64u || h < 64u) return;
        if (color.pixelFormat != MTLPixelFormatBGRA8Unorm &&
            color.pixelFormat != MTLPixelFormatBGRA8Unorm_sRGB) return;

        FNVSceneFXConfig cfg;
        fnv_graphics_get_scene_fx(&cfg);
        uint32_t bloom_on = cfg.bloom ? 1u : 0u;
        uint32_t depth_ok = (depth != nil) ? 1u : 0u;
        // GTAO needs the world depth; without it the fused pass still runs for bloom and grading.
        // Debug 1 (pure AO) forces the AO buffer even when the effect itself is off, so the view is
        // usable on its own via FNV_SCENE_FX_DEBUG=1.
        uint32_t ao_on = ((cfg.gtao > 0 || cfg.debug_mode == 1) && depth_ok) ? 1u : 0u;
        // Debug 2 is the linear depth + mask view, which also needs the depth pass.
        uint32_t debug_depth = (cfg.debug_mode == 2 && depth_ok) ? 2u : 0u;
        // Debug 3 visualises the Phase 3 buffers, so it forces both passes on (like debug 1 forces
        // GTAO) and the view stays usable with every effect toggled off.
        uint32_t debug_fx = (cfg.debug_mode == 3 && depth_ok) ? 3u : 0u;

        // A stale or zeroed camera frustum is treated as "no camera" by both the projection setup and
        // the sun-dependent effects below, so validate it once.
        int cam_ok = 0;
        if (info->has_camera) {
            const float *f = info->cam_frustum;
            cam_ok = (f[1] > f[0] && f[2] > f[3] && f[4] > 0.0f && f[5] > f[4]) ? 1 : 0;
        }

        // Sun-dependent effects: both god rays and screen-space contact shadows require a real
        // engine sun direction above the horizon (Sky -> Sun -> NiDirectionalLight, all 4 games)
        // and a valid camera basis so shafts only project from the actual sun disc.
        MacBethSunState sun;
        int has_sun = sfx_sun_get(&sun);
        uint32_t godrays_on = ((cfg.godrays > 0 || debug_fx) && depth_ok) ? 1u : 0u;
        uint32_t sscs_on = ((cfg.contact_shadows > 0 || debug_fx) && has_sun && sun.above_horizon &&
                            cam_ok && depth_ok) ? 1u : 0u;
        // Phase 4: the optional subtle depth of field needs the linear depth and the FP / sky mask, so it
        // never runs on a frame that carried no depth. With cfg.dof == 0 both DoF passes are skipped
        // entirely and the fused pass binds the 1x1 zero-alpha texture, so the cost stays exactly zero.
        uint32_t dof_on = (cfg.dof > 0 && depth_ok) ? 1u : 0u;
        // GitHub Issue #13: with every toggle at 0 this returns before touching the device, so the
        // bridge's "hook not registered" state is matched by a truly zero-work function body.
        if (!ao_on && !bloom_on && !cfg.tonemap && !debug_depth && !debug_fx && !godrays_on && !sscs_on &&
            !dof_on)
            return;

        uint32_t gr_wanted = (godrays_on || sscs_on || debug_fx) ? 1u : 0u;
        // The shared normal buffer pays for itself exactly when both normals consumers are on.
        uint32_t precomp_normals = (ao_on && sscs_on) ? 1u : 0u;

        pthread_mutex_lock(&sfx_mu);
        if (!sfx_ensure_device(dev) || !sfx_ensure_targets(dev, w, h, color.pixelFormat, color.sampleCount)) {
            pthread_mutex_unlock(&sfx_mu);
            return;
        }

        SFXUniforms u;
        memset(&u, 0, sizeof u);
        u.half_texel[0] = 2.0f / (float)w;
        u.half_texel[1] = 2.0f / (float)h;
        u.quarter_texel[0] = 4.0f / (float)w;
        u.quarter_texel[1] = 4.0f / (float)h;
        float vy = tanf(0.5f * SFX_FALLBACK_FOV_Y_DEG * 3.14159265358979323846f / 180.0f);
        u.l = -vy, u.r = vy, u.t = vy, u.b = -vy;
        u.near_z = SFX_FALLBACK_NEAR;
        u.far_z = SFX_FALLBACK_FAR;
        u.has_cam = 0;
        if (cam_ok) {
            const float *f = info->cam_frustum;
            u.l = f[0]; u.r = f[1]; u.t = f[2]; u.b = f[3];
            u.near_z = f[4]; u.far_z = f[5];
            u.has_cam = 1;
        }
        if (!u.has_cam) {
            // No camera: the 75 deg fallback is vertical, so the horizontal extent has to follow the
            // frame aspect ratio. Using vy for both squashed the projection on any non-square frame,
            // which tilted the reconstructed view-space positions used by AO and contact shadows.
            float vx = vy * ((float)w / (float)h);
            u.l = -vx; u.r = vx; u.t = vy; u.b = -vy;
        } else {
            u.cam_dx = info->cam_basis[0];
            u.cam_dy = info->cam_basis[1];
            u.cam_dz = info->cam_basis[2];
            u.cam_ux = info->cam_basis[3];
            u.cam_uy = info->cam_basis[4];
            u.cam_uz = info->cam_basis[5];
            u.cam_rx = info->cam_basis[6];
            u.cam_ry = info->cam_basis[7];
            u.cam_rz = info->cam_basis[8];
        }
        u.has_sun = has_sun ? 1.0f : 0.0f;
        u.sun_above = (has_sun && sun.above_horizon) ? 1.0f : 0.0f;
        u.vis_sun_above = (has_sun && sun.vis_above_horizon) ? 1.0f : 0.0f;
        if (has_sun) {
            u.sun_dx = sun.dir[0];
            u.sun_dy = sun.dir[1];
            u.sun_dz = sun.dir[2];
            float vlen2 = sun.vis_dir[0] * sun.vis_dir[0] +
                          sun.vis_dir[1] * sun.vis_dir[1] +
                          sun.vis_dir[2] * sun.vis_dir[2];
            if (vlen2 > 0.25f) {
                u.vis_sun_dx = sun.vis_dir[0];
                u.vis_sun_dy = sun.vis_dir[1];
                u.vis_sun_dz = sun.vis_dir[2];
            } else {
                // Backward-compatible fallback if only sun.dir / sun.above_horizon were populated.
                u.vis_sun_dx = sun.dir[0];
                u.vis_sun_dy = sun.dir[1];
                u.vis_sun_dz = sun.dir[2];
                u.vis_sun_above = u.sun_above;
            }
        }
        u.godrays_on = (float)godrays_on;
        u.contact_on = (float)sscs_on;
        u.godray_intensity = SFX_GODRAY_INTENSITY;
        u.contact_strength = SFX_CONTACT_STRENGTH;
        u.qw = (float)sfx_dim(sfx_gr_out.width);
        u.qh = (float)sfx_dim(sfx_gr_out.height);
        u.ff = u.far_z / (u.far_z - u.near_z);
        u.near_half_k = (u.near_z / u.far_z) * 0.5f;
        u.u2m = 1.0f / SFX_UNITS_PER_METER;
        u.radius = SFX_AO_RADIUS_M;
        // Scale screen-space max radius with display height so 4K/5K keeps the same world-space
        // AO footprint as 1200p instead of clamping prematurely at 16-21 m.
        float res_scale = fmaxf((float)h / 1200.0f, 0.75f);
        u.ao_max_px = fminf(SFX_AO_MAX_PIXELS * res_scale, 160.0f);
        u.intensity = cfg.gtao >= 2 ? 1.55f : 1.25f;
        u.dirs = cfg.gtao >= 2 ? 3u : 2u;
        u.steps = cfg.gtao >= 2 ? 6u : 5u;
        // Half-res pixels per meter at unit view depth, from the vertical frustum extent.
        u.proj_scale = (float)(h / 2u) / (u.t - u.b);
        if (!(u.proj_scale > 0.0f) || !isfinite(u.proj_scale)) u.proj_scale = (float)(h / 2u) / (2.0f * vy);
        u.bloom_intensity = 0.30f;
        u.bloom_threshold = SFX_BLOOM_THRESHOLD;
        u.bloom_knee = SFX_BLOOM_KNEE;
        u.tonemap_mode = (float)cfg.tonemap;
        // Debug 1 needs GTAO to have produced an AO buffer; without world depth it degrades to off so
        // the frame is not silently replaced by a constant white image.
        if (cfg.debug_mode == 1) u.debug_mode = (float)(ao_on ? 1u : 0u);
        else if (cfg.debug_mode == 2) u.debug_mode = (float)debug_depth;
        else if (cfg.debug_mode == 3) u.debug_mode = (float)(debug_fx ? 3u : 0u);
        u.fade_start = SFX_AO_FADE_START;
        u.fade_end = SFX_AO_FADE_END;
        int depth_is_ms = (depth && depth.sampleCount > 1) ? 1 : 0;
        int fp_compat = (fpdepth && depth && fpdepth.sampleCount == depth.sampleCount) ? 1 : 0;
        u.has_fp = fp_compat ? 1u : 0u;
        u.depth_ok = depth ? 1u : 0u;
        u.color_srgb = sfx_is_srgb(color.pixelFormat) ? 1u : 0u;
        u.dof_on = (float)dof_on;

        // One-time diagnostic line (and periodic when FNV_SCENE_SUN_DEBUG=1) so camera/depth/sun
        // state can be verified immediately from stderr without guessing.
        static uint32_t sfx_diag_frames = 0;
        sfx_diag_frames++;
        if (sfx_diag_frames == 1u ||
            (sfx_diag_frames % 300u == 0u && getenv("FNV_SCENE_SUN_DEBUG") && getenv("FNV_SCENE_SUN_DEBUG")[0] != '0')) {
            fprintf(stderr,
                    "[scene-fx] frame=%u %lux%lu(ms=%lu) cam=%u near=%.1f far=%.0f depth=%lux%lu(ms=%lu) fp=%u "
                    "sun=%u(above=%u dir=%.2f,%.2f,%.2f vis=%.2f,%.2f,%.2f vab=%u) gtao=%d bloom=%d tm=%d gr=%d sscs=%d dof=%d\n",
                    sfx_diag_frames, (unsigned long)w, (unsigned long)h, (unsigned long)color.sampleCount,
                    u.has_cam, u.near_z, u.far_z,
                    (unsigned long)(depth ? depth.width : 0), (unsigned long)(depth ? depth.height : 0),
                    (unsigned long)(depth ? depth.sampleCount : 0),
                    u.has_fp, (unsigned)has_sun, (unsigned)(has_sun ? sun.above_horizon : 0),
                    u.sun_dx, u.sun_dy, u.sun_dz,
                    u.vis_sun_dx, u.vis_sun_dy, u.vis_sun_dz, (unsigned)(u.vis_sun_above > 0.5f),
                    cfg.gtao, cfg.bloom, cfg.tonemap, cfg.godrays, cfg.contact_shadows, cfg.dof);
        }

        NSUInteger hw = sfx_depth_m.width, hh = sfx_depth_m.height;
        int need_depth = (depth && (ao_on || bloom_on || debug_depth || debug_fx || godrays_on || sscs_on ||
                                    dof_on)) ? 1 : 0;
        // The very first frame after a (re)build still has to clear the two private state buffers;
        // that happens in this frame's own blit encoder, so no extra command buffer or GPU wait.
        int need_state_clear = !sfx_state_cleared;

        // 0. Initial blit step, all in ONE encoder: the private colour copy plus (on the first frame)
        //    the state-buffer clears. For MSAA the colour copy comes from a fullscreen resolve draw
        //    instead (an empty Load + StoreAndMultisampleResolve pass can be elided by Apple Silicon
        //    TBDR drivers, leaving sfx_color_copy on an earlier frame across cell loads).
        if (color.sampleCount > 1u) {
            if (color.usage & MTLTextureUsageShaderRead) {
                MTLRenderPassDescriptor *res = [MTLRenderPassDescriptor renderPassDescriptor];
                res.colorAttachments[0].texture = sfx_color_copy;
                res.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                res.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:res];
                if (!re) { pthread_mutex_unlock(&sfx_mu); return; }
                [re setRenderPipelineState:sfx_is_srgb(color.pixelFormat) ? sfx_pso_resolve_srgb : sfx_pso_resolve_ldr];
                [re setFragmentTexture:color atIndex:0];
                [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [re endEncoding];
            } else {
                MTLRenderPassDescriptor *res = [MTLRenderPassDescriptor renderPassDescriptor];
                res.colorAttachments[0].texture = color;
                res.colorAttachments[0].resolveTexture = sfx_color_copy;
                res.colorAttachments[0].loadAction = MTLLoadActionLoad;
                res.colorAttachments[0].storeAction = MTLStoreActionStoreAndMultisampleResolve;
                id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:res];
                if (!re) { pthread_mutex_unlock(&sfx_mu); return; }
                [re endEncoding];
            }
            if (gr_wanted || need_state_clear) {
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                if (!blit) { pthread_mutex_unlock(&sfx_mu); return; }
                if (gr_wanted) [blit fillBuffer:sfx_sun_probe_buf range:NSMakeRange(0, SFX_SUN_PROBE_BYTES) value:0];
                if (need_state_clear) {
                    [blit fillBuffer:sfx_sun_state_buf range:NSMakeRange(0, SFX_SUN_STATE_BYTES) value:0];
                    [blit fillBuffer:sfx_dof_state_buf range:NSMakeRange(0, SFX_DOF_STATE_BYTES) value:0];
                    sfx_state_cleared = 1;
                }
                [blit endEncoding];
            }
        } else {
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            if (!blit) { pthread_mutex_unlock(&sfx_mu); return; }
            [blit copyFromTexture:color sourceSlice:0 sourceLevel:0
                      sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                        toTexture:sfx_color_copy destinationSlice:0 destinationLevel:0
                  destinationOrigin:MTLOriginMake(0, 0, 0)];
            if (gr_wanted) [blit fillBuffer:sfx_sun_probe_buf range:NSMakeRange(0, SFX_SUN_PROBE_BYTES) value:0];
            if (need_state_clear) {
                [blit fillBuffer:sfx_sun_state_buf range:NSMakeRange(0, SFX_SUN_STATE_BYTES) value:0];
                [blit fillBuffer:sfx_dof_state_buf range:NSMakeRange(0, SFX_DOF_STATE_BYTES) value:0];
                sfx_state_cleared = 1;
            }
            [blit endEncoding];
        }

        // 1. ONE concurrent compute encoder carries every active pass. Waves are separated by
        //    targeted memoryBarrierWithResources calls, so independent passes (bloom down, depth mips,
        //    GTAO and SSCS blurs, ...) overlap on the GPU instead of serialising.
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
        if (!ce) { pthread_mutex_unlock(&sfx_mu); return; }

        id<MTLResource> bar[10];
        int barc = 0;
#define SFX_BAR(r) do { id<MTLResource> _r = (id<MTLResource>)(r); if (_r && barc < 10) bar[barc++] = _r; } while (0)
#define SFX_FLUSH() do { if (barc) [ce memoryBarrierWithResources:bar count:(NSUInteger)barc]; barc = 0; } while (0)

        // Wave 0: linear depth + mask into mip 0 (always level 0 views: fx_linearize_depth owns them).
        if (need_depth) {
            id<MTLComputePipelineState> lin_pso = depth_is_ms ? sfx_pso_linearize_ms : sfx_pso_linearize;
            // When fp_depth is absent, bind `depth` itself as a type-matching placeholder (never
            // sampled because u.has_fp == 0) so Metal never sees a 2D colour texture bound to depth2d.
            id<MTLTexture> fp_bind = fp_compat ? fpdepth : depth;
            id<MTLTexture> d0 = sfx_depth_mip_views[0], m0 = sfx_mask_mip_views[0];
            sfx_pass(ce, lin_pso, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:depth atIndex:0];
                [e setTexture:fp_bind atIndex:1];
                [e setTexture:d0 atIndex:2];
                [e setTexture:m0 atIndex:3];
                [e setBytes:&u length:sizeof u atIndex:0];
            });
            SFX_BAR(sfx_depth_m);
            SFX_BAR(sfx_mask_m);
            SFX_FLUSH();
        }

        id<MTLComputePipelineState> gtao_pso = sfx_pso_gtao[((cfg.gtao >= 2) ? 2 : 0) | (precomp_normals ? 1 : 0)];

        // Wave 1: every independent consumer of mip 0 depth / mask / colour copy.
        if (ao_on && sfx_depth_levels > 1u) {
            sfx_pass(ce, sfx_pso_depth_mip, hw >> 1u, hh >> 1u, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_depth_mip_views[0] atIndex:0];
                [e setTexture:sfx_mask_mip_views[0] atIndex:1];
                [e setTexture:sfx_depth_mip_views[1] atIndex:2];
                [e setTexture:sfx_mask_mip_views[1] atIndex:3];
            });
            SFX_BAR(sfx_depth_m);
            SFX_BAR(sfx_mask_m);
        }
        if (precomp_normals) {
            sfx_pass(ce, sfx_pso_normals, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_depth_m atIndex:0];
                [e setTexture:sfx_mask_m atIndex:1];
                [e setTexture:sfx_normals atIndex:2];
                [e setBytes:&u length:sizeof u atIndex:0];
            });
            SFX_BAR(sfx_normals);
        }
        if (bloom_on) {
            sfx_pass(ce, sfx_pso_prefilter, sfx_dim(sfx_bloom[0].width), sfx_dim(sfx_bloom[0].height),
                     ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_color_copy atIndex:0];
                [e setTexture:need_depth ? sfx_mask_m : sfx_tex_mask_zero atIndex:1];
                [e setTexture:sfx_bloom[0] atIndex:2];
                [e setBytes:&u length:sizeof u atIndex:0];
            });
            SFX_BAR(sfx_bloom[0]);
        }
        if (gr_wanted) {
            sfx_pass(ce, sfx_pso_gr_mask, sfx_dim(sfx_gr_bright.width), sfx_dim(sfx_gr_bright.height),
                     ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_color_copy atIndex:0];
                [e setTexture:sfx_mask_m atIndex:1];
                [e setTexture:sfx_gr_bright atIndex:2];
                [e setBuffer:sfx_sun_probe_buf offset:0 atIndex:0];
                [e setBytes:&u length:sizeof u atIndex:1];
            });
            SFX_BAR(sfx_gr_bright);
            SFX_BAR(sfx_sun_probe_buf);
        }
        if (dof_on) {
            sfx_pass(ce, sfx_pso_dof_focus, 1u, 1u, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_depth_m atIndex:0];
                [e setTexture:sfx_mask_m atIndex:1];
                [e setBuffer:sfx_dof_state_buf offset:0 atIndex:0];
            });
            SFX_BAR(sfx_dof_state_buf);
        }
        SFX_FLUSH();

        // Wave 2: depth mip 1->2, bloom down 0->1, sun resolve, DoF gather.
        if (ao_on && sfx_depth_levels > 2u) {
            sfx_pass(ce, sfx_pso_depth_mip, hw >> 2u, hh >> 2u, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_depth_mip_views[1] atIndex:0];
                [e setTexture:sfx_mask_mip_views[1] atIndex:1];
                [e setTexture:sfx_depth_mip_views[2] atIndex:2];
                [e setTexture:sfx_mask_mip_views[2] atIndex:3];
            });
            SFX_BAR(sfx_depth_m);
            SFX_BAR(sfx_mask_m);
        }
        if (bloom_on) {
            sfx_pass(ce, sfx_pso_down, sfx_dim(sfx_bloom[1].width), sfx_dim(sfx_bloom[1].height),
                     ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_bloom[0] atIndex:0];
                [e setTexture:sfx_bloom[1] atIndex:1];
            });
            SFX_BAR(sfx_bloom[1]);
        }
        if (gr_wanted) {
            sfx_pass(ce, sfx_pso_sun_resolve, 1u, 1u, ^(id<MTLComputeCommandEncoder> e) {
                [e setBuffer:sfx_sun_state_buf offset:0 atIndex:0];
                [e setBuffer:sfx_sun_probe_buf offset:0 atIndex:1];
                [e setBytes:&u length:sizeof u atIndex:2];
            });
            SFX_BAR(sfx_sun_state_buf);
        }
        if (dof_on) {
            sfx_pass(ce, sfx_pso_dof_blur, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_color_copy atIndex:0];
                [e setTexture:sfx_depth_m atIndex:1];
                [e setTexture:sfx_mask_m atIndex:2];
                [e setTexture:sfx_dof_out atIndex:3];
                [e setBuffer:sfx_dof_state_buf offset:0 atIndex:0];
                [e setBytes:&u length:sizeof u atIndex:1];
            });
            SFX_BAR(sfx_dof_out);
        }
        SFX_FLUSH();

        // Wave 3: depth mip 2->3, bloom down 1->2, god-ray blur pass 0, contact shadows.
        if (ao_on && sfx_depth_levels > 3u) {
            sfx_pass(ce, sfx_pso_depth_mip, hw >> 3u, hh >> 3u, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_depth_mip_views[2] atIndex:0];
                [e setTexture:sfx_mask_mip_views[2] atIndex:1];
                [e setTexture:sfx_depth_mip_views[3] atIndex:2];
                [e setTexture:sfx_mask_mip_views[3] atIndex:3];
            });
            SFX_BAR(sfx_depth_m);
            SFX_BAR(sfx_mask_m);
        }
        if (bloom_on) {
            sfx_pass(ce, sfx_pso_down, sfx_dim(sfx_bloom[2].width), sfx_dim(sfx_bloom[2].height),
                     ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_bloom[1] atIndex:0];
                [e setTexture:sfx_bloom[2] atIndex:1];
            });
            SFX_BAR(sfx_bloom[2]);
        }
        // Three cascaded 8-tap bilinear radial-blur passes (8^3 = 512 effective taps) that ping-pong
        // between the two quarter-res textures, so the cascade needs zero extra textures. Each pass
        // carries its own geometric step and per-tap decay: the three steps multiply into one wide
        // radial extent (the innermost composite tap lands at ~0.93 of the way from uv to the sun) and
        // the three decays multiply into the same smooth exponential falloff, with no jitter.
        static const float sfx_gr_gp[3][4] = {
            { 0.9955125f, 0.9976511f, 0.0f, 0.0f },   // sfx_gr_bright -> sfx_gr_out
            { 0.9646616f, 0.9813650f, 0.0f, 0.0f },   // sfx_gr_out    -> sfx_gr_bright
            { 0.7498942f, 0.8602892f, 1.0f, 0.0f },   // sfx_gr_bright -> sfx_gr_out (facing gate)
        };
        if (godrays_on || debug_fx) {
            sfx_pass(ce, sfx_pso_gr_blur, sfx_dim(sfx_gr_out.width), sfx_dim(sfx_gr_out.height),
                     ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_gr_bright atIndex:0];
                [e setTexture:sfx_gr_out atIndex:1];
                [e setBuffer:sfx_sun_state_buf offset:0 atIndex:0];
                [e setBytes:&u length:sizeof u atIndex:1];
                [e setBytes:&sfx_gr_gp[0] length:sizeof(float) * 4 atIndex:2];
            });
            SFX_BAR(sfx_gr_out);
        }
        if (sscs_on) {
            sfx_pass(ce, sfx_pso_sscs[precomp_normals ? 1 : 0], hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_depth_m atIndex:0];
                [e setTexture:sfx_mask_m atIndex:1];
                [e setTexture:sfx_sscs_out atIndex:2];
                // Texture slot 3 must always be valid even when the shader is specialised to
                // reconstruct the normal inline: bind the shared buffer as a harmless placeholder.
                [e setTexture:precomp_normals ? sfx_normals : sfx_tex_white atIndex:3];
                [e setBuffer:sfx_sun_state_buf offset:0 atIndex:0];
                [e setBytes:&u length:sizeof u atIndex:1];
            });
            SFX_BAR(sfx_sscs_out);
        }
        SFX_FLUSH();

        // Wave 4: GTAO, bloom down 2->3, god-ray blur pass 1, SSCS horizontal blur.
        if (ao_on) {
            sfx_pass(ce, gtao_pso, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_depth_m atIndex:0];
                [e setTexture:sfx_mask_m atIndex:1];
                [e setTexture:sfx_ao_half atIndex:2];
                [e setTexture:precomp_normals ? sfx_normals : sfx_tex_white atIndex:3];
                [e setBytes:&u length:sizeof u atIndex:0];
            });
            SFX_BAR(sfx_ao_half);
        }
        if (bloom_on) {
            sfx_pass(ce, sfx_pso_down, sfx_dim(sfx_bloom[3].width), sfx_dim(sfx_bloom[3].height),
                     ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_bloom[2] atIndex:0];
                [e setTexture:sfx_bloom[3] atIndex:1];
            });
            SFX_BAR(sfx_bloom[3]);
        }
        if (godrays_on || debug_fx) {
            sfx_pass(ce, sfx_pso_gr_blur, sfx_dim(sfx_gr_bright.width), sfx_dim(sfx_gr_bright.height),
                     ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_gr_out atIndex:0];
                [e setTexture:sfx_gr_bright atIndex:1];
                [e setBuffer:sfx_sun_state_buf offset:0 atIndex:0];
                [e setBytes:&u length:sizeof u atIndex:1];
                [e setBytes:&sfx_gr_gp[1] length:sizeof(float) * 4 atIndex:2];
            });
            SFX_BAR(sfx_gr_bright);
        }
        if (sscs_on) {
            sfx_pass(ce, sfx_pso_blur_h, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_sscs_out atIndex:0];
                [e setTexture:sfx_depth_m atIndex:1];
                [e setTexture:sfx_mask_m atIndex:2];
                [e setTexture:sfx_sscs_tmp atIndex:3];
            });
            SFX_BAR(sfx_sscs_tmp);
        }
        SFX_FLUSH();

        // Wave 5: GTAO horizontal blur, bloom up 2, god-ray blur pass 2, SSCS vertical blur. The
        // GTAO and SSCS blurs use different scratch textures, so these two really do overlap.
        if (ao_on) {
            sfx_pass(ce, sfx_pso_blur_h, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_ao_half atIndex:0];
                [e setTexture:sfx_depth_m atIndex:1];
                [e setTexture:sfx_mask_m atIndex:2];
                [e setTexture:sfx_ao_tmp atIndex:3];
            });
            SFX_BAR(sfx_ao_tmp);
        }
        if (bloom_on) {
            sfx_pass(ce, sfx_pso_up, sfx_dim(sfx_bloom_up[2].width), sfx_dim(sfx_bloom_up[2].height),
                     ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_bloom[3] atIndex:0];
                [e setTexture:sfx_bloom[2] atIndex:1];
                [e setTexture:sfx_bloom_up[2] atIndex:2];
            });
            SFX_BAR(sfx_bloom_up[2]);
        }
        if (godrays_on || debug_fx) {
            sfx_pass(ce, sfx_pso_gr_blur, sfx_dim(sfx_gr_out.width), sfx_dim(sfx_gr_out.height),
                     ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_gr_bright atIndex:0];
                [e setTexture:sfx_gr_out atIndex:1];
                [e setBuffer:sfx_sun_state_buf offset:0 atIndex:0];
                [e setBytes:&u length:sizeof u atIndex:1];
                [e setBytes:&sfx_gr_gp[2] length:sizeof(float) * 4 atIndex:2];
            });
            SFX_BAR(sfx_gr_out);
        }
        if (sscs_on) {
            sfx_pass(ce, sfx_pso_blur_v, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_sscs_tmp atIndex:0];
                [e setTexture:sfx_depth_m atIndex:1];
                [e setTexture:sfx_mask_m atIndex:2];
                [e setTexture:sfx_sscs_out atIndex:3];
            });
            SFX_BAR(sfx_sscs_out);
        }
        SFX_FLUSH();

        // Wave 6: GTAO vertical blur, bloom up 1.
        if (ao_on) {
            sfx_pass(ce, sfx_pso_blur_v, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_ao_tmp atIndex:0];
                [e setTexture:sfx_depth_m atIndex:1];
                [e setTexture:sfx_mask_m atIndex:2];
                [e setTexture:sfx_ao_half atIndex:3];
            });
            SFX_BAR(sfx_ao_half);
        }
        if (bloom_on) {
            sfx_pass(ce, sfx_pso_up, sfx_dim(sfx_bloom_up[1].width), sfx_dim(sfx_bloom_up[1].height),
                     ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_bloom_up[2] atIndex:0];
                [e setTexture:sfx_bloom[1] atIndex:1];
                [e setTexture:sfx_bloom_up[1] atIndex:2];
            });
            SFX_BAR(sfx_bloom_up[1]);
        }
        SFX_FLUSH();

        // Wave 7: bloom up 0 (the fused pass reads this one).
        if (bloom_on) {
            sfx_pass(ce, sfx_pso_up, sfx_dim(sfx_bloom_up[0].width), sfx_dim(sfx_bloom_up[0].height),
                     ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_bloom_up[1] atIndex:0];
                [e setTexture:sfx_bloom[0] atIndex:1];
                [e setTexture:sfx_bloom_up[0] atIndex:2];
            });
            SFX_BAR(sfx_bloom_up[0]);
        }
        SFX_FLUSH();
#undef SFX_BAR
#undef SFX_FLUSH
        [ce endEncoding];

        // A pass that did not run leaves its texture private and uninitialised, so the fused pass binds
        // the 1x1 neutral pixel instead: white for the multiplicative contact shadows, zero-alpha for
        // DoF, black for the additive god rays and bloom.
        id<MTLTexture> lineared = need_depth ? sfx_depth_m : sfx_tex_depth_zero;
        id<MTLTexture> masked = need_depth ? sfx_mask_m : sfx_tex_mask_zero;
        id<MTLTexture> ao = ao_on ? sfx_ao_half : sfx_tex_white;
        id<MTLTexture> bloom_out = bloom_on ? sfx_bloom_up[0] : sfx_tex_black;
        id<MTLTexture> gr_in = (godrays_on || debug_fx) ? sfx_gr_out : sfx_tex_black;
        id<MTLTexture> sscs_out = sscs_on ? sfx_sscs_out : sfx_tex_white;
        id<MTLTexture> dof_out = dof_on ? sfx_dof_out : sfx_tex_dof_zero;

        // Only the effects that actually ran are compiled into this pipeline variant.
        int eff_debug = (int)u.debug_mode;
        uint32_t mask = 0;
        if (ao_on && eff_debug == 0) mask |= SFX_FC_AO;
        if (bloom_on && eff_debug == 0) mask |= SFX_FC_BLOOM;
        if (godrays_on && eff_debug == 0) mask |= SFX_FC_GODRAYS;
        if (sscs_on && eff_debug == 0) mask |= SFX_FC_SSCS;
        if (dof_on && eff_debug == 0) mask |= SFX_FC_DOF;
        // Debug 1 shows raw AO, so the AO buffer has to stay readable even with the composite off.
        if (ao_on && eff_debug == 1) mask |= SFX_FC_AO;
        if (godrays_on && eff_debug == 3) mask |= SFX_FC_GODRAYS;
        if (sscs_on && eff_debug == 3) mask |= SFX_FC_SSCS;
        mask |= ((uint32_t)cfg.tonemap & 3u) << SFX_FC_TONEMAP_SHIFT;
        if (sfx_is_srgb(color.pixelFormat)) mask |= SFX_FC_SRGB;
        if (eff_debug) mask |= SFX_FC_DEBUG;

        id<MTLRenderPipelineState> final_pso = sfx_final_pso(dev, mask, color.sampleCount);
        if (final_pso) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = color;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
            if (e) {
                [e setRenderPipelineState:final_pso];
                [e setFragmentTexture:sfx_color_copy atIndex:0];
                [e setFragmentTexture:ao atIndex:1];
                [e setFragmentTexture:lineared atIndex:2];
                [e setFragmentTexture:masked atIndex:3];
                [e setFragmentTexture:bloom_out atIndex:4];
                [e setFragmentTexture:gr_in atIndex:5];
                [e setFragmentTexture:sscs_out atIndex:6];
                [e setFragmentTexture:dof_out atIndex:7];
                [e setFragmentSamplerState:sfx_samp_near atIndex:0];
                [e setFragmentSamplerState:sfx_samp_lin atIndex:1];
                [e setFragmentBytes:&u length:sizeof u atIndex:0];
                [e setFragmentBuffer:sfx_sun_state_buf offset:0 atIndex:1];
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [e endEncoding];
            }
        }
        pthread_mutex_unlock(&sfx_mu);
    }
}
