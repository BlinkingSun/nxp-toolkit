# NXP Toolkit

**Port, compile and flash NXP/Freescale HCS08 firmware without CodeWarrior and without a
Windows-only programmer.** A native macOS app (plus a Windows flash tool) that turns the open
SDCC compiler and a USB BDM pod into a full toolchain: bring a legacy CodeWarrior project
across, build the `.s19`, and program the chip over BDM with verify.

[**Download for macOS**](https://github.com/BlinkingSun/nxp-toolkit/releases/latest) (universal, signed and notarized)
· [**Download for Windows**](https://github.com/BlinkingSun/nxp-toolkit/releases/latest) (offline package, Windows 10/11 x64)

![Flash Tool tab](docs/images/flash-tool.png)

## What it does

| | |
|---|---|
| **Flash Tool** | Programs **HCS08** microcontrollers through an inexpensive **JS16 USBDM** pod over libusb: chip ID, security check, mass erase, blank check, program, full verify, run. Reads a chip's firmware back to `.s19` (read twice and compared) before you overwrite it. Its own Python engine talks the USBDM protocol directly, so no USBDM host software and no P&E/CodeWarrior install is needed. |
| **Board list** | Save each product once (device, flash map, firmware `.s19` and its **SHA-256**). Pick the board, check the firmware line is green, press **Program & run (F6)**. A wrong or changed file shows orange before anything is written. |
| **Compiler** | A GUI over **SDCC** with all 25 of its targets, presets for HCS08 memory maps, a live command preview, and compile / assemble / preprocess / syntax / `packihx` / `makebin` actions. |
| **Port** | Scans a legacy **CodeWarrior for HCS08 + Processor Expert** project and writes a porting brief for Claude: detected MCU, hand-written vs. generated files, a census of the CodeWarrior constructs that block an SDCC build, a CodeWarrior → SDCC translation key, a phased plan with a safety gate for heater/motor/watchdog code, and the target `sdcc` command. |
| **API + MCP** | A loopback JSON API and an MCP server (`nxp-toolkit`), so Claude or any agent can add boards, check fingerprints and run the flash steps, with `confirm: true` required for anything that writes the chip. Every call shows live in the window. |
| **Windows** | **NXP Flash Tool** for Windows 10/11: the same engine and board list in a tkinter GUI, shipped as an offline package (Python, pyusb, libusb and the Zadig USB driver installer included) with a flash history log. |

## Processors covered

### Flash programming (USBDM BDM)

| Part | Flash window | Status |
|---|---|---|
| **MC9S08AW16** | `0xC000`–`0xFFFF` (16 KB) | **Hardware-validated**: production firmware read out, erased, programmed, verified and run, from the command line and from the app |
| MC9S08AW32 | `0x8000`–`0xFFFF` (32 KB) | Preset from the data sheet, not bench-tested |
| MC9S08AW48 | `0x4000`–`0xFFFF` (48 KB) | Preset from the data sheet, not bench-tested |
| MC9S08AW60 | `0x1860`–`0xFFFF` (upper 59 KB block) | Preset from the data sheet, not bench-tested |
| Other HCS08 (S08) parts | **Custom…**: enter the flash register base and window from the data sheet | Expected to work on parts that use the same flash controller commands (byte program `0x20`, mass erase `0x41`) and a flash window in the 64 KB map; not tested |

The **RS08**, **HCS12** and **ColdFire V1** BDM targets can be selected for connect and memory
dump (the pod supports them; experimental and untested here). Programming them is **not
implemented**, and the engine refuses.
Parts with paged flash above 64 KB, or the newer FTMRE flash controller (S08PT/PA), are not
supported for programming.

Pod: a **JS16-based USBDM** (VID `16D0` PID `0567`, USBDM firmware **4.12.1 or newer**) with the
standard 6-pin BDM cable. See [docs/HARDWARE.md](docs/HARDWARE.md).

### Compiler (SDCC 4.5 targets)

| SDCC port | Processor family |
|---|---|
| `s08`, `hc08` | NXP/Freescale **HCS08** and **HC08** (presets for MC9S08AW16 and MC9S08AW60) |
| `mcs51` | Intel **8051 / MCS-51** and derivatives (small/medium/large/huge models) |
| `ds390`, `ds400`, `TININative` | Maxim/Dallas **DS80C390 / DS80C400** |
| `z80`, `z180`, `ez80_z80`, `z80n`, `r800` | Zilog **Z80**, **Z180**, **eZ80** (Z80 mode), **Z80N** (ZX Spectrum Next), ASCII **R800** |
| `r2k`, `r2ka`, `r3ka` | Rabbit **2000**, **2000A**, **3000A** |
| `sm83` | Sharp **SM83** (Game Boy CPU) |
| `tlcs90` | Toshiba **TLCS-90** |
| `stm8` | STMicroelectronics **STM8** |
| `pic14`, `pic16` | Microchip **PIC12/PIC16** (14-bit core) and **PIC18** (pick the part as the sub-processor; needs gputils) |
| `pdk13`, `pdk14`, `pdk15` | Padauk 13/14/15-bit-core microcontrollers |
| `mos6502`, `mos65c02` | MOS **6502** and WDC **65C02** |
| `f8` | SDCC's **f8** architecture |

The Compiler tab drives whatever `sdcc` is installed, so the list follows your SDCC build.
HCS08 (`s08`) is the target this toolkit was built for and is used for production firmware;
the `mcs51` sample in `Example Project/` builds as a smoke test; the other ports are passed
through to SDCC and have not been individually tested here.

### Port (legacy projects)

**CodeWarrior for Microcontrollers (HCS08) + Processor Expert** projects: `IO_Map.h` register
maps, `Vectors.c`, SmartLinker `.prm` files, PE beans, `@address` placement, `interrupt`,
inline HC08 `asm`, `.Bits.` access and `#pragma`s. MCU detection recognises `MC9S08…`,
`MC9S12…` and `MC68…` names.

## Install

### macOS (13 Ventura or later, Apple Silicon or Intel)

1. Download `NXP-Toolkit-<version>-macOS.dmg` from
   [Releases](https://github.com/BlinkingSun/nxp-toolkit/releases/latest) and drag
   **NXP Toolkit** to Applications. It is signed with a Developer ID and notarized by Apple.
2. Install the toolchain it drives:

   ```sh
   brew install sdcc libusb          # compiler + USB backend
   python3 -m pip install pyusb      # for the flash engine
   ```

   The app looks for the first `python3` that can import pyusb (Homebrew's or python.org's),
   and adds Homebrew's paths itself, so it works when launched from Finder.
3. Plug in the USBDM pod and press **Info (F0)** on the Flash Tool tab. macOS needs no driver.

### Windows (10/11, x64)

1. Download `NXP-Toolkit-<version>-Windows.zip` from
   [Releases](https://github.com/BlinkingSun/nxp-toolkit/releases/latest) and unzip it anywhere.
2. Run `setup.bat` (installs Python 3.13 for the current user and pyusb, offline, no admin).
3. Once per PC, with the pod plugged in, run `install-pod-driver.bat` (Zadig binds Microsoft's
   WinUSB driver to the pod; admin prompt).
4. Run `NXP Flash Tool.bat`.

`README.txt` in the package covers every step, and `SETUP-WITH-CLAUDE.md` lets a Claude Code
session on the PC walk you through it. The Windows version is the Flash Tool only.

## Flash a board

1. Power the board **from its own supply** (the engine never powers the target from the pod).
2. Connect the 6-pin BDM cable, pin 1 to pin 1.
3. First time: Board = *None*, pick the **Device** (or **Custom…**), leave **Bus clock** blank,
   choose the `.s19`, then **Add board…**. Afterwards just pick the board.
4. Optional: **Read to file…** to keep what the chip runs now.
5. **Program & run (F6)**. Filling the 16 KB flash of an MC9S08AW16 takes about 2 minutes
   (byte programming over BDM, every byte verified afterwards).

Built-in guards: the engine refuses an image that would **secure** the chip (NVOPT `0xFFBF`
erased or secured), refuses bytes outside the flash window, checks the target has its own
power, measures the bus clock by BDM SYNC and sets the flash clock (FCDIV) inside the
150–200 kHz spec, blank-checks after erase and verifies the whole image after programming.

### Command line

The engine also runs on its own (macOS and Windows):

```sh
cd "Firmware Flash Tool"
python3 usbdm_flash.py info                      # list pods
python3 usbdm_flash.py version                   # pod firmware and capabilities
python3 usbdm_flash.py connect                   # chip ID (SDID), bus clock, security
python3 usbdm_flash.py dump 0xFFFE 2             # reset vector
python3 usbdm_flash.py read backup.s19           # read flash twice, compare, save
python3 usbdm_flash.py program firmware.s19      # erase + program + verify + run
python3 usbdm_flash.py --flash-start 0x8000 program app.s19   # another flash window
```

`-v` logs every USB packet. How it works: [docs/FLASH-ENGINE.md](docs/FLASH-ENGINE.md).

## Compile for HCS08

![Compiler tab](docs/images/compiler.png)

Point the Compiler tab at a folder of `.c` files, pick port `s08`, click a **Project Defaults**
preset (it sets C99, size optimisation, `--stack-auto` and the memory map), then
**Compile & Link (⌘B)**. [`examples/s08-blink`](examples/s08-blink) is a minimal MC9S08AW
program (COP off, NVOPT set, one pin toggling) with a `build.sh` that uses the same options.

### SDCC `s08` gotchas (learned on a real CodeWarrior → SDCC port)

- **`--stack-loc` is a compile-time option.** SDCC emits the stack setup into `main()`'s module
  when it compiles it; passed only at link time it is ignored and the stack lands at `0x7FFF`,
  outside RAM. Check the reset code reads `ldhx #<stack+1>` / `txs`.
- **The default calling convention is not reentrant** (static parameters, static mul/div
  helpers). If interrupts and the main loop both do `int`/`long` arithmetic, build with
  `--stack-auto`.
- **`PORT |= mask` is never a `BSET`.** SDCC compiles it as load-or-store, so a main-loop write
  to a port that an ISR also writes must be wrapped in `sei`/`cli`. (A one-bit bit-field declared
  with `__at()` does compile to `bset`/`bclr`.)
- **Set NVOPT (`0xFFBF`) in every image.** An erased `0xFF` *secures* an HCS08 part. CodeWarrior
  projects usually set it in the linker file; an SDCC port has to do it in C
  (`__at(0xFFBF) const unsigned char NVOPT_INIT = 0x7E;`).
- **Unused interrupt vectors stay `0xFFFF`.** CodeWarrior fills them with a default handler; with
  SDCC, give every enabled interrupt a handler.
- **Don't trust bitfield layout.** Convert CodeWarrior `.Bits.` / `MergedBits` access to explicit
  masks; SDCC and CodeWarrior don't have to lay out bitfields the same way.
- **Initialise globals explicitly** rather than relying on uninitialised RAM being zero.
- **Re-validate safety paths on the bench.** Heater, over-temperature, watchdog and motor code
  compiled by a different compiler is new code until it has been tested on hardware.

## Port a CodeWarrior project

On the **Port** tab choose the project folder, **Generate context (⌘G)**, **Copy context (⇧⌘C)**,
and paste it into Claude Code opened on that folder. Claude reads the real files and follows the
phased plan in the brief (foundation PoC → clock and tick → peripherals → inputs → read-only
sensors → non-volatile settings → actuators → safety re-qualification → parity). The tool briefs; it deliberately
does not auto-translate. The generator also runs alone:
`python3 "Port Context/port_context.py" /path/to/project > brief.md`.

## API and MCP (agents)

The app serves JSON on **`http://127.0.0.1:17931`** (loopback only; `NXP_PORT` changes it).

| Route | What it does |
|---|---|
| `GET /status` | selected board, settings, `.s19` path, SHA-256 and whether it matches the board, engine, current run |
| `GET /openapi.json` | the route list |
| `GET /boards` | saved boards, plus the device presets and BDM targets a board may use |
| `POST /boards/add` | add a product `{name, productPN, boardPN, mcu, firmware, device?, target?, flashBase?, flashStart?, flashEnd?, busHz?, notes?}` (SHA-256 computed from the file) |
| `POST /boards/update` · `/delete` · `/select` · `/reload` | change, remove, pick in the window, re-read the file |
| `GET`/`POST /settings` | the Flash Tool's settings |
| `POST /run` | `{action: info, version, connect, dump, read, erase, program, program_norun}`; erase and program need `confirm: true` |
| `GET /output?since=N` | output pane text and run state |
| `POST /output/clear`, `POST /show` | clear the pane; bring the window forward on a tab |

`mcp/nxptoolkit_mcp.py` relays the API as MCP tools (`status`, `list_boards`, `add_board`,
`update_board`, `delete_board`, `select_board`, `reload_boards`, `set_settings`, `run_action`,
`get_output`, `clear_output`, `show`, `launch_app`). Register it with Claude Code:

```sh
python3 -m pip install "mcp>=1.30,<2"
claude mcp add -s user nxp-toolkit -- python3 "/path/to/nxp-toolkit/mcp/nxptoolkit_mcp.py"
```

`NXPTOOLKIT_APP` points `launch_app` at the app if it is not in `/Applications`.

## Build from source

```sh
./build.sh                                  # NXP Toolkit.app, ad-hoc signed, this Mac's arch
NXP_ARCH=universal ./build.sh               # Apple Silicon + Intel
NXP_SIGN_ID="Developer ID Application: …" NXP_ARCH=universal ./build.sh   # hardened runtime
scripts/make_dmg.sh                         # signed, notarized DMG (see the script header)
```

No Xcode project: `swiftc` from the Command Line Tools builds `Sources/*.swift`, and the flash
engine and port script are copied into the app. Saved boards live in
`~/Library/Application Support/NXP Toolkit/Flash Boards.json` (or in a `Flash Boards.json`
next to the app, for a portable copy). Windows package: see [Windows/README.md](Windows/README.md).

| Path | Contents |
|---|---|
| `Sources/` | the SwiftUI app (`NXPToolkit.swift`) and the HTTP API (`ControlServer.swift`) |
| `Firmware Flash Tool/usbdm_flash.py` | the USBDM flash engine (Python + pyusb) |
| `Port Context/port_context.py` | the porting-brief generator |
| `mcp/` | MCP server for Claude and other agents |
| `Windows/` | NXP Flash Tool for Windows, package builder, GUI tests |
| `examples/s08-blink/` | minimal MC9S08AW program for SDCC |
| `Example Project/` | minimal 8051 program (Compiler tab smoke test) |
| `docs/` | flash engine internals, hardware notes, screenshots |

## Status and testing

| Area | Tested |
|---|---|
| Flash engine on macOS, MC9S08AW16, JS16 USBDM 4.12.1 | read-out, mass erase, blank check, program, verify, run on real boards (CLI and GUI) |
| Windows Flash Tool | setup, install check, GUI (22 scripted checks with a stand-in engine), real engine start-up on Windows 11. A full flash on Windows has not been run yet |
| AW32 / AW48 / AW60 presets, Custom parts | data-sheet values; not bench-tested |
| RS08 / HCS12 / ColdFire V1 | connect/dump selectable; not tested; no programming |
| Compiler | `s08` used for production firmware; `mcs51` sample; other ports untested |
| Port | used for a real CodeWarrior + Processor Expert → SDCC port on the MC9S08AW16 |

## Acknowledgements

- [USBDM](https://github.com/podonoghue) by Peter O'Donoghue: the pod firmware and the host
  source the engine's protocol layer was written from.
- [SDCC](https://sdcc.sourceforge.net), [libusb](https://libusb.info),
  [pyusb](https://github.com/pyusb/pyusb), [Zadig/libwdi](https://github.com/pbatard/libwdi).
  Third-party files in the Windows package: [Windows/vendor/THIRD-PARTY.txt](Windows/vendor/THIRD-PARTY.txt).

## License

MIT, see [LICENSE](LICENSE). NXP, Freescale, CodeWarrior and Processor Expert are trademarks
of NXP B.V. This project is independent and is not affiliated with, sponsored or endorsed by
NXP Semiconductors.
