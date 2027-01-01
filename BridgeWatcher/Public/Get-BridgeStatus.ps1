<#
.SYNOPSIS
Builds a sanitized terminating HTTP_ERROR record and writes the diagnostic error log entry.

.DESCRIPTION
Redacts URLs inside the exception message and optional ErrorDetails snippet, logs the failure safely, and returns an ErrorRecord ready for ThrowTerminatingError.

.PARAMETER HttpError
The ErrorRecord caught from Invoke-WebRequest or response validation.

.PARAMETER Configuration
The BridgeWatcher configuration object.

.OUTPUTS
[System.Management.Automation.ErrorRecord]
#>
function Get-BridgeStatusWebErrorRecord {
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.ErrorRecord]$HttpError,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )

    $baseImage = $Configuration.Urls.BaseImage
    $safeMsg = Format-BridgeSafeErrorMessage -Message ([string]$HttpError.Exception.Message) -BaseUrl $baseImage
    $detailProp = $HttpError.PSObject.Properties['ErrorDetails']
    $detailTxt = if ($null -ne $detailProp -and $null -ne $detailProp.Value) { [string]$detailProp.Value.Message } else { '' }
    $logMsg = if (-not [string]::IsNullOrWhiteSpace($detailTxt)) {
        $safeDetail = Format-BridgeSafeErrorMessage -Message ($detailTxt.Substring(0, [Math]::Min(300, $detailTxt.Length))) -BaseUrl $baseImage
        "❌ Σφάλμα κατά την ανάκτηση: $safeMsg ($safeDetail)"
    } else {
        "❌ Σφάλμα κατά την ανάκτηση: $safeMsg"
    }
    Write-BridgeLogSafe -Configuration $Configuration -Stage $Configuration.LoggingConfig.ErrorStage -Message $logMsg -Level $Configuration.LoggingConfig.WarningLevel -WarningPrefix 'HTTP error log write failed'
    return [System.Management.Automation.ErrorRecord]::new(
        [System.Exception]::new($safeMsg, $HttpError.Exception),
        'HTTP_ERROR',
        [System.Management.Automation.ErrorCategory]::ConnectionError,
        $null
    )
}

<#
.SYNOPSIS
Validates the response object returned by Invoke-WebRequest for bridge status HTML.

.DESCRIPTION
Rejects unexpected HTTP status codes and oversized HTML bodies exceeding 5 MB.

.PARAMETER Response
The response object returned by Invoke-WebRequest.
#>
function Confirm-BridgeStatusWebResponse {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][object]$Response
    )

    $scProp = $Response.PSObject.Properties['StatusCode']
    if ($null -ne $scProp -and $null -ne $scProp.Value -and [int]$scProp.Value -ne 200) {
        throw [System.IO.InvalidDataException]::new("Unexpected HTTP status code $([int]$scProp.Value) fetching bridge status HTML.")
    }
    if ($Response.Content -is [string] -and $Response.Content.Length -gt 5242880) {
        throw [System.IO.InvalidDataException]::new('Bridge status HTML response exceeded 5 MB limit.')
    }
}

<#
.SYNOPSIS
Exports parsed bridge statuses to OutputFile when requested and fails stop on export error.

.DESCRIPTION
Calls Export-BridgeStatusJson and throws a terminating ErrorRecord if Success is false.

.PARAMETER BridgeStatuses
The parsed bridge status array.

.PARAMETER OutputFile
Target JSON file path.

.PARAMETER Configuration
The BridgeWatcher configuration object.

.PARAMETER Cmdlet
Calling PSCmdlet used to emit terminating errors.
#>
function Save-BridgeStatusOutput {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][object[]]$BridgeStatuses,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$OutputFile,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration,
        [Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.PSCmdlet]$Cmdlet
    )

    $exportResult = Export-BridgeStatusJson -Configuration $Configuration -Data $BridgeStatuses -Path $OutputFile
    if (-not $exportResult.Success) {
        $Cmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
            [System.Exception]::new($exportResult.ErrorMessage),
            $exportResult.ErrorCode,
            [System.Management.Automation.ErrorCategory]::WriteError,
            $OutputFile
        ))
    }
}

<#
.SYNOPSIS
Disposes an HTTP response object and its attached streams safely.

.DESCRIPTION
Disposes the response itself, RawContentStream, and BaseResponse when any implements IDisposable.

.PARAMETER Response
The response object returned by Invoke-WebRequest.
#>
function Close-BridgeWebResponse {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter()][AllowNull()][object]$Response
    )

    if ($null -eq $Response) { return }
    if ($Response -is [System.IDisposable]) { $Response.Dispose() }
    foreach ($propName in @('RawContentStream', 'BaseResponse')) {
        $prop = $Response.PSObject.Properties[$propName]
        if ($null -ne $prop -and $prop.Value -is [System.IDisposable]) { $prop.Value.Dispose() }
    }
}

<#
    .SYNOPSIS
    Fetches the bridge status webpage with retry and fatal HTTP status handling.
    .DESCRIPTION
    Calls Invoke-WebRequest with exponential backoff and jitter for transient failures, fails fast on fatal 4xx HTTP status codes, and disposes any attached HTTP error response.
    .PARAMETER Uri
    The source URL to fetch.
    .PARAMETER Configuration
    The BridgeWatcher configuration object.
    .PARAMETER Cmdlet
    The calling PSCmdlet used to emit terminating errors.
    #>
function Invoke-BridgeStatusWebRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Uri,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration,
        [Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.PSCmdlet]$Cmdlet
    )

    if (-not (Test-BridgeHttpsUrl -Url $Uri)) {
        throw [System.ArgumentException]::new('The status source must be an absolute HTTPS URL without embedded credentials.')
    }
    $maxRetries = 3
    for ($i = 1; $i -le $maxRetries; $i++) {
        $timeout = [Math]::Max(1, [int]$Configuration.Defaults.HttpRequestTimeout)
        try {
            $response = Invoke-WebRequest -Uri $Uri -TimeoutSec $timeout -OperationTimeoutSeconds $timeout -UseBasicParsing -MaximumRedirection 0 -Debug:$false -ErrorAction 'Stop'
            Confirm-BridgeStatusWebResponse -Response $response
            return $response
        } catch {
            $httpError = $_
            $errInfo = Get-BridgeHttpExceptionInfo -Exception $httpError.Exception -FatalStatusCodes @(300, 301, 302, 303, 307, 308, 400, 401, 403, 404)
            try {
                if ($errInfo.IsFatal -or $i -eq $maxRetries) {
                    $Cmdlet.ThrowTerminatingError((Get-BridgeStatusWebErrorRecord -HttpError $httpError -Configuration $Configuration))
                }
                $baseSleep = if ($null -ne $errInfo.RetryAfterSeconds) { [Math]::Min(60, [int]$errInfo.RetryAfterSeconds) } else { [Math]::Pow(2, $i) }
                Start-Sleep -Seconds ($baseSleep + (Get-Random -Minimum 0 -Maximum 3))
            } finally {
                if ($errInfo.Response -is [System.IDisposable]) { $errInfo.Response.Dispose() }
            }
        }
    }
}

<#
    .SYNOPSIS
    Ανακτά την τρέχουσα κατάσταση γεφυρών από διαδικτυακή σελίδα.
    .DESCRIPTION
    Η Get-BridgeStatus ανακτά HTML, αναλύει την κατάσταση
    και επιστρέφει λίστα καταστάσεων γεφυρών, εγείροντας δομημένα
    τερματικά σφάλματα ErrorRecord (HTTP_ERROR, PARSING_ERROR) σε αποτυχία.
    .PARAMETER OutputFile
    (Προαιρετικό) Το αρχείο όπου θα αποθηκευτεί η τρέχουσα κατάσταση.
    .PARAMETER Configuration
    Αντικείμενο διαμόρφωσης από τη New-BridgeConfiguration.
    .OUTPUTS
    [PSCustomObject] - Λίστα αντικειμένων κατάστασης γεφυρών.
    .EXAMPLE
    $config = New-BridgeConfiguration
    Get-BridgeStatus -Configuration $config -OutputFile 'C:\Logs\current-status.json'
    .EXAMPLE
    $config = New-BridgeConfiguration
    $statuses = Get-BridgeStatus -Configuration $config
    $statuses | Format-Table -AutoSize
    .NOTES
    Επιβάλλει HTTPS χωρίς ανακατευθύνσεις (MaximumRedirection = 0) και τερματικά σφάλματα fail-stop.
    #>
function Get-BridgeStatus {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$OutputFile,
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [PSCustomObject]$Configuration
    )
    process {
        $Uri = $Configuration.Urls.Source
        Write-BridgeLogSafe -Configuration $Configuration -Stage $Configuration.LoggingConfig.InfoStage -Message '🌐 Λήψη περιεχομένου' -WarningPrefix 'Status fetch start log write failed'
        $response = Invoke-BridgeStatusWebRequest -Uri $Uri -Configuration $Configuration -Cmdlet $PSCmdlet
        try {
            $htmlData = $response.Content
        } finally {
            Close-BridgeWebResponse -Response $response
        }
        Write-BridgeLogSafe -Configuration $Configuration -Stage $Configuration.LoggingConfig.InfoStage -Message '🔍 Ανάλυση HTML για εύρεση καταστάσεων γέφυρας' -WarningPrefix 'HTML parsing start log write failed'
        try {
            $bridgeStatuses = Get-BridgeStatusFromHtml -Configuration $Configuration -Html $htmlData -Timestamp (Get-Date -Format o) -ErrorAction Stop
            if (-not $bridgeStatuses -or $bridgeStatuses.Count -eq 0) {
                throw [System.Exception]::new('Δεν βρέθηκαν γέφυρες στο HTML περιεχόμενο')
            }
            Write-BridgeLogSafe -Configuration $Configuration -Stage $Configuration.LoggingConfig.InfoStage -Message "✅ Βρέθηκαν $($bridgeStatuses.Count) γέφυρες" -WarningPrefix 'HTML parsing completion log write failed'
        } catch {
            $errId = if ($_.FullyQualifiedErrorId -like 'INVALID_IMAGE_HOST*') { 'INVALID_IMAGE_HOST' } else { 'PARSING_ERROR' }
            $errCat = if ($errId -eq 'INVALID_IMAGE_HOST') { [System.Management.Automation.ErrorCategory]::SecurityError } else { [System.Management.Automation.ErrorCategory]::ParserError }
            Write-BridgeLogSafe -Configuration $Configuration -Stage $Configuration.LoggingConfig.ErrorStage -Message "❌ Σφάλμα κατά την ανάλυση HTML: $($_.Exception.Message)" -Level $Configuration.LoggingConfig.WarningLevel -WarningPrefix 'HTML parsing error log write failed'
            $PSCmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
                [System.Exception]::new($_.Exception.Message, $_.Exception),
                $errId,
                $errCat,
                $null
            ))
        }
        if ($OutputFile) {
            Save-BridgeStatusOutput -BridgeStatuses $bridgeStatuses -OutputFile $OutputFile -Configuration $Configuration -Cmdlet $PSCmdlet
        }
        $bridgeStatuses
    }
}
