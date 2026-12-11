using namespace System.Management.Automation.Language

Describe -Name 'PowerShell Runtime Safety Guardrails (M3)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath

        <#
        .SYNOPSIS
        Unwraps single-expression pipelines, command expressions, and parentheses around an AST expression.
        .DESCRIPTION
        Returns the innermost unwrapped AST expression node for literal, boolean, and hashtable inspection.
        .PARAMETER Node
        AST node to unwrap.
        #>
        function Get-UnwrappedAstExpression {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.Ast])]
            param (
                [Parameter()][AllowNull()][Ast]$Node
            )
            $current = $Node
            while ($null -ne $current) {
                if ($current -is [PipelineAst] -and $current.PipelineElements.Count -eq 1 -and $current.PipelineElements[0] -is [CommandExpressionAst]) {
                    $current = $current.PipelineElements[0].Expression
                    continue
                }
                if ($current -is [CommandExpressionAst]) {
                    $current = $current.Expression
                    continue
                }
                if ($current -is [ParenExpressionAst]) {
                    $current = $current.Pipeline
                    continue
                }
                break
            }
            return $current
        }

        <#
        .SYNOPSIS
        Extracts a statically known string constant from a hashtable key, index, or argument AST.
        .DESCRIPTION
        Unwraps transparent expression containers and returns StringConstantExpressionAst.Value or $null.
        .PARAMETER KeyAst
        AST node representing a key or string argument.
        #>
        function Get-ConstantKeyString {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter()][AllowNull()][Ast]$KeyAst
            )
            $u = Get-UnwrappedAstExpression -Node $KeyAst
            if ($u -is [StringConstantExpressionAst]) { return $u.Value }
            return $null
        }

        <#
        .SYNOPSIS
        Tests whether an AST expression is an explicit boolean literal matching Expected ($true or $false).
        .DESCRIPTION
        Recognizes $true/$false VariableExpressionAst nodes and constant boolean values after unwrapping parentheses.
        .PARAMETER Node
        AST expression to inspect.
        .PARAMETER Expected
        Target boolean value ($true or $false).
        #>
        function Test-IsBoolLiteralAst {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter()][AllowNull()][Ast]$Node,
                [Parameter(Mandatory)][bool]$Expected
            )
            $u = Get-UnwrappedAstExpression -Node $Node
            if ($u -is [VariableExpressionAst]) {
                $targetName = if ($Expected) { 'true' } else { 'false' }
                return ($u.VariablePath.UserPath -eq $targetName)
            }
            if ($u -is [ConstantExpressionAst] -and $u.Value -is [bool]) {
                return ($u.Value -eq $Expected)
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether an AST expression is a proven numeric literal zero (0).
        .DESCRIPTION
        Rejects arithmetic expressions such as 0 + 5, variables, and strings while accepting literal 0 (including parenthesized (0)).
        .PARAMETER Node
        AST expression to inspect.
        #>
        function Test-IsZeroIntegerAst {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter()][AllowNull()][Ast]$Node
            )
            $u = Get-UnwrappedAstExpression -Node $Node
            if ($u -isnot [ConstantExpressionAst]) { return $false }
            if ($u.Value -is [int] -or $u.Value -is [long] -or $u.Value -is [double] -or $u.Value -is [decimal]) {
                return ($u.Value -eq 0)
            }
            return $false
        }

        <#
        .SYNOPSIS
        Collects top-level merged HashtableAst nodes from a splat assignment right-hand expression.
        .DESCRIPTION
        Follows HashtableAst and + BinaryExpressionAst merges without descending into nested value expressions.
        .PARAMETER Node
        Right-hand AST expression of a splat assignment.
        #>
        function Get-TopLevelHashtableNode {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.HashtableAst[]])]
            param (
                [Parameter()][AllowNull()][Ast]$Node
            )
            $u = Get-UnwrappedAstExpression -Node $Node
            if ($u -is [HashtableAst]) { return [HashtableAst[]]@($u) }
            if ($u -is [BinaryExpressionAst] -and $u.Operator -eq [TokenKind]::Plus) {
                $l = @(Get-TopLevelHashtableNode -Node $u.Left)
                $r = @(Get-TopLevelHashtableNode -Node $u.Right)
                return [HashtableAst[]]@($l + $r)
            }
            return [HashtableAst[]]@()
        }

        <#
        .SYNOPSIS
        Returns the last value AST assigned to KeyName inside top-level merged hashtables, or $null when absent.
        .DESCRIPTION
        Matches hashtable keys case-insensitively using statically known key constants.
        .PARAMETER RightAst
        Right-hand AST of a splat variable assignment.
        .PARAMETER KeyName
        Target hashtable key name to look up.
        #>
        function Get-HashtableEntryValueAst {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.Ast])]
            param (
                [Parameter(Mandatory)][Ast]$RightAst,
                [Parameter(Mandatory)][string]$KeyName
            )
            $valueAst = $null
            foreach ($table in @(Get-TopLevelHashtableNode -Node $RightAst)) {
                foreach ($pair in $table.KeyValuePairs) {
                    $k = Get-ConstantKeyString -KeyAst $pair.Item1
                    if ($null -ne $k -and $k -eq $KeyName) {
                        $valueAst = $pair.Item2
                    }
                }
            }
            return $valueAst
        }

        <#
        .SYNOPSIS
        Tests whether Candidate is the same as or a descendant of Ancestor.
        .DESCRIPTION
        Walks Parent pointers from Candidate to check exact AST containment.
        .PARAMETER Candidate
        Inner AST node.
        .PARAMETER Ancestor
        Potential enclosing AST node.
        #>
        function Test-AstNodeDescendantOf {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Candidate,
                [Parameter(Mandatory)][Ast]$Ancestor
            )
            $cursor = $Candidate
            while ($null -ne $cursor) {
                if ($cursor -eq $Ancestor) { return $true }
                $cursor = $cursor.Parent
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether a scriptblock expression is immediately dot-sourced (. { ... }) or invoked (& { ... }).
        .DESCRIPTION
        Identifies inline immediately-executed script blocks versus deferred callback script blocks.
        .PARAMETER ScriptBlockExpr
        ScriptBlockExpressionAst to inspect.
        .PARAMETER AllowCallOperator
        When true, treats both & { ... } and . { ... } as immediate; when false, only . { ... }.
        #>
        function Test-IsImmediateScriptBlock {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][ScriptBlockExpressionAst]$ScriptBlockExpr,
                [Parameter()][bool]$AllowCallOperator = $false
            )
            if ($ScriptBlockExpr.Parent -isnot [CommandAst]) { return $false }
            if ($ScriptBlockExpr.Parent.CommandElements.Count -eq 0 -or $ScriptBlockExpr.Parent.CommandElements[0] -ne $ScriptBlockExpr) {
                return $false
            }
            $op = $ScriptBlockExpr.Parent.InvocationOperator
            if ($AllowCallOperator) { return ($op -in @([TokenKind]::Dot, [TokenKind]::Ampersand)) }
            return ($op -eq [TokenKind]::Dot)
        }

        <#
        .SYNOPSIS
        Tests whether an intermediate AST container can skip StatementNode before TargetNode runs.
        .DESCRIPTION
        Rejects dominance across branches, loops, try/catch, for-loop iterators, short-circuit right operands, ternary branches, and deferred script blocks.
        .PARAMETER Ancestor
        Intermediate AST node between StatementNode and ScopeAst.
        .PARAMETER StatementNode
        Preceding assignment AST node.
        .PARAMETER TargetNode
        Target call or command AST node.
        #>
        function Test-ContainerSkipsStatement {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Ancestor,
                [Parameter(Mandatory)][Ast]$StatementNode,
                [Parameter(Mandatory)][Ast]$TargetNode
            )
            if ($Ancestor -is [BinaryExpressionAst] -and $Ancestor.Operator -in @([TokenKind]::And, [TokenKind]::Or)) {
                return ((Test-AstNodeDescendantOf -Candidate $StatementNode -Ancestor $Ancestor.Right) -and
                    -not (Test-AstNodeDescendantOf -Candidate $TargetNode -Ancestor $Ancestor.Right))
            }
            if ($Ancestor -is [PipelineChainAst]) {
                return ((Test-AstNodeDescendantOf -Candidate $StatementNode -Ancestor $Ancestor.RhsPipeline) -and
                    -not (Test-AstNodeDescendantOf -Candidate $TargetNode -Ancestor $Ancestor.RhsPipeline))
            }
            if ($Ancestor -is [TernaryExpressionAst]) {
                foreach ($br in @($Ancestor.IfTrue, $Ancestor.IfFalse)) {
                    if ((Test-AstNodeDescendantOf -Candidate $StatementNode -Ancestor $br) -and
                        -not (Test-AstNodeDescendantOf -Candidate $TargetNode -Ancestor $br)) {
                        return $true
                    }
                }
            }
            $isBranch = ($Ancestor -is [StatementBlockAst]) -or ($Ancestor -is [IfStatementAst]) -or
                ($Ancestor -is [SwitchStatementAst]) -or ($Ancestor -is [LoopStatementAst]) -or
                ($Ancestor -is [TryStatementAst]) -or ($Ancestor -is [CatchClauseAst]) -or
                ($Ancestor -is [ScriptBlockExpressionAst] -and -not (Test-IsImmediateScriptBlock -ScriptBlockExpr $Ancestor))
            return ($isBranch -and -not (Test-AstNodeDescendantOf -Candidate $TargetNode -Ancestor $Ancestor))
        }

        <#
        .SYNOPSIS
        Tests whether StatementNode executes on every path reaching TargetNode within ScopeAst.
        .DESCRIPTION
        Walks ancestors from StatementNode.Parent up to ScopeAst and returns false if any skippable container could bypass StatementNode.
        .PARAMETER StatementNode
        Preceding assignment AST node.
        .PARAMETER TargetNode
        Target command or call AST node.
        .PARAMETER ScopeAst
        Enclosing function or root AST boundary.
        #>
        function Test-StatementDominatesTarget {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$StatementNode,
                [Parameter(Mandatory)][Ast]$TargetNode,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $cursor = $StatementNode.Parent
            while ($null -ne $cursor -and $cursor -ne $ScopeAst) {
                if (Test-ContainerSkipsStatement -Ancestor $cursor -StatementNode $StatementNode -TargetNode $TargetNode) {
                    return $false
                }
                $cursor = $cursor.Parent
            }
            return $true
        }

        <#
        .SYNOPSIS
        Tests whether an equality/inequality comparison against $true or $false implies PredicateCheck holds.
        .DESCRIPTION
        Accepts ($expr -eq $true), ($true -eq $expr), ($expr -ne $false), and ($false -ne $expr) while rejecting negated comparisons.
        .PARAMETER Node
        BinaryExpressionAst comparison node.
        .PARAMETER PredicateCheck
        ScriptBlock checking whether a leaf AST node satisfies the positive predicate.
        #>
        function Test-ComparisonImpliesPositive {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][BinaryExpressionAst]$Node,
                [Parameter(Mandatory)][scriptblock]$PredicateCheck
            )
            if ($Node.Operator -in @([TokenKind]::Ieq, [TokenKind]::Ceq)) {
                if (Test-IsBoolLiteralAst -Node $Node.Right -Expected $true) { return (Test-ExprImpliesPositive -Node $Node.Left -PredicateCheck $PredicateCheck) }
                if (Test-IsBoolLiteralAst -Node $Node.Left -Expected $true) { return (Test-ExprImpliesPositive -Node $Node.Right -PredicateCheck $PredicateCheck) }
            }
            if ($Node.Operator -in @([TokenKind]::Ine, [TokenKind]::Cne)) {
                if (Test-IsBoolLiteralAst -Node $Node.Right -Expected $false) { return (Test-ExprImpliesPositive -Node $Node.Left -PredicateCheck $PredicateCheck) }
                if (Test-IsBoolLiteralAst -Node $Node.Left -Expected $false) { return (Test-ExprImpliesPositive -Node $Node.Right -PredicateCheck $PredicateCheck) }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether a boolean condition expression evaluating to true guarantees PredicateCheck holds.
        .DESCRIPTION
        Supports conjunction (-and requires either side), disjunction (-or requires both sides), explicit boolean comparisons (-eq $true / -ne $false), and rejects negated conditions (-not / ! / -eq $false).
        .PARAMETER Node
        Condition AST expression.
        .PARAMETER PredicateCheck
        ScriptBlock accepting an unwrapped leaf AST node and returning true when it directly satisfies the positive predicate.
        #>
        function Test-ExprImpliesPositive {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter()][AllowNull()][Ast]$Node,
                [Parameter(Mandatory)][scriptblock]$PredicateCheck
            )
            $u = Get-UnwrappedAstExpression -Node $Node
            if ($null -eq $u) { return $false }
            if (& $PredicateCheck $u) { return $true }
            if ($u -isnot [BinaryExpressionAst]) { return $false }
            if ($u.Operator -eq [TokenKind]::And) {
                return ((Test-ExprImpliesPositive -Node $u.Left -PredicateCheck $PredicateCheck) -or
                    (Test-ExprImpliesPositive -Node $u.Right -PredicateCheck $PredicateCheck))
            }
            if ($u.Operator -eq [TokenKind]::Or) {
                return ((Test-ExprImpliesPositive -Node $u.Left -PredicateCheck $PredicateCheck) -and
                    (Test-ExprImpliesPositive -Node $u.Right -PredicateCheck $PredicateCheck))
            }
            return (Test-ComparisonImpliesPositive -Node $u -PredicateCheck $PredicateCheck)
        }

        <#
        .SYNOPSIS
        Tests whether TargetNode sits inside an enclosing IfStatementAst clause below BoundaryAst whose condition positively satisfies PredicateCheck.
        .DESCRIPTION
        Shared positive-guard lookup used by both capability-probe validation (M3a) and File.Replace finally-block backup deletion checks (M3f).
        .PARAMETER TargetNode
        AST node that must be guarded by an enclosing if clause.
        .PARAMETER BoundaryAst
        Enclosing boundary AST stopping ancestor traversal.
        .PARAMETER PredicateCheck
        ScriptBlock checking whether a leaf AST node satisfies the positive predicate.
        #>
        function Test-TargetInsidePositiveIfBranch {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$TargetNode,
                [Parameter(Mandatory)][Ast]$BoundaryAst,
                [Parameter(Mandatory)][scriptblock]$PredicateCheck
            )
            $cursor = $TargetNode.Parent
            while ($null -ne $cursor -and $cursor -ne $BoundaryAst) {
                if ($cursor -is [IfStatementAst]) {
                    foreach ($clause in $cursor.Clauses) {
                        $body = $clause.Item2
                        $inClause = ($body.Extent.StartOffset -le $TargetNode.Extent.StartOffset) -and ($TargetNode.Extent.EndOffset -le $body.Extent.EndOffset)
                        if ($inClause -and (Test-ExprImpliesPositive -Node $clause.Item1 -PredicateCheck $PredicateCheck)) {
                            return $true
                        }
                    }
                }
                $cursor = $cursor.Parent
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether a node sits inside a nested FunctionDefinitionAst or non-dot-sourced ScriptBlockExpressionAst below ScopeAst.
        .DESCRIPTION
        Excludes assignments inside unrelated nested functions and deferred script blocks while keeping immediately dot-sourced blocks.
        .PARAMETER Node
        AST node to check.
        .PARAMETER ScopeAst
        Enclosing function or root AST boundary.
        #>
        function Test-InNestedDeferredScope {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $cursor = $Node.Parent
            while ($null -ne $cursor -and $cursor -ne $ScopeAst) {
                if ($cursor -is [FunctionDefinitionAst]) { return $true }
                if ($cursor -is [ScriptBlockExpressionAst] -and -not (Test-IsImmediateScriptBlock -ScriptBlockExpr $cursor)) {
                    return $true
                }
                $cursor = $cursor.Parent
            }
            return $false
        }

        <#
        .SYNOPSIS
        Returns assignments directly inside ScopeAst, excluding nested FunctionDefinitionAst and deferred ScriptBlockExpressionAst bodies.
        .DESCRIPTION
        Filters AssignmentStatementAst nodes ordered by source offset so unrelated nested functions or deferred callbacks cannot satisfy outer scope checks.
        .PARAMETER ScopeAst
        The enclosing function or root AST to inspect.
        #>
        function Get-LocalScopeAssignment {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.AssignmentStatementAst[]])]
            param (
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $all = @($ScopeAst.FindAll({ param($n) $n -is [AssignmentStatementAst] }, $true) |
                Sort-Object -Property { $_.Extent.StartOffset })
            $local = [System.Collections.Generic.List[AssignmentStatementAst]]::new()
            foreach ($assign in $all) {
                if (-not (Test-InNestedDeferredScope -Node $assign -ScopeAst $ScopeAst)) {
                    $local.Add($assign)
                }
            }
            return $local.ToArray()
        }

        <#
        .SYNOPSIS
        Resolves the enclosing FunctionDefinitionAst for a node or falls back to the root AST.
        .DESCRIPTION
        Walks Parent references to find the innermost FunctionDefinitionAst containing Node.
        .PARAMETER Node
        AST node whose scope is needed.
        .PARAMETER RootAst
        Root AST used when Node is top-level.
        #>
        function Get-EnclosingFunctionOrRoot {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.Ast])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][Ast]$RootAst
            )
            $cursor = $Node.Parent
            while ($null -ne $cursor -and $cursor -isnot [FunctionDefinitionAst]) {
                $cursor = $cursor.Parent
            }
            if ($null -ne $cursor) { return $cursor }
            return $RootAst
        }

        <#
        .SYNOPSIS
        Tests whether an assignment target writes KeyName on SplatName via index or member syntax.
        .DESCRIPTION
        Matches $splat['KeyName'] and $splat.KeyName assignments accurately using AST key extraction.
        .PARAMETER LeftAst
        Left-hand AST of an AssignmentStatementAst.
        .PARAMETER SplatName
        Target splat variable user path.
        .PARAMETER KeyName
        Hashtable key name to match.
        #>
        function Test-IsSplatKeyTarget {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$LeftAst,
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][string]$KeyName
            )
            if ($LeftAst -is [IndexExpressionAst] -and $LeftAst.Target -is [VariableExpressionAst] -and
                $LeftAst.Target.VariablePath.UserPath -eq $SplatName) {
                return ((Get-ConstantKeyString -KeyAst $LeftAst.Index) -eq $KeyName)
            }
            if ($LeftAst -is [MemberExpressionAst] -and $LeftAst.Expression -is [VariableExpressionAst] -and
                $LeftAst.Expression.VariablePath.UserPath -eq $SplatName -and
                $LeftAst.Member -is [StringConstantExpressionAst]) {
                return ($LeftAst.Member.Value -eq $KeyName)
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether a splat variable effectively sets NoEnumerate = $true before CallOffset in ScopeAst.
        .DESCRIPTION
        Reads top-level hashtable entries and later indexed or member writes from the AST, requiring an explicit true value rather than NoEnumerate = $false.
        .PARAMETER SplatName
        Splatted variable user path.
        .PARAMETER CallOffset
        Start offset of the ConvertFrom-Json call.
        .PARAMETER ScopeAst
        Enclosing function or root AST.
        #>
        function Test-SplatEnablesNoEnumerate {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][int]$CallOffset,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $effective = $false
            foreach ($a in @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)) {
                if ($a.Extent.StartOffset -ge $CallOffset) { break }
                if ($a.Left -is [VariableExpressionAst] -and $a.Left.VariablePath.UserPath -eq $SplatName) {
                    $valAst = Get-HashtableEntryValueAst -RightAst $a.Right -KeyName 'NoEnumerate'
                    $effective = ($null -ne $valAst) -and (Test-IsBoolLiteralAst -Node $valAst -Expected $true)
                } elseif (Test-IsSplatKeyTarget -LeftAst $a.Left -SplatName $SplatName -KeyName 'NoEnumerate') {
                    $effective = ($a.Operator -eq [TokenKind]::Equals) -and (Test-IsBoolLiteralAst -Node $a.Right -Expected $true)
                }
            }
            return $effective
        }

        <#
        .SYNOPSIS
        Tests whether a ConvertFrom-Json call enables NoEnumerate directly or via an effective splat hashtable.
        .DESCRIPTION
        Accepts bare -NoEnumerate, -NoEnumerate:$true, and splatted NoEnumerate = $true while rejecting -NoEnumerate:$false and splatted NoEnumerate = $false.
        .PARAMETER Call
        The ConvertFrom-Json CommandAst.
        .PARAMETER ScopeAst
        The enclosing function or root AST.
        #>
        function Test-JsonCallUsesNoEnumerate {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][CommandAst]$Call,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            foreach ($el in $Call.CommandElements) {
                if ($el -is [CommandParameterAst] -and $el.ParameterName -eq 'NoEnumerate') {
                    return (($null -eq $el.Argument) -or (Test-IsBoolLiteralAst -Node $el.Argument -Expected $true))
                }
                if ($el -is [VariableExpressionAst] -and $el.Splatted) {
                    if (Test-SplatEnablesNoEnumerate -SplatName $el.VariablePath.UserPath -CallOffset $Call.Extent.StartOffset -ScopeAst $ScopeAst) {
                        return $true
                    }
                }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether an AST node is a direct Parameters.ContainsKey('NoEnumerate') capability probe call.
        .DESCRIPTION
        Matches InvokeMemberExpressionAst calling ContainsKey('NoEnumerate') on a .Parameters member expression.
        .PARAMETER Node
        Unwrapped AST expression node.
        #>
        function Test-IsNoEnumerateProbeNode {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Node
            )
            if ($Node -isnot [InvokeMemberExpressionAst]) { return $false }
            if ($Node.Member -isnot [StringConstantExpressionAst] -or $Node.Member.Value -ne 'ContainsKey') { return $false }
            if ($null -eq $Node.Arguments -or $Node.Arguments.Count -ne 1) { return $false }
            if ((Get-ConstantKeyString -KeyAst $Node.Arguments[0]) -ne 'NoEnumerate') { return $false }
            return ($Node.Expression -is [MemberExpressionAst] -and
                $Node.Expression.Member -is [StringConstantExpressionAst] -and
                $Node.Expression.Member.Value -eq 'Parameters')
        }

        <#
        .SYNOPSIS
        Collects local variable names whose current value at Call provably derives from a NoEnumerate capability probe.
        .DESCRIPTION
        Adds variables on dominating positive probe assignments and removes them if later overwritten with any non-probe expression.
        .PARAMETER Call
        The ConvertFrom-Json CommandAst.
        .PARAMETER ScopeAst
        The enclosing function or root AST.
        #>
        function Get-ValidNoEnumerateProbeVarSet {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][CommandAst]$Call,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $probeVars = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $probePredicate = {
                param($n)
                (Test-IsNoEnumerateProbeNode -Node $n) -or
                ($n -is [VariableExpressionAst] -and $probeVars.Contains($n.VariablePath.UserPath))
            }
            foreach ($assign in @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)) {
                if ($assign.Extent.StartOffset -ge $Call.Extent.StartOffset) { break }
                if ($assign.Left -isnot [VariableExpressionAst]) { continue }
                $vName = $assign.Left.VariablePath.UserPath
                $isProbeAssign = ($assign.Operator -eq [TokenKind]::Equals) -and
                    (Test-StatementDominatesTarget -StatementNode $assign -TargetNode $Call -ScopeAst $ScopeAst) -and
                    (Test-ExprImpliesPositive -Node $assign.Right -PredicateCheck $probePredicate)
                if ($isProbeAssign) { $null = $probeVars.Add($vName) } else { $null = $probeVars.Remove($vName) }
            }
            return [string[]]@($probeVars)
        }

        <#
        .SYNOPSIS
        Tests whether a ConvertFrom-Json -NoEnumerate call is protected by an enclosing positive capability probe.
        .DESCRIPTION
        Resolves active probe-derived variables at Call and verifies an enclosing IfStatementAst clause positively implies Parameters.ContainsKey('NoEnumerate').
        .PARAMETER Call
        The ConvertFrom-Json CommandAst.
        .PARAMETER ScopeAst
        The enclosing function or root AST.
        #>
        function Test-JsonNoEnumerateProtectedByProbe {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][CommandAst]$Call,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $probeVars = @(Get-ValidNoEnumerateProbeVarSet -Call $Call -ScopeAst $ScopeAst)
            $probePredicate = {
                param($n)
                (Test-IsNoEnumerateProbeNode -Node $n) -or
                ($n -is [VariableExpressionAst] -and ($n.VariablePath.UserPath -in $probeVars))
            }
            return (Test-TargetInsidePositiveIfBranch -TargetNode $Call -BoundaryAst $ScopeAst -PredicateCheck $probePredicate)
        }

        <#
        .SYNOPSIS
        Inspects ConvertFrom-Json calls for root container preservation and PS 6.2 compatibility guards.
        .DESCRIPTION
        Verifies New-BridgeConfiguration executes ConvertFrom-Json with enabled NoEnumerate support, and requires a positive enclosing Parameters.ContainsKey('NoEnumerate') guard on direct -NoEnumerate calls when RequireLegacyProbe is enabled.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        .PARAMETER RequireLegacyProbe
        When true, requires an enclosing capability probe for direct -NoEnumerate calls.
        #>
        function Get-ConvertFromJsonSafetyViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path,
                [Parameter()][bool]$RequireLegacyProbe = $false
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $calls = @($Ast.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -eq 'ConvertFrom-Json'
            }, $true))
            $anyCallHasNoEnum = $false
            foreach ($call in $calls) {
                $scope = Get-EnclosingFunctionOrRoot -Node $call -RootAst $Ast
                $usesDirectNoEnum = @($call.CommandElements | Where-Object -FilterScript {
                    $_ -is [CommandParameterAst] -and $_.ParameterName -eq 'NoEnumerate'
                }).Count -gt 0
                if (Test-JsonCallUsesNoEnumerate -Call $call -ScopeAst $scope) {
                    $anyCallHasNoEnum = $true
                }
                if ($RequireLegacyProbe -and $usesDirectNoEnum -and -not (Test-JsonNoEnumerateProtectedByProbe -Call $call -ScopeAst $scope)) {
                    $violations.Add("${Path}:$($call.Extent.StartLineNumber) [M3a] ConvertFrom-Json uses -NoEnumerate without an enclosing Parameters.ContainsKey('NoEnumerate') guard.")
                }
            }
            if ($Path -like '*New-BridgeConfiguration.ps1' -and $calls.Count -gt 0 -and -not $anyCallHasNoEnum) {
                $violations.Add("${Path}:1 [M3a] New-BridgeConfiguration.ps1 must invoke ConvertFrom-Json with executable NoEnumerate support.")
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Tests whether a single Select-Object CommandAst limits pipeline output to at most one item.
        .DESCRIPTION
        Verifies -First is the integer literal 1 and that multi-item selectors (-Last, -Index) are absent.
        .PARAMETER SelectCmd
        Select-Object CommandAst to inspect.
        #>
        function Test-SelectCommandLimitsToOne {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][CommandAst]$SelectCmd
            )
            $hasFirstOne = $false
            for ($i = 1; $i -lt $SelectCmd.CommandElements.Count; $i++) {
                $el = $SelectCmd.CommandElements[$i]
                if ($el -isnot [CommandParameterAst]) { continue }
                if ($el.ParameterName -in @('Last', 'Index')) { return $false }
                if ($el.ParameterName -ne 'First') { continue }
                $arg = if ($null -ne $el.Argument) { $el.Argument } elseif (($i + 1) -lt $SelectCmd.CommandElements.Count) { $SelectCmd.CommandElements[$i + 1] } else { $null }
                if ($arg -is [ConstantExpressionAst] -and "$($arg.Value)" -eq '1') { $hasFirstOne = $true }
            }
            return $hasFirstOne
        }

        <#
        .SYNOPSIS
        Checks whether a pipeline expression collapses results to at most one item using Select-Object -First 1 without multi-item selectors.
        .DESCRIPTION
        Inspects Select-Object CommandAst elements to confirm -First is the integer literal 1 and rejects combined selectors such as -Last or -Index that can emit more than one object.
        .PARAMETER Expression
        The receiver expression AST of a member access.
        #>
        function Test-ExpressionHasSelectFirstOne {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Expression
            )
            $selects = @($Expression.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -in @('Select-Object', 'select')
            }, $false))
            foreach ($sel in $selects) {
                if (Test-SelectCommandLimitsToOne -SelectCmd $sel) { return $true }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether an IndexExpressionAst selects at most one scalar element rather than an array slice or range.
        .DESCRIPTION
        Accepts a single constant integer index (including negative indices such as [-1]) while rejecting array slices ([0,1]), ranges ([0..1]), and dynamic index expressions.
        .PARAMETER IndexExpr
        IndexExpressionAst receiver being inspected.
        #>
        function Test-IsScalarIndexExpression {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][IndexExpressionAst]$IndexExpr
            )
            $idx = Get-UnwrappedAstExpression -Node $IndexExpr.Index
            if ($idx -is [UnaryExpressionAst] -and $idx.TokenKind -eq [TokenKind]::Minus) {
                $idx = Get-UnwrappedAstExpression -Node $idx.Child
            }
            return ($idx -is [ConstantExpressionAst] -and ($idx.Value -is [int] -or $idx.Value -is [long]))
        }

        <#
        .SYNOPSIS
        Finds unsafe member access directly on Get-Command results without collapsing multiple matches.
        .DESCRIPTION
        Flags expressions accessing .Source, .Path, or .Definition on a Get-Command subexpression unless the pipeline collapses matches with scalar Select-Object -First 1 or single-item indexing.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-CommandArrayPropertyViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $members = @($Ast.FindAll({
                param($n)
                $n -is [MemberExpressionAst] -and
                $n.Member -is [StringConstantExpressionAst] -and
                $n.Member.Value -in @('Source', 'Path', 'Definition')
            }, $true))
            foreach ($member in $members) {
                $expr = $member.Expression
                $getCmds = @($expr.FindAll({
                    param($n)
                    $n -is [CommandAst] -and $n.GetCommandName() -eq 'Get-Command'
                }, $false))
                if ($getCmds.Count -eq 0) { continue }
                $hasScalarIndex = ($expr -is [IndexExpressionAst]) -and (Test-IsScalarIndexExpression -IndexExpr $expr)
                $hasCollapse = $hasScalarIndex -or (Test-ExpressionHasSelectFirstOne -Expression $expr)
                if (-not $hasCollapse) {
                    $violations.Add("${Path}:$($member.Extent.StartLineNumber) [M3b] Direct .$($member.Member.Value) access on Get-Command without Select-Object -First 1 or scalar indexing.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Finds piped Write-Error invocations missing explicit -ErrorRecord.
        .DESCRIPTION
        Flags PipelineAst nodes where Write-Error appears after the first pipeline element without an explicit -ErrorRecord parameter.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-PipedWriteErrorViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $pipelines = @($Ast.FindAll({ param($n) $n -is [PipelineAst] -and $n.PipelineElements.Count -gt 1 }, $true))
            foreach ($pipeline in $pipelines) {
                for ($i = 1; $i -lt $pipeline.PipelineElements.Count; $i++) {
                    $cmd = $pipeline.PipelineElements[$i]
                    if ($cmd -isnot [CommandAst] -or $cmd.GetCommandName() -ne 'Write-Error') { continue }
                    $hasErrorRecord = @($cmd.CommandElements | Where-Object -FilterScript {
                        $_ -is [CommandParameterAst] -and $_.ParameterName -eq 'ErrorRecord'
                    }).Count -gt 0
                    if (-not $hasErrorRecord) {
                        $violations.Add("${Path}:$($cmd.Extent.StartLineNumber) [M3c] Piped Write-Error coerces records to strings; pass -ErrorRecord explicitly.")
                    }
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Evaluates one assignment's effect on whether SplatName provably holds MaximumRedirection = 0 at CommandNode.
        .DESCRIPTION
        Returns the updated boolean state, setting true only on dominating literal-zero writes and false on any non-zero or missing-key overwrite.
        .PARAMETER Assignment
        Preceding AssignmentStatementAst in ScopeAst.
        .PARAMETER SplatName
        Target splat variable name.
        .PARAMETER CommandNode
        HTTP CommandAst being checked.
        .PARAMETER ScopeAst
        Enclosing function or root AST.
        .PARAMETER CurrentZero
        Prior effective zero-redirect boolean state.
        #>
        function Step-RedirectZeroState {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][AssignmentStatementAst]$Assignment,
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][CommandAst]$CommandNode,
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [Parameter(Mandatory)][bool]$CurrentZero
            )
            $isWhole = ($Assignment.Left -is [VariableExpressionAst]) -and ($Assignment.Left.VariablePath.UserPath -eq $SplatName)
            $isKey = (-not $isWhole) -and (Test-IsSplatKeyTarget -LeftAst $Assignment.Left -SplatName $SplatName -KeyName 'MaximumRedirection')
            if (-not $isWhole -and -not $isKey) { return $CurrentZero }
            $isZero = if ($isWhole) {
                $valAst = Get-HashtableEntryValueAst -RightAst $Assignment.Right -KeyName 'MaximumRedirection'
                ($null -ne $valAst) -and (Test-IsZeroIntegerAst -Node $valAst)
            } else {
                ($Assignment.Operator -eq [TokenKind]::Equals) -and (Test-IsZeroIntegerAst -Node $Assignment.Right)
            }
            if (-not $isZero) { return $false }
            if (Test-StatementDominatesTarget -StatementNode $Assignment -TargetNode $CommandNode -ScopeAst $ScopeAst) {
                return $true
            }
            return $CurrentZero
        }

        <#
        .SYNOPSIS
        Resolves whether a splatted hashtable provably sets MaximumRedirection = 0 on every path reaching CommandNode.
        .DESCRIPTION
        Inspects AST hashtable entries and member/index mutations for literal zero values while requiring any zero-setting assignment to dominate CommandNode within ScopeAst.
        .PARAMETER SplatName
        Name of the splatted variable without leading prefix.
        .PARAMETER CommandNode
        The HTTP CommandAst being evaluated.
        .PARAMETER ScopeAst
        The enclosing function or root AST.
        #>
        function Test-SplatSetsZeroRedirection {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][CommandAst]$CommandNode,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $effectiveZero = $false
            foreach ($a in @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)) {
                if ($a.Extent.StartOffset -ge $CommandNode.Extent.StartOffset) { break }
                $effectiveZero = Step-RedirectZeroState -Assignment $a -SplatName $SplatName -CommandNode $CommandNode -ScopeAst $ScopeAst -CurrentZero $effectiveZero
            }
            return $effectiveZero
        }

        <#
        .SYNOPSIS
        Checks whether an HTTP command AST disables automatic redirects with literal MaximumRedirection = 0.
        .DESCRIPTION
        Inspects direct -MaximumRedirection arguments (taking precedence over splats) and dominating splatted hashtable zero values in ScopeAst.
        .PARAMETER Command
        The Invoke-RestMethod or Invoke-WebRequest CommandAst.
        .PARAMETER ScopeAst
        The enclosing function or script AST used to resolve splatted hashtables.
        #>
        function Test-HttpCommandDisablesRedirect {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $splatZero = $false
            for ($i = 1; $i -lt $Command.CommandElements.Count; $i++) {
                $el = $Command.CommandElements[$i]
                if ($el -is [CommandParameterAst] -and $el.ParameterName -eq 'MaximumRedirection') {
                    $arg = if ($null -ne $el.Argument) { $el.Argument } elseif (($i + 1) -lt $Command.CommandElements.Count) { $Command.CommandElements[$i + 1] } else { $null }
                    return (Test-IsZeroIntegerAst -Node $arg)
                }
                if ($el -is [VariableExpressionAst] -and $el.Splatted) {
                    if (Test-SplatSetsZeroRedirection -SplatName $el.VariablePath.UserPath -CommandNode $Command -ScopeAst $ScopeAst) {
                        $splatZero = $true
                    }
                }
            }
            return $splatZero
        }

        <#
        .SYNOPSIS
        Finds outbound HTTP requests in module code that do not disable redirects.
        .DESCRIPTION
        Flags Invoke-RestMethod and Invoke-WebRequest calls lacking dominating literal MaximumRedirection = 0 inline or in their splatted hashtable.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-HttpRedirectLockViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $calls = @($Ast.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -in @('Invoke-RestMethod', 'Invoke-WebRequest')
            }, $true))
            foreach ($call in $calls) {
                $scope = Get-EnclosingFunctionOrRoot -Node $call -RootAst $Ast
                if (-not (Test-HttpCommandDisablesRedirect -Command $call -ScopeAst $scope)) {
                    $violations.Add("${Path}:$($call.Extent.StartLineNumber) [M3d] $($call.GetCommandName()) must explicitly set MaximumRedirection = 0.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Tests whether an AST expression constructs or casts to System.Threading.Mutex.
        .DESCRIPTION
        Matches [System.Threading.Mutex]::new(...), [Mutex]::new(...), New-Object ...Mutex, and [System.Threading.Mutex] type constraints or casts.
        .PARAMETER Node
        AST expression to inspect.
        #>
        function Test-AstRepresentsMutexType {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter()][AllowNull()][Ast]$Node
            )
            if ($null -eq $Node) { return $false }
            $typeMatch = $Node.FindAll({
                param($n)
                ($n -is [TypeExpressionAst] -or $n -is [TypeConstraintAst]) -and
                $n.TypeName.FullName -match '(^|\.)Mutex$'
            }, $true)
            if ($typeMatch.Count -gt 0) { return $true }
            $newObjMatch = $Node.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -eq 'New-Object' -and $n.Extent.Text -match '\bMutex\b'
            }, $true)
            return ($newObjMatch.Count -gt 0)
        }

        <#
        .SYNOPSIS
        Collects variable names within ScopeAst that are declared or assigned as System.Threading.Mutex instances.
        .DESCRIPTION
        Inspects function parameters and local assignments for Mutex type annotations or constructors so WaitOne() calls are audited regardless of variable name.
        .PARAMETER ScopeAst
        Enclosing function or root AST.
        #>
        function Get-LocalMutexVariableSet {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $vars = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            if ($ScopeAst -is [FunctionDefinitionAst]) {
                $params = @($ScopeAst.Parameters)
                if ($null -ne $ScopeAst.Body.ParamBlock) { $params += @($ScopeAst.Body.ParamBlock.Parameters) }
                foreach ($p in $params) {
                    if ($null -ne $p -and (Test-AstRepresentsMutexType -Node $p)) {
                        $null = $vars.Add($p.Name.VariablePath.UserPath)
                    }
                }
            }
            foreach ($assign in @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)) {
                $leftVar = $assign.Left.Find({ param($n) $n -is [VariableExpressionAst] }, $false)
                if ($null -eq $leftVar) { continue }
                if ((Test-AstRepresentsMutexType -Node $assign.Left) -or (Test-AstRepresentsMutexType -Node $assign.Right)) {
                    $null = $vars.Add($leftVar.VariablePath.UserPath)
                }
            }
            return [string[]]@($vars)
        }

        <#
        .SYNOPSIS
        Tests whether TryStatement has a CatchClause targeting AbandonedMutexException and its Body encloses WaitCall.
        .DESCRIPTION
        Helper isolating AbandonedMutexException catch clause inspection from parent-chain traversal.
        .PARAMETER TryStatement
        Candidate enclosing TryStatementAst.
        .PARAMETER WaitCall
        WaitOne InvokeMemberExpressionAst.
        #>
        function Test-TryCatchesAbandonedMutex {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][TryStatementAst]$TryStatement,
                [Parameter(Mandatory)][InvokeMemberExpressionAst]$WaitCall
            )
            $inTryBody = ($TryStatement.Body.Extent.StartOffset -le $WaitCall.Extent.StartOffset) -and
                ($WaitCall.Extent.EndOffset -le $TryStatement.Body.Extent.EndOffset)
            if (-not $inTryBody) { return $false }
            return (@($TryStatement.CatchClauses | Where-Object -FilterScript {
                $_.CatchTypes | Where-Object -FilterScript { $_.TypeName.FullName -match 'AbandonedMutexException$' }
            }).Count -gt 0)
        }

        <#
        .SYNOPSIS
        Tests whether a WaitOne invocation executes directly inside a try body catching AbandonedMutexException.
        .DESCRIPTION
        Stops ancestor traversal at function definitions and deferred script blocks so callback creation inside a try block is not treated as protected execution.
        .PARAMETER WaitCall
        The InvokeMemberExpressionAst calling WaitOne.
        #>
        function Test-MutexWaitProtectedByTry {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][InvokeMemberExpressionAst]$WaitCall
            )
            $parent = $WaitCall.Parent
            while ($null -ne $parent) {
                if ($parent -is [FunctionDefinitionAst]) { return $false }
                if ($parent -is [ScriptBlockExpressionAst] -and -not (Test-IsImmediateScriptBlock -ScriptBlockExpr $parent -AllowCallOperator $true)) {
                    return $false
                }
                if ($parent -is [TryStatementAst] -and (Test-TryCatchesAbandonedMutex -TryStatement $parent -WaitCall $WaitCall)) {
                    return $true
                }
                $parent = $parent.Parent
            }
            return $false
        }

        <#
        .SYNOPSIS
        Finds Mutex WaitOne calls lacking AbandonedMutexException handling covering the try body.
        .DESCRIPTION
        Audits WaitOne invocations on mutex-named receivers or variables constructed/typed as System.Threading.Mutex and requires direct try-body protection without crossing deferred script blocks.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-MutexAbandonmentViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $waitCalls = @($Ast.FindAll({
                param($n)
                $n -is [InvokeMemberExpressionAst] -and
                $n.Member -is [StringConstantExpressionAst] -and
                $n.Member.Value -eq 'WaitOne'
            }, $true))
            foreach ($call in $waitCalls) {
                $scope = Get-EnclosingFunctionOrRoot -Node $call -RootAst $Ast
                $mutexVars = @(Get-LocalMutexVariableSet -ScopeAst $scope)
                $isMutexReceiver = ($call.Expression.Extent.Text -match 'mutex') -or
                    (Test-AstRepresentsMutexType -Node $call.Expression) -or
                    ($call.Expression -is [VariableExpressionAst] -and ($call.Expression.VariablePath.UserPath -in $mutexVars))
                if (-not $isMutexReceiver) { continue }
                if (-not (Test-MutexWaitProtectedByTry -WaitCall $call)) {
                    $violations.Add("${Path}:$($call.Extent.StartLineNumber) [M3e] Mutex WaitOne call must sit inside a try body catching [System.Threading.AbandonedMutexException].")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Returns the argument AST attached inline or immediately following a CommandParameterAst at Index.
        .DESCRIPTION
        Extracts either CommandParameterAst.Argument or the next element in Command.CommandElements when present.
        .PARAMETER Command
        CommandAst containing the parameter.
        .PARAMETER Index
        Index of the CommandParameterAst inside Command.CommandElements.
        #>
        function Get-CommandParameterValueAst {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.Ast])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command,
                [Parameter(Mandatory)][int]$Index
            )
            $el = $Command.CommandElements[$Index]
            if ($null -ne $el.Argument) { return $el.Argument }
            if (($Index + 1) -lt $Command.CommandElements.Count) { return $Command.CommandElements[$Index + 1] }
            return $null
        }

        <#
        .SYNOPSIS
        Extracts the backup path variable name from an Invoke-BridgeFileReplace CommandAst.
        .DESCRIPTION
        Reads named -BackupPath arguments or the third positional argument when supplied as a variable expression.
        .PARAMETER Command
        Invoke-BridgeFileReplace CommandAst.
        #>
        function Get-CommandBackupPathVariable {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command
            )
            $posArgs = [System.Collections.Generic.List[Ast]]::new()
            $expectVal = $false
            for ($i = 1; $i -lt $Command.CommandElements.Count; $i++) {
                $el = $Command.CommandElements[$i]
                if ($el -is [CommandParameterAst]) {
                    if ($el.ParameterName -eq 'BackupPath') {
                        $arg = Get-CommandParameterValueAst -Command $Command -Index $i
                        if ($arg -is [VariableExpressionAst]) { return $arg.VariablePath.UserPath }
                    }
                    $expectVal = ($null -eq $el.Argument)
                    continue
                }
                if ($expectVal) { $expectVal = $false; continue }
                $posArgs.Add($el)
            }
            if ($posArgs.Count -ge 3 -and $posArgs[2] -is [VariableExpressionAst]) {
                return $posArgs[2].VariablePath.UserPath
            }
            return $null
        }

        <#
        .SYNOPSIS
        Extracts the backup path variable name from a File.Replace or Invoke-BridgeFileReplace call AST.
        .DESCRIPTION
        Reads the third argument of [System.IO.File]::Replace or delegates CommandAst extraction to Get-CommandBackupPathVariable.
        .PARAMETER Node
        Either an InvokeMemberExpressionAst for File.Replace or a CommandAst for Invoke-BridgeFileReplace.
        #>
        function Get-ReplaceBackupVariableName {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][Ast]$Node
            )
            if ($Node -is [InvokeMemberExpressionAst]) {
                if ($Node.Arguments.Count -ge 3 -and $Node.Arguments[2] -is [VariableExpressionAst]) {
                    return $Node.Arguments[2].VariablePath.UserPath
                }
                return $null
            }
            if ($Node -is [CommandAst]) { return (Get-CommandBackupPathVariable -Command $Node) }
            return $null
        }

        <#
        .SYNOPSIS
        Verifies that FlagName is provably initialized to $false before ReplaceNode executes in ScopeAst.
        .DESCRIPTION
        Walks local assignments preceding ReplaceNode and requires a dominating $false initialization not overwritten by $true or an unknown value before the replace attempt.
        .PARAMETER FlagName
        Success flag variable name.
        .PARAMETER ReplaceNode
        The File.Replace or Invoke-BridgeFileReplace AST node.
        .PARAMETER ScopeAst
        Enclosing function or root AST.
        #>
        function Test-FlagInitializedFalseBeforeReplace {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$FlagName,
                [Parameter(Mandatory)][Ast]$ReplaceNode,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $initializedFalse = $false
            foreach ($a in @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)) {
                if ($a.Extent.StartOffset -ge $ReplaceNode.Extent.StartOffset) { break }
                if ($a.Left -isnot [VariableExpressionAst] -or $a.Left.VariablePath.UserPath -ne $FlagName) { continue }
                $setsFalse = ($a.Operator -eq [TokenKind]::Equals) -and (Test-IsBoolLiteralAst -Node $a.Right -Expected $false)
                if (-not $setsFalse) { $initializedFalse = $false; continue }
                if (Test-StatementDominatesTarget -StatementNode $a -TargetNode $ReplaceNode -ScopeAst $ScopeAst) {
                    $initializedFalse = $true
                }
            }
            return $initializedFalse
        }

        <#
        .SYNOPSIS
        Checks whether a backup-deletion AST node inside a finally block is positively guarded by a valid post-replace success flag.
        .DESCRIPTION
        Delegates to Test-TargetInsidePositiveIfBranch so negated guards like -not $replaced are rejected while positive conjunctions pass.
        .PARAMETER DeleteNode
        The Remove-Item or File.Delete AST node inside the finally block.
        .PARAMETER FinallyBlock
        The enclosing Finally StatementBlockAst.
        .PARAMETER SuccessFlags
        Validated success flag variable names initialized to $false before replace and set to $true after replace.
        #>
        function Test-BackupDeleteGuardedByFlag {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$DeleteNode,
                [Parameter(Mandatory)][StatementBlockAst]$FinallyBlock,
                [Parameter()][AllowEmptyCollection()][string[]]$SuccessFlags = @()
            )
            if ($SuccessFlags.Count -eq 0) { return $false }
            $flagPredicate = {
                param($n)
                $n -is [VariableExpressionAst] -and ($n.VariablePath.UserPath -in $SuccessFlags)
            }
            return (Test-TargetInsidePositiveIfBranch -TargetNode $DeleteNode -BoundaryAst $FinallyBlock -PredicateCheck $flagPredicate)
        }

        <#
        .SYNOPSIS
        Collects validated post-replace success flag variable names for ReplaceNode inside TryStatement.
        .DESCRIPTION
        Finds variables assigned $true inside TryStatement.Body after ReplaceNode that were also provably initialized to $false before ReplaceNode in ScopeAst.
        .PARAMETER ReplaceNode
        File.Replace or Invoke-BridgeFileReplace AST node.
        .PARAMETER TryStatement
        Enclosing TryStatementAst.
        .PARAMETER ScopeAst
        Enclosing function or root AST.
        #>
        function Get-ReplaceValidSuccessFlag {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$ReplaceNode,
                [Parameter(Mandatory)][TryStatementAst]$TryStatement,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $candidates = @($TryStatement.Body.FindAll({
                param($n)
                $n -is [AssignmentStatementAst] -and
                $n.Operator -eq [TokenKind]::Equals -and
                $n.Left -is [VariableExpressionAst] -and
                $n.Extent.StartOffset -gt $ReplaceNode.Extent.EndOffset -and
                (Test-IsBoolLiteralAst -Node $n.Right -Expected $true)
            }, $false) | ForEach-Object -Process { $_.Left.VariablePath.UserPath } | Select-Object -Unique)
            return [string[]]@($candidates | Where-Object -FilterScript {
                Test-FlagInitializedFalseBeforeReplace -FlagName $_ -ReplaceNode $ReplaceNode -ScopeAst $ScopeAst
            })
        }

        <#
        .SYNOPSIS
        Finds Remove-Item or File.Delete nodes referencing BackupVar inside FinallyBlock.
        .DESCRIPTION
        Locates backup deletion sites in a try/finally cleanup block so each site can be checked for a positive success-flag guard.
        .PARAMETER FinallyBlock
        Finally StatementBlockAst to inspect.
        .PARAMETER BackupVar
        Backup path variable name.
        #>
        function Get-FinallyBackupDeleteNode {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.Ast[]])]
            param (
                [Parameter(Mandatory)][StatementBlockAst]$FinallyBlock,
                [Parameter(Mandatory)][string]$BackupVar
            )
            $escapedBackup = [regex]::Escape($BackupVar)
            return [Ast[]]@($FinallyBlock.FindAll({
                param($n)
                ($n -is [CommandAst] -and $n.GetCommandName() -eq 'Remove-Item' -and $n.Extent.Text -match "\`$$escapedBackup\b") -or
                ($n -is [InvokeMemberExpressionAst] -and $n.Member -is [StringConstantExpressionAst] -and $n.Member.Value -eq 'Delete' -and $n.Extent.Text -match "\`$$escapedBackup\b")
            }, $true))
        }

        <#
        .SYNOPSIS
        Returns the nearest enclosing TryStatementAst that defines a Finally block, or $null when absent.
        .DESCRIPTION
        Walks Parent pointers from Node to locate an enclosing try/finally statement.
        .PARAMETER Node
        AST node inside a potential try statement.
        #>
        function Get-EnclosingTryWithFinally {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.TryStatementAst])]
            param (
                [Parameter(Mandatory)][Ast]$Node
            )
            $parent = $Node.Parent
            while ($null -ne $parent -and $parent -isnot [TryStatementAst]) {
                $parent = $parent.Parent
            }
            if ($null -ne $parent -and $null -ne $parent.Finally) { return $parent }
            return $null
        }

        <#
        .SYNOPSIS
        Finds File.Replace and Invoke-BridgeFileReplace call sites whose finally block deletes the backup without a valid positive post-replace success flag.
        .DESCRIPTION
        Collects direct File.Replace and Invoke-BridgeFileReplace calls inside try/finally blocks, validates that success flags start false before the attempt and flip true only after success, and verifies backup deletions are positively guarded by those flags.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-FileReplaceBackupViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $replaces = @($Ast.FindAll({
                param($n)
                ($n -is [InvokeMemberExpressionAst] -and
                    $n.Member -is [StringConstantExpressionAst] -and
                    $n.Member.Value -eq 'Replace' -and
                    $n.Expression -is [TypeExpressionAst] -and
                    $n.Expression.TypeName.FullName -match '(^|\.)File$' -and
                    $n.Arguments.Count -ge 3) -or
                ($n -is [CommandAst] -and $n.GetCommandName() -eq 'Invoke-BridgeFileReplace')
            }, $true))
            foreach ($replace in $replaces) {
                $backupVar = Get-ReplaceBackupVariableName -Node $replace
                if ([string]::IsNullOrEmpty($backupVar)) { continue }
                $tryStmt = Get-EnclosingTryWithFinally -Node $replace
                if ($null -eq $tryStmt) { continue }
                $scope = Get-EnclosingFunctionOrRoot -Node $replace -RootAst $Ast
                $successFlags = @(Get-ReplaceValidSuccessFlag -ReplaceNode $replace -TryStatement $tryStmt -ScopeAst $scope)
                foreach ($del in @(Get-FinallyBackupDeleteNode -FinallyBlock $tryStmt.Finally -BackupVar $backupVar)) {
                    if (-not (Test-BackupDeleteGuardedByFlag -DeleteNode $del -FinallyBlock $tryStmt.Finally -SuccessFlags $successFlags)) {
                        $violations.Add("${Path}:$($del.Extent.StartLineNumber) [M3f] File.Replace finally block deletes backup `$$backupVar without a positive post-replace success flag initialized false before replace.")
                    }
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Runs all M3 PowerShell runtime safety checks against a single source text.
        .DESCRIPTION
        Aggregates M3a through M3f AST checks for one file or fixture.
        .PARAMETER Source
        The PowerShell source text to analyze.
        .PARAMETER Path
        Display path used to scope module-only checks and format violation messages.
        .PARAMETER IncludeHttpRedirectCheck
        When true, enforces M3d outbound HTTP MaximumRedirection = 0 checks.
        .PARAMETER RequireLegacyJsonProbe
        When true, enforces M3a enclosing capability probe checks.
        #>
        function Get-RuntimeSafetyViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Source,
                [Parameter(Mandatory)][string]$Path,
                [Parameter()][bool]$IncludeHttpRedirectCheck = $false,
                [Parameter()][bool]$RequireLegacyJsonProbe = $false
            )
            $parseErrors = $null
            $ast = [Parser]::ParseInput($Source, [ref]$null, [ref]$parseErrors)
            if ($parseErrors -and $parseErrors.Count -gt 0) {
                throw "Parse error in ${Path}: $($parseErrors[0].Message)"
            }
            $results = [System.Collections.Generic.List[string]]::new()
            foreach ($v in @(Get-ConvertFromJsonSafetyViolation -Ast $ast -Path $Path -RequireLegacyProbe $RequireLegacyJsonProbe)) { $results.Add($v) }
            foreach ($v in @(Get-CommandArrayPropertyViolation -Ast $ast -Path $Path)) { $results.Add($v) }
            foreach ($v in @(Get-PipedWriteErrorViolation -Ast $ast -Path $Path)) { $results.Add($v) }
            if ($IncludeHttpRedirectCheck) {
                foreach ($v in @(Get-HttpRedirectLockViolation -Ast $ast -Path $Path)) { $results.Add($v) }
            }
            foreach ($v in @(Get-MutexAbandonmentViolation -Ast $ast -Path $Path)) { $results.Add($v) }
            foreach ($v in @(Get-FileReplaceBackupViolation -Ast $ast -Path $Path)) { $results.Add($v) }
            return $results.ToArray()
        }
    }

    Context -Name 'Codebase Compliance' -Fixture {
        It -Name 'Passes all M3 runtime safety checks across tracked BridgeWatcher and scripts files' -Test {
            $manifest = Import-PowerShellDataFile -Path (Join-Path -Path $script:RepoRoot -ChildPath 'BridgeWatcher/BridgeWatcher.psd1')
            $requireLegacyJsonProbe = ([version]$manifest.PowerShellVersion) -lt ([version]'7.0')
            $tracked = @(Get-TrackedPowerShellPath -RepositoryRoot $script:RepoRoot | Where-Object -FilterScript {
                $_ -match '^(BridgeWatcher/|scripts/)' -and $_ -match '\.(ps1|psm1)$'
            })
            $tracked.Count | Should -BeGreaterThan -ExpectedValue 0

            $allViolations = [System.Collections.Generic.List[string]]::new()
            foreach ($relPath in $tracked) {
                $fullPath = Join-Path -Path $script:RepoRoot -ChildPath $relPath
                $source = Get-Content -LiteralPath $fullPath -Raw -Encoding utf8
                $isModuleCode = $relPath -like 'BridgeWatcher/*'
                $violations = @(Get-RuntimeSafetyViolation -Source $source -Path $relPath -IncludeHttpRedirectCheck $isModuleCode -RequireLegacyJsonProbe $requireLegacyJsonProbe)
                foreach ($v in $violations) {
                    $allViolations.Add($v)
                }
            }
            if ($allViolations.Count -gt 0) {
                throw ($allViolations -join [Environment]::NewLine)
            }
        }
    }

    Context -Name 'Rule Checker Adversarial Verification' -Fixture {
        It -Name 'Detects M3a unguarded, disabled, overwritten-probe, or negated-probe NoEnumerate and accepts valid positive probes' -Test {
            $deadSiblingProbe = @'
$cmd = Get-Command -Name ConvertFrom-Json
if ($cmd.Parameters.ContainsKey('NoEnumerate')) {}
ConvertFrom-Json -InputObject $raw -NoEnumerate
'@
            @(Get-RuntimeSafetyViolation -Source $deadSiblingProbe -Path 'BridgeWatcher/Private/Sample.ps1' -RequireLegacyJsonProbe $true) | Should -Match -RegularExpression '\[M3a\]'

            $disabledSwitch = "ConvertFrom-Json '[1]' -NoEnumerate:`$false"
            @(Get-RuntimeSafetyViolation -Source $disabledSwitch -Path 'BridgeWatcher/Private/New-BridgeConfiguration.ps1') | Should -Match -RegularExpression '\[M3a\]'

            $disabledSplat = @'
$jsonArgs = @{ InputObject = $raw; NoEnumerate = $false }
ConvertFrom-Json @jsonArgs
'@
            @(Get-RuntimeSafetyViolation -Source $disabledSplat -Path 'BridgeWatcher/Private/New-BridgeConfiguration.ps1') | Should -Match -RegularExpression '\[M3a\]'

            $overwrittenProbe = @'
$cmd = Get-Command -Name ConvertFrom-Json
$supported = $cmd.Parameters.ContainsKey('NoEnumerate')
$supported = $true
if ($supported) {
    ConvertFrom-Json -InputObject $raw -NoEnumerate
}
'@
            @(Get-RuntimeSafetyViolation -Source $overwrittenProbe -Path 'BridgeWatcher/Private/Sample.ps1' -RequireLegacyJsonProbe $true) | Should -Match -RegularExpression '\[M3a\]'

            $negatedProbe = @'
$cmd = Get-Command -Name ConvertFrom-Json
if (-not $cmd.Parameters.ContainsKey('NoEnumerate')) {
    ConvertFrom-Json -InputObject $raw -NoEnumerate
}
'@
            @(Get-RuntimeSafetyViolation -Source $negatedProbe -Path 'BridgeWatcher/Private/Sample.ps1' -RequireLegacyJsonProbe $true) | Should -Match -RegularExpression '\[M3a\]'

            $commentOnly = "ConvertFrom-Json -InputObject `$raw " + [char]35 + ' NoEnumerate'
            @(Get-RuntimeSafetyViolation -Source $commentOnly -Path 'BridgeWatcher/Private/New-BridgeConfiguration.ps1') | Should -Match -RegularExpression '\[M3a\]'

            $withProbe = @'
$cmd = Get-Command -Name ConvertFrom-Json
$supported = $cmd.Parameters.ContainsKey('NoEnumerate')
if ($supported) {
    ConvertFrom-Json -InputObject $raw -NoEnumerate
}
'@
            @(Get-RuntimeSafetyViolation -Source $withProbe -Path 'BridgeWatcher/Private/New-BridgeConfiguration.ps1' -RequireLegacyJsonProbe $true) | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3b unsafe Get-Command array property access including -First 1 -Last 1 and array slices while accepting -First 1 and scalar [0]' -Test {
            $unsafe = '$bin = (Get-Command -Name docker -CommandType Application).Source'
            @(Get-RuntimeSafetyViolation -Source $unsafe -Path 'scripts/Sample.ps1') | Should -Match -RegularExpression '\[M3b\]'

            $firstTen = '$bin = (Get-Command -Name docker -CommandType Application | Select-Object -First 10).Source'
            @(Get-RuntimeSafetyViolation -Source $firstTen -Path 'scripts/Sample.ps1') | Should -Match -RegularExpression '\[M3b\]'

            $firstAndLast = '$bin = (Get-Command Get-*,Set-* | Select-Object -First 1 -Last 1).Source'
            @(Get-RuntimeSafetyViolation -Source $firstAndLast -Path 'scripts/Sample.ps1') | Should -Match -RegularExpression '\[M3b\]'

            $sliceIndex = '$bin = (Get-Command Get-*,Set-*)[0,1].Source'
            @(Get-RuntimeSafetyViolation -Source $sliceIndex -Path 'scripts/Sample.ps1') | Should -Match -RegularExpression '\[M3b\]'

            $rangeIndex = '$bin = (Get-Command Get-*,Set-*)[0..1].Source'
            @(Get-RuntimeSafetyViolation -Source $rangeIndex -Path 'scripts/Sample.ps1') | Should -Match -RegularExpression '\[M3b\]'

            $safe = '$bin = (Get-Command -Name docker -CommandType Application | Select-Object -First 1).Source'
            @(Get-RuntimeSafetyViolation -Source $safe -Path 'scripts/Sample.ps1') | Should -BeNullOrEmpty

            $safeIndex = '$bin = (Get-Command Get-*,Set-*)[0].Source'
            @(Get-RuntimeSafetyViolation -Source $safeIndex -Path 'scripts/Sample.ps1') | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3c piped Write-Error without -ErrorRecord and accepts explicit -ErrorRecord' -Test {
            $unsafe = '$errors | Write-Error -ErrorAction Stop'
            @(Get-RuntimeSafetyViolation -Source $unsafe -Path 'BridgeWatcher/Public/Sample.ps1') | Should -Match -RegularExpression '\[M3c\]'

            $safe = '$errors | ForEach-Object -Process { Write-Error -ErrorRecord $_ -ErrorAction Stop }'
            @(Get-RuntimeSafetyViolation -Source $safe -Path 'BridgeWatcher/Public/Sample.ps1') | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3d missing, overwritten, conditional, or non-zero-expression MaximumRedirection and accepts dominating literal zero' -Test {
            $overwritten = @'
$req = @{ MaximumRedirection = 0 }
$req = @{ Uri = $url }
Invoke-WebRequest @req
'@
            @(Get-RuntimeSafetyViolation -Source $overwritten -Path 'BridgeWatcher/Private/Sample.ps1' -IncludeHttpRedirectCheck $true) | Should -Match -RegularExpression '\[M3d\]'

            $conditionalZero = @'
$req = @{ Uri = $url }
if ($disableRedirects) {
    $req.MaximumRedirection = 0
}
Invoke-WebRequest @req
'@
            @(Get-RuntimeSafetyViolation -Source $conditionalZero -Path 'BridgeWatcher/Private/Sample.ps1' -IncludeHttpRedirectCheck $true) | Should -Match -RegularExpression '\[M3d\]'

            $exprZeroPlusFive = @'
$req = @{ Uri = $url; MaximumRedirection = 0 + 5 }
Invoke-WebRequest @req
'@
            @(Get-RuntimeSafetyViolation -Source $exprZeroPlusFive -Path 'BridgeWatcher/Private/Sample.ps1' -IncludeHttpRedirectCheck $true) | Should -Match -RegularExpression '\[M3d\]'

            $safeSplat = @'
$req = @{
    Uri                = $url
    MaximumRedirection = 0
}
Invoke-WebRequest @req
$req2 = @{ Uri = $url }
$req2.MaximumRedirection = 0
Invoke-WebRequest @req2
'@
            @(Get-RuntimeSafetyViolation -Source $safeSplat -Path 'BridgeWatcher/Private/Sample.ps1' -IncludeHttpRedirectCheck $true) | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3e Mutex WaitOne on arbitrary variable names, sibling catch clauses, and deferred script blocks while accepting direct try-body WaitOne' -Test {
            $siblingCatch = @'
$mutex = [System.Threading.Mutex]::new($false, 'Global\bw')
try {
    $null = $true
} catch [System.Threading.AbandonedMutexException] {
    $locked = $true
} catch {
    $locked = $mutex.WaitOne(5000)
}
'@
            @(Get-RuntimeSafetyViolation -Source $siblingCatch -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M3e\]'

            $shortNameMutex = @'
$m = [System.Threading.Mutex]::new($false, 'Global\bw')
$locked = $m.WaitOne(5000)
'@
            @(Get-RuntimeSafetyViolation -Source $shortNameMutex -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M3e\]'

            $deferredCallback = @'
$mutex = [System.Threading.Mutex]::new($false, 'Global\bw')
try {
    $wait = { $mutex.WaitOne(5000) }
} catch [System.Threading.AbandonedMutexException] {
    $locked = $true
}
& $wait
'@
            @(Get-RuntimeSafetyViolation -Source $deferredCallback -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M3e\]'

            $safe = @'
$m = [System.Threading.Mutex]::new($false, 'Global\bw')
try {
    $locked = $m.WaitOne(5000)
} catch [System.Threading.AbandonedMutexException] {
    $locked = $true
}
'@
            @(Get-RuntimeSafetyViolation -Source $safe -Path 'BridgeWatcher/Private/Sample.ps1') | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3f constant-true, negated, pre-true, or unguarded Invoke-BridgeFileReplace backup deletions and accepts valid positive post-replace success flags' -Test {
            $constTrue = @'
try {
    [System.IO.File]::Replace($tmp, $dest, $backup, $true)
} finally {
    if ($true) {
        Remove-Item -LiteralPath $backup -Force
    }
}
'@
            @(Get-RuntimeSafetyViolation -Source $constTrue -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M3f\]'

            $negatedGuard = @'
$replaced = $false
try {
    [System.IO.File]::Replace($tmp, $dest, $backup, $true)
    $replaced = $true
} finally {
    if (-not $replaced) {
        Remove-Item -LiteralPath $backup -Force
    }
}
'@
            @(Get-RuntimeSafetyViolation -Source $negatedGuard -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M3f\]'

            $preInitializedTrue = @'
$replaced = $true
try {
    [System.IO.File]::Replace($tmp, $dest, $backup, $true)
    $replaced = $true
} finally {
    if ($replaced -and (Test-Path -LiteralPath $backup)) {
        Remove-Item -LiteralPath $backup -Force
    }
}
'@
            @(Get-RuntimeSafetyViolation -Source $preInitializedTrue -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M3f\]'

            $wrapperExistenceOnly = @'
$replaced = $false
try {
    Invoke-BridgeFileReplace -SourcePath $tmp -DestinationPath $dest -BackupPath $backup
    $replaced = $true
} finally {
    if ([System.IO.File]::Exists($backup)) {
        Remove-Item -LiteralPath $backup -Force
    }
}
'@
            @(Get-RuntimeSafetyViolation -Source $wrapperExistenceOnly -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M3f\]'

            $safe = @'
$replaced = $false
try {
    Invoke-BridgeFileReplace -SourcePath $tmp -DestinationPath $dest -BackupPath $backup
    $replaced = $true
} finally {
    if ($replaced -and (Test-Path -LiteralPath $backup)) {
        Remove-Item -LiteralPath $backup -Force
    }
}
'@
            @(Get-RuntimeSafetyViolation -Source $safe -Path 'BridgeWatcher/Private/Sample.ps1') | Should -BeNullOrEmpty
        }
    }
}
