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
}

function Assert-MicrosoftSignature {
    param([Parameter(Mandatory)][string]$Path)
    $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    if ($signature.Status -ne 'Valid' -or
        $signature.SignerCertificate.Subject -notmatch 'Microsoft Corporation') {
        throw "Authenticode validation failed for ${Path}: $($signature.Status)"
    }
}

function Restore-PowerShellSwap {
    param(
        [Parameter(Mandatory)][string]$ActiveRoot,
        [Parameter(Mandatory)][string]$BackupRoot
    )
    if (Test-Path $ActiveRoot) {
        Remove-Item -LiteralPath $ActiveRoot -Recurse -Force
    }
    Move-Item -LiteralPath $BackupRoot -Destination $ActiveRoot
}

function Invoke-PowerShellSwap {
    param(
        [Parameter(Mandatory)][string]$ActiveRoot,
        [Parameter(Mandatory)][string]$StagedRoot,
        [Parameter(Mandatory)][string]$BackupRoot,
        [Parameter(Mandatory)][scriptblock]$Verify
    )

    if (Test-Path $BackupRoot) {
        throw "Backup already exists: $BackupRoot"
    }
    if (-not (Test-Path $StagedRoot -PathType Container)) {
        throw "Staged PowerShell directory not found: $StagedRoot"
    }

    $movedOld = $false
    $movedNew = $false
    try {
        if (Test-Path $ActiveRoot) {
            Move-Item -LiteralPath $ActiveRoot -Destination $BackupRoot
            $movedOld = $true
        }
        Move-Item -LiteralPath $StagedRoot -Destination $ActiveRoot
        $movedNew = $true
        $verified = [bool](& $Verify $ActiveRoot)
        if (-not $verified) {
            throw "PowerShell verification failed after swap"
        }
        return [pscustomobject]@{ Success = $true; ActiveRoot = $ActiveRoot; BackupRoot = $BackupRoot }
    } catch {
        if ($movedNew -and (Test-Path $ActiveRoot)) {
            Remove-Item -LiteralPath $ActiveRoot -Recurse -Force
        }
        if ($movedOld -and (Test-Path $BackupRoot)) {
            Restore-PowerShellSwap -ActiveRoot $ActiveRoot -BackupRoot $BackupRoot
        }
        return [pscustomobject]@{ Success = $false; Error = $_.Exception.Message; BackupRoot = $BackupRoot }
    }
}
