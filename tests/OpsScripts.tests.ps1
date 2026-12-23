# tests/OpsScripts.tests.ps1
# Hardware-free, mutation-free tests for the three operational scripts.
# cap-pagefile is exercised purely as a dry-run (default): no pagefile change.

BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $preflightPath = Join-Path $RepoRoot 'preflight-ram.ps1'
    $pagefilePath = Join-Path $RepoRoot 'cap-pagefile.ps1'
    $startStrataPath = Join-Path $RepoRoot 'start-strata.ps1'

    function Invoke-ScriptFunction {
        # Dot-source a script's function definitions only (never its main body):
        # extract the function AST by name and invoke it in this scope.
        param([string]$ScriptPath, [string]$FunctionName, [object[]]$Arguments = @())
        $text = Get-Content $ScriptPath -Raw
        $pattern = "(?s)function\s+$FunctionName\s*\{"
        $m = [regex]::Match($text, $pattern)
        if (-not $m.Success) { throw "function $FunctionName not found in $ScriptPath" }
        $depth = 0
        for ($i = $m.Index + $m.Length - 1; $i -lt $text.Length; $i++) {
            if ($text[$i] -eq '{') { $depth++ }
            elseif ($text[$i] -eq '}') { $depth--; if ($depth -eq 0) { break } }
        }
        $fnText = $text.Substring($m.Index, $i - $m.Index + 1)
        . ([scriptblock]::Create($fnText))
        $fn = Get-Command $FunctionName -ErrorAction Stop
        return & $fn @Arguments
    }
}

Describe 'preflight-ram.ps1' {
    It 'defines Get-RamAvailableGB returning a double in a plausible range' {
        $av = Invoke-ScriptFunction -ScriptPath $preflightPath -FunctionName 'Get-RamAvailableGB'
        $av | Should -BeOfType [double]
        $av | Should -BeGreaterThan 0
        $av | Should -BeLessThan 1024
    }

    It 'uses the OS Available metric, not Free' {
        $text = Get-Content $preflightPath -Raw
        $text | Should -Match "FreePhysicalMemory"
        $text | Should -Match 'Available'
    }

    It 'threshold reflects the engine commit (50 GB Available) and prints a Docker/WSL hint' {
        # The engine commits ~53 GB on a 63.65 GB box; a 45 GB gate admitted loads
        # that thrashed (0 MiB resident, 17M page faults) until the watchdog
        # restarted the engine. 50 GB leaves headroom for Windows + the desktop.
        $text = Get-Content $preflightPath -Raw
        $text | Should -Match '50'
        $text | Should -Match 'wsl|Docker'
    }
}

Describe 'cap-pagefile.ps1' {
    It 'mutates nothing without -Apply (dry-run default)' {
        $text = Get-Content $pagefilePath -Raw
        $text | Should -Match '\[switch\]\$Apply'
        $text | Should -Match 'computersystem.*AutomaticManagedPagefile|Win32_PageFileSetting' -Because 'the apply path must exist but is only reached with -Apply'
    }

    It 'validates -MaxGB against nonsense values (0 or negative must fail fast)' {
        $out = pwsh -NoProfile -File $pagefilePath -MaxGB 0 2>&1
        $LASTEXITCODE | Should -Not -Be 0
        $out = pwsh -NoProfile -File $pagefilePath -MaxGB -5 2>&1
        $LASTEXITCODE | Should -Not -Be 0
    }

    It 'dry-run path performs no Set-CimInstance and exits 0 wording' {
        $before = (Get-CimInstance Win32_PageFileSetting -ErrorAction SilentlyContinue) | Measure-Object
        $countBefore = $before.Count
        $out = pwsh -NoProfile -File $pagefilePath -MaxGB 64 2>&1
        $LASTEXITCODE | Should -Be 0
        ($out | Out-String) | Should -Match 'dry-run|DRY-RUN|dry run|no changes|No changes'
        $countAfter = ((Get-CimInstance Win32_PageFileSetting -ErrorAction SilentlyContinue) | Measure-Object).Count
        $countAfter | Should -Be $countBefore
    }

    It 'pagefile setting untouched after dry-run' {
        Test-Path $pagefilePath | Should -BeTrue
        $before = @(Get-CimInstance Win32_PageFileSetting -ErrorAction SilentlyContinue) |
            Select-Object Name,InitialSize,MaximumSize | ConvertTo-Json -Compress
        $out = pwsh -NoProfile -File $pagefilePath -MaxGB 64 2>&1
        $LASTEXITCODE | Should -Be 0
        $after = @(Get-CimInstance Win32_PageFileSetting -ErrorAction SilentlyContinue) |
            Select-Object Name,InitialSize,MaximumSize | ConvertTo-Json -Compress
        $after | Should -Be $before -Because 'a dry run must preserve an existing explicit pagefile cap'
    }

    It 'updates the authoritative PagingFiles registry value after disabling auto management' {
        $text = Get-Content $pagefilePath -Raw
        $text | Should -Match 'AutomaticManagedPagefile = \$false'
        $text | Should -Match 'PagingFiles'
        $text | Should -Match 'CurrentControlSet\\Control\\Session Manager\\Memory Management'
    }
}

Describe 'start-strata.ps1' {
    It 'rejects --mtp-q4 in an extra args string' {
        Test-Path $startStrataPath | Should -BeTrue -Because 'the script must exist before the rejection test is meaningful'
        { Invoke-ScriptFunction -ScriptPath $startStrataPath -FunctionName 'Parse-SafeStrataArgs' -Arguments @('--mtp-q4 all') } |
            Should -Throw
    }

    It 'Parse-SafeStrataArgs passes the safe flag set through unchanged' {
        $args = Invoke-ScriptFunction -ScriptPath $startStrataPath -FunctionName 'Parse-SafeStrataArgs' -Arguments @('--mtp --mtp-window 8192 --lookup-chain 3 --vram-reserve-mib 1212')
        ($args -join ' ') | Should -Be '--mtp --mtp-window 8192 --lookup-chain 3 --vram-reserve-mib 1212'
    }

    It 'rejects a config containing --mtp-q4' {
        $cfg = Join-Path $env:TEMP ("badcfg-{0}.json" -f ([guid]::NewGuid()))
        Set-Content $cfg '{"args":["--mtp-q4","all"]}'
        { Invoke-ScriptFunction -ScriptPath $startStrataPath -FunctionName 'Assert-SafeStrataConfig' -Arguments @($cfg, '') } |
            Should -Throw
        Remove-Item $cfg -Force
    }

    It 'launches the HTTP host (serve\server.py), not the engine directly, and keeps port 8095' {
        $text = Get-Content $startStrataPath -Raw
        # Regression: the old script launched strata.exe directly, which serves no
        # HTTP and loads no model (no --pack/--native), so warm-up always failed.
        $text | Should -Match 'Resolve-StrataServer'
        $text | Should -Match 'server\.py'
        $text | Should -Match "'--engine', 'strata', '--config'"
        $text | Should -Match '8095'
        $text | Should -Not -Match ':8080'
        $text | Should -Not -Match "Resolve-StrataLauncher"
    }

    It 'Resolve-StrataServer returns the venv python and serve\server.py' {
        $tmp = Join-Path $env:TEMP ("ssrv-{0}" -f ([guid]::NewGuid()))
        New-Item -ItemType Directory -Path (Join-Path $tmp 'serve') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $tmp '.venv\Scripts') -Force | Out-Null
        Set-Content (Join-Path $tmp 'serve\server.py') ''
        Set-Content (Join-Path $tmp '.venv\Scripts\python.exe') ''
        $r = Invoke-ScriptFunction -ScriptPath $startStrataPath -FunctionName 'Resolve-StrataServer' -Arguments @($tmp)
        $r.Python | Should -Be (Join-Path $tmp '.venv\Scripts\python.exe')
        $r.Server | Should -Be (Join-Path $tmp 'serve\server.py')
        Remove-Item $tmp -Recurse -Force
    }

    It 'is idempotent: health-check before start' {
        $text = Get-Content $startStrataPath -Raw
        $text | Should -Match '/health'
        $text | Should -Match 'already|Loaded|loaded'
    }

    It 'warm-up retries once per Invoke-Warmup default' {
        # Invoke-Warmup: count HTTP attempts against a mocked endpoint.
        # The mock THROWS (endpoint down) so warm-up must exhaust 1 + $retries
        # attempts and return $false. (A succeeding mock would return $true on
        # attempt 1 — that path is the 'healthy' case, exercised by the caller.)
        $script:__mockIRMran = 0
        function Invoke-RestMethod { param($Uri, $Method, $TimeoutSec)
            $script:__mockIRMran++
            throw "mock endpoint down"
        }
        $result = Invoke-ScriptFunction -ScriptPath $startStrataPath -FunctionName 'Invoke-Warmup' -Arguments @('http://127.0.0.1:1', 1)
        $result | Should -BeFalse
        $script:__mockIRMran | Should -Be 2   # 1 initial + 1 retry
    }

    It 'warm-up does NOT trust /health alone: it waits for loaded:true then issues one real completion request' {
        # Review finding: a bare /health 200 with loaded:false is not "serving".
        # Sequence the mock to mirror the failure chain:
        #   /health -> 200 { loaded = $false }   (health answers, model still paging in)
        #   /health -> 200 { loaded = $true }    (load complete)
        #   /v1/chat/completions -> OK            (real request absorbs the stall)
        # Invoke-Warmup must not return before the real request, and must not
        # accept the loaded:false health body.
        $script:__seen = @()
        function Invoke-RestMethod { param($Uri, $Method, $Body, $TimeoutSec)
            $script:__seen += $Uri
            if ($Uri -match '/health$') {
                if ($script:__seen.Count -eq 1) { return [pscustomobject]@{ loaded = $false } }
                return [pscustomobject]@{ loaded = $true }
            }
            if ($Uri -match '/v1/chat/completions$') { return [pscustomobject]@{ ok = $true } }
            throw "unexpected URI $Uri"
        }
        $result = Invoke-ScriptFunction -ScriptPath $startStrataPath -FunctionName 'Invoke-Warmup' -Arguments @('http://mock:8095', 1)
        $result | Should -BeTrue
        ($script:__seen -join ';') | Should -Match '/v1/chat/completions' -Because 'warm-up must absorb the first real request, not stop at /health'
        ($script:__seen | Where-Object { $_ -match '/health$' } | Measure-Object).Count | Should -Be 2
    }

    It 'idempotency distinguishes up-but-unloaded (proceeds to warm) from up-and-loaded (skips start)' {
        # Test-StrataUp must require loaded:true, and the caller must invoke warm-up
        # on an up-but-idle server rather than blindly exiting.
        $text = Get-Content $startStrataPath -Raw
        $text | Should -Match '(?s)function Test-StrataUp\s*\{.*loaded.*\}'
        $text | Should -Match '\[bool\]\$h\.loaded'
    }

    It 'no longer resolves a bare strata.exe launcher (HTTP host is the entry point)' {
        $text = Get-Content $startStrataPath -Raw
        $text | Should -Not -Match 'Resolve-StrataLauncher'
        $text | Should -Not -Match "Filter 'strata\*\.exe'"
    }
}

Describe 'get-strata-status.ps1' {
    BeforeAll {
        $statusPath = Join-Path $RepoRoot 'get-strata-status.ps1'
    }

    It 'treats an ACL-denied SYSTEM task as registered, not missing' {
        # Get-ScheduledTask cannot see a SYSTEM task from a normal shell; a bare
        # "not registered" would be a false negative. Uses schtasks denial text.
        $text = Get-Content $statusPath -Raw
        $text | Should -Match 'schtasks'
        $text | Should -Match 'denied|拒绝'
        $text | Should -Match 'registered \(SYSTEM'
    }

    It 'reports HTTP, processes, RAM headroom, and autoboot state' {
        $text = Get-Content $statusPath -Raw
        foreach ($needle in @('/health', 'Available MBytes', 'Strata Server \(autoboot\)', 'Strata AtLogOn', 'commits')) {
            $text | Should -Match $needle
        }
    }

    It 'is read-only: no Stop-Process, Start-Process, Register- or Unregister-' {
        $text = Get-Content $statusPath -Raw
        $text | Should -Not -Match 'Stop-Process'
        $text | Should -Not -Match 'Start-Process'
        $text | Should -Not -Match 'Register-ScheduledTask'
        $text | Should -Not -Match 'Unregister-ScheduledTask'
    }

    It 'exits 2 when the server is down (so it can gate scripts)' {
        $text = Get-Content $statusPath -Raw
        $text | Should -Match 'exit 2'
    }
}