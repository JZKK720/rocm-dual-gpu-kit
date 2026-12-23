# bench/ — Strata serving-engine section

The bench section carries the evaluation campaign's durable outputs: the
benchmark harness (`bench-strata.ps1`, `bench-ollama.ps1`, `quality-compare.ps1`),
the measured findings (`FINDINGS.md`, `STRATA-RESEARCH.md`, `RE-EVALUATION.md`),
and this serving guide for the **Strata engine** — the kit's fastest verified
serving path for the 125B-class model on this hardware.

**Headline result (measured, 2026-10-08):** Strata IQ2_XS decodes at
**78–93 t/s** vs Ollama q4_K_M at 10.27 t/s — **7.5x decode**, ~35x prefill,
~25x TTFT. Full numbers: [FINDINGS.md](FINDINGS.md), [STRATA-RESEARCH.md](STRATA-RESEARCH.md).

## Verified configuration

Everything below was verified on the reference box (Strix Halo gfx1151 +
RX 7900 XTX gfx1100, Strata 0.1.40.2, IQ2_XS pack):

| Item | Value |
|---|---|
| Engine port | **8095** (`http://127.0.0.1:8095` — 8080 is owned by WSL/Docker on the reference box) |
| Safe flag set | `--mtp --mtp-window 8192 --lookup-chain 3 --vram-reserve-mib 1212` |
| KV cache | 8-bit, fixed at setup |
| Endpoint | OpenAI-compatible `/v1/chat/completions`; `reasoning_effort=none` for speed-only runs |
| Launcher | `start-strata.ps1` (idempotent: health-check → start only if down → 1 retried warm-up) |
| RAM preflight | `preflight-ram.ps1` — require **50 GB OS-reported Available** before load (engine commits ~54 GB; Docker Desktop / `wsl --shutdown` are the big reclaim) |
| Pagefile | `cap-pagefile.ps1` — one load grew the auto-managed pagefile 14.6 → 192 GB on C: (FINDINGS §9); cap it dry-run-first |

## Negative results (do not follow the engine's docs on these)

| Attempt | Measured outcome |
|---|---|
| `--mtp-q4` (all) | **Crashes the engine (0.1.40.2) — 0xC0000409.** Do not use; the safe MTP set above replaces it. |
| `STRATA_PF_FUSED=1` on gfx1100 | **−12% prefill** despite upstream docs claiming +12%. Leave unset. `STRATA_PF_FUSED` is rejected on gfx1100. |
| `OLLAMA_SCHED_SPREAD=1` (Ollama side) | Does NOT change device placement — Ollama's scheduler picks one device per model. |
| Splitting one model across iGPU+dGPU on Windows | Not workable: non-peers + one-card-per-model scheduler. See FINDINGS §2. |

## Phase boundary: what is Linux-only

**Phase 4 — iGPU split** (one model across iGPU+dGPU via `--gpus`) requires
the **Linux** Strata build. On Windows, Strata serves **one card per model**;
Windows capability stops at one-model-per-GPU. Treat Phase 4 as future work,
not a current capability — do not attempt `--gpus` on the Windows engine.

## hipBLASLt calibration tables (gfx1100 prefills)

The RX 7900 XTX (gfx1100) ships calibration tables in the Strata repo
(`gfx1100-hipblaslt-100100...`): +32–82% prefill on the measured ladders,
`fallbacks=0`, decode unchanged. Verify with
`STRATA_HIPBLASLT_VERBOSE=1` — startup **must report `fallbacks=0`**;
without a table the engine silently falls back to plain hipBLAS.

## Copilot / BYOK serving note

Consumer-facing smoke: **24/24 prompts PASS** served through Strata via a
BYOK endpoint. **Gotcha:** the `reasoning_effort` knob is load-bearing —
default (non-`none`) reasoning effort inflates latency budgets on the
speed-only path; pin `reasoning_effort=none` in benchmark contexts (the
harnesses here already do).

## Files in this section

| File | Role |
|---|---|
| `bench-strata.ps1` | A/B context-ladder benchmark for the Strata engine (port 8095) |
| `bench-ollama.ps1`, `bench-ctx.ps1` | Ollama-side benchmarks |
| `quality-compare.ps1` | Model-quality A/B (Strata vs Ollama, identical prompts) |
| `FINDINGS.md` | Measured findings incl. the docs-drift rebuttal table (§8) and pagefile incident (§9) |
| `STRATA-RESEARCH.md` | Three-tier memory design, IQ2_XS recommendation, hipBLASLt details |
| `RE-EVALUATION.md` | The re-evaluation that drove kit v1.5.0 |
| `results/` | Benchmark output (gitignored) |

## Start / stop / autoboot

| Action | Command |
|---|---|
| Status (HTTP, procs, RAM, autoboot) | `pwsh -File get-strata-status.ps1` |
| Start (from down) | `pwsh -File start-strata.ps1` |
| Stop | `pwsh -File stop-strata.ps1` |
| Stop and disable autoboot | `pwsh -File stop-strata.ps1 -IncludeTasks` |
| Register autoboot (SYSTEM) | `pwsh -File register-strata-autoboot.ps1 -Apply -Elevate` |
| Register autoboot (per-login, no UAC) | `pwsh -File register-strata-autoboot.ps1 -User -Apply` |

`start-strata.ps1` is idempotent (health-check first) and launches
`serve\server.py` — the HTTP host that spawns `strata.exe --serve` with the
config's model args. A cold start takes ~35 s. `stop-strata.ps1` stops the host
first, then the engine, then verifies `/health` is down.

### RAM threshold (why the preflight is 50 GB)

The engine commits **~53 GB** on this **63.65 GB** box. An earlier 45 GB gate
admitted loads that then thrashed: the verify step stalled with `21 MiB RAM
available` and 17M page faults, and Strata's own watchdog dumped stacks and
restarted the engine — **38 `strata-stall-*.dmp` files from 2026-10-07 onward**.
`preflight-ram.ps1` now requires **50 GB Available**, leaving ~11 GB for Windows
and the desktop, so the load succeeds. If it fails, reclaim RAM (quit Docker
Desktop, `wsl --shutdown`) and retry. Use `start-strata.ps1` only when the
preflight passes; when the engine is already running, available RAM reads ~12 GB
and the preflight correctly refuses a second load.

## Autostart (boot-time, silent)

`start-strata.ps1` is manual. To start Strata unattended on every reboot, pick
one of two registration modes:

| Mode | Command | Trigger | Principal | Elevation |
|---|---|---|---|---|
| SYSTEM (boot, pre-login) | `register-strata-autoboot.ps1 -Apply -Elevate` | At startup | SYSTEM / Highest | **required** (UAC) |
| User (per-login) | `register-strata-autoboot.ps1 -User -Apply` | At log on | you / Interactive | **none** |

Register **exactly one active task**. Both modes use the task name **Strata
Server (autoboot)** with a hidden `pwsh.exe -WindowStyle Hidden -File
start-strata-autoboot.ps1` action. Running PowerShell directly preserves the
wrapper exit code in Task Scheduler; `conhost.exe --headless` incorrectly
reported success for a failed child on this machine. The wrapper runs
`preflight-ram.ps1` (abort if under 50 GB Available), then `start-strata.ps1`
(idempotent: health-check, start, warm-up), and logs the verdict to
`C:\Strata\repo\strata-autoboot.log` (exit 0 served+warm, 1 low RAM, 2 duplicate
or load failed).
An exclusive lock held through preflight and warm-up prevents concurrent wrapper
instances from starting duplicate engines.

**Which mode?** SYSTEM fires before any logon (true "on reboot"), but runs in
session 0 where GPU availability remains boot-order dependent. The user/AtLogOn
mode runs in the interactive desktop session and needs no elevation, but may
still fire before the AMD driver is ready. Manual start is the safe default for
this host until a single-mode task is reverified across at least one clean
reboot. Verify a chosen mode without rebooting:

    Start-ScheduledTask -TaskName 'Strata Server (autoboot)'   # may need elevation for a SYSTEM task
    Invoke-RestMethod http://127.0.0.1:8095/health             # loaded:true

Remove it with `pwsh -File unregister-strata-autoboot.ps1 -Apply -Elevate`.

**Status (2026-12-23):** autoboot rolled back after a real boot incident.

- **SYSTEM session-0 GPU access: CONFIRMED.** `peer_vram_test.exe` run as
  `NT AUTHORITY\SYSTEM` in session 0 (via a throwaway SYSTEM task) enumerated both
  GPUs (RX 7900 XTX gfx1100 + Radeon 8060S gfx1151), ran the HIP copies, and
  exited 0 — so the boot-context GPU concern is resolved, not merely assumed.
- **Historical peer-GPU access is not a Strata readiness guarantee.** On
  2026-12-23, two tasks fired within seconds; the wrapper log shows duplicate
  begins, overlapping engine starts, and both Windows logs and the subsequent
  hard reboot prove the system did not tolerate that startup load. The later
  boot also reported `no ROCm-capable device is detected`.
- **Do not keep both modes.** The original host retained
  **Strata Server (autoboot)** (SYSTEM / AtStartup) and **Strata AtLogOn**
  (user / AtLogOn). That configuration is unsafe even though the launcher is
  idempotent: two processes can both pass the `/health` check before either
  becomes visible. Keep exactly one active task, or disable both and start
  manually. To remove either task:

    pwsh -File unregister-strata-autoboot.ps1 -Apply -Elevate                                  # SYSTEM task
    pwsh -File unregister-strata-autoboot.ps1 -Apply -Elevate -TaskName 'Strata AtLogOn'        # logon task