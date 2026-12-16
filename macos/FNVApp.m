#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreHaptics/CoreHaptics.h>
#import <GameController/GameController.h>
#import <CommonCrypto/CommonDigest.h>
#import <os/lock.h>
#import "FNVGameView.h"
#import "FNVOptions.h"
#import "FNVSurface.h"
#import "FNVPad.h"
#import "FNVLSFG.h"
#include "FNVDisplay.h"
#include <IOKit/graphics/IOGraphicsTypes.h>
#ifndef FNV_PROBE
#include "FNVNativeMedia.h"
#import "FNVModManager.h"
#import "FNVNexusClient.h"
#import "FNVReShade.h"
#endif
#include "input.h"
#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

static CAMetalLayer *screenLayer;
static NSView *hostMetalView;

// Native ReShade runtime & overlay (Stage R1C / R2B). Weak so probe builds,
// which do not link macos/FNVReShade.m, keep working unchanged.
extern int fnv_reshade_is_enabled(void) __attribute__((weak));
extern int fnv_reshade_effects_toggled(void) __attribute__((weak));
extern void fnv_reshade_set_effects_toggled(int on) __attribute__((weak));
extern int fnv_reshade_overlay_is_available(void) __attribute__((weak));
extern int fnv_reshade_overlay_is_visible(void) __attribute__((weak));
extern void fnv_reshade_overlay_toggle(void) __attribute__((weak));
extern void fnv_reshade_overlay_mouse_move(float x, float y) __attribute__((weak));
extern void fnv_reshade_overlay_mouse_button(int button, int down) __attribute__((weak));
extern void fnv_reshade_overlay_mouse_scroll(float dx, float dy) __attribute__((weak));
extern void fnv_reshade_overlay_key(int mac_keycode, int down, int mods) __attribute__((weak));
extern void fnv_reshade_overlay_char(unsigned int codepoint) __attribute__((weak));
extern void fnv_reshade_overlay_get_metrics(float *out_disp_w, float *out_disp_h, int *out_tex_w, int *out_tex_h) __attribute__((weak));

// Maps a mouse event to Dear ImGui overlay coordinates (io.DisplaySize space).
// The overlay is rendered into the drawable (texels = points * contentsScale) and
// may be letterboxed by kCAGravityResizeAspect, so view points are first mapped
// into the aspect-fit content rect and then scaled to the overlay display size.
// Returns NO when the view has no usable size.
static BOOL fnv_map_overlay_mouse(NSWindow *win, NSView *targetView, NSEvent *event, float *outX, float *outY) {
    if (!win || !targetView || !event || !outX || !outY) return NO;
    NSPoint winPt = (event.window == win) ? event.locationInWindow
                                          : [win convertPointFromScreen:NSEvent.mouseLocation];
    NSPoint pt = [targetView convertPoint:winPt fromView:nil];
    double bw = targetView.bounds.size.width, bh = targetView.bounds.size.height;
    if (bw <= 0.0 || bh <= 0.0) return NO;
    double vx = pt.x;
    double vy = targetView.isFlipped ? pt.y : (bh - pt.y);

    CAMetalLayer *ml = [targetView.layer isKindOfClass:[CAMetalLayer class]] ? (CAMetalLayer *)targetView.layer : nil;
    float dispW = 0.0f, dispH = 0.0f;
    int texW = 0, texH = 0;
    if (fnv_reshade_overlay_get_metrics) {
        fnv_reshade_overlay_get_metrics(&dispW, &dispH, &texW, &texH);
    }
    if (dispW <= 0.0f || dispH <= 0.0f) {
        if (ml && ml.drawableSize.width > 0 && ml.drawableSize.height > 0) {
            double s = (ml.contentsScale > 0.0) ? ml.contentsScale : 1.0;
            dispW = (float)(ml.drawableSize.width / s);
            dispH = (float)(ml.drawableSize.height / s);
            texW = (int)ml.drawableSize.width;
            texH = (int)ml.drawableSize.height;
        } else {
            dispW = (float)bw;
            dispH = (float)bh;
            texW = (int)bw;
            texH = (int)bh;
        }
    }

    double rx = 0.0, ry = 0.0, rw = bw, rh = bh;
    if (ml && [ml.contentsGravity isEqualToString:kCAGravityResizeAspect] && texW > 0 && texH > 0) {
        double viewAspect = bw / bh;
        double texAspect = (double)texW / (double)texH;
        if (texAspect > viewAspect) {
            rw = bw;
            rh = bw / texAspect;
            rx = 0.0;
            ry = (bh - rh) * 0.5;
        } else {
            rh = bh;
            rw = bh * texAspect;
            rx = (bw - rw) * 0.5;
            ry = 0.0;
        }
    }

    double u = (rw > 0.0) ? ((vx - rx) / rw) : 0.0;
    double v = (rh > 0.0) ? ((vy - ry) / rh) : 0.0;
    *outX = (float)(u * (double)dispW);
    *outY = (float)(v * (double)dispH);
    return YES;
}

static CGSize lockedDrawableSize;
static BOOL g_user_wanted_hud;

static BOOL userWantedMetalHud(void) {
    const char *envHud = getenv("MTL_HUD_ENABLED");
    if (envHud && envHud[0]) {
        return envHud[0] != '0';
    }
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud boolForKey:@"MetalForceHudEnabled"] ||
        [ud boolForKey:@"MetalHudEnabled"] ||
        [ud boolForKey:@"MetalHUDEnabled"] ||
        [ud boolForKey:@"MetalHUDForceEnabled"]) {
        return YES;
    }
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    if ([info[@"MetalHudEnabled"] boolValue] ||
        [info[@"MetalHUDEnabled"] boolValue]) {
        return YES;
    }
    return NO;
}

static void applyHudMode(CAMetalLayer *layer, NSString *mode) {
    if (!layer || ![layer respondsToSelector:@selector(setDeveloperHUDProperties:)]) return;
    NSDictionary *cur = layer.developerHUDProperties;
    NSMutableDictionary *next = cur ? [cur mutableCopy] : [NSMutableDictionary dictionary];
    next[@"mode"] = mode;
    layer.developerHUDProperties = next;
}

extern void fnv_display_configure_scaled(unsigned out_w, unsigned out_h, unsigned scale_pct);
extern void macbeth_scene_camera_set_scene_size(uint32_t w, uint32_t h) __attribute__((weak));
extern unsigned fnv_output_width(void);
extern unsigned fnv_output_height(void);
extern void fnv_display_set_refresh(int hz);
extern void fnv_graphics_configure(int upscaler, int aa);
// Native Metal SceneFX toggles (macos/FNVDisplay.c) and the mtld3d scene-hook sync. Both are weak so the
// probe build, which links neither FNVSceneFX.m nor the mtld3d bridge, keeps working unchanged.
extern void fnv_graphics_set_scene_fx(const FNVSceneFXConfig *cfg);
extern void d3d9_mtld3d_sync_scene_hook(void) __attribute__((weak));

@interface FNVMetalView : NSView
@end
@implementation FNVMetalView
- (CALayer *)makeBackingLayer { return [CAMetalLayer layer]; }
- (BOOL)wantsUpdateLayer { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (void)applyLockedDrawableSize {
    if (lockedDrawableSize.width > 0 && lockedDrawableSize.height > 0) {
        if ([self.layer isKindOfClass:[CAMetalLayer class]]) {
            CAMetalLayer *ml = (CAMetalLayer *)self.layer;
            if (!CGSizeEqualToSize(ml.drawableSize, lockedDrawableSize)) {
                ml.drawableSize = lockedDrawableSize;
            }
        }
        // Under mtld3d, presentation runs on an injected subview's CAMetalLayer. Clamp an
        // oversized scaled HiDPI backing drawable (e.g. 5120x2880 on a 4K external monitor)
        // down to the detected physical panel size without interfering with windowed sizes.
        for (NSView *subview in self.subviews) {
            if ([subview.layer isKindOfClass:[CAMetalLayer class]]) {
                CAMetalLayer *sml = (CAMetalLayer *)subview.layer;
                if (sml.drawableSize.width > lockedDrawableSize.width ||
                    sml.drawableSize.height > lockedDrawableSize.height) {
                    sml.drawableSize = lockedDrawableSize;
                }
            }
        }
    }
}
- (void)layout {
    [super layout];
    [self applyLockedDrawableSize];
}
- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self applyLockedDrawableSize];
}
- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [self applyLockedDrawableSize];
}
- (void)didAddSubview:(NSView *)subview {
    [super didAddSubview:subview];
    if ([subview.layer isKindOfClass:[CAMetalLayer class]]) {
        // mtld3d presents on this subview's CAMetalLayer; keep the underlying idle
        // backing layer out of the Metal HUD so only the active layer is tracked.
        if ([self.layer isKindOfClass:[CAMetalLayer class]]) {
            applyHudMode((CAMetalLayer *)self.layer, @"disabled");
        }
        if (!g_user_wanted_hud) {
            applyHudMode((CAMetalLayer *)subview.layer, @"disabled");
        }
        [self applyLockedDrawableSize];
    }
}
@end

static NSWindow *mainWindow;
static pthread_mutex_t activeLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t activeChanged = PTHREAD_COND_INITIALIZER;
static BOOL active = YES;

static pthread_mutex_t fullscreenLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t fullscreenDone = PTHREAD_COND_INITIALIZER;
static BOOL fullscreenTransitionPending = NO;

static void setFullscreenTransitionPending(BOOL pending) {
    pthread_mutex_lock(&fullscreenLock);
    fullscreenTransitionPending = pending;
    if (!pending) pthread_cond_broadcast(&fullscreenDone);
    pthread_mutex_unlock(&fullscreenLock);
}

static void waitForFullscreenTransition(void) {
    if (NSThread.isMainThread) return;
    pthread_mutex_lock(&fullscreenLock);
    if (fullscreenTransitionPending) {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_sec += 3;
        while (fullscreenTransitionPending) {
            if (pthread_cond_timedwait(&fullscreenDone, &fullscreenLock, &ts) == ETIMEDOUT) break;
        }
    }
    pthread_mutex_unlock(&fullscreenLock);
}

static void setActive(BOOL value) {
    pthread_mutex_lock(&activeLock);
    active = value;
    pthread_cond_broadcast(&activeChanged);
    pthread_mutex_unlock(&activeLock);
}

void fnv_wait_active(void) {
    pthread_mutex_lock(&activeLock);
    while (!active) pthread_cond_wait(&activeChanged, &activeLock);
    pthread_mutex_unlock(&activeLock);
}

static void onMain(dispatch_block_t work) {
    if (NSThread.isMainThread) work();
    else dispatch_sync(dispatch_get_main_queue(), work);
}

CAMetalLayer *fnv_surface(id<MTLDevice> device, CGSize size) {
    waitForFullscreenTransition();
    onMain(^{
        if (mainWindow) [mainWindow layoutIfNeeded];
        lockedDrawableSize = size;
        screenLayer.device = device;
        screenLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        // D3D9 renders in sRGB: tag the layer as sRGB so macOS color management does not
        // passthrough-stretch colors into the panel's wide-gamut (P3) / HDR primaries.
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (srgb) {
            screenLayer.colorspace = srgb;
            CFRelease(srgb);
        }
        screenLayer.framebufferOnly = NO;
        screenLayer.drawableSize = size;
        screenLayer.contentsGravity = kCAGravityResizeAspect;
        screenLayer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        int maxFps = fnv_display_max_fps();
        BOOL wantVsync = fnv_display_vsync() && (maxFps > 0 && maxFps <= fnv_display_refresh());
        screenLayer.displaySyncEnabled = wantVsync;
        screenLayer.maximumDrawableCount = 3;

        // Present one initial black frame on the main thread so injected Metal hooks (such as
        // Valve's Steam Overlay CMetalRenderer) run UpdateWindowBounds() synchronously before
        // their first RenderOverlay() instead of starting with hardcoded 1920x1200 bounds
        // off-thread and jumping DPI mid-notification.
        id<MTLCommandQueue> primeQueue = [device newCommandQueue];
        id<CAMetalDrawable> drawable = [screenLayer nextDrawable];
        if (primeQueue && drawable && drawable.texture) {
            id<MTLCommandBuffer> cmd = [primeQueue commandBuffer];
            if (cmd) {
                MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                rpd.colorAttachments[0].texture = drawable.texture;
                rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
                id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
                if (enc) [enc endEncoding];
                [cmd presentDrawable:drawable];
                [cmd commit];
                [cmd waitUntilScheduled];
            }
        }
    });
    return screenLayer;
}

void fnv_resize_surface(CGSize size) {
    onMain(^{
        lockedDrawableSize = size;
        screenLayer.drawableSize = size;
    });
}

void *fnv_host_view(void) {
    waitForFullscreenTransition();
    __block void *viewPtr = NULL;
    onMain(^{
        if (mainWindow) [mainWindow layoutIfNeeded];
        if (!hostMetalView) {
            NSRect r = NSMakeRect(0, 0, 960, 540);
            NSWindow *w = [[NSWindow alloc] initWithContentRect:r
                                                      styleMask:NSWindowStyleMaskTitled
                                                        backing:NSBackingStoreBuffered
                                                          defer:NO];
            NSView *v = [[NSView alloc] initWithFrame:r];
            w.contentView = v;
            hostMetalView = v;
        }
        viewPtr = (__bridge void *)hostMetalView;
    });
    return viewPtr;
}

// Query the physical panel pixel dimensions for the target NSScreen even when
// macOS uses a scaled HiDPI backing buffer (e.g. 1440x900@2x = 2880x1800 on
// a 2560x1600 physical Retina panel). Supports FNV_OUTPUT_WIDTH/HEIGHT and
// SKYRIM_OUTPUT_WIDTH/HEIGHT.
static void detectPhysicalDisplayPixels(NSScreen *screen,
                                        unsigned *outPanelW, unsigned *outPanelH,
                                        unsigned *outBackingW, unsigned *outBackingH) {
    CGFloat scale = screen ? screen.backingScaleFactor : 2.0;
    NSRect screenFrame = screen ? screen.frame : NSMakeRect(0, 0, 1280, 720);
    unsigned backW = (unsigned)llround(screenFrame.size.width * scale);
    unsigned backH = (unsigned)llround(screenFrame.size.height * scale);
    if (backW < 640) backW = 1280;
    if (backH < 480) backH = 720;

    unsigned panelW = backW;
    unsigned panelH = backH;

    if (screen) {
        NSNumber *num = screen.deviceDescription[@"NSScreenNumber"];
        CGDirectDisplayID did = num ? (CGDirectDisplayID)num.unsignedIntValue : CGMainDisplayID();
        double curAspect = 0.0;
        CGDisplayModeRef curMode = CGDisplayCopyDisplayMode(did);
        if (curMode) {
            size_t cw = CGDisplayModeGetPixelWidth(curMode);
            size_t ch = CGDisplayModeGetPixelHeight(curMode);
            if (cw >= 640 && ch >= 480) curAspect = (double)cw / (double)ch;
            CGDisplayModeRelease(curMode);
        }

        NSDictionary *opts = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
        CFArrayRef modes = CGDisplayCopyAllDisplayModes(did, (__bridge CFDictionaryRef)opts);
        if (modes) {
            CFIndex count = CFArrayGetCount(modes);
            if (count > 0) {
                FNVDisplayModeDesc *descs = (FNVDisplayModeDesc *)calloc((size_t)count, sizeof(FNVDisplayModeDesc));
                if (descs) {
                    size_t n = 0;
                    for (CFIndex i = 0; i < count; i++) {
                        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
                        if (!m) continue;
                        descs[n].logical_w = (unsigned)CGDisplayModeGetWidth(m);
                        descs[n].logical_h = (unsigned)CGDisplayModeGetHeight(m);
                        descs[n].pixel_w = (unsigned)CGDisplayModeGetPixelWidth(m);
                        descs[n].pixel_h = (unsigned)CGDisplayModeGetPixelHeight(m);
                        descs[n].is_native = (CGDisplayModeGetIOFlags(m) & kDisplayModeNativeFlag) ? 1 : 0;
                        n++;
                    }
                    fnv_select_physical_panel_size(descs, n, curAspect, backW, backH, &panelW, &panelH);
                    free(descs);
                }
            }
            CFRelease(modes);
        }
    }

    const char *envW = getenv("SKYRIM_OUTPUT_WIDTH");
    if (!envW || !envW[0]) envW = getenv("FNV_OUTPUT_WIDTH");
    const char *envH = getenv("SKYRIM_OUTPUT_HEIGHT");
    if (!envH || !envH[0]) envH = getenv("FNV_OUTPUT_HEIGHT");
    if (envW && envH) {
        unsigned ow = (unsigned)strtoul(envW, NULL, 10);
        unsigned oh = (unsigned)strtoul(envH, NULL, 10);
        if (ow >= 640 && ow <= 16384 && oh >= 480 && oh <= 16384) {
            panelW = ow;
            panelH = oh;
        }
    }

    if (outPanelW) *outPanelW = panelW;
    if (outPanelH) *outPanelH = panelH;
    if (outBackingW) *outBackingW = backW;
    if (outBackingH) *outBackingH = backH;
}

// Native macOS fullscreen (toggleFullScreen:) confines the window below the camera housing
// (screen.frame.size.height - safeAreaInsets.top) on notched MacBooks. Rendering at the full
// panel height causes CAMetalLayer's aspect-fit gravity to add left/right pillarbox bars, and
// Skyrim's top-center compass could sit behind the notch if left unadjusted. Matching the usable
// below-notch aspect for all games eliminates side bars at any display scaling and keeps top HUD
// elements clear while leaving the housing strip black. FNV_NOTCH_SAFE=0/1 overrides.
static BOOL notchSafeWanted(void) {
    const char *env = getenv("FNV_NOTCH_SAFE");
    if (env && env[0]) return env[0] != '0';
    return YES;
}

// An explicit output resolution (FNV_OUTPUT_WIDTH/HEIGHT) is a deliberate choice; leave it alone.
static BOOL outputSizeOverridden(void) {
    const char *w = getenv("SKYRIM_OUTPUT_WIDTH");
    if (!w || !w[0]) w = getenv("FNV_OUTPUT_WIDTH");
    const char *h = getenv("SKYRIM_OUTPUT_HEIGHT");
    if (!h || !h[0]) h = getenv("FNV_OUTPUT_HEIGHT");
    return (w && w[0]) || (h && h[0]);
}

// Height of the camera housing in points: the screen's safe-area inset, or FNV_NOTCH_SIM_PX
// (pixels) on Macs without a notch, so the layout can be exercised and screenshotted everywhere.
static CGFloat notchTopInsetPoints(NSScreen *screen) {
    if (!screen) return 0;
    const char *sim = getenv("FNV_NOTCH_SIM_PX");
    if (sim && sim[0]) {
        double px = strtod(sim, NULL);
        CGFloat scale = screen.backingScaleFactor > 0 ? screen.backingScaleFactor : 2.0;
        return px > 0 ? (CGFloat)(px / scale) : 0;
    }
    CGFloat top = 0;
    if (@available(macOS 12.0, *)) top = screen.safeAreaInsets.top;
    if (!(top >= 4)) return 0;
    return ceil(MIN(top, (CGFloat)80));
}

// macOS virtual key code -> DirectInput scancode (DIK_*)
static const uint8_t mac2dik[128] = {
    [0x00] = 0x1E, [0x01] = 0x1F, [0x02] = 0x20, [0x03] = 0x21, [0x04] = 0x23, [0x05] = 0x22, [0x06] = 0x2C, [0x07] = 0x2D,
    [0x08] = 0x2E, [0x09] = 0x2F, [0x0B] = 0x30, [0x0C] = 0x10, [0x0D] = 0x11, [0x0E] = 0x12, [0x0F] = 0x13, [0x10] = 0x15,
    [0x11] = 0x14, [0x12] = 0x02, [0x13] = 0x03, [0x14] = 0x04, [0x15] = 0x05, [0x16] = 0x07, [0x17] = 0x06, [0x18] = 0x0D,
    [0x19] = 0x0A, [0x1A] = 0x08, [0x1B] = 0x0C, [0x1C] = 0x09, [0x1D] = 0x0B, [0x1E] = 0x1B, [0x1F] = 0x18, [0x20] = 0x16,
    [0x21] = 0x1A, [0x22] = 0x17, [0x23] = 0x19, [0x24] = 0x1C, [0x25] = 0x26, [0x26] = 0x24, [0x27] = 0x28, [0x28] = 0x25,
    [0x29] = 0x27, [0x2A] = 0x2B, [0x2B] = 0x33, [0x2C] = 0x35, [0x2D] = 0x31, [0x2E] = 0x32, [0x2F] = 0x34, [0x30] = 0x0F,
    [0x31] = 0x39, [0x32] = 0x29, [0x33] = 0x0E, [0x35] = 0x01, [0x37] = 0xDB, [0x38] = 0x2A, [0x39] = 0x3A, [0x3A] = 0x38,
    [0x3B] = 0x1D, [0x3C] = 0x36, [0x3D] = 0xB8, [0x3E] = 0x9D, [0x41] = 0x53, [0x43] = 0x37, [0x45] = 0x4E, [0x4B] = 0xB5,
    [0x4C] = 0x9C, [0x4E] = 0x4A, [0x52] = 0x52, [0x53] = 0x4F, [0x54] = 0x50, [0x55] = 0x51, [0x56] = 0x4B, [0x57] = 0x4C,
    [0x58] = 0x4D, [0x59] = 0x47, [0x5B] = 0x48, [0x5C] = 0x49, [0x60] = 0x3F, [0x61] = 0x40, [0x62] = 0x41, [0x63] = 0x3D,
    [0x64] = 0x42, [0x65] = 0x43, [0x67] = 0x57, [0x6D] = 0x44, [0x6F] = 0x58, [0x72] = 0xD2, [0x73] = 0xC7, [0x74] = 0xC9,
    [0x75] = 0xD3, [0x76] = 0x3E, [0x77] = 0xCF, [0x78] = 0x3C, [0x79] = 0xD1, [0x7A] = 0x3B, [0x7B] = 0xCB, [0x7C] = 0xCD,
    [0x7D] = 0xD0, [0x7E] = 0xC8,
};

#ifndef FNV_PROBE
void FNVApplyIniSettings(NSMutableArray<NSString *> *lines,
                         NSDictionary<NSString *, NSDictionary *> *settings) {
    for (NSString *section in settings) {
        NSDictionary *keys = settings[section];
        NSMutableSet *pending = [NSMutableSet setWithArray:keys.allKeys];
        BOOL inside = NO;
        NSInteger insert = -1;
        for (NSUInteger i = 0; i < lines.count; i++) {
            NSString *line = [lines[i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if ([line hasPrefix:@"["] && [line hasSuffix:@"]"]) {
                if (inside && insert < 0) insert = (NSInteger)i;
                inside = [[[line substringWithRange:NSMakeRange(1, line.length - 2)] lowercaseString] isEqualToString:section];
            } else if (inside) {
                NSRange equal = [line rangeOfString:@"="];
                if (equal.location != NSNotFound) {
                    NSString *key = [[[line substringToIndex:equal.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] lowercaseString];
                    NSArray *value = keys[key];
                    if (value) {
                        lines[i] = [NSString stringWithFormat:@"%@=%@", value[0], value[1]];
                        [pending removeObject:key];
                    }
                }
            }
        }
        if (pending.count > 0) {
            if (insert < 0) {
                insert = (NSInteger)lines.count;
                if (!inside) {
                    [lines addObject:[NSString stringWithFormat:@"[%@]", section]];
                    insert++;
                }
            }
            for (NSString *key in pending) {
                NSArray *value = keys[key];
                [lines insertObject:[NSString stringWithFormat:@"%@=%@", value[0], value[1]] atIndex:(NSUInteger)insert++];
            }
        }
    }
}

static NSString *exeHash(NSURL *url) {
    NSInputStream *stream = [NSInputStream inputStreamWithURL:url];
    CC_SHA256_CTX hash;
    CC_SHA256_Init(&hash);
    [stream open];
    uint8_t buffer[16384];
    NSInteger n;
    while ((n = [stream read:buffer maxLength:sizeof buffer]) > 0)
        CC_SHA256_Update(&hash, buffer, (CC_LONG)n);
    [stream close];
    if (n < 0) return nil;
    uint8_t bytes[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(bytes, &hash);
    NSMutableString *result = [NSMutableString string];
    for (size_t i = 0; i < sizeof bytes; ++i) [result appendFormat:@"%02x", bytes[i]];
    return result;
}
#endif

@interface FNVHapticMotor : NSObject {
    os_unfair_lock _stateLock;
    BOOL _engineStarted;
    BOOL _playing;
    BOOL _needsRebuild;
}
@property (nonatomic, strong) CHHapticEngine *engine;
@property (nonatomic, strong) CHHapticPattern *pattern;
@property (nonatomic, strong) id<CHHapticPatternPlayer> player;
@property (nonatomic, copy) GCHapticsLocality locality;
@property (nonatomic) BOOL loggedRuntimeError;
- (instancetype)initWithController:(GCController *)controller
                          locality:(GCHapticsLocality)locality
                         sharpness:(float)sharpness;
- (void)setIntensity:(float)intensity;
- (void)shutdown;
@end

@implementation FNVHapticMotor
- (instancetype)initWithController:(GCController *)controller
                          locality:(GCHapticsLocality)locality
                         sharpness:(float)sharpness {
    self = [super init];
    if (!self) return nil;
    _stateLock = OS_UNFAIR_LOCK_INIT;
    if (!controller.haptics) return nil;
    const char *locName = locality.UTF8String ?: "unknown";
    CHHapticEngine *engine = [controller.haptics createEngineWithLocality:locality];
    if (!engine) {
        fprintf(stderr, "[haptics] createEngineWithLocality(%s) returned nil\n", locName);
        return nil;
    }
    engine.playsHapticsOnly = YES;
    __weak typeof(self) weakSelf = self;
    engine.resetHandler = ^{
        FNVHapticMotor *s = weakSelf;
        if (!s) return;
        os_unfair_lock_lock(&s->_stateLock);
        s->_engineStarted = NO;
        s->_playing = NO;
        s->_needsRebuild = YES;
        os_unfair_lock_unlock(&s->_stateLock);
    };
    engine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
        (void)reason;
        FNVHapticMotor *s = weakSelf;
        if (!s) return;
        os_unfair_lock_lock(&s->_stateLock);
        s->_engineStarted = NO;
        s->_playing = NO;
        os_unfair_lock_unlock(&s->_stateLock);
    };
    CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f];
    CHHapticEventParameter *pShp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:sharpness];
    CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                      parameters:@[pInt, pShp]
                                                    relativeTime:0.0
                                                        duration:GCHapticDurationInfinite];
    NSError *err = nil;
    CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&err];
    if (!pat) {
        fprintf(stderr, "[haptics] CHHapticPattern(%s) failed: %s\n",
                locName, err ? err.localizedDescription.UTF8String : "unknown");
        return nil;
    }
    id<CHHapticPatternPlayer> player = [engine createPlayerWithPattern:pat error:&err];
    if (!player) {
        fprintf(stderr, "[haptics] createPlayerWithPattern(%s) failed: %s\n",
                locName, err ? err.localizedDescription.UTF8String : "unknown");
        return nil;
    }
    _engine = engine;
    _pattern = pat;
    _player = player;
    _locality = [locality copy];
    return self;
}

- (void)setIntensity:(float)intensity {
    if (intensity < 0.0f) intensity = 0.0f;
    if (intensity > 1.0f) intensity = 1.0f;
    if (!self.engine) return;

    os_unfair_lock_lock(&_stateLock);
    BOOL started = _engineStarted;
    BOOL playing = _playing;
    BOOL needsRebuild = _needsRebuild;
    _needsRebuild = NO;
    os_unfair_lock_unlock(&_stateLock);

    if (needsRebuild) {
        self.player = nil;
        playing = NO;
    }

    if (intensity <= 0.001f) {
        if (playing && self.player) {
            [self.player stopAtTime:CHHapticTimeImmediate error:nil];
        }
        os_unfair_lock_lock(&_stateLock);
        _playing = NO;
        os_unfair_lock_unlock(&_stateLock);
        return;
    }

    const char *locName = self.locality.UTF8String ?: "unknown";
    for (int attempt = 0; attempt < 2; ++attempt) {
        NSError *err = nil;
        if (!started) {
            if (![self.engine startAndReturnError:&err]) {
                if (!self.loggedRuntimeError) {
                    fprintf(stderr, "[haptics] startAndReturnError(%s) failed: %s\n",
                            locName, err ? err.localizedDescription.UTF8String : "unknown");
                    self.loggedRuntimeError = YES;
                }
                return;
            }
            started = YES;
            os_unfair_lock_lock(&_stateLock);
            _engineStarted = YES;
            os_unfair_lock_unlock(&_stateLock);
        }
        if (!self.player) {
            self.player = [self.engine createPlayerWithPattern:self.pattern error:&err];
            if (!self.player) {
                if (!self.loggedRuntimeError) {
                    fprintf(stderr, "[haptics] recreate player(%s) failed: %s\n",
                            locName, err ? err.localizedDescription.UTF8String : "unknown");
                    self.loggedRuntimeError = YES;
                }
                return;
            }
            playing = NO;
        }
        CHHapticDynamicParameter *dyn = [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl
                                                                                        value:intensity
                                                                                 relativeTime:0.0];
        BOOL ok = YES;
        if (!playing) {
            // Set intensity before starting to avoid a full-strength initial burst, then reinforce
            // right after start in case startAtTime resets dynamic parameters.
            ok = [self.player sendParameters:@[dyn] atTime:CHHapticTimeImmediate error:&err] &&
                 [self.player startAtTime:CHHapticTimeImmediate error:&err] &&
                 [self.player sendParameters:@[dyn] atTime:CHHapticTimeImmediate error:&err];
            if (ok) {
                os_unfair_lock_lock(&_stateLock);
                _playing = YES;
                os_unfair_lock_unlock(&_stateLock);
                self.loggedRuntimeError = NO;
                return;
            }
        } else {
            ok = [self.player sendParameters:@[dyn] atTime:CHHapticTimeImmediate error:&err];
            if (ok) {
                self.loggedRuntimeError = NO;
                return;
            }
        }

        os_unfair_lock_lock(&_stateLock);
        _engineStarted = NO;
        _playing = NO;
        os_unfair_lock_unlock(&_stateLock);
        started = NO;
        playing = NO;
        self.player = nil;
        if (attempt == 1 && !self.loggedRuntimeError) {
            fprintf(stderr, "[haptics] playback(%s) failed: %s\n",
                    locName, err ? err.localizedDescription.UTF8String : "unknown");
            self.loggedRuntimeError = YES;
        }
    }
}

- (void)shutdown {
    os_unfair_lock_lock(&_stateLock);
    BOOL started = _engineStarted;
    BOOL playing = _playing;
    _engineStarted = NO;
    _playing = NO;
    _needsRebuild = NO;
    os_unfair_lock_unlock(&_stateLock);

    self.engine.resetHandler = nil;
    self.engine.stoppedHandler = nil;
    if (playing && self.player) {
        [self.player stopAtTime:CHHapticTimeImmediate error:nil];
    }
    if (started && self.engine) {
        [self.engine stopWithCompletionHandler:nil];
    }
    self.player = nil;
    self.pattern = nil;
    self.engine = nil;
}
@end

@interface FNVGameWindow : NSWindow
@property (nonatomic) BOOL allowUnconstrainedFrame;
@end

@implementation FNVGameWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen {
    if (self.allowUnconstrainedFrame) return frameRect;
    return [super constrainFrameRect:frameRect toScreen:screen];
}
@end

@interface AppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate> {
    double _mouseAccumX;
    double _mouseAccumY;
    NSPoint _capturedAnchor;
    BOOL _hasCapturedAnchor;
    BOOL _swallowNextLeftMouseUp;
    BOOL _suppressActivationClick;
    CFTimeInterval _activationTime;
}
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) FNVMetalView *metalView;
@property (nonatomic, strong) FNVGameView *gameContainer;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSTimer *padTimer;
@property (nonatomic, strong) GCController *hapticController;
@property (nonatomic, strong) FNVHapticMotor *leftMotor;
@property (nonatomic, strong) FNVHapticMotor *rightMotor;
@property (nonatomic) BOOL hapticDualMotor;
@property (nonatomic) BOOL cursorCaptured;
@property (nonatomic) BOOL borderlessFullscreen;
@property (nonatomic) id eventMonitor;
#ifndef FNV_PROBE
@property (nonatomic, strong) FNVOptionsController *optionsController;
@property (nonatomic, strong) NSWindow *optionsWindow;
// nxm:// links (Phase 3A). openURLs: can arrive before applicationDidFinishLaunching:; those are
// queued and replayed once the launcher exists.
@property (nonatomic, strong) NSMutableArray<NSURL *> *pendingNxmURLs;
@property (nonatomic) BOOL appLaunched;
// A cold start caused *only* by nxm:// links for another game: hand them off and quit instead of
// flashing this game's launcher.
@property (nonatomic) BOOL forwardedForeignNxmOnly;
@property (nonatomic) unsigned nativeW;
@property (nonatomic) unsigned nativeH;
@property (nonatomic) unsigned fullPanelH;
@property (nonatomic) CGFloat screenScale;
@property (nonatomic, strong) NSURL *logDir;
@property (nonatomic, strong) NSURL *logURL;
@property (nonatomic) BOOL gameLaunched;
#endif
@end

@implementation AppDelegate

- (void)setupMenus {
    NSMenu *bar = [NSMenu new];
    NSMenuItem *appMenuItem = [NSMenuItem new];
    [bar addItem:appMenuItem];

    NSMenu *appMenu = [NSMenu new];
    NSString *title = GAME_TITLE;
    [appMenu addItemWithTitle:[@"About " stringByAppendingString:title]
                       action:@selector(orderFrontStandardAboutPanel:)
                keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:[@"Hide " stringByAppendingString:title]
                       action:@selector(hide:)
                keyEquivalent:@"h"];
#ifndef FNV_PROBE
    [appMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *optItem = [appMenu addItemWithTitle:@"Show Options on Next Launch"
                                             action:@selector(enableOptionsOnNextLaunch:)
                                      keyEquivalent:@""];
    optItem.target = self;
#endif
    NSMenuItem *quitItem = [appMenu addItemWithTitle:[@"Quit " stringByAppendingString:title]
                                              action:@selector(terminate:)
                                       keyEquivalent:@"q"];
    quitItem.target = NSApp;
    appMenuItem.submenu = appMenu;

    // A standard Edit menu is what gives NSTextField / NSSecureTextField / NSTextView their
    // Cmd+Z/X/C/V/A key equivalents: the items carry no target, so AppKit routes them to the
    // First Responder (the focused field) in every window, launcher and Mod Manager alike.
    NSMenuItem *editMenuItem = [NSMenuItem new];
    [bar addItem:editMenuItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"Z"];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    editMenuItem.submenu = editMenu;

    NSMenuItem *viewMenuItem = [NSMenuItem new];
    [bar addItem:viewMenuItem];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
    NSMenuItem *fsItem = [viewMenu addItemWithTitle:@"Toggle Full Screen"
                                             action:@selector(toggleFullScreen:)
                                      keyEquivalent:@"f"];
    fsItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagCommand;
    viewMenuItem.submenu = viewMenu;

    NSApp.mainMenu = bar;
}

- (BOOL)hasVisibleHudPanel {
    for (NSWindow *w in NSApp.windows) {
        if (w == self.window) continue;
#ifndef FNV_PROBE
        if (w == self.optionsWindow) continue;   // probe builds have no launcher window
#endif
        if (!w.isVisible || w.ignoresMouseEvents) continue;
        if (w.frame.size.width < 150.0 || w.frame.size.height < 100.0) continue;
        NSString *cls = NSStringFromClass(w.class);
        if ([cls containsString:@"Toolbar"] || [cls containsString:@"Menu"] ||
            [cls containsString:@"StatusBar"] || [cls containsString:@"ToolTip"]) continue;
        return YES;
    }
    return NO;
}

- (BOOL)shouldCaptureCursor {
    if ([self hasVisibleHudPanel]) return NO;
    if (fnv_reshade_overlay_is_visible && fnv_reshade_overlay_is_visible()) return NO;
    return self.window != nil && self.window.isKeyWindow && NSApp.isActive && !self.window.isMiniaturized;
}

- (void)warpCursorToWindowCenter {
    if (!self.window) return;
    NSRect wf = self.window.frame;
    NSPoint centerAppKit = NSMakePoint(NSMidX(wf), NSMidY(wf));
    CGFloat primaryH = CGDisplayBounds(CGMainDisplayID()).size.height;
    CGPoint centerCG = CGPointMake(centerAppKit.x, primaryH - centerAppKit.y);
    CGWarpMouseCursorPosition(centerCG);
    _capturedAnchor = NSEvent.mouseLocation;
    _hasCapturedAnchor = YES;
}

- (void)setCursorCapture:(BOOL)capture {
    if (_cursorCaptured == capture) return;
    _cursorCaptured = capture;
    _mouseAccumX = 0.0;
    _mouseAccumY = 0.0;
    if (capture) {
        [self warpCursorToWindowCenter];
        CGAssociateMouseAndMouseCursorPosition(false);
        [NSCursor hide];
    } else {
        _hasCapturedAnchor = NO;
        CGAssociateMouseAndMouseCursorPosition(true);
        [NSCursor unhide];
    }
}

- (void)teardownHaptics {
    [self.leftMotor shutdown];
    [self.rightMotor shutdown];
    self.leftMotor = nil;
    self.rightMotor = nil;
    self.hapticController = nil;
    self.hapticDualMotor = NO;
}

- (void)ensureHapticsForController:(GCController *)controller {
    if (controller == self.hapticController) return;
    [self teardownHaptics];
    if (!controller) return;
    const char *vendor = controller.vendorName.UTF8String ?: "unknown";
    const char *cat = controller.productCategory.UTF8String ?: "unknown";
    if (!controller.haptics) {
        fprintf(stderr, "[haptics] controller '%s' (%s) reports no haptics support\n", vendor, cat);
        self.hapticController = controller;
        return;
    }
    NSSet<GCHapticsLocality> *locs = controller.haptics.supportedLocalities;
    if ([locs containsObject:GCHapticsLocalityLeftHandle] && [locs containsObject:GCHapticsLocalityRightHandle]) {
        FNVHapticMotor *lm = [[FNVHapticMotor alloc] initWithController:controller locality:GCHapticsLocalityLeftHandle sharpness:0.2f];
        FNVHapticMotor *rm = [[FNVHapticMotor alloc] initWithController:controller locality:GCHapticsLocalityRightHandle sharpness:0.85f];
        if (lm && rm) {
            self.leftMotor = lm;
            self.rightMotor = rm;
            self.hapticDualMotor = YES;
        } else {
            [lm shutdown];
            [rm shutdown];
        }
    }
    if (!self.hapticDualMotor) {
        self.leftMotor = [[FNVHapticMotor alloc] initWithController:controller locality:GCHapticsLocalityDefault sharpness:0.4f];
    }
    if (self.hapticDualMotor) {
        fprintf(stderr, "[haptics] dual-motor haptics ready for '%s' (%s)\n", vendor, cat);
    } else if (self.leftMotor) {
        fprintf(stderr, "[haptics] single-motor haptics ready for '%s' (%s)\n", vendor, cat);
    } else {
        fprintf(stderr, "[haptics] failed to initialize haptics for '%s' (%s)\n", vendor, cat);
    }
    self.hapticController = controller;
}

- (void)updateRumbleForController:(GCController *)controller {
    if (!controller) {
        if (self.hapticController) [self teardownHaptics];
        return;
    }
    if (self.hapticController && controller != self.hapticController) {
        [self teardownHaptics];
    }
    uint16_t l = 0, r = 0;
    if (!fnv_pad_consume_rumble(&l, &r)) return;
    if (l == 0 && r == 0 && !self.hapticController) return;
    [self ensureHapticsForController:controller];
    float lf = (float)l / 65535.0f;
    float rf = (float)r / 65535.0f;
    if (self.hapticDualMotor) {
        [self.leftMotor setIntensity:lf];
        [self.rightMotor setIntensity:rf];
    } else {
        [self.leftMotor setIntensity:fmaxf(lf, rf)];
    }
}

- (void)releaseAllInputs {
    _mouseAccumX = 0.0;
    _mouseAccumY = 0.0;
    for (int i = 0; i < 8; ++i) input_mouse_button(i, 0);
    for (int dik = 1; dik < 256; ++dik) input_key(dik, 0);
    fnv_pad_reset();
    [self.leftMotor setIntensity:0.0f];
    [self.rightMotor setIntensity:0.0f];
}

- (void)handleEvent:(NSEvent *)e {
    switch (e.type) {
    case NSEventTypeKeyDown:
    case NSEventTypeKeyUp: {
        if (e.modifierFlags & NSEventModifierFlagCommand) return;
        if (e.keyCode < 128 && mac2dik[e.keyCode]) {
            input_key(mac2dik[e.keyCode], e.type == NSEventTypeKeyDown);
        }
        return;
    }
    case NSEventTypeFlagsChanged: {
        NSEventModifierFlags f = e.modifierFlags;
        input_key(0x2A, (f & NSEventModifierFlagShift) != 0);
        input_key(0x1D, (f & NSEventModifierFlagControl) != 0);
        input_key(0x38, (f & NSEventModifierFlagOption) != 0);
        input_key(0x3A, (f & NSEventModifierFlagCapsLock) != 0);
        return;
    }
    case NSEventTypeMouseMoved:
    case NSEventTypeLeftMouseDragged:
    case NSEventTypeRightMouseDragged:
    case NSEventTypeOtherMouseDragged:
        if (!_cursorCaptured && [self shouldCaptureCursor]) {
            // Re-capture automatically if a transient system overlay/notification dismissed
            // without re-firing windowDidBecomeKey (in windowed mode, only inside the game view).
            if (self.gameContainer.fullscreenMode ||
                (self.metalView && NSPointInRect(e.locationInWindow, self.metalView.frame))) {
                [self setCursorCapture:YES];
            }
        }
        if (_cursorCaptured) {
            // Self-heal if macOS WindowServer silently broke cursor dissociation (e.g. notification banner).
            if (_hasCapturedAnchor && [self shouldCaptureCursor]) {
                NSPoint cur = NSEvent.mouseLocation;
                if (fabs(cur.x - _capturedAnchor.x) > 4.0 || fabs(cur.y - _capturedAnchor.y) > 4.0) {
                    [self warpCursorToWindowCenter];
                    CGAssociateMouseAndMouseCursorPosition(false);
                }
            }
            _mouseAccumX += (double)e.deltaX;
            _mouseAccumY += (double)e.deltaY;
            int dx = (int)trunc(_mouseAccumX);
            int dy = (int)trunc(_mouseAccumY);
            if (dx != 0 || dy != 0) {
                _mouseAccumX -= (double)dx;
                _mouseAccumY -= (double)dy;
                input_mouse_move(dx, dy);
            }
        }
        return;
    case NSEventTypeLeftMouseDown:
        if (!_cursorCaptured) {
            if (self.window.isKeyWindow || (NSApp.isActive && self.gameContainer.fullscreenMode)) {
                [self setCursorCapture:YES];
                _swallowNextLeftMouseUp = YES;
            }
            return;
        }
        if (_suppressActivationClick) {
            _suppressActivationClick = NO;
            if (CACurrentMediaTime() - _activationTime < 0.08) {
                _swallowNextLeftMouseUp = YES;
                return;
            }
        }
        input_mouse_button(0, 1);
        return;
    case NSEventTypeLeftMouseUp:
        if (_swallowNextLeftMouseUp) {
            _swallowNextLeftMouseUp = NO;
            return;
        }
        input_mouse_button(0, 0);
        return;
    case NSEventTypeRightMouseDown:
        input_mouse_button(1, 1);
        return;
    case NSEventTypeRightMouseUp:
        input_mouse_button(1, 0);
        return;
    case NSEventTypeOtherMouseDown:
        input_mouse_button((int)e.buttonNumber, 1);
        return;
    case NSEventTypeOtherMouseUp:
        input_mouse_button((int)e.buttonNumber, 0);
        return;
    case NSEventTypeScrollWheel: {
        CGFloat dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 10.0 : e.scrollingDeltaY * 120.0;
        input_mouse_wheel((int)lround(dy));
        return;
    }
    default:
        return;
    }
}

- (void)pollControllers {
    GCController *activeController = nil;
    GCExtendedGamepad *pad = nil;
    for (GCController *controller in GCController.controllers) {
        if (controller.extendedGamepad) {
            activeController = controller;
            pad = controller.extendedGamepad;
            break;
        }
    }
    FNVPadState state = {0};
    if (pad) {
        state.lx = (int16_t)lround(pad.leftThumbstick.xAxis.value * 32767.0);
        state.ly = (int16_t)lround(pad.leftThumbstick.yAxis.value * 32767.0);
        state.rx = (int16_t)lround(pad.rightThumbstick.xAxis.value * 32767.0);
        state.ry = (int16_t)lround(pad.rightThumbstick.yAxis.value * 32767.0);
        state.left_trigger = (uint8_t)lround(pad.leftTrigger.value * 255.0);
        state.right_trigger = (uint8_t)lround(pad.rightTrigger.value * 255.0);
        if (pad.dpad.up.isPressed) state.buttons |= 0x0001;
        if (pad.dpad.down.isPressed) state.buttons |= 0x0002;
        if (pad.dpad.left.isPressed) state.buttons |= 0x0004;
        if (pad.dpad.right.isPressed) state.buttons |= 0x0008;
        if (pad.buttonMenu.isPressed) state.buttons |= 0x0010;
        if (pad.buttonOptions.isPressed) state.buttons |= 0x0020;
        if (pad.leftThumbstickButton.isPressed) state.buttons |= 0x0040;
        if (pad.rightThumbstickButton.isPressed) state.buttons |= 0x0080;
        if (pad.leftShoulder.isPressed) state.buttons |= 0x0100;
        if (pad.rightShoulder.isPressed) state.buttons |= 0x0200;
        if (pad.buttonA.isPressed) state.buttons |= 0x1000;
        if (pad.buttonB.isPressed) state.buttons |= 0x2000;
        if (pad.buttonX.isPressed) state.buttons |= 0x4000;
        if (pad.buttonY.isPressed) state.buttons |= 0x8000;
    }
    fnv_pad_physical_state(&state, pad != nil);
    [self updateRumbleForController:activeController];
}

- (void)showStatus:(NSString *)message {
    self.statusLabel.stringValue = message ?: @"";
    self.statusLabel.hidden = (message == nil || message.length == 0);
}

#ifndef FNV_PROBE
- (void)enableOptionsOnNextLaunch:(id)sender {
    (void)sender;
    [self.optionsController enableOptionsOnNextLaunch];
}
#endif

- (void)setupGameWindowWithDisplayMode:(FNVDisplayMode)mode scale:(CGFloat)scale screen:(NSScreen *)screen {
    const char *headlessEnv = getenv("FNV_HEADLESS");
    BOOL isHeadless = (headlessEnv && headlessEnv[0] && headlessEnv[0] != '0');
    BOOL borderless = (mode == FNVDisplayModeBorderlessFullscreen && !isHeadless);
    BOOL nativeFullscreen = (mode == FNVDisplayModeFullscreen && !isHeadless);
    self.borderlessFullscreen = borderless;

    NSRect winRect;
    NSWindowStyleMask style;
    if (borderless) {
        winRect = screen ? screen.frame : NSMakeRect(0, 0, 1280, 720);
        style = NSWindowStyleMaskBorderless;
    } else {
        NSRect vis = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1280, 720);
        unsigned outW = fnv_output_width() ?: fnv_display_width();
        unsigned outH = fnv_output_height() ?: fnv_display_height();
        CGFloat w = outW / scale;
        CGFloat h = outH / scale;
        CGFloat fit = MIN(0.88, MIN(vis.size.width / w, (vis.size.height - 28.0) / h));
        winRect = NSMakeRect(0, 0, floor(w * fit), floor(h * fit));
        style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
    }

    FNVGameWindow *win = [[FNVGameWindow alloc] initWithContentRect:winRect
                                                          styleMask:style
                                                            backing:NSBackingStoreBuffered
                                                              defer:NO];
    win.allowUnconstrainedFrame = borderless;
    self.window = win;
    self.window.title = GAME_TITLE;
    self.window.delegate = self;
    self.window.backgroundColor = NSColor.blackColor;
    self.window.acceptsMouseMovedEvents = YES;
    if (borderless) {
        self.window.level = NSNormalWindowLevel;
        self.window.hasShadow = NO;
        self.window.collectionBehavior = NSWindowCollectionBehaviorManaged | NSWindowCollectionBehaviorFullScreenNone;
    } else {
        self.window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    }
    mainWindow = self.window;

    unsigned outW = fnv_output_width() ?: fnv_display_width();
    unsigned outH = fnv_output_height() ?: fnv_display_height();
    self.gameContainer = [[FNVGameView alloc] initWithFrame:NSMakeRect(0, 0, winRect.size.width, winRect.size.height)];
    self.gameContainer.contentPixelSize = CGSizeMake(outW, outH);
    self.gameContainer.fullscreenMode = borderless;
    self.metalView = [[FNVMetalView alloc] initWithFrame:self.gameContainer.bounds];
    self.metalView.wantsLayer = YES;
    self.gameContainer.gameView = self.metalView;
    [self.gameContainer addSubview:self.metalView];
    [self.gameContainer layoutGameView];
    self.window.contentView = self.gameContainer;
    hostMetalView = self.metalView;
    screenLayer = (CAMetalLayer *)self.metalView.layer;
    screenLayer.contentsScale = scale;
    lockedDrawableSize = (nativeFullscreen || borderless) ? CGSizeMake(outW, outH) : CGSizeZero;
    if (!g_user_wanted_hud) {
        applyHudMode(screenLayer, @"disabled");
    }

    self.statusLabel = [NSTextField labelWithString:@""];
    self.statusLabel.textColor = NSColor.whiteColor;
    self.statusLabel.backgroundColor = [NSColor.blackColor colorWithAlphaComponent:0.7];
    self.statusLabel.drawsBackground = YES;
    self.statusLabel.font = [NSFont systemFontOfSize:14];
    self.statusLabel.lineBreakMode = NSLineBreakByWordWrapping;
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.hidden = YES;
    [self.metalView addSubview:self.statusLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:self.metalView.leadingAnchor constant:16],
        [self.statusLabel.topAnchor constraintEqualToAnchor:self.metalView.topAnchor constant:16],
        [self.statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.metalView.trailingAnchor constant:-16],
    ]];

    if (borderless) {
        [self.window setFrame:winRect display:YES];
    } else {
        [self.window center];
    }
    [self.window makeKeyAndOrderFront:nil];
    [self.window makeFirstResponder:self.metalView];
    [NSApp activateIgnoringOtherApps:YES];

    if (borderless) {
        NSApp.presentationOptions = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
    } else if (nativeFullscreen && !(self.window.styleMask & NSWindowStyleMaskFullScreen)) {
        setFullscreenTransitionPending(YES);
        [self.window toggleFullScreen:nil];
    }

    __weak typeof(self) weakSelf = self;
    self.eventMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:
        (NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged |
         NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged | NSEventMaskOtherMouseDragged |
         NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp | NSEventMaskRightMouseDown | NSEventMaskRightMouseUp |
         NSEventMaskOtherMouseDown | NSEventMaskOtherMouseUp | NSEventMaskScrollWheel)
        handler:^NSEvent *(NSEvent *event) {
            AppDelegate *strongSelf = weakSelf;
            if (!strongSelf) return event;
            BOOL isMouseMove = (event.type == NSEventTypeMouseMoved ||
                                event.type == NSEventTypeLeftMouseDragged ||
                                event.type == NSEventTypeRightMouseDragged ||
                                event.type == NSEventTypeOtherMouseDragged);
            BOOL matchesWindow = (event.window == strongSelf.window ||
                                  event.type == NSEventTypeFlagsChanged ||
                                  (isMouseMove && event.window == nil));
            BOOL hudPanelOpen = [strongSelf hasVisibleHudPanel];
            if (hudPanelOpen) {
                if (strongSelf.cursorCaptured) {
                    [strongSelf setCursorCapture:NO];
                    [strongSelf releaseAllInputs];
                }
                if (event.type == NSEventTypeKeyDown && !event.isARepeat &&
                    (event.modifierFlags & NSEventModifierFlagShift) && event.keyCode == 0x6F) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        if (![strongSelf hasVisibleHudPanel] && [strongSelf shouldCaptureCursor]) {
                            [strongSelf setCursorCapture:YES];
                        }
                    });
                }
                return event;
            }
            BOOL otherAppWindowKey = (NSApp.keyWindow != nil && NSApp.keyWindow != strongSelf.window);
            BOOL windowActive = strongSelf.window.isKeyWindow ||
                                (NSApp.isActive && strongSelf.gameContainer.fullscreenMode && !otherAppWindowKey);
            if (matchesWindow && windowActive) {
                if (!strongSelf.window.isKeyWindow && NSApp.isActive && strongSelf.gameContainer.fullscreenMode && !otherAppWindowKey) {
                    [strongSelf.window makeKeyWindow];
                }
                // Handle macOS Metal Performance HUD shortcuts:
                //   Shift+F9  (0x65): toggle HUD visibility directly on the active CAMetalLayer
                //   Shift+F7  (0x62): pass through to Metal HUD (logging / size)
                //   Shift+F12 (0x6F): pass through to Metal HUD (HUD Settings panel)
                if ((event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp) &&
                    (event.modifierFlags & NSEventModifierFlagShift) &&
                    event.keyCode == 109 &&
                    !(event.modifierFlags & (NSEventModifierFlagCommand |
                                             NSEventModifierFlagControl |
                                             NSEventModifierFlagOption))) {
                    // Native ReShade live Before/After toggle (Shift+F10).
                    if (event.type == NSEventTypeKeyDown && !event.isARepeat &&
                        fnv_reshade_is_enabled && fnv_reshade_is_enabled()) {
                        int next = !(fnv_reshade_effects_toggled && fnv_reshade_effects_toggled());
                        if (fnv_reshade_set_effects_toggled) fnv_reshade_set_effects_toggled(next);
                        fprintf(stderr, "[reshade] effects %s (Shift+F10)\n", next ? "ON" : "OFF");
                    }
                    // Swallow the key either way so the game never sees Shift+F10.
                    return nil;
                }
                // Native ReShade in-game overlay toggle: Shift+F2 (keyCode 120) or Home (keyCode 115).
                BOOL isReShadeOverlayHotkey =
                    (event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp) &&
                    !(event.modifierFlags & (NSEventModifierFlagCommand |
                                             NSEventModifierFlagControl |
                                             NSEventModifierFlagOption)) &&
                    (((event.modifierFlags & NSEventModifierFlagShift) && event.keyCode == 120) ||
                     (!(event.modifierFlags & NSEventModifierFlagShift) && event.keyCode == 115));
                if (isReShadeOverlayHotkey &&
                    fnv_reshade_overlay_is_available && fnv_reshade_overlay_is_available() &&
                    fnv_reshade_overlay_toggle) {
                    if (event.type == NSEventTypeKeyDown && !event.isARepeat) {
                        fnv_reshade_overlay_toggle();
                        BOOL nowOpen = (fnv_reshade_overlay_is_visible && fnv_reshade_overlay_is_visible());
                        if (nowOpen) {
                            [strongSelf setCursorCapture:NO];
                            [strongSelf releaseAllInputs];
                        } else if ([strongSelf shouldCaptureCursor]) {
                            [strongSelf setCursorCapture:YES];
                        }
                        fprintf(stderr, "[reshade] overlay %s\n", nowOpen ? "OPEN" : "CLOSED");
                    }
                    return nil;
                }
                // Route all mouse and keyboard events to the Dear ImGui overlay while it is open.
                if (fnv_reshade_overlay_is_visible && fnv_reshade_overlay_is_visible()) {
                    if (strongSelf.cursorCaptured) {
                        [strongSelf setCursorCapture:NO];
                        [strongSelf releaseAllInputs];
                    }
                    NSView *targetView = strongSelf.metalView;
                    for (NSView *sub in strongSelf.metalView.subviews) {
                        if ([sub.layer isKindOfClass:[CAMetalLayer class]]) {
                            targetView = sub;
                            break;
                        }
                    }
                    if (isMouseMove ||
                        event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeLeftMouseUp ||
                        event.type == NSEventTypeRightMouseDown || event.type == NSEventTypeRightMouseUp ||
                        event.type == NSEventTypeOtherMouseDown || event.type == NSEventTypeOtherMouseUp ||
                        event.type == NSEventTypeScrollWheel) {
                        if (targetView && fnv_reshade_overlay_mouse_move) {
                            float ox = 0.0f, oy = 0.0f;
                            if (fnv_map_overlay_mouse(strongSelf.window, targetView, event, &ox, &oy)) {
                                fnv_reshade_overlay_mouse_move(ox, oy);
                            }
                        }
                        if (fnv_reshade_overlay_mouse_button) {
                            if (event.type == NSEventTypeLeftMouseDown)       fnv_reshade_overlay_mouse_button(0, 1);
                            else if (event.type == NSEventTypeLeftMouseUp)    fnv_reshade_overlay_mouse_button(0, 0);
                            else if (event.type == NSEventTypeRightMouseDown) fnv_reshade_overlay_mouse_button(1, 1);
                            else if (event.type == NSEventTypeRightMouseUp)   fnv_reshade_overlay_mouse_button(1, 0);
                            else if (event.type == NSEventTypeOtherMouseDown) fnv_reshade_overlay_mouse_button(2, 1);
                            else if (event.type == NSEventTypeOtherMouseUp)   fnv_reshade_overlay_mouse_button(2, 0);
                        }
                        if (event.type == NSEventTypeScrollWheel && fnv_reshade_overlay_mouse_scroll) {
                            float mult = event.hasPreciseScrollingDeltas ? 0.1f : 1.0f;
                            fnv_reshade_overlay_mouse_scroll((float)event.scrollingDeltaX * mult,
                                                             (float)event.scrollingDeltaY * mult);
                        }
                        return isMouseMove ? event : nil;
                    }
                    if (event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp ||
                        event.type == NSEventTypeFlagsChanged) {
                        // Allow Cmd+Q / Cmd+H / Cmd+M system shortcuts through to AppKit.
                        if ((event.modifierFlags & NSEventModifierFlagCommand) &&
                            event.type == NSEventTypeKeyDown &&
                            (event.keyCode == 12 || event.keyCode == 4 || event.keyCode == 46)) {
                            return event;
                        }
                        int mods = 0;
                        if (event.modifierFlags & NSEventModifierFlagShift)   mods |= 1;
                        if (event.modifierFlags & NSEventModifierFlagControl) mods |= 2;
                        if (event.modifierFlags & NSEventModifierFlagOption)  mods |= 4;
                        if (event.modifierFlags & NSEventModifierFlagCommand) mods |= 8;
                        if (fnv_reshade_overlay_key) {
                            int down = (event.type == NSEventTypeKeyDown) ? 1 : 0;
                            if (event.type == NSEventTypeFlagsChanged) {
                                fnv_reshade_overlay_key(-1, 0, mods);
                            } else {
                                fnv_reshade_overlay_key((int)event.keyCode, down, mods);
                            }
                        }
                        if (event.type == NSEventTypeKeyDown && fnv_reshade_overlay_char &&
                            !(event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl))) {
                            NSString *chars = event.characters;
                            for (NSUInteger i = 0; i < chars.length; i++) {
                                unichar ch = [chars characterAtIndex:i];
                                if (ch >= 0x20 && ch != 0x7F && !(ch >= 0xF700 && ch <= 0xF8FF)) {
                                    fnv_reshade_overlay_char((unsigned int)ch);
                                }
                            }
                        }
                        return nil;
                    }
                }
                if ((event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp) &&
                    (event.modifierFlags & NSEventModifierFlagShift) &&
                    (event.keyCode == 0x65 || event.keyCode == 0x62 || event.keyCode == 0x6F)) {
                    if (event.type == NSEventTypeKeyDown && !event.isARepeat) {
                        if (event.keyCode == 0x65) {
                            CAMetalLayer *targetLayer = nil;
                            for (NSView *sub in strongSelf.metalView.subviews) {
                                if ([sub.layer isKindOfClass:[CAMetalLayer class]]) {
                                    targetLayer = (CAMetalLayer *)sub.layer;
                                    break;
                                }
                            }
                            if (!targetLayer && [strongSelf.metalView.layer isKindOfClass:[CAMetalLayer class]]) {
                                targetLayer = (CAMetalLayer *)strongSelf.metalView.layer;
                            }
                            if (targetLayer && [targetLayer respondsToSelector:@selector(setDeveloperHUDProperties:)]) {
                                NSDictionary *cur = targetLayer.developerHUDProperties;
                                NSString *mode = [cur[@"mode"] isKindOfClass:[NSString class]] ? cur[@"mode"] : nil;
                                BOOL currentlyOn = mode ? ![mode isEqualToString:@"disabled"] : g_user_wanted_hud;
                                NSString *newMode = currentlyOn ? @"disabled" : @"default";
                                applyHudMode(targetLayer, newMode);
                                fprintf(stderr, "[hud] Shift+F9 -> mode=%s (layer=%p)\n",
                                        newMode.UTF8String, (__bridge void *)targetLayer);
                            }
                        } else if (event.keyCode == 0x6F) {
                            fprintf(stderr, "[hud] Shift+F12 -> passthrough to Metal HUD\n");
                            void (^syncCursor)(void) = ^{
                                if ([strongSelf hasVisibleHudPanel]) {
                                    [strongSelf setCursorCapture:NO];
                                    [strongSelf releaseAllInputs];
                                } else if ([strongSelf shouldCaptureCursor]) {
                                    [strongSelf setCursorCapture:YES];
                                }
                            };
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), syncCursor);
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), syncCursor);
                        }
                    }
                    // Consume Shift+F9 so macOS doesn't double-toggle or beep; pass Shift+F7 and Shift+F12 through.
                    return (event.keyCode == 0x65) ? nil : event;
                }
                [strongSelf handleEvent:event];
                if ((event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp) &&
                    !(event.modifierFlags & NSEventModifierFlagCommand)) {
                    return nil; // suppress system beep for game keys
                }
            }
            return event;
        }];

    [GCController startWirelessControllerDiscoveryWithCompletionHandler:nil];
    [NSNotificationCenter.defaultCenter addObserverForName:@"FNVReShadeOverlayVisibilityDidChangeNotification"
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *n) {
        (void)n;
        AppDelegate *strongSelf = weakSelf;
        if (!strongSelf) return;
        BOOL open = (fnv_reshade_overlay_is_visible && fnv_reshade_overlay_is_visible());
        if (open) {
            [strongSelf setCursorCapture:NO];
            [strongSelf releaseAllInputs];
        } else if ([strongSelf shouldCaptureCursor]) {
            [strongSelf setCursorCapture:YES];
        }
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidConnectNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *n) { (void)n; [weakSelf pollControllers]; }];
    [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidDisconnectNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *n) { (void)n; [weakSelf pollControllers]; }];
    self.padTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 120.0
                                                     repeats:YES
                                                       block:^(NSTimer *t) { (void)t; [weakSelf pollControllers]; }];
    [self pollControllers];
}

#ifndef FNV_PROBE
// YES when the link names a game other than the one this .app owns.
static BOOL FNVNxmTargetsOtherGame(FNVNxmLink *link) {
    if (link.gameDir.length == 0) return NO;
    return [link.gameDir caseInsensitiveCompare:GAME_DIR] != NSOrderedSame;
}

// The nxm:// scheme reaches us through CFBundleURLTypes (see tools/build.py). macOS may deliver
// the URL before applicationDidFinishLaunching: when the app is cold-started by the link, so
// early URLs are queued and replayed there.
//
// Cross-app handoff: when this .app is the system nxm:// handler but the link belongs to another
// installed MacBeth game, the link is forwarded to that game's .app instead of being downloaded
// here. A cold start that only carried foreign links then quits once the handoff is initiated
// (this game's launcher must never flash open for another game's mod), and a cold start whose
// foreign links could not be forwarded at all launches straight into the requested game's manager.
- (void)application:(NSApplication *)application openURLs:(NSArray<NSURL *> *)urls {
    (void)application;
    NSMutableArray<NSURL *> *nxmURLs = [NSMutableArray array];
    for (NSURL *url in urls) {
        if (![url isKindOfClass:NSURL.class]) continue;
        if ([url.scheme caseInsensitiveCompare:@"nxm"] != NSOrderedSame) continue;
        [nxmURLs addObject:url];
    }
    if (nxmURLs.count == 0) return;

    if (![FNVNexusClient isNxmHandlingEnabled]) {
        fprintf(stderr, "[nxm] ignoring link (nxm handling disabled in Nexus Settings)\n");
        return;
    }

    // Pretarget a cold start before anything is queued: if the first link belongs to another
    // game, this launch is not a launcher launch (see the forwardedForeignNxmOnly checks in
    // applicationDidFinishLaunching:).
    BOOL coldStart = !self.appLaunched && !self.gameLaunched && self.pendingNxmURLs.count == 0;
    if (coldStart) {
        FNVNxmLink *first = [FNVNexusClient parseNxmURLString:nxmURLs.firstObject.absoluteString];
        if (FNVNxmTargetsOtherGame(first)) self.forwardedForeignNxmOnly = YES;
    }

    NSMutableArray<NSURL *> *localURLs = [NSMutableArray array];
    NSMutableArray<NSURL *> *foreignURLs = [NSMutableArray array];
    for (NSURL *url in nxmURLs) {
        FNVNxmLink *link = [FNVNexusClient parseNxmURLString:url.absoluteString];
        if (FNVNxmTargetsOtherGame(link)) [foreignURLs addObject:url];
        else [localURLs addObject:url];
    }

    __weak typeof(self) weakSelf = self;
    for (NSURL *url in foreignURLs) {
        FNVNxmLink *link = [FNVNexusClient parseNxmURLString:url.absoluteString];
        NSString *targetGameDir = link.gameDir;
        BOOL forwarded = [FNVNexusClient forwardNxmURL:url
                                             toGameDir:targetGameDir
                                            completion:^(BOOL ok) {
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (ok) {
                // Cold-started solely to hand off a foreign link: quit so this game never shows.
                if (strongSelf.forwardedForeignNxmOnly && !strongSelf.gameLaunched &&
                    !strongSelf.optionsWindow) {
                    fprintf(stderr, "[nxm] handed off to %s, exiting\n",
                            targetGameDir.UTF8String);
                    [NSApp terminate:nil];
                }
                return;
            }
            // The target game's .app is not installed: handle it here so the archive still
            // lands in MacBeth/Downloads/<targetGameDir>/.
            fprintf(stderr, "[nxm] %s is not installed, handling the link locally\n",
                    targetGameDir.UTF8String);
            strongSelf.forwardedForeignNxmOnly = NO;
            [strongSelf deliverNxmURL:url];
        }];
        if (!forwarded) {
            fprintf(stderr, "[nxm] %s is not installed, handling the link locally\n",
                    targetGameDir.UTF8String);
            self.forwardedForeignNxmOnly = NO;
            [localURLs addObject:url];
        }
    }

    if (localURLs.count == 0) return;

    // Cold start: applicationDidFinishLaunching: replays the queue once the launcher is up.
    // While the game runs (gameLaunched) no mod manager can be presented, so links wait for the
    // next launch instead of interrupting the game.
    if (!self.appLaunched || self.gameLaunched) {
        if (!self.pendingNxmURLs) self.pendingNxmURLs = [NSMutableArray array];
        [self.pendingNxmURLs addObjectsFromArray:localURLs];
        return;
    }
    [self presentPendingNxmURLs:localURLs];
}

// Same queuing rules as openURLs: before the launcher exists the URL is replayed from
// applicationDidFinishLaunching:, after it it is handled on the next run loop pass.
- (void)deliverNxmURL:(NSURL *)url {
    if (![url isKindOfClass:NSURL.class]) return;
    if (!self.appLaunched || self.gameLaunched) {
        if (!self.pendingNxmURLs) self.pendingNxmURLs = [NSMutableArray array];
        [self.pendingNxmURLs addObject:url];
        return;
    }
    [self presentPendingNxmURLs:@[url]];
}

- (void)presentPendingNxmURLs:(NSArray<NSURL *> *)urls {
    if (urls.count == 0) return;
    // Do not hold the main queue locked across the modal mod-manager window: a dispatch block
    // queued on the main queue would not run until that modal window closes. A 0-delay
    // performSelector runs on the next run loop pass and is honoured in the modal panel mode.
    [self performSelector:@selector(runPendingNxmURLs:)
               withObject:urls
               afterDelay:0.0
                  inModes:@[NSRunLoopCommonModes, NSModalPanelRunLoopMode]];
}

- (void)runPendingNxmURLs:(NSArray<NSURL *> *)urls {
    for (NSURL *url in urls) {
        if (![url isKindOfClass:NSURL.class]) continue;
        [FNVModManager handleNxmURL:url fromWindow:self.optionsWindow fallbackGameDir:GAME_DIR];
    }
}
#endif

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void)note;
#ifndef FNV_PROBE
    self.appLaunched = YES;
#endif
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur < 4096) {
        rl.rlim_cur = (rl.rlim_max == RLIM_INFINITY || rl.rlim_max >= 4096) ? 4096 : rl.rlim_max;
        setrlimit(RLIMIT_NOFILE, &rl);
    }
    [self setupMenus];

    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *libURL = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *logDir = [libURL URLByAppendingPathComponent:[@"Logs/" stringByAppendingString:GAME_DIR] isDirectory:YES];
    [fm createDirectoryAtURL:logDir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSURL *logURL = [logDir URLByAppendingPathComponent:GAME_LOG];
    if (!getenv("FNV_STDERR") && !isatty(STDERR_FILENO)) {
        freopen(logURL.fileSystemRepresentation, "w", stderr);
        setvbuf(stderr, NULL, _IONBF, 0);
    }

    NSString *revision = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FNVBuildSourceCommit"] ?: @"unknown";
    NSString *buildVersion = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"unknown";
    fprintf(stderr, "[build] source=%s version=%s\n", revision.UTF8String, buildVersion.UTF8String);

    NSScreen *screen = NSScreen.mainScreen ?: NSScreen.screens.firstObject;
    CGFloat scale = screen ? screen.backingScaleFactor : 2.0;
    unsigned nativeW = 0, nativeH = 0, backingW = 0, backingH = 0;
    detectPhysicalDisplayPixels(screen, &nativeW, &nativeH, &backingW, &backingH);
    unsigned fullPanelH = nativeH;

    CGFloat notchInset = 0;
    if (notchSafeWanted() && !outputSizeOverridden()) {
        CGFloat points = notchTopInsetPoints(screen);
        CGFloat screenH = screen ? screen.frame.size.height : 0;
        unsigned adjustedH = FNVNotchAdjustedPanelHeight(nativeH, screenH, points);
        if (adjustedH < nativeH) {
            nativeH = adjustedH;
            notchInset = points;
        }
    }

    int hz = (screen && [screen respondsToSelector:@selector(maximumFramesPerSecond)]) ? (int)screen.maximumFramesPerSecond : 60;
    if (hz <= 0) hz = 60;
    fnv_display_set_refresh(hz);
    fnv_display_configure(nativeW, nativeH);
    if (backingW != nativeW || backingH != nativeH) {
        fprintf(stderr, "[display] physical panel %ux%u (desktop backing %ux%u)\n",
                nativeW, nativeH, backingW, backingH);
    }
    if (notchInset > 0) {
        fprintf(stderr, "[display] camera housing: %.0fpt reserved at the top, output %ux%u\n",
                notchInset, nativeW, nativeH);
    }

#ifdef FNV_PROBE
    fnv_graphics_configure(0, 0);
    fnv_graphics_set_sharpness(0);
    fnv_graphics_set_sharpness(0);
    {
        // The probe build has no launcher, so SceneFX stays at the zero-overhead default explicitly.
        FNVSceneFXConfig zero_fx;
        memset(&zero_fx, 0, sizeof zero_fx);
        fnv_graphics_set_scene_fx(&zero_fx);
    }
    const char *envBorderless = getenv("FNV_BORDERLESS");
    FNVDisplayMode probeMode = getenv("FNV_WINDOWED")
        ? FNVDisplayModeWindowed
        : ((envBorderless && envBorderless[0] && atoi(envBorderless) != 0)
            ? FNVDisplayModeBorderlessFullscreen
            : FNVDisplayModeFullscreen);
    if (probeMode == FNVDisplayModeBorderlessFullscreen) {
        fnv_display_configure(nativeW, fullPanelH);
    }
    [self setupGameWindowWithDisplayMode:probeMode scale:scale screen:screen];
    [self showStatus:@"Input / Metal Probe — Move mouse for R/G, W/S or controller for Blue. Cmd+Q to quit."];
    [self setCursorCapture:YES];
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        @autoreleasepool {
            fnv_wait_active();
            extern int fnv_probe(unsigned);
            int rc = fnv_probe(0);
            dispatch_async(dispatch_get_main_queue(), ^{
                [self setCursorCapture:NO];
                if (rc == 0) [NSApp terminate:nil];
                else [self showStatus:[NSString stringWithFormat:@"Host returned %d. See %@.", rc, logURL.path]];
            });
        }
    }];
    thread.stackSize = 16 * 1024 * 1024;
    [thread start];
#else
    self.nativeW = nativeW;
    self.nativeH = nativeH;
    self.fullPanelH = fullPanelH;
    self.screenScale = scale;
    self.logDir = logDir;
    self.logURL = logURL;
    self.optionsController = [[FNVOptionsController alloc] initWithNativeW:nativeW
                                                                   nativeH:nativeH
                                                                fullPanelH:fullPanelH
                                                                  backingW:backingW
                                                                  backingH:backingH
                                                                 refreshHz:hz];
    // Cold-started only to hand an nxm:// link to another MacBeth game: do not show this game's
    // launcher or start its engine, the forward completion terminates the app once macOS has
    // opened the target .app. A link that could not be forwarded (target game not installed)
    // clears the flag, lands in pendingNxmURLs and re-enters this branch as a *local* link: it
    // then downloads into MacBeth/Downloads/<targetGameDir>/ without flashing this launcher.
    if (self.forwardedForeignNxmOnly) {
        if (self.pendingNxmURLs.count > 0) {
            NSArray<NSURL *> *pending = [self.pendingNxmURLs copy];
            [self.pendingNxmURLs removeAllObjects];
            [self presentPendingNxmURLs:pending];
        } else {
            fprintf(stderr, "[nxm] link belongs to another MacBeth game, waiting for handoff\n");
        }
        return;
    }

    // An nxm:// link opened us, so the launcher must be shown even when it would be skipped.
    BOOL hasPendingNxm = self.pendingNxmURLs.count > 0;
    if (hasPendingNxm || [self.optionsController shouldShowLauncher]) {
        __weak typeof(self) weakSelf = self;
        self.optionsWindow = [self.optionsController presentWindowWithDelegate:self
                                                                        onPlay:^(FNVLaunchSettings settings) {
            [weakSelf launchWithSettings:settings];
        }];
        if (hasPendingNxm) {
            NSArray<NSURL *> *pending = [self.pendingNxmURLs copy];
            [self.pendingNxmURLs removeAllObjects];
            // Replay after the launcher is on screen and its modal loop is spinning.
            // presentPendingNxmURLs: schedules the work for the next run loop pass instead of
            // blocking the main queue behind the modal window.
            [self presentPendingNxmURLs:pending];
        }
        return;
    }
    [self launchWithSettings:[self.optionsController currentLaunchSettings]];
#endif
}

#ifndef FNV_PROBE
- (void)launchWithSettings:(FNVLaunchSettings)settings {
    // Follow whichever monitor the launcher window is currently on so moving the
    // launcher onto an external display uses that monitor's panel pixels, notch
    // geometry, refresh rate, and backing scale instead of the startup screen's.
    NSScreen *screen = (self.optionsWindow && self.optionsWindow.screen)
        ? self.optionsWindow.screen
        : (NSScreen.mainScreen ?: NSScreen.screens.firstObject);
    if (screen) {
        unsigned nw = 0, nh = 0, bw = 0, bh = 0;
        detectPhysicalDisplayPixels(screen, &nw, &nh, &bw, &bh);
        if (nw && nh) {
            unsigned fullH = nh;
            if (notchSafeWanted() && !outputSizeOverridden()) {
                CGFloat points = notchTopInsetPoints(screen);
                unsigned adjustedH = FNVNotchAdjustedPanelHeight(nh, screen.frame.size.height, points);
                if (adjustedH < nh) nh = adjustedH;
            }
            self.nativeW = nw;
            self.nativeH = nh;
            self.fullPanelH = fullH;
        }
        if (screen.backingScaleFactor > 0) {
            self.screenScale = screen.backingScaleFactor;
        }
        int hz = [screen respondsToSelector:@selector(maximumFramesPerSecond)]
            ? (int)screen.maximumFramesPerSecond
            : 60;
        if (hz > 0) fnv_display_set_refresh(hz);
    }
    CGFloat scale = self.screenScale ?: 2.0;

    unsigned targetH = (settings.displayMode == FNVDisplayModeBorderlessFullscreen && self.fullPanelH > 0)
        ? self.fullPanelH
        : self.nativeH;
    fnv_display_configure_scaled(self.nativeW, targetH, settings.renderScale);
    fnv_display_set_max_fps(settings.maxFps);
    fnv_display_set_vsync(settings.vsync ? 1 : 0);
    fnv_lsfg_set_mode(settings.lsfgMode);
    fnv_graphics_configure(settings.upscaler, settings.antiAliasing);
    fnv_graphics_set_sharpness(settings.sharpness);
    // SceneFX is applied before the renderer starts, and the bridge re-reads it on the next sync so the
    // hook is registered (or cleared) exactly once, before the first frame. With every toggle 0 the
    // sync clears the hook and mtld3d never tracks depth or the scene camera (GitHub Issue #13).
    fnv_graphics_set_scene_fx(&settings.sceneFX);
    if (d3d9_mtld3d_sync_scene_hook) d3d9_mtld3d_sync_scene_hook();
    if (macbeth_scene_camera_set_scene_size) {
        macbeth_scene_camera_set_scene_size(fnv_display_width(), fnv_display_height());
    }
    unsigned outW = fnv_output_width() ?: fnv_display_width();
    unsigned outH = fnv_output_height() ?: fnv_display_height();

    self.gameLaunched = YES;
    [self setupGameWindowWithDisplayMode:settings.displayMode scale:scale screen:screen];

    // Show the game window before dismissing the options window (so AppKit never sees
    // the last visible window close and terminates the app), and keep the options
    // window alive until this button action has returned before releasing it.
    if (self.optionsWindow) {
        NSWindow *optionsWindow = self.optionsWindow;
        self.optionsWindow = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            [optionsWindow close];
        });
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *appSupport = [fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
#ifdef FNV_GAME_SKYRIM
    const char *envUserDir = getenv("SKYRIM_USER_DIR");
    if (!envUserDir || !envUserDir[0]) envUserDir = getenv("FNV_USER_DIR");
#else
    const char *envUserDir = getenv("FNV_USER_DIR");
#endif
    NSURL *userDir = (envUserDir && envUserDir[0])
        ? [NSURL fileURLWithPath:@(envUserDir) isDirectory:YES]
        : [appSupport URLByAppendingPathComponent:[GAME_DIR stringByAppendingString:@"/UserDocuments"] isDirectory:YES];
    [fm createDirectoryAtURL:userDir withIntermediateDirectories:YES attributes:nil error:NULL];
    setenv("FNV_USER_DIR", userDir.fileSystemRepresentation, 1);
#ifdef FNV_GAME_SKYRIM
    setenv("SKYRIM_USER_DIR", userDir.fileSystemRepresentation, 1);
#endif

    NSURL *root = nil;
#ifdef FNV_GAME_SKYRIM
    const char *envRoot = getenv("SKYRIM_ROOT");
    if (!envRoot || !envRoot[0]) envRoot = getenv("FNV_ROOT");
#else
    const char *envRoot = getenv("FNV_ROOT");
#endif
    if (envRoot && envRoot[0]) {
        root = [NSURL fileURLWithPath:@(envRoot) isDirectory:YES];
    } else {
        NSURL *bundleGameData = [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"GameData" isDirectory:YES];
        if ([fm fileExistsAtPath:[bundleGameData URLByAppendingPathComponent:GAME_ESM].path] &&
            [fm fileExistsAtPath:[bundleGameData URLByAppendingPathComponent:GAME_EXE].path]) {
            root = bundleGameData;
        } else {
            root = [NSURL fileURLWithPath:fm.currentDirectoryPath isDirectory:YES];
        }
    }

    NSURL *exe = [root URLByAppendingPathComponent:GAME_EXE];
    if (![fm fileExistsAtPath:[root URLByAppendingPathComponent:GAME_ESM].path] ||
        ![fm fileExistsAtPath:exe.path]) {
        [self showStatus:[NSString stringWithFormat:@"Missing game files. Expected %@ and %@ in:\n%@", GAME_EXE, GAME_ESM, root.path]];
        return;
    }
    if (chdir(root.fileSystemRepresentation)) {
        [self showStatus:@"Could not open the game directory."];
        return;
    }

    NSString *expected = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FNVExecutableSHA256"];
    NSString *actualSha = exeHash(exe);
    if (expected.length > 0 && ![expected isEqualToString:actualSha]) {
        [self showStatus:[NSString stringWithFormat:@"%@ does not match this build.", GAME_EXE]];
        return;
    }
    NSString *exeSha = (actualSha.length >= 12) ? actualSha : expected;
    NSString *fallbackLogName = (exeSha.length >= 12)
        ? [NSString stringWithFormat:@"fallback_entries-%@.txt", [[exeSha substringToIndex:12] lowercaseString]]
        : @"fallback_entries.txt";

    setenv("FNV_ROOT", root.fileSystemRepresentation, 1);
#ifdef FNV_GAME_SKYRIM
    setenv("SKYRIM_ROOT", root.fileSystemRepresentation, 1);
#endif
    setenv("FNV_FALLBACK_LOG", [self.logDir URLByAppendingPathComponent:fallbackLogName].fileSystemRepresentation, 1);

    [self.optionsController prepareGameFilesInRoot:root userDir:userDir outW:outW outH:outH];
    [FNVModManager applyVFSForGameDir:GAME_DIR gameRoot:root userDir:userDir];
    const char *profileIniDir = getenv("FNV_PROFILE_INI_DIR");
    if (profileIniDir && profileIniDir[0]) {
        [self.optionsController prepareGameFilesInRoot:root userDir:userDir outW:outW outH:outH];
    }

    // Native ReShade (Stage R1C): arm the runtime with the launcher's preset choice.
    // FNV_RESHADE_PRESET wins so tests and power users can override the UI.
    {
        // Order: FNV_RESHADE_PRESET env var, then the active profile's preset (per-profile
        // modlist.json), then a one-time migration of the legacy NSUserDefaults preset.
        NSString *presetPath = nil;
        const char *envPreset = getenv("FNV_RESHADE_PRESET");
        if (envPreset && envPreset[0]) {
            presetPath = @(envPreset);
        } else if ([FNVModManager hasProfileReShadePresetKeyForGameDir:GAME_DIR]) {
            presetPath = [FNVModManager activeReShadePresetForGameDir:GAME_DIR];
        } else {
            NSString *legacy = [NSUserDefaults.standardUserDefaults
                                stringForKey:[GAME_PREF_PREFIX stringByAppendingString:@"ReShadePreset"]];
            if (legacy.length > 0) {
                fprintf(stderr, "[reshade] migrating legacy preset %s into the active profile\n",
                        legacy.UTF8String ?: "");
                [FNVModManager setActiveReShadePreset:legacy forGameDir:GAME_DIR];
                presetPath = [FNVModManager activeReShadePresetForGameDir:GAME_DIR];
            }
        }
        NSFileManager *rsFM = NSFileManager.defaultManager;
        if (presetPath.length > 0 && ![presetPath isAbsolutePath]) {
            // Bare file name: resolve inside this game's presets directory.
            presetPath = [[FNVReShade presetsDirectoryForGameDir:GAME_DIR]
                          URLByAppendingPathComponent:presetPath.lastPathComponent].path;
        }
        if (presetPath.length > 0 && [rsFM fileExistsAtPath:presetPath]) {
            fprintf(stderr, "[reshade] configuring preset %s\n", presetPath.UTF8String ?: "");
            fnv_reshade_configure(GAME_DIR.UTF8String, presetPath.fileSystemRepresentation);
        } else {
            if (presetPath.length > 0) {
                fprintf(stderr, "[reshade] saved preset not found: %s\n", presetPath.UTF8String ?: "");
            }
            fnv_reshade_configure(GAME_DIR.UTF8String, NULL);
        }
    }

    fnv_audio_start();

    [self setCursorCapture:YES];

    NSURL *errLogURL = self.logURL;
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        @autoreleasepool {
            fnv_wait_active();
            extern int fnv_run_game(int, char **);
            char *argv[] = {GAME_ARGV0, GAME_EXE_C, NULL};
            int rc = fnv_run_game(2, argv);
            __block NSString *failureDetail = nil;
            if (rc) {
                NSString *diagnostic = [NSString stringWithContentsOfURL:errLogURL encoding:NSUTF8StringEncoding error:NULL];
                [diagnostic enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
                    if ([line hasPrefix:@"[host] TRAP"]) { failureDetail = line; *stop = YES; }
                }];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [self setCursorCapture:NO];
                if (rc == 0) {
                    [NSApp terminate:nil];
                } else {
                    [self showStatus:failureDetail ?: [NSString stringWithFormat:@"Host returned %d. See %@.", rc, errLogURL.path]];
                }
            });
        }
    }];
    thread.stackSize = 16 * 1024 * 1024;
    [thread start];
}
#endif

// Fullscreen keeps the image aspect-exact and bottom-anchored, so whatever height AppKit does not
// give the content (the camera-housing strip, when it is not already excluded) stays black.
- (void)windowDidEnterFullScreen:(NSNotification *)notification {
    (void)notification;
    self.gameContainer.fullscreenMode = YES;
    [self.window layoutIfNeeded];
    [self.gameContainer layoutGameView];
    setFullscreenTransitionPending(NO);
    if ([self shouldCaptureCursor]) {
        if (_cursorCaptured) {
            [self warpCursorToWindowCenter];
            CGAssociateMouseAndMouseCursorPosition(false);
        } else {
            [self setCursorCapture:YES];
        }
    }
}

- (void)windowDidFailToEnterFullScreen:(NSWindow *)window {
    (void)window;
    setFullscreenTransitionPending(NO);
}

- (void)windowDidExitFullScreen:(NSNotification *)notification {
    (void)notification;
    self.gameContainer.fullscreenMode = NO;
}

- (void)windowWillClose:(NSNotification *)notification {
    if (notification.object == self.window) {
        setFullscreenTransitionPending(NO);
    }
#ifndef FNV_PROBE
    if (notification.object == self.optionsWindow && !self.gameLaunched) {
        [NSApp terminate:nil];
    }
#endif
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    if (notification.object != self.window) return;
    if ([self shouldCaptureCursor]) {
        if (!_cursorCaptured) {
            _suppressActivationClick = YES;
            _activationTime = CACurrentMediaTime();
        }
        [self setCursorCapture:YES];
    }
#ifndef FNV_PROBE
    fnv_media_active(1);
#endif
    setActive(YES);
}

- (void)windowDidBecomeMain:(NSNotification *)notification {
    if (notification.object != self.window) return;
    if ([self shouldCaptureCursor]) [self setCursorCapture:YES];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    if (notification.object != self.window) return;
    // In fullscreen, transient system banners (Game Mode, Notification Center) can briefly
    // resign key status while NSApp is still active; keep cursor capture intact unless another
    // window in our app (e.g. Metal HUD Settings panel via Shift+F12) became key or is visible.
    BOOL otherAppWindowKey = (NSApp.keyWindow != nil && NSApp.keyWindow != self.window) || [self hasVisibleHudPanel];
    if (NSApp.isActive && self.gameContainer.fullscreenMode && !otherAppWindowKey) return;
    [self setCursorCapture:NO];
    [self releaseAllInputs];
}

- (void)applicationWillResignActive:(NSNotification *)notification {
    (void)notification;
    [self setCursorCapture:NO];
    [self releaseAllInputs];
    if (self.borderlessFullscreen) {
        NSApp.presentationOptions = NSApplicationPresentationDefault;
    }
#ifndef FNV_PROBE
    fnv_media_active(0);
#endif
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    if (self.borderlessFullscreen) {
        NSApp.presentationOptions = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
    }
    if ([self shouldCaptureCursor]) [self setCursorCapture:YES];
#ifndef FNV_PROBE
    fnv_media_active(1);
#endif
    setActive(YES);
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    if (self.borderlessFullscreen) {
        NSApp.presentationOptions = NSApplicationPresentationDefault;
    }
    setFullscreenTransitionPending(NO);
    [self teardownHaptics];
    [self setCursorCapture:NO];
    if (self.eventMonitor) {
        [NSEvent removeMonitor:self.eventMonitor];
        self.eventMonitor = nil;
    }
}

@end

int main(int argc, char **argv) {
    (void)argc; (void)argv;
    const char *envHud = getenv("MTL_HUD_ENABLED");
    @autoreleasepool {
        g_user_wanted_hud = userWantedMetalHud();
        // Enable libMTLHud loading so Shift+F9 can toggle the Metal Performance HUD at runtime
        // (layers start with mode="disabled" unless the user enabled the HUD via env/defaults/Info.plist).
        if (!envHud) setenv("MTL_HUD_ENABLED", "1", 0);
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"ApplePersistenceIgnoreState"];
        [NSApplication sharedApplication];
        const char *headless = getenv("FNV_HEADLESS");
        [NSApp setActivationPolicy:(headless && headless[0] && headless[0] != '0')
            ? NSApplicationActivationPolicyProhibited
            : NSApplicationActivationPolicyRegular];
        AppDelegate *delegate = [AppDelegate new];
        NSApp.delegate = delegate;
        [NSApp run];
    }
    return 0;
}
