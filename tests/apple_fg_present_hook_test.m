// Exercises the real mtld3d present hook (macos/FNVPostProcess.m) with the native Apple frame
// generator: phase 0 through phase 1, frame after frame, on a CAMetalLayer with no window.
//
// Usage: apple_fg_present_hook_test [frames] [mode: 3=2x, 4=4x]

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <stdio.h>
#include <stdlib.h>
#include "FNVAppleFG.h"
#include "FNVLSFG.h"
#include "FNVPostProcess.h"
#include "FNVReShade.h"

static const int kW = 640;
static const int kH = 360;

int main(int argc, char **argv) {
    @autoreleasepool {
        int frames = argc > 1 ? atoi(argv[1]) : 90;
        int fg_mode = argc > 2 ? atoi(argv[2]) : 3;
        if (fg_mode != 3 && fg_mode != 4) fg_mode = 3;
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "no Metal device\n"); return 77; }
        id<MTLCommandQueue> queue = [dev newCommandQueue];

        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.device = dev;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly = YES;
        layer.drawableSize = CGSizeMake(kW, kH);
        layer.maximumDrawableCount = 3;
        layer.presentsWithTransaction = NO;

        id<CAMetalDrawable> first = [layer nextDrawable];
        if (!first) { fprintf(stderr, "SKIP: CAMetalLayer has no drawable\n"); return 77; }

        MTLTextureDescriptor *src_desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                             width:kW height:kH mipmapped:NO];
        src_desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        id<MTLTexture> source = [dev newTextureWithDescriptor:src_desc];
        id<MTLBuffer> staging = [dev newBufferWithLength:(NSUInteger)kW * kH * 4 options:MTLResourceStorageModeShared];

        fnv_lsfg_set_mode(fg_mode);
        int generated = 0, real = 0, plain = 0, phase1 = 0, declined = 0;
        int problems = 0;

        for (int frame = 0; frame < frames; frame++) {
            uint8_t *pixels = (uint8_t *)staging.contents;
            for (int y = 0; y < kH; y++) {
                for (int x = 0; x < kW; x++) {
                    uint8_t *q = pixels + ((size_t)y * kW + x) * 4;
                    int sx = (x + frame * 3) % kW;
                    q[0] = (uint8_t)(((sx / 8 + y / 8) & 1) ? 230 : 25);
                    q[1] = (uint8_t)(y * 255 / kH);
                    q[2] = (uint8_t)(sx * 255 / kW);
                    q[3] = 255;
                }
            }

            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLBlitCommandEncoder> up = [cb blitCommandEncoder];
            [up copyFromBuffer:staging sourceOffset:0 sourceBytesPerRow:(NSUInteger)kW * 4
             sourceBytesPerImage:(NSUInteger)kW * kH * 4 sourceSize:MTLSizeMake(kW, kH, 1)
                       toTexture:source destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [up endEncoding];

            id<CAMetalDrawable> drawable = [layer nextDrawable];
            if (!drawable) { problems++; break; }
            int rc = fnv_mtld3d_present_hook(0, (__bridge void *)dev, (__bridge void *)queue,
                                             (__bridge void *)cb, (__bridge void *)layer,
                                             (__bridge void *)drawable, (__bridge void *)source,
                                             (uint64_t)frame, NULL);
            switch (rc) {
                case 3: case 4: generated++; break;
                case 1: case 2: real++; break;
                case 0: declined++; break;
                default: problems++; break;
            }
            [cb commit];
            [cb waitUntilCompleted];
            if (rc == 3 || rc == 4) {
                int rc2 = fnv_mtld3d_present_hook(1, (__bridge void *)dev, (__bridge void *)queue,
                                                  NULL, (__bridge void *)layer, NULL, NULL,
                                                  (uint64_t)frame, NULL);
                if (rc2 != 1) {
                    if (getenv("FNV_APPLE_FG_TRACE")) fprintf(stderr, "  frame %d: phase 1 returned %d\n", frame, rc2);
                    problems++;
                } else {
                    phase1++;
                }
            }
            if (getenv("FNV_APPLE_FG_TRACE")) {
                fprintf(stderr, "  frame %d: hook %d (%s)\n", frame, rc,
                        rc == 3 || rc == 4 ? "generated" : (rc == 1 || rc == 2 ? "plain" : "declined"));
            }
            [NSThread sleepForTimeInterval:1.0 / 30.0];
        }

        printf("hook frames=%d generated=%d plain=%d phase1=%d problems=%d engine=%s\n",
               frames, generated, real + declined, phase1, problems, fnv_apple_fg_status());
        fnv_lsfg_set_mode(0);
        fnv_lsfg_reset();
        fnv_apple_fg_reset();
        if (problems > 0) return 1;
        if (generated < frames / 4) {
            fprintf(stderr, "too few generated frames through the hook (%d of %d)\n", generated, frames);
            return 1;
        }
        if (phase1 < generated - 2) {
            fprintf(stderr, "phase 1 did not present the real frame for every generated one (%d of %d)\n",
                    phase1, generated);
            return 1;
        }
        return 0;
    }
}

// Stubs for optional modules referenced weakly by macos/FNVPostProcess.m (not linked here).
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
int d3d9_mtld3d_scene_cas_active(void) { return 0; }
void d3d9_mtld3d_set_depth_capture(int enabled) { (void)enabled; }
void *d3d9_mtld3d_get_present_depth(void) { return NULL; }
void d3d9_mtld3d_set_scene_color_capture(int enabled) { (void)enabled; }
void *d3d9_mtld3d_get_present_scene_color(void) { return NULL; }
int d3d9_mtld3d_get_present_temporal_info(void *out) { (void)out; return 0; }
