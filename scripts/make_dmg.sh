#!/bin/bash
# make_dmg.sh -- build a universal, Developer ID-signed, notarized NXP Toolkit DMG.
#
#   NXP_SIGN_ID="Developer ID Application: Your Name (TEAMID)"   # or the cert's SHA-1
#   NOTARY_PROFILE=<keychain profile made with `xcrun notarytool store-credentials`>
#   NXP_VERSION=1.0.0
#   scripts/make_dmg.sh                -> dist/NXP-Toolkit-<version>-macOS.dmg
set -euo pipefail
cd "$(dirname "$0")/.."

: "${NXP_SIGN_ID:?set NXP_SIGN_ID to a Developer ID Application identity}"
: "${NOTARY_PROFILE:?set NOTARY_PROFILE to a notarytool keychain profile}"
VERSION="${NXP_VERSION:-1.0.0}"
DMG="dist/NXP-Toolkit-$VERSION-macOS.dmg"
[ -e "$DMG" ] && { echo "ERROR: $DMG exists; move it aside first" >&2; exit 1; }

NXP_ARCH=universal NXP_VERSION="$VERSION" ./build.sh
lipo -archs "NXP Toolkit.app/Contents/MacOS/NXPToolkit"

# notarize + staple the app itself
mkdir -p dist
STAGE="$(mktemp -d)"
ditto -c -k --keepParent "NXP Toolkit.app" "$STAGE/app.zip"
xcrun notarytool submit "$STAGE/app.zip" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "NXP Toolkit.app"

# DMG with an Applications shortcut, signed, notarized, stapled
mkdir -p "$STAGE/dmg"
ditto "NXP Toolkit.app" "$STAGE/dmg/NXP Toolkit.app"
ln -s /Applications "$STAGE/dmg/Applications"
hdiutil create -volname "NXP Toolkit" -srcfolder "$STAGE/dmg" -format UDZO -ov "$DMG"
codesign --force --timestamp --sign "$NXP_SIGN_ID" "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"

spctl --assess --type open --context context:primary-signature -v "$DMG"
spctl --assess --type execute -v "NXP Toolkit.app"
shasum -a 256 "$DMG"
