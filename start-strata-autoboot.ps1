# start-strata-autoboot.ps1
# Unattended boot-time wrapper for the Strata engine.
#   1. RAM preflight (preflight-ram.ps1)      - abort below the Available-RAM threshold.
#   2. Idempotent launcher (start-strata.ps1) - health-check, start, warm-up.
#   3. Append a timestamped verdict to the autoboot log.
# Invoked by the "Strata Server (autoboot)" scheduled task as
#   conhost.exe --headless pwsh.exe -NoProfile -ExecutionPolicy Bypass -File <this script>
# Exit codes: 0 served+warm | 1 preflight failed | 2 load/warm-up failed.

[CmdletBinding()]
param(
    [string]$KitRoot = $PSScriptRoot,
    [string]$LogPath = 'C:\Strata\repo\strata-autoboot.log',
    [switch]$SkipPreflight
)

$ErrorActionPreference = 'Continue'

# The shared helpers ship beside this script; KitRoot only locates preflight/launcher.
. (Join-Path $PSScriptRoot 'strata-autoboot-common.ps1')

$pwsh = Get-StrataPwshPath
Write-StrataAutobootLog -Path $LogPath -Message 'autoboot: begin'

if (-not $SkipPreflight) {
    $pf = Join-Path $KitRoot 'preflight-ram.ps1'
    if (Test-Path $pf) {
        & $pwsh -NoProfile -ExecutionPolicy Bypass -File $pf | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-StrataAutobootLog -Path $LogPath -Message "autoboot: skipped - RAM preflight failed (exit $LASTEXITCODE)"
            exit 1
        }
        Write-StrataAutobootLog -Path $LogPath -Message 'autoboot: RAM preflight PASS'
    } else {
        Write-StrataAutobootLog -Path $LogPath -Message "autoboot: preflight not found at $pf - continuing"
    }
}

$launcher = Join-Path $KitRoot 'start-strata.ps1'
& $pwsh -NoProfile -ExecutionPolicy Bypass -File $launcher | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-StrataAutobootLog -Path $LogPath -Message "autoboot: FAILED - launcher exit $LASTEXITCODE"
    exit 2
}

Write-StrataAutobootLog -Path $LogPath -Message 'autoboot: OK - Strata serving at http://127.0.0.1:8095'
exit 0
