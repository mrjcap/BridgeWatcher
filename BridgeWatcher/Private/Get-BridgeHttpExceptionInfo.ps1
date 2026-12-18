<#
.SYNOPSIS
Εξάγει την απόκριση HTTP και αν το σφάλμα είναι μη ανακτήσιμο.

.DESCRIPTION
Ανακτά με ασφάλεια την ιδιότητα Response μιας εξαίρεσης υπό strict mode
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
    $statusCodeProp = if ($null -ne $response) { $response.PSObject.Properties['StatusCode'] } else { $Exception.PSObject.Properties['StatusCode'] }
    $isFatal = ($null -ne $statusCodeProp) -and ($null -ne $statusCodeProp.Value) -and (([int]$statusCodeProp.Value) -in $FatalStatusCodes)

    return [PSCustomObject]@{
        Response = $response
        IsFatal  = $isFatal
    }
}

<#
.SYNOPSIS
Disposes a single optional IDisposable resource without propagating teardown exceptions.

.DESCRIPTION
Calls Dispose when Target implements IDisposable, isolating any disposal failure and logging it to Verbose so sibling resources still get disposed and try-block exceptions are never masked.

.PARAMETER Target
The candidate disposable object.
#>
function Invoke-BridgeSafeDispose {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter()][AllowNull()][object]$Target
    )

    if ($Target -is [System.IDisposable]) {
        $disposeError = $null
        try {
            $Target.Dispose()
        } catch {
            $disposeError = $_
        }
        if ($null -ne $disposeError) {
            Write-Verbose -Message "Resource disposal failed: $($disposeError.Exception.Message)"
        }
    }
}

<#
.SYNOPSIS
Disposes an Invoke-WebRequest response and its underlying RawContentStream and BaseResponse handles.

.DESCRIPTION
Safely disposes RawContentStream, BaseResponse, and the response object itself when any of them implements IDisposable so PowerShell 7 WebResponseObject streams do not leak even if an earlier Dispose throws.

.PARAMETER Response
The response object returned by Invoke-WebRequest.
#>
function Close-BridgeWebResponse {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter()][AllowNull()][object]$Response
    )

    if ($null -eq $Response) {
        return
    }
    foreach ($propName in @('RawContentStream', 'BaseResponse')) {
        $prop = $Response.PSObject.Properties[$propName]
        if ($null -ne $prop) {
            Invoke-BridgeSafeDispose -Target $prop.Value
        }
    }
    Invoke-BridgeSafeDispose -Target $Response
}
