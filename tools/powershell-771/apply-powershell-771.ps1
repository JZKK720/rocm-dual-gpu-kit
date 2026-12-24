[CmdletBinding()]
param(
    [string]$WorkRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1',
    [string]$ActiveRoot = 'C:\Program Files\PowerShell\7',
    [string]$TaskName = 'PowerShell 7.7.1 System Upgrade'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$ExpectedWorkRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1'
$ExpectedActiveRoot = 'C:\Program Files\PowerShell\7'
$ExpectedTaskName = 'PowerShell 7.7.1 System Upgrade'
Assert-PowerShellUpgradePath -Path $WorkRoot `
    -ExpectedPath $ExpectedWorkRoot -Name 'WorkRoot' | Out-Null
Assert-PowerShellUpgradePath -Path $ActiveRoot `
    -ExpectedPath $ExpectedActiveRoot -Name 'ActiveRoot' | Out-Null
if ($TaskName -cne $ExpectedTaskName) {
    throw "TaskName must be exactly '$ExpectedTaskName'; received '$TaskName'."
}

$stagePath = Join-Path $WorkRoot 'stage.json'
$resultPath = Join-Path $WorkRoot 'result.json'
$journalPath = Join-Path $WorkRoot 'journal.log'
$startedAt = (Get-Date).ToString('o')
$completedAt = $null
$stagedRoot = $null
$backupRoot = $null
$swapResult = $null
$swapSucceeded = $false
$errorMessage = $null
$warningMessage = $null
$taskAction = 'Not attempted'
$journalErrors = [Collections.Generic.List[string]]::new()
$workRootTrusted = $false

function Write-UpgradeJournal {
    param([Parameter(Mandatory)][string]$Message)
    if (-not $workRootTrusted) {
        return
    }
    try {
        $timestamp = (Get-Date).ToString('o')
        Add-Content -LiteralPath $journalPath -Value "[$timestamp] $Message" `
            -Encoding utf8 -ErrorAction Stop
    } catch {
        $journalErrors.Add($_.Exception.Message)
    }
}

try {
    $workRootItem = Get-Item -LiteralPath $WorkRoot -Force -ErrorAction Stop
    if (-not ($workRootItem.Attributes -band [IO.FileAttributes]::Directory) -or
        ($workRootItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "PowerShell upgrade work root is not a regular directory: $WorkRoot"
    }
    Assert-PowerShellUpgradeTreeSecurity -Path $WorkRoot | Out-Null
    $workRootTrusted = $true
} catch {
    $errorMessage = "Could not validate PowerShell upgrade work root: " +
        $_.Exception.Message
}

Write-UpgradeJournal -Message "PowerShell 7.7.1 apply started."

if (-not $errorMessage) {
    try {
        $stage = Assert-PowerShellStageManifest -Path $stagePath
        $stagedRoot = [string]$stage.StagedRoot
        $stagedCandidate = Join-Path $stagedRoot 'pwsh.exe'
        Assert-PowerShellExecutable -Path $stagedCandidate `
            -ExpectedVersion '7.7.1' | Out-Null

        $activeCandidate = Join-Path $ActiveRoot 'pwsh.exe'
        Assert-PowerShellExecutable -Path $activeCandidate `
            -ExpectedVersion '7.6.11' | Out-Null
        $backupStamp = (Get-Date).ToString('yyyyMMdd-HHmmssfff')
        $backupRoot = Join-Path (Split-Path -Parent $ActiveRoot) `
            "7.6.11-backup-$backupStamp"
        Write-UpgradeJournal -Message "Stage: $stagedRoot"
        Write-UpgradeJournal -Message "Backup: $backupRoot"

        $verify = {
            param($root)
            $candidate = Join-Path $root 'pwsh.exe'
            Assert-PowerShellExecutable -Path $candidate `
                -ExpectedVersion '7.7.1' | Out-Null
            $true
        }

        $swapResult = Invoke-PowerShellSwap -ActiveRoot $ActiveRoot `
            -StagedRoot $stagedRoot -BackupRoot $backupRoot -Verify $verify
        if (-not $swapResult.Success) {
            throw "PowerShell swap failed: $($swapResult.Error)"
        }
        $swapSucceeded = $true
        Write-UpgradeJournal -Message (
            'PowerShell swap success; active version is 7.7.1.'
        )
    } catch {
        $errorMessage = $_.Exception.Message
        Write-UpgradeJournal -Message (
            "PowerShell 7.7.1 apply failed: $errorMessage"
        )
        if ($swapResult -and $swapResult.RollbackError) {
            Write-UpgradeJournal -Message (
                "Rollback failure: $($swapResult.RollbackError)"
            )
        }
    }
} else {
    Write-UpgradeJournal -Message "PowerShell 7.7.1 apply failed: $errorMessage"
}

if ($swapSucceeded) {
    try {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false `
            -ErrorAction Stop
        $taskAction = 'Unregistered'
        Write-UpgradeJournal -Message "Task unregistered: $TaskName"
    } catch {
        $cleanupError = $_.Exception.Message
        $warningMessage = "Task unregister failed: $cleanupError"
        Write-UpgradeJournal -Message $warningMessage
        try {
            Disable-ScheduledTask -TaskName $TaskName -ErrorAction Stop |
                Out-Null
            $taskAction = 'Disabled after unregister failure'
            Write-UpgradeJournal -Message "Task disabled: $TaskName"
        } catch {
            $disableError = $_.Exception.Message
            $errorMessage = "$warningMessage; task disable failed: $disableError"
            $taskAction = 'Cleanup failed'
            Write-UpgradeJournal -Message "Task disable failed: $disableError"
        }
    }
} else {
    try {
        Disable-ScheduledTask -TaskName $TaskName -ErrorAction Stop | Out-Null
        $taskAction = 'Disabled'
        Write-UpgradeJournal -Message "Task disabled after failure: $TaskName"
    } catch {
        $disableError = $_.Exception.Message
        $errorMessage = if ($errorMessage) {
            "$errorMessage; task disable failed: $disableError"
        } else {
            "Task disable failed: $disableError"
        }
        $taskAction = 'Disable failed'
        Write-UpgradeJournal -Message "Task disable failed: $disableError"
    }
}

$completedAt = (Get-Date).ToString('o')
$success = $swapSucceeded -and (
    $taskAction -in @('Unregistered', 'Disabled after unregister failure')
)
[ordered]@{
    Success = $success
    SwapSucceeded = $swapSucceeded
    Version = if ($swapSucceeded) { '7.7.1' } else { $null }
    Started = $startedAt
    Completed = $completedAt
    StagePath = $stagePath
    StagedRoot = $stagedRoot
    ActiveRoot = $ActiveRoot
    BackupRoot = $backupRoot
    RollbackSucceeded = if ($swapResult) {
        $swapResult.RollbackSucceeded
    } else {
        $null
    }
    RollbackError = if ($swapResult) {
        $swapResult.RollbackError
    } else {
        $null
    }
    Error = $errorMessage
    Warning = $warningMessage
    JournalError = if ($journalErrors.Count) {
        $journalErrors -join '; '
    } else {
        $null
    }
    TaskName = $TaskName
    TaskAction = $taskAction
    JournalPath = $journalPath
} | ConvertTo-Json -Depth 4 | ForEach-Object {
    if ($workRootTrusted) {
        $_ | Set-Content -LiteralPath $resultPath -Encoding utf8
    }
}

if ($success) {
    Write-UpgradeJournal -Message 'PowerShell 7.7.1 apply completed with success.'
    "PowerShell 7.7.1 is active at $ActiveRoot"
    exit 0
}

Write-UpgradeJournal -Message 'PowerShell 7.7.1 apply completed with failure.'
throw $errorMessage
