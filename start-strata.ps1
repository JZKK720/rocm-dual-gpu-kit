# start-strata.ps1
# Idempotent launcher for the Strata engine on the reference box.
#   1. Health-check http://127.0.0.1:8095/health first — start only if down.
#   2. If starting: use the VERIFIED safe flag set only. --mtp-q4 crashes the
#      engine (0xC0000409) and is rejected here at parse time.
#   3. Warm up with one retried request after the health endpoint loads.
# Port 8095 (8080 is owned by WSL/Docker on the reference box).

param(
    [string]$Base = 'http://127.0.0.1:8095',
    [string]$StrataRoot = 'C:\Strata\repo',
    [string]$ExtraArgs = ''
)

$ErrorActionPreference = 'Continue'

# Safe flag set (FINDINGS.md / STRATA-RESEARCH.md):
#   --mtp --mtp-window 8192 --lookup-chain 3 --vram-reserve-mib 1212
# FORBIDDEN: --mtp-q4 -> 0xC0000409 crash.
# FORBIDDEN env: STRATA_PF_FUSED=1 on gfx1100 -> -12% prefill.
$SafeFlags = @('--mtp', '--mtp-window', '8192', '--lookup-chain', '3', '--vram-reserve-mib', '1212')
$ForbiddenFlags = @('--mtp-q4')

# Parse and validate extra args. Throws on any forbidden flag.
function Parse-SafeStrataArgs {
    param([Parameter(Mandatory)] [string]$Extra)
    if ($Extra -match '--mtp-q4') {
        throw "--mtp-q4 is forbidden: crashes the Strata engine (0xC0000409). Use the safe MTP set instead."
    }
    return @($Extra -split '\s+' | Where-Object { $_ })
}

# Post-load warm-up: issue one health/loaded request with retries.
# Returns $true once the endpoint answers, $false after 1 + $retries attempts.
function Invoke-Warmup {
    param([Parameter(Mandatory)] [string]$Base, [int]$Retries = 1)
    $attempts = 1 + [Math]::Max(0, $Retries)
    for ($i = 1; $i -le $attempts; $i++) {
        try {
            $null = Invoke-RestMethod -Uri "$Base/health" -Method Get -TimeoutSec 600
            return $true
        } catch {
            if ($i -lt $attempts) { Start-Sleep -Seconds 2 }
        }
    }
    return $false
}

function Test-StrataUp {
    try {
        $h = Invoke-RestMethod -Uri "$Base/health" -Method Get -TimeoutSec 5
        return [bool]$h.loaded
    } catch { return $false }
}

"" | Write-Host
"=== start-strata ($Base) ===" | Write-Host -ForegroundColor Cyan

# 1. Idempotency: already up?
if (Test-StrataUp) {
    "  Strata already up and loaded at $Base — nothing to do." | Write-Host -ForegroundColor Green
    exit 0
}

# 2. Start it
$launcher = Join-Path $StrataRoot 'strata.exe'
if (-not (Test-Path $launcher)) {
    # tolerate repo-layout variants
    $launcher = Get-ChildItem $StrataRoot -Filter '*.exe' -Recurse -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty FullName
}
if (-not $launcher) { throw "No Strata executable found under $StrataRoot" }

$extraList = @()
if ($ExtraArgs) { $extraList = Parse-SafeStrataArgs $ExtraArgs }

$argList = @('serve') + $SafeFlags + $extraList
"  Starting: $launcher $($argList -join ' ')" | Write-Host
$proc = Start-Process -FilePath $launcher -ArgumentList $argList -PassThru -WindowStyle Hidden
"  Started PID $($proc.Id); waiting for load..." | Write-Host

# 3. Warm-up with one retried request
$warmed = Invoke-Warmup -Base $Base -Retries 1
if ($warmed) {
    "  Warm-up OK — Strata is serving at $Base." | Write-Host -ForegroundColor Green
    exit 0
} else {
    "  Warm-up FAILED after initial + 1 retry. Check the Strata log." | Write-Host -ForegroundColor Red
    exit 1
}