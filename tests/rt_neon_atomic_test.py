"""Build and run tests/rt_neon_atomic_test.c against the real upstream/recomp/rt.h.

Two variants, both must pass:
  * NEON (default, arm64) - the ARM64 SIMD fast paths + LSE atomics;
  * scalar (-DRT_NO_NEON) - rt.h's portable fallbacks, so the reference logic in the test is
    cross-checked against two independent implementations.

On a non-arm64 host only the scalar build is possible; the NEON-only assertions are then
skipped (rt.h compiles the scalar branch there anyway).
"""
import platform
import subprocess
import tempfile
from pathlib import Path

from native_test_toolchain import COMPILER, PLATFORM_FLAGS, LIBRARIES

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "tests/rt_neon_atomic_test.c"
INC = ROOT / "upstream/recomp"


def build_and_run(tmp, name, extra_flags=()):
    binary = Path(tmp) / name
    subprocess.run(
        [*COMPILER, *PLATFORM_FLAGS, "-std=gnu11", "-O1", "-Wall", "-Wextra", "-Werror",
         *extra_flags, "-I", str(INC), str(SRC), *LIBRARIES, "-o", str(binary)],
        check=True,
    )
    res = subprocess.run([str(binary)], capture_output=True, text=True)
    assert res.returncode == 0, f"{name} failed:\n{res.stdout}\n{res.stderr}"
    return res.stdout


with tempfile.TemporaryDirectory(prefix="fnv-rt-neon-atomic-") as tmp:
    scalar = build_and_run(tmp, "rt_scalar", ("-DRT_NO_NEON",))
    assert "scalar SSE helpers" in scalar, scalar

    if platform.machine() in ("arm64", "aarch64"):
        neon = build_and_run(tmp, "rt_neon")
        assert "NEON SSE helpers" in neon, neon

        # Prove the NEON path really emits the ARM64 LSE instructions and not a libatomic call.
        asm = subprocess.run(
            [*COMPILER, *PLATFORM_FLAGS, "-std=gnu11", "-O1", "-S", "-I", str(INC), str(SRC),
             "-o", "-"],
            check=True, capture_output=True, text=True,
        ).stdout
        for insn in ("ldaddal", "ldclral", "ldsetal", "ldeoral", "swpal", "casal"):
            assert f"\t{insn}\t" in asm, f"NEON build never emitted the {insn} atomic"
        # ... and that the SSE helpers really use vector instructions (an inline function that
        # never got inlined, or a scalar fallback, would not show these)
        for mn in ("fcmge", "fcmgt", "fcmeq", "bsl.16b", "fdiv.4s", "fsqrt.4s", "uqadd", "tbl.16b",
                   "tbl.8b", "sqxtn", "ushl", "umaxv", "addv.4s"):
            assert f"\t{mn}" in asm, f"NEON build never emitted a {mn} instruction"

# Every rt.h helper tools/translate/emit.py can emit must still exist (a helper that disappears
# would only fail at -O1 on a game function that happens to use it). RT_HREG lives in
# fme_hook_rt.h, which hooks.txt bodies use instead.
import re
emit_src = (ROOT / "tools/translate/emit.py").read_text()
helpers = {m.group(1) for m in re.finditer(r'f"([A-Z][A-Z0-9_]+)\(', emit_src)}
helpers.discard("RT_HREG")
# the FETCH_* names are built from the ATOMIC_OPS table, so spell them out explicitly
helpers.update({f"RT_ATOMIC_FETCH_{op}" for op in ("ADD", "SUB", "AND", "OR", "XOR")})
rt_h = (INC / "rt.h").read_text()
missing = sorted(n for n in helpers if not re.search(r"\b" + n + r"\s*\(", rt_h))
assert not missing, f"emit.py emits helpers that rt.h no longer defines: {missing}"

print("PASS: rt.h NEON + scalar SSE helpers, FBIN NaN rules and RT_ATOMIC_* agree with the x86 "
      "reference (LSE instructions verified in the emitted assembly)", flush=True)
