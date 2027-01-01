<#
.SYNOPSIS
Ανακτά με ασφάλεια προαιρετική ιδιότητα από hashtable, λεξικό ή PSCustomObject.

.DESCRIPTION
Επιστρέφει την τιμή μιας προαιρετικής ιδιότητας χωρίς σφάλμα σε strict mode.

.PARAMETER InputObject
Το αντικείμενο ή λεξικό εισόδου.

.PARAMETER PropertyName
Το όνομα της ιδιότητας προς ανάγνωση.

.OUTPUTS
[object]
#>
function Get-BridgeOptionalProperty {
    param (
        [object]$InputObject,
        [string]$PropertyName
    )

    if ($null -eq $InputObject -or [string]::IsNullOrEmpty($PropertyName)) {
        return $null
    }

    if ($InputObject -is [System.Collections.IDictionary]) {
        $dict = [System.Collections.IDictionary]$InputObject
        if ($dict.Contains($PropertyName)) {
            return $dict[$PropertyName]
        }
        return $null
    }

    $prop = $InputObject.PSObject.Properties[$PropertyName]
    if ($null -ne $prop) {
        return $prop.Value
    }

    return $null
}
