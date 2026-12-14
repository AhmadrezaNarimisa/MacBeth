"""Phase 3: the in-process FME compatibility bridge (upstream/recomp/host/fme_macbeth_shim.c).

Builds tests/fme_compat_bridge_test.c twice:

* a WITH_FME build linked against the real upstream/fme sources - including fme_compat.c itself, the
  command registry (nvse_cmds.inc, plugin_names.txt -> plugin_names.inc) and fme_jip.c's table - so
  the verdicts come from FME's actual scanner, not a stand-in;
* a non-FME build (-UWITH_FME) where the bridge must report itself unavailable.

Both link against fme_macbeth_shim.c exactly as tools/build.py compiles it. Synthetic TES4 plugins and
a synthetic fme_missing.tsv are written to a scratch directory; nothing needs game files.
"""
import subprocess
import tempfile
from pathlib import Path

from native_test_toolchain import COMPILER, PLATFORM_FLAGS, LIBRARIES

root = Path(__file__).resolve().parents[1]
recomp = root / 'upstream/recomp'
host = recomp / 'host'
fme = root / 'upstream/fme'
macos = root / 'macos'

# All 19 upstream/fme translation units, in the build fragment's (fme.mk) order - the same set
# tools/build.py compiles. fme_compat.c is the scanner under test; the rest supply the command
# registry it walks (fme_nvse*.c's NVSE tables, fme_jip.c's JIP/JohnnyGuitar table) and the handful of
# cross-TU entry points those files call. Linking the real set is what makes the verdicts real.
FME_SOURCES = [
    'fme.c',
    'fme_nvse.c',
    'fme_nvse_forms.c',
    'fme_nvse_game.c',
    'fme_nvse_math.c',
    'fme_nvse_script.c',
    'fme_nvse_refs.c',
    'fme_nvse_input.c',
    'fme_nvse_strings.c',
    'fme_nvse_ui.c',
    'fme_nvse_arrays.c',
    'fme_nvse_controls.c',
    'fme_script.c',
    'fme_compat.c',
    'fme_expr.c',
    'fme_compile.c',
    'fme_jip.c',
    'fme_knvse.c',
    'fme_cosave.c',
]


def write_plugin_names_inc(dest, plugin_names):
    """upstream/fme/plugin_names.txt -> plugin_names.inc (a C string), as tools/build.py does."""
    lines = plugin_names.read_text().splitlines()
    body = ''.join('"%s\\n"\n' % line.replace('\\', '\\\\').replace('"', '\\"') for line in lines)
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(body)
    return dest


def run(cmd, **kwargs):
    return subprocess.run(cmd, check=True, **kwargs)


def build_fme_objects(work):
    """Compiles upstream/fme/ with the extension's own runtime view (rt32.h, cpu32.h)."""
    fme_inc = work / 'fme_include'
    write_plugin_names_inc(fme_inc / 'plugin_names.inc', fme / 'plugin_names.txt')
    objects = []
    for name in FME_SOURCES:
        obj = work / (Path(name).stem + '.o')
        run([
            *COMPILER,
            *PLATFORM_FLAGS,
            '-std=gnu11',
            '-O1',
            '-Wno-pointer-bool-conversion',   # upstream/fme/fme_jip.c checks an array's address
            '-DWITH_FME',
            '-DMACBETH_HOST',
            '-I', str(host / 'fme_shim'),
            '-I', str(fme),
            '-I', str(fme_inc),
            '-c', str(fme / name),
            '-o', str(obj),
        ])
        objects.append(obj)
    return objects


def build_and_run(work, name, defines, extra_sources, fixture):
    binary = work / name
    run([
        *COMPILER,
        *PLATFORM_FLAGS,
        '-std=gnu11',
        '-O1',
        '-Wall',
        '-Wextra',
        '-Werror',
        '-I', str(macos),
        '-I', str(recomp),
        '-I', str(host),
        *defines,
        # fme_compat.h is included by the test only for its layout assertions.
        '-I', str(fme),
        str(root / 'tests/fme_compat_bridge_test.c'),
        str(host / 'fme_macbeth_shim.c'),
        *extra_sources,
        '-lz',   # fme_compat.c unpacks compressed plugin records
        *LIBRARIES,
        '-o', str(binary),
    ])
    result = subprocess.run([str(binary), str(fixture)], text=True, capture_output=True)
    print(result.stdout.strip())
    if result.returncode:
        if result.stderr.strip():
            print(result.stderr.strip(), flush=True)
        raise SystemExit(f'{name} failed (exit {result.returncode})')


def main():
    with tempfile.TemporaryDirectory(prefix='fnv-fme-compat-') as temp:
        work = Path(temp)
        fixture = work / 'fixture'
        fixture.mkdir()

        fme_objects = build_fme_objects(work)
        print(f'built {len(fme_objects)} upstream/fme objects')

        print('--- WITH_FME ---')
        build_and_run(work, 'fme-compat-test', ['-DWITH_FME'], fme_objects, fixture)

        print('--- no WITH_FME (Fallout 3 / Oblivion / Skyrim / --legacy-script-ext) ---')
        build_and_run(work, 'fme-compat-test-nofme', ['-UWITH_FME'], [], fixture)


if __name__ == '__main__':
    main()