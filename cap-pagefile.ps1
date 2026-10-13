# cap-pagefile.ps1
# Cap the Windows pagefile to a fixed ceiling (default 64 GB) on systems with
# 128 GB physical RAM, where Windows can otherwise auto-grow the pagefile to
# ~192 GB on C: and eat the NVMe.
#
# SAFETY: dry-run by default. Nothing changes unless -Apply is passed.
# The -Apply path disables automatic pagefile management, then sets an
# explicit initial=maximum on C:. Reboot required for the change to take
# effect (Windows reports this; the script only prints it).
#
# Measured on the reference box (FINDINGS.md section 9): auto-managed pagefile
# grew 14.6 -> 192 GB after a 125B-model load attempt.

param(
    [ValidateRange(1, 512)]
    [int]$MaxGB = 64,
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
$sizeMB = $MaxGB * 1024

"" | Write-Host
"=== Pagefile cap ($MaxGB GB) ===" | Write-Host -ForegroundColor Cyan

# Show current state
if (Get-CimInstance Win32_ComputerSystem | Select-Object -ExpandProperty AutomaticManagedPagefile -ErrorAction SilentlyContinue) {
    $auto = $true
} else {
    $auto = (Get-CimInstance Win32_ComputerSystem).AutomaticManagedPagefile
}
"  AutomaticManagedPagefile: $auto" | Write-Host
$settings = @(Get-CimInstance Win32_PageFileSetting -ErrorAction SilentlyContinue)
foreach ($s in $settings) {
    "  Now: $($s.Name) initial=$($s.InitialSize) MB max=$($s.MaximumSize) MB" | Write-Host
}
$usage = Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue
foreach ($u in $usage) {
    "  Usage: $($u.Name) current=$($u.CurrentUsage) MB alloc=$($u.AllocatedBaseSize) MB peak=$($u.PeakUsage) MB" | Write-Host
}

if (-not $Apply) {
    "" | Write-Host
    "  DRY-RUN: no changes made. Pagefile untouched." | Write-Host -ForegroundColor Green
    "  To apply: .\cap-pagefile.ps1 -MaxGB $MaxGB -Apply" | Write-Host
    "  (Apply disables automatic pagefile management, sets initial=max=$sizeMB MB on C:,",
    "   and a reboot is required.)" -join '' | Write-Host
    exit 0
}

# --- Apply path (-Apply only) ---
$cs = Get-CimInstance Win32_ComputerSystem
if ($cs.AutomaticManagedPagefile) {
    $cs | Set-CimInstance -Property @{ AutomaticManagedPagefile = $false }
    "  Disabled automatic pagefile management." | Write-Host
}

$existing = $settings | Where-Object { $_.Name -like 'C:*' }
if ($existing) {
    $existing | Set-CimInstance -Property @{ InitialSize = $sizeMB; MaximumSize = $sizeMB }
    "  Updated C: pagefile to initial=max=$sizeMB MB." | Write-Host
} else {
    New-CimInstance -ClassName Win32_PageFileSetting -Property @{ Name = 'C:\pagefile.sys'; InitialSize = $sizeMB; MaximumSize = $sizeMB } | Out-Null
    "  Created C: pagefile setting initial=max=$sizeMB MB." | Write-Host
}

"" | Write-Host
"  Applied. REBOOT REQUIRED for the new pagefile size to take effect." | Write-Host -ForegroundColor Yellow