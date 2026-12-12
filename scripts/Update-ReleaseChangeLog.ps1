<#
.SYNOPSIS
Αυτόματο update CHANGELOG.md με βάση τα git commits από το προηγούμενο release tag.

.DESCRIPTION
Εντοπίζει το προηγούμενο release tag μέσω git tag --sort=version:refname,
καλεί το Manage-Changelog.ps1 για την ενημέρωση του CHANGELOG.md και γράφει
'true' ή 'false' στο changelog_updated.flag για χρήση από το CI workflow.

.PARAMETER Version
Η νέα έκδοση που θα περαστεί στο CHANGELOG.

.PARAMETER ChangelogPath
Προαιρετική διαδρομή προς το CHANGELOG.md (προεπιλογή: ../CHANGELOG.md).

.PARAMETER UpdatedFlagPath
Προαιρετική διαδρομή προς το αρχείο σημαίας ενημέρωσης (προεπιλογή: ./changelog_updated.flag).

.PARAMETER IncludeMergeCommits
Αν ενεργοποιηθεί, περιλαμβάνονται και merge commits στο changelog.

.EXAMPLE
./Update-ReleaseChangeLog.ps1 -Version 1.0.20

.EXAMPLE
./Update-ReleaseChangeLog.ps1 -Version 1.0.21 -IncludeMergeCommits

.NOTES
Δημιουργεί το αρχείο changelog_updated.flag με 'true' ή 'false'.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Version,

    [Parameter()]
    [string]$ChangelogPath,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$UpdatedFlagPath = './changelog_updated.flag',

    [Parameter()]
    [switch]$IncludeMergeCommits
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

<#
.SYNOPSIS
Εντοπίζει το προηγούμενο semver tag πριν από την έκδοση-στόχο.

.DESCRIPTION
Βρίσκει την προηγούμενη ετικέτα έκδοσης που προηγείται της ζητούμενης έκδοσης.

.PARAMETER TargetVersion
The version being processed.
#>
function Get-PreviousReleaseTag {
    param(
        [Parameter(Mandatory)]
        [string]$TargetVersion
    )

    $tagOutput = @(git tag --sort=version:refname 2>$null)
    $tags = @($tagOutput | Where-Object -FilterScript { $_ -match '^v\d+\.\d+\.\d+$' })
    if ($tags.Count -eq 0) {
        return $null
    }

    $versionTag = "v$TargetVersion"
    $currentIndex = [array]::IndexOf($tags, $versionTag)
    if ($currentIndex -gt 0) {
        return $tags[$currentIndex - 1]
    }
    if ($currentIndex -eq -1) {
        return $tags[-1]
    }

    return $null
}

if ([string]::IsNullOrWhiteSpace($ChangelogPath)) {
    $ChangelogPath = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'CHANGELOG.md'
}

$manageScriptPath = Join-Path -Path $PSScriptRoot -ChildPath 'Manage-Changelog.ps1'
if (-not (Test-Path -LiteralPath $manageScriptPath)) {
    Set-Content -LiteralPath $UpdatedFlagPath -Value 'false' -Encoding utf8
    Write-Error -Message "Required script not found: $manageScriptPath"
    exit 1
}

try {
    $previousTag = Get-PreviousReleaseTag -TargetVersion $Version
    $previousLabel = if ($previousTag) { $previousTag } else { 'None' }
    Write-Verbose -Message "Previous tag: $previousLabel | Target version: v$Version"

    $manageSplat = @{
        Version         = $Version
        Action          = 'Update'
        ChangelogPath   = $ChangelogPath
        UpdatedFlagPath = $UpdatedFlagPath
    }
    if ($previousTag) {
        $manageSplat['From'] = $previousTag
    }
    if ($IncludeMergeCommits) {
        $manageSplat['IncludeMergeCommits'] = $true
    }

    & $manageScriptPath @manageSplat
} catch {
    Set-Content -LiteralPath $UpdatedFlagPath -Value 'false' -Encoding utf8
    Write-Error -Message "Failed to update changelog: $_"
    exit 1
}
