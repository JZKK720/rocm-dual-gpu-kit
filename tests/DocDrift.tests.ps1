# tests/DocDrift.tests.ps1
# Scoped to the four front-page docs only. Historical records (scan/, later bench/) are the
# record itself and are never in scope - the docs are enumerated explicitly rather than globbed,
# so the scan/ -> bench/ rename cannot make this test flag a historical file.

BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $Docs = @('README.md', 'OVERVIEW.md', 'OVERVIEW.zh-CN.md', 'TECHNICAL.md')
    $StalePattern = '88 GB|87\.9 GB|111\.9|0\.30\.11'
}

Describe 'Documentation drift' {
    It 'front-page docs carry no stale figures' {
        foreach ($doc in $Docs) {
            $path = Join-Path $RepoRoot $doc
            Test-Path $path | Should -BeTrue
            $hits = Select-String -Path $path -Pattern $StalePattern
            $hits | Should -BeNullOrEmpty -Because "$doc must not carry stale figures"
        }
    }

    It 'front-page docs state the measured 64.00 GiB figure' {
        foreach ($doc in $Docs) {
            Select-String -Path (Join-Path $RepoRoot $doc) -Pattern '64\.00 GiB' |
                Should -Not -BeNullOrEmpty -Because "$doc must state the measured figure"
        }
    }

    It 'front-page docs point at the findings record' {
        foreach ($doc in $Docs) {
            Select-String -Path (Join-Path $RepoRoot $doc) -Pattern 'FINDINGS\.md' |
                Should -Not -BeNullOrEmpty -Because "$doc must point at the findings record"
        }
    }
}
