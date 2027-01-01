$ErrorActionPreference = 'Stop'

<#
.SYNOPSIS
Reads NUL-delimited repository-relative paths from a snapshot metadata file.
.DESCRIPTION
Returns an empty array when the file does not exist or is empty; otherwise splits strict UTF-8 content on NUL characters.
.PARAMETER LiteralPath
Path to the NUL-delimited file.
#>
function Read-NulPathFile {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [string]$LiteralPath
    )

    if (-not (Test-Path -LiteralPath $LiteralPath -PathType Leaf)) { return [string[]]@() }
    $raw = [System.IO.File]::ReadAllText($LiteralPath, [System.Text.UTF8Encoding]::new($false))
    if ([string]::IsNullOrEmpty($raw)) { return [string[]]@() }
    return [string[]]@($raw.Split([char]0, [System.StringSplitOptions]::RemoveEmptyEntries))
}

<#
.SYNOPSIS
Resolves a Review PowerShell module from the staged snapshot with fallback to the hook repository directory.
.DESCRIPTION
Prefers the staged module copy so hook checks reflect the outgoing commit while supporting minimal test snapshots.
.PARAMETER StagedRoot
Root directory of the staged checkout snapshot.
.PARAMETER ModuleName
Module filename under Tests/Review/.
#>
function Resolve-ReviewModulePath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$StagedRoot,

        [Parameter(Mandatory)]
        [string]$ModuleName
    )

    $stagedModule = Join-Path -Path $StagedRoot -ChildPath "Tests/Review/$ModuleName"
    if (Test-Path -LiteralPath $stagedModule -PathType Leaf) { return $stagedModule }
    return (Join-Path -Path $PSScriptRoot -ChildPath "../Tests/Review/$ModuleName")
}

<#
.SYNOPSIS
Checks staged GitHub Actions workflow files for hygiene and release-pipeline integrity violations.
.DESCRIPTION
Runs Get-WorkflowHygieneViolation on each staged workflow and runs Get-ReleasePipelineIntegrityViolation when any release-pipeline workflow is staged and all four exist in the snapshot.
.PARAMETER StagedRoot
Root directory of the staged checkout snapshot.
.PARAMETER WorkflowPaths
Repository-relative paths of staged workflow YAML files.
.PARAMETER Violations
Mutable list collecting failure messages.
#>
function Invoke-StagedWorkflowGuard {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)]
        [string]$StagedRoot,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$WorkflowPaths,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]]$Violations
    )

    if ($WorkflowPaths.Count -eq 0) { return }
    $modulePath = Resolve-ReviewModulePath -StagedRoot $StagedRoot -ModuleName 'WorkflowHygiene.psm1'
    Import-Module -Name $modulePath -Force

    foreach ($relPath in $WorkflowPaths) {
        $fullPath = Join-Path -Path $StagedRoot -ChildPath $relPath
        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) { continue }
        $content = [System.IO.File]::ReadAllText($fullPath, [System.Text.UTF8Encoding]::new($false))
        foreach ($v in @(Get-WorkflowHygieneViolation -Content $content -Path $relPath)) {
            $Violations.Add($v)
        }
    }

    $releaseFiles = @(
        '.github/workflows/publish.yml',
        '.github/workflows/powershell-docs.yml',
        '.github/workflows/release.yml',
        '.github/workflows/formal-verification.yml'
    )
    $touchesRelease = $false
    foreach ($rf in $releaseFiles) {
        if ($WorkflowPaths -contains $rf) { $touchesRelease = $true; break }
    }
    if (-not $touchesRelease) { return }

    $contents = @{}
    foreach ($rf in $releaseFiles) {
        $fullPath = Join-Path -Path $StagedRoot -ChildPath $rf
        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) { return }
        $contents[$rf] = [System.IO.File]::ReadAllText($fullPath, [System.Text.UTF8Encoding]::new($false))
    }

    foreach ($v in @(Get-ReleasePipelineIntegrityViolation `
        -PublishContent $contents['.github/workflows/publish.yml'] `
        -DocsContent $contents['.github/workflows/powershell-docs.yml'] `
        -ReleaseContent $contents['.github/workflows/release.yml'] `
        -FormalContent $contents['.github/workflows/formal-verification.yml'])) {
        $Violations.Add($v)
    }
}

<#
.SYNOPSIS
Checks staged new-code duplication against the 3.0% threshold using the staged corpus.
.DESCRIPTION
Parses the staged unified-0 diff, collects staged corpus files matching active language families, runs Get-NewCodeDuplicationReport, and appends findings when duplication exceeds 3.0%.
.PARAMETER StagedRoot
Root directory of the staged checkout snapshot.
.PARAMETER DiffPath
Path to the unified-0 diff file for staged code files.
.PARAMETER DupPaths
Repository-relative paths of staged code files eligible for duplication checks.
.PARAMETER Violations
Mutable list collecting failure messages.
#>
function Invoke-StagedDuplicationGuard {
    [CmdletBinding()]
    [OutputType([double])]
    param(
        [Parameter(Mandatory)]
        [string]$StagedRoot,

        [Parameter(Mandatory)]
        [string]$DiffPath,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$DupPaths,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]]$Violations
    )

    if ($DupPaths.Count -eq 0 -or -not (Test-Path -LiteralPath $DiffPath -PathType Leaf)) { return 0.0 }
    $modulePath = Resolve-ReviewModulePath -StagedRoot $StagedRoot -ModuleName 'NewCodeDuplication.psm1'
    Import-Module -Name $modulePath -Force

    $diffText = [System.IO.File]::ReadAllText($DiffPath, [System.Text.UTF8Encoding]::new($false))
    $addedMap = Get-AddedLinesByPathFromUnifiedDiff -DiffText $diffText
    $activeLanguages = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($p in $DupPaths) {
        $lang = Get-CodeLanguageFamily -RelativePath $p
        if ($lang) { $null = $activeLanguages.Add($lang) }
    }
    if ($activeLanguages.Count -eq 0) { return 0.0 }

    $corpus = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($file in @(Get-ChildItem -LiteralPath $StagedRoot -Recurse -File -Force)) {
        $rel = [System.IO.Path]::GetRelativePath($StagedRoot, $file.FullName).Replace('\', '/')
        $lang = Get-CodeLanguageFamily -RelativePath $rel
        if (-not $lang -or -not $activeLanguages.Contains($lang)) { continue }
        $content = [System.IO.File]::ReadAllText($file.FullName, [System.Text.UTF8Encoding]::new($false))
        $corpus.Add([PSCustomObject]@{ Path = $rel; Language = $lang; Content = $content })
    }

    $report = Get-NewCodeDuplicationReport -CorpusFiles $corpus.ToArray() -AddedLinesByPath $addedMap -MaxDuplicationPercent 3.0
    if (-not $report.Passed) {
        $Violations.Add("[DUP] New-code duplication is $($report.DuplicationPercent)% ($($report.DuplicatedNewLines)/$($report.TotalNewLines) lines, limit $($report.MaxDuplicationPercent)%).")
        foreach ($f in $report.Findings) {
            $Violations.Add("[DUP] $($f.Path):$($f.StartLine)-$($f.EndLine) duplicates $($f.MatchPath):$($f.MatchStartLine)-$($f.MatchEndLine).")
        }
    }
    return [double]$report.DuplicationPercent
}

$snapshotRoot = (Get-Location).Path
$stagedRoot = Join-Path -Path $snapshotRoot -ChildPath 'staged'
$workflowPaths = @(Read-NulPathFile -LiteralPath (Join-Path -Path $snapshotRoot -ChildPath 'workflow-paths'))
$dupPaths = @(Read-NulPathFile -LiteralPath (Join-Path -Path $snapshotRoot -ChildPath 'dup-paths'))
$diffPath = Join-Path -Path $snapshotRoot -ChildPath 'staged-diff.patch'

$violations = [System.Collections.Generic.List[string]]::new()
Invoke-StagedWorkflowGuard -StagedRoot $stagedRoot -WorkflowPaths $workflowPaths -Violations $violations
$dupPercent = Invoke-StagedDuplicationGuard -StagedRoot $stagedRoot -DiffPath $diffPath -DupPaths $dupPaths -Violations $violations

if ($violations.Count -gt 0) {
    throw ("PRE-COMMIT FAILED:`n" + ($violations -join "`n"))
}

Write-Output -InputObject "PRE-COMMIT PASSED: checked $($workflowPaths.Count) staged workflow(s), new-code duplication ${dupPercent}% <= 3.0%."
