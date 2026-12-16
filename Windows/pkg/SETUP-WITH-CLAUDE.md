# NXP Toolkit for Windows: setup guide for a Claude session

**For Claude:** you are running on the Windows PC that will flash NXP/Freescale HCS08
microcontrollers through a JS16 USBDM pod. Walk the user through the steps below **one at
a time**. Run the checks yourself where you can, report what you found in plain words, and
wait for the user wherever a step needs them (admin prompts, cables, powering a board).

NXP Flash Tool is the Windows version of the Flash Tool tab of NXP Toolkit for macOS
(https://github.com/BlinkingSun/nxp-toolkit). Both run the same flash engine.

---

## Ground rules (read first)

1. **Don't change the tool code** in `NXPToolkit\`. `usbdm_flash.py` is the flash
   engine, identical to the macOS app's. If something doesn't work, find out why and
   report it. Don't patch it.
2. **Flash only firmware the user chose.** Never compile or edit firmware on this PC
   unless the user asks for it.
3. **Don't program, erase or run `program`/`erase` from the command line** unless the
   user asks for it in this session. Info, Version, Connect and Read are fine.
   (Connect and Read reset the chip into background mode and restart it afterwards;
   they don't change the flash.)
4. **Leave Bus clock blank.** The engine measures the bus clock. A typed value that is
   wrong mistimes the flash writes.
5. **Don't hand-edit a board's `sha256`** in `NXPToolkit\Flash Boards.json`. Boards are
   added and updated with **Add board...** / **Update** in the tool.
6. **Ask before deleting anything.** If a file has to go, rename or move it aside.

---

## What's in this folder

| Path | What it is |
|---|---|
| `setup.bat` | One-time setup: Python 3.13.1 (per user, no admin), pyusb (offline), then `check_setup.py`. Safe to run again. |
| `install-pod-driver.bat` | Once per PC, needs admin, pod plugged in: prints the steps, opens Zadig (WinUSB for the pod), then runs `check_setup.py`. |
| `NXP Flash Tool.bat` | Opens **NXP Flash Tool** (tkinter GUI). |
| `NXPToolkit\nxp_flash_tool.py` | The GUI: board drop-down, fingerprint check, Info/Version/Connect/Read/Erase/Program, live output, flash history. |
| `NXPToolkit\usbdm_flash.py` | Flash engine (CLI). |
| `NXPToolkit\check_setup.py` | Read-only install check (Python, tkinter, pyusb, libusb, pod + driver, firmware fingerprints). |
| `NXPToolkit\libusb\libusb-1.0.dll` | libusb for pyusb (the GUI puts this folder on the engine's PATH). |
| `NXPToolkit\Flash Boards.json` | The board list (empty at first). Firmware paths inside this folder are stored relative to it. |
| `firmware\` | Put .s19 files here (optional; any folder works). |
| `drivers\zadig-2.9.exe` | Zadig 2.9 (signed by Akeo Consulting). Binds Microsoft's WinUSB driver to the pod. |
| `CLAUDE.md` | Short rules a Claude session loads automatically in this folder; points here. |
| `installers\python-3.13.1-amd64.exe` | Bundled Python installer (python.org). |
| `wheels\pyusb-1.3.1-py3-none-any.whl` | pyusb. The only third-party Python package needed. |
| `THIRD-PARTY.txt` | Sources and licenses of the bundled third-party files. |

Per-user files the tool writes: `%APPDATA%\NXPToolkit\config.json` (last board, window)
and `%APPDATA%\NXPToolkit\flash_history.csv` (every erase/program/read: time, PC, user,
board, file, SHA-256, result, chip ID, bus clock). Don't delete the history.

---

## Step 0: Check the PC

```powershell
[Environment]::Is64BitOperatingSystem; $env:PROCESSOR_ARCHITECTURE
(Get-CimInstance Win32_OperatingSystem).Caption
Get-Location   # confirm you are in the "NXP Toolkit Windows Tools" folder
```

This needs **64-bit x86 Windows 10 or 11** (`AMD64`). On an ARM PC, stop and tell the user.
The folder can live anywhere; moving it later needs no re-setup.

## Step 1: Run setup.bat

If the folder arrived by email, chat, cloud drive or a browser download, clear the
"from the internet" mark first (inside this folder):

```powershell
Get-ChildItem -Recurse | Unblock-File
```

Then have the user double-click `setup.bat`, or run it without the closing pause:

```powershell
cmd /c "setup.bat < nul"
```

It ends with `Setup check: OK` and `Setup complete.` The check prints one line per item:

```
  [OK] tkinter 8.6
  [OK] pyusb 1.3.1
  [OK] libusb loaded: ...\NXPToolkit\libusb\libusb-1.0.dll
  [--] No USBDM pod plugged in (fine for now; plug it in before flashing).
  [--] No boards saved yet (add one in NXP Flash Tool with Add board...).
```

If Python 3.13 was already installed for all users, setup uses
`C:\Program Files\Python313\python.exe`. That is fine.

## Step 2: Install the pod driver (admin, once per PC)

The JS16 USBDM pod (USB VID `16D0`, PID `0567`) does **not** load a driver on Windows by
itself (its firmware has no Microsoft OS descriptors), so libusb can see it but not open
it. It needs Microsoft's **WinUSB** driver bound to it. This is a GUI step with an admin
prompt, so **the user does it at the PC**; you can't click through it over SSH.

1. Have the user **plug in the pod** (no board needed).
2. Check it shows up without a driver:

   ```powershell
   Get-PnpDevice | Where-Object InstanceId -match 'VID_16D0|VID_15A2' |
       Format-Table Status, Class, FriendlyName, InstanceId -AutoSize
   ```

   Before the driver: `Error`, no class, under "Other devices". If nothing is listed, the
   USB cable or port is the problem; fix that first.
3. The user double-clicks `install-pod-driver.bat`. It prints these steps, opens Zadig
   (admin prompt: **Yes**; update check: **No**), then waits:
   - In Zadig's drop-down pick **USBDM HCS08,HCS12,Coldfire-V1 BDM** (USB ID `16D0 0567`).
     If it isn't listed: **Options > List All Devices**.
   - The box right of the green arrow must read **WinUSB**.
   - **Install Driver** (or **Replace Driver**), wait for "installed successfully", close Zadig.
   - Unplug and replug the pod. The .bat then runs `check_setup.py`.
4. Verify:

   ```powershell
   Get-PnpDevice -PresentOnly | Where-Object InstanceId -match 'VID_16D0' |
       Format-Table Status, Class, FriendlyName -AutoSize      # Status OK, Class USBDevice
   & "$env:LOCALAPPDATA\Programs\Python\Python313\python.exe" NXPToolkit\check_setup.py
   ```

   Look for `[OK] USBDM pod 16D0:0567 'USBDM HCS08,HCS12,Coldfire-V1 BDM', driver OK`.

Zadig signs the driver it makes with a certificate it creates on this PC and adds that
certificate to the PC's trusted stores. That is how it works on every PC. Tell the user
if they ask.

**Fallback with nothing third-party** (if the user won't use Zadig): Device Manager >
the pod (under "Other devices") > Update driver > Browse my computer for drivers > Let me
pick from a list > **Universal Serial Bus devices** > manufacturer **WinUsb Device** >
model **WinUsb Device** > Next > Yes. This is Windows' own `winusb.inf`. The pod then shows
as "WinUsb Device", and libusb opens it the same way.

**Don't use the USBDM project's own driver MSI** (`USBDM_Drivers_4_12_3_Win_x64.msi`).
On Windows 11 Pro it failed in testing: msiexec 1603, DIFxApp `0xE0000242`, setupapi
`0x800b0109` (Windows 11's driver-store check rejects its catalog, whose signing
certificate expired in 2019). That's why it isn't in this package.

## Step 3: First launch of NXP Flash Tool

Double-click `NXP Flash Tool.bat`. Check the start-up lines in the Output pane:

- `Engine: ...\NXPToolkit\usbdm_flash.py`, `libusb: ...\libusb-1.0.dll`, `pyusb 1.3.1`
  (none marked MISSING).
- `Boards: ...\Flash Boards.json  (0 board(s))` on a fresh install.
- Bus clock is **blank**.

Press **Info (F0)** with the pod plugged in: `found 16D0:0567 USBDM HCS08,HCS12,Coldfire-V1 BDM`.
Press **Version (F1)**: `pod firmware 4.12.1 ... HCS08=yes` (4.12.1 or newer is required).

If the window doesn't open, see `%APPDATA%\NXPToolkit\startup_error.log`, or run it with a
console:

```powershell
& "$env:LOCALAPPDATA\Programs\Python\Python313\python.exe" "NXPToolkit\nxp_flash_tool.py"
```

## Step 4: Add the user's first board

Ask the user for their firmware `.s19`, the microcontroller, and a name for the board.

1. Copy the `.s19` into `firmware\` (paths inside the package are stored relative, so the
   folder stays portable).
2. In the tool: Board = **None (manual settings)**, Target `hcs08`, flash map from the
   chip's data sheet (MC9S08AW16: base `0x1820`, flash `0xC000`-`0xFFFF`; AW32 `0x8000`;
   AW48 `0x4000`; AW60 upper block `0x1860`), Bus clock blank, choose the `.s19`.
3. **Add board...**: name, product and board part numbers, microcontroller, notes.
   The firmware line turns green.

## Step 5: Command-line checks (what Claude can run)

```powershell
$py = "$env:LOCALAPPDATA\Programs\Python\Python313\python.exe"
& $py NXPToolkit\check_setup.py                       # read-only install check
$env:PATH = "$PWD\NXPToolkit\libusb;$env:PATH"        # the GUI does this for the engine
& $py NXPToolkit\usbdm_flash.py info                  # lists pods
& $py NXPToolkit\usbdm_flash.py version               # pod firmware
```

With a board **powered from its own supply** and the ribbon on, the user may ask for:

```powershell
& $py NXPToolkit\usbdm_flash.py connect               # chip ID (SDID), bus clock, security
& $py NXPToolkit\usbdm_flash.py read "$HOME\Documents\board read-out.s19"   # backup, reads twice
```

Programming is done in the GUI (it logs the flash history). Only if the user asks for a
command-line program:

```powershell
& $py NXPToolkit\usbdm_flash.py program "firmware\<file>.s19"
```

A good program ends `verify OK` and `reset -> running`. Byte programming over BDM runs at
roughly 130 bytes per second, so a full 16 KB MC9S08AW16 takes about two minutes.

## Done checklist

- [ ] `setup.bat` finished with `Setup check: OK`
- [ ] Pod driver installed (Zadig, WinUSB); `check_setup.py` says `USBDM pod 16D0:0567 ... driver OK`
- [ ] NXP Flash Tool opens; Bus clock blank
- [ ] Info lists the pod; Version shows firmware 4.12.1 or newer
- [ ] (If the user has a board ready) the board is added and its firmware line is green

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| `Python 3.13 was not found` from a .bat | Run `setup.bat`. |
| `no USBDM pod found` | USB cable/port. If Device Manager shows the pod under "Other devices" or with "!", do Step 2. |
| Zadig doesn't list the pod | Options > List All Devices. Still missing: the pod isn't enumerating (cable/port). |
| `Operation not supported or unimplemented on this platform` (Errno 40) | The pod has no WinUSB driver. Step 2 (pod plugged in, Zadig, replug). |
| `cannot claim the pod` / `Access denied` | Another program has the pod (CodeWarrior, USBDM, another NXP Flash Tool). Close it. |
| `target power: none` | The board isn't powered. The pod never powers the target. |
| `SYNC_TIMEOUT` / `NO_CONNECTION` / `BKGD_TIMEOUT` | Ribbon orientation (pin 1), seating, board power. |
| `pod firmware ... is older than 4.12.1` | The pod needs a USBDM firmware update. Tell the user; don't do it without asking. |
| `image NVOPT=... would secure the part; refusing` | The image leaves NVOPT (0xFFBF) erased or secured. The firmware must set an unsecured value (e.g. 0x7E). |
| `... bytes outside flash ...; refusing` | The flash map doesn't match the chip or the image. Check the board's flash start/end. |
| `verify FAILED` | Program again. If it fails twice, keep the board aside and tell the user. |
| Firmware line orange "NOT the file saved for this board" | The chosen .s19 isn't the one saved with the board. Pick the board again to restore it. |
| `Flash Boards.json could not be read` | The JSON was hand-edited and is broken. The tool won't overwrite it. Fix the JSON (ask the user). |
| GUI window doesn't open | `%APPDATA%\NXPToolkit\startup_error.log`, or run it with python.exe (Step 3). |

## Test status (be honest with the user)

Tested on Windows 11 Pro: `setup.bat`, `check_setup.py`, the GUI (a scripted 22-check test
with a stand-in engine) and the real engine's `info`. Programming a chip has been proven
from the macOS app with the same engine; binding the pod driver and a full flash on
Windows have not been run yet. If you do them, tell the user the result.
