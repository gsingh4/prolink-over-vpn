@echo off
rem Start only on the Windows PC wired to the decks.
setlocal
if /i "%~1"=="--elevated" goto run
set "PROLINK_DECKS_SCRIPT=%~f0"
powershell.exe -NoProfile -Command "Start-Process -Verb RunAs -FilePath $env:PROLINK_DECKS_SCRIPT -ArgumentList '--elevated'"
exit /b
:run
cd /d "%~dp0"
py -3 -I prolink_bridge.py decks --setup
pause
