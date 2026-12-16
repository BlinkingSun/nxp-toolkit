#!/bin/bash
# fetch_vendor.sh -- download the third-party files the Windows package bundles, then check
# them against SHA256SUMS.txt. Nothing is modified. Needs curl, python3 + pip, unzip.
set -euo pipefail
cd "$(dirname "$0")"

get() {   # get <url> <file>
    [ -f "$2" ] && { echo "have $2"; return; }
    echo "get  $2"
    curl -fL --retry 3 -o "$2.part" "$1" && mv "$2.part" "$2"
}

get "https://www.python.org/ftp/python/3.13.1/python-3.13.1-amd64.exe" python-3.13.1-amd64.exe
get "https://github.com/pbatard/libwdi/releases/download/v1.5.1/zadig-2.9.exe" zadig-2.9.exe

TMP="$(mktemp -d)"
if [ ! -f pyusb-1.3.1-py3-none-any.whl ]; then
    echo "get  pyusb-1.3.1-py3-none-any.whl"
    python3 -m pip download --quiet --no-deps --only-binary=:all: -d "$TMP" "pyusb==1.3.1"
    cp "$TMP/pyusb-1.3.1-py3-none-any.whl" .
fi
if [ ! -f libusb-1.0.dll ]; then
    # libusb 1.0 for Windows x64, as shipped inside the libusb_package wheel (unmodified)
    echo "get  libusb-1.0.dll (from libusb_package 1.0.30.1)"
    python3 -m pip download --quiet --no-deps --only-binary=:all: --platform win_amd64 \
        --python-version 3.13 -d "$TMP" "libusb_package==1.0.30.1"
    unzip -q -o -j "$TMP"/libusb_package-1.0.30.1-*.whl "libusb_package/libusb-1.0.dll" -d .
fi

shasum -a 256 -c SHA256SUMS.txt
