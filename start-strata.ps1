# start-strata.ps1
# Idempotent launcher for the Strata HTTP server on the reference box.
#   1. Health-check http://127.0.0.1:8095/health first — start only if down.
#   2. If starting: launch the HTTP host (serve\server.py) with the verified
#      config. The config carries the VERIFIED safe arg set (including the MTP
#      flags). --mtp-q4 crashes the engine (0xC0000409) and is rejected here if
#      it appears in the config or in -ExtraArgs.
#   3. Warm up with one retried request after the health endpoint loads.
# Port 8095 (8080 is owned by WSL/Docker on the reference box).
#
# ARCHITECTURE NOTE: server.py is the OpenAI-compatible HTTP host; it spawns
# `strata.exe --serve <config args>` over stdio. Launching strata.exe directly
# does NOT serve HTTP (no /health, no /v1/chat/completions) and, without the
# model args, loads no model — which is why this script must start server.py.

param(
    [string]$Base = 'http://127.0.0.1:8095',
    [string]$StrataRoot = 'C:\Strata\repo',
    [string]$Config = 'C:\Strata\repo\strata-iq2_xs.json',
    [int]$Port = 8095,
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
            # 1. Wait for the model to actually load. While the host is still
            #    binding the port, /health refuses the connection — that throws,
            #    the attempt fails fast, and the retry budget (set by the caller
            #    for the cold-start window) covers the startup wait.
            $loaded = $false
            for ($p = 0; $p -lt 120; $p++) {
                $h = Invoke-RestMethod -Uri "$Base/health" -Method Get -TimeoutSec 15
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

# Resolve the HTTP host: the venv python plus serve\server.py. A venv python is
# preferred (it carries the server's dependencies); a PATH python is the fallback.
function Resolve-StrataServer {
    param([Parameter(Mandatory)] [string]$Root)
    $server = Join-Path $Root 'serve\server.py'
    if (-not (Test-Path $server)) { throw "server.py not found at $server" }
    foreach ($py in @((Join-Path $Root '.venv\Scripts\python.exe'), (Join-Path $Root 'venv\Scripts\python.exe'))) {
        if (Test-Path $py) { return [pscustomobject]@{ Python = $py; Server = $server } }
    }
    $py = (Get-Command python.exe -ErrorAction SilentlyContinue).Source
    if (-not $py) { throw "No python found (looked for $Root\.venv\Scripts\python.exe and PATH)" }
    return [pscustomobject]@{ Python = $py; Server = $server }
}

# Reject a config (or extra args) that would crash the engine. Kept separate from
# Parse-SafeStrataArgs so the forbidden flag is caught wherever it appears.
function Assert-SafeStrataConfig {
    param([Parameter(Mandatory)] [string]$Config, [string]$Extra = '')
    if (-not (Test-Path $Config)) { throw "config not found: $Config" }
    if ((Get-Content $Config -Raw) -match '--mtp-q4') {
        throw "--mtp-q4 is forbidden in ${Config}: crashes the Strata engine (0xC0000409)."
    }
    if ($Extra -match '--mtp-q4') {
        throw "--mtp-q4 is forbidden: crashes the Strata engine (0xC0000409). Use the safe MTP set instead."
    }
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

# 2. Start it — the HTTP host (server.py), which spawns the engine with the
#    config's verified model args.
Assert-SafeStrataConfig -Config $Config -Extra $ExtraArgs

$extraList = @()
if ($ExtraArgs) { $extraList = Parse-SafeStrataArgs $ExtraArgs }

$srv = Resolve-StrataServer -Root $StrataRoot
$argList = @($srv.Server, '--engine', 'strata', '--config', $Config, '--port', "$Port") + $extraList
"  Starting: $($srv.Python) $($argList -join ' ')" | Write-Host
$proc = Start-Process -FilePath $srv.Python -ArgumentList $argList -PassThru -WindowStyle Hidden -WorkingDirectory $StrataRoot
"  Started server PID $($proc.Id); waiting for load (first request can take minutes)..." | Write-Host

# 3. Warm-up with a startup-sized retry budget: the cold-start window is bounded
#    by how long the host takes to bind the port and page the model in.
$warmed = Invoke-Warmup -Base $Base -Retries 40
if ($warmed) {
    "  Warm-up OK — Strata is serving at $Base." | Write-Host -ForegroundColor Green
    exit 0
} else {
    "  Warm-up FAILED after initial + 40 retries. Check the Strata log." | Write-Host -ForegroundColor Red
    exit 1
}