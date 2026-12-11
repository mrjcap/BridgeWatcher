[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$BaseTree,
    [Parameter(Mandatory)][string]$TargetTree
)

$ErrorActionPreference = 'Stop'
$namesByBlob = @{}

<#
.SYNOPSIS
Reads one Git blob as UTF-8 and returns its PowerShell function names.
.DESCRIPTION
Invokes git cat-file on a blob OID with strict UTF-8 decoding, parses its AST, and returns every FunctionDefinitionAst name.
.PARAMETER Tree
Git tree label for error reporting.
.PARAMETER Path
Repository-relative file path for error reporting.
.PARAMETER ObjectId
Git blob object identifier to read.
#>
function Read-GitBlobFunctionName {
    param(
        [Parameter(Mandatory)][string]$Tree,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ObjectId
    )

    $start = [Diagnostics.ProcessStartInfo]::new('git')
    $start.WorkingDirectory = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false, $true)
    foreach ($arg in 'cat-file', 'blob', $ObjectId) { $start.ArgumentList.Add($arg) }
    $process = [Diagnostics.Process]::Start($start)
    try {
        try {
            $source = $process.StandardOutput.ReadToEnd()
        } catch [Text.DecoderFallbackException] {
            throw "Cannot decode UTF-8 in ${Tree}:${Path}: $($_.Exception.Message)"
        }
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { throw "Cannot read ${Tree}:$Path" }
    } finally { $process.Dispose() }
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$errors)
    if ($errors.Count -gt 0) { throw "Cannot parse ${Tree}:${Path}: $($errors[0].Message)" }
    return @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object -MemberName Name)
}

<#
.SYNOPSIS
Counts exact function spellings in one BridgeWatcher Git tree.
.DESCRIPTION
Reads module blobs rather than working files. Reuses parsed blobs across trees.
.PARAMETER Tree
Git tree or commit to inspect from the repository root.
#>
function Get-ModuleFunctionCount {
    param([Parameter(Mandatory)][string]$Tree)

    $counts = [System.Collections.Generic.Dictionary[string, int]]::new([StringComparer]::Ordinal)
    $resolvedTree = git rev-parse --verify --end-of-options "${Tree}^{tree}" 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($resolvedTree)) { throw "Cannot enumerate Git tree $Tree" }
    $listing = (git ls-tree -rz --full-tree --end-of-options $resolvedTree -- BridgeWatcher) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw "Cannot enumerate Git tree $Tree" }
    foreach ($entry in $listing.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
        $header, $path = $entry -split "`t", 2
        if ($path -notmatch '\.(ps1|psm1)$') { continue }
        $mode, $type, $oid = $header -split ' '
        if ($type -ne 'blob' -or $mode -notin '100644', '100755') { throw "Not a regular module file: $path" }
        if (-not $namesByBlob.ContainsKey($oid)) {
            $namesByBlob[$oid] = Read-GitBlobFunctionName -Tree $Tree -Path $path -ObjectId $oid
        }
        foreach ($name in $namesByBlob[$oid]) { $counts[$name] = 1 + $counts[$name] }
    }
    return $counts
}

$before = Get-ModuleFunctionCount -Tree $BaseTree
$after = Get-ModuleFunctionCount -Tree $TargetTree
foreach ($name in $before.Keys) {
    $remaining = [int]$after[$name]
    if ($remaining -lt $before[$name]) {
        throw "Committed module function missing in $BaseTree -> ${TargetTree}: ${name}: $($before[$name]) -> $remaining"
    }
}
