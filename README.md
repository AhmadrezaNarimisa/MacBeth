# MacBeth — Fallout 3, Fallout: New Vegas, Skyrim (32-bit LE) & Oblivion for macOS (Apple Silicon)

**MacBeth** (formerly `Fallout-ElderScrolls-macOS-Port`) ships native Apple Silicon (`arm64`) macOS ports of **Fallout 3: Game of the Year Edition**, **Fallout: New Vegas**, **The Elder Scrolls V: Skyrim** (32-bit DirectX 9 "Oldrim", patch `1.9.32.0.8`), and **The Elder Scrolls IV: Oblivion** (GOTY, patch `1.2.0416`), built with **x86-to-C/ARM64 static recompilation** and a native **Direct3D 9 → Apple Metal** backend (**[mtld3d](https://github.com/athei/mtld3d)**, with our original renderer kept as the `legacy` fallback). Each game is packaged as its own standalone bundle (`Fallout 3.app`, `Fallout New Vegas.app`, `Skyrim.app`, `Oblivion.app`) with no Wine, CrossOver, Rosetta 2, or virtual machines required.

All four titles share one unified recompiler, Metal backend, and `quick-install.sh` builder (`--game fnv|fallout3|skyrim|oblivion`); the installer auto-detects installed copies and GOG installers across your Mac and asks which one to build when multiple copies are found.

## Quick Start

**What you need upfront:**
1. An **Apple Silicon Mac** (M1 or newer) running **macOS 14 (Sonoma)** or later.
2. **Your own PC copy** of at least one supported game:
   - **Fallout 3 GOTY / Fallout: New Vegas / Oblivion (Steam or GOG):** no manual pre-download needed — `./quick-install.sh` can fetch your **Steam** copy via `steamcmd` or your **GOG** copy directly via `gogdl` using a temporary browser login (`--download` / `--download-gog`), or extract an offline GOG backup (`setup_fallout_*.exe` or `setup_the_elder_scrolls_iv_oblivion_*.exe` + `.bin` parts) placed in `~/Downloads/`.
   - **The Elder Scrolls V: Skyrim 32-bit LE (Steam AppID `72850`, patch `1.9.32.0.8`):** Windows-only on Steam — *Special Edition* and *Anniversary Edition* are not supported. No manual pre-download needed (`--download` or `--download-steam` installs `steamcmd` and fetches it for you).
   - **The Elder Scrolls IV: Oblivion GOTY / Deluxe (Steam AppID `22330`, GOG `1458058109`/`2038522517`, patch `1.2.0416`):** Steam or GOG. Both Steam GOTY variants install through AppID `22330` (Deluxe owners automatically receive Depot `22333` with all 8 additional plug-ins). On GOG, the **Deluxe** product is English and includes all DLC, while the standard **GOTY** product is localized (en/fr/de/es/it). `--download` / `--download-steam` / `--download-gog` fetch it for you.

**Recommended — Graphical installer:** download [`MacBeth-Installer.dmg`](https://github.com/pedroh77/MacBeth/releases) from the [Releases](https://github.com/pedroh77/MacBeth/releases) page, open it, and drag **MacBeth Installer.app** to `/Applications`. Because the app is ad-hoc signed, macOS may block it on first launch; use right-click → **Open**, or allow it in **System Settings → Privacy & Security → Open Anyway**.

**Alternative — Terminal script:**

```sh
./quick-install.sh
```

`quick-install.sh` guides you through the rest interactively:
- If **Apple Command Line Tools** are missing, it offers to launch `xcode-select --install` and wait until finished.
- If **[Homebrew](https://brew.sh/)** is missing, it explains where Homebrew lives (`/opt/homebrew`) and that removing it later requires its official uninstall script, then asks for confirmation before installing it.
- It automatically installs the temporary build/download tools it needs (`ghidra`, `unicorn`, `cmake`, `ffmpeg`, plus `steamcmd`, `innoextract`, or `mono` only when needed; GOG downloads use standalone SHA-256-verified `gogdl` without extra Homebrew packages). **None of them are required to play once the `.app` is built** (see [Notes on Cleanup](#notes-on-cleanup)).
- If no local game folder or GOG installer is found, it lets you **download directly from Steam (`steamcmd`) or GOG (`gogdl`)**, or **enter / drag-and-drop** a game folder, `.exe`, `.app`, or GOG `setup_*.exe` installer.

The finished app is placed in `~/Applications/Fallout 3.app`, `~/Applications/Fallout New Vegas.app`, `~/Applications/Skyrim.app`, or `~/Applications/Oblivion.app`.

---

## Why This Port Exists (Wine Challenges vs. Recent Improvements)

*Fallout 3*, *Fallout: New Vegas*, original 32-bit *Skyrim*, and *The Elder Scrolls IV: Oblivion* share the Gamebryo / Creation Engine heritage and the same three traits that have historically made them a worst-case scenario under Wine on Apple Silicon:

1. **32-bit x86 executable**
2. **Heavy x87 (80-bit) floating-point usage** — which Rosetta 2 emulates slowly in software, requiring external hooks like `rosettax87_jit` or `x87sidecar` (rarely bundled in standard Wine wrappers).
3. **Direct3D 9** — which is unsupported by **D3DMetal (GPTK)** and **DXMT** (both focused on Direct3D 10/11/12), while the older macOS DXVK fork had limitations on top of MoltenVK.

While the Wine ecosystem has improved recently — with **Wine ARM64 + FEX** in reduced-precision mode (such as CodeWeavers' CrossOver Preview) and new D3D9-to-Metal renderers such as `mtld3d` / `Mach9` — many free wrappers (like Sikarugir) still rely on traditional Intel Wine + Rosetta 2. This port now uses **`mtld3d` itself** as its default D3D9 backend, so it benefits from the same renderer work without any Wine underneath.

These ports eliminate that entire stack at the root:
* **No Rosetta 2 or FEX overhead:** game code is statically recompiled to **native ARM64**, with x87 arithmetic lowered to 64-bit `double` (53-bit precision, matching what the MSVC CRT configures on Windows).
* **Lower RAM footprint:** running as a single native process without `wineserver` or x86 translation layers saves significant memory — especially valuable on **8 GB unified-memory** Apple Silicon Macs.
* **Direct D3D9 → Metal:** the default renderer is **[mtld3d](https://github.com/athei/mtld3d)** — a complete D3D9 implementation translated to Metal, shipped as a prebuilt native `arm64` `libmtld3d.dylib` (no Rust toolchain needed) — while our original renderer (`d3d9_metal.m` + `sm2msl.c`) remains available as the `legacy` fallback. A host-side present hook on top of both backends adds **MetalFX Temporal** (scene-only upscaling with native-resolution HUD on `mtld3d`), **MetalFX Spatial / Bilinear** upscaling, **CAS sharpening** (scene-only on `mtld3d` when Temporal is active), **native Metal ReShade** (FX → SPIR-V → MSL compiler with Dear ImGui overlay and depth buffer support), **SMAA 1x / FXAA** and **hardware MSAA 2× / 4× / 8×** (`mtld3d`), **unlocked high-FPS support** (built-in Tick Fix / Dynamic Havok Fix + 80 Hz ProMotion pacing), hardware H.264 recording (`FNV_RECORD`), and **2× / 4× Frame Generation** (built-in **Apple Frame Gen 2× / 4× Performance** on the Neural Engine, **Apple Frame Gen 2× Quality · GPU** via `MTLFXFrameInterpolator` with real depth, camera motion vectors, and native HUD separation on `mtld3d`, plus **LSFG 3.1 Perf / Quality** via `lsfg-metal`).

---

## What Changed Compared to Upstream

This repository adapts **[FNV-iOS-Shim](https://github.com/arjuk95-dot/FNV-iOS-Shim)** (which itself builds on **[Fallout-NV-MacOS](https://github.com/thetheoryofR/Fallout-NV-MacOS)**) into unified desktop **macOS** ports across four Bethesda titles:

* **The D3D9 backend was replaced by [`mtld3d`](https://github.com/athei/mtld3d) (the biggest architectural change):**
  * `upstream/recomp/host/d3d9_mtld3d.c` is a pure-C 32-bit guest → 64-bit host bridge over `com.h`/`gheap.c`: it `dlopen`s `libmtld3d.dylib`, wraps every host COM object in a guest proxy, and marshals the handful of structs whose layout differs between i386 and `arm64` (`D3DADAPTER_IDENTIFIER9`, `D3DPRESENT_PARAMETERS`, `D3DDEVICE_CREATION_PARAMETERS`, `Lock`/`LockRect`/`LockBox` staging). No C++ and no Wine: mtld3d draws straight into our `CAMetalLayer`.
  * **mtld3d is now the default** whenever the dylib is bundled (`FNV_RENDERER` unset or `mtld3d`); our original **`d3d9.c` + `d3d9_metal.m` + `sm2msl.c` renderer is kept as the `legacy` fallback**, selected at build time with `./quick-install.sh --no-mtld3d` or at runtime with `FNV_RENDERER=legacy`. Everything else in the game (recompiled code, shims, audio, input, launcher) is unchanged — only the `Direct3DCreate9`/`Direct3DCreate9Ex` factory swaps implementation.
  * **We do not vendor mtld3d source or require Rust:** `patches/mtld3d/` pins `athei/mtld3d` PR [#1276](https://github.com/athei/mtld3d/pull/1276) (`feat/native-d3d`, commit `da3caade`) plus three small patches (shader cache moved out of the signed `.app`, `setMathMode:` guarded for macOS 14 Sonoma, and an optional C present hook). The [`build-mtld3d`](.github/workflows/build-mtld3d.yml) workflow builds it on GitHub's arm64 runners and publishes `libmtld3d-macos-arm64.dylib` as a release asset, which `quick-install.sh` downloads and SHA-256-verifies (cache in `~/Library/Caches/MacBeth/mtld3d/`). `--mtld3d-dylib <path>` uses a local build instead.
  * **Why it matters:** far more complete D3D9 coverage than our own renderer (D3D9Ex, D3D9 format/FFP/shader edge cases, disk shader cache, accurate sRGB color space, scaled adapter mode synthesis), **hardware MSAA 2×/4×/8×**, **mid-frame MetalFX Temporal upscaling** (with native-resolution HUD and scene-only CAS), and **scene depth + pre-HUD scene color capture** for native ReShade and MetalFX Frame Interpolation.
* **Native Metal Enhanced Visuals (`macos/FNVSceneFX.{h,m}`, `mtld3d` pre-HUD scene hook):** built-in, zero-overhead-when-Off post-processing pipeline applied **before the HUD is drawn** (so compass, subtitles, menus, and dialogue prompts stay razor-sharp, and works natively with MSAA 2×/4×/8×). Available in all four launchers with presets (**Off**, **Subtle**, per-game calibrated **Enhanced (SE Style)**, and **Custom…**):
  * **Per-game `Enhanced (SE Style)` calibration:** **Skyrim** (High GTAO, Bloom, Warm SE-Style Tone Mapping, God Rays, Contact Shadows), **Oblivion** (High GTAO, Subtle Tone Mapping, God Rays, Contact Shadows — Bloom off to avoid doubling native HDR/Bloom), **Fallout 3** (High GTAO, Bloom, Subtle Tone Mapping, God Rays, Contact Shadows), **Fallout: New Vegas** (High GTAO, Bloom, Contact Shadows — Tone Mapping and God Rays off to suit Mojave's warm open-desert look). **Off** (zero overhead) and **Subtle** (Medium GTAO + Subtle Tone Mapping) are shared across all four games.
  * **Ambient Occlusion (GTAO):** half-resolution dual-horizon Ground-Truth Ambient Occlusion (`Medium` / `High`) with depth-aware separable bilateral blur, multi-bounce color preservation, and sky / 1st-person masking.
  * **Tone Mapping:** LDR-safe filmic S-curve with lifted toe (`Subtle` or `Warm (SE Style)`).
  * **Pyramidal Bloom:** 4-level Karis-weighted LDR-safe bloom pyramid (fire, torches, and spells glow without washing out midday sky/snow).
  * **Screen-Space God Rays:** quarter-resolution noise-free 3-pass geometric cascaded radial blur (512 effective taps) with 2×2 anti-aliased sky/foliage mask, driven by the real engine sun direction (`scene_camera.c` on Skyrim LE) or bright-sky centroid fallback.
  * **Screen-Space Contact Shadows:** half-resolution sun-aligned grounding shadows with `N·L` sun-facing gate, normal-offset bias, depth-aware bilateral denoise, and shade protection so backlit/shaded NPC faces stay clean.
  * **Subtle Depth of Field (optional):** optical thin-lens CoC with hyperfocal gate, near-biased 3×3 focus probe, and 16-tap Vogel disc gather that never blurs 1st-person hands/weapons or HUD.
* **Native Metal ReShade (`macos/FNVReShade.{h,m}`, `tools/reshade/`):** compiles ReShade 3.0+ `.fx` shaders directly to Metal via `libmacbeth_reshade.dylib` (ReShadeFX → SPIR-V → SPIRV-Cross MSL) with disk shader caching, real scene depth buffer (`DEPTH` semantic + `DisplayDepth` preview tab), a Dear ImGui in-game overlay (`Shift+F2` / `Home` to open, `Shift+F10` to toggle effects), and per-profile preset & shader pack management inside the Mod Manager.
* **CAS sharpening (`macos/FNVPostProcess.m`, `d3d9_metal.m`):** FidelityFX **Contrast Adaptive Sharpening** (`Off`/`Light`/`Balanced`/`Strong`, `FNV_SHARPNESS=0..3`) runs after upscaling and before frame generation on **both** backends (and scene-only before HUD compositing when MetalFX Temporal is active) — restoring fine detail at 50–100 % render scale without ringing.
* **Unified `--game fnv|fallout3|skyrim|oblivion` recompiler & modular macOS layer:**
  * Shared AppKit window, physical panel resolution detection, fractional relative mouse accumulation (`Cmd+Tab` release + optional acceleration toggle), DirectInput keyboard mapping (`dinput.c` / `input.c`), and `GameController.framework` support (`FNVPad.c`) live in `macos/FNVApp.m`.
  * Game-specific Settings/Launcher windows live in modular controllers (`macos/FNVOptions.h`, `macos/OptionsFallout.m`, `macos/OptionsSkyrim.m`, `macos/OptionsOblivion.m`) while preserving per-game `NSUserDefaults` preference keys (see [docs/PRESETS.md](docs/PRESETS.md)). Oblivion matches the official `OblivionLauncher.exe` single-window layout (5 presets from `Very Low` to `Ultra High` + `Keep Oblivion.ini`, `Screen Effects`, `Distant Rendering` toggles, Oblivion-specific FOV presets, mouse accel) plus Render Scale, Upscaler, AA, CAS sharpness, Borderless Fullscreen, Frame Rate Limit (backed by native Tick Fix & dynamic Havok `fMaxTime` Fix), and 2×/4× Frame Generation (LSFG 3.1 Perf/Quality + free Apple Frame Gen 2×/4×).
  * Distinct bundle identities (`dev.fallout3mac.<target>`, `dev.fnvmac.<target>`, `dev.skyrimmac.<target>`, `dev.oblivionmac.<target>`), `.icns` artwork (`AppIcon-Fallout3.png`, `AppIcon.png`, `AppIcon-Skyrim.png`, `AppIcon-Oblivion.png`), `LSApplicationCategoryType: public.app-category.games`, and `lsregister -f` registration in `quick-install.sh` ensure **macOS Game Mode** shows the right icon for every app ([docs/GAME-MODE-ICONS.md](docs/GAME-MODE-ICONS.md)).
* **Audio & video pipelines (`macos/FNVAudioMixer.c`, `macos/FNVXAudioMixer.c`, `upstream/recomp/host/xaudio2.c`):**
  * **All 4 games:** `AVAudioEngine` native PCM mixer, pinned Ogg/Vorbis decoding, DirectShow pull-source (`dshow.m`), and `AVFoundation` `.mp4` playback (`FNVNativeVideo.m`, transcoded from `.bik`).
  * **DirectSoundFX & DirectSound3D (`upstream/recomp/host/dsound.c`, `macos/FNVAudioMixer.c`):** per-voice, zero-allocation **`IDirectSoundFXParamEq` + `IDirectSoundFXDistortion`** (this is what makes Fallout 3's Rivet City intercom/radio chain sound filtered instead of dry) and real **`IDirectSound3DBuffer` / `IDirectSound3DListener`** distance attenuation + stereo panning, so positional NPC audio no longer collapses into the center channel. Opt-in diagnostics via `FNV_TRACE_AUDIO_FX=1`.
  * **Skyrim (`-DFNV_GAME_SKYRIM`):** adds XAudio2 COM shims (`upstream/recomp/host/xaudio2.c`), a dedicated XAudio2 mixer backend (`macos/FNVXAudioMixer.c`), and FFmpeg xWMA/ADPCM audio decoding (`tools/build.py` bundles `libavcodec`, `libswresample`, `libavutil`, and their transitive `.dylib` dependencies inside `Skyrim.app/Contents/Frameworks/` with `@loader_path` / `@executable_path/../Frameworks` install names so `Skyrim.app` runs standalone with no Homebrew runtime dependency).
* **Restored Unicorn Engine fallback:**
  * `upstream/recomp/host/fallback.c` + `libunicorn.a` handle any uncompiled code paths or edge-case instructions.
* **Precomputed symbol maps (`symbols/fallout3/`, `symbols/fallout3-steam/`, `symbols/fnv/`, `symbols/fnv-steam/`, `symbols/skyrim/`, `symbols/oblivion-steam/`, `symbols/oblivion-gog/`):**
  * `tools/ghidra/ApplyMetadataAndDump.java` cuts the Ghidra step to ~1 min P-code export + ~3 min C emission (`tools/translate/emit.py`) for all seven pre-mapped targets (`symbols/skyrim/` works for both Steamless CLI and Steamless GUI unpacked `TESV.exe`; Oblivion has separate Steam and GOG maps). Unknown/unmapped builds fall back automatically to full Ghidra auto-analysis (`FixNoReturn.java`, `ResolveJumpTables.java`, `ResolveCrtOperationTables.java`, `FixEntries.java`, `DumpPcode.java`).
* **Engine-gated D3D9, Win32 & Steamworks shims (`upstream/recomp/host/`):**
  * Shared improvements across heap allocation (`gheap.c`), file case-folding (`shims_files.c`), kernel32/sync/text/winsock shims, and `d3dx9.c` helpers, with `#ifdef FNV_GAME_SKYRIM` / `#ifdef FNV_GAME_FALLOUT3` / `#ifdef FNV_GAME_OBLIVION` only where engine behavior genuinely diverges (e.g., Skyrim RESZ / `0x1002` AMD vendor cues / raw depth sampling / Steam callback slot offsets, Oblivion fixed-function UI & auto-depth format, vs Fallout 3/FNV Games for Windows - LIVE stubs in `shims_xlive.c`).
  * **Legacy renderer path:** our own D3D9 device + SM 1–3 shader translator (`d3d9.c`, `d3d9_metal.m`, `sm2msl.c`) is no longer the default, but it is still built into every app as the `legacy` fallback (see the backend bullet above). D3D9 calls are routed to mtld3d first whenever it is loaded.
  * **Optional Steamworks bridge & Overlay launcher (`shims_steam.c`, `macos/FNVSteamLauncher.c`):** bundles Valve's official ARM64 `libsteam_api.dylib` (from Steamworks.NET 20.1.0, SHA-256 verified) and launches Steam silently (`-silent`) with `gameoverlayrenderer.dylib` injected for the Metal Steam Overlay (`Shift+Tab`), status, and Steam achievements. Enabled by default for **Fallout: New Vegas** (`22380`/`22490`) and **Skyrim** (`72850`), pass `--no-steam` to omit; offline standalone by default for **Fallout 3** (`22370`/`22300`) and **Oblivion** (`22330`), pass `--with-steam` to enable.
  * **Opt-in Steam Play & Steam Cloud (`--steam-cloud`, `tools/steam_play.py`):** registers MacBeth as a custom Steam Play compatibility tool (`macbeth_proton`) and generates a stub `appmanifest_<appid>.acf` so Steam for macOS can launch your native `.app` directly from Steam's **Play** button for all four games (automatically enabling `--with-steam` for Fallout 3 and Oblivion), with native Steam Auto-Cloud sync and conflict resolution for **Fallout 3 GOTY**, **Fallout: New Vegas**, **Skyrim**, and **Oblivion**. Because Steam for macOS hides Steam Play by default, this opt-in requires an external Steam Play unlocker such as **[NotProton](https://github.com/NotProtonNot/NotProton)** or **[Bridgeplay](https://github.com/raymondchins/Bridgeplay)**.
* **User data & logs outside the bundle:**
  * Saves, `.ini` configs, and `plugins.txt` live under `~/Library/Application Support/<Game>/UserDocuments` (and `LocalAppData/<Game>/plugins.txt`), completely preserved across rebuilds:
    * **Fallout 3:** `~/Library/Application Support/Fallout3/` & `~/Library/Logs/Fallout3/fallout3.log`
    * **Fallout: New Vegas:** `~/Library/Application Support/FalloutNV/` & `~/Library/Logs/FalloutNV/fnv.log`
    * **Skyrim:** `~/Library/Application Support/Skyrim/` & `~/Library/Logs/Skyrim/skyrim.log`
    * **Oblivion:** `~/Library/Application Support/Oblivion/` & `~/Library/Logs/Oblivion/oblivion.log`
* **Built-in native mod manager (`macos/FNVModManager.m`, `macos/FNVFomodInstaller.{h,m}`, `macos/FNVPluginSorter.{h,m}`, `macos/FNVNexusClient.{h,m}`, `macos/FNVModlistIO.{h,m}`, `upstream/recomp/host/shims_files.c`):**
  * A **`Mods…`** button in all four launchers opens an MO2-style mod manager that mounts mods **without touching the signed `.app`**: mod folders under `~/Library/Application Support/MacBeth/Mods/<Game>/mods/` are overlaid onto the game's `Data/` by the host VFS in `shims_files.c`, and runtime writes into `Data/` are redirected copy-on-write into `overwrite/`.
  * [**MPI installation wizard**](#nvse-mod-support) for `.mpi` packages, including Tale of Two Wastelands 3.4.
  * Guided **FOMOD wizard**, archive install (`.zip`/`.7z`/`.rar`/`.tar.*` via `bsdtar`, with `7zz`/`7z`/`unar` fallback), conflict detection with MO2-style `.mohidden` hiding, `plugins.txt` load order with drag-and-drop and **LOOT v0.26 auto-sort** plus custom `userlist.json` rules, **Nexus Mods `nxm://` 1-click download** with automatic cross-game handoff, per-game **profiles** (shared `mods/`, optional isolated saves/INIs), and portable `.macbethlist.json` export/import plus a Wabbajack / Nexus Collections ARM64 compatibility inspector.
  * See [docs/MOD-MANAGER.md](docs/MOD-MANAGER.md) for the storage layout, the VFS implementation and the test suite.
* **Benchmarking harness (`tools/bench/`):**
  * Dedicated performance/benchmarking tooling for profiling recompilation and Metal throughput.

---

## Recent Performance & Compatibility Updates (2026-12-09)

* **Interpreter fallback removed from thousands of engine functions (biggest performance change of this cycle).** The P-code export only followed linear flow from each function entry, so the secondary entry points recovered by our entry-point pass (table-reached callbacks and hand-written CRT blocks) were never dumped and `emit.py` had to emit them as `rt_fallback` stubs. Every such call crossed the native → Unicorn boundary with full GPR/EFLAGS/x87/XMM marshalling, a global mutex and TCG emulation. Measured `rt_fallback` stubs before → after ([`b6fe8a8`](https://github.com/pedroh77/MacBeth/commit/b6fe8a8)):
  * **Oblivion:** 5,436 → **14** (Steam) and 5,429 → **16** (GOG);
  * **Fallout 3:** 14,410 → ~30 (Steam; ≈14 with the emitter coverage below) and 5 → 4 (GOG);
  * **Fallout: New Vegas:** 5,198 → **5** (Steam) and 5,199 → **6** (GOG);
  * **Skyrim:** 8 → ~2 (mostly unreachable entries). The leftovers are empty/mis-split symbols and rare legacy ISA probes, not engine code.
* **Emitter SIMD coverage ([`a962ff2`](https://github.com/pedroh77/MacBeth/commit/a962ff2)):** `sqrtps`, `pshufb`, `pshuflw`, `psllw` and `packssdw` are translated natively; ISA-dispatched AVX2 branches (like AVX-512) now emit an unreachable runtime trap instead of sending the whole function to the interpreter.
* **Translation cache invalidation ([`4fcf71c`](https://github.com/pedroh77/MacBeth/commit/4fcf71c)):** the generated-C stamp now covers the symbol map and the P-code dump script, so symbol updates are never silently ignored by a cached build.
* **mtld3d `v0.15.5-p8` ([`217f0b3`](https://github.com/pedroh77/MacBeth/commit/217f0b3)):** first-person depth is snapshotted across post-world passes (fixes GTAO showing grass/foliage through held weapons under Enhanced Visuals, e.g. Oblivion HDR tonemapping), and depth-run scoring counts real draw commands; `quick-install.sh` downloads the new dylib and verifies its SHA-256.
* **Oblivion FOV & frame pacing ([`6b480f4`](https://github.com/pedroh77/MacBeth/commit/6b480f4)):** menus and mouse hit-testing stay at 75° while the world FOV is applied at runtime, and the Tick Fix / High-FPS physics fix now writes the live Havok `fMaxTime` slot.
* Reinstalling through the GUI installer picks all of this up automatically (it fetches the latest `main` on every install); for a local clone, `git pull` then rebuild. If an older `libmtld3d.dylib` is cached, remove `~/Library/Caches/MacBeth/mtld3d/` first.

---

## Requirements & Supported Builds

* **Apple Silicon Mac (`arm64`)** running **macOS 14 (Sonoma)** or later.
* **Xcode Command Line Tools** (`xcode-select --install`) and **Homebrew**.
* **Your own PC copy** of at least one supported title:

> **Graphics backend.** Every app ships with **[mtld3d](https://github.com/athei/mtld3d)** as the default D3D9 → Metal renderer. `quick-install.sh` downloads the prebuilt, SHA-256-verified `libmtld3d-macos-arm64.dylib` from this repository's releases — **no Rust/Cargo toolchain is needed**. Build it locally with `--mtld3d-dylib <path>`, or skip it entirely with `--no-mtld3d` to bundle the `legacy` renderer only. At runtime, `FNV_RENDERER=legacy` forces the fallback without rebuilding.

### Fallout 3: Game of the Year Edition

| Store | Executable | Version | SHA-256 | Symbols |
|---|---|---|---|---|
| **GOG** | `Fallout3.exe` | 1.7.0.3 | `df9f0e1ec2c5413a9cef2db2dde6d926b99707d528049af4eb15538587d55f99` | `symbols/fallout3/` |
| **Steam** | `Fallout3.exe` | 1.7.0.4 | `c3f97c2255fa041a851c17cf372d69aaadd8694e2dc4230ba556001bbfbd2f3e` | `symbols/fallout3-steam/` |

* Steam AppID `22370` is GOTY (includes all five add-ons); AppID `22300` is the original 2008 release (falls back to full Ghidra auto-analysis if the hash differs).
* Built offline standalone by default because the 1.7.0.4 Steam patch and GOG release expose no Steam achievements (GFWL was removed in 1.7.0.4); pass `--with-steam` for the Steam Overlay (`Shift+Tab`), or `--steam-cloud` to also configure Steam Play and native Steam Auto-Cloud for Steam GOTY (`22370`, automatically enables `--with-steam`; requires **[NotProton](https://github.com/NotProtonNot/NotProton)** or **[Bridgeplay](https://github.com/raymondchins/Bridgeplay)**).

### Fallout: New Vegas

| Store | Executable | SHA-256 | Symbols |
|---|---|---|---|
| **GOG** | `FalloutNV.exe` | `89e7020487e80f20ddc92ea641c4433b2c6839a82f45a076e414d167d11dd0fe` | `symbols/fnv/` |
| **Steam** (after Steamless) | `FalloutNV.exe` | `19406942e48724d797300c4ea6be9ac69a32f670b8c35db09279a2258422739f` | `symbols/fnv-steam/` |
| **Steam** (original, SteamStub v2.1) | `FalloutNV.exe` | `3a87f92f011e5dc9179ddf733cf08be2b39ea6e5b7a8a9e3a9a72dafcc1b104d` | strip first |

* For Steam builds with `.bind` DRM, `quick-install.sh` asks confirmation (or pass `--unpack-drm`) to install `mono`, download SHA-256-verified Steamless CLI `v3.1.0.5`, back up `FalloutNV.exe.og`, strip DRM, and compile with Steam Overlay + **75 Steam achievements** (`--no-steam` omits Steam integration).
* **GOG / Epic / other DRM-free builds:** GOG builds launch standalone offline; unmapped DRM-free hashes fall back automatically to full Ghidra auto-analysis.

### The Elder Scrolls V: Skyrim (32-bit LE, patch 1.9.32.0.8)

| Variant | Executable | SHA-256 | Symbols |
|---|---|---|---|
| **Steam** (original, SteamStub v2.1) | `TESV.exe` | `69362f77bc56bf17570a33106d020b6c67fd8f32a294b82f8b687b9cf71efc72` | auto-unpacked first |
| **Steam** (Steamless CLI `v3.1.0.5` + Mono) | `TESV.exe` | `d97eb0cc0ceef0923d2234d42b382c0d033853356528b271bc043542b1f5e605` | `symbols/skyrim/` |
| **Steam** (Steamless GUI) | `TESV.exe` | `124306c7ea4aa8c655e8d9b7b093ea30afa579e40ac0c56dee579a978f87899f` | `symbols/skyrim/` |

* **Original 32-bit Steam LE only (AppID `72850`):** Skyrim *Special Edition* and *Anniversary Edition* are 64-bit DirectX 11 builds and are not supported.
* **Automatic SteamStub strip:** No DRM-free retail Oldrim release exists, so `quick-install.sh` automatically installs `mono` (via Homebrew if missing), fetches Steamless CLI `v3.1.0.5`, backs up `TESV.exe.og`, and unpacks `TESV.exe` with no extra prompt.
* Both Steamless CLI (`d97eb0cc...`) and Steamless GUI (`124306c7...`) unpacked executables have identical PE section payloads and entry point (`0xb568a1`) — differing by only 4 padding bytes in PE section-header strings — so both directly reuse `symbols/skyrim/` without re-running Ghidra auto-analysis.
* **Built-in Default Heap memory patch (Sheson / SKSE ILS fix):** `upstream/recomp/rt_dispatch.c` bumps Skyrim's first `Default Heap` block from 256 MB to **512 MB** at `AbstractHeap::Init` → `MemoryHeap::Reserve`, preventing 32-bit Skyrim's classic Infinite Loading Screen (ILS) on exterior saves with `HighResTexturePack01-03.bsa` or texture mods active (configurable via `SKYRIM_DEFAULT_HEAP_MB=256..1024`, or `0` to disable).

### The Elder Scrolls IV: Oblivion (patch 1.2.0416)

| Store | Executable | SHA-256 | Symbols |
|---|---|---|---|
| **GOG** (Preservation Program / Oct 2026+) | `Oblivion.exe` | `d4104a034281002916f5f3ff37a71ff517f126dd3452d37d640764fd0a57815b` | `symbols/oblivion-gog/` |
| **GOG** (Classic pre-Oct 2026 offline installer) | `Oblivion.exe` | `035dba38fddd325b3ca18afdaacd086eecf7a8a33fce1abdb057e5cd831e1ee4` | `symbols/oblivion-steam/` |
| **Steam** (original, SteamStub v2.1) | `Oblivion.exe` | `a8f313845c1545e9a60e1e995961eef4c033115da9443f6d756341df3c2b7dc6` | strip first |
| **Steam** (after Steamless helper) | `Oblivion.exe` | `f3a0ebe3593b971522159458e0affbd1bf58dd3601ce220953744c7a7fb646d3` | `symbols/oblivion-steam/` |

* **Steam AppID:** Both 2009 **GOTY** and **GOTY Deluxe** install via Steam AppID `22330` (Shivering Isles + Knights of the Nine in the base depots; GOTY Deluxe accounts with Sub ID `1679` automatically receive Depot `22333` with all 8 additional DLC plug-ins). AppID `900883` is a storefront-only entry with no downloadable depots. GOG has two listings (`1458058109` GOTY Deluxe English + all DLC and `2038522517` GOTY localized). Both GOG offline installers ship the **same** `Oblivion.exe` (verified byte-for-byte after innoextract); only the shipped DLC/language set differs, so both reuse `symbols/oblivion-gog/`.
* **Standalone offline by default:** Oblivion has no Steam achievements, so it builds standalone offline by default. Pass `--with-steam` for the Steam Overlay (`Shift+Tab`) and playtime tracking, or `--steam-cloud` to also configure native Steam Cloud via Steam Play (automatically enables `--with-steam`; requires **[NotProton](https://github.com/NotProtonNot/NotProton)** or **[Bridgeplay](https://github.com/raymondchins/Bridgeplay)**). GOG builds are always DRM-free/offline.
* **SteamStub quirk:** Oblivion's 2009 SteamDRMP leaves the code-section pointer at zero; stock Steamless 3.1.0.5 crashes at `SectionData[-1]`. `tools/steamless/OblivionUnpack.cs` drives the same Steamless variant 2.1 steps, pins the section to `.text`, and is compiled on demand with Mono. `quick-install.sh` handles this automatically (or with `--unpack-drm`), backs up `Oblivion.exe.og`, and verifies the unpacked hash before translation.
* **Launcher & High-FPS physics:** `macos/OptionsOblivion.m` mirrors `OblivionLauncher.exe` (5 quality presets, `Screen Effects`, `Distant Rendering`, Oblivion-specific `fDefaultFOV` presets — see [docs/PRESETS.md](docs/PRESETS.md)) alongside Render Scale, MetalFX/Bilinear, SMAA/FXAA, CAS sharpness, Frame Generation (LSFG 3.1 Perf/Quality + free Apple Frame Gen 2×/4×), and native Tick Fix + dynamic Havok `fMaxTime` Fix (ported from `ersh1/Oblivion-Display-Tweaks`).

---

## Obtaining the Windows Game Files on macOS

All output locations shown below are auto-detected by `quick-install.sh`.

### Option 1: Steam

> **Automatic SteamCMD download:** running `./quick-install.sh --download` (or running `./quick-install.sh` interactively when no local copy is found) lets you pick your game/AppID, installs `steamcmd` if needed, and downloads directly from Steam.
>
> **Steam AppIDs:**
> * **Fallout 3 GOTY:** `22370` (or `22300` for original 2008 release)
> * **Fallout: New Vegas:** `22380` (Global/Ultimate; or `22490` for regional PCR edition)
> * **Skyrim (32-bit LE):** `72850`
> * **Oblivion GOTY / Deluxe:** `22330` (both GOTY and GOTY Deluxe install through `22330`)

#### Method A — `steamcmd` (recommended)

```sh
brew install --cask steamcmd
# Fallout 3 GOTY
steamcmd +@sSteamCmdForcePlatformType windows +login <YOUR_STEAM_USERNAME> +app_update 22370 validate +quit
# Fallout: New Vegas
steamcmd +@sSteamCmdForcePlatformType windows +login <YOUR_STEAM_USERNAME> +app_update 22380 validate +quit
# The Elder Scrolls V: Skyrim (32-bit LE)
steamcmd +@sSteamCmdForcePlatformType windows +login <YOUR_STEAM_USERNAME> +app_update 72850 validate +quit
# The Elder Scrolls IV: Oblivion GOTY
steamcmd +@sSteamCmdForcePlatformType windows +login <YOUR_STEAM_USERNAME> +app_update 22330 validate +quit
```

*Downloads directly into `~/Library/Application Support/Steam/steamapps/common/<Game>/` (or `~/Steam/steamapps/common/<Game>/`), including owned DLCs. Pass `+force_install_dir "$HOME/Downloads/<Game>"` before `+login` to use a separate directory.*

#### Method B — `DepotDownloader`

```sh
brew tap steamre/tools
brew install depotdownloader
depotdownloader -app 22380 -os windows -username <YOUR_STEAM_USERNAME> -dir "$HOME/Downloads/Fallout New Vegas"
depotdownloader -app 72850 -os windows -username <YOUR_STEAM_USERNAME> -dir "$HOME/Downloads/Skyrim"
depotdownloader -app 22330 -os windows -username <YOUR_STEAM_USERNAME> -dir "$HOME/Downloads/Oblivion"
```

*If you omit `-dir`, `./depots/<appid>/<manifest>/` under `~/` or `~/Downloads/` is also auto-detected (`22370`, `22300`, `22380`, `22490`, `72850`, `22330`).*

#### Method C — Steam Client Console

1. Open Steam Console: `open "steam://open/console"`
2. Download the Windows base + DLC depots (`download_depot <APPID> <DEPOT_ID>`).
3. Merge the downloaded `depot_*` folders from `~/Library/Application Support/Steam/steamapps/content/app_<APPID>/` into a single folder so the game `.exe` and `Data/` sit together.

### Option 2: GOG (Fallout 3 GOTY, Fallout: New Vegas & Oblivion)

#### Method A — Automatic download via `gogdl` (easiest)

Run `./quick-install.sh --download` (or jump straight to GOG with `./quick-install.sh --download-gog`, or let interactive mode offer it when no local files are found):

* Downloads the standalone Apple Silicon **[heroic-gogdl](https://github.com/Heroic-Games-Launcher/heroic-gogdl)** binary (`v1.4.0`, verified by SHA-256 — no extra Homebrew packages and no `innoextract` extraction step needed).
* Opens the official GOG login page in your default browser (supporting 2FA/CAPTCHA naturally), asks you to paste the redirected `on_login_success?...` URL back into Terminal, and keeps the temporary OAuth session strictly inside a private temp directory deleted on exit (never touching Heroic or other apps).
* Downloads the unpacked Windows build + DLCs directly from GOG (`1454315831` for *Fallout 3 GOTY*, `1454587428` for *Fallout: New Vegas Ultimate Edition*, `1458058109` for *Oblivion GOTY Deluxe* (English, all DLC), or `2038522517` for *Oblivion GOTY* (localized)).

#### Method B — GOG Offline Installer (optional local backup)

Download the GOG offline backup installer files into `~/Downloads/`:
* **Fallout 3 GOTY:** `setup_fallout_3_1.7.0.3_(12034).exe` plus its `.bin` parts.
* **Fallout: New Vegas:** `setup_fallout_new_vegas_*.exe` plus its `.bin` parts.
* **Oblivion GOTY Deluxe:** `setup_the_elder_scrolls_iv_oblivion_goty_deluxe_*.exe` plus its `.bin` parts.
* **Oblivion GOTY:** `setup_the_elder_scrolls_iv_oblivion_goty_*.exe` plus its `.bin` parts.

Run `./quick-install.sh` (or pass the installer path explicitly, e.g. `./quick-install.sh ~/Downloads/setup_the_elder_scrolls_iv_oblivion_goty_deluxe_*.exe`). `innoextract` extracts only the playable files into a temporary directory, skipping the Windows redistributables. The Deluxe and GOTY installers share the same `Oblivion.exe` hash, so either one reuses `symbols/oblivion-gog/`.

---

## Quick Install

```sh
# Auto-detect Fallout 3, Fallout: New Vegas, Skyrim, and Oblivion across common paths
./quick-install.sh

# Download interactively from Steam or GOG and build immediately
./quick-install.sh --download

# Or jump straight to a specific store
./quick-install.sh --download-steam --game skyrim
./quick-install.sh --download-steam --game oblivion
./quick-install.sh --download-gog --game oblivion
./quick-install.sh --download-gog --game fnv

# Optional: download Lossless Scaling from Steam (AppID 993090) for LSFG 3.1 frame gen
./quick-install.sh --download-lossless

# Restrict auto-detection or --download to a single game
./quick-install.sh --game fallout3
./quick-install.sh --game fnv
./quick-install.sh --game skyrim
./quick-install.sh --game oblivion

# Or pass an explicit path (GOG setup_*.exe, game folder, executable, or .app bundle)
./quick-install.sh ~/Downloads/setup_fallout_3_*.exe
./quick-install.sh "/path/to/Skyrim"
./quick-install.sh "/path/to/Oblivion"

# Show all flags
./quick-install.sh --help
```

When multiple installations are found:

```text
Multiple game installations found:
  1) Fallout: New Vegas (Steam) — /Users/you/Library/Application Support/Steam/steamapps/common/Fallout New Vegas
  2) Fallout 3: Game of the Year Edition (GOG installer) — /Users/you/Downloads/setup_fallout_3_1.7.0.3_(12034).exe
  3) The Elder Scrolls V: Skyrim (32-bit LE) (Steam) — /Users/you/Library/Application Support/Steam/steamapps/common/Skyrim
  4) The Elder Scrolls IV: Oblivion (GOTY) (Steam) — /Users/you/Library/Application Support/Steam/steamapps/common/Oblivion
  5) The Elder Scrolls IV: Oblivion (GOTY Deluxe) (GOG installer) — /Users/you/Downloads/setup_the_elder_scrolls_iv_oblivion_goty_deluxe_*.exe
  Select the game to build [1-5]:
```

Additional flags:

```sh
# Download in another language (e.g. French, German, Spanish, Italian, Polish, Czech, Russian, Japanese)
./quick-install.sh --download-gog --game fnv --lang fr
./quick-install.sh --download-steam --game skyrim --lang de
./quick-install.sh --download-steam --game oblivion --lang es

# FNV or Skyrim — opt out of Steam launcher, Overlay & libsteam_api.dylib
./quick-install.sh --no-steam

# Fallout 3 or Oblivion — opt into Steam launcher & Overlay (standalone offline by default)
./quick-install.sh --with-steam

# Opt into Steam Play & Steam Cloud (all 4 Steam games; requires NotProton or Bridgeplay)
# Auto-creates stub appmanifest_<appid>.acf and enables --with-steam for Fallout 3 / Oblivion
./quick-install.sh --steam-cloud --game skyrim

# Non-interactive DRM strip (Fallout 3 / FNV / Oblivion), wrap output in .dmg, or keep build cache
./quick-install.sh --unpack-drm --dmg
./quick-install.sh --keep-cache   # or FNV_KEEP_CACHE=1 / SKYRIM_KEEP_CACHE=1

# Renderer: mtld3d is downloaded and bundled by default (no Rust needed)
./quick-install.sh --mtld3d-dylib /path/to/libmtld3d.dylib   # use a locally built dylib
./quick-install.sh --no-mtld3d                               # legacy Metal backend only

# Force the fallback renderer at runtime, without rebuilding
FNV_RENDERER=legacy ~/Applications/"Fallout New Vegas.app"/Contents/MacOS/FalloutNewVegas
```

* **Steam Play & Native Steam Cloud (`--steam-cloud` / `tools/steam_play.py`):** opt-in for Steam builds of **Fallout 3 GOTY**, **Fallout: New Vegas**, **Skyrim**, and **Oblivion** (automatically enables `--with-steam` for Fallout 3 and Oblivion, with native Steam Auto-Cloud save sync on all four titles). Requires an external macOS Steam Play unlocker such as **[NotProton](https://github.com/NotProtonNot/NotProton)** or **[Bridgeplay](https://github.com/raymondchins/Bridgeplay)**. `quick-install.sh --steam-cloud` installs the `macbeth_proton` compatibility tool, registers the `.app`, and generates a stub `appmanifest_<appid>.acf` so Steam shows **Play** without re-downloading Windows game files. After restarting Steam, select **Properties → Compatibility → MacBeth (Native Apple Silicon)**, launch once from Steam, and run `python3 tools/steam_play.py link-saves <fallout3|fnv|skyrim|oblivion>` (use `unlink-saves <game>` to copy saves back locally before uninstalling from Steam, or `status` to inspect).
* **Download languages (`--lang <code|name>`):** defaults to `en`. Supported languages by game and store:
  * **Fallout 3 (Steam / GOG):** `en`, `fr`, `de`, `es`, `it`
  * **Fallout: New Vegas:** `en`, `fr`, `de`, `es`, `it` on Steam Global (`22380`); `en`, `pl`, `cs`, `ru` on Steam PCR (`22490`); all eight (`en`, `fr`, `de`, `es`, `it`, `pl`, `cs`, `ru`) on GOG (`1454587428`)
  * **Skyrim (Steam `72850`):** `en`, `fr`, `de`, `es`, `it`, `pl`, `cs`, `ru`, `ja`
  * **Oblivion:** Steam (`22330`) supports `en`, `fr`, `de`, `es`, `it`; GOG GOTY (`2038522517`) supports `en`, `fr`, `de`, `es`, `it`; GOG Deluxe (`1458058109`) is **English-only**.
  * If switching languages on an existing installation, remove the old `FALLOUT.INI` / `Skyrim.ini` / `Oblivion.ini` under `~/Library/Application Support/<Game>/UserDocuments/My Games/<Game>/` (keep `Saves/`) so the new localized default INI takes effect.

> **Note on disk usage & automatic cleanup:** to avoid duplicating 9–12 GB per title, `quick-install.sh` **moves** playable files into `<App>.app/Contents/Resources/GameData/`, **removes leftover Windows-only files** and Steam's matching `appmanifest_<appid>.acf` (`22370`, `22300`, `22380`, `22490`, `72850`, `22330`), and **deletes `~/Library/Caches/MacBeth`** upon success (unless `--keep-cache` / `FNV_KEEP_CACHE=1` / `SKYRIM_KEEP_CACHE=1`). Original GOG offline installers (`setup_*.exe` + `.bin`) and existing `.app` bundles are never deleted automatically.

---

## Launcher Options, Graphics, FOV & Environment Overrides

Holding `Option` on launch (or leaving "Skip launcher" unchecked) opens the native macOS Options dialog before starting the game. The runtime detects the **physical panel pixel size** (e.g. `2560×1600` on a MacBook Air M1) rather than macOS's scaled backing resolution to avoid wasted fillrate.

On MacBooks with a camera housing (notch), the app opts out of macOS's compatibility mode so native fullscreen stays full width without macOS letterboxing. Because macOS native fullscreen still confines the window below `safeAreaInsets.top`, the runtime adjusts the output height proportionally to the below-notch screen area for all games, eliminating left/right pillarbox bars at any display scaling (including scaled modes such as "More Space") while keeping the top housing strip black and clear of HUD elements like Skyrim's compass. If you prefer to fill the corners beside the notch edge-to-edge, you can opt in to **Borderless Fullscreen (Full Panel)** under Display Mode in the launcher (or set `FNV_BORDERLESS=1`) — note the macOS trade-off: macOS Game Mode and Mission Control Spaces only engage in native Fullscreen, and Skyrim's top-center compass may sit behind the camera housing. Set `FNV_NOTCH_SAFE=0` to disable the native-fullscreen height adjustment or `FNV_NOTCH_SIM_PX` to simulate a housing height on Macs without a notch.

### Fallout 3 & Fallout: New Vegas (`OptionsFallout.m`)

* **Quality Preset:** `Keep FalloutPrefs.ini`, `Low`, `Medium`, `High`, or `Ultra` (plus Texture Size, Anisotropy, Shadow Quality, Water Quality, Screen Effects: `Off`/`Bloom`/`HDR`/`HDR + Depth of Field`).
* **Upscaler / Anti-Aliasing / Render Scale / Sharpening / Enhanced Visuals / ReShade:** **`MetalFX Temporal`** (when `mtld3d` is active — upscales the 3D scene with subpixel jitter while keeping the HUD at native resolution and replacing post-AA/MSAA), `MetalFX Spatial`, or `Bilinear`; `Off`, `SMAA 1x`, `FXAA`, or **`MSAA 2x / 4x / 8x (Hardware)`** (`mtld3d`); `50–100 %` internal render scale; **Sharpness (CAS)** `Off`, `Light`, `Balanced`, or `Strong`; **Enhanced Visuals (Metal)** (`Off`, `Subtle`, `Enhanced (SE Style)`, or `Custom…` for pre-HUD GTAO, Tone Mapping, Bloom, God Rays, Contact Shadows, and Subtle DoF); **ReShade** profile-synced preset selector + `Manage…` button (`Shift+F2`/`Home` in-game overlay, `Shift+F10` toggle).
* **Frame Rate Limit & Native Tick Fix / High FPS Physics Fix:** `60 FPS (Default)`, `80 FPS (ProMotion)` (exact cadence on 120 Hz ProMotion panels, which step at 60/80/120 Hz), `90 FPS`, `120 FPS`, or `Unlocked`, backed by a built-in native Tick Fix (dynamically discovers `BSTimer::Update` and secondary `GetTickCount` timers to eliminate the 10 ms sleep cap above 60 FPS while keeping Havok `fMaxTime` synced; opt-out via `FNV_NO_TICKFIX=1`).
* **Frame Generation (2×/4×):**
  * **`Apple Frame Gen 2x (Performance)` / `Apple Frame Gen 4x (Performance)`** (built-in, macOS 26+): runs off-GPU on the **Apple Neural Engine** via VideoToolbox — recommended for base M1/M2 Macs so the GPU stays free for the game (falls back to Apple Vision 2× on older macOS; see [docs/APPLE-FRAME-GEN.md](docs/APPLE-FRAME-GEN.md)).
  * **`Apple Frame Gen 2x (Quality · GPU)`** (built-in, `mtld3d` + macOS 26+): runs **`MTLFXFrameInterpolator`** on the GPU using real scene depth, analytical `NiCamera` motion vectors (`scene_camera.c`), native HUD separation (`uiTextureComposited=YES`), and coupled `MTLFXTemporalScaler` + subpixel jitter when combined with MetalFX Temporal — best on higher-tier Apple Silicon GPUs (M1 Pro/Max, M2/M3/M4).
  * **`LSFG 3.1 2x (Perf)` / `LSFG 3.1 2x (Quality)`**: optional third-party mode using `libLSFGBridge.dylib` (`lsfg-metal`) and your own `Lossless.dll` from Steam (auto-detected from `~/Library/Application Support/MacBeth/LosslessScaling/Lossless.dll` via `./quick-install.sh --download-lossless`, or chosen with `DLL…`).
* **Field of View:** Presets `Original (75° / 55°)`, `Expanded (90° / 60°)`, `Wide (100° / 65°)`, `Custom`, or `Keep FALLOUT.INI`, synchronized with **World FOV** (`75°–105°`, `fDefaultWorldFOV`) and **1st-Person FOV** (`55°–75°`, `fDefault1stPersonFOV`).
* **Window / Mouse:** Display Mode (`Fullscreen`, opt-in `Borderless Fullscreen`, or `Windowed`), Vertical Sync, and Disable macOS mouse acceleration toggle (on by default).
* **NVSE mode (experimental, Fallout: New Vegas only)** is off by default. Enable it in the launcher or set `FNV_SCRIPT_EXT=1` (`0` to disable). The default build uses FNV-Mac-Extension for [supported mods and commands](#nvse-mod-support), including **Tale of Two Wastelands 3.4** and initial **ShowOff NVSE** support. Builds with `--legacy-script-ext` use the older, smaller `script_ext.c` command set.
* **Environment overrides:** `FNV_PRESET=keep|low|medium|high|ultra`, `FNV_RENDER_SCALE=50..100`, `FNV_UPSCALER=temporal|metalfx|bilinear`, `FNV_AA=off|smaa|fxaa|msaa2x|msaa4x|msaa8x`, `FNV_SHARPNESS=0..3`, `FNV_SCENE_GTAO=0..2`, `FNV_SCENE_TONEMAP=0..2`, `FNV_SCENE_BLOOM=0|1`, `FNV_SCENE_GODRAYS=0|1`, `FNV_SCENE_CONTACT_SHADOWS=0|1`, `FNV_SCENE_DOF=0|1`, `FNV_MAX_FPS=0|60|80|90|120`, `FNV_NO_TICKFIX=1`, `FNV_LSFG=0|1|2|3|4|5`, `FNV_APPLE_FG_ENGINE=auto|ane|metalfx|vision`, `FNV_RENDERER=mtld3d|legacy`, `FNV_MTLD3D_CACHE_DIR`, `FNV_RECORD=<file.mov>`, `FNV_RECORD_SIZE=WxH`, `LSFG_DLL`, `LSFG_BRIDGE_DYLIB`, `FNV_FOV=75..105`, `FNV_1ST_PERSON_FOV=55..75`, `FNV_MOUSE_ACCEL=0|1`, `FNV_SCRIPT_EXT=0|1`, `FNV_WINDOWED=1`, `FNV_BORDERLESS=1`, `FNV_NOVSYNC=1`, `FNV_OUTPUT_WIDTH`/`FNV_OUTPUT_HEIGHT`, `FNV_SKIP_LAUNCHER=1`, `FNV_STEAM_NO_OVERLAY=1`, `FNV_STEAM_DISABLE=1`, `FNV_USER_DIR`, `FNV_ROOT`.

### Skyrim (`OptionsSkyrim.m`)

* **Quality & Shadows:** `Keep SkyrimPrefs.ini`, `Low`, `Medium`, `High`, `Ultra`, plus Texture Quality, Anisotropy, Water Reflections, and Shadow Quality (`Keep`/`Low`/`Medium`/`High`/`Ultra`).
* **Upscaler / Anti-Aliasing / Render Scale / Sharpening / Enhanced Visuals / ReShade:** **`MetalFX Temporal`** (`mtld3d`, native-resolution HUD + integrated AA), `MetalFX Spatial`, or `Bilinear`; `Off`, `SMAA`, `FXAA`, or **`MSAA 2x / 4x / 8x (Hardware)`** (`mtld3d`); `50–100 %` render scale; **Sharpness (CAS)** `Off`, `Light`, `Balanced`, or `Strong` (`SKYRIM_SHARPNESS=0..3`); **Enhanced Visuals (Metal)** (`Off`, `Subtle`, `Enhanced (SE Style)`, or `Custom…` — pre-HUD GTAO, Warm SE-Style Tone Mapping, Bloom, real-sun God Rays & Contact Shadows, optional Subtle DoF); **ReShade** profile-synced preset selector + `Manage…` button.
* **Frame Rate Limit & Dynamic Havok Fix:** `60 FPS (Default)`, `80 FPS (ProMotion)`, `90 FPS`, `120 FPS`, or `Unlocked`, backed by a dynamic per-frame Havok physics fix (`fMaxTime` and `fMaxTimeComplex` adjusted automatically above 60 FPS).
* **Frame Generation (2×/4×):** `Off`, **`Apple Frame Gen 2x (Performance)`** (ANE off-GPU), **`Apple Frame Gen 2x (Quality · GPU)`** (`mtld3d`, `MTLFXFrameInterpolator` with real depth, `NiCamera` motion vectors, and native HUD separation), **`Apple Frame Gen 4x (Performance)`** (ANE off-GPU), and optional **`LSFG 3.1 2x (Perf)` / `LSFG 3.1 2x (Quality)`**.
* **Field of View:** Presets `Original (65° / 65°)`, `Expanded (85° / 80°)`, `Wide (95° / 85°)`, `Custom`, or `Keep Skyrim.ini`, synchronized with **World FOV** (`65°–105°`, `fDefaultWorldFOV` / `fDefaultFOV`) and **1st-Person FOV** (`65°–95°`, `fDefault1stPersonFOV`).
* **Window / Mouse:** Display Mode (`Fullscreen`, opt-in `Borderless Fullscreen`, or `Windowed`), Vertical Sync (`iPresentInterval`), and macOS mouse acceleration toggle (disabled by default).
* **Environment overrides:** `SKYRIM_RENDER_SCALE=50..100`, `SKYRIM_UPSCALER=temporal|metalfx|bilinear`, `SKYRIM_AA=off|smaa|fxaa|msaa2x|msaa4x|msaa8x`, `SKYRIM_SHARPNESS=0..3`, `FNV_SCENE_GTAO=0..2`, `FNV_SCENE_TONEMAP=0..2`, `FNV_SCENE_BLOOM=0|1`, `FNV_SCENE_GODRAYS=0|1`, `FNV_SCENE_CONTACT_SHADOWS=0|1`, `FNV_SCENE_DOF=0|1`, `SKYRIM_SHADOWS=keep|low|medium|high|ultra`, `SKYRIM_DEFAULT_HEAP_MB=256..1024` (`0` disables the Sheson ILS memory patch), `FNV_MAX_FPS=0|60|80|90|120`, `FNV_LSFG=0|1|2|3|4|5`, `FNV_APPLE_FG_ENGINE=auto|ane|metalfx|vision`, `FNV_RENDERER=mtld3d|legacy`, `FNV_RECORD=<file.mov>`, `LSFG_DLL`, `LSFG_BRIDGE_DYLIB`, `SKYRIM_FOV=65..105`, `SKYRIM_1ST_PERSON_FOV=65..95`, `SKYRIM_MOUSE_ACCEL=0|1`, `FNV_WINDOWED=1`, `FNV_BORDERLESS=1`, `FNV_NOVSYNC=1`, `SKYRIM_OUTPUT_WIDTH`/`SKYRIM_OUTPUT_HEIGHT` (or `FNV_OUTPUT_*`), `SKYRIM_SKIP_LAUNCHER=1`, `SKYRIM_STEAM_NO_OVERLAY=1`, `SKYRIM_STEAM_DISABLE=1`, `SKYRIM_USER_DIR`, `SKYRIM_ROOT`.

### Oblivion (`OptionsOblivion.m`)

* **Quality Presets & Detail:** mirrors `OblivionLauncher.exe` with 5 official presets (`Very Low`, `Low`, `Medium`, `High`, `Ultra High`, plus `Keep Oblivion.ini`), `Screen Effects` (`None`, `Bloom`, `HDR`), and `Distant Rendering` toggles (see [docs/PRESETS.md](docs/PRESETS.md)).
* **Upscaler / Anti-Aliasing / Render Scale / Sharpening / Enhanced Visuals / ReShade:** **`MetalFX Temporal`** (`mtld3d`, native-resolution HUD + integrated AA), `MetalFX Spatial`, or `Bilinear`; `Off`, `SMAA`, `FXAA`, or **`MSAA 2x / 4x / 8x (Hardware)`** (`mtld3d`, disabled when HDR is active — Oblivion's 2006 FP16 HDR render target is mutually exclusive with `iMultiSample`); `50–100 %` internal render scale; **Sharpness (CAS)** `Off`, `Light`, `Balanced`, or `Strong` (`FNV_SHARPNESS=0..3`); **Enhanced Visuals (Metal)** (`Off`, `Subtle`, `Enhanced (SE Style)`, or `Custom…` for pre-HUD GTAO, Tone Mapping, Bloom, God Rays, Contact Shadows, and Subtle DoF); **ReShade** profile-synced preset selector + `Manage…` button.
* **Frame Rate Limit & Native Tick Fix + Dynamic Havok Fix:** `60 FPS (Default)`, `80 FPS (ProMotion)`, `90 FPS`, `120 FPS`, or `Unlocked`, backed by a built-in native Tick Fix and dynamic per-frame Havok `fMaxTime` Fix (ported from `ersh1/Oblivion-Display-Tweaks`).
* **Frame Generation (2×/4×):** `Off`, **`Apple Frame Gen 2x (Performance)`** (ANE off-GPU), **`Apple Frame Gen 2x (Quality · GPU)`** (`mtld3d`, `MTLFXFrameInterpolator` with real depth, `NiCamera` motion vectors, and native HUD separation), **`Apple Frame Gen 4x (Performance)`** (ANE off-GPU), and optional **`LSFG 3.1 2x (Perf)` / `LSFG 3.1 2x (Quality)`**.
* **Field of View, Controller & Window / Mouse:** Oblivion-specific `fDefaultFOV` presets & slider, Display Mode (`Fullscreen`, opt-in `Borderless Fullscreen`, or `Windowed`), Vertical Sync, macOS mouse acceleration toggle, and native `GameController.framework` **analog controller support** (Xbox, PlayStation, Switch Pro, and MFi gamepads) with **true 360° analog left-stick movement** and progressive walk-to-run speed scaling (on foot and horseback), **smooth framerate-independent right-stick camera look** (respecting in-game sensitivity and Invert Y), plus DirectInput 8 D-pad POV and remappable buttons including triggers (`Joystick 7`/`8`; menus remain mouse/keyboard-driven just like the original 2006 PC release; set `FNV_OBLIVION_LEGACY_STICKS=1` to fall back to vanilla DirectInput sticks).
* **Environment overrides:** `FNV_RENDER_SCALE=50..100`, `FNV_UPSCALER=temporal|metalfx|bilinear`, `FNV_AA=off|smaa|fxaa|msaa2x|msaa4x|msaa8x`, `FNV_SHARPNESS=0..3`, `FNV_SCENE_GTAO=0..2`, `FNV_SCENE_TONEMAP=0..2`, `FNV_SCENE_BLOOM=0|1`, `FNV_SCENE_GODRAYS=0|1`, `FNV_SCENE_CONTACT_SHADOWS=0|1`, `FNV_SCENE_DOF=0|1`, `FNV_MAX_FPS=0|60|80|90|120`, `FNV_NO_TICKFIX=1`, `FNV_OBLIVION_LEGACY_STICKS=1`, `FNV_LSFG=0|1|2|3|4|5`, `FNV_APPLE_FG_ENGINE=auto|ane|metalfx|vision`, `FNV_RENDERER=mtld3d|legacy`, `FNV_RECORD=<file.mov>`, `LSFG_DLL`, `LSFG_BRIDGE_DYLIB`, `FNV_WINDOWED=1`, `FNV_BORDERLESS=1`, `FNV_NOVSYNC=1`, `FNV_OUTPUT_WIDTH`/`FNV_OUTPUT_HEIGHT`, `FNV_SKIP_LAUNCHER=1`, `FNV_STEAM_NO_OVERLAY=1`, `FNV_STEAM_DISABLE=1`, `FNV_USER_DIR`, `FNV_ROOT`.

---

## Built-in Native Mod Manager

Every launcher — **Fallout 3**, **Fallout: New Vegas**, **Skyrim** and **Oblivion** — has a **`Mods…`** button next to the graphics/input controls. It opens a native macOS mod manager: install archives, reorder mods and plugins, resolve conflicts, download from Nexus, and switch profiles, all without editing the game bundle by hand.

### Non-destructive VFS overlay

Mods are **not** unpacked into `Contents/Resources/GameData/Data/`. They live outside the bundle under `~/Library/Application Support/MacBeth/Mods/<Game>/`, and the host file shims (`upstream/recomp/host/shims_files.c`) present an ascending-priority overlay of `mods/<identifier>/` + `overwrite/` on top of the vanilla `Data/` tree at runtime.

* The signed `.app` keeps its original files, so `codesign --verify --deep --strict` still passes after installing mods.
* Nothing is duplicated: profiles share the same `mods/` folders and only store their own `modlist.json` / `plugins.txt`.
* Files the game writes into `Data/` at runtime (generated files and logs) are redirected **copy-on-write** into `overwrite/`, which is the highest-priority layer.

### Key features

* **Archive install:** `.zip`, `.7z`, `.rar`, and `.tar.*` through `/usr/bin/bsdtar`, with `7zz` / `7z` / `unar` as fallbacks for RAR5 and solid archives. The archive's `Data/` root is detected and unwrapped MO2-style, so packages that ship a nested `Data/` folder (or a bare `Data/`-relative tree) land correctly.
* **Guided FOMOD wizard (`FNVFomodInstaller`):** full `fomod/ModuleConfig.xml` (+ optional `info.xml`) support — every dependency type, condition flags, `conditionalFileInstalls`, all group types, and priority-ordered merges — rendered as a native wizard. Choices are recorded so a modlist can be replayed headlessly later.
* **Conflict detection:** the mod list marks rows with **`▲`** (overwrites files from lower-priority mods), **`▼`** (is overwritten), and **`◆`** (both). **View Conflicts…** lists the exact contested paths; **Browse & Hide Files…** browses a mod's files and renames a file to `<name>.mohidden` (MO2 convention) to hide it from the game's VFS.
* **Load order & LOOT:** `plugins.txt` with drag-and-drop reordering, `TES4`/`MAST` header validation (missing masters, wrong order) and **LOOT v0.26 Auto-Sort** — the official masterlist is downloaded and cached, parsed natively (groups, `after`/`req`/`inc`, message anchors, regex rules, tri-state conditions), then merged with a stable topological sort over the `TES4` master graph. Custom per-plugin rules are stored in `userlist.json` and outrank the masterlist; sorting works **fully offline** (TES4 dependencies + canonical DLC order) when no masterlist is cached.
* **Nexus Mods integration (`FNVNexusClient`):** the bundle declares `nxm://` in `CFBundleURLTypes`, so a **“Mod Manager Download”** click on Nexus opens MacBeth directly. Links are routed to the `.app` that owns the target game — a Skyrim `nxm://` click while playing Fallout: New Vegas hands off to `Skyrim.app` automatically. A Personal (or MO2) API key is validated and stored `0600` in `~/Library/Application Support/MacBeth/nexus.json`; the manager also checks installed mods for updates and can reinstall from the cached archive. A settings panel switches the system `nxm://` handler between the four apps or unregisters one via `lsregister -u`.
* **Profiles:** create, clone, rename and delete profiles that share one `mods/` tree, with optional per-profile **Save Games** and **INI** isolation (`FNV_SAVES_DIR` / `FNV_PROFILE_INI_DIR` redirection).
* **Modlists:** export/import a portable `.macbethlist.json` (schema v1) that records mods, enabled state, priorities, plugin order and FOMOD choices — archives are located by name or streamed SHA-256 from `~/Library/Application Support/MacBeth/Downloads/<Game>/`. The same menu can **inspect** a Wabbajack `.wabbajack` package or a Nexus `collection.json` and flag every entry that would need Windows-only native code on ARM64.
* **Productivity:** instant search filters for both lists, cosmetic category separators (priority-list rows that are never installed), and an *Overwrite* pull-down to open, clear it or turn its contents into a new mod.

### A note on `.dll` plugins

The manager flags archives containing Windows x86 DLLs with `⚠️ DLL`. MacBeth cannot load those DLLs on ARM64. Textures, meshes, BSAs, audio, INI files and `.esp`/`.esm` plugins can still be used, provided their dependencies are available. ReShade presets and `.fx` shaders use the built-in Metal compiler.

### NVSE mod support

In **Fallout: New Vegas**, enable **NVSE mode** to run scripts through [FNV-Mac-Extension](https://github.com/pedroh77/FNV-Mac-Extension/tree/macbeth) (FME). It implements commands from xNVSE, JIP LN NVSE and JohnnyGuitar NVSE, along with kNVSE animation overrides and commands. Compatibility depends on the commands each mod uses.

| Mod | Current coverage |
| --- | --- |
| Tale of Two Wastelands (TTW) 3.4 | Startup checks, plugin queries, archive priority for `.override` BSAs, faster dialogue lookup and the gene projector used for character creation in the birth scene. |
| ShowOff NVSE | Initial support for `GetActorHasBaseFlag`, used by TTW. Other ShowOff commands may be recognized by name only. |
| The Mod Configuration Menu (MCM) 1.5 | Menu paths and UI element ordering. |
| Project Nevada | Selected `pn_nvse` commands for explosions, form lists and condition penalties. |
| Just Assorted Mods (JAM) and Functional Post Game Ending (FPGE) | Selected JIP LN and JohnnyGuitar commands used by their scripts. |

**Installing TTW 3.4** — In the New Vegas launcher, open **Mods…** and install the `.mpi` package. The [MPI installer](https://github.com/pedroh77/MPI_Installer_Mac) wizard asks for your Fallout 3 and New Vegas installations. Choose the dedicated **TTW** profile for the official load order, isolated saves and a profile-specific `FalloutCustom.ini`. Enable **NVSE mode** before starting the game.

See [docs/MOD-MANAGER.md](docs/MOD-MANAGER.md) for the storage layout, VFS internals and verification suite.

---

## Notes on Cleanup

**None of the Homebrew packages or build tools are needed to play once the `.app` is built.** `libunicorn.a` is statically linked into the app binary, `.bik` cutscenes are already converted to `.mp4`, Ghidra only runs during translation, and Skyrim's FFmpeg xWMA decoders (`libavcodec`, `libswresample`, `libavutil` and dependencies) are bundled directly inside `Skyrim.app/Contents/Frameworks/`.

`quick-install.sh` cleans up leftover source files, `gogdl`, and `~/Library/Caches/MacBeth` automatically upon success (unless `--keep-cache` is passed), and intentionally does **not** uninstall global software from your Mac. At the end of a run, it prints the exact list of any Homebrew packages it installed together with a ready-to-copy `brew uninstall` command (and if `quick-install.sh` installed Homebrew itself during that run, it also prints the official Homebrew uninstall script command). Packages installed by an earlier run that failed are remembered, so a re-run still shows how to remove them.

The installer also resolves the JDK that Ghidra needs by itself, reading it from Ghidra's Homebrew dependencies (Homebrew installs it keg-only, where Ghidra's launcher cannot find it on its own). If you see Ghidra report `Unable to prompt user for JDK path, no TTY detected`, reinstall it (`brew reinstall ghidra`) or point the installer at a JDK explicitly:

```sh
export JAVA_HOME="$(brew --prefix openjdk@25)/libexec/openjdk.jdk/Contents/Home"
./quick-install.sh
```

To remove build-only tools later:

```sh
# Remove all build/download packages
for p in ghidra unicorn cmake ffmpeg mono innoextract depotdownloader steamcmd; do
  brew list "$p" &>/dev/null && brew uninstall "$p"
done && brew cleanup

# Optional: remove DepotDownloader tap
brew untap steamre/tools 2>/dev/null

# Optional: clear build cache (already removed unless --keep-cache was passed)
rm -rf ~/Library/Caches/MacBeth
```

If you only installed Apple Command Line Tools (`sudo rm -rf /Library/Developer/CommandLineTools`) or Homebrew ([official uninstall script](https://github.com/homebrew/install#uninstall-homebrew)) for this port, you can safely remove them as well once your `.app` bundles are built.

**Keep these files to continue playing:**
* `~/Applications/Fallout 3.app`, `~/Applications/Fallout New Vegas.app`, `~/Applications/Skyrim.app`, and/or `~/Applications/Oblivion.app`.
* `~/Library/Application Support/Fallout3/`, `~/Library/Application Support/FalloutNV/`, `~/Library/Application Support/Skyrim/`, and/or `~/Library/Application Support/Oblivion/` (saves, `.ini` settings, and `plugins.txt`).
* `~/Library/Application Support/MacBeth/` — installed mods and profiles (`Mods/<Game>/`), cached archives (`Downloads/<Game>/`), LOOT masterlist cache and `userlist.json` rules (`LOOT/<Game>/`), the Nexus API key (`nexus.json`), and the Lossless Scaling `Lossless.dll` (`LosslessScaling/`).

---

## Manual Build, Tests & Repository Layout

```sh
# Compile host-only check for any target (no game files required)
python3 tools/build.py host-check --game fnv        # native FNV-Mac-Extension (WITH_FME, default)
python3 tools/build.py host-check --game fnv --legacy-script-ext   # older script_ext.c shim
python3 tools/build.py host-check --game fallout3
python3 tools/build.py host-check --game skyrim
python3 tools/build.py host-check --game oblivion

# Build standalone Metal/input probe app
python3 tools/build.py probe --game fnv --out build/probe-fnv
python3 tools/build.py probe --game skyrim --out build/probe-skyrim

# Run native host/media/shim test suite
bash tests/run.sh
python3 tests/virtual_alloc_test.py
python3 tests/audio_shims_test.py
python3 tests/file_shims_case_test.py
python3 tests/movie_draw_test.py

# Exercise the 32-bit guest ↔ 64-bit mtld3d bridge (needs a built libmtld3d.dylib)
python3 tests/mtld3d_bridge_test.py --dylib /path/to/libmtld3d.dylib

# Native mod manager test suites (no game files or network required)
python3 tests/vfs_overlay_test.py      # file-shim VFS overlay, overwrite CoW, hidden files, profile redirects
python3 tests/fomod_parser_test.py     # FOMOD ModuleConfig/info parser, dependency graph, install plans
python3 tests/plugin_sorter_test.py    # TES4 header parsing, LOOT v0.26 masterlist, topological sort
python3 tests/nexus_client_test.py     # nxm:// parsing, API key store, JSON parsers, nexus.json permissions
python3 tests/modlist_io_test.py       # .macbethlist.json schema, SHA-256 scan, Wabbajack/Collection inspector
python3 tests/vfs_resolve_test.py      # Data/-relative VFS helpers the script extension calls
python3 tests/fme_binary_classify_test.py  # x86 DLL vs FME-provided extender DLL vs Data/FME/Plugins/*.dylib

# Script extension (does not apply to Fallout 3 / Oblivion / Skyrim)
python3 tests/fme_shim_test.py         # MacBeth <-> FNV-Mac-Extension bridge: register file, x87 pop, host fns
python3 tests/fme_compat_bridge_test.py  # in-process plugin compatibility scans (all four verdicts) + last-run
python3 tests/input_tap_buffered_test.py  # script taps seen by GetDeviceState and the buffered queue
python3 tests/script_ext_patch_test.py    # ScriptCommands relocation patching (legacy and FME profiles)
python3 tests/emit_hooks_test.py          # hooks.txt expansion in tools/translate/emit.py
```

The mtld3d dylib itself is built by the [`Build mtld3d Native Dylib`](.github/workflows/build-mtld3d.yml) workflow (arm64 runner, Rust stable): it clones `pedroh77/mtld3d` (`feat/macbeth-v0.19.0`, upstream `v0.19.0` + the MacBeth patch series) at the pinned commit, builds with `MACOSX_DEPLOYMENT_TARGET=14.0`, verifies the exported C symbols (`Direct3DCreate9`, `Direct3DCreate9Ex`, `mtld3d_set_present_hook`, `mtld3d_set_scene_color_capture_enabled`, `mtld3d_get_present_scene_color`) and the `minos 14.0` load command, and attaches `libmtld3d-macos-arm64.dylib` plus its `.sha256` to a GitHub release.

### Repository layout

* `quick-install.sh` — Interactive & CLI builder/packager for all four games (`--game fnv|fallout3|skyrim|oblivion`), including the mtld3d dylib download/verification and `--no-mtld3d` / `--mtld3d-dylib` overrides.
* `macos/` — AppKit/Metal window & input host (`FNVApp.m`), modular Options launchers (`FNVOptions.h`, `OptionsFallout.m`, `OptionsSkyrim.m`, `OptionsOblivion.m`), the shared present/post-process hook (`FNVPostProcess.h`, `FNVPostProcess.m`: SMAA/FXAA, MetalFX Spatial/Temporal, **CAS**, LSFG 3.1, hardware recording), **native Metal ReShade** (`FNVReShade.{h,m}`, `FNVReShadeBridge.h`), 2×/4× Frame Generation (`FNVLSFG.h`, `FNVLSFG.m`, and the native engines in `FNVAppleFG.h`, `FNVAppleFG.m` — ANE Performance + MetalFX Quality · GPU), native audio/XAudio2 mixers (`FNVAudioMixer.c`, `FNVXAudioMixer.c`), AVFoundation video (`FNVNativeVideo.m`), `GameController` gamepad bridge (`FNVPad.c`), Steam Overlay launcher (`FNVSteamLauncher.c`), the **native mod manager** (`FNVModManager.{h,m}`, `FNVFomodInstaller.{h,m}`, `FNVPluginSorter.{h,m}`, `FNVNexusClient.{h,m}`, `FNVModlistIO.{h,m}`), and app icons (`Assets/`).
* `upstream/fme/` — [MacBeth’s FNV-Mac-Extension submodule](https://github.com/pedroh77/FNV-Mac-Extension/tree/macbeth) provides the [New Vegas script extension](#nvse-mod-support), including TTW 3.4 and initial ShowOff support, a script compiler, co-saves and an API for native arm64 plugins in `Data/FME/Plugins/`.
* `upstream/recomp/` — Static recompiler runtime (`rt_dispatch.c`, `rt_tickfix.h`), **the mtld3d bridge (`host/d3d9_mtld3d.c`) and 3D camera extractor (`host/scene_camera.{c,h}` for FO3/FNV/Oblivion/Skyrim) plus the legacy D3D9 → Metal renderer & SM 1–3 translator (`host/d3d9.c`, `host/d3d9_metal.m`, `host/d3dx9.c`, `host/sm2msl.c`)**, Win32/COM/DirectSound/XAudio2/GFWL/Steam/Winsock shims (`host/shims_*.c`, `host/dsound.c`, `host/xaudio2.c`), the script extension's isolated runtime view (`host/fme_shim/`, `host/fme_macbeth_shim.{h,c}`), and Unicorn fallback (`host/fallback.c`).
* `patches/mtld3d/` — Pinned patch series applied on top of `athei/mtld3d` PR #1276 (shader-cache relocation, macOS 14 `setMathMode:` guard, optional C present hook) plus the rebuild recipe.
* `tools/` — Apple Clang bundle builder & icon/codec helpers (`build.py`, `app_icon.py`, `build_codecs.py`, `game_inputs.py`), opt-in Steam Play / Steam Cloud manager (`steam_play.py`), P-code → C translator (`tools/translate/emit.py`), Ghidra scripts (`tools/ghidra/*.java`), the Oblivion SteamStub helper (`tools/steamless/OblivionUnpack.cs`), and profiling harness (`tools/bench/`).
* `symbols/` — Precomputed function & jump-table symbol maps (`fallout3/`, `fallout3-steam/`, `fnv/`, `fnv-steam/`, `skyrim/`, `oblivion-steam/`, `oblivion-gog/`).
* `tests/` — Native host, media, allocator, case-folding, video, and mtld3d bridge unit tests, plus the five mod manager suites (`vfs_overlay_test.py`, `fomod_parser_test.py`, `plugin_sorter_test.py`, `nexus_client_test.py`, `modlist_io_test.py`).
* `docs/` — Game Mode icon-cache notes ([GAME-MODE-ICONS.md](docs/GAME-MODE-ICONS.md)), the native frame-generation pipeline ([APPLE-FRAME-GEN.md](docs/APPLE-FRAME-GEN.md)), the native mod manager ([MOD-MANAGER.md](docs/MOD-MANAGER.md)), the mtld3d bring-up handoff ([HANDOFF-MTLD3D-BACKEND-2026-11-29.md](docs/HANDOFF-MTLD3D-BACKEND-2026-11-29.md)), build/performance docs, and porting session logs.

---

## Credits

* **[mtld3d](https://github.com/athei/mtld3d)** (by **[athei](https://github.com/athei)**, native macOS library build from PR [#1276](https://github.com/athei/mtld3d/pull/1276) by **kanapitsas**) — the **Direct3D 9 → Metal backend that replaced our own renderer** as the default: D3D9/D3D9Ex device and format coverage, SM 1–3 + fixed-function translation, disk shader cache, and hardware MSAA 2×/4×/8×. Bundled as a prebuilt `libmtld3d.dylib` built from the pinned commit + patch series in `patches/mtld3d/` (Zlib license).
* **[FNV-Mac-Extension](https://github.com/bmbowdish/FNV-Mac-Extension)** by **bmbowdish** (GPL-3.0-or-later) provides the native New Vegas script extender. MacBeth’s [fork](https://github.com/pedroh77/FNV-Mac-Extension/tree/macbeth) adds [mod compatibility improvements](#nvse-mod-support), including TTW 3.4 and initial ShowOff NVSE support.
* **[Fallout-NV-MacOS](https://github.com/thetheoryofR/Fallout-NV-MacOS)** (by **thetheoryofR**) — Original x86→C/ARM64 static recompiler, legacy D3D9→Metal renderer, Win32/COM host, and Unicorn fallback (MIT license in `upstream/LICENSE`).
* **[FNV-iOS-Shim](https://github.com/arjuk95-dot/FNV-iOS-Shim)** (by **arjuk95-dot**) — Native audio mixer (`AVAudioEngine`), Ogg/Vorbis bridge, `AVFoundation` video, DirectShow pull-source, and heap/texture/sync fixes.
* **[macIV](https://github.com/tanmayisdumb/macIV)** — App bundle packaging and `quick-install.sh` UX inspiration.

---

## License

This repository is licensed under the **GNU General Public License v3.0** (see [LICENSE](LICENSE)). Original upstream recompiler/host files under `upstream/` retain their MIT license (see [upstream/LICENSE](upstream/LICENSE)). The bundled **mtld3d** dylib is built from [athei/mtld3d](https://github.com/athei/mtld3d) and remains under its **Zlib** license; its source, the exact commit and the local patch series are in `patches/mtld3d/`.
