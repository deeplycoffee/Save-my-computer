$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Get-DefaultDataDir {
    return (Join-Path $env:LOCALAPPDATA 'PCCheckLocal')
}

function Initialize-Directory([string]$Path) {
    if (-not [string]::IsNullOrWhiteSpace($Path) -and -not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function ConvertTo-SafeArray($Value) {
    return ,@($Value)
}

function Write-JsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Data,
        [int]$Depth = 12
    )
    Initialize-Directory (Split-Path -Parent $Path)
    $json = $Data | ConvertTo-Json -Depth $Depth -Compress
    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($Path, $json, $enc)
}

function Read-JsonFile {
    param([string]$Path, $Default = $null)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return $Default }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
        return ($raw | ConvertFrom-Json)
    } catch {
        return $Default
    }
}

function Get-ShortHash([string]$Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $hash = $sha.ComputeHash($bytes)
        return (($hash[0..7] | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally {
        $sha.Dispose()
    }
}

function ConvertTo-FullPathSafe([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    try {
        $full = [System.IO.Path]::GetFullPath($Path.Trim())
        # 保留驱动器根目录末尾反斜杠（C:\ 不能被裁成 C:，否则 GetFullPath('C:') 语义随当前目录漂移）
        if ($full.Length -gt 3 -or -not $full.EndsWith('\')) { $full = $full.TrimEnd('\') }
        return $full
    } catch { return $null }
}

function Test-IsReparsePoint($Item) {
    try { return (($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) } catch { return $true }
}

function Test-PathUnderRoot([string]$Path, [string]$Root) {
    $p = ConvertTo-FullPathSafe $Path
    $r = ConvertTo-FullPathSafe $Root
    if (-not $p -or -not $r) { return $false }
    $prefix = $(if ($r.EndsWith('\')) { $r } else { $r + '\' })
    return ($p.Length -gt $r.Length -and $p.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase))
}

function Get-FolderUsage {
    param([string]$Path, [int]$BudgetMs = 1500)
    $size = [int64]0
    [int64]$files = 0
    $estimated = $false
    $newest = $null
    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ Exists = $false; SizeBytes = 0; FileCount = 0; Estimated = $false; LastWriteTime = $null }
    }
    $rootItem = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $rootItem -or (Test-IsReparsePoint $rootItem)) {
        return [pscustomobject]@{ Exists = $false; SizeBytes = 0; FileCount = 0; Estimated = $false; LastWriteTime = $null }
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $stack = New-Object System.Collections.Stack
    $stack.Push([pscustomobject]@{ Path = $Path; Depth = 0 })
    while ($stack.Count -gt 0) {
        if ($sw.ElapsedMilliseconds -gt $BudgetMs) { $estimated = $true; break }
        $entry = $stack.Pop()
        try { $children = [System.IO.Directory]::EnumerateFileSystemEntries($entry.Path) } catch { continue }
        foreach ($cp in $children) {
            if ($sw.ElapsedMilliseconds -gt $BudgetMs) { $estimated = $true; break }
            try { $child = New-Object System.IO.FileInfo($cp); $childAttr = $child.Attributes; $childFull = $child.FullName; $childLen = $child.Length; $childTime = $child.LastWriteTime } catch { continue }
            $child = [pscustomobject]@{ FullName=$childFull; Attributes=$childAttr; Length=$childLen; LastWriteTime=$childTime }
            if (($child.Attributes -band [System.IO.FileAttributes]::Directory) -ne 0) {
                if (($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                if ($entry.Depth -lt 32) {
                    $stack.Push([pscustomobject]@{ Path = $child.FullName; Depth = ($entry.Depth + 1) })
                }
            } else {
                $size += $child.Length
                $files++
                if ($null -eq $newest -or $child.LastWriteTime -gt $newest) { $newest = $child.LastWriteTime }
            }
        }
    }
    if ($stack.Count -gt 0) { $estimated = $true }
    $sw.Stop()
    return [pscustomobject]@{ Exists = $true; SizeBytes = $size; FileCount = $files; Estimated = $estimated; LastWriteTime = $newest }
}

function Get-CacheCleanupPreview {
    param([string]$Path, [int]$MinAgeHours = 24, [int]$BudgetMs = 1800)
    $size = [int64]0
    [int64]$reclaim = 0
    [int64]$files = 0
    $estimated = $false
    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ Exists = $false; SizeBytes = 0; ReclaimableBytes = 0; FileCount = 0; Estimated = $false }
    }
    $rootItem = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $rootItem -or (Test-IsReparsePoint $rootItem)) {
        return [pscustomobject]@{ Exists = $false; SizeBytes = 0; ReclaimableBytes = 0; FileCount = 0; Estimated = $false }
    }
    $cutoff = (Get-Date).AddHours(-1 * [math]::Abs($MinAgeHours))
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $stack = New-Object System.Collections.Stack
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        if ($sw.ElapsedMilliseconds -gt $BudgetMs) { $estimated = $true; break }
        $current = [string]$stack.Pop()
        try { $children = [System.IO.Directory]::EnumerateFileSystemEntries($current) } catch { continue }
        foreach ($p in $children) {
            if ($sw.ElapsedMilliseconds -gt $BudgetMs) { $estimated = $true; break }
            try {
                $attr = [System.IO.File]::GetAttributes($p)
                if (($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                if (($attr -band [System.IO.FileAttributes]::Directory) -ne 0) {
                    $stack.Push($p)
                } else {
                    $fi = New-Object System.IO.FileInfo($p)
                    $size += $fi.Length
                    $files++
                    if ($MinAgeHours -le 0 -or $fi.LastWriteTime -lt $cutoff) { $reclaim += $fi.Length }
                }
            } catch { }
        }
    }
    if ($stack.Count -gt 0) { $estimated = $true }
    $sw.Stop()
    return [pscustomobject]@{ Exists = $true; SizeBytes = $size; ReclaimableBytes = $reclaim; FileCount = $files; Estimated = $estimated }
}

function Test-FileNotLocked([string]$FilePath) {
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
        return $true
    } catch {
        return $false
    } finally {
        if ($fs) { $fs.Dispose() }
    }
}

function Clear-SafeCacheContents {
    param(
        [string]$TargetPath,
        [string[]]$AllowedExactTargets,
        [string[]]$AllowedParentRoots,
        [int]$MinAgeHours = 24,
        [int]$TimeBudgetMs = 90000
    )
    $fullTarget = ConvertTo-FullPathSafe $TargetPath
    if (-not $fullTarget -or $fullTarget.Length -lt 4) { throw "非法清理路径: $TargetPath" }
    $driveRoot = ([System.IO.Path]::GetPathRoot($fullTarget)).TrimEnd('\')
    if ($fullTarget.TrimEnd('\').Equals($driveRoot, [System.StringComparison]::OrdinalIgnoreCase)) { throw "禁止清理磁盘根目录" }

    $matchedTarget = $false
    foreach ($allowed in $AllowedExactTargets) {
        $a = ConvertTo-FullPathSafe $allowed
        if ($a -and $fullTarget.Equals($a, [System.StringComparison]::OrdinalIgnoreCase)) { $matchedTarget = $true; break }
    }
    if (-not $matchedTarget) { throw "目标不在精确白名单中: $fullTarget" }

    $protected = @($env:USERPROFILE, $env:LOCALAPPDATA, $env:APPDATA, $env:WINDIR, 'C:\Windows\System32', ($env:USERPROFILE + '\Documents'), ($env:USERPROFILE + '\Downloads'))
    foreach ($prot in $protected) {
        $p = ConvertTo-FullPathSafe $prot
        if ($p -and $fullTarget.Equals($p, [System.StringComparison]::OrdinalIgnoreCase)) { throw "目标属于受保护目录: $fullTarget" }
    }

    $underParent = $false
    foreach ($root in $AllowedParentRoots) {
        if (Test-PathUnderRoot $fullTarget $root) { $underParent = $true; break }
    }
    if (-not $underParent) { throw "目标不在允许的父级目录内: $fullTarget" }
    if (-not (Test-Path -LiteralPath $fullTarget)) {
        return [pscustomobject]@{ FreedBytes = 0; DeletedFiles = 0; RemovedEmptyDirs = 0; SkippedFiles = 0; ErrorSamples = @() }
    }

    $targetItem = Get-Item -LiteralPath $fullTarget
    if (Test-IsReparsePoint $targetItem) { throw "拒绝清理符号链接/重解析点目录: $fullTarget" }

    $cutoff = (Get-Date).AddHours(-1 * [math]::Abs($MinAgeHours))
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    [int64]$freed = 0
    [int]$deletedFiles = 0
    [int]$removedDirs = 0
    [int]$skipped = 0
    $errors = New-Object System.Collections.ArrayList
    $allDirs = New-Object System.Collections.ArrayList
    $stack = New-Object System.Collections.Stack
    $stack.Push($fullTarget)

    while ($stack.Count -gt 0) {
        if ($sw.ElapsedMilliseconds -gt $TimeBudgetMs) { break }
        $current = [string]$stack.Pop()
        [void]$allDirs.Add($current)
        $entries = $null
        try { $entries = [System.IO.Directory]::EnumerateFileSystemEntries($current) } catch { $skipped++; continue }
        foreach ($p in $entries) {
            if ($sw.ElapsedMilliseconds -gt $TimeBudgetMs) { break }
            try {
                $attr = [System.IO.File]::GetAttributes($p)
                if (($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { $skipped++; continue }
                if (($attr -band [System.IO.FileAttributes]::Directory) -ne 0) {
                    $stack.Push($p)
                } else {
                    $fi = New-Object System.IO.FileInfo($p)
                    if ($MinAgeHours -gt 0 -and $fi.LastWriteTime -ge $cutoff) { $skipped++; continue }
                    if (-not (Test-FileNotLocked $p)) { $skipped++; continue }
                    $len = $fi.Length
                    try {
                        [System.IO.File]::Delete($p)
                        $freed += $len
                        $deletedFiles++
                    } catch {
                        $skipped++
                        if ($errors.Count -lt 8) { [void]$errors.Add(("{0}: {1}" -f $p, $_.Exception.Message)) }
                    }
                }
            } catch { $skipped++ }
        }
    }

    $sortedDirs = @($allDirs | Sort-Object { $_.Length } -Descending)
    foreach ($d in $sortedDirs) {
        if ($d -eq $fullTarget) { continue }
        try {
            if ([System.IO.Directory]::Exists($d) -and [System.IO.Directory]::GetFileSystemEntries($d).Count -eq 0) {
                [System.IO.Directory]::Delete($d, $false)
                $removedDirs++
            }
        } catch { }
    }
    $sw.Stop()
    return [pscustomobject]@{ FreedBytes = $freed; DeletedFiles = $deletedFiles; RemovedEmptyDirs = $removedDirs; SkippedFiles = $skipped; ErrorSamples = @($errors) }
}

function ConvertTo-ProcessArgString([string[]]$Arguments) {
    # CommandLineToArgvW 规则：仅当参数含空白或为空时加引号（避免把 cmd.exe 的 /c 变成 "/c"）
    $parts = foreach ($a in @($Arguments)) {
        $s = [string]$a
        if ($s.Length -gt 0 -and $s -notmatch '[\s"]') { $s }
        else {
            $esc = [regex]::Replace($s, '(\\*)"', '$1$1\"')
            $esc = [regex]::Replace($esc, '(\\+)$', '$1$1')
            '"' + $esc + '"'
        }
    }
    return (@($parts) -join ' ')
}

function Invoke-NativeProcess {
    param([string]$FilePath, [string[]]$Arguments, [int]$TimeoutMs = 120000)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $ext = [System.IO.Path]::GetExtension($FilePath).ToLowerInvariant()
    if ($ext -eq '.cmd' -or $ext -eq '.bat') {
        # UseShellExecute=$false 不能直接运行批处理脚本，必须经 cmd.exe /d /s /c 调用
        $inner = '"' + $FilePath + '"'
        $argLine = ConvertTo-ProcessArgString $Arguments
        if ($argLine) { $inner += ' ' + $argLine }
        $psi.FileName = (Join-Path $env:WINDIR 'System32\cmd.exe')
        $psi.Arguments = '/d /s /c "' + $inner + '"'
    } else {
        $psi.FileName = $FilePath
        $psi.Arguments = (ConvertTo-ProcessArgString $Arguments)
    }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        [void]$p.Start()
        # 立即关闭标准输入：防止外部命令（如 DISM / npm / pip）在隐藏窗口下等待键盘输入而卡死到超时
        try { $p.StandardInput.Close() } catch { }
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($TimeoutMs)) {
            try { $p.Kill() } catch { }
            return [pscustomobject]@{ ExitCode = -1; TimedOut = $true; StdOut = ''; StdErr = '操作超时已终止'; DurationMs = $sw.ElapsedMilliseconds }
        }
        $p.WaitForExit()
        $out = ($outTask.Result -replace "`0", '')
        $err = ($errTask.Result -replace "`0", '')
        return [pscustomobject]@{ ExitCode = $p.ExitCode; TimedOut = $false; StdOut = $out; StdErr = $err; DurationMs = $sw.ElapsedMilliseconds }
    } finally {
        $p.Dispose()
        $sw.Stop()
    }
}

function Get-RegistryValueSafe {
    param([string]$Path, [string]$Name, $Default = $null)
    try {
        if (-not (Test-Path $Path)) { return $Default }
        $item = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop
        return $item.$Name
    } catch { return $Default }
}

function Test-RegistryValueExists {
    param([string]$Path, [string]$Name)
    try {
        if (-not (Test-Path $Path)) { return $false }
        $key = Get-Item -LiteralPath $Path -ErrorAction Stop
        return ($key.GetValueNames() -contains $Name)
    } catch { return $false }
}

function Backup-RegistryKey {
    param([string]$PsRegistryPath, [string]$OutputFile)
    Initialize-Directory (Split-Path -Parent $OutputFile)
    $native = $PsRegistryPath
    if ($native.StartsWith('HKCU:\', [System.StringComparison]::OrdinalIgnoreCase)) { $native = 'HKEY_CURRENT_USER\' + $native.Substring(6) }
    elseif ($native.StartsWith('HKLM:\', [System.StringComparison]::OrdinalIgnoreCase)) { $native = 'HKEY_LOCAL_MACHINE\' + $native.Substring(6) }
    elseif ($native.StartsWith('Registry::', [System.StringComparison]::OrdinalIgnoreCase)) {
        $native = $native.Substring(11) -replace 'HKEY_CURRENT_USER', 'HKEY_CURRENT_USER' -replace 'HKEY_LOCAL_MACHINE', 'HKEY_LOCAL_MACHINE'
    }
    $r = Invoke-NativeProcess -FilePath (Join-Path $env:WINDIR 'System32\reg.exe') -Arguments @('export', $native, $OutputFile, '/y') -TimeoutMs 30000
    if ($r.ExitCode -ne 0) { throw "注册表导出失败 ($native): $($r.StdErr)" }
    return $OutputFile
}

function Set-RegistryDwordValue {
    param([string]$Path, [string]$Name, [int]$Value)
    if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
    New-ItemProperty -LiteralPath $Path -Name $Name -PropertyType DWord -Value $Value -Force | Out-Null
}

function Add-AuditRecord {
    param([string]$DataDir, $Record)
    $auditPath = Join-Path $DataDir 'audit.jsonl'
    $line = ($Record | ConvertTo-Json -Depth 10 -Compress) + [Environment]::NewLine
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::AppendAllText($auditPath, $line, $enc)
}

function Read-AuditTail {
    param([string]$DataDir, [int]$Count = 100)
    $auditPath = Join-Path $DataDir 'audit.jsonl'
    if (-not (Test-Path -LiteralPath $auditPath)) { return @() }
    try {
        $lines = Get-Content -LiteralPath $auditPath -Tail $Count -Encoding UTF8
        $items = @()
        foreach ($line in $lines) {
            if (-not [string]::IsNullOrWhiteSpace($line)) {
                try { $items += ($line | ConvertFrom-Json) } catch { }
            }
        }
        return @($items | Sort-Object -Property time -Descending)
    } catch { return @() }
}

function Get-AppBaseName([string]$Name) {
    if (-not $Name) { return '' }
    $s = ($Name -replace '\s+', ' ').Trim()
    $s = $s -replace '\s+\d+(\.\d+){1,4}(\s*\([^)]*\))?$', ''
    return $s
}

function Get-QuarantinedStartupRecords([string]$DataDir) {
    $p = Join-Path $DataDir 'quarantine-startup.json'
    $data = Read-JsonFile -Path $p -Default @()
    return @($data)
}

function Save-QuarantinedStartupRecords([string]$DataDir, $Records) {
    $p = Join-Path $DataDir 'quarantine-startup.json'
    Write-JsonFile -Path $p -Data @($Records) -Depth 6
}

function Get-StaleNodeModuleSafety([string]$TargetPath, [string[]]$AllowedRoots, [int]$MinAgeDays = 90) {
    $full = ConvertTo-FullPathSafe $TargetPath
    if (-not $full -or -not (Test-Path -LiteralPath $full)) { return [pscustomobject]@{ Safe = $false; Reason = '目录不存在' } }
    if ([System.IO.Path]::GetFileName($full) -ne 'node_modules') { return [pscustomobject]@{ Safe = $false; Reason = '目录名不是 node_modules' } }
    $inRoot = $false
    foreach ($r in $AllowedRoots) { if (Test-PathUnderRoot $full $r) { $inRoot = $true; break } }
    if (-not $inRoot) { return [pscustomobject]@{ Safe = $false; Reason = '不在允许的项目根目录内' } }
    $item = Get-Item -LiteralPath $full
    if (Test-IsReparsePoint $item) { return [pscustomobject]@{ Safe = $false; Reason = '符号链接/重解析点目录已跳过' } }
    $parent = Split-Path -Parent $full
    if (-not (Test-Path -LiteralPath (Join-Path $parent 'package.json'))) { return [pscustomobject]@{ Safe = $false; Reason = '父目录缺少 package.json，不是可验证的 Node 项目' } }
    $age = ((Get-Date) - $item.LastWriteTime).TotalDays
    if ($age -lt $MinAgeDays) { return [pscustomobject]@{ Safe = $false; Reason = "修改时间距今不足 $MinAgeDays 天" } }
    return [pscustomobject]@{ Safe = $true; Reason = '通过路径与项目结构校验'; ProjectDir = $parent }
}

Export-ModuleMember -Function @(
    'Get-DefaultDataDir', 'Initialize-Directory', 'ConvertTo-SafeArray', 'Write-JsonFile', 'Read-JsonFile',
    'Get-ShortHash', 'ConvertTo-FullPathSafe', 'Test-IsReparsePoint', 'Test-PathUnderRoot',
    'Get-FolderUsage', 'Get-CacheCleanupPreview', 'Clear-SafeCacheContents', 'Invoke-NativeProcess',
    'Get-RegistryValueSafe', 'Test-RegistryValueExists', 'Backup-RegistryKey', 'Set-RegistryDwordValue',
    'Add-AuditRecord', 'Read-AuditTail', 'Get-AppBaseName',
    'Get-QuarantinedStartupRecords', 'Save-QuarantinedStartupRecords', 'Get-StaleNodeModuleSafety'
)
