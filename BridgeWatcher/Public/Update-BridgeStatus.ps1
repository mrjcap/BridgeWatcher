$snapshotPathComparers = @{
    $true  = [System.StringComparer]::OrdinalIgnoreCase
    $false = [System.StringComparer]::Ordinal
}
$script:IsWindowsPlatform = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
$script:PendingCheckpointBySnapshot = [System.Collections.Generic.Dictionary[string, hashtable]]::new($snapshotPathComparers[$script:IsWindowsPlatform])
$script:PendingPathHashByKey = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:PendingJournalPathByKey = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:PendingClearedByLastExport = $null
$script:PendingCheckpointSequence = [long]0
$script:LastLoadedPendingSequence = [long]-1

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
    $stream = $null
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $stream = [System.IO.FileStream]::new(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
        )
        $digest = ([System.BitConverter]::ToString($sha256.ComputeHash($stream)) -replace '-')
        return "$($info.LastWriteTimeUtc.Ticks):$($info.Length):$digest"
    } finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
        $sha256.Dispose()
    }
}

<#
.SYNOPSIS
Resolves the active durable journal file path, preferring an atomic overflow journal when present.

.DESCRIPTION
Returns JournalPath with a .next suffix when an overflow journal was written due to an exclusive lock on the primary journal, otherwise returns JournalPath.

.PARAMETER JournalPath
The canonical pending checkpoint journal file path.
#>
function Resolve-BridgeActiveJournalPath {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$JournalPath
    )
    $overflowPath = "$JournalPath.next"
    if ([System.IO.File]::Exists($overflowPath)) {
        return $overflowPath
    }
    return $JournalPath
}

<#
.SYNOPSIS
Computes a content stamp for one pending checkpoint journal file path without throwing on I/O failures.

.DESCRIPTION
Returns MISSING when the file does not exist, UNREADABLE with a warning when ownership verification or reading fails, and otherwise delegates to Get-BridgeSnapshotFileStamp.

.PARAMETER Path
The filesystem path of a single primary or overflow journal file.
#>
function Get-BridgeSingleJournalStamp {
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
            Write-Warning -Message "Skipping stamp inspection for untrusted pending checkpoint journal '$Path'." -WarningAction Continue
            return 'UNREADABLE'
        }
        return (Get-BridgeSnapshotFileStamp -Path $Path)
    } catch {
        $stampError = $_
    }
    Write-Warning -Message "Failed to inspect pending checkpoint journal '$Path': $($stampError.Exception.Message)" -WarningAction Continue
    return 'UNREADABLE'
}

<#
.SYNOPSIS
Computes a composite content stamp across both primary and .next pending checkpoint journal files without throwing on I/O failures.

.DESCRIPTION
Returns MISSING when neither file exists, UNREADABLE when either primary or overflow journal is untrusted or unreadable, and otherwise returns a composite stamp pairing both files so updates to primary while .next exists are never masked.

.PARAMETER Path
The filesystem path of the primary pending checkpoint journal file.
#>
function Get-BridgeJournalFileStamp {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path
    )
    $primaryStamp = Get-BridgeSingleJournalStamp -Path $Path
    $overflowStamp = Get-BridgeSingleJournalStamp -Path "$Path.next"
    if ($primaryStamp -eq 'MISSING' -and $overflowStamp -eq 'MISSING') {
        return 'MISSING'
    }
    if ($primaryStamp -eq 'UNREADABLE' -or $overflowStamp -eq 'UNREADABLE') {
        return 'UNREADABLE'
    }
    return "$primaryStamp|$overflowStamp"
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
    $statCmd = Get-Command -Name 'stat' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $idCmd = Get-Command -Name 'id' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $statCmd -or $null -eq $idCmd) {
        return $null
    }
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $statOutput = (& $statCmd.Source -c '%u:%a' $fullPath 2>$null) -join ''
    if ([string]::IsNullOrWhiteSpace($statOutput)) {
        $statOutput = (& $statCmd.Source -f '%u:%Lp' $fullPath 2>$null) -join ''
    }
    $uidOutput = (& $idCmd.Source -u 2>$null) -join ''
    $parts = $statOutput.Trim() -split ':'
    $ownerUid = 0
    $currentUid = 0
    if ($parts.Count -ne 2 -or -not [int]::TryParse($parts[0], [ref]$ownerUid) -or -not [int]::TryParse($uidOutput.Trim(), [ref]$currentUid) -or $parts[1] -notmatch '^[0-7]{1,5}$') {
        return [PSCustomObject]@{ OwnerUid = -1; CurrentUid = 0; Mode = 0x1FF }
    }
    return [PSCustomObject]@{
        OwnerUid   = $ownerUid
        CurrentUid = $currentUid
        Mode       = [System.Convert]::ToInt32($parts[1], 8)
    }
}

<#
.SYNOPSIS
Applies restrictive Unix file or directory permissions when chmod is available.

.DESCRIPTION
Restricts pending checkpoint directories and journal files to owner-only access on Unix platforms.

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
        [Parameter(Mandatory)][ValidatePattern('^[0-7]{3,4}$')][string]$Mode
    )
    if ($script:IsWindowsPlatform) {
        return
    }
    $chmodCmd = Get-Command -Name 'chmod' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $chmodCmd) {
        $fullPath = [System.IO.Path]::GetFullPath($Path)
        $null = & $chmodCmd.Source $Mode $fullPath 2>$null
    }
}

<#
.SYNOPSIS
Reads System.IO.FileAttributes for a filesystem path.

.DESCRIPTION
Wraps System.IO.File.GetAttributes so reparse-point checks and delete-TOCTOU handling can be isolated and tested deterministically.

.PARAMETER Path
The filesystem path to inspect.
#>
function Get-BridgeFileAttribute {
    [CmdletBinding()]
    [OutputType([System.IO.FileAttributes])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path
    )
    return [System.IO.File]::GetAttributes($Path)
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
    try {
        $attrs = Get-BridgeFileAttribute -Path $Path
    } catch {
        return $false
    }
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
    if ($null -eq $stampProp -or $null -eq $dataProp -or $stampProp.Value -ne $CurrentStamp -or $null -eq $dataProp.Value) {
        return $false
    }
    $items = @($dataProp.Value)
    if ($items.Count -eq 0) {
        return $false
    }
    foreach ($item in $items) {
        if ($null -eq $item) {
            return $false
        }
        $nameProp = $item.PSObject.Properties['GefyraName']
        $statusProp = $item.PSObject.Properties['GefyraStatus']
        if ($null -eq $nameProp -or [string]::IsNullOrWhiteSpace([string]$nameProp.Value) -or
            $null -eq $statusProp -or [string]::IsNullOrWhiteSpace([string]$statusProp.Value)) {
            return $false
        }
    }
    return $true
}

<#
.SYNOPSIS
Computes the deterministic durable pending checkpoint file path for a snapshot path.

.DESCRIPTION
Hashes the canonical snapshot path with SHA-256 (case-insensitive on Windows, case-sensitive on Unix) to place its pending checkpoint journal under the configured per-user persistent directory.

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
    $key = [System.IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ResolvedSnapshot))
    $normalizedKey = ($key, $key.ToLowerInvariant())[[int]$script:IsWindowsPlatform]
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
    $cwd = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath
    $cacheKey = "$normalizedKey`0$configuredDir`0$envPendingDir`0$cwd"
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
Deletes a single pending checkpoint journal file only when both its parent directory and the file pass private ownership checks.

.DESCRIPTION
Guards internal journal deletion against reparse points, symlinks, and foreign-owned files so error cleanup never removes untrusted filesystem targets.

.PARAMETER Path
The full filesystem path of the journal file candidate to delete.
#>
function Remove-BridgeTrustedJournalFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Cleans up a verified internal temporary checkpoint journal file.')]
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path
    )
    if (-not [System.IO.File]::Exists($Path)) {
        return
    }
    $parentDir = [System.IO.Path]::GetDirectoryName($Path)
    if ((Test-BridgeOwnedPrivatePath -Path $parentDir) -and (Test-BridgeOwnedPrivatePath -Path $Path)) {
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    }
}

<#
.SYNOPSIS
Deletes a durable pending checkpoint journal file when present.

.DESCRIPTION
Removes the specified trusted pending checkpoint and overflow files without failing if already absent and without deleting untrusted or symlinked files.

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
    Remove-BridgeTrustedJournalFile -Path "$JournalPath.next"
    Remove-BridgeTrustedJournalFile -Path $JournalPath
}

<#
.SYNOPSIS
Ensures the pending checkpoint directory exists, tightens owned group-writable bind mounts, and verifies exclusive ownership.

.DESCRIPTION
Creates ParentDir with mode 700 when missing, tightens pre-existing owned non-world-writable group-writable directories (such as Unraid 0775 bind mounts) to 700, and throws UnauthorizedAccessException if the directory still fails private ownership checks.

.PARAMETER ParentDir
The directory containing the pending checkpoint journal file.
#>
function Initialize-BridgeJournalDirectory {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ParentDir
    )
    if (-not [System.IO.Directory]::Exists($ParentDir)) {
        $null = [System.IO.Directory]::CreateDirectory($ParentDir)
        Set-BridgePrivatePathMode -Path $ParentDir -Mode '700'
    } else {
        $meta = Get-BridgeUnixPathMeta -Path $ParentDir
        $isOwnedGroupWritableMount = ($null -ne $meta) -and ($meta.OwnerUid -eq $meta.CurrentUid) -and (($meta.Mode -band 0x02) -eq 0) -and (($meta.Mode -band 0x10) -ne 0)
        if ($isOwnedGroupWritableMount) {
            Set-BridgePrivatePathMode -Path $ParentDir -Mode '700'
        }
    }
    if (-not (Test-BridgeOwnedPrivatePath -Path $ParentDir)) {
        throw [System.UnauthorizedAccessException]::new("Pending checkpoint directory '$ParentDir' is not privately owned by the current user.")
    }
}

<#
.SYNOPSIS
Commits a staged pending checkpoint journal file atomically with retry and locked-journal overflow fallback.

.DESCRIPTION
Retries transient IOException on Move-BridgeFileAtomic into JournalPath, clears any older overflow file on success, and falls back to an atomic .next overflow journal if an existing JournalPath cannot be overwritten so restarts never replay superseded checkpoints.

.PARAMETER TempPath
The flushed temporary journal file path.

.PARAMETER JournalPath
The canonical pending checkpoint journal file path.
#>
function Move-BridgePendingJournalFile {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$TempPath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$JournalPath
    )
    $overflowPath = "$JournalPath.next"
    $moveFailure = $null
    for ($moveAttempt = 1; $moveAttempt -le 2; $moveAttempt++) {
        try {
            Move-BridgeFileAtomic -SourcePath $TempPath -DestinationPath $JournalPath
            Remove-BridgeTrustedJournalFile -Path $overflowPath
            return
        } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
            if ($moveAttempt -eq 2) {
                $moveFailure = $_
                break
            }
            $delayMs = Get-Random -Minimum 15 -Maximum 45
            Start-Sleep -Milliseconds $delayMs
        }
    }
    if ([System.IO.File]::Exists($JournalPath)) {
        if ([System.IO.File]::Exists($overflowPath) -and -not (Test-BridgeOwnedPrivatePath -Path $overflowPath)) {
            throw [System.UnauthorizedAccessException]::new("Pending checkpoint overflow file '$overflowPath' is not privately owned by the current user.")
        }
        Move-BridgeFileAtomic -SourcePath $TempPath -DestinationPath $overflowPath
        return
    }
    throw $moveFailure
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
    $journalAuthorized = $false
    $tmpPath = "$JournalPath.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $parentDir = [System.IO.Path]::GetDirectoryName($JournalPath)
        Initialize-BridgeJournalDirectory -ParentDir $parentDir
        if ([System.IO.File]::Exists($JournalPath) -and -not (Test-BridgeOwnedPrivatePath -Path $JournalPath)) {
            throw [System.UnauthorizedAccessException]::new("Pending checkpoint file '$JournalPath' is not privately owned by the current user.")
        }
        $journalAuthorized = $true
        $nextSeq = [System.Math]::Max($script:PendingCheckpointSequence + 1L, [DateTime]::UtcNow.Ticks)
        $script:PendingCheckpointSequence = $nextSeq
        $payload = [PSCustomObject]@{
            Sequence = $nextSeq
            Stamp    = $Stamp
            Data     = @($CheckpointState)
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
        Move-BridgePendingJournalFile -TempPath $tmpPath -JournalPath $JournalPath
    } catch {
        $journalError = $_
    } finally {
        if (Test-Path -LiteralPath $tmpPath) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
    }
    if ($null -ne $journalError) {
        if ($journalAuthorized) {
            Remove-BridgePendingCheckpointFile -JournalPath $JournalPath
        }
        Write-Warning -Message "Failed to persist durable pending checkpoint '$JournalPath': $($journalError.Exception.Message)" -WarningAction Continue
    }
}

<#
.SYNOPSIS
Reads and validates a single durable pending checkpoint candidate file path.

.DESCRIPTION
Checks file existence, ownership rules, JSON deserialization, and envelope integrity for one journal path while distinguishing transient I/O errors from corrupt or stale files.

.PARAMETER CandidatePath
The journal or overflow file path to inspect.

.PARAMETER CurrentStamp
The current content stamp of the primary snapshot file on disk.
#>
function Read-BridgePendingJournalCandidate {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$CandidatePath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$CurrentStamp
    )
    if (-not [System.IO.File]::Exists($CandidatePath)) {
        return @{ Exists = $false; Valid = $false; KeepIntact = $false; Sequence = [long]0; Parsed = $null; Path = $CandidatePath }
    }
    $parentDir = [System.IO.Path]::GetDirectoryName($CandidatePath)
    if (-not (Test-BridgeOwnedPrivatePath -Path $parentDir) -or -not (Test-BridgeOwnedPrivatePath -Path $CandidatePath)) {
        Write-Warning -Message "Ignoring untrusted pending checkpoint journal '$CandidatePath'." -WarningAction Continue
        return @{ Exists = $true; Valid = $false; KeepIntact = $true; Sequence = [long]0; Parsed = $null; Path = $CandidatePath }
    }
    $raw = $null
    try {
        $encoding = Get-BridgeJournalEncoding
        $raw = Get-Content -LiteralPath $CandidatePath -Raw -Encoding $encoding -ErrorAction Stop
    } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
        Write-Warning -Message "Pending checkpoint journal '$CandidatePath' is temporarily unreadable: $($_.Exception.Message)" -WarningAction Continue
        return @{ Exists = $true; Valid = $false; KeepIntact = $true; Sequence = [long]0; Parsed = $null; Path = $CandidatePath }
    } catch {
        return @{ Exists = $true; Valid = $false; KeepIntact = $false; Sequence = [long]0; Parsed = $null; Path = $CandidatePath }
    }
    $parsed = $null
    try {
        $parsed = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
    } catch {
        return @{ Exists = $true; Valid = $false; KeepIntact = $false; Sequence = [long]0; Parsed = $null; Path = $CandidatePath }
    }
    if (-not (Test-BridgePendingCheckpointEnvelope -Parsed $parsed -CurrentStamp $CurrentStamp)) {
        return @{ Exists = $true; Valid = $false; KeepIntact = $false; Sequence = [long]0; Parsed = $null; Path = $CandidatePath }
    }
    $seq = [long]0
    $seqProp = $parsed.PSObject.Properties['Sequence']
    if ($null -ne $seqProp -and ($seqProp.Value -is [int] -or $seqProp.Value -is [long])) {
        $seq = [long]$seqProp.Value
    }
    return @{ Exists = $true; Valid = $true; KeepIntact = $true; Sequence = $seq; Parsed = $parsed; Path = $CandidatePath }
}

<#
.SYNOPSIS
Returns a single-winner resolution pairing a valid journal candidate with an optional removable losing candidate.

.DESCRIPTION
Marks OtherCand as Loser only when it exists and KeepIntact is false so transiently locked or untrusted sibling journals are never deleted.

.PARAMETER WinnerCand
The validated winning journal candidate.

.PARAMETER OtherCand
The non-valid sibling journal candidate.
#>
function New-BridgeJournalSingleWinner {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an in-memory resolution hashtable without side effects.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)][hashtable]$WinnerCand,
        [Parameter(Mandatory)][hashtable]$OtherCand
    )
    $loser = if ($OtherCand.Exists -and -not $OtherCand.KeepIntact) { $OtherCand } else { $null }
    return @{ Winner = $WinnerCand; Loser = $loser }
}

<#
.SYNOPSIS
Selects the winning pending journal candidate and any removable losing candidate between primary and overflow journal paths.

.DESCRIPTION
Prefers the strictly higher monotonic Sequence when both primary and overflow journals are valid (breaking legacy 0-sequence ties toward .next), refuses stale .next fallback while a primary journal is flagged KeepIntact, and flags only stale or corrupt candidates for removal.

.PARAMETER PrimaryCand
Candidate inspection hashtable for the primary journal path.

.PARAMETER OverflowCand
Candidate inspection hashtable for the .next overflow journal path.
#>
function Select-BridgePendingJournalResolution {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)][hashtable]$PrimaryCand,
        [Parameter(Mandatory)][hashtable]$OverflowCand
    )
    if ($PrimaryCand.Valid -and $OverflowCand.Valid) {
        if ($PrimaryCand.Sequence -gt $OverflowCand.Sequence) {
            return @{ Winner = $PrimaryCand; Loser = $OverflowCand }
        }
        return @{ Winner = $OverflowCand; Loser = $PrimaryCand }
    }
    if ($PrimaryCand.Exists -and -not $PrimaryCand.Valid -and $PrimaryCand.KeepIntact) {
        return @{ Winner = $null; Loser = $null }
    }
    if ($OverflowCand.Valid) {
        return (New-BridgeJournalSingleWinner -WinnerCand $OverflowCand -OtherCand $PrimaryCand)
    }
    if ($PrimaryCand.Valid) {
        return (New-BridgeJournalSingleWinner -WinnerCand $PrimaryCand -OtherCand $OverflowCand)
    }
    return @{ Winner = $null; Loser = $null }
}

<#
.SYNOPSIS
Reads and validates a durable pending checkpoint journal file against ownership rules and the current snapshot stamp.

.DESCRIPTION
Preserves intact journals when the primary snapshot stamp is UNREADABLE or when a primary journal is transiently locked, compares monotonic sequence numbers across primary and .next overflow journals, advances PendingCheckpointSequence and records LastLoadedPendingSequence, and removes only confirmed stale or corrupt trusted journals.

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
    $script:LastLoadedPendingSequence = [long]-1
    if ($CurrentStamp -eq 'UNREADABLE') {
        return $null
    }
    $overflowPath = "$JournalPath.next"
    $primaryCand = Read-BridgePendingJournalCandidate -CandidatePath $JournalPath -CurrentStamp $CurrentStamp
    $overflowCand = Read-BridgePendingJournalCandidate -CandidatePath $overflowPath -CurrentStamp $CurrentStamp
    if (-not $primaryCand.Exists -and -not $overflowCand.Exists) {
        return $null
    }
    $resolution = Select-BridgePendingJournalResolution -PrimaryCand $primaryCand -OverflowCand $overflowCand
    if ($null -eq $resolution.Winner) {
        foreach ($cand in @($primaryCand, $overflowCand)) {
            if ($cand.Exists -and -not $cand.KeepIntact) {
                Remove-BridgeTrustedJournalFile -Path $cand.Path
            }
        }
        return $null
    }
    if ($null -ne $resolution.Loser) {
        Remove-BridgeTrustedJournalFile -Path $resolution.Loser.Path
    }
    $winnerSeq = [long]$resolution.Winner.Sequence
    $script:LastLoadedPendingSequence = $winnerSeq
    $script:PendingCheckpointSequence = [System.Math]::Max($script:PendingCheckpointSequence, $winnerSeq)
    $records = @($resolution.Winner.Parsed.Data)
    foreach ($item in $records) {
        if (-not ($item.PSObject.Properties.Name -contains 'ImageHash')) {
            $item | Add-Member -MemberType NoteProperty -Name 'ImageHash' -Value $null
        }
    }
    return $records
}

<#
.SYNOPSIS
Captures lock-safe filesystem metadata (LastWriteTimeUtc ticks and byte length) for a snapshot path.

.DESCRIPTION
Uses FileInfo stat attributes that remain readable even when another handle holds FileShare.None on Windows so UNREADABLE pending checkpoints can detect whether the underlying snapshot file was replaced before unlocking.

.PARAMETER Path
The canonical filesystem path of the primary snapshot file.
#>
function Get-BridgeSnapshotFileMeta {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path
    )
    $info = [System.IO.FileInfo]::new($Path)
    if (-not $info.Exists) {
        return 'MISSING'
    }
    return "$($info.LastWriteTimeUtc.Ticks):$($info.Length)"
}

<#
.SYNOPSIS
Computes the primary snapshot content stamp without throwing when the snapshot file is locked or temporarily unreadable.

.DESCRIPTION
Delegates to Get-BridgeSnapshotFileStamp and falls back to UNREADABLE with a warning on I/O failures so in-memory pending checkpoints survive locked primary snapshots.

.PARAMETER Path
The canonical filesystem path of the primary snapshot file.
#>
function Get-BridgePrimarySnapshotStampSafe {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path
    )
    $stampError = $null
    try {
        return (Get-BridgeSnapshotFileStamp -Path $Path)
    } catch {
        $stampError = $_
    }
    Write-Warning -Message "Failed to stamp primary snapshot '$Path': $($stampError.Exception.Message)" -WarningAction Continue
    return 'UNREADABLE'
}

<#
.SYNOPSIS
Saves an unpersisted post-delivery checkpoint in memory and to a durable journal so retries and restarts do not replay alerts.

.DESCRIPTION
Snapshots the current on-disk file stamp, stores copied bridge records in a bounded in-memory table keyed by canonical snapshot path, and persists a stamp-verified durable journal file.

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
    $stamp = Get-BridgePrimarySnapshotStampSafe -Path $key
    $existingPending = $null
    if ($stamp -eq 'UNREADABLE' -and $script:PendingCheckpointBySnapshot.TryGetValue($key, [ref]$existingPending) -and $existingPending.Stamp -ne 'UNREADABLE') {
        $stamp = $existingPending.Stamp
    }
    if ($script:PendingCheckpointBySnapshot.Count -ge 16 -and -not $script:PendingCheckpointBySnapshot.ContainsKey($key)) {
        $script:PendingCheckpointBySnapshot.Clear()
    }
    $copied = @($CheckpointState | ForEach-Object -Process { Copy-BridgeStateRecord -Record $_ })
    $journalPath = Get-BridgePendingCheckpointPath -ResolvedSnapshot $key -Configuration $Configuration
    $unreadableMeta = $null
    if ($stamp -ne 'UNREADABLE') {
        Write-BridgePendingCheckpointFile -JournalPath $journalPath -Stamp $stamp -CheckpointState $copied
        $journalStamp = Get-BridgeJournalFileStamp -Path $journalPath
        $savedSeq = $script:PendingCheckpointSequence
    } else {
        $unreadableMeta = Get-BridgeSnapshotFileMeta -Path $key
        $journalStamp = 'UNREADABLE'
        $savedSeq = [System.Math]::Max($script:PendingCheckpointSequence + 1L, [DateTime]::UtcNow.Ticks)
        $script:PendingCheckpointSequence = $savedSeq
    }
    $script:PendingCheckpointBySnapshot[$key] = @{
        Stamp          = $stamp
        JournalStamp   = $journalStamp
        Sequence       = $savedSeq
        UnreadableMeta = $unreadableMeta
        Data           = $copied
    }
}

<#
.SYNOPSIS
Removes any pending in-memory and durable checkpoint for a snapshot path after disk persistence succeeds.

.DESCRIPTION
Deletes the cached pending checkpoint entry and durable journal file for the canonical snapshot path once Export-BridgeStatusJson writes successfully.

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
    $null = $script:PendingCheckpointBySnapshot.Remove($key)
    $journalPath = Get-BridgePendingCheckpointPath -ResolvedSnapshot $key -Configuration $Configuration
    Remove-BridgePendingCheckpointFile -JournalPath $journalPath
}

<#
.SYNOPSIS
Clears pending checkpoints without propagating post-commit cleanup exceptions.

.DESCRIPTION
Wraps Clear-BridgePendingSnapshot in a try/catch with Write-Warning -WarningAction Continue so post-commit cleanup failures never abort multi-bridge update loops.

.PARAMETER ResolvedSnapshot
The resolved filesystem path of the snapshot file.

.PARAMETER Configuration
Optional BridgeWatcher configuration object supplying PendingCheckpointDirectory.
#>
function Clear-BridgePendingSnapshotSafe {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ResolvedSnapshot,
        [Parameter()][AllowNull()][PSCustomObject]$Configuration = $null
    )
    try {
        Clear-BridgePendingSnapshot -ResolvedSnapshot $ResolvedSnapshot -Configuration $Configuration
        return $true
    } catch {
        Write-Warning -Message "Snapshot saved to '$ResolvedSnapshot', but clearing its pending checkpoint failed: $($_.Exception.Message)" -WarningAction Continue
        return $false
    }
}

<#
.SYNOPSIS
Evaluates whether an in-memory pending checkpoint is valid and directly usable without consulting a durable journal.

.DESCRIPTION
Removes stale in-memory entries whose primary stamp or unlock metadata diverged, promotes UNREADABLE in-memory entries only when file metadata matches while still checking readable durable journals, and reports both primary validity and immediate usability.

.PARAMETER Key
The canonical snapshot path key in PendingCheckpointBySnapshot.

.PARAMETER Pending
The cached in-memory pending checkpoint hashtable.

.PARAMETER CurrentStamp
The current content stamp of the primary snapshot file.

.PARAMETER CurrentJournalStamp
The current composite content stamp of the durable journal files.

.PARAMETER CurrentMeta
Optional current filesystem metadata fingerprint for verifying UNREADABLE checkpoint promotion.
#>
function Get-BridgeInMemoryPendingSnapshot {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][hashtable]$Pending,
        [Parameter(Mandatory)][string]$CurrentStamp,
        [Parameter(Mandatory)][string]$CurrentJournalStamp,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$CurrentMeta = ''
    )
    $stampMatches = ($CurrentStamp -eq 'UNREADABLE') -or ($Pending.Stamp -eq 'UNREADABLE') -or ($CurrentStamp -eq $Pending.Stamp)
    if (-not $stampMatches) {
        $null = $script:PendingCheckpointBySnapshot.Remove($Key)
        return @{ PrimaryValid = $false; UseDirect = $false }
    }
    if ($Pending.Stamp -eq 'UNREADABLE' -and $CurrentStamp -ne 'UNREADABLE') {
        $savedMeta = if ($Pending.ContainsKey('UnreadableMeta')) { [string]$Pending.UnreadableMeta } else { '' }
        if (-not [string]::IsNullOrEmpty($savedMeta) -and $CurrentMeta -cne $savedMeta) {
            $null = $script:PendingCheckpointBySnapshot.Remove($Key)
            return @{ PrimaryValid = $false; UseDirect = $false }
        }
        $Pending.Stamp = $CurrentStamp
        $Pending.UnreadableMeta = $null
        return @{ PrimaryValid = $true; UseDirect = ($CurrentJournalStamp -in @('MISSING', 'UNREADABLE')) }
    }
    $journalUnchanged = ($CurrentStamp -eq 'UNREADABLE') -or ($CurrentJournalStamp -eq $Pending.JournalStamp) -or ($CurrentJournalStamp -in @('MISSING', 'UNREADABLE'))
    return @{ PrimaryValid = $true; UseDirect = $journalUnchanged }
}

<#
.SYNOPSIS
Reconciles a loaded durable journal snapshot against an in-memory pending checkpoint using monotonic sequence numbers.

.DESCRIPTION
Retains the in-memory pending checkpoint when it holds a sequence greater than or equal to the durable journal's sequence, otherwise caches deep copies of the durable records with a refreshed composite journal stamp.

.PARAMETER Key
The canonical snapshot path key in PendingCheckpointBySnapshot.

.PARAMETER JournalPath
The full path to the primary pending checkpoint journal file.

.PARAMETER CurrentStamp
The current content stamp of the primary snapshot file on disk.

.PARAMETER Durable
The validated records loaded from Read-BridgePendingCheckpointFile.

.PARAMETER DurableSequence
The monotonic sequence number recorded by the last real Read-BridgePendingCheckpointFile call, or -1 if unset.

.PARAMETER HasPrimaryValidPending
Indicates whether Pending holds a primary-valid in-memory checkpoint.

.PARAMETER Pending
Optional in-memory pending checkpoint hashtable.
#>
function Select-BridgeDurableOrMemorySnapshot {
    [CmdletBinding()]
    [OutputType([object[]])]
    param (
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string]$JournalPath,
        [Parameter(Mandatory)][string]$CurrentStamp,
        [Parameter(Mandatory)][object[]]$Durable,
        [Parameter(Mandatory)][long]$DurableSequence,
        [Parameter(Mandatory)][bool]$HasPrimaryValidPending,
        [Parameter()][AllowNull()][hashtable]$Pending = $null
    )
    $pendingSeq = if ($HasPrimaryValidPending -and $Pending.ContainsKey('Sequence')) { [long]$Pending.Sequence } else { [long]-1 }
    if ($HasPrimaryValidPending -and $DurableSequence -ge 0 -and $DurableSequence -le $pendingSeq) {
        return @($Pending.Data | ForEach-Object -Process { Copy-BridgeStateRecord -Record $_ })
    }
    $copied = @($Durable | ForEach-Object -Process { Copy-BridgeStateRecord -Record $_ })
    $refreshedJournalStamp = Get-BridgeJournalFileStamp -Path $JournalPath
    $storedSeq = [System.Math]::Max($DurableSequence, $script:PendingCheckpointSequence)
    $script:PendingCheckpointBySnapshot[$Key] = @{
        Stamp          = $CurrentStamp
        JournalStamp   = $refreshedJournalStamp
        Sequence       = $storedSeq
        UnreadableMeta = $null
        Data           = $copied
    }
    return @($copied | ForEach-Object -Process { Copy-BridgeStateRecord -Record $_ })
}

<#
.SYNOPSIS
Loads the previous bridge state from an intact pending checkpoint (memory or durable journal) or the on-disk snapshot file.

.DESCRIPTION
Returns deep-copied records from a primary-valid in-memory pending checkpoint, reloads strictly higher-sequence trusted durable journals when composite journal stamps change without rolling back newer in-memory checkpoints, and preserves durable journals while the primary snapshot is UNREADABLE.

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
    $activeJournalPath = Resolve-BridgeActiveJournalPath -JournalPath $journalPath
    $pending = $null
    $hasInMemPending = $script:PendingCheckpointBySnapshot.TryGetValue($key, [ref]$pending)
    if (-not $hasInMemPending -and -not [System.IO.File]::Exists($activeJournalPath) -and -not [System.IO.File]::Exists($journalPath)) {
        return (Read-BridgeDiskSnapshot -OutputFile $OutputFile -Configuration $Configuration)
    }
    $currentStamp = Get-BridgePrimarySnapshotStampSafe -Path $key
    $currentMeta = Get-BridgeSnapshotFileMeta -Path $key
    $currentJournalStamp = Get-BridgeJournalFileStamp -Path $journalPath
    $hasPrimaryValidPending = $false
    if ($hasInMemPending) {
        $inMemEval = Get-BridgeInMemoryPendingSnapshot -Key $key -Pending $pending -CurrentStamp $currentStamp -CurrentJournalStamp $currentJournalStamp -CurrentMeta $currentMeta
        $hasPrimaryValidPending = $inMemEval.PrimaryValid
        if ($inMemEval.UseDirect) {
            return @($pending.Data | ForEach-Object -Process { Copy-BridgeStateRecord -Record $_ })
        }
    }
    $script:LastLoadedPendingSequence = [long]-1
    $durable = Read-BridgePendingCheckpointFile -JournalPath $journalPath -CurrentStamp $currentStamp
    if ($null -ne $durable) {
        return (Select-BridgeDurableOrMemorySnapshot -Key $key -JournalPath $journalPath -CurrentStamp $currentStamp -Durable $durable -DurableSequence $script:LastLoadedPendingSequence -HasPrimaryValidPending $hasPrimaryValidPending -Pending $pending)
    }
    if ($hasPrimaryValidPending) {
        return @($pending.Data | ForEach-Object -Process { Copy-BridgeStateRecord -Record $_ })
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
    [OutputType([bool])]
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
        $notificationSuppressed = $false
        $notificationSplat.ApiKey = $ApiKey
        $notificationSplat.NotificationSuppressed = [ref]$notificationSuppressed
        Invoke-BridgeClosedNotification @notificationSplat
        return (-not $notificationSuppressed)
    } else {
        Invoke-BridgeOpenedNotification @notificationSplat
        return $true
    }
}

<#
.SYNOPSIS
Creates a shallow copy of either an IDictionary or PSObject bridge record, optionally removing one key.

.DESCRIPTION
Clones IDictionary entries into a new ordered hashtable and PSObjects via PSObject.Copy so callers never mutate the source record or drop dictionary keys.

.PARAMETER Record
The bridge state record to copy.

.PARAMETER ExcludeKey
Optional property or dictionary key name to omit from the copy.
#>
function Copy-BridgeStateRecord {
    [CmdletBinding()]
    [OutputType([object])]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][object]$Record,
        [Parameter()][AllowEmptyString()][string]$ExcludeKey = ''
    )
    if ($Record -is [System.Collections.IDictionary]) {
        $clone = [ordered]@{}
        foreach ($entryKey in ([System.Collections.IDictionary]$Record).Keys) {
            if ([string]::IsNullOrEmpty($ExcludeKey) -or $entryKey -ne $ExcludeKey) {
                $clone[$entryKey] = ([System.Collections.IDictionary]$Record).get_Item($entryKey)
            }
        }
        return $clone
    }
    if ($Record -is [System.Collections.Generic.IDictionary[string, object]]) {
        $clone = [ordered]@{}
        foreach ($kvp in ([System.Collections.Generic.IDictionary[string, object]]$Record)) {
            if ([string]::IsNullOrEmpty($ExcludeKey) -or $kvp.Key -ne $ExcludeKey) {
                $clone[$kvp.Key] = $kvp.Value
            }
        }
        return $clone
    }
    $copy = $Record.PSObject.Copy()
    if (-not [string]::IsNullOrEmpty($ExcludeKey)) {
        $copy.PSObject.Properties.Remove($ExcludeKey)
    }
    return $copy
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
        return (Copy-BridgeStateRecord -Record $PreviousRecord -ExcludeKey 'Observation')
    }
    return $PreviousRecord
}

<#
.SYNOPSIS
Partitions diff event state records into successfully notified entries and pending unnotified bridge names.

.DESCRIPTION
Builds a case-insensitive lookup of notified bridge records (preserving exact duplicate-name entries) and a case-insensitive set of unnotified bridge names.

.PARAMETER DiffEvents
Comparison diff events processed in the current poll.

.PARAMETER NotifiedBridgeNames
Bridge names whose notifications succeeded.
#>
function Get-BridgeNotifiedDiffState {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter()][AllowNull()][AllowEmptyCollection()][object[]]$DiffEvents = @(),
        [Parameter()][AllowNull()][AllowEmptyCollection()][string[]]$NotifiedBridgeNames = @()
    )
    $notifiedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($notifiedName in $NotifiedBridgeNames) {
        $null = $notifiedSet.Add($notifiedName)
    }
    $notifiedEntryByBridge = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $pendingSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($evt in $DiffEvents) {
        foreach ($info in @($evt.StateInfo)) {
            $infoName = [string]$info.GefyraName
            if ($notifiedSet.Contains($infoName)) {
                $notifiedEntryByBridge[$infoName] = $info
            } else {
                $null = $pendingSet.Add($infoName)
            }
        }
    }
    return @{
        NotifiedByBridge = $notifiedEntryByBridge
        PendingSet       = $pendingSet
    }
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
    $diffState = Get-BridgeNotifiedDiffState -DiffEvents $DiffEvents -NotifiedBridgeNames $NotifiedBridgeNames
    $notifiedEntryByBridge = $diffState.NotifiedByBridge
    $pendingSet = $diffState.PendingSet
    $unmappedStatuses = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $null = $unmappedStatuses.Add('Άγνωστη')
    $null = $unmappedStatuses.Add('Κλειστή')
    foreach ($entry in $CurrentState) {
        $entryName = [string]$entry.GefyraName
        if ($notifiedEntryByBridge.ContainsKey($entryName)) {
            $notifiedEntry = $notifiedEntryByBridge[$entryName]
            $hasStatus = $null -ne (Get-BridgeOptionalProperty -InputObject $notifiedEntry -PropertyName 'GefyraStatus')
            $persistedByBridge[$entryName] = if ($hasStatus) { $notifiedEntry } else { $entry }
        } elseif (-not $pendingSet.Contains($entryName)) {
            $entryStatus = Get-BridgeOptionalProperty -InputObject $entry -PropertyName 'GefyraStatus'
            if ($persistedByBridge.Contains($entryName) -and $null -ne $entryStatus -and $unmappedStatuses.Contains([string]$entryStatus)) {
                $persistedByBridge[$entryName] = Copy-BridgeStateRecord -Record $persistedByBridge[$entryName] -ExcludeKey 'Observation'
                continue
            }
            $persistedByBridge[$entryName] = $entry
        } elseif ($persistedByBridge.Contains($entryName)) {
            $persistedByBridge[$entryName] = Resolve-BridgePendingObservationReset -PreviousRecord $persistedByBridge[$entryName] -CurrentRecord $entry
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
        if (-not $DeferredOpenings.ContainsKey($entry.GefyraName)) {
            $entry
            continue
        }
        if ($entry.GefyraStatus -ne $Configuration.Statuses.Open) {
            Copy-BridgeStateRecord -Record $DeferredOpenings[$entry.GefyraName] -ExcludeKey 'Observation'
            continue
        }
        $saved = Copy-BridgeStateRecord -Record $DeferredOpenings[$entry.GefyraName]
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
        if ($saved -is [System.Collections.IDictionary]) {
            $saved['Observation'] = $observation
        } else {
            $saved.PSObject.Properties.Add([System.Management.Automation.PSNoteProperty]::new('Observation', $observation))
        }
        $saved
    }
}

<#
.SYNOPSIS
Safely reads a non-negative integer ConsecutiveOpenCount from a bridge record's Observation property.

.DESCRIPTION
Returns 0 when Observation is absent or ConsecutiveOpenCount is not an int or long value, avoiding uncaught cast exceptions on malformed snapshot payloads.

.PARAMETER Record
The bridge snapshot record to inspect.
#>
function Get-BridgeSafeObservationCount {
    [CmdletBinding()]
    [OutputType([int])]
    param (
        [Parameter(Mandatory)][object]$Record
    )
    $obs = Get-BridgeOptionalProperty -InputObject $Record -PropertyName 'Observation'
    if ($null -eq $obs) {
        return 0
    }
    $rawCount = Get-BridgeOptionalProperty -InputObject $obs -PropertyName 'ConsecutiveOpenCount'
    if ($rawCount -is [int] -or $rawCount -is [long]) {
        return [int][System.Math]::Min([long][int]::MaxValue, [System.Math]::Max(0L, [long]$rawCount))
    }
    return 0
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
        $prevCounts[[string]$item.GefyraName] = Get-BridgeSafeObservationCount -Record $item
    }
    foreach ($curr in $CandidateState) {
        $currCount = Get-BridgeSafeObservationCount -Record $curr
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
    $failureExport = Export-BridgeStatusJson -Data $failureCheckpoint -Path $OutputFile -Configuration $Configuration -Confirm:$false
    if (-not $failureExport.Success) {
        Save-BridgePendingSnapshot -ResolvedSnapshot $ResolvedSnapshot -CheckpointState $failureCheckpoint -Configuration $Configuration
    } else {
        $writtenProp = $failureExport.PSObject.Properties['Written']
        if ($null -eq $writtenProp -or [bool]$writtenProp.Value) {
            $null = Clear-BridgePendingSnapshotSafe -ResolvedSnapshot $ResolvedSnapshot -Configuration $Configuration
        }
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
        $writtenProp = $ExportResult.PSObject.Properties['Written']
        $wasWritten = ($null -eq $writtenProp) -or [bool]$writtenProp.Value
        $alreadyCleared = ($null -ne $script:PendingClearedByLastExport) -and ($script:PendingClearedByLastExport -ceq $ResolvedSnapshot)
        $script:PendingClearedByLastExport = $null
        if ($wasWritten -and -not $alreadyCleared) {
            $null = Clear-BridgePendingSnapshotSafe -ResolvedSnapshot $ResolvedSnapshot -Configuration $Configuration
        }
    }
    Assert-BridgeSnapshotExport -ExportResult $ExportResult -OutputFile $OutputFile -Cmdlet $Cmdlet
}

<#
.SYNOPSIS
Resolves the effective WhatIfPreference across explicit -WhatIf parameters and caller script or local scopes.

.DESCRIPTION
Honors an explicit -WhatIf binding first and otherwise reads the caller's WhatIfPreference variable via PSCmdlet.GetVariableValue so module commands do not ignore non-global WhatIfPreference assignments.

.PARAMETER Cmdlet
The active PSCmdlet instance.

.PARAMETER BoundParameters
The caller's PSBoundParameters dictionary.
#>
function Resolve-BridgeWhatIfPreference {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][System.Management.Automation.PSCmdlet]$Cmdlet,
        [Parameter(Mandatory)][System.Collections.IDictionary]$BoundParameters
    )
    if ($BoundParameters.ContainsKey('WhatIf')) {
        return [bool]$BoundParameters['WhatIf']
    }
    return [bool]$Cmdlet.GetVariableValue('WhatIfPreference')
}

<#
.SYNOPSIS
Resolves the effective ConfirmPreference across explicit -Confirm parameters and caller script or local scopes.

.DESCRIPTION
Honors an explicit -Confirm binding first and otherwise reads the caller's ConfirmPreference variable via PSCmdlet.GetVariableValue so module commands do not ignore non-global ConfirmPreference assignments.

.PARAMETER Cmdlet
The active PSCmdlet instance.

.PARAMETER BoundParameters
The caller's PSBoundParameters dictionary.
#>
function Resolve-BridgeConfirmPreference {
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ConfirmImpact])]
    param (
        [Parameter(Mandatory)][System.Management.Automation.PSCmdlet]$Cmdlet,
        [Parameter(Mandatory)][System.Collections.IDictionary]$BoundParameters
    )
    if ($BoundParameters.ContainsKey('Confirm')) {
        if ([bool]$BoundParameters['Confirm']) {
            return [System.Management.Automation.ConfirmImpact]::Low
        }
        return [System.Management.Automation.ConfirmImpact]::None
    }
    $callerPref = $Cmdlet.GetVariableValue('ConfirmPreference', [System.Management.Automation.ConfirmImpact]::High)
    return [System.Management.Automation.ConfirmImpact]$callerPref
}

<#
.SYNOPSIS
Records newly notified bridge names and persists the merged per-event checkpoint snapshot.

.DESCRIPTION
Appends StateInfo bridge names to NotifiedBridgeNames, merges the partial alert snapshot, exports it to OutputFile, and updates pending checkpoints via Confirm-BridgeSnapshotExport.

.PARAMETER DiffEvent
The delivered diff event.

.PARAMETER PreviousState
The prior snapshot records.

.PARAMETER SnapshotCurrent
The current snapshot records including any deferred observations.

.PARAMETER DiffEvents
All diff events computed for the current poll.

.PARAMETER NotifiedBridgeNames
The mutable list of bridge names already notified during this poll.

.PARAMETER OutputFile
The target JSON snapshot file path.

.PARAMETER ResolvedSnapshot
The canonical filesystem path of the snapshot file.

.PARAMETER Configuration
The BridgeWatcher configuration object.

.PARAMETER Cmdlet
The active PSCmdlet instance.
#>
function Invoke-BridgeDiffEventCheckpoint {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][PSCustomObject]$DiffEvent,
        [Parameter()][AllowEmptyCollection()][object[]]$PreviousState = @(),
        [Parameter(Mandatory)][object[]]$SnapshotCurrent,
        [Parameter()][AllowEmptyCollection()][object[]]$DiffEvents = @(),
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$NotifiedBridgeNames,
        [Parameter(Mandatory)][string]$OutputFile,
        [Parameter(Mandatory)][string]$ResolvedSnapshot,
        [Parameter(Mandatory)][PSCustomObject]$Configuration,
        [Parameter(Mandatory)][System.Management.Automation.PSCmdlet]$Cmdlet
    )
    foreach ($stateEntry in @($DiffEvent.StateInfo)) {
        $NotifiedBridgeNames.Add([string]$stateEntry.GefyraName)
    }
    $snapshotSplat = @{
        PreviousState       = $PreviousState
        CurrentState        = $SnapshotCurrent
        DiffEvents          = @($DiffEvents)
        NotifiedBridgeNames = $NotifiedBridgeNames.ToArray()
    }
    $checkpointState = @(Resolve-BridgeAlertSnapshot @snapshotSplat)
    $script:PendingClearedByLastExport = $null
    $checkpointResult = Export-BridgeStatusJson -Data $checkpointState -Path $OutputFile -Configuration $Configuration -Confirm:$false
    $confirmCheckpointSplat = @{
        ExportResult     = $checkpointResult
        OutputFile       = $OutputFile
        ResolvedSnapshot = $ResolvedSnapshot
        CheckpointState  = $checkpointState
        Configuration    = $Configuration
        Cmdlet           = $Cmdlet
    }
    Confirm-BridgeSnapshotExport @confirmCheckpointSplat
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
        $WhatIfPreference = Resolve-BridgeWhatIfPreference -Cmdlet $PSCmdlet -BoundParameters $PSBoundParameters
        $ConfirmPreference = Resolve-BridgeConfirmPreference -Cmdlet $PSCmdlet -BoundParameters $PSBoundParameters
        if (-not $PSCmdlet.ShouldProcess('BridgeWatcher', 'Update status and send notifications')) {
            return (Get-BridgeStatus -Configuration $Configuration)
        }
        $resolvedSnapshot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputFile)
        if ([string]::IsNullOrEmpty([System.IO.Path]::GetFileName($resolvedSnapshot))) {
            throw [System.IO.IOException]::new("Snapshot path '$OutputFile' must specify a file path rather than a directory.")
        }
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
            $rawCurrentState = Get-BridgeStatus -Configuration $Configuration
            $currentState = Select-BridgeNormalizedRecordList -Records (Get-BridgeNonNullRecordList -Items $rawCurrentState) -Configuration $Configuration

            $snapshotCurrent = $currentState
            $deferredOpenings = @{}
            $invokeSplat = @{
                PreviousState    = $previousState
                CurrentState     = $currentState
                Configuration    = $Configuration
                DeferredOpenings = $deferredOpenings
            }
            $diffEvents = Invoke-BridgeStatusComparison @invokeSplat
            if ($deferredOpenings.Count -gt 0) {
                $snapshotCurrent = @(Resolve-BridgeDeferredSnapshot -CurrentState $currentState -DeferredOpenings $deferredOpenings -Configuration $Configuration)
            }
            $notifiedBridgeNames = [System.Collections.Generic.List[string]]::new()
            $notificationFailures = [System.Collections.Generic.List[object]]::new()
            foreach ($diffEvent in $diffEvents) {
                $deliverySplat = @{
                    DiffEvent     = $diffEvent
                    ApiKey        = $ApiKey
                    PoUserKey     = $PoUserKey
                    PoApiKey      = $PoApiKey
                    Configuration = $Configuration
                }
                try {
                    $delivered = Invoke-BridgeDiffEventDelivery @deliverySplat
                } catch {
                    $notificationFailures.Add($_)
                    continue
                }
                if (-not $delivered) {
                    continue
                }

                $checkpointSplat = @{
                    DiffEvent           = $diffEvent
                    PreviousState       = $previousState
                    SnapshotCurrent     = $snapshotCurrent
                    DiffEvents          = @($diffEvents)
                    NotifiedBridgeNames = $notifiedBridgeNames
                    OutputFile          = $OutputFile
                    ResolvedSnapshot    = $resolvedSnapshot
                    Configuration       = $Configuration
                    Cmdlet              = $PSCmdlet
                }
                Invoke-BridgeDiffEventCheckpoint @checkpointSplat
            }
            if ($notificationFailures.Count -gt 0) {
                $failureSnapshotSplat = @{
                    PreviousState    = $previousState
                    SnapshotCurrent  = $snapshotCurrent
                    DiffEvents       = @($diffEvents)
                    NotifiedCount    = $notifiedBridgeNames.Count
                    OutputFile       = $OutputFile
                    ResolvedSnapshot = $resolvedSnapshot
                    Configuration    = $Configuration
                }
                Save-BridgeFailureObservationSnapshot @failureSnapshotSplat
                $PSCmdlet.ThrowTerminatingError($notificationFailures[0])
            }

            if ($notifiedBridgeNames.Count -eq 0) {
                $finalSnapshot = @(Resolve-BridgeAlertSnapshot -PreviousState $previousState -CurrentState $snapshotCurrent -DiffEvents @($diffEvents) -NotifiedBridgeNames @())
                $exportBridgeStatusJsonSplat = @{
                    Data          = $finalSnapshot
                    Path          = $OutputFile
                    Configuration = $Configuration
                }
                $script:PendingClearedByLastExport = $null
                $exportResult = Export-BridgeStatusJson @exportBridgeStatusJsonSplat -Confirm:$false
                $confirmFinalSplat = @{
                    ExportResult     = $exportResult
                    OutputFile       = $OutputFile
                    ResolvedSnapshot = $resolvedSnapshot
                    CheckpointState  = $finalSnapshot
                    Configuration    = $Configuration
                    Cmdlet           = $PSCmdlet
                }
                Confirm-BridgeSnapshotExport @confirmFinalSplat
            }
            $writeBridgeLogSplat.Message = 'Finished comparison and saved snapshot.'
            Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration -WarningPrefix 'Update completion log write failed'
            return $snapshotCurrent
        } finally {
            if ($null -ne $lockStream) {
                $lockStream.Dispose()
            }
            Exit-BridgeLogBatch
        }
    }
}
