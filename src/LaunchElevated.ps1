$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'Resolve-Python.ps1')
$appPy = Join-Path $ProjectRoot 'server\app.py'
$py = Resolve-PythonCommand
if (-not $py) {
    Write-Host '未找到 Python 3 解释器，请先安装 Python（https://www.python.org/downloads/，勾选 Add python.exe to PATH）。' -ForegroundColor Yellow
    exit 1
}
try {
    Start-Process -FilePath $py.FilePath -ArgumentList @("`"$appPy`"", '--require-admin') -WorkingDirectory $ProjectRoot -Verb RunAs -ErrorAction Stop
} catch {
    Write-Host "已取消管理员提权或启动失败：$($_.Exception.Message)" -ForegroundColor Yellow
    exit 1
}
