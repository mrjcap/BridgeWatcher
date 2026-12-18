$script:LastGeneratedOcrRequestBody = $null
$script:OcrFatalStatusCodes = @(300, 301, 302, 303, 307, 308, 400, 401, 403, 404, 413, 422)

<#
.SYNOPSIS
Validates that an OCR request body is non-empty valid JSON.
.DESCRIPTION
Parses RequestBody with ConvertFrom-Json and throws an ArgumentException if blank, null, or malformed JSON.
.PARAMETER RequestBody
The JSON request body string to validate.
.OUTPUTS
[object] - The parsed JSON object.
#>
function ConvertFrom-BridgeOCRRequestBody {
    [CmdletBinding()]
    [OutputType([object])]
    param (
        [Parameter(Mandatory)][AllowEmptyString()][string]$RequestBody
    )

    try {
        if ([string]::IsNullOrWhiteSpace($RequestBody)) {
            throw [System.FormatException]::new('Blank JSON body.')
        }
        $parsedBody = ConvertFrom-Json -InputObject $RequestBody -ErrorAction Stop
        if ($null -eq $parsedBody) {
            throw [System.FormatException]::new('Null JSON body.')
        }
        return $parsedBody
    } catch {
        throw [System.ArgumentException]::new("Το RequestBody δεν είναι έγκυρο JSON.", "RequestBody")
    }
}

<#
.SYNOPSIS
Validates the OCR request payload and endpoint URL and resolves the effective HTTP timeout.

.DESCRIPTION
Skips re-parsing RequestBody when it matches the trusted body just built by Invoke-BridgeOCRGoogleCloud, enforces an HTTPS OCRApi URL without credentials, and returns the resolved Url and TimeoutSec.

.PARAMETER RequestBody
The JSON request body string to validate.

.PARAMETER Configuration
The BridgeWatcher configuration object.
#>
function Resolve-BridgeOCRRequestContext {
    param (
        [string]$RequestBody,
        [PSCustomObject]$Configuration
    )

    $isTrustedBody = ($null -ne $script:LastGeneratedOcrRequestBody) -and ($RequestBody -ceq $script:LastGeneratedOcrRequestBody)
    $script:LastGeneratedOcrRequestBody = $null
    if (-not $isTrustedBody) {
        $null = ConvertFrom-BridgeOCRRequestBody -RequestBody $RequestBody
    }
    $url = [string]$Configuration.Urls.OCRApi
    if (-not (Test-BridgeHttpsUrl -Url $url)) {
        throw [System.ArgumentException]::new('The OCR API URL must be an absolute HTTPS URL without embedded credentials.')
    }
    $timeout = 60
    $timeoutProp = $Configuration.Defaults.PSObject.Properties['HttpRequestTimeout']
    if ($null -ne $timeoutProp -and $null -ne $timeoutProp.Value -and [int]$timeoutProp.Value -gt 0) {
        $timeout = [int]$timeoutProp.Value
    }
    return @{
        Url        = $url
        TimeoutSec = $timeout
    }
}

<#
.SYNOPSIS
Validates that an OCR API response is a structured object rather than an empty string, XML/HTML error page, or bare array.

.DESCRIPTION
Throws IOException inside the Invoke-BridgeOCRRequest retry loop when Invoke-RestMethod returns null, a string, an XML document, or an array so transient soft-error HTTP 200/204 responses are retried.

.PARAMETER Response
The value returned by Invoke-RestMethod.
#>
function Assert-BridgeOcrResponseValid {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter()][AllowNull()][object]$Response
    )
    if ($null -eq $Response) {
        throw [System.IO.IOException]::new('OCR API returned an empty or null response body.')
    }
    $isStructured = ($Response -is [System.Collections.IDictionary]) -or
        ($Response.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject])
    if (-not $isStructured) {
        throw [System.IO.IOException]::new("OCR API returned an unexpected non-object response body ($($Response.GetType().FullName)).")
    }
}

<#
.SYNOPSIS
Αποστέλλει OCR αίτημα σε υπηρεσία.
.DESCRIPTION
Η Invoke-BridgeOCRRequest στέλνει HTTP POST αίτημα με σώμα εικόνας
για OCR ανάλυση μέσω Google Vision API.
.PARAMETER ApiKey
Το API Key της υπηρεσίας OCR.
.PARAMETER RequestBody
Το JSON σώμα του αιτήματος.
.PARAMETER Configuration
Το αντικείμενο διαμόρφωσης που περιέχει τις ρυθμίσεις.
.OUTPUTS
[object] - Το αποτέλεσμα του OCR API.
#>
function Invoke-BridgeOCRRequest {
    [CmdletBinding()]
    [OutputType([object])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ApiKey,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$RequestBody,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )

    $reqCtx = Resolve-BridgeOCRRequestContext -RequestBody $RequestBody -Configuration $Configuration
    $startMessage = $Configuration.OCRMessages.StartOCR
    $failedMessagePrefix = $Configuration.OCRMessages.OCRFailed
    $successMessage = $Configuration.ExportMessages.Success
    $analysisStage = $Configuration.LoggingConfig.InfoStage
    $errorStage = $Configuration.LoggingConfig.ErrorStage

    try {
        $invokeRestMethodSplat = @{
            Uri                = $reqCtx.Url
            Method             = 'Post'
            Body               = $RequestBody
            ContentType        = 'application/json'
            Headers            = @{ 'X-Goog-Api-Key' = $ApiKey }
            TimeoutSec         = $reqCtx.TimeoutSec
            MaximumRedirection = 0
            ErrorAction        = 'Stop'
        }

        $writeBridgeLogSplat = @{
            Stage   = $analysisStage
            Message = $startMessage
        }
        Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration -WarningPrefix 'OCR start log write failed'

        $maxRetries = 3
        for ($i = 1; $i -le $maxRetries; $i++) {
            try {
                $result = Invoke-RestMethod @invokeRestMethodSplat
                Assert-BridgeOcrResponseValid -Response $result
                break
            } catch {
                $errInfo = Get-BridgeHttpExceptionInfo -Exception $_.Exception -FatalStatusCodes $script:OcrFatalStatusCodes
                $response = $errInfo.Response
                try {
                    if ($errInfo.IsFatal -or $i -eq $maxRetries) { throw }
                    $baseSleep = [Math]::Pow(2, $i)
                    $jitter = Get-Random -Minimum 0 -Maximum 4
                    Start-Sleep -Seconds ($baseSleep + $jitter)
                } finally {
                    if ($response -is [System.IDisposable]) { $response.Dispose() }
                }
            }
        }
    } catch {
        $writeBridgeLogSplat = @{
            Stage         = $errorStage
            Message       = "$failedMessagePrefix`: $($_.Exception.Message)"
            Level         = 'Warning'
            WarningPrefix = 'OCR request error log write failed'
        }
        Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration

        $errorRecord = [System.Management.Automation.ErrorRecord]::new(
            ([System.Exception]::new("$failedMessagePrefix`: $($_.Exception.Message)", $_.Exception)),
            'GoogleVisionRequestFailure',
            [System.Management.Automation.ErrorCategory]::ConnectionError,
            $Configuration.Urls.OCRApi
        )
        $PSCmdlet.ThrowTerminatingError($errorRecord)
    }

    $appendFailure = $null
    try {
        Write-BridgeLog -Stage $analysisStage -Message "$successMessage (Αίτημα OCR)" -Configuration $Configuration -ErrorAction Stop
    } catch {
        $appendFailure = $_
    }
    if ($null -ne $appendFailure) {
        Write-Warning -Message "OCR request succeeded, but writing its success log failed: $($appendFailure.Exception.Message)" -WarningAction Continue
    }
    return $result
}
