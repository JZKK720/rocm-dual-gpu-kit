# PowerShell 7.7.1 and Ollama HIP Regression Design

> Status: approved by default because the user was unavailable. The selected
> scope is the recommended machine-wide PowerShell ZIP upgrade with rollback
> plus an Ollama HIP 7.1/7.2 no-regression benchmark.

## Scope

This is a two-phase operation with independent rollback boundaries:

1. Upgrade machine-wide PowerShell from 7.6.11 to 7.7.1.
2. Prove the HIP 7.2 transition did not slow Ollama inference and that the
   endpoint still uses Ollama's own HIP runtime.

## Evidence

1. The official latest stable PowerShell release is `v7.7.1`, published
   2026-12-08, with `prerelease=false`.
2. The machine currently resolves `pwsh.exe` to
   `C:\Program Files\PowerShell\7\pwsh.exe`, version 7.6.11.
3. PowerShell 7.7.1 has no official Windows MSI. The WinGet package is an
   MSIX bundle. Microsoft's install documentation says MSIX is single-user and
   cannot provide all-users remoting or writable all-users `$PSHOME` state.
4. The existing machine-wide 7.6.11 install occupies about 0.28 GiB and is
   actively locked by VS Code, PowerShell Editor Services, and Copilot shell
   processes. A live overwrite of that directory is unsafe.
5. The official 7.7.1 x64 ZIP SHA256 is
   `8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48`.
6. Current Ollama is 0.40.25 on `127.0.0.1:11434`. On the current PowerShell
   7.6.11 and HIP 7.2 environment, `glm-ocr:q8_0` at 2K/128 tokens measured a
   seven-run median of 392.90 tok/s and mean of 392.49 tok/s. The test model was
   unloaded afterward.
7. Ollama 0.40.25 loads its signed `rocm_v7_1` compute backend. The system HIP
   7.2 upgrade is therefore not an Ollama backend upgrade; the benchmark must
   prove absence of a regression rather than claim a new Ollama optimization.

## Approaches considered

### PowerShell installation

#### A - Verified ZIP + reboot-time atomic replacement (selected)

Stage the official x64 ZIP, verify the archive hash and extracted Microsoft
signatures, and install from a one-time SYSTEM startup task after the next
normal reboot. The task moves the old `7` directory to a timestamped backup,
moves the staged 7.7.1 directory into place, verifies the new executable, and
restores the backup automatically on failure.

- Pro: same Program Files path for every user, new shells and hard-coded
  Program Files consumers use one version, no in-use executable overwrite.
- Con: not reflected by the still-present 7.6.11 MSI/package metadata; requires
  one normal restart and a preserved rollback directory.
- Verdict: selected.

#### B - WinGet/MSIX

Use `winget upgrade --id Microsoft.PowerShell`.

- Pro: managed installation and automatic updates.
- Con: 7.7.1 package is MSIX and single-user; it does not support all-users
  `$PSHOME`, system-level configuration, or inbound remoting.
- Verdict: rejected for the "system-wide" requirement.

#### C - Keep 7.6.11 system-wide and benchmark only

Do not change PowerShell.

- Pro: zero install risk.
- Con: does not satisfy the requested 7.7.1 upgrade.
- Verdict: rejected.

### Ollama performance validation

#### A - Controlled small-model A/B plus post-upgrade control (selected)

Use `glm-ocr:q8_0` (1.6 GiB), 2K context, 128 generated tokens, one discarded
warm-up, seven measured runs, and alternating run order. Run identical isolated
Ollama servers with complete HIP 7.1 and HIP 7.2 parent environments. Keep the
production endpoint on 11434 and use spare loopback ports for controls.

- Pro: repeatable, low VRAM pressure, quick enough for repeated runs, isolates
  endpoint/model/backend behavior.
- Con: does not represent a 30B model's memory behavior.
- Verdict: selected as the release gate.

#### B - 30B-only benchmark

Use `nemotron-3.5-lightning:30b-a3b` for all comparisons.

- Pro: realistic local-chat model.
- Con: its 25 GB weight exceeds the dGPU's 23.98 GiB VRAM, so scheduler/host
  spill becomes an uncontrolled variable and raises system-pressure risk.
- Verdict: optional follow-up only if it loads 100% GPU and the small-model
  gate passes.

#### C - Single endpoint smoke

Run one prompt and compare informal wall time.

- Pro: fast.
- Con: cannot prove "not slowed" and is dominated by load/thermal/order noise.
- Verdict: rejected.

## PowerShell design

### Stage and validate

1. Download the official x64 ZIP from the v7.7.1 GitHub release into a
   `C:\ProgramData\PowerShell-Upgrade\7.7.1` work directory.
2. Verify the ZIP SHA256 before extraction.
3. Extract to `C:\Program Files\PowerShell\7.7.1-staged`.
4. Verify:
   - staged `pwsh.exe` reports 7.7.1;
   - Authenticode signatures for `pwsh.exe` and PowerShell host assemblies are
     valid and signed by Microsoft;
   - `Get-Module -ListAvailable`, Pester 5.9.1, PSScriptAnalyzer 1.25.0, and
     the kit tests load from the staged executable.
5. Do not modify the active `C:\Program Files\PowerShell\7` directory.

### Lock-safe swap

1. Create a one-time SYSTEM startup task that runs under Windows PowerShell 5.1
   or `cmd.exe`, not the PowerShell 7 directory being replaced.
2. At the next normal restart, before user logon, the task:
   - checks the staged executable and writes a timestamped journal;
   - renames `C:\Program Files\PowerShell\7` to
     `C:\Program Files\PowerShell\7.6.11-backup-<timestamp>`;
   - moves `7.7.1-staged` to `C:\Program Files\PowerShell\7`;
   - runs the new `pwsh.exe` and requires version 7.7.1;
   - on any failure, removes the failed target and restores the backup;
   - disables/removes the one-time task after the result is journaled.
3. Do not force a reboot. The task remains pending until the next user-approved
   normal restart.
4. Keep the rollback copy until post-upgrade verification passes and the user
   has explicitly accepted cleanup.

### Consumers and profiles

- Machine PATH already contains `C:\Program Files\PowerShell\7`, so it continues
  to resolve the new version without PATH churn.
- VS Code and Windows Terminal use `Windows.Terminal.PowershellCore`/Program
  Files profiles and will use 7.7.1 in newly created sessions after restart.
- Existing processes keep 7.6.11 until restarted.
- The one hard-coded scheduled task using an old WindowsApps PowerShell path
  (`Claw3D-GHCR-Status-Check`) is migrated to
  `C:\Program Files\PowerShell\7\pwsh.exe` only after verifying that its script
  still exists and its arguments are unchanged.
- Windows PowerShell 5.1 remains installed and is not replaced.

### Verification

After restart:

1. New process resolves to 7.7.1 from Program Files.
2. `$PSHOME` is `C:\Program Files\PowerShell\7`.
3. Pester 5.9.1 and PSScriptAnalyzer 1.25.0 load.
4. The full kit suite passes under 7.7.1.
5. `pwsh -File .\validate.ps1` passes TheRock 7.13 and HIP 7.2.
6. Ollama endpoint 11434 remains healthy and idle.
7. The Claw3D task points to Program Files and retains its original script
   arguments.

Rollback is a supported inverse swap to the preserved 7.6.11 directory, plus
restoration of any task action changed during migration.

## Ollama benchmark design

### Experimental control

Use two isolated Ollama parents on spare loopback ports, not the production
11434 endpoint:

- HIP 7.1 control: identical Ollama environment except `HIP_PATH`/`ROCM_PATH`
  and prepended SDK paths set to 7.1.
- HIP 7.2 candidate: identical environment set to 7.2.

Keep all other variables identical, including model store, visible-device
settings, `OLLAMA_CONTEXT_LENGTH`, flash attention, KV type, model count,
parallelism, and keep-alive.

The primary model is `glm-ocr:q8_0`. The harness will:

1. unload the model from both controls;
2. load/warm each arm and discard that first run;
3. alternate arm order across pairs (7.2 then 7.1, then 7.1 then 7.2);
4. execute seven measured 2K-context/128-token requests per arm;
5. record engine `eval_duration` tok/s, wall time, load time, and GPU placement;
6. inspect each runner's loaded `ggml-hip`, hipBLAS, hipBLASLt, rocBLAS, and
   `amdhip64_7` module paths;
7. unload both models and verify production 11434 remains healthy.

Run the same harness:

- before PowerShell 7.7.1, as a 7.6.11 control;
- after the 7.7.1 restart.

### Pass criteria

1. Every request succeeds and reports GPU placement.
2. Both arms load compute DLLs from Ollama's `lib\ollama\rocm_v7_1`; zero
   inspected compute modules come from system HIP 7.1/7.2.
3. HIP 7.2's median engine tok/s is at least 95% of HIP 7.1's median. A
   difference within +/-5% is treated as no regression.
4. PowerShell 7.7.1's HIP 7.2 median is at least 95% of the pre-upgrade
   PowerShell 7.6.11/HIP 7.2 median.
5. Production endpoint 11434 returns version 0.40.25 and zero loaded test
   models at completion.

### Output

Persist JSON and Markdown results under the benchmark results directory and
append a concise measured comparison to `bench/RE-EVALUATION.md`. Include
PowerShell version, HIP arm, model, context, token count, runner module paths,
GPU/VRAM state, median/mean/min/max, and delta percentage.

## Out of scope

- Installing a 7.7.1 MSIX alongside the machine-wide ZIP.
- Removing Windows PowerShell 5.1.
- Replacing Ollama's `rocm_v7_1` runtime.
- Claiming system HIP 7.2 optimizes Ollama.
- Running the 125B model as a release gate.
- Forcing or silently restarting Windows.
- Deleting the 7.6.11 backup during this task.
