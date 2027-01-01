$script:StatusHtmlRegexOpts = [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
$script:StatusHtmlRegexTimeout = [TimeSpan]::FromSeconds(2)
$script:InfoPhpImageRegex = [regex]::new('(?:^|/)info\.php(?:\?\d+)?(?:$|[?#])', $script:StatusHtmlRegexOpts, $script:StatusHtmlRegexTimeout)
$script:ScheduleImageSrcRegex = [regex]::new('(?:^|/)image-bridge-open-with-schedule[^/?#]*\.php(?:[?#]|$)', $script:StatusHtmlRegexOpts, $script:StatusHtmlRegexTimeout)
$script:StatusPatternStrings = @{
    Maintenance        = '(?:^|/)image-bridge-close-for-maintenance\.php(?:[?#]|$)'
    SchedulePoseidonia = '(?:^|/)image-bridge-open-with-schedule-posidonia\.php(?:[?#]|$)'
    ScheduleIsthmia    = '(?:^|/)image-bridge-open-with-schedule-isthmia\.php(?:[?#]|$)'
    AlwaysClose        = '(?:^|/)image-bridge-always-close\.php(?:[?#]|$)'
    OpenNoSchedule     = '(?:^|/)image-bridge-open-no-schedule\.php(?:[?#]|$)'
}

<#
.SYNOPSIS
Checks whether an extracted image source shares the configured BaseImage origin.

.DESCRIPTION
Accepts relative URLs and absolute HTTPS URLs whose host and port match BaseImage, rejecting untrusted third-party origins before status matching.

.PARAMETER Src
The extracted image src attribute value.

.PARAMETER BaseUrl
The configured BaseImage URL.
#>
function Test-BridgeCandidateImageOrigin {
    param (
        [string]$Src,
        [string]$BaseUrl
    )

    if ([string]::IsNullOrWhiteSpace($Src)) {
        return $false
    }
    $baseUri = $null
    if (-not [uri]::TryCreate($BaseUrl.TrimEnd('/') + '/', [UriKind]::Absolute, [ref]$baseUri)) {
        return $true
    }
    $candidateUri = $null
    if (-not [uri]::TryCreate($baseUri, $Src, [ref]$candidateUri)) {
        return $false
    }
    if ($candidateUri.Scheme -ne 'https' -or -not [string]::IsNullOrEmpty($candidateUri.UserInfo)) {
        return $false
    }
    $baseHost = $baseUri.DnsSafeHost.ToLowerInvariant()
    $candHost = $candidateUri.DnsSafeHost.ToLowerInvariant()
    $hostMatches = ($candHost -ceq $baseHost) -or ($baseHost.StartsWith('www.') -and $candHost -ceq $baseHost.Substring(4))
    return $hostMatches -and ($candidateUri.Port -eq $baseUri.Port)
}

<#
.SYNOPSIS
Filters candidate bridge images to trusted origin entries and detects info/schedule indicators.

.DESCRIPTION
Discards cross-origin image tags unless they contain an @ credential signal (which downstream validation must reject) and returns trusted entries, queryless paths, and info/schedule flags.

.PARAMETER BridgeImages
The bridge image entries extracted from a location panel.

.PARAMETER BaseUrl
Optional BaseImage URL used for origin filtering.

.OUTPUTS
[hashtable]
#>
function Get-BridgeTrustedImageCandidate {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter()][AllowNull()][AllowEmptyCollection()][object[]]$BridgeImages = @(),
        [Parameter()][AllowNull()][AllowEmptyString()][string]$BaseUrl = ''
    )

    $hasInfo = $false
    $hasSchedule = $false
    $trustedImages = [System.Collections.Generic.List[object]]::new()
    $trustedPaths = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @($BridgeImages)) {
        $s = [string]$entry.src
        $keepForCheck = $s.Contains('@') -or [string]::IsNullOrEmpty($BaseUrl) -or (Test-BridgeCandidateImageOrigin -Src $s -BaseUrl $BaseUrl)
        if (-not $keepForCheck) { continue }
        $trustedImages.Add($entry)
        $qIdx = $s.IndexOfAny([char[]]@('?', '#'))
        $trustedPaths.Add($(if ($qIdx -ge 0) { $s.Substring(0, $qIdx) } else { $s }))
        if ($script:InfoPhpImageRegex.IsMatch($s)) { $hasInfo = $true }
        if ($script:ScheduleImageSrcRegex.IsMatch($s)) { $hasSchedule = $true }
    }
    return @{
        Images      = $trustedImages
        Paths       = $trustedPaths
        HasInfo     = $hasInfo
        HasSchedule = $hasSchedule
    }
}

<#
.SYNOPSIS
Matches bridge images against ordered status patterns and detects auxiliary info and schedule images in one call.

.DESCRIPTION
Filters candidate images by BaseUrl origin when supplied, extracts URI path portions before matching basename-anchored status patterns, and checks info.php and schedule image flags.

.PARAMETER BridgeImages
The bridge image entries extracted from a location panel.

.PARAMETER StatusPatterns
Ordered map of localized status labels to regex pattern strings.

.PARAMETER BaseUrl
Optional BaseImage URL used to discard cross-origin image tags before status matching.
#>
function Find-BridgeStatusPatternMatch {
    param (
        [object[]]$BridgeImages,
        [System.Collections.IDictionary]$StatusPatterns,
        [string]$BaseUrl = ''
    )

    $candidates = Get-BridgeTrustedImageCandidate -BridgeImages $BridgeImages -BaseUrl $BaseUrl
    foreach ($statusEntry in $StatusPatterns.GetEnumerator()) {
        $rx = [regex]::new([string]$statusEntry.Value, $script:StatusHtmlRegexOpts, $script:StatusHtmlRegexTimeout)
        for ($i = 0; $i -lt $candidates.Paths.Count; $i++) {
            if ($rx.IsMatch($candidates.Paths[$i])) {
                return @{
                    Status      = $statusEntry.Key
                    Image       = $candidates.Images[$i]
                    HasInfo     = $candidates.HasInfo
                    HasSchedule = $candidates.HasSchedule
                }
            }
        }
    }
    return $null
}

<#
.SYNOPSIS
Αντιστοιχίζει τις εικόνες μιας τοποθεσίας με την ενεργή κατάσταση γέφυρας.

.DESCRIPTION
Συνδυάζει τα μοτίβα κατάστασης και τις εικόνες μιας τοποθεσίας σε εγγραφή για τη ληφθείσα σελίδα.

.PARAMETER Location
Η τοποθεσία της γέφυρας που αξιολογείται.

.PARAMETER BridgeImages
Οι εικόνες που εντοπίστηκαν για την τοποθεσία.

.PARAMETER StatusPatterns
Τα μοτίβα κειμένου για την αναγνώριση της κατάστασης.

.PARAMETER Timestamp
Η χρονική στιγμή που αντιστοιχεί στα δεδομένα της σελίδας.

.PARAMETER BaseUrl
Το βασικό URL για την επίλυση σχετικών διευθύνσεων εικόνων.

.PARAMETER Configuration
Η διαμόρφωση της BridgeWatcher που χρησιμοποιεί η συνάρτηση.
#>
function Resolve-BridgeLocationStatus {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Location,
        [Parameter(Mandatory)][ValidateNotNull()][object[]]$BridgeImages,
        [Parameter(Mandatory)][ValidateNotNull()][System.Collections.IDictionary]$StatusPatterns,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Timestamp,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$BaseUrl,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )
    $match = Find-BridgeStatusPatternMatch -BridgeImages $BridgeImages -StatusPatterns $StatusPatterns -BaseUrl $BaseUrl
    if ($null -eq $match) {
        return $null
    }
    $status = $match.Status
    $isOpen = $status -eq $Configuration.Statuses.Open
    if ($isOpen -and -not $match.HasInfo) {
        Write-BridgeLogSafe -Stage 'Ανάλυση' -Message "Λείπει η εικόνα info.php για $Location ($status). Η γέφυρα θα θεωρηθεί Ανοιχτή, αλλά ενδέχεται να υπάρχει σφάλμα." -Level 'Warning' -Configuration $Configuration -WarningPrefix 'Missing info image log write failed'
    }
    Write-BridgeLogSafe -Stage 'Ανάλυση' -Message "✅ Εντοπίστηκε: Γέφυρα: $Location Κατάσταση: $status" -Level 'Debug' -Configuration $Configuration -WarningPrefix 'Bridge detection log write failed'
    $newBridgeStatusObjectSplat = @{
        Location      = $Location
        Status        = $status
        Timestamp     = $Timestamp
        ImageSrc      = $match.Image.src
        BaseUrl       = $BaseUrl
        Configuration = $Configuration
    }
    $entry = Get-BridgeStatusObject @newBridgeStatusObjectSplat
    if ($isOpen -and $match.HasSchedule) {
        $entry.PSObject.Properties.Add([System.Management.Automation.PSNoteProperty]::new('HasScheduleImage', $true))
    }
    return $entry
}

<#
.SYNOPSIS
Αναλύει HTML και επιστρέφει καταστάσεις γέφυρας.
.DESCRIPTION
Η Get-BridgeStatusFromHtml αναλύει HTML περιεχόμενο και επιστρέφει
την τρέχουσα κατάσταση για κάθε γέφυρα που ανιχνεύεται.
.PARAMETER Html
Το HTML περιεχόμενο σε μορφή string.
.PARAMETER Timestamp
Η χρονική στιγμή συλλογής του HTML.
.OUTPUTS
[pscustomobject[]] - Καταστάσεις γέφυρας με ονόματα και timestamps.
.EXAMPLE
Get-BridgeStatusFromHtml -Html $htmlContent -Timestamp (Get-Date)
.NOTES
Χρησιμοποιεί invariant compiled regexes με χρονικό όριο MatchTimeout και προτεραιότητα PermanentlyClosed.

.PARAMETER Configuration
Η διαμόρφωση της BridgeWatcher που χρησιμοποιεί η συνάρτηση.
#>
function Get-BridgeStatusFromHtml {
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param (
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Html,
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Timestamp,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )

    $baseUrl = $Configuration.Urls.BaseImage
    $patterns = [ordered]@{
        'poseidonia' = [ordered]@{
            ($Configuration.Statuses.PermanentlyClosed)    = $script:StatusPatternStrings.AlwaysClose
            ($Configuration.Statuses.ClosedForMaintenance) = $script:StatusPatternStrings.Maintenance
            ($Configuration.Statuses.ClosedWithSchedule)   = $script:StatusPatternStrings.SchedulePoseidonia
            ($Configuration.Statuses.Open)                 = $script:StatusPatternStrings.OpenNoSchedule
        }
        'isthmia'    = [ordered]@{
            ($Configuration.Statuses.PermanentlyClosed)    = $script:StatusPatternStrings.AlwaysClose
            ($Configuration.Statuses.ClosedForMaintenance) = $script:StatusPatternStrings.Maintenance
            ($Configuration.Statuses.ClosedWithSchedule)   = $script:StatusPatternStrings.ScheduleIsthmia
            ($Configuration.Statuses.Open)                 = $script:StatusPatternStrings.OpenNoSchedule
        }
    }
    $result = [System.Collections.Generic.List[PSCustomObject]]::new()
    Enter-BridgeLogBatch
    try {
        foreach ($location in $patterns.Keys) {
            Write-BridgeLogSafe -Stage 'Ανάλυση' -Message "➤ Επεξεργασία: $location" -Level 'Debug' -Configuration $Configuration -WarningPrefix 'Location processing log write failed'
            $bridgeImages = Get-BridgeImage -HtmlContent $Html -Location $location -Configuration $Configuration
            if (-not $bridgeImages) {
                Write-BridgeLogSafe -Stage 'Σφάλμα' -Message "❌ Δεν εντοπίστηκαν εικόνες για $location" -Level 'Warning' -Configuration $Configuration -WarningPrefix 'Missing bridge images log write failed'
                $errorRecord = [System.Management.Automation.ErrorRecord]::new(
                    ([System.Exception]::new("Δεν βρέθηκαν εικόνες για το $location.")),
                    'BridgeImagesNotFound',
                    [System.Management.Automation.ErrorCategory]::ObjectNotFound,
                    $location
                )
                $PSCmdlet.WriteError($errorRecord)
                continue
            }
            Write-BridgeLogSafe -Stage 'Ανάλυση' -Message '✔ Εικόνες:' -Level 'Debug' -Configuration $Configuration -WarningPrefix 'Bridge image list header log write failed'
            $imageLines = [System.Collections.Generic.List[string]]::new()
            foreach ($imgEntry in $bridgeImages) {
                $imageLines.Add("  • $(Get-BridgeSanitizedDisplayUrl -Url ([string]$imgEntry.src) -BaseUrl $baseUrl)")
            }
            Write-BridgeLogSafe -Stage 'Ανάλυση' -Message ($imageLines -join "`n") -Level 'Debug' -Configuration $Configuration -WarningPrefix 'Bridge image list log write failed'
            $statusObject = Resolve-BridgeLocationStatus -Location $location -BridgeImages @($bridgeImages) -StatusPatterns $patterns[$location] -Timestamp $Timestamp -BaseUrl $baseUrl -Configuration $Configuration
            if ($null -ne $statusObject) {
                $result.Add($statusObject)
            } else {
                Write-BridgeLogSafe -Stage 'Σφάλμα' -Message "❌ Δεν βρέθηκε έγκυρη εικόνα κατάστασης για $location" -Level 'Warning' -Configuration $Configuration -WarningPrefix 'Invalid bridge status pattern log write failed'
                $errorRecord = [System.Management.Automation.ErrorRecord]::new(
                    ([System.Exception]::new("Δεν βρέθηκε έγκυρη εικόνα κατάστασης για το $location.")),
                    'BridgeStatusPatternNotFound',
                    [System.Management.Automation.ErrorCategory]::ParserError,
                    $location
                )
                $PSCmdlet.WriteError($errorRecord)
            }
        }
    } finally {
        $script:LastParsedHtml = $null
        $script:LastParsedPanelBlocks = $null
        Exit-BridgeLogBatch
    }
    return $result.ToArray()
}
