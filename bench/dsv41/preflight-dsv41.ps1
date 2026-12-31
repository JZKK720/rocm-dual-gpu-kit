# preflight-dsv41.ps1
# The DeepSeek-V4.1-Flash-1214 (dsv41) load-headroom gate.
# Read-only. Prints PASS/FAIL and exits 0 (pass) or 1 (fail).
#
# WHY (measured 2026-12-30 on the reference box, Strix Halo 8060S + RX 7900 XTX):
#   While the Qwen4 server (qwen4-35b-a3b-balanced, 21.6 GiB dedicated on the
#   RX 7900 XTX) is running, a NEW process gets a DXGI LOCAL budget of only
#   4.69 GiB on that card. strata-dsv41's Windows HIP shim reports
#       free = hipMemGetInfo.free - (card total - DXGI LOCAL budget)
#   so the card looks like ~0 free and the engine places zero experts on it.
#   The rule (user, 2026-12-30): dsv41 and Qwen4 never load together. Qwen4 is
#   stopped first, and the gate confirms the card and commit are whole again.
#
# Thresholds (Qwen-stopped state measured/expected):
#   XTX LOCAL budget  : >= 22 GiB (Qwen resident: 4.69; whole: ~23.9)
#   commit available  : >= 100 GiB (Qwen resident: ~88; whole: ~116 of 159.65)
#   RAM available     : >= 25 GiB (Qwen resident: ~7; whole: ~36)
#   no qwen4 stratum serving the port
#
# Usage:
#   pwsh -File bench/dsv41/preflight-dsv41.ps1
#   pwsh -File bench/dsv41/preflight-dsv41.ps1 -WaitMinutes 2   # poll for WDDM reclaim after a stop
#   pwsh -File bench/dsv41/preflight-dsv41.ps1 -Json            # machine-readable

param(
    [string]$StrataRoot = 'C:\Strata\repo',
    [int]$Port = 8095,
    [double]$MinXtxBudgetGB = 22.0,
    [double]$MinCommitGB = 100.0,
    [double]$MinRamGB = 25.0,
    [int]$WaitMinutes = 0,
    [switch]$Json
)

$ErrorActionPreference = 'Continue'

function Resolve-PreflightPython {
    param([string]$Root)
    $candidates = @(
        (Join-Path $Root 'terminal\.venv\Scripts\python.exe'),
        (Join-Path $Root '.venv\Scripts\python.exe'),
        (Join-Path $Root 'venv\Scripts\python.exe')
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) { return $c }
    }
    $cmd = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Get-DxgiBudget {
    param([string]$ScriptPath, [string]$Python)
    if (-not $Python -or -not (Test-Path $ScriptPath)) { return @() }
    $raw = & $Python $ScriptPath 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $raw) { return @() }
    try { return @($raw | ConvertFrom-Json) } catch { return @() }
}

function Get-OsMemory {
    $os = Get-CimInstance Win32_OperatingSystem
    $ramGB = [math]::Round($os.FreePhysicalMemory * 1KB / 1GB, 2)
    # FreeVirtualMemory is what the system can still commit; TotalVirtualMemorySize is the limit.
    $commitGB = [math]::Round($os.FreeVirtualMemory * 1KB / 1GB, 2)
    $limitGB = [math]::Round($os.TotalVirtualMemorySize * 1KB / 1GB, 2)
    return [pscustomobject]@{ RamAvailableGB = $ramGB; CommitAvailableGB = $commitGB; CommitLimitGB = $limitGB }
}

function Get-PortHealth {
    param([int]$Port)
    try {
        return Invoke-RestMethod -Uri ("http://127.0.0.1:{0}/health" -f $Port) -Method Get -TimeoutSec 4
    } catch { return $null }
}

# Pure verdict: no I/O, unit-testable.
#   $Adapters  : array of dxgi-budget.py records (name, dedicated_gib, budget_gib)
#   $RamGB / $CommitGB : OS numbers
#   $Health    : /health object on the port, or $null
#   $Min*      : thresholds
function Get-Dsv41GateVerdict {
    param(
        [object[]]$Adapters = @(),
        [double]$RamGB = 0,
        [double]$CommitGB = 0,
        [object]$Health = $null,
        [int]$Port = 8095,
        [double]$MinXtxBudgetGB = 22.0,
        [double]$MinCommitGB = 100.0,
        [double]$MinRamGB = 25.0
    )
    $checks = @()
    $xtx = @($Adapters | Where-Object { $_.name -match '7900|RX ?9|7900 XTX' -or ($_.dedicated_gib -ge 20 -and $_.dedicated_gib -le 28) } | Select-Object -First 1)
    if (-not $xtx) {
        $checks += [pscustomobject]@{ Name = 'discrete card'; Pass = $false; Detail = 'no discrete card found in the DXGI probe' }
    } elseif ($null -eq $xtx.budget_gib) {
        $checks += [pscustomobject]@{ Name = 'discrete card budget'; Pass = $false; Detail = ("{0}: DXGI budget not readable" -f $xtx.name) }
    } else {
        $ok = [double]$xtx.budget_gib -ge $MinXtxBudgetGB
        $checks += [pscustomobject]@{
            Name = 'discrete card budget'
            Pass = $ok
            Detail = ("{0}: budget {1} GiB of {2} GiB dedicated (need >= {3})" -f $xtx.name, $xtx.budget_gib, $xtx.dedicated_gib, $MinXtxBudgetGB)
        }
    }
    $checks += [pscustomobject]@{
        Name = 'RAM available'; Pass = ($RamGB -ge $MinRamGB)
        Detail = ("{0} GiB available (need >= {1})" -f $RamGB, $MinRamGB)
    }
    $checks += [pscustomobject]@{
        Name = 'commit available'; Pass = ($CommitGB -ge $MinCommitGB)
        Detail = ("{0} GiB available (need >= {1})" -f $CommitGB, $MinCommitGB)
    }
    $model = if ($Health -and $Health.model) { [string]$Health.model } else { '' }
    $busy = -not [string]::IsNullOrWhiteSpace($model)
    $checks += [pscustomobject]@{
        Name = 'one model at a time'
        Pass = (-not $busy)
        Detail = if ($busy) { "port $Port serves '$model' - stop it first" } else { "nothing serving on port $Port" }
    }
    $pass = -not ($checks | Where-Object { -not $_.Pass })
    return [pscustomobject]@{ Pass = $pass; Checks = $checks; Model = $model; Port = $Port }
}

$probe = Join-Path $PSScriptRoot 'dxgi-budget.py'
$deadline = (Get-Date).AddMinutes($WaitMinutes)

while ($true) {
    $adapters = @(Get-DxgiBudget -ScriptPath $probe -Python (Resolve-PreflightPython -Root $StrataRoot))
    $mem = Get-OsMemory
    $health = Get-PortHealth -Port $Port
    $verdict = Get-Dsv41GateVerdict -Adapters $adapters -RamGB $mem.RamAvailableGB -CommitGB $mem.CommitAvailableGB -Health $health -Port $Port -MinXtxBudgetGB $MinXtxBudgetGB -MinCommitGB $MinCommitGB -MinRamGB $MinRamGB
    if ($verdict.Pass -or (Get-Date) -ge $deadline) { break }
    Start-Sleep -Seconds 5
}

if ($Json) {
    $out = [pscustomobject]@{
        pass = $verdict.Pass
        checks = $verdict.Checks
        adapters = $adapters
        ram_available_gb = $mem.RamAvailableGB
        commit_available_gb = $mem.CommitAvailableGB
        commit_limit_gb = $mem.CommitLimitGB
        port = $Port
        model = $verdict.Model
    }
    $out | ConvertTo-Json -Depth 6
} else {
    ""
    "=== dsv41 load-headroom gate ===" | Write-Host
    foreach ($a in $adapters) {
        $line = "  {0,-30} dedicated {1,6} GiB  shared {2,5} GiB  budget {3,6} GiB" -f $a.name, $a.dedicated_gib, $a.shared_gib, $a.budget_gib
        Write-Host $line
    }
    "  RAM {0} GiB available   commit {1} GiB available of {2} GiB" -f $mem.RamAvailableGB, $mem.CommitAvailableGB, $mem.CommitLimitGB | Write-Host
    foreach ($c in $verdict.Checks) {
        $mark = if ($c.Pass) { 'PASS' } else { 'FAIL' }
        $color = if ($c.Pass) { 'Green' } else { 'Red' }
        Write-Host ("  [{0}] {1}: {2}" -f $mark, $c.Name, $c.Detail) -ForegroundColor $color
    }
    $word = if ($verdict.Pass) { 'PASS - the 7900 XTX is whole and commit has room; dsv41 may start.' } else { 'FAIL - stop Qwen4 and wait for the budget to come back before starting dsv41.' }
    $wcolor = if ($verdict.Pass) { 'Green' } else { 'Red' }
    "  VERDICT: $word" | Write-Host -ForegroundColor $wcolor
}

if ($verdict.Pass) { exit 0 } else { exit 1 }
