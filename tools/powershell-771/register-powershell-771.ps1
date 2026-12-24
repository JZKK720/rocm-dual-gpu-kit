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
$ExpectedCommonScriptSha256 =
    '493C692EF246599EFB333CF58048D6D2451D8EA9F20090E285D69C6EC26A390A'
$ExpectedApplyScriptSha256 =
    'B7B8D65BA6677ACC384F1DBEB2F15E18D18B7FFD57701733D92732C607DE78D0'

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
Assert-PowerShellScriptIntegrity -Path $commonSource `
    -ExpectedSha256 $ExpectedCommonScriptSha256 `
    -Name 'Source common.ps1' | Out-Null
Assert-PowerShellScriptIntegrity -Path $applySource `
    -ExpectedSha256 $ExpectedApplyScriptSha256 `
    -Name 'Source apply-powershell-771.ps1' | Out-Null

$versionRoot = Split-Path -Parent $TaskRoot
$upgradeRoot = Split-Path -Parent $versionRoot
foreach ($directory in @($upgradeRoot, $versionRoot, $TaskRoot)) {
    New-Item $directory -ItemType Directory -Force | Out-Null
    Set-PowerShellUpgradeDirectoryAcl -Path $directory
}

foreach ($file in @(
    @{
        Source = $commonSource
        Destination = Join-Path $TaskRoot 'common.ps1'
        ExpectedSha256 = $ExpectedCommonScriptSha256
        Name = 'Destination common.ps1'
    },
    @{
        Source = $applySource
        Destination = Join-Path $TaskRoot 'apply-powershell-771.ps1'
        ExpectedSha256 = $ExpectedApplyScriptSha256
        Name = 'Destination apply-powershell-771.ps1'
    }
)) {
    $destination = $file.Destination
    if (Test-Path -LiteralPath $destination) {
        Assert-PowerShellScriptIntegrity -Path $destination `
            -ExpectedSha256 $file.ExpectedSha256 -Name $file.Name | Out-Null
        Remove-Item -LiteralPath $destination -Force -ErrorAction Stop
    }
    Copy-Item -LiteralPath $file.Source -Destination $destination `
        -Force -ErrorAction Stop
    Assert-PowerShellScriptIntegrity -Path $destination `
        -ExpectedSha256 $file.ExpectedSha256 -Name $file.Name | Out-Null
}
Set-PowerShellUpgradeTreeSecurity -Path $TaskRoot | Out-Null
Assert-PowerShellUpgradeTreeSecurity -Path $TaskRoot | Out-Null

$action = New-ScheduledTaskAction -Execute $systemPwsh `
    -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$applyScript`""
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' `
    -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::FromMinutes(15))
Register-ScheduledTask -TaskName $taskName -Action $action `
    -Trigger $trigger -Principal $principal -Settings $settings `
    -Force -ErrorAction Stop | Out-Null

"Registered $taskName for the next startup."
