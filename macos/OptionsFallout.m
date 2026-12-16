#import "FNVOptions.h"
#import "FNVLSFG.h"
#import "FNVModManager.h"
#import "FNVReShade.h"

#ifndef FNV_PROBE

#include "FNVDisplay.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static BOOL isMtld3dBackend(void) {
    const char *r = getenv("FNV_RENDERER");
    if (r && strcasecmp(r, "legacy") == 0) return NO;
    const char *envDylib = getenv("FNV_MTLD3D_DYLIB");
    if (envDylib && envDylib[0] && [NSFileManager.defaultManager fileExistsAtPath:@(envDylib)]) return YES;
    NSString *fwPath = [NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"libmtld3d.dylib"];
    return (fwPath && [NSFileManager.defaultManager fileExistsAtPath:fwPath]);
}

static NSString *prefKey(NSString *suffix) {
    return [GAME_PREF_PREFIX stringByAppendingString:suffix];
}

// ---- Enhanced Visuals (Metal) preset ---------------------------------------------------------------
// Shared preset tags across all four launchers; Off (every field 0, preserving the GitHub Issue #13
// zero-overhead invariant: no scene hook is registered and mtld3d never tracks depth or the scene
// camera) and Subtle are identical, while Enhanced (SE Style) is calibrated per game:
//   - Fallout 3: High GTAO, Bloom, Subtle tone mapping (preserves Capital Wasteland palette),
//     God Rays, and Contact Shadows.
//   - Fallout: New Vegas: High GTAO, Bloom (Strip neons / energy weapons), and Contact Shadows
//     (Tone Mapping off to preserve Mojave's warm palette; God Rays off for open desert skies).
typedef NS_ENUM(NSInteger, FNVSceneFXPresetKind) {
    FNVSceneFXPresetOff = 0,
    FNVSceneFXPresetSubtle = 1,
    FNVSceneFXPresetEnhanced = 2,
    FNVSceneFXPresetCustom = 3,
};

static FNVSceneFXConfig FNVSceneFXConfigForPreset(FNVSceneFXPresetKind preset) {
    FNVSceneFXConfig fx = {0};
    switch (preset) {
    case FNVSceneFXPresetSubtle:
        fx.gtao = 1;
        fx.tonemap = 1;
        break;
    case FNVSceneFXPresetEnhanced:
#ifdef FNV_GAME_FALLOUT3
        fx.gtao = 2;
        fx.bloom = 1;
        fx.tonemap = 1;
        fx.godrays = 1;
        fx.contact_shadows = 1;
#else
        fx.gtao = 2;
        fx.bloom = 1;
        fx.tonemap = 0;
        fx.godrays = 0;
        fx.contact_shadows = 1;
#endif
        break;
    case FNVSceneFXPresetOff:
    case FNVSceneFXPresetCustom:
    default:
        break; // all zero
    }
    fx.dof = 0;
    fx.debug_mode = 0;
    return fx;
}

// The preset a set of toggles corresponds to, or Custom when nothing matches exactly.
static FNVSceneFXPresetKind FNVSceneFXPresetForConfig(FNVSceneFXConfig fx) {
    const FNVSceneFXPresetKind candidates[] = {
        FNVSceneFXPresetOff, FNVSceneFXPresetSubtle, FNVSceneFXPresetEnhanced,
    };
    for (size_t i = 0; i < sizeof candidates / sizeof candidates[0]; i++) {
        FNVSceneFXConfig want = FNVSceneFXConfigForPreset(candidates[i]);
        if (want.gtao == fx.gtao && want.bloom == fx.bloom && want.tonemap == fx.tonemap &&
            want.godrays == fx.godrays && want.contact_shadows == fx.contact_shadows &&
            want.dof == fx.dof) {
            return candidates[i];
        }
    }
    return FNVSceneFXPresetCustom;
}

typedef struct {
    int preset;                  // 0=Keep FalloutPrefs.ini, 1=Low, 2=Medium, 3=High, 4=Ultra
    unsigned renderScale;        // 50..100 (default 100 = Native)
    int upscaler;                // 0=Bilinear, 1=MetalFX Spatial, 2=MetalFX Temporal (FNV mtld3d)
    int sharpness;               // 0=Off, 1=Light, 2=Balanced, 3=Strong (CAS)
    int antiAliasing;            // 0=Off, 1=SMAA, 2=FXAA, 3=MSAA 2x, 4=MSAA 4x, 5=MSAA 8x (mtld3d)
    int anisotropy;              // 0, 2, 4, 8, 15
    int screenEffects;           // 0=None, 1=Bloom, 2=HDR
    BOOL vsync;                  // iPresentInterval (0/1)
    int maxFps;                  // 0 = Unlocked, 60 / 80 / 90 / 120
    int lsfgMode;                // 0 = Off, 1 = LSFG 2x Perf, 2 = LSFG 2x Quality

    // Advanced -> Detail
    int textureSize;             // 0=High (skip 0), 1=Medium (skip 1), 2=Low (skip 2)
    int radialBlurQuality;       // 0=Low, 1=Medium, 2=High
    BOOL depthOfField;           // bDoDepthOfField
    BOOL transparencyMultisampling; // bTransparencyMultisampling (stored; forced 0 in INI for Metal)
    int decalCap;                // 2..10 (iMaxDecalsPerFrame)

    // Advanced -> Water
    BOOL waterRefractions;       // bUseWaterRefractions
    BOOL waterReflections;       // bUseWaterReflections
    int waterReflectionQuality;  // 0=Low (256), 1=Medium (512), 2=High (1024)
    BOOL waterSoftReflections;   // bUseWaterReflectionBlur / iWaterBlurAmount
    BOOL waterFullSceneReflections;  // bAutoWaterSilhouetteReflections (inverted: 0=On, 1=Off)
    BOOL waterFullDetailReflections; // bForceHighDetailReflections
    BOOL waterDisplacement;      // bUseWaterDisplacements
    BOOL waterDepthFog;          // bUseWaterDepth
    int waterMultisampling;      // 0=Low (1), 1=Medium (2), 2=High (4) (forced 0 in INI for Metal)

    // Advanced -> Shadows
    BOOL enableShadows;          // bDrawShadows
    int shadowQuality;           // 0=Low (256), 1=Medium (512), 2=High (1024)
    int shadowFiltering;         // 0=Low (0), 1=Medium (1), 2=High (2)
    int maxInteriorShadows;      // 2..6 (iActorShadowCountInt)
    int maxExteriorShadows;      // 2..6 (iActorShadowCountExt)

    // Advanced -> View Distance
    int objectFade;              // 1..15 (fLODFadeOutMultObjects x1)
    int actorFade;               // 2..15 (fLODFadeOutMultActors x1)
    int grassFade;               // 0..7  (fGrassStartFadeDistance x1000)
    int specularityFade;         // 2..15 (fSpecularLODStartFade x100)
    int lightFade;               // 2..35 (fLightLODStartFade x100)
    int itemFade;                // 1..15 (fLODFadeOutMultItems x1)
    int shadowFade;              // 1..10 (fShadowLODStartFade x100)

    // Advanced -> Distant LOD
    int treeLodFade;             // 0..40   (fTreeLoadDistance x1000)
    int objectLodFade;           // 25..50  (fBlockLoadDistanceLow x1000)
    int landQuality;             // 75..150 (fSplitDistanceMult /100)

    // Port-specific options
    int fovPreset;               // 0=Keep FALLOUT.INI, 1=Original, 2=Expanded, 3=Wide, 4=Custom
    int worldFov;                // 75..105 (fDefaultWorldFOV)
    int firstPersonFov;          // 55..75  (fDefault1stPersonFOV)
    FNVDisplayMode displayMode;
    BOOL disableMouseAccel;
    BOOL nvseMode;
    BOOL skipLauncher;

    // Enhanced Visuals (Metal) -- native Metal SceneFX, persisted independently of the quality preset.
    FNVSceneFXPresetKind sceneFXPreset;  // 0=Off, 1=Subtle, 2=Enhanced, 3=Custom
    FNVSceneFXConfig sceneFX;
} FalloutOptions;

static int clampInt(int v, int lo, int hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static void applyFovPresetDefaults(FalloutOptions *opts, int fovPreset) {
    switch (fovPreset) {
    case 2: // Expanded
        opts->worldFov = 90; opts->firstPersonFov = 60;
        break;
    case 3: // Wide
        opts->worldFov = 100; opts->firstPersonFov = 65;
        break;
    case 1: // Original
    default:
        opts->worldFov = 75; opts->firstPersonFov = 55;
        break;
    }
}

static int matchingFovPreset(int worldFov, int firstPersonFov) {
    if (worldFov == 75 && firstPersonFov == 55) return 1;
    if (worldFov == 90 && firstPersonFov == 60) return 2;
    if (worldFov == 100 && firstPersonFov == 65) return 3;
    return 4;
}

// Exact official Windows Fallout 3 / FNV Launcher presets
static void applyPresetDefaults(FalloutOptions *opts, int preset) {
    switch (preset) {
    case 1: // Low
        opts->anisotropy = 0;
        opts->screenEffects = 0; // None
        opts->textureSize = 1;   // Medium
        opts->radialBlurQuality = 0; // Low
        opts->depthOfField = NO;
        opts->transparencyMultisampling = NO;
        opts->decalCap = 2;

        opts->waterRefractions = NO;
        opts->waterReflections = NO;
        opts->waterReflectionQuality = 0; // Low
        opts->waterSoftReflections = NO;
        opts->waterFullSceneReflections = NO;
        opts->waterFullDetailReflections = NO;
        opts->waterDisplacement = NO;
        opts->waterDepthFog = NO;
        opts->waterMultisampling = 0; // Low

        opts->enableShadows = NO;
        opts->shadowQuality = 0;   // Low
        opts->shadowFiltering = 0; // Low
        opts->maxInteriorShadows = 2;
        opts->maxExteriorShadows = 2;

        opts->objectFade = 2;
        opts->actorFade = 2;
        opts->grassFade = 0;
        opts->specularityFade = 2;
        opts->lightFade = 2;
        opts->itemFade = 1;
        opts->shadowFade = 1;

        opts->treeLodFade = 0;
        opts->objectLodFade = 25;
        opts->landQuality = 75;
        break;

    case 2: // Medium
        opts->anisotropy = 0;    // Off on Windows Medium preset
        opts->screenEffects = 2; // HDR
        opts->textureSize = 0;   // High
        opts->radialBlurQuality = 0; // Low
        opts->depthOfField = NO;
        opts->transparencyMultisampling = NO;
        opts->decalCap = 5;

        opts->waterRefractions = YES;
        opts->waterReflections = YES;
        opts->waterReflectionQuality = 1; // Medium
        opts->waterSoftReflections = NO;
        opts->waterFullSceneReflections = NO;
        opts->waterFullDetailReflections = NO;
        opts->waterDisplacement = YES;
        opts->waterDepthFog = YES;
        opts->waterMultisampling = 0; // Low

        opts->enableShadows = YES;
        opts->shadowQuality = 0;   // Low
        opts->shadowFiltering = 1; // Medium
        opts->maxInteriorShadows = 4;
        opts->maxExteriorShadows = 2;

        opts->objectFade = 2;
        opts->actorFade = 2;
        opts->grassFade = 3;
        opts->specularityFade = 5;
        opts->lightFade = 10;
        opts->itemFade = 3;
        opts->shadowFade = 2;

        opts->treeLodFade = 25;
        opts->objectLodFade = 50;
        opts->landQuality = 100;
        break;

    case 3: // High
        opts->anisotropy = 8;
        opts->screenEffects = 2; // HDR
        opts->textureSize = 0;   // High
        opts->radialBlurQuality = 1; // Medium
        opts->depthOfField = YES;
        opts->transparencyMultisampling = YES;
        opts->decalCap = 10;

        opts->waterRefractions = YES;
        opts->waterReflections = YES;
        opts->waterReflectionQuality = 1; // Medium
        opts->waterSoftReflections = YES;
        opts->waterFullSceneReflections = NO;
        opts->waterFullDetailReflections = NO;
        opts->waterDisplacement = YES;
        opts->waterDepthFog = YES;
        opts->waterMultisampling = 2; // High

        opts->enableShadows = YES;
        opts->shadowQuality = 1;   // Medium
        opts->shadowFiltering = 2; // High
        opts->maxInteriorShadows = 4;
        opts->maxExteriorShadows = 2;

        opts->objectFade = 7;
        opts->actorFade = 6;
        opts->grassFade = 5;
        opts->specularityFade = 10;
        opts->lightFade = 25;
        opts->itemFade = 4;
        opts->shadowFade = 4;

        opts->treeLodFade = 26;
        opts->objectLodFade = 50;
        opts->landQuality = 100;
        break;

    case 4: // Ultra
    default:
        opts->anisotropy = 15;
        opts->screenEffects = 2; // HDR
        opts->textureSize = 0;   // High
        opts->radialBlurQuality = 2; // High
        opts->depthOfField = YES;
        opts->transparencyMultisampling = YES;
        opts->decalCap = 10;

        opts->waterRefractions = YES;
        opts->waterReflections = YES;
        opts->waterReflectionQuality = 2; // High
        opts->waterSoftReflections = YES;
        opts->waterFullSceneReflections = YES;
        opts->waterFullDetailReflections = YES;
        opts->waterDisplacement = YES;
        opts->waterDepthFog = YES;
        opts->waterMultisampling = 2; // High

        opts->enableShadows = YES;
        opts->shadowQuality = 2;   // High
        opts->shadowFiltering = 2; // High
        opts->maxInteriorShadows = 6;
        opts->maxExteriorShadows = 6;

        opts->objectFade = 15;
        opts->actorFade = 15;
        opts->grassFade = 7;
        opts->specularityFade = 15; // 1500.0000 on Windows Ultra preset
        opts->lightFade = 35;
        opts->itemFade = 15;
        opts->shadowFade = 10;

        opts->treeLodFade = 40;
        opts->objectLodFade = 50;
        opts->landQuality = 150;
        break;
    }
}

static BOOL temporalUpscalerAvailable(void) {
    return isMtld3dBackend();
}

static FalloutOptions loadFalloutOptions(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    FalloutOptions opts = {0};
    id pObj = [ud objectForKey:prefKey(@"QualityPreset")];
    opts.preset = pObj ? (int)[pObj integerValue] : 4; // Ultra default
    if (opts.preset < 0 || opts.preset > 4) opts.preset = 4;
    applyPresetDefaults(&opts, opts.preset > 0 ? opts.preset : 4);

    id rsObj = [ud objectForKey:prefKey(@"RenderScale")];
    opts.renderScale = rsObj ? (unsigned)[rsObj integerValue] : 100u;
    if (opts.renderScale < 50u || opts.renderScale > 100u) opts.renderScale = 100u;
    id upObj = [ud objectForKey:prefKey(@"Upscaler")];
    opts.upscaler = upObj ? (int)[upObj integerValue] : 1;
    int maxUpscaler = temporalUpscalerAvailable() ? 2 : 1;
    if (opts.upscaler < 0 || opts.upscaler > maxUpscaler) opts.upscaler = 1;
    id sharpObj = [ud objectForKey:prefKey(@"Sharpness")];
    opts.sharpness = sharpObj ? clampInt((int)[sharpObj integerValue], 0, 3) : 0;
    id aaObj = [ud objectForKey:prefKey(@"AntiAliasing")];
    opts.antiAliasing = aaObj ? (int)[aaObj integerValue] : 0;
    int maxAA = isMtld3dBackend() ? 5 : 2;
    if (opts.antiAliasing < 0 || opts.antiAliasing > maxAA) opts.antiAliasing = 0;

    id aObj = [ud objectForKey:prefKey(@"Anisotropy")];
    if (aObj) { opts.anisotropy = clampInt((int)[aObj integerValue], 0, 15); }
    id eObj = [ud objectForKey:prefKey(@"ScreenEffects")];
    if (eObj) {
        int raw = (int)[eObj integerValue];
        // Migrate legacy value 3 ("HDR + Depth of Field") to HDR + DoF=YES
        if (raw == 3) { opts.screenEffects = 2; opts.depthOfField = YES; }
        else { opts.screenEffects = clampInt(raw, 0, 2); }
    }
    id vsObj = [ud objectForKey:prefKey(@"VSync")];
    opts.vsync = vsObj ? [vsObj boolValue] : YES;
    id fpsObj = [ud objectForKey:prefKey(@"MaxFPS")];
    opts.maxFps = fpsObj ? (int)[fpsObj integerValue] : 60;
    if (opts.maxFps != 0 && opts.maxFps != 60 && opts.maxFps != 80 && opts.maxFps != 90 && opts.maxFps != 120) opts.maxFps = 60;
    id lsfgObj = [ud objectForKey:prefKey(@"LSFGMode")];
    opts.lsfgMode = lsfgObj ? clampInt((int)[lsfgObj integerValue], 0, 5) : 0;
    NSString *savedDll = [ud stringForKey:@"FNVLSFGDllPath"];
    if (savedDll.length > 0) fnv_lsfg_set_dll_path(savedDll.fileSystemRepresentation);

    // Advanced -> Detail
    id tObj = [ud objectForKey:prefKey(@"TextureSize")];
    if (tObj) opts.textureSize = clampInt((int)[tObj integerValue], 0, 2);
    id rbObj = [ud objectForKey:prefKey(@"RadialBlurQuality")];
    if (rbObj) opts.radialBlurQuality = clampInt((int)[rbObj integerValue], 0, 2);
    id dofObj = [ud objectForKey:prefKey(@"DepthOfField")];
    if (dofObj) opts.depthOfField = [dofObj boolValue];
    id tmsObj = [ud objectForKey:prefKey(@"TransparencyMultisampling")];
    if (tmsObj) opts.transparencyMultisampling = [tmsObj boolValue];
    id dcObj = [ud objectForKey:prefKey(@"DecalCap")];
    if (dcObj) opts.decalCap = clampInt((int)[dcObj integerValue], 2, 10);

    // Advanced -> Water
    id wrfObj = [ud objectForKey:prefKey(@"WaterRefractions")];
    if (wrfObj) opts.waterRefractions = [wrfObj boolValue];
    id wrlObj = [ud objectForKey:prefKey(@"WaterReflections")];
    if (wrlObj) opts.waterReflections = [wrlObj boolValue];
    id wrqObj = [ud objectForKey:prefKey(@"WaterReflectionQuality")];
    if (wrqObj) opts.waterReflectionQuality = clampInt((int)[wrqObj integerValue], 0, 2);
    id wsrObj = [ud objectForKey:prefKey(@"WaterSoftReflections")];
    if (wsrObj) opts.waterSoftReflections = [wsrObj boolValue];
    id wfsObj = [ud objectForKey:prefKey(@"WaterFullSceneReflections")];
    if (wfsObj) opts.waterFullSceneReflections = [wfsObj boolValue];
    id wfdObj = [ud objectForKey:prefKey(@"WaterFullDetailReflections")];
    if (wfdObj) opts.waterFullDetailReflections = [wfdObj boolValue];
    id wdObj = [ud objectForKey:prefKey(@"WaterDisplacement")];
    if (wdObj) opts.waterDisplacement = [wdObj boolValue];
    id wdfObj = [ud objectForKey:prefKey(@"WaterDepthFog")];
    if (wdfObj) opts.waterDepthFog = [wdfObj boolValue];
    id wmsObj = [ud objectForKey:prefKey(@"WaterMultisampling")];
    if (wmsObj) opts.waterMultisampling = clampInt((int)[wmsObj integerValue], 0, 2);

    // Advanced -> Shadows
    id esObj = [ud objectForKey:prefKey(@"EnableShadows")];
    if (esObj) opts.enableShadows = [esObj boolValue];
    id sqObj = [ud objectForKey:prefKey(@"AdvShadowQuality")];
    if (sqObj) opts.shadowQuality = clampInt((int)[sqObj integerValue], 0, 2);
    id sfObj = [ud objectForKey:prefKey(@"ShadowFiltering")];
    if (sfObj) opts.shadowFiltering = clampInt((int)[sfObj integerValue], 0, 2);
    id misObj = [ud objectForKey:prefKey(@"MaxInteriorShadows")];
    if (misObj) opts.maxInteriorShadows = clampInt((int)[misObj integerValue], 2, 6);
    id mesObj = [ud objectForKey:prefKey(@"MaxExteriorShadows")];
    if (mesObj) opts.maxExteriorShadows = clampInt((int)[mesObj integerValue], 2, 6);

    // Advanced -> View Distance
    id ofObj = [ud objectForKey:prefKey(@"ObjectFade")];
    if (ofObj) opts.objectFade = clampInt((int)[ofObj integerValue], 1, 15);
    id afObj = [ud objectForKey:prefKey(@"ActorFade")];
    if (afObj) opts.actorFade = clampInt((int)[afObj integerValue], 2, 15);
    id gfObj = [ud objectForKey:prefKey(@"GrassFade")];
    if (gfObj) opts.grassFade = clampInt((int)[gfObj integerValue], 0, 7);
    id spfObj = [ud objectForKey:prefKey(@"SpecularityFade")];
    if (spfObj) opts.specularityFade = clampInt((int)[spfObj integerValue], 2, 15);
    id lfObj = [ud objectForKey:prefKey(@"LightFade")];
    if (lfObj) opts.lightFade = clampInt((int)[lfObj integerValue], 2, 35);
    id ifObj = [ud objectForKey:prefKey(@"ItemFade")];
    if (ifObj) opts.itemFade = clampInt((int)[ifObj integerValue], 1, 15);
    id shfObj = [ud objectForKey:prefKey(@"ShadowFade")];
    if (shfObj) opts.shadowFade = clampInt((int)[shfObj integerValue], 1, 10);

    // Advanced -> Distant LOD
    id tlfObj = [ud objectForKey:prefKey(@"TreeLodFade")];
    if (tlfObj) opts.treeLodFade = clampInt((int)[tlfObj integerValue], 0, 40);
    id olfObj = [ud objectForKey:prefKey(@"ObjectLodFade")];
    if (olfObj) opts.objectLodFade = clampInt((int)[olfObj integerValue], 25, 50);
    id lqObj = [ud objectForKey:prefKey(@"LandQuality")];
    if (lqObj) opts.landQuality = clampInt((int)[lqObj integerValue], 75, 150);

    id fpObj = [ud objectForKey:prefKey(@"FovPreset")];
    opts.fovPreset = fpObj ? (int)[fpObj integerValue] : 1; // Original default
    if (opts.fovPreset < 0 || opts.fovPreset > 4) opts.fovPreset = 1;
    applyFovPresetDefaults(&opts, (opts.fovPreset >= 1 && opts.fovPreset <= 3) ? opts.fovPreset : 1);
    id wfObj = [ud objectForKey:prefKey(@"WorldFov")];
    if (wfObj) opts.worldFov = clampInt((int)[wfObj integerValue], 75, 105);
    id fpfObj = [ud objectForKey:prefKey(@"FirstPersonFov")];
    if (fpfObj) opts.firstPersonFov = clampInt((int)[fpfObj integerValue], 55, 75);
    if (opts.fovPreset >= 1 && opts.fovPreset <= 3) {
        applyFovPresetDefaults(&opts, opts.fovPreset);
    } else if (opts.fovPreset == 4) {
        opts.fovPreset = matchingFovPreset(opts.worldFov, opts.firstPersonFov);
    }
    id dmObj = [ud objectForKey:prefKey(@"DisplayMode")];
    if (dmObj) {
        NSInteger dm = [dmObj integerValue];
        opts.displayMode = (dm >= FNVDisplayModeWindowed && dm <= FNVDisplayModeBorderlessFullscreen)
            ? (FNVDisplayMode)dm
            : FNVDisplayModeFullscreen;
    } else {
        id fsObj = [ud objectForKey:prefKey(@"Fullscreen")];
        opts.displayMode = (!fsObj || [fsObj boolValue]) ? FNVDisplayModeFullscreen : FNVDisplayModeWindowed;
    }
    id maObj = [ud objectForKey:prefKey(@"DisableMouseAccel")];
    opts.disableMouseAccel = maObj ? [maObj boolValue] : YES;
    id skObj = [ud objectForKey:prefKey(@"SkipLauncher")];
    opts.skipLauncher = skObj ? [skObj boolValue] : NO;

    // Enhanced Visuals (Metal): the individual toggles are the source of truth and the preset tag is
    // re-derived from them, so a hand-edited value can never leave the popup out of sync.
    FNVSceneFXConfig fx = {0};
    id fxGtao = [ud objectForKey:prefKey(@"SceneFXGtao")];
    if (fxGtao) fx.gtao = clampInt((int)[fxGtao integerValue], 0, 2);
    id fxTonemap = [ud objectForKey:prefKey(@"SceneFXTonemap")];
    if (fxTonemap) fx.tonemap = clampInt((int)[fxTonemap integerValue], 0, 2);
    id fxBloom = [ud objectForKey:prefKey(@"SceneFXBloom")];
    if (fxBloom) fx.bloom = [fxBloom boolValue] ? 1 : 0;
    id fxGodrays = [ud objectForKey:prefKey(@"SceneFXGodrays")];
    if (fxGodrays) fx.godrays = [fxGodrays boolValue] ? 1 : 0;
    id fxContact = [ud objectForKey:prefKey(@"SceneFXContact")];
    if (fxContact) fx.contact_shadows = [fxContact boolValue] ? 1 : 0;
    id fxDof = [ud objectForKey:prefKey(@"SceneFXDof")];
    if (fxDof) fx.dof = [fxDof boolValue] ? 1 : 0;
    opts.sceneFX = fx;
    opts.sceneFXPreset = FNVSceneFXPresetForConfig(fx);
#ifndef FNV_GAME_FALLOUT3
    id nvObj = [ud objectForKey:prefKey(@"NVSEMode")];
    opts.nvseMode = nvObj ? [nvObj boolValue] : NO;
#endif

    const char *envPreset = getenv("FNV_PRESET");
    if (envPreset && envPreset[0]) {
        if (!strcasecmp(envPreset, "keep") || !strcmp(envPreset, "0")) opts.preset = 0;
        else if (!strcasecmp(envPreset, "low") || !strcmp(envPreset, "1")) { opts.preset = 1; applyPresetDefaults(&opts, 1); }
        else if (!strcasecmp(envPreset, "medium") || !strcmp(envPreset, "2")) { opts.preset = 2; applyPresetDefaults(&opts, 2); }
        else if (!strcasecmp(envPreset, "high") || !strcmp(envPreset, "3")) { opts.preset = 3; applyPresetDefaults(&opts, 3); }
        else if (!strcasecmp(envPreset, "ultra") || !strcmp(envPreset, "4")) { opts.preset = 4; applyPresetDefaults(&opts, 4); }
    }
    const char *envScale = getenv("FNV_RENDER_SCALE");
    if (envScale && envScale[0]) {
        unsigned v = (unsigned)strtoul(envScale, NULL, 10);
        if (v >= 50u && v <= 100u) opts.renderScale = v;
    }
    const char *envUp = getenv("FNV_UPSCALER");
    if (envUp && envUp[0]) {
        if (!strcasecmp(envUp, "bilinear") || !strcmp(envUp, "0")) opts.upscaler = 0;
        else if (!strcasecmp(envUp, "metalfx") || !strcasecmp(envUp, "spatial") || !strcmp(envUp, "1")) opts.upscaler = 1;
        else if ((!strcasecmp(envUp, "temporal") || !strcasecmp(envUp, "metalfx-temporal") || !strcmp(envUp, "2")) && temporalUpscalerAvailable()) opts.upscaler = 2;
    }
    const char *envSharp = getenv("FNV_SHARPNESS");
    if (envSharp && envSharp[0]) {
        if (!strcasecmp(envSharp, "off") || !strcasecmp(envSharp, "none") || !strcmp(envSharp, "0")) opts.sharpness = 0;
        else if (!strcasecmp(envSharp, "light") || !strcasecmp(envSharp, "low") || !strcmp(envSharp, "1")) opts.sharpness = 1;
        else if (!strcasecmp(envSharp, "balanced") || !strcasecmp(envSharp, "medium") || !strcasecmp(envSharp, "on") || !strcmp(envSharp, "2")) opts.sharpness = 2;
        else if (!strcasecmp(envSharp, "strong") || !strcasecmp(envSharp, "high") || !strcmp(envSharp, "3")) opts.sharpness = 3;
    }
    const char *envAA = getenv("FNV_AA");
    if (envAA && envAA[0]) {
        if (!strcasecmp(envAA, "off") || !strcasecmp(envAA, "none") || !strcmp(envAA, "0")) opts.antiAliasing = 0;
        else if (!strcasecmp(envAA, "smaa") || !strcmp(envAA, "1")) opts.antiAliasing = 1;
        else if (!strcasecmp(envAA, "fxaa") || !strcmp(envAA, "2")) opts.antiAliasing = 2;
    }
    const char *envFov = getenv("FNV_FOV");
    if (envFov && envFov[0]) {
        opts.worldFov = clampInt((int)strtol(envFov, NULL, 10), 75, 105);
        opts.fovPreset = matchingFovPreset(opts.worldFov, opts.firstPersonFov);
    }
    const char *envFpFov = getenv("FNV_1ST_PERSON_FOV");
    if (envFpFov && envFpFov[0]) {
        opts.firstPersonFov = clampInt((int)strtol(envFpFov, NULL, 10), 55, 75);
        opts.fovPreset = matchingFovPreset(opts.worldFov, opts.firstPersonFov);
    }
    const char *envMA = getenv("FNV_MOUSE_ACCEL");
    if (envMA && envMA[0]) opts.disableMouseAccel = (atoi(envMA) == 0);
#ifndef FNV_GAME_FALLOUT3
    const char *envNvse = getenv("FNV_SCRIPT_EXT");
    if (envNvse && envNvse[0]) opts.nvseMode = (atoi(envNvse) != 0);
#endif
    const char *envBorderless = getenv("FNV_BORDERLESS");
    if (envBorderless && envBorderless[0] && atoi(envBorderless) != 0) {
        opts.displayMode = FNVDisplayModeBorderlessFullscreen;
    }
    if (getenv("FNV_WINDOWED")) opts.displayMode = FNVDisplayModeWindowed;
    const char *envFpsLaunch = getenv("FNV_MAX_FPS");
    if (envFpsLaunch && envFpsLaunch[0]) {
        int v = atoi(envFpsLaunch);
        opts.maxFps = (v == 0 || v == 60 || v == 80 || v == 90 || v == 120) ? v : 60;
    }
    return opts;
}

static void saveFalloutOptions(FalloutOptions opts) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setInteger:opts.preset forKey:prefKey(@"QualityPreset")];
    [ud setInteger:(NSInteger)opts.renderScale forKey:prefKey(@"RenderScale")];
    [ud setInteger:opts.upscaler forKey:prefKey(@"Upscaler")];
    [ud setInteger:opts.sharpness forKey:prefKey(@"Sharpness")];
    [ud setInteger:opts.antiAliasing forKey:prefKey(@"AntiAliasing")];
    [ud setInteger:opts.anisotropy forKey:prefKey(@"Anisotropy")];
    [ud setInteger:opts.screenEffects forKey:prefKey(@"ScreenEffects")];
    [ud setBool:opts.vsync forKey:prefKey(@"VSync")];
    [ud setInteger:opts.maxFps forKey:prefKey(@"MaxFPS")];
    [ud setInteger:opts.lsfgMode forKey:prefKey(@"LSFGMode")];

    [ud setInteger:opts.textureSize forKey:prefKey(@"TextureSize")];
    [ud setInteger:opts.radialBlurQuality forKey:prefKey(@"RadialBlurQuality")];
    [ud setBool:opts.depthOfField forKey:prefKey(@"DepthOfField")];
    [ud setBool:opts.transparencyMultisampling forKey:prefKey(@"TransparencyMultisampling")];
    [ud setInteger:opts.decalCap forKey:prefKey(@"DecalCap")];

    [ud setBool:opts.waterRefractions forKey:prefKey(@"WaterRefractions")];
    [ud setBool:opts.waterReflections forKey:prefKey(@"WaterReflections")];
    [ud setInteger:opts.waterReflectionQuality forKey:prefKey(@"WaterReflectionQuality")];
    [ud setBool:opts.waterSoftReflections forKey:prefKey(@"WaterSoftReflections")];
    [ud setBool:opts.waterFullSceneReflections forKey:prefKey(@"WaterFullSceneReflections")];
    [ud setBool:opts.waterFullDetailReflections forKey:prefKey(@"WaterFullDetailReflections")];
    [ud setBool:opts.waterDisplacement forKey:prefKey(@"WaterDisplacement")];
    [ud setBool:opts.waterDepthFog forKey:prefKey(@"WaterDepthFog")];
    [ud setInteger:opts.waterMultisampling forKey:prefKey(@"WaterMultisampling")];

    [ud setBool:opts.enableShadows forKey:prefKey(@"EnableShadows")];
    [ud setInteger:opts.shadowQuality forKey:prefKey(@"AdvShadowQuality")];
    [ud setInteger:opts.shadowFiltering forKey:prefKey(@"ShadowFiltering")];
    [ud setInteger:opts.maxInteriorShadows forKey:prefKey(@"MaxInteriorShadows")];
    [ud setInteger:opts.maxExteriorShadows forKey:prefKey(@"MaxExteriorShadows")];

    [ud setInteger:opts.objectFade forKey:prefKey(@"ObjectFade")];
    [ud setInteger:opts.actorFade forKey:prefKey(@"ActorFade")];
    [ud setInteger:opts.grassFade forKey:prefKey(@"GrassFade")];
    [ud setInteger:opts.specularityFade forKey:prefKey(@"SpecularityFade")];
    [ud setInteger:opts.lightFade forKey:prefKey(@"LightFade")];
    [ud setInteger:opts.itemFade forKey:prefKey(@"ItemFade")];
    [ud setInteger:opts.shadowFade forKey:prefKey(@"ShadowFade")];

    [ud setInteger:opts.treeLodFade forKey:prefKey(@"TreeLodFade")];
    [ud setInteger:opts.objectLodFade forKey:prefKey(@"ObjectLodFade")];
    [ud setInteger:opts.landQuality forKey:prefKey(@"LandQuality")];

    [ud setInteger:opts.fovPreset forKey:prefKey(@"FovPreset")];
    [ud setInteger:opts.worldFov forKey:prefKey(@"WorldFov")];
    [ud setInteger:opts.firstPersonFov forKey:prefKey(@"FirstPersonFov")];
    [ud setInteger:opts.displayMode forKey:prefKey(@"DisplayMode")];
    [ud setBool:(opts.displayMode != FNVDisplayModeWindowed) forKey:prefKey(@"Fullscreen")];
    [ud setBool:opts.disableMouseAccel forKey:prefKey(@"DisableMouseAccel")];
#ifndef FNV_GAME_FALLOUT3
    [ud setBool:opts.nvseMode forKey:prefKey(@"NVSEMode")];
#endif
    [ud setBool:opts.skipLauncher forKey:prefKey(@"SkipLauncher")];

    // Enhanced Visuals (Metal): persist the preset tag and every individual toggle.
    [ud setInteger:(NSInteger)opts.sceneFXPreset forKey:prefKey(@"SceneFXPreset")];
    [ud setInteger:opts.sceneFX.gtao forKey:prefKey(@"SceneFXGtao")];
    [ud setInteger:opts.sceneFX.tonemap forKey:prefKey(@"SceneFXTonemap")];
    [ud setBool:(opts.sceneFX.bloom != 0) forKey:prefKey(@"SceneFXBloom")];
    [ud setBool:(opts.sceneFX.godrays != 0) forKey:prefKey(@"SceneFXGodrays")];
    [ud setBool:(opts.sceneFX.contact_shadows != 0) forKey:prefKey(@"SceneFXContact")];
    [ud setBool:(opts.sceneFX.dof != 0) forKey:prefKey(@"SceneFXDof")];
    [ud synchronize];
}

@interface FNVOptionsController ()
@property (nonatomic) unsigned nativeW;
@property (nonatomic) unsigned nativeH;
@property (nonatomic) unsigned fullPanelH;
@property (nonatomic) unsigned backingW;
@property (nonatomic) unsigned backingH;
@property (nonatomic) int refreshHz;
@property (nonatomic) FalloutOptions workingOpts;
@property (nonatomic) FalloutOptions savedOpts;
@property (nonatomic) BOOL hasSavedOpts;
@property (nonatomic, copy) void (^onPlay)(FNVLaunchSettings settings);

// Main window controls
@property (nonatomic, strong) NSWindow *optionsWindow;
@property (nonatomic, strong) NSPopUpButton *presetPopup;
@property (nonatomic, strong) NSButton *advancedBtn;
@property (nonatomic, strong) NSPopUpButton *scalePopup;
@property (nonatomic, strong) NSPopUpButton *upscalerPopup;
@property (nonatomic, strong) NSPopUpButton *sharpnessPopup;
@property (nonatomic, strong) NSPopUpButton *reshadePopup;
@property (nonatomic, strong) NSPopUpButton *aaPopup;
@property (nonatomic, strong) NSTextField *resPreviewLabel;
@property (nonatomic, strong) NSPopUpButton *anisoPopup;
@property (nonatomic, strong) NSPopUpButton *effectsPopup;
@property (nonatomic, strong) NSPopUpButton *displayPopup;
@property (nonatomic, strong) NSPopUpButton *fpsPopup;
@property (nonatomic, strong) NSPopUpButton *lsfgPopup;
@property (nonatomic, strong) NSButton *lsfgDllBtn;
@property (nonatomic, strong) NSButton *vsyncCheck;
@property (nonatomic, strong) NSPopUpButton *fovPresetPopup;
@property (nonatomic, strong) NSSlider *worldFovSlider;
@property (nonatomic, strong) NSSlider *firstPersonFovSlider;
@property (nonatomic, strong) NSTextField *worldFovValueLabel;
@property (nonatomic, strong) NSTextField *firstPersonFovValueLabel;
@property (nonatomic, strong) NSTextField *fovTipLabel;
@property (nonatomic, strong) NSButton *mouseAccelCheck;
@property (nonatomic, strong) NSButton *nvseModeCheck;
@property (nonatomic, strong) NSButton *skipLauncherCheck;

// Enhanced Visuals (Metal): SceneFX preset row + Customize… modal sheet.
@property (nonatomic) FNVSceneFXConfig workingSceneFX;
@property (nonatomic, strong) NSPopUpButton *sceneFXPopup;
@property (nonatomic, strong) NSWindow *sceneFXWindow;
@property (nonatomic, strong) NSPopUpButton *sceneFXGtaoPopup;
@property (nonatomic, strong) NSPopUpButton *sceneFXTonemapPopup;
@property (nonatomic, strong) NSButton *sceneFXBloomCheck;
@property (nonatomic, strong) NSButton *sceneFXGodraysCheck;
@property (nonatomic, strong) NSButton *sceneFXContactCheck;
@property (nonatomic, strong) NSButton *sceneFXDofCheck;
@property (nonatomic, strong) NSTextField *sceneFXNoteLabel;

// Advanced sheet controls
@property (nonatomic, strong) NSWindow *advancedWindow;
// Detail
@property (nonatomic, strong) NSPopUpButton *advTexturePopup;
@property (nonatomic, strong) NSPopUpButton *advRadialBlurPopup;
@property (nonatomic, strong) NSButton *advDofCheck;
@property (nonatomic, strong) NSButton *advTransMsCheck;
@property (nonatomic, strong) NSSlider *advDecalCapSlider;
@property (nonatomic, strong) NSTextField *advDecalCapLabel;
// Water
@property (nonatomic, strong) NSButton *advWaterRefrCheck;
@property (nonatomic, strong) NSButton *advWaterReflCheck;
@property (nonatomic, strong) NSPopUpButton *advWaterReflQualityPopup;
@property (nonatomic, strong) NSButton *advWaterSoftReflCheck;
@property (nonatomic, strong) NSButton *advWaterFullSceneCheck;
@property (nonatomic, strong) NSButton *advWaterFullDetailCheck;
@property (nonatomic, strong) NSButton *advWaterDisplacementCheck;
@property (nonatomic, strong) NSButton *advWaterDepthFogCheck;
@property (nonatomic, strong) NSPopUpButton *advWaterMsPopup;
// Shadows
@property (nonatomic, strong) NSButton *advEnableShadowsCheck;
@property (nonatomic, strong) NSPopUpButton *advShadowQualityPopup;
@property (nonatomic, strong) NSPopUpButton *advShadowFilterPopup;
@property (nonatomic, strong) NSSlider *advMaxIntShadowsSlider;
@property (nonatomic, strong) NSTextField *advMaxIntShadowsLabel;
@property (nonatomic, strong) NSSlider *advMaxExtShadowsSlider;
@property (nonatomic, strong) NSTextField *advMaxExtShadowsLabel;
// View Distance
@property (nonatomic, strong) NSSlider *advObjectFadeSlider;
@property (nonatomic, strong) NSTextField *advObjectFadeLabel;
@property (nonatomic, strong) NSSlider *advActorFadeSlider;
@property (nonatomic, strong) NSTextField *advActorFadeLabel;
@property (nonatomic, strong) NSSlider *advGrassFadeSlider;
@property (nonatomic, strong) NSTextField *advGrassFadeLabel;
@property (nonatomic, strong) NSSlider *advSpecFadeSlider;
@property (nonatomic, strong) NSTextField *advSpecFadeLabel;
@property (nonatomic, strong) NSSlider *advLightFadeSlider;
@property (nonatomic, strong) NSTextField *advLightFadeLabel;
@property (nonatomic, strong) NSSlider *advItemFadeSlider;
@property (nonatomic, strong) NSTextField *advItemFadeLabel;
@property (nonatomic, strong) NSSlider *advShadowFadeSlider;
@property (nonatomic, strong) NSTextField *advShadowFadeLabel;
// Distant LOD
@property (nonatomic, strong) NSSlider *advTreeLodSlider;
@property (nonatomic, strong) NSTextField *advTreeLodLabel;
@property (nonatomic, strong) NSSlider *advObjectLodSlider;
@property (nonatomic, strong) NSTextField *advObjectLodLabel;
@property (nonatomic, strong) NSSlider *advLandQualitySlider;
@property (nonatomic, strong) NSTextField *advLandQualityLabel;
@end

@implementation FNVOptionsController

- (instancetype)initWithNativeW:(unsigned)nativeW
                        nativeH:(unsigned)nativeH
                     fullPanelH:(unsigned)fullPanelH
                       backingW:(unsigned)backingW
                       backingH:(unsigned)backingH
                      refreshHz:(int)refreshHz {
    self = [super init];
    if (self) {
        _nativeW = nativeW;
        _nativeH = nativeH;
        _fullPanelH = fullPanelH ?: nativeH;
        _backingW = backingW;
        _backingH = backingH;
        _refreshHz = refreshHz;
    }
    return self;
}

- (BOOL)shouldShowLauncher {
    FalloutOptions opts = loadFalloutOptions();
    const char *headlessEnv = getenv("FNV_HEADLESS");
    BOOL isHeadless = (headlessEnv && headlessEnv[0] && headlessEnv[0] != '0');
    BOOL optionHeld = (NSEvent.modifierFlags & NSEventModifierFlagOption) != 0;
    return !isHeadless && !getenv("FNV_SKIP_LAUNCHER") && (!opts.skipLauncher || optionHeld);
}

- (void)enableOptionsOnNextLaunch {
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:prefKey(@"SkipLauncher")];
    [NSUserDefaults.standardUserDefaults synchronize];
}

- (FNVLaunchSettings)currentLaunchSettings {
    FalloutOptions opts = loadFalloutOptions();
    self.savedOpts = opts;
    self.hasSavedOpts = YES;
    FNVLaunchSettings settings = {opts.renderScale, opts.upscaler, opts.antiAliasing, opts.displayMode,
                                  opts.maxFps, opts.vsync, opts.lsfgMode, opts.sharpness, opts.sceneFX};
    return settings;
}

- (void)updateDetailControlsEnabled {
    BOOL enable = (self.presetPopup.selectedItem.tag != 0);
    self.anisoPopup.enabled = enable;
    self.effectsPopup.enabled = enable;
    self.advancedBtn.enabled = enable;
}

- (void)presetChanged:(id)sender {
    (void)sender;
    int p = (int)self.presetPopup.selectedItem.tag;
    if (p > 0) {
        FalloutOptions tmp = self.workingOpts;
        tmp.preset = p;
        applyPresetDefaults(&tmp, p);
        self.workingOpts = tmp;
        [self.anisoPopup selectItemWithTag:tmp.anisotropy];
        [self.effectsPopup selectItemWithTag:tmp.screenEffects];
    } else {
        FalloutOptions tmp = self.workingOpts;
        tmp.preset = 0;
        self.workingOpts = tmp;
    }
    [self updateDetailControlsEnabled];
}

- (void)updateResolutionPreview {
    unsigned pct = (unsigned)self.scalePopup.selectedItem.tag;
    if (pct < 50u) pct = 50u;
    if (pct > 100u) pct = 100u;
    unsigned outH = (self.displayPopup && self.displayPopup.selectedItem.tag == FNVDisplayModeBorderlessFullscreen && self.fullPanelH > 0)
        ? self.fullPanelH
        : self.nativeH;
    unsigned rw = self.nativeW, rh = outH;
    if (pct < 100u) {
        rw = ((self.nativeW * pct / 100u) + 1u) & ~1u;
        rh = ((outH * pct / 100u) + 1u) & ~1u;
        if (rw < 640u) rw = 640u;
        if (rh < 480u) rh = 480u;
    }
    BOOL scaled = (rw != self.nativeW || rh != outH);
    BOOL temporal = scaled && (self.upscalerPopup.selectedItem.tag == 2);
    self.upscalerPopup.enabled = scaled;
    if (self.aaPopup) {
        self.aaPopup.enabled = !temporal;
        self.aaPopup.toolTip = temporal
            ? @"Anti-aliasing is handled by MetalFX Temporal when Render Scale < 100%."
            : nil;
    }
    if (temporal) {
        self.resPreviewLabel.stringValue = [NSString stringWithFormat:@"Scene: %ux%u → %ux%u (MetalFX Temporal · Native HUD)",
                                            rw, rh, self.nativeW, outH];
    } else if (scaled) {
        NSString *up = (self.upscalerPopup.selectedItem.tag == 1) ? @"MetalFX Spatial" : @"Bilinear";
        self.resPreviewLabel.stringValue = [NSString stringWithFormat:@"Render: %ux%u → %ux%u (%@)",
                                            rw, rh, self.nativeW, outH, up];
    } else {
        self.resPreviewLabel.stringValue = [NSString stringWithFormat:@"Render: %ux%u (Native)",
                                            self.nativeW, outH];
    }
}

- (void)scaleChanged:(id)sender { (void)sender; [self updateResolutionPreview]; }
- (void)upscalerChanged:(id)sender { (void)sender; [self updateResolutionPreview]; }
- (void)displayModeChanged:(id)sender { (void)sender; [self updateResolutionPreview]; }

- (void)updateFovUI {
    int fp = (int)self.fovPresetPopup.selectedItem.tag;
    int wf = clampInt((int)llround(self.worldFovSlider.doubleValue), 75, 105);
    int fpf = clampInt((int)llround(self.firstPersonFovSlider.doubleValue), 55, 75);
    BOOL enable = (fp != 0);
    self.worldFovSlider.enabled = enable;
    self.firstPersonFovSlider.enabled = enable;
    self.worldFovValueLabel.stringValue = [NSString stringWithFormat:@"%d°", wf];
    self.firstPersonFovValueLabel.stringValue = [NSString stringWithFormat:@"%d°", fpf];
    self.worldFovValueLabel.textColor = enable ? NSColor.labelColor : NSColor.tertiaryLabelColor;
    self.firstPersonFovValueLabel.textColor = enable ? NSColor.labelColor : NSColor.tertiaryLabelColor;
    if (!enable) {
        self.fovTipLabel.stringValue = @"Keeping existing FOV settings in FALLOUT.INI.";
    } else if (fpf > 65) {
        self.fovTipLabel.stringValue = @"Pip-Boy stays 75°. >65° 1st-person may clip arms or iron sights.";
    } else {
        self.fovTipLabel.stringValue = @"Pip-Boy & terminals stay at 75° (untouched).";
    }
}

- (void)fovPresetChanged:(id)sender {
    (void)sender;
    int fp = (int)self.fovPresetPopup.selectedItem.tag;
    if (fp >= 1 && fp <= 3) {
        FalloutOptions tmp = {0};
        applyFovPresetDefaults(&tmp, fp);
        self.worldFovSlider.integerValue = tmp.worldFov;
        self.firstPersonFovSlider.integerValue = tmp.firstPersonFov;
    }
    [self updateFovUI];
}

- (void)fovSliderChanged:(id)sender {
    (void)sender;
    int wf = clampInt((int)llround(self.worldFovSlider.doubleValue), 75, 105);
    int fpf = clampInt((int)llround(self.firstPersonFovSlider.doubleValue), 55, 75);
    self.worldFovSlider.integerValue = wf;
    self.firstPersonFovSlider.integerValue = fpf;
    [self.fovPresetPopup selectItemWithTag:matchingFovPreset(wf, fpf)];
    [self updateFovUI];
}

#pragma mark - Enhanced Visuals (Metal) / SceneFX

- (void)applySceneFXToggles:(FNVSceneFXConfig)fx {
    if (!self.sceneFXWindow) return;
    [self.sceneFXGtaoPopup selectItemWithTag:fx.gtao];
    [self.sceneFXTonemapPopup selectItemWithTag:fx.tonemap];
    self.sceneFXBloomCheck.state = fx.bloom ? NSControlStateValueOn : NSControlStateValueOff;
    self.sceneFXGodraysCheck.state = fx.godrays ? NSControlStateValueOn : NSControlStateValueOff;
    self.sceneFXContactCheck.state = fx.contact_shadows ? NSControlStateValueOn : NSControlStateValueOff;
    self.sceneFXDofCheck.state = fx.dof ? NSControlStateValueOn : NSControlStateValueOff;
}

- (FNVSceneFXConfig)sceneFXFromControls {
    FNVSceneFXConfig fx = {0};
    fx.gtao = clampInt((int)self.sceneFXGtaoPopup.selectedItem.tag, 0, 2);
    fx.tonemap = clampInt((int)self.sceneFXTonemapPopup.selectedItem.tag, 0, 2);
    fx.bloom = (self.sceneFXBloomCheck.state == NSControlStateValueOn) ? 1 : 0;
    fx.godrays = (self.sceneFXGodraysCheck.state == NSControlStateValueOn) ? 1 : 0;
    fx.contact_shadows = (self.sceneFXContactCheck.state == NSControlStateValueOn) ? 1 : 0;
    fx.dof = (self.sceneFXDofCheck.state == NSControlStateValueOn) ? 1 : 0;
    return fx;
}

- (void)updateSceneFXNote {
    if (!self.sceneFXNoteLabel) return;
    if (!isMtld3dBackend()) {
        self.sceneFXNoteLabel.stringValue = @"Needs the mtld3d renderer (the default). Effects are ignored on the legacy path.";
    } else {
        self.sceneFXNoteLabel.stringValue = @"Native Metal post-processing under the HUD. Off is the zero-cost default.";
    }
}

- (void)ensureSceneFXWindow {
    if (self.sceneFXWindow) return;

    NSRect rect = NSMakeRect(0, 0, 432, 272);
    self.sceneFXWindow = [[NSWindow alloc] initWithContentRect:rect
                                                     styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                       backing:NSBackingStoreBuffered
                                                         defer:NO];
    self.sceneFXWindow.title = [NSString stringWithFormat:@"%@ — Enhanced Visuals", GAME_TITLE];
    self.sceneFXWindow.releasedWhenClosed = NO;
    NSView *cv = self.sceneFXWindow.contentView;

    NSTextField *hdr = [NSTextField labelWithString:@"Enhanced Visuals (Metal)"];
    hdr.font = [NSFont boldSystemFontOfSize:14];
    hdr.frame = NSMakeRect(20, 236, 392, 20);
    [cv addSubview:hdr];

    NSTextField *sub = [NSTextField labelWithString:@"Native Metal post-processing applied under the HUD before it is drawn."];
    sub.font = [NSFont systemFontOfSize:11];
    sub.textColor = NSColor.secondaryLabelColor;
    sub.frame = NSMakeRect(20, 216, 392, 16);
    [cv addSubview:sub];

    NSBox *sepTop = [[NSBox alloc] initWithFrame:NSMakeRect(20, 206, 392, 1)];
    sepTop.boxType = NSBoxSeparator;
    [cv addSubview:sepTop];

    NSTextField *(^mkRowLabel)(NSString *, CGFloat) = ^NSTextField *(NSString *txt, CGFloat y) {
        NSTextField *l = [NSTextField labelWithString:txt];
        l.alignment = NSTextAlignmentRight;
        l.frame = NSMakeRect(20, y, 140, 20);
        [cv addSubview:l];
        return l;
    };

    mkRowLabel(@"Ambient Occlusion:", 172);
    self.sceneFXGtaoPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(168, 170, 244, 26) pullsDown:NO];
    [cv addSubview:self.sceneFXGtaoPopup];
    [self.sceneFXGtaoPopup addItemWithTitle:@"Off"]; self.sceneFXGtaoPopup.lastItem.tag = 0;
    [self.sceneFXGtaoPopup addItemWithTitle:@"Medium (GTAO)"]; self.sceneFXGtaoPopup.lastItem.tag = 1;
    [self.sceneFXGtaoPopup addItemWithTitle:@"High (GTAO)"]; self.sceneFXGtaoPopup.lastItem.tag = 2;
    self.sceneFXGtaoPopup.target = self;
    self.sceneFXGtaoPopup.action = @selector(sceneFXControlChanged:);
    self.sceneFXGtaoPopup.toolTip = @"Half-resolution ambient occlusion with a first-person / sky mask. High traces three directions instead of two.";

    mkRowLabel(@"Tone Mapping:", 140);
    self.sceneFXTonemapPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(168, 138, 244, 26) pullsDown:NO];
    [cv addSubview:self.sceneFXTonemapPopup];
    [self.sceneFXTonemapPopup addItemWithTitle:@"Off"]; self.sceneFXTonemapPopup.lastItem.tag = 0;
    [self.sceneFXTonemapPopup addItemWithTitle:@"Subtle"]; self.sceneFXTonemapPopup.lastItem.tag = 1;
    [self.sceneFXTonemapPopup addItemWithTitle:@"Warm (SE Style)"]; self.sceneFXTonemapPopup.lastItem.tag = 2;
    self.sceneFXTonemapPopup.target = self;
    self.sceneFXTonemapPopup.action = @selector(sceneFXControlChanged:);
    self.sceneFXTonemapPopup.toolTip = @"LDR-safe filmic S-curve with a lifted toe. Warm adds a warm highlight balance.";

    mkRowLabel(@"Effects:", 108);
    self.sceneFXBloomCheck = [NSButton checkboxWithTitle:@"Bloom" target:self action:@selector(sceneFXControlChanged:)];
    self.sceneFXBloomCheck.frame = NSMakeRect(168, 109, 138, 18);
    self.sceneFXBloomCheck.toolTip = @"LDR-safe four-level bloom pyramid. Fire, muzzle flashes and energy weapons glow; bright sky does not.";
    [cv addSubview:self.sceneFXBloomCheck];

    self.sceneFXGodraysCheck = [NSButton checkboxWithTitle:@"God Rays" target:self action:@selector(sceneFXControlChanged:)];
    self.sceneFXGodraysCheck.frame = NSMakeRect(314, 109, 98, 18);
    self.sceneFXGodraysCheck.toolTip = @"Quarter-resolution screen-space light shafts projected from the real 3D sun position.";
    [cv addSubview:self.sceneFXGodraysCheck];

    self.sceneFXContactCheck = [NSButton checkboxWithTitle:@"Contact Shadows" target:self action:@selector(sceneFXControlChanged:)];
    self.sceneFXContactCheck.frame = NSMakeRect(168, 86, 138, 18);
    self.sceneFXContactCheck.toolTip = @"Short screen-space sunlight contact shadows along the real engine sun direction.";
    [cv addSubview:self.sceneFXContactCheck];

    self.sceneFXDofCheck = [NSButton checkboxWithTitle:@"Subtle DoF" target:self action:@selector(sceneFXControlChanged:)];
    self.sceneFXDofCheck.frame = NSMakeRect(314, 86, 98, 18);
    self.sceneFXDofCheck.toolTip = @"Optional subtle depth of field for distant backgrounds and dialogue depth. First-person hands and weapons are never blurred.";
    [cv addSubview:self.sceneFXDofCheck];

    self.sceneFXNoteLabel = [NSTextField wrappingLabelWithString:@""];
    self.sceneFXNoteLabel.font = [NSFont systemFontOfSize:11];
    self.sceneFXNoteLabel.textColor = NSColor.secondaryLabelColor;
    self.sceneFXNoteLabel.maximumNumberOfLines = 2;
    self.sceneFXNoteLabel.frame = NSMakeRect(20, 52, 392, 28);
    [cv addSubview:self.sceneFXNoteLabel];

    NSBox *sepBot = [[NSBox alloc] initWithFrame:NSMakeRect(20, 46, 392, 1)];
    sepBot.boxType = NSBoxSeparator;
    [cv addSubview:sepBot];

    NSButton *cancelBtn = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(sceneFXSheetCancelClicked:)];
    cancelBtn.frame = NSMakeRect(240, 12, 82, 28);
    cancelBtn.keyEquivalent = @"\033";
    [cv addSubview:cancelBtn];

    NSButton *okBtn = [NSButton buttonWithTitle:@"OK" target:self action:@selector(sceneFXSheetOkClicked:)];
    okBtn.frame = NSMakeRect(330, 12, 82, 28);
    okBtn.keyEquivalent = @"\r";
    [cv addSubview:okBtn];
}

- (void)sceneFXCustomizeClicked:(id)sender {
    (void)sender;
    [self ensureSceneFXWindow];
    [self applySceneFXToggles:self.workingSceneFX];
    [self updateSceneFXNote];
    [self.optionsWindow beginSheet:self.sceneFXWindow completionHandler:nil];
}

- (void)sceneFXSheetCancelClicked:(id)sender {
    (void)sender;
    [self.sceneFXPopup selectItemWithTag:FNVSceneFXPresetForConfig(self.workingSceneFX)];
    [self.optionsWindow endSheet:self.sceneFXWindow returnCode:NSModalResponseCancel];
}

- (void)sceneFXSheetOkClicked:(id)sender {
    (void)sender;
    FNVSceneFXConfig fx = [self sceneFXFromControls];
    self.workingSceneFX = fx;
    [self.sceneFXPopup selectItemWithTag:FNVSceneFXPresetForConfig(fx)];
    [self.optionsWindow endSheet:self.sceneFXWindow returnCode:NSModalResponseOK];
}

- (void)sceneFXPresetChanged:(id)sender {
    FNVSceneFXPresetKind preset = (FNVSceneFXPresetKind)self.sceneFXPopup.selectedItem.tag;
    if (preset == FNVSceneFXPresetCustom) {
        [self sceneFXCustomizeClicked:sender];
        return;
    }
    self.workingSceneFX = FNVSceneFXConfigForPreset(preset);
    [self applySceneFXToggles:self.workingSceneFX];
    [self updateSceneFXNote];
}

- (void)sceneFXControlChanged:(id)sender {
    (void)sender;
    [self updateSceneFXNote];
}

#pragma mark - Advanced Sheet

- (void)updateAdvancedWaterEnabled {
    BOOL refl = (self.advWaterReflCheck.state == NSControlStateValueOn);
    self.advWaterReflQualityPopup.enabled = refl;
    self.advWaterSoftReflCheck.enabled = refl;
    self.advWaterFullSceneCheck.enabled = refl;
    self.advWaterFullDetailCheck.enabled = refl;
}

- (void)updateAdvancedShadowsEnabled {
    BOOL sh = (self.advEnableShadowsCheck.state == NSControlStateValueOn);
    self.advShadowQualityPopup.enabled = sh;
    self.advShadowFilterPopup.enabled = sh;
    self.advMaxIntShadowsSlider.enabled = sh;
    self.advMaxExtShadowsSlider.enabled = sh;
    self.advMaxIntShadowsLabel.textColor = sh ? NSColor.labelColor : NSColor.tertiaryLabelColor;
    self.advMaxExtShadowsLabel.textColor = sh ? NSColor.labelColor : NSColor.tertiaryLabelColor;
}

- (void)advWaterReflToggled:(id)sender { (void)sender; [self updateAdvancedWaterEnabled]; }
- (void)advShadowsToggled:(id)sender { (void)sender; [self updateAdvancedShadowsEnabled]; }

- (void)advSliderChanged:(id)sender {
    (void)sender;
    self.advDecalCapLabel.stringValue = [NSString stringWithFormat:@"%d", (int)llround(self.advDecalCapSlider.doubleValue)];
    self.advMaxIntShadowsLabel.stringValue = [NSString stringWithFormat:@"%d", (int)llround(self.advMaxIntShadowsSlider.doubleValue)];
    self.advMaxExtShadowsLabel.stringValue = [NSString stringWithFormat:@"%d", (int)llround(self.advMaxExtShadowsSlider.doubleValue)];
    self.advObjectFadeLabel.stringValue = [NSString stringWithFormat:@"%d", (int)llround(self.advObjectFadeSlider.doubleValue)];
    self.advActorFadeLabel.stringValue = [NSString stringWithFormat:@"%d", (int)llround(self.advActorFadeSlider.doubleValue)];
    self.advGrassFadeLabel.stringValue = [NSString stringWithFormat:@"%d", (int)llround(self.advGrassFadeSlider.doubleValue)];
    self.advSpecFadeLabel.stringValue = [NSString stringWithFormat:@"%d", (int)llround(self.advSpecFadeSlider.doubleValue)];
    self.advLightFadeLabel.stringValue = [NSString stringWithFormat:@"%d", (int)llround(self.advLightFadeSlider.doubleValue)];
    self.advItemFadeLabel.stringValue = [NSString stringWithFormat:@"%d", (int)llround(self.advItemFadeSlider.doubleValue)];
    self.advShadowFadeLabel.stringValue = [NSString stringWithFormat:@"%d", (int)llround(self.advShadowFadeSlider.doubleValue)];
    self.advTreeLodLabel.stringValue = [NSString stringWithFormat:@"%d", (int)llround(self.advTreeLodSlider.doubleValue)];
    self.advObjectLodLabel.stringValue = [NSString stringWithFormat:@"%d", (int)llround(self.advObjectLodSlider.doubleValue)];
    self.advLandQualityLabel.stringValue = [NSString stringWithFormat:@"%d", (int)llround(self.advLandQualitySlider.doubleValue)];
}

- (void)populateAdvancedControlsFrom:(FalloutOptions)opts {
    [self.advTexturePopup selectItemWithTag:opts.textureSize];
    [self.advRadialBlurPopup selectItemWithTag:opts.radialBlurQuality];
    self.advDofCheck.state = opts.depthOfField ? NSControlStateValueOn : NSControlStateValueOff;
    self.advTransMsCheck.state = opts.transparencyMultisampling ? NSControlStateValueOn : NSControlStateValueOff;
    self.advDecalCapSlider.integerValue = opts.decalCap;

    self.advWaterRefrCheck.state = opts.waterRefractions ? NSControlStateValueOn : NSControlStateValueOff;
    self.advWaterReflCheck.state = opts.waterReflections ? NSControlStateValueOn : NSControlStateValueOff;
    [self.advWaterReflQualityPopup selectItemWithTag:opts.waterReflectionQuality];
    self.advWaterSoftReflCheck.state = opts.waterSoftReflections ? NSControlStateValueOn : NSControlStateValueOff;
    self.advWaterFullSceneCheck.state = opts.waterFullSceneReflections ? NSControlStateValueOn : NSControlStateValueOff;
    self.advWaterFullDetailCheck.state = opts.waterFullDetailReflections ? NSControlStateValueOn : NSControlStateValueOff;
    self.advWaterDisplacementCheck.state = opts.waterDisplacement ? NSControlStateValueOn : NSControlStateValueOff;
    self.advWaterDepthFogCheck.state = opts.waterDepthFog ? NSControlStateValueOn : NSControlStateValueOff;
    [self.advWaterMsPopup selectItemWithTag:opts.waterMultisampling];

    self.advEnableShadowsCheck.state = opts.enableShadows ? NSControlStateValueOn : NSControlStateValueOff;
    [self.advShadowQualityPopup selectItemWithTag:opts.shadowQuality];
    [self.advShadowFilterPopup selectItemWithTag:opts.shadowFiltering];
    self.advMaxIntShadowsSlider.integerValue = opts.maxInteriorShadows;
    self.advMaxExtShadowsSlider.integerValue = opts.maxExteriorShadows;

    self.advObjectFadeSlider.integerValue = opts.objectFade;
    self.advActorFadeSlider.integerValue = opts.actorFade;
    self.advGrassFadeSlider.integerValue = opts.grassFade;
    self.advSpecFadeSlider.integerValue = opts.specularityFade;
    self.advLightFadeSlider.integerValue = opts.lightFade;
    self.advItemFadeSlider.integerValue = opts.itemFade;
    self.advShadowFadeSlider.integerValue = opts.shadowFade;

    self.advTreeLodSlider.integerValue = opts.treeLodFade;
    self.advObjectLodSlider.integerValue = opts.objectLodFade;
    self.advLandQualitySlider.integerValue = opts.landQuality;

    [self advSliderChanged:nil];
    [self updateAdvancedWaterEnabled];
    [self updateAdvancedShadowsEnabled];
}

- (void)readAdvancedControlsInto:(FalloutOptions *)opts {
    opts->textureSize = (int)self.advTexturePopup.selectedItem.tag;
    opts->radialBlurQuality = (int)self.advRadialBlurPopup.selectedItem.tag;
    opts->depthOfField = (self.advDofCheck.state == NSControlStateValueOn);
    opts->transparencyMultisampling = (self.advTransMsCheck.state == NSControlStateValueOn);
    opts->decalCap = clampInt((int)llround(self.advDecalCapSlider.doubleValue), 2, 10);

    opts->waterRefractions = (self.advWaterRefrCheck.state == NSControlStateValueOn);
    opts->waterReflections = (self.advWaterReflCheck.state == NSControlStateValueOn);
    opts->waterReflectionQuality = (int)self.advWaterReflQualityPopup.selectedItem.tag;
    opts->waterSoftReflections = (self.advWaterSoftReflCheck.state == NSControlStateValueOn);
    opts->waterFullSceneReflections = (self.advWaterFullSceneCheck.state == NSControlStateValueOn);
    opts->waterFullDetailReflections = (self.advWaterFullDetailCheck.state == NSControlStateValueOn);
    opts->waterDisplacement = (self.advWaterDisplacementCheck.state == NSControlStateValueOn);
    opts->waterDepthFog = (self.advWaterDepthFogCheck.state == NSControlStateValueOn);
    opts->waterMultisampling = (int)self.advWaterMsPopup.selectedItem.tag;

    opts->enableShadows = (self.advEnableShadowsCheck.state == NSControlStateValueOn);
    opts->shadowQuality = (int)self.advShadowQualityPopup.selectedItem.tag;
    opts->shadowFiltering = (int)self.advShadowFilterPopup.selectedItem.tag;
    opts->maxInteriorShadows = clampInt((int)llround(self.advMaxIntShadowsSlider.doubleValue), 2, 6);
    opts->maxExteriorShadows = clampInt((int)llround(self.advMaxExtShadowsSlider.doubleValue), 2, 6);

    opts->objectFade = clampInt((int)llround(self.advObjectFadeSlider.doubleValue), 1, 15);
    opts->actorFade = clampInt((int)llround(self.advActorFadeSlider.doubleValue), 2, 15);
    opts->grassFade = clampInt((int)llround(self.advGrassFadeSlider.doubleValue), 0, 7);
    opts->specularityFade = clampInt((int)llround(self.advSpecFadeSlider.doubleValue), 2, 15);
    opts->lightFade = clampInt((int)llround(self.advLightFadeSlider.doubleValue), 2, 35);
    opts->itemFade = clampInt((int)llround(self.advItemFadeSlider.doubleValue), 1, 15);
    opts->shadowFade = clampInt((int)llround(self.advShadowFadeSlider.doubleValue), 1, 10);

    opts->treeLodFade = clampInt((int)llround(self.advTreeLodSlider.doubleValue), 0, 40);
    opts->objectLodFade = clampInt((int)llround(self.advObjectLodSlider.doubleValue), 25, 50);
    opts->landQuality = clampInt((int)llround(self.advLandQualitySlider.doubleValue), 75, 150);
}

- (void)ensureAdvancedWindow {
    if (self.advancedWindow) return;

    NSRect rect = NSMakeRect(0, 0, 470, 382);
    self.advancedWindow = [[NSWindow alloc] initWithContentRect:rect
                                                      styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                        backing:NSBackingStoreBuffered
                                                          defer:NO];
    self.advancedWindow.title = [NSString stringWithFormat:@"%@ — Advanced Options", GAME_TITLE];
    self.advancedWindow.releasedWhenClosed = NO;
    NSView *cv = self.advancedWindow.contentView;

    NSTabView *tabs = [[NSTabView alloc] initWithFrame:NSMakeRect(16, 54, 438, 314)];
    [cv addSubview:tabs];

    NSTextField *(^mkLabel)(NSView *, NSString *, CGFloat, CGFloat, CGFloat) =
        ^NSTextField *(NSView *v, NSString *txt, CGFloat x, CGFloat y, CGFloat w) {
        NSTextField *l = [NSTextField labelWithString:txt];
        l.alignment = NSTextAlignmentRight;
        l.frame = NSMakeRect(x, y, w, 20);
        [v addSubview:l];
        return l;
    };
    NSPopUpButton *(^mkLMHPopup)(NSView *, CGFloat, CGFloat, CGFloat, BOOL) =
        ^NSPopUpButton *(NSView *v, CGFloat x, CGFloat y, CGFloat w, BOOL invertTags) {
        NSPopUpButton *p = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(x, y, w, 26) pullsDown:NO];
        if (invertTags) {
            // Texture quality: iTexMipMapSkip 2=Low, 1=Medium, 0=High
            [p addItemWithTitle:@"Low"];    p.lastItem.tag = 2;
            [p addItemWithTitle:@"Medium"]; p.lastItem.tag = 1;
            [p addItemWithTitle:@"High"];   p.lastItem.tag = 0;
        } else {
            [p addItemWithTitle:@"Low"];    p.lastItem.tag = 0;
            [p addItemWithTitle:@"Medium"]; p.lastItem.tag = 1;
            [p addItemWithTitle:@"High"];   p.lastItem.tag = 2;
        }
        [v addSubview:p];
        return p;
    };
    void (^mkSliderRow)(NSView *, NSString *, CGFloat, int, int, NSSlider *__strong *, NSTextField *__strong *) =
        ^(NSView *v, NSString *txt, CGFloat y, int lo, int hi, NSSlider *__strong *outS, NSTextField *__strong *outL) {
        mkLabel(v, txt, 8, y, 146);
        NSSlider *s = [NSSlider sliderWithValue:lo minValue:lo maxValue:hi target:self action:@selector(advSliderChanged:)];
        s.frame = NSMakeRect(162, y - 2, 198, 24);
        s.continuous = YES;
        [v addSubview:s];
        NSTextField *val = [NSTextField labelWithString:@""];
        val.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
        val.alignment = NSTextAlignmentRight;
        val.frame = NSMakeRect(366, y, 40, 20);
        [v addSubview:val];
        *outS = s;
        *outL = val;
    };

    // --- Tab 1: Detail ---
    NSTabViewItem *detailItem = [[NSTabViewItem alloc] initWithIdentifier:@"detail"];
    detailItem.label = @"Detail";
    NSView *dv = detailItem.view;
    mkLabel(dv, @"Texture Quality:", 12, 232, 165);
    self.advTexturePopup = mkLMHPopup(dv, 186, 230, 180, YES);
    mkLabel(dv, @"Radial Blur Quality:", 12, 198, 165);
    self.advRadialBlurPopup = mkLMHPopup(dv, 186, 196, 180, NO);
    self.advDofCheck = [NSButton checkboxWithTitle:@"Depth of Field" target:nil action:nil];
    self.advDofCheck.frame = NSMakeRect(186, 164, 210, 18);
    [dv addSubview:self.advDofCheck];
    self.advTransMsCheck = [NSButton checkboxWithTitle:@"Transparency Multisampling" target:nil action:nil];
    self.advTransMsCheck.frame = NSMakeRect(186, 138, 220, 18);
    [dv addSubview:self.advTransMsCheck];
    NSSlider *sDecal = nil; NSTextField *lDecal = nil;
    mkSliderRow(dv, @"Decal Cap:", 98, 2, 10, &sDecal, &lDecal);
    self.advDecalCapSlider = sDecal; self.advDecalCapLabel = lDecal;
    [tabs addTabViewItem:detailItem];

    // --- Tab 2: Water ---
    NSTabViewItem *waterItem = [[NSTabViewItem alloc] initWithIdentifier:@"water"];
    waterItem.label = @"Water";
    NSView *wv = waterItem.view;
    self.advWaterRefrCheck = [NSButton checkboxWithTitle:@"Water Refractions" target:nil action:nil];
    self.advWaterRefrCheck.frame = NSMakeRect(24, 240, 200, 18);
    [wv addSubview:self.advWaterRefrCheck];
    self.advWaterReflCheck = [NSButton checkboxWithTitle:@"Water Reflections" target:self action:@selector(advWaterReflToggled:)];
    self.advWaterReflCheck.frame = NSMakeRect(24, 214, 200, 18);
    [wv addSubview:self.advWaterReflCheck];
    mkLabel(wv, @"Reflection Quality:", 28, 182, 138);
    self.advWaterReflQualityPopup = mkLMHPopup(wv, 174, 180, 160, NO);
    self.advWaterSoftReflCheck = [NSButton checkboxWithTitle:@"Soft Reflections" target:nil action:nil];
    self.advWaterSoftReflCheck.frame = NSMakeRect(48, 152, 220, 18);
    [wv addSubview:self.advWaterSoftReflCheck];
    self.advWaterFullSceneCheck = [NSButton checkboxWithTitle:@"Full Scene Reflections" target:nil action:nil];
    self.advWaterFullSceneCheck.frame = NSMakeRect(48, 128, 220, 18);
    [wv addSubview:self.advWaterFullSceneCheck];
    self.advWaterFullDetailCheck = [NSButton checkboxWithTitle:@"Full Detail Reflections" target:nil action:nil];
    self.advWaterFullDetailCheck.frame = NSMakeRect(48, 104, 220, 18);
    [wv addSubview:self.advWaterFullDetailCheck];
    self.advWaterDisplacementCheck = [NSButton checkboxWithTitle:@"Water Displacement" target:nil action:nil];
    self.advWaterDisplacementCheck.frame = NSMakeRect(24, 74, 200, 18);
    [wv addSubview:self.advWaterDisplacementCheck];
    self.advWaterDepthFogCheck = [NSButton checkboxWithTitle:@"Depth Fog" target:nil action:nil];
    self.advWaterDepthFogCheck.frame = NSMakeRect(228, 74, 160, 18);
    [wv addSubview:self.advWaterDepthFogCheck];
    mkLabel(wv, @"Water Multisampling:", 16, 36, 150);
    self.advWaterMsPopup = mkLMHPopup(wv, 174, 34, 160, NO);
    [tabs addTabViewItem:waterItem];

    // --- Tab 3: Shadows ---
    NSTabViewItem *shadowsItem = [[NSTabViewItem alloc] initWithIdentifier:@"shadows"];
    shadowsItem.label = @"Shadows";
    NSView *sv = shadowsItem.view;
    self.advEnableShadowsCheck = [NSButton checkboxWithTitle:@"Enable Shadows" target:self action:@selector(advShadowsToggled:)];
    self.advEnableShadowsCheck.frame = NSMakeRect(24, 236, 200, 18);
    [sv addSubview:self.advEnableShadowsCheck];
    mkLabel(sv, @"Shadow Quality:", 12, 198, 146);
    self.advShadowQualityPopup = mkLMHPopup(sv, 166, 196, 180, NO);
    mkLabel(sv, @"Shadow Filtering:", 12, 164, 146);
    self.advShadowFilterPopup = mkLMHPopup(sv, 166, 162, 180, NO);
    NSSlider *sInt = nil; NSTextField *lInt = nil;
    mkSliderRow(sv, @"Max Interior Shadows:", 122, 2, 6, &sInt, &lInt);
    self.advMaxIntShadowsSlider = sInt; self.advMaxIntShadowsLabel = lInt;
    NSSlider *sExt = nil; NSTextField *lExt = nil;
    mkSliderRow(sv, @"Max Exterior Shadows:", 86, 2, 6, &sExt, &lExt);
    self.advMaxExtShadowsSlider = sExt; self.advMaxExtShadowsLabel = lExt;
    [tabs addTabViewItem:shadowsItem];

    // --- Tab 4: View Distance ---
    NSTabViewItem *vdItem = [[NSTabViewItem alloc] initWithIdentifier:@"viewdistance"];
    vdItem.label = @"View Distance";
    NSView *vv = vdItem.view;
    NSSlider *sObj = nil, *sAct = nil, *sGr = nil, *sSp = nil, *sLi = nil, *sIt = nil, *sSh = nil;
    NSTextField *lObj = nil, *lAct = nil, *lGr = nil, *lSp = nil, *lLi = nil, *lIt = nil, *lSh = nil;
    mkSliderRow(vv, @"Object Fade:",      236, 1, 15, &sObj, &lObj);
    mkSliderRow(vv, @"Actor Fade:",       202, 2, 15, &sAct, &lAct);
    mkSliderRow(vv, @"Grass Fade:",       168, 0,  7, &sGr,  &lGr);
    mkSliderRow(vv, @"Specularity Fade:", 134, 2, 15, &sSp,  &lSp);
    mkSliderRow(vv, @"Light Fade:",       100, 2, 35, &sLi,  &lLi);
    mkSliderRow(vv, @"Item Fade:",         66, 1, 15, &sIt,  &lIt);
    mkSliderRow(vv, @"Shadow Fade:",       32, 1, 10, &sSh,  &lSh);
    self.advObjectFadeSlider = sObj; self.advObjectFadeLabel = lObj;
    self.advActorFadeSlider  = sAct; self.advActorFadeLabel  = lAct;
    self.advGrassFadeSlider  = sGr;  self.advGrassFadeLabel  = lGr;
    self.advSpecFadeSlider   = sSp;  self.advSpecFadeLabel   = lSp;
    self.advLightFadeSlider  = sLi;  self.advLightFadeLabel  = lLi;
    self.advItemFadeSlider   = sIt;  self.advItemFadeLabel   = lIt;
    self.advShadowFadeSlider = sSh;  self.advShadowFadeLabel = lSh;
    [tabs addTabViewItem:vdItem];

    // --- Tab 5: Distant LOD ---
    NSTabViewItem *lodItem = [[NSTabViewItem alloc] initWithIdentifier:@"lod"];
    lodItem.label = @"Distant LOD";
    NSView *lv = lodItem.view;
    NSSlider *sTree = nil, *sObjLod = nil, *sLand = nil;
    NSTextField *lTree = nil, *lObjLod = nil, *lLand = nil;
    mkSliderRow(lv, @"Tree LOD Fade:",   214,  0,  40, &sTree,   &lTree);
    mkSliderRow(lv, @"Object LOD Fade:", 172, 25,  50, &sObjLod, &lObjLod);
    mkSliderRow(lv, @"Land Quality:",    130, 75, 150, &sLand,   &lLand);
    self.advTreeLodSlider     = sTree;   self.advTreeLodLabel     = lTree;
    self.advObjectLodSlider   = sObjLod; self.advObjectLodLabel   = lObjLod;
    self.advLandQualitySlider = sLand;   self.advLandQualityLabel = lLand;
    [tabs addTabViewItem:lodItem];

    NSButton *resetBtn = [NSButton buttonWithTitle:@"Reset to Preset" target:self action:@selector(advResetClicked:)];
    resetBtn.frame = NSMakeRect(16, 14, 130, 30);
    [cv addSubview:resetBtn];

    NSButton *cancelBtn = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(advCancelClicked:)];
    cancelBtn.frame = NSMakeRect(274, 14, 86, 30);
    cancelBtn.keyEquivalent = @"\033";
    [cv addSubview:cancelBtn];

    NSButton *okBtn = [NSButton buttonWithTitle:@"OK" target:self action:@selector(advOkClicked:)];
    okBtn.frame = NSMakeRect(368, 14, 86, 30);
    okBtn.keyEquivalent = @"\r";
    [cv addSubview:okBtn];
}

- (void)advancedClicked:(id)sender {
    (void)sender;
    [self ensureAdvancedWindow];
    [self populateAdvancedControlsFrom:self.workingOpts];
    [self.optionsWindow beginSheet:self.advancedWindow completionHandler:nil];
}

- (void)advResetClicked:(id)sender {
    (void)sender;
    int p = (int)self.presetPopup.selectedItem.tag;
    if (p <= 0) p = 4;
    FalloutOptions tmp = self.workingOpts;
    applyPresetDefaults(&tmp, p);
    [self populateAdvancedControlsFrom:tmp];
}

- (void)advCancelClicked:(id)sender {
    (void)sender;
    [self.optionsWindow endSheet:self.advancedWindow returnCode:NSModalResponseCancel];
}

- (void)advOkClicked:(id)sender {
    (void)sender;
    FalloutOptions tmp = self.workingOpts;
    [self readAdvancedControlsInto:&tmp];
    self.workingOpts = tmp;
    [self.optionsWindow endSheet:self.advancedWindow returnCode:NSModalResponseOK];
}

- (void)modsClicked:(id)sender {
    (void)sender;
    [FNVModManager presentFromWindow:self.optionsWindow
                             gameDir:GAME_DIR
                            gameRoot:[FNVModManager defaultGameRootForGameDir:GAME_DIR]
                             userDir:[FNVModManager defaultUserDirForGameDir:GAME_DIR]];
    [self populateReShadePresets];
}

- (void)exploreGameDataClicked:(id)sender {
    (void)sender;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *dir = nil;
    const char *envRoot = getenv("FNV_ROOT");
    if (envRoot && envRoot[0]) {
        dir = [NSURL fileURLWithPath:@(envRoot) isDirectory:YES];
    } else {
        NSURL *bundleGameData = [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"GameData" isDirectory:YES];
        if ([fm fileExistsAtPath:bundleGameData.path]) {
            dir = bundleGameData;
        } else {
            dir = [NSURL fileURLWithPath:fm.currentDirectoryPath isDirectory:YES];
        }
    }
    if (dir) {
        [NSWorkspace.sharedWorkspace openURL:dir];
    }
}

- (void)quitClicked:(id)sender {
    (void)sender;
    [NSApp terminate:nil];
}

- (void)playClicked:(id)sender {
    (void)sender;
    FalloutOptions opts = self.workingOpts;
    opts.preset = (int)self.presetPopup.selectedItem.tag;
    opts.renderScale = (unsigned)self.scalePopup.selectedItem.tag;
    opts.upscaler = (int)self.upscalerPopup.selectedItem.tag;
    opts.sharpness = (int)self.sharpnessPopup.selectedItem.tag;
    opts.antiAliasing = (int)self.aaPopup.selectedItem.tag;
    opts.anisotropy = (int)self.anisoPopup.selectedItem.tag;
    opts.screenEffects = (int)self.effectsPopup.selectedItem.tag;
    opts.vsync = (self.vsyncCheck.state == NSControlStateValueOn);
    opts.maxFps = (int)self.fpsPopup.selectedItem.tag;
    opts.lsfgMode = (int)self.lsfgPopup.selectedItem.tag;
    opts.fovPreset = (int)self.fovPresetPopup.selectedItem.tag;
    opts.worldFov = clampInt((int)llround(self.worldFovSlider.doubleValue), 75, 105);
    opts.firstPersonFov = clampInt((int)llround(self.firstPersonFovSlider.doubleValue), 55, 75);
    opts.displayMode = (FNVDisplayMode)self.displayPopup.selectedItem.tag;
    opts.disableMouseAccel = (self.mouseAccelCheck.state == NSControlStateValueOn);
    if (self.nvseModeCheck) {
        opts.nvseMode = (self.nvseModeCheck.state == NSControlStateValueOn);
    }
    opts.skipLauncher = (self.skipLauncherCheck.state == NSControlStateValueOn);
    opts.sceneFX = self.workingSceneFX;
    opts.sceneFXPreset = FNVSceneFXPresetForConfig(opts.sceneFX);
    saveFalloutOptions(opts);

    // Native ReShade preset selection (empty string == Off).
    id reshadePick = self.reshadePopup.selectedItem.representedObject;
    NSString *reshadePreset = [reshadePick isKindOfClass:[NSString class]] ? reshadePick : @"";
    [FNVModManager setActiveReShadePreset:reshadePreset forGameDir:GAME_DIR];

    const char *envScale = getenv("FNV_RENDER_SCALE");
    if (envScale && envScale[0]) {
        unsigned v = (unsigned)strtoul(envScale, NULL, 10);
        if (v >= 50u && v <= 100u) opts.renderScale = v;
    }
    const char *envUp = getenv("FNV_UPSCALER");
    if (envUp && envUp[0]) {
        if (!strcasecmp(envUp, "bilinear") || !strcmp(envUp, "0")) opts.upscaler = 0;
        else if (!strcasecmp(envUp, "metalfx") || !strcasecmp(envUp, "spatial") || !strcmp(envUp, "1")) opts.upscaler = 1;
        else if ((!strcasecmp(envUp, "temporal") || !strcasecmp(envUp, "metalfx-temporal") || !strcmp(envUp, "2")) && temporalUpscalerAvailable()) opts.upscaler = 2;
    }
    const char *envSharp = getenv("FNV_SHARPNESS");
    if (envSharp && envSharp[0]) {
        if (!strcasecmp(envSharp, "off") || !strcasecmp(envSharp, "none") || !strcmp(envSharp, "0")) opts.sharpness = 0;
        else if (!strcasecmp(envSharp, "light") || !strcasecmp(envSharp, "low") || !strcmp(envSharp, "1")) opts.sharpness = 1;
        else if (!strcasecmp(envSharp, "balanced") || !strcasecmp(envSharp, "medium") || !strcasecmp(envSharp, "on") || !strcmp(envSharp, "2")) opts.sharpness = 2;
        else if (!strcasecmp(envSharp, "strong") || !strcasecmp(envSharp, "high") || !strcmp(envSharp, "3")) opts.sharpness = 3;
    }
    const char *envAA = getenv("FNV_AA");
    if (envAA && envAA[0]) {
        if (!strcasecmp(envAA, "off") || !strcasecmp(envAA, "none") || !strcmp(envAA, "0")) opts.antiAliasing = 0;
        else if (!strcasecmp(envAA, "smaa") || !strcmp(envAA, "1")) opts.antiAliasing = 1;
        else if (!strcasecmp(envAA, "fxaa") || !strcmp(envAA, "2")) opts.antiAliasing = 2;
    }
    const char *envFov = getenv("FNV_FOV");
    if (envFov && envFov[0]) {
        opts.worldFov = clampInt((int)strtol(envFov, NULL, 10), 75, 105);
        opts.fovPreset = matchingFovPreset(opts.worldFov, opts.firstPersonFov);
    }
    const char *envFpFov = getenv("FNV_1ST_PERSON_FOV");
    if (envFpFov && envFpFov[0]) {
        opts.firstPersonFov = clampInt((int)strtol(envFpFov, NULL, 10), 55, 75);
        opts.fovPreset = matchingFovPreset(opts.worldFov, opts.firstPersonFov);
    }
    const char *envBorderless = getenv("FNV_BORDERLESS");
    if (envBorderless && envBorderless[0] && atoi(envBorderless) != 0) {
        opts.displayMode = FNVDisplayModeBorderlessFullscreen;
    }
    if (getenv("FNV_WINDOWED")) opts.displayMode = FNVDisplayModeWindowed;
    const char *envMA = getenv("FNV_MOUSE_ACCEL");
    if (envMA && envMA[0]) opts.disableMouseAccel = (atoi(envMA) == 0);
#ifndef FNV_GAME_FALLOUT3
    const char *envNvse = getenv("FNV_SCRIPT_EXT");
    if (envNvse && envNvse[0]) opts.nvseMode = (atoi(envNvse) != 0);
#endif
    const char *envFpsLaunch = getenv("FNV_MAX_FPS");
    if (envFpsLaunch && envFpsLaunch[0]) {
        int v = atoi(envFpsLaunch);
        opts.maxFps = (v == 0 || v == 60 || v == 80 || v == 90 || v == 120) ? v : 60;
    }

    self.savedOpts = opts;
    self.hasSavedOpts = YES;
    if (self.onPlay) {
        FNVLaunchSettings settings = {opts.renderScale, opts.upscaler, opts.antiAliasing, opts.displayMode,
                                      opts.maxFps, opts.vsync, opts.lsfgMode, opts.sharpness, opts.sceneFX};
        self.onPlay(settings);
    }
}

- (void)chooseLSFGDll:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"Select Lossless.dll (Lossless Scaling)";
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    if ([panel runModal] == NSModalResponseOK && panel.URL) {
        NSString *p = panel.URL.path;
        [NSUserDefaults.standardUserDefaults setObject:p forKey:@"FNVLSFGDllPath"];
        [NSUserDefaults.standardUserDefaults synchronize];
        fnv_lsfg_set_dll_path(p.fileSystemRepresentation);
        self.lsfgDllBtn.toolTip = [NSString stringWithFormat:@"Lossless.dll: %@", p];
    }
}

// ---------------------------------------------------------------------------------------------
// Native ReShade: profile-synced preset selector; imports and downloads live in the Mod Manager.
// ---------------------------------------------------------------------------------------------
static NSString *const kReShadePresetPrefSuffix = @"ReShadePreset";

- (NSString *)reShadePresetPrefKey {
    return prefKey(kReShadePresetPrefSuffix);
}

- (void)populateReShadePresets {
    if (!self.reshadePopup) return;
    // Profile-synced selection; the legacy NSUserDefaults key is only read until the profile has one.
    NSString *saved = nil;
    if ([FNVModManager hasProfileReShadePresetKeyForGameDir:GAME_DIR]) {
        saved = [FNVModManager activeReShadePresetForGameDir:GAME_DIR];
    } else {
        saved = [NSUserDefaults.standardUserDefaults stringForKey:[self reShadePresetPrefKey]];
    }

    [self.reshadePopup removeAllItems];
    [self.reshadePopup addItemWithTitle:@"Off"];
    self.reshadePopup.lastItem.representedObject = @"";
    self.reshadePopup.lastItem.toolTip =
        @"Off: no ReShade preset is applied. Use Manage… to import presets or download shader packs.";

    NSInteger match = 0;
    NSString *savedName = saved.length > 0 ? saved.lastPathComponent : nil;
    for (NSURL *preset in [FNVReShade availablePresetsForGameDir:GAME_DIR]) {
        NSString *file = preset.lastPathComponent;
        NSString *title = file.stringByDeletingPathExtension;
        [self.reshadePopup addItemWithTitle:(title.length > 0 ? title : file)];
        // Portable bare filename, matching FNVModManager's convention.
        self.reshadePopup.lastItem.representedObject = file;
        if (savedName &&
            ([preset.path caseInsensitiveCompare:saved] == NSOrderedSame ||
             [file caseInsensitiveCompare:savedName] == NSOrderedSame)) {
            match = self.reshadePopup.numberOfItems - 1;
        }
    }
    [self.reshadePopup selectItemAtIndex:match];
}

- (NSWindow *)presentWindowWithDelegate:(id<NSWindowDelegate>)delegate
                                 onPlay:(void (^)(FNVLaunchSettings settings))onPlay {
    self.onPlay = onPlay;
    FalloutOptions opts = loadFalloutOptions();
    self.workingOpts = opts;
    self.workingSceneFX = opts.sceneFX;

#ifdef FNV_GAME_FALLOUT3
    CGFloat extraH = 14;
#else
    CGFloat extraH = 38;
#endif
    const CGFloat fpsH = 62;
    const CGFloat casH = 31;
    const CGFloat rsH = 31;
    const CGFloat sfxH = 31;
    NSRect rect = NSMakeRect(0, 0, 480, 584 + extraH + fpsH + casH + rsH + sfxH);
    self.optionsWindow = [[NSWindow alloc] initWithContentRect:rect
                                                     styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                       backing:NSBackingStoreBuffered
                                                         defer:NO];
    self.optionsWindow.title = [NSString stringWithFormat:@"%@ — Options", GAME_TITLE];
    self.optionsWindow.delegate = delegate;
    self.optionsWindow.releasedWhenClosed = NO;
    NSView *cv = self.optionsWindow.contentView;

    NSTextField *title = [NSTextField labelWithString:@"Graphics & Input Options"];
    title.font = [NSFont boldSystemFontOfSize:15];
    title.frame = NSMakeRect(24, 548 + extraH + fpsH + casH + rsH + sfxH, 432, 22);
    [cv addSubview:title];

    NSString *dispStr = (self.backingW != self.nativeW || self.backingH != self.nativeH)
        ? [NSString stringWithFormat:@"Display: %ux%u panel (desktop %ux%u) @ %d Hz",
           self.nativeW, self.nativeH, self.backingW, self.backingH, self.refreshHz]
        : [NSString stringWithFormat:@"Display: %ux%u @ %d Hz",
           self.nativeW, self.nativeH, self.refreshHz];
    NSTextField *sub = [NSTextField labelWithString:dispStr];
    sub.font = [NSFont systemFontOfSize:12];
    sub.textColor = NSColor.secondaryLabelColor;
    sub.frame = NSMakeRect(24, 528 + extraH + fpsH + casH + rsH + sfxH, 432, 16);
    [cv addSubview:sub];

    NSBox *sep1 = [[NSBox alloc] initWithFrame:NSMakeRect(24, 519 + extraH + fpsH + casH + rsH + sfxH, 432, 1)];
    sep1.boxType = NSBoxSeparator;
    [cv addSubview:sep1];

    NSTextField *(^mkLabel)(NSString *, CGFloat) = ^NSTextField *(NSString *txt, CGFloat y) {
        NSTextField *l = [NSTextField labelWithString:txt];
        l.alignment = NSTextAlignmentRight;
        l.frame = NSMakeRect(24, y, 160, 20);
        [cv addSubview:l];
        return l;
    };
    NSPopUpButton *(^mkPopup)(CGFloat) = ^NSPopUpButton *(CGFloat y) {
        NSPopUpButton *p = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(196, y, 260, 26) pullsDown:NO];
        [cv addSubview:p];
        return p;
    };

    mkLabel(@"Quality Preset:", 485 + extraH + fpsH + casH + rsH + sfxH);
    self.presetPopup = mkPopup(483 + extraH + fpsH + casH + rsH + sfxH);
    [self.presetPopup addItemWithTitle:@"Ultra (Recommended)"]; self.presetPopup.lastItem.tag = 4;
    [self.presetPopup addItemWithTitle:@"High"]; self.presetPopup.lastItem.tag = 3;
    [self.presetPopup addItemWithTitle:@"Medium"]; self.presetPopup.lastItem.tag = 2;
    [self.presetPopup addItemWithTitle:@"Low"]; self.presetPopup.lastItem.tag = 1;
    [self.presetPopup addItemWithTitle:@"Keep FalloutPrefs.ini"]; self.presetPopup.lastItem.tag = 0;
    [self.presetPopup selectItemWithTag:opts.preset];
    self.presetPopup.target = self;
    self.presetPopup.action = @selector(presetChanged:);

    mkLabel(@"Render Scale:", 454 + extraH + fpsH + casH + rsH + sfxH);
    self.scalePopup = mkPopup(452 + extraH + fpsH + casH + rsH + sfxH);
    [self.scalePopup addItemWithTitle:@"100% (Native)"]; self.scalePopup.lastItem.tag = 100;
    [self.scalePopup addItemWithTitle:@"85% (Ultra Quality)"]; self.scalePopup.lastItem.tag = 85;
    [self.scalePopup addItemWithTitle:@"75% (Quality)"]; self.scalePopup.lastItem.tag = 75;
    [self.scalePopup addItemWithTitle:@"67% (Balanced)"]; self.scalePopup.lastItem.tag = 67;
    [self.scalePopup addItemWithTitle:@"50% (Performance)"]; self.scalePopup.lastItem.tag = 50;
    if (![self.scalePopup selectItemWithTag:(NSInteger)opts.renderScale]) [self.scalePopup selectItemWithTag:100];
    self.scalePopup.target = self;
    self.scalePopup.action = @selector(scaleChanged:);

    self.resPreviewLabel = [NSTextField labelWithString:@""];
    self.resPreviewLabel.font = [NSFont systemFontOfSize:11];
    self.resPreviewLabel.textColor = NSColor.secondaryLabelColor;
    self.resPreviewLabel.frame = NSMakeRect(198, 433 + extraH + fpsH + casH + rsH + sfxH, 258, 15);
    [cv addSubview:self.resPreviewLabel];

    mkLabel(@"Upscaler:", 405 + extraH + fpsH + casH + rsH + sfxH);
    self.upscalerPopup = mkPopup(403 + extraH + fpsH + casH + rsH + sfxH);
    if (temporalUpscalerAvailable()) {
        [self.upscalerPopup addItemWithTitle:@"MetalFX Temporal"]; self.upscalerPopup.lastItem.tag = 2;
    }
    [self.upscalerPopup addItemWithTitle:@"MetalFX Spatial"]; self.upscalerPopup.lastItem.tag = 1;
    [self.upscalerPopup addItemWithTitle:@"Bilinear"]; self.upscalerPopup.lastItem.tag = 0;
    if (![self.upscalerPopup selectItemWithTag:opts.upscaler]) [self.upscalerPopup selectItemWithTag:1];
    self.upscalerPopup.toolTip = temporalUpscalerAvailable()
        ? @"MetalFX Temporal upscales the 3D scene with subpixel jitter while keeping the HUD at native resolution (replaces SMAA/FXAA/MSAA). MetalFX Spatial upscales the final frame."
        : @"MetalFX Spatial upscales the rendered frame to native display resolution.";
    self.upscalerPopup.target = self;
    self.upscalerPopup.action = @selector(upscalerChanged:);

    mkLabel(@"Sharpness (CAS):", 405 + extraH + fpsH + rsH + sfxH);
    self.sharpnessPopup = mkPopup(403 + extraH + fpsH + rsH + sfxH);
    [self.sharpnessPopup addItemWithTitle:@"Off"]; self.sharpnessPopup.lastItem.tag = 0;
    [self.sharpnessPopup addItemWithTitle:@"Light"]; self.sharpnessPopup.lastItem.tag = 1;
    [self.sharpnessPopup addItemWithTitle:@"Balanced"]; self.sharpnessPopup.lastItem.tag = 2;
    [self.sharpnessPopup addItemWithTitle:@"Strong"]; self.sharpnessPopup.lastItem.tag = 3;
    if (![self.sharpnessPopup selectItemWithTag:opts.sharpness]) [self.sharpnessPopup selectItemWithTag:0];
    self.sharpnessPopup.toolTip = @"FidelityFX Contrast Adaptive Sharpening (CAS). Restores fine detail after upscaling or at native resolution without ringing.";

    // Enhanced Visuals (Metal): preset selector + Customize… sheet for individual effects.
    mkLabel(@"Enhanced Visuals:", 405 + extraH + fpsH + sfxH);
    self.sceneFXPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(196, 403 + extraH + fpsH + sfxH, 160, 26) pullsDown:NO];
    [cv addSubview:self.sceneFXPopup];
    [self.sceneFXPopup addItemWithTitle:@"Off (zero cost)"]; self.sceneFXPopup.lastItem.tag = FNVSceneFXPresetOff;
    [self.sceneFXPopup addItemWithTitle:@"Subtle"]; self.sceneFXPopup.lastItem.tag = FNVSceneFXPresetSubtle;
    [self.sceneFXPopup addItemWithTitle:@"Enhanced (SE Style)"]; self.sceneFXPopup.lastItem.tag = FNVSceneFXPresetEnhanced;
    [self.sceneFXPopup addItemWithTitle:@"Custom"]; self.sceneFXPopup.lastItem.tag = FNVSceneFXPresetCustom;
    [self.sceneFXPopup selectItemWithTag:opts.sceneFXPreset];
    self.sceneFXPopup.target = self;
    self.sceneFXPopup.action = @selector(sceneFXPresetChanged:);
#ifdef FNV_GAME_FALLOUT3
    self.sceneFXPopup.toolTip = @"Native Metal post-processing applied under the HUD before it is drawn. Off is the zero-overhead default; Subtle enables Medium GTAO + Subtle tone mapping; Enhanced (SE Style) enables High GTAO, LDR-safe Bloom, Subtle tone mapping, God Rays, and Contact Shadows.";
#else
    self.sceneFXPopup.toolTip = @"Native Metal post-processing applied under the HUD before it is drawn. Off is the zero-overhead default; Subtle enables Medium GTAO + Subtle tone mapping; Enhanced (SE Style) enables High GTAO, LDR-safe Bloom, and Contact Shadows (Tone Mapping and God Rays stay off to suit Mojave's warm open-desert look).";
#endif
    NSButton *sfxCustomizeBtn = [NSButton buttonWithTitle:@"Customize…" target:self action:@selector(sceneFXCustomizeClicked:)];
    sfxCustomizeBtn.frame = NSMakeRect(362, 403 + extraH + fpsH + sfxH, 94, 26);
    sfxCustomizeBtn.toolTip = @"Configure individual Enhanced Visuals (Metal) effects.";
    [cv addSubview:sfxCustomizeBtn];

    // Native ReShade: profile-synced preset selector; Manage… opens the Mod Manager.
    mkLabel(@"ReShade:", 405 + extraH + fpsH);
    self.reshadePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(196, 403 + extraH + fpsH, 168, 26) pullsDown:NO];
    [cv addSubview:self.reshadePopup];
    self.reshadePopup.toolTip = [FNVReShade isCompilerAvailable]
        ? @"Native Metal ReShade preset, saved to the active profile. Manage… (or Mods…) imports presets and downloads shader packs. Press Shift+F2 (or Home) in-game for the overlay, Shift+F10 to toggle effects."
        : @"libmacbeth_reshade.dylib not found. Build or bundle it to enable native ReShade.";
    NSButton *manageBtn = [NSButton buttonWithTitle:@"Manage…" target:self action:@selector(modsClicked:)];
    manageBtn.frame = NSMakeRect(370, 403 + extraH + fpsH, 86, 26);
    manageBtn.toolTip = @"Open the Mod Manager to import ReShade presets and download shader packs.";
    [cv addSubview:manageBtn];
    [self populateReShadePresets];

    mkLabel(@"Anti-Aliasing:", 374 + extraH + fpsH);
    self.aaPopup = mkPopup(372 + extraH + fpsH);
    [self.aaPopup addItemWithTitle:@"Off"]; self.aaPopup.lastItem.tag = 0;
    [self.aaPopup addItemWithTitle:@"SMAA 1x (Post-Process)"]; self.aaPopup.lastItem.tag = 1;
    [self.aaPopup addItemWithTitle:@"FXAA (Post-Process)"]; self.aaPopup.lastItem.tag = 2;
    if (isMtld3dBackend()) {
        [self.aaPopup addItemWithTitle:@"MSAA 2x (Hardware)"]; self.aaPopup.lastItem.tag = 3;
        [self.aaPopup addItemWithTitle:@"MSAA 4x (Hardware)"]; self.aaPopup.lastItem.tag = 4;
        [self.aaPopup addItemWithTitle:@"MSAA 8x (Hardware)"]; self.aaPopup.lastItem.tag = 5;
    }
    if (![self.aaPopup selectItemWithTag:opts.antiAliasing]) [self.aaPopup selectItemWithTag:0];

    mkLabel(@"Anisotropic Filtering:", 343 + extraH + fpsH);
    self.anisoPopup = mkPopup(341 + extraH + fpsH);
    [self.anisoPopup addItemWithTitle:@"15 Samples (Max)"]; self.anisoPopup.lastItem.tag = 15;
    [self.anisoPopup addItemWithTitle:@"8 Samples"]; self.anisoPopup.lastItem.tag = 8;
    [self.anisoPopup addItemWithTitle:@"4 Samples"]; self.anisoPopup.lastItem.tag = 4;
    [self.anisoPopup addItemWithTitle:@"2 Samples"]; self.anisoPopup.lastItem.tag = 2;
    [self.anisoPopup addItemWithTitle:@"Off (best performance)"]; self.anisoPopup.lastItem.tag = 0;
    if (![self.anisoPopup selectItemWithTag:opts.anisotropy]) [self.anisoPopup selectItemWithTag:15];

    mkLabel(@"Screen Effects:", 312 + extraH + fpsH);
    self.effectsPopup = mkPopup(310 + extraH + fpsH);
    [self.effectsPopup addItemWithTitle:@"HDR"]; self.effectsPopup.lastItem.tag = 2;
    [self.effectsPopup addItemWithTitle:@"Bloom"]; self.effectsPopup.lastItem.tag = 1;
    [self.effectsPopup addItemWithTitle:@"None"]; self.effectsPopup.lastItem.tag = 0;
    [self.effectsPopup selectItemWithTag:opts.screenEffects];

    mkLabel(@"Display Mode:", 281 + extraH + fpsH);
    self.displayPopup = mkPopup(279 + extraH + fpsH);
    [self.displayPopup addItemWithTitle:@"Fullscreen"]; self.displayPopup.lastItem.tag = FNVDisplayModeFullscreen;
    [self.displayPopup addItemWithTitle:(self.fullPanelH > self.nativeH) ? @"Borderless Fullscreen (Full Panel)" : @"Borderless Fullscreen"];
    self.displayPopup.lastItem.tag = FNVDisplayModeBorderlessFullscreen;
    [self.displayPopup addItemWithTitle:@"Windowed"]; self.displayPopup.lastItem.tag = FNVDisplayModeWindowed;
    if (![self.displayPopup selectItemWithTag:opts.displayMode]) {
        [self.displayPopup selectItemWithTag:FNVDisplayModeFullscreen];
    }
    self.displayPopup.target = self;
    self.displayPopup.action = @selector(displayModeChanged:);
    self.displayPopup.toolTip = @"Fullscreen uses a native macOS Space and triggers Game Mode. Borderless Fullscreen covers the full panel including beside the camera notch, but macOS Game Mode and Spaces will not engage.";
    [self updateResolutionPreview];

    mkLabel(@"Frame Rate Limit:", 312 + extraH);
    self.fpsPopup = mkPopup(310 + extraH);
    [self.fpsPopup addItemWithTitle:@"60 FPS (Default)"]; self.fpsPopup.lastItem.tag = 60;
    [self.fpsPopup addItemWithTitle:@"80 FPS (ProMotion)"]; self.fpsPopup.lastItem.tag = 80;
    [self.fpsPopup addItemWithTitle:@"90 FPS"]; self.fpsPopup.lastItem.tag = 90;
    [self.fpsPopup addItemWithTitle:@"120 FPS"]; self.fpsPopup.lastItem.tag = 120;
    [self.fpsPopup addItemWithTitle:@"Unlocked"]; self.fpsPopup.lastItem.tag = 0;
    if (![self.fpsPopup selectItemWithTag:opts.maxFps]) [self.fpsPopup selectItemWithTag:60];
    self.fpsPopup.toolTip = @"Native Tick Fix & Havok Physics Fix keep physics and timing accurate at all frame rates (120 FPS is the recommended safe maximum). 120 Hz Apple ProMotion panels only step at 60 / 80 / 120 Hz, so 90 FPS rounds down to 80 Hz: pick 80 FPS (ProMotion) for an exact cadence.";

    mkLabel(@"Frame Generation:", 281 + extraH);
    self.lsfgPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(196, 279 + extraH, 192, 26) pullsDown:NO];
    [cv addSubview:self.lsfgPopup];
    [self.lsfgPopup addItemWithTitle:@"Off"]; self.lsfgPopup.lastItem.tag = 0;
    [self.lsfgPopup addItemWithTitle:@"Apple Frame Gen 2x (Performance)"]; self.lsfgPopup.lastItem.tag = 3;
    if (isMtld3dBackend()) {
        [self.lsfgPopup addItemWithTitle:@"Apple Frame Gen 2x (Quality · GPU)"]; self.lsfgPopup.lastItem.tag = 5;
    }
    [self.lsfgPopup addItemWithTitle:@"Apple Frame Gen 4x (Performance)"]; self.lsfgPopup.lastItem.tag = 4;
    NSMenuItem *fgSep = [NSMenuItem separatorItem];
    fgSep.tag = -1;
    [self.lsfgPopup.menu addItem:fgSep];
    [self.lsfgPopup addItemWithTitle:@"LSFG 3.1 2x (Perf)"]; self.lsfgPopup.lastItem.tag = 1;
    [self.lsfgPopup addItemWithTitle:@"LSFG 3.1 2x (Quality)"]; self.lsfgPopup.lastItem.tag = 2;
    if (![self.lsfgPopup selectItemWithTag:opts.lsfgMode]) [self.lsfgPopup selectItemWithTag:0];
    self.lsfgPopup.toolTip = @"Apple Frame Gen (Performance) runs off-GPU on the Neural Engine (macOS 26+) — recommended for base M1/M2 Macs. Apple Frame Gen 2x (Quality · GPU) runs MetalFX Frame Interpolation on the GPU with real scene depth, camera motion vectors, and native HUD separation — best on stronger Apple Silicon GPUs. LSFG 3.1 requires libLSFGBridge.dylib and your own Lossless.dll from Steam (Lossless Scaling).";

    self.lsfgDllBtn = [NSButton buttonWithTitle:@"DLL…" target:self action:@selector(chooseLSFGDll:)];
    self.lsfgDllBtn.frame = NSMakeRect(392, 278 + extraH, 64, 28);
    const char *foundDll = fnv_lsfg_find_dll();
    self.lsfgDllBtn.toolTip = foundDll ? [NSString stringWithFormat:@"Lossless.dll: %s", foundDll] : @"Locate your Lossless.dll from Lossless Scaling";
    [cv addSubview:self.lsfgDllBtn];

    self.vsyncCheck = [NSButton checkboxWithTitle:@"Vertical Sync" target:nil action:nil];
    self.vsyncCheck.frame = NSMakeRect(196, 255 + extraH, 160, 18);
    self.vsyncCheck.state = opts.vsync ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.vsyncCheck];

    mkLabel(@"FOV Preset:", 226 + extraH);
    self.fovPresetPopup = mkPopup(224 + extraH);
    [self.fovPresetPopup addItemWithTitle:@"Original (75° / 55°)"]; self.fovPresetPopup.lastItem.tag = 1;
    [self.fovPresetPopup addItemWithTitle:@"Expanded (90° / 60°)"]; self.fovPresetPopup.lastItem.tag = 2;
    [self.fovPresetPopup addItemWithTitle:@"Wide (100° / 65°)"]; self.fovPresetPopup.lastItem.tag = 3;
    [self.fovPresetPopup addItemWithTitle:@"Custom"]; self.fovPresetPopup.lastItem.tag = 4;
    [self.fovPresetPopup addItemWithTitle:@"Keep FALLOUT.INI"]; self.fovPresetPopup.lastItem.tag = 0;
    [self.fovPresetPopup selectItemWithTag:opts.fovPreset];
    self.fovPresetPopup.target = self;
    self.fovPresetPopup.action = @selector(fovPresetChanged:);

    mkLabel(@"World FOV:", 197 + extraH);
    self.worldFovSlider = [NSSlider sliderWithValue:opts.worldFov minValue:75 maxValue:105 target:self action:@selector(fovSliderChanged:)];
    self.worldFovSlider.frame = NSMakeRect(196, 194 + extraH, 214, 24);
    self.worldFovSlider.numberOfTickMarks = 7;
    self.worldFovSlider.allowsTickMarkValuesOnly = NO;
    self.worldFovSlider.continuous = YES;
    [cv addSubview:self.worldFovSlider];

    self.worldFovValueLabel = [NSTextField labelWithString:@""];
    self.worldFovValueLabel.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    self.worldFovValueLabel.alignment = NSTextAlignmentRight;
    self.worldFovValueLabel.frame = NSMakeRect(414, 197 + extraH, 42, 20);
    [cv addSubview:self.worldFovValueLabel];

    mkLabel(@"1st-Person FOV:", 169 + extraH);
    self.firstPersonFovSlider = [NSSlider sliderWithValue:opts.firstPersonFov minValue:55 maxValue:75 target:self action:@selector(fovSliderChanged:)];
    self.firstPersonFovSlider.frame = NSMakeRect(196, 166 + extraH, 214, 24);
    self.firstPersonFovSlider.numberOfTickMarks = 5;
    self.firstPersonFovSlider.allowsTickMarkValuesOnly = NO;
    self.firstPersonFovSlider.continuous = YES;
    [cv addSubview:self.firstPersonFovSlider];

    self.firstPersonFovValueLabel = [NSTextField labelWithString:@""];
    self.firstPersonFovValueLabel.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    self.firstPersonFovValueLabel.alignment = NSTextAlignmentRight;
    self.firstPersonFovValueLabel.frame = NSMakeRect(414, 169 + extraH, 42, 20);
    [cv addSubview:self.firstPersonFovValueLabel];

    self.fovTipLabel = [NSTextField labelWithString:@""];
    self.fovTipLabel.font = [NSFont systemFontOfSize:11];
    self.fovTipLabel.textColor = NSColor.secondaryLabelColor;
    self.fovTipLabel.lineBreakMode = NSLineBreakByWordWrapping;
    self.fovTipLabel.maximumNumberOfLines = 2;
    self.fovTipLabel.frame = NSMakeRect(198, 136 + extraH, 258, 26);
    [cv addSubview:self.fovTipLabel];

    self.mouseAccelCheck = [NSButton checkboxWithTitle:@"Disable in-game mouse acceleration (menus & camera)"
                                                target:nil action:nil];
    self.mouseAccelCheck.frame = NSMakeRect(24, 110 + extraH, 432, 18);
    self.mouseAccelCheck.state = opts.disableMouseAccel ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.mouseAccelCheck];

    NSTextField *mouseTip = [NSTextField wrappingLabelWithString:@"Tip: for external mice, also disable Pointer Acceleration in System Settings → Mouse."];
    mouseTip.font = [NSFont systemFontOfSize:11];
    mouseTip.textColor = NSColor.secondaryLabelColor;
    mouseTip.maximumNumberOfLines = 2;
    mouseTip.frame = NSMakeRect(42, 79 + extraH, 414, 28);
    [cv addSubview:mouseTip];

#ifndef FNV_GAME_FALLOUT3
    self.nvseModeCheck = [NSButton checkboxWithTitle:@"NVSE mode"
                                              target:nil action:nil];
    self.nvseModeCheck.frame = NSMakeRect(24, 92, 432, 18);
    self.nvseModeCheck.state = opts.nvseMode ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.nvseModeCheck];
#endif

    self.skipLauncherCheck = [NSButton checkboxWithTitle:@"Skip this window on next launch (hold Option ⌥ to reopen)"
                                                  target:nil action:nil];
    self.skipLauncherCheck.frame = NSMakeRect(24, 68, 432, 18);
    self.skipLauncherCheck.state = opts.skipLauncher ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.skipLauncherCheck];

    NSBox *sep2 = [[NSBox alloc] initWithFrame:NSMakeRect(24, 56, 432, 1)];
    sep2.boxType = NSBoxSeparator;
    [cv addSubview:sep2];

    self.advancedBtn = [NSButton buttonWithTitle:@"Advanced..." target:self action:@selector(advancedClicked:)];
    self.advancedBtn.frame = NSMakeRect(24, 16, 96, 30);
    [cv addSubview:self.advancedBtn];

    NSButton *modsBtn = [NSButton buttonWithTitle:@"Mods..." target:self action:@selector(modsClicked:)];
    modsBtn.frame = NSMakeRect(126, 16, 96, 30);
    modsBtn.toolTip = @"Install mod archives, manage load order and resolve file conflicts.";
    [cv addSubview:modsBtn];

    NSButton *quitBtn = [NSButton buttonWithTitle:@"Quit" target:self action:@selector(quitClicked:)];
    quitBtn.frame = NSMakeRect(294, 16, 76, 30);
    [cv addSubview:quitBtn];

    NSButton *playBtn = [NSButton buttonWithTitle:@"Play" target:self action:@selector(playClicked:)];
    playBtn.frame = NSMakeRect(378, 16, 78, 30);
    playBtn.keyEquivalent = @"\r";
    [cv addSubview:playBtn];

    [self updateResolutionPreview];
    [self updateDetailControlsEnabled];
    [self updateFovUI];
    [self.optionsWindow center];
    [self.optionsWindow makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    return self.optionsWindow;
}

- (void)prepareGameFilesInRoot:(NSURL *)root
                       userDir:(NSURL *)userDir
                          outW:(unsigned)outW
                          outH:(unsigned)outH {
    FalloutOptions opts = self.hasSavedOpts ? self.savedOpts : loadFalloutOptions();
#ifndef FNV_GAME_FALLOUT3
    setenv("FNV_SCRIPT_EXT", opts.nvseMode ? "1" : "0", 1);
#endif
    NSFileManager *fm = NSFileManager.defaultManager;

#ifdef FNV_GAME_FALLOUT3
    NSString *localAppDir = [userDir.path stringByAppendingPathComponent:@"LocalAppData/Fallout3"];
    [fm createDirectoryAtPath:localAppDir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *pluginsPath = [localAppDir stringByAppendingPathComponent:@"plugins.txt"];
    if (![fm fileExistsAtPath:pluginsPath]) {
        NSMutableArray<NSString *> *plugins = [NSMutableArray arrayWithObject:@"Fallout3.esm"];
        NSString *dlcListPath = [root.path stringByAppendingPathComponent:@"Data/DLCList.txt"];
        NSString *dlcList = [NSString stringWithContentsOfFile:dlcListPath encoding:NSUTF8StringEncoding error:NULL];
        if (dlcList) {
            for (NSString *raw in [dlcList componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
                NSString *esm = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (esm.length > 0 && ![plugins containsObject:esm] &&
                    [fm fileExistsAtPath:[root.path stringByAppendingPathComponent:[@"Data" stringByAppendingPathComponent:esm]]]) {
                    [plugins addObject:esm];
                }
            }
        }
        [[plugins componentsJoinedByString:@"\r\n"] writeToFile:pluginsPath atomically:YES encoding:NSISOLatin1StringEncoding error:NULL];
    }
#else
    // Fallout: New Vegas has no launcher to seed plugins.txt on this host.
    NSString *localAppDir = [userDir.path stringByAppendingPathComponent:@"LocalAppData/FalloutNV"];
    [fm createDirectoryAtPath:localAppDir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *pluginsPath = [localAppDir stringByAppendingPathComponent:@"plugins.txt"];
    if (![fm fileExistsAtPath:pluginsPath]) {
        NSMutableArray<NSString *> *plugins = [NSMutableArray arrayWithObject:@"FalloutNV.esm"];
        NSArray<NSString *> *official = @[
            @"DeadMoney.esm", @"HonestHearts.esm", @"OldWorldBlues.esm", @"LonesomeRoad.esm",
            @"GunRunnersArsenal.esm", @"ClassicPack.esm", @"MercenaryPack.esm", @"TribalPack.esm",
            @"CaravanPack.esm",
        ];
        NSString *dataDir = [root.path stringByAppendingPathComponent:@"Data"];
        for (NSString *esm in official) {
            if ([fm fileExistsAtPath:[dataDir stringByAppendingPathComponent:esm]]) [plugins addObject:esm];
        }
        [[plugins componentsJoinedByString:@"\r\n"] writeToFile:pluginsPath atomically:YES encoding:NSISOLatin1StringEncoding error:NULL];
    }
#endif

    // Ensure My Games/<Game> directory and seed FALLOUT.INI from Fallout_default.ini on clean install.
    const char *profileIniEnv = getenv("FNV_PROFILE_INI_DIR");
    NSString *myGamesDir = (profileIniEnv && profileIniEnv[0])
        ? [NSString stringWithUTF8String:profileIniEnv]
        : [userDir.path stringByAppendingPathComponent:[@"My Games/" stringByAppendingString:GAME_DIR]];
    [fm createDirectoryAtPath:myGamesDir withIntermediateDirectories:YES attributes:nil error:NULL];

    NSString *mainIni = [myGamesDir stringByAppendingPathComponent:@"FALLOUT.INI"];
    for (NSString *leaf in [fm contentsOfDirectoryAtPath:myGamesDir error:NULL]) {
        if ([leaf caseInsensitiveCompare:@"FALLOUT.INI"] == NSOrderedSame) {
            mainIni = [myGamesDir stringByAppendingPathComponent:leaf];
            break;
        }
    }
    if (![fm fileExistsAtPath:mainIni]) {
        NSString *defaultIni = [root URLByAppendingPathComponent:@"Fallout_default.ini"].path;
        if ([fm fileExistsAtPath:defaultIni]) {
            [fm copyItemAtPath:defaultIni toPath:mainIni error:NULL];
        }
    }
    if ([fm fileExistsAtPath:mainIni]) {
        NSString *iniText = [NSString stringWithContentsOfFile:mainIni encoding:NSISOLatin1StringEncoding error:NULL] ?: @"";
        NSMutableArray<NSString *> *iniLines = [[iniText componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] mutableCopy];
        NSMutableDictionary *iniSettings = [NSMutableDictionary dictionary];
        iniSettings[@"controls"] = opts.disableMouseAccel
            ? @{
                @"fforegroundmouseaccelbase": @[@"fForegroundMouseAccelBase", @"0"],
                @"fforegroundmouseacceltop":  @[@"fForegroundMouseAccelTop",  @"0"],
                @"fforegroundmousebase":      @[@"fForegroundMouseBase",      @"0"],
                @"fforegroundmousemult":      @[@"fForegroundMouseMult",      @"0"],
            }
            : @{
                @"fforegroundmouseaccelbase": @[@"fForegroundMouseAccelBase", @"0.005"],
                @"fforegroundmouseacceltop":  @[@"fForegroundMouseAccelTop",  @"0.025"],
                @"fforegroundmousebase":      @[@"fForegroundMouseBase",      @"0"],
                @"fforegroundmousemult":      @[@"fForegroundMouseMult",      @"4"],
            };
        NSMutableDictionary *mainDisplay = [@{
            @"ipresentinterval": @[@"iPresentInterval", opts.vsync ? @1 : @0],
        } mutableCopy];
        if (opts.fovPreset != 0) {
            mainDisplay[@"fdefaultworldfov"]     = @[@"fDefaultWorldFOV",     [NSString stringWithFormat:@"%.4f", (double)opts.worldFov]];
            mainDisplay[@"fdefault1stpersonfov"] = @[@"fDefault1stPersonFOV", [NSString stringWithFormat:@"%.4f", (double)opts.firstPersonFov]];
            // Scale terminal FOV on ultrawide displays (>16:9) so the 3D terminal Exit/Power button
            // is not cropped vertically off the bottom of the screen (Gamebryo default 0.15 assumes <=16:9).
            double aspect = (outH > 0) ? ((double)outW / (double)outH) : (16.0 / 9.0);
            double termFov = (aspect > (16.0 / 9.0) + 0.02) ? (0.15 * aspect / (16.0 / 9.0)) : 0.15;
            if (termFov > 0.45) termFov = 0.45;
            mainDisplay[@"frenderedterminalfov"] = @[@"fRenderedTerminalFOV", [NSString stringWithFormat:@"%.4f", termFov]];
        }
        iniSettings[@"display"] = mainDisplay;
        FNVApplyIniSettings(iniLines, iniSettings);
        [[iniLines componentsJoinedByString:@"\n"] writeToFile:mainIni atomically:YES encoding:NSISOLatin1StringEncoding error:NULL];
    }

    // Update display/graphics/controller keys in FalloutPrefs.ini while preserving all other user settings.
    NSString *prefs = [myGamesDir stringByAppendingPathComponent:@"FalloutPrefs.ini"];
    for (NSString *leaf in [fm contentsOfDirectoryAtPath:myGamesDir error:NULL]) {
        if ([leaf caseInsensitiveCompare:@"FalloutPrefs.ini"] == NSOrderedSame) {
            prefs = [myGamesDir stringByAppendingPathComponent:leaf];
            break;
        }
    }
    NSString *text = [NSString stringWithContentsOfFile:prefs encoding:NSISOLatin1StringEncoding error:NULL] ?: @"";
    if ([fm fileExistsAtPath:prefs] && ![fm fileExistsAtPath:[prefs stringByAppendingString:@".before-native-display"]]) {
        [fm copyItemAtPath:prefs toPath:[prefs stringByAppendingString:@".before-native-display"] error:NULL];
    }
    NSMutableArray<NSString *> *lines = [[text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] mutableCopy];

    BOOL temporalActive = temporalUpscalerAvailable() && opts.upscaler == 2 && opts.renderScale < 100u;
    int msaaSamples = 0;
    if (isMtld3dBackend() && !temporalActive) {
        if (opts.antiAliasing == 3) msaaSamples = 2;
        else if (opts.antiAliasing == 4) msaaSamples = 4;
        else if (opts.antiAliasing == 5) msaaSamples = 8;
    }
    NSMutableDictionary *displaySettings = [@{
        @"isize w": @[@"iSize W", @(fnv_display_width())],
        @"isize h": @[@"iSize H", @(fnv_display_height())],
        @"bfull screen": @[@"bFull Screen", @1],
        @"ipresentinterval": @[@"iPresentInterval", opts.vsync ? @1 : @0],
        @"sd3ddevice": @[@"sD3DDevice", @(fnv_display_adapter_description())],
        // Legacy Metal uses post-process SMAA/FXAA; mtld3d supports hardware D3D9 MSAA
        @"imultisample": @[@"iMultiSample", @(msaaSamples)],
        @"iwatermultisamples": @[@"iWaterMultisamples", @0],
        @"btransparencymultisampling": @[@"bTransparencyMultisampling", @0],
    } mutableCopy];
    if (opts.fovPreset != 0) {
        displaySettings[@"fdefaultworldfov"] = @[@"fDefaultWorldFOV", [NSString stringWithFormat:@"%.4f", (double)opts.worldFov]];
        displaySettings[@"fdefault1stpersonfov"] = @[@"fDefault1stPersonFOV", [NSString stringWithFormat:@"%.4f", (double)opts.firstPersonFov]];
    }
    NSMutableDictionary *allSettings = [@{
        @"display": displaySettings,
        @"controls": @{
            @"buse joystick": @[@"bUse Joystick", @1],
        },
    } mutableCopy];

    if (opts.preset > 0) {
        // Detail
        displaySettings[@"itexmipmapskip"] = @[@"iTexMipMapSkip", @(opts.textureSize)];
        displaySettings[@"itexmipmapminimum"] = @[@"iTexMipMapMinimum", @4];
        displaySettings[@"imaxanisotropy"] = @[@"iMaxAnisotropy", @(opts.anisotropy)];
        displaySettings[@"imaxdecalsperframe"] = @[@"iMaxDecalsPerFrame", @(opts.decalCap)];
        displaySettings[@"fdecallod1"] = @[@"fDecalLOD1", @"500.0000"];
        displaySettings[@"fdecallod2"] = @[@"fDecalLOD2", @"1000.0000"];

        // View Distance
        displaySettings[@"fspecularlodstartfade"] = @[@"fSpecularLODStartFade", [NSString stringWithFormat:@"%.4f", (double)opts.specularityFade * 100.0]];
        displaySettings[@"fshadowlodstartfade"]   = @[@"fShadowLODStartFade",   [NSString stringWithFormat:@"%.4f", (double)opts.shadowFade * 100.0]];
        displaySettings[@"flightlodstartfade"]    = @[@"fLightLODStartFade",    [NSString stringWithFormat:@"%.4f", (double)opts.lightFade * 100.0]];
        allSettings[@"lod"] = @{
            @"flodfadeoutmultobjects": @[@"fLODFadeOutMultObjects", [NSString stringWithFormat:@"%.4f", (double)opts.objectFade]],
            @"flodfadeoutmultactors":  @[@"fLODFadeOutMultActors",  [NSString stringWithFormat:@"%.4f", (double)opts.actorFade]],
            @"flodfadeoutmultitems":   @[@"fLODFadeOutMultItems",   [NSString stringWithFormat:@"%.4f", (double)opts.itemFade]],
        };
        allSettings[@"grass"] = @{
            @"b30grassvs":              @[@"b30GrassVS",              (opts.preset >= 3) ? @1 : @0],
            @"fgrassstartfadedistance": @[@"fGrassStartFadeDistance", [NSString stringWithFormat:@"%.4f", (double)opts.grassFade * 1000.0]],
        };

        // Distant LOD
        allSettings[@"terrainmanager"] = @{
            @"ftreeloaddistance":         @[@"fTreeLoadDistance",         [NSString stringWithFormat:@"%.4f", (double)opts.treeLodFade * 1000.0]],
            @"fblockloaddistancelow":     @[@"fBlockLoadDistanceLow",     [NSString stringWithFormat:@"%.4f", (double)opts.objectLodFade * 1000.0]],
            @"fblockloaddistance":        @[@"fBlockLoadDistance",        @"125000.0000"],
            @"fsplitdistancemult":        @[@"fSplitDistanceMult",        [NSString stringWithFormat:@"%.4f", (double)opts.landQuality / 100.0]],
            @"fhighblockloaddistancelow": @[@"fHighBlockLoadDistanceLow", @"20000.0000"],
        };

        // Shadows
        int shadowRes = (opts.shadowQuality == 2) ? 1024 : ((opts.shadowQuality == 1) ? 512 : 256);
        displaySettings[@"bdrawshadows"]         = @[@"bDrawShadows",         opts.enableShadows ? @1 : @0];
        displaySettings[@"ishadowmapresolution"] = @[@"iShadowMapResolution", @(shadowRes)];
        displaySettings[@"ishadowfilter"]        = @[@"iShadowFilter",        opts.enableShadows ? @(opts.shadowFiltering) : @0];
        displaySettings[@"iactorshadowcountint"] = @[@"iActorShadowCountInt", opts.enableShadows ? @(opts.maxInteriorShadows) : @0];
        displaySettings[@"iactorshadowcountext"] = @[@"iActorShadowCountExt", opts.enableShadows ? @(opts.maxExteriorShadows) : @0];

        // Water
        int waterRes = (opts.waterReflectionQuality == 2) ? 1024 : ((opts.waterReflectionQuality == 1) ? 512 : 256);
        int waterBlur = (opts.waterReflections && opts.waterSoftReflections)
            ? ((opts.waterReflectionQuality >= 2) ? 4 : 2) : 0;
        allSettings[@"water"] = @{
            @"busewaterrefractions":            @[@"bUseWaterRefractions",            opts.waterRefractions ? @1 : @0],
            @"busewaterreflections":            @[@"bUseWaterReflections",            opts.waterReflections ? @1 : @0],
            @"busewaterreflectionblur":         @[@"bUseWaterReflectionBlur",         (opts.waterReflections && opts.waterSoftReflections) ? @1 : @0],
            @"busewaterdisplacements":          @[@"bUseWaterDisplacements",          opts.waterDisplacement ? @1 : @0],
            @"busewaterdepth":                  @[@"bUseWaterDepth",                  opts.waterDepthFog ? @1 : @0],
            @"iwaterreflectwidth":              @[@"iWaterReflectWidth",              @(waterRes)],
            @"iwaterreflectheight":             @[@"iWaterReflectHeight",             @(waterRes)],
            @"iwaterbluramount":                @[@"iWaterBlurAmount",                @(waterBlur)],
            @"bautowatersilhouettereflections": @[@"bAutoWaterSilhouetteReflections", (opts.waterReflections && opts.waterFullSceneReflections) ? @0 : @1],
            @"bforcehighdetailreflections":     @[@"bForceHighDetailReflections",     (opts.waterReflections && opts.waterFullDetailReflections) ? @1 : @0],
        };

        // Screen Effects & Imagespace
        allSettings[@"blurshaderhdr"] = @{
            @"bdohighdynamicrange": @[@"bDoHighDynamicRange", (opts.screenEffects == 2) ? @1 : @0],
        };
        allSettings[@"blurshader"] = @{
            @"buseblurshader": @[@"bUseBlurShader", (opts.screenEffects == 1) ? @1 : @0],
        };
        allSettings[@"imagespace"] = @{
            @"bdodepthoffield":  @[@"bDoDepthOfField",  opts.depthOfField ? @1 : @0],
            @"iradialblurlevel": @[@"iRadialBlurLevel", @(opts.radialBlurQuality)],
        };
    }

    FNVApplyIniSettings(lines, allSettings);

    // Without Fallout3Launcher.exe, Fallout3.exe initializes missing INIPrefSetting LOD
    // multipliers to 0.0000. Dividing by fLODFadeOutMultActors=0 produces +inf in the
    // actor fade check (0xad2960), culling every NPC and starving Actor::Update/dialogue.
    NSDictionary *lodDefaults = @{
        @"flodfadeoutmultobjects": @[@"fLODFadeOutMultObjects", @"5.0000"],
        @"flodfadeoutmultitems":   @[@"fLODFadeOutMultItems",   @"3.0000"],
        @"flodfadeoutmultactors":  @[@"fLODFadeOutMultActors",  @"6.0000"],
    };
    {
        NSMutableSet *pending = [NSMutableSet setWithArray:lodDefaults.allKeys];
        BOOL inside = NO;
        NSInteger insert = -1;
        for (NSUInteger i = 0; i < lines.count; i++) {
            NSString *line = [lines[i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if ([line hasPrefix:@"["] && [line hasSuffix:@"]"]) {
                if (inside && insert < 0) insert = (NSInteger)i;
                inside = [[[line substringWithRange:NSMakeRange(1, line.length - 2)] lowercaseString] isEqualToString:@"lod"];
            } else if (inside) {
                NSRange equal = [line rangeOfString:@"="];
                if (equal.location != NSNotFound) {
                    NSString *key = [[[line substringToIndex:equal.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] lowercaseString];
                    NSArray *def = lodDefaults[key];
                    if (def) {
                        double curVal = [[[line substringFromIndex:equal.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] doubleValue];
                        if (!(curVal > 0.0)) {
                            lines[i] = [NSString stringWithFormat:@"%@=%@", def[0], def[1]];
                        }
                        [pending removeObject:key];
                    }
                }
            }
        }
        if (pending.count > 0) {
            if (insert < 0) {
                insert = (NSInteger)lines.count;
                if (!inside) {
                    [lines addObject:@"[LOD]"];
                    insert++;
                }
            }
            for (NSString *key in pending) {
                NSArray *def = lodDefaults[key];
                [lines insertObject:[NSString stringWithFormat:@"%@=%@", def[0], def[1]] atIndex:(NSUInteger)insert++];
            }
        }
    }

    [fm createDirectoryAtPath:prefs.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    NSError *prefsError = nil;
    BOOL prefsOK = [[lines componentsJoinedByString:@"\n"] writeToFile:prefs atomically:YES encoding:NSISOLatin1StringEncoding error:&prefsError];
    NSString *fovLog = (opts.fovPreset == 0) ? @"keep" : [NSString stringWithFormat:@"%d/%d", opts.worldFov, opts.firstPersonFov];
    fprintf(stderr, "[display] render %ux%u -> output %ux%u (scale=%u%% upscaler=%s aa=%s); preset=%d tex=%d aniso=%d shadows=%d/%d waterRefl=%d/%d fx=%d dof=%d fov=%s mouse_accel=%d; user=%s; preferences=%s\n",
            fnv_display_width(), fnv_display_height(), outW, outH,
            opts.renderScale, opts.upscaler == 2 ? "metalfx-temporal" : (opts.upscaler == 1 ? "metalfx-spatial" : "bilinear"),
            opts.antiAliasing == 1 ? "smaa" : (opts.antiAliasing == 2 ? "fxaa" : (opts.antiAliasing == 3 ? "msaa2x" : (opts.antiAliasing == 4 ? "msaa4x" : (opts.antiAliasing == 5 ? "msaa8x" : "off")))),
            opts.preset, opts.textureSize, opts.anisotropy,
            opts.enableShadows ? 1 : 0, opts.shadowQuality,
            opts.waterReflections ? 1 : 0, opts.waterReflectionQuality,
            opts.screenEffects, opts.depthOfField ? 1 : 0, fovLog.UTF8String,
            opts.disableMouseAccel ? 0 : 1,
            userDir.fileSystemRepresentation,
            prefsOK ? "written" : prefsError.localizedDescription.UTF8String);
}

@end

#endif
