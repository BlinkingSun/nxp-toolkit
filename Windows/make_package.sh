#!/bin/bash
# make_package.sh -- assemble "NXP Toolkit Windows Tools" (the offline Windows flash package).
#   ./vendor/fetch_vendor.sh          once: downloads Python, pyusb, libusb, Zadig (SHA-256 pinned)
#   ./make_package.sh [OUT_DIR]       default: ../dist/NXP Toolkit Windows Tools
# Refuses to write into an existing OUT_DIR (move the old one aside first).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
TOOLKIT="$(dirname "$HERE")"
OUT="${1:-$TOOLKIT/dist/NXP Toolkit Windows Tools}"
V="$HERE/vendor"

if [ -e "$OUT" ]; then
    echo "ERROR: $OUT already exists. Move it aside first." >&2
    exit 1
fi
for f in libusb-1.0.dll zadig-2.9.exe python-3.13.1-amd64.exe pyusb-1.3.1-py3-none-any.whl; do
    [ -f "$V/$f" ] || { echo "ERROR: vendor/$f missing. Run ./vendor/fetch_vendor.sh first." >&2; exit 1; }
done
(cd "$V" && shasum -a 256 -c SHA256SUMS.txt >/dev/null) || { echo "ERROR: vendor checksum mismatch" >&2; exit 1; }

mkdir -p "$OUT"/{NXPToolkit/libusb,firmware,drivers,installers,wheels}

cp "$HERE/app/nxp_flash_tool.py" "$HERE/app/check_setup.py" "$HERE/app/AppIcon.png" "$OUT/NXPToolkit/"
cp "$TOOLKIT/Firmware Flash Tool/usbdm_flash.py" "$OUT/NXPToolkit/"
cp "$HERE/pkg/Flash Boards.json" "$OUT/NXPToolkit/"
cp "$V/libusb-1.0.dll" "$OUT/NXPToolkit/libusb/"
cp "$V/zadig-2.9.exe" "$OUT/drivers/"
cp "$V/python-3.13.1-amd64.exe" "$OUT/installers/"
cp "$V/pyusb-1.3.1-py3-none-any.whl" "$OUT/wheels/"

# Windows text files get CRLF (cmd.exe labels/goto misbehave with LF-only .bat files)
crlf() { perl -pe 's/\r?\n/\r\n/' "$1" > "$2"; }
for f in setup.bat "NXP Flash Tool.bat" install-pod-driver.bat README.txt SETUP-WITH-CLAUDE.md CLAUDE.md; do
    crlf "$HERE/pkg/$f" "$OUT/$f"
done
crlf "$V/THIRD-PARTY.txt" "$OUT/THIRD-PARTY.txt"
printf 'Put your firmware .s19 files here (optional).\r\nBoards that point at files in this package store a relative path, so the folder can move.\r\n' \
    > "$OUT/firmware/README.txt"

# the engine must be byte-identical to the macOS app's
a=$(shasum -a 256 "$TOOLKIT/Firmware Flash Tool/usbdm_flash.py" | cut -d' ' -f1)
b=$(shasum -a 256 "$OUT/NXPToolkit/usbdm_flash.py" | cut -d' ' -f1)
[ "$a" = "$b" ] || { echo "ERROR: engine copy differs" >&2; exit 1; }

echo "Package: $OUT ($(du -sh "$OUT" | cut -f1))"
echo "engine usbdm_flash.py sha256 $a"
find "$OUT" -type f | sed "s|$OUT/||" | sort
