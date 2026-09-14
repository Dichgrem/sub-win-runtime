; dh-env setup - single-file local environment deployer (MongoDB + Redis).
; Build:  .\build-installer.ps1        (or ISCC.exe installer.iss)
;
; NOTE: keep this file UTF-8 **with BOM** (non-ASCII UI strings).

#define AppName "DH Env"
#ifndef BUILD_DATE
  #define BUILD_DATE GetDateTimeString('yyyy-mm-dd', '', '')
#endif

[Setup]
AppId={{C4F1B2A7-9E3D-4A85-B6C1-2D7E5A9F3B41}
AppName={#AppName}
AppVersion={#BUILD_DATE}
AppVerName={#AppName} {#BUILD_DATE}
AppPublisher=dh-env
DefaultDirName={autopf}\dh-env
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=admin
OutputDir=dist
OutputBaseFilename=dh-env-{#BUILD_DATE}
Compression=none
SolidCompression=no
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
SetupLogging=yes
SetupIconFile=assets\app.ico
; ---- 方案 A：本产品只是部署脚本，不注册卸载项、不生成卸载器 ----
; MongoDB / Redis 各自拥有自己的卸载入口（见 readme.txt 与 docs/guide.md）
Uninstallable=no
CreateUninstallRegKey=no

[Types]
Name: "typical"; Description: "全部安装（MongoDB + Redis + .NET 运行时）"
Name: "custom"; Description: "自定义安装"; Flags: iscustom

[Components]
Name: "mongo"; Description: "MongoDB 6.0.3（服务，默认端口 9998）"; Types: typical
Name: "redis"; Description: "Redis 7.4.8（服务，默认端口 6379）"; Types: typical
Name: "dotnet"; Description: ".NET 运行时 6 / 8 / 10（x64）"; Types: typical

[Files]
Source: "readme.txt"; DestDir: "{app}"; Flags: ignoreversion
Source: "deploy.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "assets\app.ico"; DestDir: "{app}"; Flags: ignoreversion
Source: "config\*"; DestDir: "{app}\config"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "payload\mongodb-*.msi"; DestDir: "{app}\payload"; Components: mongo; Flags: ignoreversion
Source: "payload\Redis-*.zip"; DestDir: "{app}\payload"; Components: redis; Flags: ignoreversion
Source: "payload\dotnet\*"; DestDir: "{app}\payload\dotnet"; Components: dotnet; Flags: ignoreversion recursesubdirs createallsubdirs skipifsourcedoesntexist

[Code]
function GetTickCount: Cardinal;
  external 'GetTickCount@kernel32.dll stdcall';

var
  PortPage: TInputQueryWizardPage;
  ProgressPage: TOutputProgressWizardPage;
  ProgressFile, ChildLog, ExitFile, WrapperCmd, PsExe: String;
  FailCount: Integer;
  T0: Cardinal;

procedure LogMark(const Msg: String);
begin
  Log(Format('TIMING: %s  (+%d ms)', [Msg, GetTickCount - T0]));
end;

function InitializeSetup(): Boolean;
begin
  T0 := GetTickCount;
  LogMark('InitializeSetup');
  Result := True;
end;

procedure InitializeWizard;
begin
  PortPage := CreateInputQueryPage(wpSelectComponents,
    '端口与数据目录',
    '设置 MongoDB / Redis 的服务端口与数据存放位置。',
    '默认值：MongoDB 9998，Redis 6379；数据目录 ' + ExpandConstant('{commonappdata}\dh-env'));
  PortPage.Add('MongoDB 端口：', False);
  PortPage.Add('Redis 端口：', False);
  PortPage.Add('数据目录：', False);
  PortPage.Values[0] := '9998';
  PortPage.Values[1] := '6379';
  PortPage.Values[2] := ExpandConstant('{commonappdata}\dh-env');
  LogMark('InitializeWizard (wizard ready)');
end;

function ParseProgress(out Cur: String; out Done: Integer; out Total: Integer): Boolean;
var
  Lines: TArrayOfString;
  I, P: Integer;
  S, Kind, Val: String;
begin
  Result := False;
  Cur := '';
  Done := 0;
  Total := 0;
  FailCount := 0;
  if not FileExists(ProgressFile) then Exit;
  if not LoadStringsFromFile(ProgressFile, Lines) then Exit;

  for I := 0 to GetArrayLength(Lines) - 1 do
  begin
    S := Trim(Lines[I]);
    P := Pos('|', S);
    if P = 0 then Continue;
    Kind := Copy(S, 1, P - 1);
    Val := Copy(S, P + 1, Length(S));
    if Kind = 'TOTAL' then Total := StrToIntDef(Val, 0)
    else if Kind = 'BEGIN' then Cur := Val
    else if Kind = 'DONE' then Done := Done + 1
    else if Kind = 'FAIL' then begin Done := Done + 1; FailCount := FailCount + 1; end
    else if Kind = 'FINISH' then Result := True;
  end;
end;

function SelectedOnlyArg: String;
begin
  Result := '';
  if WizardIsComponentSelected('mongo') then Result := 'mongo';
  if WizardIsComponentSelected('redis') then begin
    if Result <> '' then Result := Result + ',';
    Result := Result + 'redis';
  end;
  if WizardIsComponentSelected('dotnet') then begin
    if Result <> '' then Result := Result + ',';
    Result := Result + 'dotnet';
  end;
  if Result = '' then Result := 'mongo,redis';
end;

function ReadFileTail(const FileName: String; MaxLines: Integer): String;
var
  Lines: TArrayOfString;
  I, Start: Integer;
begin
  Result := '';
  if not FileExists(FileName) then Exit;
  if not LoadStringsFromFile(FileName, Lines) then Exit;
  Start := GetArrayLength(Lines) - MaxLines;
  if Start < 0 then Start := 0;
  for I := Start to GetArrayLength(Lines) - 1 do
    Result := Result + Lines[I] + #13#10;
end;

procedure WriteWrapper(const FileName, PsArgs: String);
var
  L: TArrayOfString;
begin
  SetArrayLength(L, 3);
  L[0] := '@echo off';
  L[1] := '"' + PsExe + '" ' + PsArgs + ' > "' + ChildLog + '" 2>&1';
  L[2] := 'echo %ERRORLEVEL% > "' + ExitFile + '"';
  SaveStringsToFile(FileName, L, False);
end;

procedure RunDeploy;
var
  PsArgs, Params, Cur: String;
  Code, Waited, LastDone, IdleTicks, Done, Total: Integer;
  Finished, ChildDead: Boolean;
begin
  ProgressFile := ExpandConstant('{tmp}\dh-env-progress.txt');
  ChildLog := ExpandConstant('{app}\deploy-child.log');
  ExitFile := ExpandConstant('{app}\deploy-exit.txt');
  WrapperCmd := ExpandConstant('{app}\deploy-run.cmd');
  DeleteFile(ExitFile);
  DeleteFile(ChildLog);

  ProgressPage := CreateOutputProgressPage('正在部署开发环境', '正在安装 MongoDB / Redis 服务，请勿关闭窗口。');
  ProgressPage.SetText('准备中...', '');
  ProgressPage.SetProgress(0, 1);
  ProgressPage.Show;
  try
    PsExe := ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe');
    PsArgs := '-NoProfile -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\deploy.ps1') + '"' +
              ' -Action install -UiMode dialog' +
              ' -Only ' + SelectedOnlyArg +       { 注意：不能加引号，否则 PowerShell 当成单个字符串 }
              ' -MongoPort ' + Trim(PortPage.Values[0]) +
              ' -RedisPort ' + Trim(PortPage.Values[1]) +
              ' -DataRoot "' + Trim(PortPage.Values[2]) + '"' +
              ' -ProgressFile "' + ProgressFile + '"';

    { 用 cmd 包装脚本执行，子进程 stdout/stderr 落盘、退出码落盘 —— 任何启动期错误都能被看到 }
    WriteWrapper(WrapperCmd, PsArgs);
    Log('RunDeploy wrapper: ' + WrapperCmd);
    Log('RunDeploy cmdline: "' + PsExe + '" ' + PsArgs);

    Params := '/c "' + WrapperCmd + '"';
    if not Exec(ExpandConstant('{cmd}'), Params, '', SW_HIDE, ewNoWait, Code) then
    begin
      MsgBox('无法启动部署脚本（cmd.exe）。请检查是否被安全软件拦截。', mbError, MB_OK);
      Exit;
    end;

    Waited := 0; LastDone := -1; IdleTicks := 0; ChildDead := False;
    repeat
      Sleep(300);
      Finished := ParseProgress(Cur, Done, Total);
      if Total > 0 then ProgressPage.SetProgress(Done, Total);
      if Cur <> '' then ProgressPage.SetText('正在部署：' + Cur, Format('已完成 %d / %d', [Done, Total]));
      if Done <> LastDone then begin LastDone := Done; IdleTicks := 0; end else IdleTicks := IdleTicks + 1;
      Waited := Waited + 300;
      if (Waited mod 10000) < 300 then
        Log(Format('RunDeploy heartbeat: waited=%dms step=%s done=%d/%d', [Waited, Cur, Done, Total]));
      { 子进程已退出却始终没有 FINISH => 启动期失败（参数/权限/脚本错误） }
      if (not Finished) and FileExists(ExitFile) then ChildDead := True;
    until Finished or ChildDead or (Waited > 7200000) or (IdleTicks > 600);

    if ChildDead and (not Finished) then
      MsgBox('部署脚本启动失败。'#13#10#13#10 +
             '退出码：' + Trim(ReadFileTail(ExitFile, 1)) + #13#10 +
             '错误输出：'#13#10 + ReadFileTail(ChildLog, 12) + #13#10 +
             '完整日志：' + ChildLog, mbError, MB_OK)
    else if not Finished then
      MsgBox('部署超时或被中断。'#13#10'完整日志：' + ChildLog, mbError, MB_OK);
  finally
    ProgressPage.Hide;
  end;

  if FailCount > 0 then
    MsgBox(Format('有 %d 个组件部署失败。'#13#10'详情见 deploy.log 与 deploy-child.log。', [FailCount]), mbError, MB_OK);
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  LogMark('CurStep=' + IntToStr(Ord(CurStep)));
  if CurStep = ssPostInstall then
  begin
    RunDeploy;
    { payload (约 500 MB) 只在部署时用得到，装完即删以释放空间 }
    DelTree(ExpandConstant('{app}\payload'), True, True, True);
  end;
end;
