"""Exercise the optimized mtld3d bridge hot path without the real libmtld3d.dylib.

A mock libmtld3d.dylib is compiled into a temporary directory; it only has to satisfy the bridge's
dlopen/dlsym and forwards Direct3DCreate9 to mock objects built by the test binary. That lets
tests/mtld3d_fastpath_test.c drive d3d9_mtld3d.c end-to-end through guest memory: lock-free
unwrap_host(), the O(1) host->slot hash table + slot freelist, the straight-line
IDirect3DDevice9 handlers, and the dynamic-buffer / inline-lock Lock staging paths.
"""
import os
import subprocess
import tempfile
from pathlib import Path

from native_test_toolchain import COMPILER, PLATFORM_FLAGS, LIBRARIES

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / "upstream/recomp/host"

# Mock libmtld3d.dylib. The host objects themselves live in the test binary (they need its mock
# factories), so the export resolves macbeth_mock_create9() out of the main executable. That keeps
# the dylib a pure dlopen/dlsym target, exactly like the real libmtld3d.dylib from the bridge's
# point of view.
MOCK_SOURCE = r"""
#include <dlfcn.h>
#include <stddef.h>
#include <stdint.h>

typedef void *(*Create9Fn)(uint32_t);
typedef int32_t (*Create9ExFn)(uint32_t, void **);
typedef void *(*ReserveFn)(void *, size_t, size_t);
typedef int32_t (*SetLockMemFn)(ReserveFn, void *);

void *Direct3DCreate9(uint32_t sdk_version) {
    Create9Fn fn = (Create9Fn)dlsym(RTLD_DEFAULT, "macbeth_mock_create9");
    return fn ? fn(sdk_version) : (void *)0;
}

int32_t Direct3DCreate9Ex(uint32_t sdk_version, void **out) {
    Create9ExFn fn = (Create9ExFn)dlsym(RTLD_DEFAULT, "macbeth_mock_create9_ex");
    return fn ? fn(sdk_version, out) : -1;
}

int32_t mtld3d_set_lock_memory_source(ReserveFn reserve, void *user) {
    SetLockMemFn fn = (SetLockMemFn)dlsym(RTLD_DEFAULT, "macbeth_mock_set_lock_memory_source");
    return fn ? fn(reserve, user) : 0;
}
"""

SOURCES = [
    ROOT / "tests/mtld3d_fastpath_test.c",
    HOST / "d3d9_mtld3d.c",
    HOST / "com.c",
    HOST / "gheap.c",
]


def build(work: Path) -> tuple[Path, Path]:
    dylib = work / "libmtld3d.dylib"
    dylib_src = work / "mock_libmtld3d.c"
    dylib_src.write_text(MOCK_SOURCE)
    subprocess.run([*COMPILER, *PLATFORM_FLAGS, "-O1", "-dynamiclib", str(dylib_src), "-o", str(dylib)],
                   check=True)

    binary = work / "mtld3d-fastpath-test"
    subprocess.run(
        [*COMPILER, *PLATFORM_FLAGS, "-O1", "-Wall", "-Wextra",
         f'-DMOCK_DYLIB_PATH="{dylib}"', f'-DMOCK_WORK_DIR="{work}"',
         "-I", str(ROOT / "macos"), "-I", str(HOST), "-I", str(ROOT / "upstream/recomp"),
         *[str(s) for s in SOURCES],
         # The mock dylib resolves these out of the executable with dlsym(RTLD_DEFAULT, ...).
         "-Wl,-exported_symbol,_macbeth_mock_create9",
         "-Wl,-exported_symbol,_macbeth_mock_create9_ex",
         "-Wl,-exported_symbol,_macbeth_mock_set_lock_memory_source",
         *LIBRARIES, "-o", str(binary)],
        check=True,
    )
    return dylib, binary


with tempfile.TemporaryDirectory(prefix="fnv-mtld3d-fastpath-") as temp:
    work = Path(temp)
    dylib, binary = build(work)
    for zc_mode in ("1", "0"):
        env = dict(os.environ)
        env["FNV_MTLD3D_DYLIB"] = str(dylib)
        env["FNV_MTLD3D_CACHE_DIR"] = str(work / "cache")
        env["FNV_MTLD3D_LOG_DIR"] = str(work / "logs")
        env["FNV_MTLD3D_ZERO_COPY"] = zc_mode
        env.pop("FNV_RENDERER", None)
        result = subprocess.run([str(binary)], cwd=work, env=env, timeout=180,
                                capture_output=True, text=True)
        print(f"--- FNV_MTLD3D_ZERO_COPY={zc_mode} ---", flush=True)
        print(result.stdout + result.stderr, flush=True)
        assert result.returncode == 0, f"mtld3d fast path test failed (zc={zc_mode}, exit {result.returncode})"
        assert "all fast-path checks passed" in result.stdout, f"missing success line (zc={zc_mode})"
