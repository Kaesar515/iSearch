#define Product "iSearch"
[Setup]
AppId=Kaesar515.iSearch
AppName=iSearch
AppVersion=1.3.0-rc.3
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
OutputBaseFilename=iSearch-1.3.0-rc.3-windows-x64
Compression=lzma2/fast
SolidCompression=no
WizardStyle=modern
MinVersion=10.0
[Messages]
ReadyLabel1=Setup requires the shared iSearch NTFS service. Setup starts it before copying the app. It stays installed if app installation fails or you uninstall iSearch.
[Types]
Name: full; Description: "Search names and contents"
Name: compact; Description: "Filename search only"
Name: custom; Description: "Custom"; Flags: iscustom
[Components]
Name: core; Description: "iSearch"; Types: full compact custom; Flags: fixed
Name: contents; Description: "Documents and media with local AI (CPU included)"; Types: full
#ifdef WithVulkan
Name: contents\vulkan; Description: "GPU acceleration for text (Vulkan, compatible driver required)"; Types: full
#endif
[Tasks]
Name: desktopicon; Description: "Create a desktop shortcut"; Flags: unchecked
[Files]
Source: "{#Bundle}\core\ils_ntfs_reader.exe"; Flags: dontcopy
#ifdef WithVulkan
Source: "{#Bundle}\check\vulkan\*"; DestDir: "{app}\vulkan"; Components: contents\vulkan; Flags: recursesubdirs ignoreversion
Source: "{#Bundle}\check\models\embeddinggemma-2-Q8_0.gguf"; DestDir: "{app}\models"; Components: contents\vulkan; Flags: ignoreversion
Source: "{#Bundle}\check\third-party-notices\vulkan\*"; DestDir: "{app}\third-party-notices\vulkan"; Components: contents\vulkan; Flags: recursesubdirs ignoreversion
#endif
Source: "{#Bundle}\core\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion
Source: "{#Bundle}\contents\*"; DestDir: "{app}"; Components: contents; Flags: recursesubdirs ignoreversion
Source: "..\LICENSE"; DestDir: "{app}"; DestName: "LICENSE.txt"
[Icons]
Name: "{group}\iSearch"; Filename: "{app}\intelligent_local_search.exe"
Name: "{commondesktop}\iSearch"; Filename: "{app}\intelligent_local_search.exe"; Tasks: desktopicon
[Run]
Filename: "{app}\intelligent_local_search.exe"; Description: "Open iSearch"; Flags: postinstall nowait skipifsilent runasoriginaluser
[Code]
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Code: Integer;
begin
  Result := '';
  if not FileExists(ExpandConstant('{tmp}\ils_ntfs_reader.exe')) then
    ExtractTemporaryFile('ils_ntfs_reader.exe');
  if not Exec(ExpandConstant('{tmp}\ils_ntfs_reader.exe'), '--install-service',
              ExpandConstant('{tmp}'), SW_HIDE, ewWaitUntilTerminated, Code) or (Code <> 0) then
    Result := 'The required iSearch NTFS service could not start (code ' +
      IntToStr(Code) + '). Close any running iSearch instances and check Windows service permissions. Retry setup or cancel.';
end;
