#!/usr/bin/env python3
"""
NXP Flash Tool (Windows) -- a tkinter port of the NXP Toolkit Flash Tool tab (macOS).

It runs usbdm_flash.py, the same engine the Mac app runs, unchanged, to flash
NXP/Freescale HCS08 boards through a JS16 USBDM pod. The boards (products) are in
"Flash Boards.json" beside this file. Picking a board sets the flash map, the bus
clock and the firmware .s19 in one step.

Per-user files (%APPDATA%\\NXPToolkit\\):
  config.json         last board, manual settings, window size
  flash_history.csv   one row per erase / program / read (date, PC, board, file, SHA-256, result)

Test hook: NXP_FLASH_ENGINE=<script> runs another engine script (used to test the GUI
without a pod). Production never sets it.
"""
import codecs
import csv
import datetime
import hashlib
import json
import os
import queue
import re
import subprocess
import sys
import threading
import time
from pathlib import Path

import tkinter as tk
from tkinter import ttk, filedialog, messagebox
from tkinter.scrolledtext import ScrolledText

APP_NAME = "NXP Flash Tool"
APP_VERSION = "1.0.0"
APP_DIR = Path(__file__).resolve().parent
PKG_DIR = APP_DIR.parent
ENGINE = Path(os.environ.get("NXP_FLASH_ENGINE") or (APP_DIR / "usbdm_flash.py"))
LIBUSB_DIR = APP_DIR / "libusb"
BOARDS_FILE = APP_DIR / "Flash Boards.json"
ICON_PNG = APP_DIR / "AppIcon.png"
STATE_DIR = Path(os.environ.get("APPDATA") or (Path.home() / ".config")) / "NXPToolkit"
CONFIG_FILE = STATE_DIR / "config.json"
HISTORY_FILE = STATE_DIR / "flash_history.csv"

NONE_BOARD = "None (manual settings)"
TARGETS = ["hcs08", "rs08", "hcs12", "cfv1"]
PROGRAMMABLE = {"hcs08"}                       # the engine programs/erases HCS08 only
DEFAULTS = {"target": "hcs08", "flashBase": "0x1820", "flashStart": "0xC000",
            "flashEnd": "0xFFFF", "busHz": ""}
HISTORY_COLS = ["timestamp", "computer", "user", "action", "board", "product_pn", "board_pn",
                "firmware", "sha256", "sha_matches_board", "result", "exit_code",
                "sdid", "bus_mhz", "seconds"]

GREEN, ORANGE, RED, GREY = "#1a7f37", "#b35900", "#c62828", "#555555"


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for block in iter(lambda: fh.read(65536), b""):
            h.update(block)
    return h.hexdigest()


def resolve_fw(text):
    """Board firmware paths may be relative to the package folder (portable)."""
    text = (text or "").strip()
    if not text:
        return None
    p = Path(os.path.expandvars(os.path.expanduser(text)))
    if not p.is_absolute():
        p = PKG_DIR / p
    return p


def portable_fw(path):
    """Store a path inside the package as a relative path, so the folder can move."""
    p = Path(path).resolve()
    try:
        return p.relative_to(PKG_DIR.resolve()).as_posix()
    except ValueError:
        return str(p)


def parse_int(text, field):
    try:
        return int(str(text).strip(), 0)
    except ValueError:
        raise ValueError(f"{field}: '{text}' is not a number (use 0x1820 or 6176)")


def find_console_python():
    """pythonw.exe has no console; run the engine with python.exe beside it."""
    exe = Path(sys.executable)
    if exe.name.lower() == "pythonw.exe":
        sib = exe.with_name("python.exe")
        if sib.exists():
            return str(sib)
    return str(exe)


def load_json(path, default):
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except FileNotFoundError:
        return default


def hint_for(output, rc):
    """Plain-words advice for the engine errors an operator meets on Windows."""
    o = output.lower()
    if "libusb backend missing" in o:
        return (f"libusb-1.0.dll did not load. It should be in {LIBUSB_DIR}. "
                "Copy the whole package again, then run setup.bat.")
    if "pyusb not importable" in o:
        return "pyusb is not installed for this Python. Run setup.bat."
    if ("not supported or unimplemented" in o or "errno 40" in o
            or "entity not found" in o):
        return ("Windows sees the pod but its USB driver is not installed. With the pod plugged in, "
                "run install-pod-driver.bat (it asks for administrator rights), then unplug and "
                "replug the pod. See README.txt.")
    if "access denied" in o or "errno 13" in o or "cannot claim the pod" in o or "resource busy" in o:
        return ("Another program is using the pod (CodeWarrior, USBDM, or a second NXP Flash Tool "
                "window). Close it and try again.")
    if "no usbdm pod found" in o:
        return ("No pod found. Check the USB cable. If it is plugged in, open Device Manager: "
                "a pod with a yellow '!' or under 'Other devices' needs install-pod-driver.bat.")
    if "target power" in o:
        return "The board has no power. Power it from its own supply; the pod does not power it."
    if any(k in o for k in ("sync_timeout", "no_connection", "bkgd_timeout", "ack_timeout",
                            "reset_timeout")):
        return ("The pod can't talk to the chip. Check the 6-pin BDM ribbon (pin 1 to pin 1, "
                "fully seated) and that the board is powered, then try Connect.")
    if "part is secured" in o:
        return "The chip is secured. Its flash can't be read; Program (erase first) still works."
    if "verify failed" in o:
        return "Verify failed. Program again. If it fails twice, stop and keep this board aside."
    if "older than 4.12.1" in o:
        return "The pod's firmware is too old for this tool. It needs USBDM 4.12.1 or newer."
    return ""


# ---------------------------------------------------------------------------
# the app
# ---------------------------------------------------------------------------
class FlashToolApp:
    def __init__(self, root):
        self.root = root
        self.proc = None
        self.run_info = None
        self.out_q = queue.Queue()
        self.pending_cr = False
        self.boards = []
        self.boards_error = ""
        self.cfg = load_json(CONFIG_FILE, {}) if CONFIG_FILE.exists() else {}
        self.fw_sha = ""

        root.title(f"{APP_NAME}  (NXP Toolkit for Windows)")
        root.minsize(860, 600)
        root.geometry(self.fit_geometry(self.cfg.get("geometry")) or self.default_geometry())
        try:
            if ICON_PNG.exists():
                self._icon = tk.PhotoImage(file=str(ICON_PNG))
                root.iconphoto(True, self._icon)
        except tk.TclError:
            pass

        self.v_board = tk.StringVar()
        self.v_fw = tk.StringVar()
        self.v_target = tk.StringVar(value=DEFAULTS["target"])
        self.v_base = tk.StringVar(value=DEFAULTS["flashBase"])
        self.v_start = tk.StringVar(value=DEFAULTS["flashStart"])
        self.v_end = tk.StringVar(value=DEFAULTS["flashEnd"])
        self.v_bus = tk.StringVar(value=DEFAULTS["busHz"])
        self.v_verbose = tk.BooleanVar(value=False)
        self.v_status = tk.StringVar(value="Ready.")

        self._build_ui()
        self.load_boards(initial=True)
        for v in (self.v_fw, self.v_target, self.v_base, self.v_start, self.v_end, self.v_bus):
            v.trace_add("write", lambda *_: self.refresh_status())
        self.preflight()
        root.protocol("WM_DELETE_WINDOW", self.on_close)
        root.after(80, self.drain_output)

    def default_geometry(self):
        """Fit the work area (a 1080p screen minus the taskbar), centred near the top."""
        sw, sh = self.root.winfo_screenwidth(), self.root.winfo_screenheight()
        w, h = min(980, sw - 40), min(820, sh - 140)
        return f"{w}x{h}+{max(0, (sw - w) // 2)}+{max(0, min(60, sh - h - 120))}"

    def fit_geometry(self, geo):
        """A saved window size/place, or None if it no longer fits on this screen."""
        m = re.fullmatch(r"(\d+)x(\d+)\+(-?\d+)\+(-?\d+)", geo or "")
        if not m:
            return None
        w, h, x, y = map(int, m.groups())
        sw, sh = self.root.winfo_screenwidth(), self.root.winfo_screenheight()
        if x < 0 or y < 0 or x + w > sw or y + h > sh - 60:
            return None
        return geo

    # ---------------- layout ----------------
    def _build_ui(self):
        r = self.root
        style = ttk.Style(r)
        try:
            style.configure("Big.TButton", font=("Segoe UI", 11, "bold"), padding=(14, 8))
            style.configure("Banner.TLabel", font=("Segoe UI", 9))
        except tk.TclError:
            pass
        r.columnconfigure(0, weight=1)
        r.rowconfigure(4, weight=1)

        banner = ttk.Frame(r, padding=(10, 8, 10, 2))
        banner.grid(row=0, column=0, sticky="ew")
        ttk.Label(banner, text="To flash a board", font=("Segoe UI", 10, "bold")).pack(anchor="w")
        ttk.Label(banner, style="Banner.TLabel", wraplength=900, justify="left", text=(
            "Pick the board, check the firmware line is green, then press Program & run. It erases, "
            "programs, verifies and restarts the board (about 2 minutes). Keep the board powered "
            "and the pod connected until it says Done. The other buttons are for troubleshooting."
        )).pack(anchor="w")

        # ---- Board ----
        bf = ttk.LabelFrame(r, text="Board", padding=8)
        bf.grid(row=1, column=0, sticky="ew", padx=10, pady=(6, 4))
        bf.columnconfigure(1, weight=1)
        ttk.Label(bf, text="Board").grid(row=0, column=0, sticky="w")
        self.cb_board = ttk.Combobox(bf, textvariable=self.v_board, state="readonly", width=48)
        self.cb_board.grid(row=0, column=1, sticky="w", padx=6)
        self.cb_board.bind("<<ComboboxSelected>>", lambda _e: self.on_board_picked())
        self.btn_prog_top = ttk.Button(bf, text="Program & run (F6)", style="Big.TButton",
                                       command=lambda: self.program(no_run=False))
        self.btn_prog_top.grid(row=0, column=2, rowspan=2, sticky="e", padx=(6, 0))
        self.lbl_board = ttk.Label(bf, text="", foreground=GREY, wraplength=640, justify="left")
        self.lbl_board.grid(row=1, column=0, columnspan=2, sticky="w", pady=(4, 0))
        self.lbl_fw = tk.Label(bf, text="", anchor="w", justify="left", wraplength=860,
                               font=("Segoe UI", 9, "bold"))
        self.lbl_fw.grid(row=2, column=0, columnspan=3, sticky="w", pady=(4, 0))
        self.lbl_drift = tk.Label(bf, text="", fg=ORANGE, anchor="w", justify="left", wraplength=860)
        self.lbl_drift.grid(row=3, column=0, columnspan=3, sticky="w")
        bb = ttk.Frame(bf)
        bb.grid(row=4, column=0, columnspan=3, sticky="w", pady=(6, 0))
        self.board_buttons = [
            ttk.Button(bb, text="Add board...", command=self.add_board_dialog),
            ttk.Button(bb, text="Update", command=self.update_board),
            ttk.Button(bb, text="Delete", command=self.delete_board),
            ttk.Button(bb, text="Reload", command=lambda: self.load_boards()),
            ttk.Button(bb, text="Open boards file", command=self.open_boards_file),
        ]
        for b in self.board_buttons:
            b.pack(side="left", padx=(0, 6))

        # ---- Firmware + target ----
        mid = ttk.Frame(r)
        mid.grid(row=2, column=0, sticky="ew", padx=10, pady=4)
        mid.columnconfigure(0, weight=1)
        ff = ttk.LabelFrame(mid, text="Firmware (.s19)", padding=8)
        ff.grid(row=0, column=0, sticky="ew")
        ff.columnconfigure(0, weight=1)
        self.ent_fw = ttk.Entry(ff, textvariable=self.v_fw)
        self.ent_fw.grid(row=0, column=0, sticky="ew")
        self.btn_choose = ttk.Button(ff, text="Choose .s19...", command=self.choose_s19)
        self.btn_choose.grid(row=0, column=1, padx=(6, 0))

        tf = ttk.LabelFrame(mid, text="Target (set by the board; change only for a new board)", padding=8)
        tf.grid(row=1, column=0, sticky="ew", pady=(6, 0))
        ttk.Label(tf, text="BDM target").grid(row=0, column=0, sticky="w")
        self.cb_target = ttk.Combobox(tf, textvariable=self.v_target, values=TARGETS,
                                      state="readonly", width=8)
        self.cb_target.grid(row=0, column=1, sticky="w", padx=(4, 16))
        ttk.Label(tf, text="Flash reg base").grid(row=0, column=2, sticky="w")
        ttk.Entry(tf, textvariable=self.v_base, width=9).grid(row=0, column=3, padx=(4, 16))
        ttk.Label(tf, text="Flash start / end").grid(row=0, column=4, sticky="w")
        ttk.Entry(tf, textvariable=self.v_start, width=9).grid(row=0, column=5, padx=(4, 2))
        ttk.Entry(tf, textvariable=self.v_end, width=9).grid(row=0, column=6, padx=(2, 16))
        ttk.Label(tf, text="Bus clock (Hz)").grid(row=0, column=7, sticky="w")
        ttk.Entry(tf, textvariable=self.v_bus, width=11).grid(row=0, column=8, padx=(4, 0))
        ttk.Label(tf, foreground=GREY, text=(
            "Leave Bus clock blank: the tool measures it (a wrong value mistimes flash writes)."
        )).grid(row=1, column=0, columnspan=7, sticky="w", pady=(4, 0))
        ttk.Checkbutton(tf, text="Verbose (log USB packets)", variable=self.v_verbose).grid(
            row=1, column=7, columnspan=2, sticky="e", pady=(4, 0))

        # ---- actions ----
        af = ttk.Frame(r, padding=(10, 4))
        af.grid(row=3, column=0, sticky="ew")
        self.btn_info = ttk.Button(af, text="Info (F0)", command=lambda: self.run_simple("info"))
        self.btn_ver = ttk.Button(af, text="Version (F1)", command=lambda: self.run_simple("version"))
        self.btn_conn = ttk.Button(af, text="Connect (F2)", command=lambda: self.run_simple("connect"))
        self.btn_read = ttk.Button(af, text="Read to file...", command=self.read_to_file)
        self.btn_erase = ttk.Button(af, text="Mass erase (F5)", command=self.erase)
        self.btn_prog = ttk.Button(af, text="Program & run (F6)", command=lambda: self.program(no_run=False))
        self.btn_prog_norun = ttk.Button(af, text="Program (no run)", command=lambda: self.program(no_run=True))
        for b in (self.btn_info, self.btn_ver, self.btn_conn, self.btn_read):
            b.pack(side="left", padx=(0, 6))
        ttk.Separator(af, orient="vertical").pack(side="left", fill="y", padx=8)
        for b in (self.btn_erase, self.btn_prog_norun, self.btn_prog):
            b.pack(side="left", padx=(0, 6))

        # ---- output ----
        of = ttk.LabelFrame(r, text="Output", padding=6)
        of.grid(row=4, column=0, sticky="nsew", padx=10, pady=(2, 4))
        of.columnconfigure(0, weight=1)
        of.rowconfigure(0, weight=1)
        self.txt = ScrolledText(of, height=14, wrap="word", font=("Consolas", 10),
                                background="#111418", foreground="#d8dee4", insertbackground="#d8dee4")
        self.txt.grid(row=0, column=0, sticky="nsew")
        self.txt.tag_configure("cmd", foreground="#7cc4ff")
        self.txt.tag_configure("ok", foreground="#56d364")
        self.txt.tag_configure("err", foreground="#ff7b72")
        self.txt.tag_configure("hint", foreground="#ffcc66")
        self.txt.configure(state="disabled")
        ob = ttk.Frame(of)
        ob.grid(row=1, column=0, sticky="ew", pady=(4, 0))
        ttk.Button(ob, text="Clear", command=self.clear_output).pack(side="left")
        ttk.Button(ob, text="Save log...", command=self.save_log).pack(side="left", padx=6)
        ttk.Button(ob, text="Open flash history", command=self.open_history).pack(side="left")

        sb = ttk.Frame(r, padding=(10, 2, 10, 6))
        sb.grid(row=5, column=0, sticky="ew")
        self.lbl_status = tk.Label(sb, textvariable=self.v_status, anchor="w", font=("Segoe UI", 10, "bold"))
        self.lbl_status.pack(side="left")
        ttk.Label(sb, text=f"v{APP_VERSION}", foreground=GREY).pack(side="right")

        self.run_buttons = [self.btn_info, self.btn_ver, self.btn_conn, self.btn_read, self.btn_erase,
                            self.btn_prog, self.btn_prog_norun, self.btn_prog_top, self.btn_choose]

    # ---------------- output pane ----------------
    def log(self, text, tag=None):
        self._insert(text if text.endswith("\n") else text + "\n", tag)

    def _insert(self, text, tag=None):
        t = self.txt
        t.configure(state="normal")
        # engine progress lines end in a bare CR: overwrite the line in place
        for piece in re.split(r"(\r)", text):
            if piece == "\r":
                self.pending_cr = True
                continue
            if not piece:
                continue
            if self.pending_cr:
                if piece.startswith("\n"):
                    pass
                else:
                    t.delete("end-1c linestart", "end-1c")
                self.pending_cr = False
            t.insert("end", piece, tag)
        t.see("end")
        t.configure(state="disabled")

    def clear_output(self):
        self.txt.configure(state="normal")
        self.txt.delete("1.0", "end")
        self.txt.configure(state="disabled")
        self.pending_cr = False

    def save_log(self):
        stamp = datetime.datetime.now().strftime("%Y-%m-%d %H%M")
        path = filedialog.asksaveasfilename(
            title="Save output", defaultextension=".txt", initialdir=str(Path.home() / "Documents"),
            initialfile=f"NXP Flash Tool log {stamp}.txt", filetypes=[("Text", "*.txt")])
        if path:
            Path(path).write_text(self.txt.get("1.0", "end-1c"), encoding="utf-8")
            self.log(f"Saved log: {path}", "ok")

    def open_history(self):
        if HISTORY_FILE.exists() and hasattr(os, "startfile"):
            os.startfile(str(HISTORY_FILE))
        elif HISTORY_FILE.exists():
            self.log(str(HISTORY_FILE))
        else:
            messagebox.showinfo(APP_NAME, f"No flash history yet.\nIt will be written to:\n{HISTORY_FILE}")

    # ---------------- boards ----------------
    def load_boards(self, initial=False):
        self.boards_error = ""
        try:
            data = load_json(BOARDS_FILE, [])
            if not isinstance(data, list) or not all(isinstance(b, dict) and b.get("name") for b in data):
                raise ValueError("expected a list of boards, each with a \"name\"")
            self.boards = data
        except (ValueError, OSError) as e:
            self.boards = []
            self.boards_error = f"{BOARDS_FILE.name} could not be read: {e}. It will not be overwritten."
            self.log(self.boards_error, "err")
        names = [NONE_BOARD] + [b["name"] for b in self.boards]
        self.cb_board["values"] = names
        want = self.v_board.get() if not initial else self.cfg.get("board", "")
        if initial and not want and self.boards:
            want = self.boards[0]["name"]
        if want in names and want != NONE_BOARD:
            self.v_board.set(want)
            self.apply_board(self.board_by_name(want))
        else:
            self.v_board.set(NONE_BOARD)
            if initial:
                m = self.cfg.get("manual", {})
                self.v_fw.set(m.get("firmware", ""))
                self.v_target.set(m.get("target", DEFAULTS["target"]))
                self.v_base.set(m.get("flashBase", DEFAULTS["flashBase"]))
                self.v_start.set(m.get("flashStart", DEFAULTS["flashStart"]))
                self.v_end.set(m.get("flashEnd", DEFAULTS["flashEnd"]))
                self.v_bus.set(m.get("busHz", DEFAULTS["busHz"]))
        if not initial:
            self.log(f"Reloaded {BOARDS_FILE.name}: {len(self.boards)} board(s).")
        self.refresh_status()

    def board_by_name(self, name):
        return next((b for b in self.boards if b.get("name") == name), None)

    def current_board(self):
        return self.board_by_name(self.v_board.get())

    def apply_board(self, b):
        if not b:
            return
        self.v_target.set(b.get("target") or DEFAULTS["target"])
        self.v_base.set(b.get("flashBase") or DEFAULTS["flashBase"])
        self.v_start.set(b.get("flashStart") or DEFAULTS["flashStart"])
        self.v_end.set(b.get("flashEnd") or DEFAULTS["flashEnd"])
        self.v_bus.set(b.get("busHz") or "")
        fw = resolve_fw(b.get("firmware"))
        self.v_fw.set(str(fw) if fw else "")

    def on_board_picked(self):
        self.apply_board(self.current_board())
        self.save_cfg()
        self.refresh_status()

    def settings_from_ui(self):
        return {"target": self.v_target.get(), "flashBase": self.v_base.get().strip(),
                "flashStart": self.v_start.get().strip(), "flashEnd": self.v_end.get().strip(),
                "busHz": self.v_bus.get().strip()}

    def drift(self, b):
        """Which settings differ from the saved board."""
        diffs = []
        cur = self.settings_from_ui()
        if (b.get("target") or DEFAULTS["target"]) != cur["target"]:
            diffs.append("target")
        for k in ("flashBase", "flashStart", "flashEnd"):
            try:
                if parse_int(b.get(k) or DEFAULTS[k], k) != parse_int(cur[k], k):
                    diffs.append(k)
            except ValueError:
                diffs.append(k)
        if (b.get("busHz") or "").strip() != cur["busHz"]:
            diffs.append("bus clock")
        saved = resolve_fw(b.get("firmware"))
        now = self.v_fw.get().strip()
        if (str(saved) if saved else "") != now:
            try:
                same = saved and now and Path(now).resolve() == saved.resolve()
            except OSError:
                same = False
            if not same:
                diffs.append("firmware file")
        return diffs

    def refresh_status(self):
        b = self.current_board()
        if b:
            bits = [f"Product {b['productPN']}" if b.get("productPN") else "",
                    f"Board {b['boardPN']}" if b.get("boardPN") else "",
                    b.get("mcu", "")]
            desc = "   ".join(x for x in bits if x)
            if b.get("notes"):
                desc += f"\n{b['notes']}"
            self.lbl_board.configure(text=desc)
        else:
            self.lbl_board.configure(text="Manual settings: everything below is set by hand.")

        fw = self.v_fw.get().strip()
        self.fw_sha = ""
        if not fw:
            self.lbl_fw.configure(text="No firmware file chosen.", fg=RED)
        elif not Path(fw).is_file():
            self.lbl_fw.configure(text=f"Firmware file not found: {fw}", fg=RED)
        else:
            try:
                self.fw_sha = sha256_of(fw)
            except OSError as e:
                self.lbl_fw.configure(text=f"Firmware file can't be read: {e}", fg=RED)
            else:
                short = self.fw_sha[:8]
                name = Path(fw).name
                want = (b or {}).get("sha256", "").lower()
                if b and want and want == self.fw_sha:
                    self.lbl_fw.configure(fg=GREEN, text=(
                        f"OK  {name}  matches the saved fingerprint (SHA-256 {short}...)"))
                elif b and want:
                    self.lbl_fw.configure(fg=ORANGE, text=(
                        f"CHECK  {name} is NOT the file saved for this board "
                        f"(SHA-256 {short}..., expected {want[:8]}...). Check it before flashing."))
                elif b:
                    self.lbl_fw.configure(fg=ORANGE, text=(
                        f"{name}: no fingerprint saved for this board (SHA-256 {short}...). "
                        "Update to record it."))
                else:
                    self.lbl_fw.configure(fg=GREY, text=f"{name}  (SHA-256 {short}...)")
        d = self.drift(b) if b else []
        self.lbl_drift.configure(text=(
            f"Settings changed from the saved board ({', '.join(d)}). Update to keep them, "
            "or pick the board again to restore." if d else ""))
        if d:
            self.lbl_drift.grid()
        else:
            self.lbl_drift.grid_remove()
        prog_ok = self.v_target.get() in PROGRAMMABLE
        if not self.proc:
            for btn in (self.btn_erase, self.btn_prog, self.btn_prog_norun, self.btn_prog_top):
                btn.state(["!disabled"] if prog_ok else ["disabled"])

    def choose_s19(self):
        start = self.v_fw.get().strip()
        init = str(Path(start).parent) if start else str(PKG_DIR / "firmware")
        path = filedialog.askopenfilename(title="Choose firmware", initialdir=init,
                                          filetypes=[("S-record", "*.s19 *.S19 *.srec *.mot"), ("All", "*.*")])
        if path:
            self.v_fw.set(str(Path(path)))
            self.save_cfg()

    def write_boards(self, boards):
        if self.boards_error:
            messagebox.showerror(APP_NAME, self.boards_error)
            return False
        tmp = BOARDS_FILE.with_suffix(".json.tmp")
        try:
            tmp.write_text(json.dumps(boards, indent=2, sort_keys=True) + "\n", encoding="utf-8")
            os.replace(tmp, BOARDS_FILE)
        except OSError as e:
            messagebox.showerror(APP_NAME, f"Could not save {BOARDS_FILE}:\n{e}")
            return False
        self.boards = boards
        return True

    def board_from_ui(self, base):
        cur = self.settings_from_ui()
        for k in ("flashBase", "flashStart", "flashEnd"):
            parse_int(cur[k], k)
        if cur["busHz"]:
            parse_int(cur["busHz"], "Bus clock")
        b = dict(base)
        b.update(cur)
        fw = self.v_fw.get().strip()
        b["firmware"] = portable_fw(fw) if fw else ""
        b["sha256"] = sha256_of(fw) if fw and Path(fw).is_file() else ""
        same_map = (cur["target"] == "hcs08" and parse_int(cur["flashBase"], "") == 0x1820
                    and parse_int(cur["flashStart"], "") == 0xC000 and parse_int(cur["flashEnd"], "") == 0xFFFF)
        b.setdefault("device", "mc9s08aw16" if same_map else "custom")
        return b

    def add_board_dialog(self):
        if self.proc:
            return
        d = tk.Toplevel(self.root)
        d.title("Add board")
        d.transient(self.root)
        d.grab_set()
        fields = [("name", "Name (e.g. Oven controller)"), ("productPN", "Product part number(s)"),
                  ("boardPN", "Board part number"), ("mcu", "Microcontroller (e.g. MC9S08AW16)"),
                  ("notes", "Notes")]
        vars_ = {}
        for i, (k, label) in enumerate(fields):
            ttk.Label(d, text=label).grid(row=i, column=0, sticky="w", padx=10, pady=4)
            vars_[k] = tk.StringVar()
            ttk.Entry(d, textvariable=vars_[k], width=48).grid(row=i, column=1, padx=10, pady=4)
        ttk.Label(d, foreground=GREY, wraplength=480, text=(
            "Saves the current target, flash map, bus clock and .s19 file (with its SHA-256 "
            "fingerprint) as a new board.")).grid(row=len(fields), column=0, columnspan=2, padx=10, pady=6)

        def ok():
            name = vars_["name"].get().strip()
            if not name:
                messagebox.showerror(APP_NAME, "The board needs a name.", parent=d)
                return
            if self.board_by_name(name) or name == NONE_BOARD:
                messagebox.showerror(APP_NAME, f"A board named '{name}' already exists.", parent=d)
                return
            try:
                b = self.board_from_ui({k: v.get().strip() for k, v in vars_.items()})
            except ValueError as e:
                messagebox.showerror(APP_NAME, str(e), parent=d)
                return
            if self.write_boards(self.boards + [b]):
                d.destroy()
                self.load_boards()
                self.v_board.set(name)
                self.on_board_picked()
                self.log(f"Added board '{name}'.", "ok")

        bf = ttk.Frame(d)
        bf.grid(row=len(fields) + 1, column=0, columnspan=2, pady=(0, 10))
        ttk.Button(bf, text="Add", command=ok).pack(side="left", padx=6)
        ttk.Button(bf, text="Cancel", command=d.destroy).pack(side="left", padx=6)

    def update_board(self):
        b = self.current_board()
        if not b or self.proc:
            return
        if not messagebox.askyesno(APP_NAME, (
                f"Update '{b['name']}'?\n\nSaves the current target, flash map, bus clock and .s19 "
                "file (with its fingerprint) into this board.")):
            return
        try:
            nb = self.board_from_ui(b)
        except ValueError as e:
            messagebox.showerror(APP_NAME, str(e))
            return
        boards = [nb if x is b else x for x in self.boards]
        if self.write_boards(boards):
            self.log(f"Updated board '{b['name']}'.", "ok")
            self.refresh_status()

    def delete_board(self):
        b = self.current_board()
        if not b or self.proc:
            return
        if not messagebox.askyesno(APP_NAME, (
                f"Delete '{b['name']}'?\n\nRemoves it from {BOARDS_FILE.name}. "
                "The firmware file is not touched."), icon="warning"):
            return
        if self.write_boards([x for x in self.boards if x is not b]):
            self.v_board.set(NONE_BOARD)
            self.load_boards()
            self.log(f"Deleted board '{b['name']}'.")

    def open_boards_file(self):
        if hasattr(os, "startfile"):
            subprocess.Popen(["explorer", "/select,", str(BOARDS_FILE)])
        else:
            self.log(str(BOARDS_FILE))

    # ---------------- config ----------------
    def save_cfg(self):
        cfg = {"board": self.v_board.get() if self.current_board() else "",
               "geometry": self.root.geometry()}
        m = self.settings_from_ui()
        m["firmware"] = self.v_fw.get().strip()
        cfg["manual"] = m
        try:
            STATE_DIR.mkdir(parents=True, exist_ok=True)
            CONFIG_FILE.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
        except OSError:
            pass

    # ---------------- preflight ----------------
    def preflight(self):
        self.log(f"{APP_NAME} {APP_VERSION}")
        self.log(f"Python {sys.version.split()[0]}: {find_console_python()}")
        self.log(f"Engine: {ENGINE}" + ("" if ENGINE.exists() else "   (MISSING)"),
                 None if ENGINE.exists() else "err")
        if os.name == "nt":
            dll = LIBUSB_DIR / "libusb-1.0.dll"
            self.log(f"libusb: {dll}" + ("" if dll.exists() else "   (MISSING)"), None if dll.exists() else "err")
        try:
            import usb  # noqa: F401
            self.log(f"pyusb {getattr(usb, '__version__', '?')}")
        except Exception:
            self.log("pyusb is not installed for this Python. Run setup.bat.", "err")
        self.log(f"Boards: {BOARDS_FILE}  ({len(self.boards)} board(s))")
        self.log("")

    # ---------------- running the engine ----------------
    def engine_args(self):
        cur = self.settings_from_ui()
        args = []
        if self.v_verbose.get():
            args.append("-v")
        args += ["--target", cur["target"]]
        if cur["busHz"]:
            bus = parse_int(cur["busHz"], "Bus clock")
            if bus <= 0:
                raise ValueError("Bus clock must be blank (measured) or a positive number of Hz")
            args += ["--bus", str(bus)]
        for flag, key, label in (("--flash-base", "flashBase", "Flash reg base"),
                                 ("--flash-start", "flashStart", "Flash start"),
                                 ("--flash-end", "flashEnd", "Flash end")):
            args += [flag, hex(parse_int(cur[key], label))]
        return args

    def start(self, title, sub_args, action=None):
        if self.proc:
            return
        try:
            argv = [find_console_python(), "-u", str(ENGINE)] + self.engine_args() + sub_args
        except ValueError as e:
            messagebox.showerror(APP_NAME, str(e))
            return
        env = dict(os.environ)
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"
        if LIBUSB_DIR.is_dir():
            env["PATH"] = str(LIBUSB_DIR) + os.pathsep + env.get("PATH", "")
        flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
        shown = " ".join(f'"{a}"' if " " in a else a for a in ["usbdm_flash.py"] + argv[3:])
        self.log(f"$ {shown}", "cmd")
        try:
            self.proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                         stdin=subprocess.DEVNULL, cwd=str(APP_DIR), env=env,
                                         creationflags=flags)
        except OSError as e:
            self.proc = None
            self.log(f"Could not start the engine: {e}", "err")
            return
        b = self.current_board() or {}
        fw = self.v_fw.get().strip()
        self.run_info = {"title": title, "action": action, "t0": time.time(), "out": [],
                         "board": b.get("name", ""), "productPN": b.get("productPN", ""),
                         "boardPN": b.get("boardPN", ""),
                         "firmware": fw if action in ("program", "program_norun") else "",
                         "sha": self.fw_sha if action in ("program", "program_norun") else "",
                         "sha_ok": (bool(b.get("sha256")) and b.get("sha256", "").lower() == self.fw_sha)
                         if action in ("program", "program_norun") else ""}
        if action == "read":
            self.run_info["firmware"] = sub_args[-1]
        self.set_running(True)
        threading.Thread(target=self._reader, args=(self.proc,), daemon=True).start()
        self.tick()

    def _reader(self, proc):
        dec = codecs.getincrementaldecoder("utf-8")(errors="replace")
        while True:
            chunk = proc.stdout.read1(4096) if hasattr(proc.stdout, "read1") else proc.stdout.read(1)
            if not chunk:
                break
            self.out_q.put(("text", dec.decode(chunk)))
        tail = dec.decode(b"", final=True)
        if tail:
            self.out_q.put(("text", tail))
        rc = proc.wait()
        self.out_q.put(("done", rc))

    def drain_output(self):
        try:
            while True:
                kind, val = self.out_q.get_nowait()
                if kind == "text":
                    val = val.replace("\r\n", "\n")
                    if self.run_info is not None:
                        self.run_info["out"].append(val)
                    self._insert(val)
                else:
                    self.finish(val)
        except queue.Empty:
            pass
        self.root.after(80, self.drain_output)

    def tick(self):
        if self.proc and self.run_info:
            secs = int(time.time() - self.run_info["t0"])
            self.v_status.set(f"Working: {self.run_info['title']} ({secs} s)... keep the board powered.")
            self.lbl_status.configure(fg=ORANGE)
            self.root.after(500, self.tick)

    def set_running(self, running):
        for b in self.run_buttons + self.board_buttons:
            b.state(["disabled"] if running else ["!disabled"])
        self.cb_board.configure(state="disabled" if running else "readonly")
        self.cb_target.configure(state="disabled" if running else "readonly")
        if not running:
            self.refresh_status()

    def finish(self, rc):
        info = self.run_info or {}
        self.proc = None
        out = "".join(info.get("out", []))
        secs = time.time() - info.get("t0", time.time())
        if self.pending_cr:
            self._insert("\n")
        if rc == 0:
            self.log(f"Done: {info.get('title', '')} OK ({secs:.0f} s)", "ok")
            self.v_status.set(f"Done: {info.get('title', '')} OK ({secs:.0f} s)")
            self.lbl_status.configure(fg=GREEN)
        else:
            self.log(f"FAILED: {info.get('title', '')} (exit {rc}, {secs:.0f} s)", "err")
            self.v_status.set(f"FAILED: {info.get('title', '')} (exit {rc}). See the output.")
            self.lbl_status.configure(fg=RED)
            h = hint_for(out, rc)
            if h:
                self.log("What to do: " + h, "hint")
        if info.get("action"):
            self.write_history(info, rc, out, secs)
        self.log("")
        self.run_info = None
        self.set_running(False)

    def write_history(self, info, rc, out, secs):
        m = re.search(r"SDID\s+0x([0-9A-Fa-f]{4})", out)
        bus = re.search(r"bus clock\s+([\d.]+)\s*MHz", out)
        row = {"timestamp": datetime.datetime.now().isoformat(timespec="seconds"),
               "computer": os.environ.get("COMPUTERNAME", ""), "user": os.environ.get("USERNAME", ""),
               "action": info["action"], "board": info["board"], "product_pn": info["productPN"],
               "board_pn": info["boardPN"], "firmware": info["firmware"], "sha256": info["sha"],
               "sha_matches_board": info["sha_ok"], "result": "OK" if rc == 0 else "FAILED",
               "exit_code": rc, "sdid": ("0x" + m.group(1).upper()) if m else "",
               "bus_mhz": bus.group(1) if bus else "", "seconds": f"{secs:.0f}"}
        try:
            STATE_DIR.mkdir(parents=True, exist_ok=True)
            new = not HISTORY_FILE.exists()
            with open(HISTORY_FILE, "a", newline="", encoding="utf-8") as fh:
                w = csv.DictWriter(fh, fieldnames=HISTORY_COLS)
                if new:
                    w.writeheader()
                w.writerow(row)
        except OSError as e:
            self.log(f"(flash history not written: {e})", "err")

    # ---------------- actions ----------------
    def run_simple(self, sub):
        titles = {"info": "Info (F0)", "version": "Version (F1)", "connect": "Connect (F2)"}
        self.start(titles[sub], [sub])

    def read_to_file(self):
        b = self.current_board()
        stamp = datetime.datetime.now().strftime("%Y-%m-%d %H%M")
        base = (b["name"] if b else "Board") + f" read-out {stamp}.s19"
        path = filedialog.asksaveasfilename(
            title="Save the chip's current firmware as", defaultextension=".s19",
            initialdir=str(Path.home() / "Documents"), initialfile=base,
            filetypes=[("S-record", "*.s19")])
        if path:
            self.start("Read to file", ["read", str(Path(path))], action="read")

    def _board_line(self):
        b = self.current_board()
        if not b:
            return "Board: (manual settings)"
        pn = f" ({b['boardPN']})" if b.get("boardPN") else ""
        return f"Board: {b['name']}{pn}"

    def erase(self):
        if not messagebox.askyesno(APP_NAME, (
                f"Mass erase the chip?\n\n{self._board_line()}\n\nThis wipes the board's firmware. "
                "It will not run until it is programmed again."), icon="warning", default="no"):
            return
        self.start("Mass erase (F5)", ["erase"], action="erase")

    def program(self, no_run):
        fw = self.v_fw.get().strip()
        if not fw or not Path(fw).is_file():
            messagebox.showerror(APP_NAME, "Choose a firmware .s19 file first (the firmware line is red).")
            return
        self.refresh_status()
        b = self.current_board()
        want = (b or {}).get("sha256", "").lower()
        if b and want and want == self.fw_sha:
            fp = f"SHA-256 {self.fw_sha[:8]}... matches the saved board."
            icon = "question"
        elif b and want:
            fp = (f"WARNING: SHA-256 {self.fw_sha[:8]}... is NOT the file saved for this board "
                  f"(expected {want[:8]}...).")
            icon = "warning"
        else:
            fp = f"SHA-256 {self.fw_sha[:8]}... (no saved fingerprint to compare)."
            icon = "warning"
        what = "programs and verifies it (no restart)" if no_run else \
            "programs, verifies and restarts it"
        if not messagebox.askyesno(APP_NAME, (
                f"Program this board?\n\n{self._board_line()}\nFile: {Path(fw).name}\n{fp}\n\n"
                f"This erases the whole chip, {what}. About 2 minutes. Keep the board powered "
                "and the pod connected until it says Done."), icon=icon,
                default="yes" if icon == "question" else "no"):
            return
        sub = ["program", str(Path(fw))] + (["--no-run"] if no_run else [])
        self.start("Program (no run)" if no_run else "Program & run (F6)", sub,
                   action="program_norun" if no_run else "program")

    def on_close(self):
        if self.proc:
            if not messagebox.askyesno(APP_NAME, (
                    "A flash operation is still running. Closing now can leave the chip half "
                    "programmed or blank.\n\nClose anyway?"), icon="warning", default="no"):
                return
            try:
                self.proc.kill()
            except OSError:
                pass
        self.save_cfg()
        self.root.destroy()


def main():
    if os.name == "nt":
        try:
            import ctypes
            ctypes.windll.shcore.SetProcessDpiAwareness(1)
        except Exception:
            pass
        try:
            import ctypes
            ctypes.windll.shell32.SetCurrentProcessExplicitAppUserModelID("BlinkingSun.NXPFlashTool")
        except Exception:
            pass
    root = tk.Tk()
    FlashToolApp(root)
    root.mainloop()


if __name__ == "__main__":
    try:
        main()
    except Exception:
        import traceback
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        (STATE_DIR / "startup_error.log").write_text(traceback.format_exc(), encoding="utf-8")
        raise
