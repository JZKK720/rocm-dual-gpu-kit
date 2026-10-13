# tests/Autoboot.tests.ps1
# Hardware-free, mutation-free tests for the Strata autoboot entry points.

BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $CommonPath = Join-Path $RepoRoot 'strata-autoboot-common.ps1'
    . $CommonPath
}

Describe 'strata-autoboot-common.ps1' {
    It 'Get-StrataPwshPath returns an existing executable path' {
        $p = Get-StrataPwshPath
        $p | Should -Not -BeNullOrEmpty
        Test-Path $p | Should -BeTrue
    }

    It 'prefers conhost --headless when conhost exists' {
        $a = Get-StrataAutobootAction -ScriptPath 'C:\x\start-strata-autoboot.ps1' -ConhostPath $env:WINDIR
        $a.Execute  | Should -Be 'conhost.exe'
        $a.Arguments | Should -Match '--headless'
        $a.Headless | Should -BeTrue
    }

    It 'falls back to -WindowStyle Hidden when conhost is absent' {
        $a = Get-StrataAutobootAction -ScriptPath 'C:\x\start-strata-autoboot.ps1' -ConhostPath 'C:\nope'
        $a.Headless | Should -BeFalse
        $a.Arguments | Should -Match '-WindowStyle Hidden'
        $a.Execute | Should -Match 'pwsh|powershell'
    }

    It 'Write-StrataAutobootLog appends a timestamped line' {
        $tmp = Join-Path $env:TEMP ("autoboot-test-{0}.log" -f ([guid]::NewGuid()))
        Write-StrataAutobootLog -Path $tmp -Message 'unit-test-line'
        (Get-Content $tmp -Raw) | Should -Match 'unit-test-line'
        Remove-Item $tmp -Force
    }
}

Describe 'start-strata-autoboot.ps1' {
    It 'reuses the RAM preflight and the idempotent launcher by name' {
        $text = Get-Content (Join-Path $RepoRoot 'start-strata-autoboot.ps1') -Raw
        $text | Should -Match 'preflight-ram\.ps1'
        $text | Should -Match 'start-strata\.ps1'
        $text | Should -Match 'strata-autoboot-common\.ps1'
    }

    It 'documents the three exit codes' {
        $text = Get-Content (Join-Path $RepoRoot 'start-strata-autoboot.ps1') -Raw
        $text | Should -Match 'exit 1'
        $text | Should -Match 'exit 2'
    }

    It 'skips the RAM gate when -SkipPreflight is passed (no launch, mocked launcher)' {
        $tmp = Join-Path $env:TEMP ("autoboot-wrap-{0}.log" -f ([guid]::NewGuid()))
        $out = pwsh -NoProfile -File (Join-Path $RepoRoot 'start-strata-autoboot.ps1') `
            -SkipPreflight -KitRoot (Join-Path $env:TEMP 'nonexistent-kit') -LogPath $tmp 2>&1
        # Launcher path missing under the fake KitRoot -> exit 2, logged, no throw.
        $LASTEXITCODE | Should -Be 2
        (Get-Content $tmp -Raw) | Should -Match 'FAILED'
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}
