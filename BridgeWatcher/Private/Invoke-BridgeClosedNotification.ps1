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
        ([System.Collections.IDictionary]$Entry).set_Item($PropertyName, $Value)
    } elseif ($Entry -is [System.Collections.Generic.IDictionary[string, object]]) {
        ([System.Collections.Generic.IDictionary[string, object]]$Entry).set_Item($PropertyName, $Value)
    } else {
        $Entry.PSObject.Properties.Add([System.Management.Automation.PSNoteProperty]::new($PropertyName, $Value))
    }
}

$script:BridgeOcrMetadataProps = @('ScheduleState', 'From', 'To', 'ClosedFor', 'OpensIn', 'Note1', 'Note2')

<#
.SYNOPSIS
Extracts the standard OCR schedule properties from a dictionary or PSObject into a hashtable.

.DESCRIPTION
Reads all seven schedule metadata keys in a single pass across IDictionary, generic IDictionary[string, object], and PSObject inputs without StrictMode errors.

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
    if ($InputObject -is [System.Collections.IDictionary] -or $InputObject -is [System.Collections.Generic.IDictionary[string, object]]) {
        foreach ($k in $script:BridgeOcrMetadataProps) {
            $map[$k] = Get-BridgeOptionalProperty -InputObject $InputObject -PropertyName $k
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
Updates a dictionary, generic dictionary, or status object in memory.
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
    foreach ($prop in $script:BridgeOcrMetadataProps) {
        Set-BridgeEntryProperty -Entry $Entry -PropertyName $prop -Value $fields[$prop]
    }
    $entryHash = Get-BridgeOptionalProperty -InputObject $Entry -PropertyName 'ImageHash'
    $ocrHash = Get-BridgeOptionalProperty -InputObject $OcrResult -PropertyName 'ImageHash'
    if ([string]::IsNullOrEmpty([string]$entryHash) -and -not [string]::IsNullOrEmpty([string]$ocrHash)) {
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
Delivers a fallback scheduled-closure notification after OCR fails without mutating Entry before delivery succeeds.

.DESCRIPTION
Logs and warns about the OCR failure, suppresses duplicate fallback notifications for the same image hash, and updates Entry.ImageHash and FallbackNotifiedImageHash only after delivery succeeds or is suppressed.

.PARAMETER Entry
The bridge state entry being notified.

.PARAMETER EntryImageUrl
The schedule image URL that failed OCR.

.PARAMETER Notification
Delivery parameters shared by scheduled and fallback notifications.

.PARAMETER OcrError
The error record captured from the failed OCR attempt.

.PARAMETER OcrDownloadedHash
Optional image hash downloaded during the failed OCR attempt.

.PARAMETER NotifiedHash
Previously recorded FallbackNotifiedImageHash on Entry, if any.

.PARAMETER Delivered
Optional ref boolean set to true when a fallback Pushover notification is actually dispatched.
#>
function Invoke-BridgeScheduledFallbackNotification {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][object]$Entry,
        [Parameter()][AllowNull()][string]$EntryImageUrl,
        [Parameter(Mandatory)][hashtable]$Notification,
        [Parameter(Mandatory)][object]$OcrError,
        [Parameter()][AllowNull()][string]$OcrDownloadedHash,
        [Parameter()][AllowNull()][string]$NotifiedHash,
        [Parameter()][ref]$Delivered
    )
    $entryHash = Get-BridgeOptionalProperty -InputObject $Entry -PropertyName 'ImageHash'
    $failedHash = if ($entryHash) { $entryHash } else { $OcrDownloadedHash }
    $writeBridgeLogSplat = @{
        Stage         = 'Σφάλμα'
        Message       = "❌ Απέτυχε η OCR για $($EntryImageUrl): $($OcrError.Exception.Message)"
        Level         = 'Warning'
        WarningPrefix = 'OCR failure log write failed'
    }
    Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Notification.Configuration
    Write-Warning -Message "OCR failed for $($EntryImageUrl): $($OcrError.Exception.Message)" -WarningAction Continue
    if ($failedHash -and $failedHash -eq $NotifiedHash) {
        if ($entryHash) {
            Set-BridgeEntryProperty -Entry $Entry -PropertyName 'ImageHash' -Value $null
        }
        return
    }
    $fallbackMessage = if ($failedHash) {
        "Δεν κατέστη δυνατή η αυτόματη ανάγνωση του προγράμματος κλεισίματος. Δείτε την εικόνα εδώ: $EntryImageUrl"
    } else {
        "Η εικόνα του προγράμματος κλεισίματος δεν ήταν προσωρινά διαθέσιμη για λήψη. Θα γίνει νέα προσπάθεια αυτόματης ανάγνωσης: $EntryImageUrl"
    }
    $fallback = @{
        Title   = "🚧 Η γέφυρα $($Entry.GefyraName) έκλεισε με πρόγραμμα"
        Message = $fallbackMessage
    }
    Send-BridgeNotification @Notification @fallback
    if ($PSBoundParameters.ContainsKey('Delivered')) {
        $Delivered.Value = $true
    }
    if ($entryHash) {
        Set-BridgeEntryProperty -Entry $Entry -PropertyName 'ImageHash' -Value $null
    }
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
.PARAMETER Delivered
Optional ref boolean set to true when a scheduled or fallback Pushover notification is dispatched.
#>
function Invoke-BridgeScheduledClosureNotification {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Entry,
        [AllowNull()][string]$EntryImageUrl,
        [Parameter(Mandatory)][string]$ApiKey,
        [Parameter(Mandatory)][hashtable]$Notification,
        [Parameter(Mandatory)][ref]$OcrFailed,
        [Parameter()][ref]$Delivered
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
        $content = Get-BridgeScheduledNotificationContent -Entry $entry -OcrResult $ocrResult
        Send-BridgeNotification @Notification @content
        if ($PSBoundParameters.ContainsKey('Delivered')) {
            $Delivered.Value = $true
        }
        Set-BridgeEntryOcrMetadata -Entry $entry -OcrResult $ocrResult
        if ($notifiedHash) { Set-BridgeEntryProperty -Entry $entry -PropertyName 'FallbackNotifiedImageHash' -Value $null }
        if (Get-BridgeOptionalProperty -InputObject $entry -PropertyName 'MinimumTo') {
            Set-BridgeEntryProperty -Entry $entry -PropertyName 'MinimumTo' -Value $null
        }
        return
    }
    $OcrFailed.Value = $true
    $fallbackSplat = @{
        Entry             = $entry
        EntryImageUrl     = $entryImageUrl
        Notification      = $Notification
        OcrError          = $ocrError
        OcrDownloadedHash = $ocrDownloadedHash
        NotifiedHash      = $notifiedHash
    }
    if ($PSBoundParameters.ContainsKey('Delivered')) {
        $fallbackSplat.Delivered = $Delivered
    }
    Invoke-BridgeScheduledFallbackNotification @fallbackSplat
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

.PARAMETER NotificationSuppressed
Προαιρετική αναφορά που τίθεται σε true όταν όλες οι ειδοποιήσεις καταστάλθηκαν (π.χ. διπλότυπο OCR fallback) χωρίς αποστολή Pushover.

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
        [PSCustomObject]$Configuration,

        [Parameter()]
        [ref]$NotificationSuppressed
    )

    begin {
        $ocrFailed = $false
        $sentCount = 0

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

            switch ($entry.GefyraStatus) {
                { $_ -in @($Configuration.Statuses.ClosedForMaintenance, $Configuration.Statuses.PermanentlyClosed) } {
                    $isMaintenance = $_ -eq $Configuration.Statuses.ClosedForMaintenance
                    $statusText = if ($isMaintenance) { "κλειστή για συντήρηση" } else { "μόνιμα κλειστή" }

                    $logDetails = @"
🛑 $($statusText): $($entry.GefyraName)
Χρονική στιγμή: $entryTimestamp
Εικόνα: $entryImageUrl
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
                    $sentCount++
                }
                ($Configuration.Statuses.ClosedWithSchedule) {
                    $logDetails = @"
📸 Κλειστή με πρόγραμμα: $($entry.GefyraName)
Χρονική στιγμή: $entryTimestamp
📷 Εικόνα προς OCR: $entryImageUrl
Μέθοδος: OCR + Ειδοποίηση
"@
                    $writeBridgeLogSplat = @{
                        Stage   = 'Ειδοποίηση'
                        Message = $logDetails
                        Level   = 'Debug'
                    }
                    Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration -WarningPrefix 'Scheduled closure log write failed'
                    $scheduledDelivered = $false
                    Invoke-BridgeScheduledClosureNotification -Entry $entry -EntryImageUrl $entryImageUrl -ApiKey $ApiKey -Notification $notification -OcrFailed ([ref]$ocrFailed) -Delivered ([ref]$scheduledDelivered)
                    if ($scheduledDelivered) {
                        $sentCount++
                    }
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
        if ($PSBoundParameters.ContainsKey('NotificationSuppressed')) {
            $NotificationSuppressed.Value = ($sentCount -eq 0)
        }
        if ($ocrFailed) {
            Write-Warning -Message 'One or more bridge notifications failed during OCR.' -WarningAction Continue
        }
    }
}
