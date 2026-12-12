using namespace System.Management.Automation.Language

Describe -Name 'Cognitive Complexity Guardrail (M1)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath
        $script:MaxComplexity = 15

        <#
        .SYNOPSIS
        Traverses both operands of a non-logical BinaryExpressionAst, inserting a sequence boundary only when both sides contain logical operators.
        .DESCRIPTION
        Preserves logical operators inside comparisons like ($a -and $b) -eq $true without splitting homogeneous outer chains such as $a -and $b -eq $c -and $d.
        .PARAMETER Node
        Non-logical BinaryExpressionAst to inspect.
        .PARAMETER Operators
        Ordered list receiving collected logical operator strings.
        #>
        function Add-NonLogicalBinaryBooleanOperator {
            [CmdletBinding()]
            [OutputType([void])]
            param (
                [Parameter(Mandatory)][BinaryExpressionAst]$Node,
                [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Operators
            )
            $leftOps = [System.Collections.Generic.List[string]]::new()
            $rightOps = [System.Collections.Generic.List[string]]::new()
            Add-BooleanOperatorInOrder -Node $Node.Left -Operators $leftOps
            Add-BooleanOperatorInOrder -Node $Node.Right -Operators $rightOps
            foreach ($op in $leftOps) { $Operators.Add($op) }
            if ($leftOps.Count -gt 0 -and $rightOps.Count -gt 0) { $Operators.Add('SEP') }
            foreach ($op in $rightOps) { $Operators.Add($op) }
        }

        <#
        .SYNOPSIS
        Collects logical operator tokens from a boolean expression in exact in-order traversal.
        .DESCRIPTION
        Walks BinaryExpressionAst left-to-right (Left, Operator, Right) and unwraps parentheses, comparisons, unary operators, casts, and single-expression pipelines so operator sequences reflect evaluation order rather than outer expression start offsets.
        .PARAMETER Node
        AST expression node to traverse.
        .PARAMETER Operators
        Ordered list populated with operator token kind strings.
        #>
        function Add-BooleanOperatorInOrder {
            [CmdletBinding()]
            [OutputType([void])]
            param (
                [Parameter()][AllowNull()][Ast]$Node,
                [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Operators
            )
            if ($null -eq $Node) { return }
            if ($Node -is [BinaryExpressionAst] -and $Node.Operator -in @([TokenKind]::And, [TokenKind]::Or)) {
                Add-BooleanOperatorInOrder -Node $Node.Left -Operators $Operators
                $Operators.Add($Node.Operator.ToString())
                Add-BooleanOperatorInOrder -Node $Node.Right -Operators $Operators
                return
            }
            if ($Node -is [BinaryExpressionAst]) {
                Add-NonLogicalBinaryBooleanOperator -Node $Node -Operators $Operators
                return
            }
            if ($Node -is [PipelineChainAst]) {
                Add-BooleanOperatorInOrder -Node $Node.LhsPipelineChain -Operators $Operators
                $Operators.Add($Node.Operator.ToString())
                Add-BooleanOperatorInOrder -Node $Node.RhsPipeline -Operators $Operators
                return
            }
            if ($Node -is [ParenExpressionAst]) {
                Add-BooleanOperatorInOrder -Node $Node.Pipeline -Operators $Operators
                return
            }
            if ($Node -is [CommandExpressionAst]) {
                Add-BooleanOperatorInOrder -Node $Node.Expression -Operators $Operators
                return
            }
            if ($Node -is [UnaryExpressionAst] -or $Node -is [ConvertExpressionAst]) {
                Add-BooleanOperatorInOrder -Node $Node.Child -Operators $Operators
                return
            }
            if ($Node -is [PipelineAst] -and $Node.PipelineElements.Count -eq 1 -and $Node.PipelineElements[0] -is [CommandExpressionAst]) {
                Add-BooleanOperatorInOrder -Node $Node.PipelineElements[0].Expression -Operators $Operators
            }
        }

        <#
        .SYNOPSIS
        Counts logical operator sequence changes inside a boolean expression AST.
        .DESCRIPTION
        Collects logical operators in in-order traversal and adds one for each change of operator kind across -and, -or, &&, and ||, resetting sequence tracking across non-logical binary boundaries.
        .PARAMETER Expression
        The AST expression node to inspect.
        #>
        function Measure-BooleanOperatorSequence {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter()][AllowNull()][Ast]$Expression
            )
            if ($null -eq $Expression) { return 0 }
            $ops = [System.Collections.Generic.List[string]]::new()
            Add-BooleanOperatorInOrder -Node $Expression -Operators $ops
            $score = 0
            $previousKind = $null
            foreach ($kind in $ops) {
                if ($kind -eq 'SEP') {
                    $previousKind = $null
                    continue
                }
                if ($kind -ne $previousKind) {
                    $score++
                    $previousKind = $kind
                }
            }
            return $score
        }

        <#
        .SYNOPSIS
        Tests whether a descendant AST node is enclosed by a structural boundary below RootNode.
        .DESCRIPTION
        Walks Parent links from Candidate up to RootNode and returns true if any intermediate ancestor is a structural statement, ternary, or nested script block handled separately.
        .PARAMETER Candidate
        Descendant AST node under inspection.
        .PARAMETER RootNode
        The root leaf statement AST node currently being scored.
        #>
        function Test-HasIntermediateStructuralAncestor {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Candidate,
                [Parameter(Mandatory)][Ast]$RootNode
            )
            if ($Candidate -eq $RootNode) { return $false }
            $cursor = $Candidate.Parent
            while ($null -ne $cursor -and $cursor -ne $RootNode) {
                $isBoundary = ($cursor -is [IfStatementAst]) -or
                    ($cursor -is [SwitchStatementAst]) -or
                    ($cursor -is [LoopStatementAst]) -or
                    ($cursor -is [TryStatementAst]) -or
                    ($cursor -is [TernaryExpressionAst]) -or
                    ($cursor -is [ScriptBlockExpressionAst]) -or
                    ($cursor -is [FunctionDefinitionAst])
                if ($isBoundary) { return $true }
                $cursor = $cursor.Parent
            }
            return $false
        }

        <#
        .SYNOPSIS
        Scores the cognitive complexity contribution of an IfStatementAst.
        .DESCRIPTION
        Applies +1 + nesting for the initial if clause, +1 without nesting for elseif and else clauses, plus condition complexity and nested body scores.
        .PARAMETER Node
        The IfStatementAst node to score.
        .PARAMETER Nesting
        Current nesting depth.
        .PARAMETER FunctionName
        Name of the enclosing function for direct recursion detection.
        .PARAMETER RecursionState
        Shared hashtable recording whether direct recursion was observed in the enclosing function.
        #>
        function Measure-IfStatementComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter(Mandatory)][IfStatementAst]$Node,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName,
                [Parameter(Mandatory)][hashtable]$RecursionState
            )
            $score = 0
            for ($i = 0; $i -lt $Node.Clauses.Count; $i++) {
                $score += if ($i -eq 0) { 1 + $Nesting } else { 1 }
                $score += Measure-AstCognitiveComplexity -Node $Node.Clauses[$i].Item1 -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState
                $score += Measure-AstCognitiveComplexity -Node $Node.Clauses[$i].Item2 -Nesting ($Nesting + 1) -FunctionName $FunctionName -RecursionState $RecursionState
            }
            if ($null -ne $Node.ElseClause) {
                $score += 1
                $score += Measure-AstCognitiveComplexity -Node $Node.ElseClause -Nesting ($Nesting + 1) -FunctionName $FunctionName -RecursionState $RecursionState
            }
            return $score
        }

        <#
        .SYNOPSIS
        Scores the cognitive complexity contribution of a loop or switch AST node.
        .DESCRIPTION
        Adds +1 + nesting for the control construct, scores switch subjects, for initializers and iterators, and loop conditions, and scores child bodies at nesting + 1.
        .PARAMETER Node
        The loop or switch AST node to score.
        .PARAMETER Nesting
        Current nesting depth.
        .PARAMETER FunctionName
        Name of the enclosing function for direct recursion detection.
        .PARAMETER RecursionState
        Shared hashtable recording whether direct recursion was observed in the enclosing function.
        #>
        function Measure-LoopOrSwitchComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName,
                [Parameter(Mandatory)][hashtable]$RecursionState
            )
            $score = 1 + $Nesting
            if ($Node -is [SwitchStatementAst]) {
                $score += Measure-AstCognitiveComplexity -Node $Node.Condition -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState
                foreach ($clause in $Node.Clauses) {
                    $score += Measure-AstCognitiveComplexity -Node $clause.Item2 -Nesting ($Nesting + 1) -FunctionName $FunctionName -RecursionState $RecursionState
                }
                if ($null -ne $Node.Default) {
                    $score += Measure-AstCognitiveComplexity -Node $Node.Default -Nesting ($Nesting + 1) -FunctionName $FunctionName -RecursionState $RecursionState
                }
                return $score
            }
            if ($Node -is [ForStatementAst]) {
                $score += Measure-AstCognitiveComplexity -Node $Node.Initializer -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState
                $score += Measure-AstCognitiveComplexity -Node $Node.Iterator -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState
            }
            if ($Node.PSObject.Properties['Condition'] -and $null -ne $Node.Condition) {
                $score += Measure-AstCognitiveComplexity -Node $Node.Condition -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState
            }
            $score += Measure-AstCognitiveComplexity -Node $Node.Body -Nesting ($Nesting + 1) -FunctionName $FunctionName -RecursionState $RecursionState
            return $score
        }

        <#
        .SYNOPSIS
        Scores the cognitive complexity contribution of a TryStatementAst.
        .DESCRIPTION
        Scores the try and finally bodies at current nesting and adds +1 + nesting for each catch clause with its body at nesting + 1.
        .PARAMETER Node
        The TryStatementAst node to score.
        .PARAMETER Nesting
        Current nesting depth.
        .PARAMETER FunctionName
        Name of the enclosing function for direct recursion detection.
        .PARAMETER RecursionState
        Shared hashtable recording whether direct recursion was observed in the enclosing function.
        #>
        function Measure-TryStatementComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter(Mandatory)][TryStatementAst]$Node,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName,
                [Parameter(Mandatory)][hashtable]$RecursionState
            )
            $score = Measure-AstCognitiveComplexity -Node $Node.Body -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState
            foreach ($catchClause in $Node.CatchClauses) {
                $score += 1 + $Nesting
                $score += Measure-AstCognitiveComplexity -Node $catchClause.Body -Nesting ($Nesting + 1) -FunctionName $FunctionName -RecursionState $RecursionState
            }
            if ($null -ne $Node.Finally) {
                $score += Measure-AstCognitiveComplexity -Node $Node.Finally -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState
            }
            return $score
        }

        <#
        .SYNOPSIS
        Scores a TernaryExpressionAst recursively with increasing nesting for child branches.
        .DESCRIPTION
        Adds +1 + nesting for the ternary, scores its condition complexity, and recursively scores IfTrue and IfFalse at nesting + 1.
        .PARAMETER Node
        The TernaryExpressionAst node to score.
        .PARAMETER Nesting
        Current nesting depth.
        .PARAMETER FunctionName
        Name of the enclosing function for direct recursion detection.
        .PARAMETER RecursionState
        Shared hashtable recording whether direct recursion was observed in the enclosing function.
        #>
        function Measure-TernaryComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter(Mandatory)][TernaryExpressionAst]$Node,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName,
                [Parameter(Mandatory)][hashtable]$RecursionState
            )
            $score = 1 + $Nesting
            $score += Measure-AstCognitiveComplexity -Node $Node.Condition -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState
            $score += Measure-LeafStatementComplexity -Node $Node.IfTrue -Nesting ($Nesting + 1) -FunctionName $FunctionName -RecursionState $RecursionState
            $score += Measure-LeafStatementComplexity -Node $Node.IfFalse -Nesting ($Nesting + 1) -FunctionName $FunctionName -RecursionState $RecursionState
            return $score
        }

        <#
        .SYNOPSIS
        Tests whether a logical expression is enclosed by an outer logical expression through transparent expression wrappers below or at RootNode.
        .DESCRIPTION
        Walks Parent links through CommandExpressionAst, single-element PipelineAst, ParenExpressionAst, UnaryExpressionAst, ConvertExpressionAst, and non-logical BinaryExpressionAst nodes so inner operands of expressions like ($a -and $b) -or ($c -or $d) are not double-counted.
        .PARAMETER Candidate
        Logical BinaryExpressionAst or PipelineChainAst under inspection.
        .PARAMETER RootNode
        Root leaf statement AST node currently being scored.
        #>
        function Test-HasEnclosingLogicalExpression {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Candidate,
                [Parameter(Mandatory)][Ast]$RootNode
            )
            if ($Candidate -eq $RootNode) { return $false }
            $cursor = $Candidate.Parent
            while ($null -ne $cursor) {
                if (($cursor -is [BinaryExpressionAst] -and $cursor.Operator -in @([TokenKind]::And, [TokenKind]::Or)) -or
                    ($cursor -is [PipelineChainAst])) {
                    return $true
                }
                if ($cursor -eq $RootNode) { return $false }
                $isWrapper = ($cursor -is [ParenExpressionAst]) -or
                    ($cursor -is [CommandExpressionAst]) -or
                    ($cursor -is [UnaryExpressionAst]) -or
                    ($cursor -is [ConvertExpressionAst]) -or
                    ($cursor -is [BinaryExpressionAst]) -or
                    ($cursor -is [PipelineAst] -and $cursor.PipelineElements.Count -eq 1)
                if (-not $isWrapper) { return $false }
                $cursor = $cursor.Parent
            }
            return $false
        }

        <#
        .SYNOPSIS
        Scores embedded control flow, logical expressions, ternaries, nested script blocks, and direct recursion inside a leaf statement AST.
        .DESCRIPTION
        Dispatches root ternaries and script blocks structurally, traverses embedded control-flow statements, counts top-level boolean operator sequences once, and records direct recursion in RecursionState.
        .PARAMETER Node
        The statement or expression AST node to inspect.
        .PARAMETER Nesting
        Current nesting depth.
        .PARAMETER FunctionName
        Name of the enclosing function for direct recursion detection.
        .PARAMETER RecursionState
        Shared hashtable recording whether direct recursion was observed in the enclosing function.
        #>
        function Measure-LeafStatementComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName,
                [Parameter(Mandatory)][hashtable]$RecursionState
            )
            if ($Node -is [TernaryExpressionAst]) {
                return (Measure-TernaryComplexity -Node $Node -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState)
            }
            if ($Node -is [ScriptBlockExpressionAst]) {
                return (Measure-AstCognitiveComplexity -Node $Node.ScriptBlock -Nesting ($Nesting + 1) -FunctionName $FunctionName -RecursionState $RecursionState)
            }
            $score = 0
            $embedded = @($Node.FindAll({
                param($n)
                $n -ne $Node -and (
                    $n -is [IfStatementAst] -or $n -is [SwitchStatementAst] -or
                    $n -is [LoopStatementAst] -or $n -is [TryStatementAst] -or
                    $n -is [TernaryExpressionAst] -or $n -is [ScriptBlockExpressionAst] -or
                    $n -is [FunctionDefinitionAst]
                )
            }, $false) | Where-Object -FilterScript { -not (Test-HasIntermediateStructuralAncestor -Candidate $_ -RootNode $Node) })
            foreach ($child in $embedded) {
                if ($child -is [ScriptBlockExpressionAst]) {
                    $score += Measure-AstCognitiveComplexity -Node $child.ScriptBlock -Nesting ($Nesting + 1) -FunctionName $FunctionName -RecursionState $RecursionState
                } elseif ($child -is [TernaryExpressionAst]) {
                    $score += Measure-TernaryComplexity -Node $child -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState
                } else {
                    $score += Measure-AstCognitiveComplexity -Node $child -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState
                }
            }
            $topLogical = @($Node.FindAll({
                param($n)
                ($n -is [BinaryExpressionAst] -and $n.Operator -in @([TokenKind]::And, [TokenKind]::Or)) -or
                ($n -is [PipelineChainAst])
            }, $false) | Where-Object -FilterScript {
                (-not (Test-HasEnclosingLogicalExpression -Candidate $_ -RootNode $Node)) -and
                (-not (Test-HasIntermediateStructuralAncestor -Candidate $_ -RootNode $Node))
            })
            foreach ($expr in $topLogical) {
                $score += Measure-BooleanOperatorSequence -Expression $expr
            }
            $hasDirectRecursion = @($Node.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -eq $FunctionName
            }, $false) | Where-Object -FilterScript { -not (Test-HasIntermediateStructuralAncestor -Candidate $_ -RootNode $Node) }).Count -gt 0
            if ($hasDirectRecursion) {
                $RecursionState.Detected = $true
            }
            return $score
        }

        <#
        .SYNOPSIS
        Sums cognitive complexity across an ordered sequence of statement AST nodes.
        .DESCRIPTION
        Iterates statements at the specified nesting depth and delegates each statement to Measure-AstCognitiveComplexity.
        .PARAMETER Statements
        Statement AST nodes to score.
        .PARAMETER Nesting
        Current nesting depth.
        .PARAMETER FunctionName
        Name of the enclosing function for direct recursion detection.
        .PARAMETER RecursionState
        Shared hashtable recording whether direct recursion was observed in the enclosing function.
        #>
        function Measure-StatementSequenceComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter()][AllowNull()][object[]]$Statements,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName,
                [Parameter(Mandatory)][hashtable]$RecursionState
            )
            $total = 0
            foreach ($stmt in @($Statements)) {
                if ($null -ne $stmt) {
                    $total += Measure-AstCognitiveComplexity -Node $stmt -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState
                }
            }
            return $total
        }

        <#
        .SYNOPSIS
        Scores ScriptBlockAst, StatementBlockAst, or nested FunctionDefinitionAst container nodes.
        .DESCRIPTION
        Returns the complexity score for container AST nodes, or -1 when Node is not one of these container types.
        .PARAMETER Node
        AST node to inspect.
        .PARAMETER Nesting
        Current nesting depth.
        .PARAMETER FunctionName
        Name of the enclosing function for direct recursion detection.
        .PARAMETER RecursionState
        Shared hashtable recording direct recursion.
        #>
        function Measure-ContainerNodeComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName,
                [Parameter(Mandatory)][hashtable]$RecursionState
            )
            if ($Node -is [ScriptBlockAst]) {
                $cleanProp = $Node.PSObject.Properties['CleanBlock']
                $cleanBlock = if ($null -ne $cleanProp) { $cleanProp.Value } else { $null }
                $stmts = @($Node.BeginBlock, $Node.ProcessBlock, $Node.EndBlock, $cleanBlock | Where-Object -FilterScript { $null -ne $_ } | ForEach-Object -Process { $_.Statements })
                return (Measure-StatementSequenceComplexity -Statements $stmts -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState)
            }
            if ($Node -is [StatementBlockAst]) {
                return (Measure-StatementSequenceComplexity -Statements $Node.Statements -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState)
            }
            if ($Node -is [FunctionDefinitionAst]) {
                $nestedRec = @{ Detected = $false }
                $inner = Measure-AstCognitiveComplexity -Node $Node.Body -Nesting ($Nesting + 1) -FunctionName $Node.Name -RecursionState $nestedRec
                if ($nestedRec.Detected) { return ($inner + 1) }
                return $inner
            }
            return -1
        }

        <#
        .SYNOPSIS
        Recursively computes Sonar Cognitive Complexity for a PowerShell AST node.
        .DESCRIPTION
        Dispatches container blocks, structural control-flow statements, labeled jumps, and leaf expressions according to the SonarSource Cognitive Complexity specification.
        .PARAMETER Node
        The AST node to score.
        .PARAMETER Nesting
        Current nesting depth.
        .PARAMETER FunctionName
        Name of the enclosing function for direct recursion detection.
        .PARAMETER RecursionState
        Shared hashtable recording whether direct recursion was observed in the enclosing function.
        #>
        function Measure-AstCognitiveComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter()][AllowNull()][Ast]$Node,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName,
                [Parameter(Mandatory)][hashtable]$RecursionState
            )
            if ($null -eq $Node) { return 0 }
            $containerScore = Measure-ContainerNodeComplexity -Node $Node -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState
            if ($containerScore -ge 0) { return $containerScore }
            if ($Node -is [IfStatementAst]) {
                return (Measure-IfStatementComplexity -Node $Node -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState)
            }
            if ($Node -is [SwitchStatementAst] -or $Node -is [LoopStatementAst]) {
                return (Measure-LoopOrSwitchComplexity -Node $Node -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState)
            }
            if ($Node -is [TryStatementAst]) {
                return (Measure-TryStatementComplexity -Node $Node -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState)
            }
            if ($Node -is [BreakStatementAst] -or $Node -is [ContinueStatementAst]) {
                return $(if ($null -ne $Node.Label) { 1 } else { 0 })
            }
            return (Measure-LeafStatementComplexity -Node $Node -Nesting $Nesting -FunctionName $FunctionName -RecursionState $RecursionState)
        }

        <#
        .SYNOPSIS
        Computes total Sonar Cognitive Complexity for a single FunctionDefinitionAst.
        .DESCRIPTION
        Runs AST traversal from nesting 0 and adds at most one increment when direct recursion occurs anywhere in the function body.
        .PARAMETER FunctionAst
        The FunctionDefinitionAst to score.
        #>
        function Measure-FunctionCognitiveComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter(Mandatory)][FunctionDefinitionAst]$FunctionAst
            )
            $recursionState = @{ Detected = $false }
            $score = Measure-AstCognitiveComplexity -Node $FunctionAst.Body -Nesting 0 -FunctionName $FunctionAst.Name -RecursionState $recursionState
            if ($recursionState.Detected) {
                $score += 1
            }
            return $score
        }

        <#
        .SYNOPSIS
        Finds functions whose Cognitive Complexity exceeds the configured threshold.
        .DESCRIPTION
        Parses PowerShell source text, computes Cognitive Complexity for every FunctionDefinitionAst, and returns finding objects for any function above MaxComplexity.
        .PARAMETER Source
        The PowerShell source text to analyze.
        .PARAMETER Path
        Display path associated with the analyzed source.
        .PARAMETER MaxComplexity
        Maximum allowed Cognitive Complexity score per function.
        #>
        function Get-CognitiveComplexityViolation {
            [CmdletBinding()]
            [OutputType([PSCustomObject[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Source,
                [Parameter(Mandatory)][string]$Path,
                [Parameter()][int]$MaxComplexity = 15
            )
            $parseErrors = $null
            $ast = [Parser]::ParseInput($Source, [ref]$null, [ref]$parseErrors)
            if ($parseErrors -and $parseErrors.Count -gt 0) {
                throw "Parse error in ${Path}: $($parseErrors[0].Message)"
            }
            $violations = [System.Collections.Generic.List[PSCustomObject]]::new()
            $functions = @($ast.FindAll({ param($n) $n -is [FunctionDefinitionAst] }, $true))
            foreach ($fn in $functions) {
                $score = Measure-FunctionCognitiveComplexity -FunctionAst $fn
                if ($score -gt $MaxComplexity) {
                    $violations.Add([PSCustomObject]@{
                        Path     = $Path
                        Line     = $fn.Extent.StartLineNumber
                        Function = $fn.Name
                        Score    = $score
                        Limit    = $MaxComplexity
                    })
                }
            }
            return $violations.ToArray()
        }
    }

    Context -Name 'Codebase Compliance' -Fixture {
        It -Name 'Keeps every function in BridgeWatcher, scripts, and Tests/Review modules at Cognitive Complexity <= 15' -Test {
            $tracked = @(Get-TrackedPowerShellPath -RepositoryRoot $script:RepoRoot | Where-Object -FilterScript {
                $_ -match '^(BridgeWatcher/|scripts/|Tests/Review/.*\.psm1$)' -and $_ -match '\.(ps1|psm1)$'
            })
            $tracked.Count | Should -BeGreaterThan -ExpectedValue 0

            $allViolations = [System.Collections.Generic.List[string]]::new()
            foreach ($relPath in $tracked) {
                $fullPath = Join-Path -Path $script:RepoRoot -ChildPath $relPath
                $source = Get-Content -LiteralPath $fullPath -Raw -Encoding utf8
                $violations = @(Get-CognitiveComplexityViolation -Source $source -Path $relPath -MaxComplexity $script:MaxComplexity)
                foreach ($v in $violations) {
                    $allViolations.Add("$($v.Path):$($v.Line) $($v.Function) has Cognitive Complexity $($v.Score) (limit $($v.Limit))")
                }
            }
            if ($allViolations.Count -gt 0) {
                throw ($allViolations -join [Environment]::NewLine)
            }
        }
    }

    Context -Name 'Rule Checker Adversarial Verification' -Fixture {
        It -Name 'Fails when a function exceeds Cognitive Complexity 15 through nested control flow, assignment-form ifs, nested ternaries, or boolean assignments' -Test {
            $complexSource = @'
function Test-ComplexSample {
    param($Items)
    foreach ($item in $Items) {
        if ($item.A -and $item.B -or $item.C) {
            try {
                while ($item.Ready) {
                    if ($item.X -and $item.Y) {
                        if ($item.Z) {
                            break
                        }
                    }
                }
            } catch {
                if ($item.Retry) {
                    throw
                }
            }
        }
    }
}
'@
            $violations = @(Get-CognitiveComplexityViolation -Source $complexSource -Path 'Fixture.ps1' -MaxComplexity 15)
            $violations.Count | Should -Be -ExpectedValue 1
            $violations[0].Score | Should -BeGreaterThan -ExpectedValue 15

            $assignedIfs = @'
function Test-AssignedIfs {
    param($A, $B, $C, $D, $E, $F)
    $x = if ($A) { if ($B) { if ($C) { if ($D) { if ($E) { if ($F) { 1 } } } } } }
    return $x
}
'@
            $assignedViolations = @(Get-CognitiveComplexityViolation -Source $assignedIfs -Path 'Fixture.ps1' -MaxComplexity 15)
            $assignedViolations.Count | Should -Be -ExpectedValue 1
            $assignedViolations[0].Score | Should -Be -ExpectedValue 21

            $nestedTernaries = @'
function Test-NestedTernaries {
    param($A, $B, $C, $D, $E, $F)
    return ($A ? ($B ? ($C ? ($D ? ($E ? ($F ? 1 : 2) : 3) : 4) : 5) : 6) : 7)
}
'@
            $ternaryViolations = @(Get-CognitiveComplexityViolation -Source $nestedTernaries -Path 'Fixture.ps1' -MaxComplexity 15)
            $ternaryViolations.Count | Should -Be -ExpectedValue 1
            $ternaryViolations[0].Score | Should -Be -ExpectedValue 21

            $boolLines = (1..16 | ForEach-Object -Process { "`$x$_ = `$a -and `$b" }) -join "`n"
            $boolAssignSource = "function Test-BoolAssignments {`nparam(`$a, `$b)`n$boolLines`n}"
            $boolViolations = @(Get-CognitiveComplexityViolation -Source $boolAssignSource -Path 'Fixture.ps1' -MaxComplexity 15)
            $boolViolations.Count | Should -Be -ExpectedValue 1
            $boolViolations[0].Score | Should -Be -ExpectedValue 16

            $wrappedComparisonLines = (1..8 | ForEach-Object -Process { 'if (($a -and $b) -eq $true) {}' }) -join "`n"
            $wrappedComparisonSource = "function Test-WrappedComparisons {`nparam(`$a, `$b)`n$wrappedComparisonLines`n}"
            $wrappedViolations = @(Get-CognitiveComplexityViolation -Source $wrappedComparisonSource -Path 'Fixture.ps1' -MaxComplexity 15)
            $wrappedViolations.Count | Should -Be -ExpectedValue 1
            $wrappedViolations[0].Score | Should -Be -ExpectedValue 16

            $bangNegatedLines = (1..8 | ForEach-Object -Process { 'if (!($a -and $b)) {}' }) -join "`n"
            $bangNegatedSource = "function Test-BangNegated {`nparam(`$a, `$b)`n$bangNegatedLines`n}"
            $bangViolations = @(Get-CognitiveComplexityViolation -Source $bangNegatedSource -Path 'Fixture.ps1' -MaxComplexity 15)
            $bangViolations.Count | Should -Be -ExpectedValue 1
            $bangViolations[0].Score | Should -Be -ExpectedValue 16

            $ternaryScriptBlock = @'
function Test-TernaryScriptBlock {
    param($a, $b, $c, $d, $e, $f, $g)
    return ($a ? { if ($b) { if ($c) { if ($d) { if ($e) { if ($f) { if ($g) { 1 } } } } } } } : 0)
}
'@
            $ternarySbViolations = @(Get-CognitiveComplexityViolation -Source $ternaryScriptBlock -Path 'Fixture.ps1' -MaxComplexity 15)
            $ternarySbViolations.Count | Should -Be -ExpectedValue 1
            $ternarySbViolations[0].Score | Should -BeGreaterThan -ExpectedValue 15

            $sixNestedIfs = 'if ($a) { if ($b) { if ($c) { if ($d) { if ($e) { if ($f) { 1 } } } } } }'
            $structuralFixtures = @(
                @{ Body = ((1..8 | ForEach-Object -Process { 'if ($a ? $b : $c) {}' }) -join "`n"); Expected = 16 },
                @{ Body = ((1..8 | ForEach-Object -Process { '$x = ($a ? $b : $c) ? $d : $e' }) -join "`n"); Expected = 16 },
                @{ Body = ((1..8 | ForEach-Object -Process { 'switch ($a -and $b) { default {} }' }) -join "`n"); Expected = 16 },
                @{ Body = ((1..8 | ForEach-Object -Process { 'switch ($a ? $b : $c) { default {} }' }) -join "`n"); Expected = 16 },
                @{ Body = "for (`$i = `$($sixNestedIfs); `$i -lt 2; `$i++) {}"; Expected = 22 },
                @{ Body = "for (`$i = 0; `$i -lt 2; `$i = `$($sixNestedIfs)) {}"; Expected = 22 }
            )
            if ($PSVersionTable.PSVersion -ge [version]'7.3') {
                $structuralFixtures += @{ Body = "clean { $sixNestedIfs }"; Expected = 21 }
            }
            foreach ($fx in $structuralFixtures) {
                $src = "function Test-StructuralCase {`nparam(`$a, `$b, `$c, `$d, `$e, `$f)`n$($fx.Body)`n}"
                $v = @(Get-CognitiveComplexityViolation -Source $src -Path 'Fixture.ps1' -MaxComplexity 15)
                $v.Count | Should -Be -ExpectedValue 1
                $v[0].Score | Should -Be -ExpectedValue $fx.Expected
            }
        }

        It -Name 'Scores in-order boolean operators, parenthesized boolean assignments without double-counting, single-increment recursion, single ternary, elseif/else, and labeled jumps accurately' -Test {
            $parenthesizedBool = @'
function Test-InOrderBool {
    param($a, $b, $c, $d)
    if (($a -and $b) -or ($c -or $d)) { return 1 }
    if (($a -and $b) -or ($c -or $d)) { return 2 }
    if (($a -and $b) -or ($c -or $d)) { return 3 }
    if (($a -and $b) -or ($c -or $d)) { return 4 }
}
'@
            $boolAst = [Parser]::ParseInput($parenthesizedBool, [ref]$null, [ref]$null)
            $boolFn = $boolAst.Find({ param($n) $n -is [FunctionDefinitionAst] }, $true)
            Measure-FunctionCognitiveComplexity -FunctionAst $boolFn | Should -Be -ExpectedValue 12

            $parenthesizedAssign = @'
function Test-ParenthesizedBoolAssign {
    param($a, $b, $c, $d)
    $x1 = ($a -and $b) -or ($c -or $d)
    $x2 = ($a -and $b) -or ($c -or $d)
    $x3 = ($a -and $b) -or ($c -or $d)
    $x4 = ($a -and $b) -or ($c -or $d)
    return @($x1, $x2, $x3, $x4)
}
'@
            $assignBoolAst = [Parser]::ParseInput($parenthesizedAssign, [ref]$null, [ref]$null)
            $assignBoolFn = $assignBoolAst.Find({ param($n) $n -is [FunctionDefinitionAst] }, $true)
            Measure-FunctionCognitiveComplexity -FunctionAst $assignBoolFn | Should -Be -ExpectedValue 8
            @(Get-CognitiveComplexityViolation -Source $parenthesizedAssign -Path 'Fixture.ps1' -MaxComplexity 15) | Should -BeNullOrEmpty

            $multiRec = @'
function Invoke-DoubleRecursion {
    param($n)
    if ($n -le 1) { return 1 }
    return (Invoke-DoubleRecursion -n ($n - 1)) + (Invoke-DoubleRecursion -n ($n - 2))
}
'@
            $recAst = [Parser]::ParseInput($multiRec, [ref]$null, [ref]$null)
            $recFn = $recAst.Find({ param($n) $n -is [FunctionDefinitionAst] }, $true)
            Measure-FunctionCognitiveComplexity -FunctionAst $recFn | Should -Be -ExpectedValue 2

            $singleTernary = 'function Test-OneTernary { param($a) return ($a ? 1 : 2) }'
            $tAst = [Parser]::ParseInput($singleTernary, [ref]$null, [ref]$null)
            $tFn = $tAst.Find({ param($n) $n -is [FunctionDefinitionAst] }, $true)
            Measure-FunctionCognitiveComplexity -FunctionAst $tFn | Should -Be -ExpectedValue 1

            $simpleScoreCases = @(
                @{ Source = 'function Test-SimpleSwitch { param($a) switch ($a) { default {} } }'; Expected = 1 },
                @{ Source = 'function Test-SimpleFor { for ($i = 0; $i -lt 2; $i++) {} }'; Expected = 1 },
                @{ Source = 'function Test-IfTernaryBool { param($a, $b, $c, $d) if (($a -and $b) ? $c : $d) {} }'; Expected = 3 }
            )
            foreach ($case in $simpleScoreCases) {
                $cAst = [Parser]::ParseInput($case.Source, [ref]$null, [ref]$null)
                $cFn = $cAst.Find({ param($n) $n -is [FunctionDefinitionAst] }, $true)
                Measure-FunctionCognitiveComplexity -FunctionAst $cFn | Should -Be -ExpectedValue $case.Expected
            }

            $sample = @'
function Invoke-SampleCheck {
    param($Value)
    if ($Value -gt 1 -and $Value -lt 5 -or $Value -eq 9) {
        return 1
    } elseif ($Value -eq 0) {
        return 0
    } else {
        :outer foreach ($n in 1..2) {
            if ($n -eq 1) {
                continue outer
            }
        }
        return (Invoke-SampleCheck -Value 1)
    }
}
'@
            $ast = [Parser]::ParseInput($sample, [ref]$null, [ref]$null)
            $fn = $ast.Find({ param($n) $n -is [FunctionDefinitionAst] }, $true)
            Measure-FunctionCognitiveComplexity -FunctionAst $fn | Should -Be -ExpectedValue 12
            @(Get-CognitiveComplexityViolation -Source $sample -Path 'Fixture.ps1' -MaxComplexity 15) | Should -BeNullOrEmpty
        }
    }
}
