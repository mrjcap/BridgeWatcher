$script:HtmlRegexTimeout = [timespan]::FromSeconds(2)
$script:HtmlTagBodyAtom = '(?>(?:\s+|[^\s/>"''=<]+(?:\s*=\s*(?:"[^"]*"|''[^'']*''|[^\s"''<>`=][^\s<>`]*))?|"[^"]*"|''[^'']*''|[/=])+)?'
$script:HtmlStrippableMarkerPattern = '(?i)<!--|<(?:script|style|textarea|title|template|noscript)'
$script:HtmlFullStripRegex = [regex]::new(
    "(?is)(?<comment><!--(?:>|->|.*?--!?>|.*`$))|(?<rawblock><(?<raw>script|style|textarea|title|noscript)(?=[\s/>])$($script:HtmlTagBodyAtom)>(?:(?!</\k<raw>(?:[\s/][^>]*)?>).)*?(?:</\k<raw>(?:[\s/][^>]*)?>|`$))|<(?:[a-z/]|!(?!--))[^\s/>""'=<]*$($script:HtmlTagBodyAtom)>",
    [System.Text.RegularExpressions.RegexOptions]::Compiled,
    $script:HtmlRegexTimeout
)
$script:TemplateTagRegex = [regex]::new(
    "(?is)(?<tmpl><(?<close>/?)template(?=[\s/>])$($script:HtmlTagBodyAtom)>)|<(?:[a-z/]|!(?!--))[^\s/>""'=<]*$($script:HtmlTagBodyAtom)>",
    [System.Text.RegularExpressions.RegexOptions]::Compiled,
    $script:HtmlRegexTimeout
)
$script:HtmlStripEvaluator = [System.Text.RegularExpressions.MatchEvaluator]{
    param($match)
    if ($match.Groups['comment'].Success) {
        return ''
    }
    if ($match.Groups['rawblock'].Success) {
        return ' '
    }
    return $match.Value
}
$script:PanelPrimaryScanRegex = [regex]::new(
    "(?is)(?<divopen><div(?=[\s/>])(?<attrs>$($script:HtmlTagBodyAtom))>)|<(?:[a-z/]|!(?!--))[^\s/>""'=<]*$($script:HtmlTagBodyAtom)>",
    [System.Text.RegularExpressions.RegexOptions]::Compiled,
    $script:HtmlRegexTimeout
)
$script:TrailingClassTokenPattern = '(?i)^(?:panel-(?:default|info|success|warning|danger|footer|primary)|footer)$'
$script:PanelBodyClassTokenPattern = '(?i)^panel-body$'
$script:PanelPrimaryClassTokenPattern = '(?i)^panel-primary$'
$script:ClassSplitChars = [char[]]@(' ', "`t", "`r", "`n", "`f")
$script:HeadingOnlyRegex = [regex]::new(
    "(?is)^\s*<h([1-6])(?=[\s/>])$($script:HtmlTagBodyAtom)>(?:(?!</?h[1-6]\b).)*?</h\1\s*>\s*`$",
    [System.Text.RegularExpressions.RegexOptions]::Compiled,
    $script:HtmlRegexTimeout
)
$script:NextDivStartRegex = [regex]::new(
    "(?is)^\s*<div(?=[\s/>])(?<attrs>$($script:HtmlTagBodyAtom))>",
    [System.Text.RegularExpressions.RegexOptions]::Compiled,
    $script:HtmlRegexTimeout
)
$script:DivTagRegex = [regex]::new(
    "(?is)(?<divtag><(?<close>/?)div(?=[\s/>])(?<attrs>$($script:HtmlTagBodyAtom))>)|<(?:[a-z/]|!(?!--))[^\s/>""'=<]*$($script:HtmlTagBodyAtom)>",
    [System.Text.RegularExpressions.RegexOptions]::Compiled,
    $script:HtmlRegexTimeout
)
$script:FallbackLandmarkRegex = [regex]::new(
    "(?is)(?<landmark><(?:footer|nav|aside|section)(?=[\s/>])$($script:HtmlTagBodyAtom)>)|<(?:[a-z/]|!(?!--))[^\s/>""'=<]*$($script:HtmlTagBodyAtom)>",
    [System.Text.RegularExpressions.RegexOptions]::Compiled,
    $script:HtmlRegexTimeout
)
$script:ImgTagRegex = [regex]::new(
    "(?is)(?<imgtag><img(?=[\s/>])(?<attrs>$($script:HtmlTagBodyAtom))>)|<(?:[a-z/]|!(?!--))[^\s/>""'=<]*$($script:HtmlTagBodyAtom)>",
    [System.Text.RegularExpressions.RegexOptions]::Compiled,
    $script:HtmlRegexTimeout
)
$script:AttrRegex = [regex]::new(
    '(?is)(?:^|(?<=[\s"''/]))(?<name>[^\s"''=<>`/]+)(?:\s*=\s*(?:"(?<val>[^"]*)"|''(?<val>[^'']*)''|(?<val>[^\s"''<>`=](?:[^\s<>`/]|/(?!\s*$))*)))?',
    [System.Text.RegularExpressions.RegexOptions]::Compiled,
    $script:HtmlRegexTimeout
)
$script:PngExtPattern = '(?i)\.png$'
$script:BridgeSrcPattern = '(?i)image-bridge|info\.php'
$script:BridgeStatusImagePattern = '(?i)(?:^|/)image-bridge-(?:close-for-maintenance|open-with-schedule-(?:posidonia|isthmia)|always-close|open-no-schedule)\.php$'
$script:HeadingTagScanRegex = [regex]::new(
    "(?is)(?<htag><(?<close>/?)h(?<lvl>[1-6])(?=[\s/>])$($script:HtmlTagBodyAtom)>)|<(?:[a-z/]|!(?!--))[^\s/>""'=<]*$($script:HtmlTagBodyAtom)>",
    [System.Text.RegularExpressions.RegexOptions]::Compiled,
    $script:HtmlRegexTimeout
)
$script:HtmlTagStripRegex = [regex]::new(
    "<(?:[a-z/]|!(?!--))[^\s/>""'=<]*$($script:HtmlTagBodyAtom)>",
    [System.Text.RegularExpressions.RegexOptions]::Compiled,
    $script:HtmlRegexTimeout
)
$script:UriPathSplitChars = [char[]]@('?', '#')
$script:LocationPatternMap = @{
    'poseidonia' = @{
        Heading = '(?is)<h([1-6])\b[^>]*>(?:(?!</?h[1-6]\b).)*?Ποσειδων[ιίΙΊ]α(?:(?!</?h[1-6]\b).)*?</h\1\s*>'
        Name    = '(?i)Ποσειδων[ιίΙΊ]α'
    }
    'isthmia'    = @{
        Heading = '(?is)<h([1-6])\b[^>]*>(?:(?!</?h[1-6]\b).)*?[ΙΊιί]σθμ[ιίΙΊ]α(?:(?!</?h[1-6]\b).)*?</h\1\s*>'
        Name    = '(?i)[ΙΊιί]σθμ[ιίΙΊ]α'
    }
}
$script:LastParsedHtml = $null
$script:LastParsedPanelBlocks = $null

<#
.SYNOPSIS
Removes balanced nested HTML5 template blocks from HTML markup.

.DESCRIPTION
Tracks nesting depth across opening and closing template tags while ignoring template-like strings inside quoted attributes of other elements so nested template decoys never leak into live panel extraction.

.PARAMETER HtmlContent
The HTML string after comment and raw-text stripping.
#>
function Get-BridgeHtmlWithoutTemplate {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][AllowEmptyString()][string]$HtmlContent
    )

    if ($HtmlContent -notmatch '(?i)<template(?=[\s/>])') {
        return $HtmlContent
    }
    $sb = [System.Text.StringBuilder]::new($HtmlContent.Length)
    $depth = 0
    $cursor = 0
    foreach ($m in $script:TemplateTagRegex.Matches($HtmlContent)) {
        if (-not $m.Groups['tmpl'].Success) {
            continue
        }
        $isClose = $m.Groups['close'].Value -eq '/'
        if (-not $isClose) {
            if ($depth -eq 0) {
                $null = $sb.Append($HtmlContent, $cursor, $m.Index - $cursor)
                $null = $sb.Append(' ')
            }
            $depth++
        } elseif ($depth -gt 0) {
            $depth--
            if ($depth -eq 0) {
                $cursor = $m.Index + $m.Length
            }
        }
    }
    if ($depth -eq 0) {
        $null = $sb.Append($HtmlContent, $cursor, $HtmlContent.Length - $cursor)
    }
    return $sb.ToString()
}

<#
.SYNOPSIS
Removes HTML comments and raw script or style blocks while preserving comment-like text inside quoted tag attributes.

.DESCRIPTION
Scans HTML left-to-right so script, style, textarea, title, noscript, and nested template blocks and real HTML comments are replaced with spaces while quoted attribute values in HTML tags remain intact.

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
    $stripped = $script:HtmlFullStripRegex.Replace($HtmlContent, $script:HtmlStripEvaluator)
    return (Get-BridgeHtmlWithoutTemplate -HtmlContent $stripped)
}

<#
.SYNOPSIS
Tests whether an HTML element attribute string contains a class token matching ClassTokenPattern.

.DESCRIPTION
Parses attributes with AttrRegex, decodes the actual class attribute value, and tests each whitespace-separated class token against ClassTokenPattern so quoted non-class attributes cannot spoof element classes.

.PARAMETER Attributes
The raw attribute substring captured from an HTML opening tag.

.PARAMETER ClassTokenPattern
The regex pattern to match against individual CSS class tokens.
#>
function Test-BridgeElementHasClass {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter()][AllowEmptyString()][string]$Attributes = '',
        [Parameter(Mandatory)][string]$ClassTokenPattern
    )

    foreach ($attrMatch in $script:AttrRegex.Matches($Attributes)) {
        if ([string]::Equals($attrMatch.Groups['name'].Value, 'class', [System.StringComparison]::OrdinalIgnoreCase)) {
            $decoded = [System.Net.WebUtility]::HtmlDecode($attrMatch.Groups['val'].Value)
            foreach ($token in $decoded.Split($script:ClassSplitChars, [System.StringSplitOptions]::RemoveEmptyEntries)) {
                if ($token -match $ClassTokenPattern) {
                    return $true
                }
            }
        }
    }
    return $false
}

<#
.SYNOPSIS
Tests whether a panel HTML fragment contains at least one real heading opening tag outside quoted attributes.

.DESCRIPTION
Scans Candidate left-to-right with HeadingTagScanRegex while skipping non-heading tags and their quoted attributes.

.PARAMETER Candidate
The scoped panel-primary HTML fragment to inspect.
#>
function Test-BridgePanelHasHeading {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][AllowEmptyString()][string]$Candidate
    )

    foreach ($m in $script:HeadingTagScanRegex.Matches($Candidate)) {
        if ($m.Groups['htag'].Success -and $m.Groups['close'].Value -ne '/') {
            return $true
        }
    }
    return $false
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
    if (-not $script:HeadingOnlyRegex.IsMatch($ScanHtml.Substring(0, $Tag.Index))) {
        return $false
    }
    $nextDiv = $script:NextDivStartRegex.Match($ScanHtml.Substring($Tag.Index + $Tag.Length))
    return ($nextDiv.Success -and (Test-BridgeElementHasClass -Attributes $nextDiv.Groups['attrs'].Value -ClassTokenPattern $script:PanelBodyClassTokenPattern))
}

<#
.SYNOPSIS
Finds the index of the first real HTML landmark tag (footer, nav, aside, or section) outside quoted attributes.

.DESCRIPTION
Scans ScanHtml using FallbackLandmarkRegex so landmark markup inside quoted attributes is ignored, returning the character index or -1 when absent.

.PARAMETER ScanHtml
The comment-stripped unclosed panel fragment to scan.
#>
function Find-BridgeFallbackLandmarkIndex {
    [CmdletBinding()]
    [OutputType([int])]
    param (
        [Parameter(Mandatory)][AllowEmptyString()][string]$ScanHtml
    )

    foreach ($lm in $script:FallbackLandmarkRegex.Matches($ScanHtml)) {
        if ($lm.Groups['landmark'].Success) {
            return $lm.Index
        }
    }
    return -1
}

<#
.SYNOPSIS
Trims a panel-primary HTML fragment at the end of the bridge panel.

.DESCRIPTION
Removes trailing non-bridge sections, landmarks, and markup following the balanced closing div of the bridge panel while allowing nested Bootstrap sub-panels inside panel-body and tolerating malformed panel-heading closes before panel-body.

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
        $attrs = $tag.Groups['attrs'].Value
        if ($isOpen -and $depth -eq 1 -and (Test-BridgeElementHasClass -Attributes $attrs -ClassTokenPattern $script:TrailingClassTokenPattern)) {
            return $scanHtml.Substring(0, $tag.Index)
        } elseif ($isOpen) {
            $seenPanelBody = $seenPanelBody -or (Test-BridgeElementHasClass -Attributes $attrs -ClassTokenPattern $script:PanelBodyClassTokenPattern)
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
    $landmarkIndex = Find-BridgeFallbackLandmarkIndex -ScanHtml $scanHtml
    if ($landmarkIndex -ge 0) {
        return $scanHtml.Substring(0, $landmarkIndex)
    }
    return $scanHtml
}

<#
.SYNOPSIS
Extracts and caches scoped panel-primary HTML blocks for an HTML document.

.DESCRIPTION
Uses a tag-aware left-to-right scan so panel-primary markup inside quoted attributes is ignored, and reuses the most recently parsed panel block list when called repeatedly with the identical HTML string across bridge locations within the same poll.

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
    $panelStarts = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($m in $script:PanelPrimaryScanRegex.Matches($commentFreeHtml)) {
        if ($m.Groups['divopen'].Success -and (Test-BridgeElementHasClass -Attributes $m.Groups['attrs'].Value -ClassTokenPattern $script:PanelPrimaryClassTokenPattern)) {
            $panelStarts.Add(@{ Start = $m.Index; ContentStart = $m.Index + $m.Length })
        }
    }
    $panelList = [System.Collections.Generic.List[string]]::new($panelStarts.Count)
    for ($i = 0; $i -lt $panelStarts.Count; $i++) {
        $sliceStart = $panelStarts[$i].ContentStart
        $sliceEnd = if (($i + 1) -lt $panelStarts.Count) { $panelStarts[$i + 1].Start } else { $commentFreeHtml.Length }
        $slice = $commentFreeHtml.Substring($sliceStart, $sliceEnd - $sliceStart)
        $panelList.Add((Select-BridgePanelScopeHtml -BlockHtml $slice -SkipCommentStrip))
    }
    $result = $panelList.ToArray()
    $script:LastParsedHtml = $HtmlContent
    $script:LastParsedPanelBlocks = $result
    return ,$result
}

<#
.SYNOPSIS
Checks whether any heading element inside a panel contains the bridge location name in its visible text.

.DESCRIPTION
Scans Candidate left-to-right for real h1-h6 elements outside quoted attributes, strips inner HTML tags, decodes HTML character entities, and tests the visible heading text against LocationNamePattern.

.PARAMETER Candidate
The scoped panel-primary HTML fragment to inspect.

.PARAMETER LocationNamePattern
The regex pattern matching the target bridge location name.
#>
function Test-BridgePanelHeadingMatch {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][AllowEmptyString()][string]$Candidate,
        [Parameter(Mandatory)][string]$LocationNamePattern
    )

    $openLevel = ''
    $openContentStart = 0
    foreach ($m in $script:HeadingTagScanRegex.Matches($Candidate)) {
        if (-not $m.Groups['htag'].Success) {
            continue
        }
        $isClose = $m.Groups['close'].Value -eq '/'
        $lvl = $m.Groups['lvl'].Value
        if (-not $isClose -and $openLevel -eq '') {
            $openLevel = $lvl
            $openContentStart = $m.Index + $m.Length
        } elseif ($isClose -and $openLevel -eq $lvl) {
            $inner = $Candidate.Substring($openContentStart, $m.Index - $openContentStart)
            $openLevel = ''
            $visibleText = [System.Net.WebUtility]::HtmlDecode($script:HtmlTagStripRegex.Replace($inner, ''))
            if ($visibleText -match $LocationNamePattern) {
                return $true
            }
        }
    }
    return $false
}

<#
.SYNOPSIS
Extracts qualifying non-PNG bridge image records from a scoped HTML panel block.

.DESCRIPTION
Scans real img elements outside quoted attributes, HtmlDecodes and trims src values, rejects .png paths before query or fragment delimiters, and retains only bridge status or info.php image sources.

.PARAMETER BlockHtml
The scoped panel HTML fragment to scan for bridge images.
#>
function Get-BridgeQualifiedImageList {
    [CmdletBinding()]
    [OutputType([object[]])]
    param (
        [Parameter(Mandatory)][AllowEmptyString()][string]$BlockHtml
    )

    $imgMatches = $script:ImgTagRegex.Matches($BlockHtml)
    $imageList = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($imgMatch in $imgMatches) {
        if (-not $imgMatch.Groups['imgtag'].Success) {
            continue
        }
        $src = ''
        foreach ($attrMatch in $script:AttrRegex.Matches($imgMatch.Groups['attrs'].Value)) {
            if ([string]::Equals($attrMatch.Groups['name'].Value, 'src', [System.StringComparison]::OrdinalIgnoreCase)) {
                $src = [System.Net.WebUtility]::HtmlDecode($attrMatch.Groups['val'].Value).Trim()
                break
            }
        }
        $srcPath = if ($src.Length -gt 0) { $src.Split($script:UriPathSplitChars, 2)[0] } else { '' }
        if ($src.Length -gt 0 -and $srcPath -notmatch $script:PngExtPattern -and $srcPath -match $script:BridgeSrcPattern) {
            $imageList.Add([pscustomobject]@{ src = $src })
        }
    }
    return ,$imageList.ToArray()
}

<#
.SYNOPSIS
Checks whether a scoped panel HTML fragment contains at least one canonical bridge status image tag.

.DESCRIPTION
Inspects qualifying img elements returned by Get-BridgeQualifiedImageList and requires an actual bridge status image filename pattern before query or fragment delimiters so notice panels containing info.php icons or banners never shadow real bridge status panels.

.PARAMETER Candidate
The scoped panel-primary HTML fragment to inspect.
#>
function Test-BridgePanelHasImage {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][AllowEmptyString()][string]$Candidate
    )

    $qualified = Get-BridgeQualifiedImageList -BlockHtml $Candidate
    foreach ($item in $qualified) {
        $pathOnly = $item.src.Split($script:UriPathSplitChars, 2)[0]
        if ($pathOnly -match $script:BridgeStatusImagePattern) {
            return $true
        }
    }
    return $false
}

<#
.SYNOPSIS
Selects the preferred panel from candidate blocks matching a bridge location predicate.

.DESCRIPTION
Returns the first matching panel that also contains a canonical bridge status image, or falls back to the first matching panel when none contain bridge status images.

.PARAMETER PanelBlocks
Scoped panel-primary HTML fragments from the bridge webpage.

.PARAMETER LocationNamePattern
The regex pattern matching the target bridge location name.

.PARAMETER RequireHeading
When set, matches visible heading text; otherwise matches headingless panels by visible text.
#>
function Select-BridgeMatchingPanel {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter()][AllowEmptyCollection()][string[]]$PanelBlocks = @(),
        [Parameter(Mandatory)][string]$LocationNamePattern,
        [Parameter()][switch]$RequireHeading
    )

    $fallbackMatch = $null
    foreach ($candidate in $PanelBlocks) {
        $isMatch = if ($RequireHeading) {
            Test-BridgePanelHeadingMatch -Candidate $candidate -LocationNamePattern $LocationNamePattern
        } else {
            (-not (Test-BridgePanelHasHeading -Candidate $candidate)) -and
            ([System.Net.WebUtility]::HtmlDecode($script:HtmlTagStripRegex.Replace($candidate, '')) -match $LocationNamePattern)
        }
        if (-not $isMatch) {
            continue
        }
        if (Test-BridgePanelHasImage -Candidate $candidate) {
            return $candidate
        }
        if ($null -eq $fallbackMatch) {
            $fallbackMatch = $candidate
        }
    }
    return $fallbackMatch
}

<#
.SYNOPSIS
Selects the panel HTML block corresponding to a bridge location.

.DESCRIPTION
Prefers a panel whose visible heading text contains the location name (favoring image-bearing panels over text-only notices) and falls back to a headingless panel matching the location name.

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
    $headingMatch = Select-BridgeMatchingPanel -PanelBlocks $PanelBlocks -LocationNamePattern $locPattern.Name -RequireHeading
    if ($null -ne $headingMatch) {
        return $headingMatch
    }
    return (Select-BridgeMatchingPanel -PanelBlocks $PanelBlocks -LocationNamePattern $locPattern.Name)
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
[PSCustomObject[]] - Λίστα από αντικείμενα εικόνων με την ιδιότητα 'src'.

.NOTES
Η ανάλυση βασίζεται σε κανονικές εκφράσεις (regex) για την εύρεση εικόνων.

.PARAMETER Configuration
Η διαμόρφωση της BridgeWatcher που χρησιμοποιεί η συνάρτηση.
#>
function Get-BridgeImage {
    [CmdletBinding()]
    [OutputType([PSCustomObject[]])]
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

    return (Get-BridgeQualifiedImageList -BlockHtml $block)
}
