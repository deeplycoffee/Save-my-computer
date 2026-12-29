@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$p=Join-Path $env:LOCALAPPDATA 'PCCheckLocal\report.html'; if(Test-Path $p){Start-Process $p}else{Write-Host '尚未生成报告，请先运行 Check.cmd'}"
if not exist "%LOCALAPPDATA%\PCCheckLocal\report.html" pause
