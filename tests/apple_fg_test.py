"""Exercise the native Apple frame-generation pipeline with synthetic frames.

Runs the engine once per backend (MetalFX and Neural Engine), with a static picture (which must come
back unchanged from the captures) and with motion, then repeats the static case with the stability
blend off to cover the plain copy path.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]

with tempfile.TemporaryDirectory(prefix='fnv-apple-fg-') as temp:
    work = Path(temp)
    binary = work / 'apple-fg-test'
    common = ['xcrun', 'clang', '-O1', '-fobjc-arc', '-I', str(root / 'macos')]
    sources = [root / 'tests/apple_fg_test.m', root / 'macos/FNVAppleFG.m']
    objects = []
    for index, source in enumerate(sources):
        obj = work / f'{index}.o'
        subprocess.run([*common, '-c', str(source), '-o', str(obj)], check=True)
        objects.append(str(obj))
    frameworks = ['Foundation', 'Metal', 'MetalFX', 'QuartzCore', 'VideoToolbox', 'CoreVideo',
                  'CoreMedia', 'IOSurface']
    subprocess.run(['xcrun', 'clang', *objects,
                    *[arg for name in frameworks for arg in ['-framework', name]], '-o', str(binary)],
                   check=True)

    def run(name, args, extra_env, executable=None):
        env = dict(os.environ)
        env.update(extra_env)
        cmd = [str(executable or binary), *(args if isinstance(args, (list, tuple)) else [args])]
        result = subprocess.run(cmd, cwd=work, env=env, timeout=240,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        print(f'--- {name} ---')
        print(result.stdout.strip())
        for line in result.stderr.splitlines():
            if line.startswith('quality:') or line.startswith('[apple-fg] engine') or 'scene cut' in line:
                print(line)
        if result.returncode == 77:
            print('SKIP: host cannot run native frame generation')
            return False
        if result.returncode != 0:
            print(result.stderr[-6000:])
        result.check_returncode()
        return True

    ran = False
    for backend in ('metalfx', 'ane'):
        env = {'FNV_APPLE_FG_ENGINE': backend, 'FNV_APPLE_FG_DEBUG': '1'}
        ran = run(f'{backend} static', 'static', env) or ran
        ran = run(f'{backend} quality', 'quality', env) or ran
        ran = run(f'{backend} resize', 'resize', env) or ran
    ran = run('blend-off static', 'static',
              {'FNV_APPLE_FG_ENGINE': 'metalfx', 'FNV_APPLE_FG_BLEND': '0'}) or ran

    # The present hook itself: phase 0 -> phase 1 through macos/FNVPostProcess.m.
    hook = work / 'apple-fg-hook-test'
    hook_objects = []
    hook_sources = [root / 'tests/apple_fg_present_hook_test.m', root / 'macos/FNVPostProcess.m',
                    root / 'macos/FNVLSFG.m', root / 'macos/FNVAppleFG.m', root / 'macos/FNVDisplay.c']
    for index, source in enumerate(hook_sources):
        obj = work / f'hook{index}.o'
        language = ['-fobjc-arc'] if source.suffix == '.m' else []
        subprocess.run([*common, *language, '-c', str(source), '-o', str(obj)], check=True)
        hook_objects.append(str(obj))
    subprocess.run(['xcrun', 'clang', *hook_objects,
                    *[arg for name in frameworks + ['AppKit', 'AVFoundation', 'Vision'] for arg in ['-framework', name]],
                    '-o', str(hook)], check=True)
    for backend in ('metalfx', 'ane'):
        ran = run(f'hook {backend} 2x', ['90', '3'],
                  {'FNV_APPLE_FG_ENGINE': backend, 'FNV_APPLE_FG_DEBUG': '1'}, hook) or ran
    ran = run('hook ane 4x', ['60', '4'],
              {'FNV_APPLE_FG_ENGINE': 'ane', 'FNV_APPLE_FG_DEBUG': '1'}, hook) or ran
    if not ran:
        print('SKIP: native frame generation unavailable; nothing exercised.')
