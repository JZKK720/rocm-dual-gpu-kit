# tests/SkillVersion.tests.ps1
# SKILL.md frontmatter version must equal kit.json kit_version.

BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $skillPath = Join-Path $RepoRoot 'SKILL.md'
    $kitPath = Join-Path $RepoRoot 'kit.json'

    $skillText = Get-Content $skillPath -Raw
    $frontmatter = $skillText -split '---\s*\n' | Select-Object -Skip 1 | Select-Object -First 1
    $versionLine = ($frontmatter -split "`n") |
        Where-Object { $_ -match '^\s*version:\s*"?([^"\s]+)"?\s*$' } | Select-Object -First 1
    $SkillVersion = $null
    if ($versionLine -match '^\s*version:\s*"?([^"\s]+)"?\s*$') {
        $SkillVersion = $Matches[1]
    }

    $kit = Get-Content $kitPath -Raw | ConvertFrom-Json
    $KitVersion = $kit.kit_version
}

Describe 'SKILL.md / kit.json version parity' {
    It 'SKILL.md frontmatter version is parseable' {
        $SkillVersion | Should -Not -BeNullOrEmpty
        $SkillVersion | Should -Match '^\d+\.\d+\.\d+$'
    }

    It 'SKILL.md frontmatter version equals kit.json kit_version' {
        $SkillVersion | Should -Be $KitVersion
    }
}