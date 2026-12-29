@echo off
cd /d "%~dp0\.."
echo [1/2] Running PowerShell safety unit tests...
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Test-Core.ps1"
if %errorlevel% neq 0 (
    echo PowerShell tests failed.
    pause
    exit /b 1
)
echo.
echo [2/2] Running Python HTTP security and lifecycle tests...
python -m unittest discover -s "%~dp0" -p "test_*.py" -v
if %errorlevel% neq 0 (
    echo Python tests failed.
    pause
    exit /b 1
)
echo.
echo All tests passed.
pause
