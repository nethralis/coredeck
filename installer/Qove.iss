; Qove Windows Agent Installer (Inno Setup)
; Build Windows binary first:
;   dotnet publish windows-agent\Qove.Agent.csproj -c Release -r win-x64 --self-contained false -o dist\Qove-Windows-x64

#define MyAppName "Qove Agent"
#define MyAppVersion "0.1.0"
#define MyAppPublisher "Qove"
#define MyAppExeName "Qove.Agent.exe"

[Setup]
AppId={{7F6A9A4E-2A74-4E53-9B3C-6E0E2F821C55}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={localappdata}\Qove\App
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
PrivilegesRequired=admin
OutputDir=..\dist
OutputBaseFilename=Qove-Setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "autostart"; Description: "Jalankan Qove otomatis saat Windows login (Task Scheduler)"; GroupDescription: "Opsi Tambahan:"
Name: "firewall"; Description: "Tambahkan Windows Firewall rule untuk Qove (TCP 51820 Private/Domain)"; GroupDescription: "Opsi Tambahan:"

[Files]
Source: "..\dist\Qove-Windows-x64\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\scripts\setup-firewall.ps1"; DestDir: "{app}\scripts"; Flags: ignoreversion
Source: "..\scripts\setup-autostart.ps1"; DestDir: "{app}\scripts"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"

[Run]
Filename: "powershell.exe"; Parameters: "-ExecutionPolicy Bypass -File ""{app}\scripts\setup-firewall.ps1"" -Port 51820"; Flags: runhidden waituntilterminated; Tasks: firewall
Filename: "powershell.exe"; Parameters: "-ExecutionPolicy Bypass -File ""{app}\scripts\setup-autostart.ps1"" -ExePath ""{app}\{#MyAppExeName}"""; Flags: runhidden waituntilterminated; Tasks: autostart
Filename: "{app}\{#MyAppExeName}"; Description: "Jalankan {#MyAppName} sekarang"; Flags: nowait postinstall skipifsilent
