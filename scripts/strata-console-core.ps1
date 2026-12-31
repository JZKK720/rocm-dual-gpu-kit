# =============================================================================
# rocm-dual-gpu-kit - scripts/strata-console-core.ps1
# Copyright 2026 cubecloud Limited (https://cubecloud.io)
# SPDX-License-Identifier: Apache-2.0
#
# Pure helpers for strata-console.ps1: the role table, the launch-profile
# table, argument builders, snapshot readers and text formatters. No side
# effects except the documented default-profile file; safe to dot-source in
# tests. The interactive loop lives in strata-console.ps1.
# =============================================================================

# The three things this box runs on the Strata server (port 8095), in the
# order the console shows them. Each role names one model, the card(s) it
# belongs on and the launcher choices that get it there. One role is the
# STARTUP DEFAULT (the console's start/restart and the autoboot wrapper both
# read it), so a reboot brings the same server back.
function Get-StrataRoleTable {
    return [ordered]@{
        'qwen4-balanced' = [pscustomobject]@{
            Key            = 'qwen4-balanced'
            Title          = 'Qwen4-35B-A3B Balanced  ->  RX 7900 XTX only (24 GB)   [PRIMARY]'
            Family         = 'qwen4-35b-a3b'
            Model          = 'balanced'
            Gpu            = '1'
            Context        = '256k'
            Kind           = 'qwen'
            NeedsDsv41Gate = $false
            Primary        = $true
            Summary        = 'Balanced tier (21.77 GiB experts) on the 24 GB card: expert cache auto (7699 of 10240 slots in 15.60 GiB), MTP drafter, pictures on, 256K context. The remaining experts stay in page-locked RAM and are read over PCIe on a miss (99.1% hit rate). Measured 2026-12-30: 118-140 tok/s decode.'
            Note           = 'The PRIMARY model and the startup default: 262144 context clears the 128k hermes-agent floor. Fit is the engine own: 15.60 GiB expert cache + 1.77 GiB dense arena + 2.58 GiB streamed KV + 0.64 GiB MTP + 2.50 GiB reserve = 23.19 GiB inside a 23.19 GiB budget. The full Balanced weights (21.77 GiB) do not fit in 24 GB; the cache holds 75% of the expert slots. Watch the 583 MiB WDDM shared-spill warning. Pinned to the XTX on purpose (the speed): with the card unplugged the console REFUSES this role and points at qwen4-ultra; it never quietly runs Balanced on the 8060S.'
        }
        'qwen4-ultra' = [pscustomobject]@{
            Key            = 'qwen4-ultra'
            Title          = 'Qwen4-35B-A3B Ultra  ->  BOTH cards, layer split (RX 7900 XTX main + 8060S helper)'
            Family         = 'qwen4-35b-a3b'
            Model          = 'ultra'
            Gpu            = '0,1'
            Context        = '1m'
            Kind           = 'qwen'
            NeedsDsv41Gate = $false
            Primary        = $false
            Summary        = 'Ultra tier (24.57 GiB experts) with the layer split across the RX 7900 XTX (Main, --gpu 1) and the 8060S (Helper, --gpu 0), 1M context, MTP drafter, pictures on. Measured 2026-12-30: 89.9 tok/s split; on the 8060S alone 79.8 tok/s with 10240/10240 experts in the UMA cache (61.58 GiB VRAM free).'
            Note           = 'The SPLIT role (--gpu 0,1): strata launch plans Main = GPU 2 (--gpu 1) RX 7900 XTX, Helper = GPU 1 (--gpu 0) Radeon 8060S. The iGPU UMA aperture is 64.00 GiB (measured 63.83 GiB dedicated, 110.73 GiB DXGI budget). THE FALLBACK when the RX 7900 XTX is unplugged: the console switches --gpu to 0 and runs the whole Ultra tier on the 8060S alone (engine: native-single-gpu, 100% of the experts resident in UMA). The startup-default path (menu 1 / the autoboot wrapper) uses this role automatically when qwen4-balanced cannot run.'
        }
        'dsv41' = [pscustomobject]@{
            Key            = 'dsv41'
            Title          = 'DeepSeek-V4.1-Flash-1214  ->  BOTH cards, layer split (8060S + RX 7900 XTX)'
            Family         = 'deepseek41'
            Model          = 'GSQ-RCO-IQ1_S'
            Gpu            = '0,1'
            Context        = '128k'
            Kind           = 'dsv41'
            NeedsDsv41Gate = $true
            Primary        = $false
            Summary        = '3.47 T params at 1.50 bpw (96.71 GiB). The iGPU (8060S) holds 64.43 GB of experts (9606 of 13056, 61% of the bytes); the 7900 XTX holds 19.62 GB (2671 of 2688, 589 MiB free); 3467 experts (21.5 GB) read from disk on the CPU lane. Measured 2026-12-30: 17.6 tok/s decode, 218 tok/s prefill, 0% prompt reuse.'
            Note           = 'The model to SWITCH TO (manual; the Qwen4 Balanced role is the startup default). Start it from the console: it stops Qwen4 first, then gates (XTX budget >= 22 GiB, RAM >= 25 GiB, commit >= 100 GiB, port free) before launching. Slow by design on this box: the weights are 4.0x the 24 GB card, so the model is split across both cards and 20.4% of the expert bytes stream from disk. Do NOT lower --max-context below 128k (hermes-agent needs it, and a 32k launch fails on cudaMalloc).'
        }
    }
}

# The legacy profile keys the console still accepts (plan/start shortcuts and
# the original seven names), mapped onto the role that owns them.
function Get-StrataLegacyProfileMap {
    return [ordered]@{
        'qwen4-xtx'         = 'qwen4-balanced'
        'qwen-balanced-xtx' = 'qwen4-balanced'
        'balanced'          = 'qwen4-balanced'
        'qwen4-igpu'        = 'qwen4-ultra'
        'qwen-ultra-8060s'  = 'qwen4-ultra'
        'ultra'             = 'qwen4-ultra'
        'qwen4-ultra-split' = 'qwen4-ultra'
        'dsv41-split'       = 'dsv41'
        'dsv41-sweep'       = 'dsv41'
        'dsv41-peer'        = 'dsv41'
        'dsv41-dgpu'        = 'dsv41'
        'dsv41-igpu'        = 'dsv41'
    }
}

# The startup default (role key) and where it lives. The console writes it and
# the autoboot wrapper + `strata-console -StartDefault` read it. Explicit env
# STRATA_DEFAULT_PROFILE wins over the file (tests, CI).
function Get-StrataDefaultProfilePath {
    param([string]$StrataRoot = 'C:\Strata\repo')
    if ($env:STRATA_DEFAULT_PROFILE) { return $env:STRATA_DEFAULT_PROFILE }
    return (Join-Path (Split-Path -Parent $StrataRoot) '.strata-default-profile')
}

function Get-StrataDefaultProfile {
    param([string]$StrataRoot = 'C:\Strata\repo')
    $path = Get-StrataDefaultProfilePath -StrataRoot $StrataRoot
    if (-not (Test-Path -LiteralPath $path)) { return 'qwen4-balanced' }
    try {
        $v = (Get-Content -LiteralPath $path -Raw -ErrorAction Stop).Trim().ToLowerInvariant()
        if ((Get-StrataRoleTable).Contains($v)) { return $v }
        $mapped = Resolve-StrataRoleKey -Text $v
        if ($mapped) { return $mapped }
    } catch { }
    return 'qwen4-balanced'
}

function Set-StrataDefaultProfile {
    param(
        [Parameter(Mandatory)] [string]$Key,
        [string]$StrataRoot = 'C:\Strata\repo'
    )
    $table = Get-StrataRoleTable
    if (-not $table.Contains($Key)) { throw "unknown role '$Key'; expected one of: $($table.Keys -join ', ')" }
    $path = Get-StrataDefaultProfilePath -StrataRoot $StrataRoot
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Set-Content -LiteralPath $path -Value $Key -Encoding ascii -NoNewline
    return $Key
}

function Resolve-StrataRoleKey {
    param([string]$Text)
    $table = Get-StrataRoleTable
    $legacy = Get-StrataLegacyProfileMap
    if (-not $Text) { return $null }
    $t = $Text.Trim().ToLowerInvariant()
    if ($table.Contains($t)) { return $t }
    if ($legacy.Contains($t)) { return $legacy[$t] }
    # Fuzzy fallbacks: a role key prefix, the tier word alone (balanced/ultra),
    # or a unique family fragment. Never match on a bare digit or 1-2 letters:
    # "3" is inside qwen4-35b-a3b, and "qwen" is inside every Qwen4 role.
    if ($t.Length -lt 3 -or $t -match '^\d+$') { return $null }
    foreach ($k in $table.Keys) {
        if ($k -like "$t*") { return $k }
    }
    foreach ($k in $table.Keys) {
        if ($table[$k].Model -like "*$t*" -or $table[$k].Family -like "*$t*") { return $k }
    }
    return $null
}

# The CLI command for a role. Returns string[]: <strata.py> launch ... args
#   -Plan     adds --plan (read-only: prints the plan, starts nothing)
#   -Restart  adds --restart (replace an already running launch)
#   -Yes      adds --yes (non-interactive start; the console uses it with --no-tui)
function New-StrataLaunchArgs {
    param(
        [Parameter(Mandatory)] [object]$ProfileDef,
        [Parameter(Mandatory)] [string]$StrataRoot,
        [string]$DataDir = 'C:\Strata\Strata-data',
        [int]$Port = 8095,
        [string]$Gpu = '',
        [switch]$Plan,
        [switch]$Restart,
        [switch]$Yes
    )
    # -Gpu overrides the role's own card list for this launch (the console
    # passes the fallback plan: qwen4-ultra -> 0 when the dGPU is absent).
    $gpuValue = if ($Gpu) { $Gpu } else { $ProfileDef.Gpu }
    $argv = @(
        'launch',
        '--family', $ProfileDef.Family,
        '--model', $ProfileDef.Model,
        '--gpu', $gpuValue,
        '--context', $ProfileDef.Context,
        '--data-dir', $DataDir,
        '--port', "$Port",
        '--tune', 'skip',
        '--access', 'local'
    )
    if ($ProfileDef.PSObject.Properties.Name -contains 'ExtraSet') {
        foreach ($s in @($ProfileDef.ExtraSet)) { $argv += @('--set', $s) }
    }
    if ($Restart) { $argv += '--restart' }
    if ($Yes) { $argv += @('--yes', '--no-tui') }
    if ($Plan) { $argv += '--plan' }
    return $argv
}

# Where the Strata checkout's CLI lives and which interpreter carries its server packages.
function Resolve-StrataCli {
    param([string]$StrataRoot = 'C:\Strata\repo')
    $terminal = Join-Path $StrataRoot 'terminal'
    $cli = Join-Path $terminal 'strata.py'
    $python = $null
    foreach ($c in @((Join-Path $terminal '.venv\Scripts\python.exe'), (Join-Path $StrataRoot '.venv\Scripts\python.exe'))) {
        if (Test-Path $c) { $python = $c; break }
    }
    if (-not $python) {
        $cmd = Get-Command python.exe -ErrorAction SilentlyContinue
        if ($cmd) { $python = $cmd.Source }
    }
    return [pscustomobject]@{ Terminal = $terminal; Cli = $cli; Python = $python; Present = ((Test-Path $cli) -and [bool]$python) }
}

# Parse `strata-device.exe --list-devices` text into device records.
#   "device 0: AMD Radeon(TM) 8060S Graphics" / "  arch gfx1151, 107.6 GiB, wave32"
function ConvertFrom-StrataDeviceText {
    param([string[]]$Lines)
    $devices = @()
    $cur = $null
    foreach ($line in @($Lines)) {
        if ($line -match '^device\s+(\d+):\s*(.+)$') {
            if ($cur) { $devices += $cur }
            $cur = [pscustomobject]@{ Index = [int]$Matches[1]; Name = $Matches[2].Trim(); Arch = ''; GiB = 0 }
        } elseif ($cur -and $line -match 'arch\s+(\S+),\s*([\d.]+)\s*GiB') {
            $cur.Arch = $Matches[1]
            $cur.GiB = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture)
        }
    }
    if ($cur) { $devices += $cur }
    return $devices
}

# Read the OS memory numbers the gate and the dashboard print.
# FreeVirtualMemory is what the system can still commit (not "used"); TotalVirtualMemorySize is the limit.
function Get-StrataOsMemory {
    $os = Get-CimInstance Win32_OperatingSystem
    return [pscustomobject]@{
        RamAvailableGB   = [math]::Round($os.FreePhysicalMemory * 1KB / 1GB, 2)
        RamTotalGB       = [math]::Round($os.TotalVisibleMemorySize * 1KB / 1GB, 2)
        CommitAvailableGB = [math]::Round($os.FreeVirtualMemory * 1KB / 1GB, 2)
        CommitLimitGB    = [math]::Round($os.TotalVirtualMemorySize * 1KB / 1GB, 2)
    }
}

# /health on the port, or $null.
function Get-StrataHealth {
    param([int]$Port = 8095)
    try { return Invoke-RestMethod -Uri ("http://127.0.0.1:{0}/health" -f $Port) -Method Get -TimeoutSec 4 } catch { return $null }
}

# One line describing what is serving on the port.
function Format-StrataHealthLine {
    param([object]$Health, [int]$Port = 8095)
    if ($null -eq $Health) { return "port $Port : nothing serving" }
    $loaded = if ($Health.loaded) { 'loaded' } else { 'loading' }
    $model = if ($Health.model) { $Health.model } else { 'unknown model' }
    return "port $Port : $model ($loaded, max_context $($Health.max_context))"
}

# True when the model the server reports is the one this role starts.
# dsv41 answers as deepseek-v4.1-flash-gsq-rco-iq1_s (or any deepseek-v4.1 name);
# the Qwen4 roles answer as qwen4-35b-a3b-<build>.
function Test-StrataRoleServing {
    param(
        [Parameter(Mandatory)] [object]$Health,
        [Parameter(Mandatory)] [object]$Role
    )
    $model = [string]$Health.model
    if (-not $model) { return $false }
    if ($Role.Kind -eq 'dsv41') { return ($model -like 'deepseek*') }
    return ($model -like ("*{0}*" -f $Role.Model))
}

# True when `strata-device.exe --list-devices` reported a discrete card: an
# adapter of 20-28 GiB dedicated (this box's RX 7900 XTX is 24 GiB). The
# Strix Halo 8060S is an integrated UMA device reporting its full aperture
# (107.6 GiB) and never matches, so this is a plain card-presence test.
function Test-StrataDiscreteGpu {
    param([object[]]$Devices = @())
    foreach ($d in @($Devices)) {
        if ($null -eq $d) { continue }
        $gib = 0.0
        if ($null -ne $d.GiB) { $gib = [double]$d.GiB }
        if ($gib -ge 20.0 -and $gib -le 28.0) { return $true }
    }
    return $false
}

# Pick the launch plan for a role against the cards that are actually present.
# Returns @{ Gpu = '<flag value>'; Mode = 'as-is' | 'igpu-fallback' | 'unavailable';
#           Message = '<one line>' }. Pure: no I/O, unit-testable.
#
#   - dsv41 needs BOTH cards (its gate enforces the XTX): no fallback, and the
#     caller reports 'unavailable' so the reason is explicit.
#   - qwen4-balanced is pinned to the discrete XTX on purpose (the speed): with
#     the card absent it is 'unavailable' rather than quietly running on the
#     iGPU, which is the role that belongs there.
#   - qwen4-ultra is the fallback: split (--gpu 0,1) when the XTX is present,
#     the 8060S alone (--gpu 0) when it is not.
function Get-StrataRolePlan {
    param(
        [Parameter(Mandatory)] [object]$Role,
        [bool]$HasDiscreteGpu = $false
    )
    if ($Role.Kind -eq 'dsv41') {
        if ($HasDiscreteGpu) { return [pscustomobject]@{ Gpu = '0,1'; Mode = 'as-is'; Message = '' } }
        return [pscustomobject]@{ Gpu = '0,1'; Mode = 'unavailable'; Message = 'dsv41 needs the RX 7900 XTX as well as the 8060S; plug the card in (the dsv41 gate enforces the same rule).' }
    }
    if ($Role.Model -eq 'balanced') {
        if ($HasDiscreteGpu) { return [pscustomobject]@{ Gpu = '1'; Mode = 'as-is'; Message = '' } }
        return [pscustomobject]@{ Gpu = '1'; Mode = 'unavailable'; Message = 'Qwen4 Balanced is pinned to the RX 7900 XTX for speed; it will not run on the 8060S. Start the Ultra role instead (it fills the 8060S when the card is gone).' }
    }
    if ($Role.Model -eq 'ultra') {
        if ($HasDiscreteGpu) { return [pscustomobject]@{ Gpu = '0,1'; Mode = 'as-is'; Message = '' } }
        return [pscustomobject]@{ Gpu = '0'; Mode = 'igpu-fallback'; Message = 'RX 7900 XTX not present: Qwen4 Ultra runs on the 8060S (64 GiB UMA) alone.' }
    }
    return [pscustomobject]@{ Gpu = $Role.Gpu; Mode = 'as-is'; Message = '' }
}

# Text dashboard from a snapshot object (see Get-StrataConsoleSnapshot).
function Format-StrataConsoleSnapshot {
    param([Parameter(Mandatory)] [object]$Snapshot)
    $lines = @()
    $lines += "=== Strata console ==="
    $lines += "  " + (Format-StrataHealthLine -Health $Snapshot.Health -Port $Snapshot.Port)
    $lines += ("  RAM {0} GiB available of {1} GiB | commit {2} GiB available of {3} GiB" -f $Snapshot.Memory.RamAvailableGB, $Snapshot.Memory.RamTotalGB, $Snapshot.Memory.CommitAvailableGB, $Snapshot.Memory.CommitLimitGB)
    if ($Snapshot.Devices -and @($Snapshot.Devices).Count -gt 0) {
        foreach ($d in $Snapshot.Devices) { $lines += ("  GPU {0}  {1,-34} {2,-9} {3,7} GiB" -f $d.Index, $d.Name, $d.Arch, $d.GiB) }
    } else {
        $lines += "  GPUs: strata-device.exe not found (see the GPU detect action)"
    }
    if ($Snapshot.Adapters -and @($Snapshot.Adapters).Count -gt 0) {
        foreach ($a in $Snapshot.Adapters) {
            $budget = if ($null -eq $a.budget_gib) { 'n/a' } else { "{0:N2}" -f [double]$a.budget_gib }
            $lines += ("  DXGI  {0,-32} dedicated {1,6} GiB  budget {2} GiB" -f $a.name, $a.dedicated_gib, $budget)
        }
    }
    if ($Snapshot.Devices -and @($Snapshot.Devices).Count -gt 0) {
        $lines += "  card order for --gpu: 0 = $($Snapshot.Devices[0].Name); 1 = $(if (@($Snapshot.Devices).Count -gt 1) { $Snapshot.Devices[1].Name } else { 'none' })"
    }
    return $lines
}

# The dsv41 gate: runs bench/dsv41/preflight-dsv41.ps1 -Json and returns its verdict object.
function Test-StrataDsv41Gate {
    param(
        [string]$KitRoot,
        [string]$StrataRoot = 'C:\Strata\repo',
        [int]$Port = 8095,
        [int]$WaitMinutes = 0
    )
    $gate = Join-Path $KitRoot 'bench\dsv41\preflight-dsv41.ps1'
    if (-not (Test-Path $gate)) {
        return [pscustomobject]@{ pass = $false; checks = @([pscustomobject]@{ Name = 'gate script'; Pass = $false; Detail = "missing $gate" }); model = '' }
    }
    $raw = & pwsh -NoProfile -File $gate -StrataRoot $StrataRoot -Port $Port -WaitMinutes $WaitMinutes -Json 2>$null
    try { return ($raw | ConvertFrom-Json) } catch { return [pscustomobject]@{ pass = $false; checks = @(); model = '' } }
}

# Find the pid that owns the listening port (the HTTP host).
function Get-StrataPortOwnerPid {
    param([int]$Port = 8095)
    $conn = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($conn) { return [int]$conn.OwningProcess }
    return $null
}

# Walk a process's ancestors and name the Windows service that started it, or $null.
# A server started by a service runs in session 0 and cannot be stopped from an
# unelevated shell (access denied); the console says so instead of hanging.
function Get-StrataOwnerService {
    param([int]$ProcessId)
    $seen = @{}
    $cur = $ProcessId
    for ($i = 0; $i -lt 12 -and $cur; $i++) {
        if ($seen.ContainsKey($cur)) { break }
        $seen[$cur] = $true
        $p = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $cur) -ErrorAction SilentlyContinue
        if (-not $p) { break }
        $svc = Get-CimInstance Win32_Service -Filter ("ProcessId={0}" -f $cur) -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($svc) { return [pscustomobject]@{ ServiceName = $svc.Name; DisplayName = $svc.DisplayName; ServicePid = $cur } }
        $cur = [int]$p.ParentProcessId
    }
    return $null
}

# Is this process in another session than this shell (a service, or another user)?
function Test-StrataForeignSession {
    param([int]$ProcessId)
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    return ($p.SessionId -ne (Get-Process -Id $PID).SessionId)
}
