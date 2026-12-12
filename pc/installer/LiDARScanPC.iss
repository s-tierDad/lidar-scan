; One-click installer for the LiDAR Scan PC app (receiver + RealityScan build launcher).
; Per-user install: no admin prompt. Built by CI:  iscc /DAppVersion=3.0.0 LiDARScanPC.iss

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif

[Setup]
AppId={{6C3F2B9E-6A41-4C8B-9E2D-2B7C1A9D4F10}
AppName=LiDAR Scan PC
AppVersion={#AppVersion}
AppVerName=LiDAR Scan PC {#AppVersion}
AppPublisher=s-tierDad
DefaultDirName={localappdata}\Programs\LiDAR Scan PC
DefaultGroupName=LiDAR Scan
DisableProgramGroupPage=yes
DisableDirPage=yes
PrivilegesRequired=lowest
OutputDir=..\..\dist
OutputBaseFilename=LiDAR-Scan-PC-Setup-v{#AppVersion}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
UninstallDisplayName=LiDAR Scan PC {#AppVersion}
CloseApplications=yes

[Tasks]
Name: "desktopicon"; Description: "Desktop shortcuts"; GroupDescription: "Shortcuts:"
Name: "autostart"; Description: "Start the receiver automatically when I sign in to Windows"; GroupDescription: "Options:"

[Files]
Source: "..\..\dist\LiDARScanPC.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\Build_Model.bat"; DestDir: "{app}"; Flags: ignoreversion
Source: "README-PC.txt"; DestDir: "{app}"; Flags: ignoreversion isreadme

[Icons]
Name: "{group}\LiDAR Scan Receiver"; Filename: "{app}\LiDARScanPC.exe"; WorkingDir: "{app}"
Name: "{group}\Build Model (drop a scan on this)"; Filename: "{app}\Build_Model.bat"; WorkingDir: "{app}"
Name: "{group}\LiDAR Scans folder"; Filename: "{userdocs}\LiDAR Scans"
Name: "{group}\Uninstall LiDAR Scan PC"; Filename: "{uninstallexe}"
Name: "{userdesktop}\LiDAR Scan Receiver"; Filename: "{app}\LiDARScanPC.exe"; WorkingDir: "{app}"; Tasks: desktopicon
Name: "{userdesktop}\Build Model (drop scan here)"; Filename: "{app}\Build_Model.bat"; WorkingDir: "{app}"; Tasks: desktopicon
Name: "{userstartup}\LiDAR Scan Receiver"; Filename: "{app}\LiDARScanPC.exe"; WorkingDir: "{app}"; Tasks: autostart

[Dirs]
Name: "{userdocs}\LiDAR Scans"

[Run]
Filename: "{app}\LiDARScanPC.exe"; Description: "Start the receiver now"; Flags: nowait postinstall skipifsilent
