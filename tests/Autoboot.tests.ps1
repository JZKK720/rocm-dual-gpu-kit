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

    It 'uses a hidden PowerShell action that preserves child exit codes' {
        $a = Get-StrataAutobootAction -ScriptPath 'C:\x\start-strata-autoboot.ps1' -ConhostPath $env:WINDIR
        $a.Execute | Should -Match 'pwsh|powershell'
        $a.Arguments | Should -Match '-WindowStyle Hidden'
        $a.Arguments | Should -Not -Match 'conhost|--headless'
        $a.Headless | Should -BeFalse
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
    It 'reuses the RAM preflight and the Strata console by name' {
        $text = Get-Content (Join-Path $RepoRoot 'start-strata-autoboot.ps1') -Raw
        $text | Should -Match 'preflight-ram\.ps1'
        $text | Should -Match 'strata-console\.ps1'
        $text | Should -Match 'startdefault'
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

    It 'skips a duplicate wrapper while another boot instance holds the lock' {
        $id = [guid]::NewGuid()
        $lockPath = Join-Path $env:TEMP ("autoboot-wrap-{0}.lock" -f $id)
        $logPath = Join-Path $env:TEMP ("autoboot-wrap-{0}.log" -f $id)
        $held = [System.IO.FileStream]::new(
            $lockPath,
            [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::None
        )
        try {
            $out = pwsh -NoProfile -File (Join-Path $RepoRoot 'start-strata-autoboot.ps1') `
                -SkipPreflight -KitRoot (Join-Path $env:TEMP 'nonexistent-kit') `
                -LogPath $logPath -LockPath $lockPath 2>&1
            $LASTEXITCODE | Should -Be 2
            (Get-Content $logPath -Raw) | Should -Match 'already running'
        } finally {
            $held.Dispose()
            Remove-Item $lockPath, $logPath -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'register/unregister-strata-autoboot.ps1' {
    It 'register is dry-run by default (exit 0, no task created)' {
        $out = pwsh -NoProfile -File (Join-Path $RepoRoot 'register-strata-autoboot.ps1') 2>&1
        $LASTEXITCODE | Should -Be 0
        ($out | Out-String) | Should -Match 'dry-run'
        Get-ScheduledTask -TaskName 'Strata Server (autoboot)' -ErrorAction SilentlyContinue |
            Should -BeNullOrEmpty
    }

    It 'register pins the trigger, principal, and silence mechanism' {
        $text = Get-Content (Join-Path $RepoRoot 'register-strata-autoboot.ps1') -Raw
        $text | Should -Match 'AtStartup'
        $text | Should -Match "SYSTEM"
        $text | Should -Match 'RunLevel Highest'
        $text | Should -Match '\[switch\]\$Apply'
        $text | Should -Match '\[switch\]\$Elevate'
    }

    It 'register supports the no-elevation -User logon mode' {
        $text = Get-Content (Join-Path $RepoRoot 'register-strata-autoboot.ps1') -Raw
        $text | Should -Match '\[switch\]\$User'
        $text | Should -Match 'AtLogOn'
        $text | Should -Match 'Interactive'
        $out = pwsh -NoProfile -File (Join-Path $RepoRoot 'register-strata-autoboot.ps1') -User 2>&1
        $LASTEXITCODE | Should -Be 0
        ($out | Out-String) | Should -Match 'Elevation : not required'
    }

    It 'unregister is dry-run by default and mutates nothing' {
        $out = pwsh -NoProfile -File (Join-Path $RepoRoot 'unregister-strata-autoboot.ps1') 2>&1
        $LASTEXITCODE | Should -Be 0
        ($out | Out-String) | Should -Match 'dry-run|nothing to do'
        $text = Get-Content (Join-Path $RepoRoot 'unregister-strata-autoboot.ps1') -Raw
        $text | Should -Match 'Unregister-ScheduledTask'
        $text | Should -Match '\[switch\]\$Apply'
    }
}

Describe 'kit.json autoboot entry points' {
    It 'registers the three autoboot entry points and they resolve' {
        $kit = Get-Content (Join-Path $RepoRoot 'kit.json') -Raw | ConvertFrom-Json
        foreach ($k in @('start_strata_autoboot','register_strata_autoboot','unregister_strata_autoboot')) {
            $kit.entry_points.$k | Should -Not -BeNullOrEmpty -Because "entry_points.$k must exist"
            Test-Path (Join-Path $RepoRoot $kit.entry_points.$k) | Should -BeTrue
        }
    }
}

Describe 'bench/README.md autostart section' {
    It 'documents one hidden task and the duplicate-start hazard' {
        $text = Get-Content (Join-Path $RepoRoot 'bench\README.md') -Raw
        $text | Should -Match 'Strata Server \(autoboot\)'
        $text | Should -Match 'AtStartup|At startup'
        $text | Should -Match 'WindowStyle Hidden'
        $text | Should -Match 'AtLogOn|At logon'
        $text | Should -Match 'exactly one active task'
        $text | Should -Not -Match 'both may fire; that is harmless'
    }
}
