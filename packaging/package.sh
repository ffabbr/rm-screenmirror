#!/bin/bash
# Builds "reMarkable Mirror.app" (release) and a styled DMG installer.
# Usage: packaging/package.sh [version]
set -euo pipefail

VERSION="${1:-1.0.0}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
export PATH="/opt/homebrew/bin:$PATH"

APP_NAME="reMarkable Mirror"
EXE="RmMirror"
BUNDLE_ID="dev.fabian.rmmirror"
VOL="$APP_NAME Installer"

echo "==> Cross-compiling capture agent (linux/arm/v7)"
mkdir -p build mac/Sources/RmMirror/Resources
GOOS=linux GOARCH=arm GOARM=7 CGO_ENABLED=0 \
    go build -C agent -trimpath -ldflags="-s -w" -o ../build/rm-agent .
cp build/rm-agent mac/Sources/RmMirror/Resources/rm-agent

# SwiftPM's default build engine links through `clang --sysroot`, which leaves
# the SDK version in LC_BUILD_VERSION at the deployment target (14.0). AppKit
# reads that field to decide which look an app was written for, so the app got
# the macOS 14 appearance on newer systems. -isysroot makes the linker record
# the real SDK.
SDK_FLAGS=(-Xswiftc -Xclang-linker -Xswiftc -isysroot
           -Xswiftc -Xclang-linker -Xswiftc "$(xcrun --show-sdk-path)")
swift build --package-path mac -c release "${SDK_FLAGS[@]}"
BIN="$(swift build --package-path mac -c release --show-bin-path)"
APP="$BIN/$APP_NAME.app"
ICON="$ROOT/packaging/AppIcon.icns"
[ -f "$ICON" ] || swift "$ROOT/packaging/make_icon.swift" "$ICON"

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/$EXE" "$APP/Contents/MacOS/$EXE"
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
# SwiftPM keeps resources in a sibling bundle; Bundle.module needs it inside.
cp -R "$BIN/${EXE}_${EXE}.bundle" "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>$EXE</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# Ad-hoc sign so Gatekeeper offers "Open Anyway" rather than calling the app
# damaged. Deliberately not sandboxed: the app spawns /usr/bin/ssh, which the
# App Sandbox forbids.
echo "==> Ad-hoc code-signing"
codesign --force --timestamp=none --sign - "$APP/Contents/MacOS/$EXE"
codesign --force --timestamp=none --sign - "$APP"
codesign --verify --strict --verbose=2 "$APP" 2>&1 | tail -2

if [ "${SKIP_DMG:-0}" = "1" ]; then
    echo "==> Skipping DMG (SKIP_DMG=1). App at: $APP"
    exit 0
fi

echo "==> Building DMG"
WORK="$BIN/dmg-stage"
DMG_TMP="$BIN/$EXE-rw.dmg"
DMG_OUT="$BIN/$EXE-$VERSION.dmg"
MNT="/Volumes/$VOL"
rm -rf "$WORK" "$DMG_TMP" "$DMG_OUT"
mkdir -p "$WORK"
cp -R "$APP" "$WORK/$APP_NAME.app"
ln -s /Applications "$WORK/Applications"

hdiutil create -srcfolder "$WORK" -volname "$VOL" -fs HFS+ -format UDRW -ov "$DMG_TMP" >/dev/null
hdiutil attach "$DMG_TMP" -nobrowse -mountpoint "$MNT" >/dev/null

# Apply the cached Finder layout. Deterministic and works non-interactively.
# Note: a .DS_Store is keyed by volume name *and* item names, so the reference
# copy shipped with the skill only supplies window geometry here. Run this
# script once from Terminal.app to record a layout matching this app's name.
DS_CACHE="$ROOT/packaging/dmg_DS_Store"
if [ -f "$DS_CACHE" ]; then
    cp "$DS_CACHE" "$MNT/.DS_Store"
    sync
else
    echo "==> No cached DS_Store; styling via Finder (needs automation permission)"
    osascript <<APPLESCRIPT || echo "    (Finder automation unavailable; shipping unstyled)"
tell application "Finder"
  tell disk "$VOL"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {400, 100, 1120, 460}
    set vo to icon view options of container window
    set arrangement of vo to not arranged
    set icon size of vo to 144
    set position of item "$APP_NAME.app" of container window to {145, 185}
    set position of item "Applications" of container window to {575, 185}
    update without registering applications
    delay 1
    close
  end tell
end tell
APPLESCRIPT
    sync
    cp "$MNT/.DS_Store" "$DS_CACHE" 2>/dev/null || true
fi

for _ in $(seq 1 12); do
    if hdiutil detach "$MNT" -force >/dev/null 2>&1; then break; fi
    sleep 2
done

hdiutil convert "$DMG_TMP" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG_OUT" >/dev/null
rm -f "$DMG_TMP"
rm -rf "$WORK"

echo "==> Done: $DMG_OUT"
hdiutil verify "$DMG_OUT" 2>&1 | tail -1
