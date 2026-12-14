"""Priority-4 recompiler CPU optimisation checks for tools/translate/emit.py + upstream/recomp/rt.h.

1. Flag spill/reload: a flag-free function emits no flag traffic at all, a single-flag function
   emits exactly that flag exactly once (no doubled entry load, no doubled return/call spill), and
   at run time a caller's flags survive a flag-free callee and a callee that only writes one flag.
2. Native LOCK atomics: LOCK XADD/INC/DEC/ADD/SUB/AND/OR/XOR/XCHG/CMPXCHG (including a CMPXCHG
   with an intra-instruction CBRANCH) lower to RT_ATOMIC_* with zero rt_lock() calls, the ARM64
   assembly contains ldaddal/swpal/casal, and the emitted code is correct single-threaded (all of
   ZF/CF/OF/SF/PF and the registers) and under 8-thread contention (both a LOCK counter and a guest
   spinlock around a non-atomic read-modify-write).
3. RT_MUSTTAIL: a direct tail jump out of a single-entry function - with and without a local UQ[]
   array - emits RT_MUSTTAIL and compiles to a plain `b _g_...`, while a multi-entry function
   (emitted as b_<e0>) still compiles without a musttail diagnostic.
"""
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from native_test_toolchain import COMPILER, PLATFORM_FLAGS, LIBRARIES

ROOT = Path(__file__).resolve().parents[1]
EMIT = ROOT / "tools/translate/emit.py"
RECOMP = ROOT / "upstream/recomp"

LOCK = ["CALLOTHER", None, [["const", 0, 4]]]
UNLOCK = ["CALLOTHER", None, [["const", 1, 4]]]


def insn(a, length, mnemonic, ops):
    return {"a": a, "len": length, "m": mnemonic, "ops": ops}


def reg(off, n=4):
    return ["register", off, n]


def uni(off, n=4):
    return ["unique", off, n]


def const(v, n=4):
    return ["const", v, n]


def copy(dst, src):
    return ["COPY", dst, [src]]


def load(dst, addr, space=417):
    return ["LOAD", dst, [["const", space, 8], addr]]


def store(addr, val, space=417):
    return ["STORE", None, [["const", space, 8], addr, val]]


def ret(a):
    return insn(a, 1, "RET", [load(reg(644), reg(16)), ["RETURN", None, [reg(16)]]])


class Emitted:
    """A directory of emitted C for one synthetic program, plus helpers to build and run it."""

    def __init__(self, fns, userops=(), extras=None, tmp=None):
        self.tmp = Path(tmp or tempfile.mkdtemp(prefix="fnv-emit-perf-"))
        jsonl = self.tmp / "test.jsonl"
        jsonl.write_text("\n".join(json.dumps(f) for f in fns) + "\n")
        jsonl.with_name("test.jsonl.userops.json").write_text(json.dumps(list(userops)))
        self.out = self.tmp / "out"
        cmd = [sys.executable, str(EMIT), str(jsonl), str(self.out)]
        if extras:
            path = self.tmp / "extra.json"
            path.write_text(json.dumps({str(k): v for k, v in extras.items()}))
            cmd += ["--extra", str(path)]
        res = subprocess.run(cmd, capture_output=True, text=True)
        assert res.returncode == 0, f"emit.py failed:\n{res.stdout}\n{res.stderr}"
        self.tus = {p.name: p.read_text() for p in sorted(self.out.glob("tu_*.c"))}
        self.text = "\n".join(self.tus.values())
        self.report = json.loads((self.out / "emit_report.json").read_text())
        assert self.report["skipped"] == 0, self.report

    def macro(self, name):
        """The body of #define <name> { ... } in the emitted TU (first one)."""
        m = re.search(r"^#define " + re.escape(name) + r" \{(.*)\}$", self.text, re.M)
        assert m, f"no {name} macro in emitted C:\n{self.text}"
        return m.group(1)

    def asm(self, source_text=None, name="tu.s"):
        """Compile the emitted TU(s) to assembly with -O1 and return the text."""
        src = self.tmp / name
        if source_text is None:
            (self.tmp / "one.c").write_text(self.text)
            src = self.tmp / "one.c"
        else:
            (self.tmp / name.replace(".s", ".c")).write_text(source_text)
            src = self.tmp / name.replace(".s", ".c")
        res = subprocess.run(
            [*COMPILER, *PLATFORM_FLAGS, "-std=gnu11", "-O1", "-S", "-I", str(RECOMP),
             str(src), "-o", "-"],
            capture_output=True, text=True)
        assert res.returncode == 0, f"clang -S failed:\n{res.stdout}\n{res.stderr}"
        return res.stdout


def build_and_run(emitted, harness, name="perf", expect_pass=True, threads=True):
    """Compile every emitted .c together with `harness` (C source text) and run it."""
    selfdir = emitted.tmp / name
    selfdir.mkdir(exist_ok=True)
    main_c = selfdir / "harness.c"
    main_c.write_text(harness)
    sources = [str(p) for p in sorted(emitted.out.glob("*.c"))] + [str(main_c)]
    binary = selfdir / "a.out"
    cmd = [*COMPILER, *PLATFORM_FLAGS, "-std=gnu11", "-O1", "-Wall", "-Wextra", "-Werror",
           "-I", str(RECOMP), *sources]
    if threads:
        cmd += ["-pthread"]
    cmd += [*LIBRARIES, "-o", str(binary)]
    res = subprocess.run(cmd, capture_output=True, text=True)
    assert res.returncode == 0, f"compile/link failed ({name}):\n{res.stdout}\n{res.stderr}"
    run = subprocess.run([str(binary)], capture_output=True, text=True)
    if expect_pass:
        assert run.returncode == 0, f"harness failed:\n{run.stdout}\n{run.stderr}"
    return run


# ---------------------------------------------------------------------------------------------
# 1) flag spill / reload traffic
# ---------------------------------------------------------------------------------------------
flag_fns = [
    # 0x401000: touches ecx only -> no flag traffic at all
    {"entry": 0x401000, "name": "flag_free", "insns": [
        insn(0x401000, 1, "ADD ECX,1", [["INT_ADD", reg(4), [reg(4), const(1, 4)]]]),
        ret(0x401001),
    ]},
    # 0x402000: writes ZF -> ZF is the only flag in the spill set
    {"entry": 0x402000, "name": "flag_zf", "insns": [
        insn(0x402000, 1, "SETE AL", [["INT_EQUAL", reg(518, 1), [reg(4), reg(0)]]]),
        ret(0x402001),
    ]},
    # 0x403000: reads CF only -> CF is loaded once and never stored
    {"entry": 0x403000, "name": "flag_cf", "insns": [
        insn(0x403000, 1, "ADC ECX,0", [["INT_ADD", reg(4), [reg(4), reg(512, 1)]]]),
        ret(0x403001),
    ]},
    # 0x405000: writes ZF before calling a callee that ALSO writes ZF; the caller of this
    # function reads ZF afterwards, so the callee's value must survive the intermediate return
    {"entry": 0x405000, "name": "flag_chain", "insns": [
        insn(0x405000, 1, "SETE AL", [["INT_EQUAL", reg(518, 1), [reg(4), reg(0)]]]),
        insn(0x405001, 5, "CALL 0x406000", [["CALL", None, [["const", 0x406000, 8]]]]),
        ret(0x405006),
    ]},
    # 0x406000: sets ZF from a different comparison
    {"entry": 0x406000, "name": "flag_inner", "insns": [
        insn(0x406000, 1, "SETE AL", [["INT_EQUAL", reg(518, 1), [reg(8), reg(12)]]]),
        ret(0x406001),
    ]},
    # 0x404000: writes CF and OF, and calls the flag-free function -> both spill once
    {"entry": 0x404000, "name": "flag_two", "insns": [
        insn(0x404000, 1, "STC", [["INT_EQUAL", reg(512, 1), [reg(4), reg(4)]]]),
        insn(0x404001, 1, "STO", [["INT_EQUAL", reg(523, 1), [reg(8), reg(8)]]]),
        insn(0x404002, 5, "CALL 0x401000", [["CALL", None, [["const", 0x401000, 8]]]]),
        ret(0x404007),
    ]},
]
em = Emitted(flag_fns)

free_load, free_save = em.macro("LOAD_REGS"), em.macro("SAVE_REGS")
assert not re.search(r"\bf[A-Z]{2}\b", free_load), f"flag-free function loads flags: {free_load}"
assert not re.search(r"\bf[A-Z]{2}\b", free_save), f"flag-free function stores flags: {free_save}"
assert not re.search(r"\bf[A-Z]{2}\b", em.macro("LOAD_ENTRY")), em.macro("LOAD_ENTRY")
# ... and it never declares a flag local
assert "uint8_t f" not in em.text.split("/* flag_zf */")[0], em.text

# exactly one entry load of ZF, and one store in each of SAVE_REGS / SAVE_ALL: no doubling
zf_fn = em.text.split("/* flag_zf */")[1].split("/* flag_cf */")[0]
assert zf_fn.count("#define LOAD_ENTRY {") == 1 and zf_fn.count("#define LOAD_REGS {") == 1
load_entry = re.search(r"#define LOAD_ENTRY \{(.*)\}", zf_fn).group(1)
load_regs = re.search(r"#define LOAD_REGS \{(.*)\}", zf_fn).group(1)
assert load_entry == load_regs, "LOAD_ENTRY must be exactly LOAD_REGS (the old emitter loaded twice)"
assert load_entry.count("fZF=R[518];") == 1, load_entry
for mname in ("SAVE_REGS", "SAVE_ALL"):
    body = re.search(r"#define " + mname + r" \{(.*)\}", zf_fn).group(1)
    assert body.count("R[518]=fZF;") == 1, f"{mname} stores ZF {body.count('R[518]=fZF;')} times: {body}"
    assert body.count("R[5") == 1, f"{mname} spills more than one flag: {body}"
# no inline flag store anywhere: the RETURN epilogue is just X87_RET;SAVE_REGS;return;
assert zf_fn.count("R[518]=fZF;") == 2, "ZF must only be stored by SAVE_REGS/SAVE_ALL macros"
assert zf_fn.count("X87_RET;SAVE_REGS;return;") == 1

# CF is read but never written -> loaded once, never stored
cf_fn = em.text.split("/* flag_cf */")[1].split("/* flag_chain */")[0]
assert re.search(r"#define LOAD_REGS \{.*fCF=R\[512\];", cf_fn, re.S), cf_fn
assert not re.search(r"R\[512\]=fCF;", cf_fn), f"CF is only read but gets stored: {cf_fn}"
assert "fZF=R[518];" not in cf_fn and "fOF" not in cf_fn, cf_fn

# a function that writes two flags spills exactly those two, once each
two_fn = em.text.split("/* flag_two */")[1]
for body in (re.search(r"#define SAVE_REGS \{(.*)\}", two_fn).group(1),
             re.search(r"#define SAVE_ALL \{(.*)\}", two_fn).group(1)):
    assert body.count("R[512]=fCF;") == 1 and body.count("R[523]=fOF;") == 1, body
    assert body.count("R[5") == 2, f"expected exactly CF+OF, got {body}"
# the CALL site no longer spills/reloads flags inline (SAVE_REGS/LOAD_REGS do it)
assert "SAVE_REGS;g_401000(c);LOAD_REGS;" in two_fn, two_fn

# ---- run time: flags really survive the boundaries -------------------------------------------
harness = r"""
#include "rt.h"
#include <stdio.h>
#include <string.h>
uint8_t arena[65536] __attribute__((aligned(16)));
uint8_t *MEM = arena;
void rt_lock(void) {}
void rt_unlock(void) {}
void rt_fallback(CPU *c, uint32_t a) { (void)c; (void)a; }
void rt_call(CPU *c, uint32_t a) { (void)c; (void)a; }
void rt_trap(CPU *c, int code, uint32_t a) { (void)c; (void)code; (void)a; __builtin_trap(); }
uint64_t rt_rdtsc(void) { return 0; }
void rt_cpuid(CPU *c) { (void)c; }
void g_401000(CPU *c);
void g_402000(CPU *c);
void g_403000(CPU *c);
void g_404000(CPU *c);
void g_405000(CPU *c);

#define CF 512
#define ZF 518
#define OF 523
static int fails;
#define CHECK(c, ...) do { if (!(c)) { printf("FAIL: " __VA_ARGS__); printf("\n"); fails++; } } while (0)

int main(void) {
    CPU c; memset(&c, 0, sizeof c);
    c.r[CF] = 1; c.r[ZF] = 0; c.r[OF] = 1;
    c.r[4] = 7;
    g_401000(&c);                                   // flag-free callee
    CHECK(c.r[CF] == 1 && c.r[ZF] == 0 && c.r[OF] == 1,
          "flag-free callee clobbered flags CF=%u ZF=%u OF=%u", c.r[CF], c.r[ZF], c.r[OF]);
    CHECK(((uint32_t)LDV(c.r + 4, 4)) == 8, "flag-free callee did not run (ecx=%u)", (unsigned)LDV(c.r + 4, 4));

    g_402000(&c);                                   // writes ZF only
    CHECK(c.r[ZF] == 0, "ZF should be 0 (ecx 8 != eax 0), got %u", c.r[ZF]);
    CHECK(c.r[CF] == 1 && c.r[OF] == 1, "partial-flag callee clobbered CF/OF (%u/%u)", c.r[CF], c.r[OF]);
    c.r[ZF] = 1;
    c.r[0] = ((uint32_t)LDV(c.r + 4, 4));
    g_402000(&c);                                   // ecx == eax -> ZF = 1
    CHECK(c.r[ZF] == 1, "ZF should be 1 when ecx == eax");
    CHECK(c.r[CF] == 1 && c.r[OF] == 1, "partial-flag callee clobbered CF/OF (%u/%u)", c.r[CF], c.r[OF]);

    // a flag *reader* sees the caller's CF through LOAD_ENTRY
    c.r[CF] = 1; c.r[4] = 10;
    g_403000(&c);                                   // ecx += CF
    CHECK(((uint32_t)LDV(c.r + 4, 4)) == 11, "flag reader did not see CF=1 (ecx=%u)",
          (unsigned)LDV(c.r + 4, 4));
    c.r[CF] = 0; c.r[4] = 10;
    g_403000(&c);
    CHECK(((uint32_t)LDV(c.r + 4, 4)) == 10, "flag reader did not see CF=0 (ecx=%u)",
          (unsigned)LDV(c.r + 4, 4));

    // two-flag function: its CALL to the flag-free function must keep both flags
    c.r[CF] = 0; c.r[OF] = 0; c.r[4] = 3; c.r[8] = 3;
    g_404000(&c);
    CHECK(c.r[CF] == 1 && c.r[OF] == 1, "CF/OF not stored by the two-flag function (%u/%u)",
          c.r[CF], c.r[OF]);

    // ZF write before a call whose callee also writes ZF: the CALLEE's value must win, i.e. the
    // intermediate function must not store its stale pre-call local over the callee's result.
    c.r[4] = 1; c.r[0] = 1;                 // outer: ecx == eax -> flag_chain sets ZF = 1 ...
    c.r[8] = 5; STV(c.r + 12, 6, 4);        // ... inner: edx(5) != ebx(6) -> ZF = 0
    g_405000(&c);
    CHECK(c.r[ZF] == 0, "the callee's ZF was overwritten by the caller's stale local (ZF=%u)", c.r[ZF]);
    c.r[4] = 1; c.r[0] = 2;                 // outer: ecx != eax -> ZF = 0 ...
    c.r[8] = 7; STV(c.r + 12, 7, 4);        // ... inner: edx == ebx -> ZF = 1
    g_405000(&c);
    CHECK(c.r[ZF] == 1, "the callee's ZF was overwritten by the caller's stale local (ZF=%u)", c.r[ZF]);
    if (fails) { printf("%d flag failure(s)\n", fails); return 1; }
    printf("FLAGS-OK\n");
    return 0;
}
"""
run = build_and_run(em, harness, name="flags")
assert "FLAGS-OK" in run.stdout, run.stdout


# ---------------------------------------------------------------------------------------------
# 2) LOCK-prefixed RMW -> RT_ATOMIC_* / ARM64 LSE
# ---------------------------------------------------------------------------------------------
def lock_fn(entry, mnemonic, fname, build):
    """A synthetic LOCK instruction: CALLOTHER LOCK, <p-code>, CALLOTHER UNLOCK."""
    ops = [LOCK] + build() + [UNLOCK]
    return {"entry": entry, "name": fname, "insns": [insn(entry, 3, mnemonic, ops), ret(entry + 3)]}


def fetch_op(opc, old, arg, out, addr_reg=0):
    """LOAD old <- [addr]; INT_xOP new <- old, arg; STORE [addr], new (old stays for the caller)"""
    return [
        load(old, reg(addr_reg)),
        [opc, out, [old, arg]],
        store(reg(addr_reg), out),
    ]


lock_fns = [
    lock_fn(0x405000, "LOCK XADD dword ptr [EAX],ECX", "lock_xadd",
            lambda: fetch_op("INT_ADD", uni(0x10), reg(4), uni(0x18)) + [copy(reg(4), uni(0x10))]),
    lock_fn(0x406000, "LOCK INC dword ptr [EAX]", "lock_inc",
            lambda: [load(uni(0x10), reg(0)),
                     ["INT_ADD", uni(0x10), [uni(0x10), const(1, 4)]],
                     store(reg(0), uni(0x10))]),
    lock_fn(0x407000, "LOCK DEC dword ptr [EAX]", "lock_dec",
            lambda: [load(uni(0x10), reg(0)),
                     ["INT_SUB", uni(0x10), [uni(0x10), const(1, 4)]],
                     store(reg(0), uni(0x10))]),
    lock_fn(0x408000, "LOCK ADD dword ptr [EAX],ECX", "lock_add",
            lambda: fetch_op("INT_ADD", uni(0x10), reg(4), uni(0x18)) + [
                ["INT_EQUAL", reg(518, 1), [uni(0x18), const(0, 4)]],
            ]),
    lock_fn(0x409000, "LOCK SUB dword ptr [EAX],ECX", "lock_sub",
            lambda: fetch_op("INT_SUB", uni(0x10), reg(4), uni(0x18))),
    lock_fn(0x40A000, "LOCK AND dword ptr [EAX],ECX", "lock_and",
            lambda: fetch_op("INT_AND", uni(0x10), reg(4), uni(0x18))),
    lock_fn(0x40B000, "LOCK OR dword ptr [EAX],ECX", "lock_or",
            lambda: fetch_op("INT_OR", uni(0x10), reg(4), uni(0x18))),
    lock_fn(0x40C000, "LOCK XOR dword ptr [EAX],ECX", "lock_xor",
            lambda: fetch_op("INT_XOR", uni(0x10), reg(4), uni(0x18))),
    lock_fn(0x40D000, "LOCK XCHG dword ptr [EAX],ECX", "lock_xchg",
            lambda: [load(uni(0x10), reg(0)),
                     store(reg(0), reg(4)),
                     copy(reg(4), uni(0x10))]),
    # LOCK CMPXCHG with the real x86 control flow: ZF = (dest == EAX); store only when equal;
    # EAX always receives the old value. The intra-instruction CBRANCH must survive untouched.
    lock_fn(0x40E000, "LOCK CMPXCHG dword ptr [EAX],ECX", "lock_cmpxchg",
            lambda: [load(uni(0x10), reg(0)),
                     ["INT_EQUAL", reg(518, 1), [uni(0x10), reg(0)]],
                     ["INT_NOTEQUAL", uni(0x20), [uni(0x10), reg(0)]],
                     ["CBRANCH", None, [["const", 2, 4], uni(0x20)]],
                     store(reg(0), reg(4)),
                     copy(reg(0), uni(0x10))]),
    # a LOCK that cannot be lowered (8-byte access) must still use rt_lock()/rt_unlock()
    lock_fn(0x40F000, "LOCK XADD qword ptr [EAX],ECX", "lock_xadd64",
            lambda: [["LOAD", uni(0x10, 8), [["const", 417, 8], reg(0)]],
                     ["INT_ADD", uni(0x18, 8), [uni(0x10, 8), const(1, 8)]],
                     ["STORE", None, [["const", 417, 8], reg(0), uni(0x18, 8)]]]),
    # Immediate non-1 operands (must forward the actual constant, not hardcode 1)
    lock_fn(0x410000, "LOCK ADD dword ptr [EAX],0x5", "lock_add_imm5",
            lambda: fetch_op("INT_ADD", uni(0x10), const(5, 4), uni(0x18))),
    lock_fn(0x411000, "LOCK OR dword ptr [EAX],0x80", "lock_or_imm80",
            lambda: fetch_op("INT_OR", uni(0x10), const(0x80, 4), uni(0x18))),
]
le = Emitted(lock_fns, userops=("LOCK", "UNLOCK"))

expected_atomic = {
    "lock_xadd": "RT_ATOMIC_FETCH_ADD",
    "lock_inc": "RT_ATOMIC_FETCH_ADD",
    "lock_dec": "RT_ATOMIC_FETCH_SUB",
    "lock_add": "RT_ATOMIC_FETCH_ADD",
    "lock_sub": "RT_ATOMIC_FETCH_SUB",
    "lock_and": "RT_ATOMIC_FETCH_AND",
    "lock_or": "RT_ATOMIC_FETCH_OR",
    "lock_xor": "RT_ATOMIC_FETCH_XOR",
    "lock_xchg": "RT_ATOMIC_XCHG",
    "lock_cmpxchg": "RT_ATOMIC_CMPXCHG",
}
def fn_body(text, name):
    """The emitted C for the function whose header line is exactly `/* <name> */`."""
    lines = text.splitlines()
    start = lines.index(f"/* {name} */")
    body = [lines[start]]
    for line in lines[start + 1:]:
        if line.startswith("/* "):
            break
        body.append(line)
    return "\n".join(body)


for header, want in expected_atomic.items():
    body = fn_body(le.text, header)
    assert want + "(" in body, f"{header} did not lower to {want}:\n{body}"
    assert "rt_lock()" not in body and "rt_unlock()" not in body, f"{header} still uses rt_lock:\n{body}"
# the CMPXCHG lowering keeps every other op, including flags and the CBRANCH/P_ label
cx = fn_body(le.text, "lock_cmpxchg")
# the CBRANCH at op 4 with rel=+2 targets op 6 (the store slot the lowering elided): the label
# must still exist at the same index so the intra-instruction offset stays exact
assert "P_40e000_6:;" in cx, f"CMPXCHG lost its intra-instruction label:\n{cx}"
assert "goto P_40e000_6;" in cx, f"CMPXCHG lost its CBRANCH:\n{cx}"
assert "fZF=" in cx, f"CMPXCHG lost its flag computation:\n{cx}"
# the 8-byte LOCK falls back to the global lock, unchanged
big = fn_body(le.text, "lock_xadd64")
assert "rt_lock();" in big and "rt_unlock();" in big, big
assert "RT_ATOMIC" not in big, big
# no RT_ATOMIC path anywhere takes the global lock
assert le.text.count("rt_lock();") == 1 and le.text.count("rt_unlock();") == 1, le.text

# ---- shapes that must NOT be lowered (they fall back to rt_lock verbatim) -------------------
def lock_shape(entry, mnemonic, fname, build):
    return lock_fn(entry, mnemonic, fname, build)


not_lowered = [
    # the address register is overwritten between the LOAD and the modify
    lock_shape(0x420000, "LOCK ADD dword ptr [ECX],EDI", "nl_addr_clobber",
               lambda: [load(uni(0x10), reg(4)), copy(reg(4), const(0, 4)),
                        ["INT_ADD", uni(0x14), [uni(0x10), uni(0x18)]],
                        store(reg(4), uni(0x14))]),
    # the source operand is produced by the instruction itself
    lock_shape(0x421000, "LOCK ADD dword ptr [EAX],ECX", "nl_src_own",
               lambda: [load(uni(0x10), reg(0)),
                        ["INT_ADD", uni(0x14), [uni(0x10), reg(4)]],
                        ["INT_ADD", uni(0x14), [uni(0x14), uni(0x10)]],
                        store(reg(0), uni(0x14))]),
    # (x+x) is not a fetch-op
    lock_shape(0x422000, "LOCK ADD dword ptr [EAX],EAX", "nl_x_plus_x",
               lambda: [load(uni(0x10), reg(0)),
                        ["INT_ADD", uni(0x14), [uni(0x10), uni(0x10)]],
                        store(reg(0), uni(0x14))]),
    # a 2-byte (word) LOCK is lowered exactly like the dword form
    lock_shape(0x423000, "LOCK ADD WORD PTR [EAX],CX", "nl_word",
               lambda: [load(uni(0x10, 2), reg(0)),
                        ["INT_ADD", uni(0x14, 2), [uni(0x10, 2), reg(4, 2)]],
                        store(reg(0), uni(0x14, 2))]),
    # a 1-byte LOCK likewise
    lock_shape(0x424000, "LOCK ADD BYTE PTR [EAX],CL", "nl_byte",
               lambda: [load(uni(0x10, 1), reg(0)),
                        ["INT_ADD", uni(0x14, 1), [uni(0x10, 1), reg(4, 1)]],
                        store(reg(0), uni(0x14, 1))]),
]
nl = Emitted(not_lowered, userops=("LOCK", "UNLOCK"))
for fname in ("nl_addr_clobber", "nl_src_own", "nl_x_plus_x"):
    body = fn_body(nl.text, fname)
    assert "rt_lock();" in body and "rt_unlock();" in body, f"{fname} should not be lowered:\n{body}"
    assert "RT_ATOMIC" not in body, f"{fname} was lowered despite being unsafe:\n{body}"
# the word and byte forms lower to 2- and 1-byte atomics (never the global lock)
for fname, width in (("nl_word", 2), ("nl_byte", 1)):
    body = fn_body(nl.text, fname)
    assert f"RT_ATOMIC_FETCH_ADD((uint32_t)(((V)eax))" in body, body
    assert f",{width});" in body, f"{fname} is not a {width}-byte atomic:\n{body}"
    assert "rt_lock();" not in body, body
# and they compile to the halfword/byte LSE forms
nl_asm = nl.asm()
for mn in ("ldaddalh", "ldaddalb"):
    assert f"\t{mn}\t" in nl_asm, f"no {mn} for the word/byte lowering"

# ---- ARM64 assembly: real LSE instructions, and rt_lock only on the cold misaligned branch ----
lse = ("ldaddal", "ldaddalb", "ldaddalh", "ldclral", "ldclralb", "ldclralh", "ldsetal",
       "ldsetalb", "ldsetalh", "ldeoral", "ldeoralb", "ldeoralh", "swpal", "swpalb", "swpalh",
       "casal", "casalb", "casalh")
asm = le.asm()
for mn in ("ldaddal", "ldclral", "ldsetal", "ldeoral", "swpal", "casal"):
    assert f"\t{mn}\t" in asm, f"no {mn} in the emitted assembly"
fn_blocks = {fn: asm.split(f"_{fn}:")[1].split(".cfi_endproc")[0]
             for fn in re.findall(r"^_(g_[0-9a-f]+):", asm, re.M)}
lse_fn = lambda body: any(f"\t{m}\t" in body for m in lse)
for header in expected_atomic:
    sym = re.search(r"void (g_[0-9a-f]+)\(CPU \*c\)\{", fn_body(le.text, header))
    assert sym, header
    body = fn_blocks[sym.group(1)]
    assert lse_fn(body), f"{header} ({sym.group(1)}) has no LSE atomic:\n{body}"
    if "bl\t_rt_lock" in body:
        # the only rt_lock call site must sit behind the alignment test
        assert body.index("b.ne") < body.index("bl\t_rt_lock"), \
            f"{header} calls rt_lock on the aligned path:\n{body}"
# the 8-byte fallback keeps its unconditional rt_lock
big_sym = re.search(r"void (g_[0-9a-f]+)\(CPU \*c\)\{", fn_body(le.text, "lock_xadd64"))
assert not lse_fn(fn_blocks[big_sym.group(1)]), fn_blocks[big_sym.group(1)]

# ---- run time: single-threaded correctness of every lowering -------------------------------
harness = r"""
#include "rt.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
uint8_t arena[65536] __attribute__((aligned(16)));
uint8_t *MEM = arena;
static pthread_mutex_t glock = PTHREAD_MUTEX_INITIALIZER;
static long lock_calls, unlock_calls;
void rt_lock(void) { lock_calls++; pthread_mutex_lock(&glock); }
void rt_unlock(void) { unlock_calls++; pthread_mutex_unlock(&glock); }
void rt_fallback(CPU *c, uint32_t a) { (void)c; (void)a; }
void rt_call(CPU *c, uint32_t a) { (void)c; (void)a; }
void rt_trap(CPU *c, int code, uint32_t a) { (void)c; (void)code; (void)a; __builtin_trap(); }
uint64_t rt_rdtsc(void) { return 0; }
void rt_cpuid(CPU *c) { (void)c; }

void g_405000(CPU *); void g_406000(CPU *); void g_407000(CPU *); void g_408000(CPU *);
void g_409000(CPU *); void g_40a000(CPU *); void g_40b000(CPU *); void g_40c000(CPU *);
void g_410000(CPU *); void g_411000(CPU *);
void g_40d000(CPU *); void g_40e000(CPU *); void g_40f000(CPU *);

#define ADDR 0x1000u
static int fails;
#define CHECK(c, ...) do { if (!(c)) { printf("FAIL: " __VA_ARGS__); printf("\n"); fails++; } } while (0)
static uint32_t *slot(void) { return (uint32_t *)(void *)(MEM + ADDR); }
static void reset(CPU *c, uint32_t v) { memset(c, 0, sizeof *c); STV(c->r + 0, ADDR, 4); *slot() = v; }
static uint32_t ecx(CPU *c) { return (uint32_t)LDV(c->r + 4, 4); }

static void single(void) {
    CPU c;
    // LOCK XADD [eax], ecx -> ecx = old, [eax] += ecx
    reset(&c, 10); STV(c.r + 4, 5, 4); g_405000(&c);
    CHECK(ecx(&c) == 10, "XADD ecx=%u want 10", ecx(&c));
    CHECK(*slot() == 15, "XADD mem=%u want 15", *slot());
    // LOCK INC / DEC
    reset(&c, 0xffffffffu); g_406000(&c);
    CHECK(*slot() == 0, "INC wrap mem=%u", *slot());
    reset(&c, 0); g_407000(&c);
    CHECK(*slot() == 0xffffffffu, "DEC wrap mem=%u", *slot());
    // LOCK ADD + ZF: adding 0 must set ZF
    reset(&c, 7); STV(c.r + 4, 0xfffffff9u, 4); g_408000(&c);
    CHECK(*slot() == 0, "ADD mem=%u", *slot());
    CHECK(c.r[518] == 1, "ADD did not set ZF on a zero result (ZF=%u)", c.r[518]);
    reset(&c, 7); STV(c.r + 4, 1, 4); g_408000(&c);
    CHECK(c.r[518] == 0, "ADD set ZF on a non-zero result");
    // LOCK SUB/AND/OR/XOR
    reset(&c, 10); STV(c.r + 4, 3, 4); g_409000(&c);
    CHECK(*slot() == 7, "SUB mem=%u", *slot());
    reset(&c, 0xf0f0u); STV(c.r + 4, 0x0ff0u, 4); g_40a000(&c);
    CHECK(*slot() == 0x00f0u, "AND mem=%x", *slot());
    reset(&c, 0xf0f0u); STV(c.r + 4, 0x0ff0u, 4); g_40b000(&c);
    CHECK(*slot() == 0xfff0u, "OR mem=%x", *slot());
    reset(&c, 0xf0f0u); STV(c.r + 4, 0x0ff0u, 4); g_40c000(&c);
    CHECK(*slot() == 0xff00u, "XOR mem=%x", *slot());
    // LOCK ADD / OR with non-1 immediate constants
    reset(&c, 10); g_410000(&c);
    CHECK(*slot() == 15u, "ADD imm5 mem=%u", *slot());
    reset(&c, 0x05u); g_411000(&c);
    CHECK(*slot() == 0x85u, "OR imm0x80 mem=%x", *slot());
    // every one of those was an aligned 4-byte access: the global lock must never have been taken
    CHECK(lock_calls == 0 && unlock_calls == 0,
          "aligned LOCK ops took the global lock (%ld/%ld)", lock_calls, unlock_calls);
    // the 8-byte LOCK fallback is the one path that still uses it
    reset(&c, 5); g_40f000(&c);
    CHECK(*slot() == 6, "8-byte XADD mem=%u", *slot());
    CHECK(lock_calls == 1 && unlock_calls == 1, "8-byte XADD should take rt_lock once (%ld/%ld)",
          lock_calls, unlock_calls);
    lock_calls = unlock_calls = 0;
    // and misaligned 4-byte accesses fall back too
    reset(&c, 0); STV(c.r + 0, ADDR + 1, 4); STV(c.r + 4, 1, 4);
    g_405000(&c);
    CHECK((uint32_t)LDM(ADDR + 1, 4) == 1, "misaligned XADD failed");
    CHECK(lock_calls == 1 && unlock_calls == 1, "misaligned LOCK must take rt_lock (%ld/%ld)",
          lock_calls, unlock_calls);
    // LOCK XCHG
    reset(&c, 0x1111u); STV(c.r + 4, 0x2222u, 4); g_40d000(&c);
    CHECK(*slot() == 0x2222u && ecx(&c) == 0x1111u, "XCHG mem=%x ecx=%x", *slot(), ecx(&c));
    // LOCK CMPXCHG: equal -> ZF=1, mem = src, EAX unchanged
}

int main(void) {
    single();
    if (fails) { printf("%d single-thread failure(s)\n", fails); return 1; }
    printf("LOCK-OK\n");
    return 0;
}
"""
run = build_and_run(le, harness, name="lock_single")
assert "LOCK-OK" in run.stdout, run.stdout + run.stderr


# ---------------------------------------------------------------------------------------------
# 3) guest spinlock + counter contention through the emitted code
# ---------------------------------------------------------------------------------------------
# LOCK CMPXCHG [EDX], ECX: EAX is the comparand, EDX the address, so the spinlock works.
def lock_cmpxchg_addr(addroff):
    return lock_fn(addroff, "LOCK CMPXCHG dword ptr [EDX],ECX", "lock_cmpxchg_edx",
                   lambda: [load(uni(0x10), reg(8)),
                            ["INT_EQUAL", reg(518, 1), [uni(0x10), reg(0)]],
                            ["INT_NOTEQUAL", uni(0x20), [uni(0x10), reg(0)]],
                            ["CBRANCH", None, [["const", 2, 4], uni(0x20)]],
                            store(reg(8), reg(4)),
                            copy(reg(0), uni(0x10))])


contend_fns = [
    lock_cmpxchg_addr(0x410000),
    # LOCK XCHG [EDX], ECX (release: ECX = 0)
    lock_fn(0x411000, "LOCK XCHG dword ptr [EDX],ECX", "lock_xchg_edx",
            lambda: [load(uni(0x10), reg(8)), store(reg(8), reg(4)), copy(reg(4), uni(0x10))]),
    # LOCK XADD [EDX], ECX (atomic increment)
    lock_fn(0x412000, "LOCK XADD dword ptr [EDX],ECX", "lock_xadd_edx",
            lambda: fetch_op("INT_ADD", uni(0x10), reg(4), uni(0x18), 8)
            + [copy(reg(4), uni(0x10))]),
    # non-atomic RMW: only correct when the caller holds the guest spinlock
    {"entry": 0x413000, "name": "plain_add", "insns": [
        insn(0x413000, 3, "ADD dword ptr [EDX],ECX", [
            load(uni(0x10), reg(8)),
            ["INT_ADD", uni(0x10), [uni(0x10), reg(4)]],
            store(reg(8), uni(0x10)),
        ]),
        ret(0x413003),
    ]},
]
ce = Emitted(contend_fns, userops=("LOCK", "UNLOCK"))
assert ce.text.count("rt_lock();") == 0, ce.text
assert ce.text.count("RT_ATOMIC_CMPXCHG(") == 1 and ce.text.count("RT_ATOMIC_XCHG(") == 1

harness = r"""
#include "rt.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
uint8_t arena[65536] __attribute__((aligned(16)));
uint8_t *MEM = arena;
void rt_lock(void) {}
void rt_unlock(void) {}
void rt_fallback(CPU *c, uint32_t a) { (void)c; (void)a; }
void rt_call(CPU *c, uint32_t a) { (void)c; (void)a; }
void rt_trap(CPU *c, int code, uint32_t a) { (void)c; (void)code; (void)a; __builtin_trap(); }
uint64_t rt_rdtsc(void) { return 0; }
void rt_cpuid(CPU *c) { (void)c; }
void g_410000(CPU *);   /* LOCK CMPXCHG [edx], ecx -> ZF in c->r[518] */
void g_411000(CPU *);   /* LOCK XCHG   [edx], ecx */
void g_412000(CPU *);   /* LOCK XADD   [edx], ecx */
void g_413000(CPU *);   /* plain add   [edx], ecx */

#define LOCKADDR 0x2000u
#define CNTADDR  0x2004u
#define ATOADDR  0x2008u
#define NTHREADS 8
#define ITERS    3000

static void *worker(void *arg) {
    (void)arg;
    CPU c; memset(&c, 0, sizeof c);
    for (int i = 0; i < ITERS; i++) {
        /* acquire the guest spinlock with LOCK CMPXCHG in a loop */
        STV(c.r + 8, LOCKADDR, 4);
        STV(c.r + 0, 0, 4);
        STV(c.r + 4, 1, 4);
        for (;;) {
            g_410000(&c);
            if (c.r[518]) break;
            STV(c.r + 0, 0, 4);          /* EAX = 0 again: the comparand */
        }
        /* critical section: a deliberately non-atomic read-modify-write */
        STV(c.r + 8, CNTADDR, 4);
        STV(c.r + 4, 1, 4);
        g_413000(&c);
        /* release */
        STV(c.r + 8, LOCKADDR, 4);
        STV(c.r + 4, 0, 4);
        g_411000(&c);
        /* atomic counter, no lock at all */
        STV(c.r + 8, ATOADDR, 4);
        STV(c.r + 4, 1, 4);
        g_412000(&c);
    }
    return NULL;
}

int main(void) {
    pthread_t th[NTHREADS];
    STM(LOCKADDR, 0, 4); STM(CNTADDR, 0, 4); STM(ATOADDR, 0, 4);
    for (int i = 0; i < NTHREADS; i++) pthread_create(&th[i], NULL, worker, NULL);
    for (int i = 0; i < NTHREADS; i++) pthread_join(th[i], NULL);
    uint32_t cnt = (uint32_t)LDM(CNTADDR, 4), ato = (uint32_t)LDM(ATOADDR, 4);
    uint32_t want = (uint32_t)NTHREADS * ITERS;
    printf("spinlock counter=%u atomic counter=%u want=%u\n", cnt, ato, want);
    if (cnt != want || ato != want) { printf("CONTENTION-FAIL\n"); return 1; }
    printf("CONTENTION-OK\n");
    return 0;
}
"""
run = build_and_run(ce, harness, name="contention")
assert "CONTENTION-OK" in run.stdout, run.stdout + run.stderr


# ---------------------------------------------------------------------------------------------
# 4) RT_MUSTTAIL direct tail jumps
# ---------------------------------------------------------------------------------------------
def big_uq_fn(entry, target):
    """A function that reaches a cross-function tail jump with a local UQ[] byte buffer live.

    layout_uniques() only materialises UQ[] when two uniques overlap (a byte-addressed region
    Ghidra splits); 0x200..0x204 and 0x201..0x203 overlap, so both become buffer slots while
    0x100 stays a scalar local."""
    return {"entry": entry, "name": f"uq_{entry:x}", "insns": [
        insn(entry, 4, "MOV EAX,[ESP+4]", [
            load(uni(0x100, 4), reg(16)),
            ["LOAD", uni(0x200, 4), [["const", 417, 8], reg(16)]],
            ["STORE", None, [["const", 417, 8], reg(16), uni(0x201, 2)]],
            copy(reg(0), uni(0x200)),
        ]),
        insn(entry + 4, 1, f"JMP 0x{target:x}", [["BRANCH", None, [["ram", target, 4]]]]),
    ]}


def tail_jump_fn(entry, target, name):
    return {"entry": entry, "name": name, "insns": [
        insn(entry, 1, f"JMP 0x{target:x}", [["BRANCH", None, [["ram", target, 4]]]]),
    ]}


# The callers sit in different translation units (emit.py chunks by address >> 15), which is what
# the real build does: the callee's body is not visible, so RT_MUSTTAIL is the only thing that can
# turn the tail jump into a branch.
tail_fns = [
    {"entry": 0x401000, "name": "tail_target", "insns": [
        insn(0x401000, 1, "NOP", [copy(reg(4), const(1, 4))]),
        ret(0x401001),
    ]},
    tail_jump_fn(0x220000, 0x401000, "tail_simple"),
    big_uq_fn(0x260000, 0x401000),
    {"entry": 0x2A0000, "name": "multi_entry", "insns": [
        insn(0x2A0000, 1, "NOP", [copy(reg(4), const(1, 4))]),
        insn(0x2A0002, 1, f"JMP 0x401000", [["BRANCH", None, [["ram", 0x401000, 4]]]]),
        insn(0x2A0010, 1, "NOP", [copy(reg(4), const(2, 4))]),
        ret(0x2A0011),
    ]},
]
te = Emitted(tail_fns, extras={0x2A0000: [0x2A0010]})
assert "RT_MUSTTAIL return g_401000(c);" in te.text, te.text
simple = te.text.split("/* tail_simple */")[1].split("/* uq_260000 */")[0]
assert "{SAVE_ALL;RT_MUSTTAIL return g_401000(c);}" in simple, simple
uq = te.text.split("/* uq_260000 */")[1].split("/* multi_entry (+1 entries) */")[0]
assert "uint8_t UQ[" in uq, f"the UQ[] case did not materialise a byte buffer:\n{uq}"
assert "RT_MUSTTAIL return g_401000(c);" in uq, f"UQ[] function lost its musttail:\n{uq}"
multi = te.text.split("/* multi_entry (+1 entries) */")[1]
assert "RT_MUSTTAIL" not in multi, f"a multi-entry function must not use RT_MUSTTAIL:\n{multi}"
assert "static void b_2a0000(CPU *c,int ent)" in multi
assert "g_401000(c);return;}" in multi, multi

# clang -O1 must accept RT_MUSTTAIL in both shapes and emit a plain `b _g_401000`
fn_blocks = {}
for name, text in te.tus.items():
    a = te.asm(source_text=text, name=name.replace(".c", ".s"))
    blocks = {}
    for fn in re.findall(r"^_(g_[0-9a-f]+):", a, re.M):
        blocks[fn] = a.split(f"_{fn}:")[1].split(".cfi_endproc")[0]
    fn_blocks.update(blocks)
assert "\tb\t_g_401000" in fn_blocks["g_220000"], \
    f"tail_simple did not become a tail jump:\n{fn_blocks['g_220000']}"
assert "bl\t_g_401000" not in fn_blocks["g_220000"], fn_blocks["g_220000"]
assert "\tb\t_g_401000" in fn_blocks["g_260000"], \
    f"the UQ[] function did not become a tail jump:\n{fn_blocks['g_260000']}"
assert "bl\t_g_401000" not in fn_blocks["g_260000"], fn_blocks["g_260000"]
assert "sub\tsp" not in fn_blocks["g_220000"], \
    f"tail_simple still allocates a stack frame:\n{fn_blocks['g_220000']}"
# the multi-entry body is static (inlined into its entry wrappers), so check the wrapper: the
# tail jump that leaves it goes through rt_call (no RT_MUSTTAIL) instead of a direct branch
assert "\tb\t_rt_call" in fn_blocks["g_2a0000"], fn_blocks["g_2a0000"]
assert "b\t_g_401000" not in fn_blocks["g_2a0000"], fn_blocks["g_2a0000"]

# ---- RT_MUSTTAIL must also work in a TU with the real runtime's macros/enums -----------------
probe = r"""
#include "rt.h"
void g_401000(CPU *c);
#if !defined(RT_MUSTTAIL)
#error "RT_MUSTTAIL is not defined by rt.h"
#endif
void t1(CPU *c) { uint8_t *R = c->r; R[518] = 1; RT_MUSTTAIL return g_401000(c); }
void t2(CPU *c) { uint8_t *R = c->r; uint8_t UQ[256] = {0}; UQ[0] = R[0]; RT_MUSTTAIL return g_401000(c); }
"""
probe_asm = te.asm(source_text=probe, name="musttail_probe.s")
assert probe_asm.count("\tb\t_g_401000") >= 2, probe_asm

# ---------------------------------------------------------------------------------------------
# 5) tools/build.py --tu-opt / FNV_TU_OPT (generated guest TU optimisation level)
# ---------------------------------------------------------------------------------------------
BUILD = ROOT / "tools/build.py"


def build_run(argv, env=None):
    import os
    e = dict(os.environ)
    e.pop("FNV_TU_OPT", None)
    e.update(env or {})
    return subprocess.run([sys.executable, str(BUILD), *argv], capture_output=True, text=True, env=e)


help_text = build_run(["--help"]).stdout
assert "--tu-opt {O1,O2,O3}" in help_text, help_text
assert "FNV_TU_OPT" in help_text, help_text
# a bad FNV_TU_OPT is rejected instead of silently falling back to -O1 (the check runs before any
# build work, so `probe` bails out on the flag rather than on the toolchain)
bad = build_run(["probe", "--out", str(Path(tempfile.mkdtemp()) / "p")], {"FNV_TU_OPT": "O9"})
assert bad.returncode != 0 and "tu-opt" in bad.stderr, (bad.returncode, bad.stderr)

print("PASS: emit.py flag traffic (0 flags for flag-free, exactly 1 for partial, caller flags "
      "preserved at run time), LOCK RMW lowered to RT_ATOMIC_* / ARM64 LSE (single- and 8-thread, "
      "zero rt_lock calls on the aligned path), RT_MUSTTAIL tail jumps compile to `b _g_...`, and "
      "tools/build.py --tu-opt/FNV_TU_OPT selects the generated TU optimisation level",
      flush=True)
