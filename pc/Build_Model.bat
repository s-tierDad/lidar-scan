@echo off
setlocal EnableExtensions EnableDelayedExpansion
title LiDAR Scan - build model with RealityScan
REM ------------------------------------------------------------------
REM  Drag a scan folder OR its .zip (from the iPhone app) onto this file.
REM  RealityScan (free from Epic, uses your NVIDIA GPU) aligns the photos,
REM  builds a full-detail mesh, textures it and exports model.obj.
REM ------------------------------------------------------------------

if "%~1"=="" (
  echo Drag a scan folder or scan .zip onto this file.
  pause & exit /b 1
)
set "IN=%~f1"

REM ---- unzip if needed ----
if /I "%~x1"==".zip" (
  set "SCAN=%~dpn1"
  if not exist "!SCAN!" (
    echo Unzipping...
    powershell -NoProfile -Command "Expand-Archive -LiteralPath '%IN%' -DestinationPath '!SCAN!' -Force"
  )
) else (
  set "SCAN=%IN%"
)

REM ---- find the images folder (the zip may contain one extra folder level) ----
set "IMG="
if exist "%SCAN%\images\" set "IMG=%SCAN%\images"
if not defined IMG (
  for /d %%D in ("%SCAN%\*") do if exist "%%D\images\" set "IMG=%%D\images"
)
if not defined IMG (
  echo Could not find an "images" folder inside:
  echo   %SCAN%
  pause & exit /b 1
)
for %%I in ("%IMG%\..") do set "ROOT=%%~fI"
set "OUT=%ROOT%_model"
if not exist "%OUT%" mkdir "%OUT%"
set /a N=0
for %%F in ("%IMG%\*.jpg") do set /a N+=1
echo Found %N% photos in %IMG%

REM ---- find RealityScan (or the older RealityCapture) ----
set "RS="
for /d %%D in ("%ProgramFiles%\Epic Games\RealityScan*") do if exist "%%D\RealityScan.exe" set "RS=%%D\RealityScan.exe"
if not defined RS for /d %%D in ("%ProgramFiles%\Epic Games\RealityCapture*") do if exist "%%D\RealityCapture.exe" set "RS=%%D\RealityCapture.exe"
if not defined RS if exist "%ProgramFiles%\Capturing Reality\RealityCapture\RealityCapture.exe" set "RS=%ProgramFiles%\Capturing Reality\RealityCapture\RealityCapture.exe"
if not defined RS (
  echo.
  echo RealityScan is not installed.
  echo   1. Install the Epic Games Launcher: https://store.epicgames.com/download
  echo   2. In the launcher open "Unreal Engine" ^> "RealityScan" and install it ^(free under $1M revenue^).
  echo   3. Drag the scan onto this file again.
  echo.
  echo Fallback without RealityScan: drag the same folder onto run_windows.bat
  echo ^(LiDAR depth fusion - works, but lower quality^).
  pause & exit /b 1
)
echo Using: %RS%
echo Output: %OUT%
echo.
echo RealityScan will open and work through: align ^> mesh ^> simplify ^> texture ^> export.
echo Leave it running. On an RTX 4080 expect roughly 5-30 minutes depending on photo count.
echo When it finishes the model stays open so you can look at it.
echo.

"%RS%" -newScene ^
  -addFolder "%IMG%\\" ^
  -align ^
  -selectMaximalComponent ^
  -setReconstructionRegionAuto ^
  -calculateNormalModel ^
  -simplify 1500000 ^
  -calculateTexture ^
  -save "%OUT%\project.rsproj" ^
  -exportSelectedModel "%OUT%\model.obj"

echo.
echo Done. Files are in:
echo   %OUT%
echo   model.obj  + model.mtl + texture images   (opens in Blender, Unreal, Unity)
echo   project.rsproj  (re-open in RealityScan to crop, retexture or export other formats)
start "" "%OUT%"
pause
