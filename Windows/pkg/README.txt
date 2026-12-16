NXP Toolkit for Windows - NXP Flash Tool 1.0.0
===============================================

NXP Flash Tool flashes NXP/Freescale HCS08 microcontrollers (hardware-validated on
the MC9S08AW16) through a JS16 USBDM pod. It is the Windows version of the Flash
Tool tab of NXP Toolkit for macOS and runs the same flash engine (usbdm_flash.py).

Everything it needs is in this folder (Python installer, pyusb, libusb, Zadig), so
nothing has to be downloaded. The PC needs 64-bit Windows 10 or 11 (x64).
Source and documentation: https://github.com/BlinkingSun/nxp-toolkit

Setup on a new Windows PC
-------------------------
0. Downloaded this folder as a zip? Unzip it first. Then, in PowerShell inside the
   folder:
       Get-ChildItem -Recurse | Unblock-File
   (otherwise Windows may block the .bat files with "Windows protected your PC").
1. Double-click setup.bat
   Installs Python 3.13.1 (just for you, no admin) and pyusb (offline), then
   checks everything. It should end with "Setup check: OK".
2. Once per PC: PLUG IN the USBDM pod, then double-click install-pod-driver.bat.
   It opens Zadig (bundled; asks for administrator rights). In Zadig pick
   "USBDM HCS08,HCS12,Coldfire-V1 BDM" (USB ID 16D0 0567), driver WinUSB,
   click Install Driver. Then unplug and replug the pod. The .bat prints the
   steps and checks the result ("[OK] USBDM pod 16D0:0567 ..., driver OK").
3. Double-click "NXP Flash Tool.bat". Press Info: it should list
   "found 16D0:0567 USBDM ...".

Using Claude Code on the PC? Open a session in this folder (it reads CLAUDE.md by
itself) and say:
    "Follow SETUP-WITH-CLAUDE.md"

Add your first board
--------------------
1. Copy your firmware .s19 into the firmware\ folder (any folder works; files
   inside this package are saved with a relative path, so the folder can move).
2. In NXP Flash Tool: Board = "None (manual settings)". Set the flash map for
   your chip (MC9S08AW16 = base 0x1820, flash 0xC000 - 0xFFFF), leave Bus clock
   blank, and choose the .s19.
3. Press "Add board...", give it a name, part numbers and the microcontroller.
   The tool saves the file's SHA-256 with the board.

To flash a board
----------------
1. Power the board from its own supply. The pod does not power it.
2. Connect the 6-pin BDM ribbon from the pod to the board (pin 1 to pin 1).
3. In NXP Flash Tool pick the board. The firmware line must be GREEN
   ("matches the saved fingerprint").
4. Press Program & run (F6) and confirm. It erases, programs, verifies and
   restarts the board. A full 16 KB chip takes about 2 minutes. Wait for
   "Done: ... OK". Leave "Bus clock" blank: the tool measures it.

Want to keep what a board ran before? Press "Read to file..." before programming.
Every erase, program and read is logged to
    %APPDATA%\NXPToolkit\flash_history.csv   (button: Open flash history)

Troubleshooting
---------------
* "No pod found" / Device Manager shows the pod with a yellow "!" or under
  "Other devices": run install-pod-driver.bat with the pod plugged in.
  No Zadig allowed? Device Manager > the pod > Update driver > Browse my
  computer > Let me pick > Universal Serial Bus devices > WinUsb Device >
  WinUsb Device > Next > Yes (Windows' own WinUSB driver).
* "Another program is using the pod": close CodeWarrior / USBDM / a second
  NXP Flash Tool window.
* "The board has no power": the board needs its own supply.
* "The pod can't talk to the chip": check the ribbon orientation and power.
* "Python 3.13 was not found": run setup.bat.
* "image NVOPT=... would secure the part; refusing": the .s19 leaves NVOPT
  (0xFFBF) erased or secured. Set it to an unsecured value (e.g. 0x7E) in the
  firmware. The engine will not lock a chip.

Third-party files and their licenses: THIRD-PARTY.txt.
