#!/usr/bin/env python3
"""Prototype Steam Play compatibility tool manager for MacBeth (macbeth_proton).

Registers MacBeth as a custom Steam Play compatibility tool in Steam for macOS
so Windows-only Bethesda titles (FNV, Oblivion, Skyrim, Fallout 3) can launch
from Steam's native Play button with Steam Auto-Cloud sync and Steam's native
cloud conflict resolution dialog.

Requires Steam Play compatibility tools to be enabled in Steam for macOS
(for example via Bridgeplay / NotProton).

The internal tool ID intentionally contains "proton" ("macbeth_proton") because
Steam for macOS only maps Windows Auto-Cloud rules (WinMyDocuments / Saves) into
steamapps/compatdata/<AppID>/pfx/... when the compatibility tool name contains
"proton".
"""
import argparse
from datetime import datetime
import os
from pathlib import Path
import plistlib
import shutil
import stat
import struct
import sys
import time

TOOL_ID = 'macbeth_proton'
TOOL_DISPLAY_NAME = 'MacBeth (Native Apple Silicon)'

# Matches GAME_PROFILES in tools/build.py and GAME_DIR in macos/FNVOptions.h.
GAMES = {
    'fnv': {
        'appid': '22380',
        'app_name': 'Fallout New Vegas',
        'exe_name': 'FalloutNewVegas',
        'game_dir': 'FalloutNV',
        'cloud': True,
    },
    'oblivion': {
        'appid': '22330',
        'app_name': 'Oblivion',
        'exe_name': 'Oblivion',
        'game_dir': 'Oblivion',
        'cloud': True,
    },
    'skyrim': {
        'appid': '72850',
        'app_name': 'Skyrim',
        'exe_name': 'Skyrim',
        'game_dir': 'Skyrim',
        'cloud': True,
    },
    'fallout3': {
        'appid': '22370',
        'app_name': 'Fallout 3',
        'exe_name': 'Fallout3',
        'game_dir': 'Fallout3',
        'cloud': True,
    },
}

COMPATIBILITYTOOL_VDF = f'''"compatibilitytools"
{{
  "compat_tools"
  {{
    "{TOOL_ID}"
    {{
      "install_path" "."
      "display_name" "{TOOL_DISPLAY_NAME}"
      "from_oslist" "windows"
      "to_oslist" "macos"
    }}
  }}
}}
'''

TOOLMANIFEST_VDF = '''"manifest"
{
  "version" "2"
  "commandline" "/macbeth-proton %verb%"
}
'''

LAUNCHER_SCRIPT = r'''#!/bin/bash
set -euo pipefail

TOOL_DIR="$(cd "$(dirname "$0")" && pwd)"
CONF="$TOOL_DIR/games.conf"
LOG_DIR="$HOME/Library/Logs/MacBeth"
LOG_FILE="$LOG_DIR/macbeth_proton.log"
mkdir -p "$LOG_DIR"

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE"
}

VERB="${1:-run}"
shift || true
TARGET_EXE="${1:-}"

log "invoke verb=$VERB appid=${SteamAppId:-<unset>} compat=${STEAM_COMPAT_DATA_PATH:-<unset>} target=${TARGET_EXE:-<none>}"

case "$VERB" in
    getcompatpath|getnativepath)
        printf '%s\n' "${TARGET_EXE}"
        exit 0
        ;;
    waitforexitandrun|run)
        ;;
    *)
        log "ignoring unsupported verb: $VERB"
        exit 0
        ;;
esac

# Steam runs iscriptevaluator.exe during first-time install/setup; never launch the game for it.
if [[ -n "$TARGET_EXE" ]]; then
    EXE_BASE="$(basename "$TARGET_EXE" | tr '[:upper:]' '[:lower:]')"
    if [[ "$EXE_BASE" == "iscriptevaluator.exe" ]]; then
        log "skipping iscriptevaluator.exe"
        exit 0
    fi
fi

APPID="${SteamAppId:-${SteamGameId:-}}"
if [[ -z "$APPID" ]]; then
    log "error: SteamAppId is not set"
    exit 1
fi

if [[ ! -f "$CONF" ]]; then
    log "error: missing $CONF"
    exit 1
fi

ENTRY=""
while IFS= read -r line; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    IFS=$'\t' read -r cid ckey capp cdir <<< "$line"
    if [[ "$cid" == "$APPID" ]]; then
        ENTRY="$line"
        break
    fi
done < "$CONF"

if [[ -z "$ENTRY" ]]; then
    log "error: AppID $APPID is not registered in $CONF"
    exit 1
fi

IFS=$'\t' read -r _ GAME_KEY APP_PATH GAME_DIR <<< "$ENTRY"
if [[ ! -d "$APP_PATH" ]]; then
    log "error: bundle not found at $APP_PATH"
    exit 1
fi

# Keep the real Saves directory inside the port's Application Support folder and
# point Steam's compatdata Auto-Cloud Saves path at it via symlink.
# Steam for macOS maps WinMyDocuments to "My Documents" inside the compatdata prefix.
if [[ -n "${STEAM_COMPAT_DATA_PATH:-}" && -n "$GAME_DIR" ]]; then
    LOCAL_SAVES="$HOME/Library/Application Support/$GAME_DIR/UserDocuments/My Games/$GAME_DIR/Saves"
    CLOUD_SAVES="$STEAM_COMPAT_DATA_PATH/pfx/drive_c/users/steamuser/My Documents/My Games/$GAME_DIR/Saves"
    if [[ ! -L "$LOCAL_SAVES" ]]; then
        mkdir -p "$LOCAL_SAVES"
        mkdir -p "$(dirname "$CLOUD_SAVES")"
        if [[ -L "$CLOUD_SAVES" ]]; then
            :
        elif [[ -d "$CLOUD_SAVES" ]]; then
            # Steam may have recreated compatdata and downloaded cloud saves here;
            # merge non-destructively into LOCAL_SAVES before replacing with a symlink.
            for f in "$CLOUD_SAVES"/*; do
                [[ -e "$f" ]] || continue
                base="$(basename "$f")"
                [[ "$base" == "steam_autocloud.vdf" ]] && continue
                if [[ ! -e "$LOCAL_SAVES/$base" ]]; then
                    cp -R "$f" "$LOCAL_SAVES/$base"
                fi
            done
            rm -rf "$CLOUD_SAVES"
            ln -s "$LOCAL_SAVES" "$CLOUD_SAVES"
            log "relinked cloud saves: $CLOUD_SAVES -> $LOCAL_SAVES"
        elif [[ ! -e "$CLOUD_SAVES" ]]; then
            ln -s "$LOCAL_SAVES" "$CLOUD_SAVES"
            log "linked cloud saves: $CLOUD_SAVES -> $LOCAL_SAVES"
        fi
    else
        mkdir -p "$CLOUD_SAVES"
    fi
fi

# Resolve CFBundleExecutable from Info.plist so we exec the real binary directly
# (never `open -a`, which exits immediately and breaks Steam playtime + Auto-Cloud upload).
PLIST="$APP_PATH/Contents/Info.plist"
BUNDLE_EXE=""
if [[ -f "$PLIST" ]]; then
    BUNDLE_EXE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$PLIST" 2>/dev/null || true)"
fi
if [[ -z "$BUNDLE_EXE" ]]; then
    log "error: could not read CFBundleExecutable from $PLIST"
    exit 1
fi

BIN="$APP_PATH/Contents/MacOS/$BUNDLE_EXE"
if [[ ! -x "$BIN" ]]; then
    log "error: executable not found or not executable: $BIN"
    exit 1
fi

# If the bundle does not embed GameData and Steam gave us a Windows install path,
# point FNV_ROOT / SKYRIM_ROOT at Steam's install folder to avoid duplicating game files.
if [[ -n "$TARGET_EXE" && ! -d "$APP_PATH/Contents/Resources/GameData" ]]; then
    GAME_ROOT="$(cd "$(dirname "$TARGET_EXE")" 2>/dev/null && pwd || true)"
    if [[ -n "$GAME_ROOT" ]]; then
        export FNV_ROOT="${FNV_ROOT:-$GAME_ROOT}"
        if [[ "$GAME_KEY" == "skyrim" ]]; then
            export SKYRIM_ROOT="${SKYRIM_ROOT:-$GAME_ROOT}"
        fi
    fi
fi

export MACBETH_STEAM_PLAY=1
export SteamAppId="$APPID"
export SteamGameId="${SteamGameId:-$APPID}"
export SteamOverlayGameId="${SteamOverlayGameId:-$APPID}"

log "exec $BIN (game=$GAME_KEY dir=$GAME_DIR root=${FNV_ROOT:-<bundled>})"
exec "$BIN"
'''


def default_steam_root():
    return Path.home() / 'Library/Application Support/Steam'


def compat_tool_dir(steam_root, compat_dir_override=None):
    base = Path(compat_dir_override) if compat_dir_override else (steam_root / 'compatibilitytools.d')
    return base / TOOL_ID


def find_game_app(game_key, explicit_app=None):
    if explicit_app:
        return Path(explicit_app).expanduser().resolve()
    name = GAMES[game_key]['app_name'] + '.app'
    for candidate in (Path.home() / 'Applications' / name, Path('/Applications') / name):
        if candidate.is_dir():
            return candidate
    return Path.home() / 'Applications' / name


def local_saves_path(game_dir):
    return (
        Path.home()
        / 'Library/Application Support'
        / game_dir
        / 'UserDocuments/My Games'
        / game_dir
        / 'Saves'
    )


def documents_saves_path(game_dir):
    return Path.home() / 'Documents/My Games' / game_dir / 'Saves'


def compat_saves_path(steam_root, appid, game_dir):
    # Steam for macOS maps WinMyDocuments to "My Documents" inside compatdata/<AppID>/pfx.
    return (
        steam_root
        / 'steamapps/compatdata'
        / str(appid)
        / 'pfx/drive_c/users/steamuser/My Documents/My Games'
        / game_dir
        / 'Saves'
    )


def load_games_conf(conf_path):
    entries = {}
    if not conf_path.is_file():
        return entries
    for raw in conf_path.read_text(encoding='utf-8').splitlines():
        line = raw.strip()
        if not line or line.startswith('#'):
            continue
        parts = line.split('\t')
        if len(parts) >= 4:
            appid, game_key, app_path, game_dir = parts[:4]
            entries[appid] = {
                'appid': appid,
                'game_key': game_key,
                'app_path': app_path,
                'game_dir': game_dir,
            }
    return entries


def save_games_conf(conf_path, entries):
    lines = [
        '# MacBeth Steam Play registry (tab-separated: appid, game_key, app_path, game_dir)',
    ]
    for appid in sorted(entries.keys(), key=lambda x: int(x) if x.isdigit() else 0):
        e = entries[appid]
        lines.append(f"{e['appid']}\t{e['game_key']}\t{e['app_path']}\t{e['game_dir']}")
    conf_path.write_text('\n'.join(lines) + '\n', encoding='utf-8')


def install_tool(steam_root, compat_dir_override=None):
    tdir = compat_tool_dir(steam_root, compat_dir_override)
    tdir.mkdir(parents=True, exist_ok=True)
    (tdir / 'compatibilitytool.vdf').write_text(COMPATIBILITYTOOL_VDF, encoding='utf-8')
    (tdir / 'toolmanifest.vdf').write_text(TOOLMANIFEST_VDF, encoding='utf-8')
    script_path = tdir / 'macbeth-proton'
    script_path.write_text(LAUNCHER_SCRIPT, encoding='utf-8')
    script_path.chmod(script_path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    conf_path = tdir / 'games.conf'
    if not conf_path.exists():
        save_games_conf(conf_path, {})
    return tdir


def read_appinfo_entry(steam_root, target_appid):
    """Read common/config/depots metadata for target_appid from Steam's appcache/appinfo.vdf."""
    p = steam_root / 'appcache/appinfo.vdf'
    if not p.is_file():
        return None
    data = p.read_bytes()
    if len(data) < 16:
        return None
    magic, _ = struct.unpack_from('<II', data, 0)
    pos = 8
    strings = None
    if magic == 0x07564429:
        str_off, = struct.unpack_from('<Q', data, 8)
        pos = 16
        cnt, = struct.unpack_from('<I', data, str_off)
        spos = str_off + 4
        strings = []
        for _ in range(cnt):
            end = data.index(b'\x00', spos)
            strings.append(data[spos:end].decode('utf-8', 'replace'))
            spos = end + 1

    def read_str(off):
        if strings is not None:
            idx, = struct.unpack_from('<I', data, off)
            return strings[idx], off + 4
        end = data.index(b'\x00', off)
        return data[off:end].decode('utf-8', 'replace'), end + 1

    def parse_bvdf(off):
        d = {}
        while True:
            t = data[off]
            off += 1
            if t == 8:
                return d, off
            k, off = read_str(off)
            if t == 0:
                v, off = parse_bvdf(off)
            elif t == 1:
                end = data.index(b'\x00', off)
                v = data[off:end].decode('utf-8', 'replace')
                off = end + 1
            elif t == 2:
                v, = struct.unpack_from('<I', data, off)
                off += 4
            elif t == 3:
                v, = struct.unpack_from('<f', data, off)
                off += 4
            elif t == 7:
                v, = struct.unpack_from('<Q', data, off)
                off += 8
            else:
                raise ValueError(f'Unknown binary VDF type {t} at offset {off}')
            d[k] = v

    target_int = int(target_appid)
    hdr_len = 4 + 4 + 4 + 4 + 8 + 20 + 4 + (20 if magic >= 0x07564428 else 0)
    while pos < len(data) - 4:
        appid, = struct.unpack_from('<I', data, pos)
        if appid == 0:
            break
        size, = struct.unpack_from('<I', data, pos + 4)
        entry_end = pos + 8 + size
        if appid == target_int:
            kv, _ = parse_bvdf(pos + hdr_len)
            return kv.get('appinfo', kv)
        pos = entry_end
    return None


def create_stub_manifest(steam_root, game_key, appid, language='english', force=False):
    """Create a minimal Steam appmanifest_<appid>.acf + stub install dir so Steam shows Play without downloading."""
    info = GAMES[game_key]
    steamapps = steam_root / 'steamapps'
    steamapps.mkdir(parents=True, exist_ok=True)
    manifest_path = steamapps / f'appmanifest_{appid}.acf'
    if manifest_path.exists() and not force:
        print(f"Manifest already exists: {manifest_path} (use --force to overwrite)")
        return manifest_path

    appinfo = read_appinfo_entry(steam_root, appid)
    if not appinfo:
        raise RuntimeError(
            f"Could not find AppID {appid} in {steam_root / 'appcache/appinfo.vdf'}. "
            "Open Steam once while logged into an account that owns the game first."
        )

    common = appinfo.get('common', {})
    config = appinfo.get('config', {})
    depots = appinfo.get('depots', {})
    name = str(common.get('name') or info['app_name'])
    installdir = str(config.get('installdir') or info['app_name'])
    buildid = str(depots.get('branches', {}).get('public', {}).get('buildid') or '0')

    installed_depots = []
    for dk, dv in depots.items():
        if not (dk.isdigit() and isinstance(dv, dict)):
            continue
        cfg = dv.get('config', {}) if isinstance(dv.get('config'), dict) else {}
        lang = str(cfg.get('language') or '').lower()
        if lang and lang != language.lower():
            continue
        pub_m = dv.get('manifests', {}).get('public') if isinstance(dv.get('manifests'), dict) else None
        gid = pub_m.get('gid') if isinstance(pub_m, dict) else pub_m
        sz = pub_m.get('size') if isinstance(pub_m, dict) else None
        if gid:
            installed_depots.append((dk, str(gid), str(sz or 0)))

    # Ensure steamapps/common/<installdir> and primary launch executable stub exist.
    game_install_dir = steamapps / 'common' / installdir
    game_install_dir.mkdir(parents=True, exist_ok=True)
    launch_cfg = config.get('launch', {}) if isinstance(config.get('launch'), dict) else {}
    touched = []
    for entry in launch_cfg.values():
        if not isinstance(entry, dict):
            continue
        exe_rel = str(entry.get('executable') or '').replace('\\', '/').lstrip('/')
        if not exe_rel:
            continue
        stub = game_install_dir / exe_rel
        stub.parent.mkdir(parents=True, exist_ok=True)
        if not stub.exists():
            stub.touch()
            touched.append(exe_rel)

    now = str(int(time.time()))
    depot_blocks = []
    for dk, gid, sz in sorted(installed_depots, key=lambda x: int(x[0])):
        depot_blocks.append(
            f'\t\t"{dk}"\n\t\t{{\n\t\t\t"manifest"\t\t"{gid}"\n\t\t\t"size"\t\t"{sz}"\n\t\t}}'
        )
    depots_section = '\n'.join(depot_blocks)

    acf = (
        '"AppState"\n'
        '{\n'
        f'\t"appid"\t\t"{appid}"\n'
        '\t"Universe"\t\t"1"\n'
        f'\t"name"\t\t"{name}"\n'
        '\t"StateFlags"\t\t"4"\n'
        f'\t"installdir"\t\t"{installdir}"\n'
        f'\t"LastUpdated"\t\t"{now}"\n'
        '\t"SizeOnDisk"\t\t"0"\n'
        '\t"StagingSize"\t\t"0"\n'
        f'\t"buildid"\t\t"{buildid}"\n'
        '\t"DownloadType"\t\t"1"\n'
        '\t"UpdateResult"\t\t"0"\n'
        '\t"BytesToDownload"\t\t"0"\n'
        '\t"BytesDownloaded"\t\t"0"\n'
        '\t"BytesToStage"\t\t"0"\n'
        '\t"BytesStaged"\t\t"0"\n'
        f'\t"TargetBuildID"\t\t"{buildid}"\n'
        '\t"AutoUpdateBehavior"\t\t"1"\n'
        '\t"AllowOtherDownloadsWhileRunning"\t\t"0"\n'
        '\t"ScheduledAutoUpdate"\t\t"0"\n'
        '\t"InstalledDepots"\n'
        '\t{\n'
        f'{depots_section}\n'
        '\t}\n'
        '\t"UserConfig"\n'
        '\t{\n'
        f'\t\t"language"\t\t"{language}"\n'
        '\t}\n'
        '\t"MountedConfig"\n'
        '\t{\n'
        f'\t\t"language"\t\t"{language}"\n'
        '\t}\n'
        '}\n'
    )
    manifest_path.write_text(acf, encoding='utf-8')
    print(f"Created stub manifest: {manifest_path} (buildid={buildid}, {len(installed_depots)} depots)")
    if touched:
        print(f"Created stub launch executable(s) in {game_install_dir}: {', '.join(touched)}")
    print("Note: Quit Steam completely and reopen it so Steam loads the new manifest.")
    return manifest_path


def _list_save_items(directory):
    if not directory.is_dir():
        return []
    return [
        p for p in sorted(directory.iterdir(), key=lambda x: x.name.lower())
        if not p.name.startswith('.') and p.name.lower() != 'steam_autocloud.vdf'
    ]


def _files_identical(src, dst):
    if not (src.is_file() and dst.is_file()):
        return False
    try:
        if src.stat().st_size != dst.stat().st_size:
            return False
        return src.read_bytes() == dst.read_bytes()
    except OSError:
        return False


def _unique_conflict_dest(dst_dir, item):
    if item.is_dir() or not item.suffix:
        base, suffix = item.name, ''
    else:
        base, suffix = item.stem, item.suffix
    cand = dst_dir / f'{base}.local{suffix}'
    idx = 2
    while cand.exists():
        cand = dst_dir / f'{base}.local-{idx}{suffix}'
        idx += 1
    return cand


def _merge_save_items(src_dir, dst_dir, rename_conflicts=True):
    """Copy non-hidden save entries from src_dir into dst_dir without overwriting existing saves."""
    copied = 0
    skipped = 0
    renamed = []
    for item in _list_save_items(src_dir):
        dst = dst_dir / item.name
        if dst.exists():
            if _files_identical(item, dst):
                skipped += 1
                continue
            if not rename_conflicts:
                skipped += 1
                continue
            dst = _unique_conflict_dest(dst_dir, item)
            renamed.append((item.name, dst.name))
        if item.is_dir():
            shutil.copytree(item, dst)
        else:
            shutil.copy2(item, dst)
        copied += 1
    return copied, skipped, renamed


def _print_merge_summary(prefix, copied, skipped, renamed):
    parts = [f"{copied} copied"]
    if skipped:
        parts.append(f"{skipped} already identical")
    if renamed:
        parts.append(f"{len(renamed)} renamed to avoid overwriting")
    print(f"{prefix} ({', '.join(parts)})")
    for orig, new_name in renamed:
        print(f"  - conflict preserved: {orig} -> {new_name}")


def _handle_documents_saves(game_key, appid, game_dir, target, migrated_any, import_documents_saves):
    docs_saves = documents_saves_path(game_dir)
    try:
        if not docs_saves.is_dir():
            if import_documents_saves:
                print(f"No saves directory found at {docs_saves} to import.")
            return
        if docs_saves.resolve() == target.resolve():
            return
        docs_items = _list_save_items(docs_saves)
    except OSError:
        if import_documents_saves:
            print(f"Could not read {docs_saves} (permission denied or unavailable).", file=sys.stderr)
        return

    if import_documents_saves:
        if not docs_items:
            print(f"No saves found in {docs_saves} to import.")
            return
        copied, skipped, renamed = _merge_save_items(docs_saves, target, rename_conflicts=True)
        _print_merge_summary(f"Imported saves from {docs_saves} into compatdata", copied, skipped, renamed)
    elif not migrated_any and docs_items:
        print(
            f"Note: Found {len(docs_items)} save item(s) in {docs_saves} "
            "(for example from a previous Wine/CrossOver install)."
        )
        print("      To import them into Steam compatdata, run:")
        print(f"        python3 tools/steam_play.py link-saves {game_key} --appid {appid} --import-documents-saves")


def _latest_backup_saves_dir(local):
    parent = local.parent
    if not parent.is_dir():
        return None
    backups = sorted(
        (p for p in parent.iterdir() if p.is_dir() and p.name.startswith('Saves.local-backup-')),
        key=lambda p: p.name,
        reverse=True,
    )
    for cand in backups:
        if _list_save_items(cand):
            return cand
    return None


def _restore_from_backup_if_empty(local, dst):
    if _list_save_items(dst):
        return False
    backup = _latest_backup_saves_dir(local)
    if not backup:
        return False
    copied, skipped, renamed = _merge_save_items(backup, dst, rename_conflicts=True)
    if copied or skipped:
        _print_merge_summary(f"Restored saves from {backup.name} into {dst}", copied, skipped, renamed)
        return True
    return False


def link_saves(steam_root, game_key, appid, no_backup=False, import_documents_saves=False):
    # Real saves always live in the port's Application Support folder (`local`), and Steam's
    # compatdata Saves path (`compat`) is a symlink pointing to `local`. That way local saves
    # never have to be moved out of the port folder and survive Steam wiping compatdata.
    _ = no_backup  # kept for CLI backwards compatibility
    info = GAMES[game_key]
    game_dir = info['game_dir']
    if not info['cloud']:
        print(
            f"Note: {info['app_name']} (AppID {appid}) does not have Steam Cloud enabled on Steam. "
            f"Linking saves to compatdata is still allowed, but Steam will not upload them.",
            file=sys.stderr,
        )

    compat_root = steam_root / 'steamapps/compatdata' / str(appid)
    existed_before = compat_root.exists()
    compat = compat_saves_path(steam_root, appid, game_dir)
    local = local_saves_path(game_dir)

    local.parent.mkdir(parents=True, exist_ok=True)
    compat.parent.mkdir(parents=True, exist_ok=True)

    migrated_any = False

    # Step 1: Ensure `local` is a real directory. If it was a legacy MacBeth symlink
    # (local -> compat or another dir), migrate its target's saves back into a real `local` dir.
    if local.is_symlink():
        cur_raw = Path(os.readlink(local))
        cur = (local.parent / cur_raw).resolve() if not cur_raw.is_absolute() else cur_raw.resolve()
        local.unlink()
        local.mkdir(parents=True, exist_ok=True)
        if cur.is_dir():
            copied, skipped, renamed = _merge_save_items(cur, local, rename_conflicts=True)
            if copied or skipped:
                migrated_any = True
                _print_merge_summary(f"Migrated saves from legacy symlink target {cur} into {local}", copied, skipped, renamed)
    elif local.exists() and not local.is_dir():
        raise RuntimeError(f"Expected directory or symlink at {local}, found file")
    else:
        local.mkdir(parents=True, exist_ok=True)

    if _restore_from_backup_if_empty(local, local):
        migrated_any = True

    # Step 2: Ensure `compat` is a symlink pointing to `local`, merging any cloud saves first.
    if compat.is_symlink():
        cur_raw = Path(os.readlink(compat))
        cur = (compat.parent / cur_raw).resolve() if not cur_raw.is_absolute() else cur_raw.resolve()
        if cur == local.resolve():
            print(f"Saves already linked: {compat} -> {local}")
            local_items = _list_save_items(local)
            _handle_documents_saves(
                game_key, appid, game_dir, local,
                migrated_any=migrated_any or bool(local_items),
                import_documents_saves=import_documents_saves,
            )
            return
        if cur.is_dir():
            copied, skipped, renamed = _merge_save_items(cur, local, rename_conflicts=True)
            if copied or skipped:
                migrated_any = True
                _print_merge_summary(f"Merged saves from previous compat symlink {cur} into {local}", copied, skipped, renamed)
        compat.unlink()
    elif compat.is_dir():
        existing_compat = _list_save_items(compat)
        if existing_compat:
            copied, skipped, renamed = _merge_save_items(compat, local, rename_conflicts=True)
            if copied or skipped:
                migrated_any = True
                _print_merge_summary(f"Merged compatdata saves into {local}", copied, skipped, renamed)
        shutil.rmtree(compat)
    elif compat.exists():
        raise RuntimeError(f"Expected directory or symlink at {compat}, found file")

    compat.symlink_to(local)
    print(f"Linked saves: {compat} -> {local}")
    local_items = _list_save_items(local)
    _handle_documents_saves(
        game_key, appid, game_dir, local,
        migrated_any=migrated_any or bool(local_items),
        import_documents_saves=import_documents_saves,
    )
    if not existed_before:
        print(
            "Tip: compatdata did not exist yet. Launch the game once from Steam with "
            f"'{TOOL_DISPLAY_NAME}' selected so Steam downloads any existing Steam Cloud saves."
        )


def unlink_saves(steam_root, game_key, appid=None):
    info = GAMES[game_key]
    game_dir = info['game_dir']
    appid = str(appid or info['appid']).strip()
    local = local_saves_path(game_dir)
    compat = compat_saves_path(steam_root, appid, game_dir)
    did_any = False

    if compat.is_symlink():
        compat.unlink()
        print(f"Removed compatdata symlink: {compat} (local saves preserved in {local})")
        did_any = True

    # Also clean up legacy layout where local Saves/ was a symlink pointing to compatdata.
    if local.is_symlink():
        target = local.resolve()
        local.unlink()
        local.mkdir(parents=True, exist_ok=True)
        copied = 0
        if target.is_dir():
            copied, _, _ = _merge_save_items(target, local, rename_conflicts=False)
        _restore_from_backup_if_empty(local, local)
        print(f"Unlinked legacy local symlink and copied {copied} item(s) back to {local}")
        did_any = True

    if not did_any:
        print(f"Saves are not symlinked ({compat}). Nothing to do.")


def cmd_install(args):
    tdir = install_tool(args.steam_root, args.compat_dir)
    print(f"Installed Steam Play compatibility tool '{TOOL_ID}' at:\n  {tdir}")
    print("\nNext steps:")
    print("  1. Restart Steam (with Steam Play enabled on macOS, e.g. via Bridgeplay/NotProton).")
    print("  2. Register a game: python3 tools/steam_play.py add skyrim --create-manifest --link-saves")
    print(f"  3. In Steam -> Game -> Properties -> Compatibility -> Force '{TOOL_DISPLAY_NAME}'.")


def cmd_add(args):
    info = GAMES[args.game]
    appid = str(args.appid or info['appid']).strip()
    app_path = find_game_app(args.game, args.app)
    if not app_path.is_dir():
        print(f"Warning: {app_path} does not exist yet (registering path anyway).", file=sys.stderr)
    else:
        plist = app_path / 'Contents/Info.plist'
        if plist.is_file():
            with plist.open('rb') as f:
                exe = plistlib.load(f).get('CFBundleExecutable', '')
            if not (app_path / 'Contents/MacOS' / exe).is_file():
                print(f"Warning: bundle executable missing inside {app_path}", file=sys.stderr)

    tdir = install_tool(args.steam_root, args.compat_dir)
    conf_path = tdir / 'games.conf'
    entries = load_games_conf(conf_path)
    entries[appid] = {
        'appid': appid,
        'game_key': args.game,
        'app_path': str(app_path),
        'game_dir': info['game_dir'],
    }
    save_games_conf(conf_path, entries)
    print(f"Registered {info['app_name']} (AppID {appid}) -> {app_path}")
    if args.create_manifest:
        create_stub_manifest(args.steam_root, args.game, appid, language=args.language, force=args.force)
    if args.link_saves:
        link_saves(
            args.steam_root, args.game, appid,
            no_backup=args.no_backup,
            import_documents_saves=args.import_documents_saves,
        )


def cmd_remove(args):
    info = GAMES[args.game]
    appid = str(args.appid or info['appid']).strip()
    tdir = compat_tool_dir(args.steam_root, args.compat_dir)
    conf_path = tdir / 'games.conf'
    entries = load_games_conf(conf_path)
    if appid in entries:
        del entries[appid]
        save_games_conf(conf_path, entries)
        print(f"Removed {info['app_name']} (AppID {appid}) from {conf_path}")
    else:
        print(f"{info['app_name']} (AppID {appid}) was not registered.")
    if args.unlink_saves:
        unlink_saves(args.steam_root, args.game, appid)


def cmd_create_manifest(args):
    appid = str(args.appid or GAMES[args.game]['appid']).strip()
    create_stub_manifest(args.steam_root, args.game, appid, language=args.language, force=args.force)


def cmd_link_saves(args):
    appid = str(args.appid or GAMES[args.game]['appid']).strip()
    link_saves(
        args.steam_root, args.game, appid,
        no_backup=args.no_backup,
        import_documents_saves=args.import_documents_saves,
    )


def cmd_unlink_saves(args):
    appid = str(args.appid or GAMES[args.game]['appid']).strip()
    unlink_saves(args.steam_root, args.game, appid)


def cmd_status(args):
    tdir = compat_tool_dir(args.steam_root, args.compat_dir)
    installed = (tdir / 'compatibilitytool.vdf').is_file() and (tdir / 'macbeth-proton').is_file()
    print(f"Steam root:  {args.steam_root}")
    print(f"Compat tool: {tdir} ({'installed' if installed else 'not installed'})")
    entries = load_games_conf(tdir / 'games.conf')
    print("\nGames:")
    for key, info in GAMES.items():
        appid = info['appid']
        entry = entries.get(appid)
        reg = f"registered -> {entry['app_path']}" if entry else 'not registered'
        manifest = args.steam_root / f'steamapps/appmanifest_{appid}.acf'
        manifest_state = 'present' if manifest.is_file() else 'missing'
        local = local_saves_path(info['game_dir'])
        compat = compat_saves_path(args.steam_root, appid, info['game_dir'])
        if compat.is_symlink():
            target = Path(os.readlink(compat))
            save_state = f"compat symlink -> {target}" + ('' if target.exists() else ' [BROKEN]')
        elif local.is_symlink():
            target = Path(os.readlink(local))
            save_state = f"legacy local symlink -> {target}" + ('' if target.exists() else ' [BROKEN]')
        elif local.is_dir():
            save_state = f"local ({local})"
        else:
            save_state = 'none yet'
        cloud_tag = 'Steam Cloud' if info['cloud'] else 'No Steam Cloud'
        print(f"  - {key:8s} (AppID {appid}, {cloud_tag}): {reg}")
        print(f"      manifest: {manifest_state} | saves: {save_state}")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--steam-root', type=Path, default=default_steam_root(),
                   help='Steam data directory (default: ~/Library/Application Support/Steam)')
    p.add_argument('--compat-dir', type=Path, default=None,
                   help='Override compatibilitytools.d directory (e.g. /usr/local/share/steam/compatibilitytools.d)')
    sub = p.add_subparsers(dest='cmd', required=True)

    sp_inst = sub.add_parser('install', help='Install or update macbeth_proton in compatibilitytools.d')
    sp_inst.set_defaults(func=cmd_install)

    sp_add = sub.add_parser('add', help='Register a MacBeth game with macbeth_proton')
    sp_add.add_argument('game', choices=sorted(GAMES.keys()))
    sp_add.add_argument('--app', type=Path, default=None, help='Path to the built .app bundle')
    sp_add.add_argument('--appid', default=None, help='Override Steam AppID (e.g. 22300 for Fallout 3 non-GOTY)')
    sp_add.add_argument('--create-manifest', action='store_true',
                        help='Also create stub appmanifest_<appid>.acf so Steam shows Play without downloading')
    sp_add.add_argument('--language', default='english',
                        help='Steam depot language for --create-manifest (default: english)')
    sp_add.add_argument('--force', action='store_true',
                        help='Overwrite existing appmanifest_<appid>.acf when used with --create-manifest')
    sp_add.add_argument('--link-saves', action='store_true', help='Also symlink Steam compatdata Saves/ to local Saves/')
    sp_add.add_argument('--no-backup', action='store_true',
                        help='Kept for backwards compatibility (local saves stay in place)')
    sp_add.add_argument('--import-documents-saves', action='store_true',
                        help='Also copy saves from ~/Documents/My Games/<Game>/Saves into local Saves/')
    sp_add.set_defaults(func=cmd_add)

    sp_rm = sub.add_parser('remove', help='Unregister a MacBeth game from macbeth_proton')
    sp_rm.add_argument('game', choices=sorted(GAMES.keys()))
    sp_rm.add_argument('--appid', default=None, help='Override Steam AppID')
    sp_rm.add_argument('--unlink-saves', action='store_true', help='Also remove Steam compatdata Saves/ symlink')
    sp_rm.set_defaults(func=cmd_remove)

    sp_manifest = sub.add_parser('create-manifest',
                                 help='Create stub appmanifest_<appid>.acf from local appinfo.vdf (no download)')
    sp_manifest.add_argument('game', choices=sorted(GAMES.keys()))
    sp_manifest.add_argument('--appid', default=None, help='Override Steam AppID')
    sp_manifest.add_argument('--language', default='english', help='Steam depot language (default: english)')
    sp_manifest.add_argument('--force', action='store_true', help='Overwrite existing appmanifest_<appid>.acf')
    sp_manifest.set_defaults(func=cmd_create_manifest)

    sp_link = sub.add_parser('link-saves', help='Symlink Steam compatdata Saves/ to local Saves/')
    sp_link.add_argument('game', choices=sorted(GAMES.keys()))
    sp_link.add_argument('--appid', default=None, help='Override Steam AppID')
    sp_link.add_argument('--no-backup', action='store_true',
                         help='Kept for backwards compatibility (local saves stay in place)')
    sp_link.add_argument('--import-documents-saves', action='store_true',
                         help='Also copy saves from ~/Documents/My Games/<Game>/Saves into local Saves/')
    sp_link.set_defaults(func=cmd_link_saves)

    sp_unlink = sub.add_parser('unlink-saves', help='Remove Steam compatdata Saves/ symlink (keeps local saves)')
    sp_unlink.add_argument('game', choices=sorted(GAMES.keys()))
    sp_unlink.add_argument('--appid', default=None, help='Override Steam AppID')
    sp_unlink.set_defaults(func=cmd_unlink_saves)

    sp_status = sub.add_parser('status', help='Show installation, registered games, and save-link status')
    sp_status.set_defaults(func=cmd_status)

    args = p.parse_args()
    args.func(args)


if __name__ == '__main__':
    main()
