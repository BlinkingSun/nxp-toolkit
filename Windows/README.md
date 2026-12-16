# NXP Toolkit: Windows port (Flash Tool)

Builds **NXP Toolkit Windows Tools**: a tkinter port of the macOS app's Flash Tool tab plus
everything a Windows PC needs to flash HCS08 parts through a JS16 USBDM pod, offline.
The release zip on the GitHub Releases page is this folder, built by the commands below.

```sh
./vendor/fetch_vendor.sh          # once: Python 3.13.1, pyusb 1.3.1, libusb 1.0 DLL, Zadig 2.9 (SHA-256 pinned)
./make_package.sh                 # -> ../dist/NXP Toolkit Windows Tools (refuses to overwrite)
python3 tests/gui_smoke.py "../dist/NXP Toolkit Windows Tools" --real-info   # GUI checks, no pod needed
```

| Folder | Contents |
|---|---|
| `app/` | `nxp_flash_tool.py` (GUI), `check_setup.py`, `AppIcon.png` |
| `pkg/` | Files copied to the package root (.bat get CRLF), an empty `Flash Boards.json` |
| `vendor/` | `fetch_vendor.sh`, `SHA256SUMS.txt`, `THIRD-PARTY.txt` (the binaries are downloaded, not committed) |
| `tests/` | `fake_engine.py` (stand-in engine, modes ok/nopod/nodriver/nopower/verifyfail), `gui_smoke.py` |

The engine is not duplicated here: `make_package.sh` copies `../Firmware Flash Tool/usbdm_flash.py`
and checks the copy is byte-identical. The test runs on a temporary copy of the package with a
generated demo board, so it needs no firmware and never edits the package.

**Why Zadig and not the USBDM driver installer:** the JS16 pod firmware has no Microsoft OS
descriptors, so Windows never binds WinUSB by itself, and USBDM's
`USBDM_Drivers_4_12_3_Win_x64.msi` fails on Windows 11 (msiexec 1603, DIFxApp 0xE0000242,
setupapi 0x800b0109: its catalog's signing certificate expired in 2019). Zadig 2.9 binds
Microsoft's WinUSB driver instead. Without Zadig: Device Manager > Update driver > Let me pick >
Universal Serial Bus devices > WinUsb Device.
