<#
.SYNOPSIS
Στέλνει ειδοποίηση ότι η γέφυρα άνοιξε.

.DESCRIPTION
Η Invoke-BridgeOpenedNotification αποστέλλει ειδοποίηση όταν ανιχνευτεί
ότι η γέφυρα έχει ανοίξει.

.PARAMETER CurrentState
Η λίστα καταστάσεων των γεφυρών.

.PARAMETER PoUserKey
Το Pushover User Key του παραλήπτη.

.PARAMETER PoApiKey
Το Pushover API Token της εφαρμογής.

.PARAMETER NotificationProvider
Εναλλακτικός πάροχος ειδοποιήσεων.

.OUTPUTS
None.

.PARAMETER Configuration
Η διαμόρφωση της BridgeWatcher που χρησιμοποιεί η συνάρτηση.
#>
function Invoke-BridgeOpenedNotification {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'PoUserKey', Justification = 'Keys are provided securely from the environment, using SecureString here breaks backward compatibility.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'PoApiKey', Justification = 'Keys are provided securely from the environment, using SecureString here breaks backward compatibility.')]
    [CmdletBinding(DefaultParameterSetName = 'Pushover')]
    [OutputType([void])]
    param (
        [Parameter(Mandatory, ValueFromPipeline)]
        [object]$CurrentState,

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

    process {
        foreach ($entry in $CurrentState) {
            if ($null -ne $entry -and $Configuration.Statuses.Open -eq $entry.GefyraStatus) {
                $entryTimestamp = Get-BridgeOptionalProperty -InputObject $entry -PropertyName 'Timestamp'
                $entryImageUrl = Get-BridgeOptionalProperty -InputObject $entry -PropertyName 'ImageUrl'
                $safeEntryImageUrl = Get-BridgeSanitizedDisplayUrl -Url $entryImageUrl -BaseUrl $Configuration.Urls.BaseImage
                $logDetails = @"
Γέφυρα        : $($entry.GefyraName)
Κατάσταση     : $($entry.GefyraStatus)
Χρονική στιγμή: $entryTimestamp
Εικόνα        : $safeEntryImageUrl
"@
                $writeBridgeLogSplat = @{
                    Stage         = 'Ανάλυση'
                    Message       = $logDetails
                    WarningPrefix = 'Opened notification info log write failed'
                }
                Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration

                try {
                    Send-BridgeNotification -Configuration $Configuration -Title 'Γέφυρα Ανοιχτή!' -Message "Η γέφυρα $($entry.GefyraName) άνοιξε" -Type 'Opened' -PoUser $PoUserKey -PoApi $PoApiKey -Provider $NotificationProvider
                } catch {
                    $err = $_
                    $writeBridgeLogSplat = @{
                        Stage         = 'Σφάλμα'
                        Message       = "❌ Αποτυχία αποστολής ειδοποίησης ανοίγματος για $($entry.GefyraName): $($err.Exception.Message)"
                        Level         = 'Warning'
                        WarningPrefix = 'Opened notification error log write failed'
                    }
                    Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration
                    $PSCmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
                        [System.Exception]::new("Αποτυχία αποστολής ειδοποίησης ανοίγματος για $($entry.GefyraName)", $err.Exception),
                        'NotificationFailed',
                        [System.Management.Automation.ErrorCategory]::InvalidOperation,
                        $entry
                    ))
                }
            }
        }
    }
}
