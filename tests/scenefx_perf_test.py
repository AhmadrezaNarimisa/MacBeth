"""SceneFX GPU correctness + binary-archive + timing checks.

Builds macos/FNVSceneFX.m against a real Metal device and runs tests/scenefx_perf_test.m, which:
  * encodes every feature combination (GTAO Medium/High, Bloom, Tone Map 1/2, GodRays+SSCS,
    GTAO+SSCS with shared normals, DoF, All-Effects-On, Debug 1/2/3) on BGRA8Unorm and
    BGRA8Unorm_sRGB at MSAA 1x and 4x, asserting cb.error == nil and sane non-degenerate pixels;
  * proves the Issue #13 zero-work invariant (every toggle 0 -> the hook leaves the colour target
    byte-for-byte untouched);
  * resizes 4K -> 720p -> 1080p -> 4K without errors and without recompiling a shader;
  * creates, extends, reloads and read-only-fails-open the on-disk MTLBinaryArchive cache across
    fnv_scene_fx_reset();
  * reports real GPU timings (10 warmup + 20 timed frames) for 4K GTAO-High and 4K All-Effects-On.

The cache directory is isolated in a temp dir so a developer's real ~/Library/Caches entry is never
touched and the cold/warm archive paths are both exercised deterministically. The timing cases run
after archive_test() unsets FNV_SCENEFX_CACHE_DIR, so the binary also gets a scratch home through
CFFIXED_USER_HOME, which Foundation resolves ~ from (not HOME).
"""
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
host = root / 'upstream/recomp/host'

with tempfile.TemporaryDirectory(prefix='fnv-scenefx-perf-') as temp:
    work = Path(temp)
    binary = work / 'scenefx-perf-test'
    subprocess.run(
        [
            'xcrun', 'clang', '-O1', '-Wall', '-Wextra', '-fobjc-arc',
            '-I', str(root / 'macos'),
            '-I', str(host),
            str(root / 'tests/scenefx_perf_test.m'),
            str(root / 'macos/FNVSceneFX.m'),
            str(root / 'macos/FNVDisplay.c'),
            '-framework', 'Foundation',
            '-framework', 'Metal',
            '-lm',
            '-o', str(binary),
        ],
        check=True,
    )
    home = work / 'home'
    home.mkdir()
    env = dict(os.environ, CFFIXED_USER_HOME=str(home))
    result = subprocess.run([str(binary)], text=True, timeout=900, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    # The hook's own diagnostics are noise here; the test prints its own summary.
    for line in result.stdout.splitlines():
        if line.startswith('[scene-fx]'):
            continue
        print(line)
    if result.returncode == 77:
        print('SKIP: host has no Metal device; SceneFX GPU tests skipped.')
        raise SystemExit(0)
    if result.returncode:
        if result.stderr.strip():
            print(result.stderr[-6000:], flush=True)
        raise SystemExit(f'SceneFX GPU tests failed (exit {result.returncode})')
