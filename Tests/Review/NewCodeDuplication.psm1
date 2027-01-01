<#
.SYNOPSIS
Maps a repository-relative path to the code language family used for duplication analysis.
.DESCRIPTION
Recognizes PowerShell (.ps1, .psm1), Shell (.sh and repo git hooks), and JavaScript (.js, .mjs) files while returning $null for unsupported types.
.PARAMETER RelativePath
Repository-relative file path.
#>
function Get-CodeLanguageFamily {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$RelativePath
    )

    $normalized = ($RelativePath.Trim() -replace '\\', '/') -replace '^\./', ''
    if ($normalized -match '(?i)\.(ps1|psm1)$') { return 'PowerShell' }
    if ($normalized -match '(?i)\.sh$' -or $normalized -in @('.githooks/pre-commit', '.githooks/pre-push')) {
        return 'Shell'
    }
    if ($normalized -match '(?i)\.(js|mjs)$') { return 'JavaScript' }
    return $null
}

<#
.SYNOPSIS
Tests whether a trimmed line is part of a block or single-line comment for one syntax family.
.DESCRIPTION
Updates State.InBlock when encountering block opener or closer tokens and returns true when the line should be excluded from duplication windows.
.PARAMETER TrimmedLine
Trimmed source line text.
.PARAMETER OpenPattern
Regex matching a block-comment opening delimiter at line start.
.PARAMETER ClosePattern
Regex matching a block-comment closing delimiter.
.PARAMETER LinePrefix
Single-line comment prefix.
.PARAMETER State
Mutable hashtable holding the boolean InBlock flag.
#>
function Test-BlockOrLineComment {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$TrimmedLine,

        [Parameter(Mandatory)]
        [string]$OpenPattern,

        [Parameter(Mandatory)]
        [string]$ClosePattern,

        [Parameter(Mandatory)]
        [string]$LinePrefix,

        [Parameter(Mandatory)]
        [hashtable]$State
    )

    if ($State.InBlock) {
        if ($TrimmedLine -match $ClosePattern) { $State.InBlock = $false }
        return $true
    }
    if ($TrimmedLine -match $OpenPattern) {
        if ($TrimmedLine -notmatch $ClosePattern) { $State.InBlock = $true }
        return $true
    }
    return $TrimmedLine.StartsWith($LinePrefix)
}

<#
.SYNOPSIS
Updates block-comment state for one trimmed source line and reports whether the line should be skipped.
.DESCRIPTION
Dispatches PowerShell, JavaScript, and Shell comment syntax checks to Test-BlockOrLineComment or prefix matching.
.PARAMETER TrimmedLine
Trimmed source line text.
.PARAMETER Language
Language family name ('PowerShell', 'Shell', or 'JavaScript').
.PARAMETER State
Mutable hashtable holding the boolean InBlock flag.
#>
function Test-IsSkippedCommentLine {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$TrimmedLine,

        [Parameter(Mandatory)]
        [ValidateSet('PowerShell', 'Shell', 'JavaScript')]
        [string]$Language,

        [Parameter(Mandatory)]
        [hashtable]$State
    )

    if ($Language -eq 'PowerShell') {
        return (Test-BlockOrLineComment -TrimmedLine $TrimmedLine -OpenPattern '^<#' -ClosePattern '#>' -LinePrefix '#' -State $State)
    }
    if ($Language -eq 'JavaScript') {
        return (Test-BlockOrLineComment -TrimmedLine $TrimmedLine -OpenPattern '^/\*' -ClosePattern '\*/' -LinePrefix '//' -State $State)
    }
    return $TrimmedLine.StartsWith('#')
}

<#
.SYNOPSIS
Extracts normalized non-blank, non-comment code lines with their original 1-based line numbers.
.DESCRIPTION
Skips blank lines, full-line comments, and comment-based help blocks, trimming and collapsing internal whitespace runs for stable duplicate-window matching.
.PARAMETER Content
Raw source text.
.PARAMETER Language
Language family name ('PowerShell', 'Shell', or 'JavaScript').
#>
function Get-NormalizedCodeLine {
    [CmdletBinding()]
    [OutputType([PSCustomObject[]])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Content,

        [Parameter(Mandatory)]
        [ValidateSet('PowerShell', 'Shell', 'JavaScript')]
        [string]$Language
    )

    $results = [System.Collections.Generic.List[PSCustomObject]]::new()
    if ([string]::IsNullOrEmpty($Content)) { return $results.ToArray() }

    $lines = $Content -split '\r?\n'
    $state = @{ InBlock = $false }
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $trimmed = $lines[$i].Trim()
        if ([string]::IsNullOrEmpty($trimmed)) { continue }
        if (Test-IsSkippedCommentLine -TrimmedLine $trimmed -Language $Language -State $state) { continue }
        $normalized = $trimmed -replace '\s+', ' '
        $results.Add([PSCustomObject]@{
            LineNumber = ($i + 1)
            Text       = $normalized
        })
    }
    return $results.ToArray()
}

<#
.SYNOPSIS
Adds the 1-based added line range from a unified diff hunk header into TargetSet.
.DESCRIPTION
Parses the +start,count segment of a hunk header, defaulting count to 1 when omitted and adding nothing when count is zero.
.PARAMETER Line
Unified diff hunk header line.
.PARAMETER TargetSet
Mutable set receiving added 1-based line numbers.
#>
function Add-UnifiedDiffHunkLine {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Line,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.HashSet[int]]$TargetSet
    )

    if ($Line -notmatch '^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@') { return }
    $start = [int]$Matches[1]
    $count = if ([string]::IsNullOrEmpty($Matches[2])) { 1 } else { [int]$Matches[2] }
    for ($offset = 0; $offset -lt $count; $offset++) {
        $null = $TargetSet.Add($start + $offset)
    }
}

<#
.SYNOPSIS
Parses added 1-based line numbers per repository-relative path from a unified-0 git diff.
.DESCRIPTION
Tracks +++ b/<path> headers, ignores deleted files (+++ /dev/null), and expands hunk headers into per-file HashSet[int] collections.
.PARAMETER DiffText
Raw unified-0 git diff text.
#>
function Get-AddedLinesByPathFromUnifiedDiff {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$DiffText
    )

    $added = [hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ([string]::IsNullOrEmpty($DiffText)) { return $added }

    $currentPath = $null
    foreach ($line in ($DiffText -split '\r?\n')) {
        if ($line -match '^\+\+\+ /dev/null$') {
            $currentPath = $null
        } elseif ($line -match '^\+\+\+ b/(.+)$') {
            $currentPath = ($Matches[1].Trim() -replace '\\', '/') -replace '^\./', ''
            if (-not $added.ContainsKey($currentPath)) {
                $added[$currentPath] = [System.Collections.Generic.HashSet[int]]::new()
            }
        } elseif ($null -ne $currentPath) {
            Add-UnifiedDiffHunkLine -Line $line -TargetSet $added[$currentPath]
        }
    }
    return $added
}

<#
.SYNOPSIS
Indexes sliding normalized code windows for one source file into the shared duplicate lookup table.
.DESCRIPTION
Ignores windows shorter than MinWindowLines or containing fewer than MinWindowChars non-whitespace characters.
.PARAMETER Index
Dictionary mapping normalized window text to lists of occurrence records.
.PARAMETER Path
Repository-relative file path.
.PARAMETER Lines
Normalized code lines produced by Get-NormalizedCodeLine.
.PARAMETER MinWindowLines
Minimum consecutive normalized lines required for a duplicate window.
.PARAMETER MinWindowChars
Minimum non-whitespace characters required for a duplicate window.
#>
function Add-WindowOccurrence {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)]
        [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]$Index,

        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [PSCustomObject[]]$Lines,

        [Parameter(Mandatory)]
        [int]$MinWindowLines,

        [Parameter(Mandatory)]
        [int]$MinWindowChars
    )

    if ($Lines.Count -lt $MinWindowLines) { return }
    $lastStart = $Lines.Count - $MinWindowLines
    for ($i = 0; $i -le $lastStart; $i++) {
        $slice = $Lines[$i..($i + $MinWindowLines - 1)]
        $windowText = ($slice.Text -join "`n")
        if (($windowText -replace '\s+', '').Length -lt $MinWindowChars) { continue }

        $bucket = $null
        if (-not $Index.TryGetValue($windowText, [ref]$bucket)) {
            $bucket = [System.Collections.Generic.List[object]]::new()
            $Index[$windowText] = $bucket
        }
        $bucket.Add([PSCustomObject]@{
            Path        = $Path
            StartIdx    = $i
            EndIdx      = ($i + $MinWindowLines - 1)
            StartLine   = [int]$slice[0].LineNumber
            EndLine     = [int]$slice[$slice.Count - 1].LineNumber
            LineNumbers = [int[]]@($slice.LineNumber)
        })
    }
}

<#
.SYNOPSIS
Checks whether an indexed window consists entirely of newly added lines and matches an external or non-overlapping occurrence.
.DESCRIPTION
Returns the first matching occurrence when every line in Occurrence is present in AddedLines and Bucket holds another occurrence in a different file or non-overlapping range.
.PARAMETER Occurrence
Candidate window occurrence record.
.PARAMETER Bucket
All occurrences sharing the same normalized window text.
.PARAMETER AddedLines
Set of 1-based added line numbers for Occurrence.Path.
#>
function Find-ExternalWindowMatch {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject]$Occurrence,

        [Parameter(Mandatory)]
        [System.Collections.Generic.List[object]]$Bucket,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.HashSet[int]]$AddedLines
    )

    foreach ($lineNumber in $Occurrence.LineNumbers) {
        if (-not $AddedLines.Contains($lineNumber)) { return $null }
    }
    foreach ($other in $Bucket) {
        if ($other.Path -ne $Occurrence.Path) { return $other }
        if ($other.EndIdx -lt $Occurrence.StartIdx -or $other.StartIdx -gt $Occurrence.EndIdx) { return $other }
    }
    return $null
}

<#
.SYNOPSIS
Records a duplicated new-code window into per-file line sets and coalesced findings.
.DESCRIPTION
Merges overlapping or contiguous sliding-window findings for the same (Path, MatchPath) pair so each duplicated block is reported once.
.PARAMETER Occurrence
Duplicated new-code window occurrence.
.PARAMETER Match
Matching external or non-overlapping window occurrence.
.PARAMETER DuplicatedByFile
Hashtable mapping file paths to HashSet[int] of duplicated new line numbers.
.PARAMETER Findings
Mutable list collecting coalesced duplicate block findings.
#>
function Add-DuplicatedLineRecord {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject]$Occurrence,

        [Parameter(Mandatory)]
        [PSCustomObject]$Match,

        [Parameter(Mandatory)]
        [hashtable]$DuplicatedByFile,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[PSCustomObject]]$Findings
    )

    if (-not $DuplicatedByFile.ContainsKey($Occurrence.Path)) {
        $DuplicatedByFile[$Occurrence.Path] = [System.Collections.Generic.HashSet[int]]::new()
    }
    foreach ($ln in $Occurrence.LineNumbers) {
        $null = $DuplicatedByFile[$Occurrence.Path].Add($ln)
    }

    if ($Findings.Count -gt 0) {
        $last = $Findings[$Findings.Count - 1]
        $samePair = ($last.Path -eq $Occurrence.Path -and $last.MatchPath -eq $Match.Path)
        $overlaps = ($Occurrence.StartLine -le ($last.EndLine + 1)) -and ($Occurrence.EndLine -ge $last.StartLine)
        if ($samePair -and $overlaps) {
            $last.EndLine = [Math]::Max($last.EndLine, $Occurrence.EndLine)
            $last.MatchEndLine = [Math]::Max($last.MatchEndLine, $Match.EndLine)
            return
        }
    }

    $Findings.Add([PSCustomObject]@{
        Path           = $Occurrence.Path
        StartLine      = $Occurrence.StartLine
        EndLine        = $Occurrence.EndLine
        MatchPath      = $Match.Path
        MatchStartLine = $Match.StartLine
        MatchEndLine   = $Match.EndLine
    })
}

<#
.SYNOPSIS
Groups corpus file descriptors by their language family.
.DESCRIPTION
Builds a hashtable mapping each language name to its list of corpus entries.
.PARAMETER CorpusFiles
Array of objects with Path, Language, and Content properties.
#>
function Group-CorpusFileByLanguage {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$CorpusFiles
    )

    $byLanguage = @{}
    foreach ($file in $CorpusFiles) {
        if (-not $byLanguage.ContainsKey($file.Language)) {
            $byLanguage[$file.Language] = [System.Collections.Generic.List[object]]::new()
        }
        $byLanguage[$file.Language].Add($file)
    }
    return $byLanguage
}

<#
.SYNOPSIS
Checks whether any file in a language group has newly added lines in AddedLinesByPath.
.DESCRIPTION
Allows Get-NewCodeDuplicationReport to skip indexing languages untouched by the staged diff.
.PARAMETER LanguageFiles
Corpus entries belonging to one language family.
.PARAMETER AddedLinesByPath
Map of repository-relative paths to sets of added line numbers.
#>
function Test-LanguageHasAddedFile {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]]$LanguageFiles,

        [Parameter(Mandatory)]
        [hashtable]$AddedLinesByPath
    )

    foreach ($entry in $LanguageFiles) {
        if ($AddedLinesByPath.ContainsKey($entry.Path) -and $AddedLinesByPath[$entry.Path].Count -gt 0) {
            return $true
        }
    }
    return $false
}

<#
.SYNOPSIS
Counts newly added normalized code lines in one file.
.DESCRIPTION
Returns how many normalized lines have line numbers present in AddedLines.
.PARAMETER NormalizedLines
Normalized lines produced by Get-NormalizedCodeLine.
.PARAMETER AddedLines
Set of 1-based added line numbers for the file, or $null when untouched.
#>
function Measure-AddedNormalizedLine {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [PSCustomObject[]]$NormalizedLines,

        [Parameter()]
        [AllowNull()]
        [AllowEmptyCollection()]
        [System.Collections.Generic.HashSet[int]]$AddedLines
    )

    if ($null -eq $AddedLines) { return 0 }
    $count = 0
    foreach ($nl in $NormalizedLines) {
        if ($AddedLines.Contains($nl.LineNumber)) { $count++ }
    }
    return $count
}

<#
.SYNOPSIS
Records duplicated new-code windows found inside one shared-window bucket.
.DESCRIPTION
Skips singleton buckets and inspects each occurrence belonging to a file with added lines.
.PARAMETER Bucket
List of window occurrences sharing identical normalized text.
.PARAMETER AddedLinesByPath
Map of repository-relative paths to sets of added line numbers.
.PARAMETER DuplicatedByFile
Mutable map recording duplicated new line numbers per file.
.PARAMETER Findings
Mutable list collecting coalesced duplicate findings.
#>
function Add-BucketDuplicate {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]]$Bucket,

        [Parameter(Mandatory)]
        [hashtable]$AddedLinesByPath,

        [Parameter(Mandatory)]
        [hashtable]$DuplicatedByFile,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[PSCustomObject]]$Findings
    )

    if ($Bucket.Count -lt 2) { return }
    foreach ($occ in $Bucket) {
        if (-not $AddedLinesByPath.ContainsKey($occ.Path)) { continue }
        $match = Find-ExternalWindowMatch -Occurrence $occ -Bucket $Bucket -AddedLines $AddedLinesByPath[$occ.Path]
        if ($null -ne $match) {
            Add-DuplicatedLineRecord -Occurrence $occ -Match $match -DuplicatedByFile $DuplicatedByFile -Findings $Findings
        }
    }
}

<#
.SYNOPSIS
Evaluates duplicated line percentage on newly added code across a language-grouped corpus.
.DESCRIPTION
Compares newly added normalized code windows (default 10 lines, 150 non-whitespace chars) against the full corpus of matching languages and fails when duplicated new lines exceed MaxDuplicationPercent.
.PARAMETER CorpusFiles
Array of objects with Path, Language, and Content properties representing the full scanned corpus.
.PARAMETER AddedLinesByPath
Hashtable mapping repository-relative paths to HashSet[int] of 1-based added line numbers.
.PARAMETER MinWindowLines
Minimum consecutive normalized lines required to count as a duplicate block.
.PARAMETER MinWindowChars
Minimum non-whitespace characters required to count as a duplicate block.
.PARAMETER MaxDuplicationPercent
Maximum permitted percentage of duplicated newly added normalized code lines.
#>
function Get-NewCodeDuplicationReport {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$CorpusFiles,

        [Parameter(Mandatory)]
        [hashtable]$AddedLinesByPath,

        [Parameter()]
        [int]$MinWindowLines = 10,

        [Parameter()]
        [int]$MinWindowChars = 150,

        [Parameter()]
        [double]$MaxDuplicationPercent = 3.0
    )

    $totalNewLines = 0
    $duplicatedByFile = [hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)
    $findings = [System.Collections.Generic.List[PSCustomObject]]::new()
    $byLanguage = Group-CorpusFileByLanguage -CorpusFiles $CorpusFiles

    foreach ($language in $byLanguage.Keys) {
        $langFiles = $byLanguage[$language]
        if (-not (Test-LanguageHasAddedFile -LanguageFiles $langFiles -AddedLinesByPath $AddedLinesByPath)) { continue }

        $index = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new([System.StringComparer]::Ordinal)
        foreach ($entry in $langFiles) {
            $normLines = @(Get-NormalizedCodeLine -Content $entry.Content -Language $language)
            $totalNewLines += Measure-AddedNormalizedLine -NormalizedLines $normLines -AddedLines $AddedLinesByPath[$entry.Path]
            Add-WindowOccurrence -Index $index -Path $entry.Path -Lines $normLines -MinWindowLines $MinWindowLines -MinWindowChars $MinWindowChars
        }
        foreach ($bucket in $index.Values) {
            Add-BucketDuplicate -Bucket $bucket -AddedLinesByPath $AddedLinesByPath -DuplicatedByFile $duplicatedByFile -Findings $findings
        }
    }

    $duplicatedNewLines = 0
    foreach ($set in $duplicatedByFile.Values) { $duplicatedNewLines += $set.Count }
    $percent = if ($totalNewLines -gt 0) { [Math]::Round(($duplicatedNewLines * 100.0) / $totalNewLines, 2) } else { 0.0 }

    return [PSCustomObject]@{
        Passed                = ($percent -le $MaxDuplicationPercent)
        TotalNewLines         = $totalNewLines
        DuplicatedNewLines    = $duplicatedNewLines
        DuplicationPercent    = $percent
        MaxDuplicationPercent = $MaxDuplicationPercent
        Findings              = $findings.ToArray()
    }
}

Export-ModuleMember -Function @(
    'Get-CodeLanguageFamily',
    'Get-NormalizedCodeLine',
    'Get-AddedLinesByPathFromUnifiedDiff',
    'Get-NewCodeDuplicationReport'
)
