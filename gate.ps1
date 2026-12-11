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
Invokes shellcheck, actionlint, hadolint, ruff, and markdownlint-cli2 against matching tracked repository files whenever each binary is installed.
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
    $shFiles = @(git -C $RepositoryRoot -c core.quotepath=false ls-files --cached -- '*.sh' '.githooks/pre-commit' | ForEach-Object -Process { Join-Path -Path $RepositoryRoot -ChildPath $_ })
    if ($shFiles.Count -gt 0) {
        Invoke-ExternalLinterCommand -CommandName 'shellcheck' -Arguments $shFiles -FailureMessage 'shellcheck found issues in tracked shell scripts.' -StaticFailures $StaticFailures
    }
    Invoke-ExternalLinterCommand -CommandName 'actionlint' -Arguments @() -FailureMessage 'actionlint found workflow issues.' -StaticFailures $StaticFailures
    $dockerfilePath = Join-Path -Path $RepositoryRoot -ChildPath 'Docker/Dockerfile'
    if (Test-Path -LiteralPath $dockerfilePath) {
        Invoke-ExternalLinterCommand -CommandName 'hadolint' -Arguments @($dockerfilePath) -FailureMessage 'hadolint found Dockerfile issues.' -StaticFailures $StaticFailures
    }
    $pyFiles = @(git -C $RepositoryRoot -c core.quotepath=false ls-files --cached -- '*.py' | ForEach-Object -Process { Join-Path -Path $RepositoryRoot -ChildPath $_ })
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
Import-Module -Name './BridgeWatcher/BridgeWatcher.psd1' -Force
$config = New-PesterConfiguration -Hashtable (Import-PowerShellDataFile -Path './Tests/PesterConfiguration.psd1')
$config.TestResult.Enabled = $ExportTestResults.IsPresent
$r = Invoke-Pester -Configuration $config
$pesterSw.Stop()
Write-Output -InputObject ("Pester: {0:N2}s" -f $pesterSw.Elapsed.TotalSeconds)

if ($r.Result -ne 'Passed') { throw 'GATE FAILED: Tests did not pass.' }
if ($r.CodeCoverage.CoveragePercent -lt 100) { throw 'GATE FAILED: Coverage < 100%.' }

$totalSw.Stop()
Write-Output -InputObject ("Gate total: {0:N2}s" -f $totalSw.Elapsed.TotalSeconds)
Write-Output -InputObject 'GATE PASSED'
