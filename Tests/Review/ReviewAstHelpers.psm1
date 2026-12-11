using namespace System.Management.Automation.Language

<#
.SYNOPSIS
Strips PowerShell scope qualifiers (global:, script:, local:, private:) from a variable user path.
.DESCRIPTION
Normalizes scoped variable names such as local:ImageSrc or script:s to their unqualified variable name for consistent AST matching.
.PARAMETER UserPath
VariablePath.UserPath string from a VariableExpressionAst.
#>
function Get-UnqualifiedVariableName {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter()][AllowNull()][string]$UserPath
    )
    if ([string]::IsNullOrWhiteSpace($UserPath)) { return '' }
    return ($UserPath -replace '^(?:global|script|local|private):', '')
}

<#
.SYNOPSIS
Returns assignments directly inside ScopeAst, excluding nested FunctionDefinitionAst and deferred ScriptBlockExpressionAst bodies.
.DESCRIPTION
Prevents assignments inside unrelated nested functions or unexecuted deferred scriptblocks from contaminating enclosing scope tracking.
.PARAMETER ScopeAst
The enclosing function or root AST.
#>
function Get-LocalScopeAssignment {
    [CmdletBinding()]
    [OutputType([AssignmentStatementAst[]])]
    param (
        [Parameter(Mandatory)][Ast]$ScopeAst
    )
    $all = @($ScopeAst.FindAll({ param($n) $n -is [AssignmentStatementAst] }, $true) |
        Sort-Object -Property { $_.Extent.StartOffset })
    $local = [System.Collections.Generic.List[AssignmentStatementAst]]::new()
    foreach ($assign in $all) {
        if (-not (Test-NodeInsideDeferredBody -Node $assign -ScopeAst $ScopeAst)) {
            $local.Add($assign)
        }
    }
    return $local.ToArray()
}

<#
.SYNOPSIS
Tests whether a node sits inside a nested FunctionDefinitionAst or ScriptBlockExpressionAst below ScopeAst.
.DESCRIPTION
Walks Parent pointers from Node up to ScopeAst and returns true if any intermediate node is a nested function or deferred scriptblock.
.PARAMETER Node
AST node to check.
.PARAMETER ScopeAst
Boundary AST stopping parent traversal.
#>
function Test-NodeInsideDeferredBody {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][Ast]$Node,
        [Parameter(Mandatory)][Ast]$ScopeAst
    )
    $cursor = $Node.Parent
    while ($null -ne $cursor -and $cursor -ne $ScopeAst) {
        if ($cursor -is [FunctionDefinitionAst] -or $cursor -is [ScriptBlockExpressionAst]) {
            return $true
        }
        $cursor = $cursor.Parent
    }
    return $false
}

<#
.SYNOPSIS
Tests whether CandidateNode is the same as or a descendant of AncestorNode.
.DESCRIPTION
Walks Parent pointers from CandidateNode up to root to check exact AST containment.
.PARAMETER CandidateNode
Inner AST node to test.
.PARAMETER AncestorNode
Potential enclosing AST node.
#>
function Test-AstDescendantOf {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][Ast]$CandidateNode,
        [Parameter(Mandatory)][Ast]$AncestorNode
    )
    $cursor = $CandidateNode
    while ($null -ne $cursor) {
        if ($cursor -eq $AncestorNode) { return $true }
        $cursor = $cursor.Parent
    }
    return $false
}

<#
.SYNOPSIS
Tests whether a statement or invocation dominates CommandNode within ScopeAst.
.DESCRIPTION
Returns true only when every enclosing StatementBlockAst, conditional, loop, try/catch, or switch block between StatementNode and ScopeAst also encloses CommandNode, preventing opposite branches, catch/try exits, or skipped blocks from clearing prior unsafe state.
.PARAMETER StatementNode
Assignment or mutation AST preceding CommandNode.
.PARAMETER CommandNode
The invoking CommandAst being validated.
.PARAMETER ScopeAst
Enclosing function or root AST boundary.
#>
function Test-StatementDominatesCommand {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][Ast]$StatementNode,
        [Parameter(Mandatory)][Ast]$CommandNode,
        [Parameter(Mandatory)][Ast]$ScopeAst
    )
    $cursor = $StatementNode.Parent
    while ($null -ne $cursor -and $cursor -ne $ScopeAst) {
        $isBranchContainer = ($cursor -is [StatementBlockAst]) -or
            ($cursor -is [IfStatementAst]) -or
            ($cursor -is [SwitchStatementAst]) -or
            ($cursor -is [LoopStatementAst]) -or
            ($cursor -is [TryStatementAst]) -or
            ($cursor -is [CatchClauseAst]) -or
            ($cursor -is [ScriptBlockExpressionAst])
        if ($isBranchContainer -and -not (Test-AstDescendantOf -CandidateNode $CommandNode -AncestorNode $cursor)) {
            return $false
        }
        $cursor = $cursor.Parent
    }
    return $true
}

<#
.SYNOPSIS
Decodes NUL-delimited UTF-8 byte output strictly, throwing on invalid UTF-8 byte sequences.
.DESCRIPTION
Uses UTF8Encoding(false, true) so non-UTF8 filenames trigger a DecoderFallbackException instead of silently substituting replacement characters.
.PARAMETER RawBytes
Raw stdout bytes produced by git ls-files -z.
#>
function ConvertFrom-NulDelimitedUtf8Byte {
    [CmdletBinding()]
    [OutputType([string[]])]
    param (
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$RawBytes
    )
    if ($RawBytes.Length -eq 0) { return [string[]]@() }
    $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
    $decoded = $strictUtf8.GetString($RawBytes)
    return [string[]]@($decoded.Split([char]0, [System.StringSplitOptions]::RemoveEmptyEntries))
}

<#
.SYNOPSIS
Lists exact tracked Git paths using NUL-delimited strict UTF-8 output without C-quoting.
.DESCRIPTION
Invokes git ls-files -z --cached via ProcessStartInfo, reads raw stdout bytes, and decodes strictly as UTF-8 so invalid filename encodings fail closed.
.PARAMETER RepositoryRoot
Absolute repository root path.
#>
function Get-StrictTrackedGitPath {
    [CmdletBinding()]
    [OutputType([string[]])]
    param (
        [Parameter(Mandatory)][string]$RepositoryRoot
    )
    $start = [System.Diagnostics.ProcessStartInfo]::new('git')
    $start.WorkingDirectory = $RepositoryRoot
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    foreach ($arg in 'ls-files', '-z', '--cached') { $start.ArgumentList.Add($arg) }
    $proc = [System.Diagnostics.Process]::Start($start)
    $ms = [System.IO.MemoryStream]::new()
    try {
        $proc.StandardOutput.BaseStream.CopyTo($ms)
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) { throw 'git ls-files -z failed.' }
        $bytes = $ms.ToArray()
    } finally {
        $ms.Dispose()
        $proc.Dispose()
    }
    return [string[]]@(ConvertFrom-NulDelimitedUtf8Byte -RawBytes $bytes)
}

Export-ModuleMember -Function Get-UnqualifiedVariableName, Get-LocalScopeAssignment, Test-NodeInsideDeferredBody, Test-AstDescendantOf, Test-StatementDominatesCommand, ConvertFrom-NulDelimitedUtf8Byte, Get-StrictTrackedGitPath
