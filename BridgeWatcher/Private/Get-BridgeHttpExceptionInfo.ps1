<#
.SYNOPSIS
Extracts an integer HTTP status code from a response object, exception, or inner exception.

.DESCRIPTION
Safely inspects StatusCode on Response, Exception, and InnerException under StrictMode without throwing on missing properties.

.PARAMETER Exception
The exception instance to inspect.

.PARAMETER Response
Optional HTTP response object already extracted from Exception.

.OUTPUTS
[object]
#>
function Get-BridgeHttpStatusCode {
    [CmdletBinding()]
    [OutputType([int])]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][System.Exception]$Exception,
        [Parameter()][AllowNull()][object]$Response
    )

    foreach ($candidate in @($Response, $Exception, $Exception.InnerException)) {
        if ($null -eq $candidate) { continue }
        $codeProp = $candidate.PSObject.Properties['StatusCode']
        if ($null -ne $codeProp -and $null -ne $codeProp.Value) {
            return [int]$codeProp.Value
        }
    }
    return $null
}

<#
.SYNOPSIS
Extracts a Retry-After delay in whole seconds from an HTTP response header when present.

.DESCRIPTION
Supports both relative Delta and absolute HTTP Date Retry-After header formats safely under StrictMode.

.PARAMETER Response
Optional HTTP response object to inspect.

.OUTPUTS
[object]
#>
function Get-BridgeRetryAfterSecond {
    [CmdletBinding()]
    [OutputType([object])]
    param (
        [Parameter()][AllowNull()][object]$Response
    )

    if ($null -eq $Response) { return $null }
    $headersProp = $Response.PSObject.Properties['Headers']
    if ($null -eq $headersProp -or $null -eq $headersProp.Value) { return $null }
    $raProp = $headersProp.Value.PSObject.Properties['RetryAfter']
    if ($null -eq $raProp -or $null -eq $raProp.Value) { return $null }
    $ra = $raProp.Value
    $deltaProp = $ra.PSObject.Properties['Delta']
    if ($null -ne $deltaProp -and $null -ne $deltaProp.Value) {
        return [Math]::Max(0, [Math]::Ceiling(([timespan]$deltaProp.Value).TotalSeconds))
    }
    $dateProp = $ra.PSObject.Properties['Date']
    if ($null -ne $dateProp -and $null -ne $dateProp.Value) {
        return [Math]::Max(0, [Math]::Ceiling((([datetimeoffset]$dateProp.Value) - [datetimeoffset]::UtcNow).TotalSeconds))
    }
    return $null
}

<#
.SYNOPSIS
Formats a URL safely for diagnostic output when the full display sanitizer helper is available.

.DESCRIPTION
Delegates to Get-BridgeSanitizedDisplayUrl when loaded and otherwise returns the supplied URL unchanged so standalone dot-sourcing stays functional.

.PARAMETER Url
The URL string to format safely.

.PARAMETER BaseUrl
Optional base image URL passed to the display sanitizer.

.OUTPUTS
[string]
#>
function Format-BridgeSafeTargetUrl {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter()][AllowNull()][AllowEmptyString()][string]$Url,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$BaseUrl = ''
    )

    if ([string]::IsNullOrEmpty($Url)) { return '' }
    if ($null -ne (Get-Command -Name Get-BridgeSanitizedDisplayUrl -ErrorAction SilentlyContinue)) {
        return Get-BridgeSanitizedDisplayUrl -Url $Url -BaseUrl $BaseUrl
    }
    return $Url
}

<#
.SYNOPSIS
Redacts URL credentials, query strings, and fragments inside diagnostic error messages.

.DESCRIPTION
Uses the compiled script ErrorUrlSanitizeRegex and Get-BridgeSanitizedDisplayUrl when loaded, falling back to the raw message during standalone unit dot-sourcing.

.PARAMETER Message
The raw error message to sanitize.

.PARAMETER BaseUrl
Optional base image URL passed to the display sanitizer.

.OUTPUTS
[string]
#>
function Format-BridgeSafeErrorMessage {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'BaseUrl', Justification = 'Used inside the regex MatchEvaluator scriptblock within module scope.')]
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter()][AllowNull()][AllowEmptyString()][string]$Message,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$BaseUrl = ''
    )

    if ([string]::IsNullOrEmpty($Message)) { return '' }
    $rxVar = Get-Variable -Scope Script -Name ErrorUrlSanitizeRegex -ErrorAction SilentlyContinue
    if ($null -eq $rxVar -or $null -eq $rxVar.Value) { return $Message }
    if ($null -eq (Get-Command -Name Get-BridgeSanitizedDisplayUrl -ErrorAction SilentlyContinue)) { return $Message }
    return $rxVar.Value.Replace(
        $Message,
        { param($match) Get-BridgeSanitizedDisplayUrl -Url $match.Value -BaseUrl $BaseUrl }
    )
}

<#
.SYNOPSIS
Εξάγει την απόκριση HTTP, τον κωδικό κατάστασης, προαιρετικό Retry-After και αν το σφάλμα είναι μη ανακτήσιμο.

.DESCRIPTION
Ανακτά με ασφάλεια τις ιδιότητες Response και StatusCode μιας εξαίρεσης υπό strict mode
(συμπεριλαμβανομένων των HttpRequestException.StatusCode και InnerException)
και ελέγχει αν ο κωδικός κατάστασης HTTP ανήκει στους μη ανακτήσιμους κωδικούς.

.PARAMETER Exception
Το αντικείμενο εξαίρεσης προς εξέταση.

.PARAMETER FatalStatusCodes
Οι κωδικοί κατάστασης HTTP στους οποίους δεν γίνεται επανάληψη.

.OUTPUTS
[PSCustomObject]
#>
function Get-BridgeHttpExceptionInfo {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [System.Exception]$Exception,

        [Parameter(Mandatory)]
        [int[]]$FatalStatusCodes
    )

    $responseProp = $Exception.PSObject.Properties['Response']
    $response = if ($null -ne $responseProp) { $responseProp.Value } else { $null }
    if ($null -eq $response -and $null -ne $Exception.InnerException) {
        $innerRespProp = $Exception.InnerException.PSObject.Properties['Response']
        $response = if ($null -ne $innerRespProp) { $innerRespProp.Value } else { $null }
    }

    $statusCode = Get-BridgeHttpStatusCode -Exception $Exception -Response $response
    $retryAfterSeconds = Get-BridgeRetryAfterSecond -Response $response
    $isFatal = ($null -ne $statusCode) -and ($statusCode -in $FatalStatusCodes)

    return [PSCustomObject]@{
        Response          = $response
        StatusCode        = $statusCode
        RetryAfterSeconds = $retryAfterSeconds
        IsFatal           = $isFatal
    }
}
