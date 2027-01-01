$script:LastGeneratedOcrRequestBody = $null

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
    $configuredTimeout = $Configuration.Defaults.HttpRequestTimeout
    if ($null -ne $configuredTimeout -and [int]$configuredTimeout -gt 0) {
        $timeout = [int]$configuredTimeout
    }
    return @{
        Url        = $url
        TimeoutSec = $timeout
    }
}

<#
.SYNOPSIS
Validates a Google Cloud Vision HTTP 200 response payload and classifies API or image errors.

.DESCRIPTION
Rejects null responses and throws an InvalidOperationException for top-level or first-image errors, marking non-transient gRPC status codes with BridgeOcrFatal so callers fail fast.

.PARAMETER Response
The deserialized object returned by Invoke-RestMethod from Google Cloud Vision.

.PARAMETER TransientGrpcCodes
Numeric gRPC status codes eligible for bounded retry.
#>
function Confirm-BridgeVisionResponse {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter()][AllowNull()][object]$Response,
        [Parameter(Mandatory)][int[]]$TransientGrpcCodes
    )

    if ($null -eq $Response) {
        throw [System.IO.InvalidDataException]::new('Google Vision API returned an empty response body.')
    }
    $topErr = Get-BridgeOptionalProperty -InputObject $Response -PropertyName 'error'
    $responses = @(Get-BridgeOptionalProperty -InputObject $Response -PropertyName 'responses')
    $imgErr = if ($responses.Count -gt 0 -and $null -ne $responses[0]) {
        Get-BridgeOptionalProperty -InputObject $responses[0] -PropertyName 'error'
    } else {
        $null
    }
    $apiErr = if ($null -ne $topErr) { $topErr } else { $imgErr }
    if ($null -eq $apiErr) { return }
    $codeVal = Get-BridgeOptionalProperty -InputObject $apiErr -PropertyName 'code'
    $msgVal = Get-BridgeOptionalProperty -InputObject $apiErr -PropertyName 'message'
    $grpcCode = 0
    $hasGrpcCode = $null -ne $codeVal -and [int]::TryParse([string]$codeVal, [ref]$grpcCode)
    $errObj = [System.InvalidOperationException]::new("Google Vision API error (code=$codeVal): $msgVal")
    if (-not ($hasGrpcCode -and ($grpcCode -in $TransientGrpcCodes))) {
        $errObj.Data['BridgeOcrFatal'] = $true
    }
    throw $errObj
}

<#
.SYNOPSIS
Waits with exponential backoff and jitter before retrying a transient Vision request failure.

.DESCRIPTION
Disposes any attached HTTP error response, rethrows fatal HTTP/gRPC or final-attempt errors, and sleeps using Retry-After or bounded exponential backoff.

.PARAMETER CaughtError
The ErrorRecord caught during the request attempt.

.PARAMETER Attempt
One-based current retry attempt index.

.PARAMETER MaxRetries
Maximum number of retry attempts.
#>
function Invoke-BridgeOcrRetryWait {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.ErrorRecord]$CaughtError,
        [Parameter(Mandatory)][int]$Attempt,
        [Parameter(Mandatory)][int]$MaxRetries
    )

    $errInfo = Get-BridgeHttpExceptionInfo -Exception $CaughtError.Exception -FatalStatusCodes @(300, 301, 302, 303, 307, 308, 400, 401, 403, 404, 413, 422)
    $isFatalGrpc = $CaughtError.Exception.Data['BridgeOcrFatal'] -eq $true
    try {
        if ($errInfo.IsFatal -or $isFatalGrpc -or $Attempt -eq $MaxRetries) { return $false }
        $baseSleep = if ($null -ne $errInfo.RetryAfterSeconds) { [Math]::Min(60, [int]$errInfo.RetryAfterSeconds) } else { [Math]::Pow(2, $Attempt) }
        Start-Sleep -Seconds ($baseSleep + (Get-Random -Minimum 0 -Maximum 4))
        return $true
    } finally {
        if ($errInfo.Response -is [System.IDisposable]) { $errInfo.Response.Dispose() }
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
        $effectiveTimeout = [Math]::Max(1, [int]$reqCtx.TimeoutSec)
        $invokeRestMethodSplat = @{
            Uri                     = $reqCtx.Url
            Method                  = 'Post'
            Body                    = $RequestBody
            ContentType             = 'application/json'
            Headers                 = @{ 'X-Goog-Api-Key' = $ApiKey }
            TimeoutSec              = $effectiveTimeout
            OperationTimeoutSeconds = $effectiveTimeout
            MaximumRedirection      = 0
            Debug                   = $false
            Verbose                 = $false
            ErrorAction             = 'Stop'
        }

        $writeBridgeLogSplat = @{
            Stage   = $analysisStage
            Message = $startMessage
        }
        Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration -WarningPrefix 'OCR start log write failed'

        $transientGrpcCodes = @(4, 8, 13, 14)
        $maxRetries = 3
        for ($i = 1; $i -le $maxRetries; $i++) {
            try {
                $result = Invoke-RestMethod @invokeRestMethodSplat
                Confirm-BridgeVisionResponse -Response $result -TransientGrpcCodes $transientGrpcCodes
                break
            } catch {
                if (-not (Invoke-BridgeOcrRetryWait -CaughtError $_ -Attempt $i -MaxRetries $maxRetries)) { throw }
            }
        }
    } catch {
        $baseImage = $Configuration.Urls.BaseImage
        $safeMsg = Format-BridgeSafeErrorMessage -Message ([string]$_.Exception.Message) -BaseUrl $baseImage
        $safeTarget = Format-BridgeSafeTargetUrl -Url ([string]$Configuration.Urls.OCRApi) -BaseUrl $baseImage
        $writeBridgeLogSplat = @{
            Stage         = $errorStage
            Message       = "$failedMessagePrefix`: $safeMsg"
            Level         = 'Warning'
            WarningPrefix = 'OCR request error log write failed'
        }
        Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration

        $errorRecord = [System.Management.Automation.ErrorRecord]::new(
            ([System.Exception]::new("$failedMessagePrefix`: $safeMsg", $_.Exception)),
            'GoogleVisionRequestFailure',
            [System.Management.Automation.ErrorCategory]::ConnectionError,
            $safeTarget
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
