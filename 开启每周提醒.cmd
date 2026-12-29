@echo off
chcp 65001 >nul
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0src\Schedule.ps1" -Action install -DayOfWeek Sunday -Time 20:00 -PromptConfirm %*
pause
