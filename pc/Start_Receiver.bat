@echo off
setlocal EnableExtensions
title LiDAR Scan receiver
cd /d "%~dp0"
REM Starts the receiver that lets the iPhone app send scans to this PC with one tap.

set "PY="
where py >nul 2>nul && set "PY=py -3"
if not defined PY where python >nul 2>nul && set "PY=python"
if not defined PY (
  echo Python is not installed. Installing it now with winget...
  winget install -e --id Python.Python.3.12 --accept-source-agreements --accept-package-agreements
  echo.
  echo Python installed. Close this window and double-click Start_Receiver.bat again.
  pause & exit /b 1
)

if not exist ".venv-receiver\Scripts\python.exe" (
  echo First run: setting up ^(one time, ~30 seconds^)...
  %PY% -m venv .venv-receiver || (echo Could not create the Python environment. & pause & exit /b 1)
)
".venv-receiver\Scripts\python.exe" -c "import zeroconf, qrcode, PIL" 2>nul || ".venv-receiver\Scripts\python.exe" -m pip install --quiet --disable-pip-version-check zeroconf qrcode pillow
".venv-receiver\Scripts\python.exe" receiver.py
pause
