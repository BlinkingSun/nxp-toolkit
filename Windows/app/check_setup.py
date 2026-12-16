#!/usr/bin/env python3
"""
check_setup.py -- read-only check of the NXP Flash Tool install (setup.bat runs it last).

Checks: Python + tkinter, pyusb, the bundled libusb-1.0.dll, the USBDM pod and its
driver (if one is plugged in), and every board's firmware file against its SHA-256.
It never talks to a target chip. Exit code 1 = the tool can't run yet.
"""
import hashlib
import json
import os
import platform
import sys
from pathlib import Path

APP_DIR = Path(__file__).resolve().parent
PKG_DIR = APP_DIR.parent
DLL = APP_DIR / "libusb" / "libusb-1.0.dll"
USBDM_IDS = [(0x16D0, 0x0567), (0x16D0, 0x0568), (0x15A2, 0x0021)]

fatal = False


def say(tag, text):
    print(f"  [{tag}] {text}")


print(f"Python {sys.version.split()[0]} ({platform.architecture()[0]}) at {sys.executable}")
try:
    import tkinter
    say("OK", f"tkinter {tkinter.TkVersion}")
except Exception as e:
    say("FAIL", f"tkinter missing ({e}). Re-run the Python installer with Tcl/Tk.")
    fatal = True

try:
    import usb
    import usb.core
    import usb.util
    import usb.backend.libusb1
    say("OK", f"pyusb {usb.__version__}")
except Exception as e:
    say("FAIL", f"pyusb not importable ({e}). setup.bat installs it from wheels\\.")
    usb = None
    fatal = True

be = None
if usb is not None:
    if os.name == "nt":
        if DLL.exists():
            be = usb.backend.libusb1.get_backend(find_library=lambda _n: str(DLL))
        if be is None:
            say("FAIL", f"libusb-1.0.dll did not load from {DLL}")
            fatal = True
        else:
            say("OK", f"libusb loaded: {DLL}")
    else:
        be = usb.backend.libusb1.get_backend()
        say("OK" if be else "FAIL", "libusb (system)" if be else "libusb not found")

if be is not None:
    pods = []
    for vid, pid in USBDM_IDS:
        try:
            pods += list(usb.core.find(find_all=True, idVendor=vid, idProduct=pid, backend=be))
        except Exception as e:
            say("WARN", f"USB scan failed: {e}")
    if not pods:
        say("--", "No USBDM pod plugged in (fine for now; plug it in before flashing).")
    for d in pods:
        try:
            name = usb.util.get_string(d, d.iProduct)
            say("OK", f"USBDM pod {d.idVendor:04X}:{d.idProduct:04X} '{name}', driver OK")
        except Exception as e:
            say("FAIL", f"USBDM pod {d.idVendor:04X}:{d.idProduct:04X} found but can't be opened ({e}).")
            say("  ", "Its driver is missing: run install-pod-driver.bat with the pod plugged in.")

boards_file = APP_DIR / "Flash Boards.json"
try:
    boards = json.loads(boards_file.read_text(encoding="utf-8"))
except Exception as e:
    say("FAIL", f"{boards_file.name}: {e}")
    boards = []
if not boards:
    say("--", "No boards saved yet (add one in NXP Flash Tool with Add board...).")
for b in boards:
    fw = (b.get("firmware") or "").strip()
    p = Path(os.path.expandvars(os.path.expanduser(fw))) if fw else None
    if p is not None and not p.is_absolute():
        p = PKG_DIR / p
    if not p or not p.is_file():
        say("FAIL", f"Board '{b.get('name')}': firmware not found: {p}")
        continue
    sha = hashlib.sha256(p.read_bytes()).hexdigest()
    want = (b.get("sha256") or "").lower()
    if want and sha == want:
        say("OK", f"Board '{b.get('name')}': {p.name} SHA-256 {sha[:8]}... matches")
    else:
        say("WARN", f"Board '{b.get('name')}': {p.name} SHA-256 {sha[:8]}... expected {want[:8] or 'none'}")

print()
print("Setup check: " + ("PROBLEMS FOUND (see FAIL lines)" if fatal else "OK"))
sys.exit(1 if fatal else 0)
