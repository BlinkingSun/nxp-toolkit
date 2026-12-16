#!/bin/bash
# Build "NXP Toolkit.app": a native SwiftUI front-end for the NXP/Freescale HCS08 toolchain
# (SDCC compiler + USBDM flash engine + CodeWarrior porting brief).
# No Xcode project required; uses swiftc from the Command Line Tools.
#
#   ./build.sh                         ad-hoc signed, for running on this Mac
#   NXP_SIGN_ID=<sha1|name> ./build.sh Developer ID + hardened runtime (needed to notarize)
set -euo pipefail
cd "$(dirname "$0")"

APP="NXP Toolkit.app"
EXE="NXPToolkit"
MIN_MACOS="13"
ARCH="${NXP_ARCH:-$(uname -m)}"   # arm64 on Apple Silicon, x86_64 on Intel
VERSION="${NXP_VERSION:-1.0.0}"
BUNDLE_ID="${NXP_BUNDLE_ID:-com.blinkingsun.nxptoolkit}"

ICON_SRC="NXP.png"
ICON_NAME="AppIcon"

echo "Building $APP $VERSION for $ARCH-apple-macos$MIN_MACOS …"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Generate AppIcon.icns from the source PNG so it appears in Finder and the Dock.
if [ -f "$ICON_SRC" ]; then
    echo "Generating $ICON_NAME.icns from $ICON_SRC …"
    ICONSET="$(mktemp -d)/$ICON_NAME.iconset"
    mkdir -p "$ICONSET"
    SQUARE="$(mktemp -d)/icon_square.png"
    sips -s format png -z 1024 1024 "$ICON_SRC" --out "$SQUARE" >/dev/null
    for size in 16 32 128 256 512; do
        sips -z $size $size             "$SQUARE" --out "$ICONSET/icon_${size}x${size}.png"    >/dev/null
        sips -z $((size*2)) $((size*2)) "$SQUARE" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/$ICON_NAME.icns"
else
    echo "  (icon source $ICON_SRC not found — building without icon)"
fi

compile() {   # compile <arch> <output>
    swiftc -parse-as-library -swift-version 5 -O \
        -target "$1-apple-macos$MIN_MACOS" \
        Sources/*.swift \
        -o "$2"
}
if [ "$ARCH" = "universal" ]; then          # NXP_ARCH=universal: Apple Silicon + Intel
    TMP="$(mktemp -d)"
    compile arm64  "$TMP/$EXE-arm64"
    compile x86_64 "$TMP/$EXE-x86_64"
    lipo -create "$TMP/$EXE-arm64" "$TMP/$EXE-x86_64" -output "$APP/Contents/MacOS/$EXE"
else
    compile "$ARCH" "$APP/Contents/MacOS/$EXE"
fi

# The helper scripts travel inside the app, so a copy dragged to /Applications works on
# its own. (In the source tree the app prefers the folders next to it.)
mkdir -p "$APP/Contents/Resources/Firmware Flash Tool" "$APP/Contents/Resources/Port Context"
cp "Firmware Flash Tool/usbdm_flash.py" "$APP/Contents/Resources/Firmware Flash Tool/"
cp "Port Context/port_context.py"       "$APP/Contents/Resources/Port Context/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>            <string>NXP Toolkit</string>
    <key>CFBundleDisplayName</key>     <string>NXP Toolkit</string>
    <key>CFBundleExecutable</key>      <string>$EXE</string>
    <key>CFBundleIconFile</key>        <string>$ICON_NAME</string>
    <key>CFBundleIconName</key>        <string>$ICON_NAME</string>
    <key>CFBundleIdentifier</key>      <string>$BUNDLE_ID</string>
    <key>CFBundlePackageType</key>     <string>APPL</string>
    <key>CFBundleShortVersionString</key> <string>$VERSION</string>
    <key>CFBundleVersion</key>         <string>$VERSION</string>
    <key>CFBundleInfoDictionaryVersion</key> <string>6.0</string>
    <key>LSMinimumSystemVersion</key>  <string>$MIN_MACOS.0</string>
    <key>NSHighResolutionCapable</key> <true/>
    <key>NSPrincipalClass</key>        <string>NSApplication</string>
    <key>LSApplicationCategoryType</key> <string>public.app-category.developer-tools</string>
</dict>
</plist>
PLIST

# A stable signature keeps macOS privacy grants (folder access) across rebuilds; an ad-hoc
# signature changes with every build, so macOS asks again each time.
if [ -n "${NXP_SIGN_ID:-}" ]; then
    codesign --force --options runtime --timestamp --sign "$NXP_SIGN_ID" "$APP"
    codesign --verify --deep --strict "$APP"
    echo "Signed with $NXP_SIGN_ID (hardened runtime)"
else
    codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || \
        echo "  (codesign skipped — app will still run locally)"
    echo "Signed ad-hoc (set NXP_SIGN_ID to sign with a Developer ID)"
fi

echo "Done → $(pwd)/$APP"
