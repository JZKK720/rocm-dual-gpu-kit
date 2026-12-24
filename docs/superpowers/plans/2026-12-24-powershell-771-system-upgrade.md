# PowerShell 7.7.1 System Upgrade Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use subagent-driven-development
> (recommended) or executing-plans to implement this plan task-by-task. Steps
> use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Stage and safely activate the official PowerShell 7.7.1 x64 ZIP as the
machine-wide `C:\Program Files\PowerShell\7\pwsh.exe`, with automatic rollback,
without overwriting a directory currently locked by VS Code or Copilot.

**Architecture:** Keep the active PowerShell 7 directory untouched during
staging. A testable common PowerShell module performs hash/signature checks,
rollback, and directory swapping. A one-time SYSTEM startup task runs the swap
under Windows PowerShell 5.1, where the old PowerShell 7 executable is not in
use.

**Tech Stack:** PowerShell 5.1/7, Pester 5, Windows Task Scheduler, SHA-256,
Authenticode, official GitHub release ZIP.

## Global Constraints

- Target release is exactly `7.7.1`.
- Expected ZIP SHA256 is exactly
  `8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48`.
- The official 7.7.1 Windows distribution is ZIP/MSIX, not MSI.
- The machine-wide target remains `C:\Program Files\PowerShell\7`.
- Never move or replace the active PowerShell 7 directory while `pwsh.exe` is
  running.
- Keep a timestamped 7.6.11 backup until the user explicitly approves cleanup.
- Do not force a reboot.
- Windows PowerShell 5.1 remains installed.
- Do not install the per-user MSIX package during this task.
- Every executable/script moved into Program Files or startup must come from
  a verified source and must be Microsoft-signed where applicable.
- Commit messages end with
  `Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>`.

---

### Task 1: Testable staging, signature, and swap primitives

**Files:**
- Create: `tools/powershell-771/common.ps1`
- Create: `tests/PowerShell771Upgrade.tests.ps1`

**Interfaces:**
- Consumes: archive path, expected SHA256, active/staged/backup roots, and a
  verifier scriptblock.
- Produces: `Assert-PowerShellArchive`, `Invoke-PowerShellSwap`, and
  `Restore-PowerShellSwap`, each returning a structured result object.

- [ ] **Step 1: Write swap rollback tests**

Create `tests/PowerShell771Upgrade.tests.ps1`:

```powershell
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
```

- [ ] **Step 2: Verify swap tests fail**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\PowerShell771Upgrade.tests.ps1' -Output Detailed"
```

Expected: FAIL because `Invoke-PowerShellSwap` is not defined.

- [ ] **Step 3: Implement the common primitives**

Create `tools/powershell-771/common.ps1` with these functions:

```powershell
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
        throw "Authenticode validation failed for $Path: $($signature.Status)"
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
```

- [ ] **Step 4: Run focused tests and fix only task-local defects**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\PowerShell771Upgrade.tests.ps1' -Output Detailed"
```

Expected: 2/2 passing.

- [ ] **Step 5: Commit**

```powershell
git add -- tools/powershell-771/common.ps1 tests/PowerShell771Upgrade.tests.ps1
git commit -m "feat: add PowerShell upgrade primitives" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```

### Task 2: Verified PowerShell 7.7.1 staging

**Files:**
- Create: `tools/powershell-771/stage-powershell-771.ps1`
- Modify: `tests/PowerShell771Upgrade.tests.ps1`

**Interfaces:**
- Consumes: Task 1 archive/signature functions; official release URL and hash.
- Produces: a validated staged directory containing PowerShell 7.7.1 and a
  `stage.json` manifest.

- [ ] **Step 1: Add tests for stage-manifest and supported output**

Append:

```powershell
Describe 'PowerShell 7.7.1 stage manifest' {
    It 'pins the official x64 ZIP URL and SHA256' {
        $script = Get-Content (Join-Path $RepoRoot 'tools\powershell-771\stage-powershell-771.ps1') -Raw
        $script | Should -Match 'PowerShell-7\.7\.1-win-x64\.zip'
        $script | Should -Match '8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48'
        $script | Should -Match 'Assert-MicrosoftSignature'
    }

    It 'is dry-run by default and does not download without -Apply' {
        $out = pwsh -NoProfile -File (
            Join-Path $RepoRoot 'tools\powershell-771\stage-powershell-771.ps1'
        ) 2>&1
        $LASTEXITCODE | Should -Be 0
        ($out | Out-String) | Should -Match 'DRY-RUN'
    }
}
```

- [ ] **Step 2: Verify the tests fail**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\PowerShell771Upgrade.tests.ps1' -Output Detailed"
```

Expected: missing script and hash/signature assertions fail.

- [ ] **Step 3: Implement dry-run and apply staging**

Create `stage-powershell-771.ps1` with:

```powershell
[CmdletBinding()]
param(
    [string]$WorkRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1',
    [string]$StagedRoot = 'C:\Program Files\PowerShell\7.7.1-staged',
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$DownloadUrl = 'https://github.com/PowerShell/PowerShell/releases/download/v7.7.1/PowerShell-7.7.1-win-x64.zip'
$ExpectedSha256 = '8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48'
$ArchivePath = Join-Path $WorkRoot 'PowerShell-7.7.1-win-x64.zip'
$ExtractPath = Join-Path $WorkRoot 'extract'

"=== PowerShell 7.7.1 stage (dry-run: $(-not $Apply)) ==="
if (-not $Apply) {
    "DRY-RUN: would verify $DownloadUrl as SHA256 $ExpectedSha256 and stage to $StagedRoot."
    exit 0
}

New-Item $WorkRoot -ItemType Directory -Force | Out-Null
Invoke-WebRequest -Uri $DownloadUrl -OutFile $ArchivePath
Assert-PowerShellArchive -ArchivePath $ArchivePath -ExpectedSha256 $ExpectedSha256
Remove-Item $ExtractPath -Recurse -Force -ErrorAction SilentlyContinue
Expand-Archive -LiteralPath $ArchivePath -DestinationPath $ExtractPath
$pwsh = Join-Path $ExtractPath 'pwsh.exe'
Assert-MicrosoftSignature -Path $pwsh
$version = (& $pwsh -NoProfile -Command '$PSVersionTable.PSVersion.ToString()').Trim()
if ($version -ne '7.7.1') {
    throw "Unexpected staged PowerShell version: $version"
}
if (Test-Path $StagedRoot) {
    throw "Staged root already exists: $StagedRoot"
}
New-Item (Split-Path -Parent $StagedRoot) -ItemType Directory -Force | Out-Null
Move-Item -LiteralPath $ExtractPath -Destination $StagedRoot
@{
    Version = $version
    SourceUrl = $DownloadUrl
    Sha256 = $ExpectedSha256
    ArchivePath = $ArchivePath
    StagedRoot = $StagedRoot
    Created = (Get-Date).ToString('o')
} | ConvertTo-Json | Set-Content (Join-Path $WorkRoot 'stage.json') -Encoding utf8
"Staged PowerShell $version at $StagedRoot"
```

- [ ] **Step 4: Run focused tests**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\PowerShell771Upgrade.tests.ps1' -Output Detailed"
```

Expected: all dry-run/hash/swap tests pass without downloading.

- [ ] **Step 5: Commit**

```powershell
git add -- tools/powershell-771/stage-powershell-771.ps1 tests/PowerShell771Upgrade.tests.ps1
git commit -m "feat: stage verified PowerShell 7.7.1" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```

### Task 3: Startup swap, registration, and rollback

**Files:**
- Create: `tools/powershell-771/apply-powershell-771.ps1`
- Create: `tools/powershell-771/register-powershell-771.ps1`
- Create: `tools/powershell-771/rollback-powershell-771.ps1`
- Modify: `tests/PowerShell771Upgrade.tests.ps1`

**Interfaces:**
- Consumes: Task 1 common functions; Task 2 `stage.json`.
- Produces: one SYSTEM/AtStartup task in dry-run/apply mode, rollback helper, and
  a journaled swap result.

- [ ] **Step 1: Add registration and apply-task tests**

Append tests that assert:

```powershell
It 'uses Windows PowerShell 5.1 for the startup action' {
    $text = Get-Content (Join-Path $RepoRoot 'tools\powershell-771\register-powershell-771.ps1') -Raw
    $text | Should -Match 'System32\\WindowsPowerShell\\v1\.0\\powershell\.exe'
    $text | Should -Match 'AtStartup'
    $text | Should -Match 'SYSTEM'
}

It 'apply script verifies 7.7.1 and unregisters its task' {
    $text = Get-Content (Join-Path $RepoRoot 'tools\powershell-771\apply-powershell-771.ps1') -Raw
    $text | Should -Match 'Invoke-PowerShellSwap'
    $text | Should -Match "'7.7.1'"
    $text | Should -Match 'Unregister-ScheduledTask'
}
```

- [ ] **Step 2: Verify the tests fail**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\PowerShell771Upgrade.tests.ps1' -Output Detailed"
```

Expected: missing apply/register scripts.

- [ ] **Step 3: Implement apply script**

`apply-powershell-771.ps1` must:

1. dot-source `common.ps1`;
2. read `C:\ProgramData\PowerShell-Upgrade\7.7.1\stage.json`;
3. create a timestamped backup root;
4. invoke `Invoke-PowerShellSwap` with verifier:

```powershell
$verify = {
    param($root)
    $candidate = Join-Path $root 'pwsh.exe'
    Assert-MicrosoftSignature -Path $candidate
    (& $candidate -NoProfile -Command '$PSVersionTable.PSVersion.ToString()').Trim() -eq '7.7.1'
}
```

5. write `result.json` and a text journal;
6. if success, unregister `PowerShell 7.7.1 System Upgrade`;
7. if failure, leave the task disabled and retain the journal/backup for rollback.

- [ ] **Step 4: Implement dry-run/apply registration**

`register-powershell-771.ps1` defaults to dry-run. With `-Apply`, it copies
the apply/common scripts to a ProgramData-owned task directory, then registers:

```powershell
$taskName = 'PowerShell 7.7.1 System Upgrade'
$systemPwsh = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$taskRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1\tools'
New-Item $taskRoot -ItemType Directory -Force | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'common.ps1') $taskRoot -Force
Copy-Item (Join-Path $PSScriptRoot 'apply-powershell-771.ps1') $taskRoot -Force
$apply = Join-Path $taskRoot 'apply-powershell-771.ps1'
$action = New-ScheduledTaskAction -Execute $systemPwsh `
    -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$apply`""
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' `
    -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::FromMinutes(15))
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings -Force
```

- [ ] **Step 5: Implement rollback**

`rollback-powershell-771.ps1` accepts `-BackupRoot`, verifies
`<backup>\pwsh.exe` reports 7.6.11, swaps the active directory back, and prints
the restored version. It must never delete the backup automatically.

- [ ] **Step 6: Run tests and full suite**

Run:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests\PowerShell771Upgrade.tests.ps1' -Output Detailed"
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests' -Output Normal"
git --no-pager diff --check
```

Expected: all existing tests plus the new upgrade tests pass; diff check exits 0.

- [ ] **Step 7: Commit**

```powershell
git add -- tools/powershell-771 tests/PowerShell771Upgrade.tests.ps1
git commit -m "feat: add safe PowerShell 7.7.1 startup upgrade" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```

### Task 4: Stage the real release and register, but do not reboot

**Files:**
- Modify: no source files unless validation exposes a defect
- Produce: `C:\ProgramData\PowerShell-Upgrade\7.7.1\stage.json`
- Produce: scheduled task `PowerShell 7.7.1 System Upgrade`

- [ ] **Step 1: Stage and verify the real release**

Run from an elevated terminal:

```powershell
pwsh -NoProfile -File .\tools\powershell-771\stage-powershell-771.ps1 -Apply
```

Expected: SHA256 matches, Microsoft signatures valid, staged version is 7.7.1.

- [ ] **Step 2: Validate staged modules and kit tests under 7.7.1**

Run with the staged executable:

```powershell
& 'C:\Program Files\PowerShell\7.7.1-staged\pwsh.exe' `
    -NoProfile -Command '$PSVersionTable.PSVersion; (Get-Module Pester -ListAvailable).Version; (Get-Module PSScriptAnalyzer -ListAvailable).Version'

& 'C:\Program Files\PowerShell\7.7.1-staged\pwsh.exe' `
    -NoProfile -Command "Invoke-Pester -Path '$PWD\tests' -Output Normal"
```

Expected: 7.7.1, Pester 5.9.1, PSScriptAnalyzer 1.25.0, and the full suite pass.

- [ ] **Step 3: Register the startup task**

Run:

```powershell
pwsh -NoProfile -File .\tools\powershell-771\register-powershell-771.ps1 -Apply
```

Expected: task is enabled, AtStartup, SYSTEM/Highest, Windows PowerShell 5.1
action, and the active `C:\Program Files\PowerShell\7` remains 7.6.11.

- [ ] **Step 4: Verify the pending state**

Run:

```powershell
pwsh -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'
Get-ScheduledTask -TaskName 'PowerShell 7.7.1 System Upgrade'
Get-Content 'C:\ProgramData\PowerShell-Upgrade\7.7.1\stage.json'
```

Expected: current version still 7.6.11, task Ready/Enabled, stage manifest
records 7.7.1 and the verified hash. Do not reboot.

### Task 5: Post-restart verification and rollback acceptance

- [ ] **Step 1: After the next normal restart, verify PowerShell 7.7.1**

Run:

```powershell
pwsh -NoProfile -Command '$PSVersionTable | Format-List PSVersion,OS,Platform; $PSHOME'
Get-ScheduledTask -TaskName 'PowerShell 7.7.1 System Upgrade' -ErrorAction SilentlyContinue
Get-Content 'C:\ProgramData\PowerShell-Upgrade\7.7.1\result.json'
```

Expected: 7.7.1, `$PSHOME=C:\Program Files\PowerShell\7`, task removed or
disabled, result success.

- [ ] **Step 2: Verify system consumers and keep rollback**

Run the full Pester suite, HIP validation, Ollama endpoint check, and inspect
the one previously identified hard-coded task. Update
`Claw3D-GHCR-Status-Check` only if its script path still exists and its
arguments are byte-identical:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path '.\tests' -Output Normal"
pwsh -NoProfile -File .\validate.ps1
Invoke-RestMethod http://127.0.0.1:11434/api/version
```

Expected: all pass; 11434 version 0.40.25 and no loaded test model.

- [ ] **Step 3: Do not remove backup automatically**

Report the backup path and keep it until the user explicitly accepts cleanup.

