BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $ActivatePath = Join-Path $RepoRoot 'activate-dgpu.ps1'
    $PeerVramPath = Join-Path $RepoRoot 'test-peer-vram.ps1'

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
    It 'selects the highest installed HIP version' {
        $installRoot = Join-Path $TestDrive 'rank'
        foreach ($v in @('7.1', '7.2', '10.0', '1.2.3.4.5')) {
            New-Item (Join-Path $installRoot "$v\bin") -ItemType Directory -Force |
                Out-Null
            Set-Content (Join-Path $installRoot "$v\bin\hipconfig.exe") ''
        }
        Invoke-Resolver -InstallRoot $installRoot |
            Should -Be (Join-Path $installRoot '10.0')
    }

    It 'accepts an explicit valid rollback root' {
        $installRoot = Join-Path $TestDrive 'override'
        $fallback = Join-Path $installRoot '7.1'
        foreach ($v in @('7.1', '7.2')) {
            New-Item (Join-Path $installRoot "$v\bin") -ItemType Directory -Force |
                Out-Null
            Set-Content (Join-Path $installRoot "$v\bin\hipconfig.exe") ''
        }
        Invoke-Resolver -PreferredRoot $fallback -InstallRoot $installRoot |
            Should -Be $fallback
    }

    It 'rejects an invalid preferred root instead of silently using PATH' {
        $installRoot = Join-Path $TestDrive 'invalid-override'
        New-Item (Join-Path $installRoot '7.2\bin') -ItemType Directory -Force |
            Out-Null
        Set-Content (Join-Path $installRoot '7.2\bin\hipconfig.exe') ''
        { Invoke-Resolver -PreferredRoot (Join-Path $installRoot 'missing') `
            -InstallRoot $installRoot } |
            Should -Throw '*HIP SDK override is invalid*'
    }

    It 'requires hipconfig.exe to be a file' {
        $installRoot = Join-Path $TestDrive 'directory-executable'
        New-Item (Join-Path $installRoot '7.2\bin\hipconfig.exe') `
            -ItemType Directory -Force | Out-Null
        { Invoke-Resolver -InstallRoot $installRoot } |
            Should -Throw '*HIP SDK not found*'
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
            New-Item (Join-Path $root 'bin') -ItemType Directory -Force | Out-Null
            Set-Content (Join-Path $root 'bin\hipconfig.exe') ''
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
