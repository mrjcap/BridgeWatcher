$script:HtmlStrippableMarkerPattern = '(?i)<!--|<(?:script|style|textarea|title)'
$script:HtmlQuotedLtPattern = '(?is)<(?:[a-z/]|!(?!--))(?>[^''">]+|"[^"<]*"|''[^''<]*'')*(?:"[^"]*<[^"]*"|''[^'']*<[^'']*'')'
$script:HtmlSimpleStripPattern = '(?is)<(?<raw>script|style|textarea|title)(?=[\s/>])(?>"[^"]*"|''[^'']*''|[^''">])*>(?:(?!</\k<raw>\s*>).)*?(?:</\k<raw>\s*>|$)|<!--(?:.*?-->|.*$)'
$script:HtmlFullStripRegex = [regex]::new(
    '(?is)(?<strip><(?<raw>script|style|textarea|title)(?=[\s/>])(?>"[^"]*"|''[^'']*''|[^''">])*>(?:(?!</\k<raw>\s*>).)*?(?:</\k<raw>\s*>|$)|<!--(?:.*?-->|.*$))|<(?:[a-z/]|!(?!--))(?>"[^"]*"|''[^'']*''|[^''">])*>',
    [System.Text.RegularExpressions.RegexOptions]::Compiled
)
$script:HtmlStripEvaluator = [System.Text.RegularExpressions.MatchEvaluator]{
    param($match)
    if ($match.Groups['strip'].Success) {
        return ' '
    }
    return $match.Value
}
$script:PanelPrimarySplitPattern = '(?is)<div(?=\s)(?>"[^"]*"|''[^'']*''|\s+|[^''">\s]+)*?(?<=[\s"''])class\s*=\s*(?:"[^"]*\bpanel-primary\b[^"]*"|''[^'']*\bpanel-primary\b[^'']*'')(?>"[^"]*"|''[^'']*''|[^''">]+)*>'
$script:TrailingDivRegex = [regex]::new('(?i)class=["''][^"'']*(?:\bpanel-(?!heading\b|body\b|title\b)[a-z0-9_-]+|\bfooter\b)[^"'']*["'']', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:PanelBodyRegex = [regex]::new('(?i)class=["''][^"'']*panel-body[^"'']*["'']', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:HeadingOnlyRegex = [regex]::new('(?is)^\s*<h([1-6])\b[^>]*>(?:(?!</?h[1-6]\b).)*?</h\1\s*>\s*$', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:NextPanelBodyRegex = [regex]::new('(?is)^\s*<div(?=\s)(?>"[^"]*"|''[^'']*''|\s+|[^''">\s]+)*?(?<=[\s"''])class\s*=\s*(?:"[^"]*\bpanel-body\b[^"]*"|''[^'']*\bpanel-body\b[^'']*'')', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:DivTagRegex = [regex]::new('(?is)(?<divtag><(?<close>/?)div(?=[\s/>])(?>"[^"]*"|''[^'']*''|[^''">]+)*>)|<[a-z/!][^\s/>]*(?>"[^"]*"|''[^'']*''|[^''">]+)*>', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:FallbackLandmarkRegex = [regex]::new('(?i)<(?:footer|nav|aside|section)\b', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:AnyHeadingTagPattern = '(?i)<h[1-6]\b'
$script:ImgTagRegex = [regex]::new('(?is)<img\b(?=\s)(?<attrs>(?>"[^"]*"|''[^'']*''|[^''">])*)>', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:AttrRegex = [regex]::new('(?is)(?:(?<=\s)|(?<=["'']))(?<name>[^\s"''=<>`/]+)(?:\s*=\s*(?:"(?<val>[^"]*)"|''(?<val>[^'']*)''|(?<val>[^\s"''=<>`]+)))?', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:PngExtPattern = '(?i)\.png([?#].*)?$'
$script:BridgeSrcPattern = '(?i)image-bridge|info\.php'
$script:LocationPatternMap = @{
    'poseidonia' = @{
        Heading = '(?is)<h([1-6])\b[^>]*>(?:(?!</?h[1-6]\b).)*?Ποσειδων[ιίΙΊ]α(?:(?!</?h[1-6]\b).)*?</h\1\s*>'
        Name    = '(?i)Ποσειδων[ιίΙΊ]α'
    }
    'isthmia'    = @{
        Heading = '(?is)<h([1-6])\b[^>]*>(?:(?!</?h[1-6]\b).)*?Ισθμ[ιίΙΊ]α(?:(?!</?h[1-6]\b).)*?</h\1\s*>'
        Name    = '(?i)Ισθμ[ιίΙΊ]α'
    }
}
$script:LastParsedHtml = $null
$script:LastParsedPanelBlocks = $null

<#
.SYNOPSIS
Removes HTML comments and raw script or style blocks while preserving comment-like text inside quoted tag attributes.

.DESCRIPTION
Scans HTML left-to-right so script and style blocks and real HTML comments are replaced with spaces while quoted attribute values in HTML tags remain intact.

.PARAMETER HtmlContent
The raw HTML string to sanitize for panel and image extraction.
#>
function Get-BridgeHtmlWithoutComment {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][AllowEmptyString()][string]$HtmlContent
    )

    if ($HtmlContent -notmatch $script:HtmlStrippableMarkerPattern) {
        return $HtmlContent
    }
    if ($HtmlContent -notmatch $script:HtmlQuotedLtPattern) {
        return ($HtmlContent -replace $script:HtmlSimpleStripPattern, ' ')
    }
    return $script:HtmlFullStripRegex.Replace($HtmlContent, $script:HtmlStripEvaluator)
}

<#
.SYNOPSIS
Checks whether a depth-zero closing div tag represents a malformed panel-heading close before a panel-body div.

.DESCRIPTION
Returns true when no panel-body has been seen yet, the fragment before the closing tag contains only a single heading element, and the following markup begins with a panel-body div.

.PARAMETER ScanHtml
The comment-stripped panel fragment being scanned.

.PARAMETER Tag
The regex Match object for the closing div tag.

.PARAMETER SeenPanelBody
Indicates whether an opening panel-body div has already been encountered.
#>
function Test-BridgeMalformedHeadingClose {
    param (
        [string]$ScanHtml,
        [System.Text.RegularExpressions.Match]$Tag,
        [bool]$SeenPanelBody
    )

    if ($SeenPanelBody) {
        return $false
    }
    return $script:HeadingOnlyRegex.IsMatch($ScanHtml.Substring(0, $Tag.Index)) -and
        $script:NextPanelBodyRegex.IsMatch($ScanHtml.Substring($Tag.Index + $Tag.Length))
}

<#
.SYNOPSIS
Trims a panel-primary HTML fragment at the end of the bridge panel.

.DESCRIPTION
Removes trailing non-bridge sections, landmarks, and markup following the balanced closing div of the bridge panel while tolerating malformed panel-heading closes that immediately precede a panel-body div.

.PARAMETER BlockHtml
The raw HTML substring following an opening panel-primary div tag.

.PARAMETER SkipCommentStrip
Skips invoking Get-BridgeHtmlWithoutComment when the caller has already stripped comments and raw blocks from the full document.
#>
function Select-BridgePanelScopeHtml {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][AllowEmptyString()][string]$BlockHtml,
        [Parameter()][switch]$SkipCommentStrip
    )

    $scanHtml = if ($SkipCommentStrip) { $BlockHtml } else { Get-BridgeHtmlWithoutComment -HtmlContent $BlockHtml }
    $divMatches = $script:DivTagRegex.Matches($scanHtml)
    $depth = 1
    $seenPanelBody = $false
    foreach ($tag in $divMatches) {
        if (-not $tag.Groups['divtag'].Success) {
            continue
        }
        $isOpen = $tag.Groups['close'].Value -ne '/'
        if ($isOpen -and $script:TrailingDivRegex.IsMatch($tag.Value)) {
            return $scanHtml.Substring(0, $tag.Index)
        } elseif ($isOpen) {
            $seenPanelBody = $seenPanelBody -or $script:PanelBodyRegex.IsMatch($tag.Value)
            $depth++
            continue
        }
        $depth--
        if ($depth -gt 0) {
            continue
        } elseif (Test-BridgeMalformedHeadingClose -ScanHtml $scanHtml -Tag $tag -SeenPanelBody $seenPanelBody) {
            $depth = 1
            continue
        }
        return $scanHtml.Substring(0, $tag.Index)
    }
    $fallbackMatch = $script:FallbackLandmarkRegex.Match($scanHtml)
    if ($fallbackMatch.Success) {
        return $scanHtml.Substring(0, $fallbackMatch.Index)
    }
    return $scanHtml
}

<#
.SYNOPSIS
Extracts and caches scoped panel-primary HTML blocks for an HTML document.

.DESCRIPTION
Reuses the most recently parsed panel block list when called repeatedly with the identical HTML string across bridge locations within the same poll.

.PARAMETER HtmlContent
The raw HTML document to split into scoped bridge panels.
#>
function Get-BridgePanelBlockList {
    param (
        [string]$HtmlContent
    )

    if ($null -ne $script:LastParsedPanelBlocks -and $HtmlContent -ceq $script:LastParsedHtml) {
        return ,$script:LastParsedPanelBlocks
    }
    $commentFreeHtml = Get-BridgeHtmlWithoutComment -HtmlContent $HtmlContent
    $blocks = $commentFreeHtml -split $script:PanelPrimarySplitPattern
    $panelList = [System.Collections.Generic.List[string]]::new([Math]::Max(0, $blocks.Length - 1))
    for ($i = 1; $i -lt $blocks.Length; $i++) {
        $panelList.Add((Select-BridgePanelScopeHtml -BlockHtml $blocks[$i] -SkipCommentStrip))
    }
    $result = $panelList.ToArray()
    $script:LastParsedHtml = $HtmlContent
    $script:LastParsedPanelBlocks = $result
    return ,$result
}

<#
.SYNOPSIS
Selects the panel HTML block corresponding to a bridge location.

.DESCRIPTION
Prefers a panel whose heading element contains the location name and falls back to a headingless panel matching the location name.

.PARAMETER PanelBlocks
Scoped panel-primary HTML fragments from the bridge webpage.

.PARAMETER Location
The bridge location key ('poseidonia' or 'isthmia').
#>
function Select-BridgeLocationBlock {
    param (
        [string[]]$PanelBlocks = @(),
        [string]$Location
    )

    $locPattern = $script:LocationPatternMap[$Location]
    foreach ($candidate in $PanelBlocks) {
        if ($candidate -match $locPattern.Heading) {
            return $candidate
        }
    }
    foreach ($candidate in $PanelBlocks) {
        if ($candidate -notmatch $script:AnyHeadingTagPattern -and $candidate -match $locPattern.Name) {
            return $candidate
        }
    }
    return $null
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

    $panelBlocks = Get-BridgePanelBlockList -HtmlContent $HtmlContent
    $block = Select-BridgeLocationBlock -PanelBlocks $panelBlocks -Location $Location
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

    $imgMatches = $script:ImgTagRegex.Matches($block)
    $imageList = [System.Collections.ArrayList]::new()
    foreach ($imgMatch in $imgMatches) {
        $src = ''
        foreach ($attrMatch in $script:AttrRegex.Matches($imgMatch.Groups['attrs'].Value)) {
            if ([string]::Equals($attrMatch.Groups['name'].Value, 'src', [System.StringComparison]::OrdinalIgnoreCase)) {
                $src = $attrMatch.Groups['val'].Value
                break
            }
        }
        if ($src.Length -gt 0 -and $src -notmatch $script:PngExtPattern -and $src -match $script:BridgeSrcPattern) {
            $null = $imageList.Add([pscustomobject]@{ src = $src })
        }
    }
    return $imageList
}
