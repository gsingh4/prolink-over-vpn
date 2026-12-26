@echo off
rem Double-click on the Windows computer that runs rekordbox.
net session >nul 2>&1
if errorlevel 1 (
    powershell -NoProfile -Command "Start-Process -Verb RunAs -FilePath '%~f0'"
    exit /b
)
cd /d "%~dp0"
py -3 prolink_bridge.py rekordbox
pause
