# REA Re-evaluation — rocm-dual-gpu-kit bundle (2026-10-13)

> Companion to `FINDINGS.md` (2026-09-17) and `STRATA-RESEARCH.md` (2026-10-07).
> REA session initialized this pass: evidence ledger empty (0 retained records);
> registered toolset is bundle/comparison/verification only — no `open_binary`
> or JavaScript-analysis providers advertised. Per the REA skill, complete
> source-repo analysis runs on repository tools; REA is reserved for the
> shipped-binary claims listed in §2, which need a provider registration to
> produce binary-level Evidence.

## 1. Verdict

The kit's **core method is sound and verified** (Option 2: iGPU = TheRock
venv, dGPU = HIP SDK; non-peers proven with host-staging fallback; NPU via
Lemonade). The problem is **drift**: the published docs still assert numbers
the kit's own `scan/FINDINGS.md` disproved, the benchmark harness points at a
dead port, and the strongest measured result of the whole campaign (Strata
7.5x decode) lives outside the kit as scratch.

Priority order: **fix docs (P0) → productize ops learnings (P1) → resolve
scan/ identity (P2) → add tests (P3).**

## 2. Claims that are REA-verifiable (binary-dependent, currently observation-only)

These are claims about shipped binaries, not source. They were established by
runtime observation/string scans; REA can upgrade them to binary-level Evidence
once an analysis provider is registered:

| Claim | Current evidence | REA route when available |
|---|---|---|
| Ollama scheduler picks ONE device per model | log line `llama_prepare_model_devices` | `open_binary` on `ollama.exe` / `libllama-server-impl.dll`, function analysis |
| `hipMemcpyPeer` transparently falls back to host staging on non-peers | `peer_vram_test.cpp` run PASS | already execution-proven; REA adds runtime-code confirmation |
| Vulkan enumerates both GPUs independent of `HIP_VISIBLE_DEVICES` | A/B run | binary analysis of Ollama's ggml-vulkan device selection |
| `LLAMA_ARG_*` passthrough present in `ollama.exe` | string scan (`scan_bins.py`) | `binary_overview` string search — proper, not grep |
| `llama-server.exe` is a ~20 KB stub, impl in `libllama-server-impl.dll` | file size | PE layout inspection (`inspect_binary_layout`-class tool) |

No REA call was needed or run for the source analysis itself.

## 3. P0 — Documentation drift (docs contradict own measurements)

| Kit claim (location) | Measured reality (FINDINGS.md §8 + memory) |
|---|---|
| "88 GB / 87.9 GB iGPU", "Total VRAM: 111.9 GB" — README.md L27/52/64/77, OVERVIEW.md L25/52/62, OVERVIEW.zh-CN.md, TECHNICAL.md L216, `configure-ollama-dual-gpu.ps1` L115, `start-dual-gpu-ollama.ps1` L89, `start-split-model.ps1` L101-103 | iGPU is **UMA, no dedicated VRAM**; driver `qwMemorySize` = 64.00 GiB (= system RAM); NOT additive; real ceiling 87.63 GiB |
| "Ollama 0.30.11" — README L80, OVERVIEW L64 | 0.34.1 measured; Phase 0 ran 0.40.0 |
| `SKILL.md` metadata `version: "1.2.0"` | kit.json is 1.4.0 |
| `configure-ollama-dual-gpu.ps1` output "GPU 0 (iGPU) 87.9 GB" + large-model-on-iGPU pairing | Ollama chose the **dGPU** for the 125B model; iGPU never a candidate; and `OLLAMA_VULKAN=true` enumerates both GPUs regardless of `HIP_VISIBLE_DEVICES` — the script never addresses this gotcha |

Fix: restate the iGPU as "up to 64 GiB shared system memory (UMA aperture, not
additive with dGPU VRAM)", correct the pairing guidance, bump SKILL.md to the
kit version, and add a "docs vs measured" note pointing at `scan/FINDINGS.md`.
Per AGENTS.md, the 8 core `.ps1` files carry copyright headers — copy to new
names or edit only the Write-Host strings with approval.

## 4. P0 — Harness drift

- `bench-strata.ps1` and `quality-compare.ps1` default to **port 8080**; the
  live Strata server is **8095** (WSL/Docker port-proxy owns 8080). Update
  defaults.
- `bench-strata.ps1` header usage `-CtxList 4096,8192,16384` fails under
  `powershell -File` (string[] binds as one string). Document the `-Command
  "& script.ps1 -CtxList @('4096','8192','16384')"` form or split the param.
- Engine-log parsing is the only trustworthy rate source (localhost SSE
  trickle reads ~3 t/s client-side) — already handled, keep as-is.

## 5. P1 — Productize operational learnings into the kit

These live only in `C:\Strata\repo` / memory and are the kit's most valuable
operational output. Promote as kit entry points (v1.5.0):

1. **RAM preflight** (`preflight-strata-smoke.ps1`): engine commits ~54 GB;
   require 50 GB *Available* (not Free); stop Docker Desktop + `wsl --shutdown`
   before load.
2. **Pagefile guard** (FINDINGS §9 recommends a cap but no script exists):
   one load grew pagefile 14.6 GB -> 192 GB permanently. A `cap-pagefile.ps1`
   entry point closes the loop.
3. **Autostart/restart** (`start-strata.ps1`): Strata has no autostart; a
   reboot silently kills the server tree. Idempotent launcher belongs in the kit.
4. **Warm-up retry loop**: first request after load can stall 60 s (issue #29);
   `/health loaded:true` can be stale — always warm with 1 retried request.
5. **Config hygiene**: `--mtp-q4 all` crashes engine 0.1.40.2 (silent
   0xC0000409); `--vram-reserve-mib 1212` prevents hipBLASLt 719 errors;
   exactly one server tree. Encode as a documented safe flag set.

## 6. P2 — Resolve the scan/ identity crisis

`scan/FINDINGS.md` says "NOT part of the kit", yet `kit.json` entry points
reference `scan/bench-strata.ps1`, `scan/bench-ollama.ps1`,
`scan/quality-compare.ps1`. Pick one: promote the durable harness + findings to
a first-class `bench/` section (own entry points, own README), or remove them
from `kit.json`. Half-in/half-out is the worst state.

## 7. Optimization opportunities (measured, not speculative)

- **Strata as an optional serving-engine section**: the campaign's biggest win
  (IQ2_XS: decode 78-93 t/s vs Ollama q4_K_M 10.27 = 7.5x; prefill ~35x;
  TTFT ~25x) is currently scratch-only. A short kit section with the verified
  config (port 8095, MTP flags minus `--mtp-q4`, vram-reserve, RAM preflight)
  is the highest-value addition for v1.5.0.
- **hipBLASLt calibration tables for gfx1100** (+32-82% prefill, ship in the
  Strata repo) — worth a pointer in the kit; `STRATA_HIPBLASLT_VERBOSE=1`
  must show `fallbacks=0`.
- **Decode is compute-bound** on this box (expert cache 93-99% hit, PCIe
  misses 0.0%): no config lever remains; `STRATA_PF_FUSED=1` measured -12%
  prefill on gfx1100 despite docs' +12% claim — record as a negative result.
- **iGPU split (Phase 4)** requires Linux Strata `--gpus` (Windows = one card
  per model). Document as future work, not current capability.
- **Copilot/BYOK integration** (24/24 smoke pass, reasoning-effort gotcha) is
  a consumer-facing win worth a short README subsection.

## 8. P3 — Testing gap

No automated tests exist for the 14 PowerShell entry points. Minimum viable:
Pester tests for `detect-hardware.ps1` (read-only detection against fixtures)
and `validate.ps1` (mocked rocm-sdk/hipInfo), plus a CI lint (` PSScriptAnalyzer
`) over all scripts. Current coverage is 0% against the 80% standard.

## 9. Suggested v1.5.0 changelog skeleton

1. Docs corrected to measured reality (UMA/64 GiB, non-additive, Ollama 0.40.x).
2. Harness port defaults 8080 -> 8095; `-CtxList` usage fix.
3. New entry points: `cap-pagefile.ps1`, `preflight-ram.ps1`, `start-strata.ps1`.
4. `scan/` promoted to `bench/` (or de-listed from kit.json).
5. Strata serving section + negative results table (PF_FUSED, --mtp-q4).
6. Pester + PSScriptAnalyzer baseline.

## 10. 2026-12-23 system-safety re-evaluation

Autoboot was rolled back. A real restart on 2026-12-23 showed two scheduled
tasks (`Strata Server (autoboot)` at startup and `Strata AtLogOn` at logon)
entering the same wrapper within seconds. Both passed the preflight and their
logs contain overlapping engine starts. Windows recorded an unexpected restart
(`Kernel-Power/41`) during the incident. A later boot showed Strata could no
longer obtain a ROCm device, while Wi-Fi and Bluetooth recovered normally.

The original idempotency claim had a check-then-start race: each wrapper could
observe `/health` down before the first server became reachable. The
`conhost.exe --headless` task action also returned 0 when its PowerShell child
returned 7, masking wrapper failures in Task Scheduler. The hardened wrapper
now runs PowerShell directly and holds an exclusive file lock from preflight
through warm-up. Keep exactly one autoboot task enabled; the safe default for
this host remains manual start.

WSL2 was not removed. Both Ubuntu `ext4.vhdx` files and their registry
registrations remained intact. The failure was at the Windows service/package
layer: `WSLService` was disabled and referenced
`C:\Program Files\WSL\wslservice.exe`, which was absent after a Store package
upgrade and restart. Recovery must therefore repair/reinstall the WSL platform
without unregistering or deleting either distribution.

The iGPU TheRock venv had drifted to CPU-only PyTorch and no longer contained
the `rocm_sdk` module. The pinned 7.13.0 wheel sequence was added to the
existing venv without deleting it. `python -m rocm_sdk version` reports
7.13.0, `targets` reports `gfx1151`, the 26/26 ROCm tests pass, and the full
kit validator also passes its RX 7900 XTX HIP compile/run smoke test.

## 11. 2026-12-23 HIP 7.2 and Ollama separation validation

The current system HIP SDK default was upgraded from 7.1 to 7.2 without
removing 7.1. Detection selected
`C:\Program Files\AMD\ROCm\7.2`, and `7.2.60201-38d754472` compiled and ran the
`gfx1100` dual-GPU validation on the RX 7900 XTX. The iGPU remained on the
latest stable TheRock `7.13.0` / `gfx1151` package set with 26/26 tests passing.
The explicit HIP 7.1 rollback compiled and ran the same kernel.

HIP 7.2 peer-copy and host-staging validation both passed. Nested dGPU
activation was hardened with a LIFO environment snapshot stack, so
`HIP_PATH`, `ROCM_PATH`, `HIP_VISIBLE_DEVICES`, and `PATH` return to the exact
caller state. The peer smoke test now uses `hipHostMalloc` only and no longer
emits the HIP 7.2 `hipMallocHost` deprecation warning.

Ollama 0.40.25 on endpoint 11434 remains healthy and intentionally separate.
Its successful GPU request used `ggml-hip.dll`, hipBLAS, hipBLASLt, and
rocBLAS from `lib\ollama\rocm_v7_1`; `amdhip64_7.dll` came from the
AMD driver in `C:\Windows\System32`. Zero measured compute modules came from
`C:\Program Files\AMD\ROCm\7.2`. The system HIP 7.2 upgrade is therefore a
developer-toolchain upgrade, not an Ollama backend or optimization upgrade.
The four Ollama-bundled compute DLLs were then checked with
`Get-AuthenticodeSignature`: `ggml-hip.dll`, `libhipblas.dll`,
`libhipblaslt.dll`, and `rocblas.dll` each returned `Status=Valid` with signer
`CN=Ollama Inc.` and certificate thumbprint
`716CD3BC8C02361431A18F56F98C72DE88066103`.
Ollama remains on that Authenticode-validated ROCm 7.1 bundle until Ollama
ships a different backend.

## 12. 2026-12-24 strict alternating HIP / PowerShell release gate

The finalized harness first regenerated a complete PowerShell 7.6.11 baseline
against two isolated Ollama controls on ports 11436 and 11437. It retained the
production endpoint on 11434, discarded one warm-up per arm, and measured
seven paired requests per arm in order-balanced A/B sequence. The model was
`glm-ocr:q8_0` with context 2048 and prediction limit 128.

| Arm | Median tok/s | Mean tok/s | Min tok/s | Max tok/s |
|---|---:|---:|---:|---:|
| HIP 7.1 control | 350.38 | 351.75 | 347.52 | 358.36 |
| HIP 7.2 control | 347.74 | 348.09 | 341.16 | 354.76 |

HIP 7.2 / HIP 7.1 was **0.9925**, a **-0.75%** delta, so the baseline passed the
95% no-regression floor. Every warm-up and measured request produced passing
runner evidence: each control reported the requested model and
`size_vram=1,237,665,709`. Both controls loaded `ggml-hip.dll`,
`libhipblas.dll`, `libhipblaslt.dll`, and `rocblas.dll` from
`C:\Users\cubecloud-io\AppData\Local\Programs\Ollama\lib\ollama\rocm_v7_1\`.
The HIP driver runtime was
`C:\WINDOWS\SYSTEM32\amdhip64_7.dll`. This confirms the system HIP selection
did not retarget Ollama; the bundled `rocm_v7_1` compute modules remained in
use for both arms.

The production 11434 endpoint remained Ollama 0.40.25, answered after isolated
control cleanup, and reported no test model loaded. The final-schema baseline
artifact is preserved at:

`C:\therock\rocm-dual-gpu-kit\bench\results\powershell-7611-hip-release-baseline\results.json`

The corrected harness then ran under an official PowerShell 7.7.1 x64 ZIP copy
whose SHA-256 matched the release and whose `pwsh.exe` Authenticode signature
was valid from Microsoft Corporation. The system-wide Program Files swap
remained pending because its elevation prompt was canceled; the benchmark used
the verified user-scope copy only.

| Arm | PowerShell 7.7.1 median tok/s | Mean tok/s | Min tok/s | Max tok/s |
|---|---:|---:|---:|---:|
| HIP 7.1 control | 335.50 | 335.90 | 325.59 | 348.01 |
| HIP 7.2 control | 336.13 | 337.63 | 330.96 | 343.42 |

Under the strict PowerShell 7.7.1 release gate, HIP 7.2 / HIP 7.1 was
**1.0019**, a **+0.19%** delta. Compared with the regenerated PowerShell
7.6.11 HIP 7.2 median of 347.74 tok/s, the 7.7.1 HIP 7.2 median of 336.13
tok/s was **0.9666**, a **-3.34%** delta. Both pass the 95% no-regression
floor. All 16 module/model/VRAM checks passed, production 11434 remained
healthy and unloaded, and isolated ports were cleaned after the run.

The candidate artifact is preserved at:

`C:\therock\rocm-dual-gpu-kit\bench\results\powershell-771-hip-release-gate\results.json`

## 13. 2026-12-24 Qwen4 35B device / context regression

The 56.4B `qwen4:35b-a3b` Q4_K_M model exposed a separate regression from
the small-model HIP check. At the desktop Ollama server's 262144-token
default, the runner reported 34.07 GiB total and only 18.37 GiB on VRAM.
That left 15.71 GiB (46.1%) off GPU, saturated about 16 host CPU threads
during decode, and measured 42.57 tok/s for the controlled short prompt.

The dGPU is the RX 7900 XTX (23.98 GiB); the 8060S iGPU is the APU's
integrated GPU backed by shared system RAM, not a third independent compute
device. `hipInfo` reports the two HIP devices as non-peers, and Ollama started
Qwen with `--split-mode none`. It therefore did not combine their capacity for
one Qwen runner.

Reducing only context changed the placement:

| Context | Loaded size | On VRAM | Off-GPU | Measured median |
|---:|---:|---:|---:|---:|
| 262144 | 34.07 GiB | 18.37 GiB | 46.1% | 42.57 tok/s |
| 65536 | 34.47 GiB | 21.18 GiB | 38.6% | 61.57 tok/s |
| 32768 | 20.84 GiB | 20.84 GiB | 0.0% | 99.16 tok/s |

The final 32768-token model-local configuration used
`bench/qwen4-32k.Modelfile`. It creates `qwen4:35b-a3b-32k` without copying
the weights and leaves the original 262144-token tag available for rollback.

HIP 7.1 versus 7.2 was then tested on Qwen4 itself at 32768 tokens, one
control at a time:

| Control | Median tok/s |
|---|---:|
| HIP 7.1 environment | 70.00 |
| HIP 7.2 environment | 71.10 |

HIP 7.2 / HIP 7.1 was **1.0156** (+1.56%), passing the 95% floor. Both
runners loaded `ggml-hip.dll`, `libhipblas.dll`, `libhipblaslt.dll`, and
`rocblas.dll` from Ollama's own `lib\ollama\rocm_v7_1`; neither loaded
compute modules from the system HIP 7.1 or 7.2 SDK. System HIP 7.2 therefore
did not cause or repair the Qwen slowdown.

The exact 26 tok/s observation was not reproduced with the short controlled
prompt, but it is consistent with the same off-GPU placement under a longer
conversation, model contention, or thermal/load variation. The measured
root cause is context-driven GPU eviction, not Ollama incompatibility with
HIP 7.2.

The final evidence is preserved at:

`C:\therock\rocm-dual-gpu-kit\bench\results\qwen4-35b-a3b-regression\results.json`
