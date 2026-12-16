#!/usr/bin/env python3
"""Stand-in for usbdm_flash.py so the GUI can be tested without a pod (NXP_FLASH_ENGINE=...).
FAKE_ENGINE_MODE: ok (default) | nopod | nodriver | nopower | verifyfail. Fast: ~3 s program."""
import os
import sys
import time

mode = os.environ.get("FAKE_ENGINE_MODE", "ok")
args = sys.argv[1:]
cmd = next(a for a in args if a in ("info", "version", "connect", "dump", "read", "erase", "program"))
print("FAKE ENGINE args:", " ".join(args))


def fail(msg, rc=1):
    print("error:", msg, file=sys.stderr)
    sys.exit(rc)


def report():
    print("  SDID      0x6008  (rev 6, part ID 0x008)")
    print("  bus clock 4.000 MHz (BDM SYNC, BDCSCR=0xC8)")
    print("  FOPT 0x7E -> not secured;  FPROT 0xFF;  FCDIV 0x16")


if cmd == "info":
    print("pyusb available: True")
    if mode == "nopod":
        print("  no USBDM pod found")
    elif mode == "nodriver":
        print("USB error: [Errno 40] Operation not supported or unimplemented on this platform",
              file=sys.stderr)
        sys.exit(2)
    else:
        print("  found 16D0:0567 USBDM HCS08,HCS12,Coldfire-V1 BDM")
    sys.exit(0)
if mode == "nopod":
    fail("no USBDM pod found")
if mode == "nodriver":
    print("USB error: [Errno 40] Operation not supported or unimplemented on this platform", file=sys.stderr)
    sys.exit(2)
if cmd == "version":
    print("pod firmware 4.12.1  hw 0x81  protocol JMxx  buffer 120  caps 0x00FF  HCS08=yes")
    sys.exit(0)
if mode == "nopower":
    fail("target power: none. Power the board from its own supply.")
if cmd == "connect":
    print("connected (hcs08), target reset into background mode")
    report()
elif cmd == "read":
    report()
    out = args[-1]
    with open(out, "w") as fh:
        fh.write("S00F000046414B4520524541444F5554A5\nS9030000FC\n")
    print(f"  saved {out}")
elif cmd == "erase":
    report()
    print("  FCDIV 0x16 -> FCLK 173.9 kHz")
    print("mass erase complete, blank")
elif cmd == "program":
    print(f"{args[args.index('program') + 1]}: 12000 bytes 0xC000-0xFFFF, NVOPT 0x7E")
    report()
    print("  FCDIV 0x16 -> FCLK 173.9 kHz")
    print("erasing...")
    print("  blank")
    print("programming...")
    for i in range(256, 12001, 1024):
        print(f"  programmed {i}/12000 bytes ({i // 512} s)", end="\r", flush=True)
        time.sleep(0.15)
    print(f"  programmed 12000/12000 bytes (24 s)", end="\r", flush=True)
    print()
    print("verifying...")
    if mode == "verifyfail":
        print("  MISMATCH @0xC010: file=AB chip=FF")
        fail("verify FAILED: 1 bytes differ")
    print("  verify OK")
    if "--no-run" not in args:
        print("reset -> running")
