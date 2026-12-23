BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $ActivatePath = Join-Path $RepoRoot 'activate-dgpu.ps1'
    $PeerVramPath = Join-Path $RepoRoot 'test-peer-vram.ps1'
    $ValidatePath = Join-Path $RepoRoot 'validate.ps1'
    $ResolverScripts = @(
        'activate-dgpu.ps1',
        'detect-hardware.ps1',
        'diagnose-connection.ps1'
    )
    $RequiredHipSdkExecutables = @(
        'bin\hipconfig.exe',
        'bin\hipInfo.exe',
        'bin\clang.exe',
        'bin\lld-link.exe'
    )

    function New-FakeHipSdkRoot {
        param(
            [Parameter(Mandatory)][string]$Path,
            [string[]]$MissingExecutables = @()
        )

        New-Item (Join-Path $Path 'bin') -ItemType Directory -Force | Out-Null
        foreach ($relativePath in $RequiredHipSdkExecutables) {
            if ($relativePath -notin $MissingExecutables) {
                Set-Content (Join-Path $Path $relativePath) ''
            }
        }
        return $Path
    }

    function Invoke-Resolver {
        param(
            [string]$PreferredRoot = '',
            [Parameter(Mandatory)][string]$InstallRoot,
            [Parameter(Mandatory)][string]$ScriptName
        )
        $text = Get-Content (Join-Path $RepoRoot $ScriptName) -Raw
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

    function Invoke-PeerVramVerdict {
        param(
            [int]$RunExit,
            [string]$PeerLine,
            [string]$StagingLine
        )
        $text = Get-Content $PeerVramPath -Raw
        $m = [regex]::Match($text, '(?s)function\s+Test-PeerVramVerdicts\s*\{')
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
        return Test-PeerVramVerdicts `
            -RunExit $RunExit `
            -PeerLine $PeerLine `
            -StagingLine $StagingLine
    }
}

Describe 'Resolve-HipSdkRoot' {
    It 'selects the highest complete installed root in every resolver' {
        foreach ($script in $ResolverScripts) {
            $case = [IO.Path]::GetFileNameWithoutExtension($script)
            $installRoot = Join-Path $TestDrive "rank-$case"
            New-FakeHipSdkRoot -Path (Join-Path $installRoot '7.1') | Out-Null
            New-FakeHipSdkRoot -Path (Join-Path $installRoot '7.2') | Out-Null
            New-FakeHipSdkRoot `
                -Path (Join-Path $installRoot '10.0') `
                -MissingExecutables @('bin\lld-link.exe') | Out-Null
            New-FakeHipSdkRoot -Path (Join-Path $installRoot '1.2.3.4.5') | Out-Null

            Invoke-Resolver `
                -ScriptName $script `
                -InstallRoot $installRoot |
                Should -Be (Join-Path $installRoot '7.2')
        }
    }

    It 'accepts an explicit complete rollback root in every resolver' {
        foreach ($script in $ResolverScripts) {
            $case = [IO.Path]::GetFileNameWithoutExtension($script)
            $installRoot = Join-Path $TestDrive "override-$case"
            $fallback = New-FakeHipSdkRoot -Path (Join-Path $installRoot '7.1')
            New-FakeHipSdkRoot -Path (Join-Path $installRoot '7.2') | Out-Null

            Invoke-Resolver `
                -ScriptName $script `
                -PreferredRoot $fallback `
                -InstallRoot $installRoot |
                Should -Be $fallback
        }
    }

    It 'rejects an explicit override missing any required executable in every resolver' {
        foreach ($script in $ResolverScripts) {
            foreach ($missing in $RequiredHipSdkExecutables) {
                $case = [IO.Path]::GetFileNameWithoutExtension($script)
                $missingName = [IO.Path]::GetFileNameWithoutExtension($missing)
                $installRoot = Join-Path $TestDrive "partial-$case-$missingName"
                $partial = New-FakeHipSdkRoot `
                    -Path (Join-Path $installRoot '7.1') `
                    -MissingExecutables @($missing)
                New-FakeHipSdkRoot -Path (Join-Path $installRoot '7.2') | Out-Null

                {
                    Invoke-Resolver `
                        -ScriptName $script `
                        -PreferredRoot $partial `
                        -InstallRoot $installRoot
                } | Should -Throw '*HIP SDK override is invalid*'
            }
        }
    }

    It 'rejects a missing preferred root instead of falling back in every resolver' {
        foreach ($script in $ResolverScripts) {
            $case = [IO.Path]::GetFileNameWithoutExtension($script)
            $installRoot = Join-Path $TestDrive "invalid-override-$case"
            New-FakeHipSdkRoot -Path (Join-Path $installRoot '7.2') | Out-Null

            {
                Invoke-Resolver `
                    -ScriptName $script `
                    -PreferredRoot (Join-Path $installRoot 'missing') `
                    -InstallRoot $installRoot
            } | Should -Throw '*HIP SDK override is invalid*'
        }
    }

    It 'requires hipconfig.exe to be a file in every resolver' {
        foreach ($script in $ResolverScripts) {
            $case = [IO.Path]::GetFileNameWithoutExtension($script)
            $installRoot = Join-Path $TestDrive "directory-executable-$case"
            $root = New-FakeHipSdkRoot -Path (Join-Path $installRoot '7.2')
            Remove-Item (Join-Path $root 'bin\hipconfig.exe')
            New-Item (Join-Path $root 'bin\hipconfig.exe') `
                -ItemType Directory -Force | Out-Null

            { Invoke-Resolver -ScriptName $script -InstallRoot $installRoot } |
                Should -Throw '*HIP SDK not found*'
        }
    }
}

Describe 'HIP SDK wiring' {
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

    It 'passes the diagnostic override into root resolution in every resolver script' {
        foreach ($name in $ResolverScripts) {
            $text = Get-Content (Join-Path $RepoRoot $name) -Raw
            $text | Should -Match '\[string\]\$HipSdkRoot'
            $text | Should -Match 'Resolve-HipSdkRoot\s+-PreferredRoot\s+\$HipSdkRoot'
            $text | Should -Not -Match 'Resolve-HipSdkRoot\s+-Executable'
        }
    }

    It 'peer validation forwards the same override to detection and activation' {
        $text = Get-Content $PeerVramPath -Raw
        foreach ($name in @('detect-hardware.ps1', 'activate-dgpu.ps1')) {
            $expected = ". `"`$PSScriptRoot\$name`" -HipSdkRoot `$HipSdkRoot"
            $text | Should -Match ([regex]::Escape($expected))
        }
    }

    It 'full validation forwards the same override to every HIP SDK consumer' {
        $text = Get-Content $ValidatePath -Raw
        $text | Should -Match '\[string\]\$HipSdkRoot'
        foreach ($name in @(
            'detect-hardware.ps1',
            'activate-dgpu.ps1',
            'dgpu-build-template.ps1',
            'diagnose-connection.ps1'
        )) {
            $expected = "-HipSdkRoot `$HipSdkRoot"
            $invocation = [regex]::Match($text, [regex]::Escape("$name`"") + '.*')
            $invocation.Success | Should -BeTrue
            $invocation.Value | Should -Match ([regex]::Escape($expected))
        }
    }

    It 'does not advertise stale PATH or venv discovery fallbacks' {
        $detect = Get-Content (Join-Path $RepoRoot 'detect-hardware.ps1') -Raw
        $diagnose = Get-Content (Join-Path $RepoRoot 'diagnose-connection.ps1') -Raw
        $detect | Should -Not -Match 'Install HIP SDK or a TheRock venv to enumerate'
        $diagnose | Should -Not -Match 'not installed or not on PATH'
        $diagnose | Should -Not -Match 'use the iGPU venv python -m rocm_sdk test'
    }
}

Describe 'Current release metadata' {
    It 'pins every TheRock package to the parameterized 7.13 install default' {
        $text = Get-Content (Join-Path $RepoRoot 'install-igpu-venv.ps1') -Raw
        $text | Should -Match '\[string\]\$TheRockVersion\s*=\s*''7\.13\.0'''
        $text | Should -Match '\$ver\s*=\s*\$TheRockVersion'

        $download = [regex]::Match(
            $text,
            '(?ms)^[ \t]*& [^\r\n]+ -m pip download\b.*?2>&1 \| Out-Null\r?$'
        )
        $download.Success | Should -BeTrue
        $downloadCommand = (($download.Value -replace '\s*`\r?\n\s*', ' ') -replace '\s+', ' ').Trim()
        $downloadCommand | Should -BeExactly '& "$VENV\.venv\Scripts\python.exe" -m pip download --no-deps --no-build-isolation --index-url "$baseUrl" --dest $cache rocm_bootstrap==0.1.0 rocm-sdk-core==$ver rocm-sdk-devel==$ver "$lib==$ver" rocm==$ver 2>&1 | Out-Null'

        $metaInstall = [regex]::Match(
            $text,
            '(?m)^[ \t]*& [^\r\n]+ -m pip install --no-index --find-links \$cache --no-build-isolation --no-cache-dir rocm[^\r\n]*\r?$'
        )
        $metaInstall.Success | Should -BeTrue
        $metaInstall.Value.Trim() | Should -BeExactly '& "$VENV\.venv\Scripts\python.exe" -m pip install --no-index --find-links $cache --no-build-isolation --no-cache-dir rocm==$ver 2>&1 | Out-Null'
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
}

Describe 'dGPU activation environment stack' {
    It 'restores each nested activation in LIFO order' {
        $root71 = Join-Path $TestDrive 'nested\7.1'
        $root72 = Join-Path $TestDrive 'nested\7.2'
        foreach ($root in @($root71, $root72)) {
            New-FakeHipSdkRoot -Path $root | Out-Null
        }

        $oldHipPath = $env:HIP_PATH
        $oldRocmPath = $env:ROCM_PATH
        $oldVisibleDevices = $env:HIP_VISIBLE_DEVICES
        $oldPath = $env:PATH
        try {
            $env:HIP_PATH = 'C:\original-hip'
            $env:ROCM_PATH = 'C:\original-rocm'
            $env:HIP_VISIBLE_DEVICES = 'original-visible'
            $env:PATH = 'C:\original-path'
            Remove-Variable DGPU_ENV_SNAPSHOT -Scope Global -ErrorAction SilentlyContinue
            Remove-Variable DGPU_ENV_STACK -Scope Global -ErrorAction SilentlyContinue

            . $ActivatePath -HipSdkRoot $root71
            $outerRocmPath = $env:ROCM_PATH
            $outerPath = $env:PATH
            $env:HIP_VISIBLE_DEVICES = 'outer-visible'
            . $ActivatePath -HipSdkRoot $root72
            . (Join-Path $RepoRoot 'deactivate-dgpu.ps1')
            $env:HIP_PATH | Should -Be $root71
            $env:ROCM_PATH | Should -Be $outerRocmPath
            $env:HIP_VISIBLE_DEVICES | Should -Be 'outer-visible'
            $env:PATH | Should -Be $outerPath
            . (Join-Path $RepoRoot 'deactivate-dgpu.ps1')
            $env:HIP_PATH | Should -Be 'C:\original-hip'
            $env:ROCM_PATH | Should -Be 'C:\original-rocm'
            $env:HIP_VISIBLE_DEVICES | Should -Be 'original-visible'
            $env:PATH | Should -Be 'C:\original-path'
        } finally {
            $env:HIP_PATH = $oldHipPath
            $env:ROCM_PATH = $oldRocmPath
            $env:HIP_VISIBLE_DEVICES = $oldVisibleDevices
            $env:PATH = $oldPath
            Remove-Variable DGPU_ENV_SNAPSHOT -Scope Global -ErrorAction SilentlyContinue
            Remove-Variable DGPU_ENV_STACK -Scope Global -ErrorAction SilentlyContinue
        }
    }
}

Describe 'peer VRAM runner verdicts' {
    It 'requires a successful run plus both PASS verdicts' {
        $cases = @(
            @{ RunExit = 0; Peer = 'PEER COPY: PASS (transparent host staging by HIP runtime)'; Staging = 'STAGING COPY: PASS'; Expected = $true }
            @{ RunExit = 1; Peer = 'PEER COPY: PASS'; Staging = 'STAGING COPY: PASS'; Expected = $false }
            @{ RunExit = 0; Peer = 'PEER COPY: FAIL'; Staging = 'STAGING COPY: PASS'; Expected = $false }
            @{ RunExit = 0; Peer = 'PEER COPY: PASS'; Staging = 'STAGING COPY: FAIL'; Expected = $false }
        )

        foreach ($case in $cases) {
            $actual = Invoke-PeerVramVerdict `
                -RunExit $case.RunExit `
                -PeerLine $case.Peer `
                -StagingLine $case.Staging
            $actual | Should -Be $case.Expected
        }
    }
}
