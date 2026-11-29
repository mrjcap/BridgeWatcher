<#
.SYNOPSIS
Builds categorized Greek-headed Keep a Changelog entries from releasable git commits.

.DESCRIPTION
Inspects non-merge git commits since the latest semantic version tag (or specified ref),
filters out housekeeping, CI, test, lint, and non-runtime commits, strips raw Conventional
Commit prefixes, groups runtime changes into the four standard Greek changelog headings,
and wraps bullets to satisfy markdownlint line-length limits.

.PARAMETER From
Optional starting git ref (tag or commit). Defaults to the latest vX.Y.Z tag reachable from To.

.PARAMETER To
Ending git ref (default: HEAD).

.PARAMETER RepositoryPath
Path to the git repository root (default: '.').

.PARAMETER MaxLineLength
Maximum Markdown line width when wrapping bullet lines (default: 120).

.EXAMPLE
./scripts/Get-ReleasableChangelogEntry.ps1

.EXAMPLE
./scripts/Get-ReleasableChangelogEntry.ps1 -From 'v1.0.102' -To 'HEAD'
#>
[CmdletBinding()]
[OutputType([PSCustomObject])]
param(
    [Parameter()]
    [string]$From = '',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$To = 'HEAD',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$RepositoryPath = '.',

    [Parameter()]
    [ValidateRange(60, 240)]
    [int]$MaxLineLength = 120
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

<#
.SYNOPSIS
Resolves the starting git reference for release commit collection.

.DESCRIPTION
Uses the explicit From reference when provided, otherwise resolves the newest reachable
semantic version tag (vX.Y.Z), falling back to full history when no tag exists.

.PARAMETER RepositoryPath
Path to the git repository root.

.PARAMETER From
Optional explicit starting git ref.

.PARAMETER To
Target ending git ref.
#>
function Resolve-StartingGitRef {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RepositoryPath,

        [Parameter()]
        [AllowEmptyString()]
        [string]$From,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$To
    )

    if (-not [string]::IsNullOrWhiteSpace($From)) {
        $trimmedFrom = $From.Trim()
        return [PSCustomObject]@{
            Ref       = $trimmedFrom
            RangeSpec = "$trimmedFrom..$To"
        }
    }

    $tagOutput = @(git -C $RepositoryPath tag --merged $To --sort=-version:refname 'v[0-9]*.[0-9]*.[0-9]*' 2>$null)
    if ($LASTEXITCODE -eq 0 -and $tagOutput.Count -gt 0) {
        $latestStableTag = $tagOutput |
            ForEach-Object -Process { $_.Trim() } |
            Where-Object -FilterScript { $_ -match '^v\d+\.\d+\.\d+$' } |
            Select-Object -First 1
        if (-not [string]::IsNullOrWhiteSpace($latestStableTag)) {
            return [PSCustomObject]@{
                Ref       = $latestStableTag
                RangeSpec = "$latestStableTag..$To"
            }
        }
    }

    $rootOutput = @(git -C $RepositoryPath rev-list --max-parents=0 $To 2>$null)
    $rootRef = if ($LASTEXITCODE -eq 0 -and $rootOutput.Count -gt 0) { $rootOutput[0].Trim() } else { '' }
    return [PSCustomObject]@{
        Ref       = $rootRef
        RangeSpec = $To
    }
}

<#
.SYNOPSIS
Executes git log with NUL-delimited output and returns raw UTF-8 stdout.

.DESCRIPTION
Starts git with explicit argument list, forced UTF-8 commit encoding, UTF-8 stdout decoding,
asynchronous stderr capture, and deterministic process disposal so filenames with Unicode or
special characters are never C-quoted or split across lines.

.PARAMETER RepositoryPath
Path to the git repository root.

.PARAMETER RangeSpec
Git revision range specification passed to git log.

.PARAMETER Marker
Sentinel string emitted before each commit subject.
#>
function Invoke-GitLogNulOutput {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RepositoryPath,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RangeSpec,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Marker
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new('git')
    $gitArgs = @('-C', $RepositoryPath, 'log', $RangeSpec, '--no-merges', '--encoding=UTF-8', '--name-only', '-z', "--pretty=format:$Marker%x00%s%x00")
    foreach ($arg in $gitArgs) {
        $null = $startInfo.ArgumentList.Add($arg)
    }
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $startInfo.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
    $startInfo.UseShellExecute = $false

    $process = [System.Diagnostics.Process]::Start($startInfo)
    try {
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $stdout = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) {
            throw "Failed to read git commit history for range '$RangeSpec': $stderr"
        }
        return $stdout
    } finally {
        $process.Dispose()
    }
}

<#
.SYNOPSIS
Parses a single NUL-delimited commit block into a Subject and Files record.

.DESCRIPTION
Extracts the commit subject from the first NUL-delimited token and collects all subsequent
non-empty file paths while stripping Git's single leading newline separator on the first path.

.PARAMETER Block
The raw substring following a commit marker in NUL-delimited git log output.
#>
function ConvertFrom-GitCommitBlock {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Block
    )

    $tokens = $Block -split "`0"
    $subject = if ($tokens.Count -gt 0) { $tokens[0].Trim() } else { '' }
    $files = [System.Collections.Generic.List[string]]::new()

    for ($i = 1; $i -lt $tokens.Count; $i++) {
        $filePath = if ($i -eq 1 -and $tokens[$i].StartsWith("`n")) { $tokens[$i].Substring(1) } else { $tokens[$i] }
        if (-not [string]::IsNullOrWhiteSpace($filePath)) {
            $files.Add($filePath)
        }
    }

    return [PSCustomObject]@{
        Subject = $subject
        Files   = $files.ToArray()
    }
}

<#
.SYNOPSIS
Reads non-merge commit subjects and changed file lists from git history.

.DESCRIPTION
Parses NUL-delimited git log output into objects containing each commit's Subject and
unquoted repository-relative Files array.

.PARAMETER RepositoryPath
Path to the git repository root.

.PARAMETER RangeSpec
Git revision range specification passed to git log.
#>
function Get-GitCommitRecord {
    [CmdletBinding()]
    [OutputType([PSCustomObject[]])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RepositoryPath,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RangeSpec
    )

    $marker = '<<<BW_COMMIT>>>'
    $rawOutput = Invoke-GitLogNulOutput -RepositoryPath $RepositoryPath -RangeSpec $RangeSpec -Marker $marker
    $records = [System.Collections.Generic.List[PSCustomObject]]::new()
    if ([string]::IsNullOrEmpty($rawOutput)) {
        return $records.ToArray()
    }

    $delimiter = "$marker`0"
    $blocks = $rawOutput -split ([regex]::Escape($delimiter))
    for ($i = 1; $i -lt $blocks.Count; $i++) {
        $records.Add((ConvertFrom-GitCommitBlock -Block $blocks[$i]))
    }

    return $records.ToArray()
}

<#
.SYNOPSIS
Determines whether a commit represents a user-facing runtime change.

.DESCRIPTION
Rejects housekeeping, CI, test, docs, lint, and changelog commit subjects as well as commits
that do not touch any runtime module, container, or entrypoint files.

.PARAMETER Subject
The git commit subject line.

.PARAMETER Files
The repository-relative file paths modified by the commit.
#>
function Test-ReleasableCommit {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter()]
        [AllowEmptyString()]
        [string]$Subject,

        [Parameter()]
        [string[]]$Files = @()
    )

    if ([string]::IsNullOrWhiteSpace($Subject) -or $Files.Count -eq 0) {
        return $false
    }

    $housekeepingPattern = '(?i)(?:\[skip ci\]|^update changelog\b|^bump version\b|^(?:chore|ci|docs|test|style|build)(?:\([^)]*\))?!?\s*:|^(?:feat|fix|refactor)\((?:ci|tests?|scripts?|lint|changelog|encoding|renovate|release)\)!?\s*:)'
    if ($Subject -match $housekeepingPattern) {
        return $false
    }

    $runtimePathPattern = '^(?:BridgeWatcher/|Docker/|run\.ps1$|docker-compose[^/]*\.ya?ml$)'
    foreach ($filePath in $Files) {
        if ($filePath -match $runtimePathPattern) {
            return $true
        }
    }

    return $false
}

<#
.SYNOPSIS
Classifies a releasable commit subject into a Keep a Changelog bucket.

.DESCRIPTION
Maps security, feature, fix, and general runtime change commits to Security, Features,
Fixes, or Changes.

.PARAMETER Subject
The git commit subject line.
#>
function Get-CommitChangelogSection {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Subject
    )

    if ($Subject -match '(?i)(?:^(?:feat|fix|security|sec)\([^)]*(?:security|sec)[^)]*\)\s*:|\bCVE-\d{4}-\d+\b|\b(?:security|vulnerability|xss|ssrf)\b|ασφάλει|διαπιστευτ)') {
        return 'Security'
    }

    if ($Subject -match '(?i)(?:^feat(?:\([^)]*\))?!?\s*:|^(?:προσθήκη|προστέθ\p{L}*|νέ[αο]\p{L}*|υποστήριξη)\b)') {
        return 'Features'
    }

    if ($Subject -match '(?i)(?:^fix(?:\([^)]*\))?!?\s*:|^(?:διόρθ\p{L}*|διορθ\p{L}*|επίλυση|αποκατάστ\p{L}*)\b)') {
        return 'Fixes'
    }

    return 'Changes'
}

<#
.SYNOPSIS
Normalizes a git commit subject into clean changelog bullet prose.

.DESCRIPTION
Strips leading Conventional Commit type and scope prefixes, capitalizes the first character,
and ensures terminal punctuation.

.PARAMETER Subject
The raw git commit subject line.
#>
function Format-ChangelogBulletText {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Subject
    )

    $cleaned = ($Subject.Trim() -replace '(?i)^(?:feat|fix|refactor|perf|revert|security|sec)(?:\([^)]*\))?!?\s*:\s*', '').Trim()
    if ([string]::IsNullOrWhiteSpace($cleaned)) {
        return ''
    }

    $firstChar = [char]::ToUpper($cleaned[0], [System.Globalization.CultureInfo]::InvariantCulture)
    $cleaned = "$firstChar$($cleaned.Substring(1))"

    if ($cleaned -notmatch '[.!?]$') {
        $cleaned = "$cleaned."
    }

    return $cleaned
}

<#
.SYNOPSIS
Wraps a single changelog bullet line to fit within the maximum width.

.DESCRIPTION
Formats a Markdown bullet line and wraps continuation lines at word boundaries using
two-space hanging indentation.

.PARAMETER Text
The normalized bullet text without a leading dash.

.PARAMETER MaxLineLength
Maximum characters allowed per line.
#>
function Format-WrappedBullet {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Text,

        [Parameter(Mandatory)]
        [ValidateRange(60, 240)]
        [int]$MaxLineLength
    )

    $words = @($Text -split '\s+' | Where-Object -FilterScript { -not [string]::IsNullOrWhiteSpace($_) })
    if ($words.Count -eq 0) {
        return ''
    }

    $lines = [System.Collections.Generic.List[string]]::new()
    $current = "- $($words[0])"

    for ($i = 1; $i -lt $words.Count; $i++) {
        $candidate = "$current $($words[$i])"
        if ($candidate.Length -le $MaxLineLength) {
            $current = $candidate
        } else {
            $lines.Add($current)
            $current = "  $($words[$i])"
        }
    }

    $lines.Add($current)
    return ($lines -join "`n")
}

$resolvedRepo = (Resolve-Path -LiteralPath $RepositoryPath).Path
$startInfo = Resolve-StartingGitRef -RepositoryPath $resolvedRepo -From $From -To $To
$commitRecords = @(Get-GitCommitRecord -RepositoryPath $resolvedRepo -RangeSpec $startInfo.RangeSpec)

$buckets = [ordered]@{
    Features = [System.Collections.Generic.List[string]]::new()
    Fixes    = [System.Collections.Generic.List[string]]::new()
    Security = [System.Collections.Generic.List[string]]::new()
    Changes  = [System.Collections.Generic.List[string]]::new()
}
$seenBullets = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$matchedCommits = 0

foreach ($record in $commitRecords) {
    if (-not (Test-ReleasableCommit -Subject $record.Subject -Files $record.Files)) {
        continue
    }

    $bulletText = Format-ChangelogBulletText -Subject $record.Subject
    if ([string]::IsNullOrWhiteSpace($bulletText) -or -not $seenBullets.Add($bulletText)) {
        continue
    }

    $sectionKey = Get-CommitChangelogSection -Subject $record.Subject
    $wrapped = Format-WrappedBullet -Text $bulletText -MaxLineLength $MaxLineLength
    $buckets[$sectionKey].Add($wrapped)
    $matchedCommits++
}

$sectionHeadings = [ordered]@{
    Features = '### ✨ Χαρακτηριστικά'
    Fixes    = '### 🐛 Διορθώσεις'
    Security = '### 🔒 Ασφάλεια'
    Changes  = '### 🔄 Αλλαγές'
}

$renderedSections = [System.Collections.Generic.List[string]]::new()
$totalBullets = 0

foreach ($key in $sectionHeadings.Keys) {
    if ($buckets[$key].Count -gt 0) {
        $totalBullets += $buckets[$key].Count
        $sectionText = "$($sectionHeadings[$key])`n`n$($buckets[$key] -join "`n")"
        $renderedSections.Add($sectionText)
    }
}

return [PSCustomObject]@{
    Body        = ($renderedSections -join "`n`n")
    BulletCount = $totalBullets
    CommitCount = $matchedCommits
    FromRef     = $startInfo.Ref
}
