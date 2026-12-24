[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$BackupRoot,
    [string]$ActiveRoot = 'C:\Program Files\PowerShell\7'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$ExpectedActiveRoot = 'C:\Program Files\PowerShell\7'
Assert-PowerShellUpgradePath -Path $ActiveRoot `
    -ExpectedPath $ExpectedActiveRoot -Name 'ActiveRoot' | Out-Null
Assert-PowerShellBackupRoot -Path $BackupRoot | Out-Null
Assert-PowerShellRootIdle -ActiveRoot $ActiveRoot | Out-Null

if (-not (Test-Path -LiteralPath $BackupRoot -PathType Container)) {
    throw "PowerShell backup directory not found: $BackupRoot"
}

$backupPwsh = Join-Path $BackupRoot 'pwsh.exe'
if (-not (Test-Path -LiteralPath $backupPwsh -PathType Leaf)) {
    throw "PowerShell backup executable not found: $backupPwsh"
}
$backupPowerShell = Assert-PowerShellExecutable -Path $backupPwsh `
    -ExpectedVersion '7.6.11'

$activeParent = Split-Path -Parent $ActiveRoot
$replacementRoot = Join-Path $activeParent (
    '7.7.1-before-rollback-{0}' -f (Get-Date).ToString('yyyyMMdd-HHmmssfff')
)
if (Test-Path -LiteralPath $replacementRoot) {
    throw "Rollback replacement directory already exists: $replacementRoot"
}

$activeMoved = $false
try {
    if (Test-Path -LiteralPath $ActiveRoot) {
        Move-Item -LiteralPath $ActiveRoot -Destination $replacementRoot `
            -ErrorAction Stop
        $activeMoved = $true
    }

    Copy-Item -LiteralPath $BackupRoot -Destination $ActiveRoot -Recurse `
        -Force -ErrorAction Stop
    $restoredPwsh = Join-Path $ActiveRoot 'pwsh.exe'
    $restoredPowerShell = Assert-PowerShellExecutable -Path $restoredPwsh `
        -ExpectedVersion $backupPowerShell.Version
} catch {
    $restoreError = $_.Exception.Message
    try {
        if (Test-Path -LiteralPath $ActiveRoot) {
            Remove-Item -LiteralPath $ActiveRoot -Recurse -Force `
                -ErrorAction Stop
        }
        if ($activeMoved -and (Test-Path -LiteralPath $replacementRoot)) {
            Move-Item -LiteralPath $replacementRoot -Destination $ActiveRoot `
                -ErrorAction Stop
        }
    } catch {
        throw "$restoreError; rollback recovery also failed: $($_.Exception.Message)"
    }
    throw $restoreError
}

"Restored PowerShell $($restoredPowerShell.Version) at $ActiveRoot"
"Backup retained at $BackupRoot"
if ($activeMoved) {
    "Replaced PowerShell retained at $replacementRoot"
}
