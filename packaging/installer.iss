#define MyAppName "AgeLapse"
#ifndef MyAppVersion
  #define MyAppVersion "2.7.0"
#endif
#define MyAppPublisher "Hugo Cornellier"
#define MyAppExeName "agelapse.exe"
#define MyAppURL "https://github.com/hugocornellier/agelapse"

[Setup]
AppId={{8D6A1D50-8A21-4E3C-9BB9-3CBB0A1C2F3C}}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}
AppUpdatesURL={#MyAppURL}
DefaultDirName={pf64}\{#MyAppName}
DefaultGroupName={#MyAppName}
OutputDir=..\dist\installer
OutputBaseFilename={#MyAppName}_Setup_{#MyAppVersion}_x64
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64
ArchitecturesInstallIn64BitMode=x64
UninstallDisplayIcon={app}\{#MyAppExeName}
SetupLogging=yes
PrivilegesRequired=admin
SetupIconFile=..\windows\runner\resources\app_icon.ico

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Dirs]
Name: "{app}\blobs"; Flags: uninsalwaysuninstall

[Files]
; Entire Flutter release output
Source: "..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: recursesubdirs createallsubdirs ignoreversion

; Ensure critical Flutter runtime files (handle layout differences across Flutter versions)
; Top-level ICU (older/most builds)
Source: "..\build\windows\x64\runner\Release\icudtl.dat"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist
; ICU sometimes lives under data\ (newer/varied builds), also copy a top-level copy just in case
Source: "..\build\windows\x64\runner\Release\data\icudtl.dat"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist

; D3D compiler may or may not be emitted with your build; include if present
Source: "..\build\windows\x64\runner\Release\d3dcompiler_47.dll"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist

; Explicitly copy the data/ tree (flutter_assets, etc.)
Source: "..\build\windows\x64\runner\Release\data\*"; DestDir: "{app}\data"; Flags: recursesubdirs createallsubdirs ignoreversion

; VC++ Redist payload (optional but recommended)
Source: "redist\VC_redist.x64.exe"; DestDir: "{tmp}"; Flags: deleteafterinstall

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; WorkingDir: "{app}"
Name: "{group}\Uninstall {#MyAppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; WorkingDir: "{app}"; Tasks: desktopicon

[Tasks]
Name: "desktopicon"; Description: "Create a desktop icon"; GroupDescription: "Additional shortcuts:"; Flags: unchecked

[Code]
// In-app updates. The running app starts this installer with
//   /SILENT /RELAUNCH=1 /WAITPID=<app pid> /READYFILE=<...>.agelapse-ready
// None of these parameters exist in a normal install, so it behaves exactly
// as before. READYFILE tells the app that UAC was accepted and it may quit;
// WAITPID makes Setup wait for the app to exit before any file is replaced;
// RELAUNCH starts the new version as the original, non-elevated user.
const
  SYNCHRONIZE = $00100000;
  WAIT_OBJECT_0 = 0;

function OpenProcess(dwDesiredAccess: DWORD; bInheritHandle: BOOL; dwProcessId: DWORD): THandle;
  external 'OpenProcess@kernel32.dll stdcall';
function WaitForSingleObject(hHandle: THandle; dwMilliseconds: DWORD): DWORD;
  external 'WaitForSingleObject@kernel32.dll stdcall';
function CloseHandle(hObject: THandle): BOOL;
  external 'CloseHandle@kernel32.dll stdcall';

function RelaunchRequested: Boolean;
begin
  Result := ExpandConstant('{param:RELAUNCH|0}') = '1';
end;

function InitializeSetup: Boolean;
var
  ReadyFile: String;
  WaitPid: Integer;
  ProcHandle: THandle;
begin
  Result := True;
  ReadyFile := ExpandConstant('{param:READYFILE|}');
  WaitPid := StrToIntDef(ExpandConstant('{param:WAITPID|0}'), 0);
  if (ReadyFile <> '') and (Lowercase(ExtractFileExt(ReadyFile)) = '.agelapse-ready') then
    SaveStringToFile(ReadyFile, 'ready', False);
  if WaitPid > 0 then
  begin
    ProcHandle := OpenProcess(SYNCHRONIZE, False, WaitPid);
    if ProcHandle <> 0 then
    begin
      if WaitForSingleObject(ProcHandle, 60000) <> WAIT_OBJECT_0 then
      begin
        Log('AgeLapse did not exit within 60 seconds; update abandoned.');
        Result := False;
      end;
      CloseHandle(ProcHandle);
    end;
  end;
end;

function NeedsVCRedist: Boolean;
begin
  Result :=
    (not FileExists(ExpandConstant('{sys}\vcruntime140.dll'))) or
    (not FileExists(ExpandConstant('{sys}\vcruntime140_1.dll'))) or
    (not FileExists(ExpandConstant('{sys}\msvcp140.dll')));
end;

[Run]
Filename: "{tmp}\VC_redist.x64.exe"; Parameters: "/install /quiet /norestart /log ""{tmp}\vcredist.log"""; StatusMsg: "Installing Microsoft Visual C++ Runtime..."; Check: NeedsVCRedist; Flags: skipifdoesntexist waituntilterminated
Filename: "{app}\{#MyAppExeName}"; Description: "Launch {#MyAppName}"; Flags: nowait postinstall skipifsilent
; In-app update only: start the new version as the user who ran the old one.
Filename: "{app}\{#MyAppExeName}"; WorkingDir: "{app}"; Flags: nowait runasoriginaluser; Check: RelaunchRequested
