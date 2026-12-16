// Real Metal GPU verification of macos/FNVSceneFX.m GTAO at 4K (3840x2160) with 24-bit D3D9
// non-reversed Z-buffer quantization (near=10, far=200000):
//   1. Open grazing overworld ground must have NO horizontal striping and stay near AO = 1.0.
//   2. A freestanding foreground prop (trash can at d=2.0 m in front of a d=3.6 m wall) must NOT
//      cast a dark halo onto the background behind it, while a real 90-degree wall/floor contact
//      at d=3.0 m still receives strong, visible AO.
#import <Metal/Metal.h>
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "FNVDisplay.h"
#include "FNVSceneFX.h"
#include "scene_camera.h"

static MacBethSunState g_test_sun;

int macbeth_scene_sun_get(MacBethSunState *out) {
    if (!out) return 0;
    *out = g_test_sun;
    return g_test_sun.valid ? 1 : 0;
}

static float depth_meters_to_d24(float d_m, float near_u, float far_u) {
    float d_u = d_m * 70.0f;
    if (d_u <= near_u) return 0.0f;
    if (d_u >= far_u) return 1.0f;
    float ff = far_u / (far_u - near_u);
    float z = ff * (1.0f - near_u / d_u);
    if (z < 0.0f) z = 0.0f;
    if (z > 1.0f) z = 1.0f;
    // Quantize to 24-bit fixed-point D3DFMT_D24S8.
    uint32_t q = (uint32_t)llround((double)z * 16777215.0);
    if (q > 16777215u) q = 16777215u;
    return (float)((double)q / 16777215.0);
}

static void run_gtao_4k(id<MTLDevice> dev, id<MTLCommandQueue> queue,
                        const float *depth_buf, uint32_t w, uint32_t h,
                        const Mtld3dSceneHookInfo *info, uint8_t *out_bgra) {
    MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    cd.storageMode = MTLStorageModeShared;
    id<MTLTexture> color = [dev newTextureWithDescriptor:cd];
    assert(color != nil);

    // Fill colour with mid-grey; debug_mode = 1 writes raw AO directly to scene_color.
    uint8_t *init_c = (uint8_t *)malloc((size_t)w * h * 4u);
    assert(init_c != NULL);
    memset(init_c, 180, (size_t)w * h * 4u);
    [color replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:init_c bytesPerRow:w * 4u];
    free(init_c);

    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    dd.usage = MTLTextureUsageShaderRead;
    dd.storageMode = MTLStorageModeShared;
    id<MTLTexture> depth = [dev newTextureWithDescriptor:dd];
    assert(depth != nil);
    [depth replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:depth_buf bytesPerRow:w * sizeof(float)];

    id<MTLCommandBuffer> cb = [queue commandBuffer];
    assert(cb != nil);
    fnv_mtld3d_scene_hook((__bridge void *)dev, (__bridge void *)cb,
                          (__bridge void *)color, (__bridge void *)depth, NULL, info, NULL);
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.error == nil);

    [color getBytes:out_bgra bytesPerRow:w * 4u fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            puts("SKIP: no Metal device");
            return 77;
        }
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        assert(queue != nil);

        const uint32_t W = 3840u, H = 2160u;
        const float near_u = 10.0f, far_u = 200000.0f;
        const float fov_y = 65.0f * (float)M_PI / 180.0f;
        const float vy = tanf(0.5f * fov_y);
        const float vx = vy * ((float)W / (float)H);

        Mtld3dSceneHookInfo info;
        memset(&info, 0, sizeof info);
        info.width = W;
        info.height = H;
        info.has_camera = 1;
        info.cam_frustum[0] = -vx;
        info.cam_frustum[1] =  vx;
        info.cam_frustum[2] =  vy;
        info.cam_frustum[3] = -vy;
        info.cam_frustum[4] = near_u;
        info.cam_frustum[5] = far_u;
        // Camera looking horizontally along +Y (+Z up)
        info.cam_basis[1] = 1.0f; // dir
        info.cam_basis[5] = 1.0f; // up
        info.cam_basis[6] = 1.0f; // right

        FNVSceneFXConfig cfg;
        memset(&cfg, 0, sizeof cfg);
        cfg.gtao = 2;       // High GTAO
        cfg.debug_mode = 1; // Output raw AO directly into colour target
        fnv_graphics_set_scene_fx(&cfg);

        float *depth = (float *)malloc((size_t)W * H * sizeof(float));
        uint8_t *out = (uint8_t *)malloc((size_t)W * H * 4u);
        assert(depth != NULL && out != NULL);

        // ---- Test 1: 4K grazing overworld ground quantized to 24-bit D3D9 Z ----
        // Camera height = 1.75 m above flat ground plane y_view = -1.75 m.
        // For screen row y below horizon (ty < 0), d_m = -1.75 / ty.
        for (uint32_t y = 0; y < H; y++) {
            float uv_y = ((float)y + 0.5f) / (float)H;
            float ndc_y = 1.0f - uv_y * 2.0f;
            float ty = ndc_y * vy;
            float zval = 1.0f; // sky above horizon
            if (ty < -1e-4f) {
                float d_m = 1.75f / (-ty);
                if (d_m < 2500.0f) zval = depth_meters_to_d24(d_m, near_u, far_u);
            }
            for (uint32_t x = 0; x < W; x++) depth[(size_t)y * W + x] = zval;
        }
        run_gtao_4k(dev, queue, depth, W, H, &info, out);

        // Inspect open overworld ground band at d = 12..34 m (below horizon).
        double min_row_ao = 1.0, max_row_ao = 0.0, sum_ao = 0.0;
        uint32_t row_count = 0;
        for (uint32_t y = 0; y < H; y++) {
            float uv_y = ((float)y + 0.5f) / (float)H;
            float ty = (1.0f - uv_y * 2.0f) * vy;
            if (ty >= -1e-4f) continue;
            float d_m = 1.75f / (-ty);
            if (d_m < 12.0f || d_m > 34.0f) continue;
            double rsum = 0.0;
            uint32_t rcnt = 0;
            for (uint32_t x = W / 4u; x < (W * 3u) / 4u; x += 4u) {
                rsum += (double)out[((size_t)y * W + x) * 4u] / 255.0;
                rcnt++;
            }
            double rmean = rsum / (double)rcnt;
            if (rmean < min_row_ao) min_row_ao = rmean;
            if (rmean > max_row_ao) max_row_ao = rmean;
            sum_ao += rmean;
            row_count++;
        }
        assert(row_count > 100u);
        double ground_mean = sum_ao / (double)row_count;
        double stripe_amp = max_row_ao - min_row_ao;
        printf("Test 1 (4K D24S8 overworld ground 12..34 m): mean_ao=%.4f min_row=%.4f max_row=%.4f stripe_amp=%.4f\n",
               ground_mean, min_row_ao, max_row_ao, stripe_amp);
        assert(ground_mean >= 0.94);
        assert(stripe_amp < 0.03);

        // ---- Test 2: Freestanding trash can (d=2.0 m) in front of wall (d=3.6 m) + real 90° corner ----
        // Background is a vertical wall at d = 3.6 m on the upper/left side, and a floor meeting a
        // vertical wall at a real 90-degree corner along y = H*0.65 (at d = 3.0 m) on the right side.
        // On the left side (x in [700..1050], y in [750..1350]), a freestanding trash can sits at d = 2.0 m
        // (1.6 m in front of the 3.6 m wall).
        for (uint32_t y = 0; y < H; y++) {
            float uv_y = ((float)y + 0.5f) / (float)H;
            float ty = (1.0f - uv_y * 2.0f) * vy;
            for (uint32_t x = 0; x < W; x++) {
                float d_m = 3.6f;
                if (x >= W / 2u) {
                    // Real 90-degree wall/floor corner at d = 3.0 m, meeting at y_corner = H * 0.60
                    float ty_corner = (1.0f - 0.60f * 2.0f) * vy; // negative
                    float floor_y = 3.0f * ty_corner;             // view-space Y of floor plane
                    if (ty < ty_corner) {
                        d_m = floor_y / ty; // horizontal floor approaching camera
                    } else {
                        d_m = 3.0f;         // vertical wall at 3.0 m
                    }
                } else if (x >= 700u && x <= 1050u && y >= 750u && y <= 1350u) {
                    d_m = 2.0f; // freestanding trash can 1.6 m in front of the 3.6 m wall
                }
                depth[(size_t)y * W + x] = depth_meters_to_d24(d_m, near_u, far_u);
            }
        }
        run_gtao_4k(dev, queue, depth, W, H, &info, out);

        // Sample the 3.6 m wall just outside the trash can silhouette (x = 1070..1120, y = 950..1150)
        double halo_sum = 0.0;
        uint32_t halo_cnt = 0;
        for (uint32_t y = 950u; y <= 1150u; y += 2u) {
            for (uint32_t x = 1070u; x <= 1120u; x += 2u) {
                halo_sum += (double)out[((size_t)y * W + x) * 4u] / 255.0;
                halo_cnt++;
            }
        }
        double halo_ao = halo_sum / (double)halo_cnt;

        // Sample right inside the real 90-degree wall/floor corner (x = 2600..3000, y = H*0.60 - 14 .. H*0.60 + 14)
        uint32_t y_corner = (uint32_t)(H * 0.60f);
        double corner_sum = 0.0;
        uint32_t corner_cnt = 0;
        for (uint32_t y = y_corner - 12u; y <= y_corner + 12u; y += 2u) {
            for (uint32_t x = 2600u; x <= 3000u; x += 4u) {
                corner_sum += (double)out[((size_t)y * W + x) * 4u] / 255.0;
                corner_cnt++;
            }
        }
        double corner_ao = corner_sum / (double)corner_cnt;

        printf("Test 2 (4K trash can vs 90-deg corner): wall_behind_trash_ao=%.4f real_corner_ao=%.4f\n",
               halo_ao, corner_ao);
        assert(halo_ao >= 0.90);
        assert(corner_ao <= 0.80);

        // ---- Test 3: God Rays directional gating (no fake rays looking away from sun or with no sun) ----
        // Bright overcast sky (upper half = sky with bright clouds, lower half = dark ground at d=10 m).
        const uint32_t GW = 1280u, GH = 720u;
        float *gdepth = (float *)malloc((size_t)GW * GH * sizeof(float));
        uint8_t *gout = (uint8_t *)malloc((size_t)GW * GH * 4u);
        assert(gdepth != NULL && gout != NULL);
        for (uint32_t y = 0; y < GH; y++) {
            float zval = (y < GH / 2u) ? 1.0f : depth_meters_to_d24(10.0f, near_u, far_u);
            for (uint32_t x = 0; x < GW; x++) gdepth[(size_t)y * GW + x] = zval;
        }
        Mtld3dSceneHookInfo ginfo = info;
        ginfo.width = GW;
        ginfo.height = GH;
        FNVSceneFXConfig gcfg;
        memset(&gcfg, 0, sizeof gcfg);
        gcfg.godrays = 1;
        gcfg.debug_mode = 3; // Phase 3 debug buffer: god rays + contact shadows directly
        fnv_graphics_set_scene_fx(&gcfg);

        // 3a. No engine sun (valid=0): must fail closed -> zero rays despite bright sky.
        memset(&g_test_sun, 0, sizeof g_test_sun);
        fnv_scene_fx_reset();
        run_gtao_4k(dev, queue, gdepth, GW, GH, &ginfo, gout);
        double rays_no_sun = 0.0;
        for (uint32_t y = GH / 2u + 20u; y < GH - 20u; y += 4u)
            for (uint32_t x = 100u; x < GW - 100u; x += 4u)
                rays_no_sun += (double)gout[((size_t)y * GW + x) * 4u + 1u] / 255.0; // green channel = god rays
        assert(rays_no_sun < 1.0);

        // 3b. Engine sun BEHIND the camera (cam dir = +Y, sun dir = -Y +Z): must emit zero rays!
        g_test_sun.dir[0] = 0.0f;
        g_test_sun.dir[1] = -0.8f;
        g_test_sun.dir[2] =  0.6f;
        g_test_sun.valid = 1;
        g_test_sun.above_horizon = 1;
        fnv_scene_fx_reset();
        run_gtao_4k(dev, queue, gdepth, GW, GH, &ginfo, gout);
        double rays_behind = 0.0;
        for (uint32_t y = GH / 2u + 20u; y < GH - 20u; y += 4u)
            for (uint32_t x = 100u; x < GW - 100u; x += 4u)
                rays_behind += (double)gout[((size_t)y * GW + x) * 4u + 1u] / 255.0;
        assert(rays_behind < 1.0);

        // 3c. Engine sun IN FRONT of the camera (cam dir = +Y, sun dir = +Y +0.25*Z): must emit visible rays!
        float inv_l = 1.0f / sqrtf(1.0f + 0.25f * 0.25f);
        g_test_sun.dir[0] = 0.0f;
        g_test_sun.dir[1] = 1.0f * inv_l;
        g_test_sun.dir[2] = 0.25f * inv_l;
        fnv_scene_fx_reset();
        // Run 4 frames so exterior EMA settles and bright sky emits shafts
        for (int f = 0; f < 4; f++) {
            MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:GW height:GH mipmapped:NO];
            cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            cd.storageMode = MTLStorageModeShared;
            id<MTLTexture> ctex = [dev newTextureWithDescriptor:cd];
            uint8_t *cbuf = (uint8_t *)malloc((size_t)GW * GH * 4u);
            for (uint32_t y = 0; y < GH; y++) {
                uint8_t v = (y < GH / 2u) ? 245u : 40u;
                memset(cbuf + (size_t)y * GW * 4u, v, (size_t)GW * 4u);
            }
            [ctex replaceRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0 withBytes:cbuf bytesPerRow:GW * 4u];
            free(cbuf);
            MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                          width:GW height:GH mipmapped:NO];
            dd.usage = MTLTextureUsageShaderRead;
            dd.storageMode = MTLStorageModeShared;
            id<MTLTexture> dtex = [dev newTextureWithDescriptor:dd];
            [dtex replaceRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0 withBytes:gdepth bytesPerRow:GW * sizeof(float)];
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            fnv_mtld3d_scene_hook((__bridge void *)dev, (__bridge void *)cb,
                                  (__bridge void *)ctex, (__bridge void *)dtex, NULL, &ginfo, NULL);
            [cb commit];
            [cb waitUntilCompleted];
            if (f == 3) {
                [ctex getBytes:gout bytesPerRow:GW * 4u fromRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0];
            }
        }
        double rays_facing = 0.0;
        uint32_t facing_cnt = 0;
        for (uint32_t y = GH / 2u + 5u; y < GH / 2u + 90u; y += 2u) {
            for (uint32_t x = GW / 2u - 160u; x < GW / 2u + 160u; x += 2u) {
                rays_facing += (double)gout[((size_t)y * GW + x) * 4u + 1u] / 255.0;
                facing_cnt++;
            }
        }
        double rays_facing_mean = rays_facing / (double)facing_cnt;
        printf("Test 3 (God Rays directional gate): no_sun_sum=%.3f behind_sum=%.3f facing_mean=%.4f\n",
               rays_no_sun, rays_behind, rays_facing_mean);
        assert(rays_facing_mean > 0.05);

        // Case 3d: lighting sun (dir) faces camera, but visible sun disc (vis_dir) is BEHIND camera
        // (reproduces FNV's E-NE NiDirectionalLight vs E-SE visible sun disc split): god rays MUST
        // follow vis_dir and stay suppressed!
        g_test_sun = (MacBethSunState){
            .dir = { 0.0f, 1.0f * inv_l, 0.25f * inv_l },
            .vis_dir = { 0.0f, -1.0f * inv_l, 0.25f * inv_l },
            .valid = 1,
            .above_horizon = 1,
            .vis_above_horizon = 1,
        };
        fnv_scene_fx_reset();
        for (int f = 0; f < 4; f++) {
            MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:GW height:GH mipmapped:NO];
            cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            cd.storageMode = MTLStorageModeShared;
            id<MTLTexture> ctex = [dev newTextureWithDescriptor:cd];
            uint8_t *cbuf = (uint8_t *)malloc((size_t)GW * GH * 4u);
            for (uint32_t y = 0; y < GH; y++) {
                uint8_t v = (y < GH / 2u) ? 245u : 40u;
                memset(cbuf + (size_t)y * GW * 4u, v, (size_t)GW * 4u);
            }
            [ctex replaceRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0 withBytes:cbuf bytesPerRow:GW * 4u];
            free(cbuf);
            MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                          width:GW height:GH mipmapped:NO];
            dd.usage = MTLTextureUsageShaderRead;
            dd.storageMode = MTLStorageModeShared;
            id<MTLTexture> dtex = [dev newTextureWithDescriptor:dd];
            [dtex replaceRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0 withBytes:gdepth bytesPerRow:GW * sizeof(float)];
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            fnv_mtld3d_scene_hook((__bridge void *)dev, (__bridge void *)cb,
                                  (__bridge void *)ctex, (__bridge void *)dtex, NULL, &ginfo, NULL);
            [cb commit];
            [cb waitUntilCompleted];
            if (f == 3) {
                [ctex getBytes:gout bytesPerRow:GW * 4u fromRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0];
            }
        }
        double rays_vis_behind = 0.0;
        for (uint32_t y = GH / 2u + 20u; y < GH - 20u; y += 4u) {
            for (uint32_t x = 100u; x < GW - 100u; x += 4u) {
                rays_vis_behind += (double)gout[((size_t)y * GW + x) * 4u + 1u] / 255.0;
            }
        }
        printf("Test 3d (God Rays follow vis_dir, not offset light dir): vis_behind_sum=%.3f\n",
               rays_vis_behind);
        assert(rays_vis_behind < 0.01);

        // ---- Test 4: Fullscreen fade-to-white / birth cutscene GTAO suppression ----
        // Build a 1280x720 depth buffer with a strong 90-degree wall/floor corner at y = GH * 0.60.
        float ty_c = (1.0f - 0.60f * 2.0f) * vy;
        float floor_y_c = 3.0f * ty_c;
        for (uint32_t y = 0; y < GH; y++) {
            float ty = (1.0f - ((float)y + 0.5f) / (float)GH * 2.0f) * vy;
            float d_m = (ty < ty_c) ? (floor_y_c / ty) : 3.0f;
            float zv = depth_meters_to_d24(d_m, near_u, far_u);
            for (uint32_t x = 0; x < GW; x++) gdepth[(size_t)y * GW + x] = zv;
        }
        FNVSceneFXConfig fcfg;
        memset(&fcfg, 0, sizeof fcfg);
        fcfg.gtao = 2;       // High GTAO, normal composite (debug_mode = 0)
        fnv_graphics_set_scene_fx(&fcfg);
        fnv_scene_fx_reset();

        uint8_t *cbuf4 = (uint8_t *)malloc((size_t)GW * GH * 4u);
        assert(cbuf4 != NULL);

        // Helper block: run one normal composite frame with cbuf4 -> gout
        void (^run_comp)(void) = ^{
            MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:GW height:GH mipmapped:NO];
            cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            cd.storageMode = MTLStorageModeShared;
            id<MTLTexture> ctex = [dev newTextureWithDescriptor:cd];
            [ctex replaceRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0 withBytes:cbuf4 bytesPerRow:GW * 4u];
            MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                          width:GW height:GH mipmapped:NO];
            dd.usage = MTLTextureUsageShaderRead;
            dd.storageMode = MTLStorageModeShared;
            id<MTLTexture> dtex = [dev newTextureWithDescriptor:dd];
            [dtex replaceRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0 withBytes:gdepth bytesPerRow:GW * sizeof(float)];
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            fnv_mtld3d_scene_hook((__bridge void *)dev, (__bridge void *)cb,
                                  (__bridge void *)ctex, (__bridge void *)dtex, NULL, &ginfo, NULL);
            [cb commit];
            [cb waitUntilCompleted];
            assert(cb.error == nil);
            [ctex getBytes:gout bytesPerRow:GW * 4u fromRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0];
        };

        uint32_t yc4 = (uint32_t)(GH * 0.60f);

        // 4a. Uniform fullscreen grey/white fade (210/255): zero AO silhouette over the 90-degree corner.
        memset(cbuf4, 210, (size_t)GW * GH * 4u);
        run_comp();
        int max_diff_4a = 0;
        for (uint32_t y = yc4 - 8u; y <= yc4 + 8u; y++) {
            for (uint32_t x = GW / 4u; x < (GW * 3u) / 4u; x += 4u) {
                int v = gout[((size_t)y * GW + x) * 4u + 1u];
                int d = abs(v - 210);
                if (d > max_diff_4a) max_diff_4a = d;
            }
        }
        printf("Test 4a (uniform fullscreen fade): max_corner_diff=%d/255\n", max_diff_4a);
        assert(max_diff_4a <= 3);

        // 4b. Red blood blotch on whiteout over the 90-degree corner: no AO darkening around/in the blotch.
        memset(cbuf4, 255, (size_t)GW * GH * 4u);
        for (uint32_t y = yc4 - 40u; y <= yc4 + 40u; y++) {
            for (uint32_t x = GW / 2u - 40u; x <= GW / 2u + 40u; x++) {
                int dx = (int)x - (int)(GW / 2u), dy = (int)y - (int)yc4;
                if (dx * dx + dy * dy <= 40 * 40) {
                    size_t idx = ((size_t)y * GW + x) * 4u;
                    cbuf4[idx + 0] = 70;  // B
                    cbuf4[idx + 1] = 70;  // G
                    cbuf4[idx + 2] = 255; // R
                    cbuf4[idx + 3] = 255;
                }
            }
        }
        run_comp();
        int min_r_blotch = 255, min_white = 255;
        for (uint32_t y = yc4 - 12u; y <= yc4 + 12u; y++) {
            for (uint32_t x = GW / 2u - 12u; x <= GW / 2u + 12u; x++) {
                int r = gout[((size_t)y * GW + x) * 4u + 2u];
                if (r < min_r_blotch) min_r_blotch = r;
            }
            for (uint32_t x = 100u; x <= 200u; x += 4u) {
                int wv = gout[((size_t)y * GW + x) * 4u + 1u];
                if (wv < min_white) min_white = wv;
            }
        }
        printf("Test 4b (blood blotch on whiteout): min_blotch_R=%d/255 min_white=%d/255\n",
               min_r_blotch, min_white);
        assert(min_r_blotch >= 250);
        assert(min_white >= 252);

        // 4c. Normal 3D interior control (wall 180 over floor 95): corner MUST still be darkened by GTAO.
        for (uint32_t y = 0; y < GH; y++) {
            uint8_t b = (y < yc4) ? 165u : 85u;
            uint8_t g = (y < yc4) ? 175u : 90u;
            uint8_t r = (y < yc4) ? 180u : 95u;
            for (uint32_t x = 0; x < GW; x++) {
                size_t idx = ((size_t)y * GW + x) * 4u;
                cbuf4[idx + 0] = b;
                cbuf4[idx + 1] = g;
                cbuf4[idx + 2] = r;
                cbuf4[idx + 3] = 255;
            }
        }
        run_comp();
        double corner_g_4c = 0.0;
        uint32_t cnt_4c = 0;
        for (uint32_t x = GW / 4u; x < (GW * 3u) / 4u; x += 4u) {
            corner_g_4c += (double)gout[((size_t)(yc4 - 2u) * GW + x) * 4u + 1u];
            cnt_4c++;
        }
        corner_g_4c /= (double)cnt_4c;
        printf("Test 4c (normal 3D interior control): wall_near_corner_G=%.1f/255 (orig 175)\n", corner_g_4c);
        assert(corner_g_4c < 162.0);

        // 4d. Dark Vault 101 interior control (wall 39/255 over floor 8/255): linear spread is only
        // ~0.018, but perceptual sRGB spread is 31/255 -> flat_fade MUST stay 0 and keep GTAO active.
        for (uint32_t y = 0; y < GH; y++) {
            uint8_t v = (y < yc4) ? 39u : 8u;
            for (uint32_t x = 0; x < GW; x++) {
                size_t idx = ((size_t)y * GW + x) * 4u;
                cbuf4[idx + 0] = v;
                cbuf4[idx + 1] = v;
                cbuf4[idx + 2] = v;
                cbuf4[idx + 3] = 255;
            }
        }
        run_comp();
        double corner_g_4d = 0.0;
        uint32_t cnt_4d = 0;
        for (uint32_t x = GW / 4u; x < (GW * 3u) / 4u; x += 4u) {
            corner_g_4d += (double)gout[((size_t)(yc4 - 2u) * GW + x) * 4u + 1u];
            cnt_4d++;
        }
        corner_g_4d /= (double)cnt_4d;
        printf("Test 4d (dark Vault interior control): wall_near_corner_G=%.1f/255 (orig 39)\n", corner_g_4d);
        assert(corner_g_4d < 35.0);

        // ---- Test 5: Low coffee table (0.42 m high, 1.2x0.7 m) on a rug at d=1.8 m ----
        // Close-range furniture overhangs must cast grounded AO onto the rug beneath them
        // (including the front underside) without darkening the open rug in front of the table.
        const uint32_t TW = 1600u, TH = 1000u;
        float *tdepth = (float *)malloc((size_t)TW * TH * sizeof(float));
        uint8_t *tout = (uint8_t *)malloc((size_t)TW * TH * 4u);
        assert(tdepth != NULL && tout != NULL);
        const float tvx = vy * ((float)TW / (float)TH);
        const float pitch = 35.0f * (float)M_PI / 180.0f;
        const float cp = cosf(pitch), sp = sinf(pitch);
        for (uint32_t py = 0; py < TH; py++) {
            float uv_y = ((float)py + 0.5f) / (float)TH;
            float ty = (1.0f - uv_y * 2.0f) * vy;
            for (uint32_t px = 0; px < TW; px++) {
                float uv_x = ((float)px + 0.5f) / (float)TW;
                float tx = (uv_x * 2.0f - 1.0f) * tvx;
                float rx = tx, ry = cp + ty * sp, rz = -sp + ty * cp;
                float best_t = 1e9f;
                if (rz < -1e-4f) {
                    float t = -1.5f / rz;
                    if (t > 0.1f && t < best_t) best_t = t;
                    float tt = (0.42f - 1.5f) / rz;
                    if (tt > 0.1f && tt < best_t) {
                        float hx = tt * rx, hy = tt * ry;
                        if (fabsf(hx) <= 0.60f && hy >= 1.35f && hy <= 2.05f) best_t = tt;
                    }
                }
                if (ry > 1e-4f) {
                    float tf = 1.35f / ry;
                    if (tf > 0.1f && tf < best_t) {
                        float hx = tf * rx, hz = 1.5f + tf * rz;
                        if (fabsf(hx) <= 0.60f && hz >= 0.37f && hz <= 0.42f) best_t = tf;
                    }
                }
                tdepth[(size_t)py * TW + px] = (best_t < 1e8f) ? depth_meters_to_d24(best_t, near_u, far_u) : 1.0f;
            }
        }
        Mtld3dSceneHookInfo tinfo = info;
        tinfo.width = TW;
        tinfo.height = TH;
        tinfo.cam_frustum[0] = -tvx;
        tinfo.cam_frustum[1] =  tvx;
        FNVSceneFXConfig tcfg;
        memset(&tcfg, 0, sizeof tcfg);
        tcfg.gtao = 2;
        tcfg.debug_mode = 1;
        fnv_graphics_set_scene_fx(&tcfg);
        fnv_scene_fx_reset();
        run_gtao_4k(dev, queue, tdepth, TW, TH, &tinfo, tout);
        float t_pts[3] = { 1.00f, 1.38f, 1.60f };
        float t_ao[3] = { 0 };
        for (int i = 0; i < 3; i++) {
            float wy = t_pts[i], wz = -1.5f;
            float vz = wy * cp - wz * sp;
            float vy_p = wy * sp + wz * cp;
            float uv_y = 0.5f - (vy_p / vz / vy) * 0.5f;
            uint32_t sy = (uint32_t)(uv_y * (float)TH);
            t_ao[i] = (float)tout[((size_t)sy * TW + TW / 2u) * 4u] / 255.0f;
        }
        printf("Test 5 (low coffee table on rug): open_rug=%.3f front_under=%.3f mid_under=%.3f\n",
               t_ao[0], t_ao[1], t_ao[2]);
        assert(t_ao[0] >= 0.95f);
        assert(t_ao[1] <= 0.85f);
        assert(t_ao[2] <= 0.65f);
        free(tdepth);
        free(tout);

        free(cbuf4);
        free(gdepth);
        free(gout);
        free(depth);
        free(out);
        puts("scenefx_gtao_test: PASS");
    }
    return 0;
}
