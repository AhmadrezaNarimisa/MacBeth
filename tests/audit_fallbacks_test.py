"""Tests for SHA-scoped fallback log resolution and edition auto-detection in tools/audit_fallbacks.py."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools'))

import audit_fallbacks as af


def make_fake_exe(path: Path, payload: bytes) -> str:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(payload)
    return hashlib.sha256(payload).hexdigest().lower()


def test_metadata_shas_includes_all_variants():
    meta = {
        'sha256': 'AAAA111122223333444455556666777788889999aaaabbbbccccddddeeeeffff',
        'sha256_steamless_cli': 'bbbb111122223333444455556666777788889999aaaabbbbccccddddeeeeffff',
        'compatible_sha256': [
            'cccc111122223333444455556666777788889999aaaabbbbccccddddeeeeffff',
            'aaaa111122223333444455556666777788889999aaaabbbbccccddddeeeeffff',
        ],
    }
    shas = af.metadata_shas(meta)
    assert len(shas) == 3, shas
    assert shas[0].startswith('aaaa11112222')
    assert shas[1].startswith('bbbb11112222')
    assert shas[2].startswith('cccc11112222')

    # Verify real repository metadata includes Oblivion's compatible_sha256 and Skyrim's CLI hash.
    obl_shas = af.metadata_shas(af.load_target_metadata('oblivion-steam'))
    assert len(obl_shas) >= 2, obl_shas
    sky_shas = af.metadata_shas(af.load_target_metadata('skyrim'))
    assert len(sky_shas) >= 2, sky_shas


def test_scoped_logs_isolate_steam_and_gog():
    with tempfile.TemporaryDirectory() as tmp_str:
        tmp = Path(tmp_str)
        logs_root = tmp / 'Logs'
        obl_dir = logs_root / 'Oblivion'
        obl_dir.mkdir(parents=True)

        steam_meta = af.load_target_metadata('oblivion-steam')
        gog_meta = af.load_target_metadata('oblivion-gog')
        steam_shas = af.metadata_shas(steam_meta)
        gog_shas = af.metadata_shas(gog_meta)

        steam_log = obl_dir / f'fallback_entries-{steam_shas[0][:12]}.txt'
        steam_compat_log = obl_dir / f'fallback_entries-{steam_shas[1][:12]}.txt'
        gog_log = obl_dir / f'fallback_entries-{gog_shas[0][:12]}.txt'
        legacy_log = obl_dir / 'fallback_entries.txt'

        steam_log.write_text('0x401000\n', encoding='utf-8')
        steam_compat_log.write_text('0x402000\n', encoding='utf-8')
        gog_log.write_text('0x501000\n', encoding='utf-8')
        legacy_log.write_text('0x999999\n', encoding='utf-8')

        paths, mode, warn, has_legacy = af.resolve_fallback_logs(
            'oblivion-steam', af.TARGETS['oblivion-steam'], steam_meta,
            logs_root=logs_root, exe_finder=lambda info, exp=None: None,
        )
        assert mode == 'scoped', mode
        assert warn is None, warn
        assert has_legacy is True
        assert paths == [steam_log, steam_compat_log], paths

        paths_gog, mode_gog, warn_gog, has_legacy_gog = af.resolve_fallback_logs(
            'oblivion-gog', af.TARGETS['oblivion-gog'], gog_meta,
            logs_root=logs_root, exe_finder=lambda info, exp=None: None,
        )
        assert mode_gog == 'scoped', mode_gog
        assert warn_gog is None, warn_gog
        assert has_legacy_gog is True
        assert paths_gog == [gog_log], paths_gog

        # select_all_targets should pick BOTH oblivion-gog and oblivion-steam when both logs exist.
        selected = af.select_all_targets(logs_root=logs_root, exe_finder=lambda info, exp=None: None)
        assert 'oblivion-gog' in selected and 'oblivion-steam' in selected, selected


def test_legacy_fallback_warns_on_edition_mismatch():
    with tempfile.TemporaryDirectory() as tmp_str:
        tmp = Path(tmp_str)
        logs_root = tmp / 'Logs'
        sym_root = tmp / 'symbols'
        (logs_root / 'FalloutNV').mkdir(parents=True)
        legacy_log = logs_root / 'FalloutNV' / 'fallback_entries.txt'
        legacy_log.write_text('0x401000\n', encoding='utf-8')

        gog_exe = tmp / 'FalloutNV.exe'
        gog_sha = make_fake_exe(gog_exe, b'fake-fnv-gog-binary')
        steam_sha = hashlib.sha256(b'fake-fnv-steam-binary').hexdigest().lower()

        for sym_dir, sha in (('fnv', gog_sha), ('fnv-steam', steam_sha)):
            d = sym_root / sym_dir
            d.mkdir(parents=True)
            (d / 'metadata.json').write_text(json.dumps({'sha256': sha}), encoding='utf-8')

        paths, mode, warn, _ = af.resolve_fallback_logs(
            'fnv-steam', af.TARGETS['fnv-steam'], {'sha256': steam_sha},
            logs_root=logs_root, symbols_root=sym_root,
            exe_finder=lambda info, exp=None: gog_exe if info['game_id'] == 'fnv' else None,
        )
        assert mode == 'legacy', mode
        assert paths == [legacy_log], paths
        assert warn and 'matches fnv (not fnv-steam)' in warn, warn

        # And select_all_targets should detect fnv (GOG) from the installed exe even before rebuild.
        selected = af.select_all_targets(
            logs_root=logs_root, symbols_root=sym_root,
            exe_finder=lambda info, exp=None: gog_exe if info['game_id'] == 'fnv' else None,
        )
        assert 'fnv' in selected and 'fnv-steam' not in selected, selected


def test_cli_reset_log_only_clears_target_edition():
    with tempfile.TemporaryDirectory() as tmp_str:
        tmp = Path(tmp_str)
        logs_root = tmp / 'Logs'
        fnv_dir = logs_root / 'FalloutNV'
        fnv_dir.mkdir(parents=True)

        gog_sha = af.metadata_shas(af.load_target_metadata('fnv'))[0]
        steam_sha = af.metadata_shas(af.load_target_metadata('fnv-steam'))[0]

        gog_log = fnv_dir / f'fallback_entries-{gog_sha[:12]}.txt'
        steam_log = fnv_dir / f'fallback_entries-{steam_sha[:12]}.txt'
        gog_log.write_text('0x401000\n', encoding='utf-8')
        steam_log.write_text('0x402000\n', encoding='utf-8')

        res = subprocess.run(
            [sys.executable, str(ROOT / 'tools/audit_fallbacks.py'), 'fnv',
             '--logs-root', str(logs_root), '--reset-log'],
            capture_output=True, text=True, timeout=30,
        )
        assert res.returncode == 0, (res.stdout, res.stderr)
        assert gog_log.read_text(encoding='utf-8') == ''
        assert steam_log.read_text(encoding='utf-8') == '0x402000\n'


if __name__ == '__main__':
    test_metadata_shas_includes_all_variants()
    test_scoped_logs_isolate_steam_and_gog()
    test_legacy_fallback_warns_on_edition_mismatch()
    test_cli_reset_log_only_clears_target_edition()
    print('PASS: audit_fallbacks SHA-scoped logs, edition detection, legacy warnings, and reset-log')
