"""Verify declarative hooks.txt expansion in tools/translate/emit.py.

Covers the hooks.txt dialect translation (R_EAX / c->ecx / rd32 / goto L_<hex> / return;), GPR
promotion so SAVE_REGS spills every register for the hook, TU-scoped #include "fme_hook_rt.h",
and fail-closed behaviour for unknown hook addresses and cross-function gotos.
"""
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from native_test_toolchain import COMPILER, PLATFORM_FLAGS

ROOT = Path(__file__).resolve().parents[1]
EMIT = ROOT / "tools/translate/emit.py"

GATE = "host_fme_hooks_enabled"


def insn(a, length, mnemonic, ops):
    return {"a": a, "len": length, "m": mnemonic, "ops": ops}


def reg(off, n=4):
    return ["register", off, n]


def copy(dst, src):
    return ["COPY", dst, [src]]


def ret(a):
    ops = [["LOAD", reg(644), [["const", 417, 8], reg(16)]]]
    if a is not None:
        ops.append(["RETURN", None, [reg(16)]])
    return ops


def run_emit(fns, hooks=None, hooks_paths=(), gate=None, expect_fail=False):
    """Emit a JSONL of functions; return (outdir text by name, completed process).

    `hooks` is inline hooks.txt text, `hooks_paths` real hook files (each gets its own --hooks)."""
    tmp = Path(tempfile.mkdtemp(prefix="fnv-emit-hooks-"))
    jsonl = tmp / "test.jsonl"
    jsonl.write_text("\n".join(json.dumps(f) for f in fns) + "\n")
    cmd = [sys.executable, str(EMIT), str(jsonl), str(tmp / "out")]
    if hooks is not None:
        path = tmp / "hooks.txt"
        path.write_text(hooks)
        cmd += ["--hooks", str(path)]
    for hp in hooks_paths:
        cmd += ["--hooks", str(hp)]
    if gate:
        cmd += ["--hook-gate", gate]
    res = subprocess.run(cmd, capture_output=True, text=True)
    outdir = tmp / "out"
    tus = {p.name: p.read_text() for p in sorted(outdir.glob("tu_*.c"))}
    if expect_fail:
        assert res.returncode != 0, f"expected emit.py to fail; stdout={res.stdout}\nstderr={res.stderr}"
        # no table.c/stubs.c means the caller's cache sentinel stays invalid, so a later run
        # regenerates the whole directory instead of reusing a partial translation
        assert not (outdir / "table.c").exists(), "a failed emit must not publish table.c"
        assert not (outdir / "stubs.c").exists(), "a failed emit must not publish stubs.c"
        return {}, res
    assert res.returncode == 0, f"emit.py failed:\n{res.stdout}\n{res.stderr}"
    return tus, res


def check_compiles(tus, extra_dirs=()):
    """clang -fsyntax-only the emitted TUs against the real runtime headers."""
    tmp = Path(tempfile.mkdtemp(prefix="fnv-emit-hooks-cc-"))
    cmd_base = [*COMPILER, *PLATFORM_FLAGS, "-O1", "-I", str(ROOT / "upstream/recomp")]
    for d in extra_dirs:
        cmd_base += ["-I", str(d)]
    for name, text in tus.items():
        src = tmp / name
        src.write_text(text)
        subprocess.run([*cmd_base, "-fsyntax-only", str(src)], check=True)


# --- 1) entry hook: dialect translation, gate, SAVE_REGS, local declarations --------------------
entry_fn = {
    "entry": 0x00401000,
    "name": "entry_hooked",
    "insns": [
        insn(0x00401000, 1, "NOP", [copy(reg(0), ["const", 0, 4])]),
        insn(0x00401001, 1, "RET", ret(0x00401001)),
    ],
}
hooks = (
    "# entry hook\n"
    "\n"
    "0x401000 R_EAX = 1; c->ecx = rd32(R_EBP + 4); wr32(c->edx, 7);\n"
)
tus, _ = run_emit([entry_fn], hooks=hooks, gate=GATE)
text = "\n".join(tus.values())
assert 'L_401000: /* NOP */\n  /* hooks.txt @ 0x401000 */\n' in text, text
assert f"if (__builtin_expect({GATE}, 0)) {{ SAVE_REGS; {{" in text
assert f'extern int {GATE};' not in text  # the extern lives in fme_hook_rt.h
assert "eax = 1; RT_HREG(c, 4) = rd32(ebp + 4); wr32(RT_HREG(c, 8), 7);" in text, text
assert "RT_HREG(c, 4) =" in text and "RT_HREG(c, 8), " in text
# the hook runs before the instruction's own p-code
assert text.index("/* hooks.txt @ 0x401000 */") < text.index("eax=(uint32_t)((V)(((V)0x0ULL)));")
assert '#include "fme_hook_rt.h"' in text
check_compiles(tus)

# --- 1b) without --hook-gate the block is emitted ungated --------------------------------------
tus, _ = run_emit([entry_fn], hooks="0x401000 R_EAX = 1;\n")
text = "\n".join(tus.values())
assert "__builtin_expect" not in text
assert "  { SAVE_REGS; {\n    eax = 1;\n  } }" in text, text
check_compiles(tus)

# --- 2) mid-function hook on a leaf function: all 8 GPRs forced into SAVE_REGS -------------------
leaf_fn = {
    "entry": 0x00402000,
    "name": "leaf_mid",
    "insns": [
        insn(0x00402000, 1, "NOP", [copy(reg(4), ["const", 0, 4])]),
        insn(0x00402001, 1, "NOP", [copy(reg(4), ["const", 1, 4])]),
        insn(0x00402002, 1, "RET", ret(0x00402002)),
    ],
}
tus, _ = run_emit([leaf_fn], hooks="0x402001 R_EDI = R_ESI;\n", gate=GATE)
text = "\n".join(tus.values())
assert "L_402001: /* NOP */" in text
assert "edi = esi;" in text
# the leaf only touches ecx, but every GPR must be declared and spilled by SAVE_REGS
for g in ("eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi"):
    assert f"uint32_t {g};" in text, f"{g} not declared as a local in a hooked function"
    assert f"STV(R+{4 * ['eax', 'ecx', 'edx', 'ebx', 'esp', 'ebp', 'esi', 'edi'].index(g)},{g},4);" in text, \
        f"{g} not saved by SAVE_REGS in a hooked function"
assert "LOAD_REGS {eax=(uint32_t)LDV(R+0,4);ecx=" in text
check_compiles(tus)

# --- 3) goto L_<hex>: valid intra-function target is normalized to the emitter's label -----------
goto_fn = {
    "entry": 0x00403000,
    "name": "goto_hooked",
    "insns": [
        insn(0x00403000, 1, "NOP", [copy(reg(0), ["const", 0, 4])]),
        insn(0x00403002, 1, "NOP", [copy(reg(0), ["const", 1, 4])]),
        insn(0x0040300A, 1, "RET", ret(0x0040300A)),
    ],
}
tus, _ = run_emit([goto_fn], hooks="0x403000 if (eax) goto L_0040300A;\n", gate=GATE)
text = "\n".join(tus.values())
assert "if (eax) goto L_40300a;" in text, text   # lowercase, unpadded, matching hx()
assert "L_40300a:" in text
check_compiles(tus)

# --- 3b) fail-closed: goto to an address in ANOTHER function is rejected ------------------------
other_fn = {
    "entry": 0x00404000,
    "name": "other",
    "insns": [
        insn(0x00404000, 1, "NOP", [copy(reg(0), ["const", 0, 4])]),
        insn(0x00404001, 1, "RET", ret(0x00404001)),
    ],
}
_, res = run_emit([goto_fn, other_fn],
                  hooks="0x403000 if (eax) goto L_00404000;\n", gate=GATE, expect_fail=True)
assert "0x404000" in res.stderr, res.stderr

# --- 3c) fail-closed: goto to a missing address ------------------------------------------------
_, res = run_emit([goto_fn], hooks="0x403000 goto L_00403fff;\n", gate=GATE, expect_fail=True)
assert "0x403fff" in res.stderr, res.stderr

# --- 4) early return: the function's RETURN epilogue (SAVE_REGS, once) --------------------------
# An entry hook calls `return;`, so the emitted early return has to run the same epilogue as the
# function's own RETURN: SAVE_REGS (which now stores exactly the flags this function writes, once).
# ret_fn writes ZF, so ZF is the only flag in SAVE_REGS and it must appear exactly once.
caller_fn = {
    "entry": 0x00405000,
    "name": "caller",
    "insns": [
        insn(0x00405000, 5, "CALL 0x405100", [["CALL", None, [["const", 0x00405100, 8]]]]),
        insn(0x00405005, 1, "RET", [
            ["CBRANCH", None, [["ram", 0x0040500A, 4], reg(518, 1)]],
        ]),
        insn(0x0040500A, 1, "RET", ret(0x0040500A)),
    ],
}
ret_fn = {
    "entry": 0x00405100,
    "name": "early_return",
    "insns": [
        insn(0x00405100, 1, "NOP", [copy(reg(518, 1), ["const", 1, 1])]),
        insn(0x00405101, 1, "RET", ret(0x00405101)),
    ],
}
tus, res = run_emit([caller_fn, ret_fn], hooks="0x405100 return;\n", gate=GATE)
text = "\n".join(tus.values())
assert "{ X87_RET;SAVE_REGS;return; }" in text, text
# SAVE_REGS of ret_fn stores exactly the one flag it writes, once (no doubled spill)
save_macro = next(ln for ln in text.splitlines()
                  if ln.startswith("#define SAVE_REGS {") and "R[518]" in ln)
assert save_macro.count("R[518]=fZF;") == 1, save_macro
assert save_macro.count("STV(R+") == 8, save_macro    # the 8 GPRs of a hooked function
assert save_macro.count("R[5") == 1, save_macro     # plus exactly one flag byte: ZF
assert not re.search(r"R\[5\d\d\]=f[A-Z]{2};.*R\[5\d\d\]=f[A-Z]{2};", save_macro), save_macro
# the early return and the function's own RETURN both run the ZF-storing epilogue exactly once
# (the caller's RETURN makes three; no flag store appears inline anywhere)
assert text.count("X87_RET;SAVE_REGS;return;") == 3, text
assert text.count("X87_RET;R[") == 0, text
assert "R[518]=fZF;R[518]=fZF;" not in text, text
check_compiles(tus)

# --- 5) multi-entry function (b_<e0>): a hook on a secondary entry lands inside the body ---------
multi_fn = {
    "entry": 0x00406000,
    "name": "multi_entry",
    "insns": [
        insn(0x00406000, 1, "NOP", [copy(reg(0), ["const", 0, 4])]),
        insn(0x00406010, 1, "NOP", [copy(reg(0), ["const", 1, 4])]),
        insn(0x00406011, 1, "RET", ret(0x00406011)),
    ],
}
tmp = Path(tempfile.mkdtemp(prefix="fnv-emit-hooks-multi-"))
jsonl = tmp / "test.jsonl"
jsonl.write_text(json.dumps(multi_fn) + "\n")
extra = tmp / "extra.json"
extra.write_text(json.dumps({str(multi_fn["entry"]): [0x00406010]}))
hook_file = tmp / "hooks.txt"
hook_file.write_text("0x406010 R_EAX = 0x2a;\n")
res = subprocess.run([sys.executable, str(EMIT), str(jsonl), str(tmp / "out"), "--extra", str(extra),
                      "--hooks", str(hook_file), "--hook-gate", GATE], capture_output=True, text=True)
assert res.returncode == 0, res.stderr
text = "\n".join(p.read_text() for p in sorted((tmp / "out").glob("tu_*.c")))
assert f"static void b_406000(CPU *c,int ent){{" in text, text
assert "L_406010: /* NOP */\n  /* hooks.txt @ 0x406010 */" in text, text
assert "eax = 0x2a;" in text
check_compiles({p.name: p.read_text() for p in sorted((tmp / "out").glob("tu_*.c"))})

# --- 6) fail-closed: a hook address that never appears in an emitted function -------------------
_, res = run_emit([entry_fn], hooks="0x401000 R_EAX = 1;\n0x40dead R_EAX = 2;\n", gate=GATE,
                  expect_fail=True)
assert "0x40dead" in res.stderr, res.stderr

# --- 7) TU-scoped include: only TUs with a hook include fme_hook_rt.h --------------------------
# Two functions in different address ranges (>> 15), so they land in different translation units.
low_fn = {
    "entry": 0x00407000,
    "name": "hooked_tu",
    "insns": [
        insn(0x00407000, 1, "NOP", [copy(reg(0), ["const", 0, 4])]),
        insn(0x00407001, 1, "RET", ret(0x00407001)),
    ],
}
high_fn = {
    "entry": 0x00409000,
    "name": "plain_tu",
    "insns": [
        insn(0x00409000, 1, "NOP", [copy(reg(0), ["const", 0, 4])]),
        insn(0x00409001, 1, "RET", ret(0x00409001)),
    ],
}
tus, _ = run_emit([low_fn, high_fn], hooks="0x407000 R_EAX = 1;\n", gate=GATE)
assert len(tus) == 2, sorted(tus)
hooked = [t for t in tus.values() if "/* hooks.txt @" in t]
plain = [t for t in tus.values() if "/* hooks.txt @" not in t]
assert len(hooked) == 1 and len(plain) == 1, sorted(tus)
assert '#include "fme_hook_rt.h"' in hooked[0]
assert '#include "fme_hook_rt.h"' not in plain[0]
assert "g_407000" in hooked[0] and "g_409000" in plain[0]
check_compiles(tus)

# --- 8) several hooks on one address run in file order, all in one gated block -----------------
tus, _ = run_emit([entry_fn], hooks="0x401000 R_EAX = 1;\n0x401000 R_EBX = 2;\n", gate=GATE)
text = "\n".join(tus.values())
assert text.count("/* hooks.txt @ 0x401000 */") == 1, text
assert text.index("eax = 1;") < text.index("ebx = 2;")
assert text.count(f"__builtin_expect({GATE}, 0)") == 1
check_compiles(tus)

# --- 9) literals are never rewritten ----------------------------------------------------------
tus, _ = run_emit([entry_fn], hooks='0x401000 { const char *s = "R_EAX c->eax return; goto L_00401001;"; '
                                       '(void)s; }\n', gate=GATE)
text = "\n".join(tus.values())
assert '"R_EAX c->eax return; goto L_00401001;"' in text, text
check_compiles(tus)

# --- 10) malformed hooks.txt lines fail closed ------------------------------------------------
for bad in ("0x401000\n", "zzz R_EAX = 1;\n"):
    tmp = Path(tempfile.mkdtemp(prefix="fnv-emit-hooks-bad-"))
    jsonl = tmp / "test.jsonl"
    jsonl.write_text(json.dumps(entry_fn) + "\n")
    hook_file = tmp / "hooks.txt"
    hook_file.write_text(bad)
    res = subprocess.run([sys.executable, str(EMIT), str(jsonl), str(tmp / "out"),
                          "--hooks", str(hook_file)], capture_output=True, text=True)
    assert res.returncode != 0, f"expected a diagnostic for hooks.txt line {bad!r}: {res.stdout}"

# --- 11) real upstream/fme/hooks.txt + fnv_host_hooks.txt compile cleanly -----------------------
# Regression guard for the full hooks.txt surface (rd8/rd16/rd32/rd64, rdf/rdd, wr8..wr64, wrf/wrd,
# and the null-tolerant rds*/wrs* family): every real hook address, plus every `goto L_<hex>` target
# inside a hook body, is planted in a minimal synthetic function, so the real hook text is expanded
# against fme_hook_rt.h and clang -fsyntax-only'd. A missing accessor used to fail as an implicit
# declaration (`undeclared 'rdsf'`) in the translated TU.
HOOK_FILES = [ROOT / "upstream/fme/hooks.txt",
              ROOT / "upstream/recomp/host/fme_shim/fnv_host_hooks.txt"]


def parse_hook_file(path):
    """[(hook address, [goto L_<hex> targets])] for every hook line of a hooks.txt file."""
    out = []
    for lineno, line in enumerate(path.read_text().splitlines(), 1):
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        addr, body = s.split(None, 1)
        assert re.fullmatch(r"(0[xX])?[0-9A-Fa-f]+", addr), f"{path}:{lineno}: bad hook address {addr!r}"
        targets = [int(t, 16) for t in re.findall(r"\bgoto\s+L_([0-9A-Fa-f]+)\s*;", body)]
        out.append((int(addr[2:] if addr.lower().startswith("0x") else addr, 16), targets))
    assert out, f"no hooks parsed from {path}"
    return out


hooks_real = []
for p in HOOK_FILES:
    assert p.is_file(), f"missing real hook file {p}"
    hooks_real.extend(parse_hook_file(p))

# hook address -> every `goto L_<hex>` target inside its body (the target must be an instruction of
# the same function, so it has to be planted next to the hook address)
hook_targets = {}
for a, targets in hooks_real:
    hook_targets.setdefault(a, set()).update(targets)
assert len(hook_targets) >= 40, f"unexpectedly few distinct hook addresses: {len(hook_targets)}"

# Group addresses into synthetic functions with union-find: a hook and its goto targets belong to the
# same function, and so do two hooks when one is the other's target. Everything else stays separate.
parent = {}


def find(x):
    parent.setdefault(x, x)
    while parent[x] != x:
        parent[x] = parent[parent[x]]
        x = parent[x]
    return x


def union(x, y):
    parent[find(x)] = find(y)


for a, targets in hook_targets.items():
    find(a)
    for t in targets:
        union(a, t)
groups = {}
for a in parent:
    groups.setdefault(find(a), set()).add(a)
for a in hook_targets:          # a hook whose goto target is another hook's address joins its group
    for t in hook_targets[a]:
        assert find(a) == find(t)

taken = set(parent)             # every address a synthetic function already owns


def free_addr(addr):
    """First address >= addr that no synthetic function uses (for the trailing RET)."""
    while addr in taken:
        addr += 1
    taken.add(addr)
    return addr


fns_real = []
for comp in sorted(sorted(g) for g in groups.values()):
    insns = [insn(x, 1, "NOP", [copy(reg(0), ["const", 0, 4])]) for x in comp]
    end = free_addr(comp[-1] + 1)
    insns.append(insn(end, 1, "RET", ret(end)))
    fns_real.append({"entry": comp[0], "name": f"real_hooks_{comp[0]:x}", "insns": insns})
assert len(fns_real) >= 2, f"expected several synthetic functions, got {len(fns_real)}"

# ONE emit.py run over all of them with BOTH real hook files: every real hook must be emitted, and the
# emitted TUs must compile against upstream/recomp/fme_hook_rt.h with zero clang errors.
tus_real, _ = run_emit(fns_real, hooks_paths=HOOK_FILES, gate=GATE)
text_real = "\n".join(tus_real.values())
for a in hook_targets:
    assert f"/* hooks.txt @ 0x{a:x} */" in text_real, f"hook 0x{a:x} not emitted"
for t in {t for v in hook_targets.values() for t in v}:
    assert f"L_{t:x}:" in text_real, f"goto target 0x{t:x} not labelled"
assert '#include "fme_hook_rt.h"' in text_real
check_compiles(tus_real)        # clang -fsyntax-only -I upstream/recomp: no implicit declarations

print("PASS: hooks.txt expansion (entry/mid/leaf/goto/return/multi-entry/TU-scope) verified; "
      f"emitted C compiles with {COMPILER[0]} -fsyntax-only -I upstream/recomp", flush=True)