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
| Launcher | `strata-console.ps1` (one terminal: status, GPU detect, gate, roles, plan, start/stop/restart, default) |
| One terminal | `strata-console.ps1` — status, GPU detect, dsv41 gate, start/stop/restart and plan for the Qwen4 and DeepSeek-V4.1 profiles |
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

## Strata console (one terminal for the three server models)

`strata-console.ps1` is the ONE PowerShell onboarding terminal for the Strata server on port 8095: it
replaces every one-command-per-action shortcut that used to sit beside it. It knows three roles, in the
order below, one resident at a time; one of them is the startup default.

| # | Role | What it starts | Cards | Fit (measured 2026-12-30) |
|---|---|---|---|---|
| 1 | `qwen4-balanced` **\*PRIMARY / DEFAULT\*** | Qwen4-35B-A3B **Balanced**, 256K, MTP, pictures | RX 7900 XTX only (`--gpu 1`) | expert cache `7699/10240` slots in 15.60 GiB; 2.63 GiB VRAM free; 99.1% decode cache hit; 583 MiB WDDM shared spillover; 118-140 tok/s |
| 2 | `qwen4-ultra` | Qwen4-35B-A3B **Ultra**, 1M, MTP, pictures | **split**: 7900 XTX main + 8060S helper (`--gpu 0,1`) | **measured 2026-12-30: 89.9 tok/s**, 100% of the experts resident (`10240/10240`), layers 0-23 on CUDA0 (8060S) and 24-39 on CUDA1 (7900 XTX), engine `native-layer-split@0.1.99`; 2949 MiB VRAM free on the XTX. On the 8060S alone: 61.58 GiB VRAM free |
| 3 | `dsv41` | DeepSeek-V4.1-Flash-1214 `GSQ-RCO-IQ1_S`, 128K, Engram IQ4_NL + DSpark-3 + vision | **split**: 8060S + 7900 XTX (`--gpu 0,1`) | 8060S layers 0-32+ (`9606/13056` experts, 22.7 GiB free); 7900 XTX layers 33-39 + head (`2671/2688`, 589 MiB free); 3467 experts streamed from disk on 16 CPU threads; 17.6 tok/s. **Vision verified end-to-end 2026-12-31**: a PNG sent as an OpenAI `image_url` part came back with the right shapes and colours, the engine log showing `1 pictures, 1 read` and the prompt carrying image tokens (217 vs 48 for the same text without the image). Send images as `image_url` content parts - the native Ollama `images` field is ignored and the model then says it sees no image. |

`strata launch --gpu` takes a LIST (`0` or `0,1`), so the Ultra split is the same launch line with two
cards: `strata launch --family qwen4-35b-a3b --model ultra --gpu 0,1 --context 1m ...`. `strata launch --plan`
shows the roles it picks: Main = GPU 2 (`--gpu 1`, RX 7900 XTX), Helper = GPU 1 (`--gpu 0`, Radeon 8060S).

**Card-aware fallback (measured 2026-12-30):** the console probes the cards with `strata-device.exe` and
picks the plan per role. `qwen4-ultra` splits both cards when the XTX is present and runs **`--gpu 0` on the
8060S alone** when it is not (`igpu-fallback`, **79.8 tok/s**, 10240/10240 experts in UMA, engine
`native-single-gpu@0.1.99`). `qwen4-balanced` is pinned to the XTX on purpose (the speed) and is **refused**
when the card is absent rather than quietly running on the iGPU; `dsv41` likewise refuses (its gate enforces
the XTX). `-Action startdefault` and the autoboot wrapper try the startup default first and fall back to
`qwen4-ultra` when it is `unavailable`, so an unplugged dGPU leaves the server serving rather than dead.

Starting the split role the first time also pulled the `q4_lite` engine 0.1.98 -> **0.1.99** (the 0.1.99
package carries the layer split on both cards); the old 0.1.98 directory was removed. The `dsv41` shape stays
on its own engine 0.1.97.

Menu (default when run with no flags):

```
  1) Start default model (Qwen4 Balanced on the XTX)   6) GPU detect
  2) Start / switch role  (choose)                     7) dsv41 headroom gate
  3) Stop the server                                   8) Show roles
  4) Restart a role  (choose)                          9) Set startup default  (choose)
  5) Plan a role  (read-only, choose)                  0) Quit
```

Every action also works as a flag:

| Action | Command |
|---|---|
| Dashboard (port, model, RAM, commit, GPUs, DXGI budgets, host process/service, startup default) | `.\strata-console.ps1 -Action status` |
| GPU detect (`strata-device.exe --list-devices`) | `.\strata-console.ps1 -Action devices` |
| dsv41 load-headroom gate | `.\strata-console.ps1 -Action gate` |
| Roles + fit summary | `.\strata-console.ps1 -Action roles` |
| Plan (read-only) | `.\strata-console.ps1 -Action plan -Role qwen4-ultra` |
| Start / switch (stops the other model first) | `.\strata-console.ps1 -Action start -Role dsv41` |
| Restart | `.\strata-console.ps1 -Action restart -Role qwen4-balanced` |
| Set the startup default | `.\strata-console.ps1 -Action default -Role qwen4-ultra` |
| Start whatever the default is | `.\strata-console.ps1 -Action startdefault` |
| Stop | `.\strata-console.ps1 -Action stop` |

`-Role` also takes the menu number (`1`, `2`, `3`) and the old keys (`qwen4-xtx`, `qwen4-igpu`,
`qwen-balanced-xtx`, `qwen-ultra-8060s`, `dsv41-split`, `balanced`, `ultra`, ...), so an old habit still
resolves onto the right role.

Rules the console enforces:

- **One model at a time.** A start or restart stops whatever serves port 8095 first (dsv41 is never started
  beside Qwen4). The dsv41 role then runs the load-headroom gate and refuses without PASS.
- **The dsv41 gate** (`bench/dsv41/preflight-dsv41.ps1`, read-only): the RX 7900 XTX DXGI LOCAL budget must be
  >= 22 GiB (4.69 GiB while the Qwen4 server holds the card), Windows commit >= 100 GiB available, RAM >= 25 GiB,
  and nothing may be serving the port. The probe behind it is `bench/dsv41/dxgi-budget.py` (stdlib ctypes, reads the
  real `QueryVideoMemoryInfo` budget through a D3D11 device made on each adapter).
- **dsv41 rides the commit limit (measured 2026-12-31).** With dsv41 resident the box sits at **0.16-0.79 GiB of
  commit left** (159.18 of 159.65 GiB) - its 65.28 GiB iGPU share is committed against the 63.65 GB UMA pool plus
  the pagefile. A boot therefore only succeeds while the *pre-start* commit headroom is at its best: six consecutive
  starts failed with `cudaMalloc of layer 42's 128 experts on CUDA0 failed` while a browser and Desktop held
  ~10 GiB, and the same profile loaded first try once `commit` was back at 100.9 GiB. A failed boot is not a
  config error and does not need a smaller context: free RAM/commit (close the browser) and retry, or check
  `commit` via `-Action gate` before starting.
- **Card presence.** `Test-StrataDiscreteGpu` (a 20-28 GiB dedicated card; the 8060S's 107.6 GiB aperture never
  matches) + `Get-StrataRolePlan` pick the launch: Ultra falls back to `--gpu 0`, balanced and dsv41 refuse.
  `-Action startdefault` tries the startup default and falls back to Ultra when it is `unavailable`.
- **Service-owned servers.** If the port is held by a process started by a Windows service (or in another
  session), the console does NOT hang on an access-denied `Stop-Process`: it says so and exits, since stopping
  that needs an elevated shell (`Stop-Service` the service, or run the console as Administrator).

The startup default is the file `.strata-default-profile` beside the Strata checkout (default
`qwen4-balanced` while the file is absent). The autoboot wrapper (`start-strata-autoboot.ps1`) calls the
console's `-Action startdefault`, so a reboot restores the default role.

Desktop and Start Menu shortcuts: `install-strata-console-shortcut.ps1` creates ONLY `Strata Console.lnk`
(three places: desktop root, `Desktop\Strata-Qwen4\`, `Start Menu\Programs\Strata\`). It creates no boot task
and changes nothing else.

**Removed (v1.7.0):** the one-command-per-action scripts and shortcuts the console replaces —
`start-strata.ps1`, `stop-strata.ps1`, `get-strata-status.ps1`, and the `C:\Strata` switch/watchdog shortcut
generators (`strata-switch.ps1`, `strata-watchdog.ps1`, `install-strata-shortcuts.ps1`) with the eight
`Strata ON/OFF/Restart/Status/Balanced/Ultra/Auto/DeepSeek-V4.1` `.lnk` files per folder. One terminal,
many switches.
## Files in this section

| File | Role |
|---|---|
| `bench-strata.ps1` | A/B context-ladder benchmark for the Strata engine (port 8095) |
| `dsv41/dxgi-budget.py` | Read-only DXGI budget probe (per-adapter dedicated/shared/budget GiB) |
| `../install-strata-console-shortcut.ps1` | Creates/removes the `Strata Console.lnk` shortcuts (desktop, desktop Strata group, Start Menu) |
| `dsv41/preflight-dsv41.ps1` | dsv41 load-headroom gate (card budget, commit, RAM, one-model-at-a-time) |
| `bench-ollama.ps1`, `bench-ctx.ps1` | Ollama-side benchmarks |
| `quality-compare.ps1` | Model-quality A/B (Strata vs Ollama, identical prompts) |
| `FINDINGS.md` | Measured findings incl. the docs-drift rebuttal table (§8) and pagefile incident (§9) |
| `STRATA-RESEARCH.md` | Three-tier memory design, IQ2_XS recommendation, hipBLASLt details |
| `RE-EVALUATION.md` | The re-evaluation that drove kit v1.5.0 |
| `results/` | Benchmark output (gitignored) |

## Start / stop / autoboot

| Action | Command |
|---|---|
| Status (HTTP, procs, RAM, commit, GPUs, budgets, autoboot, startup default) | `.\strata-console.ps1 -Action status` |
| Start the startup default (from down) | `.\strata-console.ps1 -Action startdefault` |
| Start or switch a role | `.\strata-console.ps1 -Action start -Role <qwen4-balanced|qwen4-ultra|dsv41>` |
| Stop | `.\strata-console.ps1 -Action stop` |
| Restart a role | `.\strata-console.ps1 -Action restart -Role <key>` |
| Register autoboot (SYSTEM) | `pwsh -File register-strata-autoboot.ps1 -Apply -Elevate` |
| Register autoboot (per-login, no UAC) | `pwsh -File register-strata-autoboot.ps1 -User -Apply` |

The console is the launcher: `strata-console.ps1` calls `strata launch` (which
starts `serve\server.py` — the HTTP host that spawns `strata.exe --serve` with
the config's model args). A cold start takes ~35 s. Stop asks `strata launch
--stop` to end the host first, then the engine, then verifies `/health` is down.

### RAM threshold (why the preflight is 50 GB)

The engine commits **~53 GB** on this **63.65 GB** box. An earlier 45 GB gate
admitted loads that then thrashed: the verify step stalled with `21 MiB RAM
available` and 17M page faults, and Strata's own watchdog dumped stacks and
restarted the engine — **38 `strata-stall-*.dmp` files from 2026-10-07 onward**.
`preflight-ram.ps1` now requires **50 GB Available**, leaving ~11 GB for Windows
and the desktop, so the load succeeds. If it fails, reclaim RAM (quit Docker
Desktop, `wsl --shutdown`) and retry. Use the console only when the preflight
passes; when the engine is already running, available RAM reads ~12 GB and the
preflight correctly refuses a second load.

## Autostart (boot-time, silent)

The console is manual. To start Strata unattended on every reboot, pick one of
two registration modes:

| Mode | Command | Trigger | Principal | Elevation |
|---|---|---|---|---|
| SYSTEM (boot, pre-login) | `register-strata-autoboot.ps1 -Apply -Elevate` | At startup | SYSTEM / Highest | **required** (UAC) |
| User (per-login) | `register-strata-autoboot.ps1 -User -Apply` | At log on | you / Interactive | **none** |

Register **exactly one active task**. Both modes use the task name **Strata
Server (autoboot)** with a hidden `pwsh.exe -WindowStyle Hidden -File
start-strata-autoboot.ps1` action. Running PowerShell directly preserves the
wrapper exit code in Task Scheduler; `conhost.exe --headless` incorrectly
reported success for a failed child on this machine. The wrapper runs
`preflight-ram.ps1` (abort if under 50 GB Available), then the console's
`-Action startdefault` (stops the other model, starts the startup-default role,
waits for `/health`), and logs the verdict to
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

