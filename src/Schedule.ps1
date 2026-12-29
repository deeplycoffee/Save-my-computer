[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('install', 'remove', 'status')]
    [string]$Action,
    [string]$DayOfWeek = 'Sunday',
    [ValidatePattern('^([01]\d|2[0-3]):[0-5]\d$')]
    [string]$Time = '20:00',
    [switch]$PromptConfirm,
    [switch]$ConfirmExecute
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Import-Module (Join-Path $PSScriptRoot 'PCHealth.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'PCHealth.Actions.psm1')
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$DataDir = Join-Path $env:LOCALAPPDATA 'PCCheckLocal'
Initialize-Directory $DataDir

if ($Action -eq 'status') {
    Get-WeeklyReminderStatus $DataDir $ProjectRoot | Format-List
    exit 0
}

$opt = ConvertTo-ScheduleOptions ([pscustomobject]@{ dayOfWeek = $DayOfWeek; time = $Time })

if ($PromptConfirm -and -not $ConfirmExecute) {
    Write-Host ''
    if ($Action -eq 'install') {
        Write-Host '即将安装 / 更新以下 Windows 提醒计划任务（仅提醒，绝不自动体检）：' -ForegroundColor Cyan
        Write-Host '  任务名：SaveMyComputer-WeeklyReminder'
        Write-Host "  周期：每周 $($opt.dayOfWeek) $($opt.time) + 每次当前用户登录系统时检查"
        Write-Host '  规则：本周期未体检时提醒；若错过规定时间（如电脑关机），每次开机登录继续提醒；'
        Write-Host '        点击弹窗上的「本期不再提醒」或本期完成体检后，本期静默，下周自动恢复。'
        Write-Host '  权限：当前用户交互式登录、最低权限（RunLevel Limited），弹窗关闭后脚本立即退出'
    } else {
        Write-Host '即将卸载每周体检提醒计划任务 SaveMyComputer-WeeklyReminder（不影响手动体检，不影响其他任何计划任务）。' -ForegroundColor Cyan
    }
    $inputText = Read-Host '请输入“确认”两个字后回车继续（其他任意输入取消）'
    if ($inputText -cne '确认') {
        Write-Host '已取消，未修改任何系统设置。' -ForegroundColor Yellow
        exit 1
    }
}

if ($Action -eq 'install') {
    $msg = Install-WeeklyReminder $DataDir $ProjectRoot $opt
} else {
    $msg = Remove-WeeklyReminder $DataDir
}
Write-Host $msg -ForegroundColor Green
