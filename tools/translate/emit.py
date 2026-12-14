#!/usr/bin/env python3
"""P-code JSONL (scripts/DumpPcode.java) -> C translation units over tools/recomp/rt.h.

    emit.py <in.jsonl> <outdir> [--per-tu 400]

Writes outdir/tu_NNN.c, outdir/table.c (guest address -> host function) and
outdir/emit_report.json (which functions were skipped and why).
"""
import argparse
import json
import os
import re
import sys
from collections import Counter

RAM_SPACE_IDS = None  # LOAD/STORE input0 is a space id constant; we only have one data space


# x87 TOP deltas by mnemonic (push = -1, pop = +1); Ghidra's model does not track TOP itself.
X87_PUSH = {"FLD", "FILD", "FBLD", "FLD1", "FLDZ", "FLDPI", "FLDL2E", "FLDL2T", "FLDLG2", "FLDLN2",
            "FPTAN", "FXTRACT", "FSINCOS"}
X87_POP = {"FSTP", "FISTP", "FISTTP", "FBSTP", "FADDP", "FSUBP", "FSUBRP", "FMULP", "FDIVP", "FDIVRP",
           "FCOMP", "FUCOMP", "FCOMIP", "FUCOMIP", "FICOMP", "FPATAN", "FYL2X", "FYL2XP1"}
X87_POP2 = {"FCOMPP", "FUCOMPP"}
X87_RESET = {"FINIT", "FNINIT"}
FPUSW = 4258


def top_delta(mnemonic):
    m = mnemonic.split()[0].upper()
    if m in X87_PUSH:
        return -1
    if m in X87_POP:
        return 1
    if m in X87_POP2:
        return 2
    return 0


class Unsupported(Exception):
    pass


class HookError(Exception):
    """A declarative hook (hooks.txt) could not be emitted; never degrade silently."""
    pass


def hx(v):
    return format(v, "x")


# x86 registers kept in C locals (fast path): the 8 GPRs (offsets 0..31) and the flag bytes.
GPR_NAMES = ["eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi"]
GPR_OFFS = {g: 4 * i for i, g in enumerate(GPR_NAMES)}

# hooks.txt dialect: R_EAX / c->eax / `goto L_<hex>;` / `return;`. String literals are opaque.
_HOOK_LITERAL = re.compile(r'("(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\')')
_HOOK_RREG = re.compile(r"\bR_(eax|ecx|edx|ebx|esp|ebp|esi|edi)\b", re.I)
_HOOK_CREG = re.compile(r"\bc\s*->\s*(eax|ecx|edx|ebx|esp|ebp|esi|edi)\b", re.I)
_HOOK_RETURN = re.compile(r"\breturn\s*;")
_HOOK_GOTO = re.compile(r"\bgoto\s+L_([0-9A-Fa-f]+)\s*;")

FLAG_OFFS = {512: "fCF", 514: "fPF", 516: "fAF", 518: "fZF", 519: "fSF", 522: "fDF", 523: "fOF"}
ST_OFFS = {4352 + 16 * i: f"st{i}" for i in range(8)}      # x87 stack, carried as doubles
ST_NAMES = list(ST_OFFS.values())
X87_ABI = False   # --x87-abi: carry only ST0/ST1 across calls (measured SLOWER: depth repair costs more than it saves)
FLOAT_OPS = {"COPY", "LOAD", "STORE", "FLOAT_ADD", "FLOAT_SUB", "FLOAT_MULT", "FLOAT_DIV", "FLOAT_EQUAL",
             "FLOAT_NOTEQUAL", "FLOAT_LESS", "FLOAT_LESSEQUAL", "FLOAT_NAN", "FLOAT_NEG", "FLOAT_ABS",
             "FLOAT_SQRT", "INT2FLOAT", "FLOAT2FLOAT", "TRUNC", "ROUND", "FLOAT_CEIL", "FLOAT_FLOOR"}


def load_hooks(paths):
    """Parse hooks.txt files: '<hex addr> <C body>' per line, '#' comments, order preserved."""
    hooks = {}
    for path in paths:
        with open(path) as f:
            for lineno, line in enumerate(f, 1):
                s = line.strip()
                if not s or s.startswith("#"):
                    continue
                parts = s.split(None, 1)
                if len(parts) != 2:
                    raise HookError(f"{path}:{lineno}: expected '<hex addr> <C body>', got {s!r}")
                addr, body = parts
                try:
                    a = int(addr[2:] if addr.lower().startswith("0x") else addr, 16)
                except ValueError:
                    raise HookError(f"{path}:{lineno}: bad hook address {addr!r}") from None
                hooks.setdefault(a, []).append(body.strip())
    return hooks


def f80_to_hexfloat(b):
    """10-byte little-endian x87 constant -> C hex-float literal (rounded to double)."""
    import math
    m = int.from_bytes(b[:8], "little"); se = int.from_bytes(b[8:10], "little")
    e, sign = se & 0x7fff, -1.0 if se >> 15 else 1.0
    if e == 0 and m == 0:
        return "(-0.0)" if sign < 0 else "0.0"
    if e == 0x7fff:
        return "(NAN)" if (m << 1) & ((1 << 64) - 1) else ("(-INFINITY)" if sign < 0 else "INFINITY")
    return f"({float.hex(sign * math.ldexp(float(m), e - 16383 - 63))})"


sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import flaglive  # noqa: E402


class FnEmitter:
    # flaglive results. The emitter no longer needs them to decide what to spill (a function
    # spills exactly the flags it reads or writes, at every boundary, see emit()), but they stay
    # computed and available for diagnostics and for tools that inspect the analysis.
    consumers, producers, reload = {}, {}, {}   # flag liveness (flaglive.py)
    primary_entries = set()  # primary guest function entries from input JSONL
    entries = set()     # every guest function entry being emitted (filled by main)
    extras = {}         # function entry -> [secondary entry addresses] (FixEntries.java)
    jump_targets = set()  # addresses entered by a jump from another function (pass 1)
    userops = []        # CALLOTHER index -> name (from <in>.userops.json)
    hooks = {}          # guest address -> [C body] from --hooks hooks.txt files
    hook_gate = None    # --hook-gate: C expression guarding every emitted hook
    hooked = set()      # hook addresses emitted inside a translation unit

    def __init__(self, fn):
        self.fn = fn
        self.refs = set()
        self.addrs = {i["a"] for i in fn["insns"]}
        self.ulocal, self.umap, self.usize = self.layout_uniques(fn)
        self.gw, self.gr = set(), set()          # cached registers written / read
        self.extra = []                          # secondary entry points of this function
        self.hook_addrs = sorted(a for a in self.addrs if a in self.hooks)
        self.hooked_here = []
        if self.hook_addrs:
            # a hook reads and writes arbitrary registers through c->r: keep all 8 GPRs in
            # locals so SAVE_REGS / LOAD_REGS spill and reload them around the hook
            self.gr.update(GPR_NAMES)
            self.gw.update(GPR_NAMES)
        # stack accesses (thread-private) skip the x86 memory-ordering fences: ESP-based always,
        # EBP-based only when the function sets EBP up as its frame pointer
        ins0 = sorted(fn["insns"], key=lambda i: i["a"])[:3]
        self.frame_ebp = len(ins0) >= 2 and ins0[0]["m"] == "PUSH EBP" and ins0[1]["m"] == "MOV EBP,ESP"
        self.stack_u = set()
        # MMX (8-byte views of the x87 registers) would alias the double representation
        self.no_st = any(v and v[0] == "register" and 4352 <= v[1] < 4480 and v[2] != 10
                         for i in fn["insns"] for o in i["ops"] for v in ([o[1]] if o[1] else []) + o[2])

    @staticmethod
    def layout_uniques(fn):
        """Ghidra's unique space is byte-addressed. Temps accessed only at one (offset, size) become
        scalar locals; overlapping ones share a byte buffer with relative offsets preserved."""
        acc = {}
        for insn in fn["insns"]:
            for opc, out, ins in insn["ops"]:
                for v in ([out] if out else []) + ins:
                    if v and v[0] == "unique":
                        acc.setdefault(v[1], set()).add(v[2])
        iv = sorted((o, o + max(s)) for o, s in acc.items())
        groups, cur = [], None
        for lo, hi in iv:
            if cur is None or lo >= cur[1]:
                if cur:
                    groups.append(cur)
                cur = [lo, hi, [lo]]
            else:
                cur[1] = max(cur[1], hi)
                cur[2].append(lo)
        if cur:
            groups.append(cur)
        ulocal, umap, base = {}, {}, 0
        for lo, hi, offs in groups:
            if len(offs) == 1 and len(acc[lo]) == 1:
                ulocal[lo] = (f"t{lo:x}", next(iter(acc[lo])))
            else:
                for o in offs:
                    umap[o] = (lo, base)
                base += (hi - lo + 7) & ~7
        return ulocal, umap, max(base, 8)

    def uoff(self, off):
        start, base = self.umap[off]
        return base + (off - start)

    # ---- varnodes: narrow (<= 8 bytes) values are V (uint64_t), wide ones U (__int128) ----------
    def cached(self, off, n):
        if off in ST_OFFS and n == 10 and not self.no_st:
            return "st"
        if off < 32:
            if (off & 3) + n > 4:
                raise Unsupported("register access spans GPRs")
            return "g"
        if off in FLAG_OFFS and n == 1:
            return "f"
        if off < 1024 and n <= 4 and any(o <= off < o + 1 for o in FLAG_OFFS):
            raise Unsupported("flag access not byte-sized")
        return None

    def rd(self, v):
        sp, off, n = v
        if n == 10:                       # x87 value: a double
            if sp == "const":
                return f80_to_hexfloat(off.to_bytes(10, "little"))
            if sp == "register":
                if self.cached(off, n) == "st":
                    nm = ST_OFFS[off]; self.gr.add(nm); return nm
                return f"LDF(R+{off})"
            if sp == "unique":
                if off in self.ulocal:
                    return self.ulocal[off][0]
                return f"U2F(LD(UQ+{self.uoff(off)},10))"
            if sp == "ram":
                return f"LDMF(0x{hx(off)}u)"
        wide = n > 8
        if sp == "const":
            return (f"((U)0x{hx(off)}ULL)" if wide else f"((V)0x{hx(off & ((1 << (8 * min(n, 8))) - 1))}ULL)")
        if sp == "register":
            k = self.cached(off, n)
            if k == "g":
                g = GPR_NAMES[off >> 2]
                self.gr.add(g)
                sh = 8 * (off & 3)
                if n == 4:
                    return f"((V){g})"
                return f"((V)(({g}>>{sh})&0x{(1 << (8 * n)) - 1:x}u))"
            if k == "f":
                self.gr.add(FLAG_OFFS[off])
                return f"((V){FLAG_OFFS[off]})"
            return f"LD(R+{off},{n})" if wide else f"LDV(R+{off},{n})"
        if sp == "unique":
            if off in self.ulocal:
                return self.ulocal[off][0]
            return f"LD(UQ+{self.uoff(off)},{n})" if wide else f"LDV(UQ+{self.uoff(off)},{n})"
        if sp == "ram":
            return f"LDMW(0x{hx(off)}u,{n})" if wide else f"LDM(0x{hx(off)}u,{n})"
        raise Unsupported(f"space {sp}")

    def rdU(self, v):
        if v[2] == 10:
            return f"F2U({self.rd(v)})"
        e = self.rd(v)
        return e if v[2] > 8 or v[0] == "const" and v[2] > 8 else f"((U){e})"

    def wr(self, v, expr, from_u=False):
        sp, off, n = v
        if n == 10 and from_u:
            expr = f"U2F({expr})"
        if n == 10:                       # expr is a double expression
            if sp == "register":
                if self.cached(off, n) == "st":
                    nm = ST_OFFS[off]; self.gw.add(nm); return f"{nm}=(F)({expr});"
                return f"STF(R+{off},(F)({expr}));"
            if sp == "unique":
                if off in self.ulocal:
                    return f"{self.ulocal[off][0]}=(F)({expr});"
                return f"ST(UQ+{self.uoff(off)},F2U(F)({expr}),10);"
            if sp == "ram":
                return f"STMF(0x{hx(off)}u,(F)({expr}));"
        wide = n > 8
        e = expr if wide else f"((V)({expr}))"
        if sp == "register":
            k = self.cached(off, n)
            if k == "g":
                g = GPR_NAMES[off >> 2]
                self.gw.add(g)
                if n == 4:
                    return f"{g}=(uint32_t){e};"
                self.gr.add(g)
                sh, m = 8 * (off & 3), (1 << (8 * n)) - 1
                return f"{g}=({g}&~(0x{m:x}u<<{sh}))|(((uint32_t){e}&0x{m:x}u)<<{sh});"
            if k == "f":
                self.gw.add(FLAG_OFFS[off])
                return f"{FLAG_OFFS[off]}=(uint8_t){e};"
            return f"ST(R+{off},{e},{n});" if wide else f"STV(R+{off},{e},{n});"
        if sp == "unique":
            if off in self.ulocal:
                return f"{self.ulocal[off][0]}=({e})&{'MASK' if wide else 'MASKV'}({n});"
            return f"ST(UQ+{self.uoff(off)},{e},{n});" if wide else f"STV(UQ+{self.uoff(off)},{e},{n});"
        if sp == "ram":
            return f"STMW(0x{hx(off)}u,{e},{n});" if wide else f"STM(0x{hx(off)}u,{e},{n});"
        raise Unsupported(f"write space {sp}")

    # register spill / reload around anything that can observe c->r
    def save(self):
        # always: a register written later in a loop can reach an earlier call site via a back edge;
        # the macro is defined after the body and is empty when nothing is written
        return "SAVE_REGS;"

    def load_stmt(self):
        return "LOAD_REGS;"

    def save_all(self):
        # a jump (not a call) into other code: the x87 stack may be deep there, so carry all of it
        return "SAVE_ALL;"

    # ---- declarative hooks (hooks.txt) ---------------------------------------------------------
    def translate_hook(self, body):
        """Translate one hooks.txt body into C; string/char literals are left untouched."""
        out = []
        for k, part in enumerate(_HOOK_LITERAL.split(body)):
            if k % 2:                      # a literal, verbatim
                out.append(part)
                continue
            part = _HOOK_CREG.sub(lambda m: f"RT_HREG(c, {GPR_OFFS[m.group(1).lower()]})", part)
            part = _HOOK_RREG.sub(lambda m: m.group(1).lower(), part)
            part = _HOOK_GOTO.sub(self.hook_goto, part)
            part = _HOOK_RETURN.sub("{ " + self.ret_epilogue() + " }", part)
            out.append(part)
        return "".join(out)

    def hook_goto(self, m):
        """Normalize `goto L_<hex>;` to the emitter's label spelling; target must be local."""
        t = int(m.group(1), 16)
        if t not in self.addrs:
            raise HookError(f"hook goto target 0x{hx(t)} is not an instruction of function "
                            f"g_{hx(self.fn['entry'])}")
        return f"goto L_{hx(t)};"

    def ret_epilogue(self):
        """The function's own RETURN epilogue, for an early `return;` inside a hook."""
        return "X87_RET;" + self.save() + "return;"

    def hook_block(self, a):
        """The gated hook for instruction address a, as one C block (cold path)."""
        inner = []
        touches_st = False
        for body in self.hooks[a]:
            if "ST(" in body:
                touches_st = True
            inner.extend(self.translate_hook(body).splitlines())
        head = (f"if (__builtin_expect({self.hook_gate}, 0)) {{ SAVE_REGS; {{" if self.hook_gate
                else "{ SAVE_REGS; {")
        tail = "  } LOAD_X87; }" if touches_st else "  } }"
        lines = [f"  /* hooks.txt @ 0x{hx(a)} */", f"  {head}"]
        lines.extend("    " + ln for ln in inner)
        lines.append(tail)
        self.hooked_here.append(a)
        return "\n".join(lines)

    # ---- one op --------------------------------------------------------------------------------
    def is_stack_addr(self, v):
        if v[0] == "register" and (v[1] == 16 or (v[1] == 20 and self.frame_ebp)) and v[2] == 4:
            return True
        return v[0] == "unique" and v[1] in self.stack_u

    # ---- x86 LOCK-prefixed read-modify-write -> native LSE atomics ----------------------------
    # A LOCK instruction is a single p-code instruction: CALLOTHER LOCK, LOAD, <modify>, STORE,
    # CALLOTHER UNLOCK. The global rt_lock() around it serialises every thread, so a guest
    # spinlock (which the game uses on its critical sections) only makes progress while the
    # holder is not preempted, and the uncontended case still pays two lock calls. The lowerings
    # below instead emit one RT_ATOMIC_* call, which compiles to a single ARM64 LSE instruction.
    ATOMIC_OPS = {"INT_ADD": "ADD", "INT_SUB": "SUB", "INT_AND": "AND", "INT_OR": "OR",
                  "INT_XOR": "XOR"}
    BRANCH_OPS = ("BRANCH", "CBRANCH", "BRANCHIND", "CALL", "CALLIND", "RETURN")

    def safe_at(self, insn, v, lo, hi):
        """True when v can be read at op index lo without being clobbered before op hi is done.

        Constants always qualify; a register qualifies when no op of this instruction in [lo, hi]
        writes any overlapping register byte; a unique temp only when it is a scalar local whose
        definitions in this instruction all precede lo."""
        sp, off, vn = v
        if sp == "const":
            return True
        if sp == "register":
            return not any(o[1] is not None and o[1][0] == "register"
                           and o[1][1] < off + vn and off < o[1][1] + o[1][2]
                           for o in insn["ops"][lo:hi + 1])
        if sp == "unique" and off in self.ulocal:
            defs = [k for k, o in enumerate(insn["ops"])
                    if o[1] is not None and o[1][0] == "unique" and o[1][1] == off]
            return bool(defs) and all(k < lo for k in defs)
        return False

    def lock_plan(self, insn):
        """Classify a LOCK read-modify-write instruction, or return None to keep rt_lock().

        Patterns: (A) LOCK XADD/ADD/SUB/INC/DEC/AND/OR/XOR, (B) LOCK XCHG, (C) LOCK CMPXCHG.
        A plan is {li, si, kind, arg, expected, n} where arg/expected are varnodes read before the
        LOAD so their registers reach self.gr and are spilled by the caller's SAVE_REGS."""
        ops = insn["ops"]
        if len(ops) < 4 or ops[0][0] != "CALLOTHER" or ops[-1][0] != "CALLOTHER":
            return None
        if self.userops[ops[0][2][0][1]] != "LOCK" or self.userops[ops[-1][2][0][1]] != "UNLOCK":
            return None
        loads = [j for j, o in enumerate(ops) if o[0] == "LOAD"]
        stores = [j for j, o in enumerate(ops) if o[0] == "STORE"]
        if len(loads) != 1 or len(stores) != 1:
            return None
        li, si = loads[0], stores[0]
        if not li < si:
            return None
        old_v, addr_v = ops[li][1], ops[li][2][1]
        n = old_v[2]
        if old_v[0] == "const" or addr_v[2] != 4 or n not in (1, 2, 4) or old_v == addr_v:
            return None
        if ops[si][2][1] != addr_v or ops[si][2][2][2] != n:
            return None
        stored_v = ops[si][2][2]
        toks = insn["m"].split()
        mnem = toks[1].upper() if len(toks) >= 2 else ""
        # An x86 instruction is a single basic block, so the only branching p-code inside it is
        # an intra-instruction CBRANCH. A CALL/CALLIND/BRANCHIND there would clobber the registers
        # the atomic arguments were read from, so those are never lowered.
        if any(o[0] in ("CALL", "CALLIND", "BRANCHIND") for o in ops[1:-1]):
            return None
        if mnem != "CMPXCHG" and any(o[0] in self.BRANCH_OPS for o in ops[1:-1]):
            return None
        if mnem == "CMPXCHG":
            # EAX/AL compares and always receives what was in memory; the source only lands when
            # the comparison matched, and every other op (flags, CBRANCH, P_ labels) stays.
            if (stored_v == old_v or not self.safe_at(insn, addr_v, li, si)
                    or not self.safe_at(insn, stored_v, li, si)):
                return None
            return {"li": li, "si": si, "kind": "CMPXCHG", "arg": stored_v,
                    "expected": ("register", 0, n), "n": n}
        if mnem == "XCHG":
            # the stored value is an independent operand, defined before the instruction
            if stored_v == old_v or any(ops[j][1] == stored_v for j in range(li + 1, si)):
                return None
            if not self.safe_at(insn, addr_v, li, si) or not self.safe_at(insn, stored_v, li, si):
                return None
            return {"li": li, "si": si, "kind": "XCHG", "arg": stored_v,
                    "expected": None, "n": n}
        if stored_v == old_v:                  # LOCK INC/DEC: the new value is the loaded slot
            if mnem not in ("INC", "DEC"):
                return None
            exp_op = "INT_ADD" if mnem == "INC" else "INT_SUB"
            if not any(ops[j][0] == exp_op and ops[j][1] == old_v for j in range(li + 1, si)):
                return None
            return {"li": li, "si": si, "kind": "ADD" if mnem == "INC" else "SUB",
                    "arg": ("const", 1, 1), "expected": None, "n": n}
        definers = [j for j in range(li + 1, si) if ops[j][1] == stored_v]
        if len(definers) != 1:
            return None
        opc, _out, ins = ops[definers[0]]
        if opc not in self.ATOMIC_OPS or len(ins) != 2:
            return None
        if ins[0] == old_v and ins[1] != old_v:
            arg_v = ins[1]
        elif opc != "INT_SUB" and ins[1] == old_v and ins[0] != old_v:
            arg_v = ins[0]                     # x86 ADD/AND/OR/XOR are commutative
        else:
            return None                        # (x+x), (x-x), ... are not a plain fetch-op
        if not self.safe_at(insn, addr_v, li, definers[0]) or not self.safe_at(insn, arg_v, li, definers[0]):
            return None
        return {"li": li, "si": si, "kind": self.ATOMIC_OPS[opc], "arg": arg_v,
                "expected": None, "n": n}

    def dead_temp(self, insn, j, si):
        """True when op j's only purpose was computing the value the folded STORE wrote.

        Only a compiler temp (a unique varnode) that nothing else in the whole function reads or
        writes qualifies, so an op that also updates an architectural register is never dropped."""
        out = insn["ops"][j][1]
        if out is None or out[0] != "unique":
            return False
        for other in self.fn["insns"]:
            for k, o in enumerate(other["ops"]):
                if other is insn and k in (j, si):     # its own write, and the elided STORE
                    continue
                if o[1] == out or out in o[2]:
                    return False
        return True

    def lock_ops(self, insn, plan):
        """Per-op C for a planned LOCK lowering; same length as ops so P_ labels stay put.

        arg/expected/addr are read through self.rd() here (recording their registers); the atomic
        call takes the place of the register LOAD, so the old value the instruction expects in
        old_v (and in EAX for CMPXCHG) is the helper's return value."""
        ops = insn["ops"]
        li, si, kind, n = plan["li"], plan["si"], plan["kind"], plan["n"]
        addr = self.rd(ops[li][2][1])
        arg = self.rd(plan["arg"])
        if kind == "CMPXCHG":
            expected = self.rd(plan["expected"])
            call = f"RT_ATOMIC_CMPXCHG((uint32_t)({addr}),{expected},{arg},{n})"
        elif kind == "XCHG":
            call = f"RT_ATOMIC_XCHG((uint32_t)({addr}),{arg},{n})"
        else:
            call = f"RT_ATOMIC_FETCH_{kind}((uint32_t)({addr}),{arg},{n})"
        # A temp whose only purpose was computing the value the elided STORE wrote is dead now: the
        # atomic helper already computed and stored it. Dropping it avoids a "set but not used"
        # temporary in every lowered LOCK instruction.
        dead = set() if kind == "CMPXCHG" else {
            j for j in range(li + 1, si) if self.dead_temp(insn, j, si)}
        # Does anything still read the value the LOAD produced? (XADD feeds it back to ECX, a plain
        # LOCK ADD does not.) When nothing does, call the helper for its side effect only. A
        # varnode that is not a temp must always be written.
        old_v = ops[li][1]
        needed = old_v[0] != "unique" or any(
            o[1] == old_v or old_v in o[2]
            for j, o in enumerate(ops) if j not in (li, si, 0, len(ops) - 1) and j not in dead)
        out = []
        for j, o in enumerate(ops):
            if j == li:
                out.append(self.wr(o[1], call) if needed else f"(void){call};")
            elif j in dead:
                # its result only fed the elided STORE; still run it through op() so the
                # ESP/EBP-derived stack-address tracking stays exact for later instructions
                self.op(insn, j, o)
                out.append("")
            elif j == 0 or j == si or j == len(ops) - 1:
                # LOCK / the plain STORE / UNLOCK: the atomic call already did all three. Keep the
                # slot (empty) so later op indices, and any CBRANCH rel offset, are unchanged.
                out.append("")
            else:
                out.append(self.op(insn, j, o))
        return out

    def op(self, insn, idx, o):
        opc, out, ins = o
        # track unique temps that hold stack addresses (ESP/EBP +/- const)
        if out and out[0] == "unique":
            if opc in ("INT_ADD", "INT_SUB") and len(ins) == 2 and self.is_stack_addr(ins[0]) and ins[1][0] == "const":
                self.stack_u.add(out[1])
            elif opc == "COPY" and self.is_stack_addr(ins[0]):
                self.stack_u.add(out[1])
            else:
                self.stack_u.discard(out[1])
        a = insn["a"]
        n = out[2] if out else 0
        n0 = ins[0][2] if ins else 0
        sizes = [v[2] for v in ([out] if out else []) + ins if v and v[0] != "const"]
        fclass = 10 in [v[2] for v in ([out] if out else []) + ins if v] and opc in FLOAT_OPS
        if fclass:
            return self.fop(insn, opc, out, ins, a)
        wide = any(s > 8 for s in sizes) or (opc == "SUBPIECE" and n0 > 8)
        r = self.rdU if wide else self.rd
        M = "MASK" if wide else "MASKV"
        X = "" if wide else "V"           # macro suffix
        T = "U" if wide else "V"
        S = "SX" if wide else "SXV"
        b2 = {"INT_ADD": "+", "INT_SUB": "-", "INT_MULT": "*", "INT_AND": "&", "INT_OR": "|",
              "INT_XOR": "^", "BOOL_AND": "&", "BOOL_OR": "|", "BOOL_XOR": "^"}
        cmpu = {"INT_EQUAL": "==", "INT_NOTEQUAL": "!=", "INT_LESS": "<", "INT_LESSEQUAL": "<="}
        cmps = {"INT_SLESS": "<", "INT_SLESSEQUAL": "<="}
        fb = {"FLOAT_ADD": "+", "FLOAT_SUB": "-", "FLOAT_MULT": "*", "FLOAT_DIV": "/"}
        fc = {"FLOAT_EQUAL": "==", "FLOAT_NOTEQUAL": "!=", "FLOAT_LESS": "<", "FLOAT_LESSEQUAL": "<="}
        FG = (lambda e, k: f"FG({e},{k})") if wide else (lambda e, k: f"FGV({e},{k})")
        # a float read of a varnode: its own width decides FG vs FGV
        def fg(v):
            return f"FG({self.rdU(v)},{v[2]})" if v[2] > 8 else f"FGV({self.rd(v)},{v[2]})"
        def fp(e):
            return f"FP({e},{n})" if n > 8 else f"FPV({e},{n})"

        if opc == "COPY":
            return self.wr(out, self.rdU(ins[0]) if n > 8 else self.rd(ins[0]))
        if opc == "LOAD":
            addr = self.rd(ins[1]) if ins[1][2] <= 8 else self.rdU(ins[1])
            if self.is_stack_addr(ins[1]):
                return self.wr(out, f"LD(GM({addr}),{n})" if n > 8 else f"LDV(GM({addr}),{n})")
            return self.wr(out, f"LDMW((uint32_t)({addr}),{n})" if n > 8 else f"LDM((uint32_t)({addr}),{n})")
        if opc == "STORE":
            addr = self.rd(ins[1]) if ins[1][2] <= 8 else self.rdU(ins[1])
            val = self.rdU(ins[2]) if ins[2][2] > 8 else self.rd(ins[2])
            if self.is_stack_addr(ins[1]):
                return (f"ST(GM({addr}),{val},{ins[2][2]});" if ins[2][2] > 8 else f"STV(GM({addr}),{val},{ins[2][2]});")
            return (f"STMW((uint32_t)({addr}),{val},{ins[2][2]});" if ins[2][2] > 8 else f"STM((uint32_t)({addr}),{val},{ins[2][2]});")
        if opc in b2:
            return self.wr(out, f"({r(ins[0])}{b2[opc]}{r(ins[1])})")
        if opc in cmpu:
            return self.wr(out, f"({T})({r(ins[0])}{cmpu[opc]}{r(ins[1])})")
        if opc in cmps:
            return self.wr(out, f"({T})({S}({r(ins[0])},{n0}){cmps[opc]}{S}({r(ins[1])},{n0}))")
        if opc == "INT_NEGATE":
            return self.wr(out, f"(~{r(ins[0])})")
        if opc == "INT_2COMP":
            return self.wr(out, f"(-{r(ins[0])})")
        if opc == "BOOL_NEGATE":
            return self.wr(out, f"({r(ins[0])}^1)")
        if opc == "INT_ZEXT":
            return self.wr(out, r(ins[0]))
        if opc == "INT_SEXT":
            return self.wr(out, f"({T}){S}({r(ins[0])},{n0})")
        if opc == "INT_LEFT":
            return self.wr(out, f"SHL{X}({r(ins[0])},{r(ins[1])},{n})")
        if opc == "INT_RIGHT":
            return self.wr(out, f"SHR{X}({r(ins[0])},{r(ins[1])},{n})")
        if opc == "INT_SRIGHT":
            return self.wr(out, f"SAR{X}({r(ins[0])},{r(ins[1])},{n})")
        if opc == "INT_CARRY":
            return self.wr(out, f"({T})((({r(ins[0])}+{r(ins[1])})&{M}({n0}))<{r(ins[0])})")
        if opc == "INT_SCARRY":
            return self.wr(out, f"SCARRY{X}({r(ins[0])},{r(ins[1])},{n0})")
        if opc == "INT_SBORROW":
            return self.wr(out, f"SBORROW{X}({r(ins[0])},{r(ins[1])},{n0})")
        if opc in ("INT_DIV", "INT_REM", "INT_SDIV", "INT_SREM"):
            d = r(ins[1])
            guard = f"if(({d})==0){{{self.save()}rt_trap(c,TRAP_DIV0,0x{hx(a)}u);}}"
            if opc == "INT_DIV":
                e = f"({r(ins[0])}/{d})"
            elif opc == "INT_REM":
                e = f"({r(ins[0])}%{d})"
            elif opc == "INT_SDIV":
                e = f"({T})({S}({r(ins[0])},{n0})/{S}({d},{n0}))"
            else:
                e = f"({T})({S}({r(ins[0])},{n0})%{S}({d},{n0}))"
            return guard + self.wr(out, e)
        if opc == "POPCOUNT":
            return self.wr(out, f"POPC({self.rdU(ins[0])})" if wide else f"(V)__builtin_popcountll({r(ins[0])})")
        if opc == "SUBPIECE":
            src = self.rdU(ins[0]) if n0 > 8 else self.rd(ins[0])
            return self.wr(out, f"({src}>>{8 * ins[1][1]})")
        if opc == "PIECE":
            return self.wr(out, f"(({r(ins[0])}<<{8 * ins[1][2]})|{r(ins[1])})")
        if opc in fb:
            if not wide:
                return self.wr(out, f"FBINV({fb[opc]},{r(ins[0])},{n0},{r(ins[1])},{ins[1][2]},{n})")
            return self.wr(out, f"FBIN({fb[opc]},{self.rdU(ins[0])},{n0},{self.rdU(ins[1])},{ins[1][2]},{n})")
        if opc in fc:
            return self.wr(out, f"(V)({fg(ins[0])}{fc[opc]}{fg(ins[1])})")
        if opc == "FLOAT_NAN":
            return self.wr(out, f"(V)isnan({fg(ins[0])})")
        if opc == "FLOAT_NEG":
            return self.wr(out, fp(f"-{fg(ins[0])}"))
        if opc == "FLOAT_ABS":
            return self.wr(out, fp(f"fabs({fg(ins[0])})"))
        if opc == "FLOAT_SQRT":
            x = fg(ins[0])
            return self.wr(out, fp(f"(isnan({x})?{x}:XNAN(sqrt({x})))"))
        if opc == "INT2FLOAT":
            return self.wr(out, fp(f"(double)SXV({self.rd(ins[0])},{n0})" if n0 <= 8 else f"(double)SX({self.rdU(ins[0])},{n0})"))
        if opc == "FLOAT2FLOAT":
            return self.wr(out, fp(fg(ins[0])))
        if opc == "TRUNC":
            mn = insn["m"].split()[0].upper()
            v = fg(ins[0])
            rfn = f"MXRND(R,{v})" if mn in ("CVTPS2DQ", "CVTPD2DQ", "CVTSS2SI", "CVTSD2SI") else f"trunc({v})"
            return self.wr(out, f"FTRUNC({rfn},{n})" if n > 8 else f"FTRUNCV({rfn},{n})")
        if opc == "ROUND":
            return self.wr(out, fp(f"MXRND(R,{fg(ins[0])})"))
        if opc == "FLOAT_CEIL":
            return self.wr(out, fp(f"ceil({fg(ins[0])})"))
        if opc == "FLOAT_FLOOR":
            return self.wr(out, fp(f"floor({fg(ins[0])})"))
        if opc in ("BRANCH", "CBRANCH"):
            tgt = ins[0]
            cond = self.rd(ins[1]) if opc == "CBRANCH" else None
            if tgt[0] == "const":
                # Intra-instruction branches (ENTER/REP p-code loops) carry a signed relative
                # op-index offset in a narrow constant. Sign-extend from its declared width so
                # a 4-byte -6 (0xFFFFFFFA) is not read as +4294967290.
                rel = tgt[1]
                width = tgt[2] if len(tgt) > 2 and tgt[2] > 0 else 8
                bits = width * 8
                if rel >= (1 << (bits - 1)):
                    rel -= (1 << bits)
                lab = self.plabel(a, idx + rel, len(insn["ops"]))
            else:
                if tgt[1] not in self.addrs:
                    tail = f"{{{self.save_all()}{self.tail_call_raw(tgt[1])}}}"
                    return tail if opc == "BRANCH" else f"if({cond}&1){tail}"
                lab = f"L_{hx(tgt[1])}"
            g = f"{{RT_BRANCH(0x{hx(a)}u);goto {lab};}}"
            return g if opc == "BRANCH" else f"if({cond}&1){g}"
        if opc == "BRANCHIND":
            v = self.rd(ins[0])
            cases = "".join(f"case 0x{hx(t)}u:goto L_{hx(t)};" for t in insn.get("targets", []) if t in self.addrs)
            return (f"RT_BRANCH(0x{hx(a)}u);"
                    f"switch((uint32_t){v}){{{cases}default:{self.save_all()}rt_call(c,(uint32_t){v});return;}}")
        if opc == "RETURN":
            return f"X87CHK(0x{hx(a)}u,1);X87_RET;{self.save()}return;"
        if opc == "CALL":
            t = ins[0][1]
            # SAVE_REGS already stores every flag this function writes, LOAD_REGS reloads every
            # flag it reads: no per-call-site flag traffic is needed any more.
            return (f"X87CHK(0x{hx(a)}u,2);{{X87_PRE;{self.save()}{self.call_raw(t)}{self.load_stmt()}X87_POST;}}")
        if opc == "CALLIND":
            return (f"{{uint32_t _t=(uint32_t){self.rd(ins[0])};X87_PRE;{self.save()}rt_call(c,_t);{self.load_stmt()}X87_POST;"
                    f"}}")
        if opc == "CALLOTHER":
            return self.callother(insn, out, ins)
        raise Unsupported(f"op {opc}")

    def fop(self, insn, opc, out, ins, a):
        """Float ops / copies involving x87 (10-byte) values, all in double."""
        n = out[2] if out else 0
        def fg(v):
            if v[2] == 10: return self.rd(v)
            if v[2] > 8: return f"FG({self.rdU(v)},{v[2]})"
            return f"FGV({self.rd(v)},{v[2]})"
        def put(e):
            if n == 10: return self.wr(out, e)
            if n > 8: return self.wr(out, f"FP({e},{n})")
            return self.wr(out, f"FPV({e},{n})")
        fb = {"FLOAT_ADD": "+", "FLOAT_SUB": "-", "FLOAT_MULT": "*", "FLOAT_DIV": "/"}
        fc = {"FLOAT_EQUAL": "==", "FLOAT_NOTEQUAL": "!=", "FLOAT_LESS": "<", "FLOAT_LESSEQUAL": "<="}
        if opc == "COPY":
            if n == 10:
                return self.wr(out, fg(ins[0]) if ins[0][2] == 10 else f"U2F({self.rdU(ins[0])})")
            return self.wr(out, self.rdU(ins[0]) if n > 8 else f"(V){self.rdU(ins[0])}", from_u=False)
        if opc == "LOAD":
            addr = self.rd(ins[1])
            if self.is_stack_addr(ins[1]):
                return self.wr(out, f"f80_get(GM({addr}))")
            return self.wr(out, f"LDMF((uint32_t)({addr}))")
        if opc == "STORE":
            addr = self.rd(ins[1])
            if self.is_stack_addr(ins[1]):
                return f"f80_put(GM({addr}),{self.rd(ins[2])});"
            return f"STMF((uint32_t)({addr}),{self.rd(ins[2])});"
        if opc in fb: return put(f"FBIND({fb[opc]},{fg(ins[0])},{fg(ins[1])})")
        if opc in fc: return self.wr(out, f"(V)({fg(ins[0])}{fc[opc]}{fg(ins[1])})")
        if opc == "FLOAT_NAN": return self.wr(out, f"(V)isnan({fg(ins[0])})")
        if opc == "FLOAT_NEG": return put(f"-{fg(ins[0])}")
        if opc == "FLOAT_ABS": return put(f"fabs({fg(ins[0])})")
        if opc == "FLOAT_SQRT": x = fg(ins[0]); return put(f"(isnan({x})?{x}:XNAN(sqrt({x})))")
        if opc == "INT2FLOAT":
            n0 = ins[0][2]
            return put(f"(double)SXV({self.rd(ins[0])},{n0})" if n0 <= 8 else f"(double)SX({self.rdU(ins[0])},{n0})")
        if opc == "FLOAT2FLOAT": return put(fg(ins[0]))
        if opc == "TRUNC": return self.wr(out, f"FTRUNC(trunc({fg(ins[0])}),{n})" if n > 8 else f"FTRUNCV(trunc({fg(ins[0])}),{n})")
        if opc == "ROUND": return put(f"FRND(R,{fg(ins[0])})")
        if opc == "FLOAT_CEIL": return put(f"ceil({fg(ins[0])})")
        if opc == "FLOAT_FLOOR": return put(f"floor({fg(ins[0])})")
        raise Unsupported(f"float op {opc}")

    def call_raw(self, target):
        if target in self.entries:
            self.refs.add(target)
            return f"g_{hx(target)}(c);"
        return f"rt_call(c,0x{hx(target)}u);"

    def tail_call_raw(self, target):
        """Leave the function through a guest tail jump: no frame growth, no flag traffic.

        SAVE_REGS/SAVE_ALL store every flag this function wrote and the callee's LOAD_ENTRY
        reloads the ones it reads, so an indirect dispatcher sees exactly the x86 state. A direct
        jump to a function with a single entry point becomes a real tail call (RT_MUSTTAIL => a
        plain `b` on ARM64) because the signatures match: void(CPU *) -> void(CPU *)."""
        if target in self.entries and not self.extra:
            self.refs.add(target)
            return f"RT_MUSTTAIL return g_{hx(target)}(c);"
        return f"{self.call_raw(target)}return;"

    def callother(self, insn, out, ins):
        name = self.userops[ins[0][1]]
        n = out[2] if out else 0
        if name in ("fsin", "fcos", "fptan", "fpatan", "fscale", "log2", "f2xm1") and out is not None and n == 10:
            x = [self.rd(v) if v[2] == 10 else f"FGV({self.rd(v)},{v[2]})" for v in ins[1:]]
            e = {"fsin": f"sin({x[0]})", "fcos": f"cos({x[0]})", "fptan": f"tan({x[0]})",
                 "fpatan": f"atan2({x[0]},{x[1]})" if len(x) > 1 else None,
                 "fscale": f"ldexp({x[0]},(int)trunc({x[1]}))" if len(x) > 1 else None,
                 "log2": f"log2({x[0]})", "f2xm1": f"expm1({x[0]}*M_LN2)"}[name]
            if e is None:
                raise Unsupported(f"callother {name}")
            return self.wr(out, e)
        a = [self.rdU(v) for v in ins[1:]]
        simple = {
            "rdtsc": "(U)rt_rdtsc()",
            # XGETBV reads XCR0. rt_cpuid advertises no OSXSAVE/AVX, so this is unreachable
            # on the native path; report 0 rather than failing the whole function.
            "xinuse": "0",
            "movmskps": f"MOVMSKPS({a[-1]})" if a else None,
            "minps": f"MINPS({a[0]},{a[1]})" if len(a) > 1 else None,
            "maxps": f"MAXPS({a[0]},{a[1]})" if len(a) > 1 else None,
            "divps": f"DIVPS({a[0]},{a[1]})" if len(a) > 1 else None,
            "rsqrtps": f"RSQRTPS({a[-1]})" if a else None,
            "rcpps": f"RCPPS({a[-1]})" if a else None,
            "rsqrtss": f"RSQRTSS({a[0]},{a[-1]})" if a else None,
            "sqrtps": f"SQRTPS({a[-1]})" if a else None,
            "paddusw": f"PADDUSW({a[0]},{a[1]})" if len(a) > 1 else None,
            "pshufb": f"PSHUFB({a[0]},{a[1]},{n})" if len(a) > 1 and n in (8, 16) else None,
            "pshuflw": f"PSHUFLW({a[1]},{a[2]})" if len(a) > 2 else None,
            "psllw": f"PSLLW({a[0]},{a[1]},{n})" if len(a) > 1 and n in (8, 16) else None,
            "packssdw": f"PACKSSDW({a[0]},{a[1]},{n})" if len(a) > 1 and n in (8, 16) else None,
            "fsin": f"FP(sin(FG({a[0]},10)),{n})" if a else None,
            "fcos": f"FP(cos(FG({a[0]},10)),{n})" if a else None,
            "fptan": f"FP(tan(FG({a[0]},10)),{n})" if a else None,
            "fpatan": f"FP(atan2(FG({a[0]},10),FG({a[1]},10)),{n})" if len(a) > 1 else None,
            "fscale": f"FP(ldexp(FG({a[0]},10),(int)trunc(FG({a[1]},10))),{n})" if len(a) > 1 else None,
            "log2": f"FP(log2(FG({a[0]},10)),{n})" if a else None,
            "f2xm1": f"FP(expm1(FG({a[0]},10)*M_LN2),{n})" if a else None,
        }
        if name == "LOCK":                 # x86 LOCK prefix: make the RMW atomic w.r.t. other LOCKed ops
            return "rt_lock();"
        if name == "UNLOCK":
            return "rt_unlock();"
        if "_avx512" in name or "_avx2" in name:
            # rt_cpuid advertises no AVX/AVX2/AVX-512, so ISA-dispatched AVX2/AVX-512 branches in
            # MSVC 2019+ CRT helpers (e.g. _ftoui3, strlen/memchr) are unreachable at runtime. Emit a
            # runtime trap rather than rejecting the whole function to Unicorn fallback.
            return f"SAVE_REGS;rt_trap(c,TRAP_UNSUPPORTED,0x{hx(insn['a'])}u);"
        e = simple.get(name)
        if e is None or out is None:
            raise Unsupported(f"callother {name}")
        return self.wr(out, e)

    def plabel(self, a, k, nops):
        self.ptargets.add(k)
        return f"P_{hx(a)}_{k}"

    # ---- whole function ------------------------------------------------------------------------
    def emit(self):
        fn = self.fn
        insns = sorted(fn["insns"], key=lambda i: i["a"])
        if not insns:
            raise Unsupported("empty function")
        if any("GS:" in i["m"] for i in insns):
            raise Unsupported("GS segment")
        # secondary entry points have to be known BEFORE the body is emitted: a direct tail jump
        # can only use RT_MUSTTAIL when the callee really is a plain void(CPU *) function
        e0 = fn["entry"]
        self.extra = [x for x in self.extras.get(e0, []) if x in self.addrs and x != e0
                      and x not in self.primary_entries]
        body = []
        if insns[0]["a"] != fn["entry"]:
            if fn["entry"] not in self.addrs:
                raise Unsupported("entry not in body")
            body.append(f"  goto L_{hx(fn['entry'])};")
        for k, insn in enumerate(insns):
            a = insn["a"]
            self.ptargets = set()
            mn = insn["m"].split()[0].upper()
            if mn == "CPUID":
                self.gw.update(["eax", "ebx", "ecx", "edx"]); self.gr.add("eax")
                opl, insn = [f"SAVE_REGS;rt_cpuid(c);LOAD_REGS;"], dict(insn, ops=[["COPY", None, []]])
            elif mn == "FXAM":
                # Ghidra's approximate model treats infinity as finite and loses -0's
                # sign. Intel SDM FXAM classifies values, rather than comparing to zero.
                # Every representable double subnormal is normal in the x87 format.
                s0 = self.rd(("register", 4352, 10))
                opl = [f"STV(R+4268,0x{hx(a)}u,4);{{F _x={s0};R[4240]=(uint8_t)(isnan(_x)||isinf(_x));"
                       "R[4241]=(uint8_t)!!signbit(_x);"
                       "R[4242]=(uint8_t)(!isnan(_x)&&_x!=0);R[4243]=(uint8_t)(_x==0);"
                       "STV(R+4258,(LDV(R+4258,2)&~(V)0x4700)|((V)R[4240]<<8)"
                       "|((V)R[4241]<<9)|((V)R[4242]<<10)|((V)R[4243]<<14),2);}"]
                insn = dict(insn, ops=[["COPY", None, []]])
            elif mn in ("FPREM", "FPREM1"):
                fn_ = "fmod" if mn == "FPREM" else "remainder"
                s0, s1 = ("register", 4352, 10), ("register", 4368, 10)
                opl = [self.wr(s0, f"{fn_}({self.rd(s0)},{self.rd(s1)})") +
                       "R[4242]=0;ST(R+4258,LD(R+4258,2)&~(U)0x400,2);"]
                insn = dict(insn, ops=[["COPY", None, []]])
            elif mn == "INT3" or insn["m"].upper() == "INT 0X29":
                # INT3 (breakpoint) and INT 0x29 (Windows __fastfail in MSVC 2012+ CRT, e.g.
                # __report_gsfailure inlined into __security_check_cookie) are non-returning traps.
                opl, insn = [f"SAVE_REGS;rt_trap(c,TRAP_INT3,0x{hx(a)}u);"], dict(insn, ops=[["RETURN", None, []]])
            else:
                plan = self.lock_plan(insn)
                opl = (self.lock_ops(insn, plan) if plan is not None
                       else [self.op(insn, j, o) for j, o in enumerate(insn["ops"])])
            body.append(f"L_{hx(a)}: /* {insn['m']} */")
            if a in self.hook_addrs:
                body.append(self.hook_block(a))
            if any(v and v[0] == "register" and v[1] <= FPUSW < v[1] + v[2] for o in insn["ops"] for v in o[2]):
                body.append("  SYNC_FPUSW(R);")
            if mn in X87_RESET:
                body.append("  R[REG_TOP]=0;STV(R+4256,0x037fu,2);")
            d = top_delta(insn["m"])
            if d:
                body.append(f"  TOPADJ(R,{d});")
            for j, s in enumerate(opl):
                if j in self.ptargets:
                    body.append(f"P_{hx(a)}_{j}:;")
                body.append("  " + s)
            if len(insn["ops"]) in self.ptargets:
                body.append(f"P_{hx(a)}_{len(insn['ops'])}:;")
            last = insn["ops"][-1][0] if insn["ops"] else None
            nxt = a + insn["len"]
            following = insns[k + 1]["a"] if k + 1 < len(insns) else None
            if last in ("BRANCH", "RETURN", "BRANCHIND"):
                continue
            if following != nxt:
                if nxt in self.addrs:
                    body.append(f"  goto L_{hx(nxt)};")
                else:
                    body.append(f"  {self.save_all()}{self.tail_call_raw(nxt)}")
        # cached-register declarations, loads and the SAVE/LOAD macros for this function
        # Dynamic targets and secondary entries invalidate a direct-call-only ABI liveness
        # assumption, so every flag this function *touches* (reads or writes) is carried across
        # every native execution boundary by SAVE_REGS/SAVE_ALL and reloaded by LOAD_REGS.
        # Flags the function never touches stay in c->r untouched: nothing to spill. Loading the
        # live-in set once is enough — the old code loaded all seven twice (once in LOAD_ENTRY and
        # again as entry_flags) and spilled all seven at every call/return.
        used = [g for g in GPR_NAMES if g in self.gr or g in self.gw]
        flags = [(o, nm) for o, nm in FLAG_OFFS.items() if nm in self.gr or nm in self.gw]
        load = "".join(f"{g}=(uint32_t)LDV(R+{4 * GPR_NAMES.index(g)},4);" for g in used)
        save = "".join(f"STV(R+{4 * GPR_NAMES.index(g)},{g},4);" for g in GPR_NAMES if g in self.gw)
        load += "".join(f"{nm}=R[{o}];" for o, nm in flags)
        save += "".join(f"R[{o}]={nm};" for o, nm in flags if nm in self.gw)
        sts = [(o, nm) for o, nm in ST_OFFS.items() if nm in self.gr or nm in self.gw]
        # x87 ABI: the FPU stack is empty at every call and return except ST0 (float return value) and
        # ST0/ST1 (arguments of the CRT _CIpow-style helpers), so only those two cross a call boundary;
        # ST2..ST7 stay locals. Ghidra models FLD/FSTP as shifting all eight registers, so without this
        # every x87 function spilled and reloaded all eight doubles around every call.
        live = ("st0", "st1") if X87_ABI else tuple(ST_NAMES)
        gpr_load, gpr_save = load, save
        load = gpr_load + "".join(f"{nm}=LDF(R+{o});" for o, nm in sts if nm in live)
        save = gpr_save + "".join(f"STF(R+{o},{nm});" for o, nm in ST_OFFS.items() if nm in self.gw and nm in live)
        save_all = gpr_save + "".join(f"STF(R+{o},{nm});" for o, nm in ST_OFFS.items() if nm in self.gw)
        # code entered by a jump from another function (not a call) gets the whole x87 stack
        jumped_into = fn["entry"] in self.jump_targets or any(x in self.jump_targets for x in self.extras.get(fn["entry"], []))
        load_entry = gpr_load + "".join(f"{nm}=LDF(R+{o});" for o, nm in sts if nm in live or jumped_into)
        decl = "".join(f"uint32_t {g};" for g in used) + "".join(f"uint8_t {nm}=0;" for _, nm in flags)
        decl += "".join(f"F {nm};" if nm in live else f"F {nm}=0;" for _, nm in sts)
        # A LOCK lowering elides ops whose only result fed the folded STORE, which can leave a
        # uniqued temporary entirely unused. Drop those declarations instead of emitting a
        # "set but not used" warning in every generated translation unit.
        code = "\n".join(body)
        decl += "".join(f"{'F' if sz == 10 else 'U' if sz > 8 else 'V'} {nm}=0;"
                        for nm, sz in self.ulocal.values()
                        if re.search(r"\b" + re.escape(nm) + r"\b", code))
        if self.umap:
            decl += f"uint8_t UQ[{self.usize}]={{0}};"
        # The ABI above is what MSVC code follows; the runtime TOP (R[REG_TOP]) catches the code that
        # doesn't. A call made with values on the x87 stack, or one whose callee changed the depth by
        # more than a single return value, rebuilds the deep slots from the caller's copies shifted by
        # the callee's net push count k: new ST(i) = old ST(i-k); slots the callee itself produced come
        # from the register file. A return that leaves more than two values stores all of them.
        if X87_ABI and sts:
            names = [nm for _, nm in ST_OFFS.items()]
            used = {nm for _, nm in sts}
            pre = "uint8_t _top=R[REG_TOP];" + "".join(f"F _o{i}={nm if nm in used else '0'};" for i, nm in enumerate(names))
            fix = []
            for i, nm in enumerate(names):
                if nm not in used:
                    continue
                off = 4352 + 16 * i
                fix.append(f"if({i}>(_k<0?_k+1:1)){{int _s={i}-_k;{nm}=(_s>=0&&_s<8)?_ov[_s]:LDF(R+{off});}}")
            post = ("{int _k=(int)((_top-R[REG_TOP])&7);if(_k>=4)_k-=8;"
                    "if(((8-_top)&7)||_k>1){F _ov[8]={" + ",".join(f"_o{i}" for i in range(8)) + "};" + "".join(fix) + "}}")
            ret = ("if(((8-R[REG_TOP])&7)>2){" + "".join(f"STF(R+{o},{nm});" for o, nm in sts) + "}")
        else:
            pre = post = ret = ""
        load_x87 = "".join(f"{nm}=LDF(R+{o});" for o, nm in sts if nm in live)
        macros = (f"#define SAVE_REGS {{{save}}}\n#define LOAD_REGS {{{load}}}\n"
                  f"#define LOAD_X87 {{{load_x87}}}\n"
                  f"#define SAVE_ALL {{{save_all}}}\n#define LOAD_ENTRY {{{load_entry}}}\n"
                  f"#define X87_PRE {pre}\n#define X87_POST {post}\n#define X87_RET {ret}\n")
        undef = "#undef SAVE_REGS\n#undef LOAD_REGS\n#undef LOAD_X87\n#undef SAVE_ALL\n#undef LOAD_ENTRY\n#undef X87_PRE\n#undef X87_POST\n#undef X87_RET\n"
        name = f"g_{hx(e0)}"
        extra = self.extra
        self.extra_emitted = extra
        FnEmitter.hooked.update(self.hooked_here)
        if not extra:
            return name, (f"/* {fn['name']} */\n{macros}void {name}(CPU *c){{uint8_t *R=c->r;{decl}RT_ENTER(0x{hx(e0)}u);LOAD_ENTRY;\n"
                          + "\n".join(body) + f"\n}}\n{undef}")
        sw = "".join(f"case {k + 1}:goto L_{hx(x)};" for k, x in enumerate(extra))
        out = (f"/* {fn['name']} (+{len(extra)} entries) */\n{macros}static void b_{hx(e0)}(CPU *c,int ent){{"
               f"uint8_t *R=c->r;{decl}LOAD_ENTRY;switch(ent){{{sw}default:break;}}\n" + "\n".join(body) + f"\n}}\n{undef}")
        out += f"void {name}(CPU *c){{RT_ENTER(0x{hx(e0)}u);b_{hx(e0)}(c,0);}}\n"
        out += "".join(f"void g_{hx(x)}(CPU *c){{RT_ENTER(0x{hx(x)}u);b_{hx(e0)}(c,{k + 1});}}\n" for k, x in enumerate(extra))
        return name, out


def write_if_changed(path, text):
    """Keep mtimes stable for unchanged translation units so build.sh can skip them."""
    if os.path.exists(path):
        with open(path) as f:
            if f.read() == text:
                return
    with open(path, "w") as f:
        f.write(text)


def sanitize_fn(fn):
    """Drop bogus pointer-slot BRANCHIND targets (e.g. JMP [mem] listing &mem as a flow
    target) and any non-code disassembly reachable only through them."""
    insns = fn["insns"]
    by_a = {i["a"]: i for i in insns}
    slot_roots = set()
    for i in insns:
        for opc, _, ins in i["ops"]:
            if opc == "BRANCHIND" and ins[0][0] == "ram" and i.get("targets"):
                ptr = ins[0][1]
                if ptr in i["targets"]:
                    i["targets"] = [t for t in i["targets"] if t != ptr]
                    if ptr in by_a:
                        slot_roots.add(ptr)
    if not slot_roots:
        return fn
    roots = [fn["entry"]] + FnEmitter.extras.get(fn["entry"], [])
    seen = set()
    work = [r for r in roots if r in by_a]
    while work:
        a = work.pop()
        if a in seen:
            continue
        seen.add(a)
        i = by_a[a]
        for opc, _, ins in i["ops"]:
            if opc in ("BRANCH", "CBRANCH") and ins[0][0] == "ram" and ins[0][1] in by_a:
                work.append(ins[0][1])
            elif opc == "BRANCHIND":
                for t in i.get("targets") or ():
                    if t in by_a:
                        work.append(t)
        last = i["ops"][-1][0] if i["ops"] else None
        nxt = a + i["len"]
        if last not in ("BRANCH", "RETURN", "BRANCHIND") and nxt in by_a:
            work.append(nxt)
    if len(seen) < len(insns):
        fn["insns"] = [i for i in insns if i["a"] in seen]
    return fn


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("inp")
    ap.add_argument("outdir")
    ap.add_argument("--per-tu", type=int, default=400)
    ap.add_argument("--extra", help="extra_entries.json from FixEntries.java")
    ap.add_argument("--x87-abi", action="store_true", help="carry only ST0/ST1 across calls (experimental, slower)")
    ap.add_argument("--hooks", action="append", default=[], metavar="PATH",
                    help="declarative hook list: '<hex addr> <C body>' per line (repeatable)")
    ap.add_argument("--hook-gate", default=None, metavar="EXPR",
                    help="C expression guarding every emitted hook (e.g. host_fme_hooks_enabled)")
    args = ap.parse_args()
    global X87_ABI
    X87_ABI = args.x87_abi
    try:
        FnEmitter.hooks = load_hooks(args.hooks)
    except HookError as e:
        sys.exit(f"emit.py: {e}")
    FnEmitter.hook_gate = args.hook_gate
    os.makedirs(args.outdir, exist_ok=True)

    up = args.inp + ".userops.json"
    if os.path.exists(up):
        FnEmitter.userops = json.load(open(up))
    FnEmitter.primary_entries = {json.loads(l)["entry"] for l in open(args.inp)}
    FnEmitter.entries = set(FnEmitter.primary_entries)
    if args.extra:
        FnEmitter.extras = {int(k): v for k, v in json.load(open(args.extra)).items()}
    # Pass 1: a jump that leaves its function and lands *inside* another one (e.g. the code after
    # an SEH __except block, which analysis split off) makes that address an extra entry.
    owner = {}
    out_jumps = []
    jump_targets = set()
    summaries = {}
    for line in open(args.inp):
        fn = sanitize_fn(json.loads(line))
        summaries[fn["entry"]] = flaglive.summarize(fn)
        mine = {i["a"] for i in fn["insns"]}
        for i in fn["insns"]:
            owner[i["a"]] = fn["entry"]
            for opc, _, ins in i["ops"]:
                if opc in ("BRANCH", "CBRANCH") and ins[0][0] == "ram" and ins[0][1] not in mine:
                    out_jumps.append(ins[0][1])
                if opc == "BRANCHIND":
                    jump_targets.update(t for t in i.get("targets", []) if t not in mine)
            last = i["ops"][-1][0] if i["ops"] else None
            if last not in ("BRANCH", "RETURN", "BRANCHIND") and i["a"] + i["len"] not in mine:
                jump_targets.add(i["a"] + i["len"])
    added = 0
    for t in out_jumps:
        f = owner.get(t)
        if f is not None and t != f and t not in FnEmitter.primary_entries and t not in FnEmitter.extras.get(f, []):
            FnEmitter.extras.setdefault(f, []).append(t)
            added += 1
    del owner
    jump_targets.update(out_jumps)
    FnEmitter.jump_targets = jump_targets
    FnEmitter.consumers, FnEmitter.producers, FnEmitter.reload = flaglive.analyze(summaries)
    del summaries
    print(f"flag liveness: {sum(1 for v in FnEmitter.consumers.values() if v)} consumers, "
          f"{sum(1 for v in FnEmitter.producers.values() if v)} producers, {len(FnEmitter.reload)} reload sites", file=sys.stderr)
    print(f"pass 1: {len(out_jumps)} cross-function jumps, {added} new extra entries", file=sys.stderr)
    claimed = set(FnEmitter.primary_entries)
    for k in sorted(FnEmitter.extras):
        dedup = []
        for x in sorted(set(FnEmitter.extras[k])):
            if x != k and x not in claimed:
                claimed.add(x)
                dedup.append(x)
        FnEmitter.extras[k] = dedup
        FnEmitter.entries.update(dedup)

    ok, skipped, why = [], [], Counter()
    tu, tu_idx, chunk = [], 0, []
    chunk_key = None
    refs = set()
    chunk_hooked = False

    def flush():
        nonlocal tu_idx, chunk, refs, chunk_hooked
        if not chunk:
            return
        # only TUs that actually carry a hook include fme_hook_rt.h, so the object cache key of
        # every other translation unit stays byte-identical
        inc = '#include "rt.h"\n' + ('#include "fme_hook_rt.h"\n' if chunk_hooked else '')
        text = (inc + '#pragma clang diagnostic ignored "-Wunused-label"\n'
                + "".join(f"void g_{hx(t)}(CPU *);\n" for t in sorted(refs)) + "\n".join(chunk))
        write_if_changed(os.path.join(args.outdir, f"tu_{chunk_key:05x}.c"), text)
        tu_idx += 1
        chunk, refs, chunk_hooked = [], set(), False

    for line in open(args.inp):
        fn = sanitize_fn(json.loads(line))
        try:
            em = FnEmitter(fn)
            name, code = em.emit()
        except Unsupported as e:
            reason = str(e)
            why[reason] += 1
            skipped.append({"entry": fn["entry"], "reason": reason})
            continue
        except HookError as e:
            # a hook never silently degrades: it either emits or fails the whole translation
            raise ValueError(f"hooks.txt: {e}") from None
        # translation units are keyed by address range, not by count: a newly discovered function
        # then changes one TU instead of shifting every later boundary (incremental rebuilds)
        key = fn["entry"] >> 15
        if chunk and key != chunk_key:
            flush()
        chunk_key = key
        ok.append((fn["entry"], name))
        ok.extend((x, f"g_{hx(x)}") for x in em.extra_emitted)
        refs |= em.refs
        chunk.append(code)
        chunk_hooked = chunk_hooked or bool(em.hooked_here)
    flush()

    # Fail closed: a hook that silently never runs would look like a working build.
    missing = sorted(set(FnEmitter.hooks) - FnEmitter.hooked)
    if missing:
        raise ValueError("hooks.txt address(es) not found in any emitted function: "
                         + ", ".join("0x" + hx(a) for a in missing))
    if FnEmitter.hooked:
        print(f"hooks: {len(FnEmitter.hooked)} site(s) emitted", file=sys.stderr)

    # A skipped function referenced directly would be an undefined symbol. Route it through the
    # Unicorn fallback instead of trapping: the host interprets the whole function with a real
    # x86 decoder, which also recovers functions auto-analysis split at a wrong instruction
    # boundary (e.g. the CRT ISA probe). Test hosts keep their trapping rt_fallback.
    emitted = {e for e, _ in ok}
    stubs = ['#include "rt.h"\n']
    if True:
        # anything declared callable but not emitted (skipped, or an extra entry that was not an
        # instruction start in its function) is interpreted rather than failing to link
        for e in sorted(FnEmitter.entries - emitted):
            stubs.append(f"void g_{hx(e)}(CPU *c){{rt_fallback(c,0x{hx(e)}u);}}\n")
    write_if_changed(os.path.join(args.outdir, "stubs.c"), "".join(stubs))
    ok.sort()
    write_if_changed(os.path.join(args.outdir, "table.c"),
                     '#include "rt.h"\n' + "".join(f"void {name}(CPU *);\n" for _, name in ok)
                     + "const uint32_t rt_fn_addr[] = {" + ",".join(f"0x{hx(e)}u" for e, _ in ok) + "};\n"
                     + "const GuestFn rt_fn_ptr[] = {" + ",".join(n for _, n in ok) + "};\n"
                     + f"const int rt_fn_count = {len(ok)};\n")
    with open(os.path.join(args.outdir, "emit_report.json"), "w") as f:
        json.dump({"emitted": len(ok), "skipped": len(skipped), "reasons": why.most_common(),
                   "skipped_fns": skipped}, f, indent=1)
    print(f"emitted {len(ok)}, skipped {len(skipped)}: {why.most_common(8)}", file=sys.stderr)


if __name__ == "__main__":
    main()
