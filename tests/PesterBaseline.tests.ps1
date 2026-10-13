# tests/PesterBaseline.tests.ps1
# Hardware-free baseline: PSScriptAnalyzer must report zero errors for every root .ps1.

BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $SettingsFile = Join-Path $RepoRoot '.ps-script-analyzer.json'
}

Describe 'PSScriptAnalyzer baseline' {
    It 'settings file exists at the repo root' {
        Test-Path $SettingsFile | Should -BeTrue
    }

    It 'every root .ps1 reports zero analyzer errors' {
        # Invoke-ScriptAnalyzer only accepts a hashtable (or a .psd1 path), so the JSON
        # settings file is parsed and converted before use.
        $json = Get-Content $SettingsFile -Raw | ConvertFrom-Json
        $settings = @{}
        foreach ($prop in $json.PSObject.Properties.Name) { $settings[$prop] = $json.$prop }

        $files = Get-ChildItem -Path $RepoRoot -Filter '*.ps1' -File
        $files.Count | Should -BeGreaterThan 0
        foreach ($file in $files) {
            $errors = Invoke-ScriptAnalyzer -Path $file.FullName -Settings $settings |
                Where-Object { $_.Severity -in @('Error', 'ParseError') }
            $errors | Should -BeNullOrEmpty -Because ("$($file.Name) must be analyzer-clean")
        }
    }
}
