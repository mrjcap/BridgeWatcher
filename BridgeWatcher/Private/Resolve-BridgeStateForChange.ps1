<#
.SYNOPSIS
Checks whether a bridge state entry matches a target name and optional status filter.

.DESCRIPTION
Returns true when Entry is non-null, its GefyraName equals TargetName, and either TargetStatus is null or Entry.GefyraStatus equals TargetStatus.

.PARAMETER Entry
The bridge state record to inspect.

.PARAMETER TargetName
The required GefyraName value.

.PARAMETER TargetStatus
Optional GefyraStatus value to match when provided.

.OUTPUTS
[bool]
#>
function Test-BridgeChangedStatusMatch {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter()][AllowNull()][object]$Entry,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$TargetName,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$TargetStatus = $null
    )

    if ($null -eq $Entry -or $Entry.GefyraName -ne $TargetName) { return $false }
    if ($null -eq $TargetStatus -or $TargetStatus -eq '') { return $true }
    return ($Entry.GefyraStatus -eq $TargetStatus)
}

<#
.SYNOPSIS
Επιλύει το αντικείμενο κατάστασης γέφυρας που αντιστοιχεί σε μια ανιχνευθείσα αλλαγή.

.DESCRIPTION
Η Resolve-BridgeStateForChange αναζητά την πλήρη εγγραφή κατάστασης γέφυρας
για μια δεδομένη αλλαγή, αντιστοιχίζοντας το GefyraName στα arrays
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

    $targetName = [string]$Change.GefyraName
    $targetStatusProp = $Change.PSObject.Properties['GefyraStatus']
    $targetStatus = if ($null -ne $targetStatusProp) { [string]$targetStatusProp.Value } else { '' }
    $currentMatches = @(@($CurrentState) | Where-Object -FilterScript { Test-BridgeChangedStatusMatch -Entry $_ -TargetName $targetName -TargetStatus $targetStatus })
    if ($currentMatches.Count -gt 0) {
        return ,$currentMatches
    }
    $currentNameOnly = @(@($CurrentState) | Where-Object -FilterScript { Test-BridgeChangedStatusMatch -Entry $_ -TargetName $targetName })
    if ($currentNameOnly.Count -gt 0 -or $Change.SideIndicator -ne '<=') {
        return ,$currentNameOnly
    }
    $previousMatches = @(@($PreviousState) | Where-Object -FilterScript { Test-BridgeChangedStatusMatch -Entry $_ -TargetName $targetName -TargetStatus $targetStatus })
    return ,$previousMatches
}
