# =============================================================================
# rocm-dual-gpu-kit — install-strata-console-shortcut.ps1
# Copyright 2026 cubecloud Limited (https://cubecloud.io)
# SPDX-License-Identifier: Apache-2.0
#
# Creates the "Strata Console" shortcut that opens strata-console.ps1 in a
# console window: desktop root, the desktop's Strata group folder (if it
# exists, e.g. Strata-Qwen4) and the Start Menu's Strata folder.
#
# It also strips the old one-command-per-action Strata shortcuts (Strata ON,
# Strata OFF, Strata Restart, Strata Status, Strata Balanced (XTX), Strata
# Ultra (iGPU 8060S), Strata Auto (GPU detect), Strata DeepSeek-V4.1 (dsv41),
# and the *.lnk.bak-* leftovers) from those folders: the console is the one
# terminal now.
#
# It does NOT create or enable any boot task, and changes nothing else.
#
# Usage:
#   pwsh -File install-strata-console-shortcut.ps1            # create/refresh
#   pwsh -File install-strata-console-shortcut.ps1 -Remove    # delete them
# =============================================================================

param(
    [string]$KitRoot = $PSScriptRoot,
    [string]$GroupFolderName = 'Strata-Qwen4',
    [switch]$Remove
)

$ErrorActionPreference = 'Stop'

$console = Join-Path $KitRoot 'strata-console.ps1'
if (-not (Test-Path $console)) { throw "strata-console.ps1 not found at $console" }

$pwsh = (Get-Command pwsh.exe -ErrorAction SilentlyContinue).Source
if (-not $pwsh) { $pwsh = (Get-Command powershell.exe -ErrorAction Stop).Source }

$desktop = [Environment]::GetFolderPath('Desktop')
$desktopGroup = Join-Path $desktop $GroupFolderName
$startMenu = Join-Path ([Environment]::GetFolderPath('Programs')) 'Strata'

$folders = @($desktop)
if (Test-Path $desktopGroup) { $folders += $desktopGroup }
if (Test-Path $startMenu) { $folders += $startMenu }

$shell = New-Object -ComObject WScript.Shell
$names = @('Strata Console.lnk')
$made = @()

# Drop the old one-command-per-action shortcuts (and their *.bak-* copies) so
# the Strata folders hold exactly one entry: Strata Console.lnk.
$legacyNames = @(
    'Strata ON.lnk', 'Strata OFF.lnk', 'Strata Restart.lnk', 'Strata Status.lnk',
    'Strata Balanced (XTX).lnk', 'Strata Ultra (iGPU 8060S).lnk',
    'Strata Auto (GPU detect).lnk', 'Strata DeepSeek-V4.1 (dsv41).lnk'
)
foreach ($folder in $folders) {
    if (-not (Test-Path -LiteralPath $folder)) { continue }
    Get-ChildItem -LiteralPath $folder -Filter 'Strata *.lnk*' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne 'Strata Console.lnk' -and ($legacyNames -contains $_.Name -or $_.Name -match '\.lnk\.bak') } |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
}
foreach ($folder in $folders) {
    foreach ($name in $names) {
        $path = Join-Path $folder $name
        if ($Remove) {
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force; $made += "removed $path" }
            continue
        }
        $lnk = $shell.CreateShortcut($path)
        $lnk.TargetPath = $pwsh
        $lnk.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$console`""
        $lnk.WorkingDirectory = $KitRoot
        $lnk.Description = 'Strata server console: status, GPU detect, dsv41 gate, start/stop/restart/plan (Qwen4 + DeepSeek-V4.1)'
        $lnk.WindowStyle = 1
        $lnk.IconLocation = "$pwsh,0"
        $lnk.Save()
        $made += $path
    }
}

if ($Remove) {
    if ($made.Count -eq 0) { "No Strata Console shortcuts found." } else { $made | ForEach-Object { "  $_" } }
} else {
    "Created $($made.Count) Strata Console shortcut(s):"
    $made | ForEach-Object { "  $_" }
}
"Nothing else was changed (no boot task, no service, no registry)."
