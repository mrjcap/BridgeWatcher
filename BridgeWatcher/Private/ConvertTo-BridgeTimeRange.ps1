$script:OcrTokenRegex = [regex]::new('\d+/\d+/\d+\s+\d+:\d+(?::\d+)*', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:OcrWordConnectorPattern = '(?:(?:[έεΈΕ]ω[ςσΣ]|μ[έεΈΕ]χρι)(?:\s+(?:και|τι[ςσΣ]|στι[ςσΣ]|τη[νΝ]?|το[νΝ]?|στη[νΝ]?|στο[νΝ]?)){0,2}\s*:?|to\s*:?)'
$script:OcrRangeRegex = [regex]::new("(?i)(?<From>\d+/\d+/\d+\s+\d+:\d+(?::\d+)*)(?:[ \t]*[-–—−][ \t]*|\s*$($script:OcrWordConnectorPattern)\s*)(?<To>\d+/\d+/\d+\s+\d+:\d+(?::\d+)*)", [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:OcrMalformedRangeRegex = [regex]::new("(?i)\d+/\d+/\d+\s+\d+:\d+(?::\d+)*(?:[ \t]*[-–—−][ \t]*(?:\d{1,2}[/.-]\d{1,2}[/.-]\d{2,4}|\d{1,2}:\d{2})|\s*$($script:OcrWordConnectorPattern)\s*(?:\d+[/.:-]|\d{1,2}\s+\d{1,2}\s+\d{4}))", [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:OcrWhitespaceRegex = [regex]::new('\s+', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:OcrMidnight24Regex = [regex]::new('^(?<date>\d{1,2}/\d{1,2}/\d{4})\s+24:00(?::00)?$', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:OcrDateFormats = [string[]]@('dd/MM/yyyy HH:mm', 'dd/MM/yyyy HH:mm:ss', 'd/M/yyyy H:mm', 'd/M/yyyy H:mm:ss')
$script:OcrTimeRangeTzCache = [System.Collections.Generic.Dictionary[string, System.TimeZoneInfo]]::new([System.StringComparer]::Ordinal)

<#
.SYNOPSIS
Resolves the first valid system time zone for DST fall-back fold checks in ConvertTo-BridgeTimeRange.

.DESCRIPTION
Looks up TimezoneIds in order using a local cache and returns the first matching TimeZoneInfo or $null when none resolve.

.PARAMETER TimezoneIds
Platform-specific timezone identifiers to check in order.
#>
function Resolve-BridgeTimeRangeZone {
    [CmdletBinding()]
    [OutputType([System.TimeZoneInfo])]
    param (
        [Parameter()][AllowNull()][string[]]$TimezoneIds = @('GTB Standard Time', 'Europe/Athens')
    )

    $ids = if ($null -eq $TimezoneIds -or $TimezoneIds.Count -eq 0) { @('GTB Standard Time', 'Europe/Athens') } else { $TimezoneIds }
    foreach ($tzId in $ids) {
        $cached = $null
        if ($script:OcrTimeRangeTzCache.TryGetValue($tzId, [ref]$cached)) {
            return $cached
        }
        $lookupFailure = $null
        try {
            $zone = [System.TimeZoneInfo]::FindSystemTimeZoneById($tzId)
            if ($script:OcrTimeRangeTzCache.Count -ge 64) {
                $script:OcrTimeRangeTzCache.Clear()
            }
            $script:OcrTimeRangeTzCache[$tzId] = $zone
            return $zone
        } catch {
            $lookupFailure = $_
        }
        if ($null -ne $lookupFailure) {
            Write-Verbose -Message "Timezone ID $tzId unavailable for DST fold check: $($lookupFailure.Exception.Message)"
        }
    }
    return $null
}

<#
.SYNOPSIS
Computes the positive UTC duration when two same-day timestamps cross an autumn DST fall-back fold.

.DESCRIPTION
Checks whether Start and End both lie inside the same ambiguous autumn DST hour with Start greater than or equal to End, returning the exact elapsed TimeSpan across the fold or $null otherwise.

.PARAMETER Start
The parsed local start wall-clock timestamp.

.PARAMETER End
The parsed local end wall-clock timestamp.

.PARAMETER TimezoneIds
Platform-specific timezone identifiers used to detect ambiguous DST hours.
#>
function Resolve-BridgeDstFoldDuration {
    [CmdletBinding()]
    [OutputType([Nullable[timespan]])]
    param (
        [Parameter(Mandatory)][datetime]$Start,
        [Parameter(Mandatory)][datetime]$End,
        [Parameter()][AllowNull()][string[]]$TimezoneIds = @('GTB Standard Time', 'Europe/Athens')
    )

    if ($Start.Date -ne $End.Date -or ($Start - $End).TotalHours -ge 1) {
        return $null
    }
    $zone = Resolve-BridgeTimeRangeZone -TimezoneIds $TimezoneIds
    if ($null -eq $zone) {
        return $null
    }
    $startUnspec = [datetime]::SpecifyKind($Start, [System.DateTimeKind]::Unspecified)
    $endUnspec = [datetime]::SpecifyKind($End, [System.DateTimeKind]::Unspecified)
    if (-not ($zone.IsAmbiguousTime($startUnspec) -and $zone.IsAmbiguousTime($endUnspec))) {
        return $null
    }
    $startOffset = $zone.GetAmbiguousTimeOffsets($startUnspec) | Sort-Object -Descending | Select-Object -First 1
    $endOffset = $zone.GetAmbiguousTimeOffsets($endUnspec) | Sort-Object | Select-Object -First 1
    $utcStart = [datetimeoffset]::new($startUnspec, $startOffset).UtcDateTime
    $utcEnd = [datetimeoffset]::new($endUnspec, $endOffset).UtcDateTime
    return ($utcEnd - $utcStart)
}

<#
.SYNOPSIS
Selects the raw From and To timestamp strings from OCR text using connector-aware matching.

.DESCRIPTION
Prefers an explicit range connector match, rejects texts where a range connector is followed by a malformed timestamp token, and otherwise selects the last two matched tokens.

.PARAMETER Text
The joined OCR text string.

.PARAMETER TokenMatches
The timestamp token matches found in Text.
#>
function Resolve-BridgeOcrDatePair {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][System.Text.RegularExpressions.MatchCollection]$TokenMatches
    )

    $rangeMatch = $script:OcrRangeRegex.Match($Text)
    if ($rangeMatch.Success) {
        return @{
            FromText = $script:OcrWhitespaceRegex.Replace($rangeMatch.Groups['From'].Value, ' ')
            ToText   = $script:OcrWhitespaceRegex.Replace($rangeMatch.Groups['To'].Value, ' ')
        }
    }
    if ($TokenMatches.Count -gt 2) {
        return @{
            FromText = $script:OcrWhitespaceRegex.Replace($TokenMatches[$TokenMatches.Count - 2].Value, ' ')
            ToText   = $script:OcrWhitespaceRegex.Replace($TokenMatches[$TokenMatches.Count - 1].Value, ' ')
        }
    }
    return @{
        FromText = $script:OcrWhitespaceRegex.Replace($TokenMatches[0].Value, ' ')
        ToText   = $script:OcrWhitespaceRegex.Replace($TokenMatches[1].Value, ' ')
    }
}

<#
.SYNOPSIS
Parses a single normalized OCR timestamp string into a DateTime, supporting single-digit fields and 24:00 end-of-day notation.

.DESCRIPTION
Accepts dd/MM/yyyy HH:mm[:ss] and d/M/yyyy H:mm[:ss] formats and normalizes 24:00[:00] to 00:00 of the following day.

.PARAMETER Text
The whitespace-normalized OCR timestamp string.
#>
function ConvertFrom-BridgeOcrTimestamp {
    [CmdletBinding()]
    [OutputType([datetime])]
    param (
        [Parameter(Mandatory)][string]$Text
    )

    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    $midnightMatch = $script:OcrMidnight24Regex.Match($Text)
    if ($midnightMatch.Success) {
        $baseDate = [datetime]::ParseExact("$($midnightMatch.Groups['date'].Value) 00:00", $script:OcrDateFormats, $culture, [System.Globalization.DateTimeStyles]::None)
        return $baseDate.AddDays(1)
    }
    return [datetime]::ParseExact($Text, $script:OcrDateFormats, $culture, [System.Globalization.DateTimeStyles]::None)
}

<#
.SYNOPSIS
Converts a raw From and To OCR timestamp pair into a validated time range object.

.DESCRIPTION
Parses both endpoints, preserves autumn DST fall-back fold crossings, rejects identical non-fold timestamps, and orders reversed bounds chronologically.

.PARAMETER FromText
The normalized start timestamp string.

.PARAMETER ToText
The normalized end timestamp string.

.PARAMETER TimezoneIds
Platform-specific timezone identifiers used for DST fold detection.
#>
function ConvertTo-BridgeParsedTimeRange {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory)][string]$FromText,
        [Parameter(Mandatory)][string]$ToText,
        [Parameter()][AllowNull()][string[]]$TimezoneIds = @('GTB Standard Time', 'Europe/Athens')
    )

    $date1 = ConvertFrom-BridgeOcrTimestamp -Text $FromText
    $date2 = ConvertFrom-BridgeOcrTimestamp -Text $ToText

    if ($date1 -ge $date2) {
        $foldDuration = Resolve-BridgeDstFoldDuration -Start $date1 -End $date2 -TimezoneIds $TimezoneIds
        if ($null -ne $foldDuration) {
            return [PSCustomObject]@{
                From      = $date1
                To        = $date2
                ClosedFor = $foldDuration
            }
        }
        if ($date1 -eq $date2) {
            Write-Verbose -Message 'Οι ημερομηνίες OCR είναι ταυτόσημες και δεν ορίζουν θετικό χρονικό διάστημα.'
            return $null
        }
        $from = $date2
        $to = $date1
    } else {
        $from = $date1
        $to = $date2
    }

    return [PSCustomObject]@{
        From      = $from
        To        = $to
        ClosedFor = $to - $from
    }
}

<#
.SYNOPSIS
Shifts a spring-forward invalid wall-clock time forward by the timezone's actual DST transition delta.

.DESCRIPTION
Computes the offset jump across the spring-forward transition using offsets 3 hours before and after the invalid wall time so both 60-minute zones (such as Europe/Athens) and sub-hour DST zones (such as Lord Howe Standard Time) normalize accurately.

.PARAMETER WallTime
The local wall-clock timestamp to check.

.PARAMETER TimeZone
The resolved bridge TimeZoneInfo.
#>
function Resolve-BridgeTimeRangeInvalidWallTime {
    [CmdletBinding()]
    [OutputType([datetime])]
    param (
        [Parameter(Mandatory)][datetime]$WallTime,
        [Parameter(Mandatory)][System.TimeZoneInfo]$TimeZone
    )

    $candidate = [datetime]::SpecifyKind($WallTime, [System.DateTimeKind]::Unspecified)
    if (-not $TimeZone.IsInvalidTime($candidate)) {
        return $candidate
    }
    $delta = $TimeZone.GetUtcOffset($candidate.AddHours(3)) - $TimeZone.GetUtcOffset($candidate.AddHours(-3))
    return $candidate.Add($delta)
}

<#
.SYNOPSIS
Resolves UTC start and end instants when both endpoints lie inside the same autumn DST fall-back hour with From less than To.

.DESCRIPTION
Selects the earlier (+03:00) pass when NowUtc precedes the earlier end instant and the later (+02:00) pass otherwise, aligning multi-range projection with Resolve-BridgeWindowUtcBound.

.PARAMETER FromUnspec
The unspecified-kind local start timestamp.

.PARAMETER ToUnspec
The unspecified-kind local end timestamp.

.PARAMETER TimeZone
The resolved bridge TimeZoneInfo.

.PARAMETER NowUtc
Optional reference UTC instant used to choose between the first and second DST passes.
#>
function Resolve-BridgeSameFoldRangeUtc {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)][datetime]$FromUnspec,
        [Parameter(Mandatory)][datetime]$ToUnspec,
        [Parameter(Mandatory)][System.TimeZoneInfo]$TimeZone,
        [Parameter()][AllowNull()][Nullable[datetime]]$NowUtc = $null
    )

    $toOffsets = $TimeZone.GetAmbiguousTimeOffsets($ToUnspec)
    $fromOffsets = $TimeZone.GetAmbiguousTimeOffsets($FromUnspec)
    $earlierToOffset = $toOffsets | Sort-Object -Descending | Select-Object -First 1
    $earlierToUtc = [datetimeoffset]::new($ToUnspec, $earlierToOffset).UtcDateTime
    $useEarlierPass = ($null -ne $NowUtc) -and ($NowUtc -lt $earlierToUtc)
    $fOffset = if ($useEarlierPass) { $fromOffsets | Sort-Object -Descending | Select-Object -First 1 } else { $fromOffsets | Sort-Object | Select-Object -First 1 }
    $tOffset = if ($useEarlierPass) { $earlierToOffset } else { $toOffsets | Sort-Object | Select-Object -First 1 }
    return @{
        FromUtc = [datetimeoffset]::new($FromUnspec, $fOffset).UtcDateTime
        ToUtc   = [datetimeoffset]::new($ToUnspec, $tOffset).UtcDateTime
    }
}

<#
.SYNOPSIS
Converts a single unspecified local wall time to UTC, selecting earlier or later offset when ambiguous.

.DESCRIPTION
Uses GetAmbiguousTimeOffsets sorted descending when PreferEarlier is set and ascending otherwise, falling back to ConvertTimeToUtc for unambiguous times.

.PARAMETER WallTime
The unspecified-kind local wall-clock timestamp.

.PARAMETER TimeZone
The resolved bridge TimeZoneInfo.

.PARAMETER PreferEarlier
Selects the earlier UTC instant when WallTime is ambiguous.
#>
function ConvertTo-BridgeBoundEndpointUtc {
    [CmdletBinding()]
    [OutputType([datetime])]
    param (
        [Parameter(Mandatory)][datetime]$WallTime,
        [Parameter(Mandatory)][System.TimeZoneInfo]$TimeZone,
        [Parameter()][switch]$PreferEarlier
    )

    if (-not $TimeZone.IsAmbiguousTime($WallTime)) {
        return [System.TimeZoneInfo]::ConvertTimeToUtc($WallTime, $TimeZone)
    }
    $offsets = $TimeZone.GetAmbiguousTimeOffsets($WallTime)
    $offset = if ($PreferEarlier) { $offsets | Sort-Object -Descending | Select-Object -First 1 } else { $offsets | Sort-Object | Select-Object -First 1 }
    return [datetimeoffset]::new($WallTime, $offset).UtcDateTime
}

<#
.SYNOPSIS
Projects a parsed OCR range onto UTC instants using consistent DST gap and fold rules.

.DESCRIPTION
Shifts spring-forward invalid wall times forward by the timezone's actual DST delta and aligns autumn fall-back offset selection with Resolve-BridgeWindowUtcBound.

.PARAMETER Range
The parsed From/To time range object.

.PARAMETER TimeZone
Optional resolved bridge TimeZoneInfo.

.PARAMETER NowUtc
Optional reference UTC instant used to pick between the first and second autumn DST fold passes on same-fold ambiguous ranges.
#>
function ConvertTo-BridgeRangeUtcBound {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory)][PSCustomObject]$Range,
        [Parameter()][AllowNull()][System.TimeZoneInfo]$TimeZone,
        [Parameter()][AllowNull()][Nullable[datetime]]$NowUtc = $null
    )

    if ($null -eq $TimeZone) {
        return [PSCustomObject]@{
            Range   = $Range
            FromUtc = $Range.From
            ToUtc   = $Range.To
        }
    }
    $fromUnspec = Resolve-BridgeTimeRangeInvalidWallTime -WallTime $Range.From -TimeZone $TimeZone
    $toUnspec = Resolve-BridgeTimeRangeInvalidWallTime -WallTime $Range.To -TimeZone $TimeZone
    if ($TimeZone.IsAmbiguousTime($fromUnspec) -and $TimeZone.IsAmbiguousTime($toUnspec) -and ($Range.From -lt $Range.To)) {
        $sameFold = Resolve-BridgeSameFoldRangeUtc -FromUnspec $fromUnspec -ToUnspec $toUnspec -TimeZone $TimeZone -NowUtc $NowUtc
        $fromUtc = $sameFold.FromUtc
        $toUtc = $sameFold.ToUtc
    } else {
        $fromUtc = ConvertTo-BridgeBoundEndpointUtc -WallTime $fromUnspec -TimeZone $TimeZone -PreferEarlier
        $toUtc = ConvertTo-BridgeBoundEndpointUtc -WallTime $toUnspec -TimeZone $TimeZone
    }
    return [PSCustomObject]@{
        Range   = $Range
        FromUtc = $fromUtc
        ToUtc   = $toUtc
    }
}

<#
.SYNOPSIS
Constructs a multi-range OCR envelope carrying wall-clock endpoints, duration, and optional UTC bounds.

.DESCRIPTION
Attaches FromUtc and ToUtc only when a system timezone resolved so downstream ConvertFrom-BridgeOCRResult preserves exact cross-fold UTC boundaries.

.PARAMETER Earliest
The projected bound supplying the envelope start.

.PARAMETER Latest
The projected bound supplying the envelope end.

.PARAMETER Duration
The computed closure duration.

.PARAMETER HasZone
Indicates whether FromUtc and ToUtc represent resolved UTC instants.
#>
function New-BridgeMultiRangeEnvelope {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates an in-memory range envelope object without external side effects.')]
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory)][PSCustomObject]$Earliest,
        [Parameter(Mandatory)][PSCustomObject]$Latest,
        [Parameter(Mandatory)][timespan]$Duration,
        [Parameter(Mandatory)][bool]$HasZone
    )

    return [PSCustomObject]@{
        From      = $Earliest.Range.From
        To        = $Latest.Range.To
        ClosedFor = $Duration
        FromUtc   = if ($HasZone) { $Earliest.FromUtc } else { $null }
        ToUtc     = if ($HasZone) { $Latest.ToUtc } else { $null }
    }
}

<#
.SYNOPSIS
Selects the active or upcoming closure envelope across multiple explicit OCR ranges in one notice.

.DESCRIPTION
Parses every matched range, projects bounds into UTC instants to handle autumn DST folds and spring-forward gaps accurately, discards spring-forward collapsed intervals (ToUtc <= FromUtc), drops already-expired ranges when any active or future range remains, and preserves FromUtc and ToUtc on the returned envelope.

.PARAMETER RangeMatches
Explicit connector-matched OCR range regex matches.

.PARAMETER TimezoneIds
Platform-specific timezone identifiers used to compute the current bridge UTC instant.
#>
function Select-BridgeMultiTimeRange {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory)][System.Text.RegularExpressions.MatchCollection]$RangeMatches,
        [Parameter()][AllowNull()][string[]]$TimezoneIds = @('GTB Standard Time', 'Europe/Athens')
    )

    $zone = Resolve-BridgeTimeRangeZone -TimezoneIds $TimezoneIds
    $hasZone = $null -ne $zone
    $nowComparable = if ($hasZone) { (Get-Date).ToUniversalTime() } else { Get-Date }
    $nowUtc = if ($hasZone) { $nowComparable } else { $null }
    $projected = [System.Collections.Generic.List[PSCustomObject]]::new($RangeMatches.Count)
    foreach ($rm in $RangeMatches) {
        $fromStr = $script:OcrWhitespaceRegex.Replace($rm.Groups['From'].Value, ' ')
        $toStr = $script:OcrWhitespaceRegex.Replace($rm.Groups['To'].Value, ' ')
        $item = ConvertTo-BridgeParsedTimeRange -FromText $fromStr -ToText $toStr -TimezoneIds $TimezoneIds
        if ($null -eq $item) {
            return $null
        }
        $bound = ConvertTo-BridgeRangeUtcBound -Range $item -TimeZone $zone -NowUtc $nowUtc
        if ($bound.ToUtc -gt $bound.FromUtc) {
            $projected.Add($bound)
        }
    }
    if ($projected.Count -eq 0) {
        return $null
    }

    $remaining = @($projected | Where-Object -FilterScript { $_.ToUtc -gt $nowComparable })
    if ($remaining.Count -eq 0) {
        $lastExpired = $projected | Sort-Object -Property ToUtc -Descending | Select-Object -First 1
        return (New-BridgeMultiRangeEnvelope -Earliest $lastExpired -Latest $lastExpired -Duration $lastExpired.Range.ClosedFor -HasZone $hasZone)
    }
    $earliest = $remaining | Sort-Object -Property FromUtc | Select-Object -First 1
    $latest = $remaining | Sort-Object -Property ToUtc -Descending | Select-Object -First 1
    return (New-BridgeMultiRangeEnvelope -Earliest $earliest -Latest $latest -Duration ($latest.ToUtc - $earliest.FromUtc) -HasZone $hasZone)
}

<#
.SYNOPSIS
Εξάγει χρονικό εύρος από κείμενο OCR.

.DESCRIPTION
Η ConvertTo-BridgeTimeRange αναλύει γραμμές κειμένου από OCR
και εξάγει ημερομηνίες/ώρες για να δημιουργήσει χρονικό εύρος
κλεισίματος γέφυρας.

.PARAMETER Lines
Πίνακας με γραμμές κειμένου από OCR ανάλυση.

.PARAMETER TimezoneIds
Προαιρετικά αναγνωριστικά ζώνης ώρας για ανίχνευση φθινοπωρινής αλλαγής DST.

.OUTPUTS
[PSCustomObject] - Αντικείμενο με ιδιότητες From, To και ClosedFor, ή $null αν αποτύχει.
#>
function ConvertTo-BridgeTimeRange {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string[]]$Lines,
        [Parameter()]
        [AllowNull()]
        [string[]]$TimezoneIds = @('GTB Standard Time', 'Europe/Athens')
    )
    try {
        $text = $Lines -join "`n"

        $bmatches = $script:OcrTokenRegex.Matches($text)

        if ($bmatches.Count -lt 2) {
            Write-Verbose -Message "Δεν βρέθηκαν επαρκείς ημερομηνίες και ώρες για ανάλυση στο κείμενο OCR."
            return $null
        }

        $rangeMatches = $script:OcrRangeRegex.Matches($text)
        $malformedMatches = $script:OcrMalformedRangeRegex.Matches($text)
        if ($malformedMatches.Count -gt $rangeMatches.Count) {
            Write-Verbose -Message 'Εντοπίστηκε μη έγκυρη τελική ώρα μετά από συνδετικό εύρους OCR.'
            return $null
        }
        if ($rangeMatches.Count -gt 1) {
            return (Select-BridgeMultiTimeRange -RangeMatches $rangeMatches -TimezoneIds $TimezoneIds)
        }

        $pair = Resolve-BridgeOcrDatePair -Text $text -TokenMatches $bmatches
        return (ConvertTo-BridgeParsedTimeRange -FromText $pair.FromText -ToText $pair.ToText -TimezoneIds $TimezoneIds)
    }
    catch {
        Write-Warning -Message "Αποτυχία ανάλυσης ημερομηνιών OCR: $($_.Exception.Message)"
        return $null
    }
}
