"""Verify Fallout: New Vegas lock-order deadlock fixes (issue #21) and non-FNV isolation."""
from __future__ import annotations
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
COMMON_INC = [
    "-I", str(ROOT / "upstream/recomp/host"),
    "-I", str(ROOT / "upstream/recomp"),
]
SOURCES = [
    str(ROOT / "tests/fnv_deadlock_fix_test.c"),
    str(ROOT / "upstream/recomp/host/shims_sync.c"),
]


def compile_and_run(temp: Path, label: str, extra_cflags: list[str], extra_env: dict[str, str] | None = None) -> None:
    binary = temp / label
    subprocess.run(
        ["xcrun", "clang", "-O1", "-Wall", "-Wextra", *extra_cflags, *COMMON_INC, *SOURCES, "-o", str(binary)],
        check=True,
    )
    env = os.environ.copy()
    env.pop("FNV_NO_DEADLOCK_FIX", None)
    if extra_env:
        env.update(extra_env)
    result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=15, env=env)
    print(f"=== {label} ===\n{result.stdout}{result.stderr}", flush=True)
    assert result.returncode == 0, f"{label} failed with exit code {result.returncode}"


with tempfile.TemporaryDirectory(prefix="fnv-deadlock-fix-") as td:
    temp = Path(td)
    compile_and_run(temp, "fnv_enabled", [])
    compile_and_run(temp, "fnv_opt_out", [], {"FNV_NO_DEADLOCK_FIX": "1"})
    compile_and_run(temp, "fallout3_isolated", ["-DFNV_GAME_FALLOUT3"])
    compile_and_run(temp, "oblivion_isolated", ["-DFNV_GAME_OBLIVION"])
    compile_and_run(temp, "skyrim_isolated", ["-DFNV_GAME_SKYRIM"])
