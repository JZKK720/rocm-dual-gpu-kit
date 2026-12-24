[CmdletBinding()]
param(
    [string]$TaskRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1\tools',
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$ExpectedTaskRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1\tools'
Assert-PowerShellUpgradePath -Path $TaskRoot `
    -ExpectedPath $ExpectedTaskRoot -Name 'TaskRoot' | Out-Null

$taskName = 'PowerShell 7.7.1 System Upgrade'
$systemPwsh = Join-Path $env:SystemRoot `
    'System32\WindowsPowerShell\v1.0\powershell.exe'
$applyScript = Join-Path $TaskRoot 'apply-powershell-771.ps1'

"=== PowerShell 7.7.1 registration (dry-run: $(-not $Apply)) ==="
"  Task name : $taskName"
"  Trigger   : AtStartup"
"  Principal : SYSTEM (RunLevel Highest)"
"  Execute   : $systemPwsh"
"  Apply     : $applyScript"

if (-not $Apply) {
    'DRY-RUN: no task tools copied and no scheduled task registered.'
    return
}

if (-not (Test-PowerShellAdministrator)) {
    throw 'Registering a SYSTEM startup task requires an elevated PowerShell session.'
}

$commonSource = Join-Path $PSScriptRoot 'common.ps1'
$applySource = Join-Path $PSScriptRoot 'apply-powershell-771.ps1'
if (-not (Test-Path -LiteralPath $commonSource -PathType Leaf)) {
    throw "PowerShell upgrade common script not found: $commonSource"
}
if (-not (Test-Path -LiteralPath $applySource -PathType Leaf)) {
    throw "PowerShell upgrade apply script not found: $applySource"
}

$versionRoot = Split-Path -Parent $TaskRoot
$upgradeRoot = Split-Path -Parent $versionRoot
foreach ($directory in @($upgradeRoot, $versionRoot, $TaskRoot)) {
    New-Item $directory -ItemType Directory -Force | Out-Null
    Set-PowerShellUpgradeDirectoryAcl -Path $directory
}

foreach ($destination in @(
    (Join-Path $TaskRoot 'common.ps1'),
    (Join-Path $TaskRoot 'apply-powershell-771.ps1')
)) {
    if (Test-Path -LiteralPath $destination) {
        $destinationItem = Get-Item -LiteralPath $destination -Force `
            -ErrorAction Stop
        if ($destinationItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "PowerShell upgrade script is a reparse point: $destination"
        }
        Remove-Item -LiteralPath $destination -Force -ErrorAction Stop
    }
}
Copy-Item -LiteralPath $commonSource -Destination $TaskRoot -Force
Copy-Item -LiteralPath $applySource -Destination $TaskRoot -Force
Set-PowerShellUpgradeTreeSecurity -Path $TaskRoot | Out-Null
Assert-PowerShellUpgradeTreeSecurity -Path $TaskRoot | Out-Null

$action = New-ScheduledTaskAction -Execute $systemPwsh `
    -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$applyScript`""
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' `
    -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::FromMinutes(15))
Register-ScheduledTask -TaskName $taskName -Action $action `
    -Trigger $trigger -Principal $principal -Settings $settings `
    -Force -ErrorAction Stop | Out-Null

"Registered $taskName for the next startup."
