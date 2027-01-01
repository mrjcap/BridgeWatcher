<#
.SYNOPSIS
Runs the BridgeWatcher Pester test suite with process-isolated sharding, inventory verification, deterministic shuffling, and exact command-level coverage aggregation.

.DESCRIPTION
Orchestrates Pester 5/6 execution across one or more isolated PowerShell worker processes.
Verifies that shard assignments cover 100% of intended tracked test files without omissions or duplicates,
supports timing-balanced shard allocation with a deterministic fallback for unmeasured files,
merges exact command-level coverage into JaCoCo XML and JUnit test results across shards,
and optionally includes Integration-tagged tests for full-suite verification.

.PARAMETER RepositoryRoot
Path to the repository root containing BridgeWatcher and Tests directories. Defaults to the parent of scripts/.

.PARAMETER ShardCount
Total number of shards to partition the unit test inventory into. Defaults to 1.

.PARAMETER ShardIndex
Zero-based shard index to execute when running a single shard (used with matrix jobs). Ignored when -RunAllShardsInParallel is specified.

.PARAMETER RunAllShardsInParallel
Runs all shards concurrently in isolated child pwsh processes and merges their JUnit XML, JaCoCo coverage XML, and per-file timings.

.PARAMETER Workers
Maximum concurrent child worker processes when -RunAllShardsInParallel is specified. Defaults to 0 (matches [Environment]::ProcessorCount).

.PARAMETER IncludeIntegration
Explicitly includes Integration-tagged test files (excluded from the standard Pester configuration) in execution and inventory accounting.

.PARAMETER IntegrationOnly
Runs only Integration-tagged test files (without enforcing unit-test code coverage threshold).

.PARAMETER Shuffle
Randomizes test file, Describe/Context, and It execution order using Pester's supported Shuffle mechanism with a recorded reproducible seed.

.PARAMETER Seed
Explicit integer seed for -Shuffle. Defaults to 0, which generates and prints a reproducible seed.

.PARAMETER TimingsPath
Optional path to a JSON file mapping relative test paths (e.g. Tests/Foo.Tests.ps1) to historical durations in seconds for balanced shard assignment.

.PARAMETER RecordTimingsPath
Optional path to write measured per-file durations JSON after execution.

.PARAMETER TestFiles
Optional explicit list of test file paths to run instead of discovering all tracked test files.

.PARAMETER CoverageOutputPath
Path to write the merged JaCoCo XML coverage report. Defaults to coverage.xml in RepositoryRoot.

.PARAMETER TestResultOutputPath
Path to write the merged JUnit XML test report. Defaults to testResults.xml in RepositoryRoot.

.PARAMETER CoverageThreshold
Minimum required code coverage percentage across the full configured coverage scope. Defaults to 100.

.PARAMETER SkipCoverage
Disables code coverage collection (for example during standalone integration runs or timing diagnostics).

.PARAMETER MaxDurationSeconds
Optional enforced wall-clock duration budget in seconds. Correctness results are always preserved and reported before failing on budget overrun.

.PARAMETER WorkerOutputDirectory
Internal parameter used by child worker processes to write per-shard coverage, JUnit, and timing files.

.PARAMETER WorkerManifestPath
Internal parameter used by child worker processes pointing to a JSON file listing test paths assigned to that worker.

.PARAMETER EmitShardArtifactsDirectory
Optional directory path to export per-shard manifest, summary, JUnit XML, coverage JSON, and timings JSON for matrix CI aggregation.

.PARAMETER MergeShardArtifactsDirectory
Optional directory containing shard-* subdirectories exported by matrix CI jobs to verify inventory completeness and merge JUnit, coverage, and timings.

.PARAMETER TestPartition
Optional unit test partition to execute: All (default), Coverage (module-exercising tests), or Static (pure static/review/tooling tests).
#>
[CmdletBinding()]
param(
    [Parameter()]
    [string]$RepositoryRoot = (Split-Path -Path $PSScriptRoot -Parent),

    [Parameter()]
    [ValidateRange(1, 64)]
    [int]$ShardCount = 1,

    [Parameter()]
    [ValidateRange(0, 63)]
    [int]$ShardIndex = 0,

    [Parameter()]
    [switch]$RunAllShardsInParallel,

    [Parameter()]
    [ValidateRange(0, 64)]
    [int]$Workers = 0,

    [Parameter()]
    [switch]$IncludeIntegration,

    [Parameter()]
    [switch]$IntegrationOnly,

    [Parameter()]
    [switch]$Shuffle,

    [Parameter()]
    [int]$Seed = 0,

    [Parameter()]
    [string]$TimingsPath = '',

    [Parameter()]
    [string]$RecordTimingsPath = '',

    [Parameter()]
    [string[]]$TestFiles = @(),

    [Parameter()]
    [string]$CoverageOutputPath = '',

    [Parameter()]
    [string]$TestResultOutputPath = '',

    [Parameter()]
    [ValidateRange(0, 100)]
    [double]$CoverageThreshold = 100,

    [Parameter()]
    [switch]$SkipCoverage,

    [Parameter()]
    [ValidateRange(0, 3600)]
    [int]$MaxDurationSeconds = 0,

    [Parameter()]
    [string]$WorkerOutputDirectory = '',

    [Parameter()]
    [string]$WorkerManifestPath = '',

    [Parameter()]
    [string]$EmitShardArtifactsDirectory = '',

    [Parameter()]
    [string]$MergeShardArtifactsDirectory = '',

    [Parameter()]
    [ValidateSet('All', 'Coverage', 'Static')]
    [string]$TestPartition = 'All'
)

$ErrorActionPreference = 'Stop'

<#
.SYNOPSIS
Converts an absolute file path to a normalized repository-relative forward-slash path.

.DESCRIPTION
Computes the path relative to the repository and standardizes separators for cross-platform records.
.PARAMETER Path
Full or relative path to normalize.
.PARAMETER Root
Resolved repository root path.
#>
function ConvertTo-RepoRelativePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Root
    )

    $fullPath = [System.IO.Path]::GetFullPath($Path).Replace('\', '/')
    $fullRoot = [System.IO.Path]::GetFullPath($Root).Replace('\', '/').TrimEnd('/') + '/'
    if ($fullPath.StartsWith($fullRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $fullPath.Substring($fullRoot.Length)
    }
    return $fullPath
}

<#
.SYNOPSIS
Checks whether a Pester Describe, Context, or It CommandAst specifies the Integration tag.

.DESCRIPTION
Looks for an Integration tag on a Pester command without executing the test source.
.PARAMETER CommandAst
PowerShell CommandAst node to inspect for an Integration tag argument.
#>
function Test-CommandAstHasIntegrationTag {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.Language.CommandAst]$CommandAst
    )

    $elements = $CommandAst.CommandElements
    for ($i = 1; $i -lt ($elements.Count - 1); $i++) {
        $el = $elements[$i]
        $isTagParam = ($el -is [System.Management.Automation.Language.CommandParameterAst]) -and ($el.ParameterName -eq 'Tag')
        if (-not $isTagParam) {
            continue
        }
        if ($elements[$i + 1].Extent.Text -match "(?i)['""]?Integration['""]?") {
            return $true
        }
    }
    return $false
}

<#
.SYNOPSIS
Determines whether a Pester test file defines an Integration-tagged block.

.DESCRIPTION
Parses the test file and checks the tags on its Pester blocks before selecting a suite.
.PARAMETER FilePath
Path to the .Tests.ps1 file to inspect via the PowerShell AST.
#>
function Test-IsIntegrationTestFile {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$FilePath
    )

    $content = [System.IO.File]::ReadAllText($FilePath)
    if ($content.IndexOf('Integration', [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
        return $false
    }

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($content, $FilePath, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) {
        $messages = ($errors | ForEach-Object -Process { $_.Message }) -join '; '
        throw "PowerShell syntax error in '$FilePath': $messages"
    }

    $commands = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -in @('Describe', 'Context', 'It')
    }, $true)

    foreach ($cmd in $commands) {
        if (Test-CommandAstHasIntegrationTag -CommandAst $cmd) {
            return $true
        }
    }
    return $false
}

<#
.SYNOPSIS
Determines whether a repository-relative unit test path is a pure static, review, workflow, or tooling check that does not execute BridgeWatcher module code.

.DESCRIPTION
Returns true for static AST/review guardrails and workflow or script tooling test suites so CI can run them without Pester code coverage profiling while keeping new test files coverage-enabled by default.
.PARAMETER RelativePath
Repository-relative path to a .Tests.ps1 file.
#>
function Test-IsStaticNonCoverageTestFile {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$RelativePath
    )

    $normalized = $RelativePath.Replace('\', '/')
    if ($normalized -match '^Tests/Review/.*\.Tests\.ps1$') {
        $runtimeReviewTests = @(
            'Tests/Review/LoopFailureContract.Tests.ps1',
            'Tests/Review/RetryJitter.Tests.ps1',
            'Tests/Review/UrlRedaction.Tests.ps1'
        )
        return ($runtimeReviewTests -notcontains $normalized)
    }

    $staticToolingTests = @(
        'Tests/ArchitectureConstraints.Tests.ps1',
        'Tests/DockerBuildWorkflow.Tests.ps1',
        'Tests/Format-PlatyPSMarkdown.Tests.ps1',
        'Tests/Get-GitCommitsSinceLastRelease.Tests.ps1',
        'Tests/Initialize-TrustedPSGallery.Tests.ps1',
        'Tests/LinterCompliance.Tests.ps1',
        'Tests/PowerShellDocsWorkflow.Tests.ps1',
        'Tests/PublishWorkflow.Tests.ps1',
        'Tests/ReleaseAutomation.Tests.ps1',
        'Tests/Select-AffectedTests.Tests.ps1',
        'Tests/Test-ModuleFunctionName.Tests.ps1',
        'Tests/TestSuiteOrchestrator.Tests.ps1'
    )
    return ($staticToolingTests -contains $normalized)
}

<#
.SYNOPSIS
Discovers all tracked test files under Tests/ and classifies unit versus Integration-tagged files.

.DESCRIPTION
Lists test files in deterministic order and builds separate lists for unit, coverage-enabled unit, static non-coverage unit, and integration runs.
.PARAMETER Root
Repository root directory.
#>
function Get-TrackedTestInventory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Root
    )

    $testsDir = Join-Path -Path $Root -ChildPath 'Tests'
    $all = @(
        Get-ChildItem -LiteralPath $testsDir -Recurse -File -Filter '*.Tests.ps1' |
            Sort-Object -Property FullName
    )

    $unitFiles = [System.Collections.Generic.List[string]]::new()
    $coverageUnitFiles = [System.Collections.Generic.List[string]]::new()
    $staticUnitFiles = [System.Collections.Generic.List[string]]::new()
    $integrationFiles = [System.Collections.Generic.List[string]]::new()

    foreach ($file in $all) {
        if (Test-IsIntegrationTestFile -FilePath $file.FullName) {
            $integrationFiles.Add($file.FullName)
        } else {
            $unitFiles.Add($file.FullName)
            $relPath = ConvertTo-RepoRelativePath -Path $file.FullName -Root $Root
            if (Test-IsStaticNonCoverageTestFile -RelativePath $relPath) {
                $staticUnitFiles.Add($file.FullName)
            } else {
                $coverageUnitFiles.Add($file.FullName)
            }
        }
    }

    return [pscustomobject]@{
        AllFiles          = @($all.FullName)
        UnitFiles         = @($unitFiles)
        CoverageUnitFiles = @($coverageUnitFiles)
        StaticUnitFiles   = @($staticUnitFiles)
        IntegrationFiles  = @($integrationFiles)
    }
}

<#
.SYNOPSIS
Loads historical per-file test timings from JSON if available.

.DESCRIPTION
Uses a recorded duration when available so the sharder can estimate work before running tests.
.PARAMETER Path
Path to the timings JSON file.
#>
function Get-HistoricalTestTiming {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter()]
        [string]$Path
    )

    $map = @{}
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        return $map
    }

    $raw = Get-Content -LiteralPath $Path -Raw
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return $map
    }

    $parsed = ConvertFrom-Json -InputObject $raw
    foreach ($prop in $parsed.PSObject.Properties) {
        $value = $prop.Value
        $val = 0.0
        if ($value -is [string]) {
            if (-not [double]::TryParse($value, [ref]$val)) { continue }
        } elseif ($null -ne $value -and $value.GetType() -in [int], [long], [double], [decimal], [bigint]) {
            $val = [double]$value
        }
        if ($val -gt 0) {
            $map[$prop.Name.Replace('\', '/')] = $val
        }
    }
    return $map
}

<#
.SYNOPSIS
Returns the shard object with the lowest cumulative estimated weight.

.DESCRIPTION
Compares the accumulated weights to choose the next shard to receive a file.
.PARAMETER Shards
Collection of shard partition objects with TotalWeight properties.
#>
function Get-LightestTestShard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]]$Shards
    )

    $target = $Shards[0]
    foreach ($candidate in $Shards) {
        if ($candidate.TotalWeight -lt $target.TotalWeight) {
            $target = $candidate
        }
    }
    return $target
}

<#
.SYNOPSIS
Verifies that shard assignments cover every expected test file with zero omissions and zero duplicates.

.DESCRIPTION
Compares the flattened shard paths with the input inventory before any shard runs.
.PARAMETER Shards
Collection of shard partition objects.
.PARAMETER ExpectedFiles
Expected list of test file paths.
#>
function Confirm-ShardInventory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]]$Shards,

        [Parameter(Mandatory)]
        [string[]]$ExpectedFiles
    )

    $assigned = @($Shards | ForEach-Object -Process { $_.Files })
    $uniqueAssigned = @($assigned | Select-Object -Unique)
    if ($assigned.Count -ne $ExpectedFiles.Count -or $uniqueAssigned.Count -ne $ExpectedFiles.Count) {
        throw "Shard inventory verification failed: expected $($ExpectedFiles.Count) unique files, assigned=$($assigned.Count), unique=$($uniqueAssigned.Count)."
    }

    foreach ($expected in $ExpectedFiles) {
        if ($uniqueAssigned -notcontains $expected) {
            throw "Shard inventory verification failed: missing test file '$expected'."
        }
    }
}

<#
.SYNOPSIS
Partitions test files across shards using longest-processing-time-first balancing and verifies complete coverage.

.DESCRIPTION
Assigns the costliest files first so each is placed on the shard with the lowest current weight.
.PARAMETER Files
List of test file paths to partition.
.PARAMETER Count
Number of shards.
.PARAMETER Root
Repository root path used to normalize keys against TimingsMap.
.PARAMETER TimingsMap
Hashtable of relative file path to estimated duration in seconds.
#>
function Split-TestFilesIntoShard {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)]
        [string[]]$Files,

        [Parameter(Mandatory)]
        [int]$Count,

        [Parameter(Mandatory)]
        [string]$Root,

        [Parameter()]
        [hashtable]$TimingsMap = @{}
    )

    $defaultWeight = 0.5
    $perFileOverheadSeconds = 0.25
    $effectiveCount = [Math]::Min($Count, [Math]::Max(1, $Files.Count))

    $weighted = foreach ($file in $Files) {
        $rel = ConvertTo-RepoRelativePath -Path $file -Root $Root
        $baseDuration = if ($TimingsMap.ContainsKey($rel)) { [double]$TimingsMap[$rel] } else { $defaultWeight }
        $weight = $baseDuration + $perFileOverheadSeconds
        [pscustomobject]@{
            File   = $file
            Rel    = $rel
            Weight = $weight
        }
    }

    $sorted = @($weighted | Sort-Object -Property @{ Expression = 'Weight'; Descending = $true }, @{ Expression = 'Rel'; Descending = $false })

    $shards = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $effectiveCount; $i++) {
        $shards.Add([pscustomobject]@{
            Index       = $i
            TotalWeight = 0.0
            Files       = [System.Collections.Generic.List[string]]::new()
        })
    }

    foreach ($item in $sorted) {
        $target = Get-LightestTestShard -Shards @($shards)
        $target.Files.Add($item.File)
        $target.TotalWeight += $item.Weight
    }

    Confirm-ShardInventory -Shards @($shards) -ExpectedFiles $Files
    return @($shards)
}

<#
.SYNOPSIS
Gets or initializes a file coverage record within the JaCoCo package map.

.DESCRIPTION
Uses the relative file path as the lookup key when accumulating line and method coverage.
.PARAMETER Packages
Ordered dictionary mapping package names to file dictionaries.
.PARAMETER RelativeFile
Repository-relative path to the source file.
#>
function Get-JaCoCoFileRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.Specialized.OrderedDictionary]$Packages,

        [Parameter(Mandatory)]
        [string]$RelativeFile
    )

    $lastSlash = $RelativeFile.LastIndexOf('/')
    $pkgName = if ($lastSlash -gt 0) { $RelativeFile.Substring(0, $lastSlash) } else { '.' }
    $fileName = if ($lastSlash -ge 0) { $RelativeFile.Substring($lastSlash + 1) } else { $RelativeFile }
    $className = if ($RelativeFile.LastIndexOf('.') -gt 0) { $RelativeFile.Substring(0, $RelativeFile.LastIndexOf('.')) } else { $RelativeFile }

    if (-not $Packages.Contains($pkgName)) {
        $Packages[$pkgName] = [ordered]@{}
    }
    if (-not $Packages[$pkgName].Contains($RelativeFile)) {
        $Packages[$pkgName][$RelativeFile] = @{
            ClassName  = $className
            SourceFile = $fileName
            Methods    = [ordered]@{}
            Lines      = [ordered]@{}
        }
    }
    return $Packages[$pkgName][$RelativeFile]
}

<#
.SYNOPSIS
Gets or initializes a method coverage record within a JaCoCo file record.

.DESCRIPTION
Creates a method entry on first use so subsequent command records can share the entry.
.PARAMETER FileRecord
Hashtable representing coverage metrics for a single source file.
.PARAMETER FunctionName
Name of the PowerShell function or script scope.
.PARAMETER StartLine
Starting line number for the command.
#>
function Get-JaCoCoMethodRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$FileRecord,

        [Parameter(Mandatory)]
        [string]$FunctionName,

        [Parameter(Mandatory)]
        [int]$StartLine
    )

    if (-not $FileRecord.Methods.Contains($FunctionName)) {
        $FileRecord.Methods[$FunctionName] = @{
            FirstLine = $StartLine
            Lines     = @{}
            InstrCov  = 0
            InstrMiss = 0
        }
    }
    $methodRec = $FileRecord.Methods[$FunctionName]
    if ($StartLine -lt $methodRec.FirstLine) {
        $methodRec.FirstLine = $StartLine
    }
    return $methodRec
}

<#
.SYNOPSIS
Records a single merged command coverage entry into the JaCoCo package map.

.DESCRIPTION
Adds a command hit to the matching file and scope records used by the XML writer.
.PARAMETER Packages
Ordered dictionary mapping package names to file dictionaries.
.PARAMETER CommandRecord
Merged command coverage object with File, StartLine, Function, and HitCount.
.PARAMETER ReportRoot
Repository root path stripped from file paths.
#>
function Add-JaCoCoCommandRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.Specialized.OrderedDictionary]$Packages,

        [Parameter(Mandatory)]
        [object]$CommandRecord,

        [Parameter(Mandatory)]
        [string]$ReportRoot
    )

    $relFile = ConvertTo-RepoRelativePath -Path $CommandRecord.File -Root $ReportRoot
    $fileRec = Get-JaCoCoFileRecord -Packages $Packages -RelativeFile $relFile
    $funcName = if ([string]::IsNullOrWhiteSpace($CommandRecord.Function)) { '<script>' } else { $CommandRecord.Function }
    $startLine = [int]$CommandRecord.StartLine
    $lineKey = [string]$startLine
    $isHit = ([int]$CommandRecord.HitCount) -gt 0

    $methodRec = Get-JaCoCoMethodRecord -FileRecord $fileRec -FunctionName $funcName -StartLine $startLine
    if ($isHit) { $methodRec.InstrCov++ } else { $methodRec.InstrMiss++ }
    if (-not $methodRec.Lines.ContainsKey($lineKey)) { $methodRec.Lines[$lineKey] = $false }
    if ($isHit) { $methodRec.Lines[$lineKey] = $true }

    if (-not $fileRec.Lines.Contains($lineKey)) {
        $fileRec.Lines[$lineKey] = @{ Cov = 0; Miss = 0 }
    }
    if ($isHit) { $fileRec.Lines[$lineKey].Cov++ } else { $fileRec.Lines[$lineKey].Miss++ }
}

<#
.SYNOPSIS
Groups merged command coverage records by JaCoCo package and file.

.DESCRIPTION
Builds package, file, and method records from the merged command hits before rendering coverage XML.
.PARAMETER MergedCommands
List of merged command coverage records.
.PARAMETER ReportRoot
Repository root path stripped from file paths.
#>
function ConvertTo-JaCoCoPackageMap {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]]$MergedCommands,

        [Parameter(Mandatory)]
        [string]$ReportRoot
    )

    $packages = [ordered]@{}
    foreach ($cmd in $MergedCommands) {
        Add-JaCoCoCommandRecord -Packages $packages -CommandRecord $cmd -ReportRoot $ReportRoot
    }
    return $packages
}

<#
.SYNOPSIS
Appends JaCoCo counter XML elements to a StringBuilder.

.DESCRIPTION
Writes hit and miss counts for the supplied counter type to the output XML.
.PARAMETER Builder
StringBuilder accumulating XML text.
.PARAMETER Indent
Leading whitespace indentation string.
.PARAMETER Metrics
Hashtable containing InstrMiss, InstrCov, LineMiss, LineCov, MethMiss, MethCov, ClassMiss, and ClassCov counts.
#>
function Add-JaCoCoCounterXml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Text.StringBuilder]$Builder,

        [Parameter(Mandatory)]
        [string]$Indent,

        [Parameter(Mandatory)]
        [hashtable]$Metrics
    )

    $null = $Builder.AppendLine("${Indent}<counter type=`"INSTRUCTION`" missed=`"$($Metrics.InstrMiss)`" covered=`"$($Metrics.InstrCov)`" />")
    $null = $Builder.AppendLine("${Indent}<counter type=`"LINE`" missed=`"$($Metrics.LineMiss)`" covered=`"$($Metrics.LineCov)`" />")
    $null = $Builder.AppendLine("${Indent}<counter type=`"METHOD`" missed=`"$($Metrics.MethMiss)`" covered=`"$($Metrics.MethCov)`" />")
    $null = $Builder.AppendLine("${Indent}<counter type=`"CLASS`" missed=`"$($Metrics.ClassMiss)`" covered=`"$($Metrics.ClassCov)`" />")
}

<#
.SYNOPSIS
Appends a JaCoCo method XML element and returns whether the method was covered.

.DESCRIPTION
Writes the method and its counters, allowing callers to tally covered methods.
.PARAMETER Builder
StringBuilder accumulating XML text.
.PARAMETER MethodName
Function or script method name.
.PARAMETER MethodRecord
Method coverage hashtable.
#>
function Add-JaCoCoMethodXml {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [System.Text.StringBuilder]$Builder,

        [Parameter(Mandatory)]
        [string]$MethodName,

        [Parameter(Mandatory)]
        [hashtable]$MethodRecord
    )

    $escMeth = [System.Security.SecurityElement]::Escape($MethodName)
    $mLineCov = @($MethodRecord.Lines.Values | Where-Object -FilterScript { $_ }).Count
    $mLineMiss = $MethodRecord.Lines.Count - $mLineCov
    $mCovFlag = if ($MethodRecord.InstrCov -gt 0) { 1 } else { 0 }
    $mMissFlag = 1 - $mCovFlag

    $null = $Builder.AppendLine("      <method name=`"$escMeth`" desc=`"()`" line=`"$($MethodRecord.FirstLine)`">")
    $null = $Builder.AppendLine("        <counter type=`"INSTRUCTION`" missed=`"$($MethodRecord.InstrMiss)`" covered=`"$($MethodRecord.InstrCov)`" />")
    $null = $Builder.AppendLine("        <counter type=`"LINE`" missed=`"$mLineMiss`" covered=`"$mLineCov`" />")
    $null = $Builder.AppendLine("        <counter type=`"METHOD`" missed=`"$mMissFlag`" covered=`"$mCovFlag`" />")
    $null = $Builder.AppendLine('      </method>')
    return $mCovFlag
}

<#
.SYNOPSIS
Appends a JaCoCo class XML element and returns its aggregated coverage counters.

.DESCRIPTION
Writes methods under one class and returns the class totals for its package.
.PARAMETER Builder
StringBuilder accumulating XML text.
.PARAMETER FileRecord
File coverage hashtable.
#>
function Add-JaCoCoClassXml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Text.StringBuilder]$Builder,

        [Parameter(Mandatory)]
        [hashtable]$FileRecord
    )

    $escClass = [System.Security.SecurityElement]::Escape($FileRecord.ClassName)
    $escSrc = [System.Security.SecurityElement]::Escape($FileRecord.SourceFile)
    $null = $Builder.AppendLine("    <class name=`"$escClass`" sourcefilename=`"$escSrc`">")

    $fMethCov = 0
    $fMethMiss = 0
    foreach ($mName in $FileRecord.Methods.Keys) {
        $covFlag = Add-JaCoCoMethodXml -Builder $Builder -MethodName $mName -MethodRecord $FileRecord.Methods[$mName]
        $fMethCov += $covFlag
        $fMethMiss += (1 - $covFlag)
    }

    $fInstrCov = 0
    $fInstrMiss = 0
    $fLineCov = 0
    $fLineMiss = 0
    foreach ($lk in $FileRecord.Lines.Keys) {
        $line = $FileRecord.Lines[$lk]
        $fInstrCov += $line.Cov
        $fInstrMiss += $line.Miss
        if ($line.Cov -gt 0) { $fLineCov++ } else { $fLineMiss++ }
    }

    $fClassCov = if ($fInstrCov -gt 0) { 1 } else { 0 }
    $metrics = @{
        InstrCov  = $fInstrCov
        InstrMiss = $fInstrMiss
        LineCov   = $fLineCov
        LineMiss  = $fLineMiss
        MethCov   = $fMethCov
        MethMiss  = $fMethMiss
        ClassCov  = $fClassCov
        ClassMiss = (1 - $fClassCov)
    }
    Add-JaCoCoCounterXml -Builder $Builder -Indent '      ' -Metrics $metrics
    $null = $Builder.AppendLine('    </class>')
    return $metrics
}

<#
.SYNOPSIS
Appends a JaCoCo sourcefile XML element for a file coverage record.

.DESCRIPTION
Writes the source lines and their coverage counts for one file.
.PARAMETER Builder
StringBuilder accumulating XML text.
.PARAMETER FileRecord
File coverage hashtable.
#>
function Add-JaCoCoSourceFileXml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Text.StringBuilder]$Builder,

        [Parameter(Mandatory)]
        [hashtable]$FileRecord
    )

    $escSrc = [System.Security.SecurityElement]::Escape($FileRecord.SourceFile)
    $null = $Builder.AppendLine("    <sourcefile name=`"$escSrc`">")

    $fInstrCov = 0
    $fInstrMiss = 0
    $fLineCov = 0
    $fLineMiss = 0
    foreach ($lk in ($FileRecord.Lines.Keys | Sort-Object -Property { [int]$_ })) {
        $line = $FileRecord.Lines[$lk]
        $fInstrCov += $line.Cov
        $fInstrMiss += $line.Miss
        if ($line.Cov -gt 0) { $fLineCov++ } else { $fLineMiss++ }
        $null = $Builder.AppendLine("      <line nr=`"$lk`" mi=`"$($line.Miss)`" ci=`"$($line.Cov)`" mb=`"0`" cb=`"0`" />")
    }

    $fMethCov = @($FileRecord.Methods.Values | Where-Object -FilterScript { $_.InstrCov -gt 0 }).Count
    $fClassCov = if ($fInstrCov -gt 0) { 1 } else { 0 }
    $metrics = @{
        InstrCov  = $fInstrCov
        InstrMiss = $fInstrMiss
        LineCov   = $fLineCov
        LineMiss  = $fLineMiss
        MethCov   = $fMethCov
        MethMiss  = ($FileRecord.Methods.Count - $fMethCov)
        ClassCov  = $fClassCov
        ClassMiss = (1 - $fClassCov)
    }
    Add-JaCoCoCounterXml -Builder $Builder -Indent '      ' -Metrics $metrics
    $null = $Builder.AppendLine('    </sourcefile>')
}

<#
.SYNOPSIS
Appends a JaCoCo package XML element and returns its aggregated coverage counters.

.DESCRIPTION
Combines class and source-file XML with counters for the entire package.
.PARAMETER Builder
StringBuilder accumulating XML text.
.PARAMETER PackageName
JaCoCo package name.
.PARAMETER PackageFiles
Ordered dictionary of file coverage records within the package.
#>
function Add-JaCoCoPackageXml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Text.StringBuilder]$Builder,

        [Parameter(Mandatory)]
        [string]$PackageName,

        [Parameter(Mandatory)]
        [System.Collections.Specialized.OrderedDictionary]$PackageFiles
    )

    $escapedPkg = [System.Security.SecurityElement]::Escape($PackageName)
    $null = $Builder.AppendLine("  <package name=`"$escapedPkg`">")

    $pkgMetrics = @{
        InstrCov  = 0; InstrMiss = 0
        LineCov   = 0; LineMiss  = 0
        MethCov   = 0; MethMiss  = 0
        ClassCov  = 0; ClassMiss = 0
    }

    $sortedFiles = @($PackageFiles.Keys | Sort-Object)
    foreach ($relFile in $sortedFiles) {
        $classMetrics = Add-JaCoCoClassXml -Builder $Builder -FileRecord $PackageFiles[$relFile]
        foreach ($key in @($pkgMetrics.Keys)) {
            $pkgMetrics[$key] += $classMetrics[$key]
        }
    }

    foreach ($relFile in $sortedFiles) {
        Add-JaCoCoSourceFileXml -Builder $Builder -FileRecord $PackageFiles[$relFile]
    }

    Add-JaCoCoCounterXml -Builder $Builder -Indent '    ' -Metrics $pkgMetrics
    $null = $Builder.AppendLine('  </package>')
    return $pkgMetrics
}

<#
.SYNOPSIS
Writes merged command-level coverage records into Pester-compatible JaCoCo XML.

.DESCRIPTION
Creates a single coverage report from merged command hits for downstream CI reporting.
.PARAMETER MergedCommands
List of merged command records with File, StartLine, Function, and HitCount.
.PARAMETER ReportRoot
Repository root path stripped from file paths for JaCoCo package and class names.
.PARAMETER OutputPath
Destination path for coverage.xml.
.PARAMETER ElapsedMilliseconds
Total execution duration in milliseconds for JaCoCo sessioninfo metadata.
#>
function Export-MergedJaCoCoXml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]]$MergedCommands,

        [Parameter(Mandatory)]
        [string]$ReportRoot,

        [Parameter(Mandatory)]
        [string]$OutputPath,

        [Parameter(Mandatory)]
        [long]$ElapsedMilliseconds
    )

    $endTime = [System.DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $startTime = [Math]::Max([long]0, ($endTime - $ElapsedMilliseconds))
    $packages = ConvertTo-JaCoCoPackageMap -MergedCommands $MergedCommands -ReportRoot $ReportRoot

    $sb = [System.Text.StringBuilder]::new()
    $null = $sb.AppendLine('<?xml version="1.0" encoding="utf-8" standalone="no"?>')
    $null = $sb.AppendLine('<!DOCTYPE report PUBLIC "-//JACOCO//DTD Report 1.1//EN" "report.dtd"[]>')
    $null = $sb.AppendLine('<report name="Pester ()">')
    $null = $sb.AppendLine("  <sessioninfo id=`"this`" start=`"$startTime`" dump=`"$endTime`" />")

    $repMetrics = @{
        InstrCov  = 0; InstrMiss = 0
        LineCov   = 0; LineMiss  = 0
        MethCov   = 0; MethMiss  = 0
        ClassCov  = 0; ClassMiss = 0
    }

    foreach ($pkgName in ($packages.Keys | Sort-Object)) {
        $pkgMetrics = Add-JaCoCoPackageXml -Builder $sb -PackageName $pkgName -PackageFiles $packages[$pkgName]
        foreach ($key in @($repMetrics.Keys)) {
            $repMetrics[$key] += $pkgMetrics[$key]
        }
    }

    Add-JaCoCoCounterXml -Builder $sb -Indent '  ' -Metrics $repMetrics
    $null = $sb.AppendLine('</report>')

    $utf8Bom = [System.Text.UTF8Encoding]::new($true)
    [System.IO.File]::WriteAllText($OutputPath, $sb.ToString(), $utf8Bom)
}

<#
.SYNOPSIS
Merges JUnit XML test result files from multiple shards into a single JUnit XML file.

.DESCRIPTION
Loads the shard result documents and writes a combined suite with aggregate counts.
.PARAMETER InputFiles
Paths to shard JUnit XML files.
.PARAMETER OutputPath
Path to write the merged JUnit XML file.
#>
function Merge-ShardJUnitXml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$InputFiles,

        [Parameter(Mandatory)]
        [string]$OutputPath
    )

    $doc = [xml]('<?xml version="1.0" encoding="utf-8" standalone="no"?><testsuites xmlns:xsi="{0}" xsi:noNamespaceSchemaLocation="junit_schema_4.xsd" name="BridgeWatcher" tests="0" errors="0" failures="0" disabled="0" time="0.000"></testsuites>' -f [System.Xml.Schema.XmlSchema]::InstanceNamespace)
    $rootNode = $doc.DocumentElement

    $totalTests = 0
    $totalErrors = 0
    $totalFailures = 0
    $totalDisabled = 0
    $totalTime = 0.0
    $suiteId = 0

    foreach ($file in $InputFiles) {
        if (-not (Test-Path -LiteralPath $file)) {
            throw "Expected shard JUnit XML file not found: $file"
        }
        [xml]$shardDoc = Get-Content -LiteralPath $file -Raw
        $suites = $shardDoc.SelectNodes('/testsuites/testsuite')
        foreach ($suite in $suites) {
            $imported = $doc.ImportNode($suite, $true)
            $imported.SetAttribute('id', [string]$suiteId)
            $suiteId++
            $null = $rootNode.AppendChild($imported)

            $totalTests += [int]$suite.GetAttribute('tests')
            $totalErrors += [int]$suite.GetAttribute('errors')
            $totalFailures += [int]$suite.GetAttribute('failures')
            $disabledAttr = $suite.GetAttribute('disabled')
            if ($disabledAttr) { $totalDisabled += [int]$disabledAttr }
            $timeAttr = $suite.GetAttribute('time')
            if ($timeAttr) {
                $parsedTime = 0.0
                if ([double]::TryParse($timeAttr, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedTime)) {
                    $totalTime += $parsedTime
                }
            }
        }
    }

    $rootNode.SetAttribute('tests', [string]$totalTests)
    $rootNode.SetAttribute('errors', [string]$totalErrors)
    $rootNode.SetAttribute('failures', [string]$totalFailures)
    $rootNode.SetAttribute('disabled', [string]$totalDisabled)
    $rootNode.SetAttribute('time', $totalTime.ToString('0.000', [System.Globalization.CultureInfo]::InvariantCulture))

    $settings = [System.Xml.XmlWriterSettings]::new()
    $settings.Indent = $true
    $settings.Encoding = [System.Text.UTF8Encoding]::new($true)
    $writer = [System.Xml.XmlWriter]::Create($OutputPath, $settings)
    try {
        $doc.Save($writer)
    } finally {
        $writer.Dispose()
    }
}

<#
.SYNOPSIS
Reads and validates a single shard coverage JSON file.

.DESCRIPTION
Loads the recorded commands and validates the coverage payload before merging hits.
.PARAMETER FilePath
Path to the shard coverage JSON file.
#>
function Read-ShardCoveragePayload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$FilePath
    )

    if (-not (Test-Path -LiteralPath $FilePath)) {
        throw "Expected shard coverage JSON file not found: $FilePath"
    }
    $data = Get-Content -LiteralPath $FilePath -Raw | ConvertFrom-Json
    if ([int]$data.CommandsAnalyzed -le 0) {
        throw "Shard coverage file '$FilePath' reported 0 analyzed commands."
    }
    return $data
}

<#
.SYNOPSIS
Merges shard command hit records into the shared ordered coverage dictionary.

.DESCRIPTION
Updates the shared coverage map with the command keys and hit state from one shard.
.PARAMETER Merged
Ordered dictionary mapping command keys to merged coverage records.
.PARAMETER Commands
Array of command coverage entries from one shard.
#>
function Merge-ShardCommandCoverage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.Specialized.OrderedDictionary]$Merged,

        [Parameter(Mandatory)]
        [object[]]$Commands
    )

    foreach ($cmd in $Commands) {
        $key = "$($cmd.File)|$($cmd.StartLine)|$($cmd.EndLine)|$($cmd.StartColumn)|$($cmd.EndColumn)|$($cmd.Function)"
        if (-not $Merged.Contains($key)) {
            $Merged[$key] = [pscustomobject]@{
                File        = [string]$cmd.File
                StartLine   = [int]$cmd.StartLine
                EndLine     = [int]$cmd.EndLine
                StartColumn = [int]$cmd.StartColumn
                EndColumn   = [int]$cmd.EndColumn
                Function    = [string]$cmd.Function
                Command     = [string]$cmd.Command
                HitCount    = [int]$cmd.HitCount
            }
        } else {
            $Merged[$key].HitCount += [int]$cmd.HitCount
        }
    }
}

<#
.SYNOPSIS
Merges command-level coverage JSON files from multiple shards and verifies denominator integrity.

.DESCRIPTION
Combines shard command hits while checking that the merged command inventory matches the expected denominator.
.PARAMETER InputFiles
Paths to shard coverage JSON files.
#>
function Merge-ShardCoverageData {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$InputFiles
    )

    $merged = [ordered]@{}
    $expectedCount = $null

    foreach ($file in $InputFiles) {
        $data = Read-ShardCoveragePayload -FilePath $file
        $shardCount = [int]$data.CommandsAnalyzed
        if ($null -eq $expectedCount) {
            $expectedCount = $shardCount
        } elseif ($shardCount -ne $expectedCount) {
            throw "Shard coverage denominator mismatch in '$file': expected $expectedCount analyzed commands, got $shardCount."
        }
        Merge-ShardCommandCoverage -Merged $merged -Commands @($data.Commands)
    }

    if ($merged.Count -ne $expectedCount) {
        throw "Merged coverage command count ($($merged.Count)) does not match per-shard denominator ($expectedCount)."
    }

    $allCommands = @($merged.Values)
    $executed = @($allCommands | Where-Object -FilterScript { $_.HitCount -gt 0 })
    $missed = @($allCommands | Where-Object -FilterScript { $_.HitCount -eq 0 })
    $percent = if ($allCommands.Count -eq 0) { 0.0 } else { ($executed.Count / $allCommands.Count) * 100.0 }

    return [pscustomobject]@{
        CommandsAnalyzed = $allCommands.Count
        CommandsExecuted = $executed.Count
        CommandsMissed   = $missed.Count
        CoveragePercent  = $percent
        MissedCommands   = $missed
        Commands         = $allCommands
    }
}

<#
.SYNOPSIS
Executes a single Pester shard in the current process and emits summary, timing, JUnit, and command-level coverage files.

.DESCRIPTION
Runs the selected test files with the shard configuration and saves the artifacts consumed by the merge step.
.PARAMETER AssignedFiles
Array of test file paths assigned to this shard.
.PARAMETER Root
Resolved repository root path.
.PARAMETER OutputDir
Directory for shard output artifacts.
.PARAMETER EnableCoverage
Whether to measure and export command-level coverage.
.PARAMETER IncludeIntegrationTag
Whether to allow Integration-tagged tests to execute.
.PARAMETER EnableShuffle
Whether to enable Pester Shuffle.
.PARAMETER ShuffleSeed
Seed value for Pester Shuffle.
#>
function Invoke-LocalShardWorker {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$AssignedFiles,

        [Parameter(Mandatory)]
        [string]$Root,

        [Parameter(Mandatory)]
        [string]$OutputDir,

        [Parameter()]
        [bool]$EnableCoverage = $true,

        [Parameter()]
        [bool]$IncludeIntegrationTag = $false,

        [Parameter()]
        [bool]$EnableShuffle = $false,

        [Parameter()]
        [int]$ShuffleSeed = 0
    )

    Import-Module -Name Pester -MinimumVersion 5.0 -Force
    Import-Module -Name (Join-Path -Path $Root -ChildPath 'BridgeWatcher/BridgeWatcher.psd1') -Force

    $configPath = Join-Path -Path $Root -ChildPath 'Tests/PesterConfiguration.psd1'
    $configData = Import-PowerShellDataFile -LiteralPath $configPath

    $configData.Run.Path = @($AssignedFiles | ForEach-Object -Process { [System.Management.Automation.WildcardPattern]::Escape($_) })
    $configData.Run.PassThru = $true
    $configData.Run.Exit = $false
    $configData.Run.Throw = $false

    if ($IncludeIntegrationTag) {
        $configData.Filter.ExcludeTag = @()
    }

    if ($EnableShuffle) {
        $configData.Run.Shuffle = $true
        $configData.Run.ShuffleSeed = $ShuffleSeed
    }

    $junitPath = Join-Path -Path $OutputDir -ChildPath 'junit.xml'
    $configData.TestResult.Enabled = $true
    $configData.TestResult.OutputPath = $junitPath

    $jacocoPath = Join-Path -Path $OutputDir -ChildPath 'coverage.xml'
    if ($EnableCoverage) {
        $configData.CodeCoverage.Enabled = $true
        $configData.CodeCoverage.OutputPath = $jacocoPath
        $coverageRoot = [System.Management.Automation.WildcardPattern]::Escape($Root)
        $configData.CodeCoverage.Path = @(
            "$coverageRoot/BridgeWatcher/Public/*.ps1",
            "$coverageRoot/BridgeWatcher/Private/*.ps1"
        )
    } else {
        $configData.CodeCoverage.Enabled = $false
    }

    $configData.Output.Verbosity = 'Normal'

    $pesterConfig = New-PesterConfiguration -Hashtable $configData
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $result = Invoke-Pester -Configuration $pesterConfig
    $sw.Stop()

    $timings = [ordered]@{}
    foreach ($container in @($result.Containers)) {
        $itemPath = if ($container.Item -is [System.IO.FileInfo]) { $container.Item.FullName } else { [string]$container.Item }
        $rel = ConvertTo-RepoRelativePath -Path $itemPath -Root $Root
        $timings[$rel] = [Math]::Round($container.Duration.TotalSeconds, 3)
    }
    ConvertTo-Json -InputObject $timings -Depth 3 | Set-Content -LiteralPath (Join-Path -Path $OutputDir -ChildPath 'timings.json') -Encoding utf8

    if ($EnableCoverage) {
        $commands = [System.Collections.Generic.List[object]]::new()
        foreach ($cmd in @($result.CodeCoverage.CommandsExecuted)) {
            $commands.Add([pscustomobject]@{
                File        = [string]$cmd.File
                StartLine   = [int]$cmd.StartLine
                EndLine     = [int]$cmd.EndLine
                StartColumn = [int]$cmd.StartColumn
                EndColumn   = [int]$cmd.EndColumn
                Function    = [string]$cmd.Function
                Command     = [string]$cmd.Command
                HitCount    = [Math]::Max(1, [int]$cmd.HitCount)
            })
        }
        foreach ($cmd in @($result.CodeCoverage.CommandsMissed)) {
            $commands.Add([pscustomobject]@{
                File        = [string]$cmd.File
                StartLine   = [int]$cmd.StartLine
                EndLine     = [int]$cmd.EndLine
                StartColumn = [int]$cmd.StartColumn
                EndColumn   = [int]$cmd.EndColumn
                Function    = [string]$cmd.Function
                Command     = [string]$cmd.Command
                HitCount    = 0
            })
        }
        $covPayload = [pscustomobject]@{
            CommandsAnalyzed = $commands.Count
            CommandsExecuted = @($result.CodeCoverage.CommandsExecuted).Count
            CommandsMissed   = @($result.CodeCoverage.CommandsMissed).Count
            Commands         = @($commands)
        }
        ConvertTo-Json -InputObject $covPayload -Depth 4 -Compress | Set-Content -LiteralPath (Join-Path -Path $OutputDir -ChildPath 'coverage-commands.json') -Encoding utf8
    }

    $summary = [pscustomobject]@{
        Result        = [string]$result.Result
        PassedCount   = [int]$result.PassedCount
        FailedCount   = [int]$result.FailedCount
        SkippedCount  = [int]$result.SkippedCount
        NotRunCount   = [int]$result.NotRunCount
        TotalCount    = [int]$result.TotalCount
        DurationMs    = [long]$sw.ElapsedMilliseconds
        FilesExecuted = @($AssignedFiles).Count
    }
    ConvertTo-Json -InputObject $summary -Depth 3 | Set-Content -LiteralPath (Join-Path -Path $OutputDir -ChildPath 'summary.json') -Encoding utf8
    return $summary
}

<#
.SYNOPSIS
Exports per-shard summary, JUnit XML, coverage JSON, timings JSON, and manifest JSON into a target directory.

.DESCRIPTION
Writes the shard outputs together with a manifest so the merge can verify the inventory.
.PARAMETER SourceDir
Temporary directory containing shard worker outputs.
.PARAMETER DestinationDir
Destination directory to receive the shard artifact bundle.
.PARAMETER ShardIndex
Zero-based index of the executed shard.
.PARAMETER ShardCount
Total number of shards in the run.
.PARAMETER AssignedFiles
Array of absolute test file paths assigned to this shard.
.PARAMETER Root
Resolved repository root path.
#>
function Write-ShardArtifactBundle {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SourceDir,

        [Parameter(Mandatory)]
        [string]$DestinationDir,

        [Parameter(Mandatory)]
        [int]$ShardIndex,

        [Parameter(Mandatory)]
        [int]$ShardCount,

        [Parameter(Mandatory)]
        [string[]]$AssignedFiles,

        [Parameter(Mandatory)]
        [string]$Root
    )

    $null = New-Item -Path $DestinationDir -ItemType Directory -Force
    foreach ($name in @('summary.json', 'junit.xml', 'coverage-commands.json', 'timings.json')) {
        $src = Join-Path -Path $SourceDir -ChildPath $name
        if (Test-Path -LiteralPath $src) {
            Copy-Item -LiteralPath $src -Destination (Join-Path -Path $DestinationDir -ChildPath $name) -Force
        }
    }

    $relFiles = @($AssignedFiles | ForEach-Object -Process { ConvertTo-RepoRelativePath -Path $_ -Root $Root })
    $hasCoverage = Test-Path -LiteralPath (Join-Path -Path $SourceDir -ChildPath 'coverage-commands.json')
    $manifest = [pscustomobject]@{
        ShardIndex      = $ShardIndex
        ShardCount      = $ShardCount
        CoverageEnabled = $hasCoverage
        Files           = $relFiles
    }
    ConvertTo-Json -InputObject $manifest -Depth 3 | Set-Content -LiteralPath (Join-Path -Path $DestinationDir -ChildPath 'manifest.json') -Encoding utf8
}

<#
.SYNOPSIS
Loads shard artifact bundles from disk and confirms complete non-overlapping test inventory coverage.

.DESCRIPTION
Collects each shard report and checks for missing, duplicate, or overlapping shard data.
.PARAMETER ArtifactsRoot
Directory containing shard-0, shard-1, ... subdirectories.
.PARAMETER ExpectedShardCount
Expected total number of shards.
.PARAMETER ExpectedFiles
Expected list of tracked test files (absolute or repo-relative paths).
.PARAMETER Root
Resolved repository root path.
#>
function Read-ShardArtifactBundle {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)]
        [string]$ArtifactsRoot,

        [Parameter(Mandatory)]
        [int]$ExpectedShardCount,

        [Parameter(Mandatory)]
        [string[]]$ExpectedFiles,

        [Parameter(Mandatory)]
        [string]$Root
    )

    $bundles = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $ExpectedShardCount; $i++) {
        $sDir = Join-Path -Path $ArtifactsRoot -ChildPath "shard-$i"
        $manifestPath = Join-Path -Path $sDir -ChildPath 'manifest.json'
        $summaryPath = Join-Path -Path $sDir -ChildPath 'summary.json'
        if (-not (Test-Path -LiteralPath $manifestPath) -or -not (Test-Path -LiteralPath $summaryPath)) {
            throw "Missing shard artifact files in '$sDir' (expected manifest.json and summary.json for shard $i of $ExpectedShardCount)."
        }

        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        $summary = Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
        $covProp = $manifest.PSObject.Properties['CoverageEnabled']
        $coverageEnabled = if ($null -ne $covProp) { [bool]$covProp.Value } else { $true }
        $bundles.Add([pscustomobject]@{
            Index           = $i
            Dir             = $sDir
            Manifest        = $manifest
            Summary         = $summary
            CoverageEnabled = $coverageEnabled
            Files           = @($manifest.Files)
        })
    }

    $expectedRel = @($ExpectedFiles | ForEach-Object -Process { ConvertTo-RepoRelativePath -Path $_ -Root $Root })
    Confirm-ShardInventory -Shards @($bundles) -ExpectedFiles $expectedRel
    return @($bundles)
}

<#
.SYNOPSIS
Merges per-file test timings JSON files from multiple shards into a single sorted JSON file.

.DESCRIPTION
Combines available timing records by test path and orders them before writing JSON.
.PARAMETER InputFiles
Paths to per-shard timings.json files.
.PARAMETER OutputPath
Destination path for the merged timings JSON file.
#>
function Merge-ShardTimingFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$InputFiles,

        [Parameter(Mandatory)]
        [string]$OutputPath
    )

    $merged = @{}
    foreach ($file in $InputFiles) {
        if (-not (Test-Path -LiteralPath $file)) {
            continue
        }
        $data = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
        foreach ($prop in $data.PSObject.Properties) {
            $merged[$prop.Name] = $prop.Value
        }
    }

    $sorted = [ordered]@{}
    foreach ($k in ($merged.Keys | Sort-Object)) {
        $sorted[$k] = $merged[$k]
    }
    $outParent = Split-Path -Path $OutputPath -Parent
    if (-not [string]::IsNullOrWhiteSpace($outParent)) {
        $null = New-Item -Path $outParent -ItemType Directory -Force
    }
    ConvertTo-Json -InputObject $sorted -Depth 3 | Set-Content -LiteralPath $OutputPath -Encoding utf8
}

<#
.SYNOPSIS
Validates merged coverage against the required threshold and writes JaCoCo XML.

.DESCRIPTION
Checks the merged coverage percentage before exporting the final coverage report.
.PARAMETER CoverageFiles
Paths to per-shard coverage-commands.json files.
.PARAMETER Root
Resolved repository root path.
.PARAMETER CoverageOutputPath
Destination path for merged coverage.xml.
.PARAMETER CoverageThreshold
Minimum required command coverage percentage.
.PARAMETER ElapsedMilliseconds
Total wall-clock elapsed duration in milliseconds for JaCoCo metadata.
#>
function Export-ValidatedMergedCoverage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$CoverageFiles,

        [Parameter(Mandatory)]
        [string]$Root,

        [Parameter(Mandatory)]
        [string]$CoverageOutputPath,

        [Parameter(Mandatory)]
        [double]$CoverageThreshold,

        [Parameter(Mandatory)]
        [long]$ElapsedMilliseconds
    )

    $cov = Merge-ShardCoverageData -InputFiles $CoverageFiles
    Export-MergedJaCoCoXml `
        -MergedCommands $cov.Commands `
        -ReportRoot $Root `
        -OutputPath $CoverageOutputPath `
        -ElapsedMilliseconds $ElapsedMilliseconds

    Write-Information -MessageData ("Merged coverage: {0:N2}% ({1}/{2} analyzed commands)" -f $cov.CoveragePercent, $cov.CommandsExecuted, $cov.CommandsAnalyzed) -InformationAction Continue
    if ($cov.CoveragePercent -lt $CoverageThreshold) {
        foreach ($mc in ($cov.MissedCommands | Select-Object -First 20)) {
            Write-Information -MessageData "  MISSED: $($mc.File):$($mc.StartLine) ($($mc.Function)) $($mc.Command)" -InformationAction Continue
        }
        throw ("Merged coverage {0:N2}% is below required {1:N2}% ({2} missed commands)." -f $cov.CoveragePercent, $CoverageThreshold, $cov.CommandsMissed)
    }
    return $cov
}

<#
.SYNOPSIS
Returns coverage-commands.json paths for all coverage-enabled shard bundles.

.DESCRIPTION
Collects coverage files only from shards whose manifest enabled coverage, failing loudly if no coverage-enabled shard exists.
.PARAMETER Bundles
Array of loaded shard bundle objects from Read-ShardArtifactBundle.
#>
function Get-CoverageShardFileList {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [object[]]$Bundles
    )

    $covFiles = [System.Collections.Generic.List[string]]::new()
    foreach ($bundle in $Bundles) {
        if ($bundle.CoverageEnabled) {
            $covFiles.Add((Join-Path -Path $bundle.Dir -ChildPath 'coverage-commands.json'))
        }
    }
    if ($covFiles.Count -eq 0) {
        throw 'No coverage-enabled shard bundles were found to merge.'
    }
    return $covFiles.ToArray()
}

<#
.SYNOPSIS
Merges matrix CI shard artifact bundles, verifying complete inventory, test pass status, and coverage threshold.

.DESCRIPTION
Coordinates validation of the CI bundles and emits merged test results and coverage.
.PARAMETER ArtifactsRoot
Directory containing shard-0, shard-1, ... subdirectories.
.PARAMETER ExpectedShardCount
Expected total number of shards.
.PARAMETER ExpectedFiles
Expected list of tracked test files to verify against shard manifests.
.PARAMETER Root
Resolved repository root path.
.PARAMETER CoverageOutputPath
Destination path for merged JaCoCo coverage.xml.
.PARAMETER TestResultOutputPath
Destination path for merged JUnit XML.
.PARAMETER RecordTimingsPath
Optional path to write merged per-file test timings JSON.
.PARAMETER CoverageThreshold
Minimum required code coverage percentage.
.PARAMETER SkipCoverage
Skips command-level coverage aggregation and threshold enforcement when set.
#>
function Invoke-ShardArtifactMerge {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ArtifactsRoot,

        [Parameter(Mandatory)]
        [int]$ExpectedShardCount,

        [Parameter(Mandatory)]
        [string[]]$ExpectedFiles,

        [Parameter(Mandatory)]
        [string]$Root,

        [Parameter(Mandatory)]
        [string]$CoverageOutputPath,

        [Parameter(Mandatory)]
        [string]$TestResultOutputPath,

        [Parameter()]
        [string]$RecordTimingsPath = '',

        [Parameter()]
        [double]$CoverageThreshold = 100,

        [Parameter()]
        [switch]$SkipCoverage
    )

    $bundles = Read-ShardArtifactBundle `
        -ArtifactsRoot $ArtifactsRoot `
        -ExpectedShardCount $ExpectedShardCount `
        -ExpectedFiles $ExpectedFiles `
        -Root $Root

    $totalPassed = 0; $totalFailed = 0; $totalSkipped = 0; $totalNotRun = 0
    $maxDurationMs = [long]0
    $failedShards = [System.Collections.Generic.List[string]]::new()
    $junitFiles = [System.Collections.Generic.List[string]]::new()
    $timingFiles = [System.Collections.Generic.List[string]]::new()

    foreach ($b in $bundles) {
        $s = $b.Summary
        $totalPassed += [int]$s.PassedCount
        $totalFailed += [int]$s.FailedCount
        $totalSkipped += [int]$s.SkippedCount
        $totalNotRun += [int]$s.NotRunCount
        $maxDurationMs = [Math]::Max($maxDurationMs, [long]$s.DurationMs)
        Write-Information -MessageData ("Shard {0}: Result={1} Passed={2} Failed={3} Skipped={4} Files={5} Coverage={6} Duration={7:N2}s" -f $b.Index, $s.Result, $s.PassedCount, $s.FailedCount, $s.SkippedCount, $s.FilesExecuted, $b.CoverageEnabled, ($s.DurationMs / 1000.0)) -InformationAction Continue

        if ($s.Result -ne 'Passed' -or [int]$s.FailedCount -gt 0) {
            $failedShards.Add("Shard $($b.Index) failed ($($s.FailedCount) failed tests).")
        }
        $junitFiles.Add((Join-Path -Path $b.Dir -ChildPath 'junit.xml'))
        $timingFiles.Add((Join-Path -Path $b.Dir -ChildPath 'timings.json'))
    }

    Write-Information -MessageData "Merged tests: Passed=$totalPassed Failed=$totalFailed Skipped=$totalSkipped NotRun=$totalNotRun" -InformationAction Continue
    Merge-ShardJUnitXml -InputFiles @($junitFiles) -OutputPath $TestResultOutputPath

    if (-not [string]::IsNullOrWhiteSpace($RecordTimingsPath)) {
        Merge-ShardTimingFile -InputFiles @($timingFiles) -OutputPath $RecordTimingsPath
    }

    $covResult = $null
    if (-not $SkipCoverage) {
        $covFiles = @(Get-CoverageShardFileList -Bundles $bundles)
        $covResult = Export-ValidatedMergedCoverage `
            -CoverageFiles $covFiles `
            -Root $Root `
            -CoverageOutputPath $CoverageOutputPath `
            -CoverageThreshold $CoverageThreshold `
            -ElapsedMilliseconds $maxDurationMs
    }

    if ($failedShards.Count -gt 0) {
        throw ("One or more shards failed: " + ($failedShards -join '; '))
    }

    return [pscustomobject]@{
        PassedCount      = $totalPassed
        FailedCount      = $totalFailed
        SkippedCount     = $totalSkipped
        NotRunCount      = $totalNotRun
        CoveragePercent  = if ($covResult) { $covResult.CoveragePercent } else { $null }
        CommandsAnalyzed = if ($covResult) { $covResult.CommandsAnalyzed } else { 0 }
        CommandsExecuted = if ($covResult) { $covResult.CommandsExecuted } else { 0 }
    }
}

if ($MyInvocation.InvocationName -eq '.') {
    return
}

$resolvedRoot = (Resolve-Path -LiteralPath $RepositoryRoot).Path
if ([string]::IsNullOrWhiteSpace($CoverageOutputPath)) {
    $CoverageOutputPath = Join-Path -Path $resolvedRoot -ChildPath 'coverage.xml'
}
if ([string]::IsNullOrWhiteSpace($TestResultOutputPath)) {
    $TestResultOutputPath = Join-Path -Path $resolvedRoot -ChildPath 'testResults.xml'
}

if (-not [string]::IsNullOrWhiteSpace($WorkerManifestPath)) {
    $manifest = Get-Content -LiteralPath $WorkerManifestPath -Raw | ConvertFrom-Json
    $assignedFiles = @($manifest.Files)
    $workerSummary = Invoke-LocalShardWorker `
        -AssignedFiles $assignedFiles `
        -Root $resolvedRoot `
        -OutputDir $WorkerOutputDirectory `
        -EnableCoverage (-not $SkipCoverage) `
        -IncludeIntegrationTag ([bool]($IncludeIntegration -or $IntegrationOnly)) `
        -EnableShuffle ([bool]$Shuffle) `
        -ShuffleSeed $Seed
    if ($workerSummary.Result -ne 'Passed' -or $workerSummary.FailedCount -gt 0) {
        exit 1
    }
    return
}

$overallSw = [System.Diagnostics.Stopwatch]::StartNew()

$inventory = Get-TrackedTestInventory -Root $resolvedRoot
$targetFiles = if ($TestFiles.Count -gt 0) {
    @($TestFiles | ForEach-Object -Process { (Resolve-Path -LiteralPath $_).Path } | Select-Object -Unique)
} elseif ($IntegrationOnly) {
    @($inventory.IntegrationFiles)
} elseif ($IncludeIntegration) {
    @($inventory.UnitFiles) + @($inventory.IntegrationFiles)
} elseif ($TestPartition -eq 'Coverage') {
    @($inventory.CoverageUnitFiles)
} elseif ($TestPartition -eq 'Static') {
    @($inventory.StaticUnitFiles)
} else {
    @($inventory.UnitFiles)
}

if ($targetFiles.Count -eq 0) {
    throw 'Test inventory is empty; refusing to report an empty successful run.'
}

if (-not [string]::IsNullOrWhiteSpace($MergeShardArtifactsDirectory)) {
    Write-Output -InputObject "Merging $ShardCount shard artifact bundle(s) from '$MergeShardArtifactsDirectory' (expected files=$($targetFiles.Count))..."
    $null = Invoke-ShardArtifactMerge `
        -ArtifactsRoot $MergeShardArtifactsDirectory `
        -ExpectedShardCount $ShardCount `
        -ExpectedFiles $targetFiles `
        -Root $resolvedRoot `
        -CoverageOutputPath $CoverageOutputPath `
        -TestResultOutputPath $TestResultOutputPath `
        -RecordTimingsPath $RecordTimingsPath `
        -CoverageThreshold $CoverageThreshold `
        -SkipCoverage:$SkipCoverage
    $overallSw.Stop()
    Write-Output -InputObject ("Shard artifact merge completed in {0:N2}s" -f $overallSw.Elapsed.TotalSeconds)
    return
}

$effectiveSeed = $Seed
if ($Shuffle -and $effectiveSeed -eq 0) {
    $effectiveSeed = Get-Random -Minimum 1 -Maximum 2147483647
}

$timingsMap = Get-HistoricalTestTiming -Path $TimingsPath
$shards = Split-TestFilesIntoShard -Files $targetFiles -Count $ShardCount -Root $resolvedRoot -TimingsMap $timingsMap

Write-Output -InputObject "Test inventory: total tracked=$($inventory.AllFiles.Count) (unit=$($inventory.UnitFiles.Count), integration=$($inventory.IntegrationFiles.Count)); selected=$($targetFiles.Count); shards=$($shards.Count)"
if ($Shuffle) {
    $reproCmd = "pwsh -NoProfile -File ./scripts/Invoke-TestSuite.ps1 -Shuffle -Seed $effectiveSeed"
    if ($ShardCount -gt 1) {
        $reproCmd += " -ShardCount $ShardCount"
        if (-not $RunAllShardsInParallel) {
            $reproCmd += " -ShardIndex $ShardIndex"
        }
    }
    if ($RunAllShardsInParallel) {
        $reproCmd += ' -RunAllShardsInParallel'
    }
    Write-Output -InputObject "Randomized order enabled with seed=$effectiveSeed"
    Write-Output -InputObject "Reproduce locally: $reproCmd"
}

$workRoot = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ("bw-testrun-" + [System.Guid]::NewGuid().ToString('N'))
$null = New-Item -Path $workRoot -ItemType Directory -Force

$correctnessFailed = $false
$failureReasons = [System.Collections.Generic.List[string]]::new()

try {
    $shouldEnforceCoverage = (-not $SkipCoverage) -and (-not $IntegrationOnly)

    if (-not $RunAllShardsInParallel) {
        if ($ShardIndex -ge $shards.Count) {
            throw "Requested ShardIndex $ShardIndex is out of range for $($shards.Count) active shard(s)."
        }
        $shard = $shards[$ShardIndex]
        $shardDir = Join-Path -Path $workRoot -ChildPath "shard-$ShardIndex"
        $null = New-Item -Path $shardDir -ItemType Directory -Force

        $singleFailed = $false
        try {
            $null = Invoke-LocalShardWorker `
                -AssignedFiles @($shard.Files) `
                -Root $resolvedRoot `
                -OutputDir $shardDir `
                -EnableCoverage $shouldEnforceCoverage `
                -IncludeIntegrationTag ([bool]($IncludeIntegration -or $IntegrationOnly)) `
                -EnableShuffle ([bool]$Shuffle) `
                -ShuffleSeed ($effectiveSeed + $ShardIndex)
        } catch {
            $singleFailed = $true
            $failureReasons.Add($_.Exception.Message)
        }

        if (-not [string]::IsNullOrWhiteSpace($EmitShardArtifactsDirectory)) {
            Write-ShardArtifactBundle `
                -SourceDir $shardDir `
                -DestinationDir $EmitShardArtifactsDirectory `
                -ShardIndex $ShardIndex `
                -ShardCount $shards.Count `
                -AssignedFiles @($shard.Files) `
                -Root $resolvedRoot
        }

        if (Test-Path -LiteralPath (Join-Path -Path $shardDir -ChildPath 'junit.xml')) {
            Copy-Item -LiteralPath (Join-Path -Path $shardDir -ChildPath 'junit.xml') -Destination $TestResultOutputPath -Force
        }
        if ($shouldEnforceCoverage -and (Test-Path -LiteralPath (Join-Path -Path $shardDir -ChildPath 'coverage.xml'))) {
            Copy-Item -LiteralPath (Join-Path -Path $shardDir -ChildPath 'coverage.xml') -Destination $CoverageOutputPath -Force
        }
        if (-not [string]::IsNullOrWhiteSpace($RecordTimingsPath) -and (Test-Path -LiteralPath (Join-Path -Path $shardDir -ChildPath 'timings.json'))) {
            Copy-Item -LiteralPath (Join-Path -Path $shardDir -ChildPath 'timings.json') -Destination $RecordTimingsPath -Force
        }

        if ($singleFailed) {
            $correctnessFailed = $true
        } else {
            $summary = Get-Content -LiteralPath (Join-Path -Path $shardDir -ChildPath 'summary.json') -Raw | ConvertFrom-Json
            Write-Output -InputObject ("Shard {0}: Result={1} Passed={2} Failed={3} Skipped={4} Files={5} Duration={6:N2}s" -f $ShardIndex, $summary.Result, $summary.PassedCount, $summary.FailedCount, $summary.SkippedCount, $summary.FilesExecuted, ($summary.DurationMs / 1000.0))
            if ($summary.Result -ne 'Passed' -or $summary.FailedCount -gt 0) {
                $correctnessFailed = $true
                $failureReasons.Add("Shard $ShardIndex failed ($($summary.FailedCount) failed tests).")
            }
            if ($shouldEnforceCoverage -and $shards.Count -eq 1) {
                $cov = Merge-ShardCoverageData -InputFiles @((Join-Path -Path $shardDir -ChildPath 'coverage-commands.json'))
                Write-Output -InputObject ("Coverage: {0:N2}% ({1}/{2} analyzed commands)" -f $cov.CoveragePercent, $cov.CommandsExecuted, $cov.CommandsAnalyzed)
                if ($cov.CoveragePercent -lt $CoverageThreshold) {
                    $correctnessFailed = $true
                    $failureReasons.Add(("Coverage {0:N2}% is below required {1:N2}%." -f $cov.CoveragePercent, $CoverageThreshold))
                }
            }
        }
    } else {
        $pwshExe = (Get-Process -Id $PID).Path
        $workerLimit = if ($Workers -gt 0) { $Workers } else { [Environment]::ProcessorCount }
        $workerLimit = [Math]::Max(1, [Math]::Min($workerLimit, $shards.Count))
        Write-Output -InputObject "Running $($shards.Count) process-isolated shards with up to $workerLimit concurrent worker(s)..."

        $pending = [System.Collections.Generic.Queue[object]]::new()
        foreach ($s in $shards) { $pending.Enqueue($s) }

        $active = [System.Collections.Generic.List[object]]::new()
        $completed = [System.Collections.Generic.List[object]]::new()

        while ($pending.Count -gt 0 -or $active.Count -gt 0) {
            while ($pending.Count -gt 0 -and $active.Count -lt $workerLimit) {
                $s = $pending.Dequeue()
                $sDir = Join-Path -Path $workRoot -ChildPath "shard-$($s.Index)"
                $sTmp = Join-Path -Path $sDir -ChildPath 'tmp'
                $null = New-Item -Path $sTmp -ItemType Directory -Force
                $manifestPath = Join-Path -Path $sDir -ChildPath 'manifest.json'
                ConvertTo-Json -InputObject ([pscustomobject]@{ Files = @($s.Files) }) -Depth 3 | Set-Content -LiteralPath $manifestPath -Encoding utf8

                $argList = @(
                    '-NoProfile', '-NonInteractive', '-File', $PSCommandPath,
                    '-RepositoryRoot', $resolvedRoot,
                    '-WorkerOutputDirectory', $sDir,
                    '-WorkerManifestPath', $manifestPath
                )
                if (-not $shouldEnforceCoverage) { $argList += '-SkipCoverage' }
                if ($IncludeIntegration) { $argList += '-IncludeIntegration' }
                if ($IntegrationOnly) { $argList += '-IntegrationOnly' }
                if ($Shuffle) {
                    $argList += '-Shuffle'
                    $argList += '-Seed'
                    $argList += [string]($effectiveSeed + $s.Index)
                }

                $psi = [System.Diagnostics.ProcessStartInfo]::new()
                $psi.FileName = $pwshExe
                foreach ($arg in $argList) { $null = $psi.ArgumentList.Add($arg) }
                $psi.WorkingDirectory = $resolvedRoot
                $psi.UseShellExecute = $false
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $psi.Environment['TMPDIR'] = $sTmp
                $psi.Environment['TEMP'] = $sTmp
                $psi.Environment['TMP'] = $sTmp

                $proc = [System.Diagnostics.Process]::new()
                $proc.StartInfo = $psi
                $null = $proc.Start()
                $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
                $stderrTask = $proc.StandardError.ReadToEndAsync()

                $active.Add([pscustomobject]@{
                    Shard      = $s
                    Dir        = $sDir
                    Process    = $proc
                    StdoutTask = $stdoutTask
                    StderrTask = $stderrTask
                })
            }

            Start-Sleep -Milliseconds 100
            for ($i = $active.Count - 1; $i -ge 0; $i--) {
                $entry = $active[$i]
                if ($entry.Process.HasExited) {
                    $entry.Process.WaitForExit()
                    $completed.Add($entry)
                    $active.RemoveAt($i)
                }
            }
        }

        $totalPassed = 0
        $totalFailed = 0
        $totalSkipped = 0
        $totalNotRun = 0
        $junitFiles = [System.Collections.Generic.List[string]]::new()
        $covFiles = [System.Collections.Generic.List[string]]::new()
        $mergedTimings = [ordered]@{}

        foreach ($entry in ($completed | Sort-Object -Property { $_.Shard.Index })) {
            $stdout = $entry.StdoutTask.GetAwaiter().GetResult()
            $stderr = $entry.StderrTask.GetAwaiter().GetResult()
            $exitCode = $entry.Process.ExitCode
            $entry.Process.Dispose()

            $summaryPath = Join-Path -Path $entry.Dir -ChildPath 'summary.json'
            $summary = if (Test-Path -LiteralPath $summaryPath) {
                Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
            } else {
                $null
            }

            if ($summary) {
                $totalPassed += [int]$summary.PassedCount
                $totalFailed += [int]$summary.FailedCount
                $totalSkipped += [int]$summary.SkippedCount
                $totalNotRun += [int]$summary.NotRunCount
                Write-Output -InputObject ("Shard {0}: Result={1} Passed={2} Failed={3} Skipped={4} Files={5} Duration={6:N2}s" -f $entry.Shard.Index, $summary.Result, $summary.PassedCount, $summary.FailedCount, $summary.SkippedCount, $summary.FilesExecuted, ($summary.DurationMs / 1000.0))
            }

            if ($exitCode -ne 0 -or ($null -eq $summary) -or $summary.Result -ne 'Passed' -or $summary.FailedCount -gt 0) {
                $correctnessFailed = $true
                $failureReasons.Add("Shard $($entry.Shard.Index) failed with exit code $exitCode.")
                if (-not [string]::IsNullOrWhiteSpace($stdout)) { Write-Output -InputObject $stdout }
                if (-not [string]::IsNullOrWhiteSpace($stderr)) { Write-Output -InputObject $stderr }
            }

            $jFile = Join-Path -Path $entry.Dir -ChildPath 'junit.xml'
            if (Test-Path -LiteralPath $jFile) { $junitFiles.Add($jFile) }
            $cFile = Join-Path -Path $entry.Dir -ChildPath 'coverage-commands.json'
            if (Test-Path -LiteralPath $cFile) { $covFiles.Add($cFile) }
            $tFile = Join-Path -Path $entry.Dir -ChildPath 'timings.json'
            if (Test-Path -LiteralPath $tFile) {
                $tData = Get-Content -LiteralPath $tFile -Raw | ConvertFrom-Json
                foreach ($prop in $tData.PSObject.Properties) {
                    $mergedTimings[$prop.Name] = $prop.Value
                }
            }
        }

        Write-Output -InputObject "Merged tests: Passed=$totalPassed Failed=$totalFailed Skipped=$totalSkipped NotRun=$totalNotRun"

        if ($junitFiles.Count -eq $shards.Count) {
            Merge-ShardJUnitXml -InputFiles @($junitFiles) -OutputPath $TestResultOutputPath
        } elseif ($junitFiles.Count -gt 0) {
            Merge-ShardJUnitXml -InputFiles @($junitFiles) -OutputPath $TestResultOutputPath
            $correctnessFailed = $true
            $failureReasons.Add("Only $($junitFiles.Count) of $($shards.Count) shards produced JUnit XML.")
        }

        if (-not [string]::IsNullOrWhiteSpace($RecordTimingsPath)) {
            $sortedTimings = [ordered]@{}
            foreach ($k in ($mergedTimings.Keys | Sort-Object)) {
                $sortedTimings[$k] = $mergedTimings[$k]
            }
            ConvertTo-Json -InputObject $sortedTimings -Depth 3 | Set-Content -LiteralPath $RecordTimingsPath -Encoding utf8
        }

        if ($shouldEnforceCoverage) {
            if ($covFiles.Count -ne $shards.Count) {
                $correctnessFailed = $true
                $failureReasons.Add("Expected $($shards.Count) coverage shard files, found $($covFiles.Count).")
            } else {
                $cov = Merge-ShardCoverageData -InputFiles @($covFiles)
                Export-MergedJaCoCoXml `
                    -MergedCommands $cov.Commands `
                    -ReportRoot $resolvedRoot `
                    -OutputPath $CoverageOutputPath `
                    -ElapsedMilliseconds $overallSw.ElapsedMilliseconds
                Write-Output -InputObject ("Merged coverage: {0:N2}% ({1}/{2} analyzed commands)" -f $cov.CoveragePercent, $cov.CommandsExecuted, $cov.CommandsAnalyzed)
                if ($cov.CoveragePercent -lt $CoverageThreshold) {
                    $correctnessFailed = $true
                    $failureReasons.Add(("Merged coverage {0:N2}% is below required {1:N2}% ({2} missed commands)." -f $cov.CoveragePercent, $CoverageThreshold, $cov.CommandsMissed))
                    foreach ($mc in ($cov.MissedCommands | Select-Object -First 20)) {
                        Write-Output -InputObject "  MISSED: $($mc.File):$($mc.StartLine) ($($mc.Function)) $($mc.Command)"
                    }
                }
            }
        }
    }
} finally {
    if (Test-Path -LiteralPath $workRoot) {
        Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$overallSw.Stop()
$elapsedSeconds = [Math]::Round($overallSw.Elapsed.TotalSeconds, 2)
Write-Output -InputObject "Test suite completed in ${elapsedSeconds}s"

if ($correctnessFailed) {
    $detail = $failureReasons -join '; '
    throw "TEST SUITE FAILED: $detail"
}

if ($MaxDurationSeconds -gt 0 -and $overallSw.Elapsed.TotalSeconds -gt $MaxDurationSeconds) {
    throw "PERFORMANCE BUDGET EXCEEDED: Test suite took ${elapsedSeconds}s (budget: ${MaxDurationSeconds}s). Correctness passed."
}
