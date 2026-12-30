@echo off
cd /d "%~dp0\.."
echo [1/2] Running PowerShell safety unit tests...
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Test-Core.ps1"
if errorlevel 1 (
    echo PowerShell tests failed.
    if not "%~1"=="--no-pause" pause
    exit /b 1
)
echo.
echo [2/2] Running Python HTTP security and lifecycle tests...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command ". '%~dp0..\src\Resolve-Python.ps1'; $c = Resolve-PythonCommand; if (-not $c) { Write-Host 'Python 3 was not found. Install Python 3.8+ from python.org (Add to PATH).'; exit 2 }; & $c.FilePath -m unittest discover -s tests -p 'test_*.py' -v; exit $LASTEXITCODE"
if errorlevel 1 (
    echo Python tests failed.
    if not "%~1"=="--no-pause" pause
    exit /b 1
)
echo.
echo All automated safety tests passed. Optional UI smoke test: node tests\ui-smoke.mjs
if not "%~1"=="--no-pause" pause
exit /b 0
