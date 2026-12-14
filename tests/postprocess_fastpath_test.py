"""Post-process fast-path checks: redundant-pass elimination and the precise CPU frame pacer.

Builds the real present hook (macos/FNVPostProcess.m) against a headless CAMetalLayer and runs every
post-process chain through it, then measures a VSync Off + explicit FPS cap cadence.
"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
macos = root / 'macos'
host = root / 'upstream/recomp/host'

FRAMEWORKS = ['Foundation', 'Metal', 'MetalFX', 'QuartzCore', 'CoreGraphics', 'AVFoundation',
              'CoreVideo', 'CoreMedia', 'AppKit', 'Vision', 'VideoToolbox']

with tempfile.TemporaryDirectory(prefix='fnv-pp-fastpath-') as temp:
    work = Path(temp)
    binary = work / 'postprocess-fastpath-test'
    common = ['xcrun', 'clang', '-O1', '-I', str(macos), '-I', str(host)]
    sources = [root / 'tests/postprocess_fastpath_test.m',
               macos / 'FNVPostProcess.m',
               macos / 'FNVLSFG.m',
               macos / 'FNVDisplay.c']
    objects = []
    for index, source in enumerate(sources):
        obj = work / f'{index}.o'
        language = ['-fobjc-arc'] if source.suffix == '.m' else []
        subprocess.run([*common, *language, '-c', str(source), '-o', str(obj)], check=True)
        objects.append(str(obj))
    subprocess.run(['xcrun', 'clang', *objects,
                    *[arg for name in FRAMEWORKS for arg in ['-framework', name]], '-o', str(binary)],
                   check=True)

    result = subprocess.run([str(binary)], cwd=work, text=True, timeout=180,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    print(result.stdout.strip())
    if result.returncode == 77:
        print('SKIP: host has no Metal device; post-process fast-path GPU test skipped.')
        raise SystemExit(0)
    if result.returncode:
        if result.stderr.strip():
            print(result.stderr[-4000:], flush=True)
        raise SystemExit(f'post-process fast-path tests failed (exit {result.returncode})')
