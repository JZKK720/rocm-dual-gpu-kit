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

function Get-BenchmarkSummary {
    param([Parameter(Mandatory)][object[]]$Runs)
    $values = @($Runs | ForEach-Object { [double]$_.TokensPerSec } | Sort-Object)
    if ($values.Count -eq 0) { throw 'Benchmark has no successful runs' }
    $mid = [int][math]::Floor($values.Count / 2)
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
        [Parameter(Mandatory)][decimal]$ControlMedian,
        [Parameter(Mandatory)][decimal]$CandidateMedian,
        [decimal]$MinimumRatio = 0.95
    )
    # PowerShell 7.7 preserves binary tails when binding doubles to decimal.
    $culture = [Globalization.CultureInfo]::InvariantCulture
    [decimal]$control = [decimal]::Parse(
        ([double]$ControlMedian).ToString('R', $culture), $culture
    )
    [decimal]$candidate = [decimal]::Parse(
        ([double]$CandidateMedian).ToString('R', $culture), $culture
    )
    [decimal]$minimumRatio = [decimal]::Parse(
        ([double]$MinimumRatio).ToString('R', $culture), $culture
    )
    [decimal]$ratio = if ($control -gt 0) { $candidate / $control } else { 0 }
    return [pscustomobject]@{
        Pass = $control -gt 0 -and $candidate -ge ($control * $minimumRatio)
        Ratio = [double][math]::Round($ratio, 4)
        DeltaPercent = [double][math]::Round(($ratio - 1) * 100, 2)
        MinimumRatio = [double]$minimumRatio
    }
}

function Test-OllamaHipModules {
    param([Parameter(Mandatory)][object[]]$Modules)
    $compute = @($Modules | Where-Object {
        $_.ModuleName -match '^(ggml-hip|libhipblas|libhipblaslt|rocblas)\.dll$'
    })
    [string[]]$missing = @(
        @('ggml-hip.dll','libhipblas.dll','libhipblaslt.dll','rocblas.dll') |
            Where-Object { $name = $_; -not ($compute.ModuleName -contains $name) }
    )
    $wrong = @($compute | Where-Object { $_.FileName -notmatch '\\rocm_v7_1\\' })
    $driver = @($Modules | Where-Object { $_.ModuleName -eq 'amdhip64_7.dll' })
    $driverUnexpected = @($driver | Where-Object {
        $_.FileName -notmatch '\\Windows\\System32\\amdhip64_7\.dll$' -and
        $_.FileName -notmatch '\\Ollama\\lib\\ollama\\rocm_v7_1\\amdhip64_7\.dll$'
    })
    [string[]]$wrongPaths = @(
        $wrong | ForEach-Object { [string]$_.FileName }
    )
    [string[]]$unexpectedDriverPaths = @(
        $driverUnexpected | ForEach-Object { [string]$_.FileName }
    )
    return [pscustomobject]@{
        Pass = $missing.Count -eq 0 -and $wrong.Count -eq 0 -and
            $driver.Count -gt 0 -and $driverUnexpected.Count -eq 0
        Missing = $missing
        WrongPaths = $wrongPaths
        UnexpectedDriverPaths = $unexpectedDriverPaths
    }
}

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
    if ($Port -eq 11434) {
        throw 'Production endpoint http://127.0.0.1:11434 cannot be used as an isolated control'
    }
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = "$env:LOCALAPPDATA\Programs\Ollama\ollama.exe"
    $psi.Arguments = 'serve'
    $psi.UseShellExecute = $false
    Copy-OllamaEnvironment -StartInfo $psi
    $psi.Environment['OLLAMA_HOST'] = "127.0.0.1:$Port"
    $psi.Environment['OLLAMA_MODELS'] = $ModelRoot
    $psi.Environment['OLLAMA_KEEP_ALIVE'] = '60s'
    $psi.Environment['HIP_PATH'] = $HipRoot
    $psi.Environment['ROCM_PATH'] = $HipRoot
    $psi.Environment['PATH'] = "$HipRoot\bin;$HipRoot\lib;" + $env:PATH
    $process = [Diagnostics.Process]::Start($psi)
    try {
        Wait-OllamaHealthy -Port $Port -Process $process
    } catch {
        $healthError = $_
        try {
            Stop-OllamaControl -Process $process
        } finally {
            throw $healthError
        }
    }
    return [pscustomobject]@{ Process = $process; Base = "http://127.0.0.1:$Port" }
}

function Invoke-OllamaGenerate {
    param(
        [Parameter(Mandatory)][string]$Base,
        [Parameter(Mandatory)][string]$Model,
        [Parameter(Mandatory)][int]$Context,
        [Parameter(Mandatory)][int]$Predict,
        [Parameter(Mandatory)][int]$Seed
    )
    if ($Base -eq 'http://127.0.0.1:11434') {
        throw 'Production endpoint http://127.0.0.1:11434 cannot be used for benchmark generation'
    }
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
    if ($Base -eq 'http://127.0.0.1:11434') {
        throw 'Production endpoint http://127.0.0.1:11434 cannot be modified by benchmark cleanup'
    }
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
    $controlId = $Process.Id
    $childIds = @()
    $failures = @()

    try {
        $childIds = @(Get-CimInstance Win32_Process -ErrorAction Stop |
            Where-Object { $_.ParentProcessId -eq $controlId } |
            Select-Object -ExpandProperty ProcessId -Unique)
    } catch {
        $failures += (
            "Failed to enumerate children of Ollama control PID " +
            "${controlId}: $($_.Exception.Message)"
        )
    }

    foreach ($processId in $childIds) {
        try {
            Stop-Process -Id $processId -Force -ErrorAction Stop
        } catch {
            if (Get-Process -Id $processId -ErrorAction SilentlyContinue) {
                $failures += (
                    "Failed to stop Ollama child PID ${processId}: " +
                    $_.Exception.Message
                )
            }
        }
    }

    $stopControl = -not $Process.HasExited
    if ($stopControl) {
        try {
            Stop-Process -Id $controlId -Force -ErrorAction Stop
        } catch {
            if (Get-Process -Id $controlId -ErrorAction SilentlyContinue) {
                $failures += (
                    "Failed to stop Ollama control PID ${controlId}: " +
                    $_.Exception.Message
                )
            }
        }
    }

    foreach ($processId in $childIds) {
        Wait-Process -Id $processId -Timeout 10 -ErrorAction SilentlyContinue
        if (Get-Process -Id $processId -ErrorAction SilentlyContinue) {
            $failures += "Ollama child PID $processId survived cleanup"
        }
    }

    if ($stopControl) {
        $Process.WaitForExit(10000) | Out-Null
        if (-not $Process.HasExited) {
            $failures += "Ollama control PID $controlId survived cleanup"
        }
    }

    if ($failures.Count -gt 0) {
        throw ($failures -join '; ')
    }
}

function Test-HipBenchmarkConfiguration {
    param(
        [Parameter(Mandatory)][int]$Hip71Port,
        [Parameter(Mandatory)][int]$Hip72Port,
        [int]$Warmups = 1,
        [int]$Runs = 7,
        [int]$Context = 2048,
        [int]$Predict = 128
    )
    if ($Hip71Port -eq 11434 -or $Hip72Port -eq 11434) {
        throw 'Production endpoint http://127.0.0.1:11434 cannot be used as an isolated control'
    }
    if ($Hip71Port -eq $Hip72Port) {
        throw 'HIP 7.1 and HIP 7.2 controls must use distinct ports'
    }
    if ($Warmups -lt 1) {
        throw 'At least one warmup is required for each benchmark arm'
    }
    if ($Runs -lt 1) {
        throw 'At least one measured run is required'
    }
    if ($Context -lt 1 -or $Predict -lt 1) {
        throw 'Context and predict limits must both be positive'
    }
}

function Get-HipBenchmarkOrder {
    param([Parameter(Mandatory)][int]$Runs)
    $order = @()
    for ($pair = 1; $pair -le $Runs; $pair++) {
        $arms = if ($pair % 2) {
            @('Hip72', 'Hip71')
        } else {
            @('Hip71', 'Hip72')
        }
        $order += [pscustomobject]@{
            Pair = $pair
            Position = 1
            Arm = $arms[0]
        }
        $order += [pscustomobject]@{
            Pair = $pair
            Position = 2
            Arm = $arms[1]
        }
    }
    return $order
}

function Get-OllamaModelRoot {
    $modelRoot = [Environment]::GetEnvironmentVariable('OLLAMA_MODELS', 'Process')
    if ([string]::IsNullOrWhiteSpace($modelRoot)) {
        $modelRoot = [Environment]::GetEnvironmentVariable('OLLAMA_MODELS', 'User')
    }
    if ([string]::IsNullOrWhiteSpace($modelRoot)) {
        $modelRoot = Join-Path $HOME '.ollama\models'
    }
    if (-not (Test-Path -LiteralPath $modelRoot -PathType Container)) {
        throw "Ollama model root does not exist: $modelRoot"
    }
    return $modelRoot
}

function Get-OllamaControlEvidence {
    param(
        [Parameter(Mandatory)][string]$Base,
        [Parameter(Mandatory)][int]$ParentProcessId,
        [Parameter(Mandatory)][string]$Model
    )
    if ($Base -eq 'http://127.0.0.1:11434') {
        throw 'Production endpoint http://127.0.0.1:11434 cannot be used for benchmark evidence'
    }
    $runner = Get-OllamaRunnerModules -ParentProcessId $ParentProcessId
    $moduleVerdict = Test-OllamaHipModules -Modules $runner.Modules
    $processState = Invoke-RestMethod -Uri "$Base/api/ps" -TimeoutSec 10
    $modelState = @($processState.models | Where-Object {
        $_.model -eq $Model -or $_.name -eq $Model
    } | Select-Object -First 1)[0]
    [long]$sizeVram = if ($null -ne $modelState) {
        $modelState.size_vram
    } else {
        0
    }
    $modelPass = $null -ne $modelState -and $sizeVram -gt 0
    return [pscustomobject]@{
        Pass = $moduleVerdict.Pass -and $modelPass
        Endpoint = $Base
        ParentProcessId = $ParentProcessId
        RunnerPid = $runner.RunnerPid
        Model = if ($null -ne $modelState) {
            if ($modelState.name) { $modelState.name } else { $modelState.model }
        } else {
            ''
        }
        ExpectedModel = $Model
        SizeVram = $sizeVram
        Modules = @($runner.Modules)
        ModuleVerdict = $moduleVerdict
        ProcessState = $processState
    }
}

function Invoke-OllamaBenchmarkRequest {
    param(
        [Parameter(Mandatory)][object]$Control,
        [Parameter(Mandatory)][string]$Arm,
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][int]$Pair,
        [Parameter(Mandatory)][int]$Position,
        [Parameter(Mandatory)][string]$Model,
        [Parameter(Mandatory)][int]$Context,
        [Parameter(Mandatory)][int]$Predict,
        [Parameter(Mandatory)][int]$Seed
    )
    $metrics = Invoke-OllamaGenerate `
        -Base $Control.Base -Model $Model -Context $Context `
        -Predict $Predict -Seed $Seed
    $evidence = Get-OllamaControlEvidence `
        -Base $Control.Base -ParentProcessId $Control.Process.Id -Model $Model
    return [pscustomobject]@{
        Phase = $Phase
        Pair = $Pair
        Position = $Position
        Arm = $Arm
        Endpoint = $Control.Base
        ControlProcessId = $Control.Process.Id
        Seed = $Seed
        TokensPerSec = $metrics.TokensPerSec
        EvalCount = $metrics.EvalCount
        EvalMs = $metrics.EvalMs
        LoadMs = $metrics.LoadMs
        Evidence = $evidence
    }
}

function Invoke-OllamaBenchmarkCycle {
    param(
        [Parameter(Mandatory)][object]$Hip71Control,
        [Parameter(Mandatory)][object]$Hip72Control,
        [Parameter(Mandatory)][string]$Model,
        [Parameter(Mandatory)][int]$Context,
        [Parameter(Mandatory)][int]$Predict,
        [Parameter(Mandatory)][int]$Warmups,
        [Parameter(Mandatory)][int]$Runs
    )
    $controls = @{ Hip71 = $Hip71Control; Hip72 = $Hip72Control }
    $allRequests = [Collections.Generic.List[object]]::new()
    $warmupRows = [Collections.Generic.List[object]]::new()
    $measuredRows = [Collections.Generic.List[object]]::new()
    $seed = 771000

    foreach ($request in Get-HipBenchmarkOrder -Runs $Warmups) {
        $seed++
        $row = Invoke-OllamaBenchmarkRequest `
            -Control $controls[$request.Arm] -Arm $request.Arm `
            -Phase 'Warmup' -Pair $request.Pair `
            -Position $request.Position -Model $Model `
            -Context $Context -Predict $Predict -Seed $seed
        $warmupRows.Add($row) | Out-Null
        $allRequests.Add($row) | Out-Null
    }

    foreach ($request in Get-HipBenchmarkOrder -Runs $Runs) {
        $seed++
        $row = Invoke-OllamaBenchmarkRequest `
            -Control $controls[$request.Arm] -Arm $request.Arm `
            -Phase 'Measured' -Pair $request.Pair `
            -Position $request.Position -Model $Model `
            -Context $Context -Predict $Predict -Seed $seed
        $measuredRows.Add($row) | Out-Null
        $allRequests.Add($row) | Out-Null
    }

    return [pscustomobject]@{
        Warmups = @($warmupRows)
        Runs = @($measuredRows)
        Hip71Runs = @($measuredRows | Where-Object Arm -eq 'Hip71')
        Hip72Runs = @($measuredRows | Where-Object Arm -eq 'Hip72')
        AllRequests = @($allRequests)
    }
}

function Get-PowerShellBenchmarkComparison {
    param(
        [AllowEmptyString()][string]$BaselineResult = '',
        [Parameter(Mandatory)][string]$CurrentPowerShellVersion,
        [Parameter(Mandatory)][decimal]$CandidateMedian
    )
    if ([string]::IsNullOrWhiteSpace($BaselineResult)) {
        return $null
    }
    if (-not (Test-Path -LiteralPath $BaselineResult -PathType Leaf)) {
        throw "Baseline result does not exist: $BaselineResult"
    }
    $baseline = Get-Content -LiteralPath $BaselineResult -Raw | ConvertFrom-Json
    $baselineVersion = [string]$baseline.PowershellVersion
    if ([string]::IsNullOrWhiteSpace($baselineVersion)) {
        throw "Baseline result has no PowershellVersion: $BaselineResult"
    }
    if ($baselineVersion -eq $CurrentPowerShellVersion) {
        throw "Baseline must use a different PowerShell version: $BaselineResult"
    }
    if ($null -eq $baseline.Hip72 -or $null -eq $baseline.Hip72.Median) {
        throw "Baseline result has no HIP 7.2 median: $BaselineResult"
    }
    $comparison = Compare-BenchmarkArms `
        -ControlMedian ([decimal]$baseline.Hip72.Median) `
        -CandidateMedian $CandidateMedian
    $comparison | Add-Member -NotePropertyName BaselinePowerShellVersion `
        -NotePropertyValue $baselineVersion
    $comparison | Add-Member -NotePropertyName BaselineResult `
        -NotePropertyValue $BaselineResult
    $comparison | Add-Member -NotePropertyName BaselineMedian `
        -NotePropertyValue ([double]$baseline.Hip72.Median)
    return $comparison
}

function Write-OllamaBenchmarkReport {
    param(
        [Parameter(Mandatory)][object]$Result,
        [Parameter(Mandatory)][string]$OutDir
    )
    $null = New-Item -Path $OutDir -ItemType Directory -Force -ErrorAction Stop
    $jsonPath = Join-Path $OutDir 'results.json'
    $markdownPath = Join-Path $OutDir 'summary.md'
    $Result | ConvertTo-Json -Depth 20 |
        Set-Content -LiteralPath $jsonPath -Encoding utf8 -ErrorAction Stop

    $hip71Checks = @($Result.ModuleChecks | Where-Object Arm -eq 'Hip71')
    $hip72Checks = @($Result.ModuleChecks | Where-Object Arm -eq 'Hip72')
    $hip71CheckCount = $hip71Checks.Count
    $hip72CheckCount = $hip72Checks.Count
    $hip71PassedCount = @(
        $hip71Checks | Where-Object { $_.ModuleVerdict.Pass -eq $true }
    ).Count
    $hip72PassedCount = @(
        $hip72Checks | Where-Object { $_.ModuleVerdict.Pass -eq $true }
    ).Count
    $hip71ModulePass = $hip71CheckCount -gt 0 -and
        $hip71PassedCount -eq $hip71CheckCount
    $hip72ModulePass = $hip72CheckCount -gt 0 -and
        $hip72PassedCount -eq $hip72CheckCount
    $hip71Verdict = if ($hip71ModulePass) { 'PASS' } else { 'FAIL' }
    $hip72Verdict = if ($hip72ModulePass) { 'PASS' } else { 'FAIL' }
    $delta = [math]::Round([double]$Result.Comparison.DeltaPercent, 2)
    $minimumRatio = [math]::Round(
        [double]$Result.Comparison.MinimumRatio * 100, 2
    )
    $lines = @(
        '# Ollama HIP 7.1 / 7.2 A/B benchmark',
        '',
        "- PowerShell: **$($Result.PowershellVersion)**",
        "- Ollama: **$($Result.OllamaVersion)**",
        "- Model: **$($Result.Model)**",
        "- Context / predict: **$($Result.Context)** / **$($Result.Predict)**",
        "- HIP regression floor: **$minimumRatio%**",
        '',
        '| Arm | Runs | Median tok/s | Mean tok/s | Min tok/s | Max tok/s | Delta vs HIP 7.1 | Module paths |',
        '|---|---:|---:|---:|---:|---:|---:|---|',
        "| HIP 7.1 | $($Result.Hip71.Runs) | $($Result.Hip71.Median) | $($Result.Hip71.Mean) | $($Result.Hip71.Min) | $($Result.Hip71.Max) | - | $hip71Verdict ($hip71PassedCount/$hip71CheckCount) |",
        "| HIP 7.2 | $($Result.Hip72.Runs) | $($Result.Hip72.Median) | $($Result.Hip72.Mean) | $($Result.Hip72.Min) | $($Result.Hip72.Max) | $delta% | $hip72Verdict ($hip72PassedCount/$hip72CheckCount) |",
        '',
        '## No-regression verdict',
        '',
        "- HIP 7.2 / HIP 7.1: **$(if ($Result.Comparison.Pass) { 'PASS' } else { 'FAIL' })**",
        "- Ratio: **$($Result.Comparison.Ratio)**",
        "- Delta: **$delta%**"
    )
    if ($Result.PowershellComparison) {
        $powerShellPass = if ($Result.PowershellComparison.Pass) {
            'PASS'
        } else {
            'FAIL'
        }
        $powerShellDelta = [math]::Round(
            [double]$Result.PowershellComparison.DeltaPercent, 2
        )
        $lines += @(
            '',
            '## PowerShell control',
            '',
            "- Baseline PowerShell: **$($Result.PowershellComparison.BaselinePowerShellVersion)**",
            "- Candidate PowerShell: **$($Result.PowershellVersion)**",
            "- HIP 7.2 ratio: **$($Result.PowershellComparison.Ratio)**",
            "- Delta: **$powerShellDelta%**",
            "- Verdict: **$powerShellPass**"
        )
    }
    $lines += @(
        '',
        '## Evidence',
        '',
        '- Module paths require every compute DLL to load from `rocm_v7_1`.',
        "- HIP 7.1 checks: **$hip71Verdict** ($hip71CheckCount)",
        "- HIP 7.2 checks: **$hip72Verdict** ($hip72CheckCount)",
        '- GPU evidence is captured from `/api/ps` as `size_vram` for every request.',
        '- Production endpoint `http://127.0.0.1:11434` was checked after control cleanup.'
    )
    $lines -join "`r`n" |
        Set-Content -LiteralPath $markdownPath -Encoding utf8 -ErrorAction Stop
    return [pscustomobject]@{
        Json = $jsonPath
        Markdown = $markdownPath
    }
}

function Invoke-HipOllamaBenchmark {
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
    $productionEndpoint = 'http://127.0.0.1:11434'
    Test-HipBenchmarkConfiguration `
        -Hip71Port $Hip71Port -Hip72Port $Hip72Port `
        -Warmups $Warmups -Runs $Runs -Context $Context -Predict $Predict
    foreach ($root in @($Hip71Root, $Hip72Root)) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) {
            throw "HIP root does not exist: $root"
        }
    }
    $modelRoot = Get-OllamaModelRoot
    $resolvedOutDir = if ([string]::IsNullOrWhiteSpace($OutDir)) {
        Join-Path $PSScriptRoot (
            "results\hip-ab-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        )
    } else {
        $OutDir
    }
    $powershellVersion = $PSVersionTable.PSVersion.ToString()
    $productionVersion = Invoke-RestMethod `
        -Uri "$productionEndpoint/api/version" -TimeoutSec 10
    $hip71Control = $null
    $hip72Control = $null
    $cycles = $null
    $hip71Summary = $null
    $hip72Summary = $null
    $comparison = $null
    $powershellComparison = $null
    $runFailure = $null
    $cleanupFailures = [Collections.Generic.List[string]]::new()

    try {
        $hip71Control = Start-OllamaControl `
            -HipRoot $Hip71Root -Port $Hip71Port -ModelRoot $modelRoot
        $hip72Control = Start-OllamaControl `
            -HipRoot $Hip72Root -Port $Hip72Port -ModelRoot $modelRoot
        $cycles = Invoke-OllamaBenchmarkCycle `
            -Hip71Control $hip71Control -Hip72Control $hip72Control `
            -Model $Model -Context $Context -Predict $Predict `
            -Warmups $Warmups -Runs $Runs
        $hip71Summary = Get-BenchmarkSummary -Runs $cycles.Hip71Runs
        $hip72Summary = Get-BenchmarkSummary -Runs $cycles.Hip72Runs
        $comparison = Compare-BenchmarkArms `
            -ControlMedian $hip71Summary.Median `
            -CandidateMedian $hip72Summary.Median
        $powershellComparison = Get-PowerShellBenchmarkComparison `
            -BaselineResult $BaselineResult `
            -CurrentPowerShellVersion $powershellVersion `
            -CandidateMedian $hip72Summary.Median
    } catch {
        $runFailure = $_
    } finally {
        foreach ($control in @($hip71Control, $hip72Control)) {
            if ($null -eq $control) { continue }
            try {
                Stop-OllamaModel -Base $control.Base -Model $Model
            } catch {
                $cleanupFailures.Add(
                    "Failed to unload $Model from $($control.Base): " +
                    $_.Exception.Message
                ) | Out-Null
            }
            try {
                Stop-OllamaControl -Process $control.Process
            } catch {
                $cleanupFailures.Add(
                    "Failed to stop Ollama control PID $($control.Process.Id): " +
                    $_.Exception.Message
                ) | Out-Null
            }
        }
    }

    $productionVersionFinal = $null
    $productionEndpointFinal = $null
    try {
        $productionVersionFinal = Invoke-RestMethod `
            -Uri "$productionEndpoint/api/version" -TimeoutSec 10
        $productionEndpointFinal = Invoke-RestMethod `
            -Uri "$productionEndpoint/api/ps" -TimeoutSec 10
    } catch {
        $cleanupFailures.Add(
            "Production endpoint $productionEndpoint did not recover: " +
            $_.Exception.Message
        ) | Out-Null
    }

    $fatalFailures = @()
    if ($runFailure) {
        $fatalFailures += $runFailure.Exception.Message
    }
    if ($cleanupFailures.Count -gt 0) {
        $fatalFailures += @($cleanupFailures)
    }
    if ($fatalFailures.Count -gt 0) {
        throw ($fatalFailures -join '; ')
    }

    $moduleChecks = @($cycles.AllRequests | ForEach-Object {
        [pscustomobject]@{
            Phase = $_.Phase
            Pair = $_.Pair
            Position = $_.Position
            Arm = $_.Arm
            Endpoint = $_.Evidence.Endpoint
            RunnerPid = $_.Evidence.RunnerPid
            Model = $_.Evidence.Model
            ExpectedModel = $_.Evidence.ExpectedModel
            SizeVram = $_.Evidence.SizeVram
            Pass = $_.Evidence.Pass
            ModuleVerdict = $_.Evidence.ModuleVerdict
            Modules = @($_.Evidence.Modules)
        }
    })
    $result = [pscustomobject]@{
        PowershellVersion = $powershellVersion
        OllamaVersion = $productionVersion.version
        Model = $Model
        Context = $Context
        Predict = $Predict
        Warmups = $Warmups
        BaselineResult = $BaselineResult
        Hip71 = $hip71Summary
        Hip72 = $hip72Summary
        Comparison = $comparison
        PowershellComparison = $powershellComparison
        Runs = @($cycles.Runs)
        ModuleChecks = $moduleChecks
        ProductionEndpointFinal = $productionEndpointFinal
        ProductionVersionFinal = $productionVersionFinal.version
    }
    $paths = Write-OllamaBenchmarkReport -Result $result -OutDir $resolvedOutDir

    $gateFailures = @()
    if (@($moduleChecks | Where-Object { -not $_.Pass }).Count -gt 0) {
        $gateFailures += 'One or more Ollama module or GPU evidence checks failed'
    }
    $productionTestModels = @($productionEndpointFinal.models | Where-Object {
        $_.model -eq $Model -or $_.name -eq $Model
    })
    if ($productionTestModels.Count -gt 0) {
        $gateFailures += "Production endpoint retained benchmark model $Model"
    }
    if (-not $comparison.Pass) {
        $gateFailures += 'Ollama HIP 7.2 regression exceeds 5%'
    }
    if ($powershellComparison -and -not $powershellComparison.Pass) {
        $gateFailures += 'PowerShell 7.7.1 Ollama regression exceeds 5%'
    }
    if ($gateFailures.Count -gt 0) {
        throw ($gateFailures -join '; ') + "; results: $($paths.Json)"
    }

    return [pscustomobject]@{
        Result = $result
        Json = $paths.Json
        Markdown = $paths.Markdown
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-HipOllamaBenchmark `
        -Model $Model -Context $Context -Predict $Predict `
        -Warmups $Warmups -Runs $Runs `
        -Hip71Root $Hip71Root -Hip72Root $Hip72Root `
        -Hip71Port $Hip71Port -Hip72Port $Hip72Port `
        -BaselineResult $BaselineResult -OutDir $OutDir
}
