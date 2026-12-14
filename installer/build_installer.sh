#!/bin/bash
# Builds "MacBeth Installer.app" (native Apple Silicon macOS GUI wrapper around quick-install.sh).
#
# Output: build/MacBeth Installer.app (ad-hoc signed, self-contained with MacBeth payload).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="${1:-$REPO_ROOT/build}"
APP_NAME="MacBeth Installer"
APP_BUNDLE="$OUT_DIR/$APP_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
PAYLOAD="$RESOURCES/macbeth"

if [ "$(uname -sm)" != "Darwin arm64" ]; then
	echo "error: MacBeth Installer requires Apple Silicon macOS (arm64)." >&2
	exit 1
fi

SDK="$(xcrun --sdk macosx --show-sdk-path)"
CLANG="$(xcrun --sdk macosx --find clang)"
DEPLOY_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/macbeth-installer-build.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

ICON_SRC="$REPO_ROOT/macos/Assets/AppIcon-Installer.png"
if [ ! -f "$ICON_SRC" ]; then
	echo "error: missing installer icon asset at $ICON_SRC" >&2
	exit 1
fi

echo "==> Compiling MacBeth Installer icon from $(basename "$ICON_SRC")..."
SRGB_PROFILE="/System/Library/ColorSync/Profiles/sRGB Profile.icc"
ICONSET="$TMP_DIR/AppIcon.iconset"
mkdir -p "$ICONSET"
for spec in \
	"16:icon_16x16.png" \
	"32:icon_16x16@2x.png" \
	"32:icon_32x32.png" \
	"64:icon_32x32@2x.png" \
	"128:icon_128x128.png" \
	"256:icon_128x128@2x.png" \
	"256:icon_256x256.png" \
	"512:icon_256x256@2x.png" \
	"512:icon_512x512.png" \
	"1024:icon_512x512@2x.png"; do
	px="${spec%%:*}"
	name="${spec#*:}"
	sips --matchTo "$SRGB_PROFILE" -s format png --resampleHeightWidth "$px" "$px" \
		"$ICON_SRC" --out "$ICONSET/$name" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$TMP_DIR/AppIcon.icns"

echo "==> Compiling MacBethInstaller.m + MBTaskRunner.m (arm64, macOS ${DEPLOY_TARGET}+)..."
"$CLANG" -target "arm64-apple-macos${DEPLOY_TARGET}" -isysroot "$SDK" \
	-O2 -fobjc-arc -Wall -Wextra -Wno-deprecated-declarations \
	-I"$SCRIPT_DIR" \
	-framework AppKit -framework UniformTypeIdentifiers -lutil \
	"$SCRIPT_DIR/MacBethInstaller.m" "$SCRIPT_DIR/MBTaskRunner.m" \
	-o "$TMP_DIR/MacBethInstaller"

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES" "$PAYLOAD"

cp "$TMP_DIR/MacBethInstaller" "$MACOS_DIR/MacBethInstaller"
chmod 755 "$MACOS_DIR/MacBethInstaller"
cp "$TMP_DIR/AppIcon.icns" "$RESOURCES/AppIcon.icns"

# Bundle MacBeth repo payload required by quick-install.sh
cp "$REPO_ROOT/quick-install.sh" "$PAYLOAD/quick-install.sh"
chmod 755 "$PAYLOAD/quick-install.sh"
for f in LICENSE README.md; do
	[ -f "$REPO_ROOT/$f" ] && cp "$REPO_ROOT/$f" "$PAYLOAD/$f"
done
if [ ! -f "$REPO_ROOT/upstream/fme/fme.c" ]; then
	echo "error: upstream/fme submodule is empty; run: git submodule update --init upstream/fme" >&2
	exit 1
fi
for d in macos tools symbols upstream patches; do
	if [ -d "$REPO_ROOT/$d" ]; then
		rsync -a --exclude '.git' --exclude '__pycache__' --exclude '*.pyc' --exclude '.DS_Store' \
			"$REPO_ROOT/$d/" "$PAYLOAD/$d/"
	fi
done

COMMIT_FULL="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo 'dev')"
COMMIT_SHA="$(git -C "$REPO_ROOT" rev-parse --short=7 HEAD 2>/dev/null || echo 'dev')"

cat >"$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>MacBeth Installer</string>
	<key>CFBundleExecutable</key>
	<string>MacBethInstaller</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>dev.macbeth.installer</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>MacBeth Installer</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>${COMMIT_SHA}</string>
	<key>MacBethCommitSHA</key>
	<string>${COMMIT_FULL}</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.utilities</string>
	<key>LSMinimumSystemVersion</key>
	<string>${DEPLOY_TARGET}</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
PLIST

printf 'APPL????' >"$CONTENTS/PkgInfo"

echo "==> Ad-hoc signing $APP_BUNDLE..."
xattr -cr "$APP_BUNDLE" 2>/dev/null || true
codesign --force --deep --sign - "$APP_BUNDLE"

echo "==> Built: $APP_BUNDLE"
