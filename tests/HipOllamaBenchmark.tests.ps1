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
        $function = Get-Command $Name -CommandType Function -ErrorAction Stop
        Set-Item -Path "function:script:$Name" -Value $function.ScriptBlock
    }

    function Install-FakeOllamaExecutable {
        $localAppData = Join-Path $TestDrive 'local-app-data'
        $ollamaDir = Join-Path $localAppData 'Programs\Ollama'
        New-Item -Path $ollamaDir -ItemType Directory -Force | Out-Null
        Copy-Item -LiteralPath $env:ComSpec `
            -Destination (Join-Path $ollamaDir 'ollama.exe')
        return $localAppData
    }

    function Get-ExitedTestProcess {
        $startInfo = [Diagnostics.ProcessStartInfo]::new()
        $startInfo.FileName = $env:ComSpec
        $startInfo.Arguments = '/d /c exit 0'
        $startInfo.UseShellExecute = $false
        $process = [Diagnostics.Process]::Start($startInfo)
        if (-not $process.WaitForExit(5000)) {
            $process.Kill()
            throw 'Test process did not exit'
        }
        return $process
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

    It 'averages the two middle values for an even run count' {
        Invoke-FunctionFromScript 'Get-BenchmarkSummary'
        $r = Get-BenchmarkSummary -Runs @(
            [pscustomobject]@{ TokensPerSec = 90 },
            [pscustomobject]@{ TokensPerSec = 100 },
            [pscustomobject]@{ TokensPerSec = 104 },
            [pscustomobject]@{ TokensPerSec = 110 }
        )
        $r.Median | Should -Be 102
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

    It 'passes the exact decimal threshold of 2.09 against 2.20' {
        Invoke-FunctionFromScript 'Compare-BenchmarkArms'
        $r = Compare-BenchmarkArms -ControlMedian 2.20 -CandidateMedian 2.09
        $r.Pass | Should -BeTrue
        $r.Ratio | Should -Be 0.95
    }

    It 'rejects 2.089 against 2.20 below the decimal threshold' {
        Invoke-FunctionFromScript 'Compare-BenchmarkArms'
        $r = Compare-BenchmarkArms -ControlMedian 2.20 -CandidateMedian 2.089
        $r.Pass | Should -BeFalse
        $r.Ratio | Should -Be 0.9495
    }
}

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
            [pscustomobject]@{ ModuleName='ggml-hip.dll'; FileName='C:\Program Files\AMD\ROCm\7.2\bin\ggml-hip.dll' },
            [pscustomobject]@{ ModuleName='libhipblas.dll'; FileName='C:\Ollama\lib\ollama\rocm_v7_1\libhipblas.dll' },
            [pscustomobject]@{ ModuleName='libhipblaslt.dll'; FileName='C:\Ollama\lib\ollama\rocm_v7_1\libhipblaslt.dll' },
            [pscustomobject]@{ ModuleName='rocblas.dll'; FileName='C:\Ollama\lib\ollama\rocm_v7_1\rocblas.dll' },
            [pscustomobject]@{ ModuleName='amdhip64_7.dll'; FileName='C:\Windows\System32\amdhip64_7.dll' }
        )
        $result.Pass | Should -BeFalse
        $result.Missing | Should -BeNullOrEmpty
        $result.WrongPaths | Should -Be @(
            'C:\Program Files\AMD\ROCm\7.2\bin\ggml-hip.dll'
        )
        $result.UnexpectedDriverPaths | Should -BeNullOrEmpty
    }

    It 'rejects modules when the required driver runtime is missing' {
        Invoke-FunctionFromScript 'Test-OllamaHipModules'
        $result = Test-OllamaHipModules -Modules @(
            [pscustomobject]@{ ModuleName='ggml-hip.dll'; FileName='C:\Ollama\lib\ollama\rocm_v7_1\ggml-hip.dll' },
            [pscustomobject]@{ ModuleName='libhipblas.dll'; FileName='C:\Ollama\lib\ollama\rocm_v7_1\libhipblas.dll' },
            [pscustomobject]@{ ModuleName='libhipblaslt.dll'; FileName='C:\Ollama\lib\ollama\rocm_v7_1\libhipblaslt.dll' },
            [pscustomobject]@{ ModuleName='rocblas.dll'; FileName='C:\Ollama\lib\ollama\rocm_v7_1\rocblas.dll' }
        )
        $result.Pass | Should -BeFalse
        $result.Missing | Should -BeNullOrEmpty
        $result.WrongPaths | Should -BeNullOrEmpty
        $result.UnexpectedDriverPaths | Should -BeNullOrEmpty
    }
}

Describe 'Ollama control process lifecycle' {
    It 'inherits output streams without redirecting pipes' {
        Invoke-FunctionFromScript 'Copy-OllamaEnvironment'
        Invoke-FunctionFromScript 'Wait-OllamaHealthy'
        Invoke-FunctionFromScript 'Start-OllamaControl'
        $localAppData = Install-FakeOllamaExecutable
        $previousLocalAppData = $env:LOCALAPPDATA
        $control = $null
        Mock Wait-OllamaHealthy {}

        try {
            $env:LOCALAPPDATA = $localAppData
            $control = Start-OllamaControl -HipRoot 'C:\ROCm\7.1' `
                -Port 43117 -ModelRoot 'C:\OllamaModels'

            $control.Process.StartInfo.UseShellExecute | Should -BeFalse
            $control.Process.StartInfo.RedirectStandardOutput | Should -BeFalse
            $control.Process.StartInfo.RedirectStandardError | Should -BeFalse
        } finally {
            $env:LOCALAPPDATA = $previousLocalAppData
            if ($control -and -not $control.Process.HasExited) {
                $control.Process.Kill()
                $control.Process.WaitForExit(5000) | Out-Null
            }
        }
    }

    It 'cleans the started control and rethrows its original health failure' {
        Invoke-FunctionFromScript 'Copy-OllamaEnvironment'
        Invoke-FunctionFromScript 'Wait-OllamaHealthy'
        Invoke-FunctionFromScript 'Stop-OllamaControl'
        Invoke-FunctionFromScript 'Start-OllamaControl'
        $localAppData = Install-FakeOllamaExecutable
        $previousLocalAppData = $env:LOCALAPPDATA
        $capture = @{}
        Mock Wait-OllamaHealthy {
            $capture.HealthProcess = $Process
            throw 'sentinel health failure'
        }
        Mock Stop-OllamaControl {
            $capture.StopProcess = $Process
            throw 'sentinel cleanup failure'
        }

        try {
            $env:LOCALAPPDATA = $localAppData
            {
                Start-OllamaControl -HipRoot 'C:\ROCm\7.1' `
                    -Port 43118 -ModelRoot 'C:\OllamaModels'
            } | Should -Throw -ExpectedMessage '*sentinel health failure*'

            Should -Invoke Stop-OllamaControl -Times 1 -Exactly
            $capture.StopProcess.Id | Should -Be $capture.HealthProcess.Id
        } finally {
            $env:LOCALAPPDATA = $previousLocalAppData
            if ($capture.HealthProcess -and
                -not $capture.HealthProcess.HasExited) {
                $capture.HealthProcess.Kill()
                $capture.HealthProcess.WaitForExit(5000) | Out-Null
            }
        }
    }

    It 'cleans an existing child after the control parent has exited' {
        Invoke-FunctionFromScript 'Stop-OllamaControl'
        $parent = Get-ExitedTestProcess
        $childId = 431190
        Mock Get-CimInstance {
            [pscustomobject]@{
                ParentProcessId = $parent.Id
                ProcessId = $childId
            }
        }
        Mock Stop-Process {}
        Mock Wait-Process {}
        Mock Get-Process { $null }

        Stop-OllamaControl -Process $parent

        Should -Invoke Get-CimInstance -Times 1 -Exactly
        Should -Invoke Stop-Process -Times 1 -Exactly -ParameterFilter {
            $Id -eq $childId -and $Force
        }
        Should -Invoke Stop-Process -Times 0 -Exactly -ParameterFilter {
            $Id -eq $parent.Id
        }
        Should -Invoke Wait-Process -Times 1 -Exactly -ParameterFilter {
            $Id -eq $childId -and $Timeout -eq 10
        }
        Should -Invoke Get-Process -Times 1 -Exactly -ParameterFilter {
            $Id -eq $childId
        }
    }

    It 'throws when a control child cannot be killed' {
        Invoke-FunctionFromScript 'Stop-OllamaControl'
        $parent = Get-ExitedTestProcess
        $childId = 431191
        Mock Get-CimInstance {
            [pscustomobject]@{
                ParentProcessId = $parent.Id
                ProcessId = $childId
            }
        }
        Mock Stop-Process { throw 'sentinel kill failure' }
        Mock Wait-Process {}
        Mock Get-Process { $null }

        {
            Stop-OllamaControl -Process $parent
        } | Should -Throw -ExpectedMessage '*sentinel kill failure*'
    }

    It 'throws when a control child survives cleanup' {
        Invoke-FunctionFromScript 'Stop-OllamaControl'
        $parent = Get-ExitedTestProcess
        $childId = 431192
        Mock Get-CimInstance {
            [pscustomobject]@{
                ParentProcessId = $parent.Id
                ProcessId = $childId
            }
        }
        Mock Stop-Process {}
        Mock Wait-Process {}
        Mock Get-Process {
            if ($Id -eq $childId) {
                [pscustomobject]@{ Id = $childId }
            }
        }

        {
            Stop-OllamaControl -Process $parent
        } | Should -Throw -ExpectedMessage "*$childId*surviv*"
    }
}
