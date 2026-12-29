$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$appPy = Join-Path $ProjectRoot 'server\app.py'
$python = Get-Command python.exe -ErrorAction SilentlyContinue
if ($python) {
    Start-Process -FilePath $python.Source -ArgumentList @("`"$appPy`"") -WorkingDirectory $ProjectRoot -Verb RunAs
} else {
    Start-Process -FilePath 'py.exe' -ArgumentList @('-3', "`"$appPy`"") -WorkingDirectory $ProjectRoot -Verb RunAs
}
