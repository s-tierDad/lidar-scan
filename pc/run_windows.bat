@echo off
rem Drag your scan folder (or the unzipped dataset) onto this file.
cd /d "%~dp0"
if "%~1"=="" (
  echo Drag the scan folder onto run_windows.bat
  pause
  exit /b 1
)
if not exist .venv (
  echo First run: installing Python packages ^(a few minutes^)...
  py -3 -m venv .venv || (echo Python 3.10-3.12 from python.org is required & pause & exit /b 1)
  .venv\Scripts\python -m pip install --upgrade pip
  .venv\Scripts\pip install -r requirements.txt || (echo install failed & pause & exit /b 1)
)
.venv\Scripts\python lidarpipe.py run "%~1" --out "%~1_model" --tex 4096
echo.
echo Done. Open the *_model folder next to your scan: model.glb, model.obj, texture.png
pause
