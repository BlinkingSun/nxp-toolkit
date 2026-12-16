#!/bin/bash
# Build blink.s19 for the MC9S08AW family with SDCC's s08 port.
#   ./build.sh          MC9S08AW16 memory map (default)
#   ./build.sh aw60     MC9S08AW60 memory map
# Same options as the NXP Toolkit Compiler tab presets. Note: --stack-loc must reach
# the COMPILE step (SDCC emits the stack setup into main()'s module), which a single
# sdcc call that compiles and links does.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

case "${1:-aw16}" in
  aw16) MAP="--code-loc 0xC000 --code-size 0x3FB0 --data-loc 0x0070 --xram-loc 0x0100 --xram-size 0x0280 --stack-loc 0x046F" ;;
  aw60) MAP="--code-loc 0x1860 --code-size 0xE750 --data-loc 0x0070 --xram-loc 0x0100 --xram-size 0x0600 --stack-loc 0x086F" ;;
  *) echo "usage: $0 [aw16|aw60]" >&2; exit 2 ;;
esac

FLAGS="-ms08 --std-sdcc99 --opt-code-size --stack-auto $MAP"
echo "sdcc $FLAGS --out-fmt-s19 blink.c"
sdcc $FLAGS --out-fmt-s19 -o blink.s19 blink.c
ls -l blink.s19
