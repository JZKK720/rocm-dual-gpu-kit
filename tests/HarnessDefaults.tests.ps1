# tests/HarnessDefaults.tests.ps1
# Parse-level harness checks. No HTTP, no hardware: tests dot-source nothing but the
# two harness scripts' parameter blocks via AST, plus the Parse-CtxList function body.

BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $benchPath = Join-Path $RepoRoot 'bench\bench-strata.ps1'
    $qualityPath = Join-Path $RepoRoot 'bench\quality-compare.ps1'

    # AST parse: no execution.
    $tokens = $null; $errors = $null
    $benchAst = [System.Management.Automation.Language.Parser]::ParseFile($benchPath, [ref]$tokens, [ref]$errors)

    # Param block scope: only ParameterAsts inside the script's top-level param(),
    # so function-level parameters don't shadow the lookup.
    $ParamBlock = $benchAst.Find({
        param($a) $a -is [System.Management.Automation.Language.ParamBlockAst]
    }, $true)

    function Get-ParamDefault {
        param([string]$Name)
        $paramAst = $ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $Name }
        if (-not $paramAst -or -not $paramAst.DefaultValue) { return $null }
        return $paramAst.DefaultValue.Extent.Text
    }

    function Get-ScriptParam {
        param([string]$Name)
        $ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $Name }
    }
}

Describe 'Harness defaults (Strata port)' {
    It 'bench-strata.ps1 base URL defaults to 8095' {
        $default = Get-ParamDefault -Name 'Base'
        $default | Should -Match '8095'
        $default | Should -Not -Match ':8080'
    }

    It 'bench-strata.ps1 header comment documents the -File-safe usage' {
        $header = (Get-Content $benchPath -TotalCount 30) -join "`n"
        $header | Should -Match '-CtxList\s+"4096,8192,16384"'
    }
}

Describe 'Parse-CtxList (string binding fix)' {
    It 'bench-strata.ps1 defines Parse-CtxList' {
        $func = $benchAst.Find({
            param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Parse-CtxList'
        }, $true)
        $func | Should -Not -BeNullOrEmpty
    }

    It 'Parse-CtxList "4096,8192" returns two separate context values' {
        # Extract the function, dot-source it in this session, call it.
        $text = (Get-Content $benchPath -Raw)
        $start = $text.IndexOf('function Parse-CtxList')
        $start | Should -BeGreaterThan -1
        $depth = 0; $end = $start
        for ($i = $start; $i -lt $text.Length; $i++) {
            if ($text[$i] -eq '{') { $depth++ }
            elseif ($text[$i] -eq '}') { $depth--; if ($depth -eq 0) { $end = $i; break } }
        }
        $fnText = $text.Substring($start, $end - $start + 1)
        . ([scriptblock]::Create($fnText))
        $result = Parse-CtxList '4096,8192'
        $result.Count | Should -Be 2
        $result[0] | Should -Be '4096'
        $result[1] | Should -Be '8192'
    }

    It 'CtxList parameter is declared as [string], not [string[]]' {
        $paramAst = Get-ScriptParam -Name 'CtxList'
        $paramAst | Should -Not -BeNullOrEmpty
        $typeNames = $paramAst.Attributes | ForEach-Object { $_.TypeName.Extent.Text }
        $typeNames | Should -Contain 'string'
        $typeNames | Should -Not -Contain 'string[]'
    }

    It 'quality-compare.ps1 Strata base URL defaults to 8095' {
        $qtext = Get-Content $qualityPath -Raw
        $qtext | Should -Match "StrataBase\s*=\s*'http://127\.0\.0\.1:8095'"
        $qtext | Should -Not -Match "StrataBase\s*=\s*'http://127\.0\.0\.1:8080'"
    }
}