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
            [pscustomobject]@{ ModuleName='ggml-hip.dll'; FileName='C:\Program Files\AMD\ROCm\7.2\bin\ggml-hip.dll' }
        )
        $result.Pass | Should -BeFalse
    }
}
