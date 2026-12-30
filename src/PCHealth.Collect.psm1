$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

Import-Module (Join-Path $PSScriptRoot 'PCHealth.Common.psm1')

function Get-ExecutablePathFromCommand([string]$Command) {
    if ([string]::IsNullOrWhiteSpace($Command)) { return '' }
    $s = [Environment]::ExpandEnvironmentVariables($Command.Trim().Trim("'"))
    # 部分系统服务使用内核风格路径 \SystemRoot\System32\...，统一映射到 %WINDIR% 以正确识别为系统二进制
    if ($s.StartsWith('\SystemRoot\', [System.StringComparison]::OrdinalIgnoreCase)) {
        $s = $env:WINDIR + $s.Substring(11)
    }
    if ($s.StartsWith('"')) {
        $end = $s.IndexOf('"', 1)
        if ($end -gt 1) { return $s.Substring(1, $end - 1) }
    }
    $m = [regex]::Match($s, '^(.*?\.exe)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($m.Success) { return $m.Groups[1].Value.Trim() }
    return ($s -split '\s+')[0]
}

function Convert-HivePath([string]$Path) {
    if (-not $Path) { return $Path }
    if ($Path.StartsWith('HKCU\')) { return 'Registry::HKEY_CURRENT_USER\' + $Path.Substring(5) }
    if ($Path.StartsWith('HKLM\')) { return 'Registry::HKEY_LOCAL_MACHINE\' + $Path.Substring(5) }
    if ($Path.StartsWith('HKU\')) { return 'Registry::HKEY_USERS\' + $Path.Substring(4) }
    return $Path
}

function Get-StartupRecommendation([string]$Name, [string]$Command, [bool]$IsSystemPath) {
    $n = $Name.ToLowerInvariant()
    $cmd = $Command.ToLowerInvariant()
    if ($n -eq 'steam') { return [pscustomobject]@{ Impact='high'; Recommendation='disable'; RecommendedDisable=$true; Reason='游戏平台后台常驻，按需启动即可，不影响正常玩游戏' } }
    if ($n -like '*gemini*') { return [pscustomobject]@{ Impact='medium'; Recommendation='disable'; RecommendedDisable=$true; Reason='AI 助手按需打开即可，减少常驻内存' } }
    if ($n -like '*apifox*') { return [pscustomobject]@{ Impact='medium'; Recommendation='disable'; RecommendedDisable=$true; Reason='接口调试助手代理常驻，建议打开 Apifox 时再启动' } }
    if ($n -like 'microsoftedgeautolaunch*') { return [pscustomobject]@{ Impact='medium'; Recommendation='disable'; RecommendedDisable=$true; Reason='Edge 预启动/会话驻留，关闭自启不影响手动打开浏览器' } }
    if ($n -like '*discord*' -or $n -like '*spotify*') { return [pscustomobject]@{ Impact='medium'; Recommendation='disable'; RecommendedDisable=$true; Reason='非工作必需的常驻应用，可按需启动' } }
    if ($n -like '*amdnoisesuppression*') { return [pscustomobject]@{ Impact='low'; Recommendation='optional'; RecommendedDisable=$false; Reason='仅在需要麦克风 AI 降噪时有用，不用可关' } }
    if ($n -eq 'onedrive') { return [pscustomobject]@{ Impact='medium'; Recommendation='optional'; RecommendedDisable=$false; Reason='依赖云同步则保留；不需要实时同步可关闭' } }
    if ($n -eq 'tailscale') { return [pscustomobject]@{ Impact='medium'; Recommendation='optional'; RecommendedDisable=$false; Reason='需要异地组网/远程连接时保留，否则可关' } }
    if ($n -like 'googleupdater*') { return [pscustomobject]@{ Impact='low'; Recommendation='keep'; RecommendedDisable=$false; Reason='负责 Google 系软件后台安全更新，建议保留' } }
    if ($n -eq 'securityhealth') { return [pscustomobject]@{ Impact='low'; Recommendation='keep'; RecommendedDisable=$false; Reason='Windows 安全中心托盘与防护状态入口，保留' } }
    if ($n -like 'rtkaud*' -or $n -like '*realtek*') { return [pscustomobject]@{ Impact='low'; Recommendation='keep'; RecommendedDisable=$false; Reason='声卡驱动相关后台服务，保留以避免音频异常' } }
    if ($n -match 'synaptics|elan|touchpad|igfx|nvidia|amdkmdap' -or $IsSystemPath) { return [pscustomobject]@{ Impact='low'; Recommendation='keep'; RecommendedDisable=$false; Reason='系统或硬件驱动相关组件，保留' } }
    if ($cmd -match 'steam|ubisoft|epicgames') { return [pscustomobject]@{ Impact='medium'; Recommendation='optional'; RecommendedDisable=$false; Reason='游戏平台后台组件，不常玩可关闭自启' } }
    return [pscustomobject]@{ Impact=$(if ($IsSystemPath) { 'low' } else { 'medium' }); Recommendation='optional'; RecommendedDisable=$false; Reason='第三方自启动项；若日常开机后不使用对应软件，可考虑关闭' }
}

function Get-StartupApprovedInfo([string]$Location, [string]$Name, [string]$Command) {
    $candidates = @()
    $defaultPath = $null
    $loc = $Location.ToUpperInvariant()
    if ($loc.StartsWith('HKU\') -or $loc.StartsWith('HKLM\') -or $loc.StartsWith('HKCU\')) {
        $regRun = Convert-HivePath $Location
        if ($regRun -match '(?i)^(.*)\\CurrentVersion\\Run(32)?$') {
            $base = $Matches[1]
            $saBase = $base + '\CurrentVersion\Explorer\StartupApproved'
            $candidates = @(($saBase + '\Run'), ($saBase + '\Run32'))
            $defaultPath = ($saBase + '\Run')
        }
    } else {
        $base = 'Registry::HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
        $candidates = @($base + '\StartupFolder')
        $defaultPath = ($base + '\StartupFolder')
    }
    $nameCandidates = @($Name)
    if ($loc -notlike 'HK*') {
        # 启动文件夹的 StartupApproved 值名通常是快捷方式完整文件名（如 xxx.lnk），与任务管理器保持一致
        $leaf = Split-Path -Leaf $Name
        $baseNoExt = [System.IO.Path]::GetFileNameWithoutExtension($leaf)
        $nameCandidates = @($leaf, ($baseNoExt + '.lnk'), $baseNoExt) | Select-Object -Unique
    }
    foreach ($cp in $candidates) {
        try {
            if (Test-Path -LiteralPath $cp) {
                $item = Get-Item -LiteralPath $cp
                $allNames = $item.GetValueNames()
                $hit = $nameCandidates | Where-Object { $allNames -contains $_ } | Select-Object -First 1
                if ($hit) {
                    $bytes = [byte[]]$item.GetValue([string]$hit, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                    if ($bytes -and $bytes.Length -gt 0) {
                        $enabled = ($bytes[0] -eq 2 -or $bytes[0] -eq 6)
                        return [pscustomobject]@{ Found=$true; Enabled=$enabled; EnabledKnown=$true; Path=$cp; ValueName=[string]$hit; Bytes=$bytes; DefaultPath=$defaultPath }
                    }
                }
            }
        } catch { }
    }
    return [pscustomobject]@{ Found=$false; Enabled=$true; EnabledKnown=$false; Path=$defaultPath; ValueName=$Name; Bytes=$null; DefaultPath=$defaultPath }
}

function Get-StartupData([string]$DataDir) {
    $items = New-Object System.Collections.ArrayList
    $seenQuarantine = @{}
    foreach ($s in @(Get-CimInstance Win32_StartupCommand -ErrorAction SilentlyContinue)) {
        $name = [string]$s.Name
        $cmd = [string]$s.Command
        $loc = [string]$s.Location
        $exe = Get-ExecutablePathFromCommand $cmd
        $isSystemPath = ($exe -and $exe.StartsWith($env:WINDIR, [System.StringComparison]::OrdinalIgnoreCase) -and $name -notlike 'MicrosoftEdge*')
        $isFolder = ($loc -match 'Startup' -and $cmd -match '\.(lnk|bat|cmd|exe|vbs|ps1)$' -and $loc -notlike 'HK*')
        $appr = Get-StartupApprovedInfo $loc $name $cmd
        $enabled = $appr.Enabled
        $meta = Get-StartupRecommendation $name $cmd $isSystemPath
        $id = Get-ShortHash "$loc|$name"
        $curSid = ([Security.Principal.WindowsIdentity]::GetCurrent()).User.Value
        $needsAdmin = ($loc.StartsWith('HKLM\', [System.StringComparison]::OrdinalIgnoreCase))
        if ($loc -like 'HKU\S-1-5-*' -and $loc -notlike "HKU\$curSid\SOFTWARE\Microsoft\Windows\CurrentVersion\Run*") { $needsAdmin = $true }
        if ($isFolder -and $cmd.StartsWith($env:ProgramData, [System.StringComparison]::OrdinalIgnoreCase)) { $needsAdmin = $true }
        [void]$items.Add([pscustomobject]@{
            id = $id; name = $name; command = $cmd; location = $loc; user = [string]$s.User
            registryPath = $(if ($loc -like 'HK*') { Convert-HivePath $loc } else { $null })
            valueName = $appr.ValueName; isFolderItem = $isFolder; enabled = $enabled
            requiresAdmin = $needsAdmin
            enabledKnown = $appr.EnabledKnown; approvedPath = $appr.Path
            impact = $meta.Impact; recommendation = $meta.Recommendation
            recommendedDisable = $meta.RecommendedDisable; reason = $meta.Reason
            isSystemPath = $isSystemPath; quarantined = $false
            actionKind = 'startup.disable'; actionId = $id
        })
    }
    $quarantined = @(Get-QuarantinedStartupRecords $DataDir)
    foreach ($q in $quarantined) {
        if (Test-Path -LiteralPath $q.originalPath) { continue }
        $seenQuarantine[$q.id] = $true
        [void]$items.Add([pscustomobject]@{
            id = $q.id; name = $q.name; command = $q.originalPath; location = '已隔离的启动文件夹项'
            user = $env:USERNAME; registryPath = $null; valueName = $q.name; isFolderItem = $true
            enabled = $false; enabledKnown = $true; approvedPath = $null; requiresAdmin = $false
            impact = 'medium'; recommendation = 'optional'; recommendedDisable = $false
            reason = '此前通过维护中心从启动文件夹移出，可随时恢复'
            isSystemPath = $false; quarantined = $true
            actionKind = 'startup.enable'; actionId = $q.id
        })
    }
    $sorted = @($items | Sort-Object @{e={if($_.enabled){0}else{1}}}, @{e={switch($_.impact){'high'{0}'medium'{1}default{2}}}}, name)
    return [pscustomobject]@{
        items = $sorted
        totalCount = $sorted.Count
        enabledCount = @($sorted | Where-Object { $_.enabled }).Count
        disabledCount = @($sorted | Where-Object { -not $_.enabled }).Count
        recommendedDisableCount = @($sorted | Where-Object { $_.enabled -and $_.recommendedDisable }).Count
    }
}

function Get-ServiceRecommendation([string]$Name, [string]$DisplayName, [string]$PathName, [string]$StartMode, [bool]$IsSystemBinary) {
    $s = "$Name $DisplayName $PathName".ToLowerInvariant()
    if ($PathName -match 'DriverStore' -or $s -match 'rtk|realtek|nvidia|nvcontainer|amdkmdap|amd external|intel.*(graphics|wifi|wireless)|audio') {
        return [pscustomobject]@{ Category='driver'; Recommendation='keep'; RecommendedManual=$false; SafeToManual=$false; Reason='显卡/声卡/芯片组驱动相关服务，不建议改为手动' }
    }
    if ($Name -like 'GoogleUpdater*' -or $s -like '*googleupdate*') {
        return [pscustomobject]@{ Category='updater'; Recommendation='keep'; RecommendedManual=$false; SafeToManual=$true; Reason='Google 软件自动更新服务，建议保留' }
    }
    if ($Name -match '^(edgeupdate|edgeupdatem)$' -or $s -like '*microsoft*edgeupdate*') {
        return [pscustomobject]@{ Category='updater'; Recommendation='optional'; RecommendedManual=$false; SafeToManual=$true; Reason='Edge 更新服务；改为手动后会在浏览器更新时按需触发' }
    }
    if ($s -match 'ubisoft|steam|epic|adobe.*update|apifox') {
        return [pscustomobject]@{ Category='app_background'; Recommendation='optional'; RecommendedManual=$true; SafeToManual=$true; Reason='应用/游戏平台后台服务，可设为手动（不自动拉起，按需启动）' }
    }
    if (-not $IsSystemBinary -and $StartMode -eq 'Auto') {
        return [pscustomobject]@{ Category='third_party'; Recommendation='optional'; RecommendedManual=$false; SafeToManual=$true; Reason='第三方自动服务；确认不是常用软件核心功能后可改为手动' }
    }
    return [pscustomobject]@{ Category='system'; Recommendation='keep'; RecommendedManual=$false; SafeToManual=$false; Reason='系统服务，保持默认' }
}

function Get-ServiceData {
    $all = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue)
    $list = New-Object System.Collections.ArrayList
    foreach ($sv in $all) {
        $exec = Get-ExecutablePathFromCommand ([string]$sv.PathName)
        $isSysBin = ($exec -and $exec.StartsWith($env:WINDIR, [System.StringComparison]::OrdinalIgnoreCase))
        $isThird = (-not $isSysBin) -or ([string]$sv.PathName -match 'DriverStore')
        if (-not $isThird) { continue }
        $meta = Get-ServiceRecommendation ([string]$sv.Name) ([string]$sv.DisplayName) ([string]$sv.PathName) ([string]$sv.StartMode) $isSysBin
        [void]$list.Add([pscustomobject]@{
            id = [string]$sv.Name; name = [string]$sv.Name; displayName = [string]$sv.DisplayName
            state = [string]$sv.State; startMode = [string]$sv.StartMode; processId = [int]$sv.ProcessId
            pathName = [string]$sv.PathName; executable = $exec; startName = [string]$sv.StartName
            description = [string]$sv.Description; category = $meta.Category
            recommendation = $meta.Recommendation; recommendedManual = $meta.RecommendedManual
            safeToManual = $meta.SafeToManual; reason = $meta.Reason
        })
    }
    return [pscustomobject]@{
        items = @($list | Sort-Object @{e={if($_.startMode -eq 'Auto'){0}else{1}}}, @{e={if($_.state -eq 'Running'){0}else{1}}}, name)
        totalCount = $all.Count
        autoCount = @($all | Where-Object { $_.StartMode -eq 'Auto' }).Count
        thirdPartyAutoCount = @($list | Where-Object { $_.startMode -eq 'Auto' }).Count
        thirdPartyAutoRunningCount = @($list | Where-Object { $_.startMode -eq 'Auto' -and $_.state -eq 'Running' }).Count
    }
}

function Get-TaskRecommendation([string]$FullName, [string]$Exec, [string]$ArgsText, [bool]$IsMicrosoft) {
    $s = "$FullName $Exec $ArgsText".ToLowerInvariant()
    if ($IsMicrosoft) { return [pscustomobject]@{ Category='system'; Recommendation='keep'; RecommendedDisable=$false; SafeToDisable=$false; Reason='Windows 系统计划任务，保持默认' } }
    if ($s -match 'ubisoft') { return [pscustomobject]@{ Category='game_background'; Recommendation='optional'; RecommendedDisable=$false; SafeToDisable=$true; Reason='游戏平台后台更新，不玩该平台游戏可禁用' } }
    if ($s -match 'amdinstalllauncher|amdlinkupdate') { return [pscustomobject]@{ Category='vendor_extra'; Recommendation='optional'; RecommendedDisable=$false; SafeToDisable=$true; Reason='AMD 软件后台安装/推广更新组件，驱动更新仍可在 AMD 软件内手动检查' } }
    if ($s -match 'platform_experiences_helper') {
        if ($s -match 'metrics') { return [pscustomobject]@{ Category='vendor_metrics'; Recommendation='optional'; RecommendedDisable=$false; SafeToDisable=$true; Reason='Edge 相关体验指标后台上传任务，可按需禁用' } }
        return [pscustomobject]@{ Category='vendor_extra'; Recommendation='keep'; RecommendedDisable=$false; SafeToDisable=$true; Reason='Edge 平台体验辅助任务，非必要无需改动' }
    }
    if ($s -match 'googleupdater') { return [pscustomobject]@{ Category='updater'; Recommendation='keep'; RecommendedDisable=$false; SafeToDisable=$true; Reason='Google 软件更新检查，建议保留' } }
    if ($s -match 'nvidia|oneDrive') { return [pscustomobject]@{ Category='vendor_updater'; Recommendation='keep'; RecommendedDisable=$false; SafeToDisable=$true; Reason='驱动或云同步更新相关任务，按需保留' } }
    return [pscustomobject]@{ Category='other_third_party'; Recommendation='optional'; RecommendedDisable=$false; SafeToDisable=$true; Reason='非系统路径的后台计划任务，可按软件用途决定是否禁用' }
}

function Get-TaskData {
    $all = @(Get-ScheduledTask -ErrorAction SilentlyContinue)
    $list = New-Object System.Collections.ArrayList
    foreach ($t in $all) {
        $a = @($t.Actions)[0]
        $exec = if ($a) { [Environment]::ExpandEnvironmentVariables([string]$a.Execute) } else { '' }
        $arg = if ($a) { [string]$a.Arguments } else { '' }
        $tp = [string]$t.TaskPath
        $tn = [string]$t.TaskName
        $full = $tp + $tn
        $execClean = $exec.Trim('"')
        $isMs = ($tp.StartsWith('\Microsoft\') -or $tp.StartsWith('\SoftLanding\') -or $t.Author -match 'Microsoft' -or ($execClean -and $execClean.StartsWith($env:WINDIR + '\', [System.StringComparison]::OrdinalIgnoreCase)))
        if ($isMs) { continue }
        $meta = Get-TaskRecommendation $full $exec $arg $isMs
        $triggers = @($t.Triggers | ForEach-Object { $_.CimClass.CimClassName -replace 'MSFT_Task|Trigger', '' } | Select-Object -Unique) -join ', '
        [void]$list.Add([pscustomobject]@{
            id = $full; taskPath = $tp; taskName = $tn; fullName = $full
            state = [string]$t.State; enabled = ([string]$t.State -ne 'Disabled')
            author = [string]$t.Author; execute = $exec; arguments = $arg
            triggers = $triggers; userId = [string]$t.Principal.UserId
            category = $meta.Category; recommendation = $meta.Recommendation
            recommendedDisable = $meta.RecommendedDisable; safeToDisable = $meta.SafeToDisable
            reason = $meta.Reason
        })
    }
    return [pscustomobject]@{
        items = @($list | Sort-Object @{e={if($_.enabled){0}else{1}}}, fullName)
        totalSystemTasks = $all.Count
        thirdPartyCount = $list.Count
        thirdPartyEnabledCount = @($list | Where-Object { $_.enabled }).Count
    }
}

function Get-SoftwareData {
    $paths = @(
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $raw = @(Get-ItemProperty $paths -ErrorAction SilentlyContinue | Where-Object {
        $_.DisplayName -and $_.SystemComponent -ne 1 -and -not $_.ParentKeyName
    })
    $items = @($raw | ForEach-Object {
        $regPath = ([string]$_.PSPath) -replace '^.*Registry::', ''
        $sizeMB = 0
        try { if ($_.EstimatedSize) { $sizeMB = [math]::Round(([double]$_.EstimatedSize) / 1024, 1) } } catch { }
        [pscustomobject]@{
            id = $regPath; name = ([string]$_.DisplayName).Trim(); version = [string]$_.DisplayVersion
            publisher = [string]$_.Publisher; installDate = [string]$_.InstallDate; sizeMB = $sizeMB
            installLocation = [string]$_.InstallLocation; uninstallString = [string]$_.UninstallString
            baseName = (Get-AppBaseName ([string]$_.DisplayName))
        }
    } | Sort-Object name -Unique)
    $bloatRegex = '(?i)TikTok|CandyCrush|BubbleWitch|RoyalMatch|Disney|SpotifyAB|Facebook|Instagram|King\.com'
    $bloat = New-Object System.Collections.ArrayList
    foreach ($p in @(Get-AppxPackage -ErrorAction SilentlyContinue)) {
        if ($p.Name -match $bloatRegex) {
            [void]$bloat.Add([pscustomobject]@{ id = [string]$p.PackageFullName; name = [string]$p.Name; publisher = [string]$p.Publisher; version = [string]$p.Version })
        }
    }
    return [pscustomobject]@{
        items = $items; count = $items.Count
        totalEstimatedMB = [math]::Round((($items | Measure-Object -Property sizeMB -Sum).Sum), 1)
        bloatAppx = @($bloat)
    }
}

function Get-MemoryHardwareData {
    $cs = Get-CimInstance Win32_ComputerSystem
    $os = Get-CimInstance Win32_OperatingSystem
    $totalGB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 2)
    $availGB = [math]::Round($os.FreePhysicalMemory / 1MB, 2)
    $commitLimitGB = [math]::Round($os.TotalVirtualMemorySize / 1MB, 2)
    $commitFreeGB = [math]::Round($os.FreeVirtualMemory / 1MB, 2)
    $commitUsedGB = [math]::Round($commitLimitGB - $commitFreeGB, 2)
    $mc = Get-Process -Name 'Memory Compression' -ErrorAction SilentlyContinue
    $compressedMB = 0
    if ($mc) { $compressedMB = [math]::Round((($mc | Measure-Object WorkingSet64 -Sum).Sum) / 1MB, 0) }
    $mods = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction SilentlyContinue | ForEach-Object {
        [pscustomobject]@{ locator=[string]$_.DeviceLocator; capacityGB=[math]::Round($_.Capacity/1GB,1); speed=[int]$_.Speed; configuredSpeed=[int]$_.ConfiguredClockSpeed; manufacturer=[string]$_.Manufacturer; partNumber=([string]$_.PartNumber).Trim() }
    })
    $arr = Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction SilentlyContinue | Select-Object -First 1
    $slotsTotal = if ($arr) { [int]$arr.MemoryDevices } else { $mods.Count }
    $maxGB = if ($arr -and $arr.MaxCapacityEx) { [math]::Round([double]$arr.MaxCapacityEx / 1MB, 0) } elseif ($arr -and $arr.MaxCapacity) { [math]::Round([double]$arr.MaxCapacity / 1MB, 0) } else { 0 }
    $upgradeAdvice = ''
    if ($totalGB -le 18) {
        if ($slotsTotal -ge 2 -and $mods.Count -eq 2) {
            $upgradeAdvice = "当前为 $($mods.Count)×$($mods[0].capacityGB)GB 双通道内存，共 $slotsTotal 个插槽（系统报告最大约 $maxGB GB）。若经常同时开 Cocos/IDEA/VS Code 与多个 AI 工具，建议成对更换为 2×16GB 同规格 SO-DIMM 升级到 32GB，保持双通道。"
        } elseif ($slotsTotal -gt $mods.Count) {
            $upgradeAdvice = "当前有 $($mods.Count) 个插槽已用、共 $slotsTotal 个插槽。可按现有内存频率/容量同规格加装内存，优先组成对称双通道。"
        } else {
            $upgradeAdvice = '内存容量偏紧；插槽升级空间有限时，建议减少同时开启的大型 IDE / Electron 应用，或确认轻薄本是否板载内存。'
        }
    } else {
        $upgradeAdvice = "物理内存 ${totalGB}GB，容量相对宽裕；仍需关注同时常驻的大型 IDE 与 AI 客户端数量。"
    }
    return [pscustomobject]@{
        totalGB = $totalGB; availableGB = $availGB; availablePercent = [math]::Round(($availGB / [math]::Max($totalGB, 1)) * 100, 1)
        usedPercent = [math]::Round((($totalGB - $availGB) / [math]::Max($totalGB, 1)) * 100, 1)
        commitUsedGB = $commitUsedGB; commitLimitGB = $commitLimitGB; commitPercent = [math]::Round(($commitUsedGB / [math]::Max($commitLimitGB, 1)) * 100, 1)
        compressedMB = $compressedMB; modules = $mods; slotsTotal = $slotsTotal; slotsUsed = $mods.Count; maxCapacityGB = $maxGB
        upgradeAdvice = $upgradeAdvice
    }
}


function Read-InventoryCache([string]$DataDir, [string]$Key, [double]$MaxAgeHours, [scriptblock]$Producer, [bool]$ForceRefresh = $false) {
    $cachePath = Join-Path $DataDir 'inventory-cache.json'
    $all = Read-JsonFile -Path $cachePath -Default $null
    if ($null -eq $all) { $all = [pscustomobject]@{} }
    if (-not $ForceRefresh -and ($all.PSObject.Properties[$Key])) {
        $entry = $all.PSObject.Properties[$Key].Value
        try {
            if (((Get-Date) - [datetime]$entry.timestamp).TotalHours -lt $MaxAgeHours) { return @($entry.data) }
        } catch { }
    }
    $fresh = @(& $Producer)
    $prop = [pscustomobject]@{ timestamp = (Get-Date).ToString('o'); data = $fresh }
    if ($all.PSObject.Properties[$Key]) { $all.PSObject.Properties[$Key].Value = $prop } else { $all | Add-Member -NotePropertyName $Key -NotePropertyValue $prop }
    Write-JsonFile -Path $cachePath -Data $all -Depth 10
    return $fresh
}

function Get-PerformanceData([int64]$CompressedMB) {
    $cpu1 = @{}
    foreach ($p in Get-Process -ErrorAction SilentlyContinue) {
        try { $cpu1[[int]$p.Id] = [double]$p.CPU } catch { }
    }
    $osSamples = @([math]::Round((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1KB, 0))
    $cpuSample = @(0)
    Start-Sleep -Milliseconds 1500
    $p2 = @(Get-Process -ErrorAction SilentlyContinue)
    $osSamples += [math]::Round((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1KB, 0)
    $procCount = $p2.Count
    $cpuLoad = 0
    try {
        $procs = Get-CimInstance Win32_Processor
        $cpuLoad = [math]::Round((($procs | Measure-Object LoadPercentage -Average).Average), 1)
    } catch { }
    $groups = $p2 | Group-Object ProcessName | ForEach-Object {
        $ws = 0; $priv = 0; $dCpu = 0.0
        foreach ($pr in $_.Group) {
            try { $ws += $pr.WorkingSet64; $priv += $pr.PrivateMemorySize64 } catch { }
            if ($cpu1.ContainsKey([int]$pr.Id)) { try { $dCpu += [math]::Max(0, ([double]$pr.CPU - $cpu1[[int]$pr.Id])) } catch { } }
        }
        $cpuPct = [math]::Round(($dCpu / 1.5 / [Environment]::ProcessorCount) * 100, 1)
        $hasWin = @($_.Group | Where-Object { $_.MainWindowHandle -ne 0 }).Count -gt 0
        $pids = @($_.Group | ForEach-Object { [int]$_.Id })
        [pscustomobject]@{ name=$_.Name; processCount=$_.Count; workingSetMB=[math]::Round($ws/1MB,0); privateMB=[math]::Round($priv/1MB,0); cpuPercent=$cpuPct; hasWindow=$hasWin; pids=$pids }
    }
    $topMem = @($groups | Sort-Object workingSetMB -Descending | Select-Object -First 15 | ForEach-Object {
        $path = ''
        foreach ($pidItem in $_.pids) { try { $gp = Get-Process -Id $pidItem -ErrorAction Stop; if ($gp.Path) { $path = $gp.Path; break } } catch { } }
        [pscustomobject]@{ name=$_.name; processCount=$_.processCount; workingSetMB=$_.workingSetMB; privateMB=$_.privateMB; cpuPercent=$_.cpuPercent; hasWindow=$_.hasWindow; pids=$_.pids; path=$path }
    })
    $topCpu = @($groups | Where-Object { $_.name -notin @('Idle', 'System') -and $_.cpuPercent -gt 0 } | Sort-Object cpuPercent -Descending | Select-Object -First 10)
    $closable = New-Object System.Collections.ArrayList
    $windowProcs = @($p2 | Where-Object { $_.MainWindowHandle -ne 0 -and $_.ProcessName -notin @('explorer', 'TextInputHost', 'ShellExperienceHost', 'ApplicationFrameHost', 'SecurityHealthSystray') } | Sort-Object WorkingSet64 -Descending | Select-Object -First 20)
    foreach ($wp in $windowProcs) {
        [void]$closable.Add([pscustomobject]@{
            id = [string]$wp.Id; pid = [int]$wp.Id; processName = $wp.ProcessName
            windowTitle = $(if ($wp.MainWindowTitle.Length -gt 90) { $wp.MainWindowTitle.Substring(0,90) + '…' } else { $wp.MainWindowTitle })
            workingSetMB = [math]::Round($wp.WorkingSet64 / 1MB, 0)
        })
    }
    $cpuModel = Get-CimInstance Win32_Processor | Select-Object -First 1
    return [pscustomobject]@{
        cpu = [pscustomobject]@{
            name = $(if ($cpuModel) { ([string]$cpuModel.Name).Trim() } else { 'Unknown' })
            physicalCores = $(if ($cpuModel) { [int]$cpuModel.NumberOfCores } else { 0 })
            logicalProcessors = [Environment]::ProcessorCount
            maxClockMHz = $(if ($cpuModel) { [int]$cpuModel.MaxClockSpeed } else { 0 })
            currentClockMHz = $(if ($cpuModel) { [int]$cpuModel.CurrentClockSpeed } else { 0 })
            loadPercent = $cpuLoad
        }
        memorySamplesMB = $osSamples
        processCount = $procCount
        topMemory = $topMem
        topCpu = $topCpu
        closableApps = @($closable)
    }
}

function Get-DisksData([string]$DataDir = (Get-DefaultDataDir), [bool]$ForceRefresh = $false) {
    $logical = @(Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction SilentlyContinue | ForEach-Object {
        $total = [double]$_.Size; $free = [double]$_.FreeSpace
        [pscustomobject]@{ drive=$_.DeviceID; label=[string]$_.VolumeName; fs=[string]$_.FileSystem; totalGB=[math]::Round($total/1GB,1); freeGB=[math]::Round($free/1GB,1); usedGB=[math]::Round(($total-$free)/1GB,1); freePercent=$(if($total -gt 0){[math]::Round($free/$total*100,1)}else{0}) }
    })
    $physical = Read-InventoryCache $DataDir 'physicalDisks' 24 {
    $plist = New-Object System.Collections.ArrayList
    foreach ($pd in @(Get-PhysicalDisk -ErrorAction SilentlyContinue)) {
        $rel = $null
        try { $rel = $pd | Get-StorageReliabilityCounter -ErrorAction Stop } catch { }
        [void]$plist.Add([pscustomobject]@{
            friendlyName = [string]$pd.FriendlyName; mediaType = [string]$pd.MediaType; busType = [string]$pd.BusType
            sizeGB = [math]::Round([double]$pd.Size / 1GB, 1); healthStatus = [string]$pd.HealthStatus
            operationalStatus = ($pd.OperationalStatus -join ',')
            temperatureC = $(if ($rel) { [int]$rel.Temperature } else { $null })
            wear = $(if ($rel) { [int]$rel.Wear } else { $null })
            powerOnHours = $(if ($rel) { [double]$rel.PowerOnHours } else { $null })
            readErrors = $(if ($rel) { [double]$rel.ReadErrorsTotal } else { $null })
            writeErrors = $(if ($rel) { [double]$rel.WriteErrorsTotal } else { $null })
        })
    }
    return @($plist)
    } $ForceRefresh
    return [pscustomobject]@{ logical = $logical; physical = @($physical) }
}

function Get-PowerData {
    $activeOut = & powercfg.exe /getactivescheme 2>&1 | Out-String
    $activeGuid = ''
    $activeName = ''
    if ($activeOut -match '([0-9a-fA-F-]{36})\s*\(([^)]+)\)') { $activeGuid = $Matches[1]; $activeName = $Matches[2].Trim() }
    $schemes = New-Object System.Collections.ArrayList
    $listOut = & powercfg.exe /list 2>&1 | Out-String
    foreach ($line in ($listOut -split "`r?`n")) {
        if ($line -match '([0-9a-fA-F-]{36})\s*\(([^)]+)\)') {
            [void]$schemes.Add([pscustomobject]@{ guid=$Matches[1]; name=$Matches[2].Trim(); isActive=($Matches[1] -eq $activeGuid) })
        }
    }
    $cs = Get-CimInstance Win32_ComputerSystem
    $pfUsage = @(Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject]@{ name=[string]$_.Name; allocatedMB=[int]$_.AllocatedBaseSize; currentUsageMB=[int]$_.CurrentUsage; peakUsageMB=[int]$_.PeakUsage } })
    $gm = Get-RegistryValueSafe 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled' 1
    $gdvr = Get-RegistryValueSafe 'HKCU:\System\GameConfigStore' 'GameDVR_Enabled' 1
    $gdvrApp = Get-RegistryValueSafe 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled' 1
    $hags = Get-RegistryValueSafe 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' 'HwSchMode' 0
    return [pscustomobject]@{
        activeSchemeName = $activeName; activeSchemeGuid = $activeGuid; schemes = @($schemes)
        pagefileAutoManaged = [bool]$cs.AutomaticManagedPagefile; pagefiles = $pfUsage
        gameModeEnabled = ([int]$gm -ne 0); gameDvrEnabled = ([int]$gdvr -ne 0 -and [int]$gdvrApp -ne 0)
        hagsEnabled = ([int]$hags -eq 2)
    }
}

function Get-GpuData {
    return @((Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | ForEach-Object {
        [pscustomobject]@{
            name = [string]$_.Name; driverVersion = [string]$_.DriverVersion; driverDate = $(try { if ($_.DriverDate) { ([Management.ManagementDateTimeConverter]::ToDateTime($_.DriverDate)).ToString('yyyy-MM-dd') } else { '' } } catch { '' })
            adapterRamGB = $(if ($_.AdapterRAM) { [math]::Round(([double]$_.AdapterRAM)/1GB, 1) } else { $null })
            currentHorizontal = [int]$_.CurrentHorizontalResolution; currentVertical = [int]$_.CurrentVerticalResolution
            refreshRate = [int]$_.CurrentRefreshRate; status = [string]$_.Status; pnpDeviceId = [string]$_.PNPDeviceID
        }
    }))
}

function Get-CacheDefinitions {
    # 快速定义与实时受阻状态（不遍历文件夹统计体积，约几十毫秒；供预览刷新状态和执行阶段上下文使用）
    $runningNames = @{}
    foreach ($p in Get-Process -ErrorAction SilentlyContinue) { $runningNames[$p.ProcessName.ToLowerInvariant()] = $true }
    $defs = New-Object System.Collections.ArrayList
    $npmPaths = @("$env:LOCALAPPDATA\npm-cache", "$env:APPDATA\npm-cache") | Where-Object { Test-Path -LiteralPath $_ }
    if ($npmPaths.Count -eq 0) { $npmPaths = @("$env:LOCALAPPDATA\npm-cache") }

    $browserPaths = { param($base)
        $out = @()
        if (Test-Path -LiteralPath $base) {
            foreach ($prof in Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile *' }) {
                foreach ($sub in @('Cache', 'Code Cache', 'GPUCache')) {
                    $p = Join-Path $prof.FullName $sub
                    if (Test-Path -LiteralPath $p) { $out += $p }
                }
            }
        }
        return $out
    }

    $defs.Add([pscustomobject]@{ id='user_temp'; group='系统临时与日志'; name='用户临时文件'; paths=@($env:TEMP); minAgeHours=24; safety='safe'; cleanable=$true; method='files'; blockProcesses=@(); description='当前用户 %TEMP% 中超过 24 小时的临时文件，正在使用的文件会自动跳过。'; impactNote='不影响个人文档' }) | Out-Null
    $defs.Add([pscustomobject]@{ id='windows_temp'; group='系统临时与日志'; name='Windows 临时目录'; paths=@("$env:WINDIR\Temp"); minAgeHours=24; safety='safe'; cleanable=$true; method='files'; blockProcesses=@(); description='系统临时目录中超过 24 小时且当前用户有权限删除的文件；非管理员运行时部分系统文件会跳过。'; impactNote='可能需要管理员权限才能彻底清理' }) | Out-Null
    $defs.Add([pscustomobject]@{ id='dumps_user'; group='系统临时与日志'; name='应用崩溃转储文件'; paths=@("$env:LOCALAPPDATA\CrashDumps"); minAgeHours=24; safety='safe'; cleanable=$true; method='files'; blockProcesses=@(); description='应用异常退出留下的 .dmp 转储；若正在排查崩溃问题请先保留。'; impactNote='排查崩溃所需的转储将被删除' }) | Out-Null
    $defs.Add([pscustomobject]@{ id='wer_reports'; group='系统临时与日志'; name='Windows 错误报告归档'; paths=@("$env:ProgramData\Microsoft\Windows\WER\ReportArchive", "$env:ProgramData\Microsoft\Windows\WER\ReportQueue"); minAgeHours=24; safety='safe'; cleanable=$true; method='files'; blockProcesses=@(); description='已上报或排队的 Windows 错误报告缓存。'; impactNote='仅清理有权限访问的报告文件' }) | Out-Null
    $defs.Add([pscustomobject]@{ id='directx_cache'; group='图形与浏览器缓存'; name='DirectX 着色器缓存'; paths=@("$env:LOCALAPPDATA\D3DSCache"); minAgeHours=24; safety='safe'; cleanable=$true; method='files'; blockProcesses=@(); description='显卡着色器缓存，删除后下次启动游戏/3D 软件会重新编译少量着色器（首次启动可能略慢）。'; impactNote='首次运行 3D 应用可能重新生成着色器' }) | Out-Null
    $edgeP = & $browserPaths "$env:LOCALAPPDATA\Microsoft\Edge\User Data"
    if ($edgeP.Count -gt 0) {
        $defs.Add([pscustomobject]@{ id='edge_cache'; group='图形与浏览器缓存'; name='Edge 浏览器缓存'; paths=@($edgeP); minAgeHours=24; safety='safe'; cleanable=$true; method='files'; blockProcesses=@('msedge'); description='仅清理网页缓存、代码缓存与 GPU 缓存，不触碰 Cookie、密码、收藏夹或浏览记录。'; impactNote='下次打开网页会重新下载少量静态资源' }) | Out-Null
    }
    $chromeP = & $browserPaths "$env:LOCALAPPDATA\Google\Chrome\User Data"
    if ($chromeP.Count -gt 0) {
        $defs.Add([pscustomobject]@{ id='chrome_cache'; group='图形与浏览器缓存'; name='Chrome 浏览器缓存'; paths=@($chromeP); minAgeHours=24; safety='safe'; cleanable=$true; method='files'; blockProcesses=@('chrome'); description='仅清理 Cache / Code Cache / GPUCache，不清理登录状态与个人资料。'; impactNote='下次打开网页会重新下载少量静态资源' }) | Out-Null
    }
    $defs.Add([pscustomobject]@{ id='npm_cache'; group='开发环境缓存'; name='npm 缓存'; paths=@($npmPaths); minAgeHours=0; safety='safe'; cleanable=$true; method='native'; exe='npm.cmd'; nativeArgs=@('cache', 'clean', '--force'); description='npm 包下载缓存，清理后安装依赖会重新下载缺失包，不会删除项目内 node_modules。'; impactNote='下次 npm install 可能多花下载时间' }) | Out-Null
    $defs.Add([pscustomobject]@{ id='pip_cache'; group='开发环境缓存'; name='pip 缓存'; paths=@("$env:LOCALAPPDATA\pip\cache"); minAgeHours=0; safety='safe'; cleanable=$true; method='native'; exe='python.exe'; nativeArgs=@('-m', 'pip', 'cache', 'purge'); description='pip 下载的 wheel / 源码包缓存，使用官方 pip cache purge 清理。'; impactNote='后续安装包需要重新下载' }) | Out-Null
    $pnpmStore = "$env:LOCALAPPDATA\pnpm\store"
    $pnpmExe = Get-Command pnpm.cmd, pnpm.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ((Test-Path -LiteralPath $pnpmStore) -or $pnpmExe) {
        $defs.Add([pscustomobject]@{ id='pnpm_store'; group='开发环境缓存'; name='pnpm 内容寻址存储'; paths=@($pnpmStore); minAgeHours=0; safety='caution'; cleanable=[bool]$pnpmExe; method='native'; exe='pnpm.cmd'; nativeArgs=@('store', 'prune'); blockProcesses=@(); description='使用官方 pnpm store prune 移除未被任何项目引用的包文件；绝不直接删除存储目录（硬链接会破坏现有项目）。'; impactNote='需要 pnpm CLI 可用；被项目引用的包不会删除' }) | Out-Null
    }
    $yarnCache = "$env:LOCALAPPDATA\Yarn\Cache"
    $yarnExe = Get-Command yarn.cmd, yarn.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ((Test-Path -LiteralPath $yarnCache) -and $yarnExe) {
        $defs.Add([pscustomobject]@{ id='yarn_cache'; group='开发环境缓存'; name='Yarn 缓存'; paths=@($yarnCache); minAgeHours=0; safety='safe'; cleanable=$true; method='native'; exe='yarn.cmd'; nativeArgs=@('cache', 'clean'); blockProcesses=@(); description='使用 yarn cache clean 清理离线包缓存。'; impactNote='下次安装依赖会重新下载' }) | Out-Null
    }
    # 仅展示、不自动清理的开发缓存
    $readonlyCaches = @(
        @{ id='nuget_pkgs'; name='NuGet 全局包目录'; path="$env:USERPROFILE\.nuget\packages"; note='可运行 dotnet nuget locals all --clear 清理，下次还原包时重新下载' },
        @{ id='gradle_caches'; name='Gradle 依赖与构建缓存'; path="$env:USERPROFILE\.gradle\caches"; note='清理后首次 Gradle 构建会重新下载依赖，建议确认无正在运行的构建' },
        @{ id='maven_repo'; name='Maven 本地仓库'; path="$env:USERPROFILE\.m2\repository"; note='体积通常较大，清理后构建需重新下载全部依赖' },
        @{ id='hf_cache'; name='HuggingFace 模型缓存'; path="$env:USERPROFILE\.cache\huggingface"; note='AI 模型文件体积大，请确认不再使用对应模型后手动处理' },
        @{ id='torch_cache'; name='PyTorch 模型缓存'; path="$env:USERPROFILE\.cache\torch"; note='预训练权重缓存，删除后重新下载需要网络与时间' },
        @{ id='docker_data'; name='Docker 数据目录'; path="$env:LOCALAPPDATA\Docker"; note='镜像/容器/卷可能包含重要数据，请用 docker system prune 并在 Docker 内确认' }
    )
    foreach ($rc in $readonlyCaches) {
        if (Test-Path -LiteralPath $rc.path) {
            $defs.Add([pscustomobject]@{ id=$rc.id; group='仅统计的大型开发缓存'; name=$rc.name; paths=@($rc.path); minAgeHours=0; safety='manual'; cleanable=$false; method='manual'; blockProcesses=@(); description='只统计体积，不纳入一键清理，避免误删依赖、模型或容器卷。'; impactNote=$rc.note }) | Out-Null
        }
    }

    # 回收站单独统计
    $rbSize = [int64]0; $rbCount = 0
    try {
        $shell = New-Object -ComObject Shell.Application
        $rb = $shell.Namespace(10)
        if ($rb) { foreach ($i in $rb.Items()) { $rbCount++; try { $rbSize += [int64]$i.Size } catch { } } }
        [Runtime.InteropServices.Marshal]::ReleaseComObject($shell) | Out-Null
    } catch { }
    $defs.Add([pscustomobject]@{ id='recycle_bin'; group='系统临时与日志'; name='回收站'; paths=@('Shell:RecycleBinFolder'); virtualSizeBytes=$rbSize; virtualCount=$rbCount; minAgeHours=0; safety='caution'; cleanable=$true; method='recyclebin'; blockProcesses=@(); description='永久清空回收站，释放已删除文件占用的空间。'; impactNote='清空后回收站中的文件不可恢复' }) | Out-Null

    $result = New-Object System.Collections.ArrayList
    foreach ($d in $defs) {
        $rbSize = [int64]0; $rbCount = 0
        if ($d.PSObject.Properties['virtualSizeBytes']) {
            $rbSize = [int64]$d.virtualSizeBytes; $rbCount = [int]$d.virtualCount
        }
        $blockedBy = @(@($d.blockProcesses) | Where-Object { $_ -and $runningNames.ContainsKey($_.ToLowerInvariant()) })
        $blockReason = ''
        if ($blockedBy.Count -gt 0) { $blockReason = "请先关闭以下程序再清理：$($blockedBy -join ', ')" }
        if (-not $d.cleanable) { $blockReason = $d.impactNote }
        [void]$result.Add([pscustomobject]@{
            id = $d.id; group = $d.group; name = $d.name; paths = @($d.paths)
            sizeBytes = [int64]$rbSize; reclaimableBytes = [int64]$rbSize; fileCount = [int]$rbCount; estimated = $false
            minAgeHours = [int]$d.minAgeHours; safety = $d.safety; cleanable = [bool]$d.cleanable
            method = $d.method; exe = $(if ($d.PSObject.Properties['exe']) { $d.exe } else { '' })
            nativeArgs = $(if ($d.PSObject.Properties['nativeArgs']) { @($d.nativeArgs) } else { @() })
            blockProcesses = @($d.blockProcesses); blocked = [bool](-not $d.cleanable -or $blockedBy.Count -gt 0)
            blockReason = $blockReason; description = $d.description; impactNote = $d.impactNote
        })
    }
    return @($result)
}

function Get-CacheCandidates {
    $defs = @(Get-CacheDefinitions)
    $result = New-Object System.Collections.ArrayList
    foreach ($d in $defs) {
        $totalSize = [int64]0; $reclaim = [int64]0; $count = 0; $est = $false
        if ($d.method -eq 'recyclebin') {
            $totalSize = [int64]$d.sizeBytes; $reclaim = $totalSize; $count = [int]$d.fileCount
        } else {
            foreach ($p in @($d.paths)) {
                if (Test-Path -LiteralPath $p) {
                    $perBudget = [math]::Max(250, [int](700 / [math]::Max(1, @($d.paths).Count))); $u = Get-CacheCleanupPreview -Path $p -MinAgeHours ([int]$d.minAgeHours) -BudgetMs $perBudget
                    $totalSize += $u.SizeBytes; $reclaim += $u.ReclaimableBytes; $count += $u.FileCount
                    if ($u.Estimated) { $est = $true }
                }
            }
        }
        $o = $d | ConvertTo-Json -Depth 6 -Compress | ConvertFrom-Json
        $o.sizeBytes = $totalSize; $o.reclaimableBytes = $reclaim; $o.fileCount = $count; $o.estimated = $est
        [void]$result.Add($o)
    }
    return @($result)
}

function Get-StaleNodeModules([string[]]$Roots, [int]$MinAgeDays = 90) {
    $list = New-Object System.Collections.ArrayList
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $stack = New-Object System.Collections.Stack
    foreach ($r in $Roots) {
        if (Test-Path -LiteralPath $r) { $stack.Push([pscustomobject]@{ Path=(ConvertTo-FullPathSafe $r); Depth=0 }) }
    }
    while ($stack.Count -gt 0 -and $list.Count -lt 40 -and $sw.ElapsedMilliseconds -lt 10000) {
        $cur = $stack.Pop()
        if ($cur.Depth -gt 5) { continue }
        try { $subs = [System.IO.Directory]::GetDirectories($cur.Path) } catch { continue }
        foreach ($sub in $subs) {
            $name = [System.IO.Path]::GetFileName($sub)
            if ($name -in @('.git', '.venv', 'venv', 'env', '$Recycle.Bin', 'System Volume Information')) { continue }
            try {
                $di = New-Object System.IO.DirectoryInfo($sub)
                if (($di.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            } catch { continue }
            if ($name -eq 'node_modules') {
                $ageDays = [math]::Floor(((Get-Date) - $di.LastWriteTime).TotalDays)
                if ($ageDays -ge $MinAgeDays -and (Test-Path -LiteralPath (Join-Path $cur.Path 'package.json'))) {
                    $projName = Split-Path -Leaf $cur.Path
                    $usage = Get-FolderUsage -Path $sub -BudgetMs 1200
                    $safety = Get-StaleNodeModuleSafety $sub $Roots $MinAgeDays
                    [void]$list.Add([pscustomobject]@{
                        id = (Get-ShortHash $sub); path = $sub; projectName = $projName
                        sizeBytes = $usage.SizeBytes; estimated = $usage.Estimated; lastWriteTime = $di.LastWriteTime.ToString('yyyy-MM-dd')
                        daysSinceWrite = $ageDays; safe = $safety.Safe; blockReason = $(if ($safety.Safe) { '' } else { $safety.Reason })
                    })
                }
            } else {
                $stack.Push([pscustomobject]@{ Path=$sub; Depth=($cur.Depth + 1) })
            }
        }
    }
    return @($list)
}

function Get-DownloadsOldLargeFiles {
    $downloads = Get-RegistryValueSafe 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' '{374DE290-123F-4565-9164-39C4925E467B}' ''
    if (-not $downloads) { $downloads = Join-Path $env:USERPROFILE 'Downloads' }
    $downloads = [Environment]::ExpandEnvironmentVariables($downloads)
    $list = @()
    if (Test-Path -LiteralPath $downloads) {
        $cutoff = (Get-Date).AddDays(-30)
        try {
            $list = @(Get-ChildItem -LiteralPath $downloads -File -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 200MB -and $_.LastWriteTime -lt $cutoff } | Sort-Object Length -Descending | Select-Object -First 20 | ForEach-Object {
                [pscustomobject]@{ name=$_.Name; sizeBytes=[int64]$_.Length; lastWriteTime=$_.LastWriteTime.ToString('yyyy-MM-dd'); daysSinceWrite=[math]::Floor(((Get-Date)-$_.LastWriteTime).TotalDays); folder=$downloads }
            })
        } catch { }
    }
    return [pscustomobject]@{ folder=$downloads; items=$list }
}

function Get-DefaultProjectRoots {
    $defaults = @('C:\code', (Join-Path $env:USERPROFILE 'code'), (Join-Path $env:USERPROFILE 'source\repos'), (Join-Path $env:USERPROFILE 'Projects')) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -ErrorAction SilentlyContinue) }
    return @($defaults)
}

function Get-StorageData([string]$DataDir) {
    $settings = Read-JsonFile -Path (Join-Path $DataDir 'settings.json') -Default $null
    $roots = @(Get-DefaultProjectRoots)
    $staleDays = 90
    if ($settings) {
        if ($null -ne $settings.PSObject.Properties['projectRoots'] -and $null -ne $settings.projectRoots) { $roots = @($settings.projectRoots | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
        if ($settings.staleNodeModulesDays) { $staleDays = [int]$settings.staleNodeModulesDays }
    }
    $caches = @(Get-CacheCandidates)
    $nodeMods = @(Get-StaleNodeModules $roots $staleDays)
    return [pscustomobject]@{
        caches = $caches
        cacheTotalBytes = [int64](($caches | Measure-Object -Property sizeBytes -Sum).Sum)
        reclaimableEstimateBytes = [int64](($caches | Where-Object { -not $_.blocked } | Measure-Object -Property reclaimableBytes -Sum).Sum)
        staleNodeModules = $nodeMods
        staleNodeModulesBytes = [int64](($nodeMods | Measure-Object -Property sizeBytes -Sum).Sum)
        projectRootsScanned = $roots
        staleNodeModulesDays = $staleDays
        downloadsOldLarge = (Get-DownloadsOldLargeFiles)
        warnings = @('下载目录仅列出超过 30 天且大于 200MB 的文件，绝不自动删除；请人工核对。', '全局 NuGet/Gradle/Maven 与 AI 模型缓存只统计不自动删，避免破坏离线构建与模型环境。')
    }
}

function Get-SystemHealthData([string]$DataDir = (Get-DefaultDataDir), [bool]$ForceRefresh = $false) {
    $pendingReasons = @()
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $pendingReasons += '组件服务 (CBS) 挂起重启' }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $pendingReasons += 'Windows 更新要求重启' }
    $pendFile = Get-RegistryValueSafe 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' 'PendingFileRenameOperations' $null
    if ($pendFile -and @($pendFile).Count -gt 0) { $pendingReasons += '存在待处理的文件重命名操作' }

    $def = $null
    try {
        $mp = Get-MpComputerStatus -ErrorAction Stop
        $def = [pscustomobject]@{
            available=$true; realTimeEnabled=[bool]$mp.RealTimeProtectionEnabled; antivirusEnabled=[bool]$mp.AntivirusEnabled
            signatureAgeDays=$(if ($mp.AntivirusSignatureLastUpdated) { [math]::Round(((Get-Date)-$mp.AntivirusSignatureLastUpdated).TotalDays,1) } else { $null })
            lastQuickScanDays=$(if ($mp.QuickScanAge) { [int]$mp.QuickScanAge } else { $null })
        }
    } catch { $def = [pscustomobject]@{ available=$false; realTimeEnabled=$null; antivirusEnabled=$null } }

    $fw = @(Get-NetFirewallProfile -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject]@{ name=[string]$_.Name; enabled=[bool]$_.Enabled } })
    $wuInstall = Get-RegistryValueSafe 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\Results\Install' 'LastSuccessTime' ''
    $wuSvc = Get-Service -Name 'wuauserv' -ErrorAction SilentlyContinue
    $prob = @(Read-InventoryCache $DataDir 'problemDevicesV2' 12 {
        @(Get-CimInstance Win32_PnPEntity -Filter "ConfigManagerErrorCode > 0" -ErrorAction SilentlyContinue |
            Where-Object { $null -ne $_.ConfigManagerErrorCode -and [int]$_.ConfigManagerErrorCode -gt 0 -and $_.Name } |
            Select-Object -First 30 | ForEach-Object {
                [pscustomobject]@{ name=[string]$_.Name; class=[string]$_.PNPClass; status=[string]$_.Status; errorCode=[int]$_.ConfigManagerErrorCode; pnpDeviceId=[string]$_.PNPDeviceID }
            })
    } $ForceRefresh)

    $appCrashes = @(Get-WinEvent -FilterHashtable @{ LogName='Application'; Id=1000,1002; StartTime=(Get-Date).AddDays(-7) } -MaxEvents 500 -ErrorAction SilentlyContinue)
    $topSources = @($appCrashes | Group-Object ProviderName | Sort-Object Count -Descending | Select-Object -First 8 | ForEach-Object { [pscustomobject]@{ source=$_.Name; count=$_.Count } })
    $unexpected = @(Get-WinEvent -FilterHashtable @{ LogName='System'; Id=41; StartTime=(Get-Date).AddDays(-30) } -MaxEvents 100 -ErrorAction SilentlyContinue).Count
    $minidumps = 0
    if (Test-Path "$env:WINDIR\Minidump") { $minidumps = @(Get-ChildItem "$env:WINDIR\Minidump" -Filter '*.dmp' -File -ErrorAction SilentlyContinue).Count }
    $recentEvents = @($appCrashes | Select-Object -First 10 | ForEach-Object {
        $msg = [string]$_.Message
        if ($msg.Length -gt 220) { $msg = $msg.Substring(0,220) + '…' }
        [pscustomobject]@{ time=$_.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss'); source=[string]$_.ProviderName; eventId=[int]$_.Id; message=$msg }
    })

    $vbs = $null
    try {
        $dg = Get-CimInstance -ClassName Win32_DeviceGuard -Namespace 'root\Microsoft\Windows\DeviceGuard' -ErrorAction Stop
        $vbs = [pscustomobject]@{ status=[int]$dg.VirtualizationBasedSecurityStatus; securityServicesRunning=@($dg.SecurityServicesRunning | ForEach-Object { [int]$_ }) }
    } catch { $vbs = [pscustomobject]@{ status=0; securityServicesRunning=@() } }

    $net = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' } | ForEach-Object {
        $dns = @()
        try { $dns = @(Get-DnsClientServerAddress -InterfaceIndex $_.ifIndex -AddressFamily IPv4 -ErrorAction Stop).ServerAddresses } catch { }
        [pscustomobject]@{ name=$_.Name; description=[string]$_.InterfaceDescription; linkSpeed=[string]$_.LinkSpeed; status=[string]$_.Status; dnsServers=$dns }
    })
    $proxy = [int](Get-RegistryValueSafe 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' 'ProxyEnable' 0)
    $tcpText = (& netsh.exe interface tcp show global 2>&1 | Out-String)

    # PATH 健康检查（只读）
    $machinePath = [string](Get-RegistryValueSafe 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' 'Path' '')
    $userPath = [string](Get-RegistryValueSafe 'HKCU:\Environment' 'Path' '')
    $entries = @(($machinePath + ';' + $userPath) -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $expanded = @($entries | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_).TrimEnd('\') })
    $dupCount = @($expanded | Group-Object { $_.ToLowerInvariant() } | Where-Object { $_.Count -gt 1 }).Count
    $invalidCount = @($expanded | Where-Object { -not (Test-Path -LiteralPath $_ -ErrorAction SilentlyContinue) }).Count

    $ssPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy'
    $ssEnabled = [int](Get-RegistryValueSafe $ssPath '01' 0)
    $ssFreq = [int](Get-RegistryValueSafe $ssPath '2048' 0)
    $ssRecycleToggle = [int](Get-RegistryValueSafe $ssPath '08' 1)
    $ssRecycleDays = [int](Get-RegistryValueSafe $ssPath '256' 0)
    $ssDlToggle = [int](Get-RegistryValueSafe $ssPath '32' 0)
    $ssPolicyBlock = Get-RegistryValueSafe 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\StorageSense' 'AllowStorageSense' $null
    $ssRecommended = ($ssEnabled -eq 1 -and $ssFreq -eq 30 -and $ssRecycleToggle -eq 1 -and $ssRecycleDays -eq 30 -and $ssDlToggle -eq 0)

    $compStore = $null
    return [pscustomobject]@{
        pendingReboot = [pscustomobject]@{ isPending=($pendingReasons.Count -gt 0); reasons=$pendingReasons }
        defender = $def; firewall = $fw
        windowsUpdate = [pscustomobject]@{ lastSuccessTime=$wuInstall; serviceRunning=($wuSvc -and $wuSvc.Status -eq 'Running'); serviceStatus=$(if($wuSvc){[string]$wuSvc.Status}else{'Unknown'}) }
        problemDevices = $prob
        reliability = [pscustomobject]@{ crashOrHangCount7d=$appCrashes.Count; unexpectedShutdowns30d=$unexpected; minidumpCount=$minidumps; topSources=$topSources; recent=$recentEvents }
        vbs = $vbs
        network = [pscustomobject]@{ adapters=$net; proxyEnabled=($proxy -eq 1); tcpGlobal=$tcpText.Trim() }
        environmentPath = [pscustomobject]@{ totalEntries=$entries.Count; duplicateGroups=$dupCount; nonexistentEntries=$invalidCount }
        storageSense = [pscustomobject]@{ enabled=($ssEnabled -eq 1); frequencyDays=$ssFreq; recycleDays=$(if($ssRecycleToggle -eq 1 -and $ssRecycleDays -gt 0){$ssRecycleDays}else{0}); downloadsNever=($ssDlToggle -eq 0); isRecommendedConfig=$ssRecommended; policyBlocked=($ssPolicyBlock -ne $null -and [int]$ssPolicyBlock -eq 0) }
        policyStorageSenseAllow = $ssPolicyBlock
    }
}

function Read-LegacyBaseline([string]$DataDir) {
    $p = Join-Path $DataDir 'baseline.txt'
    $result = [ordered]@{ startups=@(); tasks=@(); services=@(); software=@(); source=$null }
    if (Test-Path -LiteralPath $p) {
        $result.source = $p
        foreach ($line in @(Get-Content -LiteralPath $p -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            $s = ([string]$line).Trim()
            if ($s.StartsWith('启动项 ')) { $result.startups += $s.Substring(4).Trim() }
            elseif ($s.StartsWith('任务 ')) { $result.tasks += $s.Substring(3).Trim() }
            elseif ($s.StartsWith('自动服务 ')) { $result.services += $s.Substring(5).Trim() }
            elseif ($s.StartsWith('软件 ')) { $result.software += $s.Substring(3).Trim() }
        }
    }
    return [pscustomobject]$result
}

function Get-BaselineState([string]$DataDir, $Current) {
    $bp = Join-Path $DataDir 'baseline.json'
    $legacy = Read-LegacyBaseline $DataDir
    $existing = Read-JsonFile -Path $bp -Default $null
    if ($existing) {
        $softNames = @($existing.softwareNames)
        $startNames = @($existing.startupNames)
        $svcNames = @($existing.serviceNames)
        $taskNames = @($existing.taskNames)
        # 首次旧版清单仅记录部分名称时，优先沿用旧首次清单的对比口径
        if ($legacy.startups.Count -gt 0) { $startNames = @($legacy.startups) }
        if ($legacy.software.Count -gt 0) { $softNames = @($legacy.software) }
        if ($legacy.services.Count -gt 0) { $svcNames = @($legacy.services) }
        if ($legacy.tasks.Count -gt 0) { $taskNames = @($legacy.tasks) }
        return [pscustomobject]@{
            createdAt = $existing.createdAt; migratedFromLegacy = $true; legacyFile = $legacy.source
            softwareNames = $softNames; startupNames = $startNames; serviceNames = $svcNames; taskNames = $taskNames
            softwareBases = @($softNames | ForEach-Object { Get-AppBaseName $_ } | Select-Object -Unique)
        }
    }
    $softNames = if ($legacy.software.Count -gt 0) { @($legacy.software) } else { @($Current.software.items | ForEach-Object { $_.name }) }
    $startNames = if ($legacy.startups.Count -gt 0) { @($legacy.startups) } else { @($Current.startup.items | ForEach-Object { $_.name }) }
    $svcNames = if ($legacy.services.Count -gt 0) { @($legacy.services) } else { @((Get-CimInstance Win32_Service -Filter "StartMode='Auto'" -ErrorAction SilentlyContinue) | ForEach-Object { $_.Name }) }
    $taskNames = if ($legacy.tasks.Count -gt 0) { @($legacy.tasks) } else { @($Current.tasks.items | Where-Object { $_.enabled } | ForEach-Object { $_.id }) }
    $createdAt = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $saved = [ordered]@{ createdAt=$createdAt; migratedFromLegacy=($legacy.software.Count -gt 0); legacyFile=$legacy.source; softwareNames=$softNames; startupNames=$startNames; serviceNames=$svcNames; taskNames=$taskNames }
    Write-JsonFile -Path $bp -Data $saved -Depth 6
    return [pscustomobject]@{
        createdAt=$createdAt; migratedFromLegacy=($legacy.software.Count -gt 0); legacyFile=$legacy.source
        softwareNames=$softNames; startupNames=$startNames; serviceNames=$svcNames; taskNames=$taskNames
        softwareBases=@($softNames | ForEach-Object { Get-AppBaseName $_ } | Select-Object -Unique)
    }
}

function Build-Diff($Current, [string]$DataDir, $Base) {
    $curSoftNames = @($Current.software.items | ForEach-Object { $_.name })
    $curSoftBases = @($Current.software.items | ForEach-Object { $_.baseName })
    $softAddedBase = @($curSoftNames | Where-Object { $_ -notin $Base.softwareNames -and (Get-AppBaseName $_) -notin $Base.softwareBases })
    $softRemovedBase = @($Base.softwareNames | Where-Object { $n = $_; $n -notin $curSoftNames -and -not (@($curSoftBases | Where-Object { $_ -eq (Get-AppBaseName $n) }).Count -gt 0) })
    $curStartNames = @($Current.startup.items | ForEach-Object { $_.name })
    $startAddedBase = @($curStartNames | Where-Object { $_ -notin $Base.startupNames } | Select-Object -Unique)
    $autoSvcNames = @((Get-CimInstance Win32_Service -Filter "StartMode='Auto'" -ErrorAction SilentlyContinue) | ForEach-Object { $_.Name })
    $svcAddedBase = @($autoSvcNames | Where-Object { $_ -notin $Base.serviceNames })
    $curTaskIds = @($Current.tasks.items | Where-Object { $_.enabled } | ForEach-Object { $_.id })
    $taskAddedBase = @($curTaskIds | Where-Object { $_ -notin $Base.taskNames })

    $prevSnap = Read-JsonFile -Path (Join-Path $DataDir 'latest.json') -Default $null
    $dPrev = [ordered]@{
        hasPrevious = ($null -ne $prevSnap); softwareAdded=@(); softwareRemoved=@(); softwareVersionChanged=@()
        startupAdded=@(); startupRemoved=@(); startupEnabledChanged=@()
        serviceAutoAdded=@(); serviceStartModeChanged=@(); taskAdded=@(); taskRemoved=@(); taskStateChanged=@()
    }
    if ($prevSnap) {
        $prevSoft = @{}
        foreach ($s in @($prevSnap.software.items)) { $prevSoft[$s.id] = $s }
        $curSoft = @{}
        foreach ($s in @($Current.software.items)) { $curSoft[$s.id] = $s }
        foreach ($k in $curSoft.Keys) {
            if (-not $prevSoft.ContainsKey($k)) { $dPrev.softwareAdded += $curSoft[$k].name }
            elseif ([string]$prevSoft[$k].version -ne [string]$curSoft[$k].version) { $dPrev.softwareVersionChanged += [pscustomobject]@{ name=$curSoft[$k].name; from=[string]$prevSoft[$k].version; to=[string]$curSoft[$k].version } }
        }
        foreach ($k in $prevSoft.Keys) { if (-not $curSoft.ContainsKey($k)) { $dPrev.softwareRemoved += $prevSoft[$k].name } }

        $prevSt = @{}; foreach ($s in @($prevSnap.startup.items)) { $prevSt[$s.id] = $s }
        $curSt = @{}; foreach ($s in @($Current.startup.items)) { $curSt[$s.id] = $s }
        foreach ($k in $curSt.Keys) {
            if (-not $prevSt.ContainsKey($k)) { $dPrev.startupAdded += $curSt[$k].name }
            elseif ([bool]$prevSt[$k].enabled -ne [bool]$curSt[$k].enabled) { $dPrev.startupEnabledChanged += [pscustomobject]@{ name=$curSt[$k].name; from=$prevSt[$k].enabled; to=$curSt[$k].enabled } }
        }
        foreach ($k in $prevSt.Keys) { if (-not $curSt.ContainsKey($k)) { $dPrev.startupRemoved += $prevSt[$k].name } }

        $prevSv = @{}; foreach ($s in @($prevSnap.services.items)) { $prevSv[$s.name] = $s }
        $curSv = @{}; foreach ($s in @($Current.services.items)) { $curSv[$s.name] = $s }
        foreach ($k in $curSv.Keys) {
            if (-not $prevSv.ContainsKey($k)) { if ($curSv[$k].startMode -eq 'Auto') { $dPrev.serviceAutoAdded += $curSv[$k].name } }
            elseif ([string]$prevSv[$k].startMode -ne [string]$curSv[$k].startMode) { $dPrev.serviceStartModeChanged += [pscustomobject]@{ name=$curSv[$k].name; from=$prevSv[$k].startMode; to=$curSv[$k].startMode } }
        }
        foreach ($k in $prevSv.Keys) { if (-not $curSv.ContainsKey($k)) { $prevSv[$k] | Out-Null } }

        $prevTk = @{}; foreach ($t in @($prevSnap.tasks.items)) { $prevTk[$t.id] = $t }
        $curTk = @{}; foreach ($t in @($Current.tasks.items)) { $curTk[$t.id] = $t }
        foreach ($k in $curTk.Keys) {
            if (-not $prevTk.ContainsKey($k)) { $dPrev.taskAdded += $curTk[$k].fullName }
            elseif ([bool]$prevTk[$k].enabled -ne [bool]$curTk[$k].enabled) { $dPrev.taskStateChanged += [pscustomobject]@{ name=$curTk[$k].fullName; from=([bool]$prevTk[$k].enabled); to=([bool]$curTk[$k].enabled) } }
        }
        foreach ($k in $prevTk.Keys) { if (-not $curTk.ContainsKey($k)) { $dPrev.taskRemoved += $prevTk[$k].fullName } }
    }
    $vsBase = [ordered]@{ softwareAdded=@($softAddedBase); softwareRemoved=@($softRemovedBase); startupAdded=@($startAddedBase); serviceAutoAdded=@($svcAddedBase); taskAdded=@($taskAddedBase) }
    $baseCount = $softAddedBase.Count + $startAddedBase.Count + $svcAddedBase.Count + $taskAddedBase.Count
    $prevCount = @($dPrev.softwareAdded).Count + @($dPrev.startupAdded).Count + @($dPrev.serviceAutoAdded).Count + @($dPrev.taskAdded).Count
    return [pscustomobject]@{
        vsBaseline = [pscustomobject]$vsBase; vsPrevious = [pscustomobject]$dPrev
        counts = [pscustomobject]@{ baselineNewTotal=$baseCount; previousNewTotal=$prevCount }
    }
}

function Build-Diagnostics($Snap, [bool]$IsAdmin) {
    $cats = @{}
    foreach ($k in @('memory', 'disk', 'startup', 'security', 'stability', 'power')) {
        $cats[$k] = [ordered]@{ id=$k; name=@{memory='内存与进程';disk='磁盘与缓存';startup='启动与后台';security='安全与更新';stability='系统稳定性';power='硬件与电源'}[$k]; score=100; status='good'; notes=@() }
    }
    $recs = New-Object System.Collections.ArrayList
    $sysDrive = $Snap.disks.logical | Where-Object { $_.drive -eq $env:SystemDrive } | Select-Object -First 1
    $availPct = $Snap.hardware.memory.availablePercent
    if ($availPct -lt 10) {
        $cats.memory.score -= 35; $cats.memory.status = 'critical'
        $recs.Add([pscustomobject]@{ id='mem_critical'; severity='critical'; category='内存'; title='可用物理内存严重不足'; detail="当前可用内存仅 $([math]::Round($Snap.hardware.memory.availableGB,2)) GB（$availPct%）。优先保存工作并关闭闲置的大型 IDE、游戏或浏览器窗口，切勿强杀未保存进程。"; evidence="工作集最高进程：" + (($Snap.performance.topMemory | Select-Object -First 3 | ForEach-Object { "$($_.name) $($_.workingSetMB)MB" }) -join '、'); actionRefs=@(); manualSteps=@('保存手头工作','按 Ctrl+Shift+Esc 在任务管理器核对异常占用','关闭闲置窗口后点击重新体检','长期建议按“硬件”页插槽建议升级 32GB 内存') }) | Out-Null
    } elseif ($availPct -lt 20) {
        $cats.memory.score -= 18; $cats.memory.status = 'warn'
        $recs.Add([pscustomobject]@{ id='mem_low'; severity='warn'; category='内存'; title='可用内存偏紧，建议清理闲置应用'; detail="可用内存 $([math]::Round($Snap.hardware.memory.availableGB,2)) GB（$availPct%），内存压缩进程占用约 $($Snap.hardware.memory.compressedMB) MB。"; evidence=$Snap.hardware.memory.upgradeAdvice; actionRefs=@(); manualSteps=@('关闭暂时不用的开发环境与 AI 客户端后复测') }) | Out-Null
    }
    if ($Snap.hardware.memory.commitPercent -ge 85) {
        $cats.memory.score -= 10
        $cats.memory.notes += "提交内存使用率 $($Snap.hardware.memory.commitPercent)%"
    }
    $memInfoRec = $Snap.hardware.memory.upgradeAdvice
    if ($Snap.hardware.memory.totalGB -le 18) {
        $recs.Add([pscustomobject]@{ id='ram_upgrade'; severity='info'; category='内存硬件'; title='32GB 内存升级评估'; detail=$memInfoRec; evidence="已用插槽 $($Snap.hardware.memory.slotsUsed)/$($Snap.hardware.memory.slotsTotal)，系统报告上限约 $($Snap.hardware.memory.maxCapacityGB) GB"; actionRefs=@(); manualSteps=@('购买前核对笔记本型号是否板载/插槽规格（如 DDR4-3200 SO-DIMM），优先同容量成对升级') }) | Out-Null
    }

    if ($sysDrive) {
        if ($sysDrive.freePercent -lt 10) { $cats.disk.score -= 35; $cats.disk.status = 'critical' }
        elseif ($sysDrive.freePercent -lt 20) { $cats.disk.score -= 15; if($cats.disk.status -ne 'critical'){$cats.disk.status='warn'} }
        if ($sysDrive.freePercent -lt 20) {
            $recs.Add([pscustomobject]@{ id='disk_low'; severity=$(if($sysDrive.freePercent -lt 10){'critical'}else{'warn'}); category='磁盘'; title='系统盘剩余空间偏低'; detail="系统盘剩余 $($sysDrive.freeGB) GB（$($sysDrive.freePercent)%）。SSD 建议长期保留 15%~20% 以上空闲空间以维持写入缓存与磨损均衡。"; evidence="可清理缓存预计可释放约 $([math]::Round($Snap.storage.reclaimableEstimateBytes/1GB,2)) GB（不含个人文件）"; actionRefs=@(@{kind='cleanup';id='user_temp'}, @{kind='cleanup';id='windows_temp'}, @{kind='cleanup';id='recycle_bin'}); manualSteps=@('前往“存储与缓存”逐项勾选确认','下载目录大文件请人工检查后自行移动或删除') }) | Out-Null
        }
    }
    foreach ($pd in @($Snap.disks.physical)) {
        if ($pd.healthStatus -and $pd.healthStatus -ne 'Healthy') { $cats.disk.score -= 30; $cats.disk.status = 'critical' }
        if ($pd.wear -ne $null -and $pd.wear -ge 80) { $cats.disk.score -= 15; if($cats.disk.status -eq 'good'){$cats.disk.status='warn'} }
    }

    $recStartups = @($Snap.startup.items | Where-Object { $_.enabled -and $_.recommendedDisable })
    if ($Snap.startup.recommendedDisableCount -gt 0) {
        $cats.startup.score -= [math]::Min(24, 4 * $Snap.startup.recommendedDisableCount)
        if ($cats.startup.score -lt 85) { $cats.startup.status = 'warn' }
        $refs = @($recStartups | ForEach-Object { @{ kind='startup.disable'; id=$_.id } })
        $recs.Add([pscustomobject]@{ id='startup_trim'; severity='warn'; category='启动与后台'; title="有 $($Snap.startup.recommendedDisableCount) 个建议关闭的常驻启动项"; detail=("建议按需启动：" + (($recStartups | ForEach-Object { $_.name }) -join '、')) + '。关闭自启动不会卸载软件，不影响手动打开使用。'; evidence='通过 Windows 启动项审批状态禁用，可在恢复页或任务管理器恢复'; actionRefs=$refs; manualSteps=@('前往“启动与后台”勾选对应项目并确认') }) | Out-Null
    }
    if ($Snap.startup.thirdPartyAutoRunningCount -gt 25) { $cats.startup.score -= 5 }

    if ($Snap.systemHealth.defender.available -and -not $Snap.systemHealth.defender.realTimeEnabled) {
        $cats.security.score -= 30; $cats.security.status = 'critical'
        $recs.Add([pscustomobject]@{ id='defender_off'; severity='critical'; category='安全'; title='Windows Defender 实时防护未开启'; detail='为避免安全风险，维护中心不会自动修改杀毒策略。请确认是否安装了第三方安全软件，若没有请立即在 Windows 安全中心开启实时保护。'; evidence='Get-MpComputerStatus 返回 RealTimeProtectionEnabled=false'; actionRefs=@(); manualSteps=@('打开 Windows 安全中心检查病毒和威胁防护') }) | Out-Null
    }
    $fwOff = @($Snap.systemHealth.firewall | Where-Object { -not $_.enabled })
    if ($fwOff.Count -gt 0) { $cats.security.score -= 15; if($cats.security.status -eq 'good'){$cats.security.status='warn'} }
    if ($Snap.systemHealth.windowsUpdate.serviceStatus -eq 'Disabled') {
        $cats.security.score -= 10
        $recs.Add([pscustomobject]@{ id='wu_disabled'; severity='warn'; category='系统更新'; title='Windows Update 服务被禁用'; detail='长期不更新可能积累安全漏洞与兼容性问题，建议恢复手动更新检查。'; evidence='wuauserv 状态为 Disabled'; actionRefs=@(); manualSteps=@('运行 services.msc 将 Windows Update 启动类型改为“手动”') }) | Out-Null
    }

    if ($Snap.systemHealth.pendingReboot.isPending) {
        $cats.stability.score -= 8
        $recs.Add([pscustomobject]@{ id='pending_reboot'; severity='warn'; category='系统状态'; title='系统存在挂起重启'; detail=($Snap.systemHealth.pendingReboot.reasons -join '；'); evidence='系统更新或文件操作等待重启生效'; actionRefs=@(); manualSteps=@('保存所有工作后手动重启电脑','重启后重新运行体检确认状态') }) | Out-Null
    }
    $realProbDevices = @($Snap.systemHealth.problemDevices | Where-Object { $null -ne $_ -and $_.name -and $_.errorCode -gt 0 })
    if ($realProbDevices.Count -gt 0) {
        $cats.stability.score -= [math]::Min(25, 10 * $realProbDevices.Count); $cats.stability.status = 'warn'
        $recs.Add([pscustomobject]@{ id='problem_devices'; severity='warn'; category='驱动'; title="检测到 $($realProbDevices.Count) 个异常设备"; detail='设备管理器报告了非零错误代码，可能影响性能发挥或硬件功能。'; evidence=(($realProbDevices | Select-Object -First 4 | ForEach-Object { "$($_.name)(错误码 $($_.errorCode))" }) -join '、'); actionRefs=@(); manualSteps=@('前往“系统与安全”页查看具体设备','优先从电脑品牌官网或芯片/显卡官网下载对应驱动，避免使用第三方万能驱动工具') }) | Out-Null
    }
    if ($Snap.systemHealth.reliability.crashOrHangCount7d -ge 15) {
        $cats.stability.score -= 12
        if ($cats.stability.status -eq 'good') { $cats.stability.status = 'warn' }
        $recs.Add([pscustomobject]@{ id='app_crashes'; severity='warn'; category='稳定性'; title='近 7 天应用崩溃/卡死事件较多'; detail="事件日志记录到 $($Snap.systemHealth.reliability.crashOrHangCount7d) 次应用程序错误(1000)或挂起(1002)事件，是排查卡顿/闪退的重要线索。"; evidence=(($Snap.systemHealth.reliability.topSources | ForEach-Object { "$($_.source): $($_.count)次" }) -join '、'); actionRefs=@(); manualSteps=@('查看“系统与安全”页事件来源排行','若集中在显卡驱动，检查驱动版本与温度') }) | Out-Null
    }
    if ($Snap.systemHealth.reliability.unexpectedShutdowns30d -gt 0 -or $Snap.systemHealth.reliability.minidumpCount -gt 0) {
        $cats.stability.score -= 15
        $recs.Add([pscustomobject]@{ id='unexpected_power'; severity='warn'; category='稳定性'; title='存在异常断电/蓝屏痕迹'; detail="近 30 天 Kernel-Power 41 事件 $($Snap.systemHealth.reliability.unexpectedShutdowns30d) 次，C:\Windows\Minidump 中有 $($Snap.systemHealth.reliability.minidumpCount) 个转储文件。"; evidence='可能与蓝屏、过热保护、供电或强制关机有关'; actionRefs=@(); manualSteps=@('若频繁发生，检查散热温度、电源适配器与内存稳定性','不要直接删除 Minidump，先分析蓝屏原因') }) | Out-Null
    }

    $uptimeDays = $Snap.computer.uptimeDays
    if ($uptimeDays -gt 14) {
        $cats.stability.score -= 10
        $recs.Add([pscustomobject]@{ id='uptime_long'; severity='warn'; category='系统状态'; title='距离上次内核启动已超过 14 天'; detail="当前运行时间约 $uptimeDays 天（Windows 快速启动会使普通关机不清零该时间，重启才会清零）。长期运行易积累句柄泄漏与驱动状态异常。"; evidence="上次启动：$($Snap.computer.lastBoot)"; actionRefs=@(); manualSteps=@('建议每周执行一次真正的“重启”') }) | Out-Null
    } elseif ($uptimeDays -gt 7) {
        $cats.stability.score -= 4
        $recs.Add([pscustomobject]@{ id='uptime_week'; severity='info'; category='系统状态'; title='距离上次内核启动已超过 7 天'; detail="当前运行约 $uptimeDays 天。若近期感觉响应变慢，可在保存工作后重启一次。"; evidence="上次启动：$($Snap.computer.lastBoot)"; actionRefs=@(); manualSteps=@() }) | Out-Null
    }

    foreach ($c in $cats.Values) { $c.score = [math]::Max(0, [math]::Min(100, $c.score)); $c.notes = @($c.notes) }
    $overall = [math]::Round((($cats.memory.score * 0.28) + ($cats.disk.score * 0.18) + ($cats.startup.score * 0.20) + ($cats.security.score * 0.12) + ($cats.stability.score * 0.14) + ($cats.power.score * 0.08)), 0)
    $grade = if ($overall -ge 90) { '优秀' } elseif ($overall -ge 80) { '良好' } elseif ($overall -ge 65) { '需关注' } else { '建议立即维护' }
    $sevOrder = @{ critical=0; warn=1; info=2 }
    $sortedRecs = @($recs | Sort-Object @{e={$sevOrder[$_.severity]}})
    return [pscustomobject]@{
        score = $overall; grade = $grade; isAdmin = $isAdmin
        categories = @($cats.Values | Sort-Object id)
        recommendations = $sortedRecs
        note = '评分仅基于可观测的本地指标，避免“跑分焦虑”；任何维护操作均需你逐项确认后才执行。'
    }
}

function Export-StandaloneHtml([string]$HtmlPath, $Snapshot, [string]$ProjectRoot) {
    $webDir = Join-Path $ProjectRoot 'web'
    $indexPath = Join-Path $webDir 'index.html'
    if (-not (Test-Path -LiteralPath $indexPath)) { return $null }
    $html = [System.IO.File]::ReadAllText($indexPath, [System.Text.Encoding]::UTF8)
    $css = [System.IO.File]::ReadAllText((Join-Path $webDir 'styles.css'), [System.Text.Encoding]::UTF8)
    $js = [System.IO.File]::ReadAllText((Join-Path $webDir 'app.js'), [System.Text.Encoding]::UTF8)
    $dataJson = ($Snapshot | ConvertTo-Json -Depth 14 -Compress) -replace '<', '\u003c'
    $dataJson = $dataJson -replace [char]0x2028, '\u2028' -replace [char]0x2029, '\u2029'
    $html = $html.Replace('<link rel="stylesheet" href="styles.css">', "<style>$css</style>")
    $inject = "<script>window.__STATIC_REPORT__=$dataJson;</script>`n<script>$js</script>"
    $html = $html.Replace('<script src="app.js"></script>', $inject)
    Initialize-Directory (Split-Path -Parent $HtmlPath)
    [System.IO.File]::WriteAllText($HtmlPath, $html, (New-Object System.Text.UTF8Encoding($false)))
    return $HtmlPath
}

function Write-TextReport([string]$TxtPath, $Snap) {
    $m = $Snap.hardware.memory
    $sysD = $Snap.disks.logical | Where-Object { $_.drive -eq $env:SystemDrive } | Select-Object -First 1
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add("个人电脑体检报告  $($Snap.collectedAt)  [模式: $($Snap.mode)]")
    [void]$lines.Add("健康评分: $($Snap.diagnostics.score)/100 ($($Snap.diagnostics.grade))   用时: $($Snap.durationSeconds)s")
    [void]$lines.Add("系统: $($Snap.computer.osName) Build $($Snap.computer.build)   上次内核启动: $($Snap.computer.lastBoot) ($($Snap.computer.uptimeDays) 天前)")
    [void]$lines.Add("内存可用: $([math]::Round($m.availableGB,2)) / $($m.totalGB) GiB ($($m.availablePercent)%)   提交内存: $($m.commitPercent)%   压缩内存工作集: $($m.compressedMB) MB")
    if ($sysD) { [void]$lines.Add("系统盘剩余: $($sysD.freeGB) / $($sysD.totalGB) GiB ($($sysD.freePercent)%)   CPU 负载: $($Snap.performance.cpu.loadPercent)%") }
    [void]$lines.Add('')
    [void]$lines.Add('== 重点关注与建议 ==')
    foreach ($r in $Snap.diagnostics.recommendations) {
        [void]$lines.Add("[$($r.severity)] $($r.title)：$($r.detail)")
    }
    [void]$lines.Add('')
    [void]$lines.Add('== 内存占用前 12（按名称合并进程，共享内存可能重复计算）==')
    foreach ($t in ($Snap.performance.topMemory | Select-Object -First 12)) {
        [void]$lines.Add(('{0,-28} 进程数:{1,3}  工作集:{2,7} MB  私有:{3,7} MB' -f $t.name, $t.processCount, $t.workingSetMB, $t.privateMB))
    }
    [void]$lines.Add('')
    [void]$lines.Add('== 启动项（已区分启用/禁用状态）==')
    [void]$lines.Add("共 $($Snap.startup.totalCount) 项，启用 $($Snap.startup.enabledCount) 项，已禁用 $($Snap.startup.disabledCount) 项，建议关闭自启 $($Snap.startup.recommendedDisableCount) 项")
    [void]$lines.Add('')
    [void]$lines.Add('== 变化追踪 ==')
    [void]$lines.Add("相对首次清单新增：软件 $($Snap.diff.vsBaseline.softwareAdded.Count)、启动项 $($Snap.diff.vsBaseline.startupAdded.Count)、自动服务 $($Snap.diff.vsBaseline.serviceAutoAdded.Count)、非系统任务 $($Snap.diff.vsBaseline.taskAdded.Count)")
    foreach ($s in $Snap.diff.vsBaseline.softwareAdded) { [void]$lines.Add("  + 软件 $s") }
    foreach ($s in $Snap.diff.vsBaseline.startupAdded) { [void]$lines.Add("  + 启动项 $s") }
    if ($Snap.diff.vsPrevious.hasPrevious) {
        [void]$lines.Add("相对上次体检变化：新装软件 $($Snap.diff.vsPrevious.softwareAdded.Count)、版本更新 $(@($Snap.diff.vsPrevious.softwareVersionChanged).Count)、新增启用自启任务变化等")
        foreach ($s in $Snap.diff.vsPrevious.softwareAdded) { [void]$lines.Add("  + 新装软件 $s") }
        foreach ($s in $Snap.diff.vsPrevious.softwareVersionChanged) { [void]$lines.Add("  ~ 版本更新 $($s.name): $($s.from) -> $($s.to)") }
        foreach ($s in $Snap.diff.vsPrevious.startupEnabledChanged) { [void]$lines.Add("  ~ 自启状态 $($s.name): $([bool]$s.from) -> $([bool]$s.to)") }
    }
    [void]$lines.Add('')
    [void]$lines.Add('本工具不会自动删除文件或修改设置；交互式维护请双击“维护中心.cmd”，所有操作均需确认。')
    Initialize-Directory (Split-Path -Parent $TxtPath)
    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllLines($TxtPath, [string[]]$lines, $enc)
}

function Invoke-HealthScan {
    param(
        [string]$DataDir = (Get-DefaultDataDir),
        [string]$Mode = 'Interactive',
        [switch]$Deep,
        [string]$ProjectRoot = (Split-Path -Parent $PSScriptRoot)
    )
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Initialize-Directory $DataDir
    Initialize-Directory (Join-Path $DataDir 'snapshots')
    Initialize-Directory (Join-Path $DataDir 'reports')

    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    $isAdmin = $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

    $cvKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $prodName = [string](Get-RegistryValueSafe $cvKey 'ProductName' 'Windows')
    $buildNum = [int](Get-RegistryValueSafe $cvKey 'CurrentBuild' 0)
    $ubr = [int](Get-RegistryValueSafe $cvKey 'UBR' 0)
    $displayVer = [string](Get-RegistryValueSafe $cvKey 'DisplayVersion' (Get-RegistryValueSafe $cvKey 'ReleaseId' ''))
    $osName = if ($buildNum -ge 22000) { $prodName -replace 'Windows 10', 'Windows 11' } else { $prodName }
    $os = Get-CimInstance Win32_OperatingSystem
    $cs = Get-CimInstance Win32_ComputerSystem
    $bios = Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue
    $lastBoot = $os.LastBootUpTime
    $uptimeDays = [math]::Round(((Get-Date) - $lastBoot).TotalDays, 1)
    $fastStartup = [int](Get-RegistryValueSafe 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' 'HiberbootEnabled' 0)
    $bat = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1

    $memHw = Get-MemoryHardwareData
    $perf = Get-PerformanceData $memHw.compressedMB
    $startup = Get-StartupData $DataDir
    $services = Get-ServiceData
    $tasks = Get-TaskData
    $software = Get-SoftwareData
    $storage = Get-StorageData $DataDir
    $sysHealth = Get-SystemHealthData $DataDir ([bool]$Deep)

    $tempCompStore = $null
    if ($Deep) {
        $tempCompStore = [ordered]@{ requested=$true; isAdmin=$isAdmin; note='未执行（需要管理员权限）' }
        if ($isAdmin) {
            $dism = Invoke-NativeProcess -FilePath (Join-Path $env:WINDIR 'System32\Dism.exe') -Arguments @('/Online', '/Cleanup-Image', '/AnalyzeComponentStore') -TimeoutMs 120000
            $txt = $dism.StdOut
            $tempCompStore = [ordered]@{ requested=$true; isAdmin=$true; exitCode=$dism.ExitCode; output=$txt.Trim(); recommended=($txt -match 'Component Store Cleanup Recommended\s*:\s*Yes|组件存储清理\s*[:：]\s*是') }
        }
    }

    $componentInfo = if ($tempCompStore) { [pscustomobject]$tempCompStore } else { $null }
    $sysHealth | Add-Member -NotePropertyName componentStore -NotePropertyValue $componentInfo

    $snap = [ordered]@{
        schemaVersion = 2
        collectedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        mode = $(if ($Deep -and $Mode -eq 'Interactive') { 'Deep' } else { $Mode })
        durationSeconds = 0
        isAdmin = $isAdmin
        computer = [ordered]@{
            name = $cs.Name; user = $env:USERNAME; osName = $osName; displayVersion = $displayVer
            build = "$buildNum.$ubr"; buildNumber = $buildNum; isWindows11 = ($buildNum -ge 22000)
            installDate = $(try { ([Management.ManagementDateTimeConverter]::ToDateTime($os.InstallDate)).ToString('yyyy-MM-dd') } catch { '' })
            lastBoot = $lastBoot.ToString('yyyy-MM-dd HH:mm:ss'); uptimeDays = $uptimeDays
            fastStartupEnabled = ($fastStartup -eq 1); manufacturer = [string]$cs.Manufacturer; model = [string]$cs.Model
            biosVersion = $(if ($bios) { [string]$bios.SMBIOSBIOSVersion } else { '' })
            isLaptop = ($bat -ne $null)
        }
        hardware = [ordered]@{
            memory = $memHw
            gpus = @(Get-GpuData)
            battery = $(if ($bat) { [pscustomobject]@{ chargePercent=[int]$bat.EstimatedChargeRemaining; batteryStatus=[int]$bat.BatteryStatus } } else { $null })
            power = (Get-PowerData)
        }
        performance = $perf
        disks = (Get-DisksData $DataDir ([bool]$Deep))
        startup = $startup
        services = $services
        tasks = $tasks
        software = $software
        storage = $storage
        systemHealth = $sysHealth
        baselineInfo = $null
        diff = $null
        diagnostics = $null
        history = @()
    }

    $base = Get-BaselineState $DataDir $snap
    $snap.baselineInfo = [pscustomobject]@{ createdAt=$base.createdAt; migratedFromLegacy=$base.migratedFromLegacy; legacyFile=$base.legacyFile }
    $snap.diff = Build-Diff $snap $DataDir $base
    $snap.diagnostics = Build-Diagnostics $snap $isAdmin

    # 趋势摘要保存到 history.json（最近 52 次），快照内部附最近 30 条
    $histPath = Join-Path $DataDir 'history.json'
    $hist = @(Read-JsonFile -Path $histPath -Default @())
    $sysD = $snap.disks.logical | Where-Object { $_.drive -eq $env:SystemDrive } | Select-Object -First 1
    $entry = [ordered]@{
        time = $snap.collectedAt; score = $snap.diagnostics.score; availableGB = [math]::Round($memHw.availableGB,2)
        cpuPercent = $perf.cpu.loadPercent; systemFreeGB = $(if($sysD){$sysD.freeGB}else{0})
        uptimeDays = $uptimeDays; enabledStartupCount = $startup.enabledCount
        newSinceBaseline = $snap.diff.counts.baselineNewTotal
    }
    $hist = @($hist | Where-Object { $_.time -ne $entry.time }) + [pscustomobject]$entry
    if ($hist.Count -gt 52) { $hist = @($hist | Select-Object -Last 52) }
    Write-JsonFile -Path $histPath -Data $hist -Depth 6
    $snap.history = @($hist | Select-Object -Last 30)

    $sw.Stop()
    $snap.durationSeconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $snapFile = Join-Path $DataDir "snapshots\$stamp.json"
    Write-JsonFile -Path $snapFile -Data $snap -Depth 14
    Copy-Item -LiteralPath $snapFile -Destination (Join-Path $DataDir 'latest.json') -Force
    # 历史 JSON 快照最多保留 104 份，避免多年使用后无限增长
    $expiredSnaps = @(Get-ChildItem -LiteralPath (Join-Path $DataDir 'snapshots') -Filter '*.json' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -Skip 104)
    foreach ($oldSnap in $expiredSnaps) {
        if ($null -ne $oldSnap -and $oldSnap.FullName) { try { [System.IO.File]::Delete($oldSnap.FullName) } catch { } }
    }

    $reportsDir = Join-Path $DataDir 'reports'
    $txtPath = Join-Path $reportsDir 'latest.txt'
    # 同步更新旧版工具位置，保证原有书签可用
    Write-TextReport $txtPath $snap
    Copy-Item -LiteralPath $txtPath -Destination (Join-Path $DataDir 'latest.txt') -Force
    $htmlPath = Join-Path $reportsDir 'latest.html'
    Export-StandaloneHtml $htmlPath $snap $ProjectRoot | Out-Null
    Copy-Item -LiteralPath $htmlPath -Destination (Join-Path $DataDir 'report.html') -Force -ErrorAction SilentlyContinue

    Add-AuditRecord $DataDir ([ordered]@{ time=$snap.collectedAt; type='scan'; title="体检完成（$($snap.mode)）"; ok=$true; detail="评分 $($snap.diagnostics.score)/100，用时 $($snap.durationSeconds)s" })
    return $snap
}

Export-ModuleMember -Function @(
    'Invoke-HealthScan', 'Export-StandaloneHtml', 'Get-ExecutablePathFromCommand',
    'Get-StartupData', 'Get-ServiceData', 'Get-TaskData', 'Get-CacheCandidates', 'Get-CacheDefinitions', 'Get-StartupApprovedInfo', 'Get-DefaultProjectRoots'
)
