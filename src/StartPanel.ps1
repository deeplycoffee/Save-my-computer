[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$RestArgs = @()
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Resolve-Python.ps1')
$py = Resolve-PythonCommand
if (-not $py) {
    Write-Host ''
    Write-Host '未找到可用的 Python 3 解释器，维护中心可视化面板需要 Python 3.8 或更高版本（仅用标准库，无需 pip 安装任何包）。' -ForegroundColor Yellow
    Write-Host '请任选一种方式安装后重新双击本文件：' -ForegroundColor White
    Write-Host '  1. 官网下载安装：https://www.python.org/downloads/ （安装首屏务必勾选 Add python.exe to PATH）' -ForegroundColor Cyan
    Write-Host '  2. 或在终端运行：winget install -e --id Python.Python.3.12' -ForegroundColor Cyan
    Write-Host '提示：只做纯体检和看离线报告不需要 Python，直接双击 Check.cmd 即可。' -ForegroundColor Gray
    exit 1
}

$appPy = Join-Path (Split-Path -Parent $PSScriptRoot) 'server\app.py'
& $py.FilePath $appPy @RestArgs
exit $LASTEXITCODE
