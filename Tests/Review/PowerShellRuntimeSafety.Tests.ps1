using namespace System.Management.Automation.Language

Describe -Name 'PowerShell Runtime Safety Guardrails (M3)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath
        $script:SelectObjectParameters = (Get-Command -Name 'Select-Object').Parameters
        $script:RemoveItemParameters = (Get-Command -Name 'Remove-Item').Parameters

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
        Resolves an exact, aliased, or unambiguously abbreviated parameter name against a cmdlet parameter metadata dictionary.
        .DESCRIPTION
        Returns the canonical parameter name when ParameterName matches an exact name, exact alias, or unique prefix, and returns $null when unknown or ambiguous.
        .PARAMETER ParameterMap
        Dictionary returned by (Get-Command ...).Parameters.
        .PARAMETER ParameterName
        Raw parameter name token from a CommandParameterAst.
        #>
        function Resolve-CmdletParameterName {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][System.Collections.IDictionary]$ParameterMap,
                [Parameter(Mandatory)][string]$ParameterName
            )
            $prefixMatches = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($entry in $ParameterMap.GetEnumerator()) {
                $canonical = [string]$entry.Key
                $candidates = @($canonical) + @($entry.Value.Aliases)
                foreach ($cand in $candidates) {
                    if ($cand -eq $ParameterName) { return $canonical }
                    if ($cand.StartsWith($ParameterName, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $null = $prefixMatches.Add($canonical)
                    }
                }
            }
            if ($prefixMatches.Count -eq 1) { return ([string[]]@($prefixMatches))[0] }
            return $null
        }

        <#
        .SYNOPSIS
        Tests whether an AST expression is composed solely of HashtableAst literals merged with +.
        .DESCRIPTION
        Returns true only when the full expression consists of static HashtableAst nodes and + merges without opaque calls or variables.
        .PARAMETER Node
        Right-hand AST expression to inspect.
        #>
        function Test-AstIsPureHashtableExpr {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter()][AllowNull()][Ast]$Node
            )
            $u = Get-UnwrappedAstExpression -Node $Node
            if ($u -is [HashtableAst]) { return $true }
            if ($u -is [BinaryExpressionAst] -and $u.Operator -eq [TokenKind]::Plus) {
                return ((Test-AstIsPureHashtableExpr -Node $u.Left) -and (Test-AstIsPureHashtableExpr -Node $u.Right))
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether any top-level merged HashtableAst in RightAst declares KeyName.
        .DESCRIPTION
        Checks statically known keys case-insensitively across HashtableAst nodes extracted by Get-TopLevelHashtableNode.
        .PARAMETER RightAst
        Right-hand AST of a splat variable assignment.
        .PARAMETER KeyName
        Target hashtable key name to look up.
        #>
        function Test-HashtableHasKey {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$RightAst,
                [Parameter(Mandatory)][string]$KeyName
            )
            foreach ($table in @(Get-TopLevelHashtableNode -Node $RightAst)) {
                foreach ($pair in $table.KeyValuePairs) {
                    $k = Get-ConstantKeyString -KeyAst $pair.Item1
                    if ($null -ne $k -and $k -eq $KeyName) { return $true }
                }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Returns the unique value AST assigned to KeyName inside top-level merged hashtables, or $null when absent or duplicated across merged tables.
        .DESCRIPTION
        Matches hashtable keys case-insensitively using statically known key constants and returns $null if a + merge defines KeyName more than once.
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
            $matchesFound = 0
            foreach ($table in @(Get-TopLevelHashtableNode -Node $RightAst)) {
                foreach ($pair in $table.KeyValuePairs) {
                    $k = Get-ConstantKeyString -KeyAst $pair.Item1
                    if ($null -ne $k -and $k -eq $KeyName) {
                        $valueAst = $pair.Item2
                        $matchesFound++
                    }
                }
            }
            if ($matchesFound -ne 1) { return $null }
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
        .PARAMETER KnownKeys
        Optional set to record all keys written on this splat.
        #>
        function Test-IsSplatKeyTarget {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$LeftAst,
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][string]$KeyName,
                [hashtable]$KnownKeys
            )
            if ($LeftAst -is [IndexExpressionAst] -and $LeftAst.Target -is [VariableExpressionAst] -and
                $LeftAst.Target.VariablePath.UserPath -eq $SplatName) {
                $key = Get-ConstantKeyString -KeyAst $LeftAst.Index
                if ($null -ne $KnownKeys -and $null -ne $key) { $KnownKeys[$key] = $true }
                return ($key -eq $KeyName)
            }
            if ($LeftAst -is [MemberExpressionAst] -and $LeftAst.Expression -is [VariableExpressionAst] -and
                $LeftAst.Expression.VariablePath.UserPath -eq $SplatName -and
                $LeftAst.Member -is [StringConstantExpressionAst]) {
                if ($null -ne $KnownKeys) { $KnownKeys[$LeftAst.Member.Value] = $true }
                return ($LeftAst.Member.Value -eq $KeyName)
            }
            return $false
        }

        <#
        .SYNOPSIS
        Extracts the statically known target command name from a Get-Command CommandAst.
        .DESCRIPTION
        Reads explicit -Name arguments (inline or following element) or the first positional argument.
        .PARAMETER Command
        Get-Command CommandAst to inspect.
        #>
        function Get-GetCommandTargetName {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command
            )
            $expectVal = $false
            $firstPos = $null
            for ($i = 1; $i -lt $Command.CommandElements.Count; $i++) {
                $el = $Command.CommandElements[$i]
                if ($el -is [CommandParameterAst]) {
                    if ($el.ParameterName -eq 'Name') {
                        $arg = Get-CommandParameterValueAst -Command $Command -Index $i
                        return (Get-ConstantKeyString -KeyAst $arg)
                    }
                    $expectVal = ($null -eq $el.Argument)
                    continue
                }
                if ($expectVal) { $expectVal = $false; continue }
                if ($null -eq $firstPos) { $firstPos = $el }
            }
            return (Get-ConstantKeyString -KeyAst $firstPos)
        }

        <#
        .SYNOPSIS
        Tests whether an AST expression invokes Get-Command targeting ConvertFrom-Json.
        .DESCRIPTION
        Unwraps parenthesized and single-expression pipelines and verifies the leading Get-Command (or gcm) call specifies ConvertFrom-Json.
        .PARAMETER Node
        AST expression to inspect.
        #>
        function Test-AstIsGetCommandConvertFromJson {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter()][AllowNull()][Ast]$Node
            )
            $u = Get-UnwrappedAstExpression -Node $Node
            if ($u -is [PipelineAst] -and $u.PipelineElements.Count -ge 1) {
                $u = $u.PipelineElements[0]
            }
            if ($u -isnot [CommandAst] -or $u.GetCommandName() -notin @('Get-Command', 'gcm')) {
                return $false
            }
            return ((Get-GetCommandTargetName -Command $u) -eq 'ConvertFrom-Json')
        }

        <#
        .SYNOPSIS
        Tests whether an AST node is a ConvertFrom-Json Parameters.ContainsKey('NoEnumerate') capability probe call.
        .DESCRIPTION
        Matches InvokeMemberExpressionAst calling ContainsKey('NoEnumerate') on a .Parameters member whose receiver originates from Get-Command ConvertFrom-Json or a tracked local command variable.
        .PARAMETER Node
        Unwrapped AST expression node.
        .PARAMETER CommandVars
        Local variable names provably holding Get-Command ConvertFrom-Json at the evaluation point.
        #>
        function Test-IsNoEnumerateProbeNode {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter()][AllowEmptyCollection()][string[]]$CommandVars = @()
            )
            if ($Node -isnot [InvokeMemberExpressionAst]) { return $false }
            if ($Node.Member -isnot [StringConstantExpressionAst] -or $Node.Member.Value -ne 'ContainsKey') { return $false }
            if ($null -eq $Node.Arguments -or $Node.Arguments.Count -ne 1) { return $false }
            if ((Get-ConstantKeyString -KeyAst $Node.Arguments[0]) -ne 'NoEnumerate') { return $false }
            if ($Node.Expression -isnot [MemberExpressionAst] -or
                $Node.Expression.Member -isnot [StringConstantExpressionAst] -or
                $Node.Expression.Member.Value -ne 'Parameters') { return $false }
            $receiver = Get-UnwrappedAstExpression -Node $Node.Expression.Expression
            if (Test-AstIsGetCommandConvertFromJson -Node $receiver) { return $true }
            return ($receiver -is [VariableExpressionAst] -and ($receiver.VariablePath.UserPath -in $CommandVars))
        }

        <#
        .SYNOPSIS
        Adds or removes Name in a HashSet based on Include.
        .DESCRIPTION
        Small state-update helper keeping variable-tracking loops below the cognitive complexity budget.
        .PARAMETER Set
        Target HashSet of variable names.
        .PARAMETER Name
        Variable name to add or remove.
        .PARAMETER Include
        When true, adds Name; otherwise removes Name.
        #>
        function Sync-TrackedVarMembership {
            [CmdletBinding()]
            [OutputType([void])]
            param (
                [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Set,
                [Parameter(Mandatory)][string]$Name,
                [Parameter(Mandatory)][bool]$Include
            )
            if ($Include) { $null = $Set.Add($Name) } else { $null = $Set.Remove($Name) }
        }

        <#
        .SYNOPSIS
        Checks a NoEnumerate guard in the direction required by its consumer.
        .DESCRIPTION
        A guarded call only needs to imply support. For a later splat, support must
        also imply the write, except on the module's explicit legacy fallback.
        .PARAMETER Node
        Guard or saved capability expression.
        .PARAMETER PredicateCheck
        Recognizes an exact probe or a known probe variable.
        .PARAMETER RequireWrite
        Require the guard to run whenever the capability exists.
        #>
        function Test-NoEnumerateCondition {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][scriptblock]$PredicateCheck,
                [bool]$RequireWrite
            )
            if (-not $RequireWrite) { return (Test-ExprImpliesPositive -Node $Node -PredicateCheck $PredicateCheck) }
            $expr = Get-UnwrappedAstExpression -Node $Node
            if ($expr -is [BinaryExpressionAst] -and $expr.Operator -eq [TokenKind]::And) {
                if ($expr.Left.Extent.Text -notmatch '^(?:-not\s+|!\s*)\$isLegacyPowerShell$') { return $false }
                $expr = Get-UnwrappedAstExpression -Node $expr.Right
            }
            return (& $PredicateCheck $expr)
        }

        <#
        .SYNOPSIS
        Resolves ConvertFrom-Json command variables and NoEnumerate probe variables valid at TargetNode in ScopeAst.
        .DESCRIPTION
        Tracks dominating assignments preceding TargetNode so later writes inside a branch cannot retroactively validate an earlier if condition.
        .PARAMETER TargetNode
        AST node at which active variables are resolved (such as an if condition).
        .PARAMETER ScopeAst
        The enclosing function or root AST.
        .PARAMETER RequireWrite
        Require support to guarantee a subsequent splat write.
        #>
        function Get-NoEnumerateProbeContextAtNode {
            [CmdletBinding()]
            [OutputType([hashtable])]
            param (
                [Parameter(Mandatory)][Ast]$TargetNode,
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [bool]$RequireWrite
            )
            $cmdVars = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $probeVars = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $probePredicate = {
                param($n)
                (Test-IsNoEnumerateProbeNode -Node $n -CommandVars ([string[]]@($cmdVars))) -or
                ($n -is [VariableExpressionAst] -and $probeVars.Contains($n.VariablePath.UserPath))
            }
            foreach ($assign in @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)) {
                if ($assign.Extent.StartOffset -ge $TargetNode.Extent.StartOffset) { break }
                if ($assign.Left -isnot [VariableExpressionAst]) { continue }
                $vName = $assign.Left.VariablePath.UserPath
                $dominates = ($assign.Operator -eq [TokenKind]::Equals) -and
                    (Test-StatementDominatesTarget -StatementNode $assign -TargetNode $TargetNode -ScopeAst $ScopeAst)
                $isCmd = $dominates -and (Test-AstIsGetCommandConvertFromJson -Node $assign.Right)
                $isProbe = $dominates -and (Test-NoEnumerateCondition -Node $assign.Right -PredicateCheck $probePredicate -RequireWrite $RequireWrite)
                Sync-TrackedVarMembership -Set $cmdVars -Name $vName -Include $isCmd
                Sync-TrackedVarMembership -Set $probeVars -Name $vName -Include $isProbe
            }
            return @{
                CommandVars = [string[]]@($cmdVars)
                ProbeVars   = [string[]]@($probeVars)
            }
        }

        <#
        .SYNOPSIS
        Tests whether an IfStatementAst clause encloses TargetNode and positively establishes ConvertFrom-Json NoEnumerate support at branch entry.
        .DESCRIPTION
        Resolves command and probe variables immediately before Clause.Item1 and evaluates Test-ExprImpliesPositive on the condition.
        .PARAMETER Clause
        Tuple of condition AST and body StatementBlockAst from IfStatementAst.Clauses.
        .PARAMETER TargetNode
        AST node that must sit inside Clause.Item2.
        .PARAMETER ScopeAst
        The enclosing function or root AST.
        .PARAMETER RequireWrite
        Require support to guarantee a subsequent splat write.
        #>
        function Test-IfClauseMatchesNoEnumerateProbe {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][object]$Clause,
                [Parameter(Mandatory)][Ast]$TargetNode,
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [bool]$RequireWrite
            )
            $body = $Clause.Item2
            if ($body.Extent.StartOffset -gt $TargetNode.Extent.StartOffset -or $TargetNode.Extent.EndOffset -gt $body.Extent.EndOffset) {
                return $false
            }
            $ctx = Get-NoEnumerateProbeContextAtNode -TargetNode $Clause.Item1 -ScopeAst $ScopeAst -RequireWrite $RequireWrite
            $cmdList = $ctx.CommandVars
            $probeList = $ctx.ProbeVars
            $probePredicate = {
                param($n)
                (Test-IsNoEnumerateProbeNode -Node $n -CommandVars $cmdList) -or
                ($n -is [VariableExpressionAst] -and ($n.VariablePath.UserPath -in $probeList))
            }
            return (Test-NoEnumerateCondition -Node $Clause.Item1 -PredicateCheck $probePredicate -RequireWrite $RequireWrite)
        }

        <#
        .SYNOPSIS
        Returns the innermost enclosing IfStatementAst clause in ScopeAst whose condition positively establishes ConvertFrom-Json NoEnumerate support at branch entry.
        .DESCRIPTION
        Walks enclosing IfStatementAst nodes up to ScopeAst and returns the first matching IfStatementAst and ClauseBody, or $null when none protects TargetNode.
        .PARAMETER TargetNode
        AST node that must sit inside a positive capability-probe branch.
        .PARAMETER ScopeAst
        The enclosing function or root AST.
        .PARAMETER RequireWrite
        Require support to guarantee a subsequent splat write.
        #>
        function Get-EnclosingNoEnumerateProbeIf {
            [CmdletBinding()]
            [OutputType([PSCustomObject])]
            param (
                [Parameter(Mandatory)][Ast]$TargetNode,
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [bool]$RequireWrite
            )
            $cursor = $TargetNode.Parent
            while ($null -ne $cursor -and $cursor -ne $ScopeAst) {
                $current = $cursor
                $cursor = $cursor.Parent
                if ($current -is [FunctionDefinitionAst]) { return $null }
                if ($current -is [ScriptBlockExpressionAst] -and -not (Test-IsImmediateScriptBlock -ScriptBlockExpr $current)) { return $null }
                if ($current -isnot [IfStatementAst]) { continue }
                foreach ($clause in $current.Clauses) {
                    if (Test-IfClauseMatchesNoEnumerateProbe -Clause $clause -TargetNode $TargetNode -ScopeAst $ScopeAst -RequireWrite $RequireWrite) {
                        return [PSCustomObject]@{ IfStatement = $current; ClauseBody = $clause.Item2 }
                    }
                }
            }
            return $null
        }

        <#
        .SYNOPSIS
        Tests whether a splat NoEnumerate = $true assignment provably executes whenever Call runs or whenever ConvertFrom-Json supports NoEnumerate.
        .DESCRIPTION
        Accepts dominating assignments and capability-probe-gated assignments whose probe if statement dominates Call without inner optional branches.
        .PARAMETER Assignment
        Preceding splat AssignmentStatementAst.
        .PARAMETER Call
        The ConvertFrom-Json CommandAst.
        .PARAMETER ScopeAst
        Enclosing function or root AST.
        #>
        function Test-SplatNoEnumerateWriteValidForCall {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][AssignmentStatementAst]$Assignment,
                [Parameter(Mandatory)][CommandAst]$Call,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            if (Test-StatementDominatesTarget -StatementNode $Assignment -TargetNode $Call -ScopeAst $ScopeAst) {
                return $true
            }
            $probeGuard = Get-EnclosingNoEnumerateProbeIf -TargetNode $Assignment -ScopeAst $ScopeAst -RequireWrite $true
            if ($null -eq $probeGuard -or $probeGuard.ClauseBody -ne $probeGuard.IfStatement.Clauses[0].Item2) { return $false }
            $unconditionalInGuard = Test-StatementDominatesTarget -StatementNode $Assignment -TargetNode $probeGuard.ClauseBody -ScopeAst $probeGuard.ClauseBody
            if (-not $unconditionalInGuard) { return $false }
            return (Test-StatementDominatesTarget -StatementNode $probeGuard.IfStatement -TargetNode $Call -ScopeAst $ScopeAst)
        }

        <#
        .SYNOPSIS
        Tests whether a splat variable or key assignment sets NoEnumerate to literal $true with =.
        .DESCRIPTION
        Evaluates whole-hashtable = assignments via Get-HashtableEntryValueAst and key writes via Test-IsBoolLiteralAst.
        .PARAMETER Assignment
        AssignmentStatementAst targeting the splat variable or its NoEnumerate key.
        .PARAMETER IsWhole
        True when Assignment writes the splat variable itself rather than a single key.
        #>
        function Test-AssignmentSetsNoEnumerateTrue {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][AssignmentStatementAst]$Assignment,
                [Parameter(Mandatory)][bool]$IsWhole
            )
            if ($Assignment.Operator -ne [TokenKind]::Equals) { return $false }
            if ($IsWhole) {
                $valAst = Get-HashtableEntryValueAst -RightAst $Assignment.Right -KeyName 'NoEnumerate'
                return (($null -ne $valAst) -and (Test-IsBoolLiteralAst -Node $valAst -Expected $true))
            }
            return (Test-IsBoolLiteralAst -Node $Assignment.Right -Expected $true)
        }

        <#
        .SYNOPSIS
        Tests whether a splat variable effectively sets NoEnumerate = $true for Call in ScopeAst.
        .DESCRIPTION
        Reads top-level hashtable entries and later indexed or member writes from the AST, requiring dominating or capability-probe-gated true writes rather than optional unrelated conditions.
        .PARAMETER SplatName
        Splatted variable user path.
        .PARAMETER Call
        The ConvertFrom-Json CommandAst.
        .PARAMETER ScopeAst
        Enclosing function or root AST.
        #>
        function Test-SplatEnablesNoEnumerate {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][CommandAst]$Call,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $effective = $false
            foreach ($a in @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)) {
                if ($a.Extent.StartOffset -ge $Call.Extent.StartOffset) { break }
                $isWhole = ($a.Left -is [VariableExpressionAst]) -and ($a.Left.VariablePath.UserPath -eq $SplatName)
                $isKey = (-not $isWhole) -and (Test-IsSplatKeyTarget -LeftAst $a.Left -SplatName $SplatName -KeyName 'NoEnumerate')
                if (-not $isWhole -and -not $isKey) { continue }
                if (-not (Test-AssignmentSetsNoEnumerateTrue -Assignment $a -IsWhole $isWhole)) {
                    $effective = $false
                    continue
                }
                if (Test-SplatNoEnumerateWriteValidForCall -Assignment $a -Call $Call -ScopeAst $ScopeAst) {
                    $effective = $true
                }
            }
            return $effective
        }

        <#
        .SYNOPSIS
        Tests whether a ConvertFrom-Json call enables NoEnumerate directly or via an effective splat hashtable.
        .DESCRIPTION
        Resolves explicit -NoEnumerate arguments with precedence over splats, accepting bare -NoEnumerate, -NoEnumerate:$true, and valid splatted NoEnumerate = $true while rejecting -NoEnumerate:$false overrides.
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
            $splatEnabled = $false
            foreach ($el in $Call.CommandElements) {
                if ($el -is [CommandParameterAst] -and $el.ParameterName -eq 'NoEnumerate') {
                    return (($null -eq $el.Argument) -or (Test-IsBoolLiteralAst -Node $el.Argument -Expected $true))
                }
                if ($el -is [VariableExpressionAst] -and $el.Splatted) {
                    if (Test-SplatEnablesNoEnumerate -SplatName $el.VariablePath.UserPath -Call $Call -ScopeAst $ScopeAst) {
                        $splatEnabled = $true
                    }
                }
            }
            return $splatEnabled
        }

        <#
        .SYNOPSIS
        Tests whether a ConvertFrom-Json -NoEnumerate call is protected by an enclosing positive capability probe.
        .DESCRIPTION
        Resolves active command and probe-derived variables at each enclosing if-clause condition and verifies it positively implies ConvertFrom-Json Parameters.ContainsKey('NoEnumerate').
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
            return ($null -ne (Get-EnclosingNoEnumerateProbeIf -TargetNode $Call -ScopeAst $ScopeAst))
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
        Tests whether an AST expression is the constant integer literal 1.
        .DESCRIPTION
        Unwraps transparent expression containers and verifies the literal value is an int or long equal to 1.
        .PARAMETER Node
        AST expression to inspect.
        #>
        function Test-IsOneIntegerAst {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter()][AllowNull()][Ast]$Node
            )
            $u = Get-UnwrappedAstExpression -Node $Node
            if ($u -isnot [ConstantExpressionAst]) { return $false }
            return (($u.Value -is [int] -or $u.Value -is [long]) -and $u.Value -eq 1)
        }

        <#
        .SYNOPSIS
        Tests whether a single Select-Object CommandAst limits pipeline output to at most one item.
        .DESCRIPTION
        Resolves abbreviated Select-Object parameters against real cmdlet metadata, verifies -First is the integer literal 1, and rejects splats, unresolved parameters, or multi-item selectors (-Last, -Index, -ExpandProperty).
        .PARAMETER SelectCmd
        Select-Object CommandAst to inspect.
        .PARAMETER AlreadyLimited
        True if an earlier stage already bounded the input to one object.
        #>
        function Test-SelectCommandLimitsToOne {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][CommandAst]$SelectCmd,
                [bool]$AlreadyLimited
            )
            $hasFirstOne = $AlreadyLimited
            for ($i = 1; $i -lt $SelectCmd.CommandElements.Count; $i++) {
                $el = $SelectCmd.CommandElements[$i]
                if ($el -is [VariableExpressionAst] -and $el.Splatted) { return $false }
                if ($el -isnot [CommandParameterAst]) { continue }
                $resolved = Resolve-CmdletParameterName -ParameterMap $script:SelectObjectParameters -ParameterName $el.ParameterName
                if ([string]::IsNullOrEmpty($resolved) -or $resolved -in @('Last', 'Index', 'ExpandProperty', 'InputObject')) { return $false }
                if ($resolved -ne 'First') { continue }
                if (-not (Test-IsOneIntegerAst -Node (Get-CommandParameterValueAst -Command $SelectCmd -Index $i))) { return $false }
                $hasFirstOne = $true
            }
            return $hasFirstOne
        }

        <#
        .SYNOPSIS
        Tests whether a PipelineAst limits its own output stream to at most one item via Select-Object -First 1.
        .DESCRIPTION
        Confirms a qualifying Select-Object -First 1 stage appears in the pipeline and that no later stage can emit additional items.
        .PARAMETER Pipeline
        PipelineAst producing the member-access receiver value.
        #>
        function Test-PipelineLimitsOutputToOne {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][PipelineAst]$Pipeline
            )
            $limited = $false
            foreach ($elem in $Pipeline.PipelineElements) {
                if ($elem -is [CommandAst] -and $elem.GetCommandName() -in @('Select-Object', 'select')) {
                    $limited = Test-SelectCommandLimitsToOne -SelectCmd $elem -AlreadyLimited $limited
                    continue
                }
                if ($limited) {
                    $isCardinalitySafe = ($elem -is [CommandAst]) -and ($elem.GetCommandName() -in @('Where-Object', 'where', '?', 'Sort-Object', 'sort'))
                    if (-not $isCardinalitySafe) { $limited = $false }
                }
            }
            return $limited
        }

        <#
        .SYNOPSIS
        Checks whether the receiver expression itself limits output to at most one item via scalar indexing or a limiting Select-Object -First 1 pipeline.
        .DESCRIPTION
        Unwraps parentheses and single-statement subexpressions/arrays without accepting multi-statement arrays or uncollapsed sibling pipelines.
        .PARAMETER Expression
        The receiver expression AST of a member access.
        #>
        function Test-ExpressionLimitsToSingleResult {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Expression
            )
            $u = $Expression
            while ($null -ne $u) {
                $u = Get-UnwrappedAstExpression -Node $u
                if (($u -is [SubExpressionAst] -or $u -is [ArrayExpressionAst]) -and $u.SubExpression.Statements.Count -eq 1) {
                    $u = $u.SubExpression.Statements[0]
                    continue
                }
                break
            }
            if ($u -is [IndexExpressionAst]) { return (Test-IsScalarIndexExpression -IndexExpr $u) }
            if ($u -is [PipelineAst]) { return (Test-PipelineLimitsOutputToOne -Pipeline $u) }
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
                $hasCollapse = Test-ExpressionLimitsToSingleResult -Expression $expr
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
        Computes the updated MaximumRedirection state for a whole-variable = hashtable assignment.
        .DESCRIPTION
        Returns Zero for dominating literal-zero tables, Absent for dominating pure hashtable literals without MaximumRedirection, or NonZero/Unknown otherwise.
        .PARAMETER RightAst
        Right-hand AST of the assignment.
        .PARAMETER Dominates
        True when the assignment dominates the HTTP call.
        .PARAMETER CurrentState
        Prior MaximumRedirection key state.
        #>
        function Resolve-WholeRedirectAssignmentState {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][Ast]$RightAst,
                [Parameter(Mandatory)][bool]$Dominates,
                [Parameter(Mandatory)][string]$CurrentState
            )
            $valAst = Get-HashtableEntryValueAst -RightAst $RightAst -KeyName 'MaximumRedirection'
            if ($null -ne $valAst -and (Test-IsZeroIntegerAst -Node $valAst)) {
                if ($Dominates -or $CurrentState -eq 'Zero') { return 'Zero' }
                return 'Unknown'
            }
            $isPure = Test-AstIsPureHashtableExpr -Node $RightAst
            $hasKey = Test-HashtableHasKey -RightAst $RightAst -KeyName 'MaximumRedirection'
            if ($isPure -and -not $hasKey) {
                if ($Dominates -or $CurrentState -eq 'Absent') { return 'Absent' }
                return 'Unknown'
            }
            return 'NonZero'
        }

        <#
        .SYNOPSIS
        Computes the updated MaximumRedirection state for a += hashtable merge assignment.
        .DESCRIPTION
        Requires proof that MaximumRedirection was absent before merging a dominating MaximumRedirection = 0 hashtable so duplicate-key merge failures cannot certify the call.
        .PARAMETER RightAst
        Right-hand AST of the += assignment.
        .PARAMETER Dominates
        True when the assignment dominates the HTTP call.
        .PARAMETER CurrentState
        Prior MaximumRedirection key state.
        #>
        function Resolve-MergeRedirectAssignmentState {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][Ast]$RightAst,
                [Parameter(Mandatory)][bool]$Dominates,
                [Parameter(Mandatory)][string]$CurrentState
            )
            if (-not (Test-AstIsPureHashtableExpr -Node $RightAst)) { return 'Unknown' }
            if (-not (Test-HashtableHasKey -RightAst $RightAst -KeyName 'MaximumRedirection')) { return $CurrentState }
            $valAst = Get-HashtableEntryValueAst -RightAst $RightAst -KeyName 'MaximumRedirection'
            if ($null -ne $valAst -and (Test-IsZeroIntegerAst -Node $valAst)) {
                if ($CurrentState -eq 'Absent' -and $Dominates) { return 'Zero' }
                return 'Unknown'
            }
            return 'NonZero'
        }

        <#
        .SYNOPSIS
        Tracks possible keys and rejects unprovable request-table merges.
        .DESCRIPTION
        Checks all constant keys across plus operands and prior additions. Only an
        unconditional replacement discards the previous set of possible keys.
        .PARAMETER Assignment
        Whole-table assignment or addition.
        .PARAMETER Dominates
        True if this statement always executes before the request.
        .PARAMETER KnownKeys
        Case-insensitive key set reaching this statement.
        #>
        function Test-RedirectTableMerge {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][AssignmentStatementAst]$Assignment,
                [Parameter(Mandatory)][bool]$Dominates,
                [Parameter(Mandatory)][hashtable]$KnownKeys
            )
            if (-not (Test-AstIsPureHashtableExpr -Node $Assignment.Right)) { return $false }
            $adding = $Assignment.Operator -eq [TokenKind]::PlusEquals
            $incoming = @{}
            foreach ($table in @(Get-TopLevelHashtableNode -Node $Assignment.Right)) {
                foreach ($pair in $table.KeyValuePairs) {
                    $key = Get-ConstantKeyString -KeyAst $pair.Item1
                    if ($null -eq $key -or $incoming.ContainsKey($key)) { return $false }
                    if ($adding -and $KnownKeys.ContainsKey($key)) { return $false }
                    $incoming[$key] = $true
                }
            }
            if ($Dominates -and -not $adding) { $KnownKeys.Clear() }
            foreach ($key in $incoming.Keys) { $KnownKeys[$key] = $true }
            return $true
        }

        <#
        .SYNOPSIS
        Evaluates one assignment's effect on the MaximumRedirection state of SplatName reaching CommandNode.
        .DESCRIPTION
        Tracks Unknown, Absent, Zero, and NonZero states across whole = replacements, += merges, and single-key writes.
        .PARAMETER Assignment
        Preceding AssignmentStatementAst in ScopeAst.
        .PARAMETER SplatName
        Target splat variable name.
        .PARAMETER CommandNode
        HTTP CommandAst being checked.
        .PARAMETER ScopeAst
        Enclosing function or root AST.
        .PARAMETER CurrentState
        Prior MaximumRedirection key state.
        .PARAMETER KnownKeys
        Request keys that could collide with a later addition.
        #>
        function Step-RedirectZeroState {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][AssignmentStatementAst]$Assignment,
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][CommandAst]$CommandNode,
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [Parameter(Mandatory)][string]$CurrentState,
                [Parameter(Mandatory)][hashtable]$KnownKeys
            )
            $isWhole = ($Assignment.Left -is [VariableExpressionAst]) -and ($Assignment.Left.VariablePath.UserPath -eq $SplatName)
            $isKey = (-not $isWhole) -and (Test-IsSplatKeyTarget -LeftAst $Assignment.Left -SplatName $SplatName -KeyName 'MaximumRedirection' -KnownKeys $KnownKeys)
            if (-not $isWhole -and -not $isKey) { return $CurrentState }
            $dominates = Test-StatementDominatesTarget -StatementNode $Assignment -TargetNode $CommandNode -ScopeAst $ScopeAst
            if ($isKey) {
                $isKeyZero = ($Assignment.Operator -eq [TokenKind]::Equals) -and (Test-IsZeroIntegerAst -Node $Assignment.Right)
                if (-not $isKeyZero) { return 'NonZero' }
                if ($dominates -or $CurrentState -eq 'Zero') { return 'Zero' }
                return 'Unknown'
            }
            if (-not (Test-RedirectTableMerge -Assignment $Assignment -Dominates $dominates -KnownKeys $KnownKeys)) { return 'Unknown' }
            if ($Assignment.Operator -eq [TokenKind]::Equals) {
                return (Resolve-WholeRedirectAssignmentState -RightAst $Assignment.Right -Dominates $dominates -CurrentState $CurrentState)
            }
            if ($Assignment.Operator -eq [TokenKind]::PlusEquals) {
                return (Resolve-MergeRedirectAssignmentState -RightAst $Assignment.Right -Dominates $dominates -CurrentState $CurrentState)
            }
            return 'Unknown'
        }

        <#
        .SYNOPSIS
        Resolves whether a splatted hashtable provably sets MaximumRedirection = 0 on every path reaching CommandNode.
        .DESCRIPTION
        Inspects AST hashtable entries, merges, and member/index mutations for literal zero values while requiring any zero-setting assignment to dominate CommandNode within ScopeAst.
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
            $knownKeys = @{}
            $state = 'Unknown'
            foreach ($a in @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)) {
                if ($a.Extent.StartOffset -ge $CommandNode.Extent.StartOffset) { break }
                $state = Step-RedirectZeroState -Assignment $a -SplatName $SplatName -CommandNode $CommandNode -ScopeAst $ScopeAst -CurrentState $state -KnownKeys $knownKeys
            }
            return ($state -eq 'Zero')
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
            $params = @()
            if ($ScopeAst -is [FunctionDefinitionAst]) {
                $params = @($ScopeAst.Parameters)
                if ($null -ne $ScopeAst.Body.ParamBlock) { $params += @($ScopeAst.Body.ParamBlock.Parameters) }
            } elseif ($ScopeAst -is [ScriptBlockAst] -and $null -ne $ScopeAst.ParamBlock) {
                $params = @($ScopeAst.ParamBlock.Parameters)
            }
            foreach ($p in $params) {
                if ($null -ne $p -and (Test-AstRepresentsMutexType -Node $p)) {
                    $null = $vars.Add($p.Name.VariablePath.UserPath)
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
        Classifies how a single CatchClauseAst interacts with System.Threading.AbandonedMutexException.
        .DESCRIPTION
        Returns Handled for an explicit AbandonedMutexException catch, Intercepted for untyped or base-type catches that swallow abandonment, and None for unrelated exception types.
        .PARAMETER CatchClause
        CatchClauseAst to inspect.
        #>
        function Get-CatchClauseAbandonedOutcome {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][CatchClauseAst]$CatchClause
            )
            if ($CatchClause.CatchTypes.Count -eq 0) { return 'Intercepted' }
            foreach ($ct in $CatchClause.CatchTypes) {
                $name = $ct.TypeName.FullName
                if ($name -match '^(System\.Threading\.)?AbandonedMutexException$') { return 'Handled' }
                if ($name -match '^(System\.)?(SystemException|Exception|Object)$') { return 'Intercepted' }
                $resolvedType = $ct.TypeName.GetReflectionType()
                if ($null -ne $resolvedType -and $resolvedType.IsAssignableFrom([System.Threading.AbandonedMutexException])) {
                    return 'Intercepted'
                }
            }
            return 'None'
        }

        <#
        .SYNOPSIS
        Classifies whether TryStatement handles, intercepts, or propagates AbandonedMutexException for WaitCall.
        .DESCRIPTION
        Inspects TryStatement.CatchClauses in order when WaitCall lies inside TryStatement.Body, returning Handled, Intercepted, or Propagates.
        .PARAMETER TryStatement
        Candidate enclosing TryStatementAst.
        .PARAMETER WaitCall
        WaitOne InvokeMemberExpressionAst.
        #>
        function Test-TryCatchesAbandonedMutex {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][TryStatementAst]$TryStatement,
                [Parameter(Mandatory)][InvokeMemberExpressionAst]$WaitCall
            )
            $inTryBody = ($TryStatement.Body.Extent.StartOffset -le $WaitCall.Extent.StartOffset) -and
                ($WaitCall.Extent.EndOffset -le $TryStatement.Body.Extent.EndOffset)
            if (-not $inTryBody) { return 'Propagates' }
            foreach ($clause in $TryStatement.CatchClauses) {
                $match = Get-CatchClauseAbandonedOutcome -CatchClause $clause
                if ($match -eq 'None') { continue }
                $body = $clause.Body.Statements
                if ($body.Count -eq 1 -and $body[0] -is [ThrowStatementAst] -and $null -eq $body[0].Pipeline) { return 'Propagates' }
                return $match
            }
            return 'Propagates'
        }

        <#
        .SYNOPSIS
        Tests whether a WaitOne invocation executes directly inside a try body catching AbandonedMutexException without interception by an inner catch.
        .DESCRIPTION
        Stops ancestor traversal at function definitions, deferred script blocks, or any intervening catch clause that intercepts AbandonedMutexException before an outer typed handler can run.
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
                if ($parent -is [TryStatementAst]) {
                    $outcome = Test-TryCatchesAbandonedMutex -TryStatement $parent -WaitCall $WaitCall
                    if ($outcome -eq 'Handled') { return $true }
                    if ($outcome -eq 'Intercepted') { return $false }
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
                        $arg = Get-UnwrappedAstExpression -Node (Get-CommandParameterValueAst -Command $Command -Index $i)
                        if ($arg -is [VariableExpressionAst]) { return $arg.VariablePath.UserPath }
                    }
                    $expectVal = ($null -eq $el.Argument)
                    continue
                }
                if ($expectVal) { $expectVal = $false; continue }
                $posArgs.Add($el)
            }
            if ($posArgs.Count -ge 3) {
                $third = Get-UnwrappedAstExpression -Node $posArgs[2]
                if ($third -is [VariableExpressionAst]) { return $third.VariablePath.UserPath }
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
                if ($Node.Arguments.Count -ge 3) {
                    $arg = Get-UnwrappedAstExpression -Node $Node.Arguments[2]
                    if ($arg -is [VariableExpressionAst]) { return $arg.VariablePath.UserPath }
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
        Tests whether an assignment inside FinallyBlock can execute before ReadNode via source order or an enclosing loop.
        .DESCRIPTION
        Returns true when Assignment precedes ReadNode in source order or shares an enclosing LoopStatementAst within FinallyBlock.
        .PARAMETER Assignment
        Local assignment inside FinallyBlock.
        .PARAMETER ReadNode
        VariableExpressionAst read inside a cleanup guard condition.
        .PARAMETER FinallyBlock
        Enclosing Finally StatementBlockAst.
        #>
        function Test-FinallyWriteCanReachRead {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][AssignmentStatementAst]$Assignment,
                [Parameter(Mandatory)][Ast]$ReadNode,
                [Parameter(Mandatory)][StatementBlockAst]$FinallyBlock
            )
            if ($Assignment.Extent.StartOffset -lt $ReadNode.Extent.StartOffset) { return $true }
            $cursor = $ReadNode.Parent
            while ($null -ne $cursor -and $cursor -ne $FinallyBlock) {
                if ($cursor -is [LoopStatementAst] -and (Test-AstNodeDescendantOf -Candidate $Assignment -Ancestor $cursor)) {
                    return $true
                }
                $cursor = $cursor.Parent
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether FlagName remains unclobbered in FinallyBlock before ReadNode evaluates.
        .DESCRIPTION
        Rejects any local assignment in FinallyBlock reaching ReadNode that writes anything other than literal $false to FlagName.
        .PARAMETER FlagName
        Success flag variable name.
        .PARAMETER ReadNode
        VariableExpressionAst read inside the cleanup condition.
        .PARAMETER FinallyBlock
        Enclosing Finally StatementBlockAst.
        #>
        function Test-FlagUnclobberedInFinally {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$FlagName,
                [Parameter(Mandatory)][Ast]$ReadNode,
                [Parameter(Mandatory)][StatementBlockAst]$FinallyBlock
            )
            foreach ($a in @(Get-LocalScopeAssignment -ScopeAst $FinallyBlock)) {
                if ($a.Left -isnot [VariableExpressionAst] -or $a.Left.VariablePath.UserPath -ne $FlagName) { continue }
                if (-not (Test-FinallyWriteCanReachRead -Assignment $a -ReadNode $ReadNode -FinallyBlock $FinallyBlock)) { continue }
                $setsFalse = ($a.Operator -eq [TokenKind]::Equals) -and (Test-IsBoolLiteralAst -Node $a.Right -Expected $false)
                if (-not $setsFalse) { return $false }
            }
            return $true
        }

        <#
        .SYNOPSIS
        Checks whether a backup-deletion AST node inside a finally block is positively guarded by an unclobbered post-replace success flag.
        .DESCRIPTION
        Delegates to Test-TargetInsidePositiveIfBranch while verifying the flag read in the guard condition is not clobbered by an intervening assignment in FinallyBlock.
        .PARAMETER DeleteNode
        The Remove-Item or File.Delete AST node inside the finally block.
        .PARAMETER FinallyBlock
        The enclosing Finally StatementBlockAst.
        .PARAMETER SuccessFlags
        Validated success flag variable names initialized to $false before replace and set to $true only after replace succeeds.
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
                $n -is [VariableExpressionAst] -and
                ($n.VariablePath.UserPath -in $SuccessFlags) -and
                (Test-FlagUnclobberedInFinally -FlagName $n.VariablePath.UserPath -ReadNode $n -FinallyBlock $FinallyBlock)
            }
            return (Test-TargetInsidePositiveIfBranch -TargetNode $DeleteNode -BoundaryAst $FinallyBlock -PredicateCheck $flagPredicate)
        }

        <#
        .SYNOPSIS
        Finds catch clauses that can receive a failed replacement.
        .DESCRIPTION
        Checks nested handlers up to the try owning the cleanup, not unrelated catches.
        .PARAMETER ReplaceNode
        File replacement call.
        .PARAMETER OuterTry
        Enclosing try whose finally deletes the backup.
        .PARAMETER FlagName
        Candidate success variable.
        #>
        function Test-ReplaceCatchClobbersFlag {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$ReplaceNode,
                [Parameter(Mandatory)][TryStatementAst]$OuterTry,
                [Parameter(Mandatory)][string]$FlagName
            )
            $cursor = $ReplaceNode.Parent
            while ($null -ne $cursor) {
                if ($cursor -is [TryStatementAst] -and
                    (Test-AstNodeDescendantOf -Candidate $ReplaceNode -Ancestor $cursor.Body) -and
                    (Test-FlagClobberedByCatch -FlagName $FlagName -TryStatement $cursor)) { return $true }
                if ($cursor -eq $OuterTry) { break }
                $cursor = $cursor.Parent
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether any catch clause of TryStatement writes a non-false value to FlagName.
        .DESCRIPTION
        Rejects success flags that a catch clause sets to $true or an unknown value after replacement throws.
        .PARAMETER FlagName
        Success flag variable name.
        .PARAMETER TryStatement
        Enclosing TryStatementAst.
        #>
        function Test-FlagClobberedByCatch {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$FlagName,
                [Parameter(Mandatory)][TryStatementAst]$TryStatement
            )
            foreach ($clause in $TryStatement.CatchClauses) {
                foreach ($a in @(Get-LocalScopeAssignment -ScopeAst $clause.Body)) {
                    if ($a.Left -isnot [VariableExpressionAst] -or $a.Left.VariablePath.UserPath -ne $FlagName) { continue }
                    $setsFalse = ($a.Operator -eq [TokenKind]::Equals) -and (Test-IsBoolLiteralAst -Node $a.Right -Expected $false)
                    if (-not $setsFalse) { return $true }
                }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Collects validated post-replace success flag variable names for ReplaceNode inside TryStatement.
        .DESCRIPTION
        Finds variables assigned $true inside TryStatement.Body after ReplaceNode (without an intervening swallowing catch), initialized to $false before ReplaceNode, and unclobbered in TryStatement.CatchClauses.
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
                (Test-IsBoolLiteralAst -Node $n.Right -Expected $true) -and
                (Test-StatementDominatesTarget -StatementNode $ReplaceNode -TargetNode $n -ScopeAst $TryStatement)
            }, $false) | ForEach-Object -Process { $_.Left.VariablePath.UserPath } | Select-Object -Unique)
            return [string[]]@($candidates | Where-Object -FilterScript {
                (Test-FlagInitializedFalseBeforeReplace -FlagName $_ -ReplaceNode $ReplaceNode -ScopeAst $ScopeAst) -and
                (-not (Test-ReplaceCatchClobbersFlag -FlagName $_ -ReplaceNode $ReplaceNode -OuterTry $TryStatement))
            })
        }

        <#
        .SYNOPSIS
        Tests whether an argument AST references VariableName by AST VariablePath.UserPath identity.
        .DESCRIPTION
        Matches unbraced ($backup) and braced (${backup}) variable expressions inside path arguments without relying on source text regexes.
        .PARAMETER Node
        Argument AST node to inspect.
        .PARAMETER VariableName
        Expected variable UserPath.
        #>
        function Test-AstReferencesVariable {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter()][AllowNull()][Ast]$Node,
                [Parameter(Mandatory)][string]$VariableName
            )
            if ($null -eq $Node) { return $false }
            $targetName = $VariableName
            return (@($Node.FindAll({
                param($v)
                $v -is [VariableExpressionAst] -and $v.VariablePath.UserPath -eq $targetName
            }, $false)).Count -gt 0)
        }

        <#
        .SYNOPSIS
        Tests whether a resolved Remove-Item parameter name is a SwitchParameter.
        .DESCRIPTION
        Looks up ResolvedName in the cached Remove-Item parameter metadata to avoid treating switch flags as value-consuming parameters.
        .PARAMETER ResolvedName
        Canonical Remove-Item parameter name or $null when unresolved.
        #>
        function Test-RemoveItemParameterIsSwitch {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter()][AllowNull()][AllowEmptyString()][string]$ResolvedName
            )
            if ([string]::IsNullOrEmpty($ResolvedName)) { return $false }
            return ($script:RemoveItemParameters[$ResolvedName].ParameterType -eq [System.Management.Automation.SwitchParameter])
        }

        <#
        .SYNOPSIS
        Tests whether a Remove-Item CommandAst targets VariableName through named or positional path arguments.
        .DESCRIPTION
        Resolves Remove-Item parameters using real cmdlet metadata so switch parameters do not consume positional paths and both $var and ${var} path references are detected.
        .PARAMETER Command
        Remove-Item CommandAst to inspect.
        .PARAMETER VariableName
        Backup path variable UserPath.
        #>
        function Test-RemoveItemTargetsVariable {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command,
                [Parameter(Mandatory)][string]$VariableName
            )
            $expectVal = $false
            for ($i = 1; $i -lt $Command.CommandElements.Count; $i++) {
                $el = $Command.CommandElements[$i]
                if ($el -is [CommandParameterAst]) {
                    $resolved = Resolve-CmdletParameterName -ParameterMap $script:RemoveItemParameters -ParameterName $el.ParameterName
                    if ($resolved -in @('LiteralPath', 'Path') -and
                        (Test-AstReferencesVariable -Node (Get-CommandParameterValueAst -Command $Command -Index $i) -VariableName $VariableName)) {
                        return $true
                    }
                    $expectVal = ($null -eq $el.Argument) -and (-not (Test-RemoveItemParameterIsSwitch -ResolvedName $resolved))
                    continue
                }
                if ($expectVal) { $expectVal = $false; continue }
                if (Test-AstReferencesVariable -Node $el -VariableName $VariableName) { return $true }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Finds Remove-Item or File.Delete nodes referencing BackupVar by AST variable identity inside FinallyBlock.
        .DESCRIPTION
        Inspects path arguments of Remove-Item and Delete() calls using VariablePath.UserPath so braced and unbraced backup variable spellings are both audited.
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
            $targetBackup = $BackupVar
            return [Ast[]]@($FinallyBlock.FindAll({
                param($n)
                ($n -is [CommandAst] -and $n.GetCommandName() -eq 'Remove-Item' -and (Test-RemoveItemTargetsVariable -Command $n -VariableName $targetBackup)) -or
                ($n -is [InvokeMemberExpressionAst] -and $n.Member -is [StringConstantExpressionAst] -and $n.Member.Value -eq 'Delete' -and $n.Arguments.Count -ge 1 -and (Test-AstReferencesVariable -Node $n.Arguments[0] -VariableName $targetBackup))
            }, $true))
        }

        <#
        .SYNOPSIS
        Returns all enclosing TryStatementAst nodes in the same execution scope that define a Finally block protecting Node.
        .DESCRIPTION
        Continues past inner TryStatementAst nodes without a Finally block while stopping at function definitions and deferred script blocks, and excludes any TryStatementAst whose own Finally block contains Node.
        .PARAMETER Node
        AST node inside a potential try statement.
        #>
        function Get-EnclosingTryWithFinally {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.TryStatementAst[]])]
            param (
                [Parameter(Mandatory)][Ast]$Node
            )
            $enclosingTries = [System.Collections.Generic.List[TryStatementAst]]::new()
            $parent = $Node.Parent
            while ($null -ne $parent) {
                if ($parent -is [FunctionDefinitionAst]) { break }
                if ($parent -is [ScriptBlockExpressionAst] -and -not (Test-IsImmediateScriptBlock -ScriptBlockExpr $parent -AllowCallOperator $true)) { break }
                if ($parent -is [TryStatementAst] -and $null -ne $parent.Finally) {
                    $inOwnFinally = ($parent.Finally.Extent.StartOffset -le $Node.Extent.StartOffset) -and ($Node.Extent.EndOffset -le $parent.Finally.Extent.EndOffset)
                    if (-not $inOwnFinally) { $enclosingTries.Add($parent) }
                }
                $parent = $parent.Parent
            }
            return $enclosingTries.ToArray()
        }

        <#
        .SYNOPSIS
        Finds File.Replace and Invoke-BridgeFileReplace call sites whose finally block deletes the backup without a valid positive post-replace success flag.
        .DESCRIPTION
        Collects direct File.Replace and Invoke-BridgeFileReplace calls inside enclosing try/finally blocks, validates that success flags start false before the attempt and remain unclobbered into the cleanup guard, and verifies backup deletions are positively guarded by those flags.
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
                $scope = Get-EnclosingFunctionOrRoot -Node $replace -RootAst $Ast
                foreach ($tryStmt in @(Get-EnclosingTryWithFinally -Node $replace)) {
                    $successFlags = @(Get-ReplaceValidSuccessFlag -ReplaceNode $replace -TryStatement $tryStmt -ScopeAst $scope)
                    foreach ($del in @(Get-FinallyBackupDeleteNode -FinallyBlock $tryStmt.Finally -BackupVar $backupVar)) {
                        if (-not (Test-BackupDeleteGuardedByFlag -DeleteNode $del -FinallyBlock $tryStmt.Finally -SuccessFlags $successFlags)) {
                            $violations.Add("${Path}:$($del.Extent.StartLineNumber) [M3f] File.Replace finally block deletes backup `$$backupVar without a positive post-replace success flag initialized false before replace.")
                        }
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
        It -Name 'Checks <Rule> for <Case>' -ForEach @(
            @{ Rule = 'M3a'; Case = 'optional support'; Valid = $false; Code = '$supported = (Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey("NoEnumerate"); $s = @{}; if ($supported -and $preserve) { $s.NoEnumerate = $true }; ConvertFrom-Json @s' }
            @{ Rule = 'M3a'; Case = 'optional saved probe'; Valid = $false; Code = '$supported = (Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey("NoEnumerate") -and $preserve; $s = @{}; if ($supported) { $s.NoEnumerate = $true }; ConvertFrom-Json @s' }
            @{ Rule = 'M3a'; Case = 'optional direct call'; Valid = $true; Code = 'if ($preserve -and (Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey("NoEnumerate")) { ConvertFrom-Json -InputObject $raw -NoEnumerate }' }
            @{ Rule = 'M3b'; Case = 'projection -Property Source'; Valid = $true; Code = '$bin = (Get-Command Get-* | Select-Object -First 1 | Select-Object -Property Source).Source' }
            @{ Rule = 'M3b'; Case = 'projection -ExpandProperty Source'; Valid = $false; Code = '$bin = (Get-Command Get-* | Select-Object -First 1 | Select-Object -ExpandProperty Source).Source' }
            @{ Rule = 'M3b'; Case = 'projection @args'; Valid = $false; Code = '$bin = (Get-Command Get-* | Select-Object -First 1 | Select-Object @args).Source' }
            @{ Rule = 'M3d'; Case = 'duplicate RHS'; Valid = $false; Code = '$req = @{ MaximumRedirection = 5 }; $req = (@{ Uri = "a"; MaximumRedirection = 0 } + @{ URI = "b" }); Invoke-WebRequest @req' }
            @{ Rule = 'M3d'; Case = 'duplicate left'; Valid = $false; Code = '$req = @{ Uri = "old" }; $req += @{ Uri = "new"; MaximumRedirection = 0 }; Invoke-WebRequest @req' }
            @{ Rule = 'M3d'; Case = 'member collision'; Valid = $false; Code = '$req = @{}; $req.Uri = "old"; $req += @{ Uri = "new"; MaximumRedirection = 0 }; Invoke-WebRequest @req' }
            @{ Rule = 'M3d'; Case = 'earlier merge'; Valid = $false; Code = '$req = @{}; $req += @{ Uri = "old" }; $req += @{ Uri = "new"; MaximumRedirection = 0 }; Invoke-WebRequest @req' }
            @{ Rule = 'M3d'; Case = 'distinct keys'; Valid = $true; Code = '$req = (@{ Uri = "a" } + @{ MaximumRedirection = 0 }); Invoke-WebRequest @req' }
            @{ Rule = 'M3d'; Case = 'distinct additions'; Valid = $true; Code = '$req = @{ Uri = "a" }; $req += @{ TimeoutSec = 10 }; $req += @{ MaximumRedirection = 0 }; Invoke-WebRequest @req' }
            @{ Rule = 'M3e'; Case = 'bare rethrow'; Valid = $true; Code = 'param([System.Threading.Mutex]$m) try { try { $m.WaitOne() } catch { throw } } catch [System.Threading.AbandonedMutexException] { $locked = $true }' }
            @{ Rule = 'M3e'; Case = 'unhandled rethrow'; Valid = $false; Code = 'param([System.Threading.Mutex]$m) try { $m.WaitOne() } catch [System.Threading.AbandonedMutexException] { throw }' }
            @{ Rule = 'M3e'; Case = 'typed rethrow'; Valid = $true; Code = 'param([System.Threading.Mutex]$m) try { try { $m.WaitOne() } catch [System.Exception] { throw } } catch [System.Threading.AbandonedMutexException] { $locked = $true }' }
            @{ Rule = 'M3f'; Case = 'clobbering catch'; Valid = $false; Code = '$ok = $false; try { try { [IO.File]::Replace($tmp, $dest, $backup); $ok = $true } catch { $ok = $true } } finally { if ($ok) { Remove-Item -LiteralPath $backup } }' }
            @{ Rule = 'M3f'; Case = 'resetting catch'; Valid = $true; Code = '$ok = $false; try { try { [IO.File]::Replace($tmp, $dest, $backup); $ok = $true } catch { $ok = $false } } finally { if ($ok) { Remove-Item -LiteralPath $backup } }' }
            @{ Rule = 'M3f'; Case = 'skipped replace'; Valid = $false; Code = '$ok = $false; try { if ($exists) { [IO.File]::Replace($tmp, $dest, $backup) }; $ok = $true } finally { if ($ok) { Remove-Item -LiteralPath $backup } }' }
            @{ Rule = 'M3f'; Case = 'branch-local success'; Valid = $true; Code = '$ok = $false; try { if ($exists) { [IO.File]::Replace($tmp, $dest, $backup); $ok = $true } } finally { if ($ok) { Remove-Item -LiteralPath $backup } }' }
        ) -Test {
            $params = @{
                Source = $Code
                Path = if ($Rule -eq 'M3a') { 'BridgeWatcher/Private/New-BridgeConfiguration.ps1' } else { 'BridgeWatcher/Private/Sample.ps1' }
                RequireLegacyJsonProbe = $Rule -eq 'M3a'
                IncludeHttpRedirectCheck = $Rule -eq 'M3d'
            }
            $issues = @(Get-RuntimeSafetyViolation @params)
            if ($Valid) {
                $issues | Should -BeNullOrEmpty
            } else {
                $issues | Should -Match -RegularExpression "\[$Rule\]"
            }
        }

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

            $m3aFailCases = @(
                @{
                    Path = 'BridgeWatcher/Private/New-BridgeConfiguration.ps1'
                    Legacy = $false
                    Source = "`$jsonArgs = @{ InputObject = `$raw }`nif (`$preserveRoot) { `$jsonArgs.NoEnumerate = `$true }`nConvertFrom-Json @jsonArgs"
                },
                @{
                    Path = 'BridgeWatcher/Private/New-BridgeConfiguration.ps1'
                    Legacy = $false
                    Source = "`$jsonArgs = @{ InputObject = `$raw; NoEnumerate = `$true }`nConvertFrom-Json @jsonArgs -NoEnumerate:`$false"
                },
                @{
                    Path = 'BridgeWatcher/Private/Sample.ps1'
                    Legacy = $true
                    Source = "`$cmd = Get-Command -Name Write-Output`nif (`$cmd.Parameters.ContainsKey('NoEnumerate')) { ConvertFrom-Json -InputObject `$raw -NoEnumerate }"
                },
                @{
                    Path = 'BridgeWatcher/Private/Sample.ps1'
                    Legacy = $true
                    Source = "`$supported = `$true`nif (`$supported) { `$supported = (Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey('NoEnumerate'); ConvertFrom-Json -InputObject `$raw -NoEnumerate }"
                }
            )
            foreach ($case in $m3aFailCases) {
                @(Get-RuntimeSafetyViolation -Source $case.Source -Path $case.Path -RequireLegacyJsonProbe $case.Legacy) | Should -Match -RegularExpression '\[M3a\]'
            }

            $validSplat = @'
$jsonArgs = @{ InputObject = $raw }
if ((Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey('NoEnumerate')) {
    $jsonArgs['NoEnumerate'] = $true
}
ConvertFrom-Json @jsonArgs
'@
            @(Get-RuntimeSafetyViolation -Source $validSplat -Path 'BridgeWatcher/Private/New-BridgeConfiguration.ps1' -RequireLegacyJsonProbe $true) | Should -BeNullOrEmpty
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

            $m3bExtraFail = @(
                '$bin = (Get-Command Get-*,Set-* | Select-Object -First 1 -Las 1).Source',
                '$bin = (Get-Command Get-*,Set-* | Select-Object -First 1 -Ind 0).Source',
                '$bin = (Get-Command Get-*,Set-* | Select-Object -First 1 -In 0).Source',
                '$bin = @((Get-Command Get-*,Set-* | Select-Object -First 1); Get-Command Get-*,Set-*).Source'
            )
            foreach ($src in $m3bExtraFail) {
                @(Get-RuntimeSafetyViolation -Source $src -Path 'scripts/Sample.ps1') | Should -Match -RegularExpression '\[M3b\]'
            }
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
$req3 = @{ Uri = $url }
$req3 += @{ MaximumRedirection = 0 }
Invoke-WebRequest @req3
'@
            @(Get-RuntimeSafetyViolation -Source $safeSplat -Path 'BridgeWatcher/Private/Sample.ps1' -IncludeHttpRedirectCheck $true) | Should -BeNullOrEmpty

            $failedMerge = @'
$req = @{ Uri = $url; MaximumRedirection = 5 }
$req += @{ MaximumRedirection = 0 }
Invoke-WebRequest @req
'@
            @(Get-RuntimeSafetyViolation -Source $failedMerge -Path 'BridgeWatcher/Private/Sample.ps1' -IncludeHttpRedirectCheck $true) | Should -Match -RegularExpression '\[M3d\]'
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

            $m3eExtraFail = @(
                "param([System.Threading.Mutex]`$m)`n`$locked = `$m.WaitOne(5000)",
                "`$m = [System.Threading.Mutex]::new(`$false, 'Global\bw')`ntry { try { `$m.WaitOne(5000) } catch {} } catch [System.Threading.AbandonedMutexException] { `$locked = `$true }",
                "`$m = [System.Threading.Mutex]::new(`$false, 'Global\bw')`ntry { try { `$m.WaitOne(5000) } catch [System.Exception] {} } catch [System.Threading.AbandonedMutexException] { `$locked = `$true }"
            )
            foreach ($src in $m3eExtraFail) {
                @(Get-RuntimeSafetyViolation -Source $src -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M3e\]'
            }

            $outerAfterUnrelatedInner = @'
$m = [System.Threading.Mutex]::new($false, 'Global\bw')
try {
    try {
        $locked = $m.WaitOne(5000)
    } catch [System.IO.IOException] {
        $locked = $false
    }
} catch [System.Threading.AbandonedMutexException] {
    $locked = $true
}
'@
            @(Get-RuntimeSafetyViolation -Source $outerAfterUnrelatedInner -Path 'BridgeWatcher/Private/Sample.ps1') | Should -BeNullOrEmpty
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

            $m3fExtraFail = @(
                "`$replaced = `$false`ntry { [System.IO.File]::Replace(`$tmp, `$dest, `$backup, `$true); `$replaced = `$true } finally { `$replaced = `$true; if (`$replaced -and (Test-Path -LiteralPath `$backup)) { Remove-Item -LiteralPath `$backup -Force } }",
                "try { [System.IO.File]::Replace(`$tmp, `$dest, `$backup, `$true) } finally { Remove-Item -LiteralPath `${backup} -Force }",
                "try { [System.IO.File]::Replace(`$tmp, `$dest, `$backup, `$true) } finally { [System.IO.File]::Delete(`${backup}) }",
                "try { try { [System.IO.File]::Replace(`$tmp, `$dest, `$backup, `$true) } catch { throw } } finally { Remove-Item -LiteralPath `$backup -Force }"
            )
            foreach ($src in $m3fExtraFail) {
                @(Get-RuntimeSafetyViolation -Source $src -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M3f\]'
            }
        }
    }
}
