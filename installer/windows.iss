#define Product "iSearch"
[Setup]
AppId=Kaesar515.iSearch
AppName=iSearch
AppVersion=1.3.0-rc.7
AppPublisher=Kaesar515
AppPublisherURL=https://github.com/Kaesar515/iSearch
DefaultDirName={code:InstallFolder}
DefaultGroupName=iSearch
AppMutex=Global\Kaesar515.iSearch.Desktop
DisableDirPage=yes
UsePreviousAppDir=no
DisableProgramGroupPage=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
SetupIconFile=..\desktop\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\intelligent_local_search.exe
LicenseFile=..\docs\legal\Terms.txt
InfoBeforeFile=..\docs\legal\Privacy.txt
OutputBaseFilename=iSearch-1.3.0-rc.7-windows-x64
Compression=lzma2/fast
SolidCompression=no
WizardStyle=modern
MinVersion=10.0
[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
Name: "german"; MessagesFile: "compiler:Languages\German.isl"
[CustomMessages]
english.TermsRequired=Read and accept the installation terms to continue.
german.TermsRequired=Bitte lesen und akzeptieren Sie die Installationsbedingungen.
[Messages]
english.InfoBeforeLabel=Privacy notice. Continuing does not enable assistant sharing.
german.InfoBeforeLabel=Datenschutzhinweise. Weiter aktiviert keine Freigabe für Assistenten.
ReadyLabel1=Setup requires the shared iSearch NTFS service. Setup starts it before copying the app. Updates keep your index and preferences. Uninstall removes the service and iSearch data for all standard Windows profiles.
ConfirmUninstall=Remove %1 and its Windows service?%n%nThis permanently deletes iSearch indexes, embeddings, settings and history for all standard users on this PC. Reinstalling will require indexing again. Your original files and folders are kept.%n%nClose iSearch in every account before continuing.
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
Source: "..\docs\legal\Terms.txt"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\docs\legal\Privacy.txt"; DestDir: "{app}"; Flags: ignoreversion
[Icons]
Name: "{group}\iSearch"; Filename: "{app}\intelligent_local_search.exe"
Name: "{commondesktop}\iSearch"; Filename: "{app}\intelligent_local_search.exe"; Tasks: desktopicon
[Run]
Filename: "{app}\intelligent_local_search.exe"; Description: "Open iSearch"; Flags: postinstall nowait skipifsilent runasoriginaluser
[Code]
var
  NewService, Installed: Boolean;

const
  Registration = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Kaesar515.iSearch_is1';

function DriveKind(Root: String): Cardinal;
  external 'GetDriveTypeW@kernel32.dll stdcall';
function PathAttributes(Path: String): Cardinal;
  external 'GetFileAttributesW@kernel32.dll stdcall';

function InstallFolder(Param: String): String;
var
  Previous: String;
begin
  Result := ExpandConstant('{autopf}\iSearch');
  if RegQueryStringValue(HKLM64, Registration, 'InstallLocation', Previous) and
     (Previous <> '') then
    Result := RemoveBackslashUnlessRoot(Previous);
end;

function RealPath(Path: String): Boolean;
var
  Parent: String;
begin
  Result := False;
  if (Length(Path) < 4) or (Copy(Path, 2, 2) <> ':\') then Exit;
  if DriveKind(Copy(Path, 1, 3)) <> 3 then Exit;
  while Length(Path) > 3 do
  begin
    { Missing files and reparse points both fail this check. }
    if (PathAttributes(Path) and $400) <> 0 then Exit;
    Parent := ExtractFileDir(Path);
    if Length(Parent) >= Length(Path) then Exit;
    Path := Parent;
  end;
  Result := True;
end;

function ValidDestination(Path: String): Boolean;
var
  Saved, Uninstaller: String;
begin
  Result := False;
  if CompareText(Path, InstallFolder('')) <> 0 then Exit;
  if not RegKeyExists(HKLM64, Registration) then
  begin
    Result := not DirExists(Path) or RealPath(Path);
    Exit;
  end;
  if not RegQueryStringValue(HKLM64, Registration, 'Inno Setup: App Path', Saved) then Exit;
  if CompareText(RemoveBackslashUnlessRoot(Saved), Path) <> 0 then Exit;
  if not RegQueryStringValue(HKLM64, Registration, 'UninstallString', Uninstaller) then Exit;
  Uninstaller := RemoveQuotes(Uninstaller);
  if CompareText(ExtractFileDir(Uninstaller), Path) <> 0 then Exit;
  Result := RealPath(Uninstaller) and FileExists(Uninstaller) and
    RealPath(Path + '\intelligent_local_search.exe') and
    FileExists(Path + '\intelligent_local_search.exe') and
    RealPath(Path + '\ils_ntfs_reader.exe') and FileExists(Path + '\ils_ntfs_reader.exe');
end;

function ExistingService: Boolean;
begin
  Result := RegKeyExists(HKLM, 'SYSTEM\CurrentControlSet\Services\IntelligentLocalSearchIndex');
end;

procedure InitializeWizard;
begin
  WizardForm.LicenseNotAcceptedRadio.Checked := True;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Code: Integer;
begin
  if WizardSilent or not WizardForm.LicenseAcceptedRadio.Checked then
  begin
    Result := CustomMessage('TermsRequired');
    Exit;
  end;
  Result := '';
  if not ValidDestination(ExpandConstant('{app}')) then
  begin
    Result := 'Setup could not verify the installation folder. Check that the original drive is connected and restart setup without a directory override. Your index has not been removed.';
    Exit;
  end;
  Log('Verified installation folder: ' + ExpandConstant('{app}'));
  if not FileExists(ExpandConstant('{tmp}\ils_ntfs_reader.exe')) then
    ExtractTemporaryFile('ils_ntfs_reader.exe');
  if not ExistingService then NewService := True;
  if not Exec(ExpandConstant('{tmp}\ils_ntfs_reader.exe'), '--install-service',
              ExpandConstant('{tmp}'), SW_HIDE, ewWaitUntilTerminated, Code) or (Code <> 0) then
    Result := 'The required iSearch NTFS service could not start (code ' +
      IntToStr(Code) + '). Close any running iSearch instances and check Windows service permissions. Retry setup or cancel.';
end;

function InitializeSetup: Boolean;
begin
  if WizardSilent then
  begin
    Log('Interactive acceptance required. Silent setup cancelled.');
    Result := False;
    Exit;
  end;
  Log('iSearch startup reached InitializeSetup');
  Result := True;
end;

procedure CurStepChanged(Step: TSetupStep);
begin
  Log('iSearch step ' + IntToStr(Ord(Step)));
  if Step = ssPostInstall then Installed := True;
end;

procedure DeinitializeSetup;
var
  Code: Integer;
begin
  if NewService and not Installed and ExistingService then
    if not Exec(ExpandConstant('{tmp}\ils_ntfs_reader.exe'), '--remove-service',
                ExpandConstant('{tmp}'), SW_HIDE, ewWaitUntilTerminated, Code) or (Code <> 0) then
      Log('Could not roll back the new iSearch service.');
end;

procedure CurUninstallStepChanged(Step: TUninstallStep);
var
  Code: Integer;
  Problem: String;
begin
  if Step <> usUninstall then Exit;
  Problem := '';
  if not RealPath(ExpandConstant('{app}\ils_ntfs_reader.exe')) then
    Problem := 'Could not verify the cleanup helper. Service and profile cleanup skipped.'
  else if CompareText(GetSHA256OfFile(ExpandConstant('{app}\ils_ntfs_reader.exe')), '{#GetSHA256OfFile(Bundle + "\core\ils_ntfs_reader.exe")}') <> 0 then
    Problem := 'The cleanup helper changed. Service and profile cleanup skipped.'
  else if not Exec(ExpandConstant('{app}\ils_ntfs_reader.exe'), '--uninstall-isearch',
              ExpandConstant('{app}'), SW_HIDE, ewWaitUntilTerminated, Code) then
    Problem := 'Could not start cleanup. The iSearch service and local data may remain.'
  else if Code = 2 then
    Problem := 'Some iSearch data was retained. A folder may contain unknown files, links or files still in use.'
  else if Code <> 0 then
    Problem := 'The service could not be safely removed. Local search data has been preserved.';
  if Problem <> '' then
  begin
    Log(Problem);
    SuppressibleMsgBox(Problem, mbInformation, MB_OK, IDOK);
  end;
end;
