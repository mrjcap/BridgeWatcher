$script:BridgeScheduleTzCache = [System.Collections.Generic.Dictionary[string, System.TimeZoneInfo]]::new([System.StringComparer]::Ordinal)

<#
.SYNOPSIS
Resolves the first valid system time zone for the configured bridge timezone IDs.
.DESCRIPTION
Tries the configured zone IDs in order and returns $null with a warning when none can be resolved on this platform.
.PARAMETER TimezoneIds
Platform-specific IDs for the bridge's time zone, in preference order.
#>
function Resolve-BridgeScheduleTimeZone {
    param([string[]]$TimezoneIds)

    if ($null -eq $TimezoneIds -or $TimezoneIds.Count -eq 0) {
        $TimezoneIds = @('GTB Standard Time', 'Europe/Athens')
    }
    foreach ($tzId in $TimezoneIds) {
        $cachedZone = $null
        if ($script:BridgeScheduleTzCache.TryGetValue($tzId, [ref]$cachedZone)) {
            return $cachedZone
        }
        try {
            $zone = [System.TimeZoneInfo]::FindSystemTimeZoneById($tzId)
            if ($script:BridgeScheduleTzCache.Count -ge 64) {
                $script:BridgeScheduleTzCache.Clear()
            }
            $script:BridgeScheduleTzCache[$tzId] = $zone
            return $zone
        } catch {
            Write-Verbose -Message "Timezone ID $tzId not supported on this platform: $($_.Exception.Message)"
            continue
        }
    }
    Write-Warning -Message "All $($TimezoneIds.Count) timezone IDs failed ($($TimezoneIds -join ', ')). Falling back to local time."
    return $null
}

<#
.SYNOPSIS
Shifts a spring-forward invalid wall-clock time forward by the timezone's actual DST transition delta.

.DESCRIPTION
Computes the offset jump across the spring-forward transition using offsets 3 hours before and after the invalid wall time so both 60-minute zones and sub-hour DST zones such as Lord Howe Standard Time normalize accurately.

.PARAMETER WallTime
The local wall-clock timestamp to normalize.

.PARAMETER TimeZone
The resolved bridge TimeZoneInfo.
#>
function Resolve-BridgeInvalidWallTime {
    [CmdletBinding()]
    [OutputType([datetime])]
    param (
        [Parameter(Mandatory)][datetime]$WallTime,
        [Parameter(Mandatory)][System.TimeZoneInfo]$TimeZone
    )

    $candidate = [datetime]::SpecifyKind($WallTime, [System.DateTimeKind]::Unspecified)
    if (-not $TimeZone.IsInvalidTime($candidate)) {
        return $WallTime
    }
    $delta = $TimeZone.GetUtcOffset($candidate.AddHours(3)) - $TimeZone.GetUtcOffset($candidate.AddHours(-3))
    return $WallTime.Add($delta)
}

<#
.SYNOPSIS
Converts a bridge schedule wall-clock timestamp to UTC using consistent DST rules.
.DESCRIPTION
Resolves ambiguous autumn fall-back wall times to the later UTC instant by default (matching Test-BridgeScheduledOpening) or the earlier instant when PreferEarlierOffset is set, and shifts invalid spring-forward wall times forward by the timezone's actual DST delta.
.PARAMETER WallTime
The local wall-clock timestamp parsed from the schedule notice.
.PARAMETER TimeZone
The resolved bridge TimeZoneInfo.
.PARAMETER PreferEarlierOffset
Selects the earlier UTC instant when WallTime falls in an ambiguous DST fall-back hour.
#>
function ConvertTo-BridgeScheduleInstantUtc {
    param(
        [datetime]$WallTime,
        [System.TimeZoneInfo]$TimeZone,
        [switch]$PreferEarlierOffset
    )

    $normalized = Resolve-BridgeInvalidWallTime -WallTime $WallTime -TimeZone $TimeZone
    $candidate = [datetime]::SpecifyKind($normalized, [System.DateTimeKind]::Unspecified)
    if ($TimeZone.IsAmbiguousTime($candidate)) {
        $offsets = $TimeZone.GetAmbiguousTimeOffsets($candidate)
        $offset = if ($PreferEarlierOffset) {
            $offsets | Sort-Object -Descending | Select-Object -First 1
        } else {
            $offsets | Sort-Object | Select-Object -First 1
        }
        return [datetimeoffset]::new($candidate, $offset).UtcDateTime
    }
    return [System.TimeZoneInfo]::ConvertTimeToUtc($candidate, $TimeZone)
}

<#
.SYNOPSIS
Converts local schedule bounds to UTC instants and spring-forward normalized display times for a resolved timezone.

.DESCRIPTION
Handles autumn DST ambiguous folds by choosing the first pass when the current UTC instant has not passed it and shifts invalid spring-forward wall times forward by one hour.

.PARAMETER From
The parsed local start timestamp.

.PARAMETER To
The parsed local end timestamp.

.PARAMETER TimeZone
The resolved timezone for the schedule.

.PARAMETER NowUtc
The current UTC instant used to select between autumn DST fold passes.
#>
function Resolve-BridgeWindowUtcBound {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)][datetime]$From,
        [Parameter(Mandatory)][datetime]$To,
        [Parameter(Mandatory)][System.TimeZoneInfo]$TimeZone,
        [Parameter(Mandatory)][datetime]$NowUtc
    )

    $fromUnspec = [datetime]::SpecifyKind($From, [System.DateTimeKind]::Unspecified)
    $toUnspec = [datetime]::SpecifyKind($To, [System.DateTimeKind]::Unspecified)
    if ($TimeZone.IsAmbiguousTime($fromUnspec) -and $TimeZone.IsAmbiguousTime($toUnspec) -and ($From -lt $To)) {
        $earlierTo = ConvertTo-BridgeScheduleInstantUtc -WallTime $To -TimeZone $TimeZone -PreferEarlierOffset
        $useEarlierPass = $NowUtc -lt $earlierTo
        $fromUtc = ConvertTo-BridgeScheduleInstantUtc -WallTime $From -TimeZone $TimeZone -PreferEarlierOffset:$useEarlierPass
        $toUtc = ConvertTo-BridgeScheduleInstantUtc -WallTime $To -TimeZone $TimeZone -PreferEarlierOffset:$useEarlierPass
    } else {
        $fromUtc = ConvertTo-BridgeScheduleInstantUtc -WallTime $From -TimeZone $TimeZone -PreferEarlierOffset
        $toUtc = ConvertTo-BridgeScheduleInstantUtc -WallTime $To -TimeZone $TimeZone
    }
    return @{
        From        = $fromUtc
        To          = $toUtc
        DisplayFrom = Resolve-BridgeInvalidWallTime -WallTime $From -TimeZone $TimeZone
        DisplayTo   = Resolve-BridgeInvalidWallTime -WallTime $To -TimeZone $TimeZone
    }
}

<#
.SYNOPSIS
Rounds a display end timestamp with sub-minute seconds up to the next valid minute without overflowing DateTime.MaxValue, landing in a DST gap, or crossing into an ambiguous autumn fall-back fold.

.DESCRIPTION
Truncates sub-minute fields, adds one minute unless already at 9999-12-31 23:59, shifts forward by the timezone's DST gap delta if the rounded wall time falls in a spring-forward gap, and keeps the truncated minute if rounding an unambiguous pre-fold time would enter an ambiguous autumn fall-back minute.

.PARAMETER DisplayTo
The normalized local display end timestamp.

.PARAMETER TimeZone
Optional resolved timezone used to check for spring-forward gaps and autumn fall-back folds.
#>
function ConvertTo-BridgeCeilDisplayTime {
    [CmdletBinding()]
    [OutputType([datetime])]
    param (
        [Parameter(Mandatory)][datetime]$DisplayTo,
        [Parameter()][AllowNull()][System.TimeZoneInfo]$TimeZone = $null
    )

    if ($DisplayTo.Second -eq 0 -and $DisplayTo.Millisecond -eq 0) {
        return $DisplayTo
    }
    $origUnspec = [datetime]::SpecifyKind($DisplayTo, [System.DateTimeKind]::Unspecified)
    $truncated = [datetime]::new($DisplayTo.Year, $DisplayTo.Month, $DisplayTo.Day, $DisplayTo.Hour, $DisplayTo.Minute, 0, $DisplayTo.Kind)
    $isMaxMinute = ($truncated.Year -eq 9999 -and $truncated.Month -eq 12 -and $truncated.Day -eq 31 -and $truncated.Hour -eq 23 -and $truncated.Minute -eq 59)
    $ceiled = if ($isMaxMinute) { $truncated } else { $truncated.AddMinutes(1) }
    if ($null -ne $TimeZone) {
        $ceiledUnspec = [datetime]::SpecifyKind($ceiled, [System.DateTimeKind]::Unspecified)
        if ($TimeZone.IsInvalidTime($ceiledUnspec)) {
            return (Resolve-BridgeInvalidWallTime -WallTime $ceiled -TimeZone $TimeZone)
        }
        if (-not $TimeZone.IsAmbiguousTime($origUnspec) -and $TimeZone.IsAmbiguousTime($ceiledUnspec)) {
            return $truncated
        }
    }
    return $ceiled
}

<#
.SYNOPSIS
Converts parsed schedule bounds into comparable timestamps and validates positive duration.
.DESCRIPTION
Uses pre-resolved UTC bounds from multi-range selection when provided, otherwise projects wall times into UTC with consistent DST handling (or local wall times as a fallback), and returns $null if DST normalization collapses or reverses the interval.
.PARAMETER From
The parsed local start timestamp.
.PARAMETER To
The parsed local end timestamp.
.PARAMETER TimezoneIds
Platform-specific IDs for the bridge's time zone, in preference order.
.PARAMETER FromUtc
Optional pre-resolved UTC start instant carried from multi-range envelope selection.
.PARAMETER ToUtc
Optional pre-resolved UTC end instant carried from multi-range envelope selection.
#>
function Resolve-BridgeScheduleComparableWindow {
    param(
        [datetime]$From,
        [datetime]$To,
        [string[]]$TimezoneIds,
        [Nullable[datetime]]$FromUtc = $null,
        [Nullable[datetime]]$ToUtc = $null
    )

    $zone = Resolve-BridgeScheduleTimeZone -TimezoneIds $TimezoneIds
    if ($null -ne $zone) {
        $nowComparable = (Get-Date).ToUniversalTime()
        if ($null -ne $FromUtc -and $null -ne $ToUtc) {
            $fromComparable = $FromUtc
            $toComparable = $ToUtc
            $displayFrom = Resolve-BridgeInvalidWallTime -WallTime $From -TimeZone $zone
            $displayTo = Resolve-BridgeInvalidWallTime -WallTime $To -TimeZone $zone
        } else {
            $bound = Resolve-BridgeWindowUtcBound -From $From -To $To -TimeZone $zone -NowUtc $nowComparable
            $fromComparable = $bound.From
            $toComparable = $bound.To
            $displayFrom = $bound.DisplayFrom
            $displayTo = $bound.DisplayTo
        }
    } else {
        $nowComparable = Get-Date
        $fromComparable = $From
        $toComparable = $To
        $displayFrom = $From
        $displayTo = $To
    }
    if ($toComparable -le $fromComparable) {
        return $null
    }
    $displayTo = ConvertTo-BridgeCeilDisplayTime -DisplayTo $displayTo -TimeZone $zone
    return [PSCustomObject]@{
        Now         = $nowComparable
        From        = $fromComparable
        To          = $toComparable
        DisplayFrom = $displayFrom
        DisplayTo   = $displayTo
        Duration    = $toComparable - $fromComparable
    }
}

<#
.SYNOPSIS
Coerces an OCR text field into a single scalar string safely.

.DESCRIPTION
Returns $null for null values, preserves scalar strings, and joins non-empty enumerable elements with newlines so array-typed Vision payloads never trigger ParameterBindingValidationException downstream.

.PARAMETER Value
The raw description or text value extracted from the OCR payload.
#>
function ConvertTo-BridgeOcrTextScalar {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter()][AllowNull()][object]$Value
    )

    if ($null -eq $Value) {
        return $null
    }
    if ($Value -is [string]) {
        return $Value
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $parts = [System.Collections.Generic.List[string]]::new()
        foreach ($entry in $Value) {
            if ($null -ne $entry -and -not [string]::IsNullOrWhiteSpace([string]$entry)) {
                $parts.Add([string]$entry)
            }
        }
        return ($parts -join "`n")
    }
    return [string]$Value
}

<#
.SYNOPSIS
Extracts the primary OCR text description and any image-level error from a Google Vision API response.

.DESCRIPTION
Checks responses[0].textAnnotations[0].description first and falls back to responses[0].fullTextAnnotation.text when textAnnotations is absent or empty.

.PARAMETER ApiResponse
The deserialized Google Vision API response object.
#>
function Get-BridgeOcrResponseText {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][object]$ApiResponse
    )

    $rawResponses = Get-BridgeOptionalProperty -InputObject $ApiResponse -PropertyName 'responses'
    $responses = @(if ($null -ne $rawResponses) { $rawResponses })
    $firstResponse = if ($responses.Count -gt 0) { $responses[0] } else { $null }
    if ($null -eq $firstResponse) {
        return [PSCustomObject]@{ HasTextSource = $false; Text = $null; ImageError = $null }
    }
    $imageError = Get-BridgeOptionalProperty -InputObject $firstResponse -PropertyName 'error'
    $rawAnnotations = Get-BridgeOptionalProperty -InputObject $firstResponse -PropertyName 'textAnnotations'
    $textAnnotations = @(if ($null -ne $rawAnnotations) { $rawAnnotations })
    $hasFirstAnnotation = $textAnnotations.Count -gt 0 -and $null -ne $textAnnotations[0]
    $firstDesc = if ($hasFirstAnnotation) { ConvertTo-BridgeOcrTextScalar -Value (Get-BridgeOptionalProperty -InputObject $textAnnotations[0] -PropertyName 'description') } else { $null }
    if ($hasFirstAnnotation -and -not [string]::IsNullOrWhiteSpace($firstDesc)) {
        return [PSCustomObject]@{
            HasTextSource = $true
            Text          = $firstDesc
            ImageError    = $imageError
        }
    }
    $fullTextAnnotation = Get-BridgeOptionalProperty -InputObject $firstResponse -PropertyName 'fullTextAnnotation'
    if ($null -ne $fullTextAnnotation) {
        return [PSCustomObject]@{
            HasTextSource = $true
            Text          = ConvertTo-BridgeOcrTextScalar -Value (Get-BridgeOptionalProperty -InputObject $fullTextAnnotation -PropertyName 'text')
            ImageError    = $imageError
        }
    }
    if ($hasFirstAnnotation) {
        return [PSCustomObject]@{
            HasTextSource = $true
            Text          = $firstDesc
            ImageError    = $imageError
        }
    }
    return [PSCustomObject]@{ HasTextSource = $false; Text = $null; ImageError = $imageError }
}

<#
.SYNOPSIS
Μετατρέπει το αποτέλεσμα OCR ανάλυσης σε αντικείμενα γέφυρας.

.DESCRIPTION
Η ConvertFrom-BridgeOCRResult λαμβάνει τα αποτελέσματα OCR και επιστρέφει αντικείμενα
που περιγράφουν αν η γέφυρα είναι κλειστή, ανοιχτή ή άγνωστη.

.PARAMETER Configuration
Το αντικείμενο διαμόρφωσης που περιέχει τις ρυθμίσεις.

.PARAMETER ApiResponse
Το αντικείμενο απόκρισης από το Google Vision API.

.OUTPUTS
[pscustomobject[]] - Αντικείμενα κατάστασης γέφυρας.

.EXAMPLE
ConvertFrom-BridgeOCRResult -Configuration $config -ApiResponse $response

.NOTES
Χρησιμοποιείται για την ανάλυση των αποκρίσεων OCR και την εξαγωγή της κατάστασης της γέφυρας.
#>
function ConvertFrom-BridgeOCRResult {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration,
        [Parameter(Mandatory)]
        [PSCustomObject]$ApiResponse
    )

    Enter-BridgeLogBatch
    try {
    $ocrPayload = Get-BridgeOcrResponseText -ApiResponse $ApiResponse
    $imageError = $ocrPayload.ImageError
    $timeRange = $null
    if (-not $ocrPayload.HasTextSource) {
        $warningMessage = 'Δεν βρέθηκαν αποτελέσματα (textAnnotations) στην απόκριση OCR.'
    } else {
        $ocrText = $ocrPayload.Text
        Write-BridgeLogSafe -Stage 'Ανάλυση' -Message "Απόκριση OCR API: $ocrText" -Configuration $Configuration -WarningPrefix 'OCR response log write failed'
        if ([string]::IsNullOrWhiteSpace($ocrText)) {
            $warningMessage = 'Δεν κατέστη δυνατή η ανάλυση του κειμένου.'
        } else {
            $timeRange = ConvertTo-BridgeTimeRange -Lines $ocrText -TimezoneIds $Configuration.Defaults.TimezoneIds
            $warningMessage = 'Δεν κατέστη δυνατή η ανάλυση χρονικού διαστήματος.'
        }
    }
    if (-not $timeRange) {
        if ($null -ne $imageError) {
            throw 'Google Vision reported an image error without a readable schedule.'
        }
        Write-BridgeLogSafe -Stage 'Σφάλμα' -Message $warningMessage -Level 'Warning' -Configuration $Configuration -WarningPrefix 'Empty OCR warning log write failed'
        return $null
    }

    $writeBridgeLogSplat = @{
        Stage         = 'Ανάλυση'
        Message       = "OCR ➤ Επιτυχής ανάλυση χρονικού εύρους: Από = $($timeRange.From), Έως = $($timeRange.To), ΚλειστήΓια = $($timeRange.ClosedFor)"
        WarningPrefix = 'OCR parse success log write failed'
    }
    Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration

    $from = $timeRange.From
    $to = $timeRange.To
    $fromUtc = Get-BridgeOptionalProperty -InputObject $timeRange -PropertyName 'FromUtc'
    $toUtc = Get-BridgeOptionalProperty -InputObject $timeRange -PropertyName 'ToUtc'

    $window = Resolve-BridgeScheduleComparableWindow -From $from -To $to -TimezoneIds $Configuration.Defaults.TimezoneIds -FromUtc $fromUtc -ToUtc $toUtc
    if ($null -eq $window) {
        Write-BridgeLogSafe -Stage 'Σφάλμα' -Message 'Δεν κατέστη δυνατή η ανάλυση χρονικού διαστήματος.' -Level 'Warning' -Configuration $Configuration -WarningPrefix 'Invalid DST schedule warning log write failed'
        return $null
    }
    $nowComparable = $window.Now
    $fromComparable = $window.From
    $toComparable = $window.To
    $displayFrom = $window.DisplayFrom
    $displayTo = $window.DisplayTo
    $duration = $window.Duration
    $invariant = [System.Globalization.CultureInfo]::InvariantCulture

    if ($toComparable -le $nowComparable) {
        return [PSCustomObject]@{
            'ScheduleState' = 'Expired'
            'From'          = $displayFrom.ToString('dd/MM/yyyy HH:mm', $invariant)
            'To'            = $displayTo.ToString('dd/MM/yyyy HH:mm', $invariant)
            'ClosedFor'     = 'Ολοκληρώθηκε'
            'OpensIn'       = 'Τώρα'
            'Note1'         = 'Η γέφυρα έχει ανοίξει ή το χρονικό διάστημα έχει παρέλθει.'
            'Note2'         = 'Η γέφυρα είναι ανοιχτή.'
        }
    }

    $formatBridgeClosedDurationSplat = @{
        Duration = $duration
    }
    $closedForText = ConvertTo-BridgeClosedDuration @formatBridgeClosedDurationSplat

    if ($fromComparable -gt $nowComparable) {
        return [PSCustomObject]@{
            'ScheduleState' = 'Future'
            'From'          = $displayFrom.ToString('dd/MM/yyyy HH:mm', $invariant)
            'To'            = $displayTo.ToString('dd/MM/yyyy HH:mm', $invariant)
            'ClosedFor'     = $closedForText
            'OpensIn'       = ''
            'Note1'         = ''
            'Note2'         = "Η γέφυρα θα κλείσει στις $($displayFrom.ToString('HH:mm', $invariant)) για $closedForText."
        }
    }

    $minutesLeft = [Math]::Max(1, [int][Math]::Min([double][int]::MaxValue, ($toComparable - $nowComparable).TotalMinutes))
    $getBridgeStatusAdviceSplat = @{
        MinutesUntilOpen = $minutesLeft
    }
    $advice = Get-BridgeStatusAdvice @getBridgeStatusAdviceSplat -Configuration $Configuration
    return [PSCustomObject]@{
        'ScheduleState' = 'Active'
        'From'          = $displayFrom.ToString('dd/MM/yyyy HH:mm', $invariant)
        'To'            = $displayTo.ToString('dd/MM/yyyy HH:mm', $invariant)
        'ClosedFor'     = $closedForText
        'OpensIn'       = "$minutesLeft λεπτά"
        'Note1'         = $advice
        'Note2'         = "Η γέφυρα είναι ήδη κλειστή από τις $($displayFrom.ToString('HH:mm', $invariant))."
    }
    } finally {
        Exit-BridgeLogBatch
    }
}

