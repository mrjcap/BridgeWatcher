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
Converts a bridge schedule wall-clock timestamp to UTC using consistent DST rules.
.DESCRIPTION
Resolves ambiguous autumn fall-back wall times to the later UTC instant by default (matching Test-BridgeScheduledOpening) or the earlier instant when PreferEarlierOffset is set, and shifts invalid spring-forward wall times forward by one hour.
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

    $candidate = [datetime]::SpecifyKind($WallTime, [System.DateTimeKind]::Unspecified)
    if ($TimeZone.IsInvalidTime($candidate)) {
        $candidate = $candidate.AddHours(1)
    }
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
Converts parsed schedule bounds into comparable timestamps and validates positive duration.
.DESCRIPTION
Uses UTC timestamps with consistent DST handling when a configured timezone resolves, or local wall times as a fallback, and returns $null if DST normalization collapses or reverses the interval.
.PARAMETER From
The parsed local start timestamp.
.PARAMETER To
The parsed local end timestamp.
.PARAMETER TimezoneIds
Platform-specific IDs for the bridge's time zone, in preference order.
#>
function Resolve-BridgeScheduleComparableWindow {
    param(
        [datetime]$From,
        [datetime]$To,
        [string[]]$TimezoneIds
    )

    $zone = Resolve-BridgeScheduleTimeZone -TimezoneIds $TimezoneIds
    if ($null -ne $zone) {
        $nowComparable = (Get-Date).ToUniversalTime()
        $fromComparable = ConvertTo-BridgeScheduleInstantUtc -WallTime $From -TimeZone $zone -PreferEarlierOffset
        $toComparable = ConvertTo-BridgeScheduleInstantUtc -WallTime $To -TimeZone $zone
        $displayFrom = if ($zone.IsInvalidTime([datetime]::SpecifyKind($From, [System.DateTimeKind]::Unspecified))) { $From.AddHours(1) } else { $From }
        $displayTo = if ($zone.IsInvalidTime([datetime]::SpecifyKind($To, [System.DateTimeKind]::Unspecified))) { $To.AddHours(1) } else { $To }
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
    $textAnnotations = @()
    $topLevelError = Get-BridgeOptionalProperty -InputObject $ApiResponse -PropertyName 'error'
    $imageError = $null
    $responses = @(Get-BridgeOptionalProperty -InputObject $ApiResponse -PropertyName 'responses')
    if ($responses.Count -gt 0 -and $null -ne $responses[0]) {
        $textAnnotations = @(Get-BridgeOptionalProperty -InputObject $responses[0] -PropertyName 'textAnnotations')
        $imageError = Get-BridgeOptionalProperty -InputObject $responses[0] -PropertyName 'error'
    }

    $timeRange = $null
    if ($textAnnotations.Count -eq 0 -or $null -eq $textAnnotations[0]) {
        $warningMessage = 'Δεν βρέθηκαν αποτελέσματα (textAnnotations) στην απόκριση OCR.'
    } else {
        $ocrText = Get-BridgeOptionalProperty -InputObject $textAnnotations[0] -PropertyName 'description'
        Write-BridgeLogSafe -Stage 'Ανάλυση' -Message "Απόκριση OCR API: $ocrText" -Configuration $Configuration -WarningPrefix 'OCR response log write failed'
        if ([string]::IsNullOrWhiteSpace($ocrText)) {
            $warningMessage = 'Δεν κατέστη δυνατή η ανάλυση του κειμένου.'
        } else {
            $timeRange = ConvertTo-BridgeTimeRange -Lines $ocrText
            $warningMessage = 'Δεν κατέστη δυνατή η ανάλυση χρονικού διαστήματος.'
        }
    }
    if (-not $timeRange) {
        if ($null -ne $topLevelError -or $null -ne $imageError) {
            throw 'Google Vision reported an API or image error without a readable schedule.'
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

    $window = Resolve-BridgeScheduleComparableWindow -From $from -To $to -TimezoneIds $Configuration.Defaults.TimezoneIds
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

    $minutesLeft = [Math]::Max(1, [int]($toComparable - $nowComparable).TotalMinutes)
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

