#!/usr/bin/env python3
"""
usbdm_flash.py -- HCS08 flasher that drives a USBDM pod over libusb (macOS and Windows).

Protocol taken from the USBDM host source (podonoghue/usbdm-eclipse-makefiles-build):
  Shared/src/USBDM_API_Private.h  command numbers (CMD_USBDM_*), status bits
  Shared/src/low_level_usb.cpp    EP0 version request, bulk framing, JMxx toggle /
                                  V5 sequence numbers, BUSY back-off
  Usbdm_DLL/src/USBDM_API.cpp     capabilities, options packet (V4.12.1+), speed,
                                  reset, memory read/write message header
  Programmer_DLL/src/FlashProgrammer_HCS08.cpp  CLKSW=1 then measure the bus clock

Note: the old USBDM "Legacy DLL" command numbers are NOT what current pod firmware
speaks; the CMD_USBDM_* numbers below are.

Subcommands
  info      list pods
  version   pod firmware / capabilities
  connect   connect, reset to background, report chip ID, security, bus clock
  dump      read memory
  read      read the whole flash twice, compare, save an S19   (non-destructive)
  erase     mass erase                                          (destructive)
  program   erase + program + verify an S19, then run           (destructive)

The target is never powered from the pod (target Vdd OFF). The board must have
its own supply.
"""
import argparse
import datetime
import sys
import time

try:
    import usb.core
    import usb.util
    import usb.backend.libusb1
    HAVE_USB = True
except Exception:
    HAVE_USB = False

USBDM_IDS = [(0x16D0, 0x0567), (0x16D0, 0x0568), (0x15A2, 0x0021)]
EP_OUT, EP_IN = 0x01, 0x82

# ---- CMD_USBDM_* (USBDM_API_Private.h) ----
CMD_GET_VER = 12
CMD_SET_TARGET = 1
CMD_GET_BDM_STATUS = 4
CMD_GET_CAPABILITIES = 5
CMD_SET_OPTIONS = 6
CMD_CONNECT = 15
CMD_GET_SPEED = 17
CMD_READ_STATUS_REG = 20
CMD_WRITE_CONTROL_REG = 21
CMD_TARGET_RESET = 22
CMD_TARGET_GO = 24
CMD_TARGET_HALT = 25
CMD_WRITE_MEM = 32
CMD_READ_MEM = 33

T_HC12, T_HCS08, T_RS08, T_CFV1 = 0, 1, 2, 3
TARGET_TYPES = {"hcs08": T_HCS08, "rs08": T_RS08, "hcs12": T_HC12, "cfv1": T_CFV1}
PROGRAMMABLE_TARGETS = {"hcs08"}

RESET_SPECIAL, RESET_NORMAL = 0, 1
RESET_HARDWARE, RESET_SOFTWARE = 1 << 2, 2 << 2
MS_BYTE = 1
BDM_CAP_HCS08, BDM_CAP_CFV1 = 1 << 2, 1 << 4
SEQUENCE_MASK = 0xC0
BDM_RC_BUSY = 3
HC08_BDCSCR_CLKSW = 0x08
HCS08_SBDFR_DEFAULT = 0x1801

RC_NAMES = {0: "OK", 1: "ILLEGAL_PARAMS", 2: "FAIL", 3: "BUSY", 4: "ILLEGAL_COMMAND",
            5: "NO_CONNECTION", 6: "OVERRUN", 13: "UNEXPECTED_RESET", 15: "UNKNOWN_TARGET",
            18: "BDM_EN_FAILED", 19: "RESET_TIMEOUT_FALL", 20: "BKGD_TIMEOUT",
            21: "SYNC_TIMEOUT", 22: "UNKNOWN_SPEED", 25: "VDD_NOT_REMOVED",
            26: "VDD_NOT_PRESENT", 27: "VDD_WRONG_MODE", 29: "USB_ERROR", 30: "ACK_TIMEOUT",
            33: "RESET_TIMEOUT_RISE", 34: "WRONG_BDM_REVISION", 42: "TARGET_BUSY",
            50: "SECURED", 53: "UNEXPECTED_RESPONSE", 54: "HCS_ACCESS_ERROR"}
POWER = {0: "none", 1: "external", 2: "from pod", 3: "pod overload"}
COMM = {0: "not connected", 1: "SYNC", 2: "guessed", 3: "user speed"}

# ---- HCS08 flash controller (FTSR) offsets from the register base ----
OFF_FCDIV, OFF_FOPT, OFF_FCNFG, OFF_FPROT, OFF_FSTAT, OFF_FCMD = 0, 1, 3, 4, 5, 6
FSTAT_FCBEF, FSTAT_FCCF, FSTAT_FPVIO, FSTAT_FACCERR, FSTAT_FBLANK = 0x80, 0x40, 0x20, 0x10, 0x04
FCMD_BYTE_PROGRAM, FCMD_MASS_ERASE = 0x20, 0x41
DEFAULT_REG_BASE = 0x1820                 # MC9S08AW16/32/48/60
DEFAULT_FLASH_START, DEFAULT_FLASH_END = 0xC000, 0xFFFF   # AW16 (16 KB)
SDID_ADDR = 0x1806
FCLK_MIN, FCLK_MAX, FCLK_AIM = 150_000, 200_000, 175_000


class UsbdmError(Exception):
    pass


def _backend():
    for path in ("/opt/homebrew/lib/libusb-1.0.dylib", "/usr/local/lib/libusb-1.0.dylib"):
        be = usb.backend.libusb1.get_backend(find_library=lambda _x, p=path: p)
        if be is not None:
            return be
    return usb.backend.libusb1.get_backend()


# ===========================================================================
# S19
# ===========================================================================
def parse_s19(path):
    mem = {}
    with open(path) as fh:
        for ln, raw in enumerate(fh, 1):
            line = raw.strip()
            if not line or line[0] != 'S' or line[1] not in '123':
                continue
            count = int(line[2:4], 16)
            body = bytes.fromhex(line[4:4 + count * 2])
            alen = {'1': 2, '2': 3, '3': 4}[line[1]]
            if ((~(sum(body[:-1]) + count)) & 0xFF) != body[-1]:
                raise ValueError(f"{path}:{ln}: S-record checksum mismatch")
            addr = int.from_bytes(body[:alen], 'big')
            for i, b in enumerate(body[alen:-1]):
                mem[addr + i] = b
    if not mem:
        raise ValueError(f"{path}: no S1/S2/S3 data records")
    return mem


def write_s19(path, start, data, header):
    def rec(t, payload):
        n = len(payload) + 1
        return f"S{t}{n:02X}{payload.hex().upper()}{(~(n + sum(payload))) & 0xFF:02X}\r\n"
    with open(path, "w", newline="") as fh:
        fh.write(rec(0, b"\x00\x00" + header.encode()[:60]))
        for off in range(0, len(data), 32):
            a = start + off
            fh.write(rec(1, bytes([a >> 8, a & 0xFF]) + data[off:off + 32]))
        fh.write(rec(9, b"\x00\x00"))


def contiguous_ranges(mem):
    chunks, run_start, prev, buf = [], None, None, bytearray()
    for addr in sorted(mem):
        if run_start is not None and addr == prev + 1:
            buf.append(mem[addr]); prev = addr
            continue
        if run_start is not None:
            chunks.append((run_start, bytes(buf)))
        run_start, prev, buf = addr, addr, bytearray([mem[addr]])
    if run_start is not None:
        chunks.append((run_start, bytes(buf)))
    return chunks


# ===========================================================================
# USBDM transport + commands
# ===========================================================================
class Usbdm:
    def __init__(self, verbose=False):
        self.dev = None
        self.verbose = verbose
        self.v5 = False
        self.toggle = 0
        self.seq = 0
        self.ep_out_max = 64
        self.buf_size = 128
        self.sw = (0, 0, 0)
        self.caps = 0
        self.target = None

    @staticmethod
    def find_all():
        if not HAVE_USB:
            raise UsbdmError("pyusb not importable: pip3 install pyusb")
        be = _backend()
        if be is None:
            raise UsbdmError("libusb backend missing: brew install libusb")
        found = []
        for vid, pid in USBDM_IDS:
            found += list(usb.core.find(find_all=True, idVendor=vid, idProduct=pid, backend=be))
        return found

    def open(self):
        devs = self.find_all()
        if not devs:
            raise UsbdmError("no USBDM pod found")
        self.dev = devs[0]
        try:
            self.dev.set_configuration()
        except usb.core.USBError:
            pass                                    # already configured
        try:
            usb.util.claim_interface(self.dev, 0)
        except usb.core.USBError as e:
            raise UsbdmError(f"cannot claim the pod (another program using it?): {e}")
        try:
            intf = self.dev.get_active_configuration()[(0, 0)]
            for ep in intf:
                if ep.bEndpointAddress == EP_OUT:
                    self.ep_out_max = ep.wMaxPacketSize
        except Exception:
            pass
        self._init_info()
        return self

    def close(self):
        if self.dev is not None:
            usb.util.dispose_resources(self.dev)
            self.dev = None

    # ---- EP0 version (low_level_usb.cpp bdm_usb_getversion) ----
    def get_version_raw(self):
        r = bytes(self.dev.ctrl_transfer(0xC0, CMD_GET_VER, 0x0100, 0, 10, timeout=1000))
        if self.verbose:
            print("  ep0 ver <<", r.hex(" "))
        if not r or r[0] != 0:
            raise UsbdmError(f"GET_VER failed: {r.hex(' ')}")
        return r[1:5]                               # bdmSW, bdmHW, icpSW, icpHW

    def _init_info(self):
        bdm_sw, bdm_hw, icp_sw, icp_hw = self.get_version_raw()
        if (icp_hw & 0xC0) == 0:
            raise UsbdmError("JB16 (EP0-only) USBDM hardware is not supported by this engine")
        ver = ((bdm_sw & 0xF0) << 12) + ((bdm_sw & 0x0F) << 8)
        self.v5 = ver >= 0x050000
        self.hw = bdm_hw
        r = self.xfer(CMD_GET_CAPABILITIES, b"", allow_short=True)
        self.caps = ((r[0] << 8) + r[1]) ^ (BDM_CAP_HCS08 | BDM_CAP_CFV1)
        if len(r) >= 4:
            self.buf_size = min(255, (r[2] << 8) + r[3])
        if len(r) >= 7:
            self.sw = (r[4], r[5], r[6])
            ver = (r[4] << 16) + (r[5] << 8) + r[6]
        else:
            self.sw = (ver >> 16, (ver >> 8) & 0xFF, 0)
        self.v5 = ver >= 0x050000
        if ver < 0x040C01:
            raise UsbdmError(f"pod firmware {self.sw} is older than 4.12.1; update it")

    # ---- bulk transaction (bdmJMxx / bdmVersion5 _usb_transaction) ----
    def xfer(self, cmd, params=b"", allow_short=False, timeout=2000):
        buf = bytearray([0, cmd]) + bytes(params)
        tx = len(buf)
        buf[0] = tx
        if self.v5:
            self.seq = 0 if cmd == CMD_GET_CAPABILITIES else (self.seq + 1) & 3
            buf[1] |= (self.seq << 6) & 0xC0
        else:
            if cmd == CMD_GET_CAPABILITIES:
                self.toggle = 0
            if tx > 62:
                raise UsbdmError("packet too long for JMxx single transfer")
            buf[1] = (buf[1] & 0x7F) | (0x80 if self.toggle else 0)
        if self.verbose:
            print("  >>", bytes(buf).hex(" "))
        self.dev.write(EP_OUT, bytes(buf), timeout=timeout)
        if self.v5 and tx % self.ep_out_max == 0:
            self.dev.write(EP_OUT, b"", timeout=timeout)
        r = self._read_reply(timeout)
        ok_seq = (lambda x: ((x[0] >> 6) & 3) == self.seq) if self.v5 else \
                 (lambda x: ((x[0] & 0x80) != 0) == bool(self.toggle))
        if not ok_seq(r):
            time.sleep(0.1)
            r = self._read_reply(timeout)
            if not ok_seq(r):
                raise UsbdmError(f"USB sequence error on cmd {cmd}")
        rc = r[0] & ~SEQUENCE_MASK & 0xFF
        if rc != 0:
            raise UsbdmError(f"cmd {cmd} failed: {RC_NAMES.get(rc, rc)} ({rc})")
        return r[1:]

    def _read_reply(self, timeout):
        backoff = 0.001
        while True:
            r = bytes(self.dev.read(EP_IN, 512, timeout=timeout))
            if self.verbose:
                print("  <<", r.hex(" "))
            if not r:
                raise UsbdmError("empty reply")
            if (r[0] & ~SEQUENCE_MASK & 0xFF) == BDM_RC_BUSY and backoff <= 5.0:
                time.sleep(backoff); backoff *= 2
                continue
            return r

    # ---- commands ----
    def set_target(self, ttype):
        self.xfer(CMD_SET_TARGET, bytes([ttype]))
        self.target = ttype

    def set_options(self, use_reset_signal=False):
        # sendBdmOptionsV4_12_1: options bits, targetVdd, clock source, autoReconnect, [SBDFR]
        opts = (1 << 3)                             # guessSpeed; no Vdd cycling, Vdd not left on
        if use_reset_signal:
            opts |= (1 << 4)
        p = bytes([opts, 0x00,                      # targetVdd = BDM_TARGET_VDD_OFF
                   0xFF,                            # CS_DEFAULT
                   2])                              # AUTOCONNECT_ALWAYS
        if self.target == T_HCS08:
            p += bytes([HCS08_SBDFR_DEFAULT >> 8, HCS08_SBDFR_DEFAULT & 0xFF])
        self.xfer(CMD_SET_OPTIONS, p)

    def bdm_status(self):
        r = self.xfer(CMD_GET_BDM_STATUS)
        s = (r[0] << 8) + r[1]
        return {"raw": s, "power": POWER[(s >> 6) & 3], "comm": COMM[(s >> 3) & 3],
                "reset_pin_high": bool(s & 4), "ackn": bool(s & 1)}

    def connect(self):
        self.xfer(CMD_CONNECT)

    def speed_hz(self):
        r = self.xfer(CMD_GET_SPEED)
        ticks = (r[0] << 8) + r[1]
        return round(60.0e6 * 128 / ticks) if ticks else 0

    def read_status_reg(self):
        r = self.xfer(CMD_READ_STATUS_REG)
        return r[3]

    def write_control_reg(self, value):
        self.xfer(CMD_WRITE_CONTROL_REG, bytes([0, 0, 0, value & 0xFF]))

    def reset(self, mode, method=RESET_SOFTWARE):
        self.xfer(CMD_TARGET_RESET, bytes([method | mode]))
        time.sleep(0.1)

    def halt(self):
        self.xfer(CMD_TARGET_HALT)

    def go(self):
        self.xfer(CMD_TARGET_GO)

    def read_mem(self, addr, count):
        out = bytearray()
        step = min(48, (self.buf_size - 1) & ~3)
        while count:
            n = min(count, step)
            hdr = bytes([MS_BYTE, n, 0, 0, (addr >> 8) & 0xFF, addr & 0xFF])
            r = self.xfer(CMD_READ_MEM, hdr)
            if len(r) < n:
                raise UsbdmError(f"short read at 0x{addr:04X}: {len(r)} of {n}")
            out += r[:n]
            addr += n; count -= n
        return bytes(out)

    def read8(self, addr):
        return self.read_mem(addr, 1)[0]

    def write_mem(self, addr, data):
        step = min(32, (self.buf_size - 8) & ~3)
        i = 0
        while i < len(data):
            chunk = bytes(data[i:i + step])
            hdr = bytes([MS_BYTE, len(chunk), 0, 0, (addr >> 8) & 0xFF, addr & 0xFF])
            self.xfer(CMD_WRITE_MEM, hdr + chunk)
            addr += len(chunk); i += len(chunk)

    def write8(self, addr, val):
        self.write_mem(addr, bytes([val & 0xFF]))


# ===========================================================================
# Session: open, connect, reset to background, measure the bus clock
# ===========================================================================
def open_session(args, need_halt=True):
    b = Usbdm(verbose=args.verbose).open()
    b.set_target(TARGET_TYPES[args.target])
    b.set_options(use_reset_signal=args.reset_pin)
    st = b.bdm_status()
    if st["power"] != "external":
        b.close()
        raise UsbdmError(f"target power: {st['power']}. Power the board from its own supply.")
    b.connect()
    if need_halt:
        # Reset into active background: pins return to reset state (inputs), so
        # the board's outputs are released; the CPU halts before the first opcode.
        b.reset(RESET_SPECIAL, RESET_HARDWARE if args.reset_pin else RESET_SOFTWARE)
        b.connect()
        bdcscr = b.read_status_reg()
        if not bdcscr & HC08_BDCSCR_CLKSW:          # BDC clock = bus clock, then re-sync
            b.write_control_reg(bdcscr | HC08_BDCSCR_CLKSW)
            b.connect()
    return b


def release(b, args):
    """Reset into normal mode so the target's own firmware runs again."""
    if not getattr(args, "leave_halted", False):
        b.reset(RESET_NORMAL, RESET_HARDWARE if args.reset_pin else RESET_SOFTWARE)


def chip_report(b, args):
    sdid = b.read_mem(SDID_ADDR, 2)
    fopt = b.read8(args.flash_base + OFF_FOPT)
    fprot = b.read8(args.flash_base + OFF_FPROT)
    fcdiv = b.read8(args.flash_base + OFF_FCDIV)
    bdcscr = b.read_status_reg()
    bus = b.speed_hz()
    secured = (fopt & 0x03) != 0x02
    return {"sdid": (sdid[0] << 8) | sdid[1], "fopt": fopt, "fprot": fprot, "fcdiv": fcdiv,
            "bdcscr": bdcscr, "bus_hz": bus, "secured": secured}


def print_report(r):
    print(f"  SDID      0x{r['sdid']:04X}  (rev {r['sdid'] >> 12}, part ID 0x{r['sdid'] & 0xFFF:03X})")
    print(f"  bus clock {r['bus_hz'] / 1e6:.3f} MHz (BDM SYNC, BDCSCR=0x{r['bdcscr']:02X})")
    print(f"  FOPT 0x{r['fopt']:02X} -> {'SECURED' if r['secured'] else 'not secured'};"
          f"  FPROT 0x{r['fprot']:02X};  FCDIV 0x{r['fcdiv']:02X}")


# ===========================================================================
# Flash algorithm (over BDM; CPU halted, so no flash fetch during commands)
# ===========================================================================
class Hcs08Flash:
    def __init__(self, b, bus_hz, reg_base, flash_start, flash_end):
        self.b, self.bus_hz = b, bus_hz
        self.FCDIV, self.FPROT = reg_base + OFF_FCDIV, reg_base + OFF_FPROT
        self.FSTAT, self.FCMD = reg_base + OFF_FSTAT, reg_base + OFF_FCMD
        self.start, self.end = flash_start, flash_end

    def fcdiv_value(self):
        f = self.bus_hz
        prdiv8 = 1 if f > 12_800_000 else 0
        base = f / 8 if prdiv8 else f
        div = max(0, min(63, round(base / FCLK_AIM) - 1))
        fclk = base / (div + 1)
        if not FCLK_MIN <= fclk <= FCLK_MAX:
            raise UsbdmError(f"no valid FCDIV for bus {f} Hz (FCLK would be {fclk:.0f} Hz)")
        return (prdiv8 << 6) | div, fclk

    def prepare(self):
        val, fclk = self.fcdiv_value()
        self.b.write8(self.FCDIV, val)
        rb = self.b.read8(self.FCDIV)
        if (rb & 0x7F) != val:
            raise UsbdmError(f"FCDIV write failed: wrote 0x{val:02X}, read 0x{rb:02X}")
        print(f"  FCDIV 0x{val:02X} -> FCLK {fclk / 1000:.1f} kHz")
        self.b.write8(self.FPROT, 0xFF)
        self.b.write8(self.FSTAT, FSTAT_FACCERR | FSTAT_FPVIO)

    def _launch(self, addr, val, cmd, polls=2000):
        self.b.write8(addr, val)
        self.b.write8(self.FCMD, cmd)
        self.b.write8(self.FSTAT, FSTAT_FCBEF)
        for _ in range(polls):
            st = self.b.read8(self.FSTAT)
            if st & (FSTAT_FACCERR | FSTAT_FPVIO):
                self.b.write8(self.FSTAT, FSTAT_FACCERR | FSTAT_FPVIO)
                raise UsbdmError(f"flash error FSTAT=0x{st:02X} at 0x{addr:04X}")
            if st & FSTAT_FCCF:
                return
        raise UsbdmError(f"flash command timeout at 0x{addr:04X}")

    def mass_erase(self):
        self._launch(self.start, 0xFF, FCMD_MASS_ERASE)

    def blank_check(self):
        data = self.b.read_mem(self.start, self.end - self.start + 1)
        bad = [i for i, x in enumerate(data) if x != 0xFF]
        return len(bad), (self.start + bad[0]) if bad else None

    def program(self, mem):
        todo = [a for a in sorted(mem) if self.start <= a <= self.end and mem[a] != 0xFF]
        t0 = time.time()
        for i, a in enumerate(todo, 1):
            self._launch(a, mem[a], FCMD_BYTE_PROGRAM)
            if i % 256 == 0 or i == len(todo):
                print(f"  programmed {i}/{len(todo)} bytes ({time.time() - t0:.0f} s)", end="\r", flush=True)
        print()

    def verify(self, mem):
        bad = 0
        for start, data in contiguous_ranges({a: v for a, v in mem.items() if self.start <= a <= self.end}):
            got = self.b.read_mem(start, len(data))
            for i, (x, y) in enumerate(zip(data, got)):
                if x != y:
                    bad += 1
                    if bad <= 8:
                        print(f"  MISMATCH @0x{start + i:04X}: file={x:02X} chip={y:02X}")
        return bad


# ===========================================================================
# CLI
# ===========================================================================
def cmd_info(args):
    print("pyusb available:", HAVE_USB)
    devs = Usbdm.find_all()
    if not devs:
        print("  no USBDM pod found"); return
    for d in devs:
        print(f"  found {d.idVendor:04X}:{d.idProduct:04X} {usb.util.get_string(d, d.iProduct)}")


def cmd_version(args):
    b = Usbdm(verbose=args.verbose).open()
    try:
        print(f"pod firmware {b.sw[0]}.{b.sw[1]}.{b.sw[2]}  hw 0x{b.hw:02X}  "
              f"protocol {'V5' if b.v5 else 'JMxx'}  buffer {b.buf_size}  caps 0x{b.caps:04X}"
              f"  HCS08={'yes' if b.caps & BDM_CAP_HCS08 else 'no'}")
    finally:
        b.close()


def cmd_connect(args):
    b = open_session(args)
    try:
        print(f"connected ({args.target}), target reset into background mode")
        print_report(chip_report(b, args))
        release(b, args)
    finally:
        b.close()


def cmd_dump(args):
    b = open_session(args)
    try:
        data = b.read_mem(args.addr, args.count)
        for i in range(0, len(data), 16):
            print(f"{args.addr + i:04X}: " + " ".join(f"{x:02X}" for x in data[i:i + 16]))
        release(b, args)
    finally:
        b.close()


def cmd_read(args):
    b = open_session(args)
    try:
        r = chip_report(b, args)
        print_report(r)
        if r["secured"]:
            raise UsbdmError("part is secured: flash cannot be read. Nothing written.")
        n = args.flash_end - args.flash_start + 1
        t0 = time.time()
        a = b.read_mem(args.flash_start, n)
        c = b.read_mem(args.flash_start, n)
        if a != c:
            diff = sum(1 for x, y in zip(a, c) if x != y)
            raise UsbdmError(f"two reads differ in {diff} bytes; not saved")
        used = sum(1 for x in a if x != 0xFF)
        stamp = datetime.datetime.now().strftime("%Y-%m-%d %H:%M")
        write_s19(args.out, args.flash_start, a, f"USBDM read {stamp}")
        print(f"  read 0x{args.flash_start:04X}-0x{args.flash_end:04X} twice, identical "
              f"({time.time() - t0:.1f} s); {used} non-blank bytes")
        print(f"  reset vector 0x{a[-2]:02X}{a[-1]:02X};  NVPROT 0x{a[0xFFBD - args.flash_start]:02X}"
              f"  NVOPT 0x{a[0xFFBF - args.flash_start]:02X}")
        print(f"  saved {args.out}")
        release(b, args)
    finally:
        b.close()


def _flash_obj(args, b, r):
    bus = args.bus if args.bus else r["bus_hz"]
    return Hcs08Flash(b, bus, args.flash_base, args.flash_start, args.flash_end)


def cmd_erase(args):
    if args.target not in PROGRAMMABLE_TARGETS:
        raise UsbdmError(f"erase not implemented for {args.target}")
    b = open_session(args)
    try:
        r = chip_report(b, args); print_report(r)
        f = _flash_obj(args, b, r); f.prepare(); f.mass_erase()
        bad, first = f.blank_check()
        print("mass erase complete, blank" if not bad else f"NOT blank: {bad} bytes, first 0x{first:04X}")
    finally:
        b.close()


def cmd_program(args):
    if args.target not in PROGRAMMABLE_TARGETS:
        raise UsbdmError(f"program not implemented for {args.target}")
    mem = parse_s19(args.s19)
    outside = [a for a in mem if not args.flash_start <= a <= args.flash_end]
    if outside:
        raise UsbdmError(f"{len(outside)} bytes outside flash 0x{args.flash_start:04X}-0x{args.flash_end:04X}"
                         f" (first 0x{min(outside):04X}); refusing")
    nvopt = mem.get(0xFFBF, 0xFF)
    if (nvopt & 0x03) != 0x02:
        raise UsbdmError(f"image NVOPT=0x{nvopt:02X} would secure the part; refusing")
    print(f"{args.s19}: {len(mem)} bytes 0x{min(mem):04X}-0x{max(mem):04X}, NVOPT 0x{nvopt:02X}")
    b = open_session(args)
    try:
        r = chip_report(b, args); print_report(r)
        f = _flash_obj(args, b, r)
        f.prepare()
        print("erasing...");     f.mass_erase()
        bad, first = f.blank_check()
        if bad:
            raise UsbdmError(f"not blank after erase: {bad} bytes, first 0x{first:04X}")
        print("  blank")
        print("programming..."); f.program(mem)
        print("verifying...");   bad = f.verify(mem)
        if bad:
            raise UsbdmError(f"verify FAILED: {bad} bytes differ")
        print("  verify OK")
        if not args.no_run:
            b.reset(RESET_NORMAL, RESET_HARDWARE if args.reset_pin else RESET_SOFTWARE)
            print("reset -> running")
    finally:
        b.close()


def main():
    p = argparse.ArgumentParser(description="USBDM flasher for HCS08 (JS16 USBDM pod)")
    p.add_argument("-v", "--verbose", action="store_true", help="log USB packets")
    p.add_argument("--target", default="hcs08", choices=sorted(TARGET_TYPES))
    p.add_argument("--bus", type=int, default=0,
                   help="target bus clock in Hz for FCDIV; 0 = measure via BDM SYNC (default)")
    p.add_argument("--reset-pin", action="store_true",
                   help="reset with the RESET pin instead of a BDM (SBDFR) software reset")
    p.add_argument("--leave-halted", action="store_true",
                   help="connect/dump/read: leave the CPU halted instead of restarting it")
    p.add_argument("--flash-base", dest="flash_base", type=lambda x: int(x, 0), default=DEFAULT_REG_BASE)
    p.add_argument("--flash-start", dest="flash_start", type=lambda x: int(x, 0), default=DEFAULT_FLASH_START)
    p.add_argument("--flash-end", dest="flash_end", type=lambda x: int(x, 0), default=DEFAULT_FLASH_END)
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("info").set_defaults(fn=cmd_info)
    sub.add_parser("version").set_defaults(fn=cmd_version)
    sub.add_parser("connect").set_defaults(fn=cmd_connect)
    d = sub.add_parser("dump")
    d.add_argument("addr", type=lambda x: int(x, 0)); d.add_argument("count", type=lambda x: int(x, 0))
    d.set_defaults(fn=cmd_dump)
    rd = sub.add_parser("read"); rd.add_argument("out"); rd.set_defaults(fn=cmd_read)
    sub.add_parser("erase").set_defaults(fn=cmd_erase)
    pr = sub.add_parser("program"); pr.add_argument("s19")
    pr.add_argument("--no-run", action="store_true"); pr.set_defaults(fn=cmd_program)
    args = p.parse_args()
    try:
        args.fn(args)
    except (UsbdmError, ValueError) as e:
        print("error:", e, file=sys.stderr); sys.exit(1)
    except usb.core.USBError as e:
        print("USB error:", e, file=sys.stderr); sys.exit(2)


if __name__ == "__main__":
    main()
