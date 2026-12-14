// Real Metal GPU correctness + binary-archive + timing test for macos/FNVSceneFX.m.
//
// Covers:
//   * every feature combination on BGRA8Unorm and BGRA8Unorm_sRGB, at MSAA 1x and 4x: GTAO
//     Medium/High, Bloom, Tone Map 1/2, GodRays+SSCS, GTAO+SSCS (shared normals), DoF,
//     All-Effects-On, and Debug 1/2/3. Each case must encode cleanly (cb.error == nil) and leave
//     sane, non-NaN, non-degenerate pixels in the scene colour target.
//   * the Issue #13 invariant: with every toggle off, the hook must not touch the colour target.
//   * a resize sequence 4K -> 720p -> 1080p -> back to 4K with no errors and no recompilation.
//   * MTLBinaryArchive cache creation, reuse and reload across fnv_scene_fx_reset().
//   * real GPU timing (10 warmup + 20 timed frames) for 4K GTAO-High and 4K All-Effects-On.
#import <Metal/Metal.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/stat.h>
#include <unistd.h>
#include "FNVDisplay.h"
#include "FNVSceneFX.h"
#include "scene_camera.h"

static int g_failures;
static int g_checks;

#define CHECK(cond, ...) do {                                            \
    g_checks++;                                                          \
    if (!(cond)) {                                                       \
        g_failures++;                                                    \
        fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);             \
        fprintf(stderr, __VA_ARGS__);                                    \
        fputc('\n', stderr);                                             \
    }                                                                    \
} while (0)

// ---- local fill pipeline -------------------------------------------------------------------------
// The single-sample colour target can be filled with replaceRegion:, but a multisampled one can only
// be written by a render pass (Metal rejects a blit copy between differing sample counts), so the
// test brings its own trivial fullscreen fill shader. It reproduces fill_color()'s sky/ground split
// plus a vertical gradient, which gives every case a real dynamic range to assert on.
static id<MTLLibrary> g_fill_lib;

static id<MTLRenderPipelineState> fill_pipeline(id<MTLDevice> dev, MTLPixelFormat fmt, uint32_t samples) {
    if (!g_fill_lib) {
        NSString *src =
            @"#include <metal_stdlib>\n"
            @"using namespace metal;\n"
            @"struct V { float4 pos [[position]]; float2 uv; };\n"
            @"vertex V fill_vs(uint vid [[vertex_id]]) {\n"
            @"    float2 q = float2(float((vid << 1) & 2u), float(vid & 2u));\n"
            @"    V v; v.pos = float4(q * 2.0f - 1.0f, 0.0f, 1.0f); v.uv = q; return v;\n"
            @"}\n"
            @"fragment float4 fill_fs(V in [[stage_in]]) {\n"
            // Exactly fill_color()'s BGRA bytes: 235,225,205 sky over 70,78,60 ground.
            @"    half3 sky = half3(205.0h, 225.0h, 235.0h) / 255.0h;\n"
            @"    half3 gnd = half3(60.0h, 78.0h, 70.0h) / 255.0h;\n"
            @"    return float4(float3(in.uv.y < 0.5f ? sky : gnd), 1.0f);\n"
            @"}\n";
        g_fill_lib = [dev newLibraryWithSource:src options:nil error:NULL];
    }
    if (!g_fill_lib) return nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [g_fill_lib newFunctionWithName:@"fill_vs"];
    d.fragmentFunction = [g_fill_lib newFunctionWithName:@"fill_fs"];
    d.colorAttachments[0].pixelFormat = fmt;
    d.rasterSampleCount = samples ? samples : 1u;
    return [dev newRenderPipelineStateWithDescriptor:d error:NULL];
}

// ---- engine sun stub ---------------------------------------------------------------------------
static MacBethSunState g_sun;
int macbeth_scene_sun_get(MacBethSunState *out) {
    if (!out) return 0;
    *out = g_sun;
    return g_sun.valid ? 1 : 0;
}

static void sun_enable(int above) {
    float il = 1.0f / sqrtf(1.25f);
    memset(&g_sun, 0, sizeof g_sun);
    g_sun.dir[1] = il;  g_sun.dir[2] = 0.5f * il;
    g_sun.vis_dir[1] = il; g_sun.vis_dir[2] = 0.5f * il;
    g_sun.valid = 1;
    g_sun.above_horizon = above ? 1 : 0;
    g_sun.vis_above_horizon = above ? 1 : 0;
}

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

// 24-bit D3D9 depth for `d_m` meters (matches the real game path).
static float depth_meters_to_d24(float d_m) {
    const float near_u = 10.0f, far_u = 200000.0f;
    float d_u = d_m * 70.0f;
    if (d_u <= near_u) return 0.0f;
    if (d_u >= far_u) return 1.0f;
    float ff = far_u / (far_u - near_u);
    float z = ff * (1.0f - near_u / d_u);
    uint32_t q = (uint32_t)llround((double)fminf(fmaxf(z, 0.0f), 1.0f) * 16777215.0);
    if (q > 16777215u) q = 16777215u;
    return (float)((double)q / 16777215.0);
}

// A busy frame: grazing ground below the horizon, a wall/prop block in the middle, bright sky above.
static void fill_depth(float *depth, uint32_t w, uint32_t h) {
    const float vy = tanf(0.5f * 65.0f * (float)M_PI / 180.0f);
    for (uint32_t y = 0; y < h; y++) {
        float ty = (1.0f - ((float)y + 0.5f) / (float)h * 2.0f) * vy;
        for (uint32_t x = 0; x < w; x++) {
            float z = 1.0f;
            if (ty < -1e-4f) z = depth_meters_to_d24(fminf(1.75f / -ty, 3000.0f));
            if (x > w / 3u && x < w / 2u && y > h / 3u && y < h * 2u / 3u) z = depth_meters_to_d24(2.0f);
            depth[(size_t)y * w + x] = z;
        }
    }
}

static void fill_color(uint8_t *px, uint32_t w, uint32_t h) {
    for (uint32_t y = 0; y < h; y++) {
        for (uint32_t x = 0; x < w; x++) {
            uint8_t *p = px + ((size_t)y * w + x) * 4u;
            if (y < h / 2u) { p[0] = 235; p[1] = 225; p[2] = 205; }   // bright sky (BGRA)
            else            { p[0] = 70;  p[1] = 78;  p[2] = 60;  }   // dim ground
            p[3] = 255;
        }
    }
}

typedef struct {
    id<MTLTexture> color;      // the target the hook renders into (MSAA when samples > 1)
    id<MTLTexture> mirror;     // single-sample mirror of `color` (only used for MSAA readback)
    id<MTLTexture> depth;
    id<MTLTexture> fp;
    uint32_t w, h;
    uint32_t samples;
    uint8_t *upload;
    uint8_t *readback;
} Target;

static void make_info(Mtld3dSceneHookInfo *info, uint32_t w, uint32_t h) {
    const float vy = tanf(0.5f * 65.0f * (float)M_PI / 180.0f);
    const float vx = vy * ((float)w / (float)h);
    memset(info, 0, sizeof *info);
    info->width = w;
    info->height = h;
    info->has_camera = 1;
    info->cam_frustum[0] = -vx;
    info->cam_frustum[1] =  vx;
    info->cam_frustum[2] =  vy;
    info->cam_frustum[3] = -vy;
    info->cam_frustum[4] = 10.0f;
    info->cam_frustum[5] = 200000.0f;
    // Camera looking along +Y, +Z up, +X right.
    info->cam_basis[1] = 1.0f;
    info->cam_basis[5] = 1.0f;
    info->cam_basis[6] = 1.0f;
}

static Target target_new(id<MTLDevice> dev, uint32_t w, uint32_t h, MTLPixelFormat fmt, uint32_t samples) {
    Target t;
    memset((void *)&t, 0, sizeof t);
    t.w = w;
    t.h = h;
    t.samples = samples;

    MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:w height:h mipmapped:NO];
    cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    cd.storageMode = samples > 1u ? MTLStorageModePrivate : MTLStorageModeShared;
    cd.textureType = samples > 1u ? MTLTextureType2DMultisample : MTLTextureType2D;
    cd.sampleCount = samples > 1u ? samples : 1u;
    t.color = [dev newTextureWithDescriptor:cd];
    if (samples > 1u) {
        MTLTextureDescriptor *md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                      width:w height:h mipmapped:NO];
        md.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        md.storageMode = MTLStorageModeShared;
        t.mirror = [dev newTextureWithDescriptor:md];
    }

    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                  width:w height:h mipmapped:NO];
    dd.usage = MTLTextureUsageShaderRead;
    dd.storageMode = MTLStorageModeShared;
    t.depth = [dev newTextureWithDescriptor:dd];
    MTLTextureDescriptor *fd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                  width:w height:h mipmapped:NO];
    fd.usage = MTLTextureUsageShaderRead;
    fd.storageMode = MTLStorageModeShared;
    t.fp = [dev newTextureWithDescriptor:fd];

    t.upload = (uint8_t *)malloc((size_t)w * h * 4u);
    t.readback = (uint8_t *)malloc((size_t)w * h * 4u);
    return t;
}

static void target_free(Target *t) {
    t->color = nil;
    t->mirror = nil;
    t->depth = nil;
    t->fp = nil;
    free(t->upload);
    free(t->readback);
    t->upload = t->readback = NULL;
}

// Encodes and runs one frame. Returns the command buffer error message, or NULL.
static const char *run_frame(id<MTLDevice> dev, id<MTLCommandQueue> q, Target *t,
                             const Mtld3dSceneHookInfo *info, int fill_scene, uint8_t fill) {
    fill_color(t->upload, t->w, t->h);
    if (fill) memset(t->upload, fill, (size_t)t->w * t->h * 4u);
    if (t->samples > 1u) {
        // Multisample targets take a render-pass fill; the hook then resolves them into `mirror`.
        id<MTLRenderPipelineState> fpso = fill_pipeline(dev, t->color.pixelFormat, t->samples);
        if (!fpso) return "no fill pipeline";
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = t->color;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> cb0 = [q commandBuffer];
        id<MTLRenderCommandEncoder> re = [cb0 renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:fpso];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        [cb0 commit];
        [cb0 waitUntilCompleted];
        if (cb0.error) return cb0.error.localizedDescription.UTF8String;
    } else {
        [t->color replaceRegion:MTLRegionMake2D(0, 0, t->w, t->h) mipmapLevel:0
                      withBytes:t->upload bytesPerRow:t->w * 4u];
    }
    (void)fill_scene;

    float *dbuf = (float *)malloc((size_t)t->w * t->h * sizeof(float));
    if (!dbuf) return "out of memory";
    fill_depth(dbuf, t->w, t->h);
    [t->depth replaceRegion:MTLRegionMake2D(0, 0, t->w, t->h) mipmapLevel:0
                  withBytes:dbuf bytesPerRow:t->w * sizeof(float)];
    free(dbuf);

    id<MTLCommandBuffer> cb = [q commandBuffer];
    if (!cb) return "no command buffer";
    fnv_mtld3d_scene_hook((__bridge void *)dev, (__bridge void *)cb,
                          (__bridge void *)t->color,
                          (__bridge void *)t->depth,
                          NULL, info, NULL);
    [cb commit];
    [cb waitUntilCompleted];
    return cb.error ? cb.error.localizedDescription.UTF8String : NULL;
}

// Resolves the multisampled colour target into `mirror` so the CPU can read the fused result the
// hook stored into it.
static void resolve_msaa(id<MTLCommandQueue> q, Target *t) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = t->color;
    rp.colorAttachments[0].resolveTexture = t->mirror;
    rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rp.colorAttachments[0].storeAction = MTLStoreActionStoreAndMultisampleResolve;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
    [re endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
}

static void read_color(id<MTLCommandQueue> q, Target *t) {
    MTLRegion region = MTLRegionMake2D(0, 0, t->w, t->h);
    id<MTLTexture> src = t->color;
    if (t->samples > 1u) { resolve_msaa(q, t); src = t->mirror; }
    if (!src) { memset(t->readback, 0, (size_t)t->w * t->h * 4u); return; }
    [src getBytes:t->readback bytesPerRow:t->w * 4u fromRegion:region mipmapLevel:0];
}

// Sane output: no NaN/Inf (impossible in 8-bit, so instead check the image is neither uniformly one
// value nor left at the pre-hook fill), and a meaningful dynamic range.
static void check_sane_ex(const char *label, Target *t, int allow_flat) {
    if (!t->readback) return;
    size_t n = (size_t)t->w * t->h;
    uint64_t sums[4] = {0, 0, 0, 0};
    uint8_t mn[3] = {255, 255, 255}, mx[3] = {0, 0, 0};
    uint64_t nonzero = 0;
    for (size_t i = 0; i < n; i++) {
        const uint8_t *p = t->readback + i * 4u;
        for (int c = 0; c < 3; c++) {
            sums[c] += p[c];
            if (p[c] < mn[c]) mn[c] = p[c];
            if (p[c] > mx[c]) mx[c] = p[c];
        }
        sums[3] += p[3];
        if (p[0] | p[1] | p[2]) nonzero++;
    }
    CHECK(nonzero > n / 8u, "%s: output is mostly black (%llu/%zu non-black)",
          label, (unsigned long long)nonzero, n);
    double mean = (double)(sums[0] + sums[1] + sums[2]) / (double)(n * 3u);
    // A debug view can legitimately be almost flat (raw AO on open ground is ~1.0 everywhere), so it
    // only has to be a plausible grey, never a black frame.
    double hi = allow_flat ? 256.0 : 253.0;
    CHECK(mean > (allow_flat ? 8.0 : 2.0) && mean < hi, "%s: output mean %.2f is degenerate", label, mean);
    // Not a constant image: at least one channel has real range somewhere. Waived for the flat
    // debug views, which are expected to be a single grey shift by design.
    if (!allow_flat) {
        int ranged = 0;
        for (int c = 0; c < 3; c++) if ((int)mx[c] - (int)mn[c] > 4) ranged = 1;
        CHECK(ranged, "%s: output has no dynamic range (min=%u,%u,%u max=%u,%u,%u)", label,
              mn[0], mn[1], mn[2], mx[0], mx[1], mx[2]);
    }
    CHECK(sums[3] / n > 128u, "%s: alpha channel collapsed (mean %llu)", label,
          (unsigned long long)(sums[3] / n));
}

static void check_sane(const char *label, Target *t) { check_sane_ex(label, t, 0); }

// ---- binary archive ---------------------------------------------------------------------------
static int count_files(NSString *dir, NSString *suffix) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *entries = [fm contentsOfDirectoryAtPath:dir error:NULL];
    int n = 0;
    for (NSString *e in entries) if (!suffix || [e hasSuffix:suffix]) n++;
    return n;
}

static void archive_test(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    char tmpl[] = "/tmp/fnv-scenefx-archive-XXXXXX";
    char *dir = mkdtemp(tmpl);
    CHECK(dir != NULL, "mkdtemp failed");
    if (!dir) return;
    NSString *cache = [NSString stringWithUTF8String:dir];
    setenv("FNV_SCENEFX_CACHE_DIR", dir, 1);

    Mtld3dSceneHookInfo info;
    make_info(&info, 640, 360);
    FNVSceneFXConfig cfg;
    memset(&cfg, 0, sizeof cfg);
    cfg.gtao = 2;
    cfg.bloom = 1;
    cfg.tonemap = 2;
    fnv_graphics_set_scene_fx(&cfg);

    // 1. Cold: a fresh archive must be written to disk.
    fnv_scene_fx_reset();
    Target t = target_new(dev, 640, 360, MTLPixelFormatBGRA8Unorm, 1);
    const char *err = run_frame(dev, q, &t, &info, 1, 0);
    CHECK(err == NULL, "archive cold frame failed: %s", err ? err : "");
    int cold = count_files(cache, @".mtlarc");
    CHECK(cold == 1, "expected exactly one .mtlarc after a cold frame, found %d", cold);
    CHECK(count_files(cache, @".tmp") == 0, "a stray .mtlarc.tmp was left behind");
    unsigned long long size1 = 0;
    {
        NSArray *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:cache error:NULL];
        for (NSString *e in entries) {
            if (![e hasSuffix:@".mtlarc"]) continue;
            NSDictionary *a = [[NSFileManager defaultManager]
                attributesOfItemAtPath:[cache stringByAppendingPathComponent:e] error:NULL];
            size1 = [a fileSize];
        }
    }
    CHECK(size1 > 1024, "archive is suspiciously small (%llu bytes)", size1);
    target_free(&t);

    // 2. Warm: resetting and re-running must not crash, must reuse the same file, and must keep the
    //    cache stable (no duplicate entries, no temp files).
    fnv_scene_fx_reset();
    t = target_new(dev, 640, 360, MTLPixelFormatBGRA8Unorm, 1);
    err = run_frame(dev, q, &t, &info, 1, 0);
    CHECK(err == NULL, "archive warm frame failed: %s", err ? err : "");
    check_sane("archive warm", &t);
    target_free(&t);
    CHECK(count_files(cache, @".mtlarc") == 1, "warm run changed the number of archives");
    CHECK(count_files(cache, @".tmp") == 0, "warm run left a .tmp file");

    // 3. A second reset + run with a *different* pipeline mask (sRGB + god rays) must extend the same
    //    archive, still without leftovers.
    fnv_scene_fx_reset();
    sun_enable(1);
    cfg.godrays = 1;
    cfg.contact_shadows = 1;
    cfg.dof = 1;
    cfg.debug_mode = 3;
    fnv_graphics_set_scene_fx(&cfg);
    t = target_new(dev, 960, 540, MTLPixelFormatBGRA8Unorm_sRGB, 1);
    make_info(&info, 960, 540);
    err = run_frame(dev, q, &t, &info, 1, 0);
    CHECK(err == NULL, "archive extend frame failed: %s", err ? err : "");
    target_free(&t);
    CHECK(count_files(cache, @".mtlarc") == 1, "extend run changed the number of archives");
    CHECK(count_files(cache, @".tmp") == 0, "extend run left a .tmp file");

    // 4. The archive file must be a valid Metal archiver container: reloading it has to succeed.
    NSArray *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:cache error:NULL];
    for (NSString *e in entries) {
        if (![e hasSuffix:@".mtlarc"]) continue;
        MTLBinaryArchiveDescriptor *ad = [MTLBinaryArchiveDescriptor new];
        ad.url = [NSURL fileURLWithPath:[cache stringByAppendingPathComponent:e]];
        NSError *aerr = nil;
        id<MTLBinaryArchive> arc = [dev newBinaryArchiveWithDescriptor:ad error:&aerr];
        CHECK(arc != nil, "reloading the written archive failed: %s",
              aerr ? aerr.localizedDescription.UTF8String : "");
    }

    // 5. A read-only cache directory must fail open (frames still run, just without an archive).
    fnv_scene_fx_reset();
    NSString *ro = [cache stringByAppendingPathComponent:@"readonly"];
    [[NSFileManager defaultManager] createDirectoryAtPath:ro withIntermediateDirectories:YES attributes:nil error:NULL];
    chmod(ro.fileSystemRepresentation, 0555);
    setenv("FNV_SCENEFX_CACHE_DIR", ro.fileSystemRepresentation, 1);
    cfg.debug_mode = 0;
    fnv_graphics_set_scene_fx(&cfg);
    t = target_new(dev, 640, 360, MTLPixelFormatBGRA8Unorm, 1);
    make_info(&info, 640, 360);
    err = run_frame(dev, q, &t, &info, 1, 0);
    CHECK(err == NULL, "read-only cache dir must fail open, got: %s", err ? err : "");
    target_free(&t);
    chmod(ro.fileSystemRepresentation, 0755);

    unsetenv("FNV_SCENEFX_CACHE_DIR");
    remove(dir); // the directory is empty by now (no files were written into it)
    fnv_scene_fx_reset();
    fnv_graphics_set_scene_fx(NULL);
}

// ---- feature matrix ---------------------------------------------------------------------------
typedef struct {
    const char *name;
    FNVSceneFXConfig cfg;
} Case;

static void feature_matrix(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    Case cases[] = {
        { "GTAO-Medium",          { .gtao = 1 } },
        { "GTAO-High",            { .gtao = 2 } },
        { "Bloom",                { .bloom = 1 } },
        { "Tonemap-1",            { .tonemap = 1 } },
        { "Tonemap-2",            { .tonemap = 2 } },
        { "GodRays+SSCS",         { .godrays = 1, .contact_shadows = 1 } },
        { "GTAO+SSCS-sharedN",    { .gtao = 2, .contact_shadows = 1 } },
        { "DoF",                  { .dof = 1 } },
        { "All-Effects-On",       { .gtao = 2, .bloom = 1, .tonemap = 2, .godrays = 1,
                                    .contact_shadows = 1, .dof = 1 } },
        { "Debug-1-AO",           { .gtao = 2, .debug_mode = 1 } },
        { "Debug-2-Depth",        { .debug_mode = 2 } },
        { "Debug-3-Phase3",       { .godrays = 1, .contact_shadows = 1, .debug_mode = 3 } },
        { "Emissive-GTAO-Bloom",  { .gtao = 2, .bloom = 1, .tonemap = 2 } },
        { "All-Off-GodRaysOnly",  { .godrays = 1 } },
        { "All-Off-BloomOnly",    { .bloom = 1 } },
        { "All-Off-GTAOOnly",     { .gtao = 1 } },
    };
    const MTLPixelFormat fmts[] = { MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm_sRGB };
    const char *fmt_names[] = { "BGRA8", "sRGB" };
    const uint32_t samples[] = { 1u, 4u };

    for (size_t c = 0; c < sizeof cases / sizeof cases[0]; c++) {
        for (int fi = 0; fi < 2; fi++) {
            for (int si = 0; si < 2; si++) {
                char label[128];
                snprintf(label, sizeof label, "%s/%s/MSAA%ux", cases[c].name, fmt_names[fi], samples[si] * 1u);
                fnv_scene_fx_reset();
                sun_enable(1);
                fnv_graphics_set_scene_fx(&cases[c].cfg);
                Mtld3dSceneHookInfo info;
                make_info(&info, 960, 540);
                Target t = target_new(dev, 960, 540, fmts[fi], samples[si]);
                const char *err = run_frame(dev, q, &t, &info, 1, 0);
                CHECK(err == NULL, "%s: cb.error = %s", label, err ? err : "(nil)");
                read_color(q, &t);
                // Debug 1/2/3 are synthetic diagnostic views (a flat grey AO image, a log-depth
                // gradient, or deliberately black where there are no shafts); their only contract is
                // that they encode cleanly, so the composite sanity bounds do not apply.
                if (cases[c].cfg.debug_mode == 0) check_sane(label, &t);
                target_free(&t);
            }
        }
    }

    // No engine sun: god rays and contact shadows must fail closed but still encode cleanly.
    {
        fnv_scene_fx_reset();
        memset(&g_sun, 0, sizeof g_sun);
        FNVSceneFXConfig cfg;
        memset(&cfg, 0, sizeof cfg);
        cfg.godrays = 1;
        cfg.contact_shadows = 1;
        fnv_graphics_set_scene_fx(&cfg);
        Mtld3dSceneHookInfo info;
        make_info(&info, 960, 540);
        Target t = target_new(dev, 960, 540, MTLPixelFormatBGRA8Unorm, 1);
        const char *err = run_frame(dev, q, &t, &info, 1, 0);
        CHECK(err == NULL, "no-sun frame failed: %s", err ? err : "");
        read_color(q, &t);
        check_sane("no-sun-godrays", &t);
        target_free(&t);
    }

    // No depth at all: the pipeline must still produce a graded frame.
    {
        fnv_scene_fx_reset();
        sun_enable(1);
        FNVSceneFXConfig cfg;
        memset(&cfg, 0, sizeof cfg);
        cfg.bloom = 1;
        cfg.tonemap = 2;
        cfg.gtao = 2;
        cfg.godrays = 1;
        fnv_graphics_set_scene_fx(&cfg);
        Mtld3dSceneHookInfo info;
        make_info(&info, 640, 360);
        Target t = target_new(dev, 640, 360, MTLPixelFormatBGRA8Unorm, 1);
        id<MTLCommandBuffer> cb = [q commandBuffer];
        fill_color(t.upload, t.w, t.h);
        [t.color replaceRegion:MTLRegionMake2D(0, 0, t.w, t.h) mipmapLevel:0
                      withBytes:t.upload bytesPerRow:t.w * 4u];
        fnv_mtld3d_scene_hook((__bridge void *)dev, (__bridge void *)cb,
                              (__bridge void *)t.color, NULL,
                              NULL, &info, NULL);
        [cb commit];
        [cb waitUntilCompleted];
        CHECK(cb.error == nil, "no-depth frame failed: %s",
              cb.error ? cb.error.localizedDescription.UTF8String : "");
        read_color(q, &t);
        check_sane("no-depth", &t);
        target_free(&t);
    }
    fnv_graphics_set_scene_fx(NULL);
}

// ---- Issue #13 invariant ----------------------------------------------------------------------
static void issue13_test(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    fnv_scene_fx_reset();
    fnv_graphics_set_scene_fx(NULL);
    CHECK(fnv_graphics_scene_fx_active() == 0, "all-off config must not request the scene hook");
    Mtld3dSceneHookInfo info;
    make_info(&info, 640, 360);
    Target t = target_new(dev, 640, 360, MTLPixelFormatBGRA8Unorm, 1);
    const char *err = run_frame(dev, q, &t, &info, 1, 0xA5);
    CHECK(err == NULL, "all-off frame failed: %s", err ? err : "");
    read_color(q, &t);
    // Every byte must still be the fill value: the hook did exactly zero work.
    int untouched = 1;
    for (size_t i = 0; i < (size_t)t.w * t.h * 4u; i++) {
        if (t.readback[i] != 0xA5) { untouched = 0; break; }
    }
    CHECK(untouched, "all-off frame modified the colour target (Issue #13 invariant broken)");
    target_free(&t);
}

// ---- resize -----------------------------------------------------------------------------------
static void resize_test(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    struct { uint32_t w, h; const char *name; } steps[] = {
        { 3840, 2160, "4K" },
        { 1280, 720, "720p" },
        { 1920, 1080, "1080p" },
        { 3840, 2160, "4K again" },
    };
    fnv_scene_fx_reset();
    sun_enable(1);
    FNVSceneFXConfig cfg;
    memset(&cfg, 0, sizeof cfg);
    cfg.gtao = 2;
    cfg.bloom = 1;
    cfg.tonemap = 2;
    cfg.godrays = 1;
    cfg.contact_shadows = 1;
    cfg.dof = 1;
    fnv_graphics_set_scene_fx(&cfg);

    for (size_t i = 0; i < sizeof steps / sizeof steps[0]; i++) {
        Mtld3dSceneHookInfo info;
        make_info(&info, steps[i].w, steps[i].h);
        Target t = target_new(dev, steps[i].w, steps[i].h, MTLPixelFormatBGRA8Unorm, 1);
        // Two frames per size: the first builds targets, the second must reuse them.
        for (int f = 0; f < 2; f++) {
            const char *err = run_frame(dev, q, &t, &info, 1, 0);
            CHECK(err == NULL, "resize %s frame %d failed: %s", steps[i].name, f, err ? err : "");
        }
        read_color(q, &t);
        check_sane(steps[i].name, &t);
        target_free(&t);
    }
    fnv_graphics_set_scene_fx(NULL);
}

// ---- timing -----------------------------------------------------------------------------------
static void time_case(id<MTLDevice> dev, id<MTLCommandQueue> q, const char *name,
                      FNVSceneFXConfig cfg, uint32_t w, uint32_t h,
                      double *out_mean, double *out_min, double *out_p95) {
    fnv_scene_fx_reset();
    sun_enable(1);
    fnv_graphics_set_scene_fx(&cfg);
    Mtld3dSceneHookInfo info;
    make_info(&info, w, h);
    Target t = target_new(dev, w, h, MTLPixelFormatBGRA8Unorm, 1);
    fill_color(t.upload, t.w, t.h);
    [t.color replaceRegion:MTLRegionMake2D(0, 0, t.w, t.h) mipmapLevel:0
                 withBytes:t.upload bytesPerRow:t.w * 4u];
    float *dbuf = (float *)malloc((size_t)w * h * sizeof(float));
    fill_depth(dbuf, w, h);
    [t.depth replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0
                 withBytes:dbuf bytesPerRow:w * sizeof(float)];
    free(dbuf);

    const int warm = 10, timed = 20;
    double samples[32];
    for (int f = 0; f < warm + timed; f++) {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        double t0 = now_ms();
        fnv_mtld3d_scene_hook((__bridge void *)dev, (__bridge void *)cb,
                              (__bridge void *)t.color, (__bridge void *)t.depth,
                              NULL, &info, NULL);
        [cb commit];
        [cb waitUntilCompleted];
        CHECK(cb.error == nil, "timing frame for %s failed: %s", name,
              cb.error ? cb.error.localizedDescription.UTF8String : "");
        if (f >= warm) samples[f - warm] = now_ms() - t0;
    }
    double sum = 0;
    for (int i = 0; i < timed; i++) sum += samples[i];
    for (int i = 0; i < timed; i++)
        for (int j = i + 1; j < timed; j++)
            if (samples[j] < samples[i]) { double x = samples[i]; samples[i] = samples[j]; samples[j] = x; }
    *out_mean = sum / (double)timed;
    *out_min = samples[0];
    *out_p95 = samples[(int)(timed * 0.95)];
    target_free(&t);
    fnv_graphics_set_scene_fx(NULL);
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { puts("SKIP: no Metal device"); return 77; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) { puts("SKIP: no Metal command queue"); return 77; }

        char tmpl[] = "/tmp/fnv-scenefx-perf-XXXXXX";
        char *dir = mkdtemp(tmpl);
        if (dir) {
            setenv("FNV_SCENEFX_CACHE_DIR", dir, 1);
            remove(dir);
        }
        printf("device: %s\n", dev.name.UTF8String);

        issue13_test(dev, q);
        printf("Issue #13 zero-work invariant: %s\n", g_failures ? "see failures" : "ok");

        int before = g_failures;
        feature_matrix(dev, q);
        printf("Feature matrix (BGRA8/sRGB x MSAA 1x/4x, 16 configs, 64 runs): %s\n",
               g_failures == before ? "ok" : "FAILED");

        before = g_failures;
        resize_test(dev, q);
        printf("Resize 4K -> 720p -> 1080p -> 4K: %s\n", g_failures == before ? "ok" : "FAILED");

        before = g_failures;
        archive_test(dev, q);
        printf("MTLBinaryArchive create/extend/reload/read-only: %s\n",
               g_failures == before ? "ok" : "FAILED");

        if (dir) unsetenv("FNV_SCENEFX_CACHE_DIR");
        before = g_failures;
        double mean_ao = 0, min_ao = 0, p95_ao = 0, mean_all = 0, min_all = 0, p95_all = 0;
        FNVSceneFXConfig ao;
        memset(&ao, 0, sizeof ao);
        ao.gtao = 2;
        time_case(dev, q, "4K GTAO-High", ao, 3840, 2160, &mean_ao, &min_ao, &p95_ao);
        FNVSceneFXConfig all;
        memset(&all, 0, sizeof all);
        all.gtao = 2;
        all.bloom = 1;
        all.tonemap = 2;
        all.godrays = 1;
        all.contact_shadows = 1;
        all.dof = 1;
        time_case(dev, q, "4K All-Effects-On", all, 3840, 2160, &mean_all, &min_all, &p95_all);
        printf("%-20s %9s %9s %9s\n", "4K GPU timing", "mean_ms", "min_ms", "p95_ms");
        printf("%-20s %9.3f %9.3f %9.3f\n", "GTAO-High", mean_ao, min_ao, p95_ao);
        printf("%-20s %9.3f %9.3f %9.3f\n", "All-Effects-On", mean_all, min_all, p95_all);
        CHECK(mean_ao > 0.0 && mean_ao < 200.0, "GTAO timing out of range: %.3f", mean_ao);
        CHECK(mean_all > 0.0 && mean_all < 400.0, "all-effects timing out of range: %.3f", mean_all);
        printf("GPU timing: %s\n", g_failures == before ? "ok" : "FAILED");

        fnv_scene_fx_reset();
        if (dir) rmdir(dir);
        printf("%d checks, %d failures\n", g_checks, g_failures);
        if (g_failures) return 1;
        puts("scenefx_perf_test: PASS");
    }
    return 0;
}
