@echo off
setlocal EnableExtensions
rem NXP Flash Tool - flashes HCS08 boards through a USBDM pod. Run setup.bat once first.
set "APP=%~dp0NXPToolkit\nxp_flash_tool.py"

set "PYW=%LocalAppData%\Programs\Python\Python313\pythonw.exe"
if exist "%PYW%" goto :run
set "PYW=%ProgramFiles%\Python313\pythonw.exe"
if exist "%PYW%" goto :run

echo Python 3.13 was not found. Run setup.bat first.
pause
exit /b 1

:run
start "" "%PYW%" "%APP%"
