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
| RAM preflight | `preflight-ram.ps1` — require **45 GB OS-reported Available** before load (engine commits ~54 GB; Docker Desktop / `wsl --shutdown` are the big reclaim) |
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
GPU context there, switch the trigger to an **At logon** task and enable autologon
(`start-strata-autoboot.ps1` itself is unchanged; only the trigger differs).
Verify a boot-start without rebooting:

    Stop-ScheduledTask -TaskName 'Strata Server (autoboot)'
    Start-ScheduledTask -TaskName 'Strata Server (autoboot)'
    Invoke-RestMethod http://127.0.0.1:8095/health   # loaded:true

Remove it with `pwsh -File unregister-strata-autoboot.ps1 -Apply -Elevate`.

**Status (2026-10-13):** scripts and tests are in place and green (full suite
55 tests). Verified in the authoring session: register/unregister dry-run
(no mutation), the wrapper's preflight-abort chain (exit 1 with a logged
verdict), and the exact task action string. **Not yet verified:** the elevated
registration and the SYSTEM session-0 GPU context — registration needs a UAC
consent click, which was unavailable. To finish: run
`pwsh -File register-strata-autoboot.ps1 -Apply -Elevate` and accept the prompt,
then confirm `http://127.0.0.1:8095/health` returns `loaded:true` after a boot
(or via the Stop/Start-ScheduledTask rehearsal above).