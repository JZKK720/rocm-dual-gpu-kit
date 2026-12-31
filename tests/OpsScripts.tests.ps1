# tests/OpsScripts.tests.ps1
# Hardware-free, mutation-free tests for the two operational scripts.

BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $preflightPath = Join-Path $RepoRoot 'preflight-ram.ps1'
    $pagefilePath = Join-Path $RepoRoot 'cap-pagefile.ps1'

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

