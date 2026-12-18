$script:BridgeComparisonOcrProps = [string[]]@('ScheduleState', 'From', 'To', 'MinimumTo', 'ClosedFor', 'OpensIn', 'Note1', 'Note2', 'ImageHash', 'FallbackNotifiedImageHash')
$script:BridgeComparisonOcrPropSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$script:BridgeComparisonOcrProps, [System.StringComparer]::OrdinalIgnoreCase)
$script:BridgeComparisonTzCache = [System.Collections.Generic.Dictionary[string, System.TimeZoneInfo]]::new([System.StringComparer]::Ordinal)
$script:BridgeCleanOpenPathRegex = [regex]::new('(?i)(?:^|/)image-bridge-open-no-schedule\.php$', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:BridgeUrlQueryChars = [char[]]@('?', '#')

<#
.SYNOPSIS
Returns the first bridge record whose GefyraName matches the requested name.

.DESCRIPTION
Scans Records directly with a foreach loop to avoid Where-Object pipeline overhead during status comparison.
When PreferredStatus is supplied, prefers a record matching both GefyraName and GefyraStatus before falling back to the first matching name.

.PARAMETER Records
The collection of bridge records to search.

.PARAMETER Name
The bridge name to match.

.PARAMETER PreferredStatus
Optional GefyraStatus value to prefer when duplicate records share GefyraName.
#>
function Find-BridgeRecordByName {
    param (
        [object[]]$Records = @(),
        [string]$Name,
        [string]$PreferredStatus = ''
    )

    $fallback = $null
    foreach ($record in $Records) {
        if ($record.GefyraName -ne $Name) {
            continue
        }
        if ([string]::IsNullOrEmpty($PreferredStatus) -or $record.GefyraStatus -eq $PreferredStatus) {
            return $record
        }
        if ($null -eq $fallback) {
            $fallback = $record
        }
    }
    return $fallback
}

<#
.SYNOPSIS
Filters null elements from a bridge state input collection into an object array.

.DESCRIPTION
Materializes non-null items using a direct List loop instead of a Where-Object pipeline.

.PARAMETER Items
The raw bridge state input object or collection.
#>
function Get-BridgeNonNullRecordList {
    param (
        [object]$Items = @()
    )

    if ($null -eq $Items) {
        return ,@()
    }
    if ($Items -is [System.Collections.IDictionary] -or $Items -is [System.Collections.Generic.IDictionary[string, object]]) {
        $single = [object[]]::new(1)
        $single[0] = $Items
        return ,$single
    }
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Items)) {
        if ($null -ne $item) {
            $list.Add($item)
        }
    }
    return ,$list.ToArray()
}

<#
.SYNOPSIS
Computes the comparison identity key for a bridge status record.

.DESCRIPTION
Combines GefyraName, GefyraStatus, and either ImageHash (for scheduled closures defining ImageHash) or ImageUrl into a single composite comparison key matching Compare-Object semantics.

.PARAMETER Record
The bridge status record to inspect.

.PARAMETER ScheduledStatus
The localized ClosedWithSchedule status string.
#>
function Get-BridgeComparisonIdentityKey {
    param (
        [object]$Record,
        [string]$ScheduledStatus
    )

    $imagePart = ''
    if ($Record.GefyraStatus -eq $ScheduledStatus -and (Test-BridgeRecordHasProperty -InputObject $Record -PropertyName 'ImageHash')) {
        $hash = Get-BridgeOptionalProperty -InputObject $Record -PropertyName 'ImageHash'
        if (-not [string]::IsNullOrEmpty([string]$hash)) {
            $imagePart = [string]$hash
        }
    } else {
        $urlVal = Get-BridgeOptionalProperty -InputObject $Record -PropertyName 'ImageUrl'
        if ($null -ne $urlVal) {
            $imagePart = [string]$urlVal
        }
    }
    return "$($Record.GefyraName)`0$($Record.GefyraStatus)`0$imagePart"
}

<#
.SYNOPSIS
Checks case-insensitively whether a non-generic IDictionary contains a string key without throwing on incompatible comparers.

.DESCRIPTION
Tests exact key membership first while catching InvalidOperationException and ArgumentException from SortedList or typed dictionaries, then falls back to an OrdinalIgnoreCase scan of string keys.

.PARAMETER Dictionary
The IDictionary instance to inspect.

.PARAMETER PropertyName
The key name to look up.
#>
function Test-BridgeDictionaryHasKey {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][System.Collections.IDictionary]$Dictionary,
        [Parameter(Mandatory)][string]$PropertyName
    )

    $hasExact = $false
    try {
        $hasExact = ([System.Collections.IDictionary]$Dictionary).Contains($PropertyName)
    } catch [System.InvalidOperationException], [System.ArgumentException] {
        $hasExact = $false
    }
    if ($hasExact) {
        return $true
    }
    foreach ($dictKey in ([System.Collections.IDictionary]$Dictionary).Keys) {
        if ($dictKey -is [string] -and [string]::Equals($dictKey, $PropertyName, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

<#
.SYNOPSIS
Checks case-insensitively whether a generic IDictionary[string, object] contains a key.

.DESCRIPTION
Checks exact key membership via ContainsKey and falls back to an OrdinalIgnoreCase key scan so ExpandoObject and case-sensitive generic dictionaries behave consistently.

.PARAMETER Dictionary
The generic string-keyed dictionary to inspect.

.PARAMETER PropertyName
The key name to look up.
#>
function Test-BridgeGenericDictionaryHasKey {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][System.Collections.Generic.IDictionary[string, object]]$Dictionary,
        [Parameter(Mandatory)][string]$PropertyName
    )

    if (([System.Collections.Generic.IDictionary[string, object]]$Dictionary).ContainsKey($PropertyName)) {
        return $true
    }
    foreach ($kvp in ([System.Collections.Generic.IDictionary[string, object]]$Dictionary)) {
        if ([string]::Equals($kvp.Key, $PropertyName, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

<#
    .SYNOPSIS
    Checks whether a bridge record defines the specified property or key.

    .DESCRIPTION
    Inspects an IDictionary, generic IDictionary[string, object], or PSObject to determine whether the named property exists on the bridge record without throwing on typed comparers.

    .PARAMETER InputObject
    The bridge record to inspect.

    .PARAMETER PropertyName
    The property or dictionary key name to look up.
    #>
function Test-BridgeRecordHasProperty {
    param (
        [object]$InputObject,
        [string]$PropertyName
    )
    if ($InputObject -is [System.Collections.IDictionary]) {
        return (Test-BridgeDictionaryHasKey -Dictionary $InputObject -PropertyName $PropertyName)
    }
    if ($InputObject -is [System.Collections.Generic.IDictionary[string, object]]) {
        return (Test-BridgeGenericDictionaryHasKey -Dictionary $InputObject -PropertyName $PropertyName)
    }
    return ($null -ne $InputObject.PSObject.Properties[$PropertyName])
}

<#
.SYNOPSIS
Sets a property or key value on an IDictionary, generic IDictionary[string, object], or PSObject record.

.DESCRIPTION
Writes directly via interface indexer for dictionary records or adds a PSNoteProperty for PSObjects so ExpandoObject, Hashtable, and PSCustomObject records update uniformly.

.PARAMETER Target
The bridge record to mutate in memory.

.PARAMETER PropertyName
The property or dictionary key name to assign.

.PARAMETER Value
The value to store.
#>
function Set-BridgeComparisonRecordProperty {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Updates an in-memory bridge status record without external side effects.')]
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][object]$Target,
        [Parameter(Mandatory)][string]$PropertyName,
        [Parameter()][AllowNull()][object]$Value
    )

    if ($Target -is [System.Collections.IDictionary]) {
        ([System.Collections.IDictionary]$Target).set_Item($PropertyName, $Value)
    } elseif ($Target -is [System.Collections.Generic.IDictionary[string, object]]) {
        ([System.Collections.Generic.IDictionary[string, object]]$Target).set_Item($PropertyName, $Value)
    } else {
        $Target.PSObject.Properties.Add([System.Management.Automation.PSNoteProperty]::new($PropertyName, $Value))
    }
}

<#
.SYNOPSIS
Copies a property value onto Target only when Target does not already hold a non-empty value for that property.

.DESCRIPTION
Handles IDictionary, generic IDictionary[string, object], and PSObject targets without pipeline or Add-Member overhead.

.PARAMETER Target
The destination bridge record to update.

.PARAMETER PropertyName
The property or dictionary key name to populate.

.PARAMETER Value
The non-null source value to copy when missing.
#>
function Copy-BridgePropertyIfEmpty {
    param (
        [object]$Target,
        [string]$PropertyName,
        [object]$Value
    )

    $currVal = Get-BridgeOptionalProperty -InputObject $Target -PropertyName $PropertyName
    if ([string]::IsNullOrEmpty([string]$currVal)) {
        Set-BridgeComparisonRecordProperty -Target $Target -PropertyName $PropertyName -Value $Value
    }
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
    param (
        [object]$PreviousBridge,
        [object]$CurrentBridge,
        [string[]]$PropertyNames
    )
    if (-not $PreviousBridge -or -not $CurrentBridge) {
        return
    }
    $isDictLike = ($PreviousBridge -is [System.Collections.IDictionary]) -or ($PreviousBridge -is [System.Collections.Generic.IDictionary[string, object]])
    if (-not $isDictLike -and [object]::ReferenceEquals($PropertyNames, $script:BridgeComparisonOcrProps)) {
        foreach ($p in $PreviousBridge.PSObject.Properties) {
            if ($null -ne $p.Value -and $script:BridgeComparisonOcrPropSet.Contains($p.Name)) {
                Copy-BridgePropertyIfEmpty -Target $CurrentBridge -PropertyName $p.Name -Value $p.Value
            }
        }
        return
    }
    foreach ($prop in $PropertyNames) {
        $prevVal = Get-BridgeOptionalProperty -InputObject $PreviousBridge -PropertyName $prop
        if ($null -ne $prevVal) {
            Copy-BridgePropertyIfEmpty -Target $CurrentBridge -PropertyName $prop -Value $prevVal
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
    param (
        [object[]]$PreviousStateArray = @(),
        [object[]]$CurrentStateArray,
        [PSCustomObject]$Configuration
    )
    if ($PreviousStateArray.Count -eq 0) {
        $coldDiff = [System.Collections.Generic.List[object]]::new($CurrentStateArray.Count)
        foreach ($item in $CurrentStateArray) {
            $coldDiff.Add([PSCustomObject]@{
                GefyraName    = $item.GefyraName
                GefyraStatus  = $item.GefyraStatus
                ImageUrl      = (Get-BridgeOptionalProperty -InputObject $item -PropertyName 'ImageUrl')
                ImageHash     = (Get-BridgeOptionalProperty -InputObject $item -PropertyName 'ImageHash')
                SideIndicator = '=>'
                SourceRecord  = $item
            })
        }
        return ,$coldDiff.ToArray()
    }

    $scheduledStatus = $Configuration.Statuses.ClosedWithSchedule
    $prevCounts = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $prevKeys = [string[]]::new($PreviousStateArray.Count)
    for ($i = 0; $i -lt $PreviousStateArray.Count; $i++) {
        $key = Get-BridgeComparisonIdentityKey -Record $PreviousStateArray[$i] -ScheduledStatus $scheduledStatus
        $prevKeys[$i] = $key
        $existing = 0
        $null = $prevCounts.TryGetValue($key, [ref]$existing)
        $prevCounts[$key] = $existing + 1
    }

    $results = [System.Collections.Generic.List[object]]::new($PreviousStateArray.Count + $CurrentStateArray.Count)
    $matchedCount = 0
    foreach ($item in $CurrentStateArray) {
        $key = Get-BridgeComparisonIdentityKey -Record $item -ScheduledStatus $scheduledStatus
        $remaining = 0
        if ($prevCounts.TryGetValue($key, [ref]$remaining) -and $remaining -gt 0) {
            $prevCounts[$key] = $remaining - 1
            $matchedCount++
            $indicator = '=='
        } else {
            $indicator = '=>'
        }
        $results.Add([PSCustomObject]@{
            GefyraName    = $item.GefyraName
            GefyraStatus  = $item.GefyraStatus
            SideIndicator = $indicator
            SourceRecord  = $item
        })
    }

    if ($matchedCount -eq $PreviousStateArray.Count) {
        return ,$results.ToArray()
    }
    for ($i = 0; $i -lt $PreviousStateArray.Count; $i++) {
        $key = $prevKeys[$i]
        $remaining = 0
        if ($prevCounts.TryGetValue($key, [ref]$remaining) -and $remaining -gt 0) {
            $prevCounts[$key] = $remaining - 1
            $prevItem = $PreviousStateArray[$i]
            $results.Add([PSCustomObject]@{
                GefyraName    = $prevItem.GefyraName
                GefyraStatus  = $prevItem.GefyraStatus
                SideIndicator = '<='
            })
        }
    }
    return ,$results.ToArray()
}

<#
    .SYNOPSIS
    Deduplicates bridge state records by GefyraName using a deterministic status priority rank.

    .DESCRIPTION
    Ensures duplicate GefyraName entries in PreviousState yield identical comparison and deferral decisions regardless of input array order, preferring more severe closure statuses over Open or Unknown.

    .PARAMETER Records
    The non-null bridge record list to normalize.

    .PARAMETER Configuration
    The BridgeWatcher configuration object supplying status strings.
#>
function Select-BridgeNormalizedRecordList {
    [CmdletBinding()]
    [OutputType([object[]])]
    param (
        [Parameter()][AllowEmptyCollection()][object[]]$Records = @(),
        [Parameter(Mandatory)][PSCustomObject]$Configuration
    )

    if ($Records.Count -le 1) {
        return ,$Records
    }
    $rankByStatus = @{
        [string]$Configuration.Statuses.PermanentlyClosed    = 5
        [string]$Configuration.Statuses.ClosedForMaintenance = 4
        [string]$Configuration.Statuses.ClosedWithSchedule   = 3
        [string]$Configuration.Statuses.Closed               = 2
        [string]$Configuration.Statuses.Open                 = 1
    }
    $bestByBridge = [ordered]@{}
    foreach ($rec in $Records) {
        $name = [string]$rec.GefyraName
        $recRank = 0
        if ($rankByStatus.ContainsKey([string]$rec.GefyraStatus)) {
            $recRank = $rankByStatus[[string]$rec.GefyraStatus]
        }
        if (-not $bestByBridge.Contains($name)) {
            $bestByBridge[$name] = @{ Record = $rec; Rank = $recRank }
        } elseif ($recRank -gt $bestByBridge[$name].Rank) {
            $bestByBridge[$name] = @{ Record = $rec; Rank = $recRank }
        }
    }
    $normalized = [System.Collections.Generic.List[object]]::new($bestByBridge.Count)
    foreach ($entry in $bestByBridge.Values) {
        $normalized.Add($entry.Record)
    }
    return ,$normalized.ToArray()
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
        Set-BridgeComparisonRecordProperty -Target $CurrentBridge -PropertyName 'MinimumTo' -Value $previousBound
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
    param (
        [object]$Change,
        [object[]]$PreviousStateArray = @(),
        [object[]]$CurrentStateArray,
        [PSCustomObject]$Configuration
    )
    if ($Change.SideIndicator -ne '==' -and $Change.SideIndicator -ne '=>') {
        return $false
    }
    $prevBridge = Find-BridgeRecordByName -Records $PreviousStateArray -Name $Change.GefyraName
    $sourceRecord = Get-BridgeOptionalProperty -InputObject $Change -PropertyName 'SourceRecord'
    $currentBridge = if ($null -ne $sourceRecord) {
        $sourceRecord
    } else {
        Find-BridgeRecordByName -Records $CurrentStateArray -Name $Change.GefyraName -PreferredStatus $Change.GefyraStatus
    }
    $ocrProps = $script:BridgeComparisonOcrProps

    if ($Change.SideIndicator -eq '==') {
        Write-BridgeLogSafe -Level 'Verbose' -Stage 'Ανάλυση' -Message "Καμία ουσιαστική αλλαγή στην $($Change.GefyraName)." -Configuration $Configuration -WarningPrefix 'Comparison unchanged log write failed'
        Copy-BridgePreviousOcrProperty -PreviousBridge $prevBridge -CurrentBridge $currentBridge -PropertyNames $ocrProps
        return $false
    }

    if (-not $prevBridge -or $prevBridge.GefyraStatus -ne $Change.GefyraStatus) {
        return $true
    }

    if ($Change.GefyraStatus -ne $Configuration.Statuses.ClosedWithSchedule) {
        Write-BridgeLogSafe -Level 'Verbose' -Stage 'Ανάλυση' -Message "Καμία ουσιαστική αλλαγή στην $($Change.GefyraName)." -Configuration $Configuration -WarningPrefix 'Comparison unchanged log write failed'
        return $false
    }

    $currentHasHashProperty = ($null -ne $currentBridge) -and (Test-BridgeRecordHasProperty -InputObject $currentBridge -PropertyName 'ImageHash')
    $currentHash = Get-BridgeOptionalProperty -InputObject $currentBridge -PropertyName 'ImageHash'
    $missingCurrentHash = $currentHasHashProperty -and [string]::IsNullOrEmpty([string]$currentHash)
    $prevUrl = Get-BridgeOptionalProperty -InputObject $prevBridge -PropertyName 'ImageUrl'
    $currUrl = Get-BridgeOptionalProperty -InputObject $currentBridge -PropertyName 'ImageUrl'
    $unchangedLegacyUrl = (-not $currentHasHashProperty) -and ($currUrl -eq $prevUrl)
    if ($missingCurrentHash -or $unchangedLegacyUrl) {
        Write-BridgeLogSafe -Level 'Verbose' -Stage 'Ανάλυση' -Message "Αποτυχία λήψης νέου hash. Επαναχρησιμοποίηση προηγούμενου hash για την $($Change.GefyraName)." -Configuration $Configuration -WarningPrefix 'Comparison hash reuse log write failed'
        Copy-BridgePreviousOcrProperty -PreviousBridge $prevBridge -CurrentBridge $currentBridge -PropertyNames $ocrProps
        return $false
    }

    $previousFallback = Get-BridgeOptionalProperty -InputObject $prevBridge -PropertyName 'FallbackNotifiedImageHash'
    $currentImageHash = Get-BridgeOptionalProperty -InputObject $currentBridge -PropertyName 'ImageHash'
    if ($previousFallback -and $previousFallback -eq $currentImageHash) {
        Copy-BridgePreviousOcrProperty -PreviousBridge $prevBridge -CurrentBridge $currentBridge -PropertyNames 'FallbackNotifiedImageHash'
    }
    Copy-BridgePreviousScheduleBound -PreviousBridge $prevBridge -CurrentBridge $currentBridge

    Write-BridgeLogSafe -Level 'Verbose' -Stage 'Ανάλυση' -Message "Εντοπίστηκε ενημέρωση του προγράμματος κλεισίματος για την $($Change.GefyraName)." -Configuration $Configuration -WarningPrefix 'Comparison schedule update log write failed'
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
    $previousPath = [string](Get-BridgeOptionalProperty -InputObject $PreviousBridge -PropertyName 'ImageUrl')
    $prevIdx = $previousPath.IndexOfAny($script:BridgeUrlQueryChars)
    if ($prevIdx -ge 0) {
        $previousPath = $previousPath.Substring(0, $prevIdx)
    }
    $currentPath = [string](Get-BridgeOptionalProperty -InputObject $CurrentBridge -PropertyName 'ImageUrl')
    $currIdx = $currentPath.IndexOfAny($script:BridgeUrlQueryChars)
    if ($currIdx -ge 0) {
        $currentPath = $currentPath.Substring(0, $currIdx)
    }
    return [bool](
        $previousPath -and
        $currentPath -ne $previousPath -and
        $script:BridgeCleanOpenPathRegex.IsMatch($currentPath) -and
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
    Resolves the first available system time zone from TimezoneIds using a bounded 64-entry comparison cache.

    .DESCRIPTION
    Checks BridgeComparisonTzCache before calling TimeZoneInfo.FindSystemTimeZoneById, clears the cache once it reaches 64 entries, and returns $null if no configured ID resolves.

    .PARAMETER TimezoneIds
    Platform-specific timezone identifiers to check in preference order.
#>
function Resolve-BridgeComparisonTimeZone {
    [CmdletBinding()]
    [OutputType([System.TimeZoneInfo])]
    param (
        [Parameter()][AllowNull()][string[]]$TimezoneIds = @('GTB Standard Time', 'Europe/Athens')
    )

    $ids = if (-not $TimezoneIds) { @('GTB Standard Time', 'Europe/Athens') } else { $TimezoneIds }
    foreach ($id in $ids) {
        $zone = $null
        if ($script:BridgeComparisonTzCache.TryGetValue($id, [ref]$zone)) {
            return $zone
        }
        try {
            $zone = [TimeZoneInfo]::FindSystemTimeZoneById($id)
            if ($script:BridgeComparisonTzCache.Count -ge 64) {
                $script:BridgeComparisonTzCache.Clear()
            }
            $script:BridgeComparisonTzCache[$id] = $zone
            return $zone
        } catch {
            Write-Verbose -Message "Cannot resolve configured time zone '$id': $_"
            continue
        }
    }
    return $null
}

<#
    .SYNOPSIS
    Evaluates whether a strict dd/MM/yyyy HH:mm schedule timestamp is valid and in the past.

    .DESCRIPTION
    Parses TimestampText in the configured bridge time zones using the later UTC instant for ambiguous autumn DST times and shifting invalid spring-forward gaps by the timezone's DST transition delta.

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
    $zone = Resolve-BridgeComparisonTimeZone -TimezoneIds $Configuration.Defaults.TimezoneIds
    if ($null -eq $zone) {
        return [PSCustomObject]@{ Valid = $false; Passed = $false }
    }
    $referenceUtc = Get-BridgeReferenceUtcTime -ReferenceTimestamp $ReferenceTimestamp
    if ($zone.IsInvalidTime($end)) {
        $delta = $zone.GetUtcOffset($end.AddHours(3)) - $zone.GetUtcOffset($end.AddHours(-3))
        $end = $end.Add($delta)
    }
    $endUtc = if ($zone.IsAmbiguousTime($end)) {
        $offset = $zone.GetAmbiguousTimeOffsets($end) | Sort-Object | Select-Object -First 1
        [datetimeoffset]::new($end, $offset).UtcDateTime
    } else {
        [TimeZoneInfo]::ConvertTimeToUtc($end, $zone)
    }
    return [PSCustomObject]@{ Valid = $true; Passed = ($endUtc -lt $referenceUtc) }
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
    if ($null -eq $observation) {
        return 0
    }
    if ((Get-BridgeOptionalProperty -InputObject $observation -PropertyName 'Status') -ne $ExpectedStatus) {
        return 0
    }
    $rawCount = Get-BridgeOptionalProperty -InputObject $observation -PropertyName 'ConsecutiveOpenCount'
    if ($rawCount -is [int] -or $rawCount -is [long]) {
        return [int][System.Math]::Min([long][int]::MaxValue, [System.Math]::Max(0L, [long]$rawCount))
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
        return [int][System.Math]::Min([long][int]::MaxValue, [System.Math]::Max(1L, [long]$configured))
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
Converts one raw comparison diff entry into an actionable bridge status event or updates DeferredOpenings when suppressed.

.DESCRIPTION
Validates actionability, handles unmapped status combinations by preserving prior state in DeferredOpenings, resolves exact duplicate-bridge records, and evaluates scheduled opening deferral gates.

.PARAMETER Change
The comparison diff record to evaluate.

.PARAMETER PreviousStateArray
Normalized prior bridge records.

.PARAMETER CurrentStateArray
Current bridge records.

.PARAMETER HandlerMap
Mapping from Status|SideIndicator keys to event types.

.PARAMETER Configuration
The BridgeWatcher configuration object.

.PARAMETER DeferredOpenings
Mutable hashtable tracking deferred bridge prior states.
#>
function ConvertTo-BridgeComparisonDiffEvent {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory)]$Change,
        [Parameter()][AllowEmptyCollection()][object[]]$PreviousStateArray = @(),
        [Parameter()][AllowEmptyCollection()][object[]]$CurrentStateArray = @(),
        [Parameter(Mandatory)][hashtable]$HandlerMap,
        [Parameter(Mandatory)][PSCustomObject]$Configuration,
        [Parameter(Mandatory)][hashtable]$DeferredOpenings
    )

    Write-BridgeLogSafe -Level 'Verbose' -Stage 'Ανάλυση' -Message "🌉 $($Change.GefyraName) ➜ $($Change.GefyraStatus) ($($Change.SideIndicator))" -Configuration $Configuration -WarningPrefix 'Comparison diff log write failed'
    if (-not (Test-BridgeChangeIsActionable -Change $Change -PreviousStateArray $PreviousStateArray -CurrentStateArray $CurrentStateArray -Configuration $Configuration)) {
        return $null
    }
    $key = "$($Change.GefyraStatus)|$($Change.SideIndicator)"
    if (-not $HandlerMap.ContainsKey($key)) {
        Write-BridgeLogSafe -Stage 'Σφάλμα' -Message "❓ Άγνωστο combo: $key" -Level 'Warning' -Configuration $Configuration -WarningPrefix 'Unknown status combo log write failed'
        $priorForUnmapped = Find-BridgeRecordByName -Records $PreviousStateArray -Name $Change.GefyraName
        if ($null -ne $priorForUnmapped) {
            $DeferredOpenings[$Change.GefyraName] = $priorForUnmapped
        }
        return $null
    }
    $type = $HandlerMap[$key]
    $changedBridgeState = Resolve-BridgeStateForChange -Change $Change -PreviousState $PreviousStateArray -CurrentState $CurrentStateArray
    if ($changedBridgeState.Count -eq 0) {
        return $null
    }
    $sourceRec = Get-BridgeOptionalProperty -InputObject $Change -PropertyName 'SourceRecord'
    if ($changedBridgeState.Count -gt 1 -and $null -ne $sourceRec) {
        $changedBridgeState = @($sourceRec)
    }
    if ($type -eq 'Opened') {
        $saved = Find-BridgeRecordByName -Records $PreviousStateArray -Name $Change.GefyraName
        if ($saved -and $saved.GefyraStatus -eq $Configuration.Statuses.ClosedWithSchedule -and
            -not (Test-BridgeScheduledOpening -PreviousBridge $saved -CurrentBridge $changedBridgeState[0] -Configuration $Configuration)) {
            $DeferredOpenings[$Change.GefyraName] = $saved
            return $null
        }
    }
    return [PSCustomObject]@{
        BridgeName = $Change.GefyraName
        Status     = $Change.GefyraStatus
        Type       = $type
        StateInfo  = $changedBridgeState
    }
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
    Enter-BridgeLogBatch
    try {
        $rawPreviousArray = Get-BridgeNonNullRecordList -Items $PreviousState
        $previousStateArray = Select-BridgeNormalizedRecordList -Records $rawPreviousArray -Configuration $Configuration
        $rawCurrentArray = Get-BridgeNonNullRecordList -Items $CurrentState
        $currentStateArray = Select-BridgeNormalizedRecordList -Records $rawCurrentArray -Configuration $Configuration

        $diffEvents = [System.Collections.Generic.List[object]]::new()
        $diff = Get-BridgeRawComparisonDiff -PreviousStateArray $previousStateArray -CurrentStateArray $currentStateArray -Configuration $Configuration
        $handlerMap = @{
            "$($Configuration.Statuses.ClosedForMaintenance)|=>" = 'Closed'
            "$($Configuration.Statuses.ClosedWithSchedule)|=>"   = 'Closed'
            "$($Configuration.Statuses.PermanentlyClosed)|=>"    = 'Closed'
            "$($Configuration.Statuses.Open)|=>"                 = 'Opened'
        }

        foreach ($change in $diff) {
            $evt = ConvertTo-BridgeComparisonDiffEvent -Change $change -PreviousStateArray $previousStateArray -CurrentStateArray $currentStateArray -HandlerMap $handlerMap -Configuration $Configuration -DeferredOpenings $DeferredOpenings
            if ($null -ne $evt) {
                $diffEvents.Add($evt)
            }
        }
        return $diffEvents.ToArray()
    } catch {
        $writeBridgeLogSplat = @{
            Level         = 'Warning'
            Stage         = 'Σφάλμα'
            Message       = "❌ $($_.Exception.Message)"
            WarningPrefix = 'Status comparison error log write failed'
        }
        Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration
        throw
    } finally {
        Exit-BridgeLogBatch
    }
}
