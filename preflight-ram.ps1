# preflight-ram.ps1
# RAM preflight for large-model serving on Strix Halo.
# Threshold: 50.0 GB *Available* (OS-reported Available, not Free) before
# launching the Strata engine or a large Ollama model. Below the threshold,
# suggests shutting down Docker Desktop / WSL first — their VMs hold tens of GB.
# Read-only: prints the verdict and exits non-zero on failure.
#
# WHY 50 GB (measured 2026-10-13): the Strata IQ2_XS engine commits ~53 GB
# (log: "memory: 0 MiB resident, 54126 MiB committed") on this 63.65 GB box.
# The earlier 45 GB gate admitted loads that then thrashed — the verify step
# stalled with 21 MiB RAM available and 17M page faults, and Strata's own
# watchdog dumped stacks and restarted the engine (38 such `strata-stall-*.dmp`
# files since 2026-10-07). 50 GB leaves ~11 GB for Windows and the desktop, so
# the load succeeds instead of page-faulting. Below 50 GB, reclaim RAM first.

param(
    [double]$MinAvailableGB = 50.0
)

$ErrorActionPreference = 'Stop'

# OS-reported *Available* (what the OS can hand out right now), not Free
# (FreePageAndNonPaged excludes reclaimable standby).
function Get-RamAvailableGB {
    $os = Get-CimInstance Win32_OperatingSystem
    return [math]::Round($os.FreePhysicalMemory * 1KB / 1GB, 2)
}

$avail = Get-RamAvailableGB
$totalGB = [math]::Round((Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize * 1KB / 1GB, 2)

"" | Write-Host
"=== RAM preflight ===" | Write-Host
"  Total visible : $totalGB GB" | Write-Host
"  Available     : $avail GB (OS-reported Available)" | Write-Host
"  Threshold     : $MinAvailableGB GB Available" | Write-Host

if ($avail -ge $MinAvailableGB) {
    "  Verdict: PASS — enough Available RAM for the load path." | Write-Host -ForegroundColor Green
    exit 0
} else {
    "  Verdict: FAIL — below the $MinAvailableGB GB Available threshold." | Write-Host -ForegroundColor Red
    "" | Write-Host
    "  Biggest reclaim: Docker Desktop and WSL2 VMs hold tens of GB." | Write-Host -ForegroundColor Yellow
    "    1. Quit Docker Desktop (tray icon -> Quit), then:" | Write-Host -ForegroundColor Yellow
    "       wsl --shutdown" | Write-Host -ForegroundColor Yellow
    "    2. Close other VMs/heavy processes, then re-run this script." | Write-Host -ForegroundColor Yellow
    exit 1
}