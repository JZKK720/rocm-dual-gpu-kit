# Strata server autoboot — design

> Brainstorming output, 2026-10-13. Status: **pending user review** (trigger choice
> is provisional — the user was unavailable; recommendation A is recorded below).
> Companion: `bench/RE-EVALUATION.md` §5.3 (which deferred autostart out of v1.5.0).

## Problem

Strata has no autostart. A reboot silently kills the server tree, and the current
launcher `start-strata.ps1` is a manual entry point (`kit.json` → `start_strata`).
The request: **start Strata unattended, silently, on the next PC restart.**

## Constraints found during exploration

Measured on this box (2026-10-13):

| Fact | Value | Consequence |
|---|---|---|
| `AutoAdminLogon` | not set | a `-AtLogOn` task will **not** fire at boot if nobody signs in |
| Boot time vs login | boot 07:53, no session at boot (`quser` logon 07:53 = interactive) | boot-start must not depend on a logon |
| Windows build | 11 build 26300 | `conhost.exe --headless` available → truly silent console |
| `strata.exe` argv | identical to `C:\Strata\repo\strata-iq2_xs.json` | launcher needs **no new args**; config file is authoritative |
| RAM before load | engine commits ~54 GB; needs ~45 GB Available | preflight must run first; SYSTEM boot window avoids Docker/WSL |
| Engine process | HIP/ROCm, needs the desktop GPU context | session-0 (SYSTEM) GPU access is the open risk |
| Port | 8095 | 8080 is taken by WSL/Docker |

Kit rules that bind this change:

- `AGENTS.md`: core root `.ps1` scripts carry copyright headers and must be
  **copied before editing**. This design adds **new** files only, so the rule is
  not triggered.
- `tests/`: Pester + PSScriptAnalyzer baseline must stay green and
  **hardware-free** (no GPU, no running server).

## Decision: trigger = At startup, run as SYSTEM (option A)

Three options were weighed:

| Option | Silence | Unattended after restart | Security | Risk |
|---|---|---|---|---|
| **A — At startup, SYSTEM** ✅ | `conhost --headless` | Yes, no login needed | No password stored | session-0 GPU context may fail |
| B — At logon + autologon | `-WindowStyle Hidden` | Yes, requires autologon | Password stored in LSA | needs stored credential |
| C — both | both | Yes | as B | most moving parts |

**A is chosen** because the requirement is literally "on the next *reboot*", and
we proved nobody logs in at boot. A also avoids storing a password at rest.
Option B remains the documented fallback if session 0 cannot obtain the GPU
context.

## Architecture

Three units, each with one purpose and a clean interface:

```
Scheduled task "Strata Server (autoboot)"
  trigger : AtStartup
  principal: SYSTEM, RunLevel Highest, StartWhenAvailable
  action  : conhost.exe --headless powershell.exe -NoProfile `
              -ExecutionPolicy Bypass `
              -File C:\therock\rocm-dual-gpu-kit\start-strata-autoboot.ps1
        │
        ▼
start-strata-autoboot.ps1        (new — orchestration + logging + silence-aware)
  1. preflight-ram.ps1          (existing — read-only RAM gate, exit 0/1)
  2. start-strata.ps1           (existing — idempotent start + warm-up)
  3. append result to C:\Strata\repo\strata-autoboot.log
        │
        ▼
start-strata.ps1 → strata.exe --serve ...   (unchanged)
```

### Unit contracts

- **`start-strata-autoboot.ps1`** — does/use/depends:
  - *Does*: run the RAM gate, then the launcher, then log a timestamped verdict.
  - *Use*: `pwsh -File start-strata-autoboot.ps1 [-StrataBase <url>] [-SkipPreflight]`.
  - *Depends*: `preflight-ram.ps1`, `start-strata.ps1` (both present), and a
    writable log path. It does **not** start `strata.exe` directly, so the safe
    flag set and the health-check idempotency stay in one place.
  - *Exit codes*: `0` served-and-warm; `1` preflight failed; `2` load/warm-up failed.
- **`register-strata-autoboot.ps1`** (new) — creates/replaces the scheduled task;
  idempotent (`-Force`); dry-run by default with `-Apply` to commit, matching the
  `cap-pagefile.ps1` convention. Prints the exact task definition when dry-run.
- **`unregister-strata-autoboot.ps1`** (new) — removes the task; dry-run default,
  `-Apply` to commit.
- **Silence helper** — a small function in the autoboot script that returns the
  action string, preferring `conhost.exe --headless` and falling back to
  `-WindowStyle Hidden` when `conhost` is absent. Keeps the silence mechanism
  testable without registering anything.

### Silence mechanism

`conhost.exe --headless` starts the console subsystem with no visible window in
any session, so nothing can flash — including under SYSTEM in session 0. On the
fallback path, `powershell.exe -WindowStyle Hidden` suppresses the window but a
brief flash is possible before the hidden state applies.

### Failure handling

| Failure | Behaviour |
|---|---|
| preflight FAIL (< 45 GB Available) | exit 1, log "skipped: low RAM"; do **not** attempt the 54 GB load |
| server up but never `loaded:true` | `start-strata.ps1` returns 1; autoboot exits 2 and logs |
| warm-up request stalls (issue #29) | absorbed by `Invoke-Warmup`'s retry; only a real request counts as success |
| GPU context unavailable under SYSTEM | `strata.exe` exits/errors → logged; remedy is the documented switch to `-AtLogOn` |
| log path unwritable | write to `$env:TEMP`; never fail the launch over logging |

### Idempotency

`start-strata.ps1` health-checks `/health` first, so a boot-time task and a later
manual run cannot double-load the dGPU. **Exactly one server tree** is preserved.
A logon or restart of the task while the server is already warm takes the
warm-up-only path.

## Security

- No credentials at rest (this is why A beats B).
- Runs a **fixed local script** by absolute path; no network fetch, no
  user-supplied arguments, no `-Command` string interpolation.
- SYSTEM/Highest is the standard service-shaped pattern for a machine-wide
  daemon; it grants no more than the daemon needs.

## Verification (no real reboot required)

1. **Hardware-free Pester** (new `tests/Autoboot.tests.ps1`):
   - `Get-StrataAutobootAction` returns a string containing `--headless` on this
     build and a `-WindowStyle Hidden` fallback path when `conhost` is absent.
   - `start-strata-autoboot.ps1` is parse-clean and references both
     `preflight-ram.ps1` and `start-strata.ps1`.
   - `register-strata-autoboot.ps1` mutates nothing without `-Apply` (dry-run
     default), mirroring the `cap-pagefile` test.
   - The task name, trigger `-AtStartup`, and SYSTEM principal appear as literals.
2. **Live rehearsal** (with Strata stopped): `Start-ScheduledTask 'Strata Server (autoboot)'`,
   then assert `/health` → `loaded:true` and that the log has a `0` verdict.
3. **PSScriptAnalyzer clean** over the new root scripts.

## Kit integration

- `kit.json` entry points: `start_strata_autoboot`, `register_strata_autoboot`,
  `unregister_strata_autoboot`.
- `bench/README.md`: a short "Autostart" subsection — trigger, silence mechanism,
  the SYSTEM session-0 caveat, and the `-AtLogOn` fallback.
- `kit.json` changelog entry appended (append-only rule).

## YAGNI (explicitly out of scope)

- No Windows **service** wrapper (session-0 service would worsen the GPU risk
  and needs a service host; a scheduled task already gives boot-start).
- No autologon configuration (that is option B's cost; avoided by A).
- No watchdog/restart-on-crash supervisor (separate concern; `start-strata.ps1`
  is already idempotent for manual re-runs).
- No multi-model or port configuration surface (the config JSON is authoritative).

## Open risk

The only unproven assumption is **session-0 GPU context under SYSTEM**. It is
verified empirically during implementation (step 2 above), not assumed. If it
fails, the design degrades to option B by changing the trigger from `-AtStartup`
to `-AtLogOn` plus enabling autologon — one parameter and one setting, no
redesign.
