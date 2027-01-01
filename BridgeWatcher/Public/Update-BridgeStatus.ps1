$snapshotPathComparers = @{
    $true  = [System.StringComparer]::OrdinalIgnoreCase
    $false = [System.StringComparer]::Ordinal
}
$script:IsWindowsPlatform = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
$script:IsMacOSPlatform = [bool]$IsMacOS
$script:IsCaseInsensitivePlatform = $script:IsWindowsPlatform -or $script:IsMacOSPlatform
$script:PendingCheckpointBySnapshot = [System.Collections.Generic.Dictionary[string, hashtable]]::new($snapshotPathComparers[$script:IsCaseInsensitivePlatform])
$script:PendingPathHashByKey = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:PendingJournalPathByKey = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:PendingClearedByLastExport = $null
$script:UnixToolSourceCache = @{}
$script:UnixCurrentUid = $null
$script:UnixFileModeType = $null
if (-not $script:IsWindowsPlatform) {
    $script:UnixFileModeType = 'System.IO.UnixFileMode' -as [type]
}
$script:UseNativeUnixFileMode = $null -ne $script:UnixFileModeType

<#
.SYNOPSIS
Computes and caches the uppercase SHA-256 hex digest for a canonical pending checkpoint snapshot key.

.DESCRIPTION
Caches SHA-256 hashes of normalized snapshot paths in a bounded 64-entry dictionary so repeated polls skip hashing the same snapshot path.

.PARAMETER NormalizedKey
The platform-normalized canonical snapshot path.
#>
function Get-BridgePendingPathHashHex {
    param (
        [string]$NormalizedKey
    )

    $digest = $null
    if ($script:PendingPathHashByKey.TryGetValue($NormalizedKey, [ref]$digest)) {
        return $digest
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($NormalizedKey)
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $digest = ([System.BitConverter]::ToString($sha256.ComputeHash($bytes)) -replace '-')
    } finally {
        $sha256.Dispose()
    }
    if ($script:PendingPathHashByKey.Count -ge 64) {
        $script:PendingPathHashByKey.Clear()
    }
    $script:PendingPathHashByKey[$NormalizedKey] = $digest
    return $digest
}

<#
.SYNOPSIS
Reads the on-disk bridge snapshot file when present or returns an empty array.

.DESCRIPTION
Checks OutputFile existence and delegates parsing to Get-BridgePreviousStatus so callers share one snapshot fallback path.

.PARAMETER OutputFile
The caller-supplied snapshot file path.

.PARAMETER Configuration
The BridgeWatcher configuration object.
#>
function Read-BridgeDiskSnapshot {
    param (
        [string]$OutputFile,
        [PSCustomObject]$Configuration
    )

    if (Test-Path -LiteralPath $OutputFile) {
        $getDiorigaPreviousStatusSplat = @{
            InputFile     = $OutputFile
            Configuration = $Configuration
        }
        return @(Get-BridgePreviousStatus @getDiorigaPreviousStatusSplat)
    }
    return @()
}

<#
.SYNOPSIS
Computes a content stamp for a snapshot file path.

.DESCRIPTION
Returns MISSING when the file does not exist or a composite LastWriteTimeUtc.Ticks, Length, and uppercase SHA-256 stamp when present.

.PARAMETER Path
The resolved filesystem path of the snapshot file.
#>
function Get-BridgeSnapshotFileStamp {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path
    )
    $info = [System.IO.FileInfo]::new($Path)
    if (-not $info.Exists) {
        return 'MISSING'
    }
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    $fs = $null
    try {
        $fs = [System.IO.File]::Open(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
        )
        $digest = ([System.BitConverter]::ToString($sha256.ComputeHash($fs)) -replace '-')
        return "$($info.LastWriteTimeUtc.Ticks):$($info.Length):$digest"
    } catch {
        Write-Warning -Message "Failed to read snapshot stamp for '$Path': $($_.Exception.Message)" -WarningAction Continue
        return 'UNREADABLE'
    } finally {
        if ($null -ne $fs) {
            $fs.Dispose()
        }
        $sha256.Dispose()
    }
}

<#
.SYNOPSIS
Computes a content stamp for an optional pending checkpoint journal file without throwing on I/O failures.

.DESCRIPTION
Returns MISSING when absent, rejects untrusted journal paths before reading bytes, and delegates trusted files to Get-BridgeSnapshotFileStamp while falling back to UNREADABLE with a warning on I/O failures.

.PARAMETER Path
The filesystem path of the pending checkpoint journal file.
#>
function Get-BridgeJournalFileStamp {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path
    )
    $stampError = $null
    try {
        if (-not [System.IO.File]::Exists($Path)) {
            return 'MISSING'
        }
        $parentDir = [System.IO.Path]::GetDirectoryName($Path)
        if (-not (Test-BridgeOwnedPrivatePath -Path $parentDir) -or -not (Test-BridgeOwnedPrivatePath -Path $Path)) {
            Write-Warning -Message "Skipping stamp inspection for untrusted pending checkpoint journal '$Path'."
            return 'UNREADABLE'
        }
        return (Get-BridgeSnapshotFileStamp -Path $Path)
    } catch {
        $stampError = $_
    }
    Write-Warning -Message "Failed to inspect pending checkpoint journal '$Path': $($stampError.Exception.Message)"
    return 'UNREADABLE'
}

<#
.SYNOPSIS
Selects the PowerShell 5.1 and 7.x compatible UTF-8 file encoding name for pending checkpoint journals.

.DESCRIPTION
Returns utf8 on Windows PowerShell 5.1 (or when IsLegacyPowerShell is set) and utf8BOM on PowerShell 6+.
#>
function Get-BridgeJournalEncoding {
    [CmdletBinding()]
    [OutputType([string])]
    param ()
    $isLegacy = if ($null -ne $env:IsLegacyPowerShell) { $env:IsLegacyPowerShell -eq 'true' } else { $PSVersionTable.PSVersion.Major -lt 6 }
    if ($isLegacy) {
        return 'utf8'
    }
    return 'utf8BOM'
}

<#
.SYNOPSIS
Resolves the configured or per-user persistent directory for pending checkpoint journals.

.DESCRIPTION
Uses Configuration.Defaults.PendingCheckpointDirectory when set, then BRIDGEWATCHER_PENDING_DIR, then per-user LocalApplicationData outside shared temporary directories.

.PARAMETER Configuration
Optional BridgeWatcher configuration object.
#>
function Get-BridgePendingCheckpointDirectory {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter()][AllowNull()][PSCustomObject]$Configuration = $null
    )
    $defaults = if ($null -ne $Configuration) { Get-BridgeOptionalProperty -InputObject $Configuration -PropertyName 'Defaults' } else { $null }
    $configured = if ($null -ne $defaults) { Get-BridgeOptionalProperty -InputObject $defaults -PropertyName 'PendingCheckpointDirectory' } else { $null }
    $fallbackBase = Resolve-BridgeFirstNonEmptyString -Candidates @([System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::LocalApplicationData), [System.IO.Path]::GetTempPath())
    $fallbackDir = [System.IO.Path]::Combine($fallbackBase, 'BridgeWatcher', 'pending-checkpoints')
    $selectedDir = Resolve-BridgeFirstNonEmptyString -Candidates @([string]$configured, [System.Environment]::GetEnvironmentVariable('BRIDGEWATCHER_PENDING_DIR'), $fallbackDir)
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($selectedDir)
}

<#
.SYNOPSIS
Resolves and caches the executable path for a Unix system utility.

.DESCRIPTION
Queries Get-Command once per utility name and caches the resolved source (or $null when unavailable) to avoid repeated PATH lookups on every poll.

.PARAMETER Name
The Unix utility executable name to resolve (for example, stat, id, or chmod).
#>
function Get-BridgeUnixToolSource {
    [CmdletBinding()]
    [OutputType([object], [string])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Name
    )
    if ($script:UnixToolSourceCache.ContainsKey($Name)) {
        return $script:UnixToolSourceCache[$Name]
    }
    $cmd = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $cmd) {
        return $null
    }
    if ($cmd.Source -is [scriptblock]) {
        $script:UnixToolSourceCache[$Name] = $cmd.Source
        return $cmd.Source
    }
    if ($cmd.Source -is [string] -and ([System.IO.Path]::GetDirectoryName($cmd.Source) -in @('/usr/bin', '/bin', '/usr/sbin', '/sbin'))) {
        $script:UnixToolSourceCache[$Name] = $cmd.Source
        return $cmd.Source
    }
    foreach ($candidateDir in @('/usr/bin', '/bin')) {
        $candidate = [System.IO.Path]::Combine($candidateDir, $Name)
        if ([System.IO.File]::Exists($candidate)) {
            $script:UnixToolSourceCache[$Name] = $candidate
            return $candidate
        }
    }
    return $null
}

<#
.SYNOPSIS
Returns and caches the effective Unix user ID for the current process.

.DESCRIPTION
Invokes the resolved id utility once per process and caches the parsed numeric UID so repeated path ownership checks avoid spawning id on every call.

.PARAMETER IdSource
The resolved executable path or invocable source for the Unix id utility.
#>
function Get-BridgeCurrentUnixUid {
    [CmdletBinding()]
    [OutputType([int])]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][object]$IdSource
    )
    if ($null -ne $script:UnixCurrentUid) {
        return $script:UnixCurrentUid
    }
    $uidOutput = (& $IdSource -u 2>$null) -join ''
    $parsedUid = 0
    if (-not [int]::TryParse($uidOutput.Trim(), [ref]$parsedUid)) {
        return $null
    }
    $script:UnixCurrentUid = $parsedUid
    return $parsedUid
}

<#
.SYNOPSIS
Reads Unix owner UID, current UID, and octal permission mode for a filesystem path when Unix utilities are available.

.DESCRIPTION
Uses stat and id on Unix platforms to return owner UID, current UID, and numeric permission bits, or returns $null on platforms without those utilities.

.PARAMETER Path
The filesystem path to inspect.
#>
function Get-BridgeUnixPathMeta {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path
    )
    if ($script:IsWindowsPlatform) {
        return $null
    }
    $statSource = Get-BridgeUnixToolSource -Name 'stat'
    $idSource = Get-BridgeUnixToolSource -Name 'id'
    if ($null -eq $statSource -or $null -eq $idSource) {
        return $null
    }
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $statOutput = (& $statSource -c '%u:%a' $fullPath 2>$null) -join ''
    if ([string]::IsNullOrWhiteSpace($statOutput)) {
        $statOutput = (& $statSource -f '%u:%Lp' $fullPath 2>$null) -join ''
    }
    $currentUid = Get-BridgeCurrentUnixUid -IdSource $idSource
    $parts = $statOutput.Trim() -split ':'
    $ownerUid = 0
    if ($parts.Count -ne 2 -or -not [int]::TryParse($parts[0], [ref]$ownerUid) -or $null -eq $currentUid) {
        return [PSCustomObject]@{ OwnerUid = -1; CurrentUid = 0; Mode = 0x1FF }
    }
    return [PSCustomObject]@{
        OwnerUid   = $ownerUid
        CurrentUid = [int]$currentUid
        Mode       = [System.Convert]::ToInt32($parts[1], 8)
    }
}

<#
.SYNOPSIS
Applies restrictive Unix file or directory permissions natively via .NET or via chmod when unavailable.

.DESCRIPTION
Restricts pending checkpoint directories and journal files to owner-only access on Unix platforms using System.IO.File.SetUnixFileMode when supported, falling back to chmod.

.PARAMETER Path
The filesystem path to restrict.

.PARAMETER Mode
The octal mode string (for example, 700 or 600).
#>
function Set-BridgePrivatePathMode {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Applies restrictive owner-only permissions on internal pending checkpoint paths.')]
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][ValidatePattern('^[0-7]{3,4}$')][string]$Mode
    )
    if ($script:IsWindowsPlatform) {
        return
    }
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if ($script:UseNativeUnixFileMode) {
        if ([System.IO.File]::Exists($fullPath) -or [System.IO.Directory]::Exists($fullPath)) {
            $unixMode = [System.Enum]::ToObject($script:UnixFileModeType, [System.Convert]::ToInt32($Mode, 8))
            [System.IO.File]::SetUnixFileMode($fullPath, $unixMode)
        }
        return
    }
    $chmodSource = Get-BridgeUnixToolSource -Name 'chmod'
    if ($null -ne $chmodSource) {
        $null = & $chmodSource $Mode $fullPath 2>$null
    }
}

<#
.SYNOPSIS
Verifies that a filesystem path exists, is not a symlink or reparse point, and is exclusively writable by the current user on Unix.

.DESCRIPTION
Rejects missing paths, symlinks, paths owned by another user, and group-writable or world-writable paths to prevent forged pending checkpoint injection.

.PARAMETER Path
The filesystem path to validate.
#>
function Test-BridgeOwnedPrivatePath {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path
    )
    if (-not ([System.IO.File]::Exists($Path) -or [System.IO.Directory]::Exists($Path))) {
        return $false
    }
    $attrs = [System.IO.File]::GetAttributes($Path)
    if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return $false
    }
    $meta = Get-BridgeUnixPathMeta -Path $Path
    if ($null -ne $meta -and ($meta.OwnerUid -ne $meta.CurrentUid -or ($meta.Mode -band 0x12) -ne 0)) {
        return $false
    }
    return $true
}

<#
.SYNOPSIS
Validates a parsed pending checkpoint journal payload safely under StrictMode Latest.

.DESCRIPTION
Checks that Stamp and Data properties exist on the envelope, Stamp matches CurrentStamp, and every record has non-empty GefyraName and GefyraStatus properties.

.PARAMETER Parsed
The object returned by ConvertFrom-Json.

.PARAMETER CurrentStamp
The expected content stamp of the primary snapshot file on disk.
#>
function Test-BridgePendingCheckpointEnvelope {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter()][AllowNull()][object]$Parsed,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$CurrentStamp
    )
    if ($null -eq $Parsed) {
        return $false
    }
    $stampProp = $Parsed.PSObject.Properties['Stamp']
    $dataProp = $Parsed.PSObject.Properties['Data']
    if ($null -eq $stampProp -or $null -eq $dataProp -or $stampProp.Value -isnot [string] -or $stampProp.Value -cne $CurrentStamp -or $null -eq $dataProp.Value) {
        return $false
    }
    $items = @($dataProp.Value)
    if ($dataProp.Value -isnot [System.Array] -or $items.Count -eq 0) {
        return $false
    }
    foreach ($item in $items) {
        if ($null -eq $item) {
            return $false
        }
        $nameProp = $item.PSObject.Properties['GefyraName']
        $statusProp = $item.PSObject.Properties['GefyraStatus']
        if ($null -eq $nameProp -or $nameProp.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($nameProp.Value) -or
            $null -eq $statusProp -or $statusProp.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($statusProp.Value)) {
            return $false
        }
    }
    return $true
}

<#
.SYNOPSIS
Canonicalizes a path by resolving symlinks in its parent directory while preserving the leaf entry name.

.DESCRIPTION
Maps directory symlink aliases such as /tmp -> /private/tmp on macOS to a single canonical parent directory so lock and pending-checkpoint keys stay consistent without masking leaf symlinks.

.PARAMETER Path
Filesystem path whose parent directory should be resolved.

.OUTPUTS
[string]
#>
function Resolve-BridgeCanonicalParentPath {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path
    )
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $parentDir = [System.IO.Path]::GetDirectoryName($fullPath)
    $leaf = [System.IO.Path]::GetFileName($fullPath)
    if ([string]::IsNullOrEmpty($parentDir) -or [string]::IsNullOrEmpty($leaf)) {
        return $fullPath
    }
    $resolvedParent = $parentDir
    if ([System.IO.Directory]::Exists($parentDir)) {
        $target = [System.IO.DirectoryInfo]::new($parentDir).ResolveLinkTarget($true)
        if ($null -ne $target) {
            $resolvedParent = $target.FullName
        }
    }
    return [System.IO.Path]::Combine($resolvedParent, $leaf)
}

<#
.SYNOPSIS
Computes the deterministic durable pending checkpoint file path for a snapshot path.

.DESCRIPTION
Hashes the canonical snapshot path with SHA-256 (case-insensitive on Windows and macOS APFS, case-sensitive on Linux) to place its pending checkpoint journal under the configured per-user persistent directory.

.PARAMETER ResolvedSnapshot
The canonical filesystem path of the snapshot file.

.PARAMETER Configuration
Optional BridgeWatcher configuration object supplying PendingCheckpointDirectory.
#>
function Get-BridgePendingCheckpointPath {
    param (
        [string]$ResolvedSnapshot,
        [PSCustomObject]$Configuration = $null
    )
    $key = Resolve-BridgeCanonicalParentPath -Path $ResolvedSnapshot
    $normalizedKey = ($key, $key.ToLowerInvariant())[[int]$script:IsCaseInsensitivePlatform]
    $configuredDir = ''
    if ($null -ne $Configuration) {
        $defaultsProp = $Configuration.PSObject.Properties['Defaults']
        if ($null -ne $defaultsProp -and $null -ne $defaultsProp.Value) {
            $dirProp = $defaultsProp.Value.PSObject.Properties['PendingCheckpointDirectory']
            if ($null -ne $dirProp -and $null -ne $dirProp.Value) {
                $configuredDir = [string]$dirProp.Value
            }
        }
    }
    $envPendingDir = [System.Environment]::GetEnvironmentVariable('BRIDGEWATCHER_PENDING_DIR')
    $cacheKey = "$normalizedKey`0$configuredDir`0$envPendingDir"
    $cachedJournal = $null
    if ($script:PendingJournalPathByKey.TryGetValue($cacheKey, [ref]$cachedJournal)) {
        return $cachedJournal
    }
    $digest = Get-BridgePendingPathHashHex -NormalizedKey $normalizedKey
    $journalDir = Get-BridgePendingCheckpointDirectory -Configuration $Configuration
    $journalPath = [System.IO.Path]::Combine($journalDir, "$digest.pending.json")
    if ($script:PendingJournalPathByKey.Count -ge 64) {
        $script:PendingJournalPathByKey.Clear()
    }
    $script:PendingJournalPathByKey[$cacheKey] = $journalPath
    return $journalPath
}

<#
.SYNOPSIS
Deletes a durable pending checkpoint journal file when present.

.DESCRIPTION
Removes the specified pending checkpoint file without failing if it is already absent.

.PARAMETER JournalPath
The full path to the pending checkpoint journal file.
#>
function Remove-BridgePendingCheckpointFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Cleans up an internal temporary checkpoint journal file.')]
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$JournalPath
    )
    if ([System.IO.File]::Exists($JournalPath)) {
        Remove-Item -LiteralPath $JournalPath -Force -ErrorAction SilentlyContinue
    }
}

<#
.SYNOPSIS
Moves a staged pending checkpoint file atomically into its target journal path.

.DESCRIPTION
Uses File.Move with overwrite to atomically replace the target durable journal path.

.PARAMETER SourcePath
The temporary staged pending checkpoint file path.

.PARAMETER DestinationPath
The destination durable journal path.
#>
function Invoke-BridgePendingFileMove {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SourcePath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath
    )

    [System.IO.File]::Move($SourcePath, $DestinationPath, $true)
    Sync-BridgeParentDirectory -Path $DestinationPath
}

<#
.SYNOPSIS
Persists and confirms the quiet-poll snapshot when no bridge notifications were delivered.

.DESCRIPTION
Resolves the final alert snapshot state, writes it with Export-BridgeStatusJson, and validates export success.

.PARAMETER PreviousState
Previously persisted bridge status records.

.PARAMETER SnapshotCurrent
Current bridge status records with deferred openings applied.

.PARAMETER DiffEvents
Comparison diff events computed for this poll.

.PARAMETER OutputFile
Target snapshot file path.

.PARAMETER ResolvedSnapshot
Canonical full path of the snapshot file.

.PARAMETER Configuration
BridgeWatcher configuration object.

.PARAMETER Cmdlet
Calling PSCmdlet used to emit terminating errors on export failure.
#>
function Invoke-BridgeQuietPollCheckpoint {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter()][AllowNull()][AllowEmptyCollection()][object[]]$PreviousState = @(),
        [Parameter()][AllowNull()][AllowEmptyCollection()][object[]]$SnapshotCurrent = @(),
        [Parameter()][AllowNull()][AllowEmptyCollection()][object[]]$DiffEvents = @(),
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$OutputFile,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ResolvedSnapshot,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration,
        [Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.PSCmdlet]$Cmdlet
    )

    $quietSnapshot = @(Resolve-BridgeAlertSnapshot -PreviousState $PreviousState -CurrentState $SnapshotCurrent -DiffEvents @($DiffEvents) -NotifiedBridgeNames @())
    $script:PendingClearedByLastExport = $null
    $exportResult = Export-BridgeStatusJson -Data $quietSnapshot -Path $OutputFile -Configuration $Configuration -Confirm:$false
    Confirm-BridgeSnapshotExport -ExportResult $exportResult -OutputFile $OutputFile -ResolvedSnapshot $ResolvedSnapshot -CheckpointState @($quietSnapshot) -Configuration $Configuration -Cmdlet $Cmdlet
}

<#
.SYNOPSIS
Atomically persists a stamp-verified pending checkpoint journal to disk.

.DESCRIPTION
Creates the journal directory with restrictive permissions, verifies exclusive user ownership, writes the snapshot stamp and delivered checkpoint records to a private temporary file, and moves it into place so process restarts after snapshot write failures do not replay alerts.

.PARAMETER JournalPath
The target path of the durable pending checkpoint journal file.

.PARAMETER Stamp
The file content stamp of the underlying snapshot file at the time persistence failed.

.PARAMETER CheckpointState
The bridge records already delivered that have not yet been persisted to the primary snapshot file.
#>
function Write-BridgePendingCheckpointFile {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$JournalPath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Stamp,
        [Parameter(Mandatory)][ValidateNotNull()][object[]]$CheckpointState
    )
    $journalError = $null
    $tmpPath = "$JournalPath.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $parentDir = [System.IO.Path]::GetDirectoryName($JournalPath)
        if (-not [System.IO.Directory]::Exists($parentDir)) {
            $null = [System.IO.Directory]::CreateDirectory($parentDir)
            Set-BridgePrivatePathMode -Path $parentDir -Mode '700'
        }
        if (-not (Test-BridgeOwnedPrivatePath -Path $parentDir)) {
            throw [System.UnauthorizedAccessException]::new("Pending checkpoint directory '$parentDir' is not privately owned by the current user.")
        }
        if ([System.IO.File]::Exists($JournalPath) -and -not (Test-BridgeOwnedPrivatePath -Path $JournalPath)) {
            throw [System.UnauthorizedAccessException]::new("Pending checkpoint file '$JournalPath' is not privately owned by the current user.")
        }
        $payload = [PSCustomObject]@{
            Stamp = $Stamp
            Data  = @($CheckpointState)
        }
        $json = ConvertTo-Json -InputObject $payload -Depth 10 -Compress
        $tmpStream = $null
        try {
            $tmpStream = [System.IO.File]::Open(
                $tmpPath,
                [System.IO.FileMode]::CreateNew,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::None
            )
        } finally {
            if ($null -ne $tmpStream) {
                $tmpStream.Dispose()
            }
        }
        Set-BridgePrivatePathMode -Path $tmpPath -Mode '600'
        Write-BridgeTempFile -Path $tmpPath -Content $json
        for ($moveAttempt = 1; $moveAttempt -le 2; $moveAttempt++) {
            try {
                Invoke-BridgePendingFileMove -SourcePath $tmpPath -DestinationPath $JournalPath
                break
            } catch [System.IO.IOException] {
                if ($moveAttempt -eq 2) { throw }
                $delayMs = Get-Random -Minimum 15 -Maximum 45
                Start-Sleep -Milliseconds $delayMs
            }
        }
    } catch {
        $journalError = $_
    } finally {
        if (Test-Path -LiteralPath $tmpPath) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
    }
    if ($null -ne $journalError) {
        Write-Warning -Message "Failed to persist durable pending checkpoint '$JournalPath': $($journalError.Exception.Message)" -WarningAction Continue
    }
}

<#
.SYNOPSIS
Reads and validates a durable pending checkpoint journal file against ownership rules and the current snapshot stamp.

.DESCRIPTION
Rejects untrusted journal paths, parses the file with a PowerShell 5.1-compatible encoding, validates the envelope and records under StrictMode Latest, and removes stale or corrupt trusted journals before returning $null without deleting journals on transient read I/O failures.

.PARAMETER JournalPath
The full path to the pending checkpoint journal file.

.PARAMETER CurrentStamp
The current content stamp of the primary snapshot file on disk.
#>
function Read-BridgePendingCheckpointFile {
    [CmdletBinding()]
    [OutputType([object[]])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$JournalPath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$CurrentStamp
    )
    if (-not [System.IO.File]::Exists($JournalPath)) {
        return $null
    }
    $parentDir = [System.IO.Path]::GetDirectoryName($JournalPath)
    if (-not (Test-BridgeOwnedPrivatePath -Path $parentDir) -or -not (Test-BridgeOwnedPrivatePath -Path $JournalPath)) {
        Write-Warning -Message "Ignoring untrusted pending checkpoint journal '$JournalPath'." -WarningAction Continue
        return $null
    }
    $readError = $null
    $parseError = $null
    $raw = $null
    $parsed = $null
    try {
        $encoding = Get-BridgeJournalEncoding
        $raw = Get-Content -LiteralPath $JournalPath -Raw -Encoding $encoding -ErrorAction Stop
    } catch {
        $readError = $_
    }
    if ($null -ne $readError) {
        Write-Warning -Message "Transient read error on pending checkpoint journal '$JournalPath': $($readError.Exception.Message)" -WarningAction Continue
        return $null
    }
    try {
        $parsed = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
    } catch {
        $parseError = $_
    }
    if ($null -ne $parseError -or -not (Test-BridgePendingCheckpointEnvelope -Parsed $parsed -CurrentStamp $CurrentStamp)) {
        Remove-BridgePendingCheckpointFile -JournalPath $JournalPath
        return $null
    }
    $records = @($parsed.Data)
    foreach ($item in $records) {
        if (-not ($item.PSObject.Properties.Name -contains 'ImageHash')) {
            $item | Add-Member -MemberType NoteProperty -Name 'ImageHash' -Value $null
        }
    }
    return $records
}

<#
.SYNOPSIS
Stores an entry in the bounded 16-entry in-memory pending checkpoint cache tagged with its durable journal path.

.DESCRIPTION
Clears the in-memory pending checkpoint table before inserting a new key when 16 distinct keys are already cached, and records Stamp, JournalStamp, JournalPath, and Data together so cache hits cannot bleed across PendingCheckpointDirectory settings.

.PARAMETER Key
Canonical full path of the snapshot file.

.PARAMETER Stamp
Primary snapshot file stamp recorded at checkpoint time.

.PARAMETER JournalStamp
Durable journal file stamp recorded at checkpoint time.

.PARAMETER JournalPath
Canonical full path of the durable pending journal file associated with this entry.

.PARAMETER Data
Copied bridge status records stored in memory.
#>
function Set-BridgePendingCheckpointCacheEntry {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Updates the bounded in-memory pending checkpoint cache only.')]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Key,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Stamp,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$JournalStamp,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$JournalPath,
        [Parameter(Mandatory)][object[]]$Data
    )
    if ($script:PendingCheckpointBySnapshot.Count -ge 16 -and -not $script:PendingCheckpointBySnapshot.ContainsKey($Key)) {
        $script:PendingCheckpointBySnapshot.Clear()
    }
    $script:PendingCheckpointBySnapshot[$Key] = @{
        Stamp        = $Stamp
        JournalStamp = $JournalStamp
        JournalPath  = $JournalPath
        Data         = $Data
    }
}

<#
.SYNOPSIS
Retrieves an in-memory pending checkpoint entry only when it belongs to the active journal path.

.DESCRIPTION
Looks up Key in $script:PendingCheckpointBySnapshot and returns the entry only if its tagged JournalPath matches JournalPath (or is absent for legacy test fixtures).

.PARAMETER Key
Canonical full path of the snapshot file.

.PARAMETER JournalPath
Canonical full path of the active durable journal file for the current configuration.
#>
function Get-BridgeMatchingPendingCacheEntry {
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Key,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$JournalPath
    )
    $pending = $null
    if (-not $script:PendingCheckpointBySnapshot.TryGetValue($Key, [ref]$pending)) {
        return $null
    }
    $pendingJournalPath = if ($pending.ContainsKey('JournalPath')) { $pending['JournalPath'] } else { $null }
    if ($null -ne $pendingJournalPath -and $pendingJournalPath -cne $JournalPath) {
        return $null
    }
    return $pending
}

<#
.SYNOPSIS
Saves an unpersisted post-delivery checkpoint in memory and to a durable journal so retries and restarts do not replay alerts.

.DESCRIPTION
Snapshots the current on-disk file stamp, stores copied bridge records in a bounded in-memory table tagged with the active durable journal path, and persists a stamp-verified durable journal file.

.PARAMETER ResolvedSnapshot
The resolved filesystem path of the snapshot file.

.PARAMETER CheckpointState
The bridge records already delivered that failed to persist to disk.

.PARAMETER Configuration
Optional BridgeWatcher configuration object supplying PendingCheckpointDirectory.
#>
function Save-BridgePendingSnapshot {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ResolvedSnapshot,
        [Parameter(Mandatory)][ValidateNotNull()][object[]]$CheckpointState,
        [Parameter()][AllowNull()][PSCustomObject]$Configuration = $null
    )
    $script:PendingClearedByLastExport = $null
    $key = [System.IO.Path]::GetFullPath($ResolvedSnapshot)
    $stamp = Get-BridgeSnapshotFileStamp -Path $key
    $copied = @($CheckpointState | ForEach-Object -Process { $_.PSObject.Copy() })
    $journalPath = Get-BridgePendingCheckpointPath -ResolvedSnapshot $key -Configuration $Configuration
    Write-BridgePendingCheckpointFile -JournalPath $journalPath -Stamp $stamp -CheckpointState $copied
    $journalStamp = Get-BridgeJournalFileStamp -Path $journalPath
    Set-BridgePendingCheckpointCacheEntry -Key $key -Stamp $stamp -JournalStamp $journalStamp -JournalPath $journalPath -Data $copied
}

<#
.SYNOPSIS
Removes any pending in-memory and durable checkpoint for a snapshot path after disk persistence succeeds.

.DESCRIPTION
Deletes the cached pending checkpoint entry (when it belongs to the active journal path) and durable journal file for the canonical snapshot path once Export-BridgeStatusJson writes successfully.

.PARAMETER ResolvedSnapshot
The resolved filesystem path of the snapshot file.

.PARAMETER Configuration
Optional BridgeWatcher configuration object supplying PendingCheckpointDirectory.
#>
function Clear-BridgePendingSnapshot {
    param (
        [string]$ResolvedSnapshot,
        [PSCustomObject]$Configuration = $null
    )
    $key = [System.IO.Path]::GetFullPath($ResolvedSnapshot)
    $journalPath = Get-BridgePendingCheckpointPath -ResolvedSnapshot $key -Configuration $Configuration
    $matching = Get-BridgeMatchingPendingCacheEntry -Key $key -JournalPath $journalPath
    if ($null -ne $matching) {
        $null = $script:PendingCheckpointBySnapshot.Remove($key)
    }
    if ([System.IO.File]::Exists($journalPath)) {
        Remove-BridgePendingCheckpointFile -JournalPath $journalPath
    }
}

<#
.SYNOPSIS
Loads the previous bridge state from an intact pending checkpoint (memory or durable journal) or the on-disk snapshot file.

.DESCRIPTION
Returns copied records from a primary-valid in-memory pending checkpoint matching the active journal path when the shared journal is unchanged, missing, unreadable, or cannot be recovered; reloads newer readable trusted journals into the bounded cache when changed; and evicts local memory when the primary snapshot changes on disk.

.PARAMETER OutputFile
The caller-supplied snapshot path passed to Test-Path and Get-BridgePreviousStatus.

.PARAMETER ResolvedSnapshot
The resolved filesystem path used as the pending checkpoint key.

.PARAMETER Configuration
The BridgeWatcher configuration object.
#>
function Resolve-BridgePreviousSnapshot {
    param (
        [string]$OutputFile,
        [string]$ResolvedSnapshot,
        [PSCustomObject]$Configuration
    )
    $key = [System.IO.Path]::GetFullPath($ResolvedSnapshot)
    $journalPath = Get-BridgePendingCheckpointPath -ResolvedSnapshot $key -Configuration $Configuration
    $pending = Get-BridgeMatchingPendingCacheEntry -Key $key -JournalPath $journalPath
    $hasInMemPending = $null -ne $pending
    if (-not $hasInMemPending -and -not [System.IO.File]::Exists($journalPath)) {
        return (Read-BridgeDiskSnapshot -OutputFile $OutputFile -Configuration $Configuration)
    }
    $currentStamp = Get-BridgeSnapshotFileStamp -Path $key
    $currentJournalStamp = Get-BridgeJournalFileStamp -Path $journalPath
    $hasPrimaryValidPending = $false
    if ($hasInMemPending) {
        if ($currentStamp -eq $pending.Stamp) {
            $hasPrimaryValidPending = $true
            if ($currentJournalStamp -eq $pending.JournalStamp -or $currentJournalStamp -in @('MISSING', 'UNREADABLE')) {
                return @($pending.Data | ForEach-Object -Process { $_.PSObject.Copy() })
            }
        } else {
            $null = $script:PendingCheckpointBySnapshot.Remove($key)
        }
    }
    $durable = Read-BridgePendingCheckpointFile -JournalPath $journalPath -CurrentStamp $currentStamp
    if ($null -ne $durable) {
        $copied = @($durable | ForEach-Object -Process { $_.PSObject.Copy() })
        Set-BridgePendingCheckpointCacheEntry -Key $key -Stamp $currentStamp -JournalStamp $currentJournalStamp -JournalPath $journalPath -Data $copied
        return @($copied | ForEach-Object -Process { $_.PSObject.Copy() })
    }
    if ($hasPrimaryValidPending) {
        return @($pending.Data | ForEach-Object -Process { $_.PSObject.Copy() })
    }
    return (Read-BridgeDiskSnapshot -OutputFile $OutputFile -Configuration $Configuration)
}

<#
    .SYNOPSIS
    Ελέγχει το αποτέλεσμα εξαγωγής JSON και εγείρει τερματικό σφάλμα σε αποτυχία.

.DESCRIPTION
Μετατρέπει την αποτυχία αποθήκευσης του στιγμιότυπου σε τερματικό σφάλμα για τον καλούντα.

    .PARAMETER ExportResult
    Το αποτέλεσμα της Export-BridgeStatusJson.

    .PARAMETER OutputFile
    Η διαδρομή του αρχείου εξόδου.

    .PARAMETER Cmdlet
    Το αντικείμενο PSCmdlet του καλούντος.
#>
function Assert-BridgeSnapshotExport {
    param (
        [PSCustomObject]$ExportResult,
        [string]$OutputFile,
        [System.Management.Automation.PSCmdlet]$Cmdlet
    )
    if (-not $ExportResult.Success) {
        $Cmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
            [System.Exception]::new($ExportResult.ErrorMessage),
            $ExportResult.ErrorCode,
            [System.Management.Automation.ErrorCategory]::WriteError,
            $OutputFile
        ))
    }
}

<#
    .SYNOPSIS
    Αποστέλλει την κατάλληλη ειδοποίηση για ένα συμβάν αλλαγής γέφυρας.

.DESCRIPTION
Επιλέγει αποστολή για άνοιγμα ή κλείσιμο και περνά τα στοιχεία του συμβάντος στην αντίστοιχη ειδοποίηση.

    .PARAMETER DiffEvent
    Το συμβάν διαφοράς κατάστασης γέφυρας.

    .PARAMETER ApiKey
    Το API Key για OCR ανάλυση.

    .PARAMETER PoUserKey
    Το User Key του παραλήπτη Pushover.

    .PARAMETER PoApiKey
    Το API Token της εφαρμογής Pushover.

    .PARAMETER Configuration
    Το αντικείμενο διαμόρφωσης.
#>
function Invoke-BridgeDiffEventDelivery {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$DiffEvent,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ApiKey,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PoUserKey,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PoApiKey,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )
    $notificationSplat = @{
        CurrentState  = $DiffEvent.StateInfo
        PoUserKey     = $PoUserKey
        PoApiKey      = $PoApiKey
        Configuration = $Configuration
    }
    if ($DiffEvent.Type -eq 'Closed') {
        $notificationSplat.ApiKey = $ApiKey
        Invoke-BridgeClosedNotification @notificationSplat
    } else {
        Invoke-BridgeOpenedNotification @notificationSplat
    }
}

<#
.SYNOPSIS
Returns a copy of PreviousRecord without Observation when a pending bridge reverted away from its deferred observation status.

.DESCRIPTION
Clears stale deferred reopening observations when a pending bridge's current status no longer matches its recorded Observation.Status, returning PreviousRecord unchanged otherwise.

.PARAMETER PreviousRecord
The prior saved snapshot record for the pending bridge.

.PARAMETER CurrentRecord
The latest polled snapshot record for the pending bridge.
#>
function Resolve-BridgePendingObservationReset {
    param (
        [object]$PreviousRecord,
        [object]$CurrentRecord
    )

    $prevObs = Get-BridgeOptionalProperty -InputObject $PreviousRecord -PropertyName 'Observation'
    $currObs = Get-BridgeOptionalProperty -InputObject $CurrentRecord -PropertyName 'Observation'
    if ($null -ne $prevObs -and $null -eq $currObs -and
        $CurrentRecord.GefyraStatus -ne (Get-BridgeOptionalProperty -InputObject $prevObs -PropertyName 'Status')) {
        $resetRecord = $PreviousRecord.PSObject.Copy()
        $resetRecord.PSObject.Properties.Remove('Observation')
        return $resetRecord
    }
    return $PreviousRecord
}

<#
    .SYNOPSIS
    Συνθέτει το snapshot καταστάσεων προς αποθήκευση μετά από μερική επιτυχία ειδοποιήσεων.

    .DESCRIPTION
    Ξεκινά από την προηγούμενη κατάσταση ανά γέφυρα και ενημερώνει τις αμετάβλητες
    καθώς και όσες γέφυρες ειδοποιήθηκαν επιτυχώς με την τρέχουσα εγγραφή τους.

    .PARAMETER PreviousState
    Η προηγούμενη λίστα καταστάσεων γεφυρών.

    .PARAMETER CurrentState
    Η τρέχουσα λίστα καταστάσεων γεφυρών.

    .PARAMETER DiffEvents
    Τα γεγονότα αλλαγών κατάστασης που προέκυψαν από τη σύγκριση.

    .PARAMETER NotifiedBridgeNames
    Τα ονόματα των γεφυρών των οποίων η ειδοποίηση ολοκληρώθηκε επιτυχώς.
    #>
function Resolve-BridgeAlertSnapshot {
    [CmdletBinding()]
    [OutputType([object[]])]
    param (
        [Parameter()][AllowNull()][AllowEmptyCollection()][object[]]$PreviousState = @(),
        [Parameter()][AllowNull()][AllowEmptyCollection()][object[]]$CurrentState = @(),
        [Parameter()][AllowNull()][AllowEmptyCollection()][object[]]$DiffEvents = @(),
        [Parameter()][AllowNull()][AllowEmptyCollection()][string[]]$NotifiedBridgeNames = @()
    )
    $persistedByBridge = [ordered]@{}
    foreach ($entry in $PreviousState) {
        $persistedByBridge[$entry.GefyraName] = $entry
    }
    $notifiedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($notifiedName in $NotifiedBridgeNames) {
        $null = $notifiedSet.Add($notifiedName)
    }
    $pendingSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($evt in $DiffEvents) {
        foreach ($info in @($evt.StateInfo)) {
            if (-not $notifiedSet.Contains([string]$info.GefyraName)) {
                $null = $pendingSet.Add([string]$info.GefyraName)
            }
        }
    }
    foreach ($entry in $CurrentState) {
        if (-not $pendingSet.Contains([string]$entry.GefyraName)) {
            $persistedByBridge[$entry.GefyraName] = $entry
        } elseif ($persistedByBridge.Contains($entry.GefyraName)) {
            $persistedByBridge[$entry.GefyraName] = Resolve-BridgePendingObservationReset -PreviousRecord $persistedByBridge[$entry.GefyraName] -CurrentRecord $entry
        }
    }
    return @($persistedByBridge.Values)
}

<#
.SYNOPSIS
Returns the records to persist when scheduled openings have been deferred.
.DESCRIPTION
Keeps each deferred bridge's saved alert state and attaches the latest unconfirmed observation with post-bound consecutive clean open count.
.PARAMETER CurrentState
The records from the current poll.
.PARAMETER DeferredOpenings
Saved records keyed by bridge name.
.PARAMETER Configuration
The BridgeWatcher configuration object used to evaluate end-time bounds.
#>
function Resolve-BridgeDeferredSnapshot {
    param([object[]]$CurrentState, [hashtable]$DeferredOpenings, [PSCustomObject]$Configuration)

    foreach ($entry in $CurrentState) {
        if ($DeferredOpenings.ContainsKey($entry.GefyraName)) {
            $saved = $DeferredOpenings[$entry.GefyraName].PSObject.Copy()
            $nextCount = 0
            if (Test-BridgeOpeningTimeBoundPassed -PreviousBridge $saved -CurrentBridge $entry -Configuration $Configuration) {
                $nextCount = (Get-BridgeOpenObservationCount -Bridge $saved -ExpectedStatus $entry.GefyraStatus) + 1
            }
            $observation = [pscustomobject]@{
                Status               = $entry.GefyraStatus
                Timestamp            = Get-BridgeOptionalProperty -InputObject $entry -PropertyName 'Timestamp'
                ReopeningConfirmed   = $false
                ConsecutiveOpenCount = $nextCount
            }
            $saved.PSObject.Properties.Add([System.Management.Automation.PSNoteProperty]::new('Observation', $observation))
            $saved
        } else {
            $entry
        }
    }
}

<#
.SYNOPSIS
Checks whether any bridge's deferred open observation count changed between two snapshot arrays.

.DESCRIPTION
Compares Observation.ConsecutiveOpenCount per bridge between PreviousState and CandidateState so delivery failure handling persists observation resets or increments without writing unchanged failure snapshots.

.PARAMETER PreviousState
The prior snapshot records.

.PARAMETER CandidateState
The merged snapshot records produced by Resolve-BridgeAlertSnapshot.
#>
function Test-BridgeObservationStateChanged {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter()][AllowEmptyCollection()][object[]]$PreviousState = @(),
        [Parameter()][AllowEmptyCollection()][object[]]$CandidateState = @()
    )
    $prevCounts = @{}
    foreach ($item in $PreviousState) {
        $obs = Get-BridgeOptionalProperty -InputObject $item -PropertyName 'Observation'
        $prevCounts[[string]$item.GefyraName] = if ($null -ne $obs) { [int](Get-BridgeOptionalProperty -InputObject $obs -PropertyName 'ConsecutiveOpenCount') } else { 0 }
    }
    foreach ($curr in $CandidateState) {
        $obs = Get-BridgeOptionalProperty -InputObject $curr -PropertyName 'Observation'
        $currCount = if ($null -ne $obs) { [int](Get-BridgeOptionalProperty -InputObject $obs -PropertyName 'ConsecutiveOpenCount') } else { 0 }
        $name = [string]$curr.GefyraName
        $prevCount = if ($prevCounts.ContainsKey($name)) { $prevCounts[$name] } else { 0 }
        if ($prevCount -ne $currCount) {
            return $true
        }
    }
    return $false
}

<#
.SYNOPSIS
Persists non-diff bridge observation changes before rethrowing notification delivery failures.

.DESCRIPTION
When all alert deliveries failed on a poll where another bridge updated or reset its Observation.ConsecutiveOpenCount, exports the Resolve-BridgeAlertSnapshot merge (retaining failed bridges' prior state for retry) and falls back to pending-checkpoint recovery if export fails.

.PARAMETER PreviousState
The prior snapshot records.

.PARAMETER SnapshotCurrent
The current snapshot records including any deferred observations.

.PARAMETER DiffEvents
The diff events computed for this poll.

.PARAMETER NotifiedCount
The number of bridges whose notifications succeeded earlier in the poll.

.PARAMETER OutputFile
The target JSON snapshot file path.

.PARAMETER ResolvedSnapshot
The resolved canonical snapshot path.

.PARAMETER Configuration
The BridgeWatcher configuration object.
#>
function Save-BridgeFailureObservationSnapshot {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter()][AllowEmptyCollection()][object[]]$PreviousState = @(),
        [Parameter(Mandatory)][object[]]$SnapshotCurrent,
        [Parameter()][AllowEmptyCollection()][object[]]$DiffEvents = @(),
        [Parameter(Mandatory)][int]$NotifiedCount,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$OutputFile,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ResolvedSnapshot,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )
    if ($NotifiedCount -gt 0) {
        return
    }
    $failureCheckpoint = @(Resolve-BridgeAlertSnapshot -PreviousState $PreviousState -CurrentState $SnapshotCurrent -DiffEvents $DiffEvents -NotifiedBridgeNames @())
    if (-not (Test-BridgeObservationStateChanged -PreviousState $PreviousState -CandidateState $failureCheckpoint)) {
        return
    }
    $failureExport = Export-BridgeStatusJson -Data $failureCheckpoint -Path $OutputFile -Configuration $Configuration
    if (-not $failureExport.Success) {
        Save-BridgePendingSnapshot -ResolvedSnapshot $ResolvedSnapshot -CheckpointState $failureCheckpoint -Configuration $Configuration
    } else {
        Clear-BridgePendingSnapshot -ResolvedSnapshot $ResolvedSnapshot -Configuration $Configuration
    }
}

<#
.SYNOPSIS
Finalizes a snapshot export by saving or clearing its pending checkpoint before asserting export success.

.DESCRIPTION
Persists CheckpointState to the pending checkpoint cache and durable journal when ExportResult.Success is false, clears pending checkpoints when export succeeds, and delegates failure reporting to Assert-BridgeSnapshotExport.

.PARAMETER ExportResult
The result object returned by Export-BridgeStatusJson.

.PARAMETER OutputFile
The target JSON snapshot file path.

.PARAMETER ResolvedSnapshot
The canonical filesystem path of the snapshot file.

.PARAMETER CheckpointState
The snapshot records attempted in the export.

.PARAMETER Configuration
The BridgeWatcher configuration object.

.PARAMETER Cmdlet
The active PSCmdlet instance used to emit terminating errors.
#>
function Confirm-BridgeSnapshotExport {
    param (
        [PSCustomObject]$ExportResult,
        [string]$OutputFile,
        [string]$ResolvedSnapshot,
        [object[]]$CheckpointState,
        [PSCustomObject]$Configuration,
        [System.Management.Automation.PSCmdlet]$Cmdlet
    )
    if (-not $ExportResult.Success) {
        $script:PendingClearedByLastExport = $null
        Save-BridgePendingSnapshot -ResolvedSnapshot $ResolvedSnapshot -CheckpointState $CheckpointState -Configuration $Configuration
    } else {
        $alreadyCleared = ($null -ne $script:PendingClearedByLastExport) -and ($script:PendingClearedByLastExport -ceq $ResolvedSnapshot)
        $script:PendingClearedByLastExport = $null
        if (-not $alreadyCleared) {
            Clear-BridgePendingSnapshot -ResolvedSnapshot $ResolvedSnapshot -Configuration $Configuration
        }
    }
    Assert-BridgeSnapshotExport -ExportResult $ExportResult -OutputFile $OutputFile -Cmdlet $Cmdlet
}

<#
.SYNOPSIS
Delivers notifications for actionable bridge diff events and checkpoints each successful delivery.

.DESCRIPTION
Iterates through diff events, isolates per-bridge notification failures, persists per-bridge checkpoints immediately after delivery, and returns notified bridge names and captured failure records.

.PARAMETER DiffEvents
Actionable diff events computed for this poll.

.PARAMETER PreviousState
Previously persisted bridge status records.

.PARAMETER SnapshotCurrent
Current bridge status records with deferred openings applied.

.PARAMETER OutputFile
Target snapshot file path.

.PARAMETER ResolvedSnapshot
Canonical full path of the snapshot file.

.PARAMETER ApiKey
Google Cloud Vision API key.

.PARAMETER PoUserKey
Pushover user key.

.PARAMETER PoApiKey
Pushover application token.

.PARAMETER Configuration
BridgeWatcher configuration object.

.PARAMETER Cmdlet
Calling PSCmdlet used to confirm checkpoint exports.

.OUTPUTS
[hashtable]
#>
function Invoke-BridgeDiffEventLoop {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter()][AllowNull()][AllowEmptyCollection()][object[]]$DiffEvents = @(),
        [Parameter()][AllowNull()][AllowEmptyCollection()][object[]]$PreviousState = @(),
        [Parameter()][AllowNull()][AllowEmptyCollection()][object[]]$SnapshotCurrent = @(),
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$OutputFile,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ResolvedSnapshot,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ApiKey,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PoUserKey,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PoApiKey,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration,
        [Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.PSCmdlet]$Cmdlet
    )

    $notifiedBridgeNames = [System.Collections.Generic.List[string]]::new()
    $notificationFailures = [System.Collections.Generic.List[object]]::new()
    foreach ($diffEvent in @($DiffEvents)) {
        try {
            Invoke-BridgeDiffEventDelivery -DiffEvent $diffEvent -ApiKey $ApiKey -PoUserKey $PoUserKey -PoApiKey $PoApiKey -Configuration $Configuration
        } catch {
            $notificationFailures.Add($_)
            continue
        }
        foreach ($stateEntry in @($diffEvent.StateInfo)) {
            $notifiedBridgeNames.Add([string]$stateEntry.GefyraName)
        }
        $checkpointState = @(Resolve-BridgeAlertSnapshot -PreviousState $PreviousState -CurrentState $SnapshotCurrent -DiffEvents @($DiffEvents) -NotifiedBridgeNames $notifiedBridgeNames.ToArray())
        $script:PendingClearedByLastExport = $null
        $checkpointResult = Export-BridgeStatusJson -Data $checkpointState -Path $OutputFile -Configuration $Configuration
        Confirm-BridgeSnapshotExport -ExportResult $checkpointResult -OutputFile $OutputFile -ResolvedSnapshot $ResolvedSnapshot -CheckpointState $checkpointState -Configuration $Configuration -Cmdlet $Cmdlet
    }
    return @{
        NotifiedBridgeNames  = $notifiedBridgeNames
        NotificationFailures = $notificationFailures
    }
}

<#
    .SYNOPSIS
    Συγκρίνει προηγούμενη και τρέχουσα κατάσταση γεφυρών.

    .DESCRIPTION
    Η Update-BridgeStatus συγκρίνει δύο snapshots γεφυρών
    και ανιχνεύει αλλαγές κατάστασης.

    .PARAMETER OutputFile
    Το path του αρχείου JSON για αποθήκευση νέου snapshot.

    .PARAMETER ApiKey
    Το API Key για OCR ανάλυση αν απαιτηθεί.

    .PARAMETER PoUserKey
    Το User Key του παραλήπτη για ειδοποίηση.

    .PARAMETER PoApiKey
    Το API Token της εφαρμογής Pushover.

    .PARAMETER Configuration
    Αντικείμενο διαμόρφωσης με ρυθμίσεις, statuses και URLs.

    .OUTPUTS
    [object[]]

    .EXAMPLE
    $config = New-BridgeConfiguration
    $updateParams = @{
        OutputFile    = 'C:\Logs\bridge-status.json'
        ApiKey        = 'abc123'
        PoUserKey     = 'user123'
        PoApiKey      = 'token123'
        Configuration = $config
    }
    Update-BridgeStatus @updateParams

    .NOTES
    Χρησιμοποιεί OCR αν χρειάζεται, συγκρίνει states και αποστέλλει ειδοποιήσεις.
    #>
function Update-BridgeStatus {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([object[]])]

    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$OutputFile,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ApiKey,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PoUserKey,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PoApiKey,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )
    begin {
    }
    process {
        $prefs = Resolve-BridgeProcessPreference -Cmdlet $PSCmdlet -BoundParameters $PSBoundParameters
        $WhatIfPreference = $prefs.WhatIf
        $ConfirmPreference = $prefs.Confirm
        if (-not $PSCmdlet.ShouldProcess($OutputFile, 'Update status and send notifications')) {
            return @()
        }
        $resolvedSnapshot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputFile)
        $snapshotDir = [System.IO.Path]::GetDirectoryName($resolvedSnapshot)
        if (-not [string]::IsNullOrEmpty($snapshotDir) -and -not [System.IO.Directory]::Exists($snapshotDir)) {
            $null = [System.IO.Directory]::CreateDirectory($snapshotDir)
        }
        $lockStream = $null
        Enter-BridgeLogBatch
        try {
            $lockStream = Wait-BridgePathLock -Prefix 'BridgeWatcherSnapshot' -PathKey $resolvedSnapshot -TimeoutSeconds 60
            $writeBridgeLogSplat = @{
                Stage   = $Configuration.LoggingConfig.InfoStage
                Message = 'Starting comparison...'
                Level   = $Configuration.LoggingConfig.VerboseLevel
            }
            Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration -WarningPrefix 'Update start log write failed'
            $previousState = Resolve-BridgePreviousSnapshot -OutputFile $OutputFile -ResolvedSnapshot $resolvedSnapshot -Configuration $Configuration
            $currentState = Get-BridgeStatus -Configuration $Configuration
            $snapshotCurrent = $currentState
            $deferredOpenings = @{}
            $diffEvents = Invoke-BridgeStatusComparison -PreviousState $previousState -CurrentState $currentState -Configuration $Configuration -DeferredOpenings $deferredOpenings
            if ($deferredOpenings.Count -gt 0) {
                $snapshotCurrent = @(Resolve-BridgeDeferredSnapshot -CurrentState $currentState -DeferredOpenings $deferredOpenings -Configuration $Configuration)
            }
            $loopResult = Invoke-BridgeDiffEventLoop -DiffEvents @($diffEvents) -PreviousState $previousState -SnapshotCurrent $snapshotCurrent -OutputFile $OutputFile -ResolvedSnapshot $resolvedSnapshot -ApiKey $ApiKey -PoUserKey $PoUserKey -PoApiKey $PoApiKey -Configuration $Configuration -Cmdlet $PSCmdlet
            if ($loopResult.NotificationFailures.Count -gt 0) {
                Save-BridgeFailureObservationSnapshot -PreviousState $previousState -SnapshotCurrent $snapshotCurrent -DiffEvents @($diffEvents) -NotifiedCount $loopResult.NotifiedBridgeNames.Count -OutputFile $OutputFile -ResolvedSnapshot $resolvedSnapshot -Configuration $Configuration
                $PSCmdlet.ThrowTerminatingError($loopResult.NotificationFailures[0])
            }
            if ($loopResult.NotifiedBridgeNames.Count -eq 0) {
                Invoke-BridgeQuietPollCheckpoint -PreviousState $previousState -SnapshotCurrent $snapshotCurrent -DiffEvents @($diffEvents) -OutputFile $OutputFile -ResolvedSnapshot $resolvedSnapshot -Configuration $Configuration -Cmdlet $PSCmdlet
            }
            $writeBridgeLogSplat.Message = 'Finished comparison and saved snapshot.'
            Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration -WarningPrefix 'Update completion log write failed'
            return $snapshotCurrent
        } finally {
            $lockDisposeError = $null
            if ($null -ne $lockStream) {
                try {
                    $lockStream.Dispose()
                } catch {
                    $lockDisposeError = $_
                }
            }
            Exit-BridgeLogBatch
            if ($null -ne $lockDisposeError) {
                Write-Warning -Message "Failed to dispose snapshot lock stream: $($lockDisposeError.Exception.Message)" -WarningAction Continue
            }
        }
    }
}
