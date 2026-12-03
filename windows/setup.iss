; Inno Setup script. Build the exe first (see build.bat), then compile this.
#define AppVersion "2.0.0"

[Setup]
AppName=SecFiles
AppVersion={#AppVersion}
AppPublisher=Kisakay
DefaultDirName={userappdata}\SecFiles
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir=.
OutputBaseFilename=SecFilesSetup-{#AppVersion}
SetupIconFile=..\assets\secfiles.ico
UninstallDisplayIcon={app}\secfiles.exe
Compression=lzma2
SolidCompression=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible

[Files]
Source: "..\zig-out\bin\secfiles.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "install.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "uninstall.ps1"; DestDir: "{app}"; Flags: ignoreversion

[Run]
Filename: "powershell.exe"; \
    Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\install.ps1"" -ExecutablePath ""{app}\secfiles.exe"""; \
    StatusMsg: "Registering the .sex file type and context menu..."; \
    Flags: runhidden

[UninstallRun]
Filename: "powershell.exe"; \
    Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\uninstall.ps1"""; \
    RunOnceId: "SecFilesUnregister"; \
    Flags: runhidden
