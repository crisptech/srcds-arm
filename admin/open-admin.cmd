@echo off
rem Double-click to open the srcds-arm admin panel. Add -Reset to change the saved server details.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0open-admin.ps1" %*
