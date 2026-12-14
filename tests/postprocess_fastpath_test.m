// Exercises the real present hook (macos/FNVPostProcess.m) for the redundant-pass and frame-pacing
// work: every post-process chain must produce valid pixels on drawable.texture, and a VSync Off +
// explicit FPS cap must be paced on the CPU (hook status 2) at an accurate cadence.
//
// Usage: postprocess_fastpath_test
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "FNVAppleFG.h"
#include "FNVDisplay.h"
#include "FNVLSFG.h"
#include "FNVPostProcess.h"
#include "FNVReShade.h"

static int failures;
static void check(const char *name, int ok) {
    printf("%s: %s\n", ok ? "PASS" : "FAIL", name);
    fflush(stdout);
    failures += !ok;
}
static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

// 1280x960 keeps the 50% render scale (640x480) above FNVDisplay's 640x480 floor, so the
// MetalFX Spatial cases really upscale instead of silently running at 100%.
enum { OUT_W = 1280, OUT_H = 960 };

// A recognisable, high-frequency test image: alternating 8x8 magenta/green tiles with a vertical
// gradient, so every AA/sharpening kernel has edges to work on and an all-black frame is obvious.
static void fill_source(id<MTLBuffer> staging, NSUInteger w, NSUInteger h, int frame) {
    uint8_t *p = (uint8_t *)staging.contents;
    for (NSUInteger y = 0; y < h; y++) {
        for (NSUInteger x = 0; x < w; x++) {
            uint8_t *q = p + (y * w + x) * 4;
            NSUInteger sx = (x + (NSUInteger)frame * 5) % w;
            int tile = (int)(((sx / 8) + (y / 8)) & 1);
            q[0] = (uint8_t)(tile ? 240 : 20);                  // B
            q[1] = (uint8_t)(y * 255 / h);                       // G
            q[2] = (uint8_t)(tile ? 25 : 225);                   // R
            q[3] = 255;
        }
    }
}

// Copies a texture into shared memory and counts the pixels that are not pure black.
static uint32_t read_back_nonzero(id<MTLDevice> dev, id<MTLTexture> tex) {
    NSUInteger w = tex.width, h = tex.height;
    if (!w || !h) return 0;
    id<MTLBuffer> rb = [dev newBufferWithLength:w * h * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> bc = [cb blitCommandEncoder];
    [bc copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(w, h, 1)
               toBuffer:rb destinationOffset:0 destinationBytesPerRow:w * 4
destinationBytesPerImage:w * h * 4];
    [bc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    uint32_t nz = 0;
    const uint8_t *p = (const uint8_t *)rb.contents;
    for (NSUInteger i = 0; i < w * h; i++) if (p[i * 4] || p[i * 4 + 1] || p[i * 4 + 2]) nz++;
    return nz;
}

static void update_texture(id<MTLCommandQueue> q, id<MTLTexture> src, id<MTLBuffer> staging, int frame) {
    fill_source(staging, src.width, src.height, frame);
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> up = [cb blitCommandEncoder];
    [up copyFromBuffer:staging sourceOffset:0 sourceBytesPerRow:src.width * 4
     sourceBytesPerImage:src.width * src.height * 4 sourceSize:MTLSizeMake(src.width, src.height, 1)
             toTexture:src destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [up endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
}

typedef struct {
    int aa;                  // 0 off, 1 SMAA, 2 FXAA
    int sharpness;           // 0..3
    int upscaler;            // 0 bilinear, 1 spatial
    int framebuffer_only;
    unsigned scale_percent;  // render scale of the guest back buffer
} Case;

// One isolated chain: fresh layer + source at the case's render scale, three presents through the
// real hook (the last one's status code and pixel count are reported). The layer is headless, so
// only the encoded work is visible.
static int run_case(id<MTLDevice> dev, Case c, uint32_t *nonzero, unsigned *rw, unsigned *rh) {
    fnv_display_configure_scaled(OUT_W, OUT_H, c.scale_percent);
    fnv_graphics_configure(c.upscaler, c.aa);
    fnv_graphics_set_sharpness(c.sharpness);
    fnv_display_set_vsync(1);
    fnv_display_set_max_fps(60);
    fnv_lsfg_set_mode(0);

    *rw = fnv_display_width();
    *rh = fnv_display_height();

    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = dev;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = c.framebuffer_only ? YES : NO;
    layer.drawableSize = CGSizeMake(OUT_W, OUT_H);
    layer.maximumDrawableCount = 3;
    layer.presentsWithTransaction = NO;

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:*rw height:*rh mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> source = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> staging = [dev newBufferWithLength:(NSUInteger)*rw * *rh * 4
                                             options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> q = [dev newCommandQueue];
    if (!source || !staging || !q) return -1;

    int rc = -1;
    for (int frame = 0; frame < 3; frame++) {
        update_texture(q, source, staging, frame);
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable) return -1;
        rc = fnv_mtld3d_present_hook(0, (__bridge void *)dev, (__bridge void *)q,
                                     (__bridge void *)cb, (__bridge void *)layer,
                                     (__bridge void *)drawable, (__bridge void *)source,
                                     (uint64_t)frame, NULL);
        [cb commit];
        [cb waitUntilCompleted];
        *nonzero = (rc == 0) ? 0 : read_back_nonzero(dev, drawable.texture);
    }
    return rc;
}

static void test_chain(id<MTLDevice> dev, const char *name, Case c) {
    char label[256];
    uint32_t nz = 0;
    unsigned rw = 0, rh = 0;
    int rc = run_case(dev, c, &nz, &rw, &rh);
    const char *fb = c.framebuffer_only ? "YES" : "NO";

    snprintf(label, sizeof label, "%s (fbOnly=%s, %ux%u->%dx%d): hook encodes and presents", name, fb,
             rw, rh, OUT_W, OUT_H);
    check(label, rc == 1 || rc == 2);
    snprintf(label, sizeof label, "%s (fbOnly=%s, %ux%u->%dx%d): whole drawable written", name, fb,
             rw, rh, OUT_W, OUT_H);
    check(label, nz == (uint32_t)(OUT_W * OUT_H));
}

// VSync Off + an explicit cap must be paced on the CPU and return 2 (paced) so mtld3d does not pace
// a second time. The measured inter-present interval has to track 1/fps closely.
static void test_cpu_pacer(id<MTLDevice> dev, int fps, int frames) {
    char label[256];
    // A small surface: the pass chain must always finish well inside a 120 Hz slot, so what the
    // measurements see is the pacer and nothing else.
    const NSUInteger w = 320, h = 240;
    fnv_display_configure((unsigned)w, (unsigned)h);
    fnv_graphics_configure(1, 1);            // SMAA: a real pass, so the hook never short-circuits
    fnv_graphics_set_sharpness(0);
    fnv_display_set_vsync(0);                // VSync Off
    fnv_display_set_max_fps(fps);            // ...with an explicit cap
    fnv_lsfg_set_mode(0);

    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = dev;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
    layer.drawableSize = CGSizeMake(w, h);
    layer.maximumDrawableCount = 3;

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> source = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> staging = [dev newBufferWithLength:w * h * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> q = [dev newCommandQueue];

    const double step_ms = 1000.0 / (double)fps;
    double sum = 0.0, worst = 0.0;
    int all_paced = 1, samples = 0;
    uint64_t prev = 0;
    for (int frame = 0; frame < frames; frame++) {
        update_texture(q, source, staging, frame);
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable) break;
        int rc = fnv_mtld3d_present_hook(0, (__bridge void *)dev, (__bridge void *)q,
                                         (__bridge void *)cb, (__bridge void *)layer,
                                         (__bridge void *)drawable, (__bridge void *)source,
                                         (uint64_t)frame, NULL);
        uint64_t t = now_ns();
        [cb commit];
        [cb waitUntilCompleted];
        if (rc != 2) all_paced = 0;
        if (frame > 1 && prev) {                  // skip the pacer's two anchoring frames
            double ms = (double)(t - prev) / 1e6;
            sum += ms;
            if (ms > worst) worst = ms;
            samples++;
        }
        prev = t;
        if (frame + 1 < frames) [NSThread sleepForTimeInterval:1.0 / 500.0];
    }
    double avg = samples ? sum / (double)samples : 0.0;
    snprintf(label, sizeof label, "VSync Off + %d FPS cap returns paced (2)", fps);
    check(label, all_paced);
    snprintf(label, sizeof label, "VSync Off + %d FPS cap averages %.2f ms (want %.2f)", fps, avg, step_ms);
    check(label, samples >= frames - 4 && avg > step_ms * 0.90 && avg < step_ms * 1.10);
    snprintf(label, sizeof label, "VSync Off + %d FPS cap never overshoots 25%%", fps);
    check(label, worst <= step_ms * 1.25);
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "no Metal device\n"); return 77; }
        fnv_lsfg_set_mode(0);
        fnv_lsfg_reset();

        // No-op fast path: nothing enabled -> the hook declines and mtld3d keeps its own route.
        {
            fnv_display_configure(OUT_W, OUT_H);
            fnv_graphics_configure(0, 0);
            fnv_graphics_set_sharpness(0);
            fnv_display_set_vsync(1);
            fnv_display_set_max_fps(60);
            fnv_lsfg_set_mode(0);
            CAMetalLayer *layer = [CAMetalLayer layer];
            layer.device = dev;
            layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
            layer.framebufferOnly = YES;
            layer.drawableSize = CGSizeMake(OUT_W, OUT_H);
            MTLTextureDescriptor *td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                   width:OUT_W height:OUT_H mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            id<MTLTexture> source = [dev newTextureWithDescriptor:td];
            id<MTLBuffer> staging = [dev newBufferWithLength:(NSUInteger)OUT_W * OUT_H * 4
                                                     options:MTLResourceStorageModeShared];
            id<MTLCommandQueue> q = [dev newCommandQueue];
            int rc = -1, declines = 0;
            for (int i = 0; i < 2; i++) {
                update_texture(q, source, staging, i);
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<CAMetalDrawable> drawable = [layer nextDrawable];
                if (!drawable) break;
                rc = fnv_mtld3d_present_hook(0, (__bridge void *)dev, (__bridge void *)q,
                                             (__bridge void *)cb, (__bridge void *)layer,
                                             (__bridge void *)drawable, (__bridge void *)source,
                                             (uint64_t)i, NULL);
                [cb commit];
                [cb waitUntilCompleted];
                declines += (rc == 0);
            }
            check("no-op fast path returns 0", rc == 0 && declines == 2);
        }

        // Every chain, with a framebufferOnly drawable (the product default) and with a
        // CPU-readable one (which is what allows the blit fast path).
        static const Case cases[] = {
            { 2, 0, 1, 1, 100 },   // FXAA only
            { 1, 0, 1, 1, 100 },   // SMAA only
            { 0, 2, 1, 1, 100 },   // CAS only
            { 2, 2, 1, 1, 100 },   // FXAA + CAS (CAS is the last pass)
            { 2, 0, 1, 0, 100 },   // FXAA only, CPU-readable drawable
            { 1, 0, 1, 0, 100 },   // SMAA only, CPU-readable drawable
            { 0, 3, 1, 0, 100 },   // CAS only, CPU-readable drawable
            { 2, 2, 1, 0, 100 },   // FXAA + CAS, CPU-readable drawable
            { 2, 0, 1, 1, 50 },    // FXAA + MetalFX Spatial 640x480 -> 1280x960
            { 1, 0, 1, 1, 50 },    // SMAA + MetalFX Spatial
            { 2, 0, 1, 0, 50 },    // FXAA + MetalFX Spatial, CPU-readable drawable
            { 1, 0, 1, 0, 50 },    // SMAA + MetalFX Spatial, CPU-readable drawable
            { 2, 0, 0, 1, 50 },    // FXAA at 50% + bilinear upscale: the pass may not write the
            { 1, 0, 0, 0, 50 },    // drawable directly, so it must still blit at the right size
        };
        static const char *names[] = {
            "FXAA", "SMAA", "CAS", "FXAA+CAS",
            "FXAA", "SMAA", "CAS", "FXAA+CAS",
            "FXAA+MetalFX", "SMAA+MetalFX", "FXAA+MetalFX", "SMAA+MetalFX",
            "FXAA scaled", "SMAA scaled",
        };
        for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) test_chain(dev, names[i], cases[i]);

        test_cpu_pacer(dev, 60, 24);
        test_cpu_pacer(dev, 120, 32);

        fnv_lsfg_set_mode(0);
        fnv_lsfg_reset();
        if (failures) { printf("%d failure(s)\n", failures); return 1; }
        printf("all post-process fast-path checks passed\n");
        return 0;
    }
}

// ---- stubs for the optional post-process modules -----------------------------------------------
// The weak references in macos/FNVPostProcess.m resolve to nothing in this build (probe-style), so
// ReShade, SceneFX, the scene camera and the native frame generator are all reported inactive and
// the fast paths under test are the ones the hook actually takes.
int fnv_reshade_is_enabled(void) { return 0; }
int fnv_reshade_effects_toggled(void) { return 0; }
int fnv_reshade_needs_depth(void) { return 0; }
int fnv_reshade_depth_preview(void) { return 0; }
int fnv_reshade_overlay_is_visible(void) { return 0; }
int fnv_reshade_overlay_wants_present(void) { return 0; }
void fnv_reshade_reset(void) {}
void *fnv_reshade_apply(void *device, void *cmd, void *src, double dt) {
    (void)device; (void)cmd; (void)src; (void)dt;
    return NULL;
}
void *fnv_reshade_apply_with_depth(void *device, void *cmd, void *src, void *depth, double dt) {
    (void)device; (void)cmd; (void)src; (void)depth; (void)dt;
    return NULL;
}
void fnv_reshade_draw_overlay(void *device, void *cmd, void *target, float w, float h, float scale,
                              float dt) {
    (void)device; (void)cmd; (void)target; (void)w; (void)h; (void)scale; (void)dt;
}
void fnv_scene_fx_reset(void) {}
int macbeth_scene_camera_supported(void) { return 0; }
int macbeth_scene_camera_consume_present(void *out) { (void)out; return 0; }
BOOL fnv_apple_fg_is_available(id<MTLDevice> dev) { (void)dev; return NO; }
void fnv_apple_fg_set_multiplier(int m) { (void)m; }
void fnv_apple_fg_set_prefer_metalfx(int p) { (void)p; }
void fnv_apple_fg_reset(void) {}
void fnv_apple_fg_finish_extras(void) {}
BOOL fnv_apple_fg_encode_extra(id<MTLCommandBuffer> cb, int index, id<MTLTexture> dst) {
    (void)cb; (void)index; (void)dst;
    return NO;
}
FNVAppleFGOutput fnv_apple_fg_present_with_scene(id<MTLDevice> dev, id<MTLCommandBuffer> cb,
                                                id<MTLTexture> curr, id<MTLTexture> drawable,
                                                double interval, const FNVAppleFGSceneData *scene) {
    (void)dev; (void)cb; (void)curr; (void)drawable; (void)interval; (void)scene;
    FNVAppleFGOutput out;
    memset(&out, 0, sizeof out);
    return out;
}

// mtld3d bridge entry points: absent here, so scene CAS / depth capture stay inactive.
int d3d9_mtld3d_scene_cas_active(void) { return 0; }
void d3d9_mtld3d_set_depth_capture(int enabled) { (void)enabled; }
void *d3d9_mtld3d_get_present_depth(void) { return NULL; }
void d3d9_mtld3d_set_scene_color_capture(int enabled) { (void)enabled; }
void *d3d9_mtld3d_get_present_scene_color(void) { return NULL; }
int d3d9_mtld3d_get_present_temporal_info(void *out) { (void)out; return 0; }
