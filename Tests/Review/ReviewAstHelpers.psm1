using namespace System.Management.Automation.Language

<#
.SYNOPSIS
Strips PowerShell scope qualifiers (global:, script:, local:, private:) from a variable user path.
.DESCRIPTION
Normalizes scoped variable names such as local:ImageSrc or script:ApiUrl to their unqualified variable name for untrusted-variable matching.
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
Normalizes a splat variable user path while preserving global:, script:, and private: scope identity.
.DESCRIPTION
Strips only the local: qualifier (which aliases an unqualified local variable) and lowercases the identifier so local $s never collides with $global:s or $script:s.
.PARAMETER UserPath
VariablePath.UserPath string from a VariableExpressionAst.
#>
function Get-CanonicalSplatIdentity {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter()][AllowNull()][string]$UserPath
    )
    if ([string]::IsNullOrWhiteSpace($UserPath)) { return '' }
    return (($UserPath -replace '^local:', '').ToLowerInvariant())
}

<#
.SYNOPSIS
Tests whether a ScriptBlockExpressionAst is immediately dot-sourced in the current scope.
.DESCRIPTION
Returns true when ScriptBlockExpr is the first CommandElement of a CommandAst with InvocationOperator equal to TokenKind::Dot (for example, . { $s = ... }).
.PARAMETER ScriptBlockExpr
ScriptBlockExpressionAst to inspect.
#>
function Test-IsDotSourcedScriptBlock {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][ScriptBlockExpressionAst]$ScriptBlockExpr
    )
    return (
        $ScriptBlockExpr.Parent -is [CommandAst] -and
        $ScriptBlockExpr.Parent.InvocationOperator -eq [TokenKind]::Dot -and
        $ScriptBlockExpr.Parent.CommandElements.Count -gt 0 -and
        $ScriptBlockExpr.Parent.CommandElements[0] -eq $ScriptBlockExpr
    )
}

<#
.SYNOPSIS
Tests whether a node sits inside a nested FunctionDefinitionAst or non-dot-sourced ScriptBlockExpressionAst below ScopeAst.
.DESCRIPTION
Walks Parent pointers from Node up to ScopeAst, excluding nested functions and deferred scriptblocks while allowing immediately dot-sourced scriptblocks (. { ... }).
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
        if ($cursor -is [FunctionDefinitionAst]) { return $true }
        if ($cursor -is [ScriptBlockExpressionAst] -and -not (Test-IsDotSourcedScriptBlock -ScriptBlockExpr $cursor)) {
            return $true
        }
        $cursor = $cursor.Parent
    }
    return $false
}

<#
.SYNOPSIS
Returns the nearest enclosing execution scope (FunctionDefinitionAst or non-dot-sourced ScriptBlockExpressionAst), or RootAst at top level.
.DESCRIPTION
Ensures commands inside scriptblocks such as & { $s = ...; Write-Warning @s } or ForEach-Object { $s = ...; Get-Content @s } inspect assignments in their own scriptblock while excluding unrelated deferred scriptblocks.
.PARAMETER Node
AST node to resolve scope for.
.PARAMETER RootAst
Root script AST fallback.
#>
function Get-EnclosingExecutionScope {
    [CmdletBinding()]
    [OutputType([System.Management.Automation.Language.Ast])]
    param (
        [Parameter(Mandatory)][Ast]$Node,
        [Parameter(Mandatory)][Ast]$RootAst
    )
    $cursor = $Node.Parent
    while ($null -ne $cursor -and $cursor -ne $RootAst) {
        if ($cursor -is [FunctionDefinitionAst]) { return $cursor }
        if ($cursor -is [ScriptBlockExpressionAst] -and -not (Test-IsDotSourcedScriptBlock -ScriptBlockExpr $cursor)) {
            return $cursor
        }
        $cursor = $cursor.Parent
    }
    return $RootAst
}

<#
.SYNOPSIS
Returns assignments directly inside ScopeAst, excluding nested FunctionDefinitionAst and deferred ScriptBlockExpressionAst bodies.
.DESCRIPTION
Includes top-level and immediately dot-sourced (. { ... }) assignments within ScopeAst while excluding unrelated nested functions and deferred scriptblocks.
.PARAMETER ScopeAst
The enclosing function, scriptblock, or root AST.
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
Tests whether a short-circuit or ternary expression ancestor may skip StatementNode before CommandNode executes.
.DESCRIPTION
Checks BinaryExpressionAst (-and/-or right operand), PipelineChainAst (rhs chain), and TernaryExpressionAst branches.
.PARAMETER Ancestor
Intermediate AST ancestor between StatementNode and ScopeAst.
.PARAMETER StatementNode
Assignment or mutation AST preceding CommandNode.
.PARAMETER CommandNode
The target CommandAst being evaluated.
#>
function Test-ExpressionAncestorPreventsDominance {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][Ast]$Ancestor,
        [Parameter(Mandatory)][Ast]$StatementNode,
        [Parameter(Mandatory)][Ast]$CommandNode
    )
    if ($Ancestor -is [BinaryExpressionAst] -and $Ancestor.Operator -in @([TokenKind]::And, [TokenKind]::Or)) {
        return ((Test-AstDescendantOf -CandidateNode $StatementNode -AncestorNode $Ancestor.Right) -and
            -not (Test-AstDescendantOf -CandidateNode $CommandNode -AncestorNode $Ancestor.Right))
    }
    if ($Ancestor -is [PipelineChainAst]) {
        return ((Test-AstDescendantOf -CandidateNode $StatementNode -AncestorNode $Ancestor.RhsPipelineChain) -and
            -not (Test-AstDescendantOf -CandidateNode $CommandNode -AncestorNode $Ancestor.RhsPipelineChain))
    }
    if ($Ancestor -is [TernaryExpressionAst]) {
        foreach ($branch in @($Ancestor.IfTrue, $Ancestor.IfFalse)) {
            if ((Test-AstDescendantOf -CandidateNode $StatementNode -AncestorNode $branch) -and
                -not (Test-AstDescendantOf -CandidateNode $CommandNode -AncestorNode $branch)) {
                return $true
            }
        }
    }
    return $false
}

<#
.SYNOPSIS
Tests whether Ancestor is a conditional/short-circuit or loop-iterator container that may skip StatementNode before CommandNode executes.
.DESCRIPTION
Rejects dominance when StatementNode sits inside a skippable short-circuit right operand, ternary branch, for-loop iterator before first body execution, or branch container excluding CommandNode.
.PARAMETER Ancestor
Intermediate AST ancestor between StatementNode and ScopeAst.
.PARAMETER StatementNode
Assignment or mutation AST preceding CommandNode.
.PARAMETER CommandNode
The target CommandAst being evaluated.
#>
function Test-AncestorPreventsDominance {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][Ast]$Ancestor,
        [Parameter(Mandatory)][Ast]$StatementNode,
        [Parameter(Mandatory)][Ast]$CommandNode
    )
    if ($Ancestor -is [ForStatementAst] -and $null -ne $Ancestor.Iterator -and $null -ne $Ancestor.Body) {
        if ((Test-AstDescendantOf -CandidateNode $StatementNode -AncestorNode $Ancestor.Iterator) -and
            (Test-AstDescendantOf -CandidateNode $CommandNode -AncestorNode $Ancestor.Body)) {
            return $true
        }
    }
    if (Test-ExpressionAncestorPreventsDominance -Ancestor $Ancestor -StatementNode $StatementNode -CommandNode $CommandNode) {
        return $true
    }
    $isBranch = ($Ancestor -is [StatementBlockAst]) -or ($Ancestor -is [IfStatementAst]) -or
        ($Ancestor -is [SwitchStatementAst]) -or ($Ancestor -is [LoopStatementAst]) -or
        ($Ancestor -is [TryStatementAst]) -or ($Ancestor -is [CatchClauseAst]) -or
        ($Ancestor -is [ScriptBlockExpressionAst] -and -not (Test-IsDotSourcedScriptBlock -ScriptBlockExpr $Ancestor))
    return ($isBranch -and -not (Test-AstDescendantOf -CandidateNode $CommandNode -AncestorNode $Ancestor))
}

<#
.SYNOPSIS
Tests whether a statement or invocation dominates CommandNode within ScopeAst.
.DESCRIPTION
Walks ancestors from StatementNode.Parent up to ScopeAst and returns false whenever any branch, try/catch, loop iterator, or short-circuit container could skip StatementNode on a path reaching CommandNode.
.PARAMETER StatementNode
Assignment or mutation AST preceding CommandNode.
.PARAMETER CommandNode
The invoking CommandAst being validated.
.PARAMETER ScopeAst
Enclosing function, scriptblock, or root AST boundary.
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
        if (Test-AncestorPreventsDominance -Ancestor $cursor -StatementNode $StatementNode -CommandNode $CommandNode) {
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
Invokes git ls-files -z --cached via ProcessStartInfo, reads raw stdout bytes, and decodes strictly as UTF-8 so invalid filename encodings fail closed and leading U+FEFF bytes are preserved.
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

Export-ModuleMember -Function Get-UnqualifiedVariableName, Get-CanonicalSplatIdentity, Test-IsDotSourcedScriptBlock, Test-NodeInsideDeferredBody, Get-EnclosingExecutionScope, Get-LocalScopeAssignment, Test-AstDescendantOf, Test-StatementDominatesCommand, ConvertFrom-NulDelimitedUtf8Byte, Get-StrictTrackedGitPath
