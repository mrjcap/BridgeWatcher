<#
.SYNOPSIS
Validates that a Pushover API HTTP 200 response payload reports status 1.

.DESCRIPTION
Fails stop when the Pushover API returns an empty payload, missing or non-numeric status, explicit API rejection (status 0), or any status other than 1 so failed alerts are never logged as delivered or checkpointed.

.PARAMETER Response
The deserialized object returned by Invoke-RestMethod from the Pushover API endpoint.
#>
function Assert-BridgePushoverResponse {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter()][AllowNull()][object]$Response
    )

    if ($null -eq $Response) {
        throw [System.IO.InvalidDataException]::new('Pushover API returned an empty response payload.')
    }
    $statusVal = Get-BridgeOptionalProperty -InputObject $Response -PropertyName 'status'
    $parsedStatus = 0
    if ($null -eq $statusVal -or -not [int]::TryParse([string]$statusVal, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedStatus)) {
        throw [System.IO.InvalidDataException]::new("Pushover API response returned an invalid status '$statusVal'.")
    }
    if ($parsedStatus -eq 0) {
        $errorsVal = Get-BridgeOptionalProperty -InputObject $Response -PropertyName 'errors'
        $detail = if ($null -ne $errorsVal) { (@($errorsVal) -join '; ') } else { 'unknown rejection' }
        $rejection = [System.InvalidOperationException]::new("Pushover API rejected notification (status=0): $detail")
        $rejection.Data['BridgePushoverFatal'] = $true
        throw $rejection
    }
    if ($parsedStatus -ne 1) {
        throw [System.IO.InvalidDataException]::new("Pushover API returned unexpected status '$parsedStatus'.")
    }
}

<#
.SYNOPSIS
Αποστέλλει αίτημα ειδοποίησης στο API του Pushover.

.DESCRIPTION
Η Send-BridgePushoverRequest στέλνει ένα formatted payload
στο Pushover API endpoint, επικυρώνει ότι η απόκριση αναφέρει status 1
και επιστρέφει την απόκριση.

.PARAMETER Payload
Το hashtable με όλα τα απαιτούμενα δεδομένα.

.PARAMETER Configuration
Το configuration object που περιέχει τις ρυθμίσεις.

.OUTPUTS
Το αποτέλεσμα του API ή τερματικό σφάλμα PushoverSendFailure σε αποτυχία.

.EXAMPLE
Send-BridgePushoverRequest -Payload $pushoverPayload -Configuration $config

.NOTES
Χρησιμοποιεί Invoke-RestMethod με ErrorAction Stop και επικύρωση status 1 για ασφαλή αποστολή.
#>
function Send-BridgePushoverRequest {
    [CmdletBinding()]
    [OutputType([object])]
    param (
        [Parameter(Mandatory)][hashtable]$Payload,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )


    $pushoverApiUrl = [string]$Configuration.Urls.PushoverApi
    if (-not (Test-BridgeHttpsUrl -Url $pushoverApiUrl)) {
        throw [System.ArgumentException]::new('The Pushover API URL must be an absolute HTTPS URL without embedded credentials.')
    }

    $errorMessagePrefix = $Configuration.PushoverMessages.SendFailed

    $errorStage = $Configuration.LoggingConfig.ErrorStage

    $warningLevel = $Configuration.LoggingConfig.WarningLevel

    try {
        Write-Verbose -Message "📲 Αποστολή ειδοποίησης Pushover (Τίτλος: $($Payload['title']))..."

        $invokeRestMethodSplat = @{
            Method             = 'Post'
            Uri                = $pushoverApiUrl
            Body               = $Payload
            TimeoutSec         = $Configuration.Defaults.HttpRequestTimeout
            MaximumRedirection = 0
            ErrorAction        = 'Stop'
        }
        $maxRetries = 3
        $result = $null
        for ($i = 1; $i -le $maxRetries; $i++) {
            try {
                $result = Invoke-RestMethod @invokeRestMethodSplat
                Assert-BridgePushoverResponse -Response $result
                break
            } catch {
                $errInfo = Get-BridgeHttpExceptionInfo -Exception $_.Exception -FatalStatusCodes @(400, 401, 403, 404)
                $response = $errInfo.Response
                $isFatalRejection = $errInfo.IsFatal -or ($_.Exception.Data['BridgePushoverFatal'] -eq $true)
                try {
                    if ($isFatalRejection -or $i -eq $maxRetries) { throw }
                    $baseSleep = [Math]::Pow(2, $i)
                    $jitter = Get-Random -Minimum 0 -Maximum 3
                    Start-Sleep -Seconds ($baseSleep + $jitter)
                } finally {
                    if ($response -is [System.IDisposable]) { $response.Dispose() }
                }
            }
        }
    } catch {
        $writeBridgeLogSplat = @{
            Stage         = $errorStage
            Message       = "$errorMessagePrefix`: $($_.Exception.Message)"
            Level         = $warningLevel
            WarningPrefix = 'Pushover request error log write failed'
        }
        Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration
        $errorRecord = [System.Management.Automation.ErrorRecord]::new($_.Exception, 'PushoverSendFailure', [System.Management.Automation.ErrorCategory]::ConnectionError, $null)
        $PSCmdlet.ThrowTerminatingError($errorRecord)
    }

    $appendFailure = $null
    try {
        $writeBridgeLogSuccess = @{
            Stage   = $Configuration.LoggingConfig.InfoStage
            Message = '✅ Η ειδοποίηση Pushover στάλθηκε με επιτυχία!'
            Level   = $Configuration.LoggingConfig.VerboseLevel
        }
        Write-BridgeLog @writeBridgeLogSuccess -Configuration $Configuration -ErrorAction Stop
    } catch {
        $appendFailure = $_
    }
    if ($null -ne $appendFailure) {
        Write-Warning -Message "Pushover accepted the notification, but writing its success log failed: $($appendFailure.Exception.Message)" -WarningAction Continue
    }
    return $result
}