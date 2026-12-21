#define Product "iSearch"
[Setup]
AppId=Kaesar515.iSearch
AppName=iSearch
AppVersion=1.3.0-rc.2
AppPublisher=Kaesar515
AppPublisherURL=https://github.com/Kaesar515/iSearch
DefaultDirName={autopf}\iSearch
DefaultGroupName=iSearch
DisableProgramGroupPage=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
SetupIconFile=..\desktop\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\intelligent_local_search.exe
LicenseFile=..\LICENSE
OutputBaseFilename=iSearch-1.3.0-rc.2-windows-x64
Compression=lzma2/fast
SolidCompression=no
WizardStyle=modern
MinVersion=10.0
[Types]
Name: full; Description: "Search names and contents"
Name: compact; Description: "Filename search only"
Name: custom; Description: "Custom"; Flags: iscustom
[Components]
Name: core; Description: "iSearch"; Types: full compact custom; Flags: fixed
Name: contents; Description: "Local models, document and media support (CPU)"; Types: full
[Tasks]
Name: service; Description: "Set up the shared iSearch service for NTFS drives (kept after uninstall)"
Name: desktopicon; Description: "Create a desktop shortcut"; Flags: unchecked
[Files]
Source: "{#Bundle}\core\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion
Source: "{#Bundle}\contents\*"; DestDir: "{app}"; Components: contents; Flags: recursesubdirs ignoreversion
Source: "..\LICENSE"; DestDir: "{app}"; DestName: "LICENSE.txt"
[Icons]
Name: "{group}\iSearch"; Filename: "{app}\intelligent_local_search.exe"
Name: "{commondesktop}\iSearch"; Filename: "{app}\intelligent_local_search.exe"; Tasks: desktopicon
[Run]
Filename: "{app}\intelligent_local_search.exe"; Description: "Open iSearch"; Flags: postinstall nowait skipifsilent runasoriginaluser
[Code]
procedure CurStepChanged(Step: TSetupStep);
var Code: Integer;
begin
  if (Step = ssPostInstall) and WizardIsTaskSelected('service') then
    if not Exec(ExpandConstant('{app}\ils_ntfs_reader.exe'), '--install-service', ExpandConstant('{app}'), SW_HIDE, ewWaitUntilTerminated, Code) or (Code <> 0) then
      SuppressibleMsgBox('Service setup failed. Open Settings > Advanced in iSearch to retry.', mbInformation, MB_OK, IDOK);
end;
