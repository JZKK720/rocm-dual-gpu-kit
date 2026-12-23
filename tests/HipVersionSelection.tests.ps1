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
