$script:PushoverFatalStatusCodes = @(300, 301, 302, 303, 307, 308, 400, 401, 403, 404, 405, 408, 413, 422, 429, 504)

<#
.SYNOPSIS
Determines whether an HTTP exception represents an ambiguous client-side timeout or cancellation.

.DESCRIPTION
Walks Exception and its InnerException chain to detect TimeoutException, OperationCanceledException (including TaskCanceledException), or WebExceptionStatus.Timeout so non-idempotent Pushover POST requests fail fast instead of risking duplicate alerts.

.PARAMETER Exception
The exception thrown by Invoke-RestMethod.
#>
function Test-BridgeTimeoutException {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter()][AllowNull()][System.Exception]$Exception
    )

    $current = $Exception
    $depth = 0
    while ($null -ne $current -and $depth -lt 6) {
        if ($current -is [System.TimeoutException] -or $current -is [System.OperationCanceledException] -or $current -is [System.Net.Http.HttpIOException]) {
            return $true
        }
        if ($current -is [System.Net.Sockets.SocketException] -and $current.SocketErrorCode -eq [System.Net.Sockets.SocketError]::TimedOut) {
            return $true
        }
        if ($current -is [System.Net.WebException] -and $current.Status -eq [System.Net.WebExceptionStatus]::Timeout) {
            return $true
        }
        $current = $current.InnerException
        $depth++
    }
    return $false
}

<#
.SYNOPSIS
Validates that a Pushover API HTTP 200 response confirms delivery with status == 1.

.DESCRIPTION
Inspects dictionary or PSObject responses under StrictMode Latest and throws InvalidOperationException when the response is null or lacks status equal to 1.

.PARAMETER Response
The deserialized object returned by Invoke-RestMethod from the Pushover API.
#>
function Assert-BridgePushoverAcceptedResponse {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter()][AllowNull()][object]$Response
    )
    if ($null -eq $Response) {
        throw [System.InvalidOperationException]::new('Pushover API returned an empty response.')
    }
    $statusValue = $null
    if ($Response -is [System.Collections.IDictionary]) {
        if (([System.Collections.IDictionary]$Response).Contains('status')) {
            $statusValue = ([System.Collections.IDictionary]$Response).get_Item('status')
        }
    } else {
        $statusProp = $Response.PSObject.Properties['status']
        if ($null -ne $statusProp) {
            $statusValue = $statusProp.Value
        }
    }
    $isAccepted = ($statusValue -is [int] -or $statusValue -is [long]) -and ($statusValue -eq 1)
    if (-not $isAccepted) {
        throw [System.InvalidOperationException]::new("Pushover API did not confirm delivery (status='$statusValue').")
    }
}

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
                $errInfo = Get-BridgeHttpExceptionInfo -Exception $_.Exception -FatalStatusCodes $script:PushoverFatalStatusCodes
                $response = $errInfo.Response
                try {
                    if ($errInfo.IsFatal -or (Test-BridgeTimeoutException -Exception $_.Exception) -or $i -eq $maxRetries) { throw }
                    $baseSleep = [Math]::Pow(2, $i)
                    $jitter = Get-Random -Minimum 0 -Maximum 3
                    Start-Sleep -Seconds ($baseSleep + $jitter)
                } finally {
                    if ($response -is [System.IDisposable]) { $response.Dispose() }
                }
            }
        }
        Assert-BridgePushoverAcceptedResponse -Response $result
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