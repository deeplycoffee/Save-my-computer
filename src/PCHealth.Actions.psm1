$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

Import-Module (Join-Path $PSScriptRoot 'PCHealth.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'PCHealth.Collect.psm1')

$script:WeeklyReminderTaskName = 'SaveMyComputer-WeeklyReminder'
$script:AllowedDays = @('Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday')
$script:OpenTools = @{
    taskmgr = @{ file = 'taskmgr.exe'; args = @(); title = '任务管理器' }
    startup = @{ msSettings = 'ms-settings:startupapps'; title = '启动应用设置' }
    storage = @{ msSettings = 'ms-settings:storagesense'; title = '存储感知设置' }
    windowsUpdate = @{ msSettings = 'ms-settings:windowsupdate'; title = 'Windows 更新' }
    security = @{ msSettings = 'windowsdefender:'; title = 'Windows 安全中心' }
    dfrgui = @{ file = 'dfrgui.exe'; args = @(); title = '磁盘优化（SSD TRIM / 碎片整理）' }
    services = @{ file = 'services.msc'; args = @(); title = '服务管理器' }
    devmgmt = @{ file = 'devmgmt.msc'; args = @(); title = '设备管理器' }
    visualFx = @{ file = 'SystemPropertiesPerformance.exe'; args = @(); title = '性能选项（视觉效果）' }
    envVars = @{ exe = 'rundll32.exe'; args = @('sysdm.cpl,EditEnvironmentVariables'); title = '环境变量编辑' }
    uninstall = @{ msSettings = 'ms-settings:appsfeatures'; title = '安装的应用' }
}

function Test-CurrentProcessAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Open-SafeSystemTool([string]$ToolName) {
    if (-not $script:OpenTools.ContainsKey($ToolName)) { throw "不允许打开的工具标识: $ToolName" }
    $t = $script:OpenTools[$ToolName]
    if ($t.msSettings) {
        Start-Process $t.msSettings | Out-Null
    } else {
        $exe = $t.file
        if (-not $exe) { $exe = $t.exe }
        $cmd = Get-Command $exe -ErrorAction SilentlyContinue
        if ($cmd) { $exe = $cmd.Source }
        elseif ($t.file -and (Test-Path (Join-Path $env:WINDIR "System32\$($t.file)"))) { $exe = Join-Path $env:WINDIR "System32\$($t.file)" }
        if ($exe -like '*.msc') {
            Start-Process (Join-Path $env:WINDIR 'System32\mmc.exe') -ArgumentList @($exe) | Out-Null
        } else {
            Start-Process $exe -ArgumentList $t.args -ErrorAction Stop | Out-Null
        }
    }
    return $t.title
}

function ConvertTo-ScheduleOptions($Options) {
    $day = 'Sunday'
    $time = '20:00'
    if ($Options -and $Options.dayOfWeek) { $day = ([string]$Options.dayOfWeek).Trim() }
    if ($Options -and $Options.time) { $time = ([string]$Options.time).Trim() }
    $canonDay = $script:AllowedDays | Where-Object { $_ -ieq $day } | Select-Object -First 1
    if (-not $canonDay) { throw "不支持的星期设置: $day" }
    if ($time -notmatch '^([01]\d|2[0-3]):[0-5]\d$') { throw "时间格式必须为 HH:mm（24小时制）: $time" }
    return [pscustomobject]@{ dayOfWeek = $canonDay; time = $time }
}

function Get-ReminderCycleInfo([string]$DayOfWeek, [string]$Time) {
    $opt = ConvertTo-ScheduleOptions ([pscustomobject]@{ dayOfWeek = $DayOfWeek; time = $Time })
    $dayEnum = [Enum]::Parse([DayOfWeek], $opt.dayOfWeek, $true)
    $now = Get-Date
    $diff = (([int]$now.DayOfWeek - [int]$dayEnum + 7) % 7)
    $parts = $opt.time.Split(':')
    $anchor = $now.Date.AddDays(-$diff).AddHours([int]$parts[0]).AddMinutes([int]$parts[1])
    if ($anchor -gt $now) { $anchor = $anchor.AddDays(-7) }
    return [pscustomobject]@{ cycleKey = $anchor.ToString('yyyy-MM-dd HH:mm'); anchor = $anchor; next = $anchor.AddDays(7); dayOfWeek = $opt.dayOfWeek; time = $opt.time }
}

function Set-ReminderSnooze([string]$DataDir) {
    $cfg = Read-JsonFile -Path (Join-Path $DataDir 'reminder-config.json') -Default ([pscustomobject]@{ dayOfWeek='Sunday'; time='20:00' })
    $cycle = Get-ReminderCycleInfo ([string]$cfg.dayOfWeek) ([string]$cfg.time)
    $st = Read-JsonFile -Path (Join-Path $DataDir 'reminder-state.json') -Default ([pscustomobject]@{ lastShownAt='' })
    $obj = [pscustomobject]@{ cycleKey=$cycle.cycleKey; dismissed=$true; lastShownAt=$st.lastShownAt; updatedAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
    Write-JsonFile -Path (Join-Path $DataDir 'reminder-state.json') -Data $obj -Depth 6
    return [pscustomobject]@{ cycleKey = $cycle.cycleKey; dismissed = $true; nextCycleStart = $cycle.next.ToString('yyyy-MM-dd HH:mm') }
}

function Get-WeeklyReminderStatus([string]$DataDir, [string]$ProjectRoot) {
    $task = Get-ScheduledTask -TaskName $script:WeeklyReminderTaskName -ErrorAction SilentlyContinue
    $info = $null
    if ($task) { try { $info = $task | Get-ScheduledTaskInfo -ErrorAction Stop } catch { } }
    $cfg = Read-JsonFile -Path (Join-Path $DataDir 'reminder-config.json') -Default $null
    $day = if ($cfg -and $cfg.dayOfWeek) { [string]$cfg.dayOfWeek } else { 'Sunday' }
    $time = if ($cfg -and $cfg.time) { [string]$cfg.time } else { '20:00' }
    if ($task -and $task.Triggers -and @($task.Triggers).Count -gt 0) {
        foreach ($tr in @($task.Triggers)) {
            if ($null -ne $tr.DaysOfWeek -and [string]$tr.DaysOfWeek -ne '') {
                $dowRaw = [string]$tr.DaysOfWeek
                $dowInt = 0
                if ([int]::TryParse($dowRaw, [ref]$dowInt)) {
                    $maskMap = [ordered]@{ Sunday=1; Monday=2; Tuesday=4; Wednesday=8; Thursday=16; Friday=32; Saturday=64 }
                    foreach ($k in $maskMap.Keys) { if (($dowInt -band $maskMap[$k]) -ne 0) { $day = $k; break } }
                } else {
                    $cand = ($dowRaw -split '[,\s]+' | Where-Object { $_ } | Select-Object -First 1)
                    $matched = $script:AllowedDays | Where-Object { $_ -ieq $cand } | Select-Object -First 1
                    if ($matched) { $day = $matched }
                }
                if ($tr.StartBoundary) { try { $time = ([datetime]::Parse([string]$tr.StartBoundary)).ToString('HH:mm') } catch { } }
            }
        }
    }
    $cycle = Get-ReminderCycleInfo $day $time
    $st = Read-JsonFile -Path (Join-Path $DataDir 'reminder-state.json') -Default $null
    $dismissed = ($st -and $st.cycleKey -eq $cycle.cycleKey -and [bool]$st.dismissed)
    $lastScan = $null
    $latest = Read-JsonFile -Path (Join-Path $DataDir 'latest.json') -Default $null
    if ($latest -and $latest.collectedAt) { try { $lastScan = [datetime]::Parse([string]$latest.collectedAt) } catch { } }
    $covered = ($lastScan -and $lastScan -ge $cycle.anchor)
    $nextRun = if ($dismissed -or $covered) { $cycle.next.ToString('yyyy-MM-dd HH:mm:ss') } else { '' }
    $trigTypes = @()
    if ($task -and $task.Triggers) { foreach ($tr in @($task.Triggers)) { $trigTypes += $tr.CimClass.CimClassName } }
    $enabledState = $true
    if ($cfg -and $cfg.PSObject.Properties['enabled']) { $enabledState = [bool]$cfg.enabled }

    return [pscustomobject]@{
        name = $script:WeeklyReminderTaskName
        mode = 'manual_reminder'
        exists = ($null -ne $task)
        enabled = $enabledState
        state = $(if ($task) { [string]$task.State } else { 'NotInstalled' })
        dayOfWeek = $day; time = $time
        nextRunTime = $(if ($info -and $info.NextRunTime -and $info.NextRunTime.Year -gt 2000) { $info.NextRunTime.ToString('yyyy-MM-dd HH:mm:ss') } else { '' })
        effectiveNextReminder = $nextRun
        lastRunTime = $(if ($info -and $info.LastRunTime -and $info.LastRunTime.Year -gt 2000) { $info.LastRunTime.ToString('yyyy-MM-dd HH:mm:ss') } else { '' })
        lastTaskResult = $(if ($info) { $info.LastTaskResult } else { $null })
        cycleKey = $cycle.cycleKey
        currentCycleStart = $cycle.anchor.ToString('yyyy-MM-dd HH:mm:ss')
        nextCycleStart = $cycle.next.ToString('yyyy-MM-dd HH:mm:ss')
        dismissedThisCycle = [bool]$dismissed
        coveredThisCycle = [bool]$covered
        hasLogonTrigger = [bool]($trigTypes -match 'Logon')
        triggers = $trigTypes
        nonResident = $true
        actionDescription = '弹窗提醒手动体检，不自动执行扫描或修改设置'
    }
}

function Install-WeeklyReminder([string]$DataDir, [string]$ProjectRoot, $Options) {
    $opt = ConvertTo-ScheduleOptions $Options
    $reminderScript = Join-Path $ProjectRoot 'src\Reminder.ps1'
    if (-not (Test-Path -LiteralPath $reminderScript)) { throw "找不到提醒脚本: $reminderScript" }
    $dayEnum = [Enum]::Parse([DayOfWeek], $opt.dayOfWeek, $true)
    $parts = $opt.time.Split(':')
    $at = (Get-Date).Date.AddHours([int]$parts[0]).AddMinutes([int]$parts[1])

    $weeklyTrig = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $dayEnum -At $at
    $curUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $logonTrig = New-ScheduledTaskTrigger -AtLogOn -User $curUser
    $psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $quoted = '"' + $reminderScript + '"'
    $argStr = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $quoted"
    $act = New-ScheduledTaskAction -Execute $psExe -Argument $argStr -WorkingDirectory $ProjectRoot
    $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $principal = New-ScheduledTaskPrincipal -UserId $curUser -LogonType Interactive -RunLevel Limited
    $desc = '每周提醒一次手动体检；若电脑错过时间未开机，则在每次登录时提醒，直到点击“本期不再提醒”或完成本期体检。仅提醒不自动体检，不常驻后台。'
    Register-ScheduledTask -TaskName $script:WeeklyReminderTaskName -Trigger @($weeklyTrig, $logonTrig) -Action $act -Settings $set -Principal $principal -Description $desc -Force | Out-Null

    Write-JsonFile -Path (Join-Path $DataDir 'reminder-config.json') -Data ([pscustomobject]@{ enabled=$true; dayOfWeek=$opt.dayOfWeek; time=$opt.time; updatedAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }) -Depth 4
    return "已安装每周体检提醒（每 $($opt.dayOfWeek) $($opt.time) + 每次开机登录检查）。本提醒只弹窗提醒，不会自动替你体检。"
}

function Remove-WeeklyReminder([string]$DataDir) {
    $task = Get-ScheduledTask -TaskName $script:WeeklyReminderTaskName -ErrorAction SilentlyContinue
    if ($task) { Unregister-ScheduledTask -TaskName $script:WeeklyReminderTaskName -Confirm:$false -ErrorAction Stop }
    Write-JsonFile -Path (Join-Path $DataDir 'reminder-config.json') -Data ([pscustomobject]@{ enabled=$false; updatedAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }) -Depth 4
    return '已关闭并卸载每周体检提醒任务（提醒开关已关闭，历史备份保留）。'
}

function Get-SettingsCatalog($Snapshot) {
    $items = New-Object System.Collections.ArrayList
    $ssPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy'
    $ss = $null
    if ($Snapshot -and $Snapshot.systemHealth) { $ss = $Snapshot.systemHealth.storageSense }
    $ssOk = ($ss -and $ss.isRecommendedConfig)
    $ssBlocked = ($ss -and $ss.policyBlocked)
    [void]$items.Add([pscustomobject]@{
        kind = 'setting.storage_sense'; id = 'storage_sense'; category = '自动清理与磁盘'
        title = '配置存储感知安全预设'
        summary = $(if ($ssOk) { '已符合推荐配置：每月运行、回收站 30 天、下载文件夹从不清理' } else { "开启存储感知并固定为：每月运行、清理临时文件、回收站 30 天、下载文件夹永不自动清理" })
        risk = 'low'; reversible = $true; requiresAdmin = $false; requiresReboot = $false
        recommended = (-not $ssOk -and -not $ssBlocked); enabled = (-not $ssBlocked)
        blockReason = $(if ($ssBlocked) { '组策略已锁定存储感知设置，请在组策略中调整' } else { '' })
        effectType = 'state'; expectedBytes = 0; options = @{}
        details = @('写入当前用户 StoragePolicy 键：01=1, 04=1, 2048=30, 08=1, 256=30, 32=0, 512=0', '绝不启用下载文件夹清理，避免误删安装包和资料', '修改前自动导出该注册表分支到备份目录')
    })

    $activeGuid = ''
    $activeName = '平衡'
    if ($Snapshot -and $Snapshot.hardware -and $Snapshot.hardware.power) {
        $activeGuid = [string]$Snapshot.hardware.power.activeSchemeGuid
        $activeName = [string]$Snapshot.hardware.power.activeSchemeName
    }
    $highGuid = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
    $balancedGuid = '381b4222-f694-41f0-9685-ff5bb260df2e'
    if ($activeGuid -and $activeGuid -ne $highGuid) {
        [void]$items.Add([pscustomobject]@{
            kind = 'setting.power'; id = 'power_high_performance'; category = '性能与电源'
            title = '切换电源计划为“高性能”（插电性能释放）'
            summary = "当前电源计划：$activeName。高性能计划可减少 CPU 降频倾向，但风扇噪音和发热可能增加。"
            risk = 'low'; reversible = $true; requiresAdmin = $false; requiresReboot = $false
            recommended = $false; enabled = $true; blockReason = ''
            effectType = 'state'; expectedBytes = 0; options = @{}
            details = @('powercfg /setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c（若系统无此方案则先恢复内置方案）', '笔记本建议插电使用并留意散热；可随时通过恢复功能切回原方案')
        })
    } else {
        [void]$items.Add([pscustomobject]@{
            kind = 'setting.power'; id = 'power_balanced'; category = '性能与电源'
            title = '切换电源计划为“平衡”（温控与续航优先）'
            summary = "当前电源计划：$activeName。切回平衡可降低日常发热和风扇噪音。"
            risk = 'low'; reversible = $true; requiresAdmin = $false; requiresReboot = $false
            recommended = $false; enabled = $true; blockReason = ''
            effectType = 'state'; expectedBytes = 0; options = @{}
            details = @('powercfg /setactive 381b4222-f694-41f0-9685-ff5bb260df2e')
        })
    }

    $power = if ($Snapshot -and $Snapshot.hardware) { $Snapshot.hardware.power } else { $null }
    $gdvrOn = $true
    $gmOn = $true
    $pfAuto = $true
    if ($power) { $gdvrOn = [bool]$power.gameDvrEnabled; $gmOn = [bool]$power.gameModeEnabled; $pfAuto = [bool]$power.pagefileAutoManaged }
    [void]$items.Add([pscustomobject]@{
        kind = 'setting.game_dvr'; id = $(if ($gdvrOn) { 'game_dvr_off' } else { 'game_dvr_on' }); category = '游戏与后台录制'
        title = $(if ($gdvrOn) { '关闭 Xbox Game Bar 后台录制（Game DVR）' } else { '恢复 Xbox Game Bar 后台录制（Game DVR）' })
        summary = $(if ($gdvrOn) { '后台录制钩子会增加部分游戏/图形程序开销；关闭后仍可按需截图，不影响游戏运行。' } else { 'Game DVR 当前已关闭，可选择恢复。' })
        risk = 'low'; reversible = $true; requiresAdmin = $false; requiresReboot = $false
        recommended = $gdvrOn; enabled = $true; blockReason = ''; effectType = 'state'; expectedBytes = 0; options = @{}
        details = @('修改 HKCU\System\GameConfigStore\GameDVR_Enabled 与 HKCU\...\GameDVR\AppCaptureEnabled', '写入前备份原 DWORD 值')
    })
    [void]$items.Add([pscustomobject]@{
        kind = 'setting.game_mode'; id = $(if ($gmOn) { 'game_mode_on' } else { 'game_mode_on' }); category = '游戏与后台录制'
        title = '开启 Windows 游戏模式（Game Mode）'
        summary = $(if ($gmOn) { '游戏模式当前已开启（重复执行无副作用）。' } else { '让 Windows 在游戏时优先分配 CPU/图形资源并减少后台干扰。' })
        risk = 'low'; reversible = $true; requiresAdmin = $false; requiresReboot = $false
        recommended = (-not $gmOn); enabled = $true; blockReason = ''; effectType = 'state'; expectedBytes = 0; options = @{}
        details = @('设置 HKCU\Software\Microsoft\GameBar\AutoGameModeEnabled = 1')
    })
    [void]$items.Add([pscustomobject]@{
        kind = 'setting.pagefile'; id = 'pagefile_auto'; category = '虚拟内存（稳定性关键）'
        title = '启用系统自动管理分页文件（Virtual Memory）'
        summary = $(if ($pfAuto) { '当前已启用系统自动管理分页文件。' } else { '当前分页文件未设为系统自动管理。内存只有 16GB 时，手动限制或禁用分页文件极易导致爆内存崩溃。' })
        risk = 'medium'; reversible = $true; requiresAdmin = $true; requiresReboot = $true
        recommended = (-not $pfAuto); enabled = (-not $pfAuto); blockReason = $(if ($pfAuto) { '已是系统自动管理状态' } else { '' })
        effectType = 'state'; expectedBytes = 0; options = @{}
        details = @('通过 Win32_ComputerSystem.AutomaticManagedPagefile = $true 恢复系统托管', '绝不关闭或禁用虚拟内存；修改后需重启生效', '需要管理员权限')
    })

    $isAdmin = Test-CurrentProcessAdmin
    [void]$items.Add([pscustomobject]@{
        kind = 'system.component_cleanup'; id = 'component_cleanup'; category = '系统深度维护（需管理员）'
        title = '清理已取代的 Windows 组件更新副本（DISM StartComponentCleanup）'
        summary = '使用微软官方 DISM 清理 WinSxS 中已被取代的旧组件版本；不会使用危险的 /ResetBase，当前已安装更新仍保留卸载能力。'
        risk = 'medium'; reversible = $false; requiresAdmin = $true; requiresReboot = $false
        recommended = $false; enabled = $isAdmin; blockReason = $(if ($isAdmin) { '' } else { '需要以管理员身份启动维护中心（双击“维护中心-管理员.cmd”）' })
        effectType = 'state'; expectedBytes = 0; options = @{}
        details = @('执行 Dism.exe /Online /Cleanup-Image /StartComponentCleanup', '可能耗时 5~20 分钟；清理过的被取代旧更新副本不可恢复', '切勿手动删除 C:\Windows\WinSxS 文件夹')
    })
    [void]$items.Add([pscustomobject]@{
        kind = 'system.sfc'; id = 'sfc_scan'; category = '系统深度维护（需管理员）'
        title = '系统文件完整性扫描与修复（sfc /scannow）'
        summary = '检查受保护的 Windows 系统文件并用本地组件存储中的正确版本修复损坏文件，适合怀疑系统异常或频繁报错时使用。'
        risk = 'medium'; reversible = $false; requiresAdmin = $true; requiresReboot = $false
        recommended = $false; enabled = $isAdmin; blockReason = $(if ($isAdmin) { '' } else { '需要以管理员身份启动维护中心' })
        effectType = 'state'; expectedBytes = 0; options = @{}
        details = @('执行 sfc.exe /scannow，可能耗时 10~20 分钟', '仅修复受保护的系统文件，不会卸载第三方软件', '若提示组件存储损坏，可随后运行 DISM RestoreHealth')
    })
    [void]$items.Add([pscustomobject]@{
        kind = 'system.dism_restore'; id = 'dism_restore'; category = '系统深度维护（需管理员）'
        title = '修复 Windows 组件存储（DISM RestoreHealth）'
        summary = '从 Windows Update 或本地来源修复组件存储损坏，常用于 sfc 无法修复的情况。'
        risk = 'medium'; reversible = $false; requiresAdmin = $true; requiresReboot = $false
        recommended = $false; enabled = $isAdmin; blockReason = $(if ($isAdmin) { '' } else { '需要以管理员身份启动维护中心' })
        effectType = 'state'; expectedBytes = 0; options = @{}
        details = @('执行 Dism.exe /Online /Cleanup-Image /RestoreHealth', '需要联网下载修复文件，耗时 10~30 分钟；请保持网络稳定并接通电源')
    })
    return @($items)
}

function Get-MaintenanceCatalog([string]$DataDir, [switch]$FreshCaches, [string[]]$Sections = $null) {
    $latest = Read-JsonFile -Path (Join-Path $DataDir 'latest.json') -Default $null
    $catalog = New-Object System.Collections.ArrayList
    $needStartup = ($null -eq $Sections -or ($Sections -contains 'startup'))
    $needService = ($null -eq $Sections -or ($Sections -contains 'service'))
    $needTask = ($null -eq $Sections -or ($Sections -contains 'task'))
    $needCleanup = ($null -eq $Sections -or ($Sections -contains 'cleanup'))
    $needSetting = ($null -eq $Sections -or ($Sections -contains 'setting') -or ($Sections -contains 'system'))

    if ($needStartup) {
    $st = if ($FreshCaches -or -not $latest -or -not $latest.startup) { Get-StartupData $DataDir } else { $latest.startup }
    foreach ($s in @($st.items)) {
        $saAdmin = ($null -ne $s.PSObject.Properties['requiresAdmin'] -and [bool]$s.requiresAdmin)
        $common = @{
            category = '开机自启动'; effectType = 'state'; expectedBytes = [int64]0
            risk = 'low'; reversible = $true; requiresReboot = $false
            targetId = $s.id
        }
        [void]$catalog.Add([pscustomobject]($common + @{
            kind = 'startup.disable'; id = $s.id; recommended = [bool]$s.recommendedDisable; requiresAdmin = $saAdmin
            title = "关闭自启动：$($s.name)"
            summary = $s.reason; enabled = [bool]$s.enabled; blockReason = $(if ($s.enabled) { '' } else { '当前已是禁用状态' })
            details = @("命令：$($s.command)", '通过 Windows 启动审批状态禁用（与任务管理器一致），不删除原命令；可在本页重新启用或恢复')
        }))
        $canEnable = (-not $s.enabled -and ([bool]$s.quarantined -or [bool]$s.approvedPath))
        [void]$catalog.Add([pscustomobject]($common + @{
            kind = 'startup.enable'; id = $s.id; recommended = $false; requiresAdmin = $saAdmin
            title = "恢复自启动：$($s.name)"; summary = '恢复该启动项为启用状态。'
            enabled = $canEnable; blockReason = $(if ($s.enabled) { '当前已是启用状态' } elseif (-not $canEnable) { '缺少启动审批位置，无法自动恢复（请在任务管理器启动应用中开启）' } else { '' })
            details = @("命令：$($s.command)")
        }))
    }

    }

    if ($needService) {
    $svc = if ($FreshCaches -or -not $latest -or -not $latest.services) { Get-ServiceData } else { $latest.services }
    foreach ($sv in @($svc.items)) {
        if ($sv.startMode -eq 'Auto') {
            [void]$catalog.Add([pscustomobject]@{
                kind = 'service.manual'; id = $sv.name; category = '第三方后台服务'
                title = "服务设为手动（不自动启动）：$($sv.displayName)"
                summary = $sv.reason; risk = 'medium'; reversible = $true; requiresAdmin = $true; requiresReboot = $false
                recommended = [bool]$sv.recommendedManual; enabled = [bool]$sv.safeToManual; blockReason = $(if ($sv.safeToManual) { '' } else { $sv.reason })
                effectType = 'state'; expectedBytes = 0; targetId = $sv.name
                details = @("服务名：$($sv.name)  当前：$($sv.startMode) / $($sv.state)", '仅将启动类型改为 Manual（手动），不在当前会话强行停止正在运行的服务，重启后不再自动拉起', '需要管理员权限；修改前自动记录原启动类型')
            })
        } elseif (($sv.startMode -eq 'Manual' -or $sv.startMode -eq 'Disabled') -and $sv.safeToManual) {
            [void]$catalog.Add([pscustomobject]@{
                kind = 'service.auto'; id = $sv.name; category = '第三方后台服务'
                title = "服务恢复自动启动：$($sv.displayName)"; summary = '将第三方服务启动类型恢复为 Automatic。'
                risk = 'low'; reversible = $true; requiresAdmin = $true; requiresReboot = $false
                recommended = $false; enabled = $true; blockReason = ''; effectType = 'state'; expectedBytes = 0; targetId = $sv.name
                details = @("服务名：$($sv.name)  当前：$($sv.startMode)")
            })
        }
    }

    }

    if ($needTask) {
    $tk = if ($FreshCaches -or -not $latest -or -not $latest.tasks) { Get-TaskData } else { $latest.tasks }
    foreach ($t in @($tk.items)) {
        if (-not $t.safeToDisable) { continue }
        $needAdmin = ([string]::IsNullOrWhiteSpace($t.userId) -or $t.userId -eq 'SYSTEM' -or $t.userId -eq 'S-1-5-18')
        $curUserOnly = ($t.userId -eq $env:USERNAME)
        $adminFlag = ($needAdmin -or (-not $curUserOnly -and $t.userId -match '^S-1-5-'))
        [void]$catalog.Add([pscustomobject]@{
            kind = 'task.disable'; id = $t.id; category = '后台计划任务'
            title = "禁用计划任务：$($t.fullName)"; summary = $t.reason
            risk = 'low'; reversible = $true; requiresAdmin = $adminFlag; requiresReboot = $false
            recommended = [bool]$t.recommendedDisable; enabled = [bool]$t.enabled; blockReason = $(if ($t.enabled) { '' } else { '当前已是禁用状态' })
            effectType = 'state'; expectedBytes = 0; targetId = $t.id
            details = @("执行程序：$($t.execute) $($t.arguments)", "触发器：$($t.triggers)", '禁用前自动导出完整任务 XML 备份，可一键恢复')
        })
        [void]$catalog.Add([pscustomobject]@{
            kind = 'task.enable'; id = $t.id; category = '后台计划任务'
            title = "启用计划任务：$($t.fullName)"; summary = '重新启用已禁用的后台计划任务。'
            risk = 'low'; reversible = $true; requiresAdmin = $adminFlag; requiresReboot = $false
            recommended = $false; enabled = (-not $t.enabled); blockReason = $(if (-not $t.enabled) { '' } else { '当前已是启用状态' })
            effectType = 'state'; expectedBytes = 0; targetId = $t.id
            details = @("执行程序：$($t.execute) $($t.arguments)")
        })
    }

    }

    if ($needCleanup) {
    # 体积取快照避免 12 秒目录遍历，但浏览器占用/手动项等「受阻状态」用毫秒级实时定义刷新，避免预览过期状态
    $defsNow = @{}
    foreach ($d in @(Get-CacheDefinitions)) { $defsNow[$d.id] = $d }
    $snapSizes = @{}
    if ($latest -and $latest.storage -and $latest.storage.caches) {
        foreach ($sc in @($latest.storage.caches)) { $snapSizes[$sc.id] = $sc }
    }
    foreach ($cid in @($defsNow.Keys)) {
        $c = $defsNow[$cid]
        if (-not $c.cleanable) { continue }
        $expBytes = $(if ($snapSizes.ContainsKey($cid)) { [int64]$snapSizes[$cid].reclaimableBytes } else { [int64]0 })
        $dispPaths = $(if ($c.method -eq 'recyclebin') { @('Shell:RecycleBinFolder') } else { @($c.paths) })
        [void]$catalog.Add([pscustomobject]@{
            kind = 'cleanup'; id = $c.id; category = "缓存清理 · $($c.group)"
            title = "清理：$($c.name)"; summary = $c.description
            risk = $(if ($c.safety -eq 'caution') { 'medium' } else { 'low' }); reversible = $false
            requiresAdmin = $false; requiresReboot = $false; recommended = $false
            enabled = (-not $c.blocked); blockReason = $c.blockReason
            effectType = 'disk'; expectedBytes = $expBytes; targetId = $c.id
            details = @($dispPaths) + @("预计可释放（参考上次体检体积，实际以清理结果为准）：约 $([math]::Round($expBytes/1MB,1)) MB", "影响说明：$($c.impactNote)")
        })
    }
    }

    if ($latest -and $latest.storage -and $latest.storage.staleNodeModules) {
        foreach ($n in @($latest.storage.staleNodeModules)) {
            [void]$catalog.Add([pscustomobject]@{
                kind = 'nodemodules'; id = $n.id; category = '废弃项目依赖目录（node_modules）'
                title = "清理闲置 node_modules：$($n.projectName)"; summary = "已超过 $([int]$latest.storage.staleNodeModulesDays) 天未修改的依赖目录；可用 npm ci / npm install 按 lockfile 恢复。"
                risk = 'medium'; reversible = $false; requiresAdmin = $false; requiresReboot = $false
                recommended = $false; enabled = [bool]$n.safe; blockReason = $n.blockReason
                effectType = 'disk'; expectedBytes = [int64]$n.sizeBytes; targetId = $n.path
                details = @("完整路径：$($n.path)", "最后修改：$($n.lastWriteTime)（$($n.daysSinceWrite) 天前）", '不会删除 package.json 或 package-lock.json；执行前会二次校验符号链接与目录结构')
            })
        }
    }

    if ($latest -and $latest.software -and $latest.software.bloatAppx) {
        foreach ($b in @($latest.software.bloatAppx)) {
            [void]$catalog.Add([pscustomobject]@{
                kind = 'appx.remove'; id = $b.id; category = '预装消费者应用（AppX）'
                title = "卸载当前用户预装应用：$($b.name)"; summary = '仅移除当前 Windows 用户的该预装 UWP 应用，不动系统核心组件；需要时可从 Microsoft Store 重新安装。'
                risk = 'medium'; reversible = $false; requiresAdmin = $false; requiresReboot = $false
                recommended = $false; enabled = $true; blockReason = ''; effectType = 'state'; expectedBytes = 0; targetId = $b.id
                details = @("包全名：$($b.id)", '只使用 Remove-AppxPackage（当前用户），不使用 -AllUsers 或删除预配包，降低影响其他账户的风险')
            })
        }
    }

    if ($latest -and $latest.performance -and $latest.performance.closableApps) {
        foreach ($p in @($latest.performance.closableApps)) {
            [void]$catalog.Add([pscustomobject]@{
                kind = 'process.close'; id = [string]$p.id; category = '卡顿急救（正常关闭窗口进程）'
                title = "正常关闭窗口：$($p.processName) (PID $($p.pid))"; summary = "当前工作集约 $([math]::Round($p.workingSetMB)) MB。仅调用 CloseMainWindow() 发送正常关闭请求，绝不强杀进程。"
                risk = 'medium'; reversible = $false; requiresAdmin = $false; requiresReboot = $false
                processName = [string]$p.processName
                recommended = $false; enabled = $true; blockReason = ''; effectType = 'memory'; expectedBytes = ([int64]$p.workingSetMB * 1MB); targetId = [string]$p.pid
                details = @("窗口标题：$($p.windowTitle)", '重要：请务必先确认该软件内的工作已保存；若软件弹出保存确认框，请在对应软件窗口中处理')
            })
        }
    }

    if ($needSetting) {
        foreach ($si in @(Get-SettingsCatalog $latest)) {
            $si | Add-Member -NotePropertyName targetId -NotePropertyValue $si.id
            [void]$catalog.Add($si)
        }
    }

    $ws = Get-WeeklyReminderStatus $DataDir (Split-Path -Parent $PSScriptRoot)
    [void]$catalog.Add([pscustomobject]@{
        kind = 'schedule.install'; id = 'weekly_task'; category = '每周体检提醒（手动执行）'
        title = '开启 / 更新每周手动体检提醒'; summary = '注册纯提醒计划任务：每周一次定时提醒 + 每次登录检查提醒；绝不自动替你体检，也绝不常驻后台。'
        risk = 'low'; reversible = $true; requiresAdmin = $false; requiresReboot = $false
        recommended = (-not $ws.exists); enabled = $true; blockReason = ''; effectType = 'state'; expectedBytes = 0; targetId = 'weekly_task'
        details = @("任务名：$($script:WeeklyReminderTaskName)", '两个触发器：每周指定时间 + 当前用户每次登录系统', '未体检也未点击“本期不再提醒”时，每次登录提醒；点击后本周期静默，下一周自动恢复', '以当前用户交互式登录令牌运行，只弹提醒窗口，关闭弹窗脚本即退出')
    })
    [void]$catalog.Add([pscustomobject]@{
        kind = 'schedule.remove'; id = 'weekly_task'; category = '每周体检提醒（手动执行）'
        title = '关闭并卸载每周体检提醒'; summary = '仅移除本工具的提醒计划任务，不影响其他任何计划任务，也不会影响你手动运行体检。'
        risk = 'low'; reversible = $true; requiresAdmin = $false; requiresReboot = $false
        recommended = $false; enabled = $ws.exists; blockReason = $(if ($ws.exists) { '' } else { '提醒任务当前未安装' }); effectType = 'state'; expectedBytes = 0; targetId = 'weekly_task'
        details = @("任务名：$($script:WeeklyReminderTaskName)", '卸载前导出任务 XML 到备份目录，可通过“恢复备份”还原')
    })

    return @($catalog)
}

function New-RegistryBackupRecord([string]$Path, [string]$Name) {
    $exists = Test-RegistryValueExists $Path $Name
    if (-not $exists) { return [pscustomobject]@{ path=$Path; name=$Name; type='DWord'; existed=$false; value=$null } }
    $key = Get-Item -LiteralPath $Path -ErrorAction Stop
    $kind = $key.GetValueKind($Name)
    $val = $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    if ($kind -eq [Microsoft.Win32.RegistryValueKind]::Binary) { $val = [Convert]::ToBase64String([byte[]]$val) }
    elseif ($kind -eq [Microsoft.Win32.RegistryValueKind]::DWord) { $val = [int]$val }
    return [pscustomobject]@{ path=$Path; name=$Name; type=([string]$kind); existed=$true; value=$val }
}

function Restore-RegistryRecords($Values) {
    foreach ($v in @($Values)) {
        if ($v.existed) {
            if (-not (Test-Path $v.path)) { New-Item -Path $v.path -Force | Out-Null }
            $val = $v.value
            $ptype = $v.type
            if ($ptype -eq 'Binary') { $val = [Convert]::FromBase64String([string]$v.value) }
            elseif ($ptype -eq 'DWord') { $val = [int]$v.value }
            New-ItemProperty -LiteralPath $v.path -Name $v.name -PropertyType $ptype -Value $val -Force | Out-Null
        } else {
            if (Test-RegistryValueExists $v.path $v.name) { Remove-ItemProperty -LiteralPath $v.path -Name $v.name -Force }
        }
    }
}

function Get-ProjectMaintenanceSettings([string]$DataDir) {
    $s = Read-JsonFile -Path (Join-Path $DataDir 'settings.json') -Default $null
    $roots = @(Get-DefaultProjectRoots)
    $days = 90
    if ($s) {
        if ($null -ne $s.PSObject.Properties['projectRoots'] -and $null -ne $s.projectRoots) { $roots = @($s.projectRoots | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
        if ($s.staleNodeModulesDays) { $days = [int]$s.staleNodeModulesDays }
    }
    return [pscustomobject]@{ projectRoots = $roots; staleNodeModulesDays = $days }
}

function Invoke-NativeCacheClean($CacheDef) {
    $exeName = [string]$CacheDef.exe
    $args = @($CacheDef.nativeArgs)
    if ([string]::IsNullOrWhiteSpace($exeName)) { return [pscustomobject]@{ ok=$false; message='缓存定义缺少 exe 字段'; freed=0 } }
    $cmd = Get-Command $exeName -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike '*\Microsoft\WindowsApps\*' } | Select-Object -First 1
    if (-not $cmd -and $exeName -eq 'npm.cmd') { $cmd = Get-Command 'npm.exe' -ErrorAction SilentlyContinue | Select-Object -First 1 }
    if (-not $cmd -and $exeName -eq 'pnpm.cmd') { $cmd = Get-Command 'pnpm.exe' -ErrorAction SilentlyContinue | Select-Object -First 1 }
    if (-not $cmd -and $exeName -eq 'yarn.cmd') { $cmd = Get-Command 'yarn.exe' -ErrorAction SilentlyContinue | Select-Object -First 1 }
    if (-not $cmd -and $exeName -eq 'python.exe') {
        # 优先使用 Python 启动器，避免点到 Microsoft Store 的 WindowsApps 占位桩
        $py = Get-Command 'py.exe' -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike '*\Microsoft\WindowsApps\*' } | Select-Object -First 1
        if ($py) { $cmd = $py; $args = @('-3') + $args }
    }
    if (-not $cmd) { return [pscustomobject]@{ ok=$false; message="未找到命令 $exeName（请在已安装该工具的终端环境下运行维护中心）"; freed=0 } }
    $before = [int64]0
    foreach ($p in @($CacheDef.paths)) { if ($p -like 'Shell:*') { continue }; $u = Get-FolderUsage -Path $p -BudgetMs 1500; $before += $u.SizeBytes }
    $r = Invoke-NativeProcess -FilePath $cmd.Source -Arguments $args -TimeoutMs 240000
    $after = [int64]0
    foreach ($p in @($CacheDef.paths)) { if ($p -like 'Shell:*') { continue }; $u = Get-FolderUsage -Path $p -BudgetMs 1500; $after += $u.SizeBytes }
    $freed = [math]::Max([int64]0, $before - $after)
    $out = (($r.StdOut + "`n" + $r.StdErr).Trim())
    if ($out.Length -gt 400) { $out = $out.Substring(0, 400) }
    if ($r.ExitCode -eq 0) {
        return [pscustomobject]@{ ok=$true; message="官方命令清理完成：$($cmd.Name) $($args -join ' ')  $(if($freed -gt 0){'(约释放 ' + [math]::Round($freed/1MB,1) + ' MB)'})"; freed=$freed }
    }
    return [pscustomobject]@{ ok=$false; message="命令退出码 $($r.ExitCode)：$out"; freed=$freed }
}

function Invoke-SettingItem($Item, [string]$DataDir, [string]$BundleDir, [string]$ProjectRoot) {
    $id = [string]$Item.id
    $ssPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy'
    switch ($id) {
        'storage_sense' {
            $names = @('01', '04', '2048', '08', '256', '32', '512')
            $recs = @($names | ForEach-Object { New-RegistryBackupRecord $ssPath $_ })
            try { Backup-RegistryKey $ssPath (Join-Path $BundleDir 'storage-sense.reg') | Out-Null } catch { }
            Set-RegistryDwordValue $ssPath '01' 1
            Set-RegistryDwordValue $ssPath '04' 1
            Set-RegistryDwordValue $ssPath '2048' 30
            Set-RegistryDwordValue $ssPath '08' 1
            Set-RegistryDwordValue $ssPath '256' 30
            Set-RegistryDwordValue $ssPath '32' 0
            Set-RegistryDwordValue $ssPath '512' 0
            return [pscustomobject]@{ status='success'; message='已启用存储感知并设为：每月运行、回收站 30 天、下载文件夹从不清理。'; freedBytes=[int64]0; undoData=@{ type='registry_values'; values=$recs } }
        }
        'power_high_performance' {
            $prevOut = & powercfg.exe /getactivescheme 2>&1 | Out-String
            $prevGuid = ''
            if ($prevOut -match '([0-9a-fA-F-]{36})') { $prevGuid = $Matches[1] }
            & powercfg.exe /setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) {
                # 部分精简/定制系统内置高性能方案不存在：复制内置方案会得到一个新 GUID，必须解析新 GUID 再激活
                $dupOut = (& powercfg.exe /duplicatescheme 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c 2>&1 | Out-String)
                $newGuid = ''
                if ($dupOut -match '([0-9a-fA-F-]{36})') { $newGuid = $Matches[1] }
                if ($newGuid) { & powercfg.exe /setactive $newGuid 2>&1 | Out-Null }
            }
            if ($LASTEXITCODE -ne 0) { throw 'powercfg 切换电源计划失败' }
            return [pscustomobject]@{ status='success'; message='已切换为“高性能”电源计划（原方案 GUID 已备份）。'; freedBytes=[int64]0; undoData=@{ type='power_scheme'; guid=$prevGuid } }
        }
        'power_balanced' {
            $prevOut = & powercfg.exe /getactivescheme 2>&1 | Out-String
            $prevGuid = ''
            if ($prevOut -match '([0-9a-fA-F-]{36})') { $prevGuid = $Matches[1] }
            & powercfg.exe /setactive 381b4222-f694-41f0-9685-ff5bb260df2e 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'powercfg 切换电源计划失败' }
            return [pscustomobject]@{ status='success'; message='已切换为“平衡”电源计划。'; freedBytes=[int64]0; undoData=@{ type='power_scheme'; guid=$prevGuid } }
        }
        'game_dvr_off' {
            $p1 = 'HKCU:\System\GameConfigStore'
            $p2 = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR'
            $recs = @((New-RegistryBackupRecord $p1 'GameDVR_Enabled'), (New-RegistryBackupRecord $p2 'AppCaptureEnabled'))
            try { Backup-RegistryKey $p1 (Join-Path $BundleDir 'gameconfigstore.reg') | Out-Null } catch { }
            Set-RegistryDwordValue $p1 'GameDVR_Enabled' 0
            Set-RegistryDwordValue $p2 'AppCaptureEnabled' 0
            return [pscustomobject]@{ status='success'; message='已关闭 Game DVR 后台录制（未强制结束 Game Bar 当前会话，重启或注销后彻底生效）。'; freedBytes=[int64]0; undoData=@{ type='registry_values'; values=$recs } }
        }
        'game_dvr_on' {
            $p1 = 'HKCU:\System\GameConfigStore'
            $p2 = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR'
            $recs = @((New-RegistryBackupRecord $p1 'GameDVR_Enabled'), (New-RegistryBackupRecord $p2 'AppCaptureEnabled'))
            Set-RegistryDwordValue $p1 'GameDVR_Enabled' 1
            Set-RegistryDwordValue $p2 'AppCaptureEnabled' 1
            return [pscustomobject]@{ status='success'; message='已恢复 Game DVR 后台录制设置。'; freedBytes=[int64]0; undoData=@{ type='registry_values'; values=$recs } }
        }
        'game_mode_on' {
            $p = 'HKCU:\Software\Microsoft\GameBar'
            $recs = @((New-RegistryBackupRecord $p 'AutoGameModeEnabled'))
            Set-RegistryDwordValue $p 'AutoGameModeEnabled' 1
            return [pscustomobject]@{ status='success'; message='已开启 Windows 游戏模式。'; freedBytes=[int64]0; undoData=@{ type='registry_values'; values=$recs } }
        }
        'pagefile_auto' {
            if (-not (Test-CurrentProcessAdmin)) { throw '需要管理员权限才能修改分页文件设置' }
            $cs = Get-CimInstance Win32_ComputerSystem
            $prev = [bool]$cs.AutomaticManagedPagefile
            Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = $true } -ErrorAction Stop
            return [pscustomobject]@{ status='success'; message='已启用系统自动管理分页文件，重启电脑后完全生效。'; freedBytes=[int64]0; undoData=@{ type='pagefile_auto'; value=$prev } }
        }
    }
    throw "未知设置项: $id"
}

function Invoke-OneActionItem($Item, [hashtable]$Ctx, [string]$DataDir, [string]$BundleDir, [string]$ProjectRoot) {
    $kind = [string]$Item.kind
    switch ($kind) {
        'cleanup' {
            $fresh = $Ctx.caches[[string]$Item.id]
            if (-not $fresh) { return [pscustomobject]@{ status='skipped'; message='缓存定义已失效'; freedBytes=[int64]0; undoData=$null } }
            if ($fresh.blocked) { return [pscustomobject]@{ status='skipped'; message=$fresh.blockReason; freedBytes=[int64]0; undoData=$null } }
            if ($fresh.method -eq 'recyclebin') {
                # 必须加 -Force：Clear-RecycleBin 默认 ConfirmImpact=High，在无窗口子进程中会因确认提示挂起或抛异常
                Clear-RecycleBin -Force -ErrorAction Stop
                return [pscustomobject]@{ status='success'; message='回收站已清空（不可恢复，执行前已确认）。'; freedBytes=[int64]$fresh.reclaimableBytes; undoData=$null }
            }
            if ($fresh.method -eq 'native') {
                $r = Invoke-NativeCacheClean $fresh
                if ($r.ok) { return [pscustomobject]@{ status='success'; message=$r.message; freedBytes=[int64]$r.freed; undoData=$null } }
                return [pscustomobject]@{ status='failed'; message=$r.message; freedBytes=[int64]$r.freed; undoData=$null }
            }
            $allowedParents = @($env:LOCALAPPDATA, $env:APPDATA, $env:WINDIR, $env:ProgramData)
            $totalFreed = [int64]0; $totalFiles = 0; $totalSkipped = 0; $samples = @()
            foreach ($p in @($fresh.paths)) {
                # 再次比对 fresh.paths 确保目标严格来自当前固定定义
                if (@($fresh.paths) -notcontains $p) { continue }
                $r = Clear-SafeCacheContents -TargetPath $p -AllowedExactTargets @($fresh.paths) -AllowedParentRoots $allowedParents -MinAgeHours ([int]$fresh.minAgeHours) -TimeBudgetMs 90000
                $totalFreed += $r.FreedBytes; $totalFiles += $r.DeletedFiles; $totalSkipped += $r.SkippedFiles
                $samples += @($r.ErrorSamples)
            }
            $msg = "已删除 $totalFiles 个临时/缓存文件，跳过 $totalSkipped 个（新文件、锁定或无权限）"
            if ($samples.Count -gt 0) { $msg += '；示例：' + ($samples[0]) }
            return [pscustomobject]@{ status='success'; message=$msg; freedBytes=$totalFreed; undoData=$null }
        }
        'nodemodules' {
            $cfg = Get-ProjectMaintenanceSettings $DataDir
            $full = [string]$Item.targetId
            $safety = Get-StaleNodeModuleSafety $full $cfg.projectRoots $cfg.staleNodeModulesDays
            if (-not $safety.Safe) { return [pscustomobject]@{ status='skipped'; message=("安全检查未通过：" + $safety.Reason); freedBytes=[int64]0; undoData=$null } }
            $r = Clear-SafeCacheContents -TargetPath $full -AllowedExactTargets @($full) -AllowedParentRoots $cfg.projectRoots -MinAgeHours 0 -TimeBudgetMs 120000
            try { if (Test-Path -LiteralPath $full) { [System.IO.Directory]::Delete($full, $false) } } catch { }
            $restoredBy = if (Test-Path -LiteralPath (Join-Path $safety.ProjectDir 'package-lock.json')) { 'npm ci' } else { 'npm install' }
            $stillThere = Test-Path -LiteralPath $full
            return [pscustomobject]@{ status='success'; message="已清理闲置依赖目录，释放约 $([math]::Round($r.FreedBytes/1MB,1)) MB。$(if($stillThere){'少量被占用文件保留在原目录。'}) 恢复依赖请在项目目录运行 $restoredBy。"; freedBytes=[int64]$r.FreedBytes; undoData=$null }
        }
        'startup.disable' {
            $fresh = $Ctx.startup[[string]$Item.id]
            if (-not $fresh) { return [pscustomobject]@{ status='skipped'; message='启动项已不存在'; freedBytes=[int64]0; undoData=$null } }
            if (-not $fresh.enabled) { return [pscustomobject]@{ status='skipped'; message='当前已是禁用状态'; freedBytes=[int64]0; undoData=$null } }
            if ($fresh.isFolderItem) {
                $src = [string]$fresh.command
                if (-not (Test-Path -LiteralPath $src)) { return [pscustomobject]@{ status='skipped'; message='启动文件夹快捷方式不存在'; freedBytes=[int64]0; undoData=$null } }
                $qdir = Join-Path $DataDir 'startup-quarantine'
                Initialize-Directory $qdir
                $dest = Join-Path $qdir ("{0}-{1}" -f $fresh.id, (Split-Path -Leaf $src))
                Move-Item -LiteralPath $src -Destination $dest -Force -ErrorAction Stop
                $list = @(Get-QuarantinedStartupRecords $DataDir | Where-Object { $_.id -ne $fresh.id })
                $list += [pscustomobject]@{ id=$fresh.id; name=$fresh.name; originalPath=$src; quarantineFile=$dest; disabledAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
                Save-QuarantinedStartupRecords $DataDir $list
                return [pscustomobject]@{ status='success'; message='已移入维护中心隔离区（未删除快捷方式），可随时恢复。'; freedBytes=[int64]0; undoData=@{ type='startup_quarantine'; id=$fresh.id; quarantineFile=$dest; originalPath=$src } }
            }
            $apprPath = if ($fresh.approvedPath) { [string]$fresh.approvedPath } else { '' }
            $valName = [string]$fresh.valueName
            if (-not $apprPath -and $fresh.registryPath -match '(?i)^(.*)\\CurrentVersion\\Run(32)?$') {
                $apprPath = $Matches[1] + '\CurrentVersion\Explorer\StartupApproved\Run'
            }
            if ($apprPath -notmatch '(?i)\\StartupApproved\\Run(32)?$') {
                return [pscustomobject]@{ status='skipped'; message='无法确定该项的启动审批注册表位置，为避免误写 Run 键已跳过'; freedBytes=[int64]0; undoData=$null }
            }
            $rec = New-RegistryBackupRecord $apprPath $valName
            $bytes = New-Object byte[] 12
            if ($rec.existed -and $rec.value) { $old = [Convert]::FromBase64String([string]$rec.value); for ($i=0; $i -lt [math]::Min($old.Length,12); $i++) { $bytes[$i] = $old[$i] } }
            $bytes[0] = 3
            $ft = [BitConverter]::GetBytes([datetime]::UtcNow.ToFileTime())
            [Array]::Copy($ft, 0, $bytes, 4, 8)
            if (-not (Test-Path $apprPath)) { New-Item -Path $apprPath -Force | Out-Null }
            New-ItemProperty -LiteralPath $apprPath -Name $valName -PropertyType Binary -Value $bytes -Force | Out-Null
            return [pscustomobject]@{ status='success'; message='已写入 Windows 启动禁用状态（与任务管理器一致）。'; freedBytes=[int64]0; undoData=@{ type='registry_values'; values=@($rec) } }
        }
        'startup.enable' {
            $fresh = $Ctx.startup[[string]$Item.id]
            if (-not $fresh) { return [pscustomobject]@{ status='skipped'; message='未找到该已禁用启动项'; freedBytes=[int64]0; undoData=$null } }
            if ($fresh.enabled) { return [pscustomobject]@{ status='skipped'; message='当前已是启用状态'; freedBytes=[int64]0; undoData=$null } }
            if ($fresh.quarantined -or $fresh.isFolderItem) {
                $list = @(Get-QuarantinedStartupRecords $DataDir)
                $q = $list | Where-Object { $_.id -eq $fresh.id } | Select-Object -First 1
                if ($q -and (Test-Path -LiteralPath $q.quarantineFile)) {
                    if (Test-Path -LiteralPath $q.originalPath) { return [pscustomobject]@{ status='skipped'; message='原位置已存在同名启动文件，为避免覆盖未恢复'; freedBytes=[int64]0; undoData=$null } }
                    Initialize-Directory (Split-Path -Parent $q.originalPath)
                    Move-Item -LiteralPath $q.quarantineFile -Destination $q.originalPath -Force -ErrorAction Stop
                    Save-QuarantinedStartupRecords $DataDir @($list | Where-Object { $_.id -ne $fresh.id })
                    return [pscustomobject]@{ status='success'; message='已将启动快捷方式从隔离区恢复到原位置。'; freedBytes=[int64]0; undoData=$null }
                }
            }
            if (-not $fresh.approvedPath) { return [pscustomobject]@{ status='skipped'; message='找不到启动审批注册表位置'; freedBytes=[int64]0; undoData=$null } }
            $apprPath = [string]$fresh.approvedPath
            $valName = [string]$fresh.valueName
            $rec = New-RegistryBackupRecord $apprPath $valName
            $bytes = New-Object byte[] 12
            if ($rec.existed -and $rec.value) { $old = [Convert]::FromBase64String([string]$rec.value); for ($i=0; $i -lt [math]::Min($old.Length,12); $i++) { $bytes[$i] = $old[$i] } }
            $bytes[0] = 2
            if (-not (Test-Path $apprPath)) { New-Item -Path $apprPath -Force | Out-Null }
            New-ItemProperty -LiteralPath $apprPath -Name $valName -PropertyType Binary -Value $bytes -Force | Out-Null
            return [pscustomobject]@{ status='success'; message='已重新启用自启动。'; freedBytes=[int64]0; undoData=@{ type='registry_values'; values=@($rec) } }
        }
        'service.manual' {
            if (-not (Test-CurrentProcessAdmin)) { return [pscustomobject]@{ status='failed'; message='需要管理员权限才能修改服务启动类型（请使用“维护中心-管理员.cmd”）'; freedBytes=[int64]0; undoData=$null } }
            $sv = Get-CimInstance Win32_Service -Filter ("Name='" + ([string]$Item.id -replace "'", "''") + "'") -ErrorAction Stop
            if (-not $sv) { return [pscustomobject]@{ status='skipped'; message='服务不存在'; freedBytes=[int64]0; undoData=$null } }
            $prevMode = [string]$sv.StartMode; $wasRunning = ([string]$sv.State -eq 'Running')
            Set-Service -Name ([string]$Item.id) -StartupType Manual -ErrorAction Stop
            return [pscustomobject]@{ status='success'; message="已改为手动启动（原：$prevMode）。当前运行状态保持不变，重启后不再自动拉起。"; freedBytes=[int64]0; undoData=@{ type='service'; name=[string]$Item.id; startMode=$prevMode; wasRunning=$wasRunning } }
        }
        'service.auto' {
            if (-not (Test-CurrentProcessAdmin)) { return [pscustomobject]@{ status='failed'; message='需要管理员权限才能修改服务启动类型（请使用“维护中心-管理员.cmd”）'; freedBytes=[int64]0; undoData=$null } }
            $sv = Get-CimInstance Win32_Service -Filter ("Name='" + ([string]$Item.id -replace "'", "''") + "'") -ErrorAction Stop
            if (-not $sv) { return [pscustomobject]@{ status='skipped'; message='服务不存在'; freedBytes=[int64]0; undoData=$null } }
            $prevMode = [string]$sv.StartMode; $wasRunning = ([string]$sv.State -eq 'Running')
            Set-Service -Name ([string]$Item.id) -StartupType Automatic -ErrorAction Stop
            return [pscustomobject]@{ status='success'; message="已恢复自动启动（原：$prevMode）。"; freedBytes=[int64]0; undoData=@{ type='service'; name=[string]$Item.id; startMode=$prevMode; wasRunning=$wasRunning } }
        }
        'task.disable' {
            $tp = [string]$Item.taskPath; $tn = [string]$Item.taskName
            if (-not $tp -or -not $tn) {
                $full = [string]$Item.id
                $idx = $full.LastIndexOf('\')
                if ($idx -lt 0) { throw "任务路径无法解析: $full" }
                $tp = $full.Substring(0, $idx + 1); $tn = $full.Substring($idx + 1)
            }
            $xml = Export-ScheduledTask -TaskName $tn -TaskPath $tp -ErrorAction Stop
            $xmlFile = Join-Path $BundleDir ("task-" + (Get-ShortHash $Item.id) + ".xml")
            [System.IO.File]::WriteAllText($xmlFile, $xml, (New-Object System.Text.UTF8Encoding($false)))
            Disable-ScheduledTask -TaskName $tn -TaskPath $tp -ErrorAction Stop | Out-Null
            return [pscustomobject]@{ status='success'; message='已禁用该计划任务（原任务 XML 已备份）。'; freedBytes=[int64]0; undoData=@{ type='task_state'; taskPath=$tp; taskName=$tn; enabled=$true } }
        }
        'task.enable' {
            $full = [string]$Item.id
            $idx = $full.LastIndexOf('\')
            if ($idx -lt 0) { return [pscustomobject]@{ status='skipped'; message="任务路径无法解析：$full"; freedBytes=[int64]0; undoData=$null } }
            $tp = $full.Substring(0, $idx + 1); $tn = $full.Substring($idx + 1)
            Enable-ScheduledTask -TaskName $tn -TaskPath $tp -ErrorAction Stop | Out-Null
            return [pscustomobject]@{ status='success'; message='已启用该计划任务。'; freedBytes=[int64]0; undoData=@{ type='task_state'; taskPath=$tp; taskName=$tn; enabled=$false } }
        }
        'appx.remove' {
            $pkg = Get-AppxPackage -Package ([string]$Item.id) -ErrorAction SilentlyContinue
            if (-not $pkg) { return [pscustomobject]@{ status='skipped'; message='该应用包当前未安装'; freedBytes=[int64]0; undoData=$null } }
            Remove-AppxPackage -Package ([string]$Item.id) -ErrorAction Stop
            return [pscustomobject]@{ status='success'; message='已从当前用户卸载该预装应用（如需找回可通过 Microsoft Store 重装）。'; freedBytes=[int64]0; undoData=$null }
        }
        'process.close' {
            $proc = Get-Process -Id ([int]$Item.id) -ErrorAction SilentlyContinue
            if (-not $proc) { return [pscustomobject]@{ status='skipped'; message='该进程已自行退出'; freedBytes=[int64]0; undoData=$null } }
            if ($Item.PSObject.Properties['processName'] -and $Item.processName -and $proc.ProcessName -ne [string]$Item.processName) {
                return [pscustomobject]@{ status='skipped'; message="原 PID 已被其他程序复用（当前为 $($proc.ProcessName)），为保护数据已拒绝关闭，请重新体检后再试"; freedBytes=[int64]0; undoData=$null }
            }
            if ($proc.MainWindowHandle -eq 0 -or $proc.ProcessName -in @('explorer', 'svchost', 'csrss', 'lsass', 'System', 'services', 'dwm', 'winlogon', 'smss')) {
                return [pscustomobject]@{ status='skipped'; message='出于安全保护，拒绝关闭无独立窗口或系统关键进程'; freedBytes=[int64]0; undoData=$null }
            }
            $sent = $proc.CloseMainWindow()
            if ($sent) { return [pscustomobject]@{ status='success'; message='已发送正常关闭请求；若软件弹出保存提示，请在软件窗口内完成确认。'; freedBytes=[int64]$Item.expectedBytes; undoData=$null } }
            return [pscustomobject]@{ status='failed'; message='CloseMainWindow() 未成功（进程可能无响应，未执行强制终止）'; freedBytes=[int64]0; undoData=$null }
        }
        'system.component_cleanup' {
            if (-not (Test-CurrentProcessAdmin)) { throw '需要管理员权限' }
            $r = Invoke-NativeProcess -FilePath (Join-Path $env:WINDIR 'System32\Dism.exe') -Arguments @('/Online', '/Cleanup-Image', '/StartComponentCleanup') -TimeoutMs 1200000
            if ($r.ExitCode -eq 0) { return [pscustomobject]@{ status='success'; message='DISM 组件清理完成。'; freedBytes=[int64]0; undoData=$null } }
            return [pscustomobject]@{ status='failed'; message="DISM 退出码 $($r.ExitCode)：$(($r.StdErr + $r.StdOut).Substring(0, [math]::Min(500, ($r.StdErr + $r.StdOut).Length)))"; freedBytes=[int64]0; undoData=$null }
        }
        'system.sfc' {
            if (-not (Test-CurrentProcessAdmin)) { throw '需要管理员权限' }
            $r = Invoke-NativeProcess -FilePath (Join-Path $env:WINDIR 'System32\sfc.exe') -Arguments @('/scannow') -TimeoutMs 1200000
            $out = ($r.StdOut + $r.StdErr).Trim()
            if ($out.Length -gt 800) { $out = $out.Substring(0,800) }
            if ($r.ExitCode -eq 0) { return [pscustomobject]@{ status='success'; message=("sfc 扫描完成：" + $out); freedBytes=[int64]0; undoData=$null } }
            return [pscustomobject]@{ status='failed'; message="sfc 退出码 $($r.ExitCode)：$out"; freedBytes=[int64]0; undoData=$null }
        }
        'system.dism_restore' {
            if (-not (Test-CurrentProcessAdmin)) { throw '需要管理员权限' }
            $r = Invoke-NativeProcess -FilePath (Join-Path $env:WINDIR 'System32\Dism.exe') -Arguments @('/Online', '/Cleanup-Image', '/RestoreHealth') -TimeoutMs 1800000
            $out = ($r.StdOut + $r.StdErr).Trim()
            if ($out.Length -gt 800) { $out = $out.Substring(0,800) }
            if ($r.ExitCode -eq 0) { return [pscustomobject]@{ status='success'; message=("DISM 修复完成：" + $out); freedBytes=[int64]0; undoData=$null } }
            return [pscustomobject]@{ status='failed'; message="DISM 退出码 $($r.ExitCode)：$out"; freedBytes=[int64]0; undoData=$null }
        }
        'schedule.install' {
            $prev = Get-WeeklyReminderStatus $DataDir $ProjectRoot
            $xmlFile = $null
            if ($prev.exists) {
                $xml = Export-ScheduledTask -TaskName $script:WeeklyReminderTaskName -TaskPath '\' -ErrorAction SilentlyContinue
                if ($xml) { $xmlFile = Join-Path $BundleDir 'weekly-task-before.xml'; [System.IO.File]::WriteAllText($xmlFile, $xml, (New-Object System.Text.UTF8Encoding($false))) }
            }
            $msg = Install-WeeklyReminder $DataDir $ProjectRoot $Item.options
            return [pscustomobject]@{ status='success'; message=$msg; freedBytes=[int64]0; undoData=@{ type='schedule_restore'; existed=$prev.exists; xmlFile=$xmlFile } }
        }
        'schedule.remove' {
            $xml = Export-ScheduledTask -TaskName $script:WeeklyReminderTaskName -TaskPath '\' -ErrorAction Stop
            $xmlFile = Join-Path $BundleDir 'weekly-task-before-remove.xml'
            [System.IO.File]::WriteAllText($xmlFile, $xml, (New-Object System.Text.UTF8Encoding($false)))
            $msg = Remove-WeeklyReminder $DataDir
            return [pscustomobject]@{ status='success'; message=$msg; freedBytes=[int64]0; undoData=@{ type='schedule_restore'; existed=$true; xmlFile=$xmlFile } }
        }
        default {
            if ($kind -like 'setting.*') {
                return (Invoke-SettingItem $Item $DataDir $BundleDir $ProjectRoot)
            }
            throw "不支持的动作类型: $kind"
        }
    }
}

function Invoke-UndoData($UndoData, [string]$BundleDir, [string]$ProjectRoot) {
    if (-not $UndoData) { return [pscustomobject]@{ status='skipped'; message='此项不可自动撤销（如需找回请手动操作）'; freedBytes=[int64]0 } }
    switch ([string]$UndoData.type) {
        'registry_values' { Restore-RegistryRecords $UndoData.values; return [pscustomobject]@{ status='success'; message='已恢复修改前的注册表值。'; freedBytes=[int64]0 } }
        'power_scheme' { if ($UndoData.guid) { & powercfg.exe /setactive ([string]$UndoData.guid) 2>&1 | Out-Null; if ($LASTEXITCODE -ne 0) { throw '恢复原电源计划失败' } }; return [pscustomobject]@{ status='success'; message='已恢复原电源计划。'; freedBytes=[int64]0 } }
        'pagefile_auto' { if (-not (Test-CurrentProcessAdmin)) { throw '需要管理员权限' }; $cs = Get-CimInstance Win32_ComputerSystem; Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = [bool]$UndoData.value } -ErrorAction Stop; return [pscustomobject]@{ status='success'; message='已恢复分页文件设置，重启后完全生效。'; freedBytes=[int64]0 } }
        'service' {
            Set-Service -Name ([string]$UndoData.name) -StartupType ([string]$UndoData.startMode) -ErrorAction Stop
            if ($UndoData.wasRunning -and ((Get-Service -Name ([string]$UndoData.name)).Status -ne 'Running')) { try { Start-Service -Name ([string]$UndoData.name) -ErrorAction Stop } catch { } }
            return [pscustomobject]@{ status='success'; message="已恢复服务启动类型为 $($UndoData.startMode)。"; freedBytes=[int64]0 }
        }
        'task_state' {
            if ([bool]$UndoData.enabled) { Enable-ScheduledTask -TaskName ([string]$UndoData.taskName) -TaskPath ([string]$UndoData.taskPath) -ErrorAction Stop | Out-Null }
            else { Disable-ScheduledTask -TaskName ([string]$UndoData.taskName) -TaskPath ([string]$UndoData.taskPath) -ErrorAction Stop | Out-Null }
            return [pscustomobject]@{ status='success'; message='已恢复原计划任务启用状态。'; freedBytes=[int64]0 }
        }
        'startup_quarantine' {
            $src = [string]$UndoData.quarantineFile; $dst = [string]$UndoData.originalPath
            if (Test-Path -LiteralPath $src) {
                if (-not (Test-Path -LiteralPath $dst)) {
                    Initialize-Directory (Split-Path -Parent $dst)
                    Move-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop
                }
            }
            # BundleDir 位于 <DataDir>\backups\<id>，数据根目录为上两级
            $rootData = Split-Path -Parent (Split-Path -Parent $BundleDir)
            $qlist = @(Get-QuarantinedStartupRecords $rootData | Where-Object { $_.id -ne [string]$UndoData.id })
            Save-QuarantinedStartupRecords $rootData $qlist
            return [pscustomobject]@{ status='success'; message='已将启动快捷方式恢复到原启动文件夹。'; freedBytes=[int64]0 }
        }
        'schedule_restore' {
            $rootData = Split-Path -Parent (Split-Path -Parent $BundleDir)
            if ([bool]$UndoData.existed -and $UndoData.xmlFile -and (Test-Path -LiteralPath ([string]$UndoData.xmlFile))) {
                $xml = [System.IO.File]::ReadAllText([string]$UndoData.xmlFile, [System.Text.Encoding]::UTF8)
                Register-ScheduledTask -TaskName $script:WeeklyReminderTaskName -TaskPath '\' -Xml $xml -ErrorAction Stop -Force | Out-Null
                # 同步恢复 reminder-config.json 启用状态，否则任务虽回来了但 Reminder.ps1 会因 enabled=false 直接退出
                $stNow = Get-WeeklyReminderStatus $rootData $ProjectRoot
                Write-JsonFile -Path (Join-Path $rootData 'reminder-config.json') -Data ([pscustomobject]@{ enabled=$true; dayOfWeek=$stNow.dayOfWeek; time=$stNow.time; updatedAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }) -Depth 4
            } elseif (-not [bool]$UndoData.existed) {
                Unregister-ScheduledTask -TaskName $script:WeeklyReminderTaskName -Confirm:$false -ErrorAction SilentlyContinue
                Write-JsonFile -Path (Join-Path $rootData 'reminder-config.json') -Data ([pscustomobject]@{ enabled=$false; updatedAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }) -Depth 4
            }
            return [pscustomobject]@{ status='success'; message='已恢复计划任务及其提醒开关原状态。'; freedBytes=[int64]0 }
        }
    }
    return [pscustomobject]@{ status='skipped'; message='未识别的恢复类型'; freedBytes=[int64]0 }
}

function Write-PlanResult($Plan, [string]$PlanPath, $Results) {
    $okCount = @($Results | Where-Object { $_.status -eq 'success' }).Count
    $skipCount = @($Results | Where-Object { $_.status -eq 'skipped' }).Count
    $failCount = @($Results | Where-Object { $_.status -eq 'failed' -or $_.status -eq 'blocked' }).Count
    [int64]$freed = 0
    foreach ($r in $Results) { if ($r.freedBytes) { $freed += [int64]$r.freedBytes } }
    $plan | Add-Member -NotePropertyName executed -NotePropertyValue $true -Force
    $plan | Add-Member -NotePropertyName finishedAt -NotePropertyValue (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') -Force
    $plan | Add-Member -NotePropertyName results -NotePropertyValue @($Results) -Force
    Write-JsonFile -Path $PlanPath -Data $Plan -Depth 16
    return [pscustomobject]@{
        planId = $Plan.planId; kind = $Plan.kind; startedAt = $Plan.startedAt; finishedAt = $Plan.finishedAt
        bundleId = $Plan.bundleId; createRestorePoint = $Plan.createRestorePoint; restorePoint = $Plan.restorePoint
        items = @($Results)
        totals = [pscustomobject]@{ success=$okCount; skipped=$skipCount; failed=$failCount; freedBytes=$freed }
    }
}

function Invoke-PlanPrepare([string]$DataDir, $Request, [string]$ProjectRoot) {
    $planId = [string]$Request.planId
    if ($planId -notmatch '^[0-9a-fA-F]{32}$') { throw '非法 planId' }
    $itemsIn = @($Request.items)
    if ($itemsIn.Count -lt 1 -or $itemsIn.Count -gt 100) { throw '单次维护项目数量需在 1 到 100 之间' }
    # 仅刷新/加载本次请求涉及的分区，避免点“预览”也全量扫描缓存和任务列表（原来约 12~30 秒）
    $sections = New-Object System.Collections.Generic.List[string]
    foreach ($it0 in $itemsIn) {
        $k0 = [string]$it0.kind
        if ($k0 -like 'startup.*') { if (-not $sections.Contains('startup')) { $sections.Add('startup') } }
        elseif ($k0 -like 'service.*') { if (-not $sections.Contains('service')) { $sections.Add('service') } }
        elseif ($k0 -like 'task.*') { if (-not $sections.Contains('task')) { $sections.Add('task') } }
        elseif ($k0 -eq 'cleanup') { if (-not $sections.Contains('cleanup')) { $sections.Add('cleanup') } }
        elseif ($k0 -like 'setting.*' -or $k0 -like 'system.*') { if (-not $sections.Contains('setting')) { $sections.Add('setting') } }
    }
    $catalog = Get-MaintenanceCatalog $DataDir -FreshCaches -Sections @($sections)
    $map = @{}
    foreach ($c in $catalog) { $map["$($c.kind)|$($c.id)"] = $c }
    $prepared = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($req in $itemsIn) {
        $key = "$($req.kind)|$($req.id)"
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        if (-not $map.ContainsKey($key)) { continue }
        $desc = $map[$key]
        # 深拷贝通过 JSON 序列化，避免后续写入 options 时修改共享引用
        $copy = ($desc | ConvertTo-Json -Depth 12 -Compress | ConvertFrom-Json)
        if ($copy.kind -eq 'schedule.install') { $copy | Add-Member -NotePropertyName options -NotePropertyValue (ConvertTo-ScheduleOptions $req.options) -Force }
        if ($copy.taskPath -eq $null -and $copy.id) {
            if ($copy.kind -eq 'task.disable') {
                $full = [string]$copy.id; $idx = $full.LastIndexOf('\')
                if ($idx -gt 0) { $copy | Add-Member -NotePropertyName taskPath -NotePropertyValue $full.Substring(0,$idx+1) -Force; $copy | Add-Member -NotePropertyName taskName -NotePropertyValue $full.Substring($idx+1) -Force }
            }
        }
        [void]$prepared.Add($copy)
    }
    if ($prepared.Count -eq 0) { throw '没有可识别的维护项目，请重新体检后再试' }

    $createRp = [bool]$Request.createRestorePoint
    $now = Get-Date
    $plan = [ordered]@{
        planId = $planId; kind = 'action'; createdAt = $now.ToString('yyyy-MM-dd HH:mm:ss')
        expiresAtUtc = $now.ToUniversalTime().AddMinutes(15).ToString('o')
        executed = $false; createRestorePoint = $createRp; restorePoint = $null
        startedAt = $null; finishedAt = $null; bundleId = $planId
        items = @($prepared)
    }
    Write-JsonFile -Path (Join-Path $DataDir "plans\$planId.json") -Data $plan -Depth 16

    $outItems = @($prepared | ForEach-Object {
        [pscustomobject]@{
            kind = $_.kind; id = $_.id; title = $_.title; summary = $_.summary; category = $_.category
            risk = $_.risk; reversible = $_.reversible; requiresAdmin = $_.requiresAdmin; requiresReboot = $_.requiresReboot
            enabled = $_.enabled; blockReason = $_.blockReason; effectType = $_.effectType; expectedBytes = [int64]$_.expectedBytes
            details = @($_.details)
        }
    })
    $execCount = @($outItems | Where-Object { $_.enabled }).Count
    return [pscustomobject]@{
        planId = $planId; kind = 'action'; createdAt = $plan.createdAt
        expiresAt = $now.AddMinutes(15).ToString('yyyy-MM-dd HH:mm:ss')
        items = $outItems; executableCount = $execCount; totalCount = $outItems.Count
        confirmPhrase = '确认'; planFile = $null
    }
}

function Invoke-PlanExecute([string]$DataDir, $Request, [string]$ProjectRoot) {
    $planId = [string]$Request.planId
    if ($planId -notmatch '^[0-9a-fA-F]{32}$') { throw '非法 planId' }
    $m = New-Object System.Threading.Mutex($false, ("Local\PCMCPlan" + $planId))
    $locked = $false
    try {
        $locked = $m.WaitOne(300000, $false)
        if (-not $locked) { throw '同一维护计划正在另一个窗口执行中，请稍候' }
        return (Invoke-PlanExecuteCore $DataDir $Request $ProjectRoot)
    } finally {
        if ($locked) { try { $m.ReleaseMutex() } catch { } }
        $m.Dispose()
    }
}

function Invoke-UndoExecute([string]$DataDir, $Request, [string]$ProjectRoot) {
    $planId = [string]$Request.planId
    if ($planId -notmatch '^[0-9a-fA-F]{32}$') { throw '非法 planId' }
    $m = New-Object System.Threading.Mutex($false, ("Local\PCMCPlan" + $planId))
    $locked = $false
    try {
        $locked = $m.WaitOne(300000, $false)
        if (-not $locked) { throw '同一恢复计划正在另一个窗口执行中，请稍候' }
        return (Invoke-UndoExecuteCore $DataDir $Request $ProjectRoot)
    } finally {
        if ($locked) { try { $m.ReleaseMutex() } catch { } }
        $m.Dispose()
    }
}

function Invoke-PlanExecuteCore([string]$DataDir, $Request, [string]$ProjectRoot) {
    $planId = [string]$Request.planId
    if ($planId -notmatch '^[0-9a-fA-F]{32}$') { throw '非法 planId' }
    if ([string]$Request.confirmPhrase -cne '确认') { throw '确认短语不正确，未执行任何操作' }
    $planPath = Join-Path $DataDir "plans\$planId.json"
    $plan = Read-JsonFile -Path $planPath -Default $null
    if (-not $plan) { throw '维护计划不存在或已清理，请重新发起确认' }
    if ([bool]$plan.executed) { throw '该维护计划已经执行过，不能重复执行（如需再次操作请重新生成计划）' }
    if ([datetime]::Parse([string]$plan.expiresAtUtc).ToUniversalTime() -lt [datetime]::UtcNow) { throw '确认计划已超过 15 分钟有效期，请重新预览确认' }

    $plan.startedAt = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $plan.bundleId = $planId
    $bundleDir = Join-Path $DataDir "backups\$planId"
    Initialize-Directory $bundleDir

    $restorePoint = [ordered]@{ requested = [bool]$plan.createRestorePoint; status = 'not_requested'; message = '' }
    if ($null -ne $Request -and $Request.PSObject.Properties['createRestorePoint']) { $restorePoint.requested = [bool]$Request.createRestorePoint }
    $plan.createRestorePoint = [bool]$restorePoint.requested
    if ($restorePoint.requested) {
        if (-not (Test-CurrentProcessAdmin)) {
            $restorePoint.status = 'skipped'; $restorePoint.message = '非管理员权限，未创建系统还原点（不影响继续执行，但建议后续以管理员运行）'
        } else {
            try {
                Checkpoint-Computer -Description ("SaveMyComputer " + (Get-Date -Format 'yyyyMMdd-HHmmss')) -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop
                $restorePoint.status = 'created'; $restorePoint.message = '系统还原点已创建（文件清理本身不依赖还原点恢复）'
            } catch {
                $restorePoint.status = 'failed'; $restorePoint.message = "创建还原点未成功（可能是 24 小时频率限制）：$($_.Exception.Message)" 
            }
        }
    }
    $plan.restorePoint = [pscustomobject]$restorePoint

    # 按需建立执行上下文：没有清理项就不扫描缓存目录，没有自启动项就不枚举启动项
    $ctx = @{ caches=@{}; startup=@{}; services=@{}; tasks=@{} }
    $enabledItems = @($plan.items | Where-Object { [bool]$_.enabled })
    if (@($enabledItems | Where-Object { $_.kind -eq 'cleanup' }).Count -gt 0) {
        # 使用毫秒级实时缓存定义（含 exe/nativeArgs/paths/blocked），无需再花十几秒遍历体积
        foreach ($c in @(Get-CacheDefinitions)) { $ctx.caches[$c.id] = $c }
    }
    if (@($enabledItems | Where-Object { ([string]$_.kind).StartsWith('startup.') }).Count -gt 0) {
        foreach ($s in @((Get-StartupData $DataDir).items)) { $ctx.startup[$s.id] = $s }
    }

    $results = New-Object System.Collections.ArrayList
    $manifestItems = New-Object System.Collections.ArrayList
    foreach ($item in @($plan.items)) {
        if (-not [bool]$item.enabled) {
            $r = [pscustomobject]@{ status='skipped'; message=([string]$item.blockReason + '（已在确认前跳过）').Trim(); freedBytes=[int64]0; undoData=$null }
        } else {
            try { $r = Invoke-OneActionItem $item $ctx $DataDir $bundleDir $ProjectRoot }
            catch {
                $msg = $_.Exception.Message
                if ($msg -match 'denied|access|拒绝|权限|0x80070005') { $msg += '（通常需要以管理员身份运行维护中心）' }
                $r = [pscustomobject]@{ status='failed'; message=$msg; freedBytes=[int64]0; undoData=$null }
            }
        }
        [void]$results.Add([pscustomobject]@{ kind=$item.kind; id=$item.id; title=$item.title; status=$r.status; message=$r.message; freedBytes=[int64]$r.freedBytes })
        [void]$manifestItems.Add([pscustomobject]@{
            kind=$item.kind; id=$item.id; title=$item.title; status=$r.status; message=$r.message
            reversible=([bool]$item.reversible -and $null -ne $r.undoData -and $r.status -eq 'success')
            undoData=$r.undoData; undoneAt=$null
        })
    }

    $plan.finishedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $manifest = [ordered]@{
        id = $planId; createdAt = $plan.startedAt; completedAt = $plan.finishedAt
        kind = 'action'; items = @($manifestItems)
    }
    Write-JsonFile -Path (Join-Path $bundleDir 'manifest.json') -Data $manifest -Depth 16

    $resultObj = Write-PlanResult $plan $planPath @($results)
    $summaryItems = @($resultObj.items | Select-Object -First 20 | ForEach-Object { "$($_.title): $($_.status)" }) -join '；'
    Add-AuditRecord $DataDir ([ordered]@{ time=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); type='maintenance'; title="执行维护计划（$($resultObj.totals.success) 成功 / $($resultObj.totals.failed) 失败）"; ok=($resultObj.totals.failed -eq 0); bundleId=$planId; detail=$summaryItems })
    return $resultObj
}

function Get-BackupBundles([string]$DataDir) {
    $root = Join-Path $DataDir 'backups'
    if (-not (Test-Path -LiteralPath $root)) { return @() }
    $out = New-Object System.Collections.ArrayList
    foreach ($dir in Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 60) {
        $m = Read-JsonFile -Path (Join-Path $dir.FullName 'manifest.json') -Default $null
        if (-not $m) { continue }
        $items = @($m.items)
        [void]$out.Add([pscustomobject]@{
            id = $m.id; createdAt = $m.completedAt; count = $items.Count
            reversibleCount = @($items | Where-Object { $_.reversible -and -not $_.undoneAt }).Count
            undoneCount = @($items | Where-Object { $_.undoneAt }).Count
            items = @($items | ForEach-Object { [pscustomobject]@{ kind=$_.kind; title=$_.title; status=$_.status; message=$_.message; reversible=$_.reversible; undoneAt=$_.undoneAt } })
        })
    }
    return @($out)
}

function Invoke-UndoPrepare([string]$DataDir, $Request, [string]$ProjectRoot) {
    $bundleId = [string]$Request.bundleId
    if ($bundleId -notmatch '^[0-9a-fA-F]{32}$') { throw '非法备份批次 ID' }
    $manifestPath = Join-Path $DataDir "backups\$bundleId\manifest.json"
    $m = Read-JsonFile -Path $manifestPath -Default $null
    if (-not $m) { throw '找不到该备份记录' }
    $rawItems = @($m.items)
    $undoItems = New-Object System.Collections.ArrayList
    $index = 0
    foreach ($mi in $rawItems) {
        if ($mi.reversible -and -not $mi.undoneAt -and $null -ne $mi.undoData) {
            [void]$undoItems.Add([pscustomobject]@{
                manifestIndex = $index; kind = 'undo.item'; id = [string]$index
                title = "恢复：$($mi.title)"; summary = '恢复到此项修改之前的状态。'
                category = '可恢复操作'; risk = 'low'; reversible = $true; requiresAdmin = $false; requiresReboot = $false
                enabled = $true; blockReason = ''; effectType = 'state'; expectedBytes = [int64]0
                details = @("原执行结果：$($mi.message)"); undoData = $mi.undoData
            })
        }
        $index++
    }
    if ($undoItems.Count -eq 0) { throw '该批次没有当前可自动恢复的已执行项目（文件清理类项目本身不可撤销）' }
    $undoPlanId = [guid]::NewGuid().ToString('N')
    $now = Get-Date
    $plan = [ordered]@{
        planId = $undoPlanId; kind = 'undo'; targetBundleId = $bundleId
        createdAt = $now.ToString('yyyy-MM-dd HH:mm:ss'); expiresAtUtc = $now.ToUniversalTime().AddMinutes(15).ToString('o')
        executed = $false; createRestorePoint = $false; restorePoint = $null; startedAt = $null; finishedAt = $null; bundleId = $bundleId
        items = @($undoItems)
    }
    Write-JsonFile -Path (Join-Path $DataDir "plans\$undoPlanId.json") -Data $plan -Depth 16
    $outItems = @($undoItems | ForEach-Object { [pscustomobject]@{ kind=$_.kind; id=$_.id; title=$_.title; summary=$_.summary; category=$_.category; risk='low'; reversible=$true; requiresAdmin=$false; requiresReboot=$false; enabled=$true; blockReason=''; effectType='state'; expectedBytes=[int64]0; details=$_.details } })
    return [pscustomobject]@{ planId=$undoPlanId; kind='undo'; targetBundleId=$bundleId; createdAt=$plan.createdAt; expiresAt=$now.AddMinutes(15).ToString('yyyy-MM-dd HH:mm:ss'); items=$outItems; executableCount=$outItems.Count; totalCount=$outItems.Count; confirmPhrase='确认'; planFile=$null }
}

function Invoke-UndoExecuteCore([string]$DataDir, $Request, [string]$ProjectRoot) {
    $planId = [string]$Request.planId
    if ($planId -notmatch '^[0-9a-fA-F]{32}$') { throw '非法 planId' }
    if ([string]$Request.confirmPhrase -cne '确认') { throw '确认短语不正确，未执行任何恢复操作' }
    $planPath = Join-Path $DataDir "plans\$planId.json"
    $plan = Read-JsonFile -Path $planPath -Default $null
    if (-not $plan -or $plan.kind -ne 'undo') { throw '恢复计划不存在' }
    if ($plan.executed) { throw '该恢复计划已执行过' }
    if ([datetime]::Parse([string]$plan.expiresAtUtc).ToUniversalTime() -lt [datetime]::UtcNow) { throw '恢复确认计划已过期，请重新发起' }

    $bundleDir = Join-Path $DataDir ("backups\" + [string]$plan.targetBundleId)
    $manifestPath = Join-Path $bundleDir 'manifest.json'
    $manifest = Read-JsonFile -Path $manifestPath -Default $null
    if (-not $manifest) { throw '原备份清单不存在' }

    $plan.startedAt = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $results = New-Object System.Collections.ArrayList
    foreach ($item in @($plan.items)) {
        $mi = @($manifest.items)[[int]$item.manifestIndex]
        try { $r = Invoke-UndoData $item.undoData $bundleDir $ProjectRoot }
        catch { $r = [pscustomobject]@{ status='failed'; message=$_.Exception.Message; freedBytes=[int64]0 } }
        if ($r.status -eq 'success') { $mi.undoneAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
        [void]$results.Add([pscustomobject]@{ kind='undo'; id=$item.id; title=$item.title; status=$r.status; message=$r.message; freedBytes=[int64]0 })
    }
    Write-JsonFile -Path $manifestPath -Data $manifest -Depth 16
    $resultObj = Write-PlanResult $plan $planPath @($results)
    Add-AuditRecord $DataDir ([ordered]@{ time=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); type='undo'; title="恢复备份批次（$($resultObj.totals.success) 项成功）"; ok=($resultObj.totals.failed -eq 0); bundleId=$plan.targetBundleId; detail=($resultObj.items | ForEach-Object { "$($_.title): $($_.status)" }) -join '；' })
    return $resultObj
}

Export-ModuleMember -Function @(
    'Get-MaintenanceCatalog', 'Get-SettingsCatalog', 'Get-WeeklyReminderStatus', 'Get-BackupBundles', 'Get-ReminderCycleInfo', 'Set-ReminderSnooze',
    'Invoke-PlanPrepare', 'Invoke-PlanExecute', 'Invoke-UndoPrepare', 'Invoke-UndoExecute',
    'Install-WeeklyReminder', 'Remove-WeeklyReminder', 'ConvertTo-ScheduleOptions',
    'Open-SafeSystemTool', 'Test-CurrentProcessAdmin'
)
