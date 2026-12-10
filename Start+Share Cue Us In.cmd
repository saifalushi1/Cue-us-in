@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Start-Share-CueUsIn.ps1"
set "cueExit=%errorlevel%"
if "%cueExit%"=="1" pause
exit /b %cueExit%
