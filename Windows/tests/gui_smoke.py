#!/usr/bin/env python3
"""
gui_smoke.py PKG_DIR [--real-info]

Drives the NXP Flash Tool GUI of a built package without a pod: the engine is replaced
by fake_engine.py (NXP_FLASH_ENGINE), dialogs are auto-answered, %APPDATA% points at a
temp folder. The package's NXPToolkit folder is copied to a temp folder with a demo board
and a demo .s19 (made here; no real firmware is involved). Checks the board/fingerprint
line, live output (incl. CR progress lines), status, error hints and the flash history.
--real-info also runs the REAL engine's `info` (needs no pod) to prove pyusb + libusb load.
Exit 0 = all checks passed.
"""
import csv
import hashlib
import json
import os
import shutil
import sys
import tempfile
import time
from pathlib import Path

pkg = Path(sys.argv[1]).resolve()
real_info = "--real-info" in sys.argv
here = Path(__file__).resolve().parent
tmp = Path(tempfile.mkdtemp(prefix="nxpgui-"))
os.environ["APPDATA"] = str(tmp)
os.environ["NXP_FLASH_ENGINE"] = str(here / "fake_engine.py")

# Work on a copy of the package so its (empty) board list is never touched.
work = tmp / "pkg"
shutil.copytree(pkg / "NXPToolkit", work / "NXPToolkit")
(work / "firmware").mkdir()
demo = work / "firmware" / "demo.s19"
demo.write_text("S007000044454D4FD3\nS105FFFEC0003D\nS104FFBF7EBF\nS9030000FC\n")
demo_sha = hashlib.sha256(demo.read_bytes()).hexdigest()
(work / "NXPToolkit" / "Flash Boards.json").write_text(json.dumps([{
    "name": "Demo board", "productPN": "1234-56", "boardPN": "789-01", "mcu": "MC9S08AW16",
    "firmware": "firmware/demo.s19", "sha256": demo_sha, "device": "mc9s08aw16", "target": "hcs08",
    "flashBase": "0x1820", "flashStart": "0xC000", "flashEnd": "0xFFFF", "busHz": "", "notes": "test"}]))
sys.path.insert(0, str(work / "NXPToolkit"))

import tkinter as tk                      # noqa: E402
from tkinter import messagebox, filedialog  # noqa: E402
import nxp_flash_tool as T                # noqa: E402

asked = []
messagebox.askyesno = lambda *a, **k: (asked.append(a[1] if len(a) > 1 else k.get("message", "")), True)[1]
messagebox.showerror = lambda *a, **k: asked.append("ERROR: " + (a[1] if len(a) > 1 else ""))
messagebox.showinfo = lambda *a, **k: None
filedialog.asksaveasfilename = lambda **k: str(tmp / "readout.s19")

root = tk.Tk()
app = T.FlashToolApp(root)
fails = []


def check(cond, what):
    print(("  PASS " if cond else "  FAIL ") + what)
    if not cond:
        fails.append(what)


def wait_done(timeout=60):
    t0 = time.time()
    while app.proc is not None or not app.out_q.empty():
        root.update()
        time.sleep(0.02)
        if time.time() - t0 > timeout:
            raise SystemExit("timeout waiting for the engine")
    for _ in range(10):
        root.update()
        time.sleep(0.02)


def text():
    return app.txt.get("1.0", "end-1c")


def run(label, fn, mode="ok"):
    os.environ["FAKE_ENGINE_MODE"] = mode
    app.clear_output()
    fn()
    wait_done()
    out = text()
    print(f"--- {label} [{mode}] -> {app.v_status.get()}")
    return out


print("pkg:", pkg)
app.v_board.set("Demo board")
app.on_board_picked()
root.update()
check(app.v_board.get() == "Demo board", "demo board selected")
check(app.lbl_fw.cget("text").startswith("OK ") and app.lbl_fw.cget("fg") == T.GREEN,
      "firmware line green: " + app.lbl_fw.cget("text"))
check(app.v_bus.get() == "", "bus clock blank")
check(app.lbl_drift.cget("text") == "", "no settings drift")

out = run("info", lambda: app.run_simple("info"))
check("found 16D0:0567" in out and "Done: Info (F0) OK" in out, "info output + done")
out = run("version", lambda: app.run_simple("version"))
check("pod firmware 4.12.1" in out, "version output")
out = run("connect", lambda: app.run_simple("connect"))
check("SDID      0x6008" in out, "connect report")
check("--flash-base 0x1820 --flash-start 0xc000 --flash-end 0xffff" in out
      and "--bus" not in out.split("\n")[0], "engine args (map, no --bus)")

out = run("program", lambda: app.program(no_run=False))
check("matches the saved board" in asked[-1], "confirm dialog shows fingerprint match")
check("programmed 12000/12000 bytes" in out and out.count("programmed ") == 1,
      "CR progress line overwritten in place (one line left)")
check("verify OK" in out and "reset -> running" in out and "Done: Program & run (F6) OK" in out,
      "program completes")

out = run("program verifyfail", lambda: app.program(no_run=True), mode="verifyfail")
check("FAILED: Program (no run)" in out and "What to do: Verify failed" in out, "verify failure + hint")
out = run("info nodriver", lambda: app.run_simple("info"), mode="nodriver")
check("install-pod-driver.bat" in out, "missing-driver hint")
out = run("connect nopower", lambda: app.run_simple("connect"), mode="nopower")
check("own supply" in out, "no-power hint")
out = run("read", app.read_to_file)
check((tmp / "readout.s19").exists(), "read-to-file wrote the file")
out = run("erase", app.erase)
check("mass erase complete" in out, "erase")

# drift + mismatch detection
app.v_bus.set("8000000")
root.update()
check("bus clock" in app.lbl_drift.cget("text"), "drift shown when bus clock typed")
app.on_board_picked()
root.update()
check(app.v_bus.get() == "" and app.lbl_drift.cget("text") == "", "picking the board restores it")
other = tmp / "other.s19"
other.write_text("S00F000046414B4520524541444F5554A5\nS9030000FC\n")
app.v_fw.set(str(other))
root.update()
check(app.lbl_fw.cget("fg") == T.ORANGE and "NOT the file saved" in app.lbl_fw.cget("text"),
      "orange warning for a different .s19")
app.on_board_picked()
root.update()

hist = list(csv.DictReader(open(tmp / "NXPToolkit" / "flash_history.csv", encoding="utf-8")))
acts = [(h["action"], h["result"]) for h in hist]
check(acts == [("program", "OK"), ("program_norun", "FAILED"), ("read", "OK"), ("erase", "OK")],
      f"flash history rows {acts}")
check(hist[0]["sha256"] == demo_sha and hist[0]["sha_matches_board"] == "True"
      and hist[0]["sdid"] == "0x6008" and hist[0]["board"] == "Demo board",
      "history row content")

if real_info:
    os.environ.pop("NXP_FLASH_ENGINE")
    T.ENGINE = work / "NXPToolkit" / "usbdm_flash.py"
    out = run("REAL engine info", lambda: app.run_simple("info"))
    print(out)
    check("pyusb available: True" in out and "libusb backend missing" not in out,
          "real engine loads pyusb + libusb")

app.on_close()
print()
print("RESULT:", "ALL PASS" if not fails else f"{len(fails)} FAIL(S)")
sys.exit(1 if fails else 0)
