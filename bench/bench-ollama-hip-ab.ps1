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
    [decimal]$ratio = if ($ControlMedian -gt 0) { $CandidateMedian / $ControlMedian } else { 0 }
    return [pscustomobject]@{
        Pass = $ratio -ge $MinimumRatio
        Ratio = [double][math]::Round($ratio, 4)
        DeltaPercent = [double][math]::Round(($ratio - 1) * 100, 2)
        MinimumRatio = [double]$MinimumRatio
    }
}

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
            $failures += (
                "Failed to stop Ollama child PID ${processId}: " +
                $_.Exception.Message
            )
        }
    }

    $stopControl = -not $Process.HasExited
    if ($stopControl) {
        try {
            Stop-Process -Id $controlId -Force -ErrorAction Stop
        } catch {
            $failures += (
                "Failed to stop Ollama control PID ${controlId}: " +
                $_.Exception.Message
            )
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
