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
        try {
            return Invoke-WebRequest -Uri $Uri -TimeoutSec $Configuration.Defaults.HttpRequestTimeout -UseBasicParsing -MaximumRedirection 0 -ErrorAction 'Stop'
        } catch {
            $httpError = $_
            $errInfo = Get-BridgeHttpExceptionInfo -Exception $httpError.Exception -FatalStatusCodes @(400, 401, 403, 404)
            $errorResponse = $errInfo.Response
            try {
                if ($errInfo.IsFatal -or $i -eq $maxRetries) {
                    Write-BridgeLogSafe -Configuration $Configuration -Stage $Configuration.LoggingConfig.ErrorStage -Message "❌ Σφάλμα κατά την ανάκτηση: $($httpError.Exception.Message)" -Level $Configuration.LoggingConfig.WarningLevel -WarningPrefix 'HTTP error log write failed'
                    $Cmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
                        [System.Exception]::new($httpError.Exception.Message, $httpError.Exception),
                        'HTTP_ERROR',
                        [System.Management.Automation.ErrorCategory]::ConnectionError,
                        $null
                    ))
                }
                $baseSleep = [Math]::Pow(2, $i)
                $jitter = Get-Random -Minimum 0 -Maximum 3
                Start-Sleep -Seconds ($baseSleep + $jitter)
            } finally {
                if ($errorResponse -is [System.IDisposable]) { $errorResponse.Dispose() }
            }
        }
    }
}

<#
    .SYNOPSIS
    Ανακτά την τρέχουσα κατάσταση γεφυρών από διαδικτυακή σελίδα.
    .DESCRIPTION
    Η Get-BridgeStatus ανακτά HTML, αναλύει την κατάσταση
    και επιστρέφει λίστα καταστάσεων γεφυρών χρησιμοποιώντας
    τα utility functions New-BridgeResult και Test-BridgeResult
    για καλύτερο error handling και DRY compliance.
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
    Χρησιμοποιεί pipeline approach με New-BridgeResult/Test-BridgeResult για καλύτερο error handling.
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
        $htmlData = $response.Content
        Write-BridgeLogSafe -Configuration $Configuration -Stage $Configuration.LoggingConfig.InfoStage -Message '🔍 Ανάλυση HTML για εύρεση καταστάσεων γέφυρας' -WarningPrefix 'HTML parsing start log write failed'
        try {
            $bridgeStatuses = Get-BridgeStatusFromHtml -Configuration $Configuration -Html $htmlData -Timestamp (Get-Date -Format o) -ErrorAction Stop
            if (-not $bridgeStatuses -or $bridgeStatuses.Count -eq 0) {
                Write-BridgeLogSafe -Configuration $Configuration -Stage $Configuration.LoggingConfig.ErrorStage -Message '⛔ Δεν βρέθηκαν γέφυρες στο HTML περιεχόμενο' -Level $Configuration.LoggingConfig.WarningLevel -WarningPrefix 'HTML parsing error log write failed'
                throw [System.Exception]::new('Δεν βρέθηκαν γέφυρες στο HTML περιεχόμενο')
            }
            Write-BridgeLogSafe -Configuration $Configuration -Stage $Configuration.LoggingConfig.InfoStage -Message "✅ Βρέθηκαν $($bridgeStatuses.Count) γέφυρες" -WarningPrefix 'HTML parsing completion log write failed'
        } catch {
            Write-BridgeLogSafe -Configuration $Configuration -Stage $Configuration.LoggingConfig.ErrorStage -Message "❌ Σφάλμα κατά την ανάλυση HTML: $($_.Exception.Message)" -Level $Configuration.LoggingConfig.WarningLevel -WarningPrefix 'HTML parsing error log write failed'
            $PSCmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
                [System.Exception]::new($_.Exception.Message, $_.Exception),
                'PARSING_ERROR',
                [System.Management.Automation.ErrorCategory]::ParserError,
                $null
            ))
        }
        if ($OutputFile) {
            $exportResult = Export-BridgeStatusJson -Configuration $Configuration -Data $bridgeStatuses -Path $OutputFile
            if (-not $exportResult.Success) {
                $PSCmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
                        [System.Exception]::new($exportResult.ErrorMessage),
                        $exportResult.ErrorCode,
                        [System.Management.Automation.ErrorCategory]::WriteError,
                        $OutputFile
                    ))
            }
        }
        $bridgeStatuses
    }
}
