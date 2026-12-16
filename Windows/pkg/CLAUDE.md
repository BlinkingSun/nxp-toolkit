# NXP Toolkit for Windows (flash package)

This folder installs and runs **NXP Flash Tool** on a Windows PC. The tool flashes
NXP/Freescale HCS08 microcontrollers through a JS16 USBDM pod (hardware-validated on the
MC9S08AW16). It ships with no boards and no firmware: the user adds their own.

**To install or troubleshoot, follow `SETUP-WITH-CLAUDE.md` step by step.** Everything it
needs is in this folder (Python installer, pyusb wheel, libusb DLL, Zadig), so nothing has
to be downloaded. The PC only needs 64-bit Windows 10/11.

## Rules (full list in SETUP-WITH-CLAUDE.md)

- Don't edit anything in `NXPToolkit\`. `usbdm_flash.py` is the flash engine, identical
  to the one in the macOS app.
- Run `program` / `erase` only when the user asks in this session. `info`, `version`,
  `check_setup.py` and (with a powered board) `connect` / `read` are fine.
- Leave Bus clock blank (the engine measures it).
- The pod driver step (Zadig) and the Python install happen at the PC: you can't click
  through admin prompts or GUIs over SSH. Talk the user through them.
- Ask before deleting anything. Don't delete `%APPDATA%\NXPToolkit\flash_history.csv`.

## Quick commands (PowerShell, in this folder)

```powershell
cmd /c "setup.bat < nul"                                  # install + check (no admin)
$py = "$env:LOCALAPPDATA\Programs\Python\Python313\python.exe"
& $py NXPToolkit\check_setup.py                           # read-only check, incl. pod driver
$env:PATH = "$PWD\NXPToolkit\libusb;$env:PATH"
& $py NXPToolkit\usbdm_flash.py info                      # list pods
```
