# TheRock and HIP current-version upgrade

> Status: approved by the requested latest-stable scope. The user was unavailable
> for an additional design question, so the recommended safe default was selected:
> TheRock remains at 7.13.0; HIP 7.2 becomes the active default while HIP 7.1
> remains installed as rollback.

## Goal

Bring the dual-GPU kit's active defaults and documentation in line with the
latest stable AMD packages available for this Windows/Strix Halo/RDNA 3 host:

- iGPU: TheRock `7.13.0`, target `gfx1151`
- dGPU: HIP SDK `7.2.0`, target `gfx1100`
- Preserve HIP 7.1 side-by-side as a no-download rollback path.

## Evidence

1. The official `gfx1151` wheel index reports `7.13.0` as the latest stable
   version for `rocm`, `rocm-sdk-core`, `rocm-sdk-devel`, and
   `rocm-sdk-libraries-gfx1151`. The installed iGPU venv is already at
   `7.13.0`, targets `gfx1151`, and passes the 26/26 TheRock tests.
2. AMD's HIP SDK for Windows documentation identifies `7.2.0` as the current
   Windows release. Its support table lists RX 7900 XTX / `gfx1100` as
   supported.
3. Both `C:\Program Files\AMD\ROCm\7.1` and
   `C:\Program Files\AMD\ROCm\7.2` exist. With `HIP_PATH` isolated, their real
   versions are `7.1.51803-d3a86bd04` and `7.2.60201-38d754472`.
4. HIP 7.2 successfully enumerates the RX 7900 XTX and compiled and ran the
   kit's `gfx1100` vector-add smoke test with exit 0.
5. The kit currently selects 7.1 first in four runtime surfaces, so an installed
   7.2 SDK can exist without becoming the active default.
6. Ollama 0.40.25 is not built against whichever system HIP SDK `HIP_PATH`
   names. Its Windows package contains a signed `rocm_v7_1` backend with
   `ggml-hip.dll`, hipBLAS, rocBLAS, and an Ollama-signed `amdhip64_7.dll`
   10.0.3665.0. The endpoint on 11434 completed real GPU inference while its
   parent process had `HIP_PATH=C:\Program Files\AMD\ROCm\7.2`; the runner
   still loaded compute libraries from Ollama's `rocm_v7_1` directory and
   `amdhip64_7.dll` from the AMD driver in `System32`.
7. A controlled sequential comparison found both 7.1-parent and 7.2-parent
   Ollama launches valid for inference, with identical runner arguments and
   module paths. The observed throughput variance followed run order/device
   scheduling rather than a change of the Ollama backend. This is evidence
   that changing the kit's system HIP default must not be presented as an
   Ollama HIP optimization upgrade.

## Approaches considered

### A — Reinstall everything and remove old versions

Uninstall/reinstall TheRock and HIP SDK, then remove HIP 7.1.

- Pro: one version tree remains.
- Con: TheRock is already current, so this destroys a validated venv for no
  benefit; HIP installer interaction creates avoidable downtime and removes the
  rollback path.
- Verdict: rejected.

### B — Latest-first selection with side-by-side rollback (selected)

Discover the highest installed HIP 7.x SDK, activate it by default, and retain
7.1 as a fallback or explicit override. Keep the validated TheRock 7.13.0 venv.

- Pro: uses the installed current SDK, preserves rollback, avoids redundant
  multi-gigabyte downloads, and naturally supports a future 7.3 install.
- Con: version selection needs tests and all duplicated lookup surfaces must be
  updated consistently.
- Verdict: selected.

### C — Document latest versions only

Change metadata and prose without changing the active scripts.

- Pro: smallest diff.
- Con: the machine would still run HIP 7.1 despite reporting HIP 7.2, which is
  false and recreates the current drift.
- Verdict: rejected.

## Design

### Version resolution

Each script that can be copied or run independently keeps a small local
resolver. It does not depend on a new shared script, so
`activate-dgpu.ps1` remains standalone.

The resolver must:

1. Accept an explicit preferred HIP root when the caller provides one.
2. Otherwise inspect `C:\Program Files\AMD\ROCm` for versioned directories.
3. Sort valid roots by their parsed version, descending.
4. Require `bin\hipconfig.exe`; accept `bin\hipInfo.exe` for diagnostic paths.
5. Fall back to the unversioned ROCm root only after versioned roots fail.
6. Never infer a version from the current `HIP_PATH`; the active environment
   must not influence discovery.

### Runtime surfaces

- `detect-hardware.ps1`: report and persist the highest installed HIP SDK;
  invoke its exact `hipconfig.exe` while setting `HIP_PATH` and `ROCM_PATH` to
  the selected root for the call.
- `activate-dgpu.ps1`: activate HIP 7.2 by default, expose an explicit
  `-HipSdkRoot` override for controlled 7.1 rollback, and preserve the existing
  environment snapshot/deactivation contract.
- `diagnose-connection.ps1`: use the same latest-first policy so its runtime
  verdict describes the SDK activation will select.
- `dgpu-build-template.ps1`: accept the same optional HIP root override, compile
  with `"$env:HIP_PATH\bin\clang.exe"` after activation, and remove the
  hard-coded 7.1 compiler path.
- `install-igpu-venv.ps1`: expose the already-current TheRock release as a
  parameter with a `7.13.0` default. Do not reinstall or remove the working
  venv during this upgrade.

### Machine state

- Keep both HIP installations.
- Leave the user environment active at HIP 7.2 for SDK/toolchain consumers.
- Do not alter, copy, or replace Ollama's
  `lib\ollama\rocm_v7_1` runtime. Ollama remains on its vendor-bundled 7.1
  compute stack until Ollama itself ships another backend. The system HIP
  default is not an Ollama backend selection mechanism.
- Do not alter Strata's bundled `amdhip64_7.dll`; Strata loads its own engine
  runtime from `C:\Strata\repo\engine\rocm\bin` and is outside this package
  upgrade.
- Do not touch the AMD display driver, WSL2, pagefile, or Strata autoboot state.

### Metadata and documentation

Update `kit.json`, `SKILL.md`, `AGENTS.md`, English front-page/technical
documentation, and localized current references that describe the active HIP
SDK. Historical benchmark records remain unchanged when they intentionally
document a test performed with 7.1.

The current verified combination becomes:

- HIP SDK 7.2.0 (`7.2.60201-38d754472`)
- TheRock 7.13.0 / `gfx1151`

### Testing

Hardware-free Pester coverage will verify:

- versioned SDK roots are ordered newest-first;
- invalid preferred roots are rejected;
- activation selects 7.2 when 7.1 and 7.2 both exist;
- explicit 7.1 selection remains available;
- compile tooling follows `$env:HIP_PATH` rather than a hard-coded 7.1 path;
- current documentation and `kit.json` agree on HIP 7.2 and TheRock 7.13.

Live verification will require:

1. `detect-hardware.ps1` reports `C:\Program Files\AMD\ROCm\7.2`;
2. iGPU `rocm_sdk version` reports `7.13.0`, target `gfx1151`, 26/26 tests;
3. activation reports HIP 7.2;
4. `hipInfo` enumerates both GPUs;
5. the `gfx1100` vector-add compile/run passes on the RX 7900 XTX;
6. connection diagnostics report all transport/driver/runtime layers OK;
7. Ollama endpoint 11434 completes a non-streaming GPU request after the
   upgrade, and its runner still loads `ggml-hip.dll` / hipBLAS / rocBLAS from
   `lib\ollama\rocm_v7_1`, not from the system HIP SDK;
8. the complete Pester suite and PSScriptAnalyzer pass with no errors.

## Rollback

No uninstall is part of the change. Rollback is operational:

1. Activate with `-HipSdkRoot 'C:\Program Files\AMD\ROCm\7.1'`.
2. Run `deactivate-dgpu.ps1` when leaving the session.
3. Rerun the same vector-add and diagnostic gates.

If a future HIP 7.2 regression is found, the resolver scripts can be restored
from Git while the 7.1 installation remains untouched.

## Out of scope

- Installing another GPU driver
- Updating Strata's bundled HIP runtime
- Updating, replacing, or claiming performance optimization of Ollama's
  bundled `rocm_v7_1` backend
- Updating or replacing model weights
- Rebuilding TheRock 7.13 solely to produce the same version
- Removing HIP 7.1 before HIP 7.2 has passed all live checks
