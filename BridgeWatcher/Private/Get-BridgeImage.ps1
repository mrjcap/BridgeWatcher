$script:HtmlRegexTimeout = [TimeSpan]::FromSeconds(2)
$script:HtmlCiOpts = [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
$script:HtmlCiSingleOpts = $script:HtmlCiOpts -bor [System.Text.RegularExpressions.RegexOptions]::Singleline
$script:HtmlStrippableMarkerRegex = [regex]::new('<!--|<(?:script|style|textarea|title|template|noscript|iframe|svg)', $script:HtmlCiOpts, $script:HtmlRegexTimeout)
$script:HtmlQuotedLtRegex = [regex]::new('<(?:[a-z/]|!(?!--))(?>[^''"<>]+|"[^"<]*"|''[^''<]*'')*(?:"[^"]*<[^"]*"|''[^'']*<[^'']*'')', $script:HtmlCiSingleOpts, $script:HtmlRegexTimeout)
$script:HtmlSimpleStripRegex = [regex]::new('<(?<raw>script|style|textarea|title|template|noscript|iframe|svg)(?=[\s/>])(?>"[^"]*"|''[^'']*''|[^''"<>])*(?:/>|>(?:(?!</\k<raw>\s*>).)*?(?:</\k<raw>\s*>|$))|<!--(?:.*?-->|.*$)', $script:HtmlCiSingleOpts, $script:HtmlRegexTimeout)
$script:HtmlFullStripRegex = [regex]::new('(?<strip><(?<raw>script|style|textarea|title|template|noscript|iframe|svg)(?=[\s/>])(?>"[^"]*"|''[^'']*''|[^''"<>])*(?:/>|>(?:(?!</\k<raw>\s*>).)*?(?:</\k<raw>\s*>|$))|<!--(?:.*?-->|.*$))|<(?:[a-z/]|!(?!--))(?>"[^"]*"|''[^'']*''|[^''"<>])*>', $script:HtmlCiSingleOpts, $script:HtmlRegexTimeout)
$script:HtmlStripEvaluator = [System.Text.RegularExpressions.MatchEvaluator]{
    param($match)
    if ($match.Groups['strip'].Success) {
        return ' '
    }
    return $match.Value
}
$script:PanelPrimarySplitRegex = [regex]::new('<div(?=\s)(?>"[^"]*"|''[^'']*''|[^''"<>])*?(?<=[\s"''])class\s*=\s*(?:"(?:[^"]*\s)?panel-primary(?:\s[^"]*)?"|''(?:[^'']*\s)?panel-primary(?:\s[^'']*)?''|panel-primary(?=[\s/>]))(?>"[^"]*"|''[^'']*''|[^''"<>])*>', $script:HtmlCiSingleOpts, $script:HtmlRegexTimeout)
$script:PanelPrimarySplitPattern = $script:PanelPrimarySplitRegex.ToString()
$script:TrailingDivRegex = [regex]::new('(?<=[\s"''])class\s*=\s*["''][^"'']*(?:\bpanel-(?!heading\b|body\b|title\b|collapse\b)[a-z0-9_-]+|\bfooter\b)[^"'']*["'']', $script:HtmlCiOpts, $script:HtmlRegexTimeout)
$script:PanelBodyRegex = [regex]::new('(?<=[\s"''])class\s*=\s*["''][^"'']*(?:^|\s)panel-body(?:\s|$)[^"'']*["'']', $script:HtmlCiOpts, $script:HtmlRegexTimeout)
$script:HeadingOnlyRegex = [regex]::new('^\s*<h([1-6])\b[^>]*>(?:(?!</?h[1-6]\b).)*?</h\1\s*>\s*$', $script:HtmlCiSingleOpts, $script:HtmlRegexTimeout)
$script:NextPanelBodyRegex = [regex]::new('^\s*<div(?=\s)(?>"[^"]*"|''[^'']*''|[^''"<>])*?(?<=[\s"''])class\s*=\s*(?:"[^"]*\bpanel-body\b[^"]*"|''[^'']*\bpanel-body\b[^'']*'')', $script:HtmlCiSingleOpts, $script:HtmlRegexTimeout)
$script:DivTagRegex = [regex]::new('(?<divtag><(?<close>/?)div(?=[\s/>])(?>"[^"]*"|''[^'']*''|[^''"<>])*>)|<[a-z/!][^\s/>]*(?>"[^"]*"|''[^'']*''|[^''"<>])*>', $script:HtmlCiSingleOpts, $script:HtmlRegexTimeout)
$script:FallbackLandmarkRegex = [regex]::new('<(?:footer|nav|aside|section)\b', $script:HtmlCiOpts, $script:HtmlRegexTimeout)
$script:AnyHeadingTagRegex = [regex]::new('<h[1-6]\b', $script:HtmlCiOpts, $script:HtmlRegexTimeout)
$script:HeadingExtractRegex = [regex]::new('<h([1-6])\b[^>]*>(?<inner>(?:(?!</?h[1-6]\b).)*?)</h\1\s*>', $script:HtmlCiSingleOpts, $script:HtmlRegexTimeout)
$script:HtmlTagRegex = [regex]::new('<[^>]*>', $script:HtmlCiSingleOpts, $script:HtmlRegexTimeout)
$script:ImgTagRegex = [regex]::new('<img(?=[\s/])(?<attrs>(?>"[^"]*"|''[^'']*''|[^''"<>])*)>', $script:HtmlCiSingleOpts, $script:HtmlRegexTimeout)
$script:AttrRegex = [regex]::new('(?:(?<=\s)|(?<=["''])|(?<=^)|(?<=/))(?<name>[^\s"''=<>`/]+)(?:\s*=\s*(?:"(?<val>[^"]*)"|''(?<val>[^'']*)''|(?<val>[^\s"''=<>`]+)))?', $script:HtmlCiSingleOpts, $script:HtmlRegexTimeout)
$script:PngExtRegex = [regex]::new('\.png([?#].*)?$', $script:HtmlCiOpts, $script:HtmlRegexTimeout)
$script:BridgeSrcRegex = [regex]::new('image-bridge|info\.php', $script:HtmlCiOpts, $script:HtmlRegexTimeout)
$script:LocationPlainMap = @{
    'poseidonia' = 'ποσειδωνια'
    'isthmia'    = 'ισθμια'
}
$script:LastParsedHtml = $null
$script:LastParsedPanelBlocks = $null

<#
.SYNOPSIS
Normalizes Greek text by decoding HTML entities, removing combining diacritics, and invariant lowercasing.

.DESCRIPTION
Converts HTML-encoded and NFD-accented Greek location labels into plain lowercase characters for deterministic matching across locales.

.PARAMETER Text
The raw HTML or heading text to normalize.
#>
function ConvertTo-BridgeNormalizedGreekText {
    param (
        [AllowEmptyString()][string]$Text
    )

    if ([string]::IsNullOrEmpty($Text)) {
        return ''
    }
    $decoded = [System.Net.WebUtility]::HtmlDecode($Text).Normalize([System.Text.NormalizationForm]::FormD)
    $sb = [System.Text.StringBuilder]::new($decoded.Length)
    foreach ($ch in $decoded.ToCharArray()) {
        if ([System.Globalization.CharUnicodeInfo]::GetUnicodeCategory($ch) -ne [System.Globalization.UnicodeCategory]::NonSpacingMark) {
            $null = $sb.Append($ch)
        }
    }
    return $sb.ToString().Normalize([System.Text.NormalizationForm]::FormC).ToLowerInvariant()
}

<#
.SYNOPSIS
Removes HTML comments and raw script, style, template, noscript, iframe, or svg blocks while preserving quoted attributes.

.DESCRIPTION
Scans HTML left-to-right with invariant regex timeouts so inert subtrees and real HTML comments are replaced with spaces while quoted attribute values in HTML tags remain intact.

.PARAMETER HtmlContent
The raw HTML string to sanitize for panel and image extraction.
#>
function Get-BridgeHtmlWithoutComment {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][AllowEmptyString()][string]$HtmlContent
    )

    if (-not $script:HtmlStrippableMarkerRegex.IsMatch($HtmlContent)) {
        return $HtmlContent
    }
    if (-not $script:HtmlQuotedLtRegex.IsMatch($HtmlContent)) {
        return $script:HtmlSimpleStripRegex.Replace($HtmlContent, ' ')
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
    $blocks = $script:PanelPrimarySplitRegex.Split($commentFreeHtml)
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
Prefers a panel whose decoded heading text contains the normalized location name and falls back to a headingless panel matching the normalized location name.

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

    $needle = $script:LocationPlainMap[$Location]
    foreach ($candidate in $PanelBlocks) {
        foreach ($hMatch in $script:HeadingExtractRegex.Matches($candidate)) {
            $headingText = $script:HtmlTagRegex.Replace($hMatch.Groups['inner'].Value, ' ')
            if ((ConvertTo-BridgeNormalizedGreekText -Text $headingText).Contains($needle)) {
                return $candidate
            }
        }
    }
    foreach ($candidate in $PanelBlocks) {
        if (-not $script:AnyHeadingTagRegex.IsMatch($candidate)) {
            $plainText = $script:HtmlTagRegex.Replace($candidate, ' ')
            if ((ConvertTo-BridgeNormalizedGreekText -Text $plainText).Contains($needle)) {
                return $candidate
            }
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
Η ανάλυση βασίζεται σε invariant compiled regexes με χρονικό όριο MatchTimeout.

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
                $src = [System.Net.WebUtility]::HtmlDecode($attrMatch.Groups['val'].Value)
                if ($src.EndsWith('/')) {
                    $src = $src.TrimEnd('/')
                }
                break
            }
        }
        if ($src.Length -gt 0 -and -not $script:PngExtRegex.IsMatch($src) -and $script:BridgeSrcRegex.IsMatch($src)) {
            $null = $imageList.Add([pscustomobject]@{ src = $src })
        }
    }
    return $imageList
}
