#!/usr/bin/env python3
"""Audit Unicorn fallback_entries logs against precomputed symbols/ and emit_report.json.

Maintainer utility for inspecting which x86 addresses actually hit the Unicorn
fallback at runtime, separating:
  - addresses genuinely missing from symbols/<target>/ (feedable into Ghidra),
  - addresses already in functions.tsv / extra_entries.json (typically skipped by
    emit.py as Unsupported, or leftover from older builds), and
  - out-of-image addresses outside the main executable's .text range.

Runtime apps write SHA-scoped logs (`fallback_entries-<sha12>.txt`) so Steam and
GOG builds of the same game never mix incompatible x86 addresses; legacy
`fallback_entries.txt` logs are still read when no SHA-scoped log exists.

With --update-symbols, runs Ghidra headless (-noanalysis, ~15-30s) via
tools/ghidra/AddFallbackSymbols.java to validate the missing .text addresses
and merge them directly into symbols/<target>/ (functions.tsv, extra_entries.json,
and metadata.json) without touching jumptables.tsv or noreturn.txt.

Examples:
  python3 tools/audit_fallbacks.py oblivion-steam
  python3 tools/audit_fallbacks.py oblivion-gog
  python3 tools/audit_fallbacks.py fallout3-steam --update-symbols
  python3 tools/audit_fallbacks.py fallout3-steam --write-missing /tmp/fo3-missing.txt
  python3 tools/audit_fallbacks.py all
  python3 tools/audit_fallbacks.py fnv-steam --log /path/to/user_fallback_entries.txt
  python3 tools/audit_fallbacks.py oblivion-steam --reset-log
"""
import argparse
from collections import Counter
import glob
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_CACHE_ROOT = Path.home() / 'Library/Caches/MacBeth'
DEFAULT_LOGS_ROOT = Path.home() / 'Library/Logs'

TARGETS = {
    'fnv': {
        'log_dir': 'FalloutNV', 'sym_dir': 'fnv',
        'app_name': 'Fallout New Vegas', 'exe_name': 'FalloutNV.exe', 'game_id': 'fnv',
    },
    'fnv-steam': {
        'log_dir': 'FalloutNV', 'sym_dir': 'fnv-steam',
        'app_name': 'Fallout New Vegas', 'exe_name': 'FalloutNV.exe', 'game_id': 'fnv',
    },
    'fallout3': {
        'log_dir': 'Fallout3', 'sym_dir': 'fallout3',
        'app_name': 'Fallout 3', 'exe_name': 'Fallout3.exe', 'game_id': 'fallout3',
    },
    'fallout3-steam': {
        'log_dir': 'Fallout3', 'sym_dir': 'fallout3-steam',
        'app_name': 'Fallout 3', 'exe_name': 'Fallout3.exe', 'game_id': 'fallout3',
    },
    'oblivion-steam': {
        'log_dir': 'Oblivion', 'sym_dir': 'oblivion-steam',
        'app_name': 'Oblivion', 'exe_name': 'Oblivion.exe', 'game_id': 'oblivion',
    },
    'oblivion-gog': {
        'log_dir': 'Oblivion', 'sym_dir': 'oblivion-gog',
        'app_name': 'Oblivion', 'exe_name': 'Oblivion.exe', 'game_id': 'oblivion',
    },
    'skyrim': {
        'log_dir': 'Skyrim', 'sym_dir': 'skyrim',
        'app_name': 'Skyrim', 'exe_name': 'TESV.exe', 'game_id': 'skyrim',
    },
}

ALIASES = {
    'oblivion': 'oblivion-steam',
}

ALL_DEFAULTS = ['fnv-steam', 'fallout3-steam', 'oblivion-steam', 'skyrim']


def load_symbols(sym_dir):
    fns = {}
    f_tsv = sym_dir / 'functions.tsv'
    if f_tsv.is_file():
        for i, line in enumerate(f_tsv.read_text(encoding='utf-8').splitlines()):
            if i == 0 or not line.strip():
                continue
            parts = line.split('\t', 1)
            addr = int(parts[0], 16)
            name = parts[1].strip() if len(parts) > 1 else f'FUN_{addr:08x}'
            fns[addr] = name

    # extra_addr -> parent_fn_addr
    extra_parent = {}
    e_json = sym_dir / 'extra_entries.json'
    if e_json.is_file():
        data = json.loads(e_json.read_text(encoding='utf-8'))
        for parent_str, vals in data.items():
            parent = int(parent_str)
            for v in vals:
                extra_parent[int(v)] = parent

    meta = {}
    m_json = sym_dir / 'metadata.json'
    if m_json.is_file():
        meta = json.loads(m_json.read_text(encoding='utf-8'))

    return fns, extra_parent, meta


def load_fallback_log(log_path):
    cnt = Counter()
    bad_lines = 0
    for raw in log_path.read_text(encoding='utf-8', errors='replace').splitlines():
        s = raw.strip()
        if not s or s.startswith('#'):
            continue
        try:
            cnt[int(s, 0)] += 1
        except ValueError:
            bad_lines += 1
    return cnt, bad_lines


def load_fallback_logs(log_paths):
    total_cnt = Counter()
    total_bad = 0
    for path in log_paths:
        cnt, bad = load_fallback_log(path)
        total_cnt.update(cnt)
        total_bad += bad
    return total_cnt, total_bad


def metadata_shas(meta):
    """Every executable hash a symbol map accepts.

    Skyrim ships one game build but two Steamless unpackers (CLI and GUI) that produce
    byte-different executables (`sha256` and `sha256_steamless_cli`), and Oblivion Steam
    also lists compatible builds under `compatible_sha256`.
    """
    shas = []
    for key, value in meta.items():
        if key != 'sha256' and not key.startswith('sha256_') and key != 'compatible_sha256':
            continue
        values = value if isinstance(value, (list, tuple)) else [value]
        for item in values:
            sha = str(item or '').strip().lower()
            if sha and sha not in shas:
                shas.append(sha)
    return shas


def load_target_metadata(target_name, symbols_root=None):
    sym_root = Path(symbols_root) if symbols_root else (REPO_ROOT / 'symbols')
    m_json = sym_root / TARGETS[target_name]['sym_dir'] / 'metadata.json'
    if not m_json.is_file():
        return {}
    return json.loads(m_json.read_text(encoding='utf-8'))


def resolve_fallback_logs(target_name, info, meta, logs_root=DEFAULT_LOGS_ROOT,
                          explicit_log=None, explicit_exe=None, symbols_root=None,
                          exe_finder=None):
    """Return (log_paths, mode, warning, has_nonempty_legacy) for a target.

    mode is one of: 'explicit', 'scoped', 'legacy', 'missing'.
    """
    if explicit_log:
        p = Path(explicit_log).expanduser()
        return ([p], 'explicit' if p.is_file() else 'missing', None, False)

    log_dir = Path(logs_root).expanduser() / info['log_dir']
    shas = metadata_shas(meta)
    scoped = []
    for sha in shas:
        if len(sha) >= 12:
            cand = log_dir / f'fallback_entries-{sha[:12]}.txt'
            if cand.is_file() and cand not in scoped:
                scoped.append(cand)

    legacy = log_dir / 'fallback_entries.txt'
    has_nonempty_legacy = legacy.is_file() and legacy.stat().st_size > 0
    if scoped:
        return (scoped, 'scoped', None, has_nonempty_legacy)

    if legacy.is_file():
        warning = None
        finder = exe_finder or find_game_exe
        exe_path = finder(info, explicit_exe)
        if exe_path and exe_path.is_file() and shas:
            actual_sha = sha256_file(exe_path)
            if actual_sha not in shas:
                matched_other = None
                for other_name, other_info in TARGETS.items():
                    if other_name == target_name or other_info['game_id'] != info['game_id']:
                        continue
                    other_meta = load_target_metadata(other_name, symbols_root=symbols_root)
                    if actual_sha in metadata_shas(other_meta):
                        matched_other = other_name
                        break
                if matched_other:
                    warning = (
                        f"legacy fallback_entries.txt is shared across editions, and installed "
                        f"{exe_path.name} matches {matched_other} (not {target_name})"
                    )
                else:
                    warning = (
                        f"legacy fallback_entries.txt is shared across editions, and installed "
                        f"{exe_path.name} SHA-256 ({actual_sha[:12]}) does not match {target_name}"
                    )
        return ([legacy], 'legacy', warning, False)

    expected = (log_dir / f'fallback_entries-{shas[0][:12]}.txt') if (shas and len(shas[0]) >= 12) else legacy
    return ([expected], 'missing', None, False)


def select_all_targets(logs_root=DEFAULT_LOGS_ROOT, symbols_root=None, exe_finder=None):
    """Select targets for 'all' mode by matching SHA-scoped logs and installed apps."""
    logs_base = Path(logs_root).expanduser()
    finder = exe_finder or find_game_exe

    game_order = []
    by_game = {}
    for t_name, info in TARGETS.items():
        gid = info['game_id']
        if gid not in by_game:
            game_order.append(gid)
            by_game[gid] = []
        by_game[gid].append(t_name)

    default_by_game = {TARGETS[t]['game_id']: t for t in ALL_DEFAULTS}
    selected = []

    for gid in game_order:
        candidates = by_game[gid]
        first_info = TARGETS[candidates[0]]
        sha12_to_target = {}
        full_to_target = {}
        for t_name in candidates:
            meta = load_target_metadata(t_name, symbols_root=symbols_root)
            for sha in metadata_shas(meta):
                full_to_target[sha] = t_name
                if len(sha) >= 12:
                    sha12_to_target[sha[:12]] = t_name

        game_selected = []
        log_dir = logs_base / first_info['log_dir']
        if log_dir.is_dir():
            for p in sorted(log_dir.glob('fallback_entries-*.txt')):
                prefix = p.stem[len('fallback_entries-'):].lower()
                matched = sha12_to_target.get(prefix)
                if matched and matched not in game_selected:
                    game_selected.append(matched)

        exe_path = finder(first_info, None)
        if exe_path and exe_path.is_file():
            matched = full_to_target.get(sha256_file(exe_path))
            if matched and matched not in game_selected:
                game_selected.append(matched)

        if not game_selected:
            fallback_target = default_by_game.get(gid, candidates[0])
            game_selected.append(fallback_target)

        selected.extend(game_selected)

    return selected


def find_emit_report(meta, cache_root, explicit_path=None):
    if explicit_path:
        p = Path(explicit_path).expanduser()
        return p if p.is_file() else None
    for sha in metadata_shas(meta):
        if len(sha) >= 12:
            cand = cache_root / f'translate-{sha[:12]}' / 'generated' / 'emit_report.json'
            if cand.is_file():
                return cand
    return None


def load_skipped_reasons(report_path):
    if not report_path or not report_path.is_file():
        return {}
    data = json.loads(report_path.read_text(encoding='utf-8'))
    return {int(item['entry']): str(item['reason']) for item in data.get('skipped_fns', [])}


def sha256_file(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest().lower()


def find_game_exe(info, explicit_exe=None):
    if explicit_exe:
        p = Path(explicit_exe).expanduser()
        if p.is_dir() and p.name.endswith('.app'):
            p = p / 'Contents/Resources/GameData' / info['exe_name']
        elif p.is_dir():
            p = p / info['exe_name']
        return p if p.is_file() else None
    for base in (Path.home() / 'Applications', Path('/Applications')):
        cand = base / f"{info['app_name']}.app" / 'Contents/Resources/GameData' / info['exe_name']
        if cand.is_file():
            return cand
    return None


def find_ghidra_headless():
    w = shutil.which('analyzeHeadless')
    if w:
        return Path(w)
    brew = shutil.which('brew') or ('/opt/homebrew/bin/brew' if Path('/opt/homebrew/bin/brew').is_file() else None)
    if brew:
        try:
            pref = subprocess.check_output([brew, '--prefix', 'ghidra'], text=True, stderr=subprocess.DEVNULL).strip()
            cand = Path(pref) / 'libexec/support/analyzeHeadless'
            if cand.is_file():
                return cand
        except Exception:
            pass
    for p in (
        '/opt/homebrew/opt/ghidra/libexec/support/analyzeHeadless',
        '/usr/local/opt/ghidra/libexec/support/analyzeHeadless',
    ):
        if Path(p).is_file():
            return Path(p)
    for pat in ('/opt/local/share/java/ghidra*/support/analyzeHeadless', '/opt/local/libexec/ghidra*/support/analyzeHeadless'):
        matches = sorted(glob.glob(pat))
        if matches:
            return Path(matches[-1])
    return None


def find_ghidra_jdk():
    brew = shutil.which('brew') or ('/opt/homebrew/bin/brew' if Path('/opt/homebrew/bin/brew').is_file() else None)
    if brew:
        try:
            deps = subprocess.check_output([brew, 'deps', 'ghidra'], text=True, stderr=subprocess.DEVNULL).splitlines()
            for dep in deps:
                dep = dep.strip()
                if dep == 'openjdk' or dep.startswith('openjdk@'):
                    pref = subprocess.check_output([brew, '--prefix', dep], text=True, stderr=subprocess.DEVNULL).strip()
                    for cand in (
                        Path(pref) / 'libexec/openjdk.jdk/Contents/Home',
                        Path(pref),
                    ):
                        if (cand / 'bin/java').is_file():
                            return cand
        except Exception:
            pass
    env_home = os.environ.get('JAVA_HOME')
    if env_home and (Path(env_home) / 'bin/java').is_file():
        return Path(env_home)
    if Path('/usr/libexec/java_home').is_file():
        try:
            jh = subprocess.check_output(['/usr/libexec/java_home'], text=True, stderr=subprocess.DEVNULL).strip()
            if jh and (Path(jh) / 'bin/java').is_file():
                return Path(jh)
        except Exception:
            pass
    for pat in (
        '/opt/local/Library/Java/JavaVirtualMachines/*.jdk/Contents/Home',
        '/Library/Java/JavaVirtualMachines/*.jdk/Contents/Home',
    ):
        for m in sorted(glob.glob(pat)):
            if (Path(m) / 'bin/java').is_file():
                return Path(m)
    return None


def update_symbols_with_ghidra(target_name, info, sym_dir, meta, missing_text, explicit_exe=None):
    if not missing_text:
        print("  --update-symbols: no missing .text addresses to add.")
        return 0

    exe_path = find_game_exe(info, explicit_exe)
    if not exe_path:
        print(
            f"  Error: could not locate {info['exe_name']} (checked ~/Applications/{info['app_name']}.app). "
            "Pass --exe <path-to-exe-or-.app>.",
            file=sys.stderr,
        )
        return 1

    expected_shas = metadata_shas(meta)
    actual_sha = sha256_file(exe_path)
    if expected_shas and actual_sha not in expected_shas:
        print(
            f"  Error: SHA-256 mismatch for {exe_path}\n"
            f"    expected (symbols/{info['sym_dir']}): {', '.join(expected_shas)}\n"
            f"    actual:                            {actual_sha}\n"
            "  Refusing to update symbols for a different executable build/edition.",
            file=sys.stderr,
        )
        return 1

    headless = find_ghidra_headless()
    if not headless:
        print("  Error: Ghidra analyzeHeadless not found (install via 'brew install ghidra').", file=sys.stderr)
        return 1
    jdk_home = find_ghidra_jdk()
    if not jdk_home:
        print("  Error: JDK for Ghidra not found (try 'brew reinstall ghidra' or set JAVA_HOME).", file=sys.stderr)
        return 1

    ghidra_scripts = REPO_ROOT / 'tools/ghidra'
    if not (ghidra_scripts / 'AddFallbackSymbols.java').is_file():
        print(f"  Error: missing {ghidra_scripts / 'AddFallbackSymbols.java'}", file=sys.stderr)
        return 1

    print(f"  Running Ghidra (-noanalysis) on {exe_path} for {len(missing_text)} candidate(s)...")
    with tempfile.TemporaryDirectory(prefix='macbeth-sym-') as tmp_str:
        tmp = Path(tmp_str)
        proj_dir = tmp / 'ghidra-proj'
        cfg_dir = tmp / 'ghidra-config'
        proj_dir.mkdir()
        cfg_dir.mkdir()
        missing_file = tmp / 'missing.txt'
        result_file = tmp / 'result.json'
        ghidra_log = tmp / 'ghidra.log'
        missing_file.write_text(''.join(f'{a:#x}\n' for a in missing_text), encoding='utf-8')

        env = os.environ.copy()
        env['XDG_CONFIG_HOME'] = str(cfg_dir)
        env['JAVA_HOME'] = str(jdk_home)
        env['PATH'] = f"{jdk_home / 'bin'}:{env.get('PATH', '')}"
        env.setdefault('GHIDRA_HEADLESS_MAXMEM', '4G')

        cmd = [
            str(headless), str(proj_dir), 'macbeth_sym',
            '-import', str(exe_path),
            '-noanalysis',
            '-scriptPath', str(ghidra_scripts),
            '-postScript', 'AddFallbackSymbols.java',
            str(sym_dir), str(missing_file), str(result_file),
            '-log', str(ghidra_log),
        ]
        proc = subprocess.run(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if proc.returncode != 0 or not result_file.is_file():
            print("  Error: Ghidra AddFallbackSymbols.java failed:", file=sys.stderr)
            tail = '\n'.join(proc.stdout.splitlines()[-40:])
            print(tail, file=sys.stderr)
            return 1

        res = json.loads(result_file.read_text(encoding='utf-8'))

    new_fns = [int(x) for x in res.get('new_functions', [])]
    new_extras = {int(k): [int(v) for v in vals] for k, vals in res.get('new_extras', {}).items()}
    skipped = res.get('skipped', [])

    if skipped:
        print(f"  Ghidra skipped {len(skipped)} candidate(s):")
        for s in skipped:
            print(f"    - {s}")

    if not new_fns and not new_extras:
        print("  No valid new functions or extra entries were recovered; symbols/ left unchanged.")
        return 0

    # Merge into functions.tsv
    fns, _, _ = load_symbols(sym_dir)
    added_fns = 0
    for addr in new_fns:
        if addr not in fns:
            fns[addr] = f'FUN_{addr:08x}'
            added_fns += 1
    if added_fns:
        f_tsv = sym_dir / 'functions.tsv'
        # Preserve the file's existing address width (some maps use unpadded hex such as
        # "401000", others zero-padded "00401000") so adding one entry does not rewrite
        # every line of the map.
        width = 8
        for line in f_tsv.read_text(encoding='utf-8').splitlines()[1:]:
            tok = line.split('\t', 1)[0].strip()
            if tok:
                width = len(tok)
                break
        lines = ['entry\tname\n']
        for addr in sorted(fns.keys()):
            lines.append(f'{addr:0{width}x}\t{fns[addr]}\n')
        f_tsv.write_text(''.join(lines), encoding='utf-8')

    # Merge into extra_entries.json
    e_json = sym_dir / 'extra_entries.json'
    extras_map = {}
    if e_json.is_file():
        extras_map = {int(k): list(map(int, v)) for k, v in json.loads(e_json.read_text(encoding='utf-8')).items()}
    added_extras = 0
    for parent, vals in new_extras.items():
        cur = set(extras_map.get(parent, []))
        for v in vals:
            if v not in cur:
                cur.add(v)
                added_extras += 1
        extras_map[parent] = sorted(cur)
    if added_extras:
        ordered = {str(k): extras_map[k] for k in sorted(extras_map.keys())}
        e_json.write_text(json.dumps(ordered, separators=(',', ':')), encoding='utf-8')

    # Update metadata.json counts
    m_json = sym_dir / 'metadata.json'
    meta_out = dict(meta)
    meta_out['sha256'] = str(meta.get('sha256') or actual_sha).strip().lower()
    meta_out['functions'] = len(fns)
    meta_out['extra_parents'] = len(extras_map)
    m_json.write_text(json.dumps(meta_out, indent=2) + '\n', encoding='utf-8')

    print(
        f"  Updated symbols/{info['sym_dir']}: +{added_fns} function(s) in functions.tsv, "
        f"+{added_extras} entry(ies) in extra_entries.json"
    )
    print("  Next steps:")
    print(f"    1. Rebuild:   ./quick-install.sh --game {info['game_id']}")
    print(f"    2. Reset log: python3 tools/audit_fallbacks.py {target_name} --reset-log")
    print(f"    3. Review:    git diff --stat symbols/{info['sym_dir']}")
    return 0


def audit_target(target_name, args):
    info = TARGETS[target_name]
    sym_dir = REPO_ROOT / 'symbols' / info['sym_dir']
    if not sym_dir.is_dir():
        print(f"Error: symbol directory not found: {sym_dir}", file=sys.stderr)
        return 1

    fns, extra_parent, meta = load_symbols(sym_dir)
    logs_root = Path(getattr(args, 'logs_root', DEFAULT_LOGS_ROOT)).expanduser()
    log_paths, log_mode, log_warning, has_nonempty_legacy = resolve_fallback_logs(
        target_name,
        info,
        meta,
        logs_root=logs_root,
        explicit_log=args.log,
        explicit_exe=args.exe,
    )
    print(f"=== {target_name} (symbols/{info['sym_dir']}) ===")
    if len(log_paths) == 1:
        print(f"  Log: {log_paths[0]}")
    else:
        print(f"  Logs: {', '.join(str(p) for p in log_paths)}")
    if log_mode == 'legacy':
        print("  Note: using legacy fallback_entries.txt (rebuild app to write per-SHA fallback_entries-<sha12>.txt).")
    elif log_mode == 'scoped' and has_nonempty_legacy:
        print("  Note: ignoring legacy fallback_entries.txt (using SHA-scoped log).")
    if log_warning:
        print(f"  Warning: {log_warning}")
    if log_mode == 'missing':
        print(f"  Status: {log_paths[0].name} not found (no Unicorn fallbacks recorded).")
        return 0

    cnt, bad_lines = load_fallback_logs(log_paths)
    total_hits = sum(cnt.values())
    if not cnt:
        names = ', '.join(p.name for p in log_paths)
        print(f"  Status: {names} is empty (0 Unicorn fallbacks).")
        return 0
    min_code = min(fns.keys()) if fns else 0x00400000
    min_code = min(min_code, 0x00400000)
    max_code = (max(fns.keys()) + 0x100000) if fns else 0x02000000

    in_fns = []
    in_extras = []
    missing_text = []
    out_of_image = []

    for addr in sorted(cnt.keys()):
        if addr in fns:
            in_fns.append(addr)
        elif addr in extra_parent:
            in_extras.append(addr)
        elif min_code <= addr <= max_code:
            missing_text.append(addr)
        else:
            out_of_image.append(addr)

    print(
        f"  Hits: {total_hits} total | {len(cnt)} unique"
        + (f" ({bad_lines} malformed lines ignored)" if bad_lines else "")
    )
    print(
        f"  Symbols: {len(fns)} functions, {len(extra_parent)} extra entries "
        f"(code range ~{min_code:#x}..{max_code:#x})"
    )
    print(
        f"  Breakdown: {len(in_fns)} in functions.tsv | {len(in_extras)} in extra_entries.json | "
        f"{len(missing_text)} MISSING in .text | {len(out_of_image)} outside .text"
    )

    report_path = find_emit_report(meta, Path(args.cache_root).expanduser(), args.emit_report)
    if report_path:
        skipped = load_skipped_reasons(report_path)
        print(f"  Emit report: {report_path} ({len(skipped)} skipped functions)")
        reason_uniq = Counter()
        reason_hits = Counter()
        unexplained_mapped = []
        for addr in in_fns:
            if addr in skipped:
                r = skipped[addr]
                reason_uniq[r] += 1
                reason_hits[r] += cnt[addr]
            else:
                unexplained_mapped.append((addr, 'function'))
        for addr in in_extras:
            parent = extra_parent[addr]
            if parent in skipped:
                reason_uniq[skipped[parent]] += 1
                reason_hits[skipped[parent]] += cnt[addr]
            else:
                unexplained_mapped.append((addr, f'extra of {parent:#x}'))
        if reason_uniq:
            print("  Mapped addresses skipped by emit.py (Unsupported reasons):")
            for r, u_cnt in reason_uniq.most_common(args.top):
                print(f"    - {r}: {u_cnt} unique ({reason_hits[r]} hits)")
        if unexplained_mapped:
            print(
                f"  Mapped addresses NOT skipped in current emit_report.json: {len(unexplained_mapped)} "
                "(likely logged by an older build, or an extra_entry skipped during disassembly)"
            )
    else:
        if in_fns or in_extras:
            print(
                "  Emit report: not found in cache (build with --keep-cache or pass --emit-report "
                "to see Unsupported reasons for already-mapped addresses)"
            )

    if missing_text:
        top_missing = sorted(missing_text, key=lambda a: (-cnt[a], a))[:args.top]
        print(f"  Top missing .text addresses (showing {len(top_missing)}/{len(missing_text)}):")
        for addr in top_missing:
            print(f"    - {addr:#010x} ({cnt[addr]}x)")
    else:
        print("  Missing .text addresses: none.")

    if out_of_image:
        lo_o, hi_o = min(out_of_image), max(out_of_image)
        print(
            f"  Outside .text: {len(out_of_image)} unique ({sum(cnt[a] for a in out_of_image)} hits, "
            f"range {lo_o:#x}..{hi_o:#x} — e.g. external DLL or stale log)"
        )

    if args.write_missing:
        out_path = Path(args.write_missing).expanduser()
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(''.join(f'{a:#x}\n' for a in missing_text), encoding='utf-8')
        print(f"  Wrote {len(missing_text)} missing .text address(es) to: {out_path}")

    rc = 0
    if args.update_symbols:
        rc = update_symbols_with_ghidra(target_name, info, sym_dir, meta, missing_text, explicit_exe=args.exe)

    if args.reset_log and rc == 0:
        for p in log_paths:
            p.write_text('', encoding='utf-8')
            print(f"  Cleared log file: {p}")

    return rc


def main():
    valid = sorted(list(TARGETS.keys()) + list(ALIASES.keys()) + ['all'])
    p = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p.add_argument(
        'target',
        choices=valid,
        help="Symbol target to audit (or 'all' to auto-detect editions from SHA-scoped logs and installed apps)",
    )
    p.add_argument('--log', default=None, help='Path to a custom fallback_entries log file')
    p.add_argument(
        '--logs-root',
        default=str(DEFAULT_LOGS_ROOT),
        help='Logs root directory (default: ~/Library/Logs)',
    )
    p.add_argument('--emit-report', default=None, help='Path to emit_report.json from emit.py')
    p.add_argument(
        '--cache-root',
        default=str(DEFAULT_CACHE_ROOT),
        help='MacBeth cache root used to auto-locate emit_report.json (default: ~/Library/Caches/MacBeth)',
    )
    p.add_argument(
        '--write-missing',
        default=None,
        help='Write deduplicated missing .text addresses to a file',
    )
    p.add_argument(
        '--update-symbols',
        action='store_true',
        help='Run Ghidra (-noanalysis) to validate missing .text addresses and merge them into symbols/<target>/',
    )
    p.add_argument(
        '--exe',
        default=None,
        help='Explicit path to game .exe or .app bundle (used with --update-symbols; auto-detected by default)',
    )
    p.add_argument(
        '--reset-log',
        action='store_true',
        help='Truncate matched fallback_entries log(s) after auditing so future sessions start clean',
    )
    p.add_argument('--top', type=int, default=15, help='Max items to list per section (default: 15)')
    args = p.parse_args()

    if args.target == 'all':
        if args.log or args.write_missing or args.emit_report or args.exe:
            p.error("--log, --emit-report, --write-missing, and --exe cannot be combined with 'all'.")
        rc = 0
        for t in select_all_targets(logs_root=args.logs_root):
            rc |= audit_target(t, args)
            print()
        return rc

    target = ALIASES.get(args.target, args.target)
    return audit_target(target, args)


if __name__ == '__main__':
    sys.exit(main())
