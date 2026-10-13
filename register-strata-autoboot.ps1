# register-strata-autoboot.ps1
# Registers (or replaces) the "Strata Server (autoboot)" scheduled task.
#   Trigger   : At startup
#   Principal : SYSTEM, RunLevel Highest
#   Action    : headless wrapper (start-strata-autoboot.ps1)
# Dry-run by default; pass -Apply to commit (mirrors cap-pagefile.ps1).
# -Apply needs elevation; pass -Elevate to relaunch elevated automatically.

[CmdletBinding()]
param(
    [string]$TaskName = 'Strata Server (autoboot)',
    [string]$KitRoot = $PSScriptRoot,
    [switch]$Apply,
    [switch]$Elevate
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'strata-autoboot-common.ps1')

$pwshPath = Get-StrataPwshPath
$action = Get-StrataAutobootAction -ScriptPath (Join-Path $KitRoot 'start-strata-autoboot.ps1') -Pwsh $pwshPath

"" | Write-Host
"=== register-strata-autoboot (dry-run: $(-not $Apply)) ===" | Write-Host
"  Task name : $TaskName" | Write-Host
"  Trigger   : At startup" | Write-Host
"  Principal : SYSTEM (RunLevel Highest)" | Write-Host
"  Execute   : $($action.Execute)" | Write-Host
"  Arguments : $($action.Arguments)" | Write-Host
"  Headless  : $($action.Headless)" | Write-Host

if (-not $Apply) {
    "" | Write-Host
    "  dry-run: no task registered. Re-run with -Apply to commit." | Write-Host -ForegroundColor Yellow
    exit 0
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    if ($Elevate) {
        "  not elevated - relaunching with -Verb RunAs ..." | Write-Host -ForegroundColor Yellow
        $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File', (Join-Path $KitRoot 'register-strata-autoboot.ps1'), '-Apply')
        Start-Process -FilePath $pwshPath -ArgumentList $argList -Verb RunAs
        exit 0
    }
    throw "registering a SYSTEM task requires an elevated shell. Re-run from Administrator pwsh, or pass -Elevate."
}

$act = New-ScheduledTaskAction -Execute $action.Execute -Argument $action.Arguments
$trg = New-ScheduledTaskTrigger -AtStartup
$pri = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 5)
Register-ScheduledTask -TaskName $TaskName -Action $act -Trigger $trg -Principal $pri `
    -Settings $set -Description 'Starts the Strata inference engine at boot (headless).' -Force | Out-Null
"  registered: $TaskName" | Write-Host -ForegroundColor Green
exit 0
