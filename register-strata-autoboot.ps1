# register-strata-autoboot.ps1
# Registers (or replaces) the "Strata Server (autoboot)" scheduled task.
#
# Two modes:
#   default (SYSTEM) : Trigger AtStartup, Principal SYSTEM/RunLevel Highest.
#                      Runs before any logon; requires an elevated shell.
#   -User            : Trigger AtLogOn, Principal the current user (Interactive).
#                      Runs in the interactive desktop session (best chance of a
#                      working GPU context) and needs NO elevation.
#
# The wrapper runs in a hidden PowerShell process so Task Scheduler receives
# the wrapper's real exit code.
# Dry-run by default; pass -Apply to commit (mirrors cap-pagefile.ps1).
# -Apply in SYSTEM mode needs elevation; pass -Elevate to relaunch elevated.

[CmdletBinding()]
param(
    [string]$TaskName = 'Strata Server (autoboot)',
    [string]$KitRoot = $PSScriptRoot,
    [ValidateSet('AtStartup','AtLogOn')][string]$Trigger = 'AtStartup',
    [switch]$User,
    [switch]$Apply,
    [switch]$Elevate
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'strata-autoboot-common.ps1')

$pwshPath = Get-StrataPwshPath
$action = Get-StrataAutobootAction -ScriptPath (Join-Path $KitRoot 'start-strata-autoboot.ps1') -Pwsh $pwshPath

# A user task must run at logon; SYSTEM can run at startup.
$effectiveTrigger = if ($User) { 'AtLogOn' } else { $Trigger }
$principalDesc = if ($User) { "$env:USERDOMAIN\$env:USERNAME (Interactive)" } else { 'SYSTEM (RunLevel Highest)' }
$needsElevation = -not $User

"" | Write-Host
"=== register-strata-autoboot (dry-run: $(-not $Apply)) ===" | Write-Host
"  Task name : $TaskName" | Write-Host
"  Trigger   : $effectiveTrigger" | Write-Host
"  Principal : $principalDesc" | Write-Host
"  Execute   : $($action.Execute)" | Write-Host
"  Arguments : $($action.Arguments)" | Write-Host
"  Headless  : $($action.Headless)" | Write-Host
"  Elevation : $(if ($needsElevation) { 'required' } else { 'not required' })" | Write-Host

if (-not $Apply) {
    "" | Write-Host
    "  dry-run: no task registered. Re-run with -Apply to commit." | Write-Host -ForegroundColor Yellow
    exit 0
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($needsElevation -and -not $isAdmin) {
    if ($Elevate) {
        "  not elevated - relaunching with -Verb RunAs ..." | Write-Host -ForegroundColor Yellow
        $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File', (Join-Path $KitRoot 'register-strata-autoboot.ps1'), '-Apply')
        Start-Process -FilePath $pwshPath -ArgumentList $argList -Verb RunAs
        exit 0
    }
    throw "registering a SYSTEM task requires an elevated shell. Re-run from Administrator pwsh, pass -Elevate, or use -User for the no-elevation logon task."
}

$act = New-ScheduledTaskAction -Execute $action.Execute -Argument $action.Arguments
$trg = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$pri = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
if (-not $User) {
    $trg = New-ScheduledTaskTrigger -AtStartup
    $pri = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
}
$set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 5)
try {
    Register-ScheduledTask -TaskName $TaskName -Action $act -Trigger $trg -Principal $pri `
        -Settings $set -Description "Starts the Strata inference engine headless ($effectiveTrigger)." -Force -ErrorAction Stop | Out-Null
} catch {
    $hint = if ($_.Exception.Message -match 'denied|拒绝') {
        "Access denied for '$TaskName'. A task with this name already exists and is protected (likely a SYSTEM task). Re-run elevated (-Elevate), or use a clean name."
    } else { $_.Exception.Message }
    throw $hint
}
"  registered: $TaskName ($effectiveTrigger)" | Write-Host -ForegroundColor Green
exit 0
