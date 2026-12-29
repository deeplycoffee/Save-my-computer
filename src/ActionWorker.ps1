[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('prepare', 'execute', 'undo-prepare', 'undo-execute', 'catalog', 'schedule-status', 'reminder-snooze', 'refresh-startup', 'open-tool')]
    [string]$Command,
    [string]$RequestFile,
    [Parameter(Mandatory = $true)]
    [string]$ResponseFile,
    [string]$DataDir = (Join-Path $env:LOCALAPPDATA 'PCCheckLocal'),
    [string]$ProjectRoot = ''
)

if (-not $ProjectRoot) { $ProjectRoot = Split-Path -Parent $PSScriptRoot }
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)

Import-Module (Join-Path $PSScriptRoot 'PCHealth.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'PCHealth.Collect.psm1')
Import-Module (Join-Path $PSScriptRoot 'PCHealth.Actions.psm1')

$envelope = $null
try {
    Initialize-Directory $DataDir
    Initialize-Directory (Join-Path $DataDir 'plans')
    $req = $null
    if ($RequestFile) {
        $req = Read-JsonFile -Path $RequestFile -Default $null
        if ($null -eq $req -and (Test-Path -LiteralPath $RequestFile)) {
            throw '请求文件 JSON 解析失败'
        }
    }
    if ($null -eq $req) { $req = [pscustomobject]@{} }

    switch ($Command) {
        'prepare' { $data = Invoke-PlanPrepare $DataDir $req $ProjectRoot }
        'execute' { $data = Invoke-PlanExecute $DataDir $req $ProjectRoot }
        'undo-prepare' { $data = Invoke-UndoPrepare $DataDir $req $ProjectRoot }
        'undo-execute' { $data = Invoke-UndoExecute $DataDir $req $ProjectRoot }
        'catalog' {
            $data = [pscustomobject]@{
                settings = @(Get-SettingsCatalog (Read-JsonFile -Path (Join-Path $DataDir 'latest.json') -Default $null))
                schedule = Get-WeeklyReminderStatus $DataDir $ProjectRoot
                bundles = @(Get-BackupBundles $DataDir)
                audit = @(Read-AuditTail $DataDir 100)
                isAdmin = Test-CurrentProcessAdmin
            }
        }
        'schedule-status' { $data = Get-WeeklyReminderStatus $DataDir $ProjectRoot }
        'reminder-snooze' { $data = Set-ReminderSnooze $DataDir }
        'refresh-startup' {
            $st = Get-StartupData $DataDir
            $latestPath = Join-Path $DataDir 'latest.json'
            $latest = Read-JsonFile -Path $latestPath -Default $null
            if ($latest -and $latest.PSObject.Properties['startup']) {
                $latest.startup = $st
                Write-JsonFile -Path $latestPath -Data $latest -Depth 30
            }
            $data = $st
        }
        'open-tool' {
            $tool = [string]$req.tool
            if (-not $tool) { throw '缺少 tool 参数' }
            $title = Open-SafeSystemTool $tool
            $data = [pscustomobject]@{ opened = $true; title = $title }
        }
    }
    $envelope = [ordered]@{ ok = $true; data = $data }
} catch {
    $envelope = [ordered]@{ ok = $false; error = $_.Exception.Message }
}

Write-JsonFile -Path $ResponseFile -Data $envelope -Depth 20
exit 0
