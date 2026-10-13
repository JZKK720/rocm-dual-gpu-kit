# get-strata-status.ps1
# Read-only status for the Strata server: HTTP health, processes, RAM headroom,
# and the autoboot task states. Answers "is it on, and will it come back?".
# Mutates nothing. Exit code: 0 if serving, 2 if down (so it can gate scripts).

param(
    [string]$Base = 'http://127.0.0.1:8095',
    [string]$StrataRoot = 'C:\Strata\repo',
    [double]$MinAvailableGB = 50.0
)

$ErrorActionPreference = 'Continue'

function Get-StrataProcesses {
    param([string]$Root)
    Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -in @('strata.exe', 'python.exe', 'pythonw.exe') -and
        $_.CommandLine -and ($_.CommandLine -match 'strata\.exe' -or $_.CommandLine -match 'server\.py')
    }
}

function Test-StrataHealthy {
    param([string]$Base)
    try { return [bool](Invoke-RestMethod -Uri "$Base/health" -Method Get -TimeoutSec 5).loaded } catch { return $false }
}

"" | Write-Host
"=== Strata status ===" | Write-Host -ForegroundColor Cyan

# 1. HTTP.
$h = $null
try { $h = Invoke-RestMethod -Uri "$Base/health" -Method Get -TimeoutSec 5 } catch { }
$serving = ($h -and $h.loaded)
if ($serving) {
    "  HTTP        : UP   at $Base  (loaded:true)"
    "  Model       : $($h.model)   max_context: $($h.max_context)"
} elseif ($h) {
    "  HTTP        : UP   at $Base  but loaded:false (still paging in)"
} else {
    "  HTTP        : DOWN at $Base" | Write-Host -ForegroundColor Yellow
}

# 2. Processes.
$procs = Get-StrataProcesses -Root $StrataRoot
$hosts = @($procs | Where-Object { $_.Name -ne 'strata.exe' })
$engines = @($procs | Where-Object { $_.Name -eq 'strata.exe' })
"  Processes   : $($hosts.Count) host, $($engines.Count) engine"
foreach ($e in $engines) {
    $ws = (Get-Process -Id $e.ProcessId -ErrorAction SilentlyContinue).PagedMemorySize64
    if ($ws) { "                engine PID $($e.ProcessId) commits $([math]::Round($ws/1GB,2)) GB" }
}

# 3. RAM headroom vs the load requirement.
$avail = [math]::Round((Get-Counter '\Memory\Available MBytes' -ErrorAction SilentlyContinue).CounterSamples[0].CookedValue / 1024, 2)
"  RAM         : $avail GB available (threshold $MinAvailableGB GB)"

# 4. Autoboot tasks. A SYSTEM task is ACL-protected: Get-ScheduledTask cannot see
#    it from a non-elevated shell, so fall back to schtasks and treat
#    "Access is denied" as "registered" (a nonexistent task reports "cannot find").
"  Autoboot    :"
foreach ($n in @('Strata Server (autoboot)', 'Strata AtLogOn')) {
    $t = Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue
    if ($t) {
        $trg = ($t.Triggers | ForEach-Object { $_.CimClass.CimClassName -replace 'MSFT_Task','' -replace 'Trigger','' }) -join ','
        "                $n : $($t.State)  ($trg, $($t.Principal.UserId))"
    } else {
        $q = (schtasks /Query /TN $n 2>&1 | Out-String)
        if ($q -match 'denied|拒绝') {
            "                $n : registered (SYSTEM; run elevated to view state)"
        } else {
            "                $n : not registered"
        }
    }
}

# 5. Quick verdict.
"" | Write-Host
if ($serving) {
    "  Verdict: SERVING. Autoboot will restart it after a reboot." | Write-Host -ForegroundColor Green
    exit 0
} else {
    "  Verdict: NOT serving. Start it with start-strata.ps1." | Write-Host -ForegroundColor Yellow
    exit 2
}
