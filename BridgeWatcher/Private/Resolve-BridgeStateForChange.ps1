<#
.SYNOPSIS
Reads a named string field case-insensitively from a non-generic IDictionary record.

.DESCRIPTION
Scans string keys in Dictionary using OrdinalIgnoreCase without invoking Contains on incompatible comparers, returning an empty string when absent or null.

.PARAMETER Dictionary
The IDictionary record to inspect.

.PARAMETER PropertyName
The key name to retrieve.
#>
function Get-BridgeDictionaryTargetStatus {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][System.Collections.IDictionary]$Dictionary,
        [Parameter()][string]$PropertyName = 'GefyraStatus'
    )

    foreach ($dictKey in ([System.Collections.IDictionary]$Dictionary).Keys) {
        if ($dictKey -is [string] -and [string]::Equals($dictKey, $PropertyName, [System.StringComparison]::OrdinalIgnoreCase)) {
            $val = ([System.Collections.IDictionary]$Dictionary).get_Item($dictKey)
            if ($null -ne $val) { return [string]$val }
            return ''
        }
    }
    return ''
}

<#
.SYNOPSIS
Reads a named string field case-insensitively from a generic IDictionary[string, object] record.

.DESCRIPTION
Scans key-value pairs in Dictionary using OrdinalIgnoreCase so ExpandoObject and case-sensitive generic dictionaries resolve cleanly, returning an empty string when absent or null.

.PARAMETER Dictionary
The generic string-keyed dictionary record to inspect.

.PARAMETER PropertyName
The key name to retrieve.
#>
function Get-BridgeGenericTargetStatus {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][System.Collections.Generic.IDictionary[string, object]]$Dictionary,
        [Parameter()][string]$PropertyName = 'GefyraStatus'
    )

    foreach ($kvp in ([System.Collections.Generic.IDictionary[string, object]]$Dictionary)) {
        if ([string]::Equals($kvp.Key, $PropertyName, [System.StringComparison]::OrdinalIgnoreCase)) {
            if ($null -ne $kvp.Value) { return [string]$kvp.Value }
            return ''
        }
    }
    return ''
}

<#
.SYNOPSIS
Safely extracts an optional string field (defaulting to GefyraStatus) from a change or bridge record object or dictionary.

.DESCRIPTION
Reads PropertyName case-insensitively from IDictionary or generic IDictionary[string, object] instances or via PSObject.Properties in StrictMode, returning an empty string when absent.

.PARAMETER Record
The change or bridge status record to inspect.

.PARAMETER PropertyName
The field name to read from Record (defaults to GefyraStatus).
#>
function Get-BridgeChangeTargetStatus {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)]$Record,
        [Parameter()][string]$PropertyName = 'GefyraStatus'
    )
    if ($Record -is [System.Collections.IDictionary]) {
        return (Get-BridgeDictionaryTargetStatus -Dictionary $Record -PropertyName $PropertyName)
    }
    if ($Record -is [System.Collections.Generic.IDictionary[string, object]]) {
        return (Get-BridgeGenericTargetStatus -Dictionary $Record -PropertyName $PropertyName)
    }
    $statusProp = $Record.PSObject.Properties[$PropertyName]
    if ($null -ne $statusProp -and $null -ne $statusProp.Value) {
        return [string]$statusProp.Value
    }
    return ''
}

<#
.SYNOPSIS
Filters state records matching TargetName, preferring entries whose GefyraStatus matches TargetStatus when present.

.DESCRIPTION
Collects all non-null records matching TargetName and returns only the subset matching TargetStatus when TargetStatus is non-empty and at least one status match exists, ensuring order-independent resolution for duplicate bridge names.

.PARAMETER Records
The state collection to search.

.PARAMETER TargetName
The target bridge name to match.

.PARAMETER TargetStatus
Optional target bridge status used to disambiguate duplicate bridge names.
#>
function Select-BridgeRecordForChange {
    [CmdletBinding()]
    [OutputType([object[]])]
    param (
        [Parameter()][AllowNull()][AllowEmptyCollection()][object]$Records = @(),
        [Parameter(Mandatory)][string]$TargetName,
        [Parameter()][AllowEmptyString()][string]$TargetStatus = ''
    )
    $nameMatches = [System.Collections.Generic.List[object]]::new()
    $statusMatches = [System.Collections.Generic.List[object]]::new()
    $filterByStatus = -not [string]::IsNullOrEmpty($TargetStatus)
    if ($Records -is [System.Collections.IDictionary] -or $Records -is [System.Collections.Generic.IDictionary[string, object]]) {
        $recordList = [object[]]::new(1)
        $recordList[0] = $Records
    } else {
        $recordList = @($Records)
    }
    foreach ($entry in $recordList) {
        if ($null -eq $entry -or (Get-BridgeChangeTargetStatus -Record $entry -PropertyName 'GefyraName') -ne $TargetName) {
            continue
        }
        $nameMatches.Add($entry)
        if ($filterByStatus -and (Get-BridgeChangeTargetStatus -Record $entry) -eq $TargetStatus) {
            $statusMatches.Add($entry)
        }
    }
    if ($statusMatches.Count -gt 0) {
        return ,$statusMatches.ToArray()
    }
    return ,$nameMatches.ToArray()
}

<#
.SYNOPSIS
Επιλύει το αντικείμενο κατάστασης γέφυρας που αντιστοιχεί σε μια ανιχνευθείσα αλλαγή.

.DESCRIPTION
Η Resolve-BridgeStateForChange αναζητά την πλήρη εγγραφή κατάστασης γέφυρας
για μια δεδομένη αλλαγή, αντιστοιχίζοντας το GefyraName (και το GefyraStatus όταν υπάρχουν διπλότυπα) στα arrays
CurrentState ή PreviousState, ανάλογα με την κατεύθυνση του SideIndicator.

.PARAMETER Change
Το αντικείμενο αλλαγής που περιέχει GefyraName και SideIndicator.

.PARAMETER PreviousState
Η προηγούμενη συλλογή κατάστασης γεφυρών.

.PARAMETER CurrentState
Η τρέχουσα συλλογή κατάστασης γεφυρών.

.OUTPUTS
[object[]] - Array of matching bridge state objects.

.EXAMPLE
$state = Resolve-BridgeStateForChange -Change $change -PreviousState $prev -CurrentState $curr

.NOTES
Για αλλαγές '=>', αναζητά μόνο στο CurrentState. Για αλλαγές '<=', αναζητά
πρώτα στο CurrentState και εναλλακτικά στο PreviousState.
#>
function Resolve-BridgeStateForChange {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)]$Change,
        [Parameter()]
        [AllowNull()]
        [AllowEmptyCollection()]
        [object]$PreviousState = @(),
        [Parameter(Mandatory)][object]$CurrentState
    )

    $targetName = $Change.GefyraName
    $targetStatus = Get-BridgeChangeTargetStatus -Record $Change
    $currentMatches = Select-BridgeRecordForChange -Records $CurrentState -TargetName $targetName -TargetStatus $targetStatus
    if ($currentMatches.Count -gt 0 -or $Change.SideIndicator -ne '<=') {
        return ,$currentMatches
    }

    $previousMatches = Select-BridgeRecordForChange -Records $PreviousState -TargetName $targetName -TargetStatus $targetStatus
    return ,$previousMatches
}
