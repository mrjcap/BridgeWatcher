$script:StatusFatalStatusCodes = @(300, 301, 302, 303, 307, 308, 400, 401, 403, 404)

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
            $errInfo = Get-BridgeHttpExceptionInfo -Exception $httpError.Exception -FatalStatusCodes $script:StatusFatalStatusCodes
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
Detects a leading UTF-8 or UTF-16 byte-order mark in an HTML response buffer.

.DESCRIPTION
Inspects the opening bytes of Bytes according to HTML5 BOM precedence (UTF-8 EF BB BF, UTF-16LE FF FE, UTF-16BE FE FF) and returns the matching encoding and byte offset, or $null when no BOM is present.

.PARAMETER Bytes
The raw response byte array.
#>
function Get-BridgeHtmlBomEncoding {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes
    )

    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
        return @{ Encoding = [System.Text.Encoding]::UTF8; Offset = 3 }
    }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) {
        return @{ Encoding = [System.Text.Encoding]::Unicode; Offset = 2 }
    }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) {
        return @{ Encoding = [System.Text.Encoding]::BigEndianUnicode; Offset = 2 }
    }
    return $null
}

<#
.SYNOPSIS
Resolves a .NET Encoding by charset name without throwing on unknown or invalid names.

.DESCRIPTION
Calls System.Text.Encoding.GetEncoding inside a guarded try/catch and returns the resolved Encoding or $null when the name is empty or unrecognized.

.PARAMETER Name
The candidate HTTP or HTML charset name.
#>
function Resolve-BridgeValidatedEncoding {
    [CmdletBinding()]
    [OutputType([System.Text.Encoding])]
    param (
        [Parameter()][AllowNull()][AllowEmptyString()][string]$Name
    )

    if ([string]::IsNullOrWhiteSpace($Name)) {
        return $null
    }
    $resolveFailure = $null
    try {
        return [System.Text.Encoding]::GetEncoding($Name)
    } catch {
        $resolveFailure = $_
    }
    Write-Verbose -Message "Unrecognized HTML charset '$Name': $($resolveFailure.Exception.Message)"
    return $null
}

<#
.SYNOPSIS
Extracts the declared character set name from an HTTP response Content-Type header or HTML meta charset tag.

.DESCRIPTION
Validates Response.Headers['Content-Type'] charset first (falling through to HTML meta scanning if the header charset is unrecognized) and strips HTML comments from the opening 4096 ASCII bytes before matching a meta charset declaration.

.PARAMETER Bytes
The raw response byte array.

.PARAMETER Response
Optional WebResponseObject providing HTTP headers.
#>
function Get-BridgeHtmlCharsetName {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes,
        [Parameter()][AllowNull()][object]$Response = $null
    )

    if ($Bytes.Length -eq 0) {
        return ''
    }
    if ($null -ne $Response) {
        $headersProp = $Response.PSObject.Properties['Headers']
        $headers = if ($null -ne $headersProp) { $headersProp.Value } else { $null }
        if ($headers -is [System.Collections.IDictionary] -and ([System.Collections.IDictionary]$headers).Contains('Content-Type')) {
            $ctVal = [string](([System.Collections.IDictionary]$headers).get_Item('Content-Type'))
            if ($ctVal -match '(?i)\bcharset\s*=\s*"?([a-z0-9._-]+)"?' -and $null -ne (Resolve-BridgeValidatedEncoding -Name $Matches[1])) {
                return $Matches[1]
            }
        }
    }
    $headLen = [System.Math]::Min(4096, $Bytes.Length)
    $asciiHead = [System.Text.Encoding]::ASCII.GetString($Bytes, 0, $headLen)
    $uncommentedHead = $asciiHead -replace '(?s)<!--(?:>|->|.*?--!?>|.*$)', ''
    if ($uncommentedHead -match '(?i)<meta\b[^>]*\bcharset\s*=\s*["'']?([a-z0-9._-]+)') {
        return $Matches[1]
    }
    return ''
}

<#
.SYNOPSIS
Decodes raw HTML response bytes using HTML5 BOM precedence, validated Content-Type charset, uncommented HTML meta charset, or UTF-8 fallback.

.DESCRIPTION
Handles empty byte arrays cleanly, honors UTF-8 and UTF-16 BOMs first, registers CodePagesEncodingProvider for legacy Greek encodings such as windows-1253 and ISO-8859-7, and falls back to UTF-8 when no valid charset is declared.

.PARAMETER Bytes
The raw response byte array.

.PARAMETER Response
The WebResponseObject whose headers may supply a charset parameter.
#>
function ConvertFrom-BridgeHtmlByteBuffer {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes,
        [Parameter()][AllowNull()][object]$Response = $null
    )

    if ($Bytes.Length -eq 0) {
        return ''
    }
    [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance)
    $bomInfo = Get-BridgeHtmlBomEncoding -Bytes $Bytes
    if ($null -ne $bomInfo) {
        return $bomInfo.Encoding.GetString($Bytes, $bomInfo.Offset, $Bytes.Length - $bomInfo.Offset)
    }
    $charset = Get-BridgeHtmlCharsetName -Bytes $Bytes -Response $Response
    $resolved = Resolve-BridgeValidatedEncoding -Name $charset
    $encoding = if ($null -ne $resolved) { $resolved } else { [System.Text.Encoding]::UTF8 }
    return $encoding.GetString($Bytes)
}

<#
.SYNOPSIS
Extracts decoded HTML text from an Invoke-WebRequest response object with full BOM and meta charset accuracy.

.DESCRIPTION
Decodes raw byte responses and prefers RawContentStream bytes when Content-Type omits an explicit charset so HTML meta charset declarations beyond PowerShell 7's 1024-byte prescan decode Greek text accurately.

.PARAMETER Response
The response object returned by Invoke-BridgeStatusWebRequest.
#>
function Get-BridgeResponseHtmlText {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][object]$Response
    )

    if ($Response.Content -is [byte[]]) {
        return (ConvertFrom-BridgeHtmlByteBuffer -Bytes $Response.Content -Response $Response)
    }
    $headersProp = $Response.PSObject.Properties['Headers']
    $headers = if ($null -ne $headersProp) { $headersProp.Value } else { $null }
    $hasHeaderCharset = ($headers -is [System.Collections.IDictionary]) -and
        ([System.Collections.IDictionary]$headers).Contains('Content-Type') -and
        ([string](([System.Collections.IDictionary]$headers).get_Item('Content-Type')) -match '(?i)\bcharset\s*=')
    $rawProp = $Response.PSObject.Properties['RawContentStream']
    if (-not $hasHeaderCharset -and $null -ne $rawProp -and $rawProp.Value -is [System.IO.MemoryStream] -and $rawProp.Value.Length -gt 0) {
        return (ConvertFrom-BridgeHtmlByteBuffer -Bytes ([byte[]]$rawProp.Value.ToArray()) -Response $Response)
    }
    return [string]$Response.Content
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
        $response = $null
        try {
            $response = Invoke-BridgeStatusWebRequest -Uri $Uri -Configuration $Configuration -Cmdlet $PSCmdlet
            $htmlData = Get-BridgeResponseHtmlText -Response $response
        } finally {
            Close-BridgeWebResponse -Response $response
        }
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
