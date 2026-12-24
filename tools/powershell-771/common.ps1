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

function Get-PowerShellScriptCanonicalSha256 {
    param(
        [Parameter(Mandatory)][string]$Path
    )
    $bytes = [IO.File]::ReadAllBytes($Path)
    [byte[]]$canonical = [byte[]]::new($bytes.Length)
    $canonicalLength = 0
    for ($index = 0; $index -lt $bytes.Length; $index++) {
        if ($bytes[$index] -eq 13 -and
            $index + 1 -lt $bytes.Length -and
            $bytes[$index + 1] -eq 10) {
            continue
        }
        $canonical[$canonicalLength] = $bytes[$index]
        $canonicalLength++
    }
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $digest = $sha256.ComputeHash(
            $canonical,
            0,
            $canonicalLength
        )
        return ([BitConverter]::ToString($digest)).Replace('-', '')
    } finally {
        $sha256.Dispose()
    }
}

function Assert-PowerShellScriptIntegrity {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ExpectedSha256,
        [Parameter(Mandatory)][string]$Name
    )
    if ($ExpectedSha256 -notmatch '^[0-9A-Fa-f]{64}$') {
        throw "$Name expected SHA256 is not a 64-character digest."
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "$Name not found as a regular file: $Path"
    }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "$Name is a reparse point: $Path"
    }
    if ($item.Attributes -band [IO.FileAttributes]::Directory) {
        throw "$Name is not a regular file: $Path"
    }
    $actual = Get-PowerShellScriptCanonicalSha256 -Path $Path
    if (-not [string]::Equals(
            $actual,
            $ExpectedSha256,
            [StringComparison]::OrdinalIgnoreCase
        )) {
        throw (
            "$Name SHA256 mismatch. Expected $ExpectedSha256, got $actual"
        )
    }

    [pscustomobject]@{
        Success = $true
        Path = $Path
        Sha256 = $actual
        Name = $Name
    }
}

function Assert-PowerShellExtractionInventory {
    param(
        [Parameter(Mandatory)][string]$ArchivePath,
        [Parameter(Mandatory)][string]$ExtractPath
    )
    if (-not (Test-Path -LiteralPath $ArchivePath -PathType Leaf)) {
        throw "PowerShell archive not found: $ArchivePath"
    }
    if (-not (Test-Path -LiteralPath $ExtractPath -PathType Container)) {
        throw "PowerShell extraction directory not found: $ExtractPath"
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem `
        -ErrorAction Stop
    $extractFullPath = [IO.Path]::GetFullPath($ExtractPath).TrimEnd('\')
    $expectedFiles = [Collections.Generic.Dictionary[string, object]]::new(
        [StringComparer]::OrdinalIgnoreCase
    )
    $expectedDirectories =
        [Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase
        )
    $archive = [IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        foreach ($entry in $archive.Entries) {
            $relative = ([string]$entry.FullName).Replace('/', '\')
            $isDirectory = $entry.FullName.EndsWith('/')
            $relative = $relative.TrimEnd('\')
            if ($relative.StartsWith('\') -or
                $relative -match '^[A-Za-z]:' -or
                @($relative -split '\\') -contains '..' -or
                @($relative -split '\\') -contains '') {
                throw (
                    "PowerShell archive contains an unsafe entry: " +
                    $entry.FullName
                )
            }
            if ([string]::IsNullOrWhiteSpace($relative)) {
                continue
            }
            $candidate = [IO.Path]::GetFullPath(
                (Join-Path $extractFullPath $relative)
            )
            if (-not $candidate.StartsWith(
                    "$extractFullPath\",
                    [StringComparison]::OrdinalIgnoreCase
                )) {
                throw (
                    "PowerShell archive entry escapes the extraction root: " +
                    $entry.FullName
                )
            }
            if ($isDirectory) {
                $null = $expectedDirectories.Add($relative)
                continue
            }
            if ($expectedFiles.ContainsKey($relative)) {
                throw "PowerShell archive contains duplicate entry: $relative"
            }
            $expectedFiles.Add(
                $relative,
                [pscustomobject]@{
                    RelativePath = $relative
                    Length = [long]$entry.Length
                }
            )
            $parent = Split-Path -Path $relative -Parent
            while (-not [string]::IsNullOrWhiteSpace($parent)) {
                $null = $expectedDirectories.Add($parent)
                $parent = Split-Path -Path $parent -Parent
            }
        }
    } finally {
        $archive.Dispose()
    }

    $actualFiles =
        [Collections.Generic.Dictionary[string, object]]::new(
            [StringComparer]::OrdinalIgnoreCase
        )
    $actualDirectories =
        [Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase
        )
    $items = @(Get-PowerShellUpgradeTreeItem -Path $ExtractPath)
    foreach ($item in $items | Where-Object {
            -not [string]::Equals(
                [IO.Path]::GetFullPath($_.FullName).TrimEnd('\'),
                $extractFullPath,
                [StringComparison]::OrdinalIgnoreCase
            )
        }) {
        $relative = [IO.Path]::GetFullPath($item.FullName).Substring(
            $extractFullPath.Length + 1
        )
        if ($item.Attributes -band [IO.FileAttributes]::Directory) {
            $null = $actualDirectories.Add($relative)
        } else {
            $actualFiles[$relative] = [pscustomobject]@{
                RelativePath = $relative
                Length = [long]$item.Length
            }
        }
    }

    $missingFiles = @(
        $expectedFiles.Keys | Where-Object {
            -not $actualFiles.ContainsKey($_)
        } | Sort-Object
    )
    $extraFiles = @(
        $actualFiles.Keys | Where-Object {
            -not $expectedFiles.ContainsKey($_)
        } | Sort-Object
    )
    $missingDirectories = @(
        $expectedDirectories | Where-Object {
            -not $actualDirectories.Contains($_)
        } | Sort-Object
    )
    $extraDirectories = @(
        $actualDirectories | Where-Object {
            -not $expectedDirectories.Contains($_)
        } | Sort-Object
    )
    $lengthMismatches = @(
        $expectedFiles.Keys | Where-Object {
            $actualFiles.ContainsKey($_) -and
            $actualFiles[$_].Length -ne $expectedFiles[$_].Length
        } | Sort-Object
    )
    if ($missingFiles.Count -or $extraFiles.Count -or
        $missingDirectories.Count -or $extraDirectories.Count -or
        $lengthMismatches.Count) {
        $details = [Collections.Generic.List[string]]::new()
        if ($missingFiles.Count) {
            $details.Add("missing files: $($missingFiles -join ', ')")
        }
        if ($extraFiles.Count) {
            $details.Add("extra files: $($extraFiles -join ', ')")
        }
        if ($missingDirectories.Count) {
            $details.Add(
                "missing directories: $($missingDirectories -join ', ')"
            )
        }
        if ($extraDirectories.Count) {
            $details.Add(
                "extra directories: $($extraDirectories -join ', ')"
            )
        }
        if ($lengthMismatches.Count) {
            $details.Add(
                "length mismatches: $($lengthMismatches -join ', ')"
            )
        }
        throw (
            'PowerShell extraction inventory does not match the ZIP: ' +
            ($details -join '; ')
        )
    }

    [pscustomobject]@{
        Success = $true
        ArchivePath = $ArchivePath
        ExtractPath = $ExtractPath
        FileCount = $expectedFiles.Count
        DirectoryCount = $expectedDirectories.Count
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

function Assert-PowerShellHostFiles {
    param([Parameter(Mandatory)][string]$ExecutablePath)
    $root = Split-Path -Parent $ExecutablePath
    $requiredNames = @(
        'pwsh.dll',
        'System.Management.Automation.dll',
        'Microsoft.PowerShell.ConsoleHost.dll',
        'hostfxr.dll',
        'hostpolicy.dll'
    )
    $results = [Collections.Generic.List[object]]::new()
    foreach ($name in $requiredNames) {
        $path = Join-Path $root $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw (
                "PowerShell required host DLL is missing from " +
                "${root}: $name"
            )
        }
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "PowerShell required host DLL is a reparse point: $path"
        }
        $signature = Assert-MicrosoftSignature -Path $path
        $results.Add([pscustomobject]@{
            Name = $name
            Path = $path
            Status = $signature.Status
            SignerSubject = $signature.SignerSubject
        })
    }

    [pscustomobject]@{
        Success = $true
        ExecutablePath = $ExecutablePath
        Files = @($results)
    }
}

function Assert-PowerShellExecutable {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ExpectedVersion
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "PowerShell executable not found: $Path"
    }

    $containingRoot = Split-Path -Parent $Path
    Assert-PowerShellUpgradeTreeSecurity -Path $containingRoot `
        -AllowProgramFilesAcls | Out-Null
    Assert-PowerShellHostFiles -ExecutablePath $Path | Out-Null
    $signature = Assert-MicrosoftSignature -Path $Path
    $version = (
        & $Path -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' |
            Out-String
    ).Trim()
    if ($version -ne $ExpectedVersion) {
        throw (
            "Unexpected PowerShell version: $version; " +
            "expected $ExpectedVersion"
        )
    }

    [pscustomobject]@{
        Success = $true
        Path = $Path
        Version = $version
        SignatureStatus = $signature.Status
        SignerSubject = $signature.SignerSubject
    }
}

function Test-PowerShellAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    $principal.IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

function Assert-PowerShellRootIdle {
    param([Parameter(Mandatory)][string]$ActiveRoot)
    Assert-PowerShellUpgradePath -Path $ActiveRoot `
        -ExpectedPath 'C:\Program Files\PowerShell\7' `
        -Name 'ActiveRoot' | Out-Null
    $root = [IO.Path]::GetFullPath($ActiveRoot).TrimEnd('\')
    $rootPrefix = "$root\"
    $activeProcesses = @(
        Get-CimInstance Win32_Process -ErrorAction Stop |
            Where-Object {
                if ([string]::IsNullOrWhiteSpace(
                        [string]$_.ExecutablePath
                    )) {
                    return $false
                }
                try {
                    $path = [IO.Path]::GetFullPath(
                        [string]$_.ExecutablePath
                    ).TrimEnd('\')
                } catch {
                    return $false
                }
                [string]::Equals(
                    $path,
                    $root,
                    [StringComparison]::OrdinalIgnoreCase
                ) -or $path.StartsWith(
                    $rootPrefix,
                    [StringComparison]::OrdinalIgnoreCase
                )
            }
    )
    if ($activeProcesses.Count -gt 0) {
        $processes = @(
            $activeProcesses | ForEach-Object {
                "PID $($_.ProcessId) ($($_.ExecutablePath))"
            }
        )
        throw (
            "PowerShell active root '$ActiveRoot' is in use by " +
            "$($processes -join ', '); refuse active process " +
            "PID $($activeProcesses[0].ProcessId) beneath the active root."
        )
    }

    [pscustomobject]@{
        Success = $true
        ActiveRoot = $ActiveRoot
        ActiveProcessCount = 0
    }
}

function Assert-PowerShellUpgradePath {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ExpectedPath,
        [Parameter(Mandatory)][string]$Name
    )
    if (-not [string]::Equals(
            $Path,
            $ExpectedPath,
            [StringComparison]::OrdinalIgnoreCase
        )) {
        if ($Name -ceq 'BackupRoot') {
            throw (
                "$Name must be a direct child of " +
                "'C:\Program Files\PowerShell' named " +
                "'7.6.11-backup-<timestamp>'; received '$Path'."
            )
        }
        throw "$Name must be exactly '$ExpectedPath'; received '$Path'."
    }

    $anchor = @(
        'C:\ProgramData',
        'C:\Program Files'
    ) | Where-Object {
        [string]::Equals($Path, $_, [StringComparison]::OrdinalIgnoreCase) -or
        $Path.StartsWith(
            "$_\" ,
            [StringComparison]::OrdinalIgnoreCase
        )
    } | Select-Object -First 1
    if (-not $anchor) {
        throw "$Name must be under 'C:\ProgramData' or 'C:\Program Files'."
    }

    $ancestors = [Collections.Generic.List[string]]::new()
    $ancestors.Add($anchor)
    $relativePath = $Path.Substring($anchor.Length).TrimStart('\')
    $currentPath = $anchor
    if ($relativePath) {
        foreach ($segment in ($relativePath -split '\\')) {
            $currentPath = Join-Path $currentPath $segment
            $ancestors.Add($currentPath)
        }
    }
    foreach ($ancestorPath in $ancestors) {
        try {
            $ancestorItem = Get-Item -LiteralPath $ancestorPath -Force `
                -ErrorAction Stop
        } catch [Management.Automation.ItemNotFoundException] {
            continue
        }
        if (
            $ancestorItem.Attributes -band
            [IO.FileAttributes]::ReparsePoint
        ) {
            throw (
                "$Name path contains a reparse point at ancestor " +
                "'$ancestorPath'."
            )
        }
    }

    [pscustomobject]@{
        Success = $true
        Path = $Path
        ExpectedPath = $ExpectedPath
    }
}

function Assert-PowerShellBackupRoot {
    param([Parameter(Mandatory)][string]$Path)
    $backupName = Split-Path -Leaf $Path
    $match = [regex]::Match(
        $backupName,
        '^7\.6\.11-backup-(?<timestamp>\d{8}-\d{9})$'
    )
    if (-not $match.Success) {
        throw (
            "BackupRoot must be a direct child of " +
            "'C:\Program Files\PowerShell' named " +
            "'7.6.11-backup-<timestamp>'; received '$Path'."
        )
    }
    $timestamp = $match.Groups['timestamp'].Value
    $parsedTimestamp = [DateTime]::MinValue
    if (-not [DateTime]::TryParseExact(
            $timestamp,
            'yyyyMMdd-HHmmssfff',
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None,
            [ref]$parsedTimestamp
        )) {
        throw "BackupRoot timestamp is invalid: $timestamp"
    }

    $expectedPath = Join-Path 'C:\Program Files\PowerShell' $backupName
    Assert-PowerShellUpgradePath -Path $Path `
        -ExpectedPath $expectedPath -Name 'BackupRoot' | Out-Null

    [pscustomobject]@{
        Success = $true
        Path = $Path
        ExpectedPath = $expectedPath
    }
}

function Get-PowerShellUpgradeTreeItem {
    param([Parameter(Mandatory)][string]$Path)
    try {
        $root = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    } catch {
        throw "PowerShell upgrade tree not found: $Path"
    }

    $items = [Collections.Generic.List[object]]::new()
    $pending = [Collections.Generic.Stack[object]]::new()
    $pending.Push($root)
    while ($pending.Count -gt 0) {
        $item = $pending.Pop()
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "PowerShell upgrade tree contains a reparse point: $($item.FullName)"
        }
        $items.Add($item)
        if ($item.Attributes -band [IO.FileAttributes]::Directory) {
            $children = @(
                Get-ChildItem -LiteralPath $item.FullName -Force `
                    -ErrorAction Stop
            )
            foreach ($child in $children) {
                $pending.Push($child)
            }
        }
    }

    $items.ToArray()
}

function Get-PowerShellUpgradeSecurityDescriptor {
    param([Parameter(Mandatory)][bool]$IsDirectory)
    $systemSid = [Security.Principal.SecurityIdentifier]::new(
        'S-1-5-18'
    )
    $administratorsSid = [Security.Principal.SecurityIdentifier]::new(
        'S-1-5-32-544'
    )
    $authenticatedUsersSid = [Security.Principal.SecurityIdentifier]::new(
        'S-1-5-11'
    )
    $acl = if ($IsDirectory) {
        [Security.AccessControl.DirectorySecurity]::new()
    } else {
        [Security.AccessControl.FileSecurity]::new()
    }
    $acl.SetOwner($administratorsSid)
    $acl.SetAccessRuleProtection($true, $false)
    $inheritance = if ($IsDirectory) {
        (
            [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
            [Security.AccessControl.InheritanceFlags]::ObjectInherit
        )
    } else {
        [Security.AccessControl.InheritanceFlags]::None
    }
    foreach ($sid in @($systemSid, $administratorsSid)) {
        $rule = [Security.AccessControl.FileSystemAccessRule]::new(
            $sid,
            [Security.AccessControl.FileSystemRights]::FullControl,
            $inheritance,
            [Security.AccessControl.PropagationFlags]::None,
            [Security.AccessControl.AccessControlType]::Allow
        )
        $acl.AddAccessRule($rule)
    }
    $acl.AddAccessRule(
        [Security.AccessControl.FileSystemAccessRule]::new(
            $authenticatedUsersSid,
            [Security.AccessControl.FileSystemRights]::ReadAndExecute,
            $inheritance,
            [Security.AccessControl.PropagationFlags]::None,
            [Security.AccessControl.AccessControlType]::Allow
        )
    )
    $acl
}

function Set-PowerShellUpgradeDirectoryAcl {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "PowerShell upgrade directory not found: $Path"
    }
    $directory = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "PowerShell upgrade directory is a reparse point: $Path"
    }

    $acl = Get-PowerShellUpgradeSecurityDescriptor -IsDirectory $true
    if ($PSCmdlet.ShouldProcess(
        $Path,
        'replace the directory ACL with SYSTEM, Administrators, and ' +
        'Authenticated Users access'
    )) {
        Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    }
}

function Set-PowerShellUpgradeTreeSecurity {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path)
    $items = @(Get-PowerShellUpgradeTreeItem -Path $Path)
    foreach ($item in $items) {
        $isDirectory = [bool](
            $item.Attributes -band [IO.FileAttributes]::Directory
        )
        $acl = Get-PowerShellUpgradeSecurityDescriptor `
            -IsDirectory $isDirectory
        if ($PSCmdlet.ShouldProcess(
            $item.FullName,
            'secure the PowerShell upgrade tree item'
        )) {
            Set-Acl -LiteralPath $item.FullName -AclObject $acl `
                -ErrorAction Stop
        }
    }

    [pscustomobject]@{
        Success = $true
        Path = $Path
        ItemCount = $items.Count
    }
}

function Assert-PowerShellUpgradeTreeSecurity {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$AllowProgramFilesAcls
    )
    $items = @(Get-PowerShellUpgradeTreeItem -Path $Path)
    $allowedSids = @('S-1-5-18', 'S-1-5-32-544')
    $ownerSids = $allowedSids
    if ($AllowProgramFilesAcls) {
        $ownerSids += 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
        $allowedSids = $ownerSids + @('S-1-3-0')
    }
    $writeRights =
        [Security.AccessControl.FileSystemRights]::Write -bor
        [Security.AccessControl.FileSystemRights]::AppendData -bor
        [Security.AccessControl.FileSystemRights]::CreateFiles -bor
        [Security.AccessControl.FileSystemRights]::CreateDirectories -bor
        [Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor
        [Security.AccessControl.FileSystemRights]::WriteAttributes -bor
        [Security.AccessControl.FileSystemRights]::WriteData -bor
        [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    $genericWriteRights = [int]0x40000000 -bor [int]0x10000000

    for ($index = 0; $index -lt $items.Count; $index++) {
        $item = $items[$index]
        $acl = Get-Acl -LiteralPath $item.FullName -ErrorAction Stop
        if ($index -eq 0 -and
            -not $AllowProgramFilesAcls -and
            -not $acl.AreAccessRulesProtected) {
            throw (
                "PowerShell upgrade tree ACL inheritance is not protected: " +
                $item.FullName
            )
        }
        $ownerSid = $acl.GetOwner(
            [Security.Principal.SecurityIdentifier]
        ).Value
        if ($ownerSid -notin $ownerSids) {
            throw (
                "PowerShell upgrade tree has an unauthorized owner " +
                "'$ownerSid': $($item.FullName)"
            )
        }
        foreach ($rule in @($acl.Access)) {
            if ($rule.AccessControlType -ne
                [Security.AccessControl.AccessControlType]::Allow) {
                continue
            }
            $rawRights = [int]$rule.FileSystemRights
            $hasWriteAccess = (
                ($rawRights -band $writeRights) -ne 0 -or
                ($rawRights -band $genericWriteRights) -ne 0
            )
            try {
                $identitySid = $rule.IdentityReference.Translate(
                    [Security.Principal.SecurityIdentifier]
                ).Value
            } catch {
                if (-not $AllowProgramFilesAcls -or $hasWriteAccess) {
                    throw (
                        "PowerShell upgrade tree has an unresolved ACL " +
                        "principal: $($item.FullName)"
                    )
                }
                continue
            }
            if ($identitySid -in $allowedSids) {
                continue
            }
            if ($hasWriteAccess) {
                throw (
                    "PowerShell upgrade tree grants $identitySid write access: " +
                    $item.FullName
                )
            }
        }
    }

    [pscustomobject]@{
        Success = $true
        Path = $Path
        ItemCount = $items.Count
    }
}

function Assert-PowerShellStageManifest {
    param([Parameter(Mandatory)][string]$Path)
    $expectedWorkRoot = 'C:\ProgramData\PowerShell-Upgrade\7.7.1'
    $expectedStagePath = Join-Path $expectedWorkRoot 'stage.json'
    $expectedStagedRoot = 'C:\Program Files\PowerShell\7.7.1-staged'
    $expectedArchivePath = Join-Path $expectedWorkRoot `
        'PowerShell-7.7.1-win-x64.zip'
    $expectedUrl = 'https://github.com/PowerShell/PowerShell/releases/download/v7.7.1/PowerShell-7.7.1-win-x64.zip'
    $expectedSha256 = '8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48'

    Assert-PowerShellUpgradePath -Path $Path `
        -ExpectedPath $expectedStagePath -Name 'StagePath' | Out-Null
    try {
        $stageItem = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    } catch {
        throw "PowerShell stage manifest not found: $Path"
    }
    if ($stageItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "PowerShell stage manifest is a reparse point: $Path"
    }
    if ($stageItem.Attributes -band [IO.FileAttributes]::Directory) {
        throw "PowerShell stage manifest is not a regular file: $Path"
    }

    Assert-PowerShellUpgradeTreeSecurity -Path $expectedWorkRoot | Out-Null
    try {
        $stageJson = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        $convertParameters = @{
            InputObject = $stageJson
            ErrorAction = 'Stop'
        }
        $convertFromJson = Get-Command ConvertFrom-Json -ErrorAction Stop
        if ($convertFromJson.Parameters.ContainsKey('DateKind')) {
            $convertParameters.DateKind = 'String'
        }
        $stage = ConvertFrom-Json @convertParameters
    } catch {
        throw "PowerShell stage manifest is invalid JSON: $($_.Exception.Message)"
    }
    $expectedProperties = @(
        'ArchivePath', 'Created', 'Sha256', 'SourceUrl', 'StagedRoot', 'Version'
    )
    $actualProperties = @(
        $stage.PSObject.Properties.Name | Sort-Object
    )
    if (@(
            Compare-Object $expectedProperties $actualProperties -CaseSensitive
        ).Count -ne 0) {
        throw 'PowerShell stage manifest properties are not exact.'
    }
    foreach ($propertyName in $expectedProperties) {
        $property = @(
            $stage.PSObject.Properties | Where-Object {
                $_.Name -ceq $propertyName
            }
        )
        if ($property.Count -ne 1 -or $property[0].Value -isnot [string]) {
            throw (
                "PowerShell stage manifest property $propertyName " +
                'must be a string.'
            )
        }
    }
    if ($stage.Version -cne '7.7.1') {
        throw "Unexpected PowerShell stage version: $($stage.Version)"
    }
    if ($stage.SourceUrl -cne $expectedUrl) {
        throw "Unexpected PowerShell stage source URL: $($stage.SourceUrl)"
    }
    if ($stage.Sha256 -cne $expectedSha256) {
        throw "Unexpected PowerShell stage SHA256: $($stage.Sha256)"
    }
    if ($stage.ArchivePath -cne $expectedArchivePath) {
        throw "Unexpected PowerShell stage ArchivePath: $($stage.ArchivePath)"
    }
    if ($stage.StagedRoot -cne $expectedStagedRoot) {
        throw "Unexpected PowerShell stage StagedRoot: $($stage.StagedRoot)"
    }
    Assert-PowerShellUpgradePath -Path $stage.ArchivePath `
        -ExpectedPath $expectedArchivePath -Name 'ArchivePath' | Out-Null
    Assert-PowerShellUpgradePath -Path $stage.StagedRoot `
        -ExpectedPath $expectedStagedRoot -Name 'StagedRoot' | Out-Null
    $parsedCreated = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParseExact(
            $stage.Created,
            'o',
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None,
            [ref]$parsedCreated
        ) -or
        -not [string]::Equals(
            $parsedCreated.ToString('o'),
            $stage.Created,
            [StringComparison]::Ordinal
        )) {
        throw (
            'PowerShell stage manifest Created value is not a strict ' +
            "round-trip ISO-8601 timestamp: $($stage.Created)"
        )
    }
    Assert-PowerShellUpgradeTreeSecurity -Path $expectedStagedRoot |
        Out-Null

    [pscustomobject]@{
        Success = $true
        StagePath = $Path
        WorkRoot = $expectedWorkRoot
        StagedRoot = $expectedStagedRoot
        ArchivePath = $expectedArchivePath
        Version = [string]$stage.Version
        SourceUrl = [string]$stage.SourceUrl
        Sha256 = [string]$stage.Sha256
        Created = $stage.Created
    }
}

function Assert-StagedPowerShell {
    param([Parameter(Mandatory)][string]$Path)
    $containingRoot = Split-Path -Parent $Path
    Assert-PowerShellUpgradeTreeSecurity -Path $containingRoot `
        -AllowProgramFilesAcls | Out-Null
    Assert-PowerShellHostFiles -ExecutablePath $Path | Out-Null
    $signature = Assert-MicrosoftSignature -Path $Path
    $version = (
        & $Path -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' |
            Out-String
    ).Trim()
    if ($version -ne '7.7.1') {
        throw "Unexpected staged PowerShell version: $version"
    }

    [pscustomobject]@{
        Success = $true
        Path = $Path
        Version = $version
        SignatureStatus = $signature.Status
        SignerSubject = $signature.SignerSubject
    }
}

function Restore-PowerShellSwap {
    param(
        [Parameter(Mandatory)][string]$ActiveRoot,
        [Parameter(Mandatory)][string]$BackupRoot
    )
    Assert-PowerShellUpgradePath -Path $ActiveRoot `
        -ExpectedPath 'C:\Program Files\PowerShell\7' `
        -Name 'ActiveRoot' | Out-Null
    Assert-PowerShellBackupRoot -Path $BackupRoot | Out-Null
    if (-not (Test-Path -LiteralPath $BackupRoot -PathType Container)) {
        throw "PowerShell backup directory not found: $BackupRoot"
    }
    Assert-PowerShellRootIdle -ActiveRoot $ActiveRoot | Out-Null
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

    Assert-PowerShellUpgradePath -Path $ActiveRoot `
        -ExpectedPath 'C:\Program Files\PowerShell\7' `
        -Name 'ActiveRoot' | Out-Null
    Assert-PowerShellUpgradePath -Path $StagedRoot `
        -ExpectedPath 'C:\Program Files\PowerShell\7.7.1-staged' `
        -Name 'StagedRoot' | Out-Null
    Assert-PowerShellBackupRoot -Path $BackupRoot | Out-Null
    if (Test-Path -LiteralPath $BackupRoot) {
        throw "Backup already exists: $BackupRoot"
    }
    if (-not (Test-Path -LiteralPath $StagedRoot -PathType Container)) {
        throw "Staged PowerShell directory not found: $StagedRoot"
    }
    Assert-PowerShellRootIdle -ActiveRoot $ActiveRoot | Out-Null

    $activeExistedBefore = Test-Path -LiteralPath $ActiveRoot -ErrorAction Stop
    try {
        if ($activeExistedBefore) {
            Move-Item -LiteralPath $ActiveRoot -Destination $BackupRoot -ErrorAction Stop
        }
        Move-Item -LiteralPath $StagedRoot -Destination $ActiveRoot -ErrorAction Stop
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
            $backupExists = Test-Path -LiteralPath $BackupRoot -ErrorAction Stop
            if ($backupExists) {
                $restoreResult = Restore-PowerShellSwap `
                    -ActiveRoot $ActiveRoot -BackupRoot $BackupRoot
                if (-not $restoreResult.Success) {
                    throw 'PowerShell swap rollback reported failure'
                }
            } else {
                $activeExistsNow = Test-Path -LiteralPath $ActiveRoot -ErrorAction Stop
                if (-not $activeExistedBefore -and $activeExistsNow) {
                    Remove-Item -LiteralPath $ActiveRoot -Recurse -Force `
                        -ErrorAction Stop
                } elseif ($activeExistedBefore -and -not $activeExistsNow) {
                    throw "PowerShell active directory and backup are missing: $ActiveRoot"
                }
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
