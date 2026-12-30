# 跨机器定位可用的 Python 3 解释器（优先返回真实 python.exe 绝对路径，避开 WindowsApps 商店占位桩与 UAC 提权失败）
# 使用方式：. (Join-Path $PSScriptRoot 'Resolve-Python.ps1'); $py = Resolve-PythonCommand

function Test-PythonCandidate {
    param([string]$Exe, [string[]]$PreArgs, [int]$TimeoutMs = 8000)
    if ([string]::IsNullOrWhiteSpace($Exe) -or -not (Test-Path -LiteralPath $Exe -ErrorAction SilentlyContinue)) { return $null }
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Exe
        $argList = New-Object System.Collections.Generic.List[string]
        foreach ($a in @($PreArgs)) { $argList.Add([string]$a) }
        $argList.Add('-c')
        $argList.Add('import sys; print(sys.executable)')
        $psi.Arguments = (($argList | ForEach-Object { '"' + ([string]$_ -replace '"', '\"') + '"' }) -join ' ')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        try {
            [void]$p.Start()
            if (-not $p.WaitForExit($TimeoutMs)) { try { $p.Kill() } catch { }; return $null }
            $out = ($p.StandardOutput.ReadToEnd() -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
            if ($p.ExitCode -eq 0 -and $out) {
                $real = $out.Trim()
                if (Test-Path -LiteralPath $real -ErrorAction SilentlyContinue) {
                    return [pscustomobject]@{ FilePath = $real; PrefixArgs = @() }
                }
            }
        } finally { $p.Dispose() }
    } catch { }
    return $null
}

function Resolve-PythonCommand {
    $candidates = New-Object System.Collections.ArrayList
    $pyCmd = Get-Command 'py.exe' -ErrorAction SilentlyContinue
    if ($pyCmd) { [void]$candidates.Add(@{ exe = $pyCmd.Source; pre = @('-3') }) }

    foreach ($name in @('python.exe', 'python3.exe')) {
        foreach ($c in @(Get-Command $name -All -ErrorAction SilentlyContinue)) {
            if ($c.Source -and $c.Source -notlike '*\Microsoft\WindowsApps\*') {
                [void]$candidates.Add(@{ exe = $c.Source; pre = @() })
            }
        }
    }

    # 注册表（python.org 安装器标准写入位置，含 32/64 位视图与当前用户）
    $regRoots = @(
        'HKCU:\Software\Python\PythonCore',
        'HKLM:\Software\Python\PythonCore',
        'HKLM:\Software\WOW6432Node\Python\PythonCore'
    )
    foreach ($rr in $regRoots) {
        if (Test-Path -LiteralPath $rr) {
            foreach ($ver in @(Get-ChildItem -LiteralPath $rr -ErrorAction SilentlyContinue | Sort-Object PSChildName -Descending)) {
                $ip = (Get-ItemProperty -LiteralPath $ver.PSPath -ErrorAction SilentlyContinue).'(default)'
                $installPath = (Get-Item -LiteralPath $ver.PSPath -ErrorAction SilentlyContinue).GetValue('')
                if ($installPath) {
                    $exe = Join-Path ([string]$installPath) 'python.exe'
                    [void]$candidates.Add(@{ exe = $exe; pre = @() })
                }
            }
        }
    }

    # 常见安装目录
    $searchBases = @((Join-Path $env:LOCALAPPDATA 'Programs\Python'), $env:ProgramFiles, ${env:ProgramFiles(x86)}, 'C:\')
    foreach ($b in $searchBases) {
        if ($b -and (Test-Path -LiteralPath $b)) {
            foreach ($dir in @(Get-ChildItem -LiteralPath $b -Directory -Filter 'Python3*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
                [void]$candidates.Add(@{ exe = (Join-Path $dir.FullName 'python.exe'); pre = @() })
            }
        }
    }

    foreach ($c in $candidates) {
        $r = Test-PythonCandidate -Exe $c.exe -PreArgs $c.pre -TimeoutMs 6000
        if ($r) { return $r }
    }

    # 最后兜底：Microsoft Store 版 Python 的别名路径（只有确实能执行才采用）
    $stub = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\python.exe'
    $lastResort = Test-PythonCandidate -Exe $stub -PreArgs @() -TimeoutMs 5000
    if ($lastResort) { return $lastResort }
    return $null
}
