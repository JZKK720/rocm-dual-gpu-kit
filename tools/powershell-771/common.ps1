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

    $movedOld = $false
    $movedNew = $false
    try {
        if (Test-Path -LiteralPath $ActiveRoot) {
            Move-Item -LiteralPath $ActiveRoot -Destination $BackupRoot -ErrorAction Stop
            $movedOld = $true
        }
        Move-Item -LiteralPath $StagedRoot -Destination $ActiveRoot -ErrorAction Stop
        $movedNew = $true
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
            $backupExists = Test-Path -LiteralPath $BackupRoot -PathType Container
            if ($backupExists) {
                $restoreResult = Restore-PowerShellSwap `
                    -ActiveRoot $ActiveRoot -BackupRoot $BackupRoot
                if (-not $restoreResult.Success) {
                    throw 'PowerShell swap rollback reported failure'
                }
            } elseif ($movedOld) {
                throw "PowerShell backup is missing after failed swap: $BackupRoot"
            } elseif ($movedNew -and (Test-Path -LiteralPath $ActiveRoot)) {
                Remove-Item -LiteralPath $ActiveRoot -Recurse -Force -ErrorAction Stop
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
