<#
.SYNOPSIS
Trims a panel-primary HTML fragment at the end of the bridge panel.

.DESCRIPTION
Removes trailing non-bridge sections, landmarks, and markup following the balanced closing div of the bridge panel while tolerating malformed panel-heading closes that immediately precede a panel-body div.

.PARAMETER BlockHtml
The raw HTML substring following an opening panel-primary div tag.
#>
function Select-BridgePanelScopeHtml {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][AllowEmptyString()][string]$BlockHtml
    )

    $boundaryPattern = '(?i)<(?:footer|nav|aside|section)\b|<div[^>]+class=["''][^"'']*(?:\bpanel-(?!heading\b|body\b|title\b)[a-z0-9_-]+|\bfooter\b)[^"'']*["'']'
    $scoped = ([regex]::Split($BlockHtml, $boundaryPattern))[0]
    $divMatches = [regex]::Matches($scoped, '(?i)<(/?)div\b[^>]*>')
    $depth = 1
    foreach ($tag in $divMatches) {
        if ($tag.Groups[1].Value -eq '/') {
            $depth--
            if ($depth -eq 0) {
                $remainder = $scoped.Substring($tag.Index + $tag.Length)
                if ($remainder -match '(?is)^\s*<div[^>]+class=["''][^"'']*panel-body[^"'']*["'']') {
                    $depth = 1
                    continue
                }
                return $scoped.Substring(0, $tag.Index)
            }
        } else {
            $depth++
        }
    }
    return $scoped
}

<#
.SYNOPSIS
Εξάγει όλους τους συνδέσμους εικόνων από HTML περιεχόμενο.

.DESCRIPTION
Η Get-BridgeImage αναλύει HTML δεδομένα και επιστρέφει αντικείμενα
με τους συνδέσμους εικόνων που σχετίζονται με την κατάσταση της γέφυρας.

.PARAMETER HtmlContent
Το HTML περιεχόμενο της σελίδας ως συμβολοσειρά (string).

.PARAMETER Location
Η τοποθεσία της γέφυρας ('poseidonia' ή 'isthmia').

.OUTPUTS
[System.Collections.ArrayList] - Λίστα από αντικείμενα εικόνων με την ιδιότητα 'src'.

.NOTES
Η ανάλυση βασίζεται σε κανονικές εκφράσεις (regex) για την εύρεση εικόνων.

.PARAMETER Configuration
Η διαμόρφωση της BridgeWatcher που χρησιμοποιεί η συνάρτηση.
#>
function Get-BridgeImage {
    [CmdletBinding()]
    [OutputType([System.Collections.ArrayList])]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$HtmlContent,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][ValidateSet('poseidonia', 'isthmia')] [string]$Location
    )

    $bridgePattern = if ($Location -eq 'poseidonia') { 'Ποσειδων[ιίΙΊ]α' } else { 'Ισθμ[ιίΙΊ]α' }

    $blocks = [regex]::Split($HtmlContent, '(?i)<div[^>]+class=["''][^"'']*panel-primary[^"'']*["''][^>]*>')
    $panelBlocks = @($blocks | Select-Object -Skip 1 | ForEach-Object -Process { Select-BridgePanelScopeHtml -BlockHtml $_ })

    $headingPattern = "(?is)<h([1-6])\b[^>]*>(?:(?!</?h[1-6]\b).)*?$bridgePattern(?:(?!</?h[1-6]\b).)*?</h\1\s*>"
    $block = $panelBlocks | Where-Object -FilterScript { $_ -match $headingPattern } | Select-Object -First 1
    if (-not $block) {
        $block = $panelBlocks | Where-Object -FilterScript { $_ -notmatch '(?i)<h[1-6]\b' -and $_ -match "(?i)$bridgePattern" } | Select-Object -First 1
    }
    if (-not $block) {
        $writeBridgeLogSplat = @{
            Stage         = 'Ανάλυση'
            Message       = "❌ Δεν βρέθηκε block για $Location"
            WarningPrefix = 'Bridge block error log write failed'
        }
        Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration

        $errorRecord = [System.Management.Automation.ErrorRecord]::new(
            ([System.Exception]::new("Δεν βρέθηκε block για τη θέση $Location.")),
            'BridgeImageBlockNotFound',
            [System.Management.Automation.ErrorCategory]::ObjectNotFound,
            $Location
        )
        $PSCmdlet.ThrowTerminatingError($errorRecord)
    }

    $bmatches = [regex]::Matches($block, '(?i)<img[^>]+src=["'']([^"'']+)["'']')
    $imageList = [System.Collections.ArrayList]::new()
    foreach ($m in $bmatches) {
        $src = $m.Groups[1].Value
        if ($src -notmatch '\.png([?#].*)?$' -and $src -match 'image-bridge|info\.php') {
            $null = $imageList.Add([pscustomobject]@{ src = $src })
        }
    }
    return [System.Collections.ArrayList]::new([object[]]@($imageList))
}
