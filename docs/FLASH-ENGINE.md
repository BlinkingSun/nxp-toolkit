# Flash engine: how `usbdm_flash.py` works

`Firmware Flash Tool/usbdm_flash.py` programs HCS08 flash through a USBDM pod using nothing but
Python and pyusb (libusb). The macOS app and the Windows tool both run it unchanged; it also
works on its own from a terminal.

```
  NXP Toolkit (macOS app) / NXP Flash Tool (Windows)
              │  runs as a child process, streams its output
  ┌───────────▼──────────────────────────────────────────┐
  │ CLI + orchestration   S19 parse → checks → connect → │
  │                       FCDIV → erase → blank check →   │
  │                       program → verify → run          │
  │ HCS08 flash algorithm FCDIV/FPROT/FSTAT/FCMD over BDM │
  │ USBDM command layer   CMD_USBDM_* (set target, opts,  │
  │                       connect, reset, read/write mem) │
  │ USB transport         EP0 version, bulk EP1 OUT/EP2 IN│
  └───────────┬──────────────────────────────────────────┘
              │ USB (libusb)
        [ JS16 USBDM pod ] ── 6-pin BDM ── [ HCS08 target, own supply ]
```

## Protocol

Written from the USBDM host source (`podonoghue/usbdm-eclipse-makefiles-build`):

- **Version** over EP0 (`CMD_USBDM_GET_VER` = 12, vendor IN request). Pods older than USBDM
  4.12.1, and JB16 (EP0-only) hardware, are refused.
- **Bulk framing**: OUT packet `[length][command][parameters…]` on EP1, reply on EP2 with the
  status code in byte 0. JMxx-class pods (the JS16) use a toggle bit in the command byte;
  firmware V5 uses a 2-bit sequence number. A `BUSY` reply is retried with back-off.
- **Commands used**: `SET_TARGET` (1), `GET_BDM_STATUS` (4), `GET_CAPABILITIES` (5),
  `SET_OPTIONS` (6), `CONNECT` (15), `GET_SPEED` (17), `READ_STATUS_REG` (20),
  `WRITE_CONTROL_REG` (21), `TARGET_RESET` (22), `TARGET_GO` (24), `TARGET_HALT` (25),
  `WRITE_MEM` (32), `READ_MEM` (33).
- **Options** (4.12.1 format): target Vdd **off**, guess speed, auto-reconnect, and for HCS08 the
  SBDFR address `0x1801` for a BDM software reset. The engine stops if the pod reports that the
  target has no external power.

## Session

1. Open the pod, set the target type (`hcs08`, `rs08`, `hcs12`, `cfv1`), send the options.
2. Connect, then reset into **special mode** (background): the CPU halts before its first
   instruction and the pins return to their reset state, so the board's outputs are released.
3. Set `BDCSCR.CLKSW` so the BDM clock is the bus clock, reconnect, and read the bus clock the
   pod measured with SYNC.
4. Report SDID (`0x1806`), FOPT (security), FPROT and FCDIV.

`connect`, `dump` and `read` restart the target in normal mode at the end unless
`--leave-halted` is given. `--reset-pin` uses the RESET line instead of a software reset.

## HCS08 flash algorithm

The CPU is halted in background mode, so nothing fetches from flash while a flash command
runs. That lets the engine drive the flash controller directly over BDM, one register write
at a time, with no RAM-resident routine:

| Step | Registers (offset from `--flash-base`, `0x1820` on the AW family) |
|---|---|
| Flash clock | FCDIV (+0) = divider giving FCLK in 150–200 kHz (aim 175 kHz), PRDIV8 above 12.8 MHz bus; written then read back |
| Unprotect, clear errors | FPROT (+4) ← `0xFF`; FSTAT (+5) ← FACCERR \| FPVIO |
| Mass erase | write `0xFF` to the flash start, FCMD (+6) ← `0x41`, FSTAT ← FCBEF, poll FCCF |
| Blank check | read the whole window, every byte must be `0xFF` |
| Program | for each non-`0xFF` byte: write it, FCMD ← `0x20`, FSTAT ← FCBEF, poll FCCF; stop on FACCERR/FPVIO |
| Verify | read back every programmed range and compare with the image |
| Run | reset in normal mode |

The bus clock comes from the SYNC measurement unless `--bus` is given. A wrong `--bus` gives
a wrong FCDIV and mistimed flash writes, so leave it out.

## Safety checks before anything is written

- Every S-record checksum is checked; an image with no data records is rejected.
- Any byte outside `--flash-start`…`--flash-end` → refused (wrong map or wrong image).
- NVOPT (`0xFFBF`) must have SEC = `10` (unsecured). An image that leaves it `0xFF` (erased)
  or secured would lock the part after the next reset → refused.
- `read` refuses a secured part and only saves when two full reads are identical.
- `erase` and `program` are refused for targets other than `hcs08`.

## Performance

Byte-by-byte programming over BDM costs several USB round trips per byte: expect roughly
130 bytes per second with a JS16 pod, so about two minutes to fill the 16 KB flash of an
MC9S08AW16, verify included.

## Bring-up steps (new pod or new board)

| Step | Command | Proves |
|---|---|---|
| F0 | `info` | libusb loads, the pod enumerates |
| F1 | `version` | USB framing works (firmware ≥ 4.12.1) |
| F2 | `connect` | BDM connects, chip ID and bus clock read, security state |
| F3 | `dump 0xFFFE 2` | memory reads (the reset vector) |
| F4 | `read backup.s19` | full read-out, two reads identical |
| F5 | `erase` | mass erase + blank check |
| F6 | `program image.s19` | program + verify + run |

Run them in order; each one depends on the previous. `-v` prints every USB packet.
