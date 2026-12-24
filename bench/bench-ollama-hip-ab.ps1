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
    [string]$OutDir = '',
    [switch]$ReleaseGate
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
        Median = $median
        Mean = ($values | Measure-Object -Average).Average
        Min = $values[0]
        Max = $values[-1]
        Runs = $values.Count
    }
}

function Compare-BenchmarkArms {
    param(
        [Parameter(Mandatory)][object]$ControlMedian,
        [Parameter(Mandatory)][object]$CandidateMedian,
        [object]$MinimumRatio = '0.95'
    )
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $toDecimal = {
        param(
            [Parameter(Mandatory)][object]$Value,
            [Parameter(Mandatory)][string]$Name
        )
        $text = if ($Value -is [double]) {
            ([double]$Value).ToString('R', $culture)
        } elseif ($Value -is [single]) {
            ([single]$Value).ToString('R', $culture)
        } elseif ($Value -is [IFormattable]) {
            ([IFormattable]$Value).ToString($null, $culture)
        } else {
            [string]$Value
        }
        [decimal]$parsed = 0
        if (-not [decimal]::TryParse(
                $text,
                [Globalization.NumberStyles]::Float,
                $culture,
                [ref]$parsed
            )) {
            throw "$Name must be a finite decimal value: $Value"
        }
        return $parsed
    }
    [decimal]$control = & $toDecimal $ControlMedian 'ControlMedian'
    [decimal]$candidate = & $toDecimal $CandidateMedian 'CandidateMedian'
    [decimal]$minimumRatio = & $toDecimal $MinimumRatio 'MinimumRatio'
    [decimal]$ratio = if ($control -gt 0) { $candidate / $control } else { 0 }
    return [pscustomobject]@{
        Pass = $control -gt 0 -and $candidate -ge ($control * $minimumRatio)
        Ratio = [double][math]::Round($ratio, 4)
        DeltaPercent = [double][math]::Round(($ratio - 1) * 100, 2)
        MinimumRatio = [double]$minimumRatio
    }
}

function Test-OllamaHipModules {
    param(
        [Parameter(Mandatory)][string]$OllamaExecutable,
        [Parameter(Mandatory)][object[]]$Modules
    )
    if ([string]::IsNullOrWhiteSpace($OllamaExecutable) -or
        -not [IO.Path]::IsPathRooted($OllamaExecutable)) {
        throw "Ollama executable path must be absolute: $OllamaExecutable"
    }
    $bundleRoot = Join-Path (Split-Path -Parent $OllamaExecutable) `
        'lib\ollama\rocm_v7_1'
    $bundleRoot = [IO.Path]::GetFullPath($bundleRoot).TrimEnd('\')
    $compute = @($Modules | Where-Object {
        $_.ModuleName -match '^(ggml-hip|libhipblas|libhipblaslt|rocblas)\.dll$'
    })
    [string[]]$missing = @(
        @('ggml-hip.dll','libhipblas.dll','libhipblaslt.dll','rocblas.dll') |
            Where-Object { $name = $_; -not ($compute.ModuleName -contains $name) }
    )
    $wrong = @($compute | Where-Object {
        $expected = [IO.Path]::GetFullPath(
            (Join-Path $bundleRoot $_.ModuleName)
        )
        $actual = try {
            [IO.Path]::GetFullPath([string]$_.FileName)
        } catch {
            ''
        }
        -not [string]::Equals(
            $actual,
            $expected,
            [StringComparison]::OrdinalIgnoreCase
        )
    })
    $driver = @($Modules | Where-Object { $_.ModuleName -eq 'amdhip64_7.dll' })
    $systemDriver = Join-Path $env:SystemRoot 'System32\amdhip64_7.dll'
    $bundledDriver = Join-Path $bundleRoot 'amdhip64_7.dll'
    $driverUnexpected = @($driver | Where-Object {
        $actual = try {
            [IO.Path]::GetFullPath([string]$_.FileName)
        } catch {
            ''
        }
        -not [string]::Equals(
            $actual,
            $systemDriver,
            [StringComparison]::OrdinalIgnoreCase
        ) -and -not [string]::Equals(
            $actual,
            $bundledDriver,
            [StringComparison]::OrdinalIgnoreCase
        )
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
        ExpectedBundleRoot = $bundleRoot
    }
}

function Assert-OllamaVersion {
    param(
        [Parameter(Mandatory)][object]$Response,
        [Parameter(Mandatory)][string]$Endpoint
    )
    $expected = '0.40.25'
    $actual = [string]$Response.version
    if ($actual -cne $expected) {
        throw (
            "Ollama identity at $Endpoint must be $expected; got " +
            "'$actual'."
        )
    }

    [pscustomobject]@{
        Success = $true
        Endpoint = $Endpoint
        ExpectedVersion = $expected
        Version = $actual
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

function Get-OllamaPortListeners {
    param([Parameter(Mandatory)][int]$Port)
    @(
        Get-NetTCPConnection -ErrorAction Stop | Where-Object {
            $_.State -eq 'Listen' -and [int]$_.LocalPort -eq $Port
        }
    )
}

function Assert-OllamaPortAvailable {
    param([Parameter(Mandatory)][int]$Port)
    $listeners = @(Get-OllamaPortListeners -Port $Port)
    if ($listeners.Count -gt 0) {
        $owners = @(
            $listeners | Select-Object -ExpandProperty OwningProcess -Unique |
                Sort-Object
        )
        throw (
            "Ollama spare port $Port is unavailable; listener PID " +
            ($owners -join ', ')
        )
    }

    [pscustomobject]@{
        Success = $true
        Port = $Port
        ListenerProcessIds = @()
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
        $listeners = @(Get-OllamaPortListeners -Port $Port)
        if ($listeners.Count -gt 0) {
            $owners = @(
                $listeners |
                    Select-Object -ExpandProperty OwningProcess -Unique
            )
            if ($owners.Count -ne 1 -or
                [int]$owners[0] -ne [int]$Process.Id) {
                throw (
                    "Ollama listener on port $Port is owned by PID " +
                    ($owners -join ', ') +
                    "; expected control PID $($Process.Id)"
                )
            }
            try {
                $response = Invoke-RestMethod `
                    "http://127.0.0.1:$Port/api/version" -TimeoutSec 2
                return $response
            } catch {
                Start-Sleep -Milliseconds 500
                continue
            }
        }
        Start-Sleep -Milliseconds 500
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
    Assert-OllamaPortAvailable -Port $Port | Out-Null
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $ollamaExecutable =
        Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'
    if (-not (Test-Path -LiteralPath $ollamaExecutable -PathType Leaf)) {
        throw "Ollama executable not found: $ollamaExecutable"
    }
    $psi.FileName = $ollamaExecutable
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
        $version = Wait-OllamaHealthy -Port $Port -Process $process
        Assert-OllamaVersion -Response $version `
            -Endpoint "http://127.0.0.1:$Port" | Out-Null
    } catch {
        $failures = [Collections.Generic.List[string]]::new()
        $failures.Add("Ollama health failure: $($_.Exception.Message)")
        try {
            Stop-OllamaControl -Process $process
        } catch {
            $failures.Add(
                "Ollama health cleanup failure: $($_.Exception.Message)"
            )
        }
        throw ($failures -join '; ')
    }
    return [pscustomobject]@{
        Process = $process
        Base = "http://127.0.0.1:$Port"
        OllamaVersion = [string]$version.version
        ExecutablePath = $ollamaExecutable
    }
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
    $requestClock = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-RestMethod "$Base/api/generate" -Method Post -Body $body `
        -ContentType 'application/json' -TimeoutSec 300
    $requestClock.Stop()
    [long]$evalCount = $r.eval_count
    [long]$evalDuration = $r.eval_duration
    [long]$totalDuration = $r.total_duration
    if ($evalCount -ne $Predict) {
        throw (
            "Ollama EvalCount $evalCount must equal Predict $Predict"
        )
    }
    if ($evalDuration -le 0) {
        throw "Ollama response has invalid eval_duration: $evalDuration"
    }
    if ($totalDuration -lt $evalDuration) {
        throw (
            "Ollama response total_duration $totalDuration is less than " +
            "eval_duration $evalDuration"
        )
    }
    return [pscustomobject]@{
        TokensPerSec = [double]$evalCount / ([double]$evalDuration / 1e9)
        EvalCount = $evalCount
        Predict = $Predict
        EvalMs = [double]$evalDuration / 1e6
        LoadMs = [double]$r.load_duration / 1e6
        TotalWallMs = [double]$totalDuration / 1e6
        RestWallMs = [double]($totalDuration - $evalDuration) / 1e6
        RequestWallMs = $requestClock.Elapsed.TotalMilliseconds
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
        [string]$Model = 'glm-ocr:q8_0',
        [int]$Warmups = 1,
        [int]$Runs = 7,
        [int]$Context = 2048,
        [int]$Predict = 128,
        [AllowEmptyString()][string]$BaselineResult = '',
        [switch]$ReleaseGate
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
    if ($ReleaseGate) {
        if ($Model -cne 'glm-ocr:q8_0') {
            throw (
                "Release gate requires model 'glm-ocr:q8_0'; got '$Model'"
            )
        }
        if ($Context -ne 2048) {
            throw "Release gate requires Context 2048; got $Context"
        }
        if ($Predict -ne 128) {
            throw "Release gate requires Predict 128; got $Predict"
        }
        if ($Warmups -ne 1) {
            throw "Release gate requires warmup count 1; got $Warmups"
        }
        if ($Runs -ne 7) {
            throw "Release gate requires exactly 7 pairs; got $Runs"
        }
        if ([string]::IsNullOrWhiteSpace($BaselineResult)) {
            throw 'Release gate requires a PowerShell 7.6.11 baseline result'
        }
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
        [Parameter(Mandatory)][string]$Model,
        [Parameter(Mandatory)][string]$OllamaExecutable,
        [Parameter(Mandatory)][string]$OllamaVersion
    )
    if ($Base -eq 'http://127.0.0.1:11434') {
        throw 'Production endpoint http://127.0.0.1:11434 cannot be used for benchmark evidence'
    }
    $runner = Get-OllamaRunnerModules -ParentProcessId $ParentProcessId
    $moduleVerdict = Test-OllamaHipModules `
        -OllamaExecutable $OllamaExecutable -Modules $runner.Modules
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
    $identityPass = $OllamaVersion -ceq '0.40.25' -and
        -not [string]::IsNullOrWhiteSpace($OllamaExecutable)
    return [pscustomobject]@{
        Pass = $moduleVerdict.Pass -and $modelPass -and $identityPass
        Endpoint = $Base
        ParentProcessId = $ParentProcessId
        RunnerPid = $runner.RunnerPid
        Model = if ($null -ne $modelState) {
            if ($modelState.name) { $modelState.name } else { $modelState.model }
        } else {
            ''
        }
        ExpectedModel = $Model
        OllamaVersion = $OllamaVersion
        ExecutablePath = $OllamaExecutable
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
        -Base $Control.Base -ParentProcessId $Control.Process.Id `
        -Model $Model -OllamaExecutable $Control.ExecutablePath `
        -OllamaVersion $Control.OllamaVersion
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
        Predict = $metrics.Predict
        EvalMs = $metrics.EvalMs
        LoadMs = $metrics.LoadMs
        TotalWallMs = $metrics.TotalWallMs
        RestWallMs = $metrics.RestWallMs
        RequestWallMs = $metrics.RequestWallMs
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

function Assert-HipBenchmarkResultContract {
    param(
        [Parameter(Mandatory)][object]$Result,
        [switch]$RequirePowershellComparison,
        [AllowEmptyString()][string]$RequiredPowershellVersion = ''
    )
    if ($RequirePowershellComparison -and
        [string]::IsNullOrWhiteSpace($RequiredPowershellVersion)) {
        $RequiredPowershellVersion = '7.7.1'
    }
    $metadata = @(
        'PowershellVersion',
        'OllamaVersion',
        'Model',
        'Context',
        'Predict',
        'Warmups',
        'Hip71',
        'Hip72',
        'Comparison',
        'WarmupRuns',
        'Runs',
        'AllRequests',
        'ModuleChecks',
        'ProductionVersionInitial',
        'ProductionVersionFinal',
        'ProductionEndpointFinal'
    )
    foreach ($name in $metadata) {
        if ($null -eq $Result.PSObject.Properties[$name]) {
            throw "Release-gate result has no complete $name metadata"
        }
    }
    if ($Result.OllamaVersion -cne '0.40.25' -or
        $Result.ProductionVersionInitial -cne '0.40.25' -or
        $Result.ProductionVersionFinal -cne '0.40.25') {
        throw (
            'Release-gate result has incomplete Ollama 0.40.25 identity ' +
            'metadata'
        )
    }
    $comparisonRole = if ($RequiredPowershellVersion -ceq '7.6.11') {
        'baseline'
    } else {
        'candidate'
    }
    foreach ($name in @('Pass', 'Ratio', 'DeltaPercent', 'MinimumRatio')) {
        if ($null -eq $Result.Comparison -or
            $null -eq $Result.Comparison.PSObject.Properties[$name]) {
            throw (
                "Release-gate $comparisonRole HIP comparison $name " +
                'metadata is incomplete'
            )
        }
    }
    $recalculatedComparison = Compare-BenchmarkArms `
        -ControlMedian $Result.Hip71.Median `
        -CandidateMedian $Result.Hip72.Median `
        -MinimumRatio '0.95'
    if (-not $recalculatedComparison.Pass) {
        throw (
            "Release-gate $comparisonRole HIP comparison must PASS when " +
            'recalculated from Hip71/Hip72 medians at 0.95'
        )
    }
    foreach ($name in @('Pass', 'Ratio', 'DeltaPercent', 'MinimumRatio')) {
        $expected = $recalculatedComparison.$name
        $actual = $Result.Comparison.$name
        $matches = if ($name -eq 'Pass') {
            $actual -is [bool] -and [bool]$actual -eq [bool]$expected
        } else {
            [Convert]::GetTypeCode($actual) -in @(
                [TypeCode]::SByte,
                [TypeCode]::Byte,
                [TypeCode]::Int16,
                [TypeCode]::UInt16,
                [TypeCode]::Int32,
                [TypeCode]::UInt32,
                [TypeCode]::Int64,
                [TypeCode]::UInt64,
                [TypeCode]::Single,
                [TypeCode]::Double,
                [TypeCode]::Decimal
            ) -and
                [double]$actual -ceq [double]$expected
        }
        if (-not $matches) {
            throw (
                "Release-gate $comparisonRole HIP comparison $name " +
                'metadata is inconsistent with Hip71/Hip72 medians and 0.95; ' +
                'comparison must PASS'
            )
        }
    }
    if ($Result.Model -cne 'glm-ocr:q8_0' -or
        [int]$Result.Context -ne 2048 -or
        [int]$Result.Predict -ne 128 -or
        [int]$Result.Warmups -ne 1) {
        throw (
            'Release-gate result metadata is not the required ' +
            'glm-ocr:q8_0 2K/128 one-warmup protocol'
        )
    }
    if (-not [string]::IsNullOrWhiteSpace($RequiredPowershellVersion) -and
        [string]$Result.PowershellVersion -cne $RequiredPowershellVersion) {
        throw (
            "Release-gate requires a PowerShell $RequiredPowershellVersion " +
            "$comparisonRole; got '$($Result.PowershellVersion)'"
        )
    }
    if ([int]$Result.Hip71.Runs -ne 7 -or
        [int]$Result.Hip72.Runs -ne 7) {
        throw 'Release-gate result must contain exactly 7 pairs per arm'
    }
    if ([double]$Result.Hip71.Median -le 0 -or
        [double]$Result.Hip72.Median -le 0) {
        throw 'Release-gate result medians must be positive'
    }
    if (@($Result.WarmupRuns).Count -ne 2 -or
        @($Result.Runs).Count -ne 14 -or
        @($Result.AllRequests).Count -ne 16) {
        throw (
            'Release-gate result must contain complete evidence for exactly ' +
            '16 requests'
        )
    }
    if (@($Result.ModuleChecks).Count -ne 16) {
        throw (
            'Release-gate result must contain 16 complete module checks'
        )
    }
    if ($null -eq $Result.ProductionEndpointFinal.PSObject.Properties[
            'models'
        ] -or @($Result.ProductionEndpointFinal.models | Where-Object {
            $_.model -eq $Result.Model -or $_.name -eq $Result.Model
        }).Count -gt 0) {
        throw (
            'Release-gate production endpoint evidence is incomplete or ' +
            'retained the benchmark model'
        )
    }
    $warmupRows = @($Result.WarmupRuns)
    $measuredRows = @($Result.Runs)
    if (@($warmupRows | Where-Object Arm -eq 'Hip71').Count -ne 1 -or
        @($warmupRows | Where-Object Arm -eq 'Hip72').Count -ne 1 -or
        @($measuredRows | Where-Object Arm -eq 'Hip71').Count -ne 7 -or
        @($measuredRows | Where-Object Arm -eq 'Hip72').Count -ne 7) {
        throw 'Release-gate result does not contain balanced arm evidence'
    }
    for ($pair = 1; $pair -le 7; $pair++) {
        $pairRows = @($measuredRows | Where-Object Pair -eq $pair)
        if ($pairRows.Count -ne 2 -or
            @($pairRows.Position | Sort-Object -Unique).Count -ne 2 -or
            @($pairRows.Arm | Sort-Object -Unique).Count -ne 2) {
            throw "Release-gate pair $pair is not complete"
        }
    }

    $requestMetadata = @(
        'Phase', 'Pair', 'Position', 'Arm', 'Endpoint', 'ControlProcessId',
        'Seed', 'TokensPerSec', 'EvalCount', 'EvalMs', 'LoadMs',
        'TotalWallMs', 'RestWallMs', 'RequestWallMs', 'Evidence'
    )
    $requestIndex = 0
    foreach ($request in @($Result.AllRequests)) {
        $requestIndex++
        foreach ($name in $requestMetadata) {
            if ($null -eq $request.PSObject.Properties[$name]) {
                throw (
                    "Release-gate request $requestIndex $name must be complete"
                )
            }
        }
        if ([int]$request.EvalCount -ne 128 -or
            [int]$request.ControlProcessId -le 0 -or
            [double]$request.TokensPerSec -le 0 -or
            [double]$request.TotalWallMs -le 0 -or
            [double]$request.RestWallMs -lt 0 -or
            [double]$request.RequestWallMs -le 0) {
            throw (
                "Release-gate request $requestIndex has invalid complete " +
                'metrics'
            )
        }
        $evidence = $request.Evidence
        foreach ($name in @(
            'Pass', 'Endpoint', 'RunnerPid', 'Model', 'ExpectedModel',
            'SizeVram', 'OllamaVersion', 'ExecutablePath',
            'ModuleVerdict', 'Modules'
        )) {
            if ($null -eq $evidence.PSObject.Properties[$name]) {
                throw (
                    "Release-gate request $requestIndex evidence $name " +
                    'must be complete'
                )
            }
        }
        if ($evidence.Pass -ne $true -or
            $evidence.Model -cne 'glm-ocr:q8_0' -or
            $evidence.ExpectedModel -cne 'glm-ocr:q8_0' -or
            [long]$evidence.SizeVram -le 0 -or
            $evidence.OllamaVersion -cne '0.40.25' -or
            [string]::IsNullOrWhiteSpace(
                [string]$evidence.ExecutablePath
            ) -or
            $evidence.ModuleVerdict.Pass -ne $true -or
            @($evidence.Modules).Count -eq 0) {
            throw (
                "Release-gate request $requestIndex evidence is incomplete"
            )
        }
        if ($evidence.Endpoint -cne $request.Endpoint) {
            throw (
                "Release-gate request $requestIndex endpoint evidence " +
                'does not match the request'
            )
        }
    }

    foreach ($check in @($Result.ModuleChecks)) {
        foreach ($name in @(
            'Phase', 'Pair', 'Position', 'Arm', 'Endpoint', 'RunnerPid',
            'Model', 'ExpectedModel', 'SizeVram', 'OllamaVersion',
            'ExecutablePath', 'Pass', 'ModuleVerdict', 'Modules'
        )) {
            if ($null -eq $check.PSObject.Properties[$name]) {
                throw (
                    "Release-gate module check $name must be complete"
                )
            }
        }
        if ($check.Pass -ne $true -or
            $check.ModuleVerdict.Pass -ne $true -or
            $check.OllamaVersion -cne '0.40.25') {
            throw 'Release-gate module checks are not complete'
        }
    }

    if ($RequirePowershellComparison) {
        if ([string]::IsNullOrWhiteSpace(
                [string]$Result.BaselineResult
            ) -or $null -eq $Result.PowershellComparison -or
            [string]$Result.PowershellComparison.BaselinePowerShellVersion `
                -cne '7.6.11') {
            throw (
                'Release-gate requires a complete PowerShell 7.6.11 baseline'
            )
        }
    }

    [pscustomobject]@{
        Success = $true
        RequestCount = @($Result.AllRequests).Count
        ModuleCheckCount = @($Result.ModuleChecks).Count
    }
}

function Get-PowerShellBenchmarkComparison {
    param(
        [AllowEmptyString()][string]$BaselineResult = '',
        [Parameter(Mandatory)][string]$CurrentPowerShellVersion,
        [Parameter(Mandatory)][object]$CandidateMedian,
        [switch]$ReleaseGate
    )
    if ([string]::IsNullOrWhiteSpace($BaselineResult)) {
        return $null
    }
    if (-not (Test-Path -LiteralPath $BaselineResult -PathType Leaf)) {
        throw "Baseline result does not exist: $BaselineResult"
    }
    $baseline = Get-Content -LiteralPath $BaselineResult -Raw | ConvertFrom-Json
    if ($ReleaseGate) {
        Assert-HipBenchmarkResultContract -Result $baseline `
            -RequiredPowershellVersion '7.6.11' | Out-Null
    }
    $baselineVersion = [string]$baseline.PowershellVersion
    if ([string]::IsNullOrWhiteSpace($baselineVersion)) {
        throw "Baseline result has no PowershellVersion: $BaselineResult"
    }
    if ($ReleaseGate -and $baselineVersion -cne '7.6.11') {
        throw "Release gate requires a PowerShell 7.6.11 baseline: $BaselineResult"
    }
    if ($ReleaseGate -and $CurrentPowerShellVersion -cne '7.7.1') {
        throw (
            'Release gate requires a PowerShell 7.7.1 candidate; got ' +
            "'$CurrentPowerShellVersion'"
        )
    }
    if ($baselineVersion -eq $CurrentPowerShellVersion) {
        throw "Baseline must use a different PowerShell version: $BaselineResult"
    }
    if ($null -eq $baseline.Hip72 -or $null -eq $baseline.Hip72.Median) {
        throw "Baseline result has no HIP 7.2 median: $BaselineResult"
    }
    $comparison = Compare-BenchmarkArms `
        -ControlMedian $baseline.Hip72.Median `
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
    $hip71Median = [math]::Round([double]$Result.Hip71.Median, 2)
    $hip71Mean = [math]::Round([double]$Result.Hip71.Mean, 2)
    $hip71Min = [math]::Round([double]$Result.Hip71.Min, 2)
    $hip71Max = [math]::Round([double]$Result.Hip71.Max, 2)
    $hip72Median = [math]::Round([double]$Result.Hip72.Median, 2)
    $hip72Mean = [math]::Round([double]$Result.Hip72.Mean, 2)
    $hip72Min = [math]::Round([double]$Result.Hip72.Min, 2)
    $hip72Max = [math]::Round([double]$Result.Hip72.Max, 2)
    $lines = @(
        '# Ollama HIP 7.1 / 7.2 A/B benchmark',
        '',
        "- PowerShell: **$($Result.PowershellVersion)**",
        "- Ollama: **$($Result.OllamaVersion)**",
        "- Model: **$($Result.Model)**",
        "- Context / predict: **$($Result.Context)** / **$($Result.Predict)**",
        "- Release gate: **$(if ($Result.ReleaseGate) { 'STRICT' } else { 'standard' })**",
        "- HIP regression floor: **$minimumRatio%**",
        '',
        '| Arm | Runs | Median tok/s | Mean tok/s | Min tok/s | Max tok/s | Delta vs HIP 7.1 | Module paths |',
        '|---|---:|---:|---:|---:|---:|---:|---|',
        "| HIP 7.1 | $($Result.Hip71.Runs) | $hip71Median | $hip71Mean | $hip71Min | $hip71Max | - | $hip71Verdict ($hip71PassedCount/$hip71CheckCount) |",
        "| HIP 7.2 | $($Result.Hip72.Runs) | $hip72Median | $hip72Mean | $hip72Min | $hip72Max | $delta% | $hip72Verdict ($hip72PassedCount/$hip72CheckCount) |",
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
        '- Module paths require every compute DLL under the launched Ollama executable''s canonical `lib\ollama\rocm_v7_1`.',
        '- Raw request total, rest, and measured wall time are recorded in `results.json`.',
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
        [string]$OutDir = '',
        [switch]$ReleaseGate
    )
    $productionEndpoint = 'http://127.0.0.1:11434'
    Test-HipBenchmarkConfiguration `
        -Hip71Port $Hip71Port -Hip72Port $Hip72Port `
        -Model $Model -Warmups $Warmups -Runs $Runs `
        -Context $Context -Predict $Predict `
        -BaselineResult $BaselineResult -ReleaseGate:$ReleaseGate
    foreach ($root in @($Hip71Root, $Hip72Root)) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) {
            throw "HIP root does not exist: $root"
        }
    }
    $modelRoot = Get-OllamaModelRoot
    $powershellVersion = $PSVersionTable.PSVersion.ToString()
    if ($ReleaseGate) {
        if (-not (Test-Path -LiteralPath $BaselineResult -PathType Leaf)) {
            throw (
                "Release-gate PowerShell 7.6.11 baseline result does not " +
                "exist: $BaselineResult"
            )
        }
        $releaseBaseline = Get-Content -LiteralPath $BaselineResult -Raw |
            ConvertFrom-Json
        Assert-HipBenchmarkResultContract -Result $releaseBaseline `
            -RequiredPowershellVersion '7.6.11' | Out-Null
        if ($powershellVersion -cne '7.7.1') {
            throw (
                'Release gate requires a PowerShell 7.7.1 candidate; got ' +
                "'$powershellVersion'"
            )
        }
        if ([string]$releaseBaseline.PowershellVersion -ceq
            $powershellVersion) {
            throw (
                "Release gate requires a different PowerShell 7.6.11 " +
                "baseline than candidate $powershellVersion"
            )
        }
    }
    $resolvedOutDir = if ([string]::IsNullOrWhiteSpace($OutDir)) {
        Join-Path $PSScriptRoot (
            "results\hip-ab-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        )
    } else {
        $OutDir
    }
    foreach ($port in @($Hip71Port, $Hip72Port)) {
        Assert-OllamaPortAvailable -Port $port | Out-Null
    }
    $productionVersionResponse = Invoke-RestMethod `
        -Uri "$productionEndpoint/api/version" -TimeoutSec 10
    $productionVersion = Assert-OllamaVersion `
        -Response $productionVersionResponse -Endpoint $productionEndpoint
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
            -CandidateMedian $hip72Summary.Median `
            -ReleaseGate:$ReleaseGate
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
        $productionVersionFinal = Assert-OllamaVersion `
            -Response $productionVersionFinal -Endpoint $productionEndpoint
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
            ExecutablePath = $_.Evidence.ExecutablePath
            OllamaVersion = $_.Evidence.OllamaVersion
            Pass = $_.Evidence.Pass
            ModuleVerdict = $_.Evidence.ModuleVerdict
            Modules = @($_.Evidence.Modules)
        }
    })
    $result = [pscustomobject]@{
        PowershellVersion = $powershellVersion
        OllamaVersion = $productionVersion.Version
        ReleaseGate = [bool]$ReleaseGate
        Model = $Model
        Context = $Context
        Predict = $Predict
        Warmups = $Warmups
        BaselineResult = $BaselineResult
        Hip71 = $hip71Summary
        Hip72 = $hip72Summary
        Comparison = $comparison
        PowershellComparison = $powershellComparison
        WarmupRuns = @($cycles.Warmups)
        Runs = @($cycles.Runs)
        AllRequests = @($cycles.AllRequests)
        ModuleChecks = $moduleChecks
        ProductionVersionInitial = $productionVersion.Version
        ProductionEndpointFinal = $productionEndpointFinal
        ProductionVersionFinal = $productionVersionFinal.Version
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
    if ($ReleaseGate) {
        try {
            Assert-HipBenchmarkResultContract -Result $result `
                -RequiredPowershellVersion '7.7.1' `
                -RequirePowershellComparison | Out-Null
        } catch {
            $gateFailures += (
                "Release-gate metadata/evidence contract failed: " +
                $_.Exception.Message
            )
        }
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
        -BaselineResult $BaselineResult -OutDir $OutDir `
        -ReleaseGate:$ReleaseGate
}
