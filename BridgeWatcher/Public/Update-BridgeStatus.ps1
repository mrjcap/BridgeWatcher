$snapshotPathComparers = @{
    $true  = [System.StringComparer]::OrdinalIgnoreCase
    $false = [System.StringComparer]::Ordinal
}
$isWindowsPlatform = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
$script:PendingCheckpointBySnapshot = [System.Collections.Generic.Dictionary[string, hashtable]]::new($snapshotPathComparers[$isWindowsPlatform])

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
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $digest = ([System.BitConverter]::ToString($sha256.ComputeHash($bytes)) -replace '-')
        return "$($info.LastWriteTimeUtc.Ticks):$($info.Length):$digest"
    } finally {
        $sha256.Dispose()
    }
}

<#
.SYNOPSIS
Computes the deterministic durable pending checkpoint file path for a snapshot path.

.DESCRIPTION
Hashes the canonical snapshot path with SHA-256 (case-insensitive on Windows, case-sensitive on Unix) to place its pending checkpoint journal under the system temporary directory.

.PARAMETER ResolvedSnapshot
The canonical filesystem path of the snapshot file.
#>
function Get-BridgePendingCheckpointPath {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ResolvedSnapshot
    )
    $key = [System.IO.Path]::GetFullPath($ResolvedSnapshot)
    $isWin = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
    $normalizedKey = @{
        $true  = $key.ToLowerInvariant()
        $false = $key
    }[$isWin]
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($normalizedKey)
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $digest = ([System.BitConverter]::ToString($sha256.ComputeHash($bytes)) -replace '-')
        return [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), 'BridgeWatcherPending', "$digest.pending.json")
    } finally {
        $sha256.Dispose()
    }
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
    if (Test-Path -LiteralPath $JournalPath) {
        Remove-Item -LiteralPath $JournalPath -Force -ErrorAction SilentlyContinue
    }
}

<#
.SYNOPSIS
Atomically persists a stamp-verified pending checkpoint journal to disk.

.DESCRIPTION
Writes the snapshot stamp and delivered checkpoint records to a temporary file and moves it into place so process restarts after snapshot write failures do not replay alerts.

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
        }
        $payload = [PSCustomObject]@{
            Stamp = $Stamp
            Data  = @($CheckpointState)
        }
        $json = ConvertTo-Json -InputObject $payload -Depth 10 -Compress
        Set-Content -LiteralPath $tmpPath -Value $json -Encoding utf8BOM -Force -ErrorAction Stop
        Move-Item -LiteralPath $tmpPath -Destination $JournalPath -Force -ErrorAction Stop
    } catch {
        $journalError = $_
    } finally {
        if (Test-Path -LiteralPath $tmpPath) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
    }
    if ($null -ne $journalError) {
        Write-Warning -Message "Failed to persist durable pending checkpoint '$JournalPath': $($journalError.Exception.Message)"
    }
}

<#
.SYNOPSIS
Reads and validates a durable pending checkpoint journal file against the current snapshot stamp.

.DESCRIPTION
Returns the saved bridge records when the journal exists, parses cleanly, and matches CurrentStamp; otherwise removes stale or corrupt journal files and returns $null.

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
    $parseError = $null
    $parsed = $null
    try {
        $raw = Get-Content -LiteralPath $JournalPath -Raw -Encoding utf8BOM -ErrorAction Stop
        $parsed = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
    } catch {
        $parseError = $_
    }
    if ($null -ne $parseError -or $null -eq $parsed -or $parsed.Stamp -ne $CurrentStamp -or $null -eq $parsed.Data) {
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
Saves an unpersisted post-delivery checkpoint in memory and to a durable journal so retries and restarts do not replay alerts.

.DESCRIPTION
Snapshots the current on-disk file stamp, stores copied bridge records in a bounded in-memory table keyed by canonical snapshot path, and persists a stamp-verified durable journal file.

.PARAMETER ResolvedSnapshot
The resolved filesystem path of the snapshot file.

.PARAMETER CheckpointState
The bridge records already delivered that failed to persist to disk.
#>
function Save-BridgePendingSnapshot {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ResolvedSnapshot,
        [Parameter(Mandatory)][ValidateNotNull()][object[]]$CheckpointState
    )
    $key = [System.IO.Path]::GetFullPath($ResolvedSnapshot)
    $stamp = Get-BridgeSnapshotFileStamp -Path $key
    if ($script:PendingCheckpointBySnapshot.Count -ge 16 -and -not $script:PendingCheckpointBySnapshot.ContainsKey($key)) {
        $script:PendingCheckpointBySnapshot.Clear()
    }
    $copied = @($CheckpointState | ForEach-Object -Process { $_.PSObject.Copy() })
    $script:PendingCheckpointBySnapshot[$key] = @{
        Stamp = $stamp
        Data  = $copied
    }
    $journalPath = Get-BridgePendingCheckpointPath -ResolvedSnapshot $key
    Write-BridgePendingCheckpointFile -JournalPath $journalPath -Stamp $stamp -CheckpointState $copied
}

<#
.SYNOPSIS
Removes any pending in-memory and durable checkpoint for a snapshot path after disk persistence succeeds.

.DESCRIPTION
Deletes the cached pending checkpoint entry and durable journal file for the canonical snapshot path once Export-BridgeStatusJson writes successfully.

.PARAMETER ResolvedSnapshot
The resolved filesystem path of the snapshot file.
#>
function Clear-BridgePendingSnapshot {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ResolvedSnapshot
    )
    $key = [System.IO.Path]::GetFullPath($ResolvedSnapshot)
    $null = $script:PendingCheckpointBySnapshot.Remove($key)
    $journalPath = Get-BridgePendingCheckpointPath -ResolvedSnapshot $key
    Remove-BridgePendingCheckpointFile -JournalPath $journalPath
}

<#
.SYNOPSIS
Loads the previous bridge state from an intact pending checkpoint (memory or durable journal) or the on-disk snapshot file.

.DESCRIPTION
Returns copied records from the in-memory pending checkpoint or durable journal file when the snapshot file on disk is unchanged since the failed write; otherwise clears stale entries and reads from OutputFile.

.PARAMETER OutputFile
The caller-supplied snapshot path passed to Test-Path and Get-BridgePreviousStatus.

.PARAMETER ResolvedSnapshot
The resolved filesystem path used as the pending checkpoint key.

.PARAMETER Configuration
The BridgeWatcher configuration object.
#>
function Resolve-BridgePreviousSnapshot {
    [CmdletBinding()]
    [OutputType([object[]])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$OutputFile,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ResolvedSnapshot,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )
    $key = [System.IO.Path]::GetFullPath($ResolvedSnapshot)
    $journalPath = Get-BridgePendingCheckpointPath -ResolvedSnapshot $key
    $currentStamp = Get-BridgeSnapshotFileStamp -Path $key
    $pending = $null
    if ($script:PendingCheckpointBySnapshot.TryGetValue($key, [ref]$pending)) {
        if ($currentStamp -eq $pending.Stamp) {
            return @($pending.Data | ForEach-Object -Process { $_.PSObject.Copy() })
        }
        $null = $script:PendingCheckpointBySnapshot.Remove($key)
        Remove-BridgePendingCheckpointFile -JournalPath $journalPath
    }
    $durable = Read-BridgePendingCheckpointFile -JournalPath $journalPath -CurrentStamp $currentStamp
    if ($null -ne $durable) {
        $copied = @($durable | ForEach-Object -Process { $_.PSObject.Copy() })
        $script:PendingCheckpointBySnapshot[$key] = @{
            Stamp = $currentStamp
            Data  = $copied
        }
        return @($copied | ForEach-Object -Process { $_.PSObject.Copy() })
    }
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
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$ExportResult,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$OutputFile,
        [Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.PSCmdlet]$Cmdlet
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
    $pendingBridgeNames = @(
        $DiffEvents |
            ForEach-Object -Process { @($_.StateInfo) } |
            ForEach-Object -Process { $_.GefyraName } |
            Where-Object -FilterScript { $_ -notin $NotifiedBridgeNames }
    )
    foreach ($entry in $CurrentState) {
        if ($entry.GefyraName -notin $pendingBridgeNames) {
            $persistedByBridge[$entry.GefyraName] = $entry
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
            $saved | Add-Member -NotePropertyName Observation -NotePropertyValue $observation -Force
            $saved
        } else {
            $entry
        }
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
        if (-not $PSCmdlet.ShouldProcess('BridgeWatcher', 'Update status and send notifications')) {
            return (Get-BridgeStatus -Configuration $Configuration)
        }
        $resolvedSnapshot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputFile)
        $snapshotDir = [System.IO.Path]::GetDirectoryName($resolvedSnapshot)
        if (-not [string]::IsNullOrEmpty($snapshotDir) -and -not [System.IO.Directory]::Exists($snapshotDir)) {
            $null = [System.IO.Directory]::CreateDirectory($snapshotDir)
        }
        $lockStream = $null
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
            $notificationFailures = @()
            foreach ($diffEvent in $diffEvents) {
                $deliverySplat = @{
                    DiffEvent     = $diffEvent
                    ApiKey        = $ApiKey
                    PoUserKey     = $PoUserKey
                    PoApiKey      = $PoApiKey
                    Configuration = $Configuration
                }
                try {
                    Invoke-BridgeDiffEventDelivery @deliverySplat
                } catch {
                    $notificationFailures += $_
                    continue
                }

                $eventBridgeNames = [string[]]@($diffEvent.StateInfo | ForEach-Object -Process { [string]$_.GefyraName })
                $notifiedBridgeNames.AddRange($eventBridgeNames)
                $snapshotSplat = @{
                    PreviousState       = $previousState
                    CurrentState        = $snapshotCurrent
                    DiffEvents          = @($diffEvents)
                    NotifiedBridgeNames = $notifiedBridgeNames.ToArray()
                }
                $checkpointState = @(Resolve-BridgeAlertSnapshot @snapshotSplat)
                $checkpointResult = Export-BridgeStatusJson -Data $checkpointState -Path $OutputFile -Configuration $Configuration
                if (-not $checkpointResult.Success) {
                    Save-BridgePendingSnapshot -ResolvedSnapshot $resolvedSnapshot -CheckpointState $checkpointState
                } else {
                    Clear-BridgePendingSnapshot -ResolvedSnapshot $resolvedSnapshot
                }
                Assert-BridgeSnapshotExport -ExportResult $checkpointResult -OutputFile $OutputFile -Cmdlet $PSCmdlet
            }
            if ($notificationFailures.Count -gt 0) {
                $PSCmdlet.ThrowTerminatingError($notificationFailures[0])
            }

            if ($notifiedBridgeNames.Count -eq 0) {
                $exportBridgeStatusJsonSplat = @{
                    Data          = $snapshotCurrent
                    Path          = $OutputFile
                    Configuration = $Configuration
                }
                $exportResult = Export-BridgeStatusJson @exportBridgeStatusJsonSplat
                Assert-BridgeSnapshotExport -ExportResult $exportResult -OutputFile $OutputFile -Cmdlet $PSCmdlet
                Clear-BridgePendingSnapshot -ResolvedSnapshot $resolvedSnapshot
            }
            $writeBridgeLogSplat.Message = 'Finished comparison and saved snapshot.'
            Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration -WarningPrefix 'Update completion log write failed'
            return $snapshotCurrent
        } finally {
            if ($null -ne $lockStream) {
                $lockStream.Dispose()
            }
        }
    }
}
