$dir = Join-Path $env:LOCALAPPDATA 'PCCheckLocal'
$report = Join-Path $dir 'report.html'
if (-not (Test-Path -LiteralPath $report)) { $report = Join-Path $dir 'reports\latest.html' }
if (Test-Path -LiteralPath $report) {
    Start-Process $report | Out-Null
    exit 0
}
Write-Host '尚未生成 HTML 报告，请先双击 Check.cmd 运行一次体检。' -ForegroundColor Yellow
exit 1
