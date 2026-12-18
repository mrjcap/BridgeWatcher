<#
.SYNOPSIS
Looks up a property name case-insensitively inside a non-generic IDictionary without throwing on incompatible key comparers.

.DESCRIPTION
Checks exact key membership first (catching InvalidOperationException and ArgumentException from SortedList or typed dictionaries) and falls back to an OrdinalIgnoreCase scan of string keys.

.PARAMETER Dictionary
The IDictionary instance to inspect.

.PARAMETER PropertyName
The property name to retrieve.
#>
function Get-BridgeDictionaryPropertyValue {
    [CmdletBinding()]
    [OutputType([object], [object[]])]
    param (
        [Parameter(Mandatory)][System.Collections.IDictionary]$Dictionary,
        [Parameter(Mandatory)][string]$PropertyName
    )

    $hasExact = $false
    try {
        $hasExact = ([System.Collections.IDictionary]$Dictionary).Contains($PropertyName)
    } catch [System.InvalidOperationException], [System.ArgumentException] {
        $hasExact = $false
    }
    if ($hasExact) {
        $dictVal = ([System.Collections.IDictionary]$Dictionary).get_Item($PropertyName)
        if ($null -eq $dictVal) { return $null }
        return ,$dictVal
    }
    foreach ($dictKey in ([System.Collections.IDictionary]$Dictionary).Keys) {
        if ($dictKey -is [string] -and [string]::Equals($dictKey, $PropertyName, [System.StringComparison]::OrdinalIgnoreCase)) {
            $matchedVal = ([System.Collections.IDictionary]$Dictionary).get_Item($dictKey)
            if ($null -eq $matchedVal) { return $null }
            return ,$matchedVal
        }
    }
    return $null
}

<#
.SYNOPSIS
Looks up a property name case-insensitively inside a generic IDictionary[string, object].

.DESCRIPTION
Checks exact key membership via TryGetValue and falls back to an OrdinalIgnoreCase scan of entries.

.PARAMETER Dictionary
The generic string-keyed dictionary to inspect.

.PARAMETER PropertyName
The property name to retrieve.
#>
function Get-BridgeGenericDictionaryPropertyValue {
    [CmdletBinding()]
    [OutputType([object], [object[]])]
    param (
        [Parameter(Mandatory)][System.Collections.Generic.IDictionary[string, object]]$Dictionary,
        [Parameter(Mandatory)][string]$PropertyName
    )

    $genVal = $null
    if (([System.Collections.Generic.IDictionary[string, object]]$Dictionary).TryGetValue($PropertyName, [ref]$genVal)) {
        if ($null -eq $genVal) { return $null }
        return ,$genVal
    }
    foreach ($kvp in ([System.Collections.Generic.IDictionary[string, object]]$Dictionary)) {
        if ([string]::Equals($kvp.Key, $PropertyName, [System.StringComparison]::OrdinalIgnoreCase)) {
            if ($null -eq $kvp.Value) { return $null }
            return ,$kvp.Value
        }
    }
    return $null
}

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

    if ($null -eq $InputObject -or [string]::IsNullOrEmpty($PropertyName)) {
        return $null
    }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $dictResult = Get-BridgeDictionaryPropertyValue -Dictionary $InputObject -PropertyName $PropertyName
        if ($null -eq $dictResult) { return $null }
        return ,$dictResult
    }
    if ($InputObject -is [System.Collections.Generic.IDictionary[string, object]]) {
        $genResult = Get-BridgeGenericDictionaryPropertyValue -Dictionary $InputObject -PropertyName $PropertyName
        if ($null -eq $genResult) { return $null }
        return ,$genResult
    }
    $prop = $InputObject.PSObject.Properties[$PropertyName]
    if ($null -ne $prop) {
        $propVal = $prop.Value
        if ($null -ne $propVal) {
            return ,$propVal
        }
    }
    return $null
}
