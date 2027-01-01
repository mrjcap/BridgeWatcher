<#
.SYNOPSIS
Sets a named property on either a dictionary or a PSObject bridge entry.
.DESCRIPTION
Assigns the key directly for IDictionary entries or attaches a NoteProperty via Add-Member -Force for PSObject entries.
.PARAMETER Entry
The bridge state entry to update in memory.
.PARAMETER PropertyName
The property or dictionary key name to set.
.PARAMETER Value
The value to assign.
#>
function Set-BridgeEntryProperty {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Updates an in-memory bridge status object without external side effects.')]
    param(
        [object]$Entry,
        [string]$PropertyName,
        [object]$Value
    )
    if ($Entry -is [System.Collections.IDictionary]) {
        $Entry[$PropertyName] = $Value
    } else {
        $Entry.PSObject.Properties.Add([System.Management.Automation.PSNoteProperty]::new($PropertyName, $Value))
    }
}

$script:BridgeOcrMetadataProps = @('ScheduleState', 'From', 'To', 'ClosedFor', 'OpensIn', 'Note1', 'Note2')

<#
.SYNOPSIS
Extracts the standard OCR schedule properties from a dictionary or PSObject into a hashtable.

.DESCRIPTION
Reads all seven schedule metadata keys in a single pass without StrictMode errors or repeated per-property helper calls.

.PARAMETER InputObject
The OCR result dictionary or PSObject to inspect.
#>
function Get-BridgeOcrFieldMap {
    param (
        [object]$InputObject
    )

    $map = @{
        ScheduleState = $null
        From          = $null
        To            = $null
        ClosedFor     = $null
        OpensIn       = $null
        Note1         = $null
        Note2         = $null
    }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($k in $script:BridgeOcrMetadataProps) {
            $map[$k] = $InputObject[$k]
        }
        return $map
    }
    foreach ($p in $InputObject.PSObject.Properties) {
        if ($map.ContainsKey($p.Name)) {
            $map[$p.Name] = $p.Value
        }
    }
    return $map
}

<#
.SYNOPSIS
Copies schedule fields from the OCR result into the bridge state.
.DESCRIPTION
Updates either a dictionary or a status object in memory.
.PARAMETER Entry
The bridge state to update.
.PARAMETER OcrResult
The parsed OCR schedule.
#>
function Set-BridgeEntryOcrMetadata {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Ενημερώνει μόνο αντικείμενο στη μνήμη χωρίς εξωτερικές αλλαγές συστήματος.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Το Metadata αποτελεί καθιερωμένο συλλογικό όρο.')]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][object]$Entry,
        [Parameter(Mandatory)][ValidateNotNull()][object]$OcrResult
    )
    $fields = Get-BridgeOcrFieldMap -InputObject $OcrResult
    $entryIsDict = $Entry -is [System.Collections.IDictionary]
    foreach ($prop in $script:BridgeOcrMetadataProps) {
        if ($entryIsDict) {
            $Entry[$prop] = $fields[$prop]
        } else {
            $Entry.PSObject.Properties.Add([System.Management.Automation.PSNoteProperty]::new($prop, $fields[$prop]))
        }
    }
    $ocrHash = Get-BridgeOptionalProperty -InputObject $OcrResult -PropertyName 'ImageHash'
    if (-not [string]::IsNullOrEmpty([string]$ocrHash)) {
        Set-BridgeEntryProperty -Entry $Entry -PropertyName 'ImageHash' -Value $ocrHash
    }
}

<#
.SYNOPSIS
Builds a scheduled closure notification.
.DESCRIPTION
Formats the title and message for a future, active, or expired schedule.
.PARAMETER Entry
The bridge whose schedule is being reported.
.PARAMETER OcrResult
The parsed schedule.
#>
function Get-BridgeScheduledNotificationContent {
    param(
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Entry,
        [Parameter(Mandatory)][ValidateNotNull()][object]$OcrResult
    )

    $fields = Get-BridgeOcrFieldMap -InputObject $OcrResult
    $fromVal = $fields['From']
    $toVal = $fields['To']
    $closedForVal = $fields['ClosedFor']
    $opensInVal = $fields['OpensIn']
    $note1Val = $fields['Note1']
    $note2Val = $fields['Note2']
    $scheduleState = $fields['ScheduleState']

    $isExpired = ($scheduleState -eq 'Expired') -or ($closedForVal -eq 'Ολοκληρώθηκε')
    $isFuture = (-not $isExpired) -and (($scheduleState -eq 'Future') -or ($note2Val -match 'θα κλείσει'))

    $title = if ($isFuture) {
        "🚧 Η γέφυρα $($Entry.GefyraName) θα κλείσει με πρόγραμμα"
    } elseif ($isExpired) {
        "ℹ️ Το πρόγραμμα κλεισίματος της γέφυρας $($Entry.GefyraName) ολοκληρώθηκε"
    } else {
        "🚧 Η γέφυρα $($Entry.GefyraName) έκλεισε"
    }

    $message = "Από: $fromVal Έως: $toVal`n"
    if ($closedForVal) { $message += "Κλειστή για: $closedForVal`n" }
    if (-not $isFuture -and -not $isExpired -and $opensInVal) { $message += "Ανοίγει σε: $opensInVal`n" }
    if (-not $isFuture -and $note1Val) { $message += "Σημείωση: $note1Val`n" }
    if ($note2Val) { $message += "$note2Val`n" }

    return @{
        Title   = $title
        Message = $message
    }
}

<#
.SYNOPSIS
Logs an OCR failure and delivers a deduplicated fallback alert for the affected bridge entry.

.DESCRIPTION
Sanitizes URLs in the failure message, clears ImageHash only on transient failures, skips duplicate fallbacks for the same hash, and records FallbackNotifiedImageHash after successful delivery.

.PARAMETER Entry
The bridge status entry whose OCR failed.

.PARAMETER EntryImageUrl
The schedule image URL associated with the failure.

.PARAMETER OcrError
The ErrorRecord raised during OCR retrieval or parsing.

.PARAMETER OcrDownloadedHash
Optional MD5 hash of the image downloaded inside OCR.

.PARAMETER Notification
Shared Pushover or provider notification splat hashtable.
#>
function Send-BridgeOcrFailureFallback {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][object]$Entry,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$EntryImageUrl,
        [Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$OcrError,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$OcrDownloadedHash,
        [Parameter(Mandatory)][hashtable]$Notification
    )

    $entryHash = Get-BridgeOptionalProperty -InputObject $Entry -PropertyName 'ImageHash'
    $notifiedHash = Get-BridgeOptionalProperty -InputObject $Entry -PropertyName 'FallbackNotifiedImageHash'
    $isPermanentFailure = ($OcrError.Exception.Data['BridgeOcrFatal'] -eq $true) -or
        ($OcrError.Exception.Message -match '(?i)\b(400|401|403|413)\b|unauthorized|forbidden|invalid api key|no usable closure schedule')
    if ($entryHash -and -not $isPermanentFailure) {
        $Entry.ImageHash = $null
    }
    $failedHash = if ($entryHash) { $entryHash } else { $OcrDownloadedHash }
    $baseImageUrl = $Notification.Configuration.Urls.BaseImage
    $safeDisplayUrl = Format-BridgeSafeTargetUrl -Url $EntryImageUrl -BaseUrl $baseImageUrl
    $safeOcrMessage = Format-BridgeSafeErrorMessage -Message ([string]$OcrError.Exception.Message) -BaseUrl $baseImageUrl
    $writeBridgeLogSplat = @{
        Stage         = 'Σφάλμα'
        Message       = "❌ Απέτυχε η OCR για $($safeDisplayUrl): $safeOcrMessage"
        Level         = 'Warning'
        WarningPrefix = 'OCR failure log write failed'
    }
    Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Notification.Configuration
    Write-Warning -Message "OCR failed for $($safeDisplayUrl): $safeOcrMessage" -WarningAction Continue
    if ($failedHash -and $failedHash -eq $notifiedHash) { return }
    $fallbackMessage = if ($failedHash) {
        "Δεν κατέστη δυνατή η αυτόματη ανάγνωση του προγράμματος κλεισίματος. Δείτε την εικόνα εδώ: $safeDisplayUrl"
    } else {
        "Η εικόνα του προγράμματος κλεισίματος δεν ήταν προσωρινά διαθέσιμη για λήψη. Θα γίνει νέα προσπάθεια αυτόματης ανάγνωσης: $safeDisplayUrl"
    }
    Send-BridgeNotification @Notification -Title "🚧 Η γέφυρα $($Entry.GefyraName) έκλεισε με πρόγραμμα" -Message $fallbackMessage
    if ($failedHash) {
        Set-BridgeEntryProperty -Entry $Entry -PropertyName 'FallbackNotifiedImageHash' -Value $failedHash
    }
}

<#
.SYNOPSIS
Reads a closure schedule and delivers its notification.
.DESCRIPTION
Retries failed OCR on the next poll. Records a fallback only after successful delivery.
.PARAMETER Entry
The bridge state to update with OCR metadata or fallback delivery status.
.PARAMETER EntryImageUrl
The schedule image to read.
.PARAMETER ApiKey
The credential for the OCR request.
.PARAMETER Notification
Delivery parameters shared by scheduled and fallback notifications.
.PARAMETER OcrFailed
Batch failure flag used to warn once after processing all entries.
#>
function Invoke-BridgeScheduledClosureNotification {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Entry,
        [AllowNull()][string]$EntryImageUrl,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ApiKey,
        [Parameter(Mandatory)][hashtable]$Notification,
        [Parameter(Mandatory)][ref]$OcrFailed
    )

    $ocrDownloadedHash = $null
    $ocrSplat = @{
        ApiKey              = $ApiKey
        ImageUri            = $entryImageUrl
        ErrorAction         = 'Stop'
        Configuration       = $Notification.Configuration
        DownloadedImageHash = [ref]$ocrDownloadedHash
    }
    $notifiedHash = Get-BridgeOptionalProperty -InputObject $entry -PropertyName 'FallbackNotifiedImageHash'
    $ocrResult = $null
    $ocrError = $null
    try {
        $ocrResult = Invoke-BridgeOCRGoogleCloud @ocrSplat
        if ($null -eq $ocrResult) {
            throw 'OCR returned no usable closure schedule.'
        }
    } catch {
        $ocrError = $_
    }
    if ($null -eq $ocrError) {
        Set-BridgeEntryOcrMetadata -Entry $entry -OcrResult $ocrResult
        $content = Get-BridgeScheduledNotificationContent -Entry $entry -OcrResult $ocrResult
        Send-BridgeNotification @Notification @content
        if ($notifiedHash) { Set-BridgeEntryProperty -Entry $entry -PropertyName 'FallbackNotifiedImageHash' -Value $null }
        if (Get-BridgeOptionalProperty -InputObject $entry -PropertyName 'MinimumTo') {
            Set-BridgeEntryProperty -Entry $entry -PropertyName 'MinimumTo' -Value $null
        }
        return
    }
    $OcrFailed.Value = $true
    Send-BridgeOcrFailureFallback -Entry $entry -EntryImageUrl $EntryImageUrl -OcrError $ocrError -OcrDownloadedHash $ocrDownloadedHash -Notification $Notification
}

<#
.SYNOPSIS
Στέλνει ειδοποίηση ότι η γέφυρα έκλεισε.

.DESCRIPTION
Η Invoke-BridgeClosedNotification δημιουργεί και αποστέλλει ειδοποίηση
όταν εντοπιστεί κλείσιμο της γέφυρας.

.PARAMETER CurrentState
Η λίστα καταστάσεων των γεφυρών.

.PARAMETER ApiKey
Το κλειδί API για την υπηρεσία Google OCR.

.PARAMETER PoUserKey
Το Pushover User Key του παραλήπτη.

.PARAMETER PoApiKey
Το Pushover API Token της εφαρμογής.

.PARAMETER Configuration
Το αντικείμενο διαμόρφωσης που περιέχει τις ρυθμίσεις.

.PARAMETER NotificationProvider
Προαιρετικό script block που λειτουργεί ως εναλλακτικός πάροχος ειδοποιήσεων.

.OUTPUTS
Κανένα (void).
#>
function Invoke-BridgeClosedNotification {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'ApiKey', Justification = 'Keys are provided securely from the environment')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'PoUserKey', Justification = 'Keys are provided securely from the environment')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'PoApiKey', Justification = 'Keys are provided securely from the environment')]
    [CmdletBinding(DefaultParameterSetName = 'Pushover')]
    [OutputType([void])]
    param (
        [Parameter(Mandatory, ValueFromPipeline)]
        [object]$CurrentState,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$ApiKey,

        [Parameter(Mandatory, ParameterSetName = 'Pushover')]
        [ValidateNotNullOrEmpty()]
        [string]$PoUserKey,

        [Parameter(Mandatory, ParameterSetName = 'Pushover')]
        [ValidateNotNullOrEmpty()]
        [string]$PoApiKey,

        [Parameter(Mandatory, ParameterSetName = 'CustomProvider')]
        [ValidateNotNull()]
        [scriptblock]$NotificationProvider,

        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [PSCustomObject]$Configuration
    )

    begin {
        $ocrFailed = $false

        $notification = @{
            Type = 'Closed'; Configuration = $Configuration; Provider = $NotificationProvider
            PoUser = $PoUserKey; PoApi = $PoApiKey
        }
    }

    process {
        foreach ($entry in $CurrentState) {
            if ($null -eq $entry) { continue }

            $entryTimestamp = Get-BridgeOptionalProperty -InputObject $entry -PropertyName 'Timestamp'
            $entryImageUrl = Get-BridgeOptionalProperty -InputObject $entry -PropertyName 'ImageUrl'
            $safeEntryImageUrl = Get-BridgeSanitizedDisplayUrl -Url $entryImageUrl -BaseUrl $Configuration.Urls.BaseImage

            switch ($entry.GefyraStatus) {
                { $_ -in @($Configuration.Statuses.ClosedForMaintenance, $Configuration.Statuses.PermanentlyClosed) } {
                    $isMaintenance = $_ -eq $Configuration.Statuses.ClosedForMaintenance
                    $statusText = if ($isMaintenance) { "κλειστή για συντήρηση" } else { "μόνιμα κλειστή" }

                    $logDetails = @"
🛑 $($statusText): $($entry.GefyraName)
Χρονική στιγμή: $entryTimestamp
Εικόνα: $safeEntryImageUrl
Μέθοδος: Άμεση ειδοποίηση (χωρίς OCR)
"@
                    $writeBridgeLogSplat = @{
                        Stage   = 'Ειδοποίηση'
                        Message = $logDetails
                        Level   = 'Debug'
                    }
                    Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration -WarningPrefix 'Immediate closure log write failed'
                    $title   = "🚧 Η γέφυρα $($entry.GefyraName) είναι $statusText"
                    $message = "Η γέφυρα $($entry.GefyraName) είναι $statusText. Επιλέξτε άλλη διαδρομή."
                    Send-BridgeNotification @notification -Title $title -Message $message
                }
                ($Configuration.Statuses.ClosedWithSchedule) {
                    $logDetails = @"
📸 Κλειστή με πρόγραμμα: $($entry.GefyraName)
Χρονική στιγμή: $entryTimestamp
📷 Εικόνα προς OCR: $safeEntryImageUrl
Μέθοδος: OCR + Ειδοποίηση
"@
                    $writeBridgeLogSplat = @{
                        Stage   = 'Ειδοποίηση'
                        Message = $logDetails
                        Level   = 'Debug'
                    }
                    Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration -WarningPrefix 'Scheduled closure log write failed'
                    Invoke-BridgeScheduledClosureNotification -Entry $entry -EntryImageUrl $entryImageUrl -ApiKey $ApiKey -Notification $notification -OcrFailed ([ref]$ocrFailed)
                }
                default {
                    $writeBridgeLogSplat = @{
                        Stage   = 'Ειδοποίηση'
                        Message = "ℹ️ Αγνοείται ειδοποίηση για $($entry.GefyraName) με κατάσταση: $($entry.GefyraStatus)"
                        Level   = 'Debug'
                    }
                    Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration -WarningPrefix 'Ignored closure status log write failed'
                }
            }
        }
    }

    end {
        if ($ocrFailed) {
            Write-Warning -Message 'One or more bridge notifications failed during OCR.' -WarningAction Continue
        }
    }
}
