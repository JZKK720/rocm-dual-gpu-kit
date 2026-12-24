# Final Review Fixes Re-review Report

## Scope

- Branch: `pwsh-771-ollama-bench`
- Diff base: `7cbc09f3ff3bd70458124e37aee6be0615730c7d`
- Active test host: PowerShell `7.6.11`
- No live PowerShell stage/register/apply/rollback operation, Ollama
  production mutation, or control launch was performed.

## Fixed high findings

### 1. Line-ending-independent SYSTEM script pins

- Added canonical SHA-256 hashing for PowerShell script integrity checks.
- Canonicalization removes only the carriage return in a CRLF byte pair.
  LF files and CRLF files therefore hash identically, while every other byte
  remains content-significant.
- Retained regular-file and reparse-point checks before hashing.
- Applied the same canonical integrity check to source and destination files.
- Updated both registered canonical pins:
  - `common.ps1`:
    `493C692EF246599EFB333CF58048D6D2451D8EA9F20090E285D69C6EC26A390A`
  - `apply-powershell-771.ps1`:
    `B7B8D65BA6677ACC384F1DBEB2F15E18D18B7FFD57701733D92732C607DE78D0`

### 2. Exact benchmark floor

- Removed decimal-typed benchmark parameter binding that converted a double
  `94.99999999999999` to decimal `95`.
- Numeric inputs now retain round-trip double precision before exact decimal
  comparison.
- `94.99999999999999` fails; the exact `95` against `100` passes.

### 3. Independently validated baseline comparison

- Strict contract validation now recalculates `Comparison` from `Hip71.Median`,
  `Hip72.Median`, and an exact `0.95` floor.
- Validation rejects a recalculated failure, forged `Pass=true`, and mismatched
  `Pass`, `Ratio`, `DeltaPercent`, or `MinimumRatio` metadata.

### 4. Exact release candidate version

- A release-gate candidate must be PowerShell exactly `7.7.1`.
- The strict baseline must remain PowerShell exactly `7.6.11`.
- Both the pre-control candidate path and the strict final result contract
  enforce the candidate version.

## RED evidence

Focused command:

```powershell
pwsh -NoLogo -NoProfile -Command '& {
  $r = Invoke-Pester -Path
    "C:\therock\rocm-dual-gpu-kit-pwsh771\tests\PowerShell771Upgrade.tests.ps1",
    "C:\therock\rocm-dual-gpu-kit-pwsh771\tests\HipOllamaBenchmark.tests.ps1"
    -Output Normal -PassThru
  "RED RESULT Passed=$($r.PassedCount) Failed=$($r.FailedCount)"
  if ($r.FailedCount -eq 0) { exit 2 }
}'
```

Result: `143 passed, 7 failed`. The seven failures were the intended missing
LF/CRLF equivalence, canonical pins, exact-threshold preservation, forged pass,
comparison metadata, candidate contract, and strict candidate-version
behaviors.

An additional strict-metadata edge check then produced `150 passed, 1 failed`
because Boolean `true` could still coerce to numeric ratio `1`; that failure was
fixed and retained as a regression test.

## GREEN and final verification

Focused command:

```powershell
pwsh -NoLogo -NoProfile -Command '& {
  $r = Invoke-Pester -Path
    "C:\therock\rocm-dual-gpu-kit-pwsh771\tests\PowerShell771Upgrade.tests.ps1",
    "C:\therock\rocm-dual-gpu-kit-pwsh771\tests\HipOllamaBenchmark.tests.ps1"
    -Output Normal -PassThru
  "FOCUSED RESULT Passed=$($r.PassedCount) Failed=$($r.FailedCount)"
  if ($r.FailedCount -gt 0) { exit 1 }
}'
```

Result: `151 passed, 0 failed, 0 skipped`.

Full command:

```powershell
pwsh -NoLogo -NoProfile -Command '& {
  $r = Invoke-Pester -Path
    "C:\therock\rocm-dual-gpu-kit-pwsh771\tests"
    -Output Normal -PassThru
  "FULL RESULT Passed=$($r.PassedCount) Failed=$($r.FailedCount) Skipped=$($r.SkippedCount)"
  if ($r.FailedCount -gt 0) { exit 1 }
}'
```

Result under PowerShell 7.6.11: `232 passed, 0 failed, 0 skipped`.

Parser validation covered all five changed PowerShell files:

```text
PARSER RESULT PASS Files=5
```

PSScriptAnalyzer used `-Severity Error,ParseError` on the same five files:

```text
PSSCRIPTANALYZER RESULT PASS Files=5
```

Patch validation:

```powershell
git -C C:\therock\rocm-dual-gpu-kit-pwsh771 diff --check
```

Result: exit code `0`.

## Final hash evidence

Hash command:

```powershell
. C:\therock\rocm-dual-gpu-kit-pwsh771\tools\powershell-771\common.ps1
Get-FileHash -Algorithm SHA256 <path>
Get-PowerShellScriptCanonicalSha256 -Path <path>
```

Results:

```text
common.ps1: RAW=30FC391BC372CBCF36D0768876719A260140FFD0FD2586870FB296134EC00CF9
            CANONICAL=493C692EF246599EFB333CF58048D6D2451D8EA9F20090E285D69C6EC26A390A
apply-powershell-771.ps1: RAW=1E0107CCE4AFB6BA565DB662A20041EFC72E6BA3DBF4B12EBC20E605ADCBF18E
                          CANONICAL=B7B8D65BA6677ACC384F1DBEB2F15E18D18B7FFD57701733D92732C607DE78D0
```

## Concern

Runtime release evidence remains separately gated: this re-review did not
perform any live PowerShell/Ollama mutation.
