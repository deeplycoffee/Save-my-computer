<#
本机可逆全链路集成测试（可选手动运行，不由 run-tests.cmd 自动触发）：
  powershell -ExecutionPolicy Bypass -File tests/Test-Integration.Local.ps1

安全说明：
- 所有计划/备份/配置数据写入系统 TEMP 下独立目录并在 finally 清理；
- 真实 HKCU 设置与电源计划测试前保存独立原始快照，并通过备份恢复 + finally 双重还原；
- 临时计划任务、临时 HKCU Run 启动项、临时启动文件夹快捷方式均带专用名称并在 finally 强制删除；
- 不卸载任何 AppX、不触碰真实服务（非管理员路径只验证拒绝行为）、不强关任何真实应用。
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$projectRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $projectRoot 'src\PCHealth.Common.psm1')
Import-Module (Join-Path $projectRoot 'src\PCHealth.Collect.psm1')
Import-Module (Join-Path $projectRoot 'src\PCHealth.Actions.psm1')

$actionsMod = Get-Module PCHealth.Actions
# 当前宿主沙箱黑名单禁止启动 reg.exe；本测试将辅助 .reg 导出替换为桩函数（不尝试绕过沙箱运行 reg.exe）。
# 核心可恢复备份本来就是 New-RegistryBackupRecord / Restore-RegistryRecords 走 .NET 注册表 API 精确记录每个值的原类型与原字节。
& $actionsMod { function Backup-RegistryKey { param($PsRegistryPath, $OutputFile) return 'skipped-by-test-stub' } }
$commonMod = Get-Module PCHealth.Common
if ($commonMod) { & $commonMod { function Backup-RegistryKey { param($PsRegistryPath, $OutputFile) return 'skipped-by-test-stub' } } }
$script:Passed = 0
$script:Failed = 0
function Assert-True($Condition, [string]$Message) {
    if ($Condition) { $script:Passed++; Write-Host "  [PASS] $Message" -ForegroundColor Green }
    else { $script:Failed++; Write-Host "  [FAIL] $Message" -ForegroundColor Red }
}
function New-TestPlanId { return [guid]::NewGuid().ToString('N') }
function Invoke-TestAction([string]$DataDir, [string[]]$Kinds, [string[]]$Ids, $Options = $null) {
    $reqItems = @()
    for ($i = 0; $i -lt $Kinds.Count; $i++) {
        $reqItems += [pscustomobject]@{ kind = $Kinds[$i]; id = $Ids[$i]; options = $(if ($null -ne $Options) { $Options } else { @{} }) }
    }
    $pid32 = New-TestPlanId
    $plan = Invoke-PlanPrepare $DataDir ([pscustomobject]@{ planId = $pid32; createRestorePoint = $false; items = $reqItems }) $projectRoot
    $res = Invoke-PlanExecute $DataDir ([pscustomobject]@{ planId = $pid32; confirmPhrase = '确认'; createRestorePoint = $false }) $projectRoot
    return [pscustomobject]@{ plan = $plan; result = $res }
}
function Invoke-TestUndo([string]$DataDir, [string]$BundleId) {
    $up = Invoke-UndoPrepare $DataDir ([pscustomobject]@{ bundleId = $BundleId }) $projectRoot
    return (Invoke-UndoExecute $DataDir ([pscustomobject]@{ planId = $up.planId; confirmPhrase = '确认' }) $projectRoot)
}
function Wait-Condition([scriptblock]$Check, [int]$TimeoutSec = 10) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        try { if (& $Check) { return $true } } catch { }
        Start-Sleep -Milliseconds 300
    }
    return $false
}

$tempRoot = Join-Path $env:TEMP ('pcm-itest-' + [guid]::NewGuid().ToString('N'))
$tempData = Join-Path $tempRoot 'data'
Initialize-Directory $tempData

# 独立快照（finally 兜底恢复）
$origTemp = $env:TEMP
$ssPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy'
$gk1 = 'HKCU:\System\GameConfigStore'; $gk2 = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR'; $gk3 = 'HKCU:\Software\Microsoft\GameBar'
$regBackup = & $actionsMod {
    param($ss, $a, $b, $c)
    $out = @()
    foreach ($kv in @(@($ss,'01'),@($ss,'04'),@($ss,'2048'),@($ss,'08'),@($ss,'256'),@($ss,'32'),@($ss,'512'),@($a,'GameDVR_Enabled'),@($b,'AppCaptureEnabled'),@($c,'AutoGameModeEnabled'))) {
        $out += (New-RegistryBackupRecord $kv[0] $kv[1])
    }
    return $out
} $ssPath $gk1 $gk2 $gk3
$origPowerGuid = ''
try { $origPowerGuid = [string]((powercfg /getactivescheme | Out-String) -replace '.*([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}).*', '$1').Trim() } catch { }

$remTaskName = 'SaveMyComputer-WeeklyReminder'
$origTaskXml = Export-ScheduledTask -TaskName $remTaskName -TaskPath '\' -ErrorAction SilentlyContinue
$realDataDir = Join-Path $env:LOCALAPPDATA 'PCCheckLocal'
$origRemCfgBytes = $null; $origRemStateBytes = $null
foreach ($f in @('reminder-config.json', 'reminder-state.json')) {
    $p = Join-Path $realDataDir $f
    if (Test-Path -LiteralPath $p) {
        if ($f -eq 'reminder-config.json') { $origRemCfgBytes = [IO.File]::ReadAllBytes($p) } else { $origRemStateBytes = [IO.File]::ReadAllBytes($p) }
    }
}

$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$runApprovedKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'
$testRunName = 'SaveMyComputerITestRun'
$fakeStartupDir = Join-Path $tempRoot 'fake-startup-folder'
Initialize-Directory $fakeStartupDir
$testLnkPath = Join-Path $fakeStartupDir 'SaveMyComputerITestShortcut.lnk'
$testTaskPath = '\SaveMyComputerITest\'

try {
    Write-Host '== I1. 全新机器首次体检（独立 DataDir、无 baseline.txt、跨路径扫描配置） =='
    $projRootDir = Join-Path $tempRoot 'projects'
    $demoProj = Join-Path $projRootDir 'demo-proj'
    $nmDir = Join-Path $demoProj 'node_modules'
    Initialize-Directory $nmDir
    [IO.File]::WriteAllText((Join-Path $demoProj 'package.json'), '{"name":"itest"}')
    [IO.File]::WriteAllText((Join-Path $nmDir 'dummy.js'), 'x' * 4096)
    (Get-Item -LiteralPath $nmDir).LastWriteTime = (Get-Date).AddDays(-150)
    Write-JsonFile -Path (Join-Path $tempData 'settings.json') -Data ([pscustomobject]@{ projectRoots = @($projRootDir); staleNodeModulesDays = 30; idleTimeoutMinutes = 10 })

    $snap = Invoke-HealthScan -DataDir $tempData -Mode Interactive -ProjectRoot $projectRoot
    Assert-True ($null -ne $snap -and $snap.schemaVersion -eq 2 -and (Test-Path (Join-Path $tempData 'baseline.json'))) '独立数据目录首次体检生成 baseline.json 与快照'
    Assert-True ((Test-Path (Join-Path $tempData 'report.html')) -and (Test-Path (Join-Path $tempData 'reports\latest.html'))) '离线 HTML 报告与最新副本已生成'
    $htmlRaw = [IO.File]::ReadAllText((Join-Path $tempData 'report.html'), [Text.Encoding]::UTF8)
    Assert-True ($htmlRaw.Contains('window.__STATIC_REPORT__=') -and -not $htmlRaw.Contains('<script src="app.js">')) '离线报告内嵌数据与脚本，无外部资源依赖'
    $nmFound = @($snap.storage.staleNodeModules | Where-Object { $_.path -eq $nmDir })
    Assert-True ($nmFound.Count -eq 1 -and $nmFound[0].safe) '闲置 node_modules 被体检发现并安全校验通过'

    Write-Host '== I2. 闲置 node_modules 真实清理（只删 node_modules，保留 package.json） =='
    $nmItem = @($snap.storage.staleNodeModules | Where-Object { $_.path -eq $nmDir })[0]
    $rNm = Invoke-TestAction $tempData @('nodemodules') @($nmItem.id)
    Assert-True ($rNm.result.totals.success -eq 1 -and -not (Test-Path -LiteralPath $nmDir) -and (Test-Path -LiteralPath (Join-Path $demoProj 'package.json'))) 'node_modules 已清理且 package.json 完整保留'

    Write-Host '== I3. 真实缓存清理全链路（重定向 TEMP 到隔离目录：年龄过滤 + 文件锁跳过 + 重解析点防护） =='
    $fakeTemp = Join-Path $env:LOCALAPPDATA ('Temp\pcm-faketemp-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $cacheSub = Join-Path $fakeTemp 'cache-sub'
    Initialize-Directory $cacheSub
    $oldF = Join-Path $fakeTemp 'old-cache.tmp'; $newF = Join-Path $fakeTemp 'new-cache.tmp'; $lockF = Join-Path $cacheSub 'locked-cache.tmp'
    [IO.File]::WriteAllText($oldF, 'old-content-1234'); [IO.File]::WriteAllText($newF, 'new'); [IO.File]::WriteAllText($lockF, 'locked')
    (Get-Item $oldF).LastWriteTime = (Get-Date).AddDays(-2); (Get-Item $lockF).LastWriteTime = (Get-Date).AddDays(-2)
    $sentinelDir = Join-Path $tempRoot 'sentinel-outside'
    Initialize-Directory $sentinelDir
    $sentinelFile = Join-Path $sentinelDir 'keep-me.txt'; [IO.File]::WriteAllText($sentinelFile, 'safe')
    New-Item -ItemType Junction -Path (Join-Path $fakeTemp 'junction-out') -Target $sentinelDir | Out-Null
    $fsLock = [IO.File]::Open($lockF, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $env:TEMP = $fakeTemp; [Environment]::SetEnvironmentVariable('TEMP', $fakeTemp, 'Process')
        $rTmp = Invoke-TestAction $tempData @('cleanup') @('user_temp')
        Assert-True ($rTmp.result.totals.success -eq 1) 'user_temp 清理计划执行返回成功'
        Assert-True (-not (Test-Path $oldF)) '超过 24h 的未锁定临时文件已被真实删除'
        Assert-True ((Test-Path $newF) -and (Test-Path $lockF)) '新文件与被锁定文件正确保留'
        Assert-True (Test-Path $sentinelFile) '通过目录联接指向的外部目录文件绝未被穿透删除'
    } finally {
        if ($fsLock) { $fsLock.Dispose() }
        $env:TEMP = $origTemp; [Environment]::SetEnvironmentVariable('TEMP', $origTemp, 'Process')
    }

    Write-Host '== I4. HKCU 设置真实修改 + 备份撤销（Game DVR / 存储感知） =='
    $setCat = @(Get-SettingsCatalog (Read-JsonFile -Path (Join-Path $tempData 'latest.json')))
    $gdvrItem = $setCat | Where-Object { $_.kind -eq 'setting.game_dvr' } | Select-Object -First 1
    $rGdvr = Invoke-TestAction $tempData @('setting.game_dvr') @($gdvrItem.id)
    $vAfter = [int](Get-RegistryValueSafe $gk1 'GameDVR_Enabled' -1)
    $expectedDvr = $(if ($gdvrItem.id -eq 'game_dvr_off') { 0 } else { 1 })
    Assert-True ($rGdvr.result.totals.success -eq 1 -and $vAfter -eq $expectedDvr) 'Game DVR 设置真实写入预期 DWORD 值'
    $uGdvr = Invoke-TestUndo $tempData $rGdvr.result.bundleId
    $origG1 = $regBackup | Where-Object { $_.name -eq 'GameDVR_Enabled' } | Select-Object -First 1
    $curG1Val = Get-RegistryValueSafe $gk1 'GameDVR_Enabled' $null
    Assert-True ($uGdvr.totals.success -ge 1 -and (($null -eq $origG1.value -and $null -eq $curG1Val) -or ([int]$curG1Val -eq [int]$origG1.value))) '撤销后 Game DVR 原注册表值精确还原'

    $ssItem = $setCat | Where-Object { $_.id -eq 'storage_sense' } | Select-Object -First 1
    if ($ssItem.enabled) {
        $rSs = Invoke-TestAction $tempData @('setting.storage_sense') @('storage_sense')
        $vFreq = [int](Get-RegistryValueSafe $ssPath '2048' -1); $vDl = [int](Get-RegistryValueSafe $ssPath '32' -1)
        Assert-True ($rSs.result.totals.success -eq 1 -and $vFreq -eq 30 -and $vDl -eq 0) '存储感知预设写入（每月一次、下载从不清理）'
        Invoke-TestUndo $tempData $rSs.result.bundleId | Out-Null
        $freqRestored = [int](Get-RegistryValueSafe $ssPath '2048' -999)
        Assert-True ($freqRestored -eq [int]$regBackup[2].value) '存储感知撤销后恢复原频率值'
    }

    Write-Host '== I5. 电源计划真实切换与撤销还原 =='
    if ($origPowerGuid) {
        $pwItem = (Get-MaintenanceCatalog $tempData -FreshCaches -Sections @('setting')) | Where-Object { $_.kind -eq 'setting.power' } | Select-Object -First 1
        $rPw = Invoke-TestAction $tempData @($pwItem.kind) @($pwItem.id)
        $curGuid = (powercfg /getactivescheme | Out-String)
        Assert-True ($rPw.result.totals.success -eq 1 -and $curGuid -notmatch $origPowerGuid) '电源计划已切换到另一方案'
        Invoke-TestUndo $tempData $rPw.result.bundleId | Out-Null
        $backGuid = (powercfg /getactivescheme | Out-String)
        Assert-True ($backGuid -match $origPowerGuid) '撤销电源切换后恢复原电源方案 GUID'
    }

    Write-Host '== I6. 临时计划任务：禁用/启用、XML 导出备份与恢复 =='
    $pyCmd = (Get-Command python.exe -ErrorAction SilentlyContinue).Source
    if (-not $pyCmd) { $pyCmd = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe' } else { }
    $taskAct = New-ScheduledTaskAction -Execute $pyCmd -Argument '-c "pass"' -WorkingDirectory $tempRoot
    $taskTrig = New-ScheduledTaskTrigger -Daily -At '03:17'
    $curUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    Register-ScheduledTask -TaskPath $testTaskPath -TaskName 'DemoTask' -Action $taskAct -Trigger $taskTrig -User $curUser -Description 'SaveMyComputer integration test temporary task' | Out-Null
    $tkInfo = Get-TaskData
    $foundTk = @($tkInfo.items | Where-Object { $_.taskPath -eq $testTaskPath -and $_.taskName -eq 'DemoTask' })
    Assert-True ($foundTk.Count -eq 1 -and $foundTk[0].safeToDisable) '新建临时第三方任务可被非系统任务列表发现'
    $rTd = Invoke-TestAction $tempData @('task.disable') @($foundTk[0].id)
    $stAfterDis = (Get-ScheduledTask -TaskPath $testTaskPath -TaskName 'DemoTask').State
    Assert-True ($rTd.result.totals.success -eq 1 -and [string]$stAfterDis -eq 'Disabled') 'task.disable 真实禁用临时任务'
    $rTe = Invoke-TestAction $tempData @('task.enable') @($foundTk[0].id)
    $stAfterEn = (Get-ScheduledTask -TaskPath $testTaskPath -TaskName 'DemoTask').State
    Assert-True ($rTe.result.totals.success -eq 1 -and [string]$stAfterEn -ne 'Disabled') 'task.enable 真实重新启用临时任务'
    $uTe = Invoke-TestUndo $tempData $rTe.result.bundleId
    Assert-True ($uTe.totals.success -ge 1 -and [string](Get-ScheduledTask -TaskPath $testTaskPath -TaskName 'DemoTask').State -eq 'Disabled') 'task.enable 的备份撤销可恢复原禁用状态'

    Write-Host '== I7. HKCU Run 自启动禁用/启用 + 启动文件夹快捷方式隔离与恢复 =='
    New-ItemProperty -LiteralPath $runKey -Name $testRunName -PropertyType String -Value 'C:\Windows\System32\cmd.exe /c exit 0' -Force | Out-Null
    $stData1 = Get-StartupData $tempData
    $runItem = @($stData1.items | Where-Object { $_.name -eq $testRunName })[0]
    Assert-True ($runItem -and $runItem.enabled -and $runItem.approvedPath) '测试 HKCU Run 启动项被正确采集且初始启用'
    $rSd = Invoke-TestAction $tempData @('startup.disable') @($runItem.id)
    $apprBytes = (Get-ItemProperty -LiteralPath $runApprovedKey -Name $testRunName -ErrorAction SilentlyContinue).$testRunName
    $stData2 = Get-StartupData $tempData
    $runAfter = @($stData2.items | Where-Object { $_.name -eq $testRunName })[0]
    Assert-True ($rSd.result.totals.success -eq 1 -and $apprBytes -and $apprBytes[0] -eq 3 -and -not $runAfter.enabled) 'startup.disable 写入真实禁用字节 3 且重新采集为禁用'
    $uSd = Invoke-TestUndo $tempData $rSd.result.bundleId
    $runRestored = @(Get-StartupData $tempData).items | Where-Object { $_.name -eq $testRunName } | Select-Object -First 1
    Assert-True ($uSd.totals.success -ge 1 -and $runRestored.enabled) '撤销 startup.disable 后启动项恢复启用'

    # 隔离在临时假启动文件夹内测试快捷方式隔离区逻辑，绝不向系统真实启动文件夹写测试文件
    $wshell = New-Object -ComObject WScript.Shell
    $sc = $wshell.CreateShortcut($testLnkPath)
    $sc.TargetPath = 'C:\Windows\System32\notepad.exe'
    $sc.Save()
    [Runtime.InteropServices.Marshal]::ReleaseComObject($wshell) | Out-Null
    $folderItem = [pscustomobject]@{ id = (Get-ShortHash $testLnkPath); name = 'SaveMyComputerITestShortcut.lnk'; command = $testLnkPath; isFolderItem = $true; enabled = $true; approvedPath = $null; quarantined = $false }
    $rQRes = & $actionsMod { param($i, $ctx, $d, $b, $r) Invoke-OneActionItem $i $ctx $d $b $r } ([pscustomobject]@{ kind='startup.disable'; id=$folderItem.id; expectedBytes=0 }) @{ startup = @{ $folderItem.id = $folderItem } } $tempData $tempData $projectRoot
    $qFile = Join-Path $tempData ('startup-quarantine\' + $folderItem.id + '-SaveMyComputerITestShortcut.lnk')
    Assert-True ($rQRes.status -eq 'success' -and -not (Test-Path -LiteralPath $testLnkPath) -and (Test-Path -LiteralPath $qFile)) '文件夹启动项被移入数据目录隔离区而非删除'
    $qRecs = @(Get-QuarantinedStartupRecords $tempData)
    Assert-True ($qRecs.Count -eq 1 -and $qRecs[0].originalPath -eq $testLnkPath) '隔离区索引记录原始路径正确'
    $qItemForEnable = $folderItem | Select-Object *; $qItemForEnable.enabled = $false; $qItemForEnable.quarantined = $true; $qItemForEnable.isFolderItem = $true
    $rUnQRes = & $actionsMod { param($i, $ctx, $d, $b, $r) Invoke-OneActionItem $i $ctx $d $b $r } ([pscustomobject]@{ kind='startup.enable'; id=$folderItem.id; expectedBytes=0 }) @{ startup = @{ $folderItem.id = $qItemForEnable } } $tempData $tempData $projectRoot
    Assert-True ($rUnQRes.status -eq 'success' -and (Test-Path -LiteralPath $testLnkPath) -and @(Get-QuarantinedStartupRecords $tempData).Count -eq 0) '从隔离区恢复启动快捷方式到原位置并清空隔离索引'

    Write-Host '== I8. 非管理员修改服务保护 / AppX 计划元数据 / 系统工具白名单 =='
    $isAdm = Test-CurrentProcessAdmin
    if (-not $isAdm) {
        $svcCandidates = @((Get-ServiceData).items | Where-Object { $_.startMode -eq 'Auto' -and $_.safeToManual })
        if ($svcCandidates.Count -gt 0) {
            $sv0 = $svcCandidates[0]
            $rSv = Invoke-TestAction $tempData @('service.manual') @($sv0.name)
            $sv1 = Get-CimInstance Win32_Service -Filter ("Name='" + $sv0.name + "'")
            Assert-True ($rSv.result.totals.success -eq 0 -and $rSv.result.totals.failed -eq 1 -and [string]$sv1.StartMode -eq 'Auto') '非管理员执行 service.manual 明确失败并提示管理员权限，且服务原状态未变'
        }
        $pfRes = $false
        try { & $actionsMod { param($d, $dir) Invoke-SettingItem ([pscustomobject]@{ id='pagefile_auto' }) $d $dir $null } $tempData $tempData | Out-Null } catch { $pfRes = ($_.Exception.Message -match '管理员') }
        Assert-True $pfRes '非管理员修改分页文件设置被明确拒绝'
    }
    $appxRejected = $false
    try { Invoke-PlanPrepare $tempData ([pscustomobject]@{ planId = (New-TestPlanId); createRestorePoint = $false; items = @([pscustomobject]@{ kind = 'appx.remove'; id = 'NonExistent.Appx_1.0_neutral__abc123xyz'; options = @{} }) }) $projectRoot | Out-Null } catch { $appxRejected = $true }
    Assert-True $appxRejected '未在白名单候选清单中的任意 AppX 包名被拒绝预览，不能按任意输入卸载'

    Write-Host '== I9. 每周提醒任务安装/更新/关闭 + 撤销恢复配置同步（测试后还原用户原提醒任务） =='
    Install-WeeklyReminder $tempData $projectRoot ([pscustomobject]@{ dayOfWeek = 'Tuesday'; time = '07:45' }) | Out-Null
    $ws1 = Get-WeeklyReminderStatus $tempData $projectRoot
    Assert-True ($ws1.exists -and $ws1.dayOfWeek -eq 'Tuesday' -and $ws1.time -eq '07:45' -and $ws1.hasLogonTrigger) '提醒任务安装包含周触发器与当前用户登录触发器'

    $rSi = Invoke-TestAction $tempData @('schedule.install') @('weekly_task') ([pscustomobject]@{ dayOfWeek = 'Wednesday'; time = '09:15' })
    $ws2 = Get-WeeklyReminderStatus $tempData $projectRoot
    Assert-True ($rSi.result.totals.success -eq 1 -and $ws2.dayOfWeek -eq 'Wednesday' -and $ws2.time -eq '09:15') '面板预览确认方式更新提醒周期到周三 09:15'

    $uSi = Invoke-TestUndo $tempData $rSi.result.bundleId
    $ws3 = Get-WeeklyReminderStatus $tempData $projectRoot
    $cfg3 = Read-JsonFile (Join-Path $tempData 'reminder-config.json')
    Assert-True ($uSi.totals.success -ge 1 -and $ws3.dayOfWeek -eq 'Tuesday' -and $ws3.time -eq '07:45' -and $cfg3.enabled -eq $true) '撤销提醒修改恢复原 XML 且 reminder-config.json 保持启用同步'

    $rSr = Invoke-TestAction $tempData @('schedule.remove') @('weekly_task')
    $ws4 = Get-WeeklyReminderStatus $tempData $projectRoot
    Assert-True ($ws4.exists -eq $false -and (Read-JsonFile (Join-Path $tempData 'reminder-config.json')).enabled -eq $false) '关闭提醒卸载任务并写入 enabled=false'
    $uSr = Invoke-TestUndo $tempData $rSr.result.bundleId
    $ws5 = Get-WeeklyReminderStatus $tempData $projectRoot
    $cfg5 = Read-JsonFile (Join-Path $tempData 'reminder-config.json')
    Assert-True ($uSr.totals.success -ge 1 -and $ws5.exists -eq $true -and $cfg5.enabled -eq $true -and $ws5.dayOfWeek -eq 'Tuesday') '撤销关闭提醒后任务恢复且 enabled 重新同步为 true'

    $snz = Set-ReminderSnooze $tempData
    $drySnz = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'src\Reminder.ps1') -DataDir $tempData -ProjectRoot $projectRoot -DryRun | Out-String) | ConvertFrom-Json
    Assert-True (-not $drySnz.shouldRemind -and $snz.dismissed) '面板「本期不再提醒」与提醒脚本联动验证通过'
} finally {
    # 1) 强制恢复 HKCU 设置与电源方案独立快照
    try { & $actionsMod { param($vals) Restore-RegistryRecords $vals } $regBackup } catch { Write-Warning "注册表兜底恢复异常：$($_.Exception.Message)" }
    if ($origPowerGuid) { try { powercfg /setactive $origPowerGuid 2>&1 | Out-Null } catch { } }
    # 2) 清理测试启动项、启动文件夹快捷方式、临时计划任务
    try { Remove-ItemProperty -LiteralPath $runKey -Name $testRunName -Force -ErrorAction SilentlyContinue } catch { }
    try { Remove-ItemProperty -LiteralPath $runApprovedKey -Name $testRunName -Force -ErrorAction SilentlyContinue } catch { }
    if (Test-Path -LiteralPath $testLnkPath) { Remove-Item -LiteralPath $testLnkPath -Force -ErrorAction SilentlyContinue }
    foreach ($t in @(Get-ScheduledTask -TaskPath $testTaskPath -ErrorAction SilentlyContinue)) {
        Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction SilentlyContinue
    }
    # 3) 还原用户原有的提醒计划任务与原提醒配置/状态文件
    try {
        Unregister-ScheduledTask -TaskName $remTaskName -Confirm:$false -ErrorAction SilentlyContinue
        if ($origTaskXml) {
            Register-ScheduledTask -TaskName $remTaskName -TaskPath '\' -Xml $origTaskXml -Force | Out-Null
        }
    } catch { Write-Warning "恢复原提醒任务异常：$($_.Exception.Message)" }
    try {
        if ($origRemCfgBytes) { [IO.File]::WriteAllBytes((Join-Path $realDataDir 'reminder-config.json'), $origRemCfgBytes) }
        if ($origRemStateBytes) { [IO.File]::WriteAllBytes((Join-Path $realDataDir 'reminder-state.json'), $origRemStateBytes) }
    } catch { }

    # 4) 清理所有临时目录（严格限定在 %TEMP%\pcm-itest-* 和本测试创建的 fakeTemp 前缀）
    $candidates = @($tempRoot, $fakeTemp) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
    foreach ($c in $candidates) {
        $full = [IO.Path]::GetFullPath($c)
        $okPrefix = $full.StartsWith([IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') + '\pcm-itest-', [StringComparison]::OrdinalIgnoreCase) -or $full -like ((Join-Path $env:LOCALAPPDATA 'Temp\pcm-faketemp-*'))
        if ($okPrefix) { cmd.exe /c "rmdir /s /q `"$full`"" 2>$null | Out-Null }
    }
}

$restoredTask = Get-ScheduledTask -TaskName $remTaskName -ErrorAction SilentlyContinue
Assert-True ($null -ne $restoredTask -and ($null -eq $origTaskXml -or (Export-ScheduledTask -TaskName $remTaskName -TaskPath '\') -eq $origTaskXml)) '用户原有提醒任务已在测试后完整还原'
$leftRun = Test-RegistryValueExists $runKey $testRunName
Assert-True (-not $leftRun -and -not (Test-Path -LiteralPath $testLnkPath) -and @(Get-ScheduledTask -TaskPath $testTaskPath -ErrorAction SilentlyContinue).Count -eq 0) '测试临时启动项/快捷方式/计划任务残留检查为零'

Write-Host ''
Write-Host "集成测试汇总：通过 $script:Passed 项，失败 $script:Failed 项。" -ForegroundColor Cyan
if ($script:Failed -gt 0) { exit 1 }
exit 0
