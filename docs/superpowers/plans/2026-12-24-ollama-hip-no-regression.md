# Ollama HIP 7.1/7.2 No-Regression Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use subagent-driven-development
> (recommended) or executing-plans to implement this plan task-by-task. Steps
> use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Prove that HIP 7.2 does not regress Ollama throughput and that Ollama
continues to use its own bundled ROCm 7.1 backend before and after PowerShell
7.7.1 becomes active.

**Architecture:** A PowerShell benchmark script starts two isolated Ollama
servers on spare loopback ports, gives both the same persisted environment
except HIP 7.1/7.2 paths, alternates request order, records engine timing and
loaded DLL paths, and preserves the production 11434 server.

**Tech Stack:** PowerShell 7, Pester 5, Ollama 0.40.25, `glm-ocr:q8_0`,
HIP SDK 7.1/7.2, JSON/Markdown reporting.

## Global Constraints

- Production endpoint is `http://127.0.0.1:11434` and must remain healthy.
- Never alter Ollama binaries or `lib\ollama\rocm_v7_1`.
- Test servers use spare ports only.
- The test model must be unloaded after every server arm.
- Every measured arm uses 2K context, 128 generated tokens, one discarded
  warm-up, and seven measured runs.
- Arms alternate order; no sequential all-7.1 then all-7.2 block is accepted.
- No-regression threshold: candidate median must be at least 95% of control.
- The harness must record loaded module paths and reject system HIP 7.2 compute
  modules as an unexpected backend switch, not claim optimization.
- Re-run under both PowerShell 7.6.11 and staged PowerShell 7.7.1.
- Commit messages end with
  `Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>`.

---

### Task 1: Pure benchmark statistics and verdict primitives

**Files:**
- Create: `bench/bench-ollama-hip-ab.ps1`
- Create: `tests/HipOllamaBenchmark.tests.ps1`

**Interfaces:**
- Consumes: arrays of run objects from each arm.
- Produces: `Get-BenchmarkSummary`, `Compare-BenchmarkArms`, and
  `Test-OllamaHipModules`.

- [ ] **Step 1: Write failing statistical tests**

Create:

```powershell
BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $BenchPath = Join-Path $RepoRoot 'bench\bench-ollama-hip-ab.ps1'

    function Invoke-FunctionFromScript {
        param([string]$Name)
        $text = Get-Content $BenchPath -Raw
        $m = [regex]::Match($text, "(?s)function\s+$Name\s*\{")
        $m.Success | Should -BeTrue
        $depth = 0
        for ($i = $m.Index + $m.Length - 1; $i -lt $text.Length; $i++) {
            if ($text[$i] -eq '{') { $depth++ }
            elseif ($text[$i] -eq '}') {
                $depth--
                if ($depth -eq 0) { break }
            }
        }
        . ([scriptblock]::Create($text.Substring($m.Index, $i - $m.Index + 1)))
    }
}

Describe 'Ollama HIP benchmark statistics' {
    It 'reports median and no-regression percentage' {
        Invoke-FunctionFromScript 'Get-BenchmarkSummary'
        $r = Get-BenchmarkSummary -Runs @(
            [pscustomobject]@{ TokensPerSec = 95 },
            [pscustomobject]@{ TokensPerSec = 100 },
            [pscustomobject]@{ TokensPerSec = 105 }
        )
        $r.Median | Should -Be 100
        $r.Mean | Should -Be 100
    }

    It 'passes 7.2 at exactly 95 percent of 7.1' {
        Invoke-FunctionFromScript 'Compare-BenchmarkArms'
        $r = Compare-BenchmarkArms -ControlMedian 100 -CandidateMedian 95
        $r.Pass | Should -BeTrue
        $r.DeltaPercent | Should -Be -5
    }

    It 'rejects 7.2 below the five-percent floor' {
        Invoke-FunctionFromScript 'Compare-BenchmarkArms'
        (Compare-BenchmarkArms -ControlMedian 100 -CandidateMedian 94.9).Pass |
            Should -BeFalse
    }
}
```

- [ ] **Step 2: Verify the tests fail**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\HipOllamaBenchmark.tests.ps1' -Output Detailed"
```

Expected: missing script/functions.

- [ ] **Step 3: Implement pure statistical functions**

At the top of `bench-ollama-hip-ab.ps1`, define:

```powershell
function Get-BenchmarkSummary {
    param([Parameter(Mandatory)][object[]]$Runs)
    $values = @($Runs | ForEach-Object { [double]$_.TokensPerSec } | Sort-Object)
    if ($values.Count -eq 0) { throw 'Benchmark has no successful runs' }
    $mid = [int]($values.Count / 2)
    $median = if ($values.Count % 2) {
        $values[$mid]
    } else {
        ($values[$mid - 1] + $values[$mid]) / 2
    }
    return [pscustomobject]@{
        Median = [math]::Round($median, 2)
        Mean = [math]::Round(($values | Measure-Object -Average).Average, 2)
        Min = $values[0]
        Max = $values[-1]
        Runs = $values.Count
    }
}

function Compare-BenchmarkArms {
    param(
        [Parameter(Mandatory)][double]$ControlMedian,
        [Parameter(Mandatory)][double]$CandidateMedian,
        [double]$MinimumRatio = 0.95
    )
    $ratio = if ($ControlMedian -gt 0) { $CandidateMedian / $ControlMedian } else { 0 }
    return [pscustomobject]@{
        Pass = $ratio -ge $MinimumRatio
        Ratio = [math]::Round($ratio, 4)
        DeltaPercent = [math]::Round(($ratio - 1) * 100, 2)
        MinimumRatio = $MinimumRatio
    }
}
```

- [ ] **Step 4: Run focused tests**

Expected: 3/3 passing.

- [ ] **Step 5: Commit**

```powershell
git add -- bench/bench-ollama-hip-ab.ps1 tests/HipOllamaBenchmark.tests.ps1
git commit -m "test: add Ollama HIP benchmark statistics" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```

### Task 2: Isolated server, request, and module inspection harness

**Files:**
- Modify: `bench/bench-ollama-hip-ab.ps1`
- Modify: `tests/HipOllamaBenchmark.tests.ps1`

**Interfaces:**
- Consumes: HIP 7.1/7.2 roots, ports, installed model store, and statistics
  functions from Task 1.
- Produces: result rows with endpoint, runner PID, GPU/model state, module
  paths, tokens/s, and process cleanup.

- [ ] **Step 1: Add backend-path tests**

Append:

```powershell
Describe 'Ollama backend path validation' {
    It 'accepts bundled rocm_v7_1 compute DLLs and driver HIP runtime' {
        Invoke-FunctionFromScript 'Test-OllamaHipModules'
        $result = Test-OllamaHipModules -Modules @(
            [pscustomobject]@{ ModuleName='ggml-hip.dll'; FileName='C:\Ollama\lib\ollama\rocm_v7_1\ggml-hip.dll' },
            [pscustomobject]@{ ModuleName='libhipblas.dll'; FileName='C:\Ollama\lib\ollama\rocm_v7_1\libhipblas.dll' },
            [pscustomobject]@{ ModuleName='libhipblaslt.dll'; FileName='C:\Ollama\lib\ollama\rocm_v7_1\libhipblaslt.dll' },
            [pscustomobject]@{ ModuleName='rocblas.dll'; FileName='C:\Ollama\lib\ollama\rocm_v7_1\rocblas.dll' },
            [pscustomobject]@{ ModuleName='amdhip64_7.dll'; FileName='C:\Windows\System32\amdhip64_7.dll' }
        )
        $result.Pass | Should -BeTrue
    }

    It 'rejects a compute module from the system HIP SDK' {
        Invoke-FunctionFromScript 'Test-OllamaHipModules'
        $result = Test-OllamaHipModules -Modules @(
            [pscustomobject]@{ ModuleName='ggml-hip.dll'; FileName='C:\Program Files\AMD\ROCm\7.2\bin\ggml-hip.dll' }
        )
        $result.Pass | Should -BeFalse
    }
}
```

- [ ] **Step 2: Verify the tests fail**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\HipOllamaBenchmark.tests.ps1' -Output Detailed"
```

Expected: missing `Test-OllamaHipModules`.

- [ ] **Step 3: Implement module validation and process harness**

Add:

```powershell
function Test-OllamaHipModules {
    param([Parameter(Mandatory)][object[]]$Modules)
    $compute = @($Modules | Where-Object {
        $_.ModuleName -match '^(ggml-hip|libhipblas|libhipblaslt|rocblas)\.dll$'
    })
    $missing = @('ggml-hip.dll','libhipblas.dll','libhipblaslt.dll','rocblas.dll') |
        Where-Object { $name = $_; -not ($compute.ModuleName -contains $name) }
    $wrong = @($compute | Where-Object { $_.FileName -notmatch '\\rocm_v7_1\\' })
    $driver = @($Modules | Where-Object { $_.ModuleName -eq 'amdhip64_7.dll' })
    $driverUnexpected = @($driver | Where-Object {
        $_.FileName -notmatch '\\Windows\\System32\\amdhip64_7\.dll$' -and
        $_.FileName -notmatch '\\Ollama\\lib\\ollama\\rocm_v7_1\\amdhip64_7\.dll$'
    })
    return [pscustomobject]@{
        Pass = $missing.Count -eq 0 -and $wrong.Count -eq 0 -and
            $driver.Count -gt 0 -and $driverUnexpected.Count -eq 0
        Missing = $missing
        WrongPaths = @($wrong.FileName)
        UnexpectedDriverPaths = @($driverUnexpected.FileName)
    }
}
```

Implement exact environment-copy and health polling helpers:

```powershell
function Copy-OllamaEnvironment {
    param([Parameter(Mandatory)][Diagnostics.ProcessStartInfo]$StartInfo)
    $persisted = [Environment]::GetEnvironmentVariables('User')
    foreach ($key in @(
        'OLLAMA_CONTEXT_LENGTH','OLLAMA_FLASH_ATTENTION','OLLAMA_IGPU_ENABLE',
        'OLLAMA_KEEP_ALIVE','OLLAMA_KV_CACHE_TYPE','OLLAMA_MAX_LOADED_MODELS',
        'OLLAMA_MODELS','OLLAMA_NO_CLOUD','OLLAMA_NUM_PARALLEL',
        'OLLAMA_SCHED_SPREAD','OLLAMA_VULKAN',
        'HIP_VISIBLE_DEVICES','ROCR_VISIBLE_DEVICES','GGML_VK_VISIBLE_DEVICES'
    )) {
        $value = [Environment]::GetEnvironmentVariable($key, 'Process')
        if ($null -eq $value) { $value = $persisted[$key] }
        if ($null -ne $value) { $StartInfo.Environment[$key] = $value }
    }
}

function Wait-OllamaHealthy {
    param(
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][Diagnostics.Process]$Process
    )
    $deadline = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $deadline) {
        if ($Process.HasExited) {
            throw "Ollama control exited with $($Process.ExitCode) before port $Port became healthy"
        }
        try {
            $null = Invoke-RestMethod "http://127.0.0.1:$Port/api/version" -TimeoutSec 2
            return
        } catch {
            Start-Sleep -Milliseconds 500
        }
    }
    throw "Ollama control on port $Port did not become healthy"
}

function Start-OllamaControl {
    param(
        [Parameter(Mandatory)][string]$HipRoot,
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][string]$ModelRoot
    )
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = "$env:LOCALAPPDATA\Programs\Ollama\ollama.exe"
    $psi.Arguments = 'serve'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    Copy-OllamaEnvironment -StartInfo $psi
    $psi.Environment['OLLAMA_HOST'] = "127.0.0.1:$Port"
    $psi.Environment['OLLAMA_MODELS'] = $ModelRoot
    $psi.Environment['OLLAMA_KEEP_ALIVE'] = '60s'
    $psi.Environment['HIP_PATH'] = $HipRoot
    $psi.Environment['ROCM_PATH'] = $HipRoot
    $psi.Environment['PATH'] = "$HipRoot\bin;$HipRoot\lib;" + $env:PATH
    $process = [Diagnostics.Process]::Start($psi)
    Wait-OllamaHealthy -Port $Port -Process $process
    return [pscustomobject]@{ Process = $process; Base = "http://127.0.0.1:$Port" }
}
```

Copy the existing persisted Ollama variables into every child rather than
changing them. The start function must not modify User/Machine environment.

- [ ] **Step 4: Implement model run, unload, and cleanup**

Add:

```powershell
function Invoke-OllamaGenerate {
    param(
        [Parameter(Mandatory)][string]$Base,
        [Parameter(Mandatory)][string]$Model,
        [Parameter(Mandatory)][int]$Context,
        [Parameter(Mandatory)][int]$Predict,
        [Parameter(Mandatory)][int]$Seed
    )
    $body = @{
        model = $Model
        prompt = 'Write a detailed but concise explanation of why checksums detect accidental data corruption.'
        stream = $false
        keep_alive = '60s'
        options = @{ num_ctx = $Context; num_predict = $Predict; temperature = 0; seed = $Seed }
    } | ConvertTo-Json -Depth 5
    $r = Invoke-RestMethod "$Base/api/generate" -Method Post -Body $body `
        -ContentType 'application/json' -TimeoutSec 300
    return [pscustomobject]@{
        TokensPerSec = [math]::Round($r.eval_count / ($r.eval_duration / 1e9), 2)
        EvalCount = $r.eval_count
        EvalMs = [math]::Round($r.eval_duration / 1e6, 1)
        LoadMs = [math]::Round($r.load_duration / 1e6, 1)
    }
}

function Stop-OllamaModel {
    param([string]$Base, [string]$Model)
    $body = @{ model = $Model; prompt = ''; stream = $false; keep_alive = 0 } |
        ConvertTo-Json
    Invoke-RestMethod "$Base/api/generate" -Method Post -Body $body `
        -ContentType 'application/json' -TimeoutSec 120 | Out-Null
}

function Get-OllamaRunnerModules {
    param([Parameter(Mandatory)][int]$ParentProcessId)
    $runner = Get-CimInstance Win32_Process |
        Where-Object { $_.ParentProcessId -eq $ParentProcessId -and $_.Name -eq 'llama-server.exe' } |
        Sort-Object ProcessId -Descending |
        Select-Object -First 1
    if (-not $runner) {
        throw "No llama-server.exe child found for Ollama PID $ParentProcessId"
    }
    $modules = Get-Process -Id $runner.ProcessId -Module |
        Where-Object { $_.ModuleName -match 'amdhip|ggml-hip|hipblas|rocblas' } |
        ForEach-Object {
            [pscustomobject]@{
                ModuleName = $_.ModuleName
                FileName = $_.FileName
                Version = $_.FileVersionInfo.FileVersion
            }
        }
    return [pscustomobject]@{ RunnerPid = $runner.ProcessId; Modules = @($modules) }
}

function Stop-OllamaControl {
    param([Parameter(Mandatory)][Diagnostics.Process]$Process)
    if ($Process.HasExited) { return }
    $childIds = @(Get-CimInstance Win32_Process |
        Where-Object { $_.ParentProcessId -eq $Process.Id } |
        Select-Object -ExpandProperty ProcessId)
    foreach ($pid in $childIds) {
        Stop-Process -Id $pid -Force -ErrorAction SilentlyContinue
    }
    Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue
    $Process.WaitForExit(10000) | Out-Null
}
```

Stop only process IDs created by `Start-OllamaControl`; never discover/stop the
production 11434 server by name.

- [ ] **Step 5: Run focused and full tests**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\HipOllamaBenchmark.tests.ps1' -Output Detailed"
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests' -Output Normal"
```

Expected: all benchmark tests and all existing tests pass.

- [ ] **Step 6: Commit**

```powershell
git add -- bench/bench-ollama-hip-ab.ps1 tests/HipOllamaBenchmark.tests.ps1
git commit -m "feat: add Ollama HIP no-regression harness" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```

### Task 3: Alternating HIP A/B, PowerShell control, and report

**Files:**
- Modify: `bench/bench-ollama-hip-ab.ps1`
- Modify: `bench/RE-EVALUATION.md` after live measurements
- Test: `tests/HipOllamaBenchmark.tests.ps1`

**Interfaces:**
- Consumes: Task 2 controls and pure summaries.
- Produces: `results/hip-ab-<timestamp>/results.json`, `summary.md`, and a
  final no-regression result.

- [ ] **Step 1: Add output-contract test**

```powershell
It 'defines a no-regression result and production-endpoint guard' {
    $text = Get-Content $BenchPath -Raw
    $text | Should -Match 'MinimumRatio'
    $text | Should -Match '0\.95'
    $text | Should -Match 'http://127\.0\.0\.1:11434'
    $text | Should -Match 'rocm_v7_1'
    $text | Should -Match 'summary\.md'
    $text | Should -Match 'BaselineResult'
}
```

- [ ] **Step 2: Implement order-balanced orchestration**

The main script parameters:

```powershell
param(
    [string]$Model = 'glm-ocr:q8_0',
    [int]$Context = 2048,
    [int]$Predict = 128,
    [int]$Warmups = 1,
    [int]$Runs = 7,
    [string]$Hip71Root = 'C:\Program Files\AMD\ROCm\7.1',
    [string]$Hip72Root = 'C:\Program Files\AMD\ROCm\7.2',
    [int]$Hip71Port = 11436,
    [int]$Hip72Port = 11437,
    [string]$BaselineResult = '',
    [string]$OutDir = ''
)
```

Start both controls, then for pairs:

```text
pair 1: HIP 7.2 one request, HIP 7.1 one request
pair 2: HIP 7.1 one request, HIP 7.2 one request
...
```

Each arm still discards its first warm-up. After every request cycle, inspect
the runner modules, `size_vram`, and model name. At the end:

```powershell
$hip71Summary = Get-BenchmarkSummary $hip71Runs
$hip72Summary = Get-BenchmarkSummary $hip72Runs
$comparison = Compare-BenchmarkArms `
    -ControlMedian $hip71Summary.Median `
    -CandidateMedian $hip72Summary.Median
if (-not $comparison.Pass) { throw 'Ollama HIP 7.2 regression exceeds 5%' }

if ($BaselineResult) {
    $baseline = Get-Content $BaselineResult -Raw | ConvertFrom-Json
    if ($baseline.PowershellVersion -eq $PSVersionTable.PSVersion.ToString()) {
        throw "Baseline must use a different PowerShell version: $BaselineResult"
    }
    $powershellComparison = Compare-BenchmarkArms `
        -ControlMedian $baseline.Hip72.Median `
        -CandidateMedian $hip72Summary.Median
    if (-not $powershellComparison.Pass) {
        throw 'PowerShell 7.7.1 Ollama regression exceeds 5%'
    }
}
```

Wrap all control processes in a `try/finally`; the `finally` block unloads the
model from each control and stops only their recorded PIDs. The production
11434 endpoint is never passed to `Stop-OllamaControl` and must still answer
`/api/version` after the harness exits.

- [ ] **Step 3: Add report writing**

Write `results.json` containing:

```powershell
@{
    PowershellVersion = $PSVersionTable.PSVersion.ToString()
    OllamaVersion = (Invoke-RestMethod 'http://127.0.0.1:11434/api/version').version
    Model = $Model
    Context = $Context
    Predict = $Predict
    Hip71 = $hip71Summary
    Hip72 = $hip72Summary
    Comparison = $comparison
    PowershellComparison = $powershellComparison
    Runs = $allRuns
    ModuleChecks = $moduleChecks
    ProductionEndpointFinal = Invoke-RestMethod 'http://127.0.0.1:11434/api/ps'
}
```

Write a Markdown table with the two arms, median/mean/min/max, delta, and
module path verdict. Do not write secrets or full prompt text.

- [ ] **Step 4: Run pre-upgrade benchmark under 7.6.11**

Run:

```powershell
pwsh -NoProfile -File .\bench\bench-ollama-hip-ab.ps1 `
    -Model 'glm-ocr:q8_0' -Context 2048 -Predict 128 -Runs 7 `
    -OutDir 'C:\therock\rocm-dual-gpu-kit\bench\results\powershell-7611-hip-baseline'
```

Expected: exit 0, no >5% regression, production 11434 has zero test models,
and both controls show only `rocm_v7_1` compute modules.

- [ ] **Step 5: Run the staged 7.7.1 benchmark after staging**

Run:

```powershell
& 'C:\Program Files\PowerShell\7.7.1-staged\pwsh.exe' `
    -NoProfile -File .\bench\bench-ollama-hip-ab.ps1 `
    -Model 'glm-ocr:q8_0' -Context 2048 -Predict 128 -Runs 7 `
    -BaselineResult 'C:\therock\rocm-dual-gpu-kit\bench\results\powershell-7611-hip-baseline\results.json' `
    -OutDir 'C:\therock\rocm-dual-gpu-kit\bench\results\powershell-771-hip-candidate'
```

Expected: exit 0, its HIP 7.2 median is at least 95% of the 7.6.11 HIP 7.2
median saved in the earlier result.

- [ ] **Step 6: Record final evidence and run full suite**

Append a measured comparison to `bench/RE-EVALUATION.md`, including the
PowerShell versions and module paths. Then:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests' -Output Normal"
git --no-pager diff --check
```

Expected: all tests pass and no diff whitespace errors.

- [ ] **Step 7: Commit**

```powershell
git add -- bench/bench-ollama-hip-ab.ps1 tests/HipOllamaBenchmark.tests.ps1 bench/RE-EVALUATION.md
git commit -m "feat: benchmark Ollama HIP no-regression" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```
