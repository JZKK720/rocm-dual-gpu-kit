function Assert-PowerShellArchive {
    param(
        [Parameter(Mandatory)][string]$ArchivePath,
        [Parameter(Mandatory)][string]$ExpectedSha256
    )
    if (-not (Test-Path -LiteralPath $ArchivePath -PathType Leaf)) {
        throw "PowerShell archive not found: $ArchivePath"
    }
    $actual = (Get-FileHash -LiteralPath $ArchivePath -Algorithm SHA256).Hash
    if ($actual -ne $ExpectedSha256) {
        throw "PowerShell archive SHA256 mismatch. Expected $ExpectedSha256, got $actual"
    }

    [pscustomobject]@{
        Success = $true
        ArchivePath = $ArchivePath
        ExpectedSha256 = $ExpectedSha256
        ActualSha256 = $actual
    }
}

function Assert-MicrosoftSignature {
    param([Parameter(Mandatory)][string]$Path)
    $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    $status = [string]$signature.Status
    $signerSubject = $signature.SignerCertificate.Subject
    if ($signature.Status -ne 'Valid' -or
        $signerSubject -notmatch 'Microsoft Corporation') {
        throw "Authenticode validation failed for ${Path}: $status"
    }

    [pscustomobject]@{
        Success = $true
        Path = $Path
        Status = $status
        SignerSubject = $signerSubject
    }
}

function Assert-PowerShellExecutable {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ExpectedVersion
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "PowerShell executable not found: $Path"
    }

    $signature = Assert-MicrosoftSignature -Path $Path
    $version = (
        & $Path -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' |
            Out-String
    ).Trim()
    if ($version -ne $ExpectedVersion) {
        throw (
            "Unexpected PowerShell version: $version; " +
            "expected $ExpectedVersion"
        )
    }

    [pscustomobject]@{
        Success = $true
        Path = $Path
        Version = $version
        SignatureStatus = $signature.Status
        SignerSubject = $signature.SignerSubject
    }
}

function Test-PowerShellAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    $principal.IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

function Set-PowerShellUpgradeDirectoryAcl {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "PowerShell upgrade directory not found: $Path"
    }
    $directory = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "PowerShell upgrade directory is a reparse point: $Path"
    }

    $systemSid = [Security.Principal.SecurityIdentifier]::new(
        'S-1-5-18'
    )
    $administratorsSid = [Security.Principal.SecurityIdentifier]::new(
        'S-1-5-32-544'
    )
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner($administratorsSid)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @($systemSid, $administratorsSid)) {
        $rule = [Security.AccessControl.FileSystemAccessRule]::new(
            $sid,
            [Security.AccessControl.FileSystemRights]::FullControl,
            (
                [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
                [Security.AccessControl.InheritanceFlags]::ObjectInherit
            ),
            [Security.AccessControl.PropagationFlags]::None,
            [Security.AccessControl.AccessControlType]::Allow
        )
        $acl.AddAccessRule($rule)
    }
    if ($PSCmdlet.ShouldProcess(
        $Path,
        'replace the directory ACL with SYSTEM and Administrators access'
    )) {
        Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    }
}

function Assert-StagedPowerShell {
    param([Parameter(Mandatory)][string]$Path)
    $signature = Assert-MicrosoftSignature -Path $Path
    $version = (
        & $Path -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' |
            Out-String
    ).Trim()
    if ($version -ne '7.7.1') {
        throw "Unexpected staged PowerShell version: $version"
    }

    [pscustomobject]@{
        Success = $true
        Path = $Path
        Version = $version
        SignatureStatus = $signature.Status
        SignerSubject = $signature.SignerSubject
    }
}

function Restore-PowerShellSwap {
    param(
        [Parameter(Mandatory)][string]$ActiveRoot,
        [Parameter(Mandatory)][string]$BackupRoot
    )
    if (-not (Test-Path -LiteralPath $BackupRoot -PathType Container)) {
        throw "PowerShell backup directory not found: $BackupRoot"
    }
    if (Test-Path -LiteralPath $ActiveRoot) {
        Remove-Item -LiteralPath $ActiveRoot -Recurse -Force -ErrorAction Stop
    }
    Move-Item -LiteralPath $BackupRoot -Destination $ActiveRoot -ErrorAction Stop

    [pscustomobject]@{
        Success = $true
        ActiveRoot = $ActiveRoot
        BackupRoot = $BackupRoot
    }
}

function Invoke-PowerShellSwap {
    param(
        [Parameter(Mandatory)][string]$ActiveRoot,
        [Parameter(Mandatory)][string]$StagedRoot,
        [Parameter(Mandatory)][string]$BackupRoot,
        [Parameter(Mandatory)][scriptblock]$Verify
    )

    if (Test-Path -LiteralPath $BackupRoot) {
        throw "Backup already exists: $BackupRoot"
    }
    if (-not (Test-Path -LiteralPath $StagedRoot -PathType Container)) {
        throw "Staged PowerShell directory not found: $StagedRoot"
    }

    $activeExistedBefore = Test-Path -LiteralPath $ActiveRoot -ErrorAction Stop
    try {
        if ($activeExistedBefore) {
            Move-Item -LiteralPath $ActiveRoot -Destination $BackupRoot -ErrorAction Stop
        }
        Move-Item -LiteralPath $StagedRoot -Destination $ActiveRoot -ErrorAction Stop
        $verified = [bool](& $Verify $ActiveRoot)
        if (-not $verified) {
            throw "PowerShell verification failed after swap"
        }
        return [pscustomobject]@{
            Success = $true
            Error = $null
            ActiveRoot = $ActiveRoot
            BackupRoot = $BackupRoot
            RollbackSucceeded = $null
            RollbackError = $null
        }
    } catch {
        $swapError = $_.Exception.Message
        $rollbackSucceeded = $false
        $rollbackError = $null

        try {
            $backupExists = Test-Path -LiteralPath $BackupRoot -ErrorAction Stop
            if ($backupExists) {
                $restoreResult = Restore-PowerShellSwap `
                    -ActiveRoot $ActiveRoot -BackupRoot $BackupRoot
                if (-not $restoreResult.Success) {
                    throw 'PowerShell swap rollback reported failure'
                }
            } else {
                $activeExistsNow = Test-Path -LiteralPath $ActiveRoot -ErrorAction Stop
                if (-not $activeExistedBefore -and $activeExistsNow) {
                    Remove-Item -LiteralPath $ActiveRoot -Recurse -Force `
                        -ErrorAction Stop
                } elseif ($activeExistedBefore -and -not $activeExistsNow) {
                    throw "PowerShell active directory and backup are missing: $ActiveRoot"
                }
            }
            $rollbackSucceeded = $true
        } catch {
            $rollbackError = $_.Exception.Message
        }

        [pscustomobject]@{
            Success = $false
            Error = $swapError
            ActiveRoot = $ActiveRoot
            BackupRoot = $BackupRoot
            RollbackSucceeded = $rollbackSucceeded
            RollbackError = $rollbackError
        }
    }
}
