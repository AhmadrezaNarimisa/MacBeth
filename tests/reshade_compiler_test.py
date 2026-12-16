#!/usr/bin/env python3
"""Build and run the native ReShade FX compiler regression test.

Verifies that libmacbeth_reshade.dylib exists, compiles tests/reshade_compiler_test.m
with clang and runs it. The Objective-C test compiles four synthetic ReShade FX
effects through the C ABI bridge and instantiates every generated MSL entry point
on the live Metal device.

Usage:
    python3 tests/reshade_compiler_test.py
    python3 tests/reshade_compiler_test.py --dylib /path/to/libmacbeth_reshade.dylib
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
TEST_SOURCE = ROOT / "tests/reshade_compiler_test.m"
HEADER_DIR = ROOT / "macos"

CFLAGS = [
    "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
    "-O1", "-std=c11",
    "-I", str(HEADER_DIR),
    "-framework", "Metal",
    "-framework", "Foundation",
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
        help="keep the compiled test binary instead of using a temp directory",
    )
    args = parser.parse_args()

    dylib = args.dylib.expanduser().resolve()
    if not dylib.is_file():
        fail(
            f"{dylib} not found.\n"
            "Build it first with: bash tools/reshade/build_reshade.sh"
        )

    if not TEST_SOURCE.is_file():
        fail(f"{TEST_SOURCE} not found")
    if shutil.which("clang") is None:
        fail("clang not found in PATH (install the Xcode Command Line Tools)")

    print(f"dylib:  {dylib}", flush=True)
    print(f"source: {TEST_SOURCE}", flush=True)

    work = Path(tempfile.mkdtemp(prefix="fnv-reshade-compiler-test-"))
    binary = work / "reshade_compiler_test"
    try:
        build = subprocess.run(
            [
                *CFLAGS,
                # The dylib's install_name is @rpath/libmacbeth_reshade.dylib, so the
                # test binary needs an LC_RPATH pointing at the directory holding it.
                f"-Wl,-rpath,{dylib.parent}",
                str(TEST_SOURCE),
                str(dylib),
                "-o",
                str(binary),
            ],
            cwd=ROOT,
        )
        if build.returncode != 0:
            return build.returncode

        result = subprocess.run([str(binary), str(dylib)], cwd=work, timeout=300)
        if result.returncode == SKIP_EXIT_CODE:
            print("SKIP: no Metal device on this host; generated MSL was not validated on a GPU.")
            return 0
        if result.returncode != 0:
            print(f"error: reshade compiler test failed (exit {result.returncode})", file=sys.stderr)
            return result.returncode

        print("OK: all ReShade FX compiler checks passed")
        return 0
    finally:
        if args.keep_binary:
            print(f"kept test binary: {binary}")
        else:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
