@echo off
setlocal
powershell.exe -NoProfile -File "%~dp0watcher\watch_and_click.ps1" %*
if errorlevel 1 pause
