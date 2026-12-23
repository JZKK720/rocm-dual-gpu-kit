# strata-autoboot-common.ps1
# Shared helpers for the Strata autoboot entry points. Dot-source only; no main body.
#   Get-StrataAutobootAction  - builds a hidden scheduled-task Execute/Arguments
#                               pair while preserving the PowerShell exit code.
#   Get-StrataPwshPath        - full path to pwsh.exe (falls back to powershell.exe).
#   Write-StrataAutobootLog   - append a timestamped line; tolerates an unwritable path.

function Get-StrataPwshPath {
    [CmdletBinding()]
    param()
    $pwsh = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($pwsh) { return $pwsh.Source }
    return (Get-Command powershell.exe -ErrorAction Stop).Source
}

function Get-StrataAutobootAction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [string]$Pwsh = 'pwsh.exe',
        [string]$ConhostPath = (Join-Path $env:WINDIR 'System32\conhost.exe')
    )
    return [pscustomobject]@{
        Execute   = $Pwsh
        Arguments = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ScriptPath`""
        Headless  = $false
    }
}

function Write-StrataAutobootLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Message,
        [string]$Path = 'C:\Strata\repo\strata-autoboot.log'
    )
    $line = "{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    try {
        Add-Content -Path $Path -Value $line -ErrorAction Stop
    } catch {
        try { Add-Content -Path (Join-Path $env:TEMP 'strata-autoboot.log') -Value $line -ErrorAction Stop } catch { }
    }
}
