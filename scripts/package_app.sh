#!/usr/bin/env bash
# Builds LightBrowser in release mode, wraps it in a .app bundle and packages a .dmg.
# Needs only the Xcode command line tools; no sudo, no system changes.
#
#   scripts/package_app.sh              # native architecture
#   UNIVERSAL=1 scripts/package_app.sh  # arm64 + x86_64
#   VERSION=1.2.3 scripts/package_app.sh
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "error: packaging requires macOS (hdiutil, codesign)" >&2
    exit 1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_NAME="LightBrowser"
BUNDLE_ID="${BUNDLE_ID:-io.github.notaproxy.lightbrowser}"
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"

# Version: explicit, else a vX.Y.Z tag on HEAD, else 0.1.0.
if [[ -z "${VERSION:-}" ]]; then
    TAG="$(git describe --tags --exact-match 2>/dev/null || true)"
    if [[ "$TAG" =~ ^v?([0-9]+(\.[0-9]+){0,2})$ ]]; then
        VERSION="${BASH_REMATCH[1]}"
    else
        VERSION="0.1.0"
    fi
fi
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

ARCH_FLAGS=()
if [[ "${UNIVERSAL:-0}" == "1" ]]; then
    ARCH_FLAGS=(--arch arm64 --arch x86_64)
fi

echo "==> swift build -c release ${ARCH_FLAGS[*]:-}"
swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
BIN_DIR="$(swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"
BINARY="$BIN_DIR/$APP_NAME"
[[ -x "$BINARY" ]] || { echo "error: binary not found at $BINARY" >&2; exit 1; }

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BINARY" "$APP/Contents/MacOS/$APP_NAME"
printf 'APPL????' > "$APP/Contents/PkgInfo"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSSupportsAutomaticTermination</key>
    <false/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <!-- Let the web view open plain http:// pages (e.g. onion services). -->
        <key>NSAllowsArbitraryLoadsInWebContent</key>
        <true/>
    </dict>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>Web site URL</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>http</string>
                <string>https</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist"

# Ad-hoc signature (no developer account needed); required to launch on Apple Silicon.
if command -v codesign >/dev/null 2>&1; then
    echo "==> Ad-hoc signing"
    codesign --force --deep --sign - --timestamp=none "$APP"
    codesign --verify --strict --verbose=2 "$APP"
fi

echo "==> Creating DMG"
DMG="$DIST/$APP_NAME-$VERSION.dmg"
STAGING="$(mktemp -d "${TMPDIR:-/tmp}/lightbrowser-dmg.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
rm -f "$DMG"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGING" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
hdiutil verify "$DMG" >/dev/null
ln -sf "$(basename "$DMG")" "$DIST/$APP_NAME.dmg"

echo "==> Done"
echo "    App: $APP"
echo "    DMG: $DMG"
