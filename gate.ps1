[CmdletBinding()]
param([switch]$ExportTestResults)

$ErrorActionPreference = 'Stop'

$totalSw = [System.Diagnostics.Stopwatch]::StartNew()
Import-Module -Name Pester -MinimumVersion 5.0 -Force
Import-Module -Name ./Tests/Review/PowerShellStyle.psm1
$repoRoot = (Get-Location).Path
$paths = @(Get-TrackedPowerShellPath -RepositoryRoot $repoRoot)

Write-Output -InputObject 'Running PowerShell AST parse & manifest validation...'
$parseSw = [System.Diagnostics.Stopwatch]::StartNew()
$staticFailures = [System.Collections.Generic.List[string]]::new()
foreach ($path in $paths) {
    $file = Join-Path -Path $repoRoot -ChildPath $path
    $tokens = $null
    $parseErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors -and $parseErrors.Count -gt 0) {
        foreach ($err in $parseErrors) {
            $staticFailures.Add("Syntax error in ${path}:$($err.Extent.StartLineNumber): $($err.Message)")
        }
    }
}
try {
    $null = Test-ModuleManifest -Path './BridgeWatcher/BridgeWatcher.psd1' -ErrorAction Stop
} catch {
    $staticFailures.Add("Module manifest validation failed: $($_.Exception.Message)")
}
$parseSw.Stop()
Write-Output -InputObject ("Parse & manifest validation: {0:N2}s ({1} files)" -f $parseSw.Elapsed.TotalSeconds, $paths.Count)

Write-Output -InputObject 'Running PSScriptAnalyzer...'
$lintSw = [System.Diagnostics.Stopwatch]::StartNew()
$lint = @(Invoke-PowerShellPolicyLint -RepositoryRoot $repoRoot -Paths $paths)
$lintSw.Stop()
Write-Output -InputObject ("PSScriptAnalyzer: {0:N2}s" -f $lintSw.Elapsed.TotalSeconds)

if ($lint) {
    $lint | Format-Table -Property ScriptName, Line, Severity, RuleName, Message -Wrap
    $staticFailures.Add("PSScriptAnalyzer found $($lint.Count) issue(s).")
}

Write-Output -InputObject 'Running code comment ratchet check...'
$commentSw = [System.Diagnostics.Stopwatch]::StartNew()
$commentCheck = & ./scripts/Test-NoCodeComments.ps1 -RepositoryRoot . -PassThru
$commentSw.Stop()
Write-Output -InputObject ("Comment ratchet check: {0:N2}s ({1}/{2} ratcheted across {3} files)" -f $commentSw.Elapsed.TotalSeconds, $commentCheck.TotalComments, $commentCheck.RatchetTotal, $commentCheck.ScannedFileCount)
if (-not $commentCheck.Passed) {
    foreach ($v in $commentCheck.Violations) { $staticFailures.Add($v) }
}

<#
.SYNOPSIS
Executes one optional external linter binary if it is installed on PATH.
.DESCRIPTION
Looks up CommandName as an application on PATH, runs it with Arguments when present, and appends FailureMessage to StaticFailures on nonzero exit.
.PARAMETER CommandName
Executable name to look up on PATH.
.PARAMETER Arguments
Argument list to pass to the executable.
.PARAMETER FailureMessage
Message recorded in StaticFailures if the linter exits nonzero.
.PARAMETER StaticFailures
Mutable list collecting gate static failure messages.
#>
function Invoke-ExternalLinterCommand {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][string]$CommandName,
        [Parameter()][AllowEmptyCollection()][string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$FailureMessage,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$StaticFailures
    )
    $cmd = Get-Command -Name $CommandName -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $cmd) { return }
    & $cmd.Source @Arguments
    if ($LASTEXITCODE -ne 0) {
        $StaticFailures.Add($FailureMessage)
    }
}

<#
.SYNOPSIS
Runs optional non-PowerShell linters when available on PATH.
.DESCRIPTION
Invokes shellcheck, hadolint (with narrowly scoped --ignore DL3066 for Docker/Dockerfile USER appuser), ruff, and markdownlint-cli2 against matching tracked repository files whenever each binary is installed.
.PARAMETER RepositoryRoot
Absolute path to the repository root directory.
.PARAMETER StaticFailures
Mutable list collecting gate static failure messages.
#>
function Invoke-OptionalExternalLinter {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$StaticFailures
    )
    $shFiles = @(Get-TrackedGitPath -RepositoryRoot $RepositoryRoot -PathSpecs @('*.sh', '.githooks/pre-commit', '.githooks/pre-push') |
        ForEach-Object -Process { Join-Path -Path $RepositoryRoot -ChildPath $_ })
    if ($shFiles.Count -gt 0) {
        Invoke-ExternalLinterCommand -CommandName 'shellcheck' -Arguments $shFiles -FailureMessage 'shellcheck found issues in tracked shell scripts.' -StaticFailures $StaticFailures
    }
    $dockerfilePath = Join-Path -Path $RepositoryRoot -ChildPath 'Docker/Dockerfile'
    if (Test-Path -LiteralPath $dockerfilePath) {
        Invoke-ExternalLinterCommand -CommandName 'hadolint' -Arguments @('--ignore', 'DL3066', $dockerfilePath) -FailureMessage 'hadolint found Dockerfile issues.' -StaticFailures $StaticFailures
    }
    $pyFiles = @(Get-TrackedGitPath -RepositoryRoot $RepositoryRoot -PathSpecs @('*.py') |
        ForEach-Object -Process { Join-Path -Path $RepositoryRoot -ChildPath $_ })
    if ($pyFiles.Count -gt 0) {
        Invoke-ExternalLinterCommand -CommandName 'ruff' -Arguments (@('check') + $pyFiles) -FailureMessage 'ruff found Python issues.' -StaticFailures $StaticFailures
    }
    Invoke-ExternalLinterCommand -CommandName 'markdownlint-cli2' -Arguments @('README.md', 'CHANGELOG.md', 'docs/*.md', 'docs/cmdlets/*.md') -FailureMessage 'markdownlint-cli2 found Markdown lint issues.' -StaticFailures $StaticFailures
}

Write-Output -InputObject 'Running optional non-PowerShell linters (when installed)...'
Invoke-OptionalExternalLinter -RepositoryRoot $repoRoot -StaticFailures $staticFailures

if ($staticFailures.Count -gt 0) {
    foreach ($msg in $staticFailures) { Write-Output -InputObject $msg }
    throw 'GATE FAILED: Static checks failed.'
}

Write-Output -InputObject 'Running Pester...'
$pesterSw = [System.Diagnostics.Stopwatch]::StartNew()
. (Join-Path -Path $repoRoot -ChildPath 'scripts/Invoke-TestSuite.ps1')
$inventory = Get-TrackedTestInventory -Root $repoRoot
Import-Module -Name './BridgeWatcher/BridgeWatcher.psd1' -Force

$covConfigData = Import-PowerShellDataFile -LiteralPath './Tests/PesterConfiguration.psd1'
$junitFinalPath = $covConfigData.TestResult.OutputPath
$coverageJunitPath = $null
$staticJunitPath = $null
try {
    $covConfigData.Run.Path = @($inventory.CoverageUnitFiles | ForEach-Object -Process { [System.Management.Automation.WildcardPattern]::Escape($_) })
    $covConfigData.TestResult.Enabled = $ExportTestResults.IsPresent
    if ($ExportTestResults.IsPresent) {
        $coverageJunitPath = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('bw-gate-cov-' + [guid]::NewGuid().ToString('N') + '.xml')
        $covConfigData.TestResult.OutputPath = $coverageJunitPath
    }
    $covResult = Invoke-Pester -Configuration (New-PesterConfiguration -Hashtable $covConfigData)

    $staticConfigData = Import-PowerShellDataFile -LiteralPath './Tests/PesterConfiguration.psd1'
    $staticConfigData.Run.Path = @($inventory.StaticUnitFiles | ForEach-Object -Process { [System.Management.Automation.WildcardPattern]::Escape($_) })
    $staticConfigData.CodeCoverage.Enabled = $false
    $staticConfigData.TestResult.Enabled = $ExportTestResults.IsPresent
    if ($ExportTestResults.IsPresent) {
        $staticJunitPath = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('bw-gate-static-' + [guid]::NewGuid().ToString('N') + '.xml')
        $staticConfigData.TestResult.OutputPath = $staticJunitPath
    }
    $staticResult = Invoke-Pester -Configuration (New-PesterConfiguration -Hashtable $staticConfigData)

    if ($ExportTestResults.IsPresent) {
        Merge-ShardJUnitXml -InputFiles @($coverageJunitPath, $staticJunitPath) -OutputPath $junitFinalPath
    }
} finally {
    foreach ($tmpFile in @($coverageJunitPath, $staticJunitPath)) {
        if (-not [string]::IsNullOrWhiteSpace($tmpFile) -and (Test-Path -LiteralPath $tmpFile)) {
            Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
        }
    }
}
$pesterSw.Stop()
Write-Output -InputObject ("Pester: {0:N2}s" -f $pesterSw.Elapsed.TotalSeconds)

if ($covResult.Result -ne 'Passed' -or $staticResult.Result -ne 'Passed') { throw 'GATE FAILED: Tests did not pass.' }
if ($covResult.CodeCoverage.CoveragePercent -lt 100) { throw 'GATE FAILED: Coverage < 100%.' }

$totalSw.Stop()
Write-Output -InputObject ("Gate total: {0:N2}s" -f $totalSw.Elapsed.TotalSeconds)
Write-Output -InputObject 'GATE PASSED'
