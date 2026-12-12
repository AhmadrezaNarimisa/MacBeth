// Native Metal SceneFX for the pre-HUD scene hook: half-resolution GTAO with a first-person / sky
// mask, an LDR-safe 4-level pyramidal bloom, and LDR-safe filmic grading + tone mapping.
//
// Order of operations, per frame (all inside mtld3d's pre-HUD scene hook, before the HUD is drawn):
//   0. blit scene_color_tex -> private colour copy  (the scene colour is RenderTarget|ShaderRead
//      only: it can never be a compute write target, so every compute pass reads private textures)
//   1. fx_linearize_depth   -> R32Float meters (half res) + R8Unorm sky/FP mask
//   2. fx_gtao              -> R8Unorm half res, then fx_gtao_blur_h / fx_gtao_blur_v
//   3. fx_bloom_prefilter + fx_bloom_down x3 + fx_bloom_up x3 (RG11B10Float pyramid)
//   3a. fx_godrays_mask     -> quarter res 2x2-AA bright-sky pixels + a threadgroup-atomic sun probe
//   3b. fx_sun_resolve      -> 1 thread: sky coverage, exterior fade, projected/fallback sun UV
//   3c. fx_godrays_blur     -> quarter res noise-free 3-pass geometric cascaded radial blur (512 taps)
//   3d. fx_contact_shadows  -> half res R8 short screen-space raymarch along the sun direction
//   4a. fx_dof_focus        -> 1 thread: 5-tap masked focus resolve + EMA into a 16-byte private buffer
//   4b. fx_dof_blur         -> half res RGBA16Float: 8-tap golden-angle disc gather, alpha = CoC weight
//   5. one fused fullscreen render pass back into scene_color_tex: DoF mix (linear, FP-masked pixel
//      untouched), AO + contact shadows with distance fade, Jimenez multi-bounce, emissive
//      preservation, god-ray add, bloom add, grading + tone map, sRGB encode, dither.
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
// Per-frame allocations: none. The library, pipelines, samplers and every intermediate texture are
// built once per (device, width, height, colour format) and rebuilt only when one of those changes.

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
// nor a per-frame allocation. The buffer is zeroed with the rest of the cache, so the first frame snaps
// the focus instead of easing in from a stale value.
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
#define SFX_AO_MAX_PIXELS 64.0f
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
    @"// Subtle 1-LSB triangular dither: two interleaved-gradient-noise taps give a triangular PDF, which\n"
    @"// keeps 8-bit LDR output from banding on the graded sky and fog gradients without visible grain.\n"
    @"static inline float sfx_dither(uint2 p) {\n"
    @"    float a = fract(52.9829189f * fract(0.06711056f * float(p.x) + 0.00583715f * float(p.y)));\n"
    @"    float b = fract(52.9829189f * fract(0.06711056f * float(p.x + 17.0f) + 0.00583715f * float(p.y + 29.0f)));\n"
    @"    return a + b - 1.0f;\n"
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
    @"// Screen-space GTAO at half resolution, built on the shared normal reconstruction above.\n"
    @"kernel void fx_gtao(texture2d<float, access::read> lin_depth [[texture(0)]],\n"
    @"                    texture2d<float, access::read> mask [[texture(1)]],\n"
    @"                    texture2d<float, access::write> out_ao [[texture(2)]],\n"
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
    @"    float3 n = sfx_reconstruct_normal(lin_depth, mask, gid, hi, uv, d0, p0, u);\n"
    @"\n"
    @"    half occ = 0.0h;\n"
    @"    float ign = fract(52.9829189f * fract(0.06711056f * float(gid.x) + 0.00583715f * float(gid.y)));\n"
    @"    float ign2 = fract(52.9829189f * fract(0.06711056f * float(gid.x + 11u) + 0.00583715f * float(gid.y + 19u)));\n"
    @"    float radius_px = clamp(u.radius / max(d0, 0.25f) * u.proj_scale, 3.0f, u.ao_max_px);\n"
    @"    float inv_steps = 1.0f / float(u.steps);\n"
    @"    half inv_r2 = half(1.0f / max(u.radius * u.radius * 1.15f, 1e-3f));\n"
    @"    half bias = half(0.12f + min(d0 * 0.002f, 0.08f));\n"
    @"    half inv_bias = half(1.0f / max(1.0f - float(bias), 0.1f));\n"
    @"    // True dual-horizon slice GTAO: each slice spans [0, pi) and marches both +dir and -dir.\n"
    @"    // Integrating both opposing horizons catches 90-degree corners, furniture undersides and\n"
    @"    // mug/table contacts strongly without darkening open flat walls or freestanding props.\n"
    @"    for (uint d = 0u; d < 3u; d++) {\n"
    @"        if (d >= u.dirs) break;\n"
    @"        float ang = 3.14159265359f * (float(d) + ign) / float(u.dirs);\n"
    @"        float2 dir = float2(cos(ang), sin(ang));\n"
    @"        half slice_occ = 0.0h;\n"
    @"        for (int side = -1; side <= 1; side += 2) {\n"
    @"            float2 sdir = dir * float(side);\n"
    @"            half best = 0.0h;\n"
    @"            for (uint s = 1u; s <= 6u; s++) {\n"
    @"                if (s > u.steps) break;\n"
    @"                float frac = (float(s) - 0.5f + (ign2 - 0.5f) * 0.4f) * inv_steps;\n"
    @"                // Blended linear+quadratic distribution covers both close contacts and mid-radius\n"
    @"                // without leaving wide gaps that make narrow props (e.g. trash cans) pop.\n"
    @"                float dist_px = max(1.0f, radius_px * frac * (0.35f + 0.65f * frac));\n"
    @"                float2 suv = uv + sdir * dist_px * u.half_texel;\n"
    @"                float2 st = clamp(suv * float2(w, h), float2(0.0f), float2(w, h) - 1.0f);\n"
    @"                uint2 sp = uint2(st);\n"
    @"                if (mask.read(sp).r > 0.15f) continue;\n"
    @"                float3 delta = sfx_view_pos((float2(sp) + 0.5f) * u.half_texel, lin_depth.read(sp).r, u) - p0;\n"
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
    @"                half thin = half(1.0f - smoothstep(u.radius * 0.45f, u.radius * 1.05f, fg_jump));\n"
    @"                best = max(best, (cos_a - bias) * inv_bias * falloff * thin);\n"
    @"            }\n"
    @"            slice_occ += best;\n"
    @"        }\n"
    @"        occ += slice_occ * 0.5h;\n"
    @"    }\n"
    @"    float ao = pow(saturate(1.0f - float(occ / half(u.dirs)) * u.intensity), 1.35f);\n"
    @"    out_ao.write(float4(ao, ao, ao, 1.0f), gid);\n"
    @"}\n"
    @"\n"
    @"// Separable edge-aware bilateral blur: a neighbour only contributes when its relative depth and its\n"
    @"// sky / first-person bit match the centre, which keeps grass and foliage from dissolving.\n"
    @"static inline float sfx_blur_axis(texture2d<float, access::read> lin_depth,\n"
    @"                                  texture2d<float, access::read> mask,\n"
    @"                                  texture2d<float, access::read> ao_in,\n"
    @"                                  uint2 gid, uint2 step, uint2 hi, float m0, float d0) {\n"
    @"    bool centre_protected = m0 > 0.15f;\n"
    @"    float sum = ao_in.read(gid).r;\n"
    @"    float wsum = 1.0f;\n"
    @"    for (int dir = -1; dir <= 1; dir += 2) {\n"
    @"        for (uint k = 1u; k <= 4u; k++) {\n"
    @"            int2 p = int2(gid) + int2(step) * (dir * int(k));\n"
    @"            if (p.x < 0 || p.y < 0 || p.x > int(hi.x) || p.y > int(hi.y)) continue;\n"
    @"            uint2 pu = uint2(p);\n"
    @"            if ((mask.read(pu).r > 0.15f) != centre_protected) continue;\n"
    @"            float d1 = lin_depth.read(pu).r;\n"
    @"            float rel = abs(d0 - d1) / max(d0, 0.75f);\n"
    @"            float spatial = exp2(-float(k * k) / 9.0f);\n"
    @"            float w = spatial / (1.0f + rel * 28.0f);\n"
    @"            sum += ao_in.read(pu).r * w;\n"
    @"            wsum += w;\n"
    @"        }\n"
    @"    }\n"
    @"    return sum / wsum;\n"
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
    @"    float3 acc = float3(0.0f);\n"
    @"    float wacc = 0.0f;\n"
    @"    for (uint y = 0u; y < 2u; y++) {\n"
    @"        for (uint x = 0u; x < 2u; x++) {\n"
    @"            uint2 p = min(base + uint2(x * 2u, y * 2u), uint2(sw - 2u, sh - 2u));\n"
    @"            float3 c = sfx_ldr_linear(color.read(p).rgb, u);\n"
    @"            c += sfx_ldr_linear(color.read(min(p + uint2(1u, 0u), uint2(sw - 1u, sh - 1u))).rgb, u);\n"
    @"            c += sfx_ldr_linear(color.read(min(p + uint2(0u, 1u), uint2(sw - 1u, sh - 1u))).rgb, u);\n"
    @"            c += sfx_ldr_linear(color.read(min(p + uint2(1u, 1u), uint2(sw - 1u, sh - 1u))).rgb, u);\n"
    @"            c *= 0.25f;\n"
    @"            float w = 1.0f / (1.0f + dot(c, float3(0.2126f, 0.7152f, 0.0722f)));\n"
    @"            acc += c * w;\n"
    @"            wacc += w;\n"
    @"        }\n"
    @"    }\n"
    @"    float3 c = acc / max(wacc, 1e-4f);\n"
    @"    // Gentle saturation boost so a warm torch reads as fire instead of grey haze.\n"
    @"    float lum = dot(c, float3(0.2126f, 0.7152f, 0.0722f));\n"
    @"    c = max(mix(float3(lum), c, 1.35f), 0.0f);\n"
    @"\n"
    @"    // Sky attenuation: midday snow on the skyline should not glow, but keep reading the depth only\n"
    @"    // when the frame actually carried one.\n"
    @"    float skyw = 1.0f;\n"
    @"    if (u.depth_ok != 0u) {\n"
    @"        uint mw = mask.get_width(), mh = mask.get_height();\n"
    @"        float m = mask.read(min(gid, uint2(mw - 1u, mh - 1u))).r;\n"
    @"        skyw = sfx_mask_sky(m) > 0.5f ? 0.35f : 1.0f;\n"
    @"    }\n"
    @"\n"
    @"    float br = max(c.r, max(c.g, c.b));\n"
    @"    float knee = u.bloom_threshold * u.bloom_knee;\n"
    @"    float rq = clamp(br - u.bloom_threshold + knee, 0.0f, 2.0f * knee);\n"
    @"    rq = rq * rq / (4.0f * knee + 1e-5f);\n"
    @"    float contrib = max(rq, br - u.bloom_threshold) / max(br, 1e-5f);\n"
    @"    out_tex.write(float4(c * contrib * skyw, 1.0f), gid);\n"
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
    @"    float3 a = src.read(uint2(clamp(c + int2(-2, -2), int2(0), hi))).rgb;\n"
    @"    float3 b = src.read(uint2(clamp(c + int2(0, -2), int2(0), hi))).rgb;\n"
    @"    float3 d = src.read(uint2(clamp(c + int2(2, -2), int2(0), hi))).rgb;\n"
    @"    float3 e = src.read(uint2(clamp(c + int2(-1, -1), int2(0), hi))).rgb;\n"
    @"    float3 f = src.read(uint2(clamp(c + int2(1, -1), int2(0), hi))).rgb;\n"
    @"    float3 g = src.read(uint2(clamp(c + int2(-2, 0), int2(0), hi))).rgb;\n"
    @"    float3 h = src.read(uint2(clamp(c + int2(0, 0), int2(0), hi))).rgb;\n"
    @"    float3 i = src.read(uint2(clamp(c + int2(2, 0), int2(0), hi))).rgb;\n"
    @"    float3 j = src.read(uint2(clamp(c + int2(-1, 1), int2(0), hi))).rgb;\n"
    @"    float3 k = src.read(uint2(clamp(c + int2(1, 1), int2(0), hi))).rgb;\n"
    @"    float3 l = src.read(uint2(clamp(c + int2(-2, 2), int2(0), hi))).rgb;\n"
    @"    float3 m = src.read(uint2(clamp(c + int2(0, 2), int2(0), hi))).rgb;\n"
    @"    float3 n = src.read(uint2(clamp(c + int2(2, 2), int2(0), hi))).rgb;\n"
    @"    float3 o = (e + f + j + k) * 0.125f;\n"
    @"    float3 p = (a + b + g + h) * 0.03125f;\n"
    @"    float3 q = (b + d + h + i) * 0.03125f;\n"
    @"    float3 r = (g + h + l + m) * 0.03125f;\n"
    @"    float3 s = (h + i + m + n) * 0.03125f;\n"
    @"    dst.write(float4(o + p + q + r + s, 1.0f), gid);\n"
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
    @"    float3 acc = small.read(uint2(clamp(c, int2(0), hi))).rgb * 4.0f;\n"
    @"    acc += (small.read(uint2(clamp(c + int2(-1, 0), int2(0), hi))).rgb +\n"
    @"            small.read(uint2(clamp(c + int2(1, 0), int2(0), hi))).rgb +\n"
    @"            small.read(uint2(clamp(c + int2(0, -1), int2(0), hi))).rgb +\n"
    @"            small.read(uint2(clamp(c + int2(0, 1), int2(0), hi))).rgb) * 2.0f;\n"
    @"    acc += small.read(uint2(clamp(c + int2(-1, -1), int2(0), hi))).rgb +\n"
    @"           small.read(uint2(clamp(c + int2(1, -1), int2(0), hi))).rgb +\n"
    @"           small.read(uint2(clamp(c + int2(-1, 1), int2(0), hi))).rgb +\n"
    @"           small.read(uint2(clamp(c + int2(1, 1), int2(0), hi))).rgb;\n"
    @"    acc *= 1.0f / 16.0f;\n"
    @"    float3 base_c = base.read(gid).rgb;\n"
    @"    dst.write(float4(base_c + acc, 1.0f), gid);\n"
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
    @"    float3 acc = float3(0.0f);\n"
    @"    float rho = 1.0f;\n"
    @"    float decay = 1.0f;\n"
    @"    for (uint i = 0u; i < 8u; i++) {\n"
    @"        float2 su = sun.sun_uv + delta * rho;\n"
    @"        acc += src.sample(s_gr, su).rgb * decay;\n"
    @"        rho *= gp.x;\n"
    @"        decay *= gp.y;\n"
    @"    }\n"
    @"    float scale = (1.0f / 8.0f) * (gp.z > 0.5f ? sun.facing : 1.0f);\n"
    @"    dst.write(float4(acc * scale, 1.0f), gid);\n"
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
    @"    float3 n = sfx_reconstruct_normal(lin_depth, mask, gid, hi, uv, d0, p0, u);\n"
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
    @"    float3 acc = sfx_ldr_linear(color_copy.sample(sfx_s_lin, uv0).rgb, u);\n"
    @"    float wsum = 1.0f;\n"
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
    @"        float tw = 1.0f - r * 0.25f; // gentle Gaussian-like falloff towards disc rim\n"
    @"        acc += sfx_ldr_linear(color_copy.sample(sfx_s_lin, suv).rgb, u) * tw;\n"
    @"        wsum += tw;\n"
    @"    }\n"
    @"    float3 blurred = acc / max(wsum, 1e-4f);\n"
    @"    float weight = coc * saturate((wsum - 1.0f) / 12.0f) * 0.80f + coc * 0.20f;\n"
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
    @"static inline float3 sfx_ao_multibounce(float3 albedo, float ao) {\n"
    @"    float3 x = float3(ao);\n"
    @"    float3 a = 2.0404f * albedo - 0.3324f;\n"
    @"    float3 b = -4.7951f * albedo + 0.6417f;\n"
    @"    float3 c = 2.7552f * albedo + 0.6903f;\n"
    @"    return max(x, ((x * a + b) * x + c) * x);\n"
    @"}\n"
    @"\n"
    @"// LDR-safe filmic S-curve. Applying raw HDR ACES to an LDR [0..1] image would crush the blacks and\n"
    @"// turn white into ~0.80 grey, so the grading uses an endpoint-exact curve instead:\n"
    @"//   f(x) = x - (s / 2pi) * sin(2pi x),  f(0) = 0, f(1) = 1, f' = 1 - s*cos(2pi x)\n"
    @"// It steepens the midtones and flattens both ends, which is the part of a filmic curve that reads as\n"
    @"// \"graded\", and it is monotonic for s < 1 so nothing inverts.\n"
    @"static inline float3 sfx_scurve(float3 c, float s) {\n"
    @"    float3 x = clamp(c, 0.0f, 1.0f);\n"
    @"    return saturate(x - (s * 0.15915494f) * sin(6.28318531f * x));\n"
    @"}\n"
    @"\n"
    @"// Toe rise: opens up deep shadow detail (dark ELFX interiors, caves, night exteriors) with a term\n"
    @"// that is exactly 0 at black and at white and peaks well below the midtones, so the black level\n"
    @"// stays black and white stays white.\n"
    @"static inline float3 sfx_toe_lift(float3 c, float lift) {\n"
    @"    float3 x = clamp(c, 0.0f, 1.0f);\n"
    @"    float3 one_minus = 1.0f - x;\n"
    @"    return saturate(x + lift * sqrt(max(x, 0.0f)) * one_minus * one_minus * one_minus);\n"
    @"}\n"
    @"\n"
    @"static inline float3 sfx_grading(float3 c, constant SFXU &u) {\n"
    @"    // Gentle highlight soft-expansion for bloom overshoot: keeps 1.0 at 1.0 and bounds the top end.\n"
    @"    float3 over = max(c - 1.0f, 0.0f);\n"
    @"    c = min(c, 1.0f) + over / (1.0f + over * 4.0f);\n"
    @"\n"
    @"    if (u.tonemap_mode < 0.5f) return saturate(c);\n"
    @"\n"
    @"    bool rich = u.tonemap_mode > 1.5f;\n"
    @"    c = sfx_scurve(c, rich ? 0.28f : 0.17f);\n"
    @"    c = sfx_toe_lift(c, rich ? 0.055f : 0.035f);\n"
    @"\n"
    @"    float lum = dot(c, float3(0.2126f, 0.7152f, 0.0722f));\n"
    @"    c = mix(float3(lum), c, rich ? 1.075f : 1.02f);\n"
    @"    // Subtle Skyrim SE white balance: warm the highlights, leave the shadows neutral.\n"
    @"    float3 warm = rich ? float3(1.035f, 1.0f, 0.952f) : float3(1.012f, 1.0f, 0.988f);\n"
    @"    c *= mix(float3(1.0f), warm, 0.35f + 0.65f * saturate(lum * 1.6f));\n"
    @"    return clamp(c, 0.0f, 1.0f);\n"
    @"}\n"
    @"\n"
    @"// Debug views are display-space values: on an sRGB target they are converted back to linear so the\n"
    @"// bytes the encoder writes are exactly the requested grey, not its sRGB encoding.\n"
    @"static inline float3 sfx_debug_out(float3 v, constant SFXU &u) {\n"
    @"    return u.color_srgb != 0u ? sfx_srgb_to_linear(v) : v;\n"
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
    @"    float m = mask_tex.sample(sfx_s_near, in.uv).r;\n"
    @"    float fp = sfx_mask_fp(m);\n"
    @"    float sky = sfx_mask_sky(m);\n"
    @"    float depth_m = lin_depth.sample(sfx_s_near, in.uv).r;\n"
    @"    float ao = ao_tex.sample(sfx_s_lin, in.uv).r;\n"
    @"    float sscs = sscs_tex.sample(sfx_s_lin, in.uv).r;\n"
    @"    float3 gr = gr_tex.sample(sfx_s_lin, in.uv).rgb;\n"
    @"\n"
    @"    // Debug 3: the Phase 3 buffers on their own, so god rays and contact shadows can be validated\n"
    @"    // in-game without the rest of the composite. Magenta marks a contact-shadowed pixel, the\n"
    @"    // emissive shafts and the crosshair mark where the resolved sun position sits.\n"
    @"    if (u.debug_mode > 2.5f) {\n"
    @"        float cs = saturate((1.0f - sscs) / 0.40f);\n"
    @"        float3 vis = gr * (u.godray_intensity * 6.0f);\n"
    @"        vis += float3(cs * 0.9f, cs * 0.1f, cs * 0.8f);\n"
    @"        float2 d = abs(in.uv - sun.sun_uv);\n"
    @"        if ((d.x < 0.003f && d.y < 0.02f) || (d.y < 0.003f && d.x < 0.02f)) vis = float3(1.0f, 0.9f, 0.1f);\n"
    @"        return float4(sfx_debug_out(saturate(vis), u), 1.0f);\n"
    @"    }\n"
    @"\n"
    @"    // Debug views: raw AO, or log-mapped linear depth with the mask highlighted.\n"
    @"    if (u.debug_mode > 1.5f) {\n"
    @"        float t = log2(1.0f + max(depth_m, 0.0f)) / log2(1.0f + 105.0f);\n"
    @"        float3 vis = float3(t, t, 1.0f - t);\n"
    @"        if (sky > 0.5f) vis = float3(0.0f, 1.0f, 1.0f);\n"
    @"        if (fp > 0.5f) vis = float3(1.0f, 0.0f, 1.0f);\n"
    @"        return float4(sfx_debug_out(vis, u), 1.0f);\n"
    @"    }\n"
    @"    if (u.debug_mode > 0.5f) return float4(sfx_debug_out(float3(ao), u), 1.0f);\n"
    @"\n"
    @"    float4 src = color.sample(sfx_s_lin, in.uv);\n"
    @"    float3 col = sfx_ldr_linear(src.rgb, u);\n"
    @"\n"
    @"    // Phase 4: subtle depth of field, mixed in linear space before bloom and grading so the blur\n"
    @"    // never softens an occlusion term. First person is never blurred: hands and weapon stay razor\n"
    @"    // sharp, and fx_dof_blur already wrote a zero weight for every FP-masked pixel.\n"
    @"    if (u.dof_on > 0.5f && fp < 0.5f) {\n"
    @"        float4 dof = dof_tex.sample(sfx_s_lin, in.uv);\n"
    @"        col = mix(col, dof.rgb, saturate(dof.a));\n"
    @"    }\n"
    @"\n"
    @"    // Distance and fog fade: full AO up to 35 m, gone by 105 m. Sky and first person get none.\n"
    @"    float fade = saturate((depth_m - u.fade_start) / max(u.fade_end - u.fade_start, 1e-3f));\n"
    @"    ao = mix(ao, 1.0f, fade);\n"
    @"    ao = mix(ao, 1.0f, max(sky, fp));\n"
    @"\n"
    @"    // Emissive preservation for GTAO (ambient light): bright torches/spells resist diffuse AO.\n"
    @"    float lum = dot(col, float3(0.2126f, 0.7152f, 0.0722f));\n"
    @"    float emissive = saturate((lum - 0.72f) / 0.28f) * 0.85f;\n"
    @"    ao = mix(ao, 1.0f, emissive);\n"
    @"    col *= sfx_ao_multibounce(max(col, 1e-3f), ao);\n"
    @"\n"
    @"    // Contact shadows (SSCS) represent direct sunlight occlusion, so apply them directly after\n"
    @"    // GTAO without lifting them through multi-bounce. Only preserve saturated bright emissives\n"
    @"    // (fire / spells), and surfaces already sitting deep inside the engine shadow map (an NPC under a\n"
    @"    // roof or gatehouse) keep their shading untouched instead of being darkened twice.\n"
    @"    float sat = max(col.r, max(col.g, col.b)) - min(col.r, min(col.g, col.b));\n"
    @"    float fire_guard = saturate((lum - 0.88f) / 0.12f) * saturate((sat - 0.25f) / 0.25f);\n"
    @"    float sunlit_guard = smoothstep(0.025f, 0.14f, lum);\n"
    @"    sscs = mix(sscs, 1.0f, max(sky, fp));\n"
    @"    col *= mix(1.0f, mix(sscs, 1.0f, fire_guard), sunlit_guard);\n"
    @"\n"
    @"    // God rays are additive light, so they land in linear space right before grading and stay\n"
    @"    // under the tone curve instead of clipping to white.\n"
    @"    if (u.godrays_on > 0.5f) col += gr * u.godray_intensity;\n"
    @"\n"
    @"    col += bloom.sample(sfx_s_lin, in.uv).rgb * u.bloom_intensity;\n"
    @"    col = sfx_grading(col, u);\n"
    @"\n"
    @"    if (u.color_srgb == 0u) col = sfx_linear_to_srgb(col);\n"
    @"    // 1-LSB triangular dither, applied after the transfer function so it lands in output space.\n"
    @"    float d = sfx_dither(uint2(in.pos.xy)) * (1.0f / 255.0f);\n"
    @"    return float4(saturate(col + d), src.a);\n"
    @"}\n";

// ---- Cached Metal objects (single submit thread; reset() takes the lock) --------------------------

static pthread_mutex_t sfx_mu = PTHREAD_MUTEX_INITIALIZER;

static id<MTLDevice> sfx_dev;
static NSUInteger sfx_w, sfx_h, sfx_samples;
static MTLPixelFormat sfx_fmt;
static int sfx_build_failed;
static int sfx_logged;

static id<MTLLibrary> sfx_lib;
static id<MTLComputePipelineState> sfx_pso_linearize, sfx_pso_linearize_ms, sfx_pso_gtao, sfx_pso_blur_h, sfx_pso_blur_v;
static id<MTLComputePipelineState> sfx_pso_prefilter, sfx_pso_down, sfx_pso_up;
static id<MTLComputePipelineState> sfx_pso_gr_mask, sfx_pso_sun_resolve, sfx_pso_gr_blur;
static id<MTLComputePipelineState> sfx_pso_sscs;
static id<MTLComputePipelineState> sfx_pso_dof_focus, sfx_pso_dof_blur;
static id<MTLRenderPipelineState> sfx_pso_final_ldr, sfx_pso_final_srgb;
static id<MTLRenderPipelineState> sfx_pso_resolve_ldr, sfx_pso_resolve_srgb;
static id<MTLSamplerState> sfx_samp_near, sfx_samp_lin;

static id<MTLTexture> sfx_color_copy;
static id<MTLTexture> sfx_depth_m, sfx_mask_m;      // half-res linear depth (R32Float) + mask (R8)
static id<MTLTexture> sfx_ao_half, sfx_ao_tmp;      // half-res R8Unorm AO ping-pong
static id<MTLTexture> sfx_bloom[4];                 // half, quarter, eighth, sixteenth (RG11B10)
static id<MTLTexture> sfx_bloom_up[3];              // additive upsample results, same sizes as [0..2]
static id<MTLTexture> sfx_gr_bright, sfx_gr_out;   // quarter-res god-ray mask / blurred shafts
static id<MTLTexture> sfx_sscs_out;                // half-res screen-space contact shadows
static id<MTLTexture> sfx_dof_out;                 // half-res RGBA16Float blurred colour + CoC weight
static id<MTLTexture> sfx_tex_white, sfx_tex_black, sfx_tex_depth_zero, sfx_tex_mask_zero;
static id<MTLTexture> sfx_tex_dof_zero;   // 1x1 RGBA16Float (0,0,0,0): DoF mixed at weight 0
// 64-byte private buffers for the sun probe and the smoothed sun state. Both are GPU-only: the probe is
// cleared with a blit fill, and fx_sun_resolve is the only writer of the state, so there is no readback
// and therefore no CPU/GPU sync stall anywhere in the god-ray path.
static id<MTLBuffer> sfx_sun_probe_buf, sfx_sun_state_buf;
// 16-byte private buffer holding the smoothed DoF focus distance. Written by fx_dof_focus, read by
// fx_dof_blur, zeroed when the cache is built: same no-readback, no-allocation rules as the sun state.
static id<MTLBuffer> sfx_dof_state_buf;

// Number of pyramid levels, half -> sixteenth.
#define SFX_BLOOM_LEVELS 4

static void sfx_release_cache(void) {
    sfx_lib = nil;
    sfx_pso_linearize = sfx_pso_linearize_ms = sfx_pso_gtao = sfx_pso_blur_h = sfx_pso_blur_v = nil;
    sfx_pso_prefilter = sfx_pso_down = sfx_pso_up = nil;
    sfx_pso_gr_mask = sfx_pso_sun_resolve = sfx_pso_gr_blur = sfx_pso_sscs = nil;
    sfx_pso_dof_focus = sfx_pso_dof_blur = nil;
    sfx_pso_final_ldr = sfx_pso_final_srgb = nil;
    sfx_pso_resolve_ldr = sfx_pso_resolve_srgb = nil;
    sfx_samp_near = sfx_samp_lin = nil;
    sfx_color_copy = nil;
    sfx_depth_m = sfx_mask_m = nil;
    sfx_ao_half = sfx_ao_tmp = nil;
    for (int i = 0; i < SFX_BLOOM_LEVELS; i++) sfx_bloom[i] = nil;
    for (int i = 0; i < SFX_BLOOM_LEVELS - 1; i++) sfx_bloom_up[i] = nil;
    sfx_gr_bright = sfx_gr_out = nil;
    sfx_sscs_out = nil;
    sfx_dof_out = nil;
    sfx_tex_white = sfx_tex_black = sfx_tex_depth_zero = sfx_tex_mask_zero = nil;
    sfx_tex_dof_zero = nil;
    sfx_sun_probe_buf = sfx_sun_state_buf = sfx_dof_state_buf = nil;
    sfx_dev = nil;
    sfx_w = sfx_h = sfx_samples = 0;
    sfx_fmt = MTLPixelFormatInvalid;
    sfx_logged = 0;
}

void fnv_scene_fx_reset(void) {
    pthread_mutex_lock(&sfx_mu);
    sfx_release_cache();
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

static id<MTLTexture> sfx_make_tex(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w, NSUInteger h,
                                   MTLTextureUsage usage) {
    if (!w || !h) return nil;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    return [dev newTextureWithDescriptor:td];
}

static id<MTLComputePipelineState> sfx_make_compute(id<MTLDevice> dev, NSString *name) {
    id<MTLFunction> fn = [sfx_lib newFunctionWithName:name];
    if (!fn) {
        fprintf(stderr, "[scene-fx] missing shader %s\n", name.UTF8String);
        return nil;
    }
    NSError *err = nil;
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
    if (!pso) {
        fprintf(stderr, "[scene-fx] pipeline %s failed: %s\n", name.UTF8String,
                err.localizedDescription.UTF8String);
    }
    return pso;
}

static id<MTLRenderPipelineState> sfx_make_final(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger samples) {
    NSError *err = nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [sfx_lib newFunctionWithName:@"fx_final_vs"];
    d.fragmentFunction = [sfx_lib newFunctionWithName:@"fx_final_fs"];
    d.colorAttachments[0].pixelFormat = fmt;
    d.rasterSampleCount = samples ? samples : 1u;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pso) {
        fprintf(stderr, "[scene-fx] final pipeline (ms=%lu) failed: %s\n", (unsigned long)samples,
                err.localizedDescription.UTF8String);
    }
    return pso;
}

static id<MTLRenderPipelineState> sfx_make_resolve(id<MTLDevice> dev, MTLPixelFormat fmt) {
    NSError *err = nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [sfx_lib newFunctionWithName:@"fx_final_vs"];
    d.fragmentFunction = [sfx_lib newFunctionWithName:@"fx_resolve_ms_fs"];
    d.colorAttachments[0].pixelFormat = fmt;
    d.rasterSampleCount = 1u;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pso) {
        fprintf(stderr, "[scene-fx] resolve pipeline failed: %s\n",
                err.localizedDescription.UTF8String);
    }
    return pso;
}

// Builds (or rebuilds) everything for this device / extent / colour format / MSAA sample count. Caller holds sfx_mu.
static int sfx_ensure_cache(id<MTLDevice> dev, id<MTLTexture> color, NSUInteger w, NSUInteger h) {
    MTLPixelFormat fmt = color.pixelFormat;
    NSUInteger samples = color.sampleCount ? color.sampleCount : 1u;
    if (sfx_dev == dev && sfx_w == w && sfx_h == h && sfx_fmt == fmt && sfx_samples == samples && sfx_color_copy)
        return 1;
    sfx_release_cache();
    if (sfx_build_failed) return 0;
    sfx_dev = dev;
    sfx_w = w;
    sfx_h = h;
    sfx_fmt = fmt;
    sfx_samples = samples;

    NSError *err = nil;
    sfx_lib = [dev newLibraryWithSource:kSFXShaderSource options:nil error:&err];
    if (!sfx_lib) {
        fprintf(stderr, "[scene-fx] shader compile failed: %s\n", err.localizedDescription.UTF8String);
        sfx_build_failed = 1;
        sfx_release_cache();
        return 0;
    }
    struct { __strong id<MTLComputePipelineState> *slot; NSString *name; } computes[] = {
        { &sfx_pso_linearize, @"fx_linearize_depth" },
        { &sfx_pso_linearize_ms, @"fx_linearize_depth_ms" },
        { &sfx_pso_gtao, @"fx_gtao" },
        { &sfx_pso_blur_h, @"fx_gtao_blur_h" },
        { &sfx_pso_blur_v, @"fx_gtao_blur_v" },
        { &sfx_pso_prefilter, @"fx_bloom_prefilter" },
        { &sfx_pso_down, @"fx_bloom_down" },
        { &sfx_pso_up, @"fx_bloom_up" },
        { &sfx_pso_gr_mask, @"fx_godrays_mask" },
        { &sfx_pso_sun_resolve, @"fx_sun_resolve" },
        { &sfx_pso_gr_blur, @"fx_godrays_blur" },
        { &sfx_pso_sscs, @"fx_contact_shadows" },
        { &sfx_pso_dof_focus, @"fx_dof_focus" },
        { &sfx_pso_dof_blur, @"fx_dof_blur" },
    };
    for (size_t i = 0; i < sizeof computes / sizeof computes[0]; i++) {
        *computes[i].slot = sfx_make_compute(dev, computes[i].name);
        if (!*computes[i].slot) { sfx_build_failed = 1; sfx_release_cache(); return 0; }
    }

    // Both scene-colour formats are pre-built so a format change never falls back to a slow path:
    // the fused pass writes straight into scene_color_tex.
    sfx_pso_final_ldr = sfx_make_final(dev, MTLPixelFormatBGRA8Unorm, samples);
    sfx_pso_final_srgb = sfx_make_final(dev, MTLPixelFormatBGRA8Unorm_sRGB, samples);
    sfx_pso_resolve_ldr = sfx_make_resolve(dev, MTLPixelFormatBGRA8Unorm);
    sfx_pso_resolve_srgb = sfx_make_resolve(dev, MTLPixelFormatBGRA8Unorm_sRGB);
    if (!sfx_pso_final_ldr || !sfx_pso_final_srgb || !sfx_pso_resolve_ldr || !sfx_pso_resolve_srgb) {
        sfx_build_failed = 1;
        sfx_release_cache();
        return 0;
    }

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
    sd.mipFilter = MTLSamplerMipFilterNotMipmapped;
    sfx_samp_near = [dev newSamplerStateWithDescriptor:sd];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    sfx_samp_lin = [dev newSamplerStateWithDescriptor:sd];
    if (!sfx_samp_near || !sfx_samp_lin) { sfx_build_failed = 1; sfx_release_cache(); return 0; }

    // Every intermediate is compute-written and then sampled by the fused pass. The scene colour
    // texture itself is only ever a blit source and a render target: it never enters this path.
    const MTLTextureUsage fx_usage =
        MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    NSUInteger hw = w / 2u, hh = h / 2u;
    // RenderTarget | ShaderRead allows hardware MSAA resolve into sfx_color_copy (for both linear
    // and sRGB formats) when the pre-HUD backbuffer is multisampled (e.g. Skyrim MSAA 2x/4x).
    sfx_color_copy = sfx_make_tex(dev, fmt, w, h, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    // Depth in meters: R32Float, never half. The far plane is 200000 units (~2857 m) and fp16 would
    // overflow into inf, which poisons every derivative the AO uses.
    sfx_depth_m = sfx_make_tex(dev, MTLPixelFormatR32Float, hw, hh, fx_usage);
    sfx_mask_m = sfx_make_tex(dev, MTLPixelFormatR8Unorm, hw, hh, fx_usage);
    sfx_ao_half = sfx_make_tex(dev, MTLPixelFormatR8Unorm, hw, hh, fx_usage);
    sfx_ao_tmp = sfx_make_tex(dev, MTLPixelFormatR8Unorm, hw, hh, fx_usage);
    sfx_sscs_out = sfx_make_tex(dev, MTLPixelFormatR8Unorm, hw, hh, fx_usage);
    // Half-res RGBA16Float: linear colour in rgb and the CoC blend weight in alpha. Half res is plenty
    // for a subtle background blur and keeps the 8-tap gather cheap.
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
        if (bw < 2u || bh < 2u) { sfx_build_failed = 1; sfx_release_cache(); return 0; }
        sfx_bloom[i] = sfx_make_tex(dev, MTLPixelFormatRG11B10Float, bw, bh, fx_usage);
        if (i < SFX_BLOOM_LEVELS - 1) {
            sfx_bloom_up[i] = sfx_make_tex(dev, MTLPixelFormatRG11B10Float, bw, bh, fx_usage);
            bw /= 2u;
            bh /= 2u;
        }
    }
    if (!sfx_color_copy || !sfx_depth_m || !sfx_mask_m || !sfx_ao_half || !sfx_ao_tmp ||
        !sfx_sscs_out || !sfx_dof_out || !sfx_gr_bright || !sfx_gr_out || !sfx_bloom[0] || !sfx_bloom_up[0]) {
        sfx_build_failed = 1;
        sfx_release_cache();
        return 0;
    }

    // Private, GPU-only, and all three zero-initialised: the probe is refilled before every mask pass,
    // sfx_sun_state_buf starts with initialized = 0 so fx_sun_resolve snaps instead of lerping on frame
    // 1, and sfx_dof_state_buf does the same for the DoF focus distance.
    sfx_sun_probe_buf = [dev newBufferWithLength:SFX_SUN_PROBE_BYTES options:MTLResourceStorageModePrivate];
    sfx_sun_state_buf = [dev newBufferWithLength:SFX_SUN_STATE_BYTES options:MTLResourceStorageModePrivate];
    sfx_dof_state_buf = [dev newBufferWithLength:SFX_DOF_STATE_BYTES options:MTLResourceStorageModePrivate];
    if (!sfx_sun_probe_buf || !sfx_sun_state_buf || !sfx_dof_state_buf) {
        sfx_build_failed = 1;
        sfx_release_cache();
        return 0;
    }
    {
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cbuf = q ? [q commandBuffer] : nil;
        id<MTLBlitCommandEncoder> b = cbuf ? [cbuf blitCommandEncoder] : nil;
        if (!b) {
            sfx_build_failed = 1;
            sfx_release_cache();
            return 0;
        }
        [b fillBuffer:sfx_sun_probe_buf range:NSMakeRange(0, SFX_SUN_PROBE_BYTES) value:0];
        [b fillBuffer:sfx_sun_state_buf range:NSMakeRange(0, SFX_SUN_STATE_BYTES) value:0];
        [b fillBuffer:sfx_dof_state_buf range:NSMakeRange(0, SFX_DOF_STATE_BYTES) value:0];
        [b endEncoding];
        [cbuf commit];
        [cbuf waitUntilCompleted];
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
        sfx_release_cache();
        return 0;
    }
    if (!sfx_logged) {
        sfx_logged = 1;
        fprintf(stderr, "[scene-fx] ready %lux%lu (%s, GTAO @ %lux%lu, god rays @ %lux%lu, DoF @ %lux%lu)\n",
                (unsigned long)w, (unsigned long)h, sfx_is_srgb(fmt) ? "sRGB" : "linear",
                (unsigned long)hw, (unsigned long)hh, (unsigned long)qw, (unsigned long)qh,
                (unsigned long)hw, (unsigned long)hh);
    }
    return 1;
}

// ---- Compute helpers -----------------------------------------------------------------------------

static void sfx_dispatch(id<MTLCommandBuffer> cb, id<MTLComputePipelineState> pso,
                         NSUInteger w, NSUInteger h, void (^bind)(id<MTLComputeCommandEncoder>)) {
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    if (!e) return;
    [e setComputePipelineState:pso];
    bind(e);
    NSUInteger tg = 16u;
    [e dispatchThreadgroups:MTLSizeMake((w + tg - 1u) / tg, (h + tg - 1u) / tg, 1)
        threadsPerThreadgroup:MTLSizeMake(tg, tg, 1)];
    [e endEncoding];
}

static inline NSUInteger sfx_dim(NSUInteger v) { return v ? v : 1u; }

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
        if (!ao_on && !bloom_on && !cfg.tonemap && !debug_depth && !debug_fx && !godrays_on && !sscs_on &&
            !dof_on)
            return;

        pthread_mutex_lock(&sfx_mu);
        if (!sfx_ensure_cache(dev, color, w, h)) {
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
            u.near_z = f[4];
            u.far_z = f[5];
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
        u.ao_max_px = fminf(SFX_AO_MAX_PIXELS * res_scale, 128.0f);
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

        // 0. Private 1x copy of the scene colour: blit for 1x targets, or an explicit fullscreen
        //    resolve draw reading texture2d_ms for 2x/4x/8x pre-HUD backbuffers. An empty render pass
        //    (Load + StoreAndMultisampleResolve with zero draws) can be elided by Apple Silicon TBDR
        //    drivers, leaving sfx_color_copy stuck on an earlier frame across cell loads.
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
        } else {
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            if (!blit) { pthread_mutex_unlock(&sfx_mu); return; }
            [blit copyFromTexture:color sourceSlice:0 sourceLevel:0
                      sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                        toTexture:sfx_color_copy destinationSlice:0 destinationLevel:0
                  destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
        }

        NSUInteger hw = sfx_depth_m.width, hh = sfx_depth_m.height;

        // 1. Linear depth in meters + sky / first-person mask, at half resolution. Uses depth2d_ms
        //    when the game has MSAA enabled (e.g. Skyrim MSAA 2x/4x), so depth never drops out.
        int need_depth = (depth && (ao_on || bloom_on || debug_depth || debug_fx || godrays_on || sscs_on || dof_on)) ? 1 : 0;
        id<MTLTexture> lineared = need_depth ? sfx_depth_m : sfx_tex_depth_zero;
        id<MTLTexture> masked = need_depth ? sfx_mask_m : sfx_tex_mask_zero;
        if (need_depth) {
            id<MTLComputePipelineState> lin_pso = depth_is_ms ? sfx_pso_linearize_ms : sfx_pso_linearize;
            // When fp_depth is absent, bind `depth` itself as a type-matching placeholder (never sampled
            // because u.has_fp == 0) so Metal never sees a 2D colour texture bound to depth2d/depth2d_ms.
            id<MTLTexture> fp_bind = fp_compat ? fpdepth : depth;
            sfx_dispatch(cb, lin_pso, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:depth atIndex:0];
                [e setTexture:fp_bind atIndex:1];
                [e setTexture:sfx_depth_m atIndex:2];
                [e setTexture:sfx_mask_m atIndex:3];
                [e setBytes:&u length:sizeof u atIndex:0];
            });
        }

        // 2. GTAO and its edge-aware separable blur.
        id<MTLTexture> ao = sfx_ao_half;
        if (ao_on) {
            sfx_dispatch(cb, sfx_pso_gtao, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_depth_m atIndex:0];
                [e setTexture:sfx_mask_m atIndex:1];
                [e setTexture:sfx_ao_half atIndex:2];
                [e setBytes:&u length:sizeof u atIndex:0];
            });
            sfx_dispatch(cb, sfx_pso_blur_h, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_ao_half atIndex:0];
                [e setTexture:sfx_depth_m atIndex:1];
                [e setTexture:sfx_mask_m atIndex:2];
                [e setTexture:sfx_ao_tmp atIndex:3];
            });
            sfx_dispatch(cb, sfx_pso_blur_v, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_ao_tmp atIndex:0];
                [e setTexture:sfx_depth_m atIndex:1];
                [e setTexture:sfx_mask_m atIndex:2];
                [e setTexture:sfx_ao_half atIndex:3];
            });
        } else {
            ao = sfx_tex_white;
        }

        // 3. Bloom pyramid: prefilter to half res, downsample x3, then additive tent upsample x3.
        id<MTLTexture> bloom_out = sfx_tex_black;
        if (bloom_on) {
            sfx_dispatch(cb, sfx_pso_prefilter, sfx_dim(sfx_bloom[0].width), sfx_dim(sfx_bloom[0].height),
                         ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_color_copy atIndex:0];
                [e setTexture:masked atIndex:1];
                [e setTexture:sfx_bloom[0] atIndex:2];
                [e setBytes:&u length:sizeof u atIndex:0];
            });
            for (int i = 1; i < SFX_BLOOM_LEVELS; i++) {
                id<MTLTexture> dst = sfx_bloom[i];
                sfx_dispatch(cb, sfx_pso_down, sfx_dim(dst.width), sfx_dim(dst.height),
                             ^(id<MTLComputeCommandEncoder> e) {
                    [e setTexture:sfx_bloom[i - 1] atIndex:0];
                    [e setTexture:dst atIndex:1];
                });
            }
            for (int i = SFX_BLOOM_LEVELS - 2; i >= 0; i--) {
                id<MTLTexture> dst = sfx_bloom_up[i];
                id<MTLTexture> small = (i == SFX_BLOOM_LEVELS - 2) ? sfx_bloom[SFX_BLOOM_LEVELS - 1]
                                                                  : sfx_bloom_up[i + 1];
                sfx_dispatch(cb, sfx_pso_up, sfx_dim(dst.width), sfx_dim(dst.height),
                             ^(id<MTLComputeCommandEncoder> e) {
                    [e setTexture:small atIndex:0];
                    [e setTexture:sfx_bloom[i] atIndex:1];
                    [e setTexture:dst atIndex:2];
                });
            }
            bloom_out = sfx_bloom_up[0];
        }

        // 3a-3c. Sun probe, resolve and the screen-space god rays at quarter resolution.
        id<MTLTexture> gr_in = sfx_tex_black;
        if (godrays_on || sscs_on || debug_fx) {
            // Local clear of the atomic counters, so no pass and no CPU ever has to read them back.
            id<MTLBlitCommandEncoder> cb2 = [cb blitCommandEncoder];
            if (!cb2) { pthread_mutex_unlock(&sfx_mu); return; }
            [cb2 fillBuffer:sfx_sun_probe_buf range:NSMakeRange(0, SFX_SUN_PROBE_BYTES) value:0];
            [cb2 endEncoding];

            sfx_dispatch(cb, sfx_pso_gr_mask, sfx_dim(sfx_gr_bright.width), sfx_dim(sfx_gr_bright.height),
                         ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_color_copy atIndex:0];
                [e setTexture:sfx_mask_m atIndex:1];
                [e setTexture:sfx_gr_bright atIndex:2];
                [e setBuffer:sfx_sun_probe_buf offset:0 atIndex:0];
                [e setBytes:&u length:sizeof u atIndex:1];
            });

            id<MTLComputeCommandEncoder> re = [cb computeCommandEncoder];
            if (!re) { pthread_mutex_unlock(&sfx_mu); return; }
            [re setComputePipelineState:sfx_pso_sun_resolve];
            [re setBuffer:sfx_sun_state_buf offset:0 atIndex:0];
            [re setBuffer:sfx_sun_probe_buf offset:0 atIndex:1];
            [re setBytes:&u length:sizeof u atIndex:2];
            [re dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            [re endEncoding];

            if (godrays_on || debug_fx) {
                // 3c. Three cascaded 8-tap bilinear radial-blur passes (8^3 = 512 effective taps) that
                // ping-pong between the two quarter-res textures, so the cascade needs zero extra
                // textures. Each pass carries its own geometric step and per-tap decay: the three
                // steps multiply into one wide radial extent (the innermost composite tap lands at
                // ~0.93 of the way from uv to the sun, close to the old 0.9 shaft factor) and the
                // three decays multiply into the same smooth exponential falloff, with no jitter.
                static const float sfx_gr_gp[3][4] = {
                    { 0.9955125f, 0.9976511f, 0.0f, 0.0f },   // sfx_gr_bright -> sfx_gr_out
                    { 0.9646616f, 0.9813650f, 0.0f, 0.0f },   // sfx_gr_out    -> sfx_gr_bright
                    { 0.7498942f, 0.8602892f, 1.0f, 0.0f },   // sfx_gr_bright -> sfx_gr_out (facing gate)
                };
                for (int pass = 0; pass < 3; pass++) {
                    id<MTLTexture> gsrc = (pass & 1) ? sfx_gr_out : sfx_gr_bright;
                    id<MTLTexture> gdst = (pass & 1) ? sfx_gr_bright : sfx_gr_out;
                    sfx_dispatch(cb, sfx_pso_gr_blur, sfx_dim(gdst.width), sfx_dim(gdst.height),
                                 ^(id<MTLComputeCommandEncoder> e) {
                        [e setTexture:gsrc atIndex:0];
                        [e setTexture:gdst atIndex:1];
                        [e setBuffer:sfx_sun_state_buf offset:0 atIndex:0];
                        [e setBytes:&u length:sizeof u atIndex:1];
                        [e setBytes:&sfx_gr_gp[pass] length:sizeof(float) * 4 atIndex:2];
                    });
                }
                gr_in = sfx_gr_out;   // the last pass always lands in sfx_gr_out
            }
        }

        // 3d. Half-res screen-space contact shadows along the engine sun direction.
        if (sscs_on) {
            sfx_dispatch(cb, sfx_pso_sscs, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_depth_m atIndex:0];
                [e setTexture:sfx_mask_m atIndex:1];
                [e setTexture:sfx_sscs_out atIndex:2];
                [e setBuffer:sfx_sun_state_buf offset:0 atIndex:0];
                [e setBytes:&u length:sizeof u atIndex:1];
            });
            // 3e. Edge-aware bilateral denoise, reusing the GTAO blur pipelines and the scratch texture
            //     GTAO already released: the IGN stipple that keeps the raymarch from banding dissolves
            //     into a clean penumbra on moving characters, while depth edges stay perfectly sharp.
            sfx_dispatch(cb, sfx_pso_blur_h, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_sscs_out atIndex:0];
                [e setTexture:sfx_depth_m atIndex:1];
                [e setTexture:sfx_mask_m atIndex:2];
                [e setTexture:sfx_ao_tmp atIndex:3];
            });
            sfx_dispatch(cb, sfx_pso_blur_v, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_ao_tmp atIndex:0];
                [e setTexture:sfx_depth_m atIndex:1];
                [e setTexture:sfx_mask_m atIndex:2];
                [e setTexture:sfx_sscs_out atIndex:3];
            });
        }
        // 4a / 4b. Optional subtle depth of field. Both passes are skipped outright when cfg.dof == 0, so
        // the feature costs nothing but the 1x1 zero-alpha texture bind below.
        id<MTLTexture> dof_out = sfx_tex_dof_zero;
        if (dof_on) {
            // 4a. Single-thread focus resolve: five masked taps around the crosshair, median, clamp, EMA.
            //     The smoothed focus lives in a private 16-byte buffer, so no frame reads it back.
            id<MTLComputeCommandEncoder> fe = [cb computeCommandEncoder];
            if (!fe) { pthread_mutex_unlock(&sfx_mu); return; }
            [fe setComputePipelineState:sfx_pso_dof_focus];
            [fe setTexture:sfx_depth_m atIndex:0];
            [fe setTexture:sfx_mask_m atIndex:1];
            [fe setBuffer:sfx_dof_state_buf offset:0 atIndex:0];
            [fe dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            [fe endEncoding];

            // 4b. Half-res 8-tap golden-angle disc gather with depth-edge rejection.
            sfx_dispatch(cb, sfx_pso_dof_blur, hw, hh, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:sfx_color_copy atIndex:0];
                [e setTexture:sfx_depth_m atIndex:1];
                [e setTexture:sfx_mask_m atIndex:2];
                [e setTexture:sfx_dof_out atIndex:3];
                [e setBuffer:sfx_dof_state_buf offset:0 atIndex:0];
                [e setBytes:&u length:sizeof u atIndex:1];
            });
            dof_out = sfx_dof_out;
        }

        // A pass that did not run leaves its texture private and uninitialised, so the fused pass binds
        // the 1x1 neutral pixel instead: white for the multiplicative contact shadows, zero-alpha for DoF
        // (the additive god rays already default to the 1x1 black above).
        id<MTLTexture> sscs_out = sscs_on ? sfx_sscs_out : sfx_tex_white;

        // 4. One fused fullscreen pass straight into the scene colour texture: AO composite,
        //    bloom add, grading, tone map, sRGB encode and dither in a single encoder.
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = color;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
        if (e) {
            [e setRenderPipelineState:sfx_is_srgb(color.pixelFormat) ? sfx_pso_final_srgb : sfx_pso_final_ldr];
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
        pthread_mutex_unlock(&sfx_mu);
    }
}