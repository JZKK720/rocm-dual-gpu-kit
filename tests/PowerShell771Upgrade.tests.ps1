BeforeAll {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $Common = Join-Path $RepoRoot 'tools\powershell-771\common.ps1'
}

Describe 'Invoke-PowerShellSwap' {
    It 'moves the old directory aside and the staged directory into place' {
        . $Common
        $active = Join-Path $TestDrive 'PowerShell\7'
        $staged = Join-Path $TestDrive 'PowerShell\7.7.1-staged'
        $backup = Join-Path $TestDrive 'PowerShell\7.6.11-backup-test'
        New-Item $active -ItemType Directory -Force | Out-Null
        New-Item $staged -ItemType Directory -Force | Out-Null
        Set-Content (Join-Path $active 'version.txt') '7.6.11'
        Set-Content (Join-Path $staged 'version.txt') '7.7.1'

        $result = Invoke-PowerShellSwap -ActiveRoot $active `
            -StagedRoot $staged -BackupRoot $backup `
            -Verify { param($root) (Get-Content (Join-Path $root 'version.txt')) -eq '7.7.1' }

        $result.Success | Should -BeTrue
        (Get-Content (Join-Path $active 'version.txt')) | Should -Be '7.7.1'
        (Get-Content (Join-Path $backup 'version.txt')) | Should -Be '7.6.11'
    }

    It 'restores the backup when the new version verifier fails' {
        . $Common
        $active = Join-Path $TestDrive 'PowerShell-fail\7'
        $staged = Join-Path $TestDrive 'PowerShell-fail\7.7.1-staged'
        $backup = Join-Path $TestDrive 'PowerShell-fail\7.6.11-backup-test'
        New-Item $active,$staged -ItemType Directory -Force | Out-Null
        Set-Content (Join-Path $active 'version.txt') '7.6.11'
        Set-Content (Join-Path $staged 'version.txt') 'broken'

        $result = Invoke-PowerShellSwap -ActiveRoot $active `
            -StagedRoot $staged -BackupRoot $backup `
            -Verify { param($root) (Get-Content (Join-Path $root 'version.txt')) -eq '7.7.1' }

        $result.Success | Should -BeFalse
        (Get-Content (Join-Path $active 'version.txt')) | Should -Be '7.6.11'
        Test-Path $backup | Should -BeFalse
    }
}
