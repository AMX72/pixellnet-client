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
// 3) начало ssInstall (прямо перед копированием), 4) во время копирования: перед каждым файлом
// (BeforeInstall, не чаще раза в 0,5 с) и по таймеру (раз в 0,4 с с ssInstall до ssPostInstall).
// Таймер срабатывает и внутри ожидания Inno при занятом файле (там Sleep(1000) + ProcessEvents):
// приложение закрывается, и следующая из четырёх попыток Inno проходит - это и есть повтор.
// Закрывает taskkill во всех сеансах, поэтому работает и для установщика от SYSTEM (задача
// удалённого обновления), где mutex приложения (он виден только в сеансе пользователя) не помог бы.
// Приёмы SetTimer/CreateCallback/KillTimer - как в официальном примере Examples\CodeDll.iss.
// ВАЖНО: все строки в этом разделе - только ASCII (у файла нет BOM).

const
  AppProcessName = 'pixellnet.exe';
  AutostartTaskName = 'PIXELLNET Autostart';
  GuardIntervalMs = 500;
  GuardTimerMs = 400;

function GetTickCount: Longint;
external 'GetTickCount@kernel32.dll stdcall';

function SetTimer(hWnd: HWND; nIDEvent: UINT_PTR; uElapse: UINT; lpTimerFunc: NativeInt): UINT_PTR;
external 'SetTimer@user32.dll stdcall';

function KillTimer(hWnd: HWND; nIDEvent: UINT_PTR): BOOL;
external 'KillTimer@user32.dll stdcall';

var
  LastGuardTick: Longint;
  GuardTimerId: UINT_PTR;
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

// BeforeInstall у файлов приложения: вызывается перед каждым файлом. Дёшево: один вызов
// taskkill не чаще раза в GuardIntervalMs, считая от конца предыдущего.
procedure GuardAppBeforeFile;
var
  Tick, Elapsed: Longint;
begin
  Tick := GetTickCount;
  Elapsed := Tick - LastGuardTick;
  if (Elapsed >= 0) and (Elapsed < GuardIntervalMs) then
    Exit;
  if KillApp then begin
    Log('PIXELLNET installer: the app was started again during the file copy and has been closed');
    Sleep(300);
  end;
  LastGuardTick := GetTickCount;
end;

// Таймер: закрывает приложение, если его запустили снова, пока Setup копирует файлы или ждёт
// освобождения занятого файла. Вызывается из цикла сообщений Setup (ProcessEvents).
procedure GuardTimerProc(Arg1: HWND; Arg2: UINT; Arg3: UINT_PTR; Arg4: DWORD);
begin
  if KillApp then
    Log('PIXELLNET installer: the app was started again during the install and has been closed (timer)');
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

function InitializeSetup(): Boolean;
var
  ResultCode: Integer;
begin
  LogAutostartTask('before install');
  // Убить запущенный pixellnet.exe перед установкой (иначе Windows Explorer lock файлы)
  CloseAppAndWait('InitializeSetup');
  // Удалить stale WinTUN adapter от предыдущего instance (v0.1.37 fix)
  Exec('powershell.exe', '-NoProfile -NonInteractive -Command "Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object InterfaceDescription -like ''*sing-tun*'' | Where-Object Name -ne ''happ-tun'' | Remove-NetAdapter -Confirm:$false -ErrorAction SilentlyContinue"', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Result := True;
end;

// Вызывается до проверки занятых файлов (CloseApplications): к её началу приложения уже нет.
function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  CloseAppAndWait('PrepareToInstall');
  Result := '';
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssInstall then begin
    // Прямо перед копированием файлов; дальше приложение держит таймер и BeforeInstall.
    CloseAppAndWait('ssInstall');
    StartGuardTimer;
  end else if CurStep = ssPostInstall then begin
    // Файлы скопированы: таймер больше не нужен (иначе он закрыл бы запущенное после установки).
    StopGuardTimer;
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
