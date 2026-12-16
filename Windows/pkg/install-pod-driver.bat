@echo off
setlocal EnableExtensions

rem ---------------------------------------------------------------------
rem Installs the USB driver for the USBDM pod (once per PC, needs admin).
rem The JS16 USBDM pod does not load a Windows driver by itself. Zadig
rem (bundled, signed by Akeo Consulting) gives it Microsoft's WinUSB driver.
rem The pod must be PLUGGED IN. No board is needed.
rem ---------------------------------------------------------------------

set "HERE=%~dp0"
set "ZADIG=%HERE%drivers\zadig-2.9.exe"
if not exist "%ZADIG%" (
    echo ERROR: Zadig missing: "%ZADIG%"
    pause
    exit /b 1
)

echo.
echo Install the USBDM pod driver
echo ----------------------------
echo 1. Plug the USBDM pod into this PC now (no board needed).
echo 2. Zadig opens next. Click Yes on the Windows admin prompt.
echo    If Zadig asks about checking for updates online, answer No.
echo 3. In Zadig's drop-down pick the USBDM pod:
echo      "USBDM HCS08,HCS12,Coldfire-V1 BDM"   USB ID  16D0  0567
echo    Not in the list? Menu Options, then List All Devices.
echo 4. The driver box to the right of the green arrow must read  WinUSB.
echo 5. Click "Install Driver" (it may say "Replace Driver"). Wait for
echo    "The driver was installed successfully". Close Zadig.
echo.
pause

start "" /wait "%ZADIG%"

echo.
echo When Zadig has finished, unplug the pod, plug it back in, then
pause

echo.
echo Checking...
call :findpy
if not defined PY (
    echo Python 3.13 not found. Run setup.bat first, then check again with NXP Flash Tool - Info.
    pause
    exit /b 1
)
"%PY%" "%HERE%NXPToolkit\check_setup.py"
echo.
echo Look for:  [OK] USBDM pod 16D0:0567 '...', driver OK
pause
exit /b 0

:findpy
set "PY="
if exist "%LocalAppData%\Programs\Python\Python313\python.exe" set "PY=%LocalAppData%\Programs\Python\Python313\python.exe"
if not defined PY if exist "%ProgramFiles%\Python313\python.exe" set "PY=%ProgramFiles%\Python313\python.exe"
exit /b 0
