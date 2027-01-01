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
        $fromSpec = [datetime]::SpecifyKind($From, [System.DateTimeKind]::Unspecified)
        $toSpec = [datetime]::SpecifyKind($To, [System.DateTimeKind]::Unspecified)
        $bothAmbiguous = $zone.IsAmbiguousTime($fromSpec) -and $zone.IsAmbiguousTime($toSpec) -and ($fromSpec -lt $toSpec)
        $fromComparable = ConvertTo-BridgeScheduleInstantUtc -WallTime $From -TimeZone $zone -PreferEarlierOffset
        $toComparable = if ($bothAmbiguous) {
            ConvertTo-BridgeScheduleInstantUtc -WallTime $To -TimeZone $zone -PreferEarlierOffset
        } else {
            ConvertTo-BridgeScheduleInstantUtc -WallTime $To -TimeZone $zone
        }
        $displayFrom = if ($zone.IsInvalidTime($fromSpec)) { $From.AddHours(1) } else { $From }
        $displayTo = if ($zone.IsInvalidTime($toSpec)) { $To.AddHours(1) } else { $To }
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
Extracts extracted text and error indicators from a Google Cloud Vision OCR response object.

.DESCRIPTION
Reads textAnnotations[0].description with fallback to fullTextAnnotation.text and reports any top-level or per-image error objects without throwing.

.PARAMETER ApiResponse
The deserialized Google Cloud Vision API response object.

.OUTPUTS
[hashtable]
#>
function Get-BridgeOcrResponsePayload {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)][PSCustomObject]$ApiResponse
    )

    $topLevelError = Get-BridgeOptionalProperty -InputObject $ApiResponse -PropertyName 'error'
    $responses = @(Get-BridgeOptionalProperty -InputObject $ApiResponse -PropertyName 'responses')
    $imageError = $null
    $annotations = @()
    $fullText = $null
    if ($responses.Count -gt 0 -and $null -ne $responses[0]) {
        $imageError = Get-BridgeOptionalProperty -InputObject $responses[0] -PropertyName 'error'
        $rawAnn = Get-BridgeOptionalProperty -InputObject $responses[0] -PropertyName 'textAnnotations'
        if ($null -ne $rawAnn) { $annotations = @($rawAnn) }
        $fullTextObj = Get-BridgeOptionalProperty -InputObject $responses[0] -PropertyName 'fullTextAnnotation'
        if ($null -ne $fullTextObj) { $fullText = Get-BridgeOptionalProperty -InputObject $fullTextObj -PropertyName 'text' }
    }
    $ocrText = if ($annotations.Count -gt 0 -and $null -ne $annotations[0]) {
        Get-BridgeOptionalProperty -InputObject $annotations[0] -PropertyName 'description'
    } elseif (-not [string]::IsNullOrWhiteSpace([string]$fullText)) {
        [string]$fullText
    } else {
        $null
    }
    return @{
        OcrText  = $ocrText
        HasError = ($null -ne $topLevelError -or $null -ne $imageError)
    }
}

<#
.SYNOPSIS
Builds the Expired, Future, or Active OCR schedule result object from a normalized time window.

.DESCRIPTION
Formats display timestamps invariantly and computes Greek duration/advice text for the active schedule state.

.PARAMETER Window
Normalized comparable window returned by Resolve-BridgeScheduleComparableWindow.

.PARAMETER Configuration
BridgeWatcher configuration object.

.OUTPUTS
[PSCustomObject]
#>
function ConvertTo-BridgeScheduleStateObject {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Window,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )

    $invariant = [System.Globalization.CultureInfo]::InvariantCulture
    $fromStr = $Window.DisplayFrom.ToString('dd/MM/yyyy HH:mm', $invariant)
    $toStr = $Window.DisplayTo.ToString('dd/MM/yyyy HH:mm', $invariant)
    if ($Window.To -le $Window.Now) {
        return [PSCustomObject]@{
            'ScheduleState' = 'Expired'
            'From'          = $fromStr
            'To'            = $toStr
            'ClosedFor'     = 'Ολοκληρώθηκε'
            'OpensIn'       = 'Τώρα'
            'Note1'         = 'Η γέφυρα έχει ανοίξει ή το χρονικό διάστημα έχει παρέλθει.'
            'Note2'         = 'Η γέφυρα είναι ανοιχτή.'
        }
    }
    $closedForText = ConvertTo-BridgeClosedDuration -Duration $Window.Duration
    if ($Window.From -gt $Window.Now) {
        return [PSCustomObject]@{
            'ScheduleState' = 'Future'
            'From'          = $fromStr
            'To'            = $toStr
            'ClosedFor'     = $closedForText
            'OpensIn'       = ''
            'Note1'         = ''
            'Note2'         = "Η γέφυρα θα κλείσει στις $($Window.DisplayFrom.ToString('HH:mm', $invariant)) για $closedForText."
        }
    }
    $minutesLeft = [Math]::Max(1, [int][Math]::Min([int]::MaxValue, ($Window.To - $Window.Now).TotalMinutes))
    $minuteUnit = if ($minutesLeft -eq 1) { 'λεπτό' } else { 'λεπτά' }
    $advice = Get-BridgeStatusAdvice -MinutesUntilOpen $minutesLeft -Configuration $Configuration
    return [PSCustomObject]@{
        'ScheduleState' = 'Active'
        'From'          = $fromStr
        'To'            = $toStr
        'ClosedFor'     = $closedForText
        'OpensIn'       = "$minutesLeft $minuteUnit"
        'Note1'         = $advice
        'Note2'         = "Η γέφυρα είναι ήδη κλειστή από τις $($Window.DisplayFrom.ToString('HH:mm', $invariant))."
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
    $payload = Get-BridgeOcrResponsePayload -ApiResponse $ApiResponse
    $ocrText = $payload.OcrText

    $timeRange = $null
    if ($null -eq $ocrText) {
        $warningMessage = 'Δεν βρέθηκαν αποτελέσματα (textAnnotations) στην απόκριση OCR.'
    } else {
        Write-BridgeLogSafe -Stage 'Ανάλυση' -Message "Απόκριση OCR API: $ocrText" -Configuration $Configuration -WarningPrefix 'OCR response log write failed'
        $timeRange = if ([string]::IsNullOrWhiteSpace($ocrText)) { $null } else { ConvertTo-BridgeTimeRange -Lines $ocrText }
        $warningMessage = if ([string]::IsNullOrWhiteSpace($ocrText)) { 'Δεν κατέστη δυνατή η ανάλυση του κειμένου.' } else { 'Δεν κατέστη δυνατή η ανάλυση χρονικού διαστήματος.' }
    }
    if (-not $timeRange) {
        if ($payload.HasError) {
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
    return (ConvertTo-BridgeScheduleStateObject -Window $window -Configuration $Configuration)
    } finally {
        Exit-BridgeLogBatch
    }
}

