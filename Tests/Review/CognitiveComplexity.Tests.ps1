using namespace System.Management.Automation.Language

Describe -Name 'Cognitive Complexity Guardrail (M1)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath
        $script:MaxComplexity = 15

        <#
        .SYNOPSIS
        Counts logical operator sequence changes inside a boolean expression AST.
        .DESCRIPTION
        Walks logical binary expressions and pipeline chains in source order and adds one per sequence change across -and, -or, &&, and ||.
        .PARAMETER Expression
        The AST expression node to inspect.
        #>
        function Measure-BooleanOperatorSequence {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter()][AllowNull()][Ast]$Expression
            )
            if ($null -eq $Expression) {
                return 0
            }
            $nodes = @($Expression.FindAll({
                param($node)
                ($node -is [BinaryExpressionAst] -and $node.Operator -in @([TokenKind]::And, [TokenKind]::Or)) -or
                ($node -is [PipelineChainAst])
            }, $false))
            if ($nodes.Count -eq 0) {
                return 0
            }
            $ordered = $nodes | Sort-Object -Property { $_.Extent.StartOffset }
            $score = 0
            $previousKind = $null
            foreach ($item in $ordered) {
                $kind = $item.Operator.ToString()
                if ($kind -ne $previousKind) {
                    $score++
                    $previousKind = $kind
                }
            }
            return $score
        }

        <#
        .SYNOPSIS
        Scores the cognitive complexity contribution of an IfStatementAst.
        .DESCRIPTION
        Applies +1 + nesting for the initial if clause, +1 without nesting for elseif and else clauses, plus condition boolean operator sequences and nested body scores.
        .PARAMETER Node
        The IfStatementAst node to score.
        .PARAMETER Nesting
        Current nesting depth.
        .PARAMETER FunctionName
        Name of the enclosing function for direct recursion detection.
        #>
        function Measure-IfStatementComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter(Mandatory)][IfStatementAst]$Node,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName
            )
            $score = 0
            for ($i = 0; $i -lt $Node.Clauses.Count; $i++) {
                $score += if ($i -eq 0) { 1 + $Nesting } else { 1 }
                $score += Measure-BooleanOperatorSequence -Expression $Node.Clauses[$i].Item1
                $score += Measure-AstCognitiveComplexity -Node $Node.Clauses[$i].Item2 -Nesting ($Nesting + 1) -FunctionName $FunctionName
            }
            if ($null -ne $Node.ElseClause) {
                $score += 1
                $score += Measure-AstCognitiveComplexity -Node $Node.ElseClause -Nesting ($Nesting + 1) -FunctionName $FunctionName
            }
            return $score
        }

        <#
        .SYNOPSIS
        Scores the cognitive complexity contribution of a loop or switch AST node.
        .DESCRIPTION
        Adds +1 + nesting for the control construct, scores any loop condition boolean sequence, and scores child bodies at nesting + 1.
        .PARAMETER Node
        The loop or switch AST node to score.
        .PARAMETER Nesting
        Current nesting depth.
        .PARAMETER FunctionName
        Name of the enclosing function for direct recursion detection.
        #>
        function Measure-LoopOrSwitchComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName
            )
            $score = 1 + $Nesting
            if ($Node -is [SwitchStatementAst]) {
                foreach ($clause in $Node.Clauses) {
                    $score += Measure-AstCognitiveComplexity -Node $clause.Item2 -Nesting ($Nesting + 1) -FunctionName $FunctionName
                }
                if ($null -ne $Node.Default) {
                    $score += Measure-AstCognitiveComplexity -Node $Node.Default -Nesting ($Nesting + 1) -FunctionName $FunctionName
                }
                return $score
            }
            if ($Node.PSObject.Properties['Condition'] -and $null -ne $Node.Condition) {
                $score += Measure-BooleanOperatorSequence -Expression $Node.Condition
            }
            $score += Measure-AstCognitiveComplexity -Node $Node.Body -Nesting ($Nesting + 1) -FunctionName $FunctionName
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
        #>
        function Measure-TryStatementComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter(Mandatory)][TryStatementAst]$Node,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName
            )
            $score = Measure-AstCognitiveComplexity -Node $Node.Body -Nesting $Nesting -FunctionName $FunctionName
            foreach ($catchClause in $Node.CatchClauses) {
                $score += 1 + $Nesting
                $score += Measure-AstCognitiveComplexity -Node $catchClause.Body -Nesting ($Nesting + 1) -FunctionName $FunctionName
            }
            if ($null -ne $Node.Finally) {
                $score += Measure-AstCognitiveComplexity -Node $Node.Finally -Nesting $Nesting -FunctionName $FunctionName
            }
            return $score
        }

        <#
        .SYNOPSIS
        Scores expression-level complexity inside a leaf statement AST.
        .DESCRIPTION
        Scores nested script blocks, ternary expressions, pipeline chains, and direct recursive calls within a non-structural statement.
        .PARAMETER Node
        The statement AST node to inspect.
        .PARAMETER Nesting
        Current nesting depth.
        .PARAMETER FunctionName
        Name of the enclosing function for direct recursion detection.
        #>
        function Measure-LeafStatementComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName
            )
            $score = 0
            $nestedBlocks = @($Node.FindAll({ param($n) $n -ne $Node -and $n -is [ScriptBlockExpressionAst] }, $false))
            foreach ($nested in $nestedBlocks) {
                $score += Measure-AstCognitiveComplexity -Node $nested.ScriptBlock -Nesting ($Nesting + 1) -FunctionName $FunctionName
            }
            $ternaries = @($Node.FindAll({ param($n) $n -is [TernaryExpressionAst] }, $false))
            foreach ($ternary in $ternaries) {
                $score += 1 + $Nesting
                $score += Measure-BooleanOperatorSequence -Expression $ternary.Condition
            }
            $chains = @($Node.FindAll({ param($n) $n -is [PipelineChainAst] }, $false))
            $score += $chains.Count
            $recursiveCalls = @($Node.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -eq $FunctionName
            }, $false))
            $score += $recursiveCalls.Count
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
        #>
        function Measure-StatementSequenceComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter()][AllowNull()][object[]]$Statements,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName
            )
            $total = 0
            foreach ($stmt in @($Statements)) {
                if ($null -ne $stmt) {
                    $total += Measure-AstCognitiveComplexity -Node $stmt -Nesting $Nesting -FunctionName $FunctionName
                }
            }
            return $total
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
        #>
        function Measure-AstCognitiveComplexity {
            [CmdletBinding()]
            [OutputType([int])]
            param (
                [Parameter()][AllowNull()][Ast]$Node,
                [Parameter(Mandatory)][int]$Nesting,
                [Parameter(Mandatory)][string]$FunctionName
            )
            if ($null -eq $Node) { return 0 }
            if ($Node -is [ScriptBlockAst]) {
                $stmts = @($Node.BeginBlock, $Node.ProcessBlock, $Node.EndBlock | Where-Object -FilterScript { $null -ne $_ } | ForEach-Object -Process { $_.Statements })
                return (Measure-StatementSequenceComplexity -Statements $stmts -Nesting $Nesting -FunctionName $FunctionName)
            }
            if ($Node -is [StatementBlockAst]) {
                return (Measure-StatementSequenceComplexity -Statements $Node.Statements -Nesting $Nesting -FunctionName $FunctionName)
            }
            if ($Node -is [FunctionDefinitionAst]) {
                return (Measure-AstCognitiveComplexity -Node $Node.Body -Nesting ($Nesting + 1) -FunctionName $Node.Name)
            }
            if ($Node -is [IfStatementAst]) {
                return (Measure-IfStatementComplexity -Node $Node -Nesting $Nesting -FunctionName $FunctionName)
            }
            if ($Node -is [SwitchStatementAst] -or $Node -is [LoopStatementAst]) {
                return (Measure-LoopOrSwitchComplexity -Node $Node -Nesting $Nesting -FunctionName $FunctionName)
            }
            if ($Node -is [TryStatementAst]) {
                return (Measure-TryStatementComplexity -Node $Node -Nesting $Nesting -FunctionName $FunctionName)
            }
            if ($Node -is [BreakStatementAst] -or $Node -is [ContinueStatementAst]) {
                return $(if ($null -ne $Node.Label) { 1 } else { 0 })
            }
            return (Measure-LeafStatementComplexity -Node $Node -Nesting $Nesting -FunctionName $FunctionName)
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
                $score = Measure-AstCognitiveComplexity -Node $fn.Body -Nesting 0 -FunctionName $fn.Name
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
        It -Name 'Fails when a function exceeds Cognitive Complexity 15 through nested control flow and mixed boolean operators' -Test {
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
            $violations[0].Function | Should -BeExactly -ExpectedValue 'Test-ComplexSample'
            $violations[0].Score | Should -BeGreaterThan -ExpectedValue 15
        }

        It -Name 'Scores elseif, else, labeled jumps, direct recursion, and boolean chains accurately' -Test {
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
            $score = Measure-AstCognitiveComplexity -Node $fn.Body -Nesting 0 -FunctionName $fn.Name
            $score | Should -Be -ExpectedValue 12
            @(Get-CognitiveComplexityViolation -Source $sample -Path 'Fixture.ps1' -MaxComplexity 15) | Should -BeNullOrEmpty
            @(Get-CognitiveComplexityViolation -Source $sample -Path 'Fixture.ps1' -MaxComplexity 11).Count | Should -Be -ExpectedValue 1
        }
    }
}
