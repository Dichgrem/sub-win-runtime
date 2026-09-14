@echo off
rem ============================================================
rem  dh-env - double-click launcher (self-elevating)
rem  Runs deploy.ps1 with the given arguments; defaults to
rem  "-Action check" so a plain double-click never changes anything.
rem ============================================================
setlocal
cd /d "%~dp0"

set ARGS=%*
if "%ARGS%"=="" set ARGS=-Action check

net session >nul 2>&1
if %errorlevel%==0 goto :run

echo Requesting administrator privileges...
powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "Start-Process -FilePath '%~dp0run-deploy.cmd' -ArgumentList '%ARGS%' -Verb RunAs"
exit /b

:run
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0deploy.ps1" %ARGS%
echo.
echo Finished. Log: deploy.log
pause
