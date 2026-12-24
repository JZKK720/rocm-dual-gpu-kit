Describe 'Assert-PowerShellArchive' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
    }

    It 'returns a structured result for a matching archive hash' {
        $archive = Join-Path $TestDrive 'PowerShell-7.7.1-win-x64.zip'
        Set-Content -LiteralPath $archive -Value 'archive contents'
        $expected = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash

        $result = Assert-PowerShellArchive -ArchivePath $archive `
            -ExpectedSha256 $expected

        $result.Success | Should -BeTrue
        $result.ArchivePath | Should -Be $archive
        $result.ExpectedSha256 | Should -Be $expected
        $result.ActualSha256 | Should -Be $expected
    }

    It 'throws when the archive SHA256 does not match' {
        $archive = Join-Path $TestDrive 'PowerShell-mismatched.zip'
        Set-Content -LiteralPath $archive -Value 'archive contents'
        $expected = '0' * 64

        {
            Assert-PowerShellArchive -ArchivePath $archive `
                -ExpectedSha256 $expected
        } | Should -Throw -ExpectedMessage '*SHA256 mismatch*'
    }
}

Describe 'Assert-MicrosoftSignature' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
    }

    It 'returns a structured result for a valid Microsoft signature' {
        $path = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $signature = Get-AuthenticodeSignature -LiteralPath $path -ErrorAction Stop

        $result = Assert-MicrosoftSignature -Path $path

        $result.Success | Should -BeTrue
        $result.Path | Should -Be $path
        $result.Status | Should -Be ([string]$signature.Status)
        $result.SignerSubject | Should -Be $signature.SignerCertificate.Subject
    }

    It 'throws for an unsigned file' {
        $path = Join-Path $TestDrive 'unsigned.ps1'
        Set-Content -LiteralPath $path -Value 'Write-Output "unsigned"'

        { Assert-MicrosoftSignature -Path $path } |
            Should -Throw -ExpectedMessage '*Authenticode validation failed*'
    }

    It 'throws for a valid signature from a non-Microsoft signer' {
        $path = (Get-Command git.exe -ErrorAction Stop).Source
        $signature = Get-AuthenticodeSignature -LiteralPath $path -ErrorAction Stop
        $signature.Status | Should -Be 'Valid'
        $signature.SignerCertificate.Subject | Should -Not -Match 'Microsoft Corporation'

        { Assert-MicrosoftSignature -Path $path } |
            Should -Throw -ExpectedMessage '*Authenticode validation failed*'
    }
}

Describe 'Assert-StagedPowerShell' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
    }

    It 'returns a structured result for a signed exact 7.7.1 verifier' {
        Get-Command Assert-StagedPowerShell -ErrorAction SilentlyContinue |
            Should -Not -BeNullOrEmpty
        $stagedPath = Join-Path $TestDrive 'fake-pwsh.ps1'
        @'
param([switch]$NoProfile, [string]$Command)
'7.7.1'
'@ | Set-Content -LiteralPath $stagedPath -Encoding utf8
        Mock Assert-MicrosoftSignature {
            [pscustomobject]@{
                Success = $true
                Path = $stagedPath
                Status = 'Valid'
                SignerSubject = 'CN=Microsoft Corporation'
            }
        }

        $result = Assert-StagedPowerShell -Path $stagedPath

        $result.Success | Should -BeTrue
        $result.Path | Should -Be $stagedPath
        $result.Version | Should -Be '7.7.1'
        $result.SignatureStatus | Should -Be 'Valid'
        $result.SignerSubject | Should -Be 'CN=Microsoft Corporation'
        Should -Invoke Assert-MicrosoftSignature -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $stagedPath }
    }

    It 'rejects a signed staged PowerShell with a different version' {
        Get-Command Assert-StagedPowerShell -ErrorAction SilentlyContinue |
            Should -Not -BeNullOrEmpty
        $stagedPath = Join-Path $TestDrive 'fake-pwsh.ps1'
        @'
param([switch]$NoProfile, [string]$Command)
'7.7.2'
'@ | Set-Content -LiteralPath $stagedPath -Encoding utf8
        Mock Assert-MicrosoftSignature {
            [pscustomobject]@{
                Success = $true
                Path = $stagedPath
                Status = 'Valid'
                SignerSubject = 'CN=Microsoft Corporation'
            }
        }

        { Assert-StagedPowerShell -Path $stagedPath } |
            Should -Throw -ExpectedMessage '*Unexpected staged PowerShell version: 7.7.2*'
    }
}

Describe 'Restore-PowerShellSwap' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
    }

    It 'restores the backup and returns a structured result' {
        $active = Join-Path $TestDrive 'Restore\PowerShell\7'
        $backup = Join-Path $TestDrive 'Restore\PowerShell\7.6.11-backup'
        New-Item $active,$backup -ItemType Directory -Force | Out-Null
        Set-Content (Join-Path $active 'version.txt') 'broken'
        Set-Content (Join-Path $backup 'version.txt') '7.6.11'

        $result = Restore-PowerShellSwap -ActiveRoot $active `
            -BackupRoot $backup

        $result.Success | Should -BeTrue
        $result.ActiveRoot | Should -Be $active
        $result.BackupRoot | Should -Be $backup
        (Get-Content (Join-Path $active 'version.txt')) | Should -Be '7.6.11'
        Test-Path -LiteralPath $backup | Should -BeFalse
    }
}

Describe 'Invoke-PowerShellSwap' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
    }

    It 'moves the old directory aside and the staged directory into place' {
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
        $result.ActiveRoot | Should -Be $active
        $result.BackupRoot | Should -Be $backup
        (Get-Content (Join-Path $active 'version.txt')) | Should -Be '7.7.1'
        (Get-Content (Join-Path $backup 'version.txt')) | Should -Be '7.6.11'
    }

    It 'restores the backup when the new version verifier fails' {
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
        $result.RollbackSucceeded | Should -BeTrue
        $result.RollbackError | Should -BeNullOrEmpty
        (Get-Content (Join-Path $active 'version.txt')) | Should -Be '7.6.11'
        Test-Path $backup | Should -BeFalse
    }

    It 'removes a partial staged target and restores the backup when move throws' {
        $active = Join-Path $TestDrive 'PowerShell-partial-move\7'
        $staged = Join-Path $TestDrive 'PowerShell-partial-move\7.7.1-staged'
        $backup = Join-Path $TestDrive 'PowerShell-partial-move\7.6.11-backup-test'
        New-Item $active,$staged -ItemType Directory -Force | Out-Null
        Set-Content (Join-Path $active 'version.txt') '7.6.11'
        Set-Content (Join-Path $staged 'version.txt') '7.7.1'
        Mock Move-Item {
            New-Item -Path $Destination -ItemType Directory -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $Destination 'partial-new.txt') `
                -Value 'partial staged content'
            throw 'simulated partial staged move failure'
        } -ParameterFilter { $LiteralPath -eq $staged }

        $result = Invoke-PowerShellSwap -ActiveRoot $active `
            -StagedRoot $staged -BackupRoot $backup `
            -Verify { $true }

        $result.Success | Should -BeFalse
        $result.Error | Should -Match 'simulated partial staged move failure'
        $result.RollbackSucceeded | Should -BeTrue
        $result.RollbackError | Should -BeNullOrEmpty
        (Get-Content (Join-Path $active 'version.txt')) | Should -Be '7.6.11'
        Test-Path -LiteralPath $backup | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $active 'partial-new.txt') |
            Should -BeFalse
    }

    It 'removes a partial staged target when no active directory existed' {
        $active = Join-Path $TestDrive 'PowerShell-new-partial-move\7'
        $staged = Join-Path $TestDrive 'PowerShell-new-partial-move\7.7.1-staged'
        $backup = Join-Path $TestDrive 'PowerShell-new-partial-move\7.6.11-backup-test'
        New-Item $staged -ItemType Directory -Force | Out-Null
        Set-Content (Join-Path $staged 'version.txt') '7.7.1'
        Mock Move-Item {
            New-Item -Path $Destination -ItemType Directory -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $Destination 'partial-new.txt') `
                -Value 'partial staged content'
            throw 'simulated initial staged move failure'
        } -ParameterFilter { $LiteralPath -eq $staged }

        $result = Invoke-PowerShellSwap -ActiveRoot $active `
            -StagedRoot $staged -BackupRoot $backup `
            -Verify { $true }

        $result.Success | Should -BeFalse
        $result.Error | Should -Match 'simulated initial staged move failure'
        $result.RollbackSucceeded | Should -BeTrue
        $result.RollbackError | Should -BeNullOrEmpty
        Test-Path -LiteralPath $active | Should -BeFalse
        Test-Path -LiteralPath $backup | Should -BeFalse
    }

    It 'stops when moving the active directory reports an I/O error' {
        $active = Join-Path $TestDrive 'PowerShell-move-error\7'
        $staged = Join-Path $TestDrive 'PowerShell-move-error\7.7.1-staged'
        $backup = Join-Path $TestDrive 'PowerShell-move-error\7.6.11-backup-test'
        New-Item $active,$staged -ItemType Directory -Force | Out-Null
        Set-Content (Join-Path $active 'version.txt') '7.6.11'
        Set-Content (Join-Path $staged 'version.txt') '7.7.1'
        Mock Move-Item {
            Write-Error 'simulated active move I/O failure'
        } -ParameterFilter { $LiteralPath -eq $active }

        $result = Invoke-PowerShellSwap -ActiveRoot $active `
            -StagedRoot $staged -BackupRoot $backup `
            -Verify { $true }

        $result.Success | Should -BeFalse
        $result.Error | Should -Match 'simulated active move I/O failure'
        $result.RollbackSucceeded | Should -BeTrue
        (Get-Content (Join-Path $active 'version.txt')) | Should -Be '7.6.11'
        Test-Path -LiteralPath $staged | Should -BeTrue
        Test-Path -LiteralPath $backup | Should -BeFalse
    }

    It 'reports rollback failure and preserves the backup when restore move fails' {
        $active = Join-Path $TestDrive 'PowerShell-restore-error\7'
        $staged = Join-Path $TestDrive 'PowerShell-restore-error\7.7.1-staged'
        $backup = Join-Path $TestDrive 'PowerShell-restore-error\7.6.11-backup-test'
        New-Item $active,$staged -ItemType Directory -Force | Out-Null
        Set-Content (Join-Path $active 'version.txt') '7.6.11'
        Set-Content (Join-Path $staged 'version.txt') 'broken'
        Mock Move-Item {
            throw 'simulated restore move I/O failure'
        } -ParameterFilter { $LiteralPath -eq $backup }

        $result = Invoke-PowerShellSwap -ActiveRoot $active `
            -StagedRoot $staged -BackupRoot $backup `
            -Verify { param($root) (Get-Content (Join-Path $root 'version.txt')) -eq '7.7.1' }

        $result.Success | Should -BeFalse
        $result.Error | Should -Match 'PowerShell verification failed'
        $result.RollbackSucceeded | Should -BeFalse
        $result.RollbackError | Should -Match 'simulated restore move I/O failure'
        Test-Path -LiteralPath $backup | Should -BeTrue
        (Get-Content (Join-Path $backup 'version.txt')) | Should -Be '7.6.11'
    }

    It 'stops rollback cleanup after a non-terminating remove error' {
        $active = Join-Path $TestDrive 'PowerShell-remove-error\7'
        $staged = Join-Path $TestDrive 'PowerShell-remove-error\7.7.1-staged'
        $backup = Join-Path $TestDrive 'PowerShell-remove-error\7.6.11-backup-test'
        New-Item $active,$staged -ItemType Directory -Force | Out-Null
        Set-Content (Join-Path $active 'version.txt') '7.6.11'
        Set-Content (Join-Path $staged 'version.txt') 'broken'
        Mock Remove-Item {
            Write-Error 'simulated rollback remove I/O failure'
        }

        $result = Invoke-PowerShellSwap -ActiveRoot $active `
            -StagedRoot $staged -BackupRoot $backup `
            -Verify { param($root) (Get-Content (Join-Path $root 'version.txt')) -eq '7.7.1' }

        $result.Success | Should -BeFalse
        $result.RollbackSucceeded | Should -BeFalse
        $result.RollbackError | Should -Match 'simulated rollback remove I/O failure'
        Test-Path -LiteralPath $backup | Should -BeTrue
        (Get-Content (Join-Path $backup 'version.txt')) | Should -Be '7.6.11'
        (Get-Content (Join-Path $active 'version.txt')) | Should -Be 'broken'
    }
}

Describe 'PowerShell 7.7.1 stage manifest' {
    BeforeAll {
        $RepoRoot = Split-Path -Parent $PSScriptRoot
        $StageScript = Join-Path $RepoRoot 'tools\powershell-771\stage-powershell-771.ps1'
    }

    It 'pins the official x64 ZIP URL and SHA256' {
        Test-Path -LiteralPath $StageScript | Should -BeTrue
        $script = Get-Content -LiteralPath $StageScript -Raw
        $script | Should -Match 'https://github\.com/PowerShell/PowerShell/releases/download/v7\.7\.1/PowerShell-7\.7\.1-win-x64\.zip'
        $script | Should -Match '8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48'
        $script | Should -Match 'Assert-PowerShellArchive'
        $script | Should -Match 'Assert-StagedPowerShell'
    }

    It 'defines stage.json with the verified source and destination' {
        Test-Path -LiteralPath $StageScript | Should -BeTrue
        $script = Get-Content -LiteralPath $StageScript -Raw
        $script | Should -Match 'stage\.json'
        $script | Should -Match 'Version\s*='
        $script | Should -Match 'SourceUrl\s*='
        $script | Should -Match 'Sha256\s*='
        $script | Should -Match 'ArchivePath\s*='
        $script | Should -Match 'StagedRoot\s*='
        $script | Should -Match 'Created\s*='
    }

    It 'applies a verified stage in download, hash, extract, and validate order' {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        $workRoot = Join-Path $TestDrive 'apply-stage-work'
        $stagedRoot = Join-Path $TestDrive 'apply-stage-output\7.7.1-staged'
        $archivePath = Join-Path $workRoot 'PowerShell-7.7.1-win-x64.zip'
        $extractPath = Join-Path $workRoot 'extract'
        $pwshPath = Join-Path $extractPath 'pwsh.exe'
        $downloadUrl = 'https://github.com/PowerShell/PowerShell/releases/download/v7.7.1/PowerShell-7.7.1-win-x64.zip'
        $expectedSha256 = '8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48'
        $fixedCreated = [datetime]'2026-12-24T11:30:12.0830000'
        $events = [System.Collections.Generic.List[string]]::new()

        Mock Invoke-WebRequest {
            $events.Add('download')
            Set-Content -LiteralPath $OutFile -Value 'fake archive'
        }
        Mock Assert-PowerShellArchive {
            $events.Add('hash')
            [pscustomobject]@{
                Success = $true
                ArchivePath = $ArchivePath
                ExpectedSha256 = $ExpectedSha256
                ActualSha256 = $ExpectedSha256
            }
        }
        Mock Expand-Archive {
            $events.Add('extract')
            New-Item -Path $DestinationPath -ItemType Directory -Force |
                Out-Null
            Set-Content -LiteralPath (Join-Path $DestinationPath 'pwsh.exe') `
                -Value 'fake staged verifier'
        }
        Mock Assert-StagedPowerShell {
            $events.Add('validate')
            [pscustomobject]@{
                Success = $true
                Path = $Path
                Version = '7.7.1'
                SignatureStatus = 'Valid'
                SignerSubject = 'CN=Microsoft Corporation'
            }
        }
        Mock Get-Date { $fixedCreated }

        . $StageScript -WorkRoot $workRoot -StagedRoot $stagedRoot -Apply

        ($events -join ',') | Should -Be 'download,hash,extract,validate'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly `
            -ParameterFilter {
                $Uri -eq $downloadUrl -and $OutFile -eq $archivePath
            }
        Should -Invoke Assert-PowerShellArchive -Times 1 -Exactly `
            -ParameterFilter {
                $ArchivePath -eq $archivePath -and
                $ExpectedSha256 -eq $expectedSha256
            }
        Should -Invoke Expand-Archive -Times 1 -Exactly `
            -ParameterFilter {
                $LiteralPath -eq $archivePath -and
                $DestinationPath -eq $extractPath
            }
        Should -Invoke Assert-StagedPowerShell -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $pwshPath }
        Test-Path -LiteralPath (Join-Path $stagedRoot 'pwsh.exe') |
            Should -BeTrue
        $manifestPath = Join-Path $workRoot 'stage.json'
        Test-Path -LiteralPath $manifestPath | Should -BeTrue
        $manifestJson = Get-Content -LiteralPath $manifestPath -Raw
        $manifest = $manifestJson | ConvertFrom-Json
        ($manifest.PSObject.Properties.Name | Sort-Object) -join ',' |
            Should -Be 'ArchivePath,Created,Sha256,SourceUrl,StagedRoot,Version'
        $manifest.Version | Should -BeExactly '7.7.1'
        $manifest.SourceUrl | Should -BeExactly $downloadUrl
        $manifest.Sha256 | Should -BeExactly $expectedSha256
        $manifest.ArchivePath | Should -BeExactly $archivePath
        $manifest.StagedRoot | Should -BeExactly $stagedRoot
        $manifestJson |
            Should -Match (
                '"Created"\s*:\s*"' +
                [regex]::Escape($fixedCreated.ToString('o')) +
                '"'
            )
    }

    It 'is dry-run by default and does not download without -Apply' {
        $workRoot = Join-Path $TestDrive 'stage-work'
        $stagedRoot = Join-Path $TestDrive 'stage-output'

        $out = pwsh -NoProfile -File $StageScript `
            -WorkRoot $workRoot -StagedRoot $stagedRoot 2>&1

        $LASTEXITCODE | Should -Be 0
        ($out | Out-String) | Should -Match 'DRY-RUN'
        Test-Path -LiteralPath $workRoot | Should -BeFalse
        Test-Path -LiteralPath $stagedRoot | Should -BeFalse
    }
}
