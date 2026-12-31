# =============================================================================
# rocm-dual-gpu-kit - strata-console.ps1
# Copyright 2026 cubecloud Limited (https://cubecloud.io)
# SPDX-License-Identifier: Apache-2.0
#
# The Strata server console: ONE terminal for the three models this box runs,
# in the order the menu shows them.
#
#   1) qwen4-balanced  Qwen4-35B-A3B Balanced on the RX 7900 XTX (24 GB)
#                      <- the PRIMARY model and the startup default
#   2) qwen4-ultra     Qwen4-35B-A3B Ultra, layer split on BOTH cards
#                      (RX 7900 XTX main + 8060S helper), 1M context
#   3) dsv41           DeepSeek-V4.1-Flash-1214 (GSQ-RCO IQ1_S) on BOTH
#                      cards, split (8060S + RX 7900 XTX), 128K context
#
# Card-aware: the console probes the cards first. With the RX 7900 XTX
# unplugged, qwen4-ultra runs the whole tier on the 8060S alone (`--gpu 0`) and
# qwen4-balanced / dsv41 are REFUSED (balanced is pinned to the XTX for speed;
# dsv41 needs both cards). -Action startdefault falls back to qwen4-ultra when
# the startup default cannot run, so an unattended boot still serves.
#
# Only one model is resident at a time: start/restart stop whatever serves port
# 8095 first. A dsv41 start also runs the load-headroom gate: it refuses unless
# the 7900 XTX budget is whole (>= 22 GiB), RAM >= 25 GiB, commit >= 100 GiB
# and the port is free.
#
# The startup default lives in ..\.strata-default-profile (the console writes
# it; the autoboot wrapper and -Action startdefault read it).
#
# Interactive by default. For scripts and tests:
#   .\strata-console.ps1 -Action <menu|status|devices|gate|roles|plan|start|stop|restart|startdefault|default|help> [-Role <key>]
#
# Examples:
#   .\strata-console.ps1                          # interactive menu
#   .\strata-console.ps1 -Action status           # dashboard
#   .\strata-console.ps1 -Action gate             # dsv41 headroom gate
#   .\strata-console.ps1 -Action start -Role dsv41
#   .\strata-console.ps1 -Action restart -Role qwen4-ultra
#   .\strata-console.ps1 -Action default -Role qwen4-balanced
#   .\strata-console.ps1 -Action stop
# =============================================================================

param(
    [ValidateSet('menu', 'status', 'devices', 'gate', 'roles', 'plan', 'start', 'stop', 'restart', 'startdefault', 'default', 'help')]
    [string]$Action = 'menu',
    [string]$Role = '',
    [string]$StrataRoot = 'C:\Strata\repo',
    [string]$DataDir = 'C:\Strata\Strata-data',
    [int]$Port = 8095,
    [switch]$Restart,
    [switch]$Plan,
    [int]$LoadTimeoutMinutes = 20,
    [switch]$NoWait
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'scripts\strata-console-core.ps1')

$script:StrataCli = $null

function Initialize-StrataConsole {
    $script:StrataCli = Resolve-StrataCli -StrataRoot $StrataRoot
    if (-not $script:StrataCli.Present) {
        throw ("Strata checkout not found: expected {0} and a python at {1}\terminal\.venv\Scripts\python.exe. Pass -StrataRoot." -f $script:StrataCli.Cli, $StrataRoot)
    }
    $env:PYTHONPATH = $script:StrataCli.Terminal
}

function Invoke-StrataCli {
    param([Parameter(Mandatory)] [string[]]$CliArgs)
    $all = @($script:StrataCli.Cli) + $CliArgs
    $out = & $script:StrataCli.Python @all 2>&1
    return [pscustomobject]@{ Output = @($out | ForEach-Object { "$_" }); ExitCode = $LASTEXITCODE }
}

function Get-StrataDevices {
    $exe = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Strata\components') -Recurse -Filter 'strata-device.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $exe) { return @() }
    $raw = & $exe.FullName --list-devices 2>$null
    if (-not $raw) { return @() }
    return @(ConvertFrom-StrataDeviceText -Lines @($raw | ForEach-Object { "$_" }))
}

function Get-StrataConsoleSnapshot {
    $adapters = @()
    $probe = Join-Path $PSScriptRoot 'bench\dsv41\dxgi-budget.py'
    if ((Test-Path $probe) -and $script:StrataCli.Python) {
        $raw = & $script:StrataCli.Python $probe 2>$null
        if ($LASTEXITCODE -eq 0 -and $raw) { try { $adapters = @($raw | ConvertFrom-Json) } catch { $adapters = @() } }
    }
    return [pscustomobject]@{
        Port     = $Port
        Health   = (Get-StrataHealth -Port $Port)
        Memory   = (Get-StrataOsMemory)
        Devices  = @(Get-StrataDevices)
        Adapters = $adapters
        OwnerPid = (Get-StrataPortOwnerPid -Port $Port)
    }
}

function Show-Status {
    $snap = Get-StrataConsoleSnapshot
    foreach ($line in (Format-StrataConsoleSnapshot -Snapshot $snap)) { Write-Host $line }
    Write-Host ("  startup default: {0}   (change with menu 9, or -Action default -Role <key>)" -f (Get-StrataDefaultProfile -StrataRoot $StrataRoot)) -ForegroundColor Cyan
    if ($snap.OwnerPid) {
        $p = Get-Process -Id $snap.OwnerPid -ErrorAction SilentlyContinue
        if ($p) {
            Write-Host ("  host process: {0} PID {1}, session {2}, working set {3:N1} GiB" -f $p.ProcessName, $p.Id, $p.SessionId, ($p.WorkingSet64 / 1GB))
        }
        if (Test-StrataForeignSession -ProcessId $snap.OwnerPid) {
            $svc = Get-StrataOwnerService -ProcessId $snap.OwnerPid
            if ($svc) { Write-Host ("  started by Windows service '{0}' ({1}); stop it elevated (see Help)." -f $svc.ServiceName, $svc.DisplayName) -ForegroundColor Yellow }
            else { Write-Host "  started in another session; stop it elevated (see Help)." -ForegroundColor Yellow }
        }
    }
    return $snap
}

function Show-Devices {
    Write-Host "=== GPUs (strata-device.exe --list-devices) ==="
    $devs = @(Get-StrataDevices)
    if ($devs.Count -eq 0) { Write-Host "  strata-device.exe not found under %LOCALAPPDATA%\Strata\components."; return $devs }
    foreach ($d in $devs) { Write-Host ("  device {0}: {1}  [{2}, {3} GiB]" -f $d.Index, $d.Name, $d.Arch, $d.GiB) }
    Write-Host "  --gpu numbering is this list: 0 = first device, 1 = second device."
    return $devs
}

function Show-Gate {
    $gate = Test-StrataDsv41Gate -KitRoot $PSScriptRoot -StrataRoot $StrataRoot -Port $Port
    Write-Host ""
    Write-Host "=== dsv41 load-headroom gate ==="
    foreach ($c in @($gate.checks)) {
        $mark = if ($c.Pass) { 'PASS' } else { 'FAIL' }
        $color = if ($c.Pass) { 'Green' } else { 'Red' }
        Write-Host ("  [{0}] {1}: {2}" -f $mark, $c.Name, $c.Detail) -ForegroundColor $color
    }
    $word = if ($gate.pass) { 'PASS - dsv41 may start.' } else { 'FAIL - stop Qwen4 and wait for the card budget to come back.' }
    $color = if ($gate.pass) { 'Green' } else { 'Red' }
    Write-Host ("  VERDICT: " + $word) -ForegroundColor $color
    return $gate
}

function Show-Roles {
    $table = Get-StrataRoleTable
    $default = Get-StrataDefaultProfile -StrataRoot $StrataRoot
    Write-Host "=== roles (one model at a time on port $Port) ==="
    $i = 0
    foreach ($k in $table.Keys) {
        $i++
        $mark = if ($k -eq $default) { ' *DEFAULT*' } else { '' }
        Write-Host ("  {0}) {1}{2}" -f $i, $table[$k].Title, $mark)
        Write-Host ("       {0}" -f $table[$k].Summary) -ForegroundColor DarkGray
    }
}

function Resolve-RoleArgument {
    param([string]$Text)
    $table = Get-StrataRoleTable
    $keys = @($table.Keys)
    # A bare menu number is a menu number: check it before the fuzzy key match,
    # because "3" is a substring of the qwen4-35b-a3b family name.
    $n = 0
    if ([int]::TryParse($Text, [ref]$n) -and $n -ge 1 -and $n -le $keys.Count) { return $keys[$n - 1] }
    $role = Resolve-StrataRoleKey -Text $Text
    if ($role) { return $role }
    return $null
}

function Stop-StrataServer {
    $h = Get-StrataHealth -Port $Port
    $ownerPid = Get-StrataPortOwnerPid -Port $Port
    if (-not $h -and -not $ownerPid) { Write-Host "  Nothing is serving port $Port."; return $true }
    if ($h) { Write-Host ("  Stopping: {0}" -f (Format-StrataHealthLine -Health $h -Port $Port)) }

    # A server started by a Windows service (or another session/user) cannot be
    # stopped from an unelevated shell: detect that first and say exactly what
    # to do, instead of hanging on an access-denied Stop-Process.
    if ($ownerPid -and (Test-StrataForeignSession -ProcessId $ownerPid)) {
        $svc = Get-StrataOwnerService -ProcessId $ownerPid
        if ($svc) {
            Write-Host ("  Port {0} is held by {1} PID {2}, started by the Windows service '{3}' ({4}) in session 0." -f $Port, (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue).ProcessName, $ownerPid, $svc.ServiceName, $svc.DisplayName) -ForegroundColor Yellow
            Write-Host ("  This shell is not elevated and runs in another session, so it cannot stop it (access denied).") -ForegroundColor Yellow
            Write-Host ("  To stop it: run this console as Administrator and use Stop (or: Stop-Service -Name '{0}'; then stop the {1} PID {2} it started)." -f $svc.ServiceName, 'strata.exe', $ownerPid) -ForegroundColor Yellow
        } else {
            Write-Host ("  Port {0} is held by PID {1} in another session; run this console as Administrator to stop it." -f $Port, $ownerPid) -ForegroundColor Yellow
        }
        return $false
    }

    $r = Invoke-StrataCli -CliArgs @('launch', '--stop')
    foreach ($line in $r.Output) { Write-Host ("    " + $line) }
    Start-Sleep -Seconds 2
    $still = Get-StrataPortOwnerPid -Port $Port
    if ($still) {
        # The server may have been started outside `strata launch` (e.g. a run-*.bat or the app):
        # the launcher has nothing to stop, so stop the listening process itself.
        $p = Get-Process -Id $still -ErrorAction SilentlyContinue
        if ($p) {
            Write-Host ("  `strata launch --stop` left port {0} held by {1} PID {2}; stopping that process." -f $Port, $p.ProcessName, $still)
            try { Stop-Process -Id $still -Force -ErrorAction Stop } catch {
                Write-Host ("    could not stop PID {0}: {1}" -f $still, $_.Exception.Message) -ForegroundColor Yellow
                Write-Host "    Run this console as Administrator to stop a process in another session." -ForegroundColor Yellow
                return $false
            }
        }
    }
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Seconds 2
        if (-not (Get-StrataHealth -Port $Port)) { Write-Host "  Stopped (port $Port no longer answers /health)."; return $true }
    }
    Write-Host "  Port $Port still answers after 60 s." -ForegroundColor Yellow
    return $false
}

function Wait-StrataLoaded {
    param([int]$Minutes)
    $deadline = (Get-Date).AddMinutes($Minutes)
    while ((Get-Date) -lt $deadline) {
        $h = Get-StrataHealth -Port $Port
        if ($h) {
            $line = Format-StrataHealthLine -Health $h -Port $Port
            Write-Host ("  " + $line)
            if ($h.loaded) { return $true }
        }
        Start-Sleep -Seconds 5
    }
    return $false
}

function Invoke-RoleAction {
    param(
        [Parameter(Mandatory)] [string]$Key,
        [ValidateSet('start', 'restart', 'plan')] [string]$Mode
    )
    $table = Get-StrataRoleTable
    if (-not $table.Contains($Key)) { Write-Host "  Unknown role: $Key" -ForegroundColor Red; return $false }
    $prof = $table[$Key]

    # The cards this run may actually use: the console probes them, and the
    # role's plan degrades explicitly (qwen4-ultra falls back to the 8060S
    # alone when the RX 7900 XTX is unplugged; balanced and dsv41 refuse rather
    # than quietly run on the wrong card).
    $hasDiscrete = Test-StrataDiscreteGpu -Devices @(Get-StrataDevices)
    $plan = Get-StrataRolePlan -Role $prof -HasDiscreteGpu $hasDiscrete
    if ($plan.Mode -eq 'unavailable') {
        Write-Host ("  {0}" -f $plan.Message) -ForegroundColor Red
        return $false
    }
    if ($plan.Mode -eq 'igpu-fallback') {
        Write-Host ("  {0}" -f $plan.Message) -ForegroundColor Yellow
    }

    if ($Mode -eq 'plan') {
        $a = New-StrataLaunchArgs -ProfileDef $prof -StrataRoot $StrataRoot -DataDir $DataDir -Port $Port -Gpu $plan.Gpu -Plan
        Write-Host ("  > strata " + ($a -join ' '))
        $r = Invoke-StrataCli -CliArgs $a
        foreach ($line in $r.Output) { Write-Host ("  " + $line) }
        return ($r.ExitCode -eq 0)
    }

    Write-Host ""
    Write-Host ("=== {0} ===" -f $prof.Title) -ForegroundColor Cyan
    Write-Host ("  {0}" -f $prof.Summary) -ForegroundColor DarkGray

    # One model at a time. If the role's own model already serves the port and
    # is loaded, `start` is a no-op (the autoboot wrapper relies on that); a
    # different model is stopped first (Qwen4 before dsv41), and `restart`
    # always replaces.
    $health = Get-StrataHealth -Port $Port
    $sameRole = ($health -and $health.model -and (Test-StrataRoleServing -Health $health -Role $prof))
    if ($sameRole) {
        if ($health.loaded -and $Mode -eq 'start') {
            Write-Host ("  Already serving this role: {0} (loaded, max_context {1}). Nothing to do." -f $health.model, $health.max_context) -ForegroundColor Green
            return $true
        }
        if ($Mode -eq 'start' -and -not $NoWait) {
            Write-Host ("  This role is resident on port {0} and still loading: {1}." -f $Port, $health.model) -ForegroundColor Cyan
            Write-Host ("  Waiting for /health loaded:true (up to {0} min)..." -f $LoadTimeoutMinutes)
            $ok = Wait-StrataLoaded -Minutes $LoadTimeoutMinutes
            if ($ok) { Write-Host "  Serving on port $Port." -ForegroundColor Green }
            return $ok
        }
    } elseif ($health -or (Get-StrataPortOwnerPid -Port $Port)) {
        if ($health) { Write-Host ("  Another model is resident on port {0}: {1} ({2}). Stopping it first." -f $Port, $health.model, $health.loaded) -ForegroundColor Yellow }
        if (-not (Stop-StrataServer)) {
            Write-Host "  Could not free the port; the role was not started." -ForegroundColor Red
            return $false
        }
    }

    if ($prof.NeedsDsv41Gate) {
        $gate = Show-Gate
        if (-not $gate.pass) {
            Write-Host "  dsv41 is not started: the gate above must PASS first (Qwen4 stopped, card budget whole)." -ForegroundColor Red
            return $false
        }
    }

    $a = New-StrataLaunchArgs -ProfileDef $prof -StrataRoot $StrataRoot -DataDir $DataDir -Port $Port -Gpu $plan.Gpu -Yes -Restart
    Write-Host ("  > strata " + ($a -join ' '))
    $r = Invoke-StrataCli -CliArgs $a
    foreach ($line in $r.Output) { Write-Host ("  " + $line) }
    if ($r.ExitCode -ne 0) {
        Write-Host ("  strata launch exited {0}." -f $r.ExitCode) -ForegroundColor Red
        return $false
    }
    if ($NoWait) { return $true }
    Write-Host ("  Waiting for /health loaded:true (up to {0} min)..." -f $LoadTimeoutMinutes)
    $ok = Wait-StrataLoaded -Minutes $LoadTimeoutMinutes
    if ($ok) { Write-Host "  Serving on port $Port." -ForegroundColor Green } else { Write-Host "  /health did not report loaded:true within $LoadTimeoutMinutes min." -ForegroundColor Yellow }
    return $ok
}

function Set-DefaultRoleInteractive {
    Show-Roles
    $pick = Read-Host "  Role to start by default (number or key)"
    if (-not $pick) { Write-Host "  Cancelled."; return }
    $k = Resolve-RoleArgument -Text $pick
    if (-not $k) { Write-Host "  Unknown role: $pick" -ForegroundColor Yellow; return }
    $null = Set-StrataDefaultProfile -Key $k -StrataRoot $StrataRoot
    Write-Host ("  Startup default is now: {0}" -f $k) -ForegroundColor Green
}

# Start the startup-default role. If the card(s) it needs are absent, fall
# back to qwen4-ultra (it fills the 8060S alone), so the box still serves.
# Shared by menu 1 and -Action startdefault.
function Start-DefaultRole {
    $k = Get-StrataDefaultProfile -StrataRoot $StrataRoot
    if (Invoke-RoleAction -Key $k -Mode 'start') { return $true }
    $table = Get-StrataRoleTable
    if ($table.Contains($k)) {
        $plan = Get-StrataRolePlan -Role $table[$k] -HasDiscreteGpu (Test-StrataDiscreteGpu -Devices @(Get-StrataDevices))
        if ($plan.Mode -eq 'unavailable') {
            Write-Host ("  Startup default '{0}' needs the RX 7900 XTX; trying the 8060S fallback role (qwen4-ultra)." -f $k) -ForegroundColor Yellow
            if (Invoke-RoleAction -Key 'qwen4-ultra' -Mode 'start') { return $true }
        }
    }
    return $false
}

function Show-Menu {
    $snap = Get-StrataConsoleSnapshot
    Write-Host ""
    foreach ($line in (Format-StrataConsoleSnapshot -Snapshot $snap)) { Write-Host $line }
    Write-Host ("  startup default: {0}" -f (Get-StrataDefaultProfile -StrataRoot $StrataRoot)) -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  1) Start default model (Qwen4 Balanced on the XTX)   6) GPU detect"
    Write-Host "  2) Start / switch role  (choose)                     7) dsv41 headroom gate"
    Write-Host "  3) Stop the server                                   8) Show roles"
    Write-Host "  4) Restart a role  (choose)                          9) Set startup default  (choose)"
    Write-Host "  5) Plan a role  (read-only, choose)                  0) Quit"
    $choice = (Read-Host "  Choice").Trim()
    switch ($choice) {
        '1' { $null = Start-DefaultRole }
        '2' { Show-Roles; $k = Resolve-RoleArgument -Text (Read-Host "  Role number or key"); if ($k) { $null = Invoke-RoleAction -Key $k -Mode 'start' } else { Write-Host "  Cancelled." } }
        '3' { $null = Stop-StrataServer }
        '4' { Show-Roles; $k = Resolve-RoleArgument -Text (Read-Host "  Role number or key"); if ($k) { $null = Invoke-RoleAction -Key $k -Mode 'restart' } else { Write-Host "  Cancelled." } }
        '5' { Show-Roles; $k = Resolve-RoleArgument -Text (Read-Host "  Role number or key"); if ($k) { $null = Invoke-RoleAction -Key $k -Mode 'plan' } else { Write-Host "  Cancelled." } }
        '6' { $null = Show-Devices }
        '7' { $null = Show-Gate }
        '8' { Show-Roles }
        '9' { Set-DefaultRoleInteractive }
        '0' { return $false }
        default { Write-Host "  Unknown choice." -ForegroundColor Yellow }
    }
    return $true
}

# --- main -------------------------------------------------------------------
Initialize-StrataConsole

switch ($Action) {
    'help' {
        Write-Host "strata-console.ps1 - one terminal for the three Strata server models"
        Write-Host ""
        Write-Host "  roles: qwen4-balanced (primary, 7900 XTX) | qwen4-ultra (both cards split) | dsv41 (both cards split)"
        Write-Host "  -Action menu|status|devices|gate|roles|plan|start|stop|restart|startdefault|default|help"
        Write-Host "  -Role <key|number>      role for start/restart/plan/default (see -Action roles)"
        Write-Host "  -StrataRoot <dir>       Strata checkout (default C:\Strata\repo)"
        Write-Host "  -DataDir <dir>          model folder (default C:\Strata\Strata-data)"
        Write-Host "  -Port <n>               server port (default 8095)"
        Write-Host "  -Restart                replace the running launch (a different model is stopped first)"
        Write-Host "  -Plan                   force plan mode (starts nothing)"
        Write-Host "  -NoWait                 do not wait for /health loaded:true after a start"
        Write-Host "  -LoadTimeoutMinutes <n> load wait (default 20)"
        exit 0
    }
    'roles' { Show-Roles; exit 0 }
    'status'  { $null = Show-Status; exit 0 }
    'devices' { $null = Show-Devices; exit 0 }
    'gate'    { $g = Show-Gate; if ($g.pass) { exit 0 } else { exit 1 } }
    'stop'    { if (Stop-StrataServer) { exit 0 } else { exit 1 } }
    'default' {
        $k = if ($Role) { Resolve-RoleArgument -Text $Role } else { '' }
        if (-not $k) { Write-Host "  Pass -Role <key|number> (see -Action roles)."; exit 2 }
        $null = Set-StrataDefaultProfile -Key $k -StrataRoot $StrataRoot
        Write-Host ("  startup default is now: {0}" -f $k)
        exit 0
    }
    'start' {
        $k = if ($Role) { Resolve-RoleArgument -Text $Role } else { Get-StrataDefaultProfile -StrataRoot $StrataRoot }
        if (-not $k) { Write-Host "  Pass -Role <key|number> (see -Action roles)."; exit 2 }
        if (Invoke-RoleAction -Key $k -Mode 'start') { exit 0 } else { exit 1 }
    }
    'restart' {
        $k = if ($Role) { Resolve-RoleArgument -Text $Role } else { Get-StrataDefaultProfile -StrataRoot $StrataRoot }
        if (-not $k) { Write-Host "  Pass -Role <key|number> (see -Action roles)."; exit 2 }
        if (Invoke-RoleAction -Key $k -Mode 'restart') { exit 0 } else { exit 1 }
    }
    'plan' {
        $k = if ($Role) { Resolve-RoleArgument -Text $Role } else { Get-StrataDefaultProfile -StrataRoot $StrataRoot }
        if (-not $k) { Write-Host "  Pass -Role <key|number> (see -Action roles)."; exit 2 }
        if (Invoke-RoleAction -Key $k -Mode 'plan') { exit 0 } else { exit 1 }
    }
    'startdefault' {
        if (Start-DefaultRole) { exit 0 } else { exit 1 }
    }
    default {
        while (Show-Menu) { }
        exit 0
    }
}
