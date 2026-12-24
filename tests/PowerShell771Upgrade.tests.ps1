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

Describe 'Assert-PowerShellExecutable' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
    }

    It 'returns a result for a signed executable with the expected version' {
        $path = Join-Path $TestDrive 'fake-pwsh.ps1'
        @'
param([switch]$NoProfile, [string]$Command)
'7.6.11'
'@ | Set-Content -LiteralPath $path -Encoding utf8
        Mock Assert-MicrosoftSignature {
            [pscustomobject]@{
                Success = $true
                Path = $path
                Status = 'Valid'
                SignerSubject = 'CN=Microsoft Corporation'
            }
        }

        $result = Assert-PowerShellExecutable -Path $path `
            -ExpectedVersion '7.6.11'

        $result.Success | Should -BeTrue
        $result.Path | Should -Be $path
        $result.Version | Should -Be '7.6.11'
    }

    It 'throws before accepting an executable with the wrong version' {
        $path = Join-Path $TestDrive 'wrong-pwsh.ps1'
        @'
param([switch]$NoProfile, [string]$Command)
'7.6.10'
'@ | Set-Content -LiteralPath $path -Encoding utf8
        Mock Assert-MicrosoftSignature {
            [pscustomobject]@{ Status = 'Valid' }
        }

        {
            Assert-PowerShellExecutable -Path $path `
                -ExpectedVersion '7.6.11'
        } | Should -Throw -ExpectedMessage (
            '*Unexpected PowerShell version: 7.6.10; expected 7.6.11*'
        )
    }
}

Describe 'Set-PowerShellUpgradeDirectoryAcl' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
    }

    It 'grants only SYSTEM and Administrators inherited full control' {
        $path = Join-Path $TestDrive 'secured-tools'
        New-Item $path -ItemType Directory -Force | Out-Null
        $capture = @{ Acl = $null }
        Mock Set-Acl {
            $capture.Acl = $AclObject
        }

        Set-PowerShellUpgradeDirectoryAcl -Path $path

        Should -Invoke Set-Acl -Times 1 -Exactly `
            -ParameterFilter { $LiteralPath -eq $path }
        $capture.Acl.AreAccessRulesProtected | Should -BeTrue
        $capture.Acl.Owner |
            Should -Be 'BUILTIN\Administrators'
        $rules = @($capture.Acl.Access)
        $rules.Count | Should -Be 2
        $rules.IdentityReference | Should -Contain 'NT AUTHORITY\SYSTEM'
        $rules.IdentityReference | Should -Contain 'BUILTIN\Administrators'
        $rules | ForEach-Object {
            $_.FileSystemRights | Should -Be 'FullControl'
            $_.AccessControlType | Should -Be 'Allow'
            $_.InheritanceFlags | Should -Be 'ContainerInherit, ObjectInherit'
        }
    }

    It 'rejects a reparse-point directory' {
        $path = Join-Path $TestDrive 'reparse-target'
        New-Item $path -ItemType Directory -Force | Out-Null
        Mock Get-Item {
            [pscustomobject]@{
                FullName = $path
                Attributes = [IO.FileAttributes]::Directory -bor `
                    [IO.FileAttributes]::ReparsePoint
            }
        }

        { Set-PowerShellUpgradeDirectoryAcl -Path $path } |
            Should -Throw -ExpectedMessage '*reparse point*'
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
Describe 'PowerShell 7.7.1 startup registration' {
    BeforeAll {
        $RepoRoot = Split-Path -Parent $PSScriptRoot
        $RegisterScript = Join-Path $RepoRoot 'tools\powershell-771\register-powershell-771.ps1'
    }

    It 'uses Windows PowerShell 5.1 for the startup action' {
        $text = Get-Content $RegisterScript -Raw

        $text | Should -Match 'System32\\WindowsPowerShell\\v1\.0\\powershell\.exe'
        $text | Should -Match 'AtStartup'
        $text | Should -Match 'SYSTEM'
    }

    It 'is dry-run by default and creates no task tools directory' {
        $taskRoot = Join-Path $TestDrive 'dry-run-tools'

        $out = pwsh -NoProfile -File $RegisterScript -TaskRoot $taskRoot 2>&1

        $LASTEXITCODE | Should -Be 0
        ($out | Out-String) | Should -Match 'DRY-RUN'
        Test-Path -LiteralPath $taskRoot | Should -BeFalse
    }

    It 'copies the apply tools and registers one SYSTEM startup task with -Apply' {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        $upgradeRoot = Join-Path $TestDrive 'ProgramData\PowerShell-Upgrade'
        $taskRoot = Join-Path $upgradeRoot '7.7.1\tools'
        $taskName = 'PowerShell 7.7.1 System Upgrade'
        $expectedApply = Join-Path $taskRoot 'apply-powershell-771.ps1'
        $capture = @{
            Registration = $null
            SecuredPaths = [Collections.Generic.List[string]]::new()
        }
        $expectedApplyPattern = [regex]::Escape($expectedApply)
        Mock Test-PowerShellAdministrator { $true }
        Mock Set-PowerShellUpgradeDirectoryAcl {
            $capture.SecuredPaths.Add($Path)
        }
        Mock Register-ScheduledTask {
            $capture.Registration = [pscustomobject]@{
                TaskName = $TaskName
                Action = $Action
                Trigger = $Trigger
                Principal = $Principal
                Settings = $Settings
            }
        }

        . $RegisterScript -TaskRoot $taskRoot -Apply

        Test-Path -LiteralPath (Join-Path $taskRoot 'common.ps1') |
            Should -BeTrue
        Test-Path -LiteralPath $expectedApply | Should -BeTrue
        $capture.SecuredPaths |
            Should -Be @(
                $upgradeRoot,
                (Join-Path $upgradeRoot '7.7.1'),
                $taskRoot
            )
        Should -Invoke Register-ScheduledTask -Times 1 -Exactly `
            -ParameterFilter { $TaskName -eq $taskName }
        $capture.Registration.Action.Execute |
            Should -Match 'System32\\WindowsPowerShell\\v1\.0\\powershell\.exe'
        $capture.Registration.Action.Arguments |
            Should -Match $expectedApplyPattern
        $capture.Registration.Principal.UserId | Should -Be 'SYSTEM'
        $capture.Registration.Principal.LogonType |
            Should -Be 'ServiceAccount'
        $capture.Registration.Principal.RunLevel | Should -Be 'Highest'
    }
}

Describe 'PowerShell 7.7.1 startup apply' {
    BeforeAll {
        $RepoRoot = Split-Path -Parent $PSScriptRoot
        $ApplyScript = Join-Path $RepoRoot 'tools\powershell-771\apply-powershell-771.ps1'
        $CommonScript = Join-Path $RepoRoot 'tools\powershell-771\common.ps1'
    }

    It 'verifies 7.7.1 and unregisters its task' {
        $text = Get-Content $ApplyScript -Raw

        $text | Should -Match 'Invoke-PowerShellSwap'
        $text | Should -Match "'7.7.1'"
        $text | Should -Match 'Unregister-ScheduledTask'
    }

    It 'journals a successful swap and unregisters the one-time task' {
        . $CommonScript
        $workRoot = Join-Path $TestDrive 'apply-success-work'
        $activeRoot = Join-Path $TestDrive 'apply-success\PowerShell\7'
        $stagedRoot = Join-Path $TestDrive 'apply-success\PowerShell\7.7.1-staged'
        $taskName = 'PowerShell 7.7.1 Test Apply'
        $fixedNow = [datetime]'2026-12-24T12:34:56.789'
        $expectedBackup = Join-Path (Split-Path -Parent $activeRoot) `
            '7.6.11-backup-20261224-123456789'
        New-Item $workRoot,$activeRoot,$stagedRoot -ItemType Directory -Force |
            Out-Null
        @{
            Version = '7.7.1'
            StagedRoot = $stagedRoot
        } | ConvertTo-Json |
            Set-Content -LiteralPath (Join-Path $workRoot 'stage.json') `
                -Encoding utf8
        Mock Get-Date { $fixedNow }
        Mock Invoke-PowerShellSwap {
            [pscustomobject]@{
                Success = $true
                Error = $null
                ActiveRoot = $ActiveRoot
                BackupRoot = $BackupRoot
                RollbackSucceeded = $null
                RollbackError = $null
            }
        }
        $verifiedPaths = [Collections.Generic.List[string]]::new()
        Mock Assert-PowerShellExecutable {
            $verifiedPaths.Add("$Path=$ExpectedVersion")
            [pscustomobject]@{
                Success = $true
                Path = $Path
                Version = $ExpectedVersion
            }
        }
        Mock Disable-ScheduledTask {}
        Mock Unregister-ScheduledTask {}

        . $ApplyScript -WorkRoot $workRoot -ActiveRoot $activeRoot `
            -TaskName $taskName

        Should -Invoke Invoke-PowerShellSwap -Times 1 -Exactly `
            -ParameterFilter {
                $ActiveRoot -eq $activeRoot -and
                $StagedRoot -eq $stagedRoot -and
                $BackupRoot -eq $expectedBackup -and
                $Verify -is [scriptblock]
            }
        $verifiedPaths |
            Should -Contain "$(Join-Path $activeRoot 'pwsh.exe')=7.6.11"
        Should -Invoke Unregister-ScheduledTask -Times 1 -Exactly `
            -ParameterFilter { $TaskName -eq $taskName }
        Should -Invoke Disable-ScheduledTask -Times 0 -Exactly
        $result = Get-Content -LiteralPath (Join-Path $workRoot 'result.json') `
            -Raw | ConvertFrom-Json
        $result.Success | Should -BeTrue
        $result.Version | Should -Be '7.7.1'
        $result.BackupRoot | Should -Be $expectedBackup
        Get-Content -LiteralPath (Join-Path $workRoot 'journal.log') -Raw |
            Should -Match 'success'
    }

    It 'disables the task and preserves the backup journal on failure' {
        . $CommonScript
        $workRoot = Join-Path $TestDrive 'apply-failure-work'
        $activeRoot = Join-Path $TestDrive 'apply-failure\PowerShell\7'
        $stagedRoot = Join-Path $TestDrive 'apply-failure\PowerShell\7.7.1-staged'
        $taskName = 'PowerShell 7.7.1 Failed Test Apply'
        $fixedNow = [datetime]'2026-12-24T13:45:12.345'
        $expectedBackup = Join-Path (Split-Path -Parent $activeRoot) `
            '7.6.11-backup-20261224-134512345'
        New-Item $workRoot,$activeRoot,$stagedRoot,$expectedBackup `
            -ItemType Directory -Force | Out-Null
        @{
            Version = '7.7.1'
            StagedRoot = $stagedRoot
        } | ConvertTo-Json |
            Set-Content -LiteralPath (Join-Path $workRoot 'stage.json') `
                -Encoding utf8
        Mock Get-Date { $fixedNow }
        Mock Invoke-PowerShellSwap {
            [pscustomobject]@{
                Success = $false
                Error = 'verification failed'
                ActiveRoot = $ActiveRoot
                BackupRoot = $BackupRoot
                RollbackSucceeded = $false
                RollbackError = 'rollback could not move the backup'
            }
        }
        Mock Assert-PowerShellExecutable {
            [pscustomobject]@{
                Success = $true
                Path = $Path
                Version = $ExpectedVersion
            }
        }
        Mock Disable-ScheduledTask {}
        Mock Unregister-ScheduledTask {}

        {
            . $ApplyScript -WorkRoot $workRoot -ActiveRoot $activeRoot `
                -TaskName $taskName
        } | Should -Throw -ExpectedMessage '*verification failed*'

        Should -Invoke Disable-ScheduledTask -Times 1 -Exactly `
            -ParameterFilter { $TaskName -eq $taskName }
        Should -Invoke Unregister-ScheduledTask -Times 0 -Exactly
        Test-Path -LiteralPath $expectedBackup | Should -BeTrue
        $result = Get-Content -LiteralPath (Join-Path $workRoot 'result.json') `
            -Raw | ConvertFrom-Json
        $result.Success | Should -BeFalse
        $result.Error | Should -Match 'verification failed'
        $result.BackupRoot | Should -Be $expectedBackup
        $journal = Get-Content -LiteralPath (Join-Path $workRoot 'journal.log') `
            -Raw
        $journal | Should -Match 'failed'
        $journal | Should -Match 'rollback could not move the backup'
    }

    It 'disables the task safely when unregister fails after a successful swap' {
        . $CommonScript
        $workRoot = Join-Path $TestDrive 'apply-cleanup-work'
        $activeRoot = Join-Path $TestDrive 'apply-cleanup\PowerShell\7'
        $stagedRoot = Join-Path $TestDrive 'apply-cleanup\PowerShell\7.7.1-staged'
        $taskName = 'PowerShell 7.7.1 Cleanup Test'
        New-Item $workRoot,$activeRoot,$stagedRoot `
            -ItemType Directory -Force | Out-Null
        @{
            Version = '7.7.1'
            StagedRoot = $stagedRoot
        } | ConvertTo-Json |
            Set-Content -LiteralPath (Join-Path $workRoot 'stage.json') `
                -Encoding utf8
        Mock Assert-PowerShellExecutable {
            [pscustomobject]@{
                Success = $true
                Path = $Path
                Version = $ExpectedVersion
            }
        }
        Mock Invoke-PowerShellSwap {
            [pscustomobject]@{
                Success = $true
                Error = $null
                ActiveRoot = $ActiveRoot
                BackupRoot = $BackupRoot
                RollbackSucceeded = $null
                RollbackError = $null
            }
        }
        Mock Unregister-ScheduledTask { throw 'simulated unregister failure' }
        Mock Disable-ScheduledTask {}

        { . $ApplyScript -WorkRoot $workRoot -ActiveRoot $activeRoot `
                -TaskName $taskName } | Should -Not -Throw

        Should -Invoke Disable-ScheduledTask -Times 1 -Exactly `
            -ParameterFilter { $TaskName -eq $taskName }
        $result = Get-Content -LiteralPath (Join-Path $workRoot 'result.json') `
            -Raw | ConvertFrom-Json
        $result.Success | Should -BeTrue
        $result.SwapSucceeded | Should -BeTrue
        $result.TaskAction | Should -Be 'Disabled after unregister failure'
        $result.Warning | Should -Match 'unregister failed'
    }

    It 'still disables the task and writes a result when journaling fails' {
        . $CommonScript
        $workRoot = Join-Path $TestDrive 'apply-journal-work'
        $activeRoot = Join-Path $TestDrive 'apply-journal\PowerShell\7'
        $taskName = 'PowerShell 7.7.1 Journal Test'
        New-Item $workRoot -ItemType Directory -Force | Out-Null
        Mock Add-Content { throw 'simulated locked journal' }
        Mock Assert-PowerShellExecutable {
            [pscustomobject]@{
                Success = $true
                Path = $Path
                Version = $ExpectedVersion
            }
        }
        Mock Disable-ScheduledTask {}
        Mock Unregister-ScheduledTask {}

        {
            . $ApplyScript -WorkRoot $workRoot -ActiveRoot $activeRoot `
                -TaskName $taskName
        } | Should -Throw -ExpectedMessage '*stage manifest not found*'

        Should -Invoke Disable-ScheduledTask -Times 1 -Exactly `
            -ParameterFilter { $TaskName -eq $taskName }
        $resultPath = Join-Path $workRoot 'result.json'
        Test-Path -LiteralPath $resultPath | Should -BeTrue
        $result = Get-Content -LiteralPath $resultPath -Raw | ConvertFrom-Json
        $result.Success | Should -BeFalse
        $result.JournalError | Should -Match 'simulated locked journal'
    }
}

Describe 'PowerShell 7.7.1 rollback' {
    BeforeAll {
        $RepoRoot = Split-Path -Parent $PSScriptRoot
        $RollbackScript = Join-Path $RepoRoot 'tools\powershell-771\rollback-powershell-771.ps1'
    }

    It 'requires a verified 7.6.11 backup and reports the restored version' {
        $text = Get-Content $RollbackScript -Raw

        $text | Should -Match '\[Parameter\(Mandatory\)\]'
        $text | Should -Match 'Assert-PowerShellExecutable'
        $text | Should -Match "'7.6.11'"
        $text | Should -Match 'Restored PowerShell'
    }

    It 'copies the backup into place without deleting the backup' {
        $text = Get-Content $RollbackScript -Raw

        $text | Should -Match 'Copy-Item'
        $text | Should -Not -Match 'Remove-Item[^\r\n]*BackupRoot'
    }

    It 'restores a verified 7.6.11 copy while retaining both directories' {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        $root = Join-Path $TestDrive 'rollback-copy\PowerShell'
        $activeRoot = Join-Path $root '7'
        $backupRoot = Join-Path $root '7.6.11-backup-test'
        $replacementRoot = Join-Path $root `
            '7.7.1-before-rollback-20261224-140000000'
        New-Item $activeRoot,$backupRoot -ItemType Directory -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $activeRoot 'version.txt') `
            -Value '7.7.1'
        Set-Content -LiteralPath (Join-Path $backupRoot 'version.txt') `
            -Value '7.6.11'
        Set-Content -LiteralPath (Join-Path $backupRoot 'pwsh.exe') `
            -Value 'fake backup executable'
        Mock Get-Date { [datetime]'2026-12-24T14:00:00.000' }
        Mock Assert-PowerShellExecutable {
            [pscustomobject]@{
                Success = $true
                Path = $Path
                Version = $ExpectedVersion
            }
        }

        $out = & $RollbackScript -BackupRoot $backupRoot `
            -ActiveRoot $activeRoot 2>&1

        $LASTEXITCODE | Should -Be 0
        ($out | Out-String) | Should -Match 'Restored PowerShell 7.6.11'
        (Get-Content -LiteralPath (Join-Path $activeRoot 'version.txt')) |
            Should -Be '7.6.11'
        (Get-Content -LiteralPath (Join-Path $backupRoot 'version.txt')) |
            Should -Be '7.6.11'
        (Get-Content -LiteralPath (Join-Path $replacementRoot 'version.txt')) |
            Should -Be '7.7.1'
        Should -Invoke Assert-PowerShellExecutable -Times 2 -Exactly `
            -ParameterFilter { $ExpectedVersion -eq '7.6.11' }
    }
}
