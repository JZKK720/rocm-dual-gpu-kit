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

Describe 'Assert-PowerShellExtractionInventory' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
    }

    It 'accepts an extracted tree that exactly matches the ZIP file inventory' {
        $source = Join-Path $TestDrive 'inventory-source'
        $nested = Join-Path $source 'runtime'
        New-Item $nested -ItemType Directory -Force | Out-Null
        Set-Content (Join-Path $source 'pwsh.exe') 'host'
        Set-Content (Join-Path $nested 'host.dll') 'dll'
        $archive = Join-Path $TestDrive 'inventory.zip'
        Compress-Archive -Path (Join-Path $source '*') `
            -DestinationPath $archive
        $extract = Join-Path $TestDrive 'inventory-extract'
        Expand-Archive -LiteralPath $archive -DestinationPath $extract

        $result = Assert-PowerShellExtractionInventory `
            -ArchivePath $archive -ExtractPath $extract

        $result.Success | Should -BeTrue
        $result.FileCount | Should -Be 2
    }

    It 'rejects files in the extracted tree that are absent from the ZIP' {
        $source = Join-Path $TestDrive 'inventory-extra-source'
        New-Item $source -ItemType Directory -Force | Out-Null
        Set-Content (Join-Path $source 'pwsh.exe') 'host'
        $archive = Join-Path $TestDrive 'inventory-extra.zip'
        Compress-Archive -Path (Join-Path $source '*') `
            -DestinationPath $archive
        $extract = Join-Path $TestDrive 'inventory-extra-extract'
        Expand-Archive -LiteralPath $archive -DestinationPath $extract
        Set-Content (Join-Path $extract 'unexpected.dll') 'extra'

        {
            Assert-PowerShellExtractionInventory `
                -ArchivePath $archive -ExtractPath $extract
        } | Should -Throw -ExpectedMessage '*unexpected.dll*'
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

Describe 'Assert-PowerShellScriptIntegrity' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
    }

    It 'accepts a regular file with the pinned SHA256' {
        $path = Join-Path $TestDrive 'apply.ps1'
        Set-Content -LiteralPath $path -Value 'Write-Output "trusted"' `
            -NoNewline
        $sha256 = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash

        $result = Assert-PowerShellScriptIntegrity -Path $path `
            -ExpectedSha256 $sha256 -Name 'SourceApplyScript'

        $result.Success | Should -BeTrue
        $result.Sha256 | Should -Be $sha256
    }

    It 'accepts LF and CRLF representations of the same script' {
        $lfPath = Join-Path $TestDrive 'apply-lf.ps1'
        $crlfPath = Join-Path $TestDrive 'apply-crlf.ps1'
        $encoding = [Text.UTF8Encoding]::new($false)
        [IO.File]::WriteAllText(
            $lfPath,
            "Write-Output 'trusted'`nWrite-Output 'still trusted'",
            $encoding
        )
        [IO.File]::WriteAllText(
            $crlfPath,
            "Write-Output 'trusted'`r`nWrite-Output 'still trusted'",
            $encoding
        )
        $expected = (Get-FileHash -LiteralPath $lfPath -Algorithm SHA256).Hash

        {
            Assert-PowerShellScriptIntegrity -Path $lfPath `
                -ExpectedSha256 $expected -Name 'SourceApplyScript'
            Assert-PowerShellScriptIntegrity -Path $crlfPath `
                -ExpectedSha256 $expected -Name 'DestinationApplyScript'
        } | Should -Not -Throw
    }

    It 'rejects non-line-ending changes under canonical hashing' {
        $trustedPath = Join-Path $TestDrive 'canonical-trusted.ps1'
        $tamperedPath = Join-Path $TestDrive 'canonical-tampered.ps1'
        $encoding = [Text.UTF8Encoding]::new($false)
        [IO.File]::WriteAllText(
            $trustedPath,
            "Write-Output 'trusted'`n",
            $encoding
        )
        [IO.File]::WriteAllText(
            $tamperedPath,
            "Write-Output 'tampered'`r`n",
            $encoding
        )
        $expected = (Get-FileHash -LiteralPath $trustedPath `
            -Algorithm SHA256).Hash

        {
            Assert-PowerShellScriptIntegrity -Path $tamperedPath `
                -ExpectedSha256 $expected -Name 'DestinationApplyScript'
        } | Should -Throw -ExpectedMessage '*SHA256 mismatch*'
    }

    It 'rejects a file whose SHA256 differs from the pinned source' {
        $path = Join-Path $TestDrive 'apply-tampered.ps1'
        Set-Content -LiteralPath $path -Value 'Write-Output "tampered"'

        {
            Assert-PowerShellScriptIntegrity -Path $path `
                -ExpectedSha256 ('0' * 64) -Name 'SourceApplyScript'
        } | Should -Throw -ExpectedMessage '*SHA256 mismatch*'
    }

    It 'rejects a reparse point before trusting its hash' {
        $path = Join-Path $TestDrive 'apply-reparse.ps1'
        $script:reparseScriptPath = $path
        Set-Content -LiteralPath $path -Value 'Write-Output "linked"'
        Mock Get-Item {
            [pscustomobject]@{
                FullName = $path
                Attributes = [IO.FileAttributes]::Archive -bor `
                    [IO.FileAttributes]::ReparsePoint
            }
        } -ParameterFilter {
            $LiteralPath -eq $script:reparseScriptPath
        }
        $script:scriptHashCalled = $false
        Mock Get-PowerShellScriptCanonicalSha256 {
            $script:scriptHashCalled = $true
            throw 'hash must not run for a reparse point'
        } -ParameterFilter {
            $Path -eq $script:reparseScriptPath
        }

        {
            Assert-PowerShellScriptIntegrity -Path $path `
                -ExpectedSha256 ('0' * 64) -Name 'DestinationApplyScript'
        } | Should -Throw -ExpectedMessage '*reparse point*'
        $script:scriptHashCalled | Should -BeFalse
    }
}

Describe 'Assert-PowerShellExecutable' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        Mock Assert-PowerShellUpgradeTreeSecurity {}
        foreach ($name in @(
            'pwsh.dll',
            'System.Management.Automation.dll',
            'Microsoft.PowerShell.ConsoleHost.dll',
            'hostfxr.dll',
            'hostpolicy.dll'
        )) {
            Set-Content -LiteralPath (Join-Path $TestDrive $name) `
                -Value 'signed host dependency'
        }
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

    It 'rejects an insecure containing tree before executing PowerShell' {
        $path = Join-Path $TestDrive 'insecure-pwsh.ps1'
        $marker = Join-Path $TestDrive 'pwsh-executed.txt'
        @"
param([switch]`$NoProfile, [string]`$Command)
Set-Content -LiteralPath '$marker' -Value 'executed'
'7.6.11'
"@ | Set-Content -LiteralPath $path -Encoding utf8
        Mock Assert-PowerShellUpgradeTreeSecurity {
            throw 'containing PowerShell tree grants unauthorized write access'
        }
        Mock Assert-MicrosoftSignature {
            [pscustomobject]@{ Status = 'Valid' }
        }

        {
            Assert-PowerShellExecutable -Path $path `
                -ExpectedVersion '7.6.11'
        } | Should -Throw -ExpectedMessage '*unauthorized write access*'
        Test-Path -LiteralPath $marker | Should -BeFalse
        Should -Invoke Assert-PowerShellUpgradeTreeSecurity -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $TestDrive }
        Should -Invoke Assert-MicrosoftSignature -Times 0 -Exactly
    }

    It 'validates every required signed host DLL before execution' {
        $path = Join-Path $TestDrive 'signed-pwsh.ps1'
        @'
param([switch]$NoProfile, [string]$Command)
'7.6.11'
'@ | Set-Content -LiteralPath $path -Encoding utf8
        foreach ($name in @(
            'pwsh.dll',
            'System.Management.Automation.dll',
            'Microsoft.PowerShell.ConsoleHost.dll',
            'hostfxr.dll',
            'hostpolicy.dll'
        )) {
            Set-Content -LiteralPath (Join-Path $TestDrive $name) `
                -Value 'signed host dependency'
        }
        Mock Assert-MicrosoftSignature {
            [pscustomobject]@{
                Status = 'Valid'
                SignerSubject = 'CN=Microsoft Corporation'
            }
        }

        Assert-PowerShellExecutable -Path $path -ExpectedVersion '7.6.11' |
            Out-Null

        Should -Invoke Assert-MicrosoftSignature -Times 6 -Exactly
    }

    It 'rejects a missing required host DLL before execution' {
        $path = Join-Path $TestDrive 'missing-host-pwsh.ps1'
        $marker = Join-Path $TestDrive 'missing-host-executed.txt'
        Remove-Item -LiteralPath (Join-Path $TestDrive 'hostfxr.dll') `
            -Force
        @"
param([switch]`$NoProfile, [string]`$Command)
Set-Content -LiteralPath '$marker' -Value 'executed'
'7.6.11'
"@ | Set-Content -LiteralPath $path -Encoding utf8
        Mock Assert-MicrosoftSignature {
            [pscustomobject]@{
                Status = 'Valid'
                SignerSubject = 'CN=Microsoft Corporation'
            }
        }

        {
            Assert-PowerShellExecutable -Path $path `
                -ExpectedVersion '7.6.11'
        } | Should -Throw -ExpectedMessage '*required host DLL*'
        Test-Path -LiteralPath $marker | Should -BeFalse
    }
}

Describe 'Assert-PowerShellRootIdle' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        Mock Assert-PowerShellUpgradePath {}
    }

    It 'rejects a process whose executable is beneath the active root' {
        $activeRoot = 'C:\Program Files\PowerShell\7'
        Mock Get-CimInstance {
            [pscustomobject]@{
                ProcessId = 7711
                Name = 'pwsh.exe'
                ExecutablePath = "$activeRoot\pwsh.exe"
            }
        }

        {
            Assert-PowerShellRootIdle -ActiveRoot $activeRoot
        } | Should -Throw -ExpectedMessage '*PID 7711*active root*'
    }

    It 'allows processes outside the active root' {
        Mock Get-CimInstance {
            [pscustomobject]@{
                ProcessId = 7712
                Name = 'pwsh.exe'
                ExecutablePath = 'C:\Portable\pwsh.exe'
            }
        }

        {
            Assert-PowerShellRootIdle `
                -ActiveRoot 'C:\Program Files\PowerShell\7'
        } | Should -Not -Throw
    }
}

Describe 'Set-PowerShellUpgradeDirectoryAcl' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
    }

    It 'grants SYSTEM and Administrators full control plus authenticated read access' {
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
        $rules.Count | Should -Be 3
        $rules.IdentityReference | Should -Contain 'NT AUTHORITY\SYSTEM'
        $rules.IdentityReference | Should -Contain 'BUILTIN\Administrators'
        $privilegedRules = @(
            $rules | Where-Object {
                $_.FileSystemRights -eq
                    [Security.AccessControl.FileSystemRights]::FullControl
            }
        )
        $privilegedRules.Count | Should -Be 2
        $privilegedRules | ForEach-Object {
            $_.FileSystemRights | Should -Be 'FullControl'
            $_.AccessControlType | Should -Be 'Allow'
            $_.InheritanceFlags | Should -Be 'ContainerInherit, ObjectInherit'
        }
        $authenticatedRule = @(
            $rules | Where-Object {
                $_.IdentityReference.Translate(
                    [Security.Principal.SecurityIdentifier]
                ).Value -eq 'S-1-5-11'
            }
        )
        $authenticatedRule.Count | Should -Be 1
        (
            [int]$authenticatedRule[0].FileSystemRights
        ) | Should -Be (
            [int](
                [Security.AccessControl.FileSystemRights]::ReadAndExecute -bor
                [Security.AccessControl.FileSystemRights]::Synchronize
            )
        )
        $authenticatedRule[0].AccessControlType | Should -Be 'Allow'
        $authenticatedRule[0].InheritanceFlags |
            Should -Be 'ContainerInherit, ObjectInherit'
        (
            [int]$authenticatedRule[0].FileSystemRights -band
            [int][Security.AccessControl.FileSystemRights]::Write
        ) | Should -Be 0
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

Describe 'PowerShell upgrade path and tree security' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
    }

    It 'accepts only the exact production task root' {
        $taskRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1\tools'

        $result = Assert-PowerShellUpgradePath -Path $taskRoot `
            -ExpectedPath $taskRoot -Name 'TaskRoot'

        $result.Path | Should -BeExactly $taskRoot
        $result.ExpectedPath | Should -BeExactly $taskRoot

        {
            Assert-PowerShellUpgradePath `
                -Path 'C:\ProgramData\PowerShell-Upgrade\other\tools' `
                -ExpectedPath $taskRoot -Name 'TaskRoot'
        } | Should -Throw -ExpectedMessage '*TaskRoot*'
    }

    It 'rejects a reparse point in an exact path ancestor' {
        $taskRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1\tools'
        $ancestor = 'C:\ProgramData\PowerShell-Upgrade'
        Mock Get-Item {
            [pscustomobject]@{
                FullName = $ancestor
                PSIsContainer = $true
                Attributes = [IO.FileAttributes]::Directory -bor `
                    [IO.FileAttributes]::ReparsePoint
            }
        } -ParameterFilter { $LiteralPath -eq $ancestor }

        {
            Assert-PowerShellUpgradePath -Path $taskRoot `
                -ExpectedPath $taskRoot -Name 'TaskRoot'
        } | Should -Throw -ExpectedMessage (
            '*TaskRoot*reparse point*C:\ProgramData\PowerShell-Upgrade*'
        )
    }

    It 'rejects a reparse-point directory' {
        $path = Join-Path $TestDrive 'reparse-root'
        New-Item $path -ItemType Directory -Force | Out-Null
        Mock Get-Item {
            [pscustomobject]@{
                FullName = $path
                PSIsContainer = $true
                Attributes = [IO.FileAttributes]::Directory -bor `
                    [IO.FileAttributes]::ReparsePoint
            }
        }

        { Assert-PowerShellUpgradeTreeSecurity -Path $path } |
            Should -Throw -ExpectedMessage '*reparse point*'
    }

    It 'rejects a reparse-point file' {
        $path = Join-Path $TestDrive 'reparse-file.dll'
        Set-Content -LiteralPath $path -Value 'fake'
        Mock Get-Item {
            [pscustomobject]@{
                FullName = $path
                PSIsContainer = $false
                Attributes = [IO.FileAttributes]::Archive -bor `
                    [IO.FileAttributes]::ReparsePoint
            }
        }

        { Assert-PowerShellUpgradeTreeSecurity -Path $path } |
            Should -Throw -ExpectedMessage '*reparse point*'
    }

    It 'rejects Authenticated Users <Rights> access' -TestCases @(
        @{
            Rights = [Security.AccessControl.FileSystemRights]::Modify
        },
        @{
            Rights = [Security.AccessControl.FileSystemRights]::Write
        }
    ) {
        param($Rights)
        $rightsToReject = $Rights
        $root = Join-Path $TestDrive 'insecure-tree'
        $file = Join-Path $root 'System.Management.Automation.dll'
        New-Item $root -ItemType Directory -Force | Out-Null
        Set-Content -LiteralPath $file -Value 'fake'
        $systemSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
        $administratorsSid = [Security.Principal.SecurityIdentifier]::new(
            'S-1-5-32-544'
        )
        $authenticatedSid = [Security.Principal.SecurityIdentifier]::new(
            'S-1-5-11'
        )
        Mock Get-Acl {
            $acl = if ((Get-Item -LiteralPath $LiteralPath).PSIsContainer) {
                [Security.AccessControl.DirectorySecurity]::new()
            } else {
                [Security.AccessControl.FileSecurity]::new()
            }
            $acl.SetOwner($administratorsSid)
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($sid in @($systemSid, $administratorsSid)) {
                $inheritance = if (
                    (Get-Item -LiteralPath $LiteralPath).PSIsContainer
                ) {
                    (
                        [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
                        [Security.AccessControl.InheritanceFlags]::ObjectInherit
                    )
                } else {
                    [Security.AccessControl.InheritanceFlags]::None
                }
                $acl.AddAccessRule(
                    [Security.AccessControl.FileSystemAccessRule]::new(
                        $sid,
                        [Security.AccessControl.FileSystemRights]::FullControl,
                        $inheritance,
                        [Security.AccessControl.PropagationFlags]::None,
                        [Security.AccessControl.AccessControlType]::Allow
                    )
                )
            }
            if ($LiteralPath -eq $file) {
                $acl.AddAccessRule(
                    [Security.AccessControl.FileSystemAccessRule]::new(
                        $authenticatedSid,
                        $rightsToReject,
                        [Security.AccessControl.InheritanceFlags]::None,
                        [Security.AccessControl.PropagationFlags]::None,
                        [Security.AccessControl.AccessControlType]::Allow
                    )
                )
            }
            $acl
        }

        { Assert-PowerShellUpgradeTreeSecurity -Path $root } |
            Should -Throw -ExpectedMessage '*write access*'
    }

    It 'accepts secured SYSTEM, Administrators, and authenticated read access' {
        $root = Join-Path $TestDrive 'secured-tree'
        $file = Join-Path $root 'pwsh.exe'
        New-Item $root -ItemType Directory -Force | Out-Null
        Set-Content -LiteralPath $file -Value 'fake'
        $systemSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
        $administratorsSid = [Security.Principal.SecurityIdentifier]::new(
            'S-1-5-32-544'
        )
        $authenticatedSid = [Security.Principal.SecurityIdentifier]::new(
            'S-1-5-11'
        )
        Mock Get-Acl {
            $isDirectory = (Get-Item -LiteralPath $LiteralPath).PSIsContainer
            $acl = if ($isDirectory) {
                [Security.AccessControl.DirectorySecurity]::new()
            } else {
                [Security.AccessControl.FileSecurity]::new()
            }
            $acl.SetOwner($administratorsSid)
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($sid in @($systemSid, $administratorsSid)) {
                $inheritance = if ($isDirectory) {
                    (
                        [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
                        [Security.AccessControl.InheritanceFlags]::ObjectInherit
                    )
                } else {
                    [Security.AccessControl.InheritanceFlags]::None
                }
                $acl.AddAccessRule(
                    [Security.AccessControl.FileSystemAccessRule]::new(
                        $sid,
                        [Security.AccessControl.FileSystemRights]::FullControl,
                        $inheritance,
                        [Security.AccessControl.PropagationFlags]::None,
                        [Security.AccessControl.AccessControlType]::Allow
                    )
                )
            }
            $acl.AddAccessRule(
                [Security.AccessControl.FileSystemAccessRule]::new(
                    $authenticatedSid,
                    [Security.AccessControl.FileSystemRights]::ReadAndExecute,
                    $inheritance,
                    [Security.AccessControl.PropagationFlags]::None,
                    [Security.AccessControl.AccessControlType]::Allow
                )
            )
            $acl
        }

        {
            Assert-PowerShellUpgradeTreeSecurity -Path $root
        } | Should -Not -Throw
    }

    It 'accepts read-only inherited Program Files ACL entries' {
        $root = Join-Path $TestDrive 'installed-powershell'
        New-Item $root -ItemType Directory -Force | Out-Null
        $systemSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
        $administratorsSid = [Security.Principal.SecurityIdentifier]::new(
            'S-1-5-32-544'
        )
        $trustedInstallerSid = [Security.Principal.SecurityIdentifier]::new(
            'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
        )
        $usersSid = [Security.Principal.SecurityIdentifier]::new(
            'S-1-5-32-545'
        )
        $creatorOwnerSid = [Security.Principal.SecurityIdentifier]::new(
            'S-1-3-0'
        )
        Mock Get-Acl {
            $acl = [Security.AccessControl.DirectorySecurity]::new()
            $acl.SetOwner($systemSid)
            $acl.SetAccessRuleProtection($false, $true)
            $inheritance = (
                [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
                [Security.AccessControl.InheritanceFlags]::ObjectInherit
            )
            foreach ($sid in @(
                    $systemSid,
                    $administratorsSid,
                    $trustedInstallerSid
                )) {
                $acl.AddAccessRule(
                    [Security.AccessControl.FileSystemAccessRule]::new(
                        $sid,
                        [Security.AccessControl.FileSystemRights]::FullControl,
                        $inheritance,
                        [Security.AccessControl.PropagationFlags]::None,
                        [Security.AccessControl.AccessControlType]::Allow
                    )
                )
            }
            $acl.AddAccessRule(
                [Security.AccessControl.FileSystemAccessRule]::new(
                    $usersSid,
                    [Security.AccessControl.FileSystemRights]::ReadAndExecute,
                    $inheritance,
                    [Security.AccessControl.PropagationFlags]::None,
                    [Security.AccessControl.AccessControlType]::Allow
                )
            )
            $acl.AddAccessRule(
                [Security.AccessControl.FileSystemAccessRule]::new(
                    $creatorOwnerSid,
                    [Security.AccessControl.FileSystemRights]::FullControl,
                    $inheritance,
                    [Security.AccessControl.PropagationFlags]::InheritOnly,
                    [Security.AccessControl.AccessControlType]::Allow
                )
            )
            $acl
        }

        {
            Assert-PowerShellUpgradeTreeSecurity -Path $root `
                -AllowProgramFilesAcls
        } | Should -Not -Throw
    }

    It 'accepts unresolved but read-only Program Files principals' {
        $root = Join-Path $TestDrive 'installed-powershell-unresolved'
        New-Item $root -ItemType Directory -Force | Out-Null
        $systemSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
        $identity = [pscustomobject]@{
            DisplayName = 'APPLICATION PACKAGE AUTHORITY\UNRESOLVED'
        }
        $identity | Add-Member -MemberType ScriptMethod -Name Translate -Value {
            throw 'The source security identifier could not be resolved.'
        }
        $rule = [pscustomobject]@{
            IdentityReference = $identity
            FileSystemRights =
                [Security.AccessControl.FileSystemRights]::ReadAndExecute
            AccessControlType =
                [Security.AccessControl.AccessControlType]::Allow
        }
        $acl = [pscustomobject]@{
            Access = @($rule)
            AreAccessRulesProtected = $false
        }
        $acl | Add-Member -MemberType ScriptMethod -Name GetOwner -Value {
            $systemSid
        }
        Mock Get-Acl { $acl }

        {
            Assert-PowerShellUpgradeTreeSecurity -Path $root `
                -AllowProgramFilesAcls
        } | Should -Not -Throw
    }

    It 'secures every directory and file in a copied tree' {
        $root = Join-Path $TestDrive 'set-secured-tree'
        $file = Join-Path $root 'common.ps1'
        New-Item $root -ItemType Directory -Force | Out-Null
        Set-Content -LiteralPath $file -Value 'function Test {}'
        $capture = [Collections.Generic.List[object]]::new()
        Mock Set-Acl {
            $capture.Add(
                [pscustomobject]@{
                    Path = $LiteralPath
                    Acl = $AclObject
                }
            )
        }

        $result = Set-PowerShellUpgradeTreeSecurity -Path $root

        $result.ItemCount | Should -Be 2
        Should -Invoke Set-Acl -Times 2 -Exactly
        $capture.Path | Should -Contain $root
        $capture.Path | Should -Contain $file
        $capture | ForEach-Object {
            $_.Acl.AreAccessRulesProtected | Should -BeTrue
            $_.Acl.GetOwner(
                [Security.Principal.SecurityIdentifier]
            ).Value | Should -Be 'S-1-5-32-544'
            $rules = @($_.Acl.Access)
            $rules.Count | Should -Be 3
            $privilegedRules = @(
                $rules | Where-Object {
                    $_.FileSystemRights -eq
                        [Security.AccessControl.FileSystemRights]::FullControl
                }
            )
            $privilegedRules.Count | Should -Be 2
            $privilegedRules | ForEach-Object {
                $_.FileSystemRights | Should -Be 'FullControl'
                $_.AccessControlType | Should -Be 'Allow'
            }
            $authenticatedRule = @(
                $rules | Where-Object {
                    $_.IdentityReference.Translate(
                        [Security.Principal.SecurityIdentifier]
                    ).Value -eq 'S-1-5-11'
                }
            )
            $authenticatedRule.Count | Should -Be 1
            (
                [int]$authenticatedRule[0].FileSystemRights
            ) | Should -Be (
                [int](
                    [Security.AccessControl.FileSystemRights]::ReadAndExecute -bor
                    [Security.AccessControl.FileSystemRights]::Synchronize
                )
            )
            $authenticatedRule[0].AccessControlType | Should -Be 'Allow'
            if ($_.Path -eq $root) {
                $authenticatedRule[0].InheritanceFlags |
                    Should -Be 'ContainerInherit, ObjectInherit'
            } else {
                $authenticatedRule[0].InheritanceFlags | Should -Be 'None'
            }
        }
    }
}

Describe 'Assert-PowerShellStageManifest' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        $script:stagePath =
            'C:\ProgramData\PowerShell-Upgrade\7.7.1\stage.json'
        $script:validStage = [ordered]@{
            Version = '7.7.1'
            SourceUrl = 'https://github.com/PowerShell/PowerShell/releases/download/v7.7.1/PowerShell-7.7.1-win-x64.zip'
            Sha256 = '8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48'
            ArchivePath = 'C:\ProgramData\PowerShell-Upgrade\7.7.1\PowerShell-7.7.1-win-x64.zip'
            StagedRoot = 'C:\Program Files\PowerShell\7.7.1-staged'
            Created = '2026-12-24T11:30:12.0830000+07:00'
        }
        Mock Get-Item {
            [pscustomobject]@{
                FullName = $stagePath
                PSIsContainer = $false
                Attributes = [IO.FileAttributes]::Archive
            }
        }
        Mock Get-Content {
            $validStage | ConvertTo-Json
        }
        Mock Assert-PowerShellUpgradeTreeSecurity {
            [pscustomobject]@{
                Success = $true
                Path = $Path
            }
        }
    }

    It 'rejects a tampered stage manifest field' -TestCases @(
        @{
            Field = 'Version'
            Value = '7.7.2'
            Message = '*stage version*'
        },
        @{
            Field = 'SourceUrl'
            Value = 'https://example.invalid/PowerShell.zip'
            Message = '*source URL*'
        },
        @{
            Field = 'Sha256'
            Value = ('0' * 64)
            Message = '*SHA256*'
        },
        @{
            Field = 'ArchivePath'
            Value = 'c:\programdata\PowerShell-Upgrade\7.7.1\PowerShell-7.7.1-win-x64.zip'
            Message = '*ArchivePath*'
        },
        @{
            Field = 'StagedRoot'
            Value = 'C:\temp\PowerShell\7.7.1-staged'
            Message = '*StagedRoot*'
        }
    ) {
        param($Field, $Value, $Message)
        $tampered = [ordered]@{}
        foreach ($entry in $validStage.GetEnumerator()) {
            $tampered[$entry.Key] = $entry.Value
        }
        $tampered[$Field] = $Value
        Mock Get-Content { $tampered | ConvertTo-Json }

        { Assert-PowerShellStageManifest -Path $stagePath } |
            Should -Throw -ExpectedMessage $Message
    }

    It 'rejects a stage manifest property with the wrong key casing' {
        $wrongCase = [ordered]@{}
        foreach ($entry in $validStage.GetEnumerator()) {
            $name = if ($entry.Key -ceq 'Version') {
                'version'
            } else {
                $entry.Key
            }
            $wrongCase[$name] = $entry.Value
        }
        Mock Get-Content { $wrongCase | ConvertTo-Json }

        { Assert-PowerShellStageManifest -Path $stagePath } |
            Should -Throw -ExpectedMessage '*properties are not exact*'
    }

    It 'rejects a non-string <Field> stage manifest property' -TestCases @(
        @{ Field = 'ArchivePath'; Value = 1 },
        @{ Field = 'Created'; Value = 20261224 },
        @{ Field = 'Sha256'; Value = 1 },
        @{ Field = 'SourceUrl'; Value = 1 },
        @{ Field = 'StagedRoot'; Value = 1 },
        @{ Field = 'Version'; Value = 771 }
    ) {
        param($Field, $Value)
        $invalid = [ordered]@{}
        foreach ($entry in $validStage.GetEnumerator()) {
            $invalid[$entry.Key] = $entry.Value
        }
        $invalid[$Field] = $Value
        Mock Get-Content { $invalid | ConvertTo-Json }

        { Assert-PowerShellStageManifest -Path $stagePath } |
            Should -Throw -ExpectedMessage (
                "*property $Field must be a string*"
            )
    }

    It 'rejects a Created string that is not strict round-trip ISO-8601' {
        $invalid = [ordered]@{}
        foreach ($entry in $validStage.GetEnumerator()) {
            $invalid[$entry.Key] = $entry.Value
        }
        $invalid.Created = '2026-12-24T11:30:12+07:00'
        Mock Get-Content { $invalid | ConvertTo-Json }

        { Assert-PowerShellStageManifest -Path $stagePath } |
            Should -Throw -ExpectedMessage (
                '*Created value is not a strict round-trip ISO-8601 timestamp*'
            )
    }

    It 'rejects a stage manifest reparse point before reading it' {
        Mock Get-Item {
            [pscustomobject]@{
                FullName = $stagePath
                PSIsContainer = $false
                Attributes = [IO.FileAttributes]::Archive -bor `
                    [IO.FileAttributes]::ReparsePoint
            }
        }

        { Assert-PowerShellStageManifest -Path $stagePath } |
            Should -Throw -ExpectedMessage '*reparse point*'
        Should -Invoke Get-Content -Times 0 -Exactly
    }

    It 'rejects an unsecured staged tree' {
        Mock Assert-PowerShellUpgradeTreeSecurity {
            if ($Path -eq 'C:\Program Files\PowerShell\7.7.1-staged') {
                throw 'staged tree has write access for an unauthorized principal'
            }
        }

        { Assert-PowerShellStageManifest -Path $stagePath } |
            Should -Throw -ExpectedMessage '*unauthorized principal*'
    }

    It 'accepts the exact manifest and secured production trees' {
        $result = Assert-PowerShellStageManifest -Path $stagePath

        $result.Success | Should -BeTrue
        $result.StagePath | Should -BeExactly $stagePath
        $result.StagedRoot |
            Should -BeExactly 'C:\Program Files\PowerShell\7.7.1-staged'
        Should -Invoke Assert-PowerShellUpgradeTreeSecurity -Times 2 -Exactly
    }
}

Describe 'Assert-StagedPowerShell' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        Mock Assert-PowerShellUpgradeTreeSecurity {}
        foreach ($name in @(
            'pwsh.dll',
            'System.Management.Automation.dll',
            'Microsoft.PowerShell.ConsoleHost.dll',
            'hostfxr.dll',
            'hostpolicy.dll'
        )) {
            Set-Content -LiteralPath (Join-Path $TestDrive $name) `
                -Value 'signed host dependency'
        }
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
        Should -Invoke Assert-MicrosoftSignature -Times 6 -Exactly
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

    It 'rejects an insecure staged tree before executing PowerShell' {
        $stagedPath = Join-Path $TestDrive 'insecure-staged-pwsh.ps1'
        $marker = Join-Path $TestDrive 'staged-pwsh-executed.txt'
        @"
param([switch]`$NoProfile, [string]`$Command)
Set-Content -LiteralPath '$marker' -Value 'executed'
'7.7.1'
"@ | Set-Content -LiteralPath $stagedPath -Encoding utf8
        Mock Assert-PowerShellUpgradeTreeSecurity {
            throw 'staged PowerShell tree grants unauthorized write access'
        }
        Mock Assert-MicrosoftSignature {
            [pscustomobject]@{ Status = 'Valid' }
        }

        { Assert-StagedPowerShell -Path $stagedPath } |
            Should -Throw -ExpectedMessage '*unauthorized write access*'
        Test-Path -LiteralPath $marker | Should -BeFalse
        Should -Invoke Assert-PowerShellUpgradeTreeSecurity -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $TestDrive }
        Should -Invoke Assert-MicrosoftSignature -Times 0 -Exactly
    }

    It 'validates every required host DLL before executing staged PowerShell' {
        $stagedPath = Join-Path $TestDrive 'staged-signed-pwsh.ps1'
        @'
param([switch]$NoProfile, [string]$Command)
'7.7.1'
'@ | Set-Content -LiteralPath $stagedPath -Encoding utf8
        foreach ($name in @(
            'pwsh.dll',
            'System.Management.Automation.dll',
            'Microsoft.PowerShell.ConsoleHost.dll',
            'hostfxr.dll',
            'hostpolicy.dll'
        )) {
            Set-Content -LiteralPath (Join-Path $TestDrive $name) `
                -Value 'signed host dependency'
        }
        Mock Assert-MicrosoftSignature {
            [pscustomobject]@{
                Status = 'Valid'
                SignerSubject = 'CN=Microsoft Corporation'
            }
        }

        Assert-StagedPowerShell -Path $stagedPath | Out-Null

        Should -Invoke Assert-MicrosoftSignature -Times 6 -Exactly
    }
}

Describe 'Restore-PowerShellSwap' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        Mock Assert-PowerShellUpgradePath {}
    }

    It 'restores the backup and returns a structured result' {
        $active = Join-Path $TestDrive 'Restore\PowerShell\7'
        $backup = Join-Path $TestDrive `
            'Restore\PowerShell\7.6.11-backup-20261224-120000001'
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

    It 'refuses to restore while a process is running beneath the active root' {
        $active = Join-Path $TestDrive 'Restore-locked\PowerShell\7'
        $backup = Join-Path $TestDrive `
            'Restore-locked\PowerShell\7.6.11-backup-20261224-120000009'
        New-Item $active,$backup -ItemType Directory -Force | Out-Null
        Mock Get-CimInstance {
            [pscustomobject]@{
                ProcessId = 7719
                ExecutablePath = Join-Path $active 'pwsh.exe'
            }
        }
        Mock Move-Item {}
        Mock Remove-Item {}

        {
            Restore-PowerShellSwap -ActiveRoot $active -BackupRoot $backup
        } | Should -Throw -ExpectedMessage '*active root*PID 7719*'
        Should -Invoke Move-Item -Times 0 -Exactly
        Should -Invoke Remove-Item -Times 0 -Exactly
    }
}

Describe 'Invoke-PowerShellSwap' {
    BeforeEach {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        Mock Assert-PowerShellUpgradePath {}
    }

    It 'moves the old directory aside and the staged directory into place' {
        $active = Join-Path $TestDrive 'PowerShell\7'
        $staged = Join-Path $TestDrive 'PowerShell\7.7.1-staged'
        $backup = Join-Path $TestDrive `
            'PowerShell\7.6.11-backup-20261224-120000001'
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
        $backup = Join-Path $TestDrive `
            'PowerShell-fail\7.6.11-backup-20261224-120000002'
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
        $backup = Join-Path $TestDrive `
            'PowerShell-partial-move\7.6.11-backup-20261224-120000003'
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
        $backup = Join-Path $TestDrive `
            'PowerShell-new-partial-move\7.6.11-backup-20261224-120000004'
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
        $backup = Join-Path $TestDrive `
            'PowerShell-move-error\7.6.11-backup-20261224-120000005'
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
        $backup = Join-Path $TestDrive `
            'PowerShell-restore-error\7.6.11-backup-20261224-120000006'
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
        $backup = Join-Path $TestDrive `
            'PowerShell-remove-error\7.6.11-backup-20261224-120000007'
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

    It 'refuses a swap while a process is running beneath the active root' {
        $active = Join-Path $TestDrive 'PowerShell-process-lock\7'
        $staged = Join-Path $TestDrive `
            'PowerShell-process-lock\7.7.1-staged'
        $backup = Join-Path $TestDrive `
            'PowerShell-process-lock\7.6.11-backup-20261224-120000008'
        New-Item $active,$staged -ItemType Directory -Force | Out-Null
        Mock Get-CimInstance {
            [pscustomobject]@{
                ProcessId = 7718
                ExecutablePath = Join-Path $active 'pwsh.exe'
            }
        }
        Mock Move-Item {}

        {
            Invoke-PowerShellSwap -ActiveRoot $active `
                -StagedRoot $staged -BackupRoot $backup -Verify { $true }
        } | Should -Throw -ExpectedMessage '*active root*PID 7718*'
        Should -Invoke Move-Item -Times 0 -Exactly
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

    It 'pins and secures both production staging trees' {
        $script = Get-Content -LiteralPath $StageScript -Raw

        $script | Should -Match 'C:\\ProgramData\\PowerShell-Upgrade\\7\.7\.1'
        $script | Should -Match 'C:\\Program Files\\PowerShell\\7\.7\.1-staged'
        $script | Should -Match 'Assert-PowerShellUpgradePath'
        $script | Should -Match 'Set-PowerShellUpgradeTreeSecurity'
        $script | Should -Match 'Assert-PowerShellUpgradeTreeSecurity'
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
        $workRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1'
        $stagedRoot = 'C:\Program Files\PowerShell\7.7.1-staged'
        $archivePath = Join-Path $workRoot 'PowerShell-7.7.1-win-x64.zip'
        $extractPath = Join-Path $workRoot 'extract'
        $pwshPath = Join-Path $extractPath 'pwsh.exe'
        $manifestPath = Join-Path $workRoot 'stage.json'
        $downloadUrl = 'https://github.com/PowerShell/PowerShell/releases/download/v7.7.1/PowerShell-7.7.1-win-x64.zip'
        $expectedSha256 = '8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48'
        $fixedCreated = [datetime]'2026-12-24T11:30:12.0830000'
        $events = [System.Collections.Generic.List[string]]::new()
        $capture = @{ Manifest = $null }
        $upgradeRoot = 'C:\ProgramData\PowerShell-Upgrade'

        Mock New-Item {
            $events.Add("create:$Path")
        }
        Mock Remove-Item {}
        Mock Test-Path { $false }
        Mock Move-Item {
            $events.Add('move')
        }
        Mock Set-PowerShellUpgradeDirectoryAcl {
            $events.Add("secure-parent:$Path")
        }
        Mock Set-PowerShellUpgradeTreeSecurity {
            $events.Add("secure:$Path")
        }
        Mock Assert-PowerShellUpgradeTreeSecurity {
            $events.Add("assert:$Path")
        }
        Mock Invoke-WebRequest {
            $events.Add('download')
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
        }
        Mock Assert-PowerShellExtractionInventory {
            $events.Add('inventory')
            [pscustomobject]@{
                Success = $true
                ArchivePath = $ArchivePath
                ExtractPath = $ExtractPath
                FileCount = 2
            }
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
        Mock Set-Content {
            $capture.Manifest = @($Value) -join [Environment]::NewLine
        } -ParameterFilter { $LiteralPath -eq $manifestPath }
        Mock Assert-PowerShellStageManifest {
            $events.Add('manifest')
            [pscustomobject]@{
                Success = $true
                StagePath = $Path
                StagedRoot = $stagedRoot
            }
        }
        Mock Get-Date { $fixedCreated }

        . $StageScript -Apply

        $events.IndexOf("secure-parent:$upgradeRoot") |
            Should -BeGreaterOrEqual 0
        $events.IndexOf("secure-parent:$upgradeRoot") |
            Should -BeLessThan $events.IndexOf("create:$workRoot")
        $events.IndexOf('download') |
            Should -BeLessThan $events.IndexOf('hash')
        $events.IndexOf('hash') |
            Should -BeLessThan $events.IndexOf('extract')
        $events.IndexOf('extract') |
            Should -BeLessThan $events.IndexOf('inventory')
        $events.IndexOf('inventory') |
            Should -BeLessThan $events.IndexOf('validate')
        $events.IndexOf("secure:$extractPath") |
            Should -BeLessThan $events.IndexOf('validate')
        $events.IndexOf("assert:$extractPath") |
            Should -BeLessThan $events.IndexOf('validate')
        $events.IndexOf('validate') |
            Should -BeLessThan $events.IndexOf('move')
        $events.IndexOf("secure:$stagedRoot") |
            Should -BeGreaterThan $events.IndexOf('move')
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
        Should -Invoke Assert-PowerShellExtractionInventory -Times 1 -Exactly `
            -ParameterFilter {
                $ArchivePath -eq $archivePath -and
                $ExtractPath -eq $extractPath
            }
        Should -Invoke Assert-StagedPowerShell -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $pwshPath }
        Should -Invoke Set-PowerShellUpgradeTreeSecurity -Times 2 -Exactly `
            -ParameterFilter { $Path -eq $workRoot }
        Should -Invoke Set-PowerShellUpgradeTreeSecurity -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $extractPath }
        Should -Invoke Set-PowerShellUpgradeTreeSecurity -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $stagedRoot }
        Should -Invoke Set-PowerShellUpgradeDirectoryAcl -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $upgradeRoot }
        Should -Invoke Assert-PowerShellUpgradeTreeSecurity -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $extractPath }
        Should -Invoke Assert-PowerShellUpgradeTreeSecurity -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $stagedRoot }
        Should -Invoke Assert-PowerShellStageManifest -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $manifestPath }
        $manifest = $capture.Manifest | ConvertFrom-Json
        ($manifest.PSObject.Properties.Name | Sort-Object) -join ',' |
            Should -Be 'ArchivePath,Created,Sha256,SourceUrl,StagedRoot,Version'
        $manifest.Version | Should -BeExactly '7.7.1'
        $manifest.SourceUrl | Should -BeExactly $downloadUrl
        $manifest.Sha256 | Should -BeExactly $expectedSha256
        $manifest.ArchivePath | Should -BeExactly $archivePath
        $manifest.StagedRoot | Should -BeExactly $stagedRoot
        $capture.Manifest |
            Should -Match (
                '"Created"\s*:\s*"' +
                [regex]::Escape($fixedCreated.ToString('o')) +
                '"'
            )
    }

    It 'requires fresh extraction cleanup and exact ZIP inventory validation' {
        $script = Get-Content -LiteralPath $StageScript -Raw

        $script | Should -Match (
            'Remove-Item\s+\$ExtractPath\s+-Recurse\s+-Force\s+' +
            '-ErrorAction\s+Stop'
        )
        $script | Should -Match 'Assert-PowerShellExtractionInventory'
        $inventoryPosition = $script.IndexOf(
            'Assert-PowerShellExtractionInventory'
        )
        $validatePosition = $script.IndexOf(
            'Assert-StagedPowerShell',
            $inventoryPosition
        )
        $inventoryPosition | Should -BeGreaterOrEqual 0
        $validatePosition | Should -BeGreaterThan $inventoryPosition
    }

    It 'does not create WorkRoot when the upgrade parent is insecure' {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        $workRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1'
        Mock New-Item {}
        Mock Set-PowerShellUpgradeDirectoryAcl {
            throw 'simulated insecure PowerShell-Upgrade parent'
        }
        Mock Set-PowerShellUpgradeTreeSecurity {}
        Mock Invoke-WebRequest {
            throw 'download should not run before securing the parent'
        }

        {
            . $StageScript -Apply
        } | Should -Throw -ExpectedMessage (
            '*simulated insecure PowerShell-Upgrade parent*'
        )
        Should -Invoke New-Item -Times 0 -Exactly `
            -ParameterFilter { $Path -eq $workRoot }
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly
    }

    It 'is dry-run by default and does not download without -Apply' {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        Mock New-Item {}
        Mock Set-PowerShellUpgradeTreeSecurity {}
        Mock Set-PowerShellUpgradeDirectoryAcl {}
        Mock Invoke-WebRequest {}

        $out = . $StageScript

        ($out | Out-String) | Should -Match 'DRY-RUN'
        ($out | Out-String) |
            Should -Match 'C:\\Program Files\\PowerShell\\7\.7\.1-staged'
        Should -Invoke New-Item -Times 0 -Exactly
        Should -Invoke Set-PowerShellUpgradeTreeSecurity -Times 0 -Exactly
        Should -Invoke Set-PowerShellUpgradeDirectoryAcl -Times 0 -Exactly
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly
    }
}
Describe 'PowerShell 7.7.1 startup registration' {
    BeforeAll {
        $RepoRoot = Split-Path -Parent $PSScriptRoot
        $RegisterScript = Join-Path $RepoRoot 'tools\powershell-771\register-powershell-771.ps1'

        function Get-TestCanonicalScriptHash {
            param([Parameter(Mandatory)][string]$Path)

            $bytes = [IO.File]::ReadAllBytes($Path)
            $canonical = [Collections.Generic.List[byte]]::new($bytes.Length)
            for ($index = 0; $index -lt $bytes.Length; $index++) {
                if ($bytes[$index] -eq 13 -and
                    $index + 1 -lt $bytes.Length -and
                    $bytes[$index + 1] -eq 10) {
                    continue
                }
                $canonical.Add($bytes[$index])
            }
            $sha256 = [Security.Cryptography.SHA256]::Create()
            try {
                return [Convert]::ToHexString(
                    $sha256.ComputeHash($canonical.ToArray())
                )
            } finally {
                $sha256.Dispose()
            }
        }
    }

    It 'uses Windows PowerShell 5.1 for the startup action' {
        $text = Get-Content $RegisterScript -Raw

        $text | Should -Match 'System32\\WindowsPowerShell\\v1\.0\\powershell\.exe'
        $text | Should -Match 'AtStartup'
        $text | Should -Match 'SYSTEM'
    }

    It 'does not allow a missed startup task to run later' {
        $text = Get-Content $RegisterScript -Raw

        $text | Should -Not -Match 'StartWhenAvailable'
    }

    It 'pins and verifies both startup script sources and destinations' {
        $text = Get-Content $RegisterScript -Raw

        $text | Should -Match 'ExpectedCommonScriptSha256'
        $text | Should -Match 'ExpectedApplyScriptSha256'
        $text | Should -Match 'Assert-PowerShellScriptIntegrity'
        ([regex]::Matches(
            $text,
            'Assert-PowerShellScriptIntegrity'
        )).Count | Should -BeGreaterOrEqual 4
    }

    It 'pins hashes that exactly match the scripts copied to SYSTEM' {
        $text = Get-Content $RegisterScript -Raw
        $commonHash = Get-TestCanonicalScriptHash -Path (
            Join-Path $RepoRoot 'tools\powershell-771\common.ps1'
        )
        $applyHash = Get-TestCanonicalScriptHash -Path (
            Join-Path $RepoRoot 'tools\powershell-771\apply-powershell-771.ps1'
        )

        $text | Should -Match ([regex]::Escape($commonHash))
        $text | Should -Match ([regex]::Escape($applyHash))
    }

    It 'is dry-run by default and creates no task tools directory' {
        Mock New-Item {}
        Mock Copy-Item {}
        Mock Register-ScheduledTask {}

        $out = . $RegisterScript

        ($out | Out-String) | Should -Match 'DRY-RUN'
        ($out | Out-String) |
            Should -Match 'C:\\ProgramData\\PowerShell-Upgrade\\7\.7\.1\\tools'
        Should -Invoke New-Item -Times 0 -Exactly
        Should -Invoke Copy-Item -Times 0 -Exactly
        Should -Invoke Register-ScheduledTask -Times 0 -Exactly
    }

    It 'rejects an arbitrary task root before elevated work' {
        $taskRoot = Join-Path $TestDrive 'attacker-selected-tools'
        Mock New-Item {}
        Mock Register-ScheduledTask {}

        {
            . $RegisterScript -TaskRoot $taskRoot -Apply
        } | Should -Throw -ExpectedMessage '*TaskRoot*'
        Should -Invoke New-Item -Times 0 -Exactly
        Should -Invoke Register-ScheduledTask -Times 0 -Exactly
    }

    It 'copies the apply tools and registers one SYSTEM startup task with -Apply' {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        $upgradeRoot = 'C:\ProgramData\PowerShell-Upgrade'
        $taskRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1\tools'
        $taskName = 'PowerShell 7.7.1 System Upgrade'
        $expectedApply = Join-Path $taskRoot 'apply-powershell-771.ps1'
        $commonSource = Join-Path $repoRoot `
            'tools\powershell-771\common.ps1'
        $applySource = Join-Path $repoRoot `
            'tools\powershell-771\apply-powershell-771.ps1'
        $capture = @{
            Registration = $null
            SecuredPaths = [Collections.Generic.List[string]]::new()
            TreePaths = [Collections.Generic.List[string]]::new()
        }
        $expectedApplyPattern = [regex]::Escape($expectedApply)
        Mock Test-PowerShellAdministrator { $true }
        Mock Test-Path {
            $LiteralPath -in @($commonSource, $applySource)
        }
        Mock Assert-PowerShellScriptIntegrity {
            [pscustomobject]@{
                Success = $true
                Path = $Path
                Sha256 = $ExpectedSha256
                Name = $Name
            }
        }
        Mock New-Item {}
        Mock Remove-Item {}
        Mock Copy-Item {}
        Mock Set-PowerShellUpgradeDirectoryAcl {
            $capture.SecuredPaths.Add($Path)
        }
        Mock Set-PowerShellUpgradeTreeSecurity {
            $capture.TreePaths.Add($Path)
        }
        Mock Assert-PowerShellUpgradeTreeSecurity {}
        Mock Register-ScheduledTask {
            $capture.Registration = [pscustomobject]@{
                TaskName = $TaskName
                Action = $Action
                Trigger = $Trigger
                Principal = $Principal
                Settings = $Settings
            }
        }

        . $RegisterScript -Apply

        $capture.SecuredPaths |
            Should -Be @(
                $upgradeRoot,
                (Join-Path $upgradeRoot '7.7.1'),
                $taskRoot
            )
        $capture.TreePaths | Should -Be @($taskRoot)
        Should -Invoke Copy-Item -Times 2 -Exactly
        Should -Invoke Copy-Item -Times 1 -Exactly -ParameterFilter {
            $Destination -eq (Join-Path $taskRoot 'common.ps1')
        }
        Should -Invoke Copy-Item -Times 1 -Exactly -ParameterFilter {
            $Destination -eq (Join-Path $taskRoot 'apply-powershell-771.ps1')
        }
        Should -Invoke Assert-PowerShellScriptIntegrity -Times 4 -Exactly
        Should -Invoke Set-PowerShellUpgradeTreeSecurity -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $taskRoot }
        Should -Invoke Assert-PowerShellUpgradeTreeSecurity -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $taskRoot }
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

    BeforeEach {
        . $CommonScript
        $workRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1'
        $activeRoot = 'C:\Program Files\PowerShell\7'
        $stagedRoot = 'C:\Program Files\PowerShell\7.7.1-staged'
        $taskName = 'PowerShell 7.7.1 System Upgrade'
        $stagePath = Join-Path $workRoot 'stage.json'
        $capture = @{
            Result = $null
            PendingResult = $null
            Journal = [Collections.Generic.List[string]]::new()
            VerifiedPaths = [Collections.Generic.List[string]]::new()
            Events = [Collections.Generic.List[string]]::new()
        }
        $resultPath = Join-Path $workRoot 'result.json'
        Mock Get-Item {
            [pscustomobject]@{
                FullName = $workRoot
                Attributes = [IO.FileAttributes]::Directory
            }
        } -ParameterFilter { $LiteralPath -eq $workRoot }
        Mock Assert-PowerShellUpgradeTreeSecurity {
            [pscustomobject]@{
                Success = $true
                Path = $Path
            }
        }
        Mock Assert-PowerShellStageManifest {
            [pscustomobject]@{
                Success = $true
                StagePath = $Path
                WorkRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1'
                StagedRoot = 'C:\Program Files\PowerShell\7.7.1-staged'
                Version = '7.7.1'
            }
        }
        Mock Assert-PowerShellExecutable {
            $capture.VerifiedPaths.Add("$Path=$ExpectedVersion")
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
        Mock Add-Content {
            $capture.Journal.Add([string]$Value)
        }
        Mock Set-Content {
            $json = @($Value) -join [Environment]::NewLine
            if ($LiteralPath -eq $resultPath) {
                $capture.Result = $json
                $capture.Events.Add('result-write')
            } else {
                $capture.PendingResult = $json
            }
        } -ParameterFilter {
            $LiteralPath -eq $resultPath -or
            $LiteralPath -like "$resultPath.tmp-*"
        }
        Mock Move-Item {
            $capture.Result = $capture.PendingResult
            $capture.Events.Add('result-write')
        } -ParameterFilter { $Destination -eq $resultPath }
        Mock Disable-ScheduledTask {
            $capture.Events.Add('disable')
        }
        Mock Unregister-ScheduledTask {
            $capture.Events.Add('unregister')
        }
    }

    It 'verifies 7.7.1 and unregisters its task' {
        $text = Get-Content $ApplyScript -Raw

        $text | Should -Match 'Assert-PowerShellStageManifest'
        $text | Should -Match 'Invoke-PowerShellSwap'
        $text | Should -Match "'7.7.1'"
        $text | Should -Match 'Unregister-ScheduledTask'
    }

    It 'rejects an arbitrary apply work root before task or swap work' {
        $alternateWorkRoot = Join-Path $TestDrive 'attacker-work'

        {
            . $ApplyScript -WorkRoot $alternateWorkRoot
        } | Should -Throw -ExpectedMessage '*WorkRoot*'
        Should -Invoke Disable-ScheduledTask -Times 0 -Exactly
        Should -Invoke Invoke-PowerShellSwap -Times 0 -Exactly
    }

    It 'rejects an arbitrary active root before task or swap work' {
        $alternateActiveRoot = Join-Path $TestDrive 'attacker-active'

        {
            . $ApplyScript -ActiveRoot $alternateActiveRoot
        } | Should -Throw -ExpectedMessage '*ActiveRoot*'
        Should -Invoke Disable-ScheduledTask -Times 0 -Exactly
        Should -Invoke Invoke-PowerShellSwap -Times 0 -Exactly
    }

    It 'rejects an arbitrary task name before cleanup work' {
        {
            . $ApplyScript -TaskName 'Attacker Selected Task'
        } | Should -Throw -ExpectedMessage '*TaskName*'
        Should -Invoke Disable-ScheduledTask -Times 0 -Exactly
        Should -Invoke Unregister-ScheduledTask -Times 0 -Exactly
        Should -Invoke Invoke-PowerShellSwap -Times 0 -Exactly
    }

    It 'validates the stage manifest before executing staged PowerShell' {
        $text = Get-Content $ApplyScript -Raw
        $manifestPosition = $text.IndexOf('Assert-PowerShellStageManifest')
        $stagedVerifyPosition = $text.IndexOf(
            'Assert-PowerShellExecutable',
            $manifestPosition
        )

        $manifestPosition | Should -BeGreaterOrEqual 0
        $stagedVerifyPosition | Should -BeGreaterThan $manifestPosition
    }

    It 'does not execute staged PowerShell when manifest validation fails' {
        Mock Assert-PowerShellStageManifest {
            throw 'tampered stage manifest SHA256'
        }

        {
            . $ApplyScript
        } | Should -Throw -ExpectedMessage '*tampered stage manifest*'

        Should -Invoke Assert-PowerShellExecutable -Times 0 -Exactly
        Should -Invoke Invoke-PowerShellSwap -Times 0 -Exactly
        Should -Invoke Disable-ScheduledTask -Times 1 -Exactly `
            -ParameterFilter { $TaskName -eq $taskName }
        $result = $capture.Result | ConvertFrom-Json
        $result.Success | Should -BeFalse
        $result.Error | Should -Match 'tampered stage manifest'
    }

    It 'journals a successful swap and unregisters the one-time task' {
        $fixedNow = [datetime]'2026-12-24T12:34:56.789'
        $expectedBackup = Join-Path (Split-Path -Parent $activeRoot) `
            '7.6.11-backup-20261224-123456789'
        Mock Get-Date { $fixedNow }

        . $ApplyScript

        Should -Invoke Assert-PowerShellStageManifest -Times 1 -Exactly `
            -ParameterFilter { $Path -eq $stagePath }
        Should -Invoke Invoke-PowerShellSwap -Times 1 -Exactly `
            -ParameterFilter {
                $ActiveRoot -eq $activeRoot -and
                $StagedRoot -eq $stagedRoot -and
                $BackupRoot -eq $expectedBackup -and
                $Verify -is [scriptblock]
            }
        $capture.VerifiedPaths |
            Should -Contain "$(Join-Path $stagedRoot 'pwsh.exe')=7.7.1"
        $capture.VerifiedPaths |
            Should -Contain "$(Join-Path $activeRoot 'pwsh.exe')=7.6.11"
        Should -Invoke Unregister-ScheduledTask -Times 1 -Exactly `
            -ParameterFilter { $TaskName -eq $taskName }
        Should -Invoke Disable-ScheduledTask -Times 0 -Exactly
        $result = $capture.Result | ConvertFrom-Json
        $result.Success | Should -BeTrue
        $result.Version | Should -Be '7.7.1'
        $result.BackupRoot | Should -Be $expectedBackup
        ($capture.Journal -join [Environment]::NewLine) |
            Should -Match 'success'
    }

    It 'writes result before unregistering after a successful swap' {
        . $ApplyScript

        $capture.Events.IndexOf('result-write') | Should -BeGreaterOrEqual 0
        $capture.Events.IndexOf('result-write') |
            Should -BeLessThan $capture.Events.IndexOf('unregister')
    }

    It 'skips unregister and disables the task when initial result write fails' {
        $script:resultWriteAttempts = 0
        Mock Set-Content {
            $script:resultWriteAttempts++
            if ($script:resultWriteAttempts -eq 1) {
                throw 'simulated locked result'
            }
            $json = @($Value) -join [Environment]::NewLine
            if ($LiteralPath -eq $resultPath) {
                $capture.Result = $json
                $capture.Events.Add('result-write')
            } else {
                $capture.PendingResult = $json
            }
        } -ParameterFilter {
            $LiteralPath -eq $resultPath -or
            $LiteralPath -like "$resultPath.tmp-*"
        }

        {
            . $ApplyScript
        } | Should -Throw -ExpectedMessage '*initial result write failed*'

        Should -Invoke Unregister-ScheduledTask -Times 0 -Exactly
        Should -Invoke Disable-ScheduledTask -Times 1 -Exactly `
            -ParameterFilter { $TaskName -eq $taskName }
        $result = $capture.Result | ConvertFrom-Json
        $result.Success | Should -BeFalse
        $result.SwapSucceeded | Should -BeTrue
        $result.Error | Should -Match 'initial result write failed'
    }

    It 'preserves the initial result when the final result update fails' {
        $script:resultMoveAttempts = 0
        Mock Move-Item {
            $script:resultMoveAttempts++
            if ($script:resultMoveAttempts -eq 2) {
                throw 'simulated final result replacement failure'
            }
            $capture.Result = $capture.PendingResult
            $capture.Events.Add('result-write')
        } -ParameterFilter { $Destination -eq $resultPath }

        {
            . $ApplyScript
        } | Should -Throw -ExpectedMessage '*final result write failed*'

        $script:resultMoveAttempts | Should -Be 2
        $result = $capture.Result | ConvertFrom-Json
        $result.Success | Should -BeFalse
        $result.SwapSucceeded | Should -BeTrue
        $result.TaskAction | Should -Not -Be 'Unregistered'
        $result.Error | Should -BeNullOrEmpty
        Should -Invoke Unregister-ScheduledTask -Times 1 -Exactly
    }

    It 'disables the task and preserves the backup journal on failure' {
        $fixedNow = [datetime]'2026-12-24T13:45:12.345'
        $expectedBackup = Join-Path (Split-Path -Parent $activeRoot) `
            '7.6.11-backup-20261224-134512345'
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

        {
            . $ApplyScript
        } | Should -Throw -ExpectedMessage '*verification failed*'

        Should -Invoke Disable-ScheduledTask -Times 1 -Exactly `
            -ParameterFilter { $TaskName -eq $taskName }
        Should -Invoke Unregister-ScheduledTask -Times 0 -Exactly
        $result = $capture.Result | ConvertFrom-Json
        $result.Success | Should -BeFalse
        $result.Error | Should -Match 'verification failed'
        $result.BackupRoot | Should -Be $expectedBackup
        $journal = $capture.Journal -join [Environment]::NewLine
        $journal | Should -Match 'failed'
        $journal | Should -Match 'rollback could not move the backup'
    }

    It 'disables the task safely when unregister fails after a successful swap' {
        Mock Unregister-ScheduledTask { throw 'simulated unregister failure' }

        { . $ApplyScript } | Should -Not -Throw

        Should -Invoke Disable-ScheduledTask -Times 1 -Exactly `
            -ParameterFilter { $TaskName -eq $taskName }
        $result = $capture.Result | ConvertFrom-Json
        $result.Success | Should -BeTrue
        $result.SwapSucceeded | Should -BeTrue
        $result.TaskAction | Should -Be 'Disabled after unregister failure'
        $result.Warning | Should -Match 'unregister failed'
    }

    It 'still disables the task and writes a result when journaling fails' {
        Mock Add-Content { throw 'simulated locked journal' }
        Mock Assert-PowerShellStageManifest {
            throw 'PowerShell stage manifest not found'
        }

        {
            . $ApplyScript
        } | Should -Throw -ExpectedMessage '*stage manifest not found*'

        Should -Invoke Disable-ScheduledTask -Times 1 -Exactly `
            -ParameterFilter { $TaskName -eq $taskName }
        $result = $capture.Result | ConvertFrom-Json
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

    It 'rejects a backup outside the PowerShell installation root' {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        $backupRoot =
            'C:\ProgramData\PowerShell-Upgrade\7.6.11-backup-20261224-140000000'
        Mock Assert-PowerShellExecutable {}
        Mock Move-Item {}
        Mock Copy-Item {}

        {
            & $RollbackScript -BackupRoot $backupRoot 2>&1
        } | Should -Throw -ExpectedMessage (
            '*BackupRoot*direct child*C:\Program Files\PowerShell*'
        )
        Should -Invoke Assert-PowerShellExecutable -Times 0 -Exactly
        Should -Invoke Move-Item -Times 0 -Exactly
        Should -Invoke Copy-Item -Times 0 -Exactly
    }

    It 'restores a verified 7.6.11 copy while retaining both directories' {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        $root = Join-Path $TestDrive 'rollback-copy\PowerShell'
        $activeRoot = Join-Path $root '7'
        $backupRoot = Join-Path $root `
            '7.6.11-backup-20261224-140000000'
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
        Mock Assert-PowerShellUpgradePath {}
        Mock Assert-PowerShellExecutable {
            [pscustomobject]@{
                Success = $true
                Path = $Path
                Version = $ExpectedVersion
            }
        }

        $out = & $RollbackScript -BackupRoot $backupRoot `
            -ActiveRoot $activeRoot 2>&1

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

    It 'refuses rollback from an active 7.x process tree' {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $repoRoot 'tools\powershell-771\common.ps1')
        $root = Join-Path $TestDrive 'rollback-process-lock\PowerShell'
        $activeRoot = Join-Path $root '7'
        $backupRoot = Join-Path $root `
            '7.6.11-backup-20261224-140000000'
        New-Item $activeRoot,$backupRoot -ItemType Directory -Force |
            Out-Null
        Set-Content (Join-Path $backupRoot 'pwsh.exe') 'backup'
        Mock Get-CimInstance {
            [pscustomobject]@{
                ProcessId = 7717
                ExecutablePath = Join-Path $activeRoot 'pwsh.exe'
            }
        }
        Mock Assert-PowerShellUpgradePath {}
        Mock Assert-PowerShellBackupRoot {}
        Mock Assert-PowerShellExecutable {
            [pscustomobject]@{
                Success = $true
                Path = $Path
                Version = $ExpectedVersion
            }
        }
        Mock Move-Item {}
        Mock Copy-Item {}

        {
            & $RollbackScript -BackupRoot $backupRoot `
                -ActiveRoot $activeRoot 2>&1
        } | Should -Throw -ExpectedMessage '*active root*PID 7717*'
        Should -Invoke Move-Item -Times 0 -Exactly
        Should -Invoke Copy-Item -Times 0 -Exactly
    }
}
