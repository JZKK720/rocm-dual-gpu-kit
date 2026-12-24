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

    function New-TestBenchmarkReportResult {
        return [pscustomobject]@{
            PowershellVersion = '7.6.11'
            OllamaVersion = '0.40.25'
            Model = 'glm-ocr:q8_0'
            Context = 2048
            Predict = 128
            Hip71 = [pscustomobject]@{
                Median = 100; Mean = 99; Min = 95; Max = 103; Runs = 7
            }
            Hip72 = [pscustomobject]@{
                Median = 98; Mean = 97; Min = 94; Max = 101; Runs = 7
            }
            Comparison = [pscustomobject]@{
                Pass = $true; Ratio = 0.98; DeltaPercent = -2; MinimumRatio = 0.95
            }
            PowershellComparison = $null
            ModuleChecks = @()
        }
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
        foreach ($propertyName in @(
            'Missing', 'WrongPaths', 'UnexpectedDriverPaths'
        )) {
            $diagnostics = $result.$propertyName
            ($null -eq $diagnostics) | Should -BeFalse
            ($diagnostics -is [string[]]) | Should -BeTrue
            $diagnostics.Count | Should -Be 0
        }
        $json = $result | ConvertTo-Json -Compress
        $json | Should -Match '"Missing":\[\]'
        $json | Should -Match '"WrongPaths":\[\]'
        $json | Should -Match '"UnexpectedDriverPaths":\[\]'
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
}

Describe 'Ollama HIP benchmark orchestration' {
            It 'defines a no-regression result and production-endpoint guard' {
                $text = Get-Content $BenchPath -Raw
                $text | Should -Match 'MinimumRatio'
                $text | Should -Match '0\.95'
                $text | Should -Match 'http://127\.0\.0\.1:11434'
                $text | Should -Match 'rocm_v7_1'
                $text | Should -Match 'summary\.md'
                $text | Should -Match 'BaselineResult'
            }

            It 'alternates the first arm in every seven-run A/B pair' {
                Invoke-FunctionFromScript 'Get-HipBenchmarkOrder'
                $order = @(Get-HipBenchmarkOrder -Runs 7)

                $order.Count | Should -Be 14
                ($order | Where-Object Arm -eq 'Hip72').Count | Should -Be 7
                ($order | Where-Object Arm -eq 'Hip71').Count | Should -Be 7
                ($order.Arm -join ',') | Should -Be (
                    'Hip72,Hip71,Hip71,Hip72,Hip72,Hip71,' +
                    'Hip71,Hip72,Hip72,Hip71,Hip71,Hip72,Hip72,Hip71'
                )
                ($order.Pair -join ',') | Should -Be (
                    '1,1,2,2,3,3,4,4,5,5,6,6,7,7'
                )
            }

            It 'rejects either isolated control on the production port' {
                Invoke-FunctionFromScript 'Test-HipBenchmarkConfiguration'

                {
                    Test-HipBenchmarkConfiguration -Hip71Port 11434 -Hip72Port 11437
                } | Should -Throw -ExpectedMessage '*production*11434*'
                {
                    Test-HipBenchmarkConfiguration -Hip71Port 11436 -Hip72Port 11434
                } | Should -Throw -ExpectedMessage '*production*11434*'
                {
                    Test-HipBenchmarkConfiguration -Hip71Port 11436 -Hip72Port 11436
                } | Should -Throw -ExpectedMessage '*distinct*'
                {
                    Test-HipBenchmarkConfiguration -Hip71Port 11436 -Hip72Port 11437
                } | Should -Not -Throw
            }

            It 'refuses to start an individual control on the production port' {
                Invoke-FunctionFromScript 'Copy-OllamaEnvironment'
                Invoke-FunctionFromScript 'Wait-OllamaHealthy'
                Invoke-FunctionFromScript 'Stop-OllamaControl'
                Invoke-FunctionFromScript 'Start-OllamaControl'
                $localAppData = Install-FakeOllamaExecutable
                $previousLocalAppData = $env:LOCALAPPDATA
                $capture = @{}
                Mock Wait-OllamaHealthy {}

                try {
                    $env:LOCALAPPDATA = $localAppData
                    {
                        $capture.Control = Start-OllamaControl `
                            -HipRoot 'C:\ROCm\7.1' -Port 11434 `
                            -ModelRoot 'C:\OllamaModels'
                    } | Should -Throw -ExpectedMessage '*production*11434*'
                } finally {
                    $env:LOCALAPPDATA = $previousLocalAppData
                    if ($capture.Control -and
                        -not $capture.Control.Process.HasExited) {
                        $capture.Control.Process.Kill()
                        $capture.Control.Process.WaitForExit(5000) | Out-Null
                    }
                }
            }

            It 'refuses generation and unload requests on the production endpoint' {
                Invoke-FunctionFromScript 'Invoke-OllamaGenerate'
                Invoke-FunctionFromScript 'Stop-OllamaModel'
                Mock Invoke-RestMethod {}

                {
                    Invoke-OllamaGenerate `
                        -Base 'http://127.0.0.1:11434' `
                        -Model 'glm-ocr:q8_0' -Context 2048 `
                        -Predict 128 -Seed 771001
                } | Should -Throw -ExpectedMessage '*production*11434*'
                {
                    Stop-OllamaModel `
                        -Base 'http://127.0.0.1:11434' `
                        -Model 'glm-ocr:q8_0'
                } | Should -Throw -ExpectedMessage '*production*11434*'
                Should -Invoke Invoke-RestMethod -Times 0 -Exactly
            }

            It 'discards warmups and keeps the measured order balanced' {
                Invoke-FunctionFromScript 'Get-HipBenchmarkOrder'
                Invoke-FunctionFromScript 'Invoke-OllamaGenerate'
                Invoke-FunctionFromScript 'Get-OllamaControlEvidence'
                Invoke-FunctionFromScript 'Invoke-OllamaBenchmarkRequest'
                Invoke-FunctionFromScript 'Invoke-OllamaBenchmarkCycle'
                $calls = [Collections.Generic.List[string]]::new()
                Mock Invoke-OllamaGenerate {
                    $calls.Add($Base)
                    [pscustomobject]@{
                        TokensPerSec = 100
                        EvalCount = 128
                        EvalMs = 1280
                        LoadMs = 20
                    }
                }
                Mock Get-OllamaControlEvidence {
                    [pscustomobject]@{
                        Endpoint = $Base
                        RunnerPid = $ParentProcessId
                        Model = $Model
                        SizeVram = 1024
                        ModuleVerdict = [pscustomobject]@{ Pass = $true }
                        Pass = $true
                    }
                }
                $hip71 = [pscustomobject]@{
                    Arm = 'Hip71'
                    Base = 'http://127.0.0.1:43171'
                    Process = [pscustomobject]@{ Id = 43171 }
                }
                $hip72 = [pscustomobject]@{
                    Arm = 'Hip72'
                    Base = 'http://127.0.0.1:43172'
                    Process = [pscustomobject]@{ Id = 43172 }
                }

                $result = Invoke-OllamaBenchmarkCycle `
                    -Hip71Control $hip71 -Hip72Control $hip72 `
                    -Model 'glm-ocr:q8_0' -Context 2048 -Predict 128 `
                    -Warmups 1 -Runs 2

                $result.AllRequests.Count | Should -Be 6
                $result.Runs.Count | Should -Be 4
                $result.Warmups.Count | Should -Be 2
                ($result.Runs.Arm -join ',') |
                    Should -Be 'Hip72,Hip71,Hip71,Hip72'
                ($calls -join ',') | Should -Be (
                    'http://127.0.0.1:43172,' +
                    'http://127.0.0.1:43171,' +
                    'http://127.0.0.1:43172,' +
                    'http://127.0.0.1:43171,' +
                    'http://127.0.0.1:43171,' +
                    'http://127.0.0.1:43172'
                )
                Should -Invoke Get-OllamaControlEvidence -Times 6 -Exactly
            }

            It 'alternates the starting arm across multiple warmup pairs' {
                Invoke-FunctionFromScript 'Get-HipBenchmarkOrder'
                Invoke-FunctionFromScript 'Invoke-OllamaGenerate'
                Invoke-FunctionFromScript 'Get-OllamaControlEvidence'
                Invoke-FunctionFromScript 'Invoke-OllamaBenchmarkRequest'
                Invoke-FunctionFromScript 'Invoke-OllamaBenchmarkCycle'
                $calls = [Collections.Generic.List[string]]::new()
                Mock Invoke-OllamaGenerate {
                    $calls.Add($Base)
                    [pscustomobject]@{
                        TokensPerSec = 100
                        EvalCount = 128
                        EvalMs = 1280
                        LoadMs = 20
                    }
                }
                Mock Get-OllamaControlEvidence {
                    [pscustomobject]@{
                        Endpoint = $Base
                        RunnerPid = $ParentProcessId
                        Model = $Model
                        SizeVram = 1024
                        ModuleVerdict = [pscustomobject]@{ Pass = $true }
                        Pass = $true
                    }
                }
                $hip71 = [pscustomobject]@{
                    Base = 'http://127.0.0.1:43171'
                    Process = [pscustomobject]@{ Id = 43171 }
                }
                $hip72 = [pscustomobject]@{
                    Base = 'http://127.0.0.1:43172'
                    Process = [pscustomobject]@{ Id = 43172 }
                }

                $result = Invoke-OllamaBenchmarkCycle `
                    -Hip71Control $hip71 -Hip72Control $hip72 `
                    -Model 'glm-ocr:q8_0' -Context 2048 -Predict 128 `
                    -Warmups 2 -Runs 0

                ($result.Warmups.Arm -join ',') |
                    Should -Be 'Hip72,Hip71,Hip71,Hip72'
            }

            It 'records runner, module, model, VRAM, and endpoint evidence' {
                Invoke-FunctionFromScript 'Get-OllamaRunnerModules'
                Invoke-FunctionFromScript 'Test-OllamaHipModules'
                Invoke-FunctionFromScript 'Get-OllamaControlEvidence'
                Mock Get-OllamaRunnerModules {
                    [pscustomobject]@{
                        RunnerPid = 43119
                        Modules = @(
                            [pscustomobject]@{
                                ModuleName = 'ggml-hip.dll'
                                FileName = 'C:\Ollama\lib\ollama\rocm_v7_1\ggml-hip.dll'
                            }
                        )
                    }
                }
                Mock Test-OllamaHipModules {
                    [pscustomobject]@{
                        Pass = $true
                        Missing = @()
                        WrongPaths = @()
                        UnexpectedDriverPaths = @()
                    }
                }
                Mock Invoke-RestMethod {
                    [pscustomobject]@{
                        models = @(
                            [pscustomobject]@{
                                name = 'glm-ocr:q8_0'
                                model = 'glm-ocr:q8_0'
                                size_vram = 987654321
                            }
                        )
                    }
                }

                $evidence = Get-OllamaControlEvidence `
                    -Base 'http://127.0.0.1:43119' `
                    -ParentProcessId 43118 `
                    -Model 'glm-ocr:q8_0'

                $evidence.Pass | Should -BeTrue
                $evidence.Endpoint | Should -Be 'http://127.0.0.1:43119'
                $evidence.RunnerPid | Should -Be 43119
                $evidence.Model | Should -Be 'glm-ocr:q8_0'
                $evidence.SizeVram | Should -Be 987654321
                $evidence.ModuleVerdict.Pass | Should -BeTrue
                Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
                    $Uri -eq 'http://127.0.0.1:43119/api/ps'
                }
            }

            It 'requires a different PowerShell version for an optional baseline' {
                Invoke-FunctionFromScript 'Compare-BenchmarkArms'
                Invoke-FunctionFromScript 'Get-PowerShellBenchmarkComparison'
                $baselinePath = Join-Path $TestDrive 'baseline.json'
                @{
                    PowershellVersion = '7.6.11'
                    Hip72 = @{ Median = 100 }
                } | ConvertTo-Json | Set-Content -LiteralPath $baselinePath

                {
                    Get-PowerShellBenchmarkComparison `
                        -BaselineResult $baselinePath `
                        -CurrentPowerShellVersion '7.6.11' `
                        -CandidateMedian 100
                } | Should -Throw -ExpectedMessage '*different PowerShell version*'

                $comparison = Get-PowerShellBenchmarkComparison `
                    -BaselineResult $baselinePath `
                    -CurrentPowerShellVersion '7.7.1' `
                    -CandidateMedian 95
                $comparison.Pass | Should -BeTrue
                $comparison.Ratio | Should -Be 0.95
                $comparison.BaselinePowerShellVersion | Should -Be '7.6.11'
            }

            It 'writes machine-readable and Markdown result contracts' {
                Invoke-FunctionFromScript 'Write-OllamaBenchmarkReport'
                $out = Join-Path $TestDrive 'hip-results'
                $result = [pscustomobject]@{
                    PowershellVersion = '7.6.11'
                    OllamaVersion = '0.40.25'
                    Model = 'glm-ocr:q8_0'
                    Context = 2048
                    Predict = 128
                    BaselineResult = ''
                    Hip71 = [pscustomobject]@{
                        Median = 100; Mean = 99; Min = 95; Max = 103; Runs = 7
                    }
                    Hip72 = [pscustomobject]@{
                        Median = 98; Mean = 97; Min = 94; Max = 101; Runs = 7
                    }
                    Comparison = [pscustomobject]@{
                        Pass = $true; Ratio = 0.98; DeltaPercent = -2; MinimumRatio = 0.95
                    }
                    PowershellComparison = $null
                    Runs = @()
                    ModuleChecks = @(
                        [pscustomobject]@{
                            Arm = 'Hip71'
                            Pass = $true
                            Endpoint = 'http://127.0.0.1:43171'
                        }
                        [pscustomobject]@{
                            Arm = 'Hip72'
                            Pass = $true
                            Endpoint = 'http://127.0.0.1:43172'
                        }
                    )
                    ProductionEndpointFinal = [pscustomobject]@{ models = @() }
                }

                $paths = Write-OllamaBenchmarkReport -Result $result -OutDir $out

                Test-Path -LiteralPath $paths.Json | Should -BeTrue
                Test-Path -LiteralPath $paths.Markdown | Should -BeTrue
                $json = Get-Content -LiteralPath $paths.Json -Raw | ConvertFrom-Json
                $json.PowershellVersion | Should -Be '7.6.11'
                $json.Model | Should -Be 'glm-ocr:q8_0'
                $markdown = Get-Content -LiteralPath $paths.Markdown -Raw
                $markdown | Should -Match '\| HIP 7\.1 \| 7 \| 100'
                $markdown | Should -Match '\| HIP 7\.2 \| 7 \| 98'
                $markdown | Should -Match 'Module paths'
                $markdown | Should -Match 'PASS'
            }

            It 'reports module paths independently from overall evidence' {
                Invoke-FunctionFromScript 'Write-OllamaBenchmarkReport'
                $out = Join-Path $TestDrive 'module-verdict-results'
                $result = New-TestBenchmarkReportResult
                $result.ModuleChecks = @(
                    [pscustomobject]@{
                        Arm = 'Hip71'
                        Pass = $false
                        Model = ''
                        ExpectedModel = 'glm-ocr:q8_0'
                        SizeVram = 0
                        ModuleVerdict = [pscustomobject]@{ Pass = $true }
                    }
                    [pscustomobject]@{
                        Arm = 'Hip72'
                        Pass = $true
                        Model = 'glm-ocr:q8_0'
                        ExpectedModel = 'glm-ocr:q8_0'
                        SizeVram = 1237665709
                        ModuleVerdict = [pscustomobject]@{ Pass = $false }
                    }
                )

                $paths = Write-OllamaBenchmarkReport -Result $result -OutDir $out

                $markdown = Get-Content -LiteralPath $paths.Markdown -Raw
                $markdown | Should -Match (
                    '\| HIP 7\.1 \| 7 \| 100 .* \| PASS \(1/1\) \|'
                )
                $markdown | Should -Match (
                    '\| HIP 7\.2 \| 7 \| 98 .* \| FAIL \(0/1\) \|'
                )
            }

            It 'throws when report directory creation fails' {
                Invoke-FunctionFromScript 'Write-OllamaBenchmarkReport'
                $out = Join-Path $TestDrive 'failed-directory'
                Mock New-Item { Write-Error 'sentinel directory write failure' }
                Mock Set-Content {}

                {
                    Write-OllamaBenchmarkReport `
                        -Result (New-TestBenchmarkReportResult) -OutDir $out
                } | Should -Throw -ExpectedMessage '*sentinel directory write failure*'
            }

            It 'throws when writing <ReportFile> fails' -TestCases @(
                @{ ReportFile = 'results.json' }
                @{ ReportFile = 'summary.md' }
            ) {
                param($ReportFile)

                Invoke-FunctionFromScript 'Write-OllamaBenchmarkReport'
                $out = Join-Path $TestDrive "failed-$ReportFile"
                $failedPath = Join-Path $out $ReportFile
                Mock New-Item {}
                Mock Set-Content {
                    if ($LiteralPath -eq $failedPath) {
                        Write-Error 'sentinel report write failure'
                    }
                }

                {
                    Write-OllamaBenchmarkReport `
                        -Result (New-TestBenchmarkReportResult) -OutDir $out
                } | Should -Throw -ExpectedMessage '*sentinel report write failure*'
            }

            It 'cleans both recorded controls and verifies production after failure' {
                Invoke-FunctionFromScript 'Test-HipBenchmarkConfiguration'
                Invoke-FunctionFromScript 'Get-OllamaModelRoot'
                Invoke-FunctionFromScript 'Start-OllamaControl'
                Invoke-FunctionFromScript 'Invoke-OllamaBenchmarkCycle'
                Invoke-FunctionFromScript 'Stop-OllamaModel'
                Invoke-FunctionFromScript 'Stop-OllamaControl'
                Invoke-FunctionFromScript 'Invoke-HipOllamaBenchmark'
                $events = [Collections.Generic.List[string]]::new()
                $process71 = Get-ExitedTestProcess
                $process72 = Get-ExitedTestProcess
                Mock Invoke-RestMethod {
                    $events.Add("production:$Uri")
                    if ($Uri -like '*/api/version') {
                        return [pscustomobject]@{ version = '0.40.25' }
                    }
                    return [pscustomobject]@{ models = @() }
                }
                Mock Start-OllamaControl {
                    [pscustomobject]@{
                        Arm = if ($Port -eq 43171) { 'Hip71' } else { 'Hip72' }
                        Base = "http://127.0.0.1:$Port"
                        Process = if ($Port -eq 43171) { $process71 } else { $process72 }
                    }
                }
                Mock Invoke-OllamaBenchmarkCycle {
                    $events.Add('benchmark-failed')
                    throw 'sentinel benchmark failure'
                }
                Mock Stop-OllamaModel { $events.Add("unload:$Base") }
                Mock Stop-OllamaControl { $events.Add("stop:$($Process.Id)") }

                {
                    Invoke-HipOllamaBenchmark `
                        -Model 'glm-ocr:q8_0' -Context 2048 -Predict 128 `
                        -Warmups 1 -Runs 7 `
                        -Hip71Root 'C:\Program Files\AMD\ROCm\7.1' `
                        -Hip72Root 'C:\Program Files\AMD\ROCm\7.2' `
                        -Hip71Port 43171 -Hip72Port 43172 `
                        -OutDir (Join-Path $TestDrive 'failure')
                } | Should -Throw -ExpectedMessage '*sentinel benchmark failure*'

                Should -Invoke Stop-OllamaModel -Times 2 -Exactly
                Should -Invoke Stop-OllamaControl -Times 2 -Exactly
                $events | Should -Contain 'unload:http://127.0.0.1:43171'
                $events | Should -Contain 'unload:http://127.0.0.1:43172'
                ($events | Where-Object { $_ -like 'production:*/api/ps' }).Count |
                    Should -Be 1
                $events[-1] | Should -Match '^production:.*api/ps$'
            }
        }

Describe 'Ollama control process lifecycle' {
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
        Mock Get-Process {
            [pscustomobject]@{ Id = $childId }
        }

        {
            Stop-OllamaControl -Process $parent
        } | Should -Throw -ExpectedMessage '*sentinel kill failure*'
    }

    It 'accepts a control child that exits before it can be killed' {
        Invoke-FunctionFromScript 'Stop-OllamaControl'
        $parent = Get-ExitedTestProcess
        $childId = 431193
        Mock Get-CimInstance {
            [pscustomobject]@{
                ParentProcessId = $parent.Id
                ProcessId = $childId
            }
        }
        Mock Stop-Process { throw 'process disappeared during cleanup' }
        Mock Wait-Process {}
        Mock Get-Process { $null }

        { Stop-OllamaControl -Process $parent } | Should -Not -Throw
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
