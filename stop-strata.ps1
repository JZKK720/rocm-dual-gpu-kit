# stop-strata.ps1
# Stops the Strata HTTP server and its engine child cleanly.
#   1. Finds the server.py host processes and their strata.exe children.
#   2. Stops the engine (strata.exe) first, then the python host, so the host
#      does not respawn the engine during shutdown.
#   3. Verifies /health is down.
# -IncludeTasks also disables the autoboot scheduled tasks, so a stopped server
# does not come back at the next logon/boot.

param(
    [string]$Base = 'http://127.0.0.1:8095',
    [string]$StrataRoot = 'C:\Strata\repo',
    [switch]$IncludeTasks
)

$ErrorActionPreference = 'Continue'

function Get-StrataProcesses {
    param([string]$Root)
    $procs = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -in @('strata.exe', 'python.exe', 'pythonw.exe') -and
        $_.CommandLine -and (
            $_.CommandLine -match 'strata\.exe' -or
            $_.CommandLine -match 'server\.py'
        ) -and (
            $_.CommandLine -match [regex]::Escape($Root) -or
            $_.CommandLine -match 'strata\.exe'
        )
    }
    return $procs
}

"" | Write-Host
"=== stop-strata ($Base) ===" | Write-Host -ForegroundColor Cyan

$procs = Get-StrataProcesses -Root $StrataRoot
if (-not $procs) {
    "  No Strata processes found." | Write-Host
} else {
    # Engine first, then the python host that spawned it.
    $ordered = $procs | Sort-Object { if ($_.Name -eq 'strata.exe') { 0 } else { 1 } }, ProcessId
    foreach ($p in $ordered) {
        try {
            Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop
            "  stopped $($p.Name) PID $($p.ProcessId)" | Write-Host -ForegroundColor Yellow
        } catch {
            "  already gone: $($p.Name) PID $($p.ProcessId)" | Write-Host
        }
    }
}

# Give Windows a moment, then sweep any strata.exe stragglers.
Start-Sleep -Seconds 3
foreach ($e in (Get-CimInstance Win32_Process -Filter "Name='strata.exe'" -ErrorAction SilentlyContinue)) {
    try { Stop-Process -Id $e.ProcessId -Force -ErrorAction Stop; "  swept strata.exe PID $($e.ProcessId)" | Write-Host -ForegroundColor Yellow } catch { }
}

if ($IncludeTasks) {
    foreach ($n in @('Strata Server (autoboot)', 'Strata AtLogOn')) {
        $t = Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue
        if ($t) {
            try {
                Disable-ScheduledTask -TaskName $n -ErrorAction Stop | Out-Null
                "  disabled task: $n" | Write-Host -ForegroundColor Yellow
            } catch {
                "  could not disable '$n' (a SYSTEM task needs -Elevate): $($_.Exception.Message.Trim())" | Write-Host
            }
        }
    }
}

# Verify.
$up = $false
try { $up = [bool](Invoke-RestMethod -Uri "$Base/health" -Method Get -TimeoutSec 4).loaded } catch { $up = $false }
if ($up) {
    "  server STILL answering at $Base — a process may be outside $StrataRoot." | Write-Host -ForegroundColor Red
    exit 1
}
"  Strata is stopped (no /health response)." | Write-Host -ForegroundColor Green
exit 0
