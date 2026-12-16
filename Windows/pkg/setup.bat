@echo off
setlocal EnableExtensions

rem ---------------------------------------------------------------------
rem NXP Toolkit for Windows - one-time setup (no admin needed)
rem   1. Installs Python 3.13.1 for this user (skipped if already there)
rem   2. Installs pyusb from .\wheels (offline)
rem   3. Checks the install (Python, tkinter, pyusb, libusb, pod, firmware)
rem Safe to run again. The USBDM pod driver is a separate step that needs
rem admin: install-pod-driver.bat (see README.txt).
rem ---------------------------------------------------------------------

set "HERE=%~dp0"
set "INSTALLER=%HERE%installers\python-3.13.1-amd64.exe"

call :findpy
if defined PY goto :have_python

echo.
echo [1/3] Installing Python 3.13.1 for this user (about 30 seconds)...
if not exist "%INSTALLER%" (
    echo ERROR: Python installer missing: "%INSTALLER%"
    goto :fail
)
"%INSTALLER%" /quiet InstallAllUsers=0 InstallLauncherAllUsers=0 PrependPath=1 Include_test=0 Include_launcher=1 Include_tcltk=1 Include_pip=1
if errorlevel 1 (
    echo ERROR: the Python installer failed.
    goto :fail
)
call :findpy
if not defined PY (
    echo ERROR: Python installed but python.exe was not found in the usual places.
    goto :fail
)
goto :packages

:have_python
echo.
echo [1/3] Python 3.13 already installed: "%PY%"

:packages
echo.
echo [2/3] Installing pyusb (offline)...
"%PY%" -m pip install --disable-pip-version-check --no-index --find-links "%HERE%wheels" pyusb
if errorlevel 1 (
    echo ERROR: pyusb install failed.
    goto :fail
)

echo.
echo [3/3] Checking the install...
"%PY%" "%HERE%NXPToolkit\check_setup.py"
if errorlevel 1 goto :fail

echo.
echo Setup complete.
echo Next:
echo   1. Once per PC: plug in the USBDM pod, then run install-pod-driver.bat (asks for admin).
echo   2. Double-click "NXP Flash Tool.bat" and press Info.
echo.
pause
exit /b 0

:fail
echo.
echo Setup did NOT finish.
pause
exit /b 1

:findpy
set "PY="
if exist "%LocalAppData%\Programs\Python\Python313\python.exe" set "PY=%LocalAppData%\Programs\Python\Python313\python.exe"
if not defined PY if exist "%ProgramFiles%\Python313\python.exe" set "PY=%ProgramFiles%\Python313\python.exe"
exit /b 0
