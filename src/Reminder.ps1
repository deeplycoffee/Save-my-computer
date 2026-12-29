[CmdletBinding()]
param(
    [string]$DataDir = (Join-Path $env:LOCALAPPDATA 'PCCheckLocal'),
    [string]$ProjectRoot = '',
    [switch]$DryRun
)

if (-not $ProjectRoot) { $ProjectRoot = Split-Path -Parent $PSScriptRoot }
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Import-Module (Join-Path $PSScriptRoot 'PCHealth.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'PCHealth.Actions.psm1')

$cfgPath = Join-Path $DataDir 'reminder-config.json'
$cfg = Read-JsonFile -Path $cfgPath -Default $null
if (-not $cfg -or -not $cfg.enabled) {
    if ($DryRun) { [pscustomobject]@{ shouldRemind = $false; reason = '提醒未启用' } | ConvertTo-Json -Compress }
    exit 0
}

$statePath = Join-Path $DataDir 'reminder-state.json'
$st = Read-JsonFile -Path $statePath -Default ([pscustomobject]@{ cycleKey = ''; dismissed = $false; lastShownAt = '' })
$cycle = Get-ReminderCycleInfo ([string]$cfg.dayOfWeek) ([string]$cfg.time)

# 1) 本期已被用户手动体检覆盖？
$lastScan = $null
$latest = Read-JsonFile -Path (Join-Path $DataDir 'latest.json') -Default $null
if ($latest -and $latest.collectedAt) { try { $lastScan = [datetime]::Parse([string]$latest.collectedAt) } catch { } }

if ($st.cycleKey -eq $cycle.cycleKey -and [bool]$st.dismissed) {
    $reason = '本期已点击“本期不再提醒”'
    if ($DryRun) { [pscustomobject]@{ shouldRemind = $false; reason = $reason; cycleKey = $cycle.cycleKey } | ConvertTo-Json -Compress }
    exit 0
}
if ($lastScan -and $lastScan -ge $cycle.anchor) {
    $reason = '本周期内已经完成过一次体检'
    if ($DryRun) { [pscustomobject]@{ shouldRemind = $false; reason = $reason; cycleKey = $cycle.cycleKey } | ConvertTo-Json -Compress }
    exit 0
}

# 防止计划触发器与用户登录触发器在同一时刻先后触发导致连弹两次（10 分钟去重）
if ($st.lastShownAt) {
    try {
        if (((Get-Date) - [datetime]$st.lastShownAt).TotalMinutes -lt 10) {
            $reason = '刚刚已弹出过提醒（10 分钟去重窗口内）'
            if ($DryRun) { [pscustomobject]@{ shouldRemind = $false; reason = $reason; cycleKey = $cycle.cycleKey } | ConvertTo-Json -Compress }
            exit 0
        }
    } catch { }
}

if ($DryRun) {
    [pscustomobject]@{ shouldRemind = $true; reason = '本周期尚未体检也未选择不再提醒'; cycleKey = $cycle.cycleKey; anchor = $cycle.anchor.ToString('yyyy-MM-dd HH:mm'); nextCycle = $cycle.next.ToString('yyyy-MM-dd HH:mm') } | ConvertTo-Json -Compress
    exit 0
}

# 非驻留单实例互斥：同一时间只显示一个提醒窗口，用户点击按钮后脚本立即结束
$mutex = New-Object System.Threading.Mutex($false, 'Local\SaveMyComputerReminderMutex')
$hasLock = $false
try {
    $hasLock = $mutex.WaitOne(0, $false)
    if (-not $hasLock) { exit 0 }

    $st.lastShownAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Write-JsonFile -Path $statePath -Data $st -Depth 6

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $dayCn = @{ Sunday='星期日'; Monday='星期一'; Tuesday='星期二'; Wednesday='星期三'; Thursday='星期四'; Friday='星期五'; Saturday='星期六' }[[string]$cfg.dayOfWeek]
    $form = New-Object System.Windows.Forms.Form
    $form.Text = '每周电脑体检提醒 - Save My Computer'
    $form.Width = 600; $form.Height = 380
    $form.StartPosition = 'CenterScreen'
    $form.TopMost = $true
    $form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10)
    $form.BackColor = [System.Drawing.Color]::FromArgb(248, 250, 253)

    $title = New-Object System.Windows.Forms.Label
    $title.Text = '本周电脑体检时间到了'
    $title.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 16, [System.Drawing.FontStyle]::Bold)
    $title.Location = New-Object System.Drawing.Point(28, 22)
    $title.Size = New-Object System.Drawing.Size(520, 36)
    $form.Controls.Add($title)

    $missedText = ''
    if ((Get-Date).AddMinutes(-15) -gt $cycle.anchor) {
        $missedText = '（当前周期已到点；若之前关机错过，本次为开机补充提醒）'
    }
    $info = New-Object System.Windows.Forms.Label
    $lastScanText = if ($lastScan) { $lastScan.ToString('yyyy-MM-dd HH:mm') } else { '尚无记录' }
    $info.Text = "提醒计划：每$dayCn $($cfg.time) 提醒一次$missedText`r`n上次体检时间：$lastScanText`r`n`r`n建议花费约 1 分钟手动跑一次体检，查看内存压力、自启动和新增后台项。体检本身完全只读，清理和修改仍需你逐项确认。`r`n`r`n• 点击「稍后」后，若本周期仍未体检，下次开机登录还会再提醒你。`r`n• 点击「本期不再提醒」后，本周期内开机不再提醒，下周自动恢复。"
    $info.Location = New-Object System.Drawing.Point(28, 68)
    $info.Size = New-Object System.Drawing.Size(536, 196)
    $info.ForeColor = [System.Drawing.Color]::FromArgb(45, 55, 72)
    $form.Controls.Add($info)

    $script:choice = 'later'
    $btnCheck = New-Object System.Windows.Forms.Button
    $btnCheck.Text = '立即体检并打开报告'
    $btnCheck.Location = New-Object System.Drawing.Point(28, 282)
    $btnCheck.Size = New-Object System.Drawing.Size(180, 42)
    $btnCheck.BackColor = [System.Drawing.Color]::FromArgb(37, 99, 235)
    $btnCheck.ForeColor = [System.Drawing.Color]::White
    $btnCheck.FlatStyle = 'Flat'
    $btnCheck.Add_Click({ $script:choice = 'check'; $form.Close() })
    $form.Controls.Add($btnCheck)

    $btnSnooze = New-Object System.Windows.Forms.Button
    $btnSnooze.Text = '本期不再提醒'
    $btnSnooze.Location = New-Object System.Drawing.Point(220, 282)
    $btnSnooze.Size = New-Object System.Drawing.Size(156, 42)
    $btnSnooze.Add_Click({ $script:choice = 'snooze'; $form.Close() })
    $form.Controls.Add($btnSnooze)

    $btnLater = New-Object System.Windows.Forms.Button
    $btnLater.Text = '稍后（下次开机再提醒）'
    $btnLater.Location = New-Object System.Drawing.Point(388, 282)
    $btnLater.Size = New-Object System.Drawing.Size(176, 42)
    $btnLater.Add_Click({ $script:choice = 'later'; $form.Close() })
    $form.Controls.Add($btnLater)

    $form.CancelButton = $btnLater
    [void]$form.ShowDialog()
    $form.Dispose()

    if ($script:choice -eq 'snooze') {
        Write-JsonFile -Path $statePath -Data ([pscustomobject]@{ cycleKey=$cycle.cycleKey; dismissed=$true; lastShownAt=$st.lastShownAt; updatedAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }) -Depth 6
    } elseif ($script:choice -eq 'check') {
        $checkCmd = Join-Path $ProjectRoot 'Check.cmd'
        if (Test-Path -LiteralPath $checkCmd) {
            Start-Process -FilePath $checkCmd -WorkingDirectory $ProjectRoot | Out-Null
        }
    }
} finally {
    if ($hasLock) { try { $mutex.ReleaseMutex() } catch { } }
    $mutex.Dispose()
}
exit 0
