$script:InfoPhpImagePattern = '(?i)(?:^|/)info\.php\?\d+'
$script:ScheduleImageSrcPattern = '(?i)(?:^|/)image-bridge-open-with-schedule[^/?#]*\.php(?:[?#]|$)'
$script:StatusPatternStrings = @{
    Maintenance        = '(?i)(?:^|/)image-bridge-close-for-maintenance\.php(?:[?#]|$)'
    SchedulePoseidonia = '(?i)(?:^|/)image-bridge-open-with-schedule-posidonia\.php(?:[?#]|$)'
    ScheduleIsthmia    = '(?i)(?:^|/)image-bridge-open-with-schedule-isthmia\.php(?:[?#]|$)'
    AlwaysClose        = '(?i)(?:^|/)image-bridge-always-close\.php(?:[?#]|$)'
    OpenNoSchedule     = '(?i)(?:^|/)image-bridge-open-no-schedule\.php(?:[?#]|$)'
}
$script:StatusPathSplitChars = [char[]]@('?', '#')

<#
.SYNOPSIS
Matches bridge images against ordered status patterns and detects auxiliary info and schedule images in one call.

.DESCRIPTION
Scans BridgeImages for info.php and schedule image flags while locating the first matching status pattern without per-pattern helper calls.

.PARAMETER BridgeImages
The bridge image entries extracted from a location panel.

.PARAMETER StatusPatterns
Ordered map of localized status labels to regex pattern strings.
#>
function Find-BridgeStatusPatternMatch {
    param (
        [object[]]$BridgeImages,
        [System.Collections.IDictionary]$StatusPatterns
    )

    $hasInfo = $false
    $hasSchedule = $false
    $srcPaths = [string[]]::new($BridgeImages.Count)
    for ($i = 0; $i -lt $BridgeImages.Count; $i++) {
        $s = ([string]$BridgeImages[$i].src).Trim()
        $p = $s.Split($script:StatusPathSplitChars, 2)[0]
        $srcPaths[$i] = $p
        if ($s -match $script:InfoPhpImagePattern) {
            $hasInfo = $true
        }
        if ($p -match $script:ScheduleImageSrcPattern) {
            $hasSchedule = $true
        }
    }
    foreach ($statusEntry in $StatusPatterns.GetEnumerator()) {
        $pattern = [string]$statusEntry.Value
        for ($i = 0; $i -lt $srcPaths.Length; $i++) {
            if ($srcPaths[$i] -match $pattern) {
                return @{
                    Status      = $statusEntry.Key
                    Image       = $BridgeImages[$i]
                    HasInfo     = $hasInfo
                    HasSchedule = $hasSchedule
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
    $match = Find-BridgeStatusPatternMatch -BridgeImages $BridgeImages -StatusPatterns $StatusPatterns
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
Χρησιμοποιεί regex και structured parsing για ανάλυση.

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
            ($Configuration.Statuses.ClosedForMaintenance) = $script:StatusPatternStrings.Maintenance
            ($Configuration.Statuses.ClosedWithSchedule)   = $script:StatusPatternStrings.SchedulePoseidonia
            ($Configuration.Statuses.PermanentlyClosed)    = $script:StatusPatternStrings.AlwaysClose
            ($Configuration.Statuses.Open)                 = $script:StatusPatternStrings.OpenNoSchedule
        }
        'isthmia'    = [ordered]@{
            ($Configuration.Statuses.ClosedForMaintenance) = $script:StatusPatternStrings.Maintenance
            ($Configuration.Statuses.ClosedWithSchedule)   = $script:StatusPatternStrings.ScheduleIsthmia
            ($Configuration.Statuses.PermanentlyClosed)    = $script:StatusPatternStrings.AlwaysClose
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
        Exit-BridgeLogBatch
    }
    return $result.ToArray()
}
