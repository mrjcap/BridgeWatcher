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
Resolves a variable's splat identity in its execution scope.
.DESCRIPTION
Private and local writes bind here. Script writes bind here only at the root of the script.
.PARAMETER Variable
Variable read or written by the inspected command or assignment.
#>
function Get-CanonicalSplatIdentity {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][VariableExpressionAst]$Variable
    )
    $name = $Variable.VariablePath.UserPath.ToLowerInvariant()
    if ($Variable.VariablePath.IsScript -and $null -eq (Get-EnclosingExecutionScope -Node $Variable)) {
        return ($name -replace '^script:', '')
    }
    return ($name -replace '^(local|private):', '')
}

<#
.SYNOPSIS
Tests whether SplatIdentity is declared as a parameter on a FunctionDefinitionAst or ScriptBlockExpressionAst.
.DESCRIPTION
Prevents caller-scope dynamic variable inheritance when the function or scriptblock declares its own parameter with the same identity.
.PARAMETER ScopeAst
Enclosing FunctionDefinitionAst or ScriptBlockExpressionAst.
.PARAMETER SplatIdentity
Canonical scope-preserving splat identifier.
#>
function Test-ScopeDeclaresParameter {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][Ast]$ScopeAst,
        [Parameter(Mandatory)][string]$SplatIdentity
    )
    $allParams = @()
    if ($ScopeAst -is [FunctionDefinitionAst]) {
        $allParams += @($ScopeAst.Parameters)
        if ($null -ne $ScopeAst.Body.ParamBlock) { $allParams += @($ScopeAst.Body.ParamBlock.Parameters) }
    } elseif ($ScopeAst -is [ScriptBlockExpressionAst] -and $null -ne $ScopeAst.ScriptBlock.ParamBlock) {
        $allParams += @($ScopeAst.ScriptBlock.ParamBlock.Parameters)
    }
    foreach ($p in $allParams) {
        if ($null -ne $p -and (Get-CanonicalSplatIdentity -Variable $p.Name) -eq $SplatIdentity) {
            return $true
        }
    }
    return $false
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
Tests whether an unconditional exit precedes a node in a dot-sourced block.
.DESCRIPTION
Checks direct statements only. Returns inside deferred bodies and conditional branches do not end the block unconditionally.
.PARAMETER Block
Immediately executed scriptblock.
.PARAMETER Node
Candidate write or call.
#>
function Test-DotBlockExitBeforeNode {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][ScriptBlockExpressionAst]$Block,
        [Parameter(Mandatory)][Ast]$Node
    )
    foreach ($statement in $Block.ScriptBlock.EndBlock.Statements) {
        if ($statement.Extent.EndOffset -gt $Node.Extent.StartOffset) { break }
        if ($statement -is [ReturnStatementAst] -or $statement -is [ThrowStatementAst]) { return $true }
    }
    return $false
}

<#
.SYNOPSIS
Tests whether a node is deferred or unreachable after a dot-sourced block exits.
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
        if ($cursor -is [ScriptBlockExpressionAst]) {
            if (-not (Test-IsDotSourcedScriptBlock -ScriptBlockExpr $cursor)) { return $true }
            if (Test-DotBlockExitBeforeNode -Block $cursor -Node $Node) { return $true }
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
Optional root script AST fallback. Without it, top-level nodes return null.
#>
function Get-EnclosingExecutionScope {
    [CmdletBinding()]
    [OutputType([System.Management.Automation.Language.Ast])]
    param (
        [Parameter(Mandatory)][Ast]$Node,
        [Parameter()][Ast]$RootAst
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
.PARAMETER ForChild
Exclude private bindings when the reader runs in a child scope.
#>
function Get-LocalScopeAssignment {
    [CmdletBinding()]
    [OutputType([AssignmentStatementAst[]])]
    param (
        [Parameter(Mandatory)][Ast]$ScopeAst,
        [switch]$ForChild
    )
    $all = @($ScopeAst.FindAll({ param($n) $n -is [AssignmentStatementAst] }, $true) |
        Sort-Object -Property { $_.Extent.StartOffset })
    $local = [System.Collections.Generic.List[AssignmentStatementAst]]::new()
    foreach ($assign in $all) {
        if ($ForChild -and $assign.Left -is [VariableExpressionAst] -and $assign.Left.VariablePath.IsPrivate) { continue }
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
        return ((Test-AstDescendantOf -CandidateNode $StatementNode -AncestorNode $Ancestor.RhsPipeline) -and
            -not (Test-AstDescendantOf -CandidateNode $CommandNode -AncestorNode $Ancestor.RhsPipeline))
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
Reads the source of a Git-listed script for a review guardrail.
.DESCRIPTION
Uses native path semantics so a backslash in a Unix filename stays part of the name.
.PARAMETER RepositoryRoot
Filesystem directory of the checkout.
.PARAMETER RelativePath
Tracked filename returned by Git.
#>
function Get-ReviewFileContent {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [Parameter(Mandatory)][string]$RelativePath
    )

    return [IO.File]::ReadAllText([IO.Path]::Combine($RepositoryRoot, $RelativePath))
}

Export-ModuleMember -Function Test-ScopeDeclaresParameter, Get-UnqualifiedVariableName, Get-CanonicalSplatIdentity, Test-IsDotSourcedScriptBlock, Test-NodeInsideDeferredBody, Get-EnclosingExecutionScope, Get-LocalScopeAssignment, Test-AstDescendantOf, Test-StatementDominatesCommand, Get-ReviewFileContent
