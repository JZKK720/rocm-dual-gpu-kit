# start-strata-autoboot.ps1
# Unattended boot-time wrapper for the Strata engine.
#   1. RAM preflight (preflight-ram.ps1)            - abort below the Available-RAM threshold.
#   2. Console start (strata-console.ps1 -Action startdefault) - stop the other
#      model, start the startup-default role, wait for /health.
#   3. Append a timestamped verdict to the autoboot log.
# Invoked by the "Strata Server (autoboot)" scheduled task as hidden PowerShell.
# Exit codes: 0 served+warm | 1 preflight failed | 2 duplicate/load/warm-up failed.

[CmdletBinding()]
param(
    [string]$KitRoot = $PSScriptRoot,
    [string]$LogPath = 'C:\Strata\repo\strata-autoboot.log',
    [string]$LockPath = 'C:\Strata\repo\.strata-autoboot.lock',
    [switch]$SkipPreflight
)

$ErrorActionPreference = 'Continue'

# The shared helpers ship beside this script; KitRoot only locates preflight/launcher.
. (Join-Path $PSScriptRoot 'strata-autoboot-common.ps1')

$pwsh = Get-StrataPwshPath
Write-StrataAutobootLog -Path $LogPath -Message 'autoboot: begin'

$lockDirectory = Split-Path -Parent $LockPath
try {
    if ($lockDirectory) {
        New-Item -ItemType Directory -Path $lockDirectory -Force -ErrorAction Stop | Out-Null
    }
    $lock = [System.IO.FileStream]::new(
        $LockPath,
        [System.IO.FileMode]::OpenOrCreate,
        [System.IO.FileAccess]::ReadWrite,
        [System.IO.FileShare]::None
    )
} catch [System.IO.IOException] {
    if (($_.Exception.HResult -band 0xffff) -eq 32) {
        Write-StrataAutobootLog -Path $LogPath -Message 'autoboot: skipped - another boot instance is already running'
        exit 2
    }
    Write-StrataAutobootLog -Path $LogPath -Message "autoboot: FAILED - could not acquire lock: $($_.Exception.Message.Trim())"
    exit 2
} catch {
    Write-StrataAutobootLog -Path $LogPath -Message "autoboot: FAILED - could not acquire lock: $($_.Exception.Message.Trim())"
    exit 2
}

try {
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

    # The Strata server console is the one launcher: -Action startdefault reads
    # the startup default role (file .strata-default-profile beside the Strata
    # checkout) and starts it, stopping any other model first. One model, one
    # server, one console.
    $console = Join-Path $KitRoot 'strata-console.ps1'
    if (-not (Test-Path -LiteralPath $console)) {
        Write-StrataAutobootLog -Path $LogPath -Message "autoboot: FAILED - strata-console.ps1 not found at $console"
        exit 2
    }
    & $pwsh -NoProfile -ExecutionPolicy Bypass -File $console -Action startdefault | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-StrataAutobootLog -Path $LogPath -Message "autoboot: FAILED - console exit $LASTEXITCODE"
        exit 2
    }

    Write-StrataAutobootLog -Path $LogPath -Message 'autoboot: OK - Strata serving at http://127.0.0.1:8095'
    exit 0
} finally {
    $lock.Dispose()
}
