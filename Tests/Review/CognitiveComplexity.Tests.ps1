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
            param (
                [BinaryExpressionAst]$Node,
                [System.Collections.Generic.List[string]]$Operators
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
            param (
                [Ast]$Node,
                [System.Collections.Generic.List[string]]$Operators
            )
            if ($null -eq $Node) { return }
            if ($Node -is [BinaryExpressionAst]) {
                if ($Node.Operator -eq [TokenKind]::And -or $Node.Operator -eq [TokenKind]::Or) {
                    Add-BooleanOperatorInOrder -Node $Node.Left -Operators $Operators
                    $Operators.Add($Node.Operator.ToString())
                    Add-BooleanOperatorInOrder -Node $Node.Right -Operators $Operators
                    return
                }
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
            param (
                [Ast]$Expression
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
        Tests whether a logical expression is enclosed by an outer logical expression through transparent expression wrappers.
        .DESCRIPTION
        Walks Parent links through CommandExpressionAst, single-element PipelineAst, ParenExpressionAst, UnaryExpressionAst, ConvertExpressionAst, and non-logical BinaryExpressionAst nodes so inner operands of expressions like ($a -and $b) -or ($c -or $d) are not double-counted.
        .PARAMETER Candidate
        Logical BinaryExpressionAst or PipelineChainAst under inspection.
        #>
        function Test-HasEnclosingLogicalExpression {
            param (
                [Ast]$Candidate
            )
            $cursor = $Candidate.Parent
            while ($null -ne $cursor) {
                if (($cursor -is [BinaryExpressionAst] -and ($cursor.Operator -eq [TokenKind]::And -or $cursor.Operator -eq [TokenKind]::Or)) -or
                    ($cursor -is [PipelineChainAst])) {
                    return $true
                }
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
        Determines whether a SwitchStatementAst child AST node is a scored clause body or excluded match pattern.
        .DESCRIPTION
        Returns 1 when Child is Default or a clause body (Item2), 0 when Child is the switch Condition, and -1 when Child is an unscored clause match pattern (Item1).
        .PARAMETER SwitchNode
        The enclosing SwitchStatementAst.
        .PARAMETER Child
        Direct child AST node of SwitchNode along the parent chain.
        #>
        function Get-SwitchChildNestingDelta {
            param (
                [SwitchStatementAst]$SwitchNode,
                [Ast]$Child
            )
            if ($Child -eq $SwitchNode.Default) { return 1 }
            if ($Child -eq $SwitchNode.Condition) { return 0 }
            foreach ($clause in $SwitchNode.Clauses) {
                if ($Child -eq $clause.Item2) { return 1 }
            }
            return -1
        }

        <#
        .SYNOPSIS
        Computes effective nesting depth, inclusion status, and nearest enclosing function for an AST node inside a function body.
        .DESCRIPTION
        Walks Parent links from Node up to FunctionAst.Body, excluding ParamBlock, switch clause patterns, and foreach loop variable nodes while counting nesting increments from control-flow bodies, ternaries, nested script blocks, and nested functions.
        .PARAMETER Node
        Descendant AST node being scored.
        .PARAMETER FunctionAst
        Outer FunctionDefinitionAst currently being scored.
        #>
        function Get-AstNodeNestingContext {
            param (
                [Ast]$Node,
                [FunctionDefinitionAst]$FunctionAst
            )
            $rootBody = $FunctionAst.Body
            $nesting = 0
            $enclosingFn = $FunctionAst
            $foundNestedFn = $false
            $child = $Node
            $cursor = $Node.Parent

            while ($null -ne $cursor -and $cursor -ne $rootBody) {
                if ($cursor -is [ParamBlockAst]) {
                    return @{ Included = $false; Nesting = 0; EnclosingFunction = $enclosingFn }
                }
                if ($cursor -is [IfStatementAst]) {
                    if ($child -is [StatementBlockAst]) { $nesting++ }
                } elseif ($cursor -is [SwitchStatementAst]) {
                    $delta = Get-SwitchChildNestingDelta -SwitchNode $cursor -Child $child
                    if ($delta -lt 0) {
                        return @{ Included = $false; Nesting = 0; EnclosingFunction = $enclosingFn }
                    }
                    $nesting += $delta
                } elseif ($cursor -is [LoopStatementAst]) {
                    if ($child -eq $cursor.Body) {
                        $nesting++
                    } elseif ($cursor -is [ForEachStatementAst] -and $child -eq $cursor.Variable) {
                        return @{ Included = $false; Nesting = 0; EnclosingFunction = $enclosingFn }
                    }
                } elseif ($cursor -is [TryStatementAst]) {
                    if ($child -is [CatchClauseAst]) { $nesting++ }
                } elseif ($cursor -is [TernaryExpressionAst]) {
                    if ($child -eq $cursor.IfTrue -or $child -eq $cursor.IfFalse) { $nesting++ }
                } elseif ($cursor -is [ScriptBlockExpressionAst]) {
                    $nesting++
                } elseif ($cursor -is [FunctionDefinitionAst]) {
                    $nesting++
                    if (-not $foundNestedFn) {
                        $enclosingFn = $cursor
                        $foundNestedFn = $true
                    }
                }
                $child = $cursor
                $cursor = $cursor.Parent
            }

            return @{ Included = $true; Nesting = $nesting; EnclosingFunction = $enclosingFn }
        }

        <#
        .SYNOPSIS
        Scores one complexity-bearing AST node given its computed nesting context.
        .DESCRIPTION
        Applies Sonar Cognitive Complexity increments for if/elseif/else, switch, loop, try/catch, ternary, labeled break/continue, top-level logical sequences, and direct recursion.
        .PARAMETER Node
        AST node matched by the single-pass function scan.
        .PARAMETER Context
        Nesting context hashtable returned by Get-AstNodeNestingContext.
        .PARAMETER RecursiveFunctions
        Set recording FunctionDefinitionAst instances that exhibit direct recursion.
        #>
        function Get-SingleNodeCognitiveIncrement {
            param (
                [Ast]$Node,
                [hashtable]$Context,
                [System.Collections.Generic.HashSet[Ast]]$RecursiveFunctions
            )
            if ($Node -is [IfStatementAst]) {
                $elseInc = if ($null -ne $Node.ElseClause) { 1 } else { 0 }
                return (1 + $Context.Nesting + ($Node.Clauses.Count - 1) + $elseInc)
            }
            if ($Node -is [SwitchStatementAst] -or $Node -is [LoopStatementAst] -or $Node -is [TernaryExpressionAst]) {
                return (1 + $Context.Nesting)
            }
            if ($Node -is [TryStatementAst]) {
                return ($Node.CatchClauses.Count * (1 + $Context.Nesting))
            }
            if ($Node -is [BreakStatementAst] -or $Node -is [ContinueStatementAst]) {
                return 1
            }
            if ($Node -is [PipelineChainAst] -or $Node -is [BinaryExpressionAst]) {
                if (Test-HasEnclosingLogicalExpression -Candidate $Node) { return 0 }
                return (Measure-BooleanOperatorSequence -Expression $Node)
            }
            if ($Node -is [CommandAst] -and $Node.GetCommandName() -eq $Context.EnclosingFunction.Name) {
                $null = $RecursiveFunctions.Add($Context.EnclosingFunction)
            }
            return 0
        }

        <#
        .SYNOPSIS
        Computes total Sonar Cognitive Complexity for a single FunctionDefinitionAst.
        .DESCRIPTION
        Performs a single AST scan of the function body for complexity-bearing nodes and adds at most one increment per directly recursive function scope.
        .PARAMETER FunctionAst
        The FunctionDefinitionAst to score.
        .PARAMETER AllFunctionNames
        Optional set of function names defined in the enclosing file to avoid an extra AST scan for nested function names.
        #>
        function Measure-FunctionCognitiveComplexity {
            param (
                [FunctionDefinitionAst]$FunctionAst,
                [System.Collections.Generic.HashSet[string]]$AllFunctionNames = $null
            )
            $fnNames = $AllFunctionNames
            if ($null -eq $fnNames) {
                $fnNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                $null = $fnNames.Add($FunctionAst.Name)
                $nestedFns = $FunctionAst.Body.FindAll({ param($n) $n -is [FunctionDefinitionAst] }, $true)
                foreach ($nestedFn in $nestedFns) {
                    $null = $fnNames.Add($nestedFn.Name)
                }
            }

            $candidates = $FunctionAst.Body.FindAll({
                param($n)
                ($n -is [IfStatementAst]) -or
                ($n -is [SwitchStatementAst]) -or
                ($n -is [LoopStatementAst]) -or
                ($n -is [TryStatementAst]) -or
                ($n -is [TernaryExpressionAst]) -or
                (($n -is [BreakStatementAst] -or $n -is [ContinueStatementAst]) -and $null -ne $n.Label) -or
                ($n -is [PipelineChainAst]) -or
                ($n -is [BinaryExpressionAst] -and ($n.Operator -eq [TokenKind]::And -or $n.Operator -eq [TokenKind]::Or)) -or
                ($n -is [CommandAst] -and $fnNames.Contains($n.GetCommandName()))
            }, $true)

            $score = 0
            $recursiveFunctions = [System.Collections.Generic.HashSet[Ast]]::new()
            foreach ($node in $candidates) {
                $ctx = Get-AstNodeNestingContext -Node $node -FunctionAst $FunctionAst
                if (-not $ctx.Included) { continue }
                $score += Get-SingleNodeCognitiveIncrement -Node $node -Context $ctx -RecursiveFunctions $recursiveFunctions
            }
            return ($score + $recursiveFunctions.Count)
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
            $allFnNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($fn in $functions) { $null = $allFnNames.Add($fn.Name) }
            foreach ($fn in $functions) {
                $score = Measure-FunctionCognitiveComplexity -FunctionAst $fn -AllFunctionNames $allFnNames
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
        It -Name 'Keeps every function in BridgeWatcher, scripts, Tests/TestHelper.ps1, and Tests/Review modules at Cognitive Complexity <= 15' -Test {
            $tracked = @(Get-TrackedPowerShellPath -RepositoryRoot $script:RepoRoot | Where-Object -FilterScript {
                $_ -match '^(BridgeWatcher/|scripts/|Tests/TestHelper\.ps1$|Tests/Review/.*\.psm1$)' -and $_ -match '\.(ps1|psm1)$'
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
