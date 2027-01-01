; Установщик сервера «Периметр Облако». Собирается из build.ps1, вручную не запускается.
; Необязательные параметры: /PORT=8443 /IP=192.168.1.10 /CLIENTS=192.168.1.0/24
#ifndef Build
  #error Run build.ps1
#endif
#define Name "Периметр Облако, сервер"
#define Home "https://github.com/interx-org/perimetr-cloud"

[Setup]
AppId=org.interx.perimetr.server.{#Service}
AppName={#Name}
AppVersion={#Version}
AppVerName={#Name} {#Version}
AppPublisher=InterX
AppPublisherURL={#Home}
AppSupportURL={#Home}
; Один раз: служба и правило брандмауэра. Сам сервер работает без этих прав.
PrivilegesRequired=admin
ArchitecturesAllowed=x64os
ArchitecturesInstallIn64BitMode=x64os
MinVersion=10.0.17763
DefaultDirName={commonpf}\{#Service} Server
DisableDirPage=yes
DisableProgramGroupPage=yes
; Работающую службу останавливает код ниже, в последний момент.
CloseApplications=no
; Открытое окно сервера держит свой файл.
AppMutex=Global\{#Service}ServerControl
WizardStyle=modern
VersionInfoVersion={#Version}
Compression=lzma2
SolidCompression=yes
OutputDir={#Output}
OutputBaseFilename={#Service}-Server-Setup-{#Version}

[Languages]
Name: "ru"; MessagesFile: "compiler:Languages\Russian.isl"

; Файлы службы ложатся рядом: до переключения прежний сервер работает.
[Files]
Source: "{#EditorUrl}"; DestDir: "{app}\editor"; DestName: "{#EditorName}"; ExternalSize: {#EditorSize}; Hash: "{#EditorHash}"; Flags: external download ignoreversion; Check: NeedEditor
Source: "{#Stage}\releases\*"; DestDir: "{app}\releases"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#Stage}\service\*"; DestDir: "{app}\next"; Flags: ignoreversion
Source: "{#Stage}\control\*"; DestDir: "{app}\control"; Flags: ignoreversion

[Icons]
Name: "{commonprograms}\{#Name}"; Filename: "{app}\control\perimetr-control.exe"

[UninstallDelete]
Type: files; Name: "{app}\connect.json"
Type: filesandordirs; Name: "{app}\service"
Type: filesandordirs; Name: "{app}\previous"
Type: filesandordirs; Name: "{app}\next"
Type: filesandordirs; Name: "{app}\control"
Type: filesandordirs; Name: "{app}\releases"

[Code]
var
  Kept, Present, Moving, Begun, Halted: Boolean;
  Known, KnownName, KnownVersion, ListedName, ListedVersion, Problem: String;
  KnownPort: Integer;
  Entry: TOutputMsgMemoWizardPage;

const
  Own = 'Software\Perimetr\{#Service}';
  Listed = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\org.interx.perimetr.server.{#Service}_is1';

function Data: String;
begin
  Result := ExpandConstant('{commonappdata}\{#Service}');
end;

function Port: Integer;
begin
  Result := KnownPort;
  if Result = 0 then Result := StrToIntDef(ExpandConstant('{param:PORT|8443}'), 0);
end;

function Plain(const Text: String): Boolean;
var
  I: Integer;
begin
  Result := True;
  for I := 1 to Length(Text) do
    if Pos(Text[I], '0123456789./,') = 0 then Result := False;
end;

function Run(const Tool, Params: String): Integer;
var
  Path: String;
begin
  if Pos('{', Tool) = 1 then Path := ExpandConstant(Tool) else Path := ExpandConstant('{sys}\') + Tool;
  if not Exec(Path, Params, '', SW_HIDE, ewWaitUntilTerminated, Result) then Result := -1;
end;

procedure Need(const Step, Tool, Params: String);
var
  Code: Integer;
begin
  Code := Run(Tool, Params);
  if Code <> 0 then RaiseException(Step + ': код ' + IntToStr(Code));
end;

{ Папка данных закрыта и от администраторов; режим копирования только читает её. }
function ReadClosed(const Folder, Name: String): String;
var
  Text: AnsiString;
  Taken: String;
begin
  Result := '';
  Taken := ExpandConstant('{tmp}\') + Name;
  DeleteFile(Taken);
  Run('robocopy.exe', '"' + Folder + '" "' + ExpandConstant('{tmp}') + '" "' + Name + '" /B /COPY:D /R:0 /W:0');
  if LoadStringFromFile(Taken, Text) then Result := String(Text);
  DeleteFile(Taken);
end;

function Field(const Json, Name: String): String;
var
  I: Integer;
begin
  Result := '';
  I := Pos('"' + Name + '":"', Json);
  if I = 0 then exit;
  Result := Copy(Json, I + Length(Name) + 4, 64);
  Result := Copy(Result, 1, Pos('"', Result) - 1);
end;

function Number(const Json, Name: String): Integer;
var
  I: Integer;
  Digits: String;
begin
  I := Pos('"' + Name + '":', Json);
  if I > 0 then
  begin
    I := I + Length(Name) + 3;
    while (I <= Length(Json)) and (Pos(Json[I], '0123456789') > 0) do
    begin
      Digits := Digits + Json[I];
      I := I + 1;
    end;
  end;
  Result := StrToIntDef(Digits, 0);
end;

procedure WriteClosed(const Folder, Name, Text: String);
var
  Code: Integer;
begin
  if not SaveStringToFile(ExpandConstant('{tmp}\') + Name, AnsiString(Text), False) then RaiseException('Не записан ' + Name);
  Code := Run('robocopy.exe', '"' + ExpandConstant('{tmp}') + '" "' + Folder + '" "' + Name + '" /B /COPY:D /IS /IT /R:2 /W:1');
  DeleteFile(ExpandConstant('{tmp}\') + Name);
  if (Code < 0) or (Code >= 8) then RaiseException('Не записан ' + Name + ': код ' + IntToStr(Code));
end;

{ Какая версия лежит в папке service или previous. Это имя Take записывает последним. }
function Holds(const Folder: String): String;
var
  Text: AnsiString;
begin
  Result := '';
  if LoadStringFromFile(ExpandConstant('{app}\') + Folder + '\release', Text) then Result := Trim(String(Text));
end;

{ Прошлую установку могли прервать: тогда в service уже не Known, а Known цела в previous. }
function CanReturn: Boolean;
begin
  Result := (Holds('service') = Known) or (Holds('previous') = Known);
end;

{ С какой версией данные работали последней: после прерванной установки это может быть уже не Known. }
function DataBuild: String;
begin
  Result := Copy(Field(ReadClosed(Data + '\state', 'installation.json'), 'revision'), 1, 12);
  if Result = '' then Result := Known;
end;

{ Содержимое проверяет служба, когда готовит редактор. }
function NeedEditor: Boolean;
var
  Size: Int64;
begin
  Result := not (FileSize64(ExpandConstant('{app}\editor\{#EditorName}'), Size) and (Size = {#EditorSize}));
end;

function InitializeSetup: Boolean;
begin
  Result := False;
  Kept := DirExists(Data);
  Present := RegKeyExists(HKLM, 'SYSTEM\CurrentControlSet\Services\{#Service}');
  if not RegQueryStringValue(HKLM, Own, 'Build', Known) then Known := '';
  if not RegQueryStringValue(HKLM, Listed, 'DisplayName', ListedName) then ListedName := '';
  if not RegQueryStringValue(HKLM, Listed, 'DisplayVersion', ListedVersion) then ListedVersion := '';
  if Kept then KnownPort := Number(ReadClosed(Data, 'connect.json'), 'port');
  if (Kept or Present) and (Known = '') then
    SuppressibleMsgBox('Папка ' + Data + ' или служба {#Service} уже есть, но этот установщик их не создавал. Ничего не изменено.', mbError, MB_OK, IDOK)
  else if Present and not Kept then
    SuppressibleMsgBox('Служба есть, а папки данных ' + Data + ' нет. Ничего не изменено.', mbError, MB_OK, IDOK)
  else if (Port < 1024) or (Port > 65534) or not Plain(ExpandConstant('{param:IP}{param:CLIENTS}')) then
    SuppressibleMsgBox('Неверные параметры /PORT, /IP или /CLIENTS.', mbError, MB_OK, IDOK)
  else
    Result := True;
end;

procedure InitializeWizard;
begin
  Entry := CreateOutputMsgMemoPage(wpInstalling, 'Первый вход', 'Сохраните эти данные', 'Код действует один раз. Никому его не пересылайте.', '');
end;

{ По этой записи узнаются данные; она остаётся после удаления. }
procedure Remember;
begin
  if not RegWriteStringValue(HKLM, Own, 'Build', '{#Build}') then RaiseException('Не записана версия');
end;

procedure Settings;
var
  Text: String;
begin
  if Kept then exit;
  if not ForceDirectories(Data + '\service') then RaiseException('Не создана папка данных');
  Text := '{"port":' + IntToStr(Port);
  if ExpandConstant('{param:IP}') <> '' then Text := Text + ',"ip":"' + ExpandConstant('{param:IP}') + '"';
  if ExpandConstant('{param:CLIENTS}') <> '' then Text := Text + ',"clients":"' + ExpandConstant('{param:CLIENTS}') + '"';
  if not SaveStringToFile(Data + '\service\new.json', AnsiString(Text + '}'), False) then RaiseException('Не записаны настройки');
  Remember;
end;

function Running: Boolean;
begin
  Result := Run('cmd.exe', '/d /c sc.exe query {#Service} | find "RUNNING"') = 0;
end;

{ Запись Stopped переживает и обрыв: сервер работал, его остановил установщик, и с тех пор он не ответил. }
procedure StopServer;
begin
  if Running then RegWriteStringValue(HKLM, Own, 'Stopped', '1');
  Halted := True;
  Need('Остановка службы', 'WindowsPowerShell\v1.0\powershell.exe', '-NoProfile -Command "Stop-Service {#Service} -ErrorAction Stop"');
end;

{ После сбоя Windows сама запускает службу снова; во время замены этого быть не должно. }
procedure Pause;
begin
  StopServer;
  Need('Остановка службы', 'sc.exe', 'config {#Service} start= disabled');
  StopServer;
end;

procedure Start;
begin
  Need('Автозапуск службы', 'sc.exe', 'config {#Service} start= auto');
  Need('Запуск службы', 'sc.exe', 'start {#Service}');
  Halted := False;
end;

function Site(const Json: String): String;
begin
  Result := 'https://' + Field(Json, 'ip') + ':' + IntToStr(Port) + '/';
end;

function Answers(const Json: String): Boolean;
begin
  Result := (Json <> '') and (Run('curl.exe', '-k -s -f -m 3 -o NUL ' + Site(Json) + 'health') = 0);
  if Result then RegDeleteValue(HKLM, Own, 'Stopped');
end;

{ Установка не дошла до конца, а служба из-за неё стоит. Окна установщика в это время может уже не быть. }
function Resume: String;
var
  I: Integer;
begin
  Result := '';
  if not Halted then exit;
  Halted := False;
  Run('sc.exe', 'config {#Service} start= auto');
  { Остановленную человеком не запускаем. }
  if not RegValueExists(HKLM, Own, 'Stopped') then exit;
  for I := 1 to 120 do
  begin
    if not Running then Run('sc.exe', 'start {#Service}');
    if Answers(ReadClosed(Data, 'connect.json')) then exit;
    Sleep(1000);
  end;
  Result := ' Сервер НЕ запустился снова: его файлы могли замениться не полностью. Запустите установщик ещё раз. Данные и копии остались в ' + Data + ', журнал: ' + Data + '\service\service.log';
end;

{ Куда возвращаться, если новая версия не запустится. Оборванную установку сервер через 20 минут работы признаёт удавшейся сам, но в реестр ему писать нельзя: там до сих пор версия до неё. }
procedure Recall;
var
  Build, Before: String;
begin
  Build := Holds('service');
  if (Build <> '') and (DataBuild = Build) and (ReadClosed(Data + '\service', 'update.json') = '') and (Trim(ReadClosed(Data + '\service', 'update-trial.json')) = '') then Known := Build;
  Moving := Kept and (Known <> '{#Build}');
  KnownName := ListedName;
  KnownVersion := ListedVersion;
  { После прерванной установки в списке программ стоит уже новая версия. }
  if RegQueryStringValue(HKLM, Own, 'Before', Before) and (Before = Known) then
  begin
    RegQueryStringValue(HKLM, Own, 'BeforeName', KnownName);
    RegQueryStringValue(HKLM, Own, 'BeforeVersion', KnownVersion);
  end;
  if not Moving then exit;
  { На случай, если установку прервут. Before последним: без него остальное не читается. }
  RegWriteStringValue(HKLM, Own, 'Build', Known);
  RegWriteStringValue(HKLM, Own, 'BeforeName', KnownName);
  RegWriteStringValue(HKLM, Own, 'BeforeVersion', KnownVersion);
  RegWriteStringValue(HKLM, Own, 'Before', Known);
end;

{ Прежний сервер работает, пока копируются файлы новой версии. А если в service уже эта версия, она держит те самые файлы, и остановить её надо раньше. }
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Exe, Old: String;
begin
  Result := '';
  Begun := True;
  Halted := Present and RegValueExists(HKLM, Own, 'Stopped');
  if Present and (Holds('service') = '{#Build}') then
  try
    if Running then StopServer else Pause;
  except
    Result := 'Служба сервера не остановилась, поэтому ничего не изменено. Закройте установщик, подождите несколько минут и запустите его ещё раз. Если не поможет, перезагрузите компьютер. ' + GetExceptionMessage;
  end;
  if Result <> '' then exit;
  Recall;
  { Если обновление запущено из perimetr-control.exe update, переименование освобождает имя файла без перезагрузки. }
  Exe := ExpandConstant('{app}\control\perimetr-control.exe');
  Old := ExpandConstant('{app}\control\perimetr-control.old');
  if FileExists(Exe) then
  begin
    DeleteFile(Old);
    RenameFile(Exe, Old);
  end;
end;

{ Сюда приходит и отменённая установка: к этому времени Inno Setup убрал файлы, которых до неё не было. }
procedure DeinitializeSetup;
var
  Exe, Told: String;
begin
  if not Begun then exit;
  Exe := ExpandConstant('{app}\control\perimetr-control.exe');
  if not FileExists(Exe) then RenameFile(ExpandConstant('{app}\control\perimetr-control.old'), Exe);
  Told := Resume;
  if Told <> '' then SuppressibleMsgBox('Установка не завершена.' + Told, mbError, MB_OK, IDOK);
end;

procedure Take(const From, Target: String);
var
  I: Integer;
  Done: Boolean;
begin
  ForceDirectories(ExpandConstant('{app}\') + Target);
  for I := 1 to 20 do
  begin
    Done := CopyFile(ExpandConstant('{app}\') + From + '\perimetr-service.exe', ExpandConstant('{app}\') + Target + '\perimetr-service.exe', False)
      and CopyFile(ExpandConstant('{app}\') + From + '\release', ExpandConstant('{app}\') + Target + '\release', False);
    if Done then exit;
    Sleep(500);
  end;
  RaiseException('Не заменены файлы службы');
end;

procedure RequestAddress;
var
  Text: String;
begin
  if not Kept then exit;
  if (ExpandConstant('{param:IP}') = '') and (ExpandConstant('{param:CLIENTS}') = '') then exit;
  WriteClosed(Data + '\service', 'address-failed.txt', '');
  Text := '{';
  if ExpandConstant('{param:IP}') <> '' then Text := Text + '"ip":"' + ExpandConstant('{param:IP}') + '"';
  if ExpandConstant('{param:CLIENTS}') <> '' then
  begin
    if Length(Text) > 1 then Text := Text + ',';
    Text := Text + '"clients":"' + ExpandConstant('{param:CLIENTS}') + '"';
  end;
  WriteClosed(Data + '\service', 'address.json', Text + '}');
end;

procedure Request(const From, Target, More: String);
begin
  WriteClosed(Data + '\service', 'update.json', '{"from":"' + From + '","to":"' + Target + '"' + More + '}');
end;

procedure Service;
begin
  if not Present then
    Need('Создание службы', 'sc.exe', 'create {#Service} binPath= "\"' + ExpandConstant('{app}') + '\service\perimetr-service.exe\" \"' + Data + '\"" start= auto DisplayName= "{#Name}"');
  Need('Учётная запись службы', 'sc.exe', 'config {#Service} obj= "NT SERVICE\{#Service}"');
  Need('Перезапуск службы', 'sc.exe', 'failure {#Service} reset= 86400 actions= restart/2000/restart/5000/restart/30000');
  Need('Перезапуск службы', 'sc.exe', 'failureflag {#Service} 1');
  Need('Время на сохранение', '{app}\service\perimetr-service.exe', 'patience {#Service}');
  if not Kept then
    Need('Права на данные', 'icacls.exe', '"' + Data + '" /inheritance:r /grant "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" "NT SERVICE\{#Service}:(OI)(CI)F" /q');
end;

{ Правило прежней установки могло быть задано для особых сетей, оно остаётся. }
procedure Firewall;
begin
  if ExpandConstant('{param:CLIENTS}') <> '' then
    Run('netsh.exe', 'advfirewall firewall delete rule name="{#Service} Server"')
  else if Run('netsh.exe', 'advfirewall firewall show rule name="{#Service} Server"') = 0 then
    exit;
  Need('Доступ из сети', 'netsh.exe', 'advfirewall firewall add rule name="{#Service} Server" dir=in action=allow protocol=TCP localport=' + IntToStr(Port) + ',' + IntToStr(Port + 1) + ' remoteip=' + ExpandConstant('{param:CLIENTS|localsubnet}'));
end;

{ Копия больших данных идёт долго, поэтому время без ответа считается только вне её. }
procedure WaitForSite(const Copying: Boolean);
var
  Quiet, All: Integer;
  Json, Code, Reason: String;
begin
  while (Quiet < 120) and (All < 7200) do
  begin
    All := All + 1;
    WizardForm.StatusLabel.Caption := 'Запуск сервера, это до двух минут';
    if Copying then
    begin
      Reason := Trim(ReadClosed(Data + '\service', 'update-failed.txt'));
      if Reason <> '' then RaiseException(Reason);
    end;
    if Kept and ((ExpandConstant('{param:IP}') <> '') or (ExpandConstant('{param:CLIENTS}') <> '')) then
    begin
      Reason := Trim(ReadClosed(Data + '\service', 'address-failed.txt'));
      if Reason <> '' then RaiseException(Reason);
    end;
    if Copying and (ReadClosed(Data + '\service', 'update.json') <> '') and Running then
      WizardForm.StatusLabel.Caption := 'Копия данных перед обновлением'
    else
      Quiet := Quiet + 1;
    WizardForm.Refresh;
    Json := ReadClosed(Data, 'connect.json');
    if Answers(Json) then
    begin
      SaveStringToFile(ExpandConstant('{app}\connect.json'), AnsiString(Json), False);
      Code := Trim(ReadClosed(Data + '\state\data', 'setup.code'));
      if Code = '' then Code := 'уже использован, войдите со своим паролем';
      Entry.RichEditViewer.Text :=
        'Адрес: ' + Site(Json) + #13#10#13#10 + 'Код первого входа: ' + Code + #13#10#13#10 +
        'Файл подключения для программ на компьютерах: ' + ExpandConstant('{app}\connect.json') + #13#10#13#10 +
        'Редактор документов готовится ещё несколько минут.';
      exit;
    end;
    Sleep(1000);
  end;
  RaiseException('Сервер не ответил. Журнал: ' + Data + '\service\service.log');
end;

{ Прежняя версия нужна для возврата, более старые уходят. }
procedure Prune;
var
  Found: TFindRec;
begin
  if not FindFirst(ExpandConstant('{app}\releases\*'), Found) then exit;
  try
    repeat
      if (Length(Found.Name) = 12) and (Found.Name <> '{#Build}') and (Found.Name <> Known) then
        DelTree(ExpandConstant('{app}\releases\') + Found.Name, True, True, True);
    until not FindNext(Found);
  finally
    FindClose(Found);
  end;
end;

{ До этого сервер ничего не пишет в общую папку нескольких компьютеров: вернувшаяся прежняя версия её бы не прочитала. Если запись не удалась, обновление всё равно удалось: через 20 минут работы сервер решит это сам. }
procedure Approve;
begin
  try
    WriteClosed(Data + '\service', 'update-trial.json', '');
  except
    Log('Server: approve: ' + GetExceptionMessage);
  end;
end;

function Return: String;
begin
  try
    Pause;
    Take('previous', 'service');
    Request(DataBuild, Known, ',"back":true');
    Start;
    WaitForSite(False);
    { К этому времени в списке программ Windows уже стоит новая версия. }
    if KnownName <> '' then RegWriteStringValue(HKLM, Listed, 'DisplayName', KnownName);
    if KnownVersion <> '' then RegWriteStringValue(HKLM, Listed, 'DisplayVersion', KnownVersion);
    Result := ' Снова работает прежняя версия.';
  except
    Log('Server: return: ' + GetExceptionMessage);
    Result := ' Прежняя версия НЕ запустилась: ' + GetExceptionMessage + ' Данные и копии остались в ' + Data;
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  Switched: Boolean;
begin
  if CurStep <> ssPostInstall then exit;
  try
    Settings;
    if Present then
    begin
      if Moving and not CanReturn then
        SuppressibleMsgBox('Прошлое обновление прервали, и прежней версии на диске не осталось. Если новая не запустится, вернуть прежнюю не получится.', mbInformation, MB_OK, IDOK);
      Pause;
      { Пока копировались файлы, она могла признать себя. }
      Recall;
      if Moving and CanReturn and (Holds('previous') <> Known) then Take('service', 'previous');
      Switched := Moving;
    end;
    Take('next', 'service');
    Service;
    Firewall;
    if Kept then WriteClosed(Data + '\service', 'update-failed.txt', '');
    if Moving then Request(DataBuild, '{#Build}', '');
    RequestAddress;
    Start;
    WaitForSite(Moving);
    Remember;
    Prune;
    if Moving then Approve;
  except
    Problem := GetExceptionMessage;
    Log('Server: ' + Problem);
    if Switched and CanReturn then Problem := Problem + Return;
    if Switched and not CanReturn then Problem := Problem + ' Прежней версии на диске нет, вернуть её нельзя. Запустите установщик ещё раз. Данные и копии остались в ' + Data;
    if not Switched then Problem := Problem + Resume;
    Entry.RichEditViewer.Text := 'Установка не завершена. ' + Problem;
    SuppressibleMsgBox('Установка не завершена. ' + Problem, mbError, MB_OK, IDOK);
  end;
end;

{ Тихая установка тоже должна сообщить о неудаче. }
function GetCustomSetupExitCode: Integer;
begin
  Result := 0;
  if Problem <> '' then Result := 20;
end;

{ Данные остаются в папке данных. }
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep <> usUninstall then exit;
  Run('WindowsPowerShell\v1.0\powershell.exe', '-NoProfile -Command "Stop-Service {#Service}"');
  Run('sc.exe', 'delete {#Service}');
  Run('netsh.exe', 'advfirewall firewall delete rule name="{#Service} Server"');
end;
