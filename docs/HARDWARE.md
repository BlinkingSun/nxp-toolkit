# Hardware: the USBDM pod and the BDM connection

## The pod

NXP Toolkit talks the **USBDM** protocol (Peter O'Donoghue's open-source BDM project), so it
needs a pod running **USBDM firmware 4.12.1 or newer**:

- **JS16-based USBDM pods** (MC9S08JS16 on the pod) are sold ready-made for HCS08/HCS12/ColdFire
  V1 work, usually with a 6-pin BDM cable. Search for "USBDM JS16" or "USBDM HCS08". The one
  used to validate this toolkit enumerates as `16D0:0567`
  "USBDM HCS08,HCS12,Coldfire-V1 BDM" with firmware 4.12.1.
- **Build one**: the open hardware design is at
  [github.com/podonoghue/usbdm-hcs08](https://github.com/podonoghue/usbdm-hcs08).
- **Not compatible**: P&E Multilink / Cyclone and other proprietary pods. They use their own
  protocol and software.
- Cheap clones sometimes ship with older OSBDM firmware. If the pod enumerates but `version`
  fails, update it to USBDM 4.12 with USBDM's own firmware updater (Windows or Linux, using the
  JS16's USB bootloader), once.

The engine accepts the USB IDs `16D0:0567`, `16D0:0568` and `15A2:0021`.

## Cable and power

HCS08 BDM uses the standard **6-pin, 2×3, 0.1″** header: BKGD, GND, RESET and VDD (two pins
unused). Match pin 1 on the pod and the board.

The engine sets the pod's target-Vdd output **off** and stops if the pod doesn't see power on
the target, so **the board must be powered from its own supply** while it is read or
programmed. A mains-powered product is usually programmed with its own supply running.

## Drivers

- **macOS**: none needed. libusb (Homebrew) opens the pod directly.
- **Windows**: the JS16 firmware has no Microsoft OS descriptors, so Windows never binds a
  driver by itself. Bind **WinUSB** once per PC: the Windows package's `install-pod-driver.bat`
  runs Zadig, or use Device Manager > Update driver > Let me pick > Universal Serial Bus
  devices > WinUsb Device. USBDM's own 4.12.3 driver installer fails on Windows 11 (its
  catalog's signing certificate expired), so it is not used.
