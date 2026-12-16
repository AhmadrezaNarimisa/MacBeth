#!/usr/bin/env python3
"""Build and run the native ReShade Metal runtime test (Stage R1B).

Compiles macos/FNVReShade.m together with tests/reshade_runtime_test.m and runs
it against the live Apple Silicon Metal GPU in a throwaway MACBETH_RESHADE_ROOT
directory, with FNV_RESHADE_DYLIB pointing at the prebuilt ReShade FX compiler.

Usage:
    python3 tests/reshade_runtime_test.py
    python3 tests/reshade_runtime_test.py --dylib /path/to/libmacbeth_reshade.dylib
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# build_reshade.sh's output first, then the legacy fnv-macos cache (tools/build.py's order).
DYLIB_CANDIDATES = (
    Path.home() / "Library/Caches/MacBeth/reshade/libmacbeth_reshade.dylib",
    Path.home() / "Library/Caches/fnv-macos/reshade/libmacbeth_reshade.dylib",
)
DEFAULT_DYLIB = next((p for p in DYLIB_CANDIDATES if p.is_file()), DYLIB_CANDIDATES[0])
RUNTIME = ROOT / "macos/FNVReShade.m"
TEST_SOURCE = ROOT / "tests/reshade_runtime_test.m"
HEADER_DIR = ROOT / "macos"

CFLAGS = [
    "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
    "-O1",
    "-I", str(HEADER_DIR),
    "-framework", "Metal",
    "-framework", "Foundation",
    "-framework", "ImageIO",
    "-framework", "CoreGraphics",
]

# Exit code the Objective-C binary uses to signal "no Metal device on this host".
SKIP_EXIT_CODE = 77


def fail(message: str) -> "NoReturn":  # type: ignore[name-defined]
    print(f"error: {message}", file=sys.stderr)
    raise SystemExit(1)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--dylib",
        type=Path,
        default=DEFAULT_DYLIB,
        help=f"path to libmacbeth_reshade.dylib (default: {DEFAULT_DYLIB})",
    )
    parser.add_argument(
        "--keep-binary",
        action="store_true",
        help="keep the compiled test binary and its ReShade root directory",
    )
    args = parser.parse_args()

    dylib = args.dylib.expanduser().resolve()
    if not dylib.is_file():
        fail(f"{dylib} not found.\nBuild it first with: bash tools/reshade/build_reshade.sh")
    for source in (RUNTIME, TEST_SOURCE):
        if not source.is_file():
            fail(f"{source} not found")
    if shutil.which("clang") is None:
        fail("clang not found in PATH (install the Xcode Command Line Tools)")

    print(f"runtime: {RUNTIME}", flush=True)
    print(f"test:    {TEST_SOURCE}", flush=True)
    print(f"dylib:   {dylib}", flush=True)

    work = Path(tempfile.mkdtemp(prefix="fnv-reshade-runtime-test-"))
    binary = work / "reshade_runtime_test"
    reshade_root = work / "ReShadeRoot"
    environment = dict(os.environ)
    environment["MACBETH_RESHADE_ROOT"] = str(reshade_root)
    environment["FNV_RESHADE_DYLIB"] = str(dylib)

    try:
        build = subprocess.run(
            [
                *CFLAGS,
                str(RUNTIME),
                str(TEST_SOURCE),
                str(dylib),
                "-Wl,-rpath," + str(dylib.parent),
                "-o",
                str(binary),
            ],
            cwd=ROOT,
        )
        if build.returncode != 0:
            return build.returncode

        result = subprocess.run(
            [str(binary)],
            cwd=work,
            env=environment,
            timeout=600,
        )
        if result.returncode == SKIP_EXIT_CODE:
            print("SKIP: no Metal device on this host; the runtime was not exercised on a GPU.")
            return 0
        if result.returncode != 0:
            print(f"error: ReShade runtime test failed (exit {result.returncode})", file=sys.stderr)
            return result.returncode

        print("OK: all native ReShade Metal runtime checks passed")
        return 0
    finally:
        if args.keep_binary:
            print(f"kept test binary: {binary}")
            print(f"kept ReShade root: {reshade_root}")
        else:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
