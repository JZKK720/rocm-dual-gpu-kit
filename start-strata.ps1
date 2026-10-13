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

# Post-load warm-up. /health alone is NOT a serving guarantee (the health
# endpoint can answer 200 with loaded:false while the model is still paging
# in, and loaded:true can be stale — Strata issue #29: the first real request
# after load can stall 60 s). So: poll /health until loaded:true, then issue
# ONE small real completion request to absorb the stall, with the retry
# budget applied to the whole cycle. Returns $true only after a real request
# succeeds.
function Invoke-Warmup {
    param([Parameter(Mandatory)] [string]$Base, [int]$Retries = 1)
    $attempts = 1 + [Math]::Max(0, $Retries)
    for ($i = 1; $i -le $attempts; $i++) {
        try {
            # 1. Wait for the model to actually load.
            $loaded = $false
            for ($p = 0; $p -lt 120; $p++) {
                $h = Invoke-RestMethod -Uri "$Base/health" -Method Get -TimeoutSec 600
                if ($h.loaded) { $loaded = $true; break }
                Start-Sleep -Seconds 2
            }
            if (-not $loaded) { throw "server up but model never reported loaded" }

            # 2. One real request: this is what absorbs the first-request stall.
            $body = @{
                model            = 'strata'
                messages         = @(@{ role = 'user'; content = 'warmup ping. Reply with: ok' })
                max_tokens       = 4
                temperature      = 0
                reasoning_effort = 'none'
                stream           = $false
            } | ConvertTo-Json -Depth 5
            $null = Invoke-RestMethod -Uri "$Base/v1/chat/completions" -Method Post `
                -Body $body -ContentType 'application/json' -TimeoutSec 600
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

# Resolve the engine binary. The reference layout puts it at engine\strata.exe;
# a bare strata.exe at the root is also accepted. The recursive fallback accepts
# only a strata-named binary, so a sibling tool (cmake-gui.exe, ffmpeg.exe) can
# never be launched by mistake.
function Resolve-StrataLauncher {
    param([Parameter(Mandatory)] [string]$Root)
    foreach ($candidate in @((Join-Path $Root 'engine\strata.exe'), (Join-Path $Root 'strata.exe'))) {
        if (Test-Path $candidate) { return $candidate }
    }
    $fallback = Get-ChildItem $Root -Filter 'strata*.exe' -Recurse -ErrorAction SilentlyContinue |
        Sort-Object FullName | Select-Object -First 1 -ExpandProperty FullName
    if ($fallback) { return $fallback }
    throw "No Strata executable found under $Root (looked for engine\strata.exe, strata.exe, strata*.exe)"
}

"" | Write-Host
"=== start-strata ($Base) ===" | Write-Host -ForegroundColor Cyan

# 1. Idempotency. Up-but-idle servers (health reachable, loaded:false) are NOT
# "already serving" — fall through to warm-up instead of exiting, so an idle
# instance gets loaded rather than the caller believing it is served.
if (Test-StrataUp) {
    "  Strata already up and loaded at $Base — skipping start, running warm-up." | Write-Host -ForegroundColor Green
    $warmed = Invoke-Warmup -Base $Base -Retries 1
    if ($warmed) {
        "  Warm-up OK — Strata is serving at $Base." | Write-Host -ForegroundColor Green
        exit 0
    }
    "  Server was up but warm-up FAILED (model never loaded or request stalled). Check the Strata log." | Write-Host -ForegroundColor Red
    exit 1
}

# 2. Start it
$launcher = Resolve-StrataLauncher -Root $StrataRoot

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