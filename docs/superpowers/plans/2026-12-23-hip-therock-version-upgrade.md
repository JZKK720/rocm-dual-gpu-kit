# HIP 7.2 and TheRock 7.13 Upgrade Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use subagent-driven-development
> (recommended) or executing-plans to implement this plan task-by-task. Steps
> use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make HIP SDK 7.2 the verified active dGPU default while keeping TheRock
7.13 current, preserving HIP 7.1 as rollback, and removing all active 7.1 path
assumptions from the kit.

**Architecture:** Keep the current iGPU-venv/dGPU-system-SDK split. Add a small
standalone HIP root resolver to each independently distributable runtime script,
prefer the highest installed version by default, allow an explicit rollback root,
and make compilation follow the activated `HIP_PATH`.

**Tech Stack:** PowerShell 7, Pester 5, PSScriptAnalyzer, AMD HIP SDK 7.2.0,
TheRock 7.13.0, Windows 11, Python 3.12.

## Global Constraints

- TheRock stable version remains exactly `7.13.0`.
- HIP SDK stable default is exactly `7.2.0`
  (`7.2.60201-38d754472` on this host).
- `HIP 7.1` remains installed and selectable for rollback.
- `activate-dgpu.ps1` must remain standalone and must not require a new shared
  helper file.
- TheRock and HIP selection must not be inferred from a shadowing
  `HIP_PATH` environment variable.
- No GPU driver, Strata runtime, WSL2, pagefile, or model-weight changes.
- No changes to Ollama binaries, `lib\ollama\rocm_v7_1`, its configuration
  script, or model placement.
- Never claim HIP 7.2 optimizes Ollama inference; the endpoint uses Ollama's
  vendor-bundled ROCm 7.1 backend.
- Existing historical benchmark files that intentionally record HIP 7.1
  evidence remain historical and are not rewritten.
- Commit messages must end with
  `Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>`.

---

### Task 1: Latest-first HIP resolution and activation override

**Files:**
- Modify: `activate-dgpu.ps1`
- Create: `tests/HipVersionSelection.tests.ps1`

**Interfaces:**
- Consumes: optional caller-provided `-HipSdkRoot`; optional test-provided
  `-InstallRoot`.
- Produces: `Resolve-HipSdkRoot` returning an absolute SDK directory with
  `bin\hipconfig.exe`; `activate-dgpu.ps1` activating that directory.

- [ ] **Step 1: Create the resolver tests**

Create `tests/HipVersionSelection.tests.ps1` with a local helper that extracts
`Resolve-HipSdkRoot` from `activate-dgpu.ps1`:

```powershell
BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $ActivatePath = Join-Path $RepoRoot 'activate-dgpu.ps1'

    function Invoke-Resolver {
        param(
            [string]$PreferredRoot = '',
            [Parameter(Mandatory)][string]$InstallRoot
        )
        $text = Get-Content $ActivatePath -Raw
        $m = [regex]::Match($text, '(?s)function\s+Resolve-HipSdkRoot\s*\{')
        $m.Success | Should -BeTrue
        $depth = 0
        for ($i = $m.Index + $m.Length - 1; $i -lt $text.Length; $i++) {
            if ($text[$i] -eq '{') { $depth++ }
            elseif ($text[$i] -eq '}') {
                $depth--
                if ($depth -eq 0) { break }
            }
        }
        $fnText = $text.Substring($m.Index, $i - $m.Index + 1)
        . ([scriptblock]::Create($fnText))
        return Resolve-HipSdkRoot `
            -PreferredRoot $PreferredRoot `
            -InstallRoot $InstallRoot
    }
}

Describe 'Resolve-HipSdkRoot' {
    It 'selects the highest installed HIP version' {
        $installRoot = Join-Path $TestDrive 'ROCm'
        foreach ($v in @('7.1', '7.2', '10.0')) {
            New-Item (Join-Path $installRoot "$v\bin") -ItemType Directory -Force |
                Out-Null
            Set-Content (Join-Path $installRoot "$v\bin\hipconfig.exe") ''
        }
        Invoke-Resolver -InstallRoot $installRoot |
            Should -Be (Join-Path $installRoot '10.0')
    }

    It 'accepts an explicit valid rollback root' {
        $installRoot = Join-Path $TestDrive 'ROCm'
        $fallback = Join-Path $installRoot '7.1'
        New-Item (Join-Path $fallback 'bin') -ItemType Directory -Force | Out-Null
        Set-Content (Join-Path $fallback 'bin\hipconfig.exe') ''
        Invoke-Resolver -PreferredRoot $fallback -InstallRoot $installRoot |
            Should -Be $fallback
    }

    It 'rejects an invalid preferred root instead of silently using PATH' {
        $installRoot = Join-Path $TestDrive 'ROCm'
        New-Item $installRoot -ItemType Directory -Force | Out-Null
        { Invoke-Resolver -PreferredRoot (Join-Path $installRoot 'missing') `
            -InstallRoot $installRoot } | Should -Throw
    }
}
```

- [ ] **Step 2: Run the new tests and verify they fail**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\HipVersionSelection.tests.ps1' -Output Detailed"
```

Expected: FAIL because `Resolve-HipSdkRoot` is not defined.

- [ ] **Step 3: Add latest-first standalone resolution to activation**

At the top of `activate-dgpu.ps1`, declare the optional override:

```powershell
param(
    [string]$HipSdkRoot
)
```

Replace the hard-coded candidate loop with:

```powershell
function Resolve-HipSdkRoot {
    param(
        [string]$PreferredRoot,
        [string]$InstallRoot = 'C:\Program Files\AMD\ROCm',
        [string]$Executable = 'bin\hipconfig.exe'
    )

    if ($PreferredRoot) {
        $resolved = [IO.Path]::GetFullPath($PreferredRoot.TrimEnd('\'))
        if (-not (Test-Path (Join-Path $resolved $Executable))) {
            throw "HIP SDK override is invalid: $resolved"
        }
        return $resolved
    }

    $roots = @()
    if (Test-Path $InstallRoot) {
        $roots = Get-ChildItem $InstallRoot -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d+(\.\d+)*$' } |
            ForEach-Object {
                [pscustomobject]@{
                    Path = $_.FullName
                    Version = [version]$_.Name
                }
            } |
            Sort-Object Version -Descending |
            Select-Object -ExpandProperty Path
    }

    foreach ($root in @($roots) + @($InstallRoot)) {
        if ($root -and (Test-Path (Join-Path $root $Executable))) {
            return $root
        }
    }
    throw "HIP SDK not found. Install HIP SDK 7.2.0 or pass -HipSdkRoot."
}

$hipSdk = Resolve-HipSdkRoot -PreferredRoot $HipSdkRoot
```

- [ ] **Step 4: Verify the resolver tests pass**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\HipVersionSelection.tests.ps1' -Output Detailed"
```

Expected: 3 tests passed.

- [ ] **Step 5: Commit**

```powershell
git add -- activate-dgpu.ps1 tests/HipVersionSelection.tests.ps1
git commit -m "feat: prefer latest HIP SDK during activation" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```

### Task 2: Wire detection, diagnostics, and compilation to the selected HIP SDK

**Files:**
- Modify: `detect-hardware.ps1`
- Modify: `diagnose-connection.ps1`
- Modify: `dgpu-build-template.ps1`
- Modify: `tests/HipVersionSelection.tests.ps1`

**Interfaces:**
- Consumes: Task 1's `Resolve-HipSdkRoot` behavior and the existing
  `DGPU_ENV_SNAPSHOT`.
- Produces: `DETECT_HIP_SDK=C:\Program Files\AMD\ROCm\7.2`, diagnostic runtime
  evidence from HIP 7.2, and compilation through the activated `$env:HIP_PATH`.

- [ ] **Step 1: Add failing wiring assertions**

Append:

```powershell
It 'runtime scripts contain no first-choice HIP 7.1 path' {
    foreach ($name in @(
        'detect-hardware.ps1',
        'diagnose-connection.ps1',
        'activate-dgpu.ps1'
    )) {
        $text = Get-Content (Join-Path $RepoRoot $name) -Raw
        $text | Should -Match 'Resolve-HipSdkRoot'
        $legacyFirstChoice = 'foreach ($c in @(''C:\Program Files\AMD\ROCm\7.1'''
        $text | Should -Not -Match ([regex]::Escape($legacyFirstChoice))
    }
}

It 'dGPU compilation uses the activated HIP_PATH compiler' {
    $text = Get-Content (Join-Path $RepoRoot 'dgpu-build-template.ps1') -Raw
    $expected = 'Join-Path $env:HIP_PATH ''bin\clang.exe'''
    $text | Should -Match ([regex]::Escape($expected))
    $text | Should -Not -Match 'C:\\Program Files\\AMD\\ROCm\\7\.1\\bin\\clang\.exe'
}
```

- [ ] **Step 2: Verify the wiring assertions fail**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\HipVersionSelection.tests.ps1' -Output Detailed"
```

Expected: FAIL on hard-coded HIP 7.1 lookup and compiler paths.

- [ ] **Step 3: Add the standalone resolver to detection and diagnostics**

Use the same resolver body from Task 1 in each script. For detection:

```powershell
$hipSdk = Resolve-HipSdkRoot
$hipConfig = Join-Path $hipSdk 'bin\hipconfig.exe'
$previousHipPath = $env:HIP_PATH
$previousRocmPath = $env:ROCM_PATH
try {
    $env:HIP_PATH = $hipSdk
    $env:ROCM_PATH = $hipSdk
    $hipVer = (& $hipConfig --version 2>&1 | Out-String).Trim()
} finally {
    $env:HIP_PATH = $previousHipPath
    $env:ROCM_PATH = $previousRocmPath
}
```

For `diagnose-connection.ps1`, resolve
`bin\hipInfo.exe` with the same newest-first policy.

- [ ] **Step 4: Remove the compiler hard-code**

Add the same optional `-HipSdkRoot` parameter and pass it through:

```powershell
param(
    [string]$HipSdkRoot
)

. "$PSScriptRoot\activate-dgpu.ps1" -HipSdkRoot $HipSdkRoot
```

Then replace the compiler selection in `dgpu-build-template.ps1`:

```powershell
$clang = Join-Path $env:HIP_PATH 'bin\clang.exe'
if (-not (Test-Path $clang)) {
    throw "Activated HIP SDK has no clang.exe at $clang"
}
```

- [ ] **Step 5: Verify unit tests and script analysis**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\HipVersionSelection.tests.ps1' -Output Detailed"
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\PesterBaseline.tests.ps1' -Output Detailed"
```

Expected: all resolver/wiring tests pass; every root `.ps1` has zero analyzer
errors.

- [ ] **Step 6: Commit**

```powershell
git add -- detect-hardware.ps1 diagnose-connection.ps1 dgpu-build-template.ps1 tests/HipVersionSelection.tests.ps1
git commit -m "feat: wire kit runtime to HIP 7.2" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```

### Task 3: Pin TheRock 7.13 and update current version surfaces

**Files:**
- Modify: `install-igpu-venv.ps1`
- - Modify: `kit.json`
- Modify: `SKILL.md`
- Modify: `AGENTS.md`
- Modify: `README.md`
- Modify: `OVERVIEW.md`
- Modify: `OVERVIEW.zh-CN.md`
- Modify: `TECHNICAL.md`
- Modify: `README.zh-CN.md`
- Modify: `README.ja-JP.md`
- Modify: `README.ko-KR.md`
- Modify: `tests/HipVersionSelection.tests.ps1`
- Test: existing `tests/KitJson.tests.ps1`,
  `tests/SkillVersion.tests.ps1`, `tests/DocDrift.tests.ps1`

**Interfaces:**
- Consumes: stable TheRock package version `7.13.0`; current HIP SDK metadata.
- Produces: an explicit install-script version parameter, synchronized current
  version docs, and a patch-version changelog entry.

- [ ] **Step 1: Add failing version-drift tests**

Append:

```powershell
It 'pins TheRock 7.13 as a parameterized install default' {
    $text = Get-Content (Join-Path $RepoRoot 'install-igpu-venv.ps1') -Raw
    $text | Should -Match '\[string\]\$TheRockVersion\s*=\s*''7\.13\.0'''
    $text | Should -Match '\$ver\s*=\s*\$TheRockVersion'
}

It 'advertises HIP 7.2 and TheRock 7.13 in kit metadata' {
    $kit = Get-Content (Join-Path $RepoRoot 'kit.json') -Raw | ConvertFrom-Json
    $kit.developed_for.hip_sdk | Should -Match '7\.2'
    $kit.developed_for.therock | Should -Be '7.13.0'
}

It 'documents Ollama as a separately bundled ROCm 7.1 backend' {
    $technical = Get-Content (Join-Path $RepoRoot 'TECHNICAL.md') -Raw
    $agents = Get-Content (Join-Path $RepoRoot 'AGENTS.md') -Raw
    $technical | Should -Match 'rocm_v7_1'
    $technical | Should -Match 'bundled'
    $agents | Should -Match 'Ollama.*bundled|bundled.*Ollama'
}
```

- [ ] **Step 2: Run the tests and verify failure**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\HipVersionSelection.tests.ps1' -Output Detailed"
```

Expected: FAIL because `TheRockVersion` is not a parameter and kit metadata
still reports HIP 7.1.

- [ ] **Step 3: Parameterize the TheRock version**

Add:

```powershell
param(
    [ValidateNotNullOrEmpty()]
    [string]$TheRockVersion = '7.13.0'
)
```

and replace:

```powershell
$ver = '7.13.0'
```

with:

```powershell
$ver = $TheRockVersion
```

- [ ] **Step 4: Update current metadata and docs**

Set current active references to:

```text
HIP SDK 7.2.0
C:\Program Files\AMD\ROCm\7.2
TheRock 7.13.0
```

Update `kit.json` `kit_version` to `1.5.1`, update the matching SKILL
frontmatter version to `1.5.1`, and prepend an additive changelog entry:

```json
{
  "version": "1.5.1",
  "date": "2026-12-23",
  "additive": true,
  "highlights": [
    "HIP SDK 7.2.0 becomes the latest-first active default while 7.1 remains available for explicit rollback; detection, activation, diagnostics, and compilation agree on the same SDK.",
    "TheRock remains pinned to current stable 7.13.0 and its installer version is now an explicit parameter without changing the verified package sequence.",
    "Current documentation and Pester coverage distinguish active HIP 7.2 defaults from historical 7.1 benchmark evidence."
  ]
}
```

Do not change the historical `bench/FINDINGS.md` HIP 7.1 result or historical
version-specific Strata evidence.

- [ ] **Step 5: Verify metadata/docs and full Pester baseline**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests' -Output Normal"
git --no-pager diff --check
```

Expected: 72 tests pass and `git diff --check` exits 0.

- [ ] **Step 6: Commit**

```powershell
git add -- install-igpu-venv.ps1 kit.json SKILL.md AGENTS.md README.md OVERVIEW.md OVERVIEW.zh-CN.md TECHNICAL.md README.zh-CN.md README.ja-JP.md README.ko-KR.md tests/HipVersionSelection.tests.ps1
git commit -m "release: activate HIP 7.2 and retain TheRock 7.13" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```

### Task 4: Live dual-GPU validation and rollback proof

**Files:**
- Modify: `docs/superpowers/specs/2026-12-23-hip-therock-version-upgrade-design.md`
  only if live evidence changes the design
- Produce: no source changes unless a verification gate fails

**Interfaces:**
- Consumes: Tasks 1-3 committed code and synchronized metadata.
- Produces: measured HIP 7.2 success and an explicit HIP 7.1 rollback success.

- [ ] **Step 1: Verify TheRock without reinstalling it**

Run:

```powershell
& C:\rocm-sdk\.venv\Scripts\python.exe -m rocm_sdk version
& C:\rocm-sdk\.venv\Scripts\python.exe -m rocm_sdk targets
& C:\rocm-sdk\.venv\Scripts\python.exe -m rocm_sdk test
```

Expected: `7.13.0`, `gfx1151`, and `Ran 26 tests` with OK.

- [ ] **Step 2: Verify default detection selects HIP 7.2**

Run:

```powershell
. .\detect-hardware.ps1
$env:DETECT_HIP_SDK
```

Expected:

```text
C:\Program Files\AMD\ROCm\7.2
```

- [ ] **Step 3: Run the full current-version validator**

Run:

```powershell
pwsh -NoProfile -File .\validate.ps1
```

Expected: iGPU 7.13.0 / `gfx1151` / 26 tests PASS; hipconfig 7.2;
two HIP devices; dGPU vector-add PASS on RX 7900 XTX / `gfx1100`.

- [ ] **Step 4: Run connection and peer-copy validation under HIP 7.2**

Run:

```powershell
pwsh -NoProfile -File .\diagnose-connection.ps1
pwsh -NoProfile -File .\test-peer-vram.ps1
```

Expected: transport, PCIe, driver, and HIP layers OK; `PEER COPY: PASS`
and `STAGING COPY: PASS`.

- [ ] **Step 5: Verify Ollama 11434 remains on its own ROCm backend**

Run:

```powershell
$body = @{
    model = 'glm-ocr:q8_0'
    prompt = 'In one sentence, why is a checksum useful?'
    stream = $false
    keep_alive = '30s'
    options = @{ num_ctx = 2048; num_predict = 16 }
} | ConvertTo-Json -Depth 5
Invoke-RestMethod http://127.0.0.1:11434/api/generate `
    -Method Post -Body $body -ContentType 'application/json'
```

Then identify the active `llama-server.exe` and verify:

```powershell
Get-Process -Name llama-server -Module |
    Where-Object { $_.ModuleName -match 'ggml-hip|hipblas|rocblas|amdhip' } |
    Select-Object ModuleName, FileName
```

Expected: the request succeeds and reports GPU use; `ggml-hip.dll`,
`libhipblas.dll`, `libhipblaslt.dll`, and `rocblas.dll` resolve from
`C:\Users\<user>\AppData\Local\Programs\Ollama\lib\ollama\rocm_v7_1`.
`amdhip64_7.dll` may resolve from `C:\Windows\System32` as the AMD
driver-provided runtime. None may resolve from
`C:\Program Files\AMD\ROCm\7.2` as proof of a system-SDK optimization.

- [ ] **Step 6: Prove explicit HIP 7.1 rollback**

Run:

```powershell
pwsh -NoProfile -File .\dgpu-build-template.ps1 `
    -HipSdkRoot 'C:\Program Files\AMD\ROCm\7.1'
```

Expected: `7.1.51803-d3a86bd04`, then dGPU compile/run PASS, then the prior
environment remains untouched because the rollback ran in a child process.

- [ ] **Step 7: Run final repository verification**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests' -Output Normal"
git --no-pager diff --check
git --no-pager status --short
```

Expected: 72 tests pass, no whitespace errors, and only intended tracked files
remain modified or committed per the task sequence.

- [ ] **Step 8: Record measured result and commit only if source changed**

If a verification command exposed and required a source fix, append the measured
HIP 7.2 and Ollama separation result to `RE-EVALUATION.md`, run the full tests,
then commit with:

```powershell
git add -- bench/RE-EVALUATION.md
git commit -m "docs: record HIP 7.2 validation" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```
