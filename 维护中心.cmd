@echo off
cd /d "%~dp0"
where python.exe >nul 2>nul
if %errorlevel%==0 (
    python.exe "%~dp0server\app.py"
) else (
    py.exe -3 "%~dp0server\app.py"
)
pause
