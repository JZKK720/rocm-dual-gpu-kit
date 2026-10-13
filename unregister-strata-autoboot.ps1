# unregister-strata-autoboot.ps1
# Removes the "Strata Server (autoboot)" scheduled task.
# Dry-run by default; pass -Apply to commit. -Apply needs elevation (-Elevate relaunches).

[CmdletBinding()]
param(
    [string]$TaskName = 'Strata Server (autoboot)',
    [string]$KitRoot = $PSScriptRoot,
    [switch]$Apply,
    [switch]$Elevate
)

$ErrorActionPreference = 'Stop'

$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
"" | Write-Host
"=== unregister-strata-autoboot (dry-run: $(-not $Apply)) ===" | Write-Host
if (-not $task) {
    "  task '$TaskName' is not registered - nothing to do." | Write-Host
    exit 0
}
"  would remove: $TaskName (current state: $($task.State))" | Write-Host

if (-not $Apply) {
    "  dry-run: no task removed. Re-run with -Apply." | Write-Host -ForegroundColor Yellow
    exit 0
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    if ($Elevate) {
        $pwshPath = (Get-Command pwsh.exe -ErrorAction SilentlyContinue).Source
        if (-not $pwshPath) { $pwshPath = (Get-Command powershell.exe).Source }
        "  not elevated - relaunching with -Verb RunAs ..." | Write-Host -ForegroundColor Yellow
        $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File', (Join-Path $KitRoot 'unregister-strata-autoboot.ps1'), '-Apply')
        Start-Process -FilePath $pwshPath -ArgumentList $argList -Verb RunAs
        exit 0
    }
    throw "removing a SYSTEM task requires elevation. Pass -Elevate or run elevated."
}

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
"  removed: $TaskName" | Write-Host -ForegroundColor Green
exit 0
