# Strata Autoboot Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use subagent-driven-development (recommended) or executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the Strata engine start unattended and silently on the next Windows restart via an `AtStartup` scheduled task running as SYSTEM.

**Architecture:** A thin wrapper script runs the existing RAM preflight, then the existing idempotent launcher, then logs a verdict. A register/unregister pair manages one scheduled task whose action is `conhost.exe --headless` so no window can appear. Shared helpers live in one dot-sourced file so the wrapper and registrar stay DRY.

**Tech Stack:** PowerShell 7 (`pwsh`), Windows Task Scheduler (`ScheduledTasks` module), Pester 5, PSScriptAnalyzer.

## Global Constraints

- PowerShell 7 (`pwsh`). Tests run with `pwsh -Command "Invoke-Pester tests/ -Output Detailed"`.
- Hardware-free tests only: no GPU, no running Strata server. Parse/string/mock assertions only.
- Every root `*.ps1` must be PSScriptAnalyzer-clean against `.ps-script-analyzer.json` (tests/PesterBaseline.tests.ps1 globs them).
- `start-strata.ps1`, `preflight-ram.ps1`, `cap-pagefile.ps1` are **read/reuse only** — do not modify (AGENTS.md core-script rule). This change adds new files.
- Port `8095`. Task name exactly `Strata Server (autoboot)`.
- Register/unregister are **dry-run by default**; commit only with `-Apply` (mirrors `cap-pagefile.ps1`).
- `kit.json` changelog is append-only.

## Verification Gate (the open risk)

SYSTEM runs in session 0. The design's only unproven assumption is that `strata.exe` gets its HIP/WDDM GPU context there. Task 6 verifies this with a live rehearsal (`Start-ScheduledTask`) before it matters at a real reboot. If it fails, the fallback is `-AtLogOn` + autologon (one parameter + one setting).

---

### Task 1: Shared autoboot helpers

**Files:**
- Create: `strata-autoboot-common.ps1`
- Test: `tests/Autoboot.tests.ps1` (created here, extended in Tasks 2–3)

**Interfaces:**
- Produces: `Get-StrataAutobootAction([string]$ScriptPath, [string]$Pwsh, [string]$ConhostPath)` → `[pscustomobject]` `{ Execute; Arguments; Headless }`.
- Produces: `Get-StrataPwshPath()` → `[string]` full path to `pwsh.exe` (falls back to `powershell.exe`).
- Produces: `Write-StrataAutobootLog([string]$Message, [string]$Path)` → appends one timestamped line; never throws.

- [ ] **Step 1: Write the failing test**

Create `tests/Autoboot.tests.ps1`:

```powershell
# tests/Autoboot.tests.ps1
# Hardware-free, mutation-free tests for the Strata autoboot entry points.

BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $CommonPath = Join-Path $RepoRoot 'strata-autoboot-common.ps1'
    . $CommonPath
}

Describe 'strata-autoboot-common.ps1' {
    It 'Get-StrataPwshPath returns an existing executable path' {
        $p = Get-StrataPwshPath
        $p | Should -Not -BeNullOrEmpty
        Test-Path $p | Should -BeTrue
    }

    It 'prefers conhost --headless when conhost exists' {
        $a = Get-StrataAutobootAction -ScriptPath 'C:\x\start-strata-autoboot.ps1' -ConhostPath $env:WINDIR
        $a.Execute  | Should -Be 'conhost.exe'
        $a.Arguments | Should -Match '--headless'
        $a.Headless | Should -BeTrue
    }

    It 'falls back to -WindowStyle Hidden when conhost is absent' {
        $a = Get-StrataAutobootAction -ScriptPath 'C:\x\start-strata-autoboot.ps1' -ConhostPath 'C:\nope'
        $a.Headless | Should -BeFalse
        $a.Arguments | Should -Match '-WindowStyle Hidden'
        $a.Execute | Should -Match 'pwsh|powershell'
    }

    It 'Write-StrataAutobootLog appends a timestamped line' {
        $tmp = Join-Path $env:TEMP ("autoboot-test-{0}.log" -f ([guid]::NewGuid()))
        Write-StrataAutobootLog -Path $tmp -Message 'unit-test-line'
        (Get-Content $tmp -Raw) | Should -Match 'unit-test-line'
        Remove-Item $tmp -Force
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `pwsh -Command "Invoke-Pester tests/Autoboot.tests.ps1 -Output Detailed"`
Expected: FAIL — path `strata-autoboot-common.ps1` does not exist.

- [ ] **Step 3: Write minimal implementation**

Create `strata-autoboot-common.ps1`:

```powershell
# strata-autoboot-common.ps1
# Shared helpers for the Strata autoboot entry points. Dot-source only; no main body.
#   Get-StrataAutobootAction  - builds the scheduled-task Execute/Arguments pair,
#                               preferring a truly headless console (conhost --headless,
#                               Windows 11 22H2+) and falling back to -WindowStyle Hidden.
#   Get-StrataPwshPath        - full path to pwsh.exe (falls back to powershell.exe).
#   Write-StrataAutobootLog   - append a timestamped line; tolerates an unwritable path.

function Get-StrataPwshPath {
    [CmdletBinding()]
    param()
    $pwsh = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($pwsh) { return $pwsh.Source }
    return (Get-Command powershell.exe -ErrorAction Stop).Source
}

function Get-StrataAutobootAction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [string]$Pwsh = 'pwsh.exe',
        [string]$ConhostPath = (Join-Path $env:WINDIR 'System32\conhost.exe')
    )
    $fileArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$ScriptPath`""
    if (Test-Path $ConhostPath) {
        return [pscustomobject]@{
            Execute   = 'conhost.exe'
            Arguments = "--headless $Pwsh $fileArgs"
            Headless  = $true
        }
    }
    return [pscustomobject]@{
        Execute   = $Pwsh
        Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ScriptPath`""
        Headless  = $false
    }
}

function Write-StrataAutobootLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Message,
        [string]$Path = 'C:\Strata\repo\strata-autoboot.log'
    )
    $line = "{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    try {
        Add-Content -Path $Path -Value $line -ErrorAction Stop
    } catch {
        try { Add-Content -Path (Join-Path $env:TEMP 'strata-autoboot.log') -Value $line -ErrorAction Stop } catch { }
    }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `pwsh -Command "Invoke-Pester tests/Autoboot.tests.ps1 -Output Detailed"`
Expected: PASS — 4 tests.

- [ ] **Step 5: Commit**

```bash
git add strata-autoboot-common.ps1 tests/Autoboot.tests.ps1
git commit -m "feat: add shared autoboot helpers (headless action, logging)"
```

---

### Task 2: Boot-time wrapper

**Files:**
- Create: `start-strata-autoboot.ps1`
- Test: `tests/Autoboot.tests.ps1` (append a Describe)

**Interfaces:**
- Consumes: `Get-StrataPwshPath`, `Write-StrataAutobootLog` (Task 1); `preflight-ram.ps1`; `start-strata.ps1`.
- Produces: exit codes `0` served+warm, `1` preflight failed, `2` load/warm-up failed.

- [ ] **Step 1: Write the failing test**

Append to `tests/Autoboot.tests.ps1`:

```powershell
Describe 'start-strata-autoboot.ps1' {
    It 'reuses the RAM preflight and the idempotent launcher by name' {
        $text = Get-Content (Join-Path $RepoRoot 'start-strata-autoboot.ps1') -Raw
        $text | Should -Match 'preflight-ram\.ps1'
        $text | Should -Match 'start-strata\.ps1'
        $text | Should -Match 'strata-autoboot-common\.ps1'
    }

    It 'documents the three exit codes' {
        $text = Get-Content (Join-Path $RepoRoot 'start-strata-autoboot.ps1') -Raw
        $text | Should -Match 'exit 1'
        $text | Should -Match 'exit 2'
    }

    It 'skips the RAM gate when -SkipPreflight is passed (no launch, mocked launcher)' {
        $tmp = Join-Path $env:TEMP ("autoboot-wrap-{0}.log" -f ([guid]::NewGuid()))
        $out = pwsh -NoProfile -File (Join-Path $RepoRoot 'start-strata-autoboot.ps1') `
            -SkipPreflight -KitRoot (Join-Path $env:TEMP 'nonexistent-kit') -LogPath $tmp 2>&1
        # Launcher path missing under the fake KitRoot -> exit 2, logged, no throw.
        $LASTEXITCODE | Should -Be 2
        (Get-Content $tmp -Raw) | Should -Match 'FAILED'
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `pwsh -Command "Invoke-Pester tests/Autoboot.tests.ps1 -Output Detailed"`
Expected: FAIL — `start-strata-autoboot.ps1` does not exist.

- [ ] **Step 3: Write minimal implementation**

Create `start-strata-autoboot.ps1`:

```powershell
# start-strata-autoboot.ps1
# Unattended boot-time wrapper for the Strata engine.
#   1. RAM preflight (preflight-ram.ps1)   - abort below the Available-RAM threshold.
#   2. Idempotent launcher (start-strata.ps1) - health-check, start, warm-up.
#   3. Append a timestamped verdict to the autoboot log.
# Invoked by the "Strata Server (autoboot)" scheduled task as
#   conhost.exe --headless pwsh.exe -NoProfile -File <this script>
# Exit codes: 0 served+warm | 1 preflight failed | 2 load/warm-up failed.

[CmdletBinding()]
param(
    [string]$KitRoot = $PSScriptRoot,
    [string]$LogPath = 'C:\Strata\repo\strata-autoboot.log',
    [switch]$SkipPreflight
)

$ErrorActionPreference = 'Continue'
. (Join-Path $KitRoot 'strata-autoboot-common.ps1')

$pwsh = Get-StrataPwshPath
Write-StrataAutobootLog -Path $LogPath -Message 'autoboot: begin'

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

$launcher = Join-Path $KitRoot 'start-strata.ps1'
& $pwsh -NoProfile -ExecutionPolicy Bypass -File $launcher | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-StrataAutobootLog -Path $LogPath -Message "autoboot: FAILED - launcher exit $LASTEXITCODE"
    exit 2
}

Write-StrataAutobootLog -Path $LogPath -Message 'autoboot: OK - Strata serving at http://127.0.0.1:8095'
exit 0
```

- [ ] **Step 4: Run test to verify it passes**

Run: `pwsh -Command "Invoke-Pester tests/Autoboot.tests.ps1 -Output Detailed"`
Expected: PASS — 7 tests.

- [ ] **Step 5: Commit**

```bash
git add start-strata-autoboot.ps1 tests/Autoboot.tests.ps1
git commit -m "feat: add boot-time Strata wrapper (preflight + launcher + log)"
```

---

### Task 3: Register / unregister scheduled task

**Files:**
- Create: `register-strata-autoboot.ps1`
- Create: `unregister-strata-autoboot.ps1`
- Test: `tests/Autoboot.tests.ps1` (append a Describe)

**Interfaces:**
- Consumes: `Get-StrataAutobootAction`, `Get-StrataPwshPath` (Task 1).
- Produces: task named `Strata Server (autoboot)`, trigger `AtStartup`, principal `SYSTEM`/`Highest`.

- [ ] **Step 1: Write the failing test**

Append to `tests/Autoboot.tests.ps1`:

```powershell
Describe 'register/unregister-strata-autoboot.ps1' {
    It 'register is dry-run by default (exit 0, no task created)' {
        $out = pwsh -NoProfile -File (Join-Path $RepoRoot 'register-strata-autoboot.ps1') 2>&1
        $LASTEXITCODE | Should -Be 0
        ($out | Out-String) | Should -Match 'dry-run'
        Get-ScheduledTask -TaskName 'Strata Server (autoboot)' -ErrorAction SilentlyContinue |
            Should -BeNullOrEmpty
    }

    It 'register pins the trigger, principal, and silence mechanism' {
        $text = Get-Content (Join-Path $RepoRoot 'register-strata-autoboot.ps1') -Raw
        $text | Should -Match 'AtStartup'
        $text | Should -Match "SYSTEM"
        $text | Should -Match 'RunLevel Highest'
        $text | Should -Match '\[switch\]\$Apply'
        $text | Should -Match '\[switch\]\$Elevate'
    }

    It 'unregister is dry-run by default and mutates nothing' {
        $out = pwsh -NoProfile -File (Join-Path $RepoRoot 'unregister-strata-autoboot.ps1') 2>&1
        $LASTEXITCODE | Should -Be 0
        ($out | Out-String) | Should -Match 'dry-run|nothing to do'
        $text = Get-Content (Join-Path $RepoRoot 'unregister-strata-autoboot.ps1') -Raw
        $text | Should -Match 'Unregister-ScheduledTask'
        $text | Should -Match '\[switch\]\$Apply'
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `pwsh -Command "Invoke-Pester tests/Autoboot.tests.ps1 -Output Detailed"`
Expected: FAIL — the two scripts do not exist.

- [ ] **Step 3: Write minimal implementation**

Create `register-strata-autoboot.ps1`:

```powershell
# register-strata-autoboot.ps1
# Registers (or replaces) the "Strata Server (autoboot)" scheduled task.
#   Trigger   : At startup
#   Principal : SYSTEM, RunLevel Highest
#   Action    : headless wrapper (start-strata-autoboot.ps1)
# Dry-run by default; pass -Apply to commit (mirrors cap-pagefile.ps1).
# -Apply needs elevation; pass -Elevate to relaunch elevated automatically.

[CmdletBinding()]
param(
    [string]$TaskName = 'Strata Server (autoboot)',
    [string]$KitRoot = $PSScriptRoot,
    [switch]$Apply,
    [switch]$Elevate
)

$ErrorActionPreference = 'Stop'
. (Join-Path $KitRoot 'strata-autoboot-common.ps1')

$pwshPath = Get-StrataPwshPath
$action = Get-StrataAutobootAction -ScriptPath (Join-Path $KitRoot 'start-strata-autoboot.ps1') -Pwsh $pwshPath

"" | Write-Host
"=== register-strata-autoboot (dry-run: $(-not $Apply)) ===" | Write-Host
"  Task name : $TaskName" | Write-Host
"  Trigger   : At startup" | Write-Host
"  Principal : SYSTEM (RunLevel Highest)" | Write-Host
"  Execute   : $($action.Execute)" | Write-Host
"  Arguments : $($action.Arguments)" | Write-Host
"  Headless  : $($action.Headless)" | Write-Host

if (-not $Apply) {
    "" | Write-Host
    "  dry-run: no task registered. Re-run with -Apply to commit." | Write-Host -ForegroundColor Yellow
    exit 0
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    if ($Elevate) {
        "  not elevated - relaunching with -Verb RunAs ..." | Write-Host -ForegroundColor Yellow
        $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File', (Join-Path $KitRoot 'register-strata-autoboot.ps1'), '-Apply')
        Start-Process -FilePath $pwshPath -ArgumentList $argList -Verb RunAs
        exit 0
    }
    throw "registering a SYSTEM task requires an elevated shell. Re-run from Administrator pwsh, or pass -Elevate."
}

$act = New-ScheduledTaskAction -Execute $action.Execute -Argument $action.Arguments
$trg = New-ScheduledTaskTrigger -AtStartup
$pri = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 5)
Register-ScheduledTask -TaskName $TaskName -Action $act -Trigger $trg -Principal $pri `
    -Settings $set -Description 'Starts the Strata inference engine at boot (headless).' -Force | Out-Null
"  registered: $TaskName" | Write-Host -ForegroundColor Green
exit 0
```

Create `unregister-strata-autoboot.ps1`:

```powershell
# unregister-strata-autoboot.ps1
# Removes the "Strata Server (autoboot)" scheduled task.
# Dry-run by default; pass -Apply to commit. -Apply needs elevation (-Elevate relaunches).

[CmdletBinding()]
param(
    [string]$TaskName = 'Strata Server (autoboot)',
    [string]$KitRoot = $PSScriptRoot,
    [switch]$Apply,
    [switch]$Elevate
)

$ErrorActionPreference = 'Stop'

$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
"" | Write-Host
"=== unregister-strata-autoboot (dry-run: $(-not $Apply)) ===" | Write-Host
if (-not $task) {
    "  task '$TaskName' is not registered - nothing to do." | Write-Host
    exit 0
}
"  would remove: $TaskName (current state: $($task.State))" | Write-Host

if (-not $Apply) {
    "  dry-run: no task removed. Re-run with -Apply." | Write-Host -ForegroundColor Yellow
    exit 0
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    if ($Elevate) {
        $pwshPath = (Get-Command pwsh.exe -ErrorAction SilentlyContinue).Source
        if (-not $pwshPath) { $pwshPath = (Get-Command powershell.exe).Source }
        "  not elevated - relaunching with -Verb RunAs ..." | Write-Host -ForegroundColor Yellow
        $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File', (Join-Path $KitRoot 'unregister-strata-autoboot.ps1'), '-Apply')
        Start-Process -FilePath $pwshPath -ArgumentList $argList -Verb RunAs
        exit 0
    }
    throw "removing a SYSTEM task requires elevation. Pass -Elevate or run elevated."
}

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
"  removed: $TaskName" | Write-Host -ForegroundColor Green
exit 0
```

- [ ] **Step 4: Run test to verify it passes**

Run: `pwsh -Command "Invoke-Pester tests/Autoboot.tests.ps1 -Output Detailed"`
Expected: PASS — 10 tests.

- [ ] **Step 5: Commit**

```bash
git add register-strata-autoboot.ps1 unregister-strata-autoboot.ps1 tests/Autoboot.tests.ps1
git commit -m "feat: add Strata autoboot register/unregister (dry-run default)"
```

---

### Task 4: kit.json entry points

**Files:**
- Modify: `kit.json` (the `entry_points` object)

**Interfaces:**
- Consumes: the three new script files.
- Produces: `entry_points.start_strata_autoboot`, `.register_strata_autoboot`, `.unregister_strata_autoboot`.

- [ ] **Step 1: Write the failing test**

Append to `tests/Autoboot.tests.ps1`:

```powershell
Describe 'kit.json autoboot entry points' {
    It 'registers the three autoboot entry points and they resolve' {
        $kit = Get-Content (Join-Path $RepoRoot 'kit.json') -Raw | ConvertFrom-Json
        foreach ($k in @('start_strata_autoboot','register_strata_autoboot','unregister_strata_autoboot')) {
            $kit.entry_points.$k | Should -Not -BeNullOrEmpty -Because "entry_points.$k must exist"
            Test-Path (Join-Path $RepoRoot $kit.entry_points.$k) | Should -BeTrue
        }
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `pwsh -Command "Invoke-Pester tests/Autoboot.tests.ps1 -Output Detailed"`
Expected: FAIL — entry points absent.

- [ ] **Step 3: Add the entry points**

In `kit.json`, inside `entry_points` after the `"start_strata": "start-strata.ps1"` line:

```json
    "start_strata_autoboot": "start-strata-autoboot.ps1",
    "register_strata_autoboot": "register-strata-autoboot.ps1",
    "unregister_strata_autoboot": "unregister-strata-autoboot.ps1"
```

(Add a comma after `"start_strata": "start-strata.ps1"` to keep the JSON valid.)

- [ ] **Step 4: Run test to verify it passes**

Run: `pwsh -Command "Invoke-Pester tests/Autoboot.tests.ps1 -Output Detailed"`
Expected: PASS — 11 tests.

- [ ] **Step 5: Commit**

```bash
git add kit.json tests/Autoboot.tests.ps1
git commit -m "feat: register autoboot entry points in kit.json"
```

---

### Task 5: Document autostart in bench/README.md

**Files:**
- Modify: `bench/README.md` (append an "Autostart" subsection)

**Interfaces:**
- Consumes: task name, trigger, silence mechanism, fallback.
- Produces: prose the StrataSection test's file scan tolerates (no stale figures).

- [ ] **Step 1: Write the failing test**

Append to `tests/Autoboot.tests.ps1`:

```powershell
Describe 'bench/README.md autostart section' {
    It 'documents the autoboot task, silence mechanism, and SYSTEM fallback' {
        $text = Get-Content (Join-Path $RepoRoot 'bench\README.md') -Raw
        $text | Should -Match 'Strata Server \(autoboot\)'
        $text | Should -Match 'AtStartup|At startup'
        $text | Should -Match 'conhost|--headless'
        $text | Should -Match 'AtLogOn|At logon'
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `pwsh -Command "Invoke-Pester tests/Autoboot.tests.ps1 -Output Detailed"`
Expected: FAIL — the section is absent.

- [ ] **Step 3: Append the section**

Add to `bench/README.md`:

```markdown
## Autostart (boot-time, silent)

`start-strata.ps1` is manual. To start Strata unattended on every reboot:

    pwsh -File register-strata-autoboot.ps1 -Apply -Elevate

That registers the task **Strata Server (autoboot)**:

- Trigger: **At startup** (runs before any logon — a logon task would not fire on
  a box with autologon off, which is the case here).
- Principal: **SYSTEM**, RunLevel Highest.
- Action: `conhost.exe --headless pwsh.exe -NoProfile -File start-strata-autoboot.ps1`
  — headless, so no console window can appear.

The wrapper runs `preflight-ram.ps1` (abort if under 45 GB Available), then
`start-strata.ps1` (idempotent: health-check, start, warm-up), and logs the
verdict to `C:\Strata\repo\strata-autoboot.log` (exit 0 served+warm, 1 low RAM,
2 load failed).

**Caveat / fallback:** SYSTEM runs in session 0. If the engine cannot obtain the
GPU context there, switch the trigger to **AtLogOn** and enable autologon
(`start-strata-autoboot.ps1` itself is unchanged; only the trigger differs).
Verify a boot-start without rebooting:

    Stop-ScheduledTask -TaskName 'Strata Server (autoboot)'
    Start-ScheduledTask -TaskName 'Strata Server (autoboot)'
    Invoke-RestMethod http://127.0.0.1:8095/health   # loaded:true

Remove it with `pwsh -File unregister-strata-autoboot.ps1 -Apply -Elevate`.
```

- [ ] **Step 4: Run test to verify it passes**

Run: `pwsh -Command "Invoke-Pester tests/Autoboot.tests.ps1 -Output Detailed"`
Expected: PASS — 12 tests.

- [ ] **Step 5: Commit**

```bash
git add bench/README.md tests/Autoboot.tests.ps1
git commit -m "docs: document Strata boot-time autostart"
```

---

### Task 6: Full-suite gate and live rehearsal

**Files:**
- No new files.

**Interfaces:**
- Consumes: everything above.

- [ ] **Step 1: Analyzer + full suite**

Run: `pwsh -Command "Invoke-Pester tests/ -Output Detailed"`
Expected: PASS — all suites green, including `PesterBaseline.tests.ps1` over the new root scripts.

- [ ] **Step 2: Dry-run the registrar (no mutation)**

Run: `pwsh -File register-strata-autoboot.ps1`
Expected: prints the task definition with `Headless : True`; exit 0; no task created.

- [ ] **Step 3: Live rehearsal (CHECKPOINT — requires an elevated shell)**

Run (elevated): `pwsh -File register-strata-autoboot.ps1 -Apply`, then stop the
running server, then `Start-ScheduledTask -TaskName 'Strata Server (autoboot)'`,
then poll `/health` until `loaded:true`.
Expected: the task runs headless under SYSTEM and Strata becomes serving; the
autoboot log ends with `autoboot: OK`.

**If step 3 fails (no GPU context in session 0):** switch the trigger to
`-AtLogOn`, enable autologon, and re-verify. Record the outcome in
`bench/README.md`.

- [ ] **Step 4: Commit any outcome notes**

```bash
git add bench/README.md
git commit -m "docs: record autoboot rehearsal outcome"
```

---

## Self-Review

**1. Spec coverage:** trigger/principal (§1) → Task 3; silence (§2) → Tasks 1,3;
sequencing/failure (§3) → Task 2; idempotency (§4) → Task 2 (reuses
`start-strata.ps1`); verification (§5) → Task 6; kit integration (§6) → Tasks 4,5;
security (§7) → Task 3 (no autologon, fixed path); open risk → Task 6. No gaps.

**2. Placeholder scan:** none — every step carries complete code/commands.

**3. Type consistency:** `Get-StrataAutobootAction` → `{Execute;Arguments;Headless}`
used identically in Tasks 1 and 3; `Write-StrataAutobootLog -Message -Path` and
`Get-StrataPwshPath` consistent across Tasks 1–3; task name literal
`Strata Server (autoboot)` consistent in Tasks 3–6.

**4. Deviations from the spec (recorded):** the spec named a "silence helper" and
`register`/`unregister`; implementation adds one shared `strata-autoboot-common.ps1`
(DRY across two consumers) and an `-Elevate` switch (the environment is not
elevated, so `-Apply` cannot be run in-session). Both are within the spec's intent.
