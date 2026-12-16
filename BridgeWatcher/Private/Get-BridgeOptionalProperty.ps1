<#
.SYNOPSIS
Ανακτά με ασφάλεια προαιρετική ιδιότητα από hashtable ή PSCustomObject.

.DESCRIPTION
Επιστρέφει την τιμή μιας προαιρετικής ιδιότητας χωρίς σφάλμα σε strict mode.

.PARAMETER InputObject
Το αντικείμενο ή hashtable εισόδου.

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

    if ($null -eq $InputObject) {
        return $null
    }

    if ($InputObject -is [System.Collections.IDictionary]) {
        return $InputObject[$PropertyName]
    }

    $prop = $InputObject.PSObject.Properties[$PropertyName]
    if ($null -ne $prop) {
        return $prop.Value
    }

    return $null
}
