; PIXELLNET Windows installer — Inno Setup script.
; Compiled in CI via ISCC.exe with /DAppVersion=X.Y.Z /DSourceDir=... /DOutputDir=...
;
; Result: pixellnet-setup-<AppVersion>.exe (~50MB, LZMA-compressed).

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
#ifndef SourceDir
  #define SourceDir "..\build\windows\x64\runner\Release"
#endif
#ifndef OutputDir
  #define OutputDir ".."
#endif

#define AppName "PIXELLNET"
#define AppExecutable "pixellnet.exe"
#define AppPublisher "PIXELLNET"
#define AppPublisherURL "https://pixellnet.com"
#define AppId "{{A3F12B74-9C2E-4D81-B507-CF882E14A93D}"

[Setup]
AppId={#AppId}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher={#AppPublisher}
AppPublisherURL={#AppPublisherURL}
AppSupportURL={#AppPublisherURL}
AppUpdatesURL={#AppPublisherURL}
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
DisableWelcomePage=no
OutputDir={#OutputDir}
OutputBaseFilename=pixellnet-setup-{#AppVersion}
Compression=lzma
SolidCompression=yes
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#AppExecutable}
; v0.1.96: после установки шлём SHChangeNotify(SHCNE_ASSOCCHANGED) — Проводник сбрасывает
; кэш иконок, иначе ярлык при обновлении поверх старой версии показывает старый логотип.
ChangesAssociations=yes
WizardStyle=modern
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
; Закрытие приложения: основная работа - в [Code] (InitializeSetup, PrepareToInstall,
; ssInstall и BeforeInstall у файлов), потому что приложение могут запустить снова
; ПОСРЕДИ копирования (ярлык, автозапуск), и тогда файлы заняты, а установка при
; /SUPPRESSMSGBOXES прерывается кодом 5 (прогон 3, 08.12.2026).
; CloseApplications=force - запасной путь через Restart Manager (только до копирования).
; AppMutex намеренно НЕ задан: в тихом режиме занятый mutex = отказ установки, а не ожидание;
; mutex приложения (PixellnetMutex) виден только в сеансе пользователя, а установщик
; от SYSTEM работает в сеансе 0. Не включать restartreplace у файлов приложения:
; половина новых и половина старых файлов до перезагрузки - хуже отказа.
CloseApplications=force
RestartApplications=no
; Журнал установки в %TEMP% (Setup Log ... .txt): видно, кого и когда закрыли и что с задачей автозапуска.
SetupLogging=yes
UsedUserAreasWarning=no

[Languages]
Name: "russian"; MessagesFile: "compiler:Languages\Russian.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: checkedonce
Name: "startupicon"; Description: "Запускать PIXELLNET при входе в Windows"; GroupDescription: "Автозапуск:"; Flags: unchecked

[Files]
; BeforeInstall вызывается перед КАЖДЫМ файлом (компилятор раскрывает маску в отдельные записи):
; GuardAppBeforeFile закрывает приложение, если его запустили снова во время копирования.
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs; BeforeInstall: GuardAppBeforeFile

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\{#AppExecutable}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExecutable}"; Tasks: desktopicon
Name: "{userstartup}\{#AppName}"; Filename: "{app}\{#AppExecutable}"; WorkingDir: "{app}"; Tasks: startupicon
Name: "{app}\Удалить {#AppName}"; Filename: "{uninstallexe}"

[Registry]
; Deep-link scheme pixellnet:// (для реферальных ссылок и import-config)
Root: HKCR; Subkey: "pixellnet"; ValueType: string; ValueName: ""; ValueData: "URL:PIXELLNET Protocol"; Flags: uninsdeletekey
Root: HKCR; Subkey: "pixellnet"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""
Root: HKCR; Subkey: "pixellnet\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: "{app}\{#AppExecutable},0"
Root: HKCR; Subkey: "pixellnet\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\{#AppExecutable}"" ""%1"""

[UninstallDelete]
; Оставляем %APPDATA%\PixellNet — юзерские настройки/логи/подписка сохраняются.
; При полной чистке юзер удалит вручную.
Type: filesandordirs; Name: "{app}"

[UninstallRun]
; v0.1.100: автозапуск теперь — задача Планировщика (её создаёт приложение,
; ярлык из «Автозагрузки» оно переносит в задачу). При удалении — снять задачу.
Filename: "{sys}\schtasks.exe"; Parameters: "/Delete /TN ""PIXELLNET Autostart"" /F"; Flags: runhidden; RunOnceId: "DelPixellnetAutostartTask"
; v0.1.102: правило DNS (NRPT, Comment PIXELLNET) — снять, если осталось после
; аварийного выхода приложения (lib/features/connection/windows_dns_guard.dart).
; v0.1.105: ищем и по Comment, и по DisplayName — правило, поставленное прежней версией
; (другое DisplayName, тот же Comment), снимается так же, как новое.
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command ""Get-DnsClientNrptRule | Where-Object {{ $_.Comment -like 'PIXELLNET*' -or $_.DisplayName -like 'PIXELLNET*' } | Remove-DnsClientNrptRule -Force; Clear-DnsClientCache"""; Flags: runhidden; RunOnceId: "DelPixellnetNrpt"

[Code]
// ---- Закрытие приложения на время установки -------------------------------------------
// Раньше pixellnet.exe закрывали один раз в InitializeSetup. Если приложение запускали снова
// до или во время копирования (08.12.2026: через 8 с, родитель explorer.exe), файлы оказывались
// заняты; Inno повторяет удаление занятого файла 4 раза по 1 с и затем при /SUPPRESSMSGBOXES
// отвечает "Abort" - код выхода 5, версия не обновлена. Теперь закрываем снова в четырёх местах:
// 1) InitializeSetup (первый раз), 2) PrepareToInstall (до проверки занятых файлов),
// 3) начало ssInstall (прямо перед копированием), 4) во время копирования: перед файлами
// (BeforeInstall, не чаще раза в 0,1 с) и по таймеру (раз в 0,25 с с ssInstall до ssPostInstall).
// Приложение определяется по блокировке его exe в папке установки (открыть на запись нельзя): это
// микросекунды, а taskkill - отдельный процесс (~1 с на этом ПК), и вызывается он только когда exe занят.
// Таймер срабатывает и внутри ожидания Inno при занятом файле (там Sleep(1000) + ProcessEvents):
// приложение закрывается, и следующая из четырёх попыток Inno проходит - это и есть повтор.
// Закрывает taskkill во всех сеансах, поэтому работает и для установщика от SYSTEM (задача
// удалённого обновления), где mutex приложения (он виден только в сеансе пользователя) не помог бы.
// Приёмы SetTimer/CreateCallback/KillTimer и ТИПЫ (Longword, Bool) - как в Examples\CodeDll.iss ТОЙ ЖЕ версии
// Inno Setup (6.7.1 в CI): в ветке main этого примера - типы Inno Setup 7 (NativeInt, UINT_PTR), в 6.x их нет.
// ВАЖНО: все строки в этом разделе - только ASCII (у файла нет BOM).

const
  AppProcessName = 'pixellnet.exe';
  AutostartTaskName = 'PIXELLNET Autostart';
  GuardIntervalMs = 100;
  GuardTimerMs = 250;

function GetTickCount: Longint;
external 'GetTickCount@kernel32.dll stdcall';

function CreateFileW(lpFileName: String; dwDesiredAccess, dwShareMode, lpSecurityAttributes, dwCreationDisposition, dwFlagsAndAttributes, hTemplateFile: Longword): Longint;
external 'CreateFileW@kernel32.dll stdcall';

function CloseHandle(hObject: Longint): Bool;
external 'CloseHandle@kernel32.dll stdcall';

function SetTimer(hWnd, nIDEvent, uElapse, lpTimerFunc: Longword): Longword;
external 'SetTimer@user32.dll stdcall';

function KillTimer(hWnd, nIDEvent: Longword): Bool;
external 'KillTimer@user32.dll stdcall';

var
  LastGuardTick: Longint;
  GuardTimerId: Longword;
  KillBusy: Boolean;

// Принудительно закрывает pixellnet.exe во всех сеансах. True - копия была найдена и закрыта
// (taskkill вернул 0); False - процесса нет (taskkill вернул 128) или закрыть не вышло.
// Пока taskkill работает, Setup обрабатывает сообщения, и таймер может вызвать эту функцию снова:
// вложенный вызов сразу возвращает False (KillBusy).
function KillApp: Boolean;
var
  ResultCode: Integer;
begin
  Result := False;
  if KillBusy then
    Exit;
  KillBusy := True;
  try
    if Exec('taskkill.exe', '/F /IM ' + AppProcessName, '', SW_HIDE, ewWaitUntilTerminated, ResultCode) then
      Result := (ResultCode = 0);
  finally
    KillBusy := False;
  end;
end;

// Закрывает приложение и ждёт, пока оно не перестанет находиться: пока taskkill что-то закрывает,
// проверяем ещё раз (повторный запуск тоже закрывается). False - так и не успокоилось за ~6 с.
function CloseAppAndWait(const Stage: String): Boolean;
var
  Waited: Integer;
begin
  Result := True;
  Waited := 0;
  while KillApp do begin
    Log('PIXELLNET installer: closed a running ' + AppProcessName + ' (' + Stage + ')');
    Sleep(300);
    Waited := Waited + 300;
    if Waited >= 6000 then begin
      Log('PIXELLNET installer: ' + AppProcessName + ' keeps coming back (' + Stage + '), stop waiting');
      Result := False;
      Exit;
    end;
  end;
end;

// True - exe приложения в папке установки занят, то есть приложение запущено (открыть его на запись
// нельзя: ERROR_SHARING_VIOLATION; проверено на копии PING.EXE). Смотрит именно эту копию и работает из
// любого сеанса. Дёшево (микросекунды), в отличие от taskkill. Если папка установки ещё не известна
// ({app} недоступен) или exe нет - False.
function AppIsRunning: Boolean;
var
  Path: String;
  H: Longint;
begin
  Result := False;
  try
    Path := AddBackslash(ExpandConstant('{app}')) + AppProcessName;
  except
    Exit;
  end;
  if not FileExists(Path) then
    Exit;
  // GENERIC_WRITE, FILE_SHARE_READ or FILE_SHARE_WRITE, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL
  H := CreateFileW(Path, $40000000, 3, 0, 3, $80, 0);
  if (H = -1) or (H = 0) then
    Result := True
  else
    CloseHandle(H);
end;

// То же, что CloseAppAndWait, но taskkill вызывается только если exe занят; для PrepareToInstall и
// ssInstall, где папка установки уже известна. False - так и не освободился за ~6 с.
function CloseAppIfRunning(const Stage: String): Boolean;
var
  Waited: Integer;
begin
  Result := True;
  Waited := 0;
  while AppIsRunning do begin
    if KillApp then
      Log('PIXELLNET installer: closed a running ' + AppProcessName + ' (' + Stage + ')');
    Sleep(300);
    Waited := Waited + 300;
    if Waited >= 6000 then begin
      Log('PIXELLNET installer: ' + AppProcessName + ' is still in use (' + Stage + '), stop waiting');
      Result := False;
      Exit;
    end;
  end;
end;

// BeforeInstall у файлов приложения: вызывается перед каждым файлом. Проверка занятости exe - не чаще
// раза в GuardIntervalMs; taskkill - только если exe занят.
procedure GuardAppBeforeFile;
var
  Tick, Elapsed: Longint;
begin
  Tick := GetTickCount;
  Elapsed := Tick - LastGuardTick;
  if (Elapsed >= 0) and (Elapsed < GuardIntervalMs) then
    Exit;
  LastGuardTick := Tick;
  if AppIsRunning then begin
    if KillApp then begin
      Log('PIXELLNET installer: the app was started again during the file copy and has been closed');
      Sleep(300);
    end;
  end;
end;

// Таймер: закрывает приложение, если его запустили снова, пока Setup копирует файлы или ждёт
// освобождения занятого файла. Вызывается из цикла сообщений Setup (ProcessEvents).
procedure GuardTimerProc(Arg1, Arg2, Arg3, Arg4: Longword);
begin
  if AppIsRunning then begin
    if KillApp then
      Log('PIXELLNET installer: the app was started again during the install and has been closed (timer)');
  end;
end;

procedure StartGuardTimer;
begin
  if GuardTimerId = 0 then
    GuardTimerId := SetTimer(0, 0, GuardTimerMs, CreateCallback(@GuardTimerProc));
end;

procedure StopGuardTimer;
begin
  if GuardTimerId <> 0 then begin
    KillTimer(0, GuardTimerId);
    GuardTimerId := 0;
  end;
end;

// В журнал установки (Setup Log): есть ли задача автозапуска. Ничего не меняет.
procedure LogAutostartTask(const Stage: String);
var
  ResultCode: Integer;
begin
  if Exec('schtasks.exe', '/Query /TN "' + AutostartTaskName + '"', '', SW_HIDE, ewWaitUntilTerminated, ResultCode) then begin
    if ResultCode = 0 then
      Log('PIXELLNET installer: autostart task present (' + Stage + ')')
    else
      Log('PIXELLNET installer: autostart task MISSING (' + Stage + '), schtasks exit ' + IntToStr(ResultCode));
  end;
end;

// ---- Hidden (not present) TUN adapters left by the killed app (W-1, 15.12.2026) ----------------------
// taskkill /F does not let the app close its Wintun adapter. The adapter stays in Windows as a NOT PRESENT
// device SWD\WINTUN\{GUID} (description "sing-tun Tunnel"; the GUID is computed from the adapter name, so the next
// run of the app asks for the very same device). Wintun then waits 15 s for it (WaitForInterface) and fails with
// "create adapter: Cannot create a file when that file already exists. | open existing adapter: Element not found."
// The old cleanup here (Get-NetAdapter | Remove-NetAdapter) never worked: Get-NetAdapter does not list not-present
// devices, and Remove-NetAdapter does not exist on Windows 10 (checked on 10.0.19044).
// Now, after the files are copied (the app is closed, the device is long not present, the app cannot start yet) we ask
// pnputil for the Net devices that are not connected (/disconnected) or have a problem (/problem) and remove only those that
// (1) have the GUID computed from OUR adapter names and (2) are described "sing-tun Tunnel" - never one that contains
// "happ", never a present working adapter. The description alone is not enough: "sing-tun Tunnel" is the tunnel type of
// EVERY sing-box client, and pnputil does not print the adapter name. The GUID is what sing-tun computes from the name:
//   func generateGUIDByDeviceName(name string) *windows.GUID {   // sing-tun tun_windows.go, v0.9.7-0.20261023115453-611d83b7a57b
//       hash := md5.New(); hash.Write([]byte("wintun")); hash.Write([]byte(name)); sum := hash.Sum(nil)
//       return (*windows.GUID)(unsafe.Pointer(&sum[0])) }
// i.e. the 16 bytes of the MD5 are the memory of the GUID: the first three fields little-endian, the rest as is (WintunGuid).
// Our names: tun0 (hiddify-core 5.x sets no interface_name, sing-tun takes "tun" + the first free number; seen on the PC as tun0)
// and pixellnet-tun (config template of July 2026). NOT sing-tun (the default name of other clients) and NOT tun1... (the
// name of a second sing-box client when tun0 is taken). A new adapter name of the app must be added here AND in
// lib/hiddifycore/tun_cleanup_service.dart (ownAdapterNames), and in scripts/check_installer.py.
// pnputil /remove-device needs Windows 10 2004 or newer; on older systems nothing is removed (the app itself retries).
// Output of pnputil is localized, so only the locale-free parts are read: the instance ID and the description.
// The system folder is taken as {sys} with file system redirection off (Setup is a 32-bit program): 64-bit pnputil.
const
  TunDescriptionUpper = 'SING-TUN TUNNEL';
  OwnTunName0 = 'tun0';
  OwnTunName1 = 'pixellnet-tun';

// '{GUID}' (38 characters, upper case) of the Wintun device that sing-tun makes for the adapter Name:
// MD5('wintun' + Name), the 16 bytes read as a GUID in memory (Data1, Data2, Data3 little-endian).
// GetMD5OfString gives 32 hex characters, two per byte. Check: 'tun0' -> {0DCCC63E-5622-3880-1E09-7CC9C46AD7B4}.
function WintunGuid(const Name: String): String;
var
  H: String;
begin
  H := Uppercase(GetMD5OfString('wintun' + Name));
  Result := '{' + Copy(H, 7, 2) + Copy(H, 5, 2) + Copy(H, 3, 2) + Copy(H, 1, 2) + '-' + Copy(H, 11, 2) + Copy(H, 9, 2) +
    '-' + Copy(H, 15, 2) + Copy(H, 13, 2) + '-' + Copy(H, 17, 4) + '-' + Copy(H, 21, 12) + '}';
end;

// True if Id ('SWD\WINTUN\{GUID}', 49 characters) is the device of one of OUR adapter names.
function IsOwnTunDevice(const Id: String): Boolean;
var
  Guid: String;
begin
  Guid := Copy(Id, 12, 38);
  Result := (CompareText(Guid, WintunGuid(OwnTunName0)) = 0) or (CompareText(Guid, WintunGuid(OwnTunName1)) = 0);
end;

// Runs pnputil with Args through cmd, stdout and stderr go to OutFile. Result: exit code, or -1 if it did not start.
function RunPnputil(const Pnputil, Args, OutFile: String): Integer;
var
  ResultCode: Integer;
begin
  Result := -1;
  DeleteFile(OutFile);
  if Exec(ExpandConstant('{cmd}'), '/C ""' + Pnputil + '" ' + Args + ' > "' + OutFile + '" 2>&1"', '', SW_HIDE, ewWaitUntilTerminated, ResultCode) then
    Result := ResultCode;
end;

// 'SWD\WINTUN\{GUID}' (49 characters, any letter case: pnputil prints 'SWD\Wintun\') in a line, or ''.
function FindTunInstanceId(const Line: String): String;
var
  P: Integer;
begin
  Result := '';
  P := Pos('SWD\WINTUN\{', Uppercase(Line));
  if P > 0 then begin
    if (Length(Line) >= P + 48) and (Line[P + 48] = '}') then
      Result := Copy(Line, P, 49);
  end;
end;

// Adds Id to Ids if it is the device of one of our adapter names (IsOwnTunDevice), described sing-tun (IsTun), not a Happ
// one (IsHapp) and not there yet.
procedure AddStaleTunId(const Id: String; IsTun, IsHapp: Boolean; var Ids: TArrayOfString);
var
  I, N: Integer;
begin
  if (Id = '') or (not IsTun) or IsHapp then
    Exit;
  if not IsOwnTunDevice(Id) then
    Exit;
  N := GetArrayLength(Ids);
  for I := 0 to N - 1 do begin
    if CompareText(Ids[I], Id) = 0 then
      Exit;
  end;
  SetArrayLength(Ids, N + 1);
  Ids[N] := Id;
end;

// Instance IDs of the "sing-tun Tunnel" devices in the output of pnputil /enum-devices. A device is a block of lines
// separated from the next one by an empty line (or by the next line with an instance ID).
procedure ParseStaleTunIds(const Lines: TArrayOfString; var Ids: TArrayOfString);
var
  I: Integer;
  Line, Upper, NewId, CurId: String;
  IsTun, IsHapp: Boolean;
begin
  CurId := '';
  IsTun := False;
  IsHapp := False;
  for I := 0 to GetArrayLength(Lines) - 1 do begin
    Line := Trim(Lines[I]);
    Upper := Uppercase(Line);
    if Line = '' then begin
      AddStaleTunId(CurId, IsTun, IsHapp, Ids);
      CurId := '';
      IsTun := False;
      IsHapp := False;
    end else begin
      NewId := FindTunInstanceId(Line);
      if NewId <> '' then begin
        if CurId <> '' then begin
          AddStaleTunId(CurId, IsTun, IsHapp, Ids);
          IsTun := False;
          IsHapp := False;
        end;
        CurId := NewId;
      end;
      if Pos(TunDescriptionUpper, Upper) > 0 then
        IsTun := True;
      if Pos('HAPP', Upper) > 0 then
        IsHapp := True;
    end;
  end;
  AddStaleTunId(CurId, IsTun, IsHapp, Ids);
end;

procedure RemoveStaleTunDevices(const Stage: String);
var
  Pnputil, OutFile, Filter: String;
  Lines, Ids: TArrayOfString;
  Pass, I, Code: Integer;
  RedirectionWas: Boolean;
begin
  SetArrayLength(Ids, 0);
  RedirectionWas := True;
  if IsWin64 then
    RedirectionWas := EnableFsRedirection(False);
  try
    Pnputil := ExpandConstant('{sys}\pnputil.exe');
    if not FileExists(Pnputil) then begin
      Log('PIXELLNET installer: pnputil.exe not found, hidden sing-tun adapters not checked (' + Stage + ')');
      Exit;
    end;
    for Pass := 1 to 2 do begin
      if Pass = 1 then
        Filter := '/disconnected'
      else
        Filter := '/problem';
      OutFile := ExpandConstant('{tmp}') + '\pxl-pnp-enum' + IntToStr(Pass) + '.txt';
      Code := RunPnputil(Pnputil, '/enum-devices ' + Filter + ' /class Net', OutFile);
      if Code <> 0 then
        Log('PIXELLNET installer: pnputil /enum-devices ' + Filter + ' exit ' + IntToStr(Code) + ' (' + Stage + ')')
      else if LoadStringsFromFile(OutFile, Lines) then
        ParseStaleTunIds(Lines, Ids);
    end;
    Log('PIXELLNET installer: own adapter GUIDs ' + WintunGuid(OwnTunName0) + ' (' + OwnTunName0 + '), ' + WintunGuid(OwnTunName1) + ' (' + OwnTunName1 + ')');
    Log('PIXELLNET installer: hidden sing-tun adapters found: ' + IntToStr(GetArrayLength(Ids)) + ' (' + Stage + ')');
    OutFile := ExpandConstant('{tmp}') + '\pxl-pnp-remove.txt';
    for I := 0 to GetArrayLength(Ids) - 1 do begin
      Code := RunPnputil(Pnputil, '/remove-device "' + Ids[I] + '"', OutFile);
      Log('PIXELLNET installer: removed hidden sing-tun adapter ' + Ids[I] + ', pnputil exit ' + IntToStr(Code) + ' (' + Stage + ')');
    end;
  finally
    if IsWin64 then
      EnableFsRedirection(RedirectionWas);
  end;
end;

function InitializeSetup(): Boolean;
begin
  LogAutostartTask('before install');
  // Убить запущенный pixellnet.exe перед установкой (иначе Windows Explorer lock файлы).
  // Скрытый адаптер убитого приложения снимается позже, после копирования файлов: RemoveStaleTunDevices в ssPostInstall.
  CloseAppAndWait('InitializeSetup');
  Result := True;
end;

// Вызывается до проверки занятых файлов (CloseApplications): к её началу приложения уже нет.
function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  CloseAppIfRunning('PrepareToInstall');
  Result := '';
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssInstall then begin
    // Прямо перед копированием файлов; дальше приложение держит таймер и BeforeInstall.
    CloseAppIfRunning('ssInstall');
    StartGuardTimer;
  end else if CurStep = ssPostInstall then begin
    // Файлы скопированы: таймер больше не нужен (иначе он закрыл бы запущенное после установки).
    StopGuardTimer;
    // Скрытый адаптер убитого приложения (см. выше): снять до первого запуска нового.
    RemoveStaleTunDevices('after install');
    LogAutostartTask('after install');
  end;
end;

// Установка прервана или закончена: таймер снять в любом случае.
procedure DeinitializeSetup;
begin
  StopGuardTimer;
end;

[Run]
Filename: "{app}\{#AppExecutable}"; Description: "Запустить {#AppName} сейчас"; Flags: nowait postinstall skipifsilent runascurrentuser
