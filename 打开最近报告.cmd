@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0src\OpenLastReport.ps1"
if errorlevel 1 pause
