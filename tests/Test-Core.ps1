[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$projectRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $projectRoot 'src\PCHealth.Common.psm1')
Import-Module (Join-Path $projectRoot 'src\PCHealth.Collect.psm1')
Import-Module (Join-Path $projectRoot 'src\PCHealth.Actions.psm1')

$script:Passed = 0
$script:Failed = 0
function Assert-True($Condition, [string]$Message) {
    if ($Condition) { $script:Passed++; Write-Host "  [PASS] $Message" -ForegroundColor Green }
    else { $script:Failed++; Write-Host "  [FAIL] $Message" -ForegroundColor Red }
}
function Assert-Throws([scriptblock]$Block, [string]$Message) {
    $thrown = $false
    try { & $Block | Out-Null } catch { $thrown = $true }
    Assert-True $thrown $Message
}

$tempRoot = Join-Path $env:TEMP ('pcm-test-' + [guid]::NewGuid().ToString('N'))
$tempData = Join-Path $tempRoot 'data'
$allowedRoot = Join-Path $tempRoot 'allowed'
$outsideDir = Join-Path $tempRoot 'outside'
Initialize-Directory $tempData
Initialize-Directory $allowedRoot
Initialize-Directory $outsideDir

try {
    Write-Host '== 1. 安全文件清理与白名单/符号链接防护 =='
    $cache1 = Join-Path $allowedRoot 'cache1'
    Initialize-Directory $cache1
    $oldFile = Join-Path $cache1 'old.tmp'
    $newFile = Join-Path $cache1 'new.tmp'
    $subDir = Join-Path $cache1 'sub'
    Initialize-Directory $subDir
    $subOld = Join-Path $subDir 'sub-old.tmp'
    [IO.File]::WriteAllText($oldFile, ('a' * 1024))
    [IO.File]::WriteAllText($newFile, 'fresh')
    [IO.File]::WriteAllText($subOld, ('b' * 2048))
    (Get-Item -LiteralPath $oldFile).LastWriteTime = (Get-Date).AddDays(-3)
    (Get-Item -LiteralPath $subOld).LastWriteTime = (Get-Date).AddDays(-3)
    $outsideImportant = Join-Path $outsideDir 'important-doc.txt'
    [IO.File]::WriteAllText($outsideImportant, 'DO NOT TOUCH')
    (Get-Item -LiteralPath $outsideImportant).LastWriteTime = (Get-Date).AddDays(-10)
    $junction = Join-Path $cache1 'link-outside'
    $junctionCreated = $false
    try {
        New-Item -ItemType Junction -Path $junction -Target $outsideDir -ErrorAction Stop | Out-Null
        $junctionCreated = $true
    } catch { }

    $parents = @($allowedRoot)
    $exact = @($cache1)
    Assert-Throws { Clear-SafeCacheContents -TargetPath $outsideDir -AllowedExactTargets $exact -AllowedParentRoots $parents | Out-Null } '拒绝清理不在精确白名单中的目录'
    Assert-Throws { Clear-SafeCacheContents -TargetPath $env:USERPROFILE -AllowedExactTargets @($env:USERPROFILE) -AllowedParentRoots @('C:\Users') | Out-Null } '拒绝清理用户主目录（受保护路径校验）'

    $cleanRes = Clear-SafeCacheContents -TargetPath $cache1 -AllowedExactTargets $exact -AllowedParentRoots $parents -MinAgeHours 24 -TimeBudgetMs 30000
    Assert-True (-not (Test-Path -LiteralPath $oldFile)) '超过 24 小时的缓存文件被清理'
    Assert-True (Test-Path -LiteralPath $newFile) '新文件按年龄阈值保留'
    Assert-True (-not (Test-Path -LiteralPath $subOld)) '旧子目录内文件被清理'
    Assert-True (Test-Path -LiteralPath $outsideImportant) '符号链接/联接点外部文件绝不被穿透删除'
    Assert-True ($cleanRes.FreedBytes -ge 3000) '统计到正确的释放字节数（>= 3KB）'

    Write-Host '== 2. node_modules 安全检查 =='
    $projA = Join-Path $allowedRoot 'projA'
    Initialize-Directory (Join-Path $projA 'node_modules')
    [IO.File]::WriteAllText((Join-Path $projA 'package.json'), '{"name":"demo"}')
    $nmPath = Join-Path $projA 'node_modules'
    (Get-Item -LiteralPath $nmPath).LastWriteTime = (Get-Date).AddDays(-120)
    $roots = @($allowedRoot)
    $s1 = Get-StaleNodeModuleSafety $nmPath $roots 90
    Assert-True $s1.Safe '有 package.json 且超期 120 天的 node_modules 通过校验'
    (Get-Item -LiteralPath $nmPath).LastWriteTime = (Get-Date).AddDays(-10)
    $s2 = Get-StaleNodeModuleSafety $nmPath $roots 90
    Assert-True (-not $s2.Safe) '仅 10 天未修改的 node_modules 被保护'
    $s3 = Get-StaleNodeModuleSafety $nmPath @($outsideDir) 90
    Assert-True (-not $s3.Safe) '不在允许项目根目录内的路径被拒绝'

    Write-Host '== 3. 工具函数与选项白名单 =='
    Assert-True ((Get-AppBaseName 'Apifox 2.8.59') -eq 'Apifox') '软件基础名解析忽略版本号'
    $norm = ConvertTo-ScheduleOptions ([pscustomobject]@{ dayOfWeek = 'monday'; time = '09:30' })
    Assert-True ($norm.dayOfWeek -eq 'Monday' -and $norm.time -eq '09:30') '周计划时间选项规范化'
    Assert-Throws { ConvertTo-ScheduleOptions ([pscustomobject]@{ dayOfWeek = 'Funday'; time = '25:00' }) | Out-Null } '非法星期与非法时间被拒绝'
    Assert-Throws { Open-SafeSystemTool 'evil-command' | Out-Null } '未在白名单中的系统工具不允许启动'

    Write-Host '== 4. 计划两阶段确认与过期防护（使用临时目录，绝不执行真实维护） =='
    Initialize-Directory (Join-Path $tempData 'plans')
    Assert-Throws { Invoke-PlanPrepare $tempData ([pscustomobject]@{ planId = '..\evil'; items = @() }) $projectRoot | Out-Null } '拒绝路径穿越 planId'
    Assert-Throws { Invoke-PlanPrepare $tempData ([pscustomobject]@{ planId = ('a' * 32); items = @([pscustomobject]@{ kind = 'arbitrary.command'; id = 'x'; options = @{} }) }) $projectRoot | Out-Null } '拒绝白名单之外的任意动作类型'

    $pidValid = ('b' * 32)
    $prep = Invoke-PlanPrepare $tempData ([pscustomobject]@{
        planId = $pidValid; createRestorePoint = $false
        items = @([pscustomobject]@{ kind = 'cleanup'; id = 'user_temp'; options = @{} })
    }) $projectRoot
    Assert-True ($prep.planId -eq $pidValid -and $prep.items.Count -eq 1) '合法清理项目可生成两阶段确认计划文件'
    $planFile = Join-Path $tempData "plans\$pidValid.json"
    Assert-True (Test-Path -LiteralPath $planFile) '计划文件已持久化到 DataDir\plans'

    # 先把计划中的项目设为跳过状态：即便确认校验出现意外缺陷，测试也绝不会触碰真实 %TEMP%
    $planObj = Read-JsonFile -Path $planFile
    $planObj.items[0].enabled = $false
    Write-JsonFile -Path $planFile -Data $planObj

    Assert-Throws { Invoke-PlanExecute $tempData ([pscustomobject]@{ planId = $pidValid; confirmPhrase = '随便' }) $projectRoot | Out-Null } '确认短语错误时拒绝执行任何项目'
    Assert-Throws { Invoke-PlanExecute $tempData ([pscustomobject]@{ planId = ('c' * 32); confirmPhrase = '确认' }) $projectRoot | Out-Null } '不存在的计划 ID 拒绝执行'

    # 将计划过期时间改为过去，验证过期拦截
    Write-JsonFile -Path $planFile -Data $planObj
    Assert-Throws {
        # 单独直接改 expiresAtUtc 并再次调用：因为计划未执行且已过期，会在进入项目循环前抛出异常
        $p2 = Read-JsonFile -Path $planFile
        $p2.expiresAtUtc = [datetime]::UtcNow.AddMinutes(-5).ToString('o')
        Write-JsonFile -Path $planFile -Data $p2
        Invoke-PlanExecute $tempData ([pscustomobject]@{ planId = $pidValid; confirmPhrase = '确认' }) $projectRoot | Out-Null
    } '已过期的计划即使输入正确短语也拒绝执行'
    $afterCheck = Read-JsonFile -Path $planFile
    Assert-True (-not [bool]$afterCheck.executed) '被拒绝的过期计划未标记已执行'

    Write-Host '== 4b. 端到端执行与封存（全部项目预设为禁用跳过，绝不触碰真实系统） =='
    $execPid = ('d' * 32)
    Invoke-PlanPrepare $tempData ([pscustomobject]@{
        planId = $execPid; createRestorePoint = $false
        items = @([pscustomobject]@{ kind = 'cleanup'; id = 'user_temp'; options = @{} })
    }) $projectRoot | Out-Null
    $epFile = Join-Path $tempData "plans\$execPid.json"
    $epObj = Read-JsonFile -Path $epFile
    $epObj.items[0].enabled = $false
    $epObj.items[0].blockReason = '单元测试预设跳过'
    Write-JsonFile -Path $epFile -Data $epObj
    $execRes = Invoke-PlanExecute $tempData ([pscustomobject]@{ planId = $execPid; confirmPhrase = '确认' }) $projectRoot
    $savedPlan = Read-JsonFile -Path $epFile
    Assert-True ($execRes.totals.skipped -eq 1 -and @($execRes.items).Count -eq 1) 'Invoke-PlanExecute 正常返回结果汇总对象'
    Assert-True ([bool]$savedPlan.executed -and @($savedPlan.results).Count -eq 1) '计划执行后已封存 executed=true 且 results 已持久化'
    Assert-Throws { Invoke-PlanExecute $tempData ([pscustomobject]@{ planId = $execPid; confirmPhrase = '确认' }) $projectRoot | Out-Null } '已执行计划不可重复执行（防重放）'

    Write-Host '== 4c. 启动项 StartupApproved 路径必须包含 CurrentVersion =='
    $apprInfo = Get-StartupApprovedInfo 'HKU\S-1-5-21-9999999999-999999999-999999999-9999\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' 'NonExistentTestItem' ''
    Assert-True ($apprInfo.DefaultPath -like '*\CurrentVersion\Explorer\StartupApproved\Run*') 'StartupApproved 默认写入路径包含 CurrentVersion（防止误写到 Windows\\Explorer 伪路径）'

    Write-Host '== 5. 目录读取与备份清单（只读） =='
    $cleanData = Join-Path $tempRoot 'clean-data'
    Initialize-Directory $cleanData
    $bundles = @(Get-BackupBundles $cleanData)
    Assert-True ($bundles.Count -eq 0) '空数据目录读取备份清单为空数组'

    Write-Host '== 6. 每周提醒周期、开机补提醒与「本期不再提醒」逻辑（仅 DryRun 不弹窗） =='
    $remDir = Join-Path $tempRoot 'rem-data'
    Initialize-Directory $remDir
    Write-JsonFile -Path (Join-Path $remDir 'reminder-config.json') -Data ([pscustomobject]@{ enabled = $true; dayOfWeek = 'Sunday'; time = '20:00' })
    $cyc = Get-ReminderCycleInfo 'Sunday' '20:00'
    $now = Get-Date
    Assert-True ($cyc.anchor -le $now -and $cyc.next -gt $now -and ($cyc.next - $cyc.anchor).TotalDays -eq 7) '提醒周期锚点与下一周期计算正确'

    $remScript = Join-Path $projectRoot 'src\Reminder.ps1'
    $dry1 = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $remScript -DataDir $remDir -ProjectRoot $projectRoot -DryRun | Out-String) | ConvertFrom-Json
    Assert-True ($dry1.shouldRemind -eq $true) '启用提醒且本期未体检未静默时应当提醒'

    Set-ReminderSnooze $remDir | Out-Null
    $dry2 = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $remScript -DataDir $remDir -ProjectRoot $projectRoot -DryRun | Out-String) | ConvertFrom-Json
    Assert-True ($dry2.shouldRemind -eq $false) '点击「本期不再提醒」后本期不再提醒'

    Write-JsonFile -Path (Join-Path $remDir 'reminder-state.json') -Data ([pscustomobject]@{ cycleKey = $cyc.anchor.AddDays(-7).ToString('yyyy-MM-dd HH:mm'); dismissed = $true; lastShownAt = '' })
    $dry3 = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $remScript -DataDir $remDir -ProjectRoot $projectRoot -DryRun | Out-String) | ConvertFrom-Json
    Assert-True ($dry3.shouldRemind -eq $true) '进入新一周后旧的「不再提醒」自动失效并恢复提醒'

    Write-JsonFile -Path (Join-Path $remDir 'latest.json') -Data ([pscustomobject]@{ collectedAt = (Get-Date).AddMinutes(1).ToString('yyyy-MM-dd HH:mm:ss') })
    $dry4 = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $remScript -DataDir $remDir -ProjectRoot $projectRoot -DryRun | Out-String) | ConvertFrom-Json
    Assert-True ($dry4.shouldRemind -eq $false) '本周期内完成一次手动体检后自动停止本期提醒'
} finally {
    # 只清理本测试创建的精确临时目录（以 pcm-test- 开头且位于系统 TEMP 下）
    $fullTemp = [IO.Path]::GetFullPath($tempRoot)
    $tempBase = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') + '\pcm-test-'
    if ($fullTemp.StartsWith($tempBase, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $fullTemp)) {
        cmd.exe /c "rmdir /s /q `"$fullTemp`"" 2>$null | Out-Null
    }
}

Write-Host ''
Write-Host "测试汇总：通过 $script:Passed 项，失败 $script:Failed 项。" -ForegroundColor Cyan
if ($script:Failed -gt 0) { exit 1 }
exit 0
