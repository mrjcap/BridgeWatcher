<#
.SYNOPSIS
Αποστέλλει αίτημα ειδοποίησης στο API του Pushover.

.DESCRIPTION
Η Send-BridgePushoverRequest στέλνει ένα formatted payload
στο Pushover API endpoint και επιστρέφει την απόκριση.

.PARAMETER Payload
Το hashtable με όλα τα απαιτούμενα δεδομένα.

.PARAMETER Configuration
Το configuration object που περιέχει τις ρυθμίσεις.

.OUTPUTS
Το αποτέλεσμα του API ή $null σε σφάλμα.

.EXAMPLE
Send-BridgePushoverRequest -Payload $pushoverPayload

.NOTES
Χρησιμοποιεί Invoke-RestMethod με ErrorAction Stop για ασφαλή αποστολή.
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
                break
            } catch {
                $errInfo = Get-BridgeHttpExceptionInfo -Exception $_.Exception -FatalStatusCodes @(400, 401, 403, 404)
                $response = $errInfo.Response
                try {
                    if ($errInfo.IsFatal -or $i -eq $maxRetries) { throw }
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