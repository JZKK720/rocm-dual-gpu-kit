[CmdletBinding()]
param(
    [string]$WorkRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1',
    [string]$StagedRoot = 'C:\Program Files\PowerShell\7.7.1-staged',
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$ExpectedWorkRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1'
$ExpectedStagedRoot = 'C:\Program Files\PowerShell\7.7.1-staged'
Assert-PowerShellUpgradePath -Path $WorkRoot `
    -ExpectedPath $ExpectedWorkRoot -Name 'WorkRoot' | Out-Null
Assert-PowerShellUpgradePath -Path $StagedRoot `
    -ExpectedPath $ExpectedStagedRoot -Name 'StagedRoot' | Out-Null

$DownloadUrl = 'https://github.com/PowerShell/PowerShell/releases/download/v7.7.1/PowerShell-7.7.1-win-x64.zip'
$ExpectedSha256 = '8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48'
$UpgradeRoot = 'C:\ProgramData\PowerShell-Upgrade'
$ArchivePath = Join-Path $WorkRoot 'PowerShell-7.7.1-win-x64.zip'
$ExtractPath = Join-Path $WorkRoot 'extract'
Assert-PowerShellUpgradePath -Path $ExtractPath `
    -ExpectedPath (Join-Path $ExpectedWorkRoot 'extract') `
    -Name 'ExtractPath' | Out-Null

"=== PowerShell 7.7.1 stage (dry-run: $(-not $Apply)) ==="
if (-not $Apply) {
    "DRY-RUN: would verify $DownloadUrl as SHA256 $ExpectedSha256 and stage to $StagedRoot."
    return
}

New-Item $UpgradeRoot -ItemType Directory -Force | Out-Null
Set-PowerShellUpgradeDirectoryAcl -Path $UpgradeRoot | Out-Null
New-Item $WorkRoot -ItemType Directory -Force | Out-Null
Set-PowerShellUpgradeTreeSecurity -Path $WorkRoot | Out-Null
if ($PSVersionTable.PSVersion.Major -le 5) {
    Invoke-WebRequest -UseBasicParsing -Uri $DownloadUrl -OutFile $ArchivePath
} else {
    Invoke-WebRequest -Uri $DownloadUrl -OutFile $ArchivePath
}
Assert-PowerShellArchive -ArchivePath $ArchivePath -ExpectedSha256 $ExpectedSha256
if (Test-Path -LiteralPath $ExtractPath) {
    Remove-Item $ExtractPath -Recurse -Force -ErrorAction Stop
}
if (Test-Path -LiteralPath $ExtractPath) {
    throw "Fresh extraction cleanup failed: $ExtractPath"
}
Expand-Archive -LiteralPath $ArchivePath -DestinationPath $ExtractPath
Assert-PowerShellExtractionInventory -ArchivePath $ArchivePath `
    -ExtractPath $ExtractPath | Out-Null
Set-PowerShellUpgradeTreeSecurity -Path $ExtractPath | Out-Null
Assert-PowerShellUpgradeTreeSecurity -Path $ExtractPath | Out-Null
$pwsh = Join-Path $ExtractPath 'pwsh.exe'
$stagedPowerShell = Assert-StagedPowerShell -Path $pwsh
if (Test-Path $StagedRoot) {
    throw "Staged root already exists: $StagedRoot"
}
New-Item (Split-Path -Parent $StagedRoot) -ItemType Directory -Force | Out-Null
Move-Item -LiteralPath $ExtractPath -Destination $StagedRoot
Set-PowerShellUpgradeTreeSecurity -Path $StagedRoot | Out-Null
Assert-PowerShellUpgradeTreeSecurity -Path $StagedRoot | Out-Null
@{
    Version = $stagedPowerShell.Version
    SourceUrl = $DownloadUrl
    Sha256 = $ExpectedSha256
    ArchivePath = $ArchivePath
    StagedRoot = $StagedRoot
    Created = (Get-Date).ToString('o')
} | ConvertTo-Json | Set-Content `
    -LiteralPath (Join-Path $WorkRoot 'stage.json') -Encoding utf8
Set-PowerShellUpgradeTreeSecurity -Path $WorkRoot | Out-Null
Assert-PowerShellStageManifest -Path (Join-Path $WorkRoot 'stage.json') |
    Out-Null
"Staged PowerShell $($stagedPowerShell.Version) at $StagedRoot"
