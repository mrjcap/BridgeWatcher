<#
    .SYNOPSIS
    Checks whether a bridge record defines the specified property or key.

    .DESCRIPTION
    Inspects either an IDictionary or a PSObject to determine whether the named property exists on the bridge record.

    .PARAMETER InputObject
    The bridge record to inspect.

    .PARAMETER PropertyName
    The property or dictionary key name to look up.
    #>
function Test-BridgeRecordHasProperty {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][object]$InputObject,
        [Parameter(Mandatory)][string]$PropertyName
    )
    if ($InputObject -is [System.Collections.IDictionary]) {
        return $InputObject.Contains($PropertyName)
    }
    return ($null -ne $InputObject.PSObject.Properties[$PropertyName])
}

<#
    .SYNOPSIS
    Αντιγράφει ιδιότητες OCR από την προηγούμενη στην τρέχουσα εγγραφή γέφυρας.

    .DESCRIPTION
    Συμπληρώνει κενές ιδιότητες OCR στην τρέχουσα εγγραφή γέφυρας από την προηγούμενη.

    .PARAMETER PreviousBridge
    Η προηγούμενη εγγραφή γέφυρας.

    .PARAMETER CurrentBridge
    Η τρέχουσα εγγραφή γέφυρας.

    .PARAMETER PropertyNames
    Τα ονόματα των ιδιοτήτων προς αντιγραφή.
    #>
function Copy-BridgePreviousOcrProperty {
    [CmdletBinding()]
    param (
        [Parameter()][AllowNull()][object]$PreviousBridge,
        [Parameter()][AllowNull()][object]$CurrentBridge,
        [Parameter(Mandatory)][string[]]$PropertyNames
    )
    if (-not $PreviousBridge -or -not $CurrentBridge) {
        return
    }
    foreach ($prop in $PropertyNames) {
        $prevVal = Get-BridgeOptionalProperty -InputObject $PreviousBridge -PropertyName $prop
        $currVal = Get-BridgeOptionalProperty -InputObject $CurrentBridge -PropertyName $prop
        if ($null -ne $prevVal -and [string]::IsNullOrEmpty([string]$currVal)) {
            if ($CurrentBridge -is [System.Collections.IDictionary]) {
                $CurrentBridge[$prop] = $prevVal
            } else {
                $CurrentBridge | Add-Member -MemberType NoteProperty -Name $prop -Value $prevVal -Force
            }
        }
    }
}

<#
    .SYNOPSIS
    Υπολογίζει τις ακατέργαστες διαφορές μεταξύ προηγούμενης και τρέχουσας κατάστασης.

    .DESCRIPTION
    Επιστρέφει τα αποτελέσματα σύγκρισης για την πρώτη εκτέλεση ή μέσω Compare-Object.

    .PARAMETER PreviousStateArray
    Ο πίνακας προηγούμενων καταστάσεων.

    .PARAMETER CurrentStateArray
    Ο πίνακας τρεχουσών καταστάσεων.

    .PARAMETER Configuration
    Το αντικείμενο διαμόρφωσης.
    #>
function Get-BridgeRawComparisonDiff {
    [CmdletBinding()]
    [OutputType([object[]])]
    param (
        [Parameter()][AllowEmptyCollection()][object[]]$PreviousStateArray = @(),
        [Parameter(Mandatory)][object[]]$CurrentStateArray,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )
    if ($PreviousStateArray.Count -eq 0) {
        return @($CurrentStateArray | ForEach-Object -Process {
            [PSCustomObject]@{
                GefyraName    = $_.GefyraName
                GefyraStatus  = $_.GefyraStatus
                ImageUrl      = (Get-BridgeOptionalProperty -InputObject $_ -PropertyName 'ImageUrl')
                ImageHash     = (Get-BridgeOptionalProperty -InputObject $_ -PropertyName 'ImageHash')
                SideIndicator = '=>'
            }
        })
    }

    $scheduledStatus = $Configuration.Statuses.ClosedWithSchedule
    $imageProperty = {
        $hasHashProperty = Test-BridgeRecordHasProperty -InputObject $_ -PropertyName 'ImageHash'
        if ($_.GefyraStatus -eq $scheduledStatus -and $hasHashProperty) {
            $hash = Get-BridgeOptionalProperty -InputObject $_ -PropertyName 'ImageHash'
            if (-not [string]::IsNullOrEmpty([string]$hash)) { $hash }
        } else {
            Get-BridgeOptionalProperty -InputObject $_ -PropertyName 'ImageUrl'
        }
    }
    $compareSplat = @{
        ReferenceObject  = $PreviousStateArray
        DifferenceObject = $CurrentStateArray
        Property         = @('GefyraName', 'GefyraStatus', $imageProperty)
        IncludeEqual     = $true
    }
    return @(Compare-Object @compareSplat)
}

<#
    .SYNOPSIS
    Carries the previous schedule lower bound into MinimumTo on an updated closure snapshot.

    .DESCRIPTION
    Preserves the prior verified To (or existing MinimumTo) in MinimumTo on CurrentBridge
    so a failed-OCR update cannot lose the known lower bound without stamping stale To.

    .PARAMETER PreviousBridge
    The previous bridge state record.

    .PARAMETER CurrentBridge
    The current bridge state record to update with MinimumTo.
    #>
function Copy-BridgePreviousScheduleBound {
    [CmdletBinding()]
    param (
        [Parameter()][object]$PreviousBridge,
        [Parameter()][object]$CurrentBridge
    )
    $previousBound = Get-BridgeOptionalProperty -InputObject $PreviousBridge -PropertyName 'To'
    if ([string]::IsNullOrEmpty([string]$previousBound)) {
        $previousBound = Get-BridgeOptionalProperty -InputObject $PreviousBridge -PropertyName 'MinimumTo'
    }
    if (-not [string]::IsNullOrEmpty([string]$previousBound)) {
        if ($CurrentBridge -is [System.Collections.IDictionary]) {
            $CurrentBridge['MinimumTo'] = $previousBound
        } else {
            $CurrentBridge | Add-Member -MemberType NoteProperty -Name 'MinimumTo' -Value $previousBound -Force
        }
    }
}

<#
    .SYNOPSIS
    Ελέγχει αν μια αλλαγή κατάστασης γέφυρας απαιτεί αποστολή ειδοποίησης.

    .DESCRIPTION
    Αξιολογεί το SideIndicator, συμπληρώνει ιδιότητες OCR όταν δεν υπάρχει ουσιαστική αλλαγή,
    και επιστρέφει $true μόνο όταν πρέπει να παραχθεί γεγονός αλλαγής.

    .PARAMETER Change
    Το αντικείμενο διαφοράς προς έλεγχο.

    .PARAMETER PreviousStateArray
    Ο πίνακας προηγούμενων καταστάσεων.

    .PARAMETER CurrentStateArray
    Ο πίνακας τρεχουσών καταστάσεων.

    .PARAMETER Configuration
    Το αντικείμενο διαμόρφωσης.
    #>
function Test-BridgeChangeIsActionable {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][object]$Change,
        [Parameter()][AllowEmptyCollection()][object[]]$PreviousStateArray = @(),
        [Parameter(Mandatory)][object[]]$CurrentStateArray,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )
    $logSplat = @{
        Level = 'Verbose'
        Stage = 'Ανάλυση'
    }
    $prevBridge = $PreviousStateArray | Where-Object -FilterScript { $_.GefyraName -eq $Change.GefyraName } | Select-Object -First 1
    $currentBridge = $CurrentStateArray | Where-Object -FilterScript { $_.GefyraName -eq $Change.GefyraName } | Select-Object -First 1
    $ocrProps = @('ScheduleState', 'From', 'To', 'MinimumTo', 'ClosedFor', 'OpensIn', 'Note1', 'Note2', 'ImageHash', 'FallbackNotifiedImageHash')

    if ($Change.SideIndicator -eq '==') {
        $logSplat.Message = "Καμία ουσιαστική αλλαγή στην $($Change.GefyraName)."
        Write-BridgeLogSafe @logSplat -Configuration $Configuration -WarningPrefix 'Comparison unchanged log write failed'
        Copy-BridgePreviousOcrProperty -PreviousBridge $prevBridge -CurrentBridge $currentBridge -PropertyNames $ocrProps
        return $false
    }

    if ($Change.SideIndicator -ne '=>') {
        return $false
    }

    if (-not $prevBridge -or $prevBridge.GefyraStatus -ne $Change.GefyraStatus) {
        return $true
    }

    if ($Change.GefyraStatus -ne $Configuration.Statuses.ClosedWithSchedule) {
        $logSplat.Message = "Καμία ουσιαστική αλλαγή στην $($Change.GefyraName)."
        Write-BridgeLogSafe @logSplat -Configuration $Configuration -WarningPrefix 'Comparison unchanged log write failed'
        return $false
    }

    $currentHasHashProperty = ($null -ne $currentBridge) -and (Test-BridgeRecordHasProperty -InputObject $currentBridge -PropertyName 'ImageHash')
    $currentHash = Get-BridgeOptionalProperty -InputObject $currentBridge -PropertyName 'ImageHash'
    $missingCurrentHash = $currentHasHashProperty -and [string]::IsNullOrEmpty([string]$currentHash)
    $prevUrl = Get-BridgeOptionalProperty -InputObject $prevBridge -PropertyName 'ImageUrl'
    $currUrl = Get-BridgeOptionalProperty -InputObject $currentBridge -PropertyName 'ImageUrl'
    $unchangedLegacyUrl = (-not $currentHasHashProperty) -and ($currUrl -eq $prevUrl)
    if ($missingCurrentHash -or $unchangedLegacyUrl) {
        $logSplat.Message = "Αποτυχία λήψης νέου hash. Επαναχρησιμοποίηση προηγούμενου hash για την $($Change.GefyraName)."
        Write-BridgeLogSafe @logSplat -Configuration $Configuration -WarningPrefix 'Comparison hash reuse log write failed'
        Copy-BridgePreviousOcrProperty -PreviousBridge $prevBridge -CurrentBridge $currentBridge -PropertyNames $ocrProps
        return $false
    }

    $previousFallback = Get-BridgeOptionalProperty -InputObject $prevBridge -PropertyName 'FallbackNotifiedImageHash'
    $currentImageHash = Get-BridgeOptionalProperty -InputObject $currentBridge -PropertyName 'ImageHash'
    if ($previousFallback -and $previousFallback -eq $currentImageHash) {
        Copy-BridgePreviousOcrProperty -PreviousBridge $prevBridge -CurrentBridge $currentBridge -PropertyNames 'FallbackNotifiedImageHash'
    }
    Copy-BridgePreviousScheduleBound -PreviousBridge $prevBridge -CurrentBridge $currentBridge

    $logSplat.Message = "Εντοπίστηκε ενημέρωση του προγράμματος κλεισίματος για την $($Change.GefyraName)."
    Write-BridgeLogSafe @logSplat -Configuration $Configuration -WarningPrefix 'Comparison schedule update log write failed'
    return $true
}

<#
    .SYNOPSIS
    Checks whether the current bridge record represents a clean open webpage without any schedule image.

    .DESCRIPTION
    Verifies that the image path changed from the prior closure notice to image-bridge-open-no-schedule.php and that no stray schedule image remains in the same panel.

    .PARAMETER PreviousBridge
    The saved bridge state for the scheduled closure.

    .PARAMETER CurrentBridge
    The latest bridge state from the current poll.
#>
function Test-BridgeCleanOpenPage {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][object]$PreviousBridge,
        [Parameter(Mandatory)][object]$CurrentBridge
    )
    $previousPath = (Get-BridgeOptionalProperty -InputObject $PreviousBridge -PropertyName 'ImageUrl') -replace '[?#].*$', ''
    $currentPath = (Get-BridgeOptionalProperty -InputObject $CurrentBridge -PropertyName 'ImageUrl') -replace '[?#].*$', ''
    return [bool](
        $previousPath -and
        $currentPath -ne $previousPath -and
        $currentPath -match '(?:^|/)image-bridge-open-no-schedule\.php$' -and
        -not (Get-BridgeOptionalProperty -InputObject $CurrentBridge -PropertyName 'HasScheduleImage')
    )
}

<#
    .SYNOPSIS
    Resolves an observation timestamp to a UTC DateTime, falling back to current UTC time when absent or unparseable.

    .DESCRIPTION
    Converts a DateTimeOffset, DateTime, or roundtrip ISO timestamp string into UTC so post-end reopening checks evaluate against when the webpage was observed rather than a later wall clock.

    .PARAMETER ReferenceTimestamp
    The observation timestamp from the current bridge record, if present.
#>
function Get-BridgeReferenceUtcTime {
    [CmdletBinding()]
    [OutputType([datetime])]
    param (
        [Parameter()][AllowNull()][object]$ReferenceTimestamp = $null
    )
    if ($ReferenceTimestamp -is [datetimeoffset]) {
        return $ReferenceTimestamp.UtcDateTime
    }
    if ($ReferenceTimestamp -is [datetime]) {
        return $ReferenceTimestamp.ToUniversalTime()
    }
    $parsedOffset = [datetimeoffset]::MinValue
    if ($ReferenceTimestamp -is [string] -and [datetimeoffset]::TryParse($ReferenceTimestamp, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsedOffset)) {
        return $parsedOffset.UtcDateTime
    }
    return (Get-Date).ToUniversalTime()
}

<#
    .SYNOPSIS
    Evaluates whether a strict dd/MM/yyyy HH:mm schedule timestamp is valid and in the past.

    .DESCRIPTION
    Parses TimestampText in the configured bridge time zones using the later UTC instant for ambiguous autumn DST times and rejecting invalid spring-forward gaps.

    .PARAMETER TimestampText
    The candidate schedule end timestamp string.

    .PARAMETER Configuration
    The configuration containing the bridge time zone IDs.

    .PARAMETER ReferenceTimestamp
    Optional observation timestamp used instead of wall-clock UTC time.
#>
function Test-BridgeTimestampPassed {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter()][AllowNull()][object]$TimestampText,
        [Parameter(Mandatory)][PSCustomObject]$Configuration,
        [Parameter()][AllowNull()][object]$ReferenceTimestamp = $null
    )
    $end = [datetime]::MinValue
    if ($TimestampText -isnot [string] -or -not [datetime]::TryParseExact($TimestampText, 'dd/MM/yyyy HH:mm',
            [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$end)) {
        return [PSCustomObject]@{ Valid = $false; Passed = $false }
    }
    $referenceUtc = Get-BridgeReferenceUtcTime -ReferenceTimestamp $ReferenceTimestamp
    $timezoneIds = $Configuration.Defaults.TimezoneIds
    if (-not $timezoneIds) { $timezoneIds = @('GTB Standard Time', 'Europe/Athens') }
    foreach ($id in $timezoneIds) {
        try {
            $zone = [TimeZoneInfo]::FindSystemTimeZoneById($id)
        } catch {
            Write-Verbose -Message "Cannot resolve configured time zone '$id': $_"
            continue
        }
        if ($zone.IsInvalidTime($end)) {
            return [PSCustomObject]@{ Valid = $true; Passed = $false }
        }
        $endUtc = if ($zone.IsAmbiguousTime($end)) {
            $offset = $zone.GetAmbiguousTimeOffsets($end) | Sort-Object | Select-Object -First 1
            [datetimeoffset]::new($end, $offset).UtcDateTime
        } else {
            [TimeZoneInfo]::ConvertTimeToUtc($end, $zone)
        }
        return [PSCustomObject]@{ Valid = $true; Passed = ($endUtc -lt $referenceUtc) }
    }
    return [PSCustomObject]@{ Valid = $true; Passed = $false }
}

<#
    .SYNOPSIS
    Reads the consecutive clean open poll count recorded on a deferred bridge record.

    .DESCRIPTION
    Returns the non-negative ConsecutiveOpenCount stored inside Observation when its status matches ExpectedStatus, or 0 otherwise.

    .PARAMETER Bridge
    The saved bridge record to inspect.

    .PARAMETER ExpectedStatus
    The expected open status string for matching prior observations.
#>
function Get-BridgeOpenObservationCount {
    [CmdletBinding()]
    [OutputType([int])]
    param (
        [Parameter(Mandatory)][object]$Bridge,
        [Parameter()][AllowNull()][string]$ExpectedStatus
    )
    $observation = Get-BridgeOptionalProperty -InputObject $Bridge -PropertyName 'Observation'
    if ($null -eq $observation -or (Get-BridgeOptionalProperty -InputObject $observation -PropertyName 'Status') -ne $ExpectedStatus) {
        return 0
    }
    $rawCount = Get-BridgeOptionalProperty -InputObject $observation -PropertyName 'ConsecutiveOpenCount'
    if ($rawCount -is [int] -or $rawCount -is [long]) {
        return [Math]::Max(0, [int]$rawCount)
    }
    return 0
}

<#
    .SYNOPSIS
    Resolves a positive confirmation poll threshold from configuration defaults.

    .DESCRIPTION
    Reads the named integer threshold from Configuration.Defaults and falls back to Fallback when absent.

    .PARAMETER Configuration
    The BridgeWatcher configuration object.

    .PARAMETER PropertyName
    The Defaults property name holding the confirmation poll count.

    .PARAMETER Fallback
    The default poll threshold used when the property is not defined.
#>
function Get-BridgeReopenConfirmPollCount {
    [CmdletBinding()]
    [OutputType([int])]
    param (
        [Parameter()][AllowNull()][object]$Configuration,
        [Parameter(Mandatory)][string]$PropertyName,
        [Parameter(Mandatory)][int]$Fallback
    )
    $defaults = Get-BridgeOptionalProperty -InputObject $Configuration -PropertyName 'Defaults'
    $configured = Get-BridgeOptionalProperty -InputObject $defaults -PropertyName $PropertyName
    if ($configured -is [int] -or $configured -is [long]) {
        return [Math]::Max(1, [int]$configured)
    }
    return $Fallback
}

<#
    .SYNOPSIS
    Checks whether a scheduled closure's page is cleanly open and any saved end-time bound has passed.

    .DESCRIPTION
    Returns true when the page is cleanly open and either a valid saved To has passed, or To is unreadable and any lower-bound MinimumTo is absent or has passed.

    .PARAMETER PreviousBridge
    The saved bridge state for the scheduled closure.

    .PARAMETER CurrentBridge
    The latest bridge state from the current poll.

    .PARAMETER Configuration
    The configuration containing the bridge time zone IDs.
#>
function Test-BridgeOpeningTimeBoundPassed {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][object]$PreviousBridge,
        [Parameter(Mandatory)][object]$CurrentBridge,
        [Parameter(Mandatory)][PSCustomObject]$Configuration
    )
    if (-not (Test-BridgeCleanOpenPage -PreviousBridge $PreviousBridge -CurrentBridge $CurrentBridge)) {
        return $false
    }
    $observedTimestamp = Get-BridgeOptionalProperty -InputObject $CurrentBridge -PropertyName 'Timestamp'
    $savedTo = Get-BridgeOptionalProperty -InputObject $PreviousBridge -PropertyName 'To'
    $toCheck = Test-BridgeTimestampPassed -TimestampText $savedTo -Configuration $Configuration -ReferenceTimestamp $observedTimestamp
    if ($toCheck.Valid) {
        return $toCheck.Passed
    }
    $minimumTo = Get-BridgeOptionalProperty -InputObject $PreviousBridge -PropertyName 'MinimumTo'
    $minCheck = Test-BridgeTimestampPassed -TimestampText $minimumTo -Configuration $Configuration -ReferenceTimestamp $observedTimestamp
    return (-not $minCheck.Valid -or $minCheck.Passed)
}

<#
    .SYNOPSIS
    Checks whether a scheduled bridge closure has ended.

    .DESCRIPTION
    Confirms that the schedule image was replaced by the open placeholder, any saved To or MinimumTo bound has passed in the bridge's time zone, and enough consecutive clean open observations have accumulated.

    .PARAMETER PreviousBridge
    The saved bridge state that contains the closure schedule.

    .PARAMETER CurrentBridge
    The latest bridge state and image.

    .PARAMETER Configuration
    The configuration containing the bridge time zone IDs and confirmation poll thresholds.
#>
function Test-BridgeScheduledOpening {
    param($PreviousBridge, $CurrentBridge, $Configuration)

    if (-not (Test-BridgeOpeningTimeBoundPassed -PreviousBridge $PreviousBridge -CurrentBridge $CurrentBridge -Configuration $Configuration)) {
        return $false
    }
    $savedTo = Get-BridgeOptionalProperty -InputObject $PreviousBridge -PropertyName 'To'
    $toCheck = Test-BridgeTimestampPassed -TimestampText $savedTo -Configuration $Configuration
    $thresholdProperty = if ($toCheck.Valid) { 'ScheduledReopenConfirmPolls' } else { 'UnreadableScheduleReopenPolls' }
    $fallbackPolls = if ($toCheck.Valid) { 2 } else { 3 }
    $confirmPolls = Get-BridgeReopenConfirmPollCount -Configuration $Configuration -PropertyName $thresholdProperty -Fallback $fallbackPolls
    $prevCount = Get-BridgeOpenObservationCount -Bridge $PreviousBridge -ExpectedStatus $CurrentBridge.GefyraStatus
    return (($prevCount + 1) -ge $confirmPolls)
}

<#
    .SYNOPSIS
    Συγκρίνει τις λίστες καταστάσεων γεφυρών και επιστρέφει γεγονότα διαφορών.

    .DESCRIPTION
    Η Invoke-BridgeStatusComparison συγκρίνει την προηγούμενη και την τρέχουσα
    κατάσταση γεφυρών, εμπλουτίζει τα δεδομένα με πληροφορίες από το προηγούμενο
    ιστορικό και παράγει αντικείμενα diff events για τις αλλαγές κατάστασης.

    .PARAMETER PreviousState
    Η προηγούμενη λίστα καταστάσεων.

    .PARAMETER CurrentState
    Η τρέχουσα λίστα καταστάσεων.

    .PARAMETER Configuration
    Αντικείμενο διαμόρφωσης με ρυθμίσεις, statuses και URLs.

    .PARAMETER DeferredOpenings
    Optional table populated with previous records for deferred openings, keyed by bridge name.

    .OUTPUTS
    [PSCustomObject[]]

    .EXAMPLE
    $config = New-BridgeConfiguration
    $prev = Get-BridgePreviousStatus -InputFile 'C:\Logs\status.json' -Configuration $config
    $curr = Get-BridgeStatus -Configuration $config
    Invoke-BridgeStatusComparison -PreviousState $prev -CurrentState $curr -Configuration $config

    .NOTES
    Reads the clock for scheduled openings and does not write a snapshot or send notifications.
    #>
function Invoke-BridgeStatusComparison {
    [CmdletBinding()]
    [OutputType([PSCustomObject[]])]
    param (
        [Parameter()]
        [AllowNull()]
        [AllowEmptyCollection()]
        [object]$PreviousState = @(),

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [object]$CurrentState,

        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [PSCustomObject]$Configuration,

        [Parameter()]
        [ValidateNotNull()]
        [hashtable]$DeferredOpenings = @{}
    )
    try {
        $previousStateArray = @($PreviousState | Where-Object -FilterScript { $null -ne $_ })
        $currentStateArray = @($CurrentState | Where-Object -FilterScript { $null -ne $_ })

        $diffEvents = @()
        $diff = Get-BridgeRawComparisonDiff -PreviousStateArray $previousStateArray -CurrentStateArray $currentStateArray -Configuration $Configuration

        $closedStatuses = @(
            $Configuration.Statuses.ClosedForMaintenance,
            $Configuration.Statuses.ClosedWithSchedule,
            $Configuration.Statuses.PermanentlyClosed
        )

        $handlerMap = @{}
        foreach ($status in $closedStatuses) {
            $handlerMap["$status|=>"] = 'Closed'
        }
        $handlerMap["$($Configuration.Statuses.Open)|=>"] = 'Opened'

        foreach ($change in $diff) {
            $writeBridgeLogSplat = @{
                Level   = 'Verbose'
                Stage   = 'Ανάλυση'
                Message = "🌉 $($change.GefyraName) ➜ $($change.GefyraStatus) ($($change.SideIndicator))"
            }
            Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration -WarningPrefix 'Comparison diff log write failed'

            $actionableSplat = @{
                Change             = $change
                PreviousStateArray = $previousStateArray
                CurrentStateArray  = $currentStateArray
                Configuration      = $Configuration
            }
            if (-not (Test-BridgeChangeIsActionable @actionableSplat)) {
                continue
            }

            $key = "$($change.GefyraStatus)|$($change.SideIndicator)"
            if (-not $handlerMap.ContainsKey($key)) {
                $writeBridgeLogSplat = @{
                    Stage   = 'Σφάλμα'
                    Message = "❓ Άγνωστο combo: $key"
                    Level   = 'Warning'
                }
                Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration -WarningPrefix 'Unknown status combo log write failed'
                continue
            }

            $type = $handlerMap[$key]
            $changedBridgeState = Resolve-BridgeStateForChange -Change $change -PreviousState $previousStateArray -CurrentState $currentStateArray
            if ($changedBridgeState.Count -eq 0) { continue }

            if ($type -eq 'Opened') {
                $saved = $previousStateArray | Where-Object -Property GefyraName -EQ -Value $change.GefyraName | Select-Object -First 1
                if ($saved -and $saved.GefyraStatus -eq $Configuration.Statuses.ClosedWithSchedule -and
                    -not (Test-BridgeScheduledOpening -PreviousBridge $saved -CurrentBridge $changedBridgeState[0] -Configuration $Configuration)) {
                    $DeferredOpenings[$change.GefyraName] = $saved
                    continue
                }
            }
            $diffEvents += [PSCustomObject]@{
                BridgeName = $change.GefyraName
                Status     = $change.GefyraStatus
                Type       = $type
                StateInfo  = $changedBridgeState
            }
        }
        return $diffEvents
    } catch {
        $writeBridgeLogSplat = @{
            Level         = 'Warning'
            Stage         = 'Σφάλμα'
            Message       = "❌ $($_.Exception.Message)"
            WarningPrefix = 'Status comparison error log write failed'
        }
        Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration
        throw
    }
}
