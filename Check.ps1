[CmdletBinding()]
param(
    [ValidateSet('Interactive', 'Scheduled')]
    [string]$Mode = 'Interactive',
    [switch]$Deep,
    [switch]$NoOpen,
    [string]$DataDir = (Join-Path $env:LOCALAPPDATA 'PCCheckLocal')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

Import-Module (Join-Path $PSScriptRoot 'src\PCHealth.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'src\PCHealth.Collect.psm1')

$mutexName = 'Local\SaveMyComputerHealthScanMutex'
$mutex = New-Object System.Threading.Mutex($false, $mutexName)
$locked = $false
try {
    $locked = $mutex.WaitOne($(if ($Mode -eq 'Scheduled') { 0 } else { 180000 }), $false)
    if (-not $locked) {
        if ($Mode -eq 'Interactive') { Write-Host '另一个体检正在运行，本次已跳过，请稍后查看报告。' }
        exit 0
    }
    $snap = Invoke-HealthScan -DataDir $DataDir -Mode $Mode -Deep:$Deep -ProjectRoot $PSScriptRoot
    $html = Join-Path $DataDir 'report.html'
    if ($Mode -eq 'Interactive') {
        $sysD = $snap.disks.logical | Where-Object { $_.drive -eq $env:SystemDrive } | Select-Object -First 1
        Write-Host ''
        Write-Host "============================================================" -ForegroundColor Cyan
        Write-Host " 体检完成：$($snap.diagnostics.score) / 100（$($snap.diagnostics.grade)）  用时 $($snap.durationSeconds) 秒" -ForegroundColor Green
        Write-Host " 可用内存：$([math]::Round($snap.hardware.memory.availableGB,2)) / $($snap.hardware.memory.totalGB) GB   系统盘剩余：$(if($sysD){$sysD.freeGB}else{'?'}) GB" -ForegroundColor White
        Write-Host " 建议关注：$($snap.diagnostics.recommendations.Count) 条   相比首次清单新增：$($snap.diff.counts.baselineNewTotal) 项" -ForegroundColor White
        Write-Host " 报告文件：$html"
        Write-Host "============================================================" -ForegroundColor Cyan
        Write-Host '提示：本脚本只做体检。清理、自启/服务/任务调整和系统设置请双击“维护中心.cmd”，逐项确认后执行。' -ForegroundColor Yellow
        if (-not $NoOpen -and (Test-Path -LiteralPath $html)) {
            Start-Process $html | Out-Null
        }
    }
} finally {
    if ($locked) { try { $mutex.ReleaseMutex() } catch { } }
    $mutex.Dispose()
}
