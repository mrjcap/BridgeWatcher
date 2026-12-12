using namespace System.Management.Automation.Language

Describe -Name 'LiteralPath Filesystem Guardrail (M2)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'ReviewAstHelpers.psm1') -Force
        $script:StyleModule = Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force -PassThru
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath
        $script:TargetPathCmdlets = @(
            'Test-Path',
            'Get-Content',
            'Set-Content',
            'Add-Content',
            'Clear-Content',
            'Get-ChildItem',
            'Remove-Item',
            'Move-Item',
            'Copy-Item',
            'Rename-Item',
            'Import-PowerShellDataFile',
            'Push-Location',
            'Resolve-Path',
            'Get-Item',
            'Get-ItemProperty',
            'Set-ItemProperty',
            'Remove-ItemProperty'
        )
        $script:CandidateAliasNames = @(
            'gc', 'cat', 'type', 'sc', 'ac', 'clc', 'gci', 'dir', 'ls',
            'ri', 'rm', 'del', 'mi', 'mv', 'cpi', 'cp', 'rni', 'ren',
            'pushd', 'rvpa', 'gi', 'gp', 'sp', 'rp'
        )
        $script:RuntimeAliasMap = @{}
        foreach ($aliasName in $script:CandidateAliasNames) {
            $cmdInfo = Get-Command -Name $aliasName -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -ne $cmdInfo -and $cmdInfo.CommandType -eq 'Alias' -and $cmdInfo.Definition -in $script:TargetPathCmdlets) {
                $script:RuntimeAliasMap[$aliasName] = $cmdInfo.Definition
            }
        }
        $script:CmdletSwitchMap = @{}
        foreach ($cmdletName in $script:TargetPathCmdlets) {
            $paramMap = @{}
            $meta = Get-Command -Name $cmdletName -CommandType Cmdlet -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -ne $meta) {
                foreach ($p in $meta.Parameters.Values) {
                    $isSw = ($p.ParameterType -eq [switch])
                    $paramMap[$p.Name] = $isSw
                    foreach ($al in $p.Aliases) { $paramMap[$al] = $isSw }
                }
            }
            $script:CmdletSwitchMap[$cmdletName] = $paramMap
        }

        <#
        .SYNOPSIS
        Normalizes module-qualified command names and active PowerShell filesystem aliases to canonical cmdlet names.
        .DESCRIPTION
        Strips a leading module qualifier prefix and maps only aliases present in AliasMap so native OS utilities such as /usr/bin/ls on Linux are not misclassified as PowerShell cmdlets.
        .PARAMETER CommandName
        Raw command name returned by CommandAst.GetCommandName().
        .PARAMETER AliasMap
        Active alias-to-cmdlet map for the target environment.
        #>
        function Resolve-CanonicalPathCmdletName {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter()][AllowNull()][string]$CommandName,
                [Parameter()][hashtable]$AliasMap = $script:RuntimeAliasMap
            )
            if ([string]::IsNullOrWhiteSpace($CommandName)) { return '' }
            $unqualified = $CommandName -replace '^[^\\]+\\', ''
            $lower = $unqualified.ToLowerInvariant()
            if ($AliasMap.ContainsKey($lower)) {
                return $AliasMap[$lower]
            }
            return $unqualified
        }

        <#
        .SYNOPSIS
        Tests whether ParameterName resolves to a switch parameter on CmdletName, including unambiguous abbreviations.
        .DESCRIPTION
        Looks up exact parameter names and aliases first, then checks unambiguous prefix matches against the cmdlet parameter metadata collected from Get-Command.
        .PARAMETER CmdletName
        Canonical PowerShell filesystem cmdlet name.
        .PARAMETER ParameterName
        Raw parameter name without leading dash.
        #>
        function Test-IsCmdletSwitchParameter {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$CmdletName,
                [Parameter(Mandatory)][string]$ParameterName
            )
            $paramMap = $script:CmdletSwitchMap[$CmdletName]
            if ($null -eq $paramMap) { return $false }
            if ($paramMap.ContainsKey($ParameterName)) { return [bool]$paramMap[$ParameterName] }
            $candidates = @($paramMap.Keys | Where-Object -FilterScript {
                $_.StartsWith($ParameterName, [System.StringComparison]::OrdinalIgnoreCase)
            })
            return ($candidates.Count -eq 1 -and [bool]$paramMap[$candidates[0]])
        }

        <#
        .SYNOPSIS
        Unwraps single-expression pipelines and parentheses around an AST expression.
        .DESCRIPTION
        Returns the inner expression AST so parenthesized constant strings, arrays, and hashtable values can be inspected consistently.
        .PARAMETER Node
        AST node to unwrap.
        #>
        function Get-UnwrappedExpressionAst {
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
        Extracts a constant string key value from an AST expression when statically known.
        .DESCRIPTION
        Unwraps parentheses and pipelines and returns StringConstantExpressionAst.Value, or $null when the key is dynamic.
        .PARAMETER KeyAst
        AST node representing a hashtable key, index expression, or Remove() argument.
        #>
        function Get-ConstantStringKey {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter()][AllowNull()][Ast]$KeyAst
            )
            $unwrapped = Get-UnwrappedExpressionAst -Node $KeyAst
            if ($unwrapped -is [StringConstantExpressionAst]) {
                return $unwrapped.Value
            }
            return $null
        }

        <#
        .SYNOPSIS
        Tests whether an AST expression is a safe bracket-free constant string for -Path.
        .DESCRIPTION
        Allows non-expandable StringConstantExpressionAst values containing no bracket wildcards while rejecting variables, expressions, and bracketed paths.
        .PARAMETER Expression
        The AST expression supplied to -Path, a positional path, or a splat entry.
        #>
        function Test-SafeConstantPathArgument {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter()][AllowNull()][Ast]$Expression
            )
            $unwrapped = Get-UnwrappedExpressionAst -Node $Expression
            if ($unwrapped -isnot [StringConstantExpressionAst]) { return $false }
            if ($unwrapped.StringConstantType -notin @([StringConstantType]::SingleQuoted, [StringConstantType]::DoubleQuoted, [StringConstantType]::BareWord)) {
                return $false
            }
            return ($unwrapped.Value -notmatch '[\[\]]')
        }

        <#
        .SYNOPSIS
        Collects only top-level HashtableAst nodes supplying entries to a splat assignment or + merge expression.
        .DESCRIPTION
        Recursively inspects only HashtableAst nodes and left/right operands of + BinaryExpressionAst merges without descending into nested hashtable value expressions.
        .PARAMETER Node
        Right-hand AST expression of a splat assignment.
        #>
        function Get-TopLevelMergedHashtable {
            [CmdletBinding()]
            [OutputType([HashtableAst[]])]
            param (
                [Parameter()][AllowNull()][Ast]$Node
            )
            $unwrapped = Get-UnwrappedExpressionAst -Node $Node
            if ($unwrapped -is [HashtableAst]) {
                return [HashtableAst[]]@($unwrapped)
            }
            if ($unwrapped -is [BinaryExpressionAst] -and $unwrapped.Operator -eq [TokenKind]::Plus) {
                $left = @(Get-TopLevelMergedHashtable -Node $unwrapped.Left)
                $right = @(Get-TopLevelMergedHashtable -Node $unwrapped.Right)
                return [HashtableAst[]]@($left + $right)
            }
            return [HashtableAst[]]@()
        }

        <#
        .SYNOPSIS
        Extracts the first positional argument expression from a statically known array splat right-hand expression.
        .DESCRIPTION
        Recognizes @(...) ArrayExpressionAst and comma-separated ArrayLiteralAst forms and returns the first element expression, or $null when Node is not a static array literal.
        .PARAMETER Node
        Right-hand AST expression of a splat assignment.
        #>
        function Get-StaticArrayFirstElement {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.Ast])]
            param (
                [Parameter()][AllowNull()][Ast]$Node
            )
            $unwrapped = Get-UnwrappedExpressionAst -Node $Node
            if ($unwrapped -is [ArrayLiteralAst] -and $unwrapped.Elements.Count -gt 0) {
                return $unwrapped.Elements[0]
            }
            if ($unwrapped -is [ArrayExpressionAst] -and $unwrapped.SubExpression.Statements.Count -gt 0) {
                $firstStmt = Get-UnwrappedExpressionAst -Node $unwrapped.SubExpression.Statements[0]
                if ($firstStmt -is [ArrayLiteralAst] -and $firstStmt.Elements.Count -gt 0) {
                    return $firstStmt.Elements[0]
                }
                return $firstStmt
            }
            return $null
        }

        <#
        .SYNOPSIS
        Evaluates exact Path/-Pat/-Pa key safety outcomes across an ordered list of top-level merged hashtables.
        .DESCRIPTION
        Maps named source keys to Literal, Safe or Unsafe. Other keys do not bind the source.
        .PARAMETER Tables
        Top-level HashtableAst nodes supplying splat entries.
        #>
        function Get-HashtablePathKeyOutcome {
            [CmdletBinding()]
            [OutputType([hashtable])]
            param (
                [Parameter(Mandatory)][HashtableAst[]]$Tables
            )
            $outcomes = [hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($table in $Tables) {
                foreach ($pair in $table.KeyValuePairs) {
                    $key = Get-ConstantStringKey -KeyAst $pair.Item1
                    if ([string]::IsNullOrEmpty($key)) { continue }
                    if (Test-IsLiteralPathParameterName -ParameterName $key) {
                        $outcomes[$key] = 'Literal'
                    } elseif ($key -match '^Pa(?:t(?:h)?)?$') {
                        $outcomes[$key] = if (Test-SafeConstantPathArgument -Expression $pair.Item2) { 'Safe' } else { 'Unsafe' }
                    }
                }
            }
            return $outcomes
        }

        <#
        .SYNOPSIS
        Describes whether a splat assignment right-hand expression is a hashtable, a static array, or another expression.
        .DESCRIPTION
        Extracts exact Path key outcomes for top-level merged hashtables and positional element safety for static array splats.
        .PARAMETER RightAst
        Right-hand AST of a splat variable assignment.
        #>
        function Get-SplatRhsDescriptor {
            [CmdletBinding()]
            [OutputType([PSCustomObject])]
            param (
                [Parameter(Mandatory)][Ast]$RightAst
            )
            $tables = @(Get-TopLevelMergedHashtable -Node $RightAst)
            if ($tables.Count -gt 0) {
                return [PSCustomObject]@{
                    Kind        = 'Hashtable'
                    KeyOutcomes = (Get-HashtablePathKeyOutcome -Tables $tables)
                    ArrayUnsafe = $false
                }
            }
            $firstElem = Get-StaticArrayFirstElement -Node $RightAst
            if ($null -ne $firstElem) {
                return [PSCustomObject]@{
                    Kind        = 'Array'
                    KeyOutcomes = @{}
                    ArrayUnsafe = (-not (Test-SafeConstantPathArgument -Expression $firstElem))
                }
            }
            return [PSCustomObject]@{
                Kind        = 'Other'
                KeyOutcomes = @{}
                ArrayUnsafe = $false
            }
        }

        <#
        .SYNOPSIS
        Checks whether an assignment mutates a Path-like key of SplatIdentity via index or member syntax.
        .DESCRIPTION
        Recognizes $s['Path'], $s[('Path')], and $s.Path assignments while preserving scope identity and returning Matched, Key, IsEquals, and IsSafe.
        .PARAMETER Assignment
        AssignmentStatementAst to inspect.
        .PARAMETER SplatIdentity
        Canonical scope-preserving splat variable identifier.
        #>
        function Get-SplatPathMutationInfo {
            [CmdletBinding()]
            [OutputType([PSCustomObject])]
            param (
                [Parameter(Mandatory)][AssignmentStatementAst]$Assignment,
                [Parameter(Mandatory)][string]$SplatIdentity
            )
            $matchedKey = $null
            if ($Assignment.Left -is [IndexExpressionAst] -and
                $Assignment.Left.Target -is [VariableExpressionAst] -and
                (Get-CanonicalSplatIdentity -Variable $Assignment.Left.Target) -eq $SplatIdentity) {
                $matchedKey = Get-ConstantStringKey -KeyAst $Assignment.Left.Index
            } elseif ($Assignment.Left -is [MemberExpressionAst] -and
                $Assignment.Left.Expression -is [VariableExpressionAst] -and
                (Get-CanonicalSplatIdentity -Variable $Assignment.Left.Expression) -eq $SplatIdentity -and
                $Assignment.Left.Member -is [StringConstantExpressionAst]) {
                $matchedKey = $Assignment.Left.Member.Value
            }
            $literal = $matchedKey -and (Test-IsLiteralPathParameterName -ParameterName $matchedKey)
            return [PSCustomObject]@{
                Matched  = $literal -or ($matchedKey -match '^Pa(?:t(?:h)?)?$')
                Key      = $matchedKey
                IsEquals = ($Assignment.Operator -eq [TokenKind]::Equals)
                IsSafe   = $literal -or (Test-SafeConstantPathArgument -Expression $Assignment.Right)
            }
        }

        <#
        .SYNOPSIS
        Tests whether an AST expression references a given canonical scope-preserving splat variable identity.
        .DESCRIPTION
        Detects self-referential splat merges such as $s = $s + @{ Raw = $true } so prior unsafe entries are preserved.
        .PARAMETER Node
        AST expression to inspect.
        .PARAMETER SplatIdentity
        Canonical scope-preserving splat identifier.
        #>
        function Test-AstReferencesSplat {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][string]$SplatIdentity
            )
            foreach ($v in @($Node.FindAll({ param($n) $n -is [VariableExpressionAst] }, $true))) {
                if ((Get-CanonicalSplatIdentity -Variable $v) -eq $SplatIdentity) { return $true }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Collects assignments and .Remove() method calls targeting SplatIdentity directly inside ScopeAst, ordered by source offset.
        .DESCRIPTION
        Combines local-scope AssignmentStatementAst nodes with InvokeMemberExpressionAst calls matching $s.Remove('<key>') while recording the exact removed key string.
        .PARAMETER ScopeAst
        Enclosing function, scriptblock, or root AST.
        .PARAMETER SplatIdentity
        Canonical scope-preserving splat identifier.
        .PARAMETER ForChild
        Omit private caller assignments when collecting inherited state.
        #>
        function Get-SplatScopeAction {
            [CmdletBinding()]
            [OutputType([PSCustomObject[]])]
            param (
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [Parameter(Mandatory)][string]$SplatIdentity,
                [switch]$ForChild
            )
            $actions = [System.Collections.Generic.List[PSCustomObject]]::new()
            foreach ($assign in @(Get-LocalScopeAssignment -ScopeAst $ScopeAst -ForChild:$ForChild)) {
                $actions.Add([PSCustomObject]@{ Kind = 'Assign'; Offset = $assign.Extent.StartOffset; Node = $assign; RemovedKey = $null })
            }
            $invokes = @($ScopeAst.FindAll({
                param($n)
                $n -is [InvokeMemberExpressionAst] -and
                $n.Expression -is [VariableExpressionAst] -and
                $n.Member -is [StringConstantExpressionAst] -and
                $n.Member.Value -eq 'Remove' -and
                $null -ne $n.Arguments -and
                $n.Arguments.Count -ge 1
            }, $true))
            foreach ($inv in $invokes) {
                if (Test-NodeInsideDeferredBody -Node $inv -ScopeAst $ScopeAst) { continue }
                if ((Get-CanonicalSplatIdentity -Variable $inv.Expression) -ne $SplatIdentity) { continue }
                $removedKey = Get-ConstantStringKey -KeyAst $inv.Arguments[0]
                if ($removedKey -and ($removedKey -match '^Pa(?:t(?:h)?)?$' -or (Test-IsLiteralPathParameterName -ParameterName $removedKey))) {
                    $actions.Add([PSCustomObject]@{ Kind = 'RemovePath'; Offset = $inv.Extent.StartOffset; Node = $inv; RemovedKey = $removedKey })
                }
            }
            return [PSCustomObject[]]@($actions | Sort-Object -Property Offset)
        }

        <#
        .SYNOPSIS
        Applies a whole-variable splat assignment to State.UnsafeKeys and State.ConsumesPositionalZero.
        .DESCRIPTION
        Clears prior unsafe keys only on dominating non-self-merged '=' replacements and records exact unsafe hashtable keys or positional array markers.
        .PARAMETER Assign
        Whole-variable AssignmentStatementAst targeting SplatIdentity.
        .PARAMETER SplatIdentity
        Canonical scope-preserving splat identifier.
        .PARAMETER Dominates
        Whether Assign executes on every path reaching the evaluation point.
        .PARAMETER State
        Mutable hashtable holding UnsafeKeys and ConsumesPositionalZero.
        #>
        function Step-WholeSplatAssignmentState {
            [CmdletBinding()]
            [OutputType([void])]
            param (
                [Parameter(Mandatory)][AssignmentStatementAst]$Assign,
                [Parameter(Mandatory)][string]$SplatIdentity,
                [Parameter(Mandatory)][bool]$Dominates,
                [Parameter(Mandatory)][hashtable]$State
            )
            $rhs = Get-SplatRhsDescriptor -RightAst $Assign.Right
            $selfMerged = Test-AstReferencesSplat -Node $Assign.Right -SplatIdentity $SplatIdentity
            $replaces = $Assign.Operator -eq [TokenKind]::Equals -and -not $selfMerged
            if ($replaces -and $Dominates) {
                $State.UnsafeKeys.Clear()
                $State.NamedPath = $null
                $State.ConsumesPositionalZero = ($rhs.Kind -eq 'Array')
            } elseif ($replaces -and -not $rhs.KeyOutcomes.Count) {
                $State.NamedPath = $null
                $State.ConsumesPositionalZero = $State.ConsumesPositionalZero -and $rhs.Kind -eq 'Array'
            }
            if ($Dominates -and $rhs.KeyOutcomes.Count) {
                $State.NamedPath = @($rhs.KeyOutcomes.Keys)
                $State.ConsumesPositionalZero = $true
            }
            if ($rhs.ArrayUnsafe) { $null = $State.UnsafeKeys.Add('<array>') }
            foreach ($entry in $rhs.KeyOutcomes.GetEnumerator()) {
                if ($entry.Value -eq 'Unsafe') {
                    $null = $State.UnsafeKeys.Add($entry.Key)
                } elseif ($Assign.Operator -eq [TokenKind]::Equals -and $Dominates) {
                    $null = $State.UnsafeKeys.Remove($entry.Key)
                }
            }
        }

        <#
        .SYNOPSIS
        Applies one assignment or Remove('<key>') action to the tracked splat safety state.
        .DESCRIPTION
        Updates exact UnsafeKeys and ConsumesPositionalZero while clearing keys only when the action dominates DominanceTarget within DominanceScope.
        .PARAMETER Action
        Chronological splat action object (Assign or RemovePath).
        .PARAMETER SplatIdentity
        Canonical scope-preserving splat identifier.
        .PARAMETER DominanceTarget
        Target AST node that Action must dominate in order to clear unsafe state.
        .PARAMETER DominanceScope
        Scope boundary for dominance traversal.
        .PARAMETER State
        Mutable hashtable holding UnsafeKeys and ConsumesPositionalZero.
        #>
        function Step-SplatPathActionState {
            [CmdletBinding()]
            [OutputType([void])]
            param (
                [Parameter(Mandatory)][PSCustomObject]$Action,
                [Parameter(Mandatory)][string]$SplatIdentity,
                [Parameter(Mandatory)][Ast]$DominanceTarget,
                [Parameter(Mandatory)][Ast]$DominanceScope,
                [Parameter(Mandatory)][hashtable]$State
            )
            $dominates = Test-StatementDominatesCommand -StatementNode $Action.Node -CommandNode $DominanceTarget -ScopeAst $DominanceScope
            if ($Action.Kind -eq 'RemovePath') {
                if ($dominates) { $null = $State.UnsafeKeys.Remove($Action.RemovedKey) }
                if ($State.NamedPath -contains $Action.RemovedKey) {
                    $State.NamedPath = $null
                    $State.ConsumesPositionalZero = $false
                }
                return
            }
            $assign = $Action.Node
            if ($assign.Left -is [VariableExpressionAst] -and
                (Get-CanonicalSplatIdentity -Variable $assign.Left) -eq $SplatIdentity) {
                Step-WholeSplatAssignmentState -Assign $assign -SplatIdentity $SplatIdentity -Dominates $dominates -State $State
                return
            }
            $mut = Get-SplatPathMutationInfo -Assignment $assign -SplatIdentity $SplatIdentity
            if (-not $mut.Matched) { return }
            if ($dominates) {
                $State.NamedPath = @($mut.Key)
                $State.ConsumesPositionalZero = $true
            }
            if (-not $mut.IsSafe) {
                $null = $State.UnsafeKeys.Add($mut.Key)
            } elseif ($mut.IsEquals -and $dominates) {
                $null = $State.UnsafeKeys.Remove($mut.Key)
            }
        }

        <#
        .SYNOPSIS
        Tests whether Node sits in the repeating execution region of Loop rather than a once-only initializer or foreach enumerable.
        .DESCRIPTION
        Excludes ForEachStatementAst.Condition (the enumerable expression) and ForStatementAst.Initializer from loop-carried state checks.
        .PARAMETER Node
        AST node inside Loop to test.
        .PARAMETER Loop
        Enclosing LoopStatementAst.
        #>
        function Test-NodeInLoopRepeatingRegion {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][LoopStatementAst]$Loop
            )
            if ($Loop -is [ForEachStatementAst]) {
                return ($null -ne $Loop.Body -and (Test-AstDescendantOf -CandidateNode $Node -AncestorNode $Loop.Body))
            }
            if ($Loop -is [ForStatementAst]) {
                return ($null -eq $Loop.Initializer -or -not (Test-AstDescendantOf -CandidateNode $Node -AncestorNode $Loop.Initializer))
            }
            return $true
        }

        <#
        .SYNOPSIS
        Returns all enclosing repeating LoopStatementAst containers for Node within ScopeAst from innermost to outermost.
        .DESCRIPTION
        Excludes loops where Node resides only in a once-only foreach enumerable or for-loop initializer.
        .PARAMETER Node
        CommandAst being checked.
        .PARAMETER ScopeAst
        Enclosing execution scope boundary.
        #>
        function Get-EnclosingRepeatingLoop {
            [CmdletBinding()]
            [OutputType([LoopStatementAst[]])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $loops = [System.Collections.Generic.List[LoopStatementAst]]::new()
            $cursor = $Node.Parent
            while ($null -ne $cursor -and $cursor -ne $ScopeAst) {
                if ($cursor -is [LoopStatementAst] -and (Test-NodeInLoopRepeatingRegion -Node $Node -Loop $cursor)) {
                    $loops.Add($cursor)
                }
                $cursor = $cursor.Parent
            }
            return $loops.ToArray()
        }

        <#
        .SYNOPSIS
        Tests whether ActionNode sits in the Iterator clause of any enclosing ForStatementAst whose Body contains CommandNode.
        .DESCRIPTION
        Prevents a for-loop iterator clause from running before the first body execution while still allowing it to run between iterations.
        .PARAMETER ActionNode
        Action AST node to test.
        .PARAMETER CommandNode
        Target CommandAst inside the scope.
        .PARAMETER EnclosingLoops
        Enclosing repeating loops around CommandNode.
        #>
        function Test-ActionInEnclosingForIterator {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$ActionNode,
                [Parameter(Mandatory)][Ast]$CommandNode,
                [Parameter(Mandatory)][AllowEmptyCollection()][LoopStatementAst[]]$EnclosingLoops
            )
            foreach ($lp in $EnclosingLoops) {
                if ($lp -is [ForStatementAst] -and $null -ne $lp.Iterator -and $null -ne $lp.Body) {
                    if ((Test-AstDescendantOf -CandidateNode $ActionNode -AncestorNode $lp.Iterator) -and
                        (Test-AstDescendantOf -CandidateNode $CommandNode -AncestorNode $lp.Body)) {
                        return $true
                    }
                }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Creates an empty splat tracking state hashtable with a case-insensitive UnsafeKeys set.
        .DESCRIPTION
        Initializes UnsafeKeys and ConsumesPositionalZero for a new scope or loop unroll pass.
        #>
        function Get-EmptySplatState {
            [CmdletBinding()]
            [OutputType([hashtable])]
            param ()
            return @{
                UnsafeKeys             = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                ConsumesPositionalZero = $false
                NamedPath              = $null
            }
        }

        <#
        .SYNOPSIS
        Combines splat state across possible calls.
        .DESCRIPTION
        Any unsafe source counts. Only keep named keys if every caller supplies a named source, so later key removal can invalidate that guarantee.
        .PARAMETER State
        Accumulated state of the earlier calls.
        .PARAMETER Other
        State at another call site or on the next loop iteration.
        #>
        function Merge-SplatState {
            [CmdletBinding()]
            param (
                [Parameter(Mandatory)][hashtable]$State,
                [Parameter(Mandatory)][hashtable]$Other
            )
            $State.UnsafeKeys.UnionWith($Other.UnsafeKeys)
            $State.ConsumesPositionalZero = $State.ConsumesPositionalZero -and $Other.ConsumesPositionalZero
            if ($State.NamedPath -and $Other.NamedPath) {
                $State.NamedPath = @(($State.NamedPath + $Other.NamedPath) | Select-Object -Unique)
            } else {
                $State.NamedPath = $null
            }
        }

        <#
        .SYNOPSIS
        Computes the inherited caller-scope splat safety state for a function or scriptblock scope.
        .DESCRIPTION
        Resolves statically identifiable call sites of FunctionDefinitionAst or the lexical position of a ScriptBlockExpressionAst in its parent scope so member mutations inside the child scope inherit and refine caller bindings accurately.
        .PARAMETER SplatIdentity
        Canonical scope-preserving splat identifier.
        .PARAMETER ScopeAst
        Child FunctionDefinitionAst or ScriptBlockExpressionAst.
        .PARAMETER RootAst
        Root script AST.
        .PARAMETER VisitedScopes
        Set of visited scope start offsets preventing infinite recursion.
        #>
        function Get-InheritedSplatState {
            [CmdletBinding()]
            [OutputType([hashtable])]
            param (
                [Parameter(Mandatory)][string]$SplatIdentity,
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [Parameter(Mandatory)][Ast]$RootAst,
                [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[int]]$VisitedScopes
            )
            $combined = Get-EmptySplatState
            if ($ScopeAst -eq $RootAst) { return $combined }
            if (Test-ScopeDeclaresParameter -ScopeAst $ScopeAst -SplatIdentity $SplatIdentity) { return $combined }
            if ($VisitedScopes.Contains($ScopeAst.Extent.StartOffset)) { return $combined }
            $VisitedScopes = [System.Collections.Generic.HashSet[int]]::new($VisitedScopes)
            $null = $VisitedScopes.Add($ScopeAst.Extent.StartOffset)
            $parentScope = Get-EnclosingExecutionScope -Node $ScopeAst -RootAst $RootAst
            if ($ScopeAst -is [ScriptBlockExpressionAst]) {
                return (Get-SplatStateAtCommand -SplatIdentity $SplatIdentity -CommandNode $ScopeAst -ScopeAst $parentScope -RootAst $RootAst -VisitedScopes $VisitedScopes)
            }
            if ($ScopeAst -isnot [FunctionDefinitionAst]) { return $combined }
            $fnName = $ScopeAst.Name
            $callSites = @($parentScope.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -eq $fnName
            }, $true) | Where-Object -FilterScript { -not (Test-NodeInsideDeferredBody -Node $_ -ScopeAst $parentScope) })
            $first = $true
            foreach ($site in $callSites) {
                $siteState = Get-SplatStateAtCommand -SplatIdentity $SplatIdentity -CommandNode $site -ScopeAst $parentScope -RootAst $RootAst -VisitedScopes $VisitedScopes
                if ($first) {
                    $combined = $siteState
                    $first = $false
                } else {
                    Merge-SplatState -State $combined -Other $siteState
                }
            }
            return $combined
        }

        <#
        .SYNOPSIS
        Applies an ordered batch of loop-body splat actions against a single dominance target.
        .DESCRIPTION
        Helper for loop unrolling that feeds each action into Step-SplatPathActionState using LoopAst as the dominance boundary.
        .PARAMETER Actions
        Filtered chronological splat actions to apply.
        .PARAMETER SplatIdentity
        Canonical scope-preserving splat identifier.
        .PARAMETER DominanceTarget
        AST node that an action must dominate to clear unsafe state.
        .PARAMETER LoopAst
        Enclosing repeating LoopStatementAst boundary.
        .PARAMETER State
        Mutable splat state hashtable.
        #>
        function Step-LoopActionBatch {
            [CmdletBinding()]
            [OutputType([void])]
            param (
                [Parameter(Mandatory)][AllowEmptyCollection()][PSCustomObject[]]$Actions,
                [Parameter(Mandatory)][string]$SplatIdentity,
                [Parameter(Mandatory)][Ast]$DominanceTarget,
                [Parameter(Mandatory)][LoopStatementAst]$LoopAst,
                [Parameter(Mandatory)][hashtable]$State
            )
            foreach ($act in $Actions) {
                Step-SplatPathActionState -Action $act -SplatIdentity $SplatIdentity -DominanceTarget $DominanceTarget -DominanceScope $LoopAst -State $State
            }
        }

        <#
        .SYNOPSIS
        Simulates a second iteration of LoopAst by replaying post-call writes, for-loop iterator clauses, and pre-call next-iteration resets.
        .DESCRIPTION
        Returns the carried splat state at CommandNode on a subsequent iteration so unconditional resets before CommandNode clear prior post-call writes while unreset post-call writes remain flagged.
        .PARAMETER Actions
        Chronological splat actions in ScopeAst.
        .PARAMETER SplatIdentity
        Canonical scope-preserving splat identifier.
        .PARAMETER CommandNode
        Target CommandAst inside LoopAst.
        .PARAMETER LoopAst
        Enclosing repeating LoopStatementAst being unrolled.
        .PARAMETER InitialState
        Cloned iteration-1 state entering the remainder of the loop body.
        #>
        function Invoke-LoopCarriedSplatPass {
            [CmdletBinding()]
            [OutputType([hashtable])]
            param (
                [Parameter(Mandatory)][AllowEmptyCollection()][PSCustomObject[]]$Actions,
                [Parameter(Mandatory)][string]$SplatIdentity,
                [Parameter(Mandatory)][Ast]$CommandNode,
                [Parameter(Mandatory)][LoopStatementAst]$LoopAst,
                [Parameter(Mandatory)][hashtable]$InitialState
            )
            $carried = Get-EmptySplatState
            foreach ($k in $InitialState.UnsafeKeys) { $null = $carried.UnsafeKeys.Add($k) }
            $carried.ConsumesPositionalZero = $InitialState.ConsumesPositionalZero
            $carried.NamedPath = $InitialState.NamedPath
            $loopEnd = if ($null -ne $LoopAst.Body) { $LoopAst.Body } else { $LoopAst }
            $loopActions = @($Actions | Where-Object -FilterScript {
                (Test-AstDescendantOf -CandidateNode $_.Node -AncestorNode $LoopAst) -and
                (Test-NodeInLoopRepeatingRegion -Node $_.Node -Loop $LoopAst)
            })
            $hasForIter = $LoopAst -is [ForStatementAst] -and $null -ne $LoopAst.Iterator -and
                -not (Test-AstDescendantOf -CandidateNode $CommandNode -AncestorNode $LoopAst.Iterator)
            if ($hasForIter) {
                $iterActions = @($loopActions | Where-Object -FilterScript { Test-AstDescendantOf -CandidateNode $_.Node -AncestorNode $LoopAst.Iterator })
                $loopActions = @($loopActions | Where-Object -FilterScript { $_ -notin $iterActions })
            }
            $postActions = @($loopActions | Where-Object -FilterScript { $_.Offset -ge $CommandNode.Extent.StartOffset })
            Step-LoopActionBatch -Actions $postActions -SplatIdentity $SplatIdentity -DominanceTarget $loopEnd -LoopAst $LoopAst -State $carried
            if ($hasForIter) {
                Step-LoopActionBatch -Actions $iterActions -SplatIdentity $SplatIdentity -DominanceTarget $LoopAst.Iterator -LoopAst $LoopAst -State $carried
            }
            $preActions = @($loopActions | Where-Object -FilterScript {
                $_.Offset -lt $CommandNode.Extent.StartOffset
            })
            Step-LoopActionBatch -Actions $preActions -SplatIdentity $SplatIdentity -DominanceTarget $CommandNode -LoopAst $LoopAst -State $carried
            return $carried
        }

        <#
        .SYNOPSIS
        Computes the set of unsafe Path keys (and array-splat marker) for SplatIdentity at CommandNode.
        .DESCRIPTION
        Seeds inherited caller-scope bindings, replays chronological local assignments, mutations, and Remove() calls before CommandNode, and unrolls enclosing repeating loops to catch unreset loop-carried taint.
        .PARAMETER SplatIdentity
        Canonical scope-preserving splat identifier.
        .PARAMETER CommandNode
        The invoking CommandAst.
        .PARAMETER ScopeAst
        Enclosing execution scope AST.
        .PARAMETER RootAst
        Root script AST.
        .PARAMETER VisitedScopes
        Set of visited scope start offsets preventing infinite recursion.
        #>
        function Get-SplatStateAtCommand {
            [CmdletBinding()]
            [OutputType([hashtable])]
            param (
                [Parameter(Mandatory)][string]$SplatIdentity,
                [Parameter(Mandatory)][Ast]$CommandNode,
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [Parameter(Mandatory)][Ast]$RootAst,
                [Parameter()][AllowEmptyCollection()][System.Collections.Generic.HashSet[int]]$VisitedScopes = ([System.Collections.Generic.HashSet[int]]::new())
            )
            $state = Get-InheritedSplatState -SplatIdentity $SplatIdentity -ScopeAst $ScopeAst -RootAst $RootAst -VisitedScopes $VisitedScopes
            $actions = @(Get-SplatScopeAction -ScopeAst $ScopeAst -SplatIdentity $SplatIdentity -ForChild:($VisitedScopes.Count -gt 0))
            $loops = @(Get-EnclosingRepeatingLoop -Node $CommandNode -ScopeAst $ScopeAst)
            foreach ($act in $actions) {
                if ($act.Offset -ge $CommandNode.Extent.StartOffset) { break }
                if (Test-ActionInEnclosingForIterator -ActionNode $act.Node -CommandNode $CommandNode -EnclosingLoops $loops) { continue }
                Step-SplatPathActionState -Action $act -SplatIdentity $SplatIdentity -DominanceTarget $CommandNode -DominanceScope $ScopeAst -State $state
            }
            if ($state.UnsafeKeys.Count -gt 0 -or $loops.Count -eq 0) { return $state }
            foreach ($lp in $loops) {
                $carried = Invoke-LoopCarriedSplatPass -Actions $actions -SplatIdentity $SplatIdentity -CommandNode $CommandNode -LoopAst $lp -InitialState $state
                Merge-SplatState -State $state -Other $carried
            }
            return $state
        }

        <#
        .SYNOPSIS
        Tests whether a parameter name binds to LiteralPath, LP, or PSPath.
        .DESCRIPTION
        Accepts LP, PSPath, and unambiguous prefixes of LiteralPath of length two or greater.
        .PARAMETER ParameterName
        Raw parameter name without leading dash.
        #>
        function Test-IsLiteralPathParameterName {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$ParameterName
            )
            if ($ParameterName -match '^(?:LP|PSPath)$') { return $true }
            return ($ParameterName.Length -ge 2 -and 'LiteralPath'.StartsWith($ParameterName, [System.StringComparison]::OrdinalIgnoreCase))
        }

        <#
        .SYNOPSIS
        Processes one CommandParameterAst element while scanning filesystem cmdlet arguments.
        .DESCRIPTION
        Updates HasExplicitPath, ExpectValue, and DirectViolations for LiteralPath, Path/-Pa/-Pat, switch parameters (including abbreviations), and value-taking parameters.
        .PARAMETER Command
        Filesystem CommandAst being scanned.
        .PARAMETER CmdletName
        Canonical cmdlet name for parameter switch resolution.
        .PARAMETER Index
        Current element index inside Command.CommandElements.
        .PARAMETER Path
        Display path for violation messages.
        .PARAMETER State
        Mutable hashtable tracking HasExplicitPath, ExpectValue, and DirectViolations.
        #>
        function Step-CommandPathParameter {
            [CmdletBinding()]
            [OutputType([void])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command,
                [Parameter(Mandatory)][string]$CmdletName,
                [Parameter(Mandatory)][int]$Index,
                [Parameter(Mandatory)][string]$Path,
                [Parameter(Mandatory)][hashtable]$State
            )
            $el = $Command.CommandElements[$Index]
            $pName = $el.ParameterName
            $hasInline = $null -ne $el.Argument
            if (Test-IsLiteralPathParameterName -ParameterName $pName) {
                $State.HasExplicitPath = $true
                $State.ExpectValue = -not $hasInline
                return
            }
            if ($pName -match '^Pa(?:t(?:h)?)?$') {
                $State.HasExplicitPath = $true
                $arg = if ($hasInline) { $el.Argument } elseif (($Index + 1) -lt $Command.CommandElements.Count) { $Command.CommandElements[$Index + 1] } else { $null }
                if (-not (Test-SafeConstantPathArgument -Expression $arg)) {
                    $State.DirectViolations.Add("${Path}:$($Command.Extent.StartLineNumber) [M2] $($Command.GetCommandName()) uses -$pName with a dynamic or bracketed expression; use -LiteralPath.")
                }
                $State.ExpectValue = -not $hasInline
                return
            }
            $isSwitch = Test-IsCmdletSwitchParameter -CmdletName $CmdletName -ParameterName $pName
            $State.ExpectValue = (-not $hasInline) -and (-not $isSwitch)
        }

        <#
        .SYNOPSIS
        Extracts path parameter violations, ordered positional items, and splat bindings from a filesystem CommandAst.
        .DESCRIPTION
        Walks CommandElements in exact command order using real cmdlet switch metadata so positional expressions and array splats preserve binding order while keeping scope-preserving splat identities.
        .PARAMETER Command
        The filesystem CommandAst to parse.
        .PARAMETER CmdletName
        Canonical cmdlet name.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-CommandPathBindingInfo {
            [CmdletBinding()]
            [OutputType([PSCustomObject])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command,
                [Parameter(Mandatory)][string]$CmdletName,
                [Parameter(Mandatory)][string]$Path
            )
            $state = @{
                DirectViolations = [System.Collections.Generic.List[string]]::new()
                HasExplicitPath  = $false
                ExpectValue      = $false
            }
            $splatBindings = [System.Collections.Generic.List[PSCustomObject]]::new()
            $orderedPositional = [System.Collections.Generic.List[PSCustomObject]]::new()
            for ($i = 1; $i -lt $Command.CommandElements.Count; $i++) {
                $el = $Command.CommandElements[$i]
                if ($el -is [CommandParameterAst]) {
                    Step-CommandPathParameter -Command $Command -CmdletName $CmdletName -Index $i -Path $Path -State $state
                    continue
                }
                if ($state.ExpectValue) {
                    $state.ExpectValue = $false
                    continue
                }
                if ($el -is [VariableExpressionAst] -and $el.Splatted) {
                    $binding = [PSCustomObject]@{
                        Kind        = 'Splat'
                        Identity    = (Get-CanonicalSplatIdentity -Variable $el)
                        DisplayName = $el.VariablePath.UserPath
                        Node        = $el
                    }
                    $splatBindings.Add($binding)
                    $orderedPositional.Add($binding)
                    continue
                }
                $orderedPositional.Add([PSCustomObject]@{ Kind = 'Expr'; Identity = $null; DisplayName = $null; Node = $el })
            }
            return [PSCustomObject]@{
                DirectViolations       = $state.DirectViolations.ToArray()
                HasExplicitPath        = $state.HasExplicitPath
                SplatBindings          = $splatBindings.ToArray()
                OrderedPositionalItems = $orderedPositional.ToArray()
            }
        }

        <#
        .SYNOPSIS
        Checks the first positional item binding Path (index 0) across expressions and array splats in command order.
        .DESCRIPTION
        Skips hashtable splats that do not consume positional index 0 and returns a violation string if the position-0 expression or array splat element is dynamic or bracketed.
        .PARAMETER Command
        Filesystem CommandAst being inspected.
        .PARAMETER OrderedPositionalItems
        Ordered expressions and splat descriptors from Get-CommandPathBindingInfo.
        .PARAMETER SplatStates
        Map of canonical splat identity to state returned by Get-SplatStateAtCommand.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-PositionalPathViolation {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command,
                [Parameter(Mandatory)][AllowEmptyCollection()][PSCustomObject[]]$OrderedPositionalItems,
                [Parameter(Mandatory)][hashtable]$SplatStates,
                [Parameter(Mandatory)][string]$Path
            )
            foreach ($item in $OrderedPositionalItems) {
                if ($item.Kind -eq 'Expr') {
                    if (-not (Test-SafeConstantPathArgument -Expression $item.Node)) {
                        return "${Path}:$($Command.Extent.StartLineNumber) [M2] $($Command.GetCommandName()) binds a dynamic or bracketed positional Path argument; use -LiteralPath."
                    }
                    return $null
                }
                $splatState = $SplatStates[$item.Identity]
                if ($splatState.UnsafeKeys.Contains('<array>')) {
                    return "${Path}:$($Command.Extent.StartLineNumber) [M2] $($Command.GetCommandName()) splats @$($item.DisplayName) with a dynamic positional Path element; use LiteralPath."
                }
                if ($splatState.ConsumesPositionalZero) { return $null }
            }
            return $null
        }

        <#
        .SYNOPSIS
        Inspects a single filesystem CommandAst for unsafe -Path, positional path, or splatted Path usage.
        .DESCRIPTION
        Evaluates direct parameter violations, named hashtable splat Path entries, and position-0 binding order across expressions and array splats while honoring explicit parameter override precedence.
        .PARAMETER Command
        The filesystem CommandAst to inspect.
        .PARAMETER CmdletName
        Canonical cmdlet name.
        .PARAMETER ScopeAst
        The enclosing execution scope AST for splat resolution.
        .PARAMETER RootAst
        Root script AST.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-CommandPathViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command,
                [Parameter(Mandatory)][string]$CmdletName,
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [Parameter(Mandatory)][Ast]$RootAst,
                [Parameter(Mandatory)][string]$Path
            )
            $info = Get-CommandPathBindingInfo -Command $Command -CmdletName $CmdletName -Path $Path
            $results = [System.Collections.Generic.List[string]]::new()
            foreach ($v in $info.DirectViolations) { $results.Add($v) }
            if ($info.HasExplicitPath) { return $results.ToArray() }
            $splatStates = @{}
            foreach ($splat in $info.SplatBindings) {
                $splatState = Get-SplatStateAtCommand -SplatIdentity $splat.Identity -CommandNode $Command -ScopeAst $ScopeAst -RootAst $RootAst
                $splatStates[$splat.Identity] = $splatState
                $hasNamedUnsafe = @($splatState.UnsafeKeys | Where-Object -FilterScript { $_ -ne '<array>' }).Count -gt 0
                if ($hasNamedUnsafe) {
                    $results.Add("${Path}:$($Command.Extent.StartLineNumber) [M2] $($Command.GetCommandName()) splats @$($splat.DisplayName) with a dynamic Path entry; use LiteralPath.")
                }
            }
            if (@($splatStates.Values | Where-Object -Property NamedPath).Count) { return $results.ToArray() }
            $posViolation = Get-PositionalPathViolation -Command $Command -OrderedPositionalItems $info.OrderedPositionalItems -SplatStates $splatStates -Path $Path
            if ($null -ne $posViolation) { $results.Add($posViolation) }
            return $results.ToArray()
        }

        <#
        .SYNOPSIS
        Finds filesystem cmdlet calls using -Path instead of -LiteralPath for dynamic or bracketed paths.
        .DESCRIPTION
        Resolves canonical cmdlet names (including module-qualified names and active environment aliases) and inspects direct, positional, and splatted path bindings in each command's enclosing execution scope.
        .PARAMETER Source
        PowerShell source text to analyze.
        .PARAMETER Path
        Display path for violation messages.
        .PARAMETER AliasMap
        Optional alias-to-cmdlet map overriding the active environment aliases for cross-platform testing.
        #>
        function Get-LiteralPathViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Source,
                [Parameter(Mandatory)][string]$Path,
                [Parameter()][hashtable]$AliasMap = $script:RuntimeAliasMap
            )
            $parseErrors = $null
            $ast = [Parser]::ParseInput($Source, [ref]$null, [ref]$parseErrors)
            if ($parseErrors -and $parseErrors.Count -gt 0) {
                throw "Parse error in ${Path}: $($parseErrors[0].Message)"
            }
            $violations = [System.Collections.Generic.List[string]]::new()
            $commands = @($ast.FindAll({ param($n) $n -is [CommandAst] }, $true))
            foreach ($cmd in $commands) {
                $canonical = Resolve-CanonicalPathCmdletName -CommandName $cmd.GetCommandName() -AliasMap $AliasMap
                if ($canonical -notin $script:TargetPathCmdlets) { continue }
                $scope = Get-EnclosingExecutionScope -Node $cmd -RootAst $ast
                foreach ($v in @(Get-CommandPathViolation -Command $cmd -CmdletName $canonical -ScopeAst $scope -RootAst $ast -Path $Path)) {
                    $violations.Add($v)
                }
            }
            return $violations.ToArray()
        }
    }

    Context -Name 'Codebase Compliance' -Fixture {
        It -Name 'Uses -LiteralPath for dynamic filesystem paths across tracked BridgeWatcher, run.ps1, and scripts files' -Test {
            $tracked = @(Get-TrackedPowerShellPath -RepositoryRoot $script:RepoRoot | Where-Object -FilterScript {
                $_ -match '^(BridgeWatcher/|scripts/|run\.ps1$)' -and $_ -match '\.(ps1|psm1)$'
            })
            $tracked.Count | Should -BeGreaterThan -ExpectedValue 0

            $allViolations = [System.Collections.Generic.List[string]]::new()
            foreach ($relPath in $tracked) {
                $source = Get-ReviewFileContent -RepositoryRoot $script:RepoRoot -RelativePath $relPath
                foreach ($v in @(Get-LiteralPathViolation -Source $source -Path $relPath)) {
                    $allViolations.Add($v)
                }
            }
            if ($allViolations.Count -gt 0) {
                throw ($allViolations -join [Environment]::NewLine)
            }
        }
    }

    Context -Name 'Rule Checker Adversarial Verification' -Fixture {
        It -Name 'Reads exactly the tracked filename rather than the provider lookalike' -Test {
            $repo = Join-Path -Path $TestDrive -ChildPath 'source'
            $null = [IO.Directory]::CreateDirectory("$repo/scripts/a")
            $path = if ($IsWindows) { 'scripts/a/b[1].ps1' } else { 'scripts/a\b[1].ps1' }
            $other = if ($IsWindows) { 'scripts/a/b1.ps1' } else { 'scripts/a/b[1].ps1' }
            [IO.File]::WriteAllText([IO.Path]::Combine($repo, $path), 'Get-Content -Path $file; Write-Warning $ImageSrc')
            [IO.File]::WriteAllText([IO.Path]::Combine($repo, $other), 'Write-Output -InputObject "safe"')
            git init --quiet "$repo"
            $LASTEXITCODE | Should -Be -ExpectedValue 0
            git -C "$repo" --literal-pathspecs add -- "$path"
            $LASTEXITCODE | Should -Be -ExpectedValue 0
            $listed = @(Get-TrackedPowerShellPath -RepositoryRoot $repo)
            $listed.Count | Should -Be -ExpectedValue 1
            $listed[0] | Should -BeExactly -ExpectedValue $path
            $source = Get-ReviewFileContent -RepositoryRoot $repo -RelativePath $listed[0]
            $source | Should -BeExactly -ExpectedValue 'Get-Content -Path $file; Write-Warning $ImageSrc'
            @(Get-LiteralPathViolation -Source $source -Path $path) | Should -Match -RegularExpression '\[M2\]'
        }

        It -Name 'Resolves the path binding for <Case>' -ForEach @(
            @{ Case = 'push working directory'; Code = 'Push-Location -Path $resolvedRoot'; Count = 1 }
            @{ Case = 'push literal directory'; Code = 'Push-Location -LiteralPath $resolvedRoot'; Count = 0 }
            @{ Case = 'both callers name source'; Code = 'function F { Copy-Item $dest @h }; $h = @{ LiteralPath = $file }; F; $h = @{ Path = "safe.txt" }; F'; Count = 0 }
            @{ Case = 'one caller omits source'; Code = 'function F { Copy-Item $dest @h }; $h = @{ LiteralPath = $file }; F; $h = @{ Force = $true }; F'; Count = 1 }
            @{ Case = 'possible source removed'; Code = 'function F { $h.Remove("Path"); Copy-Item $dest @h }; $h = @{ LiteralPath = $file }; F; $h = @{ Path = "safe.txt" }; F'; Count = 1 }
            @{ Case = 'unrelated source key removed'; Code = 'function F { $h.Remove("PSPath"); Copy-Item $dest @h }; $h = @{ LiteralPath = $file }; F; $h = @{ Path = "safe.txt" }; F'; Count = 0 }
            @{ Case = 'data file import'; Code = 'Import-PowerShellDataFile -Path $configPath'; Count = 1 }
            @{ Case = 'literal data file'; Code = 'Import-PowerShellDataFile -LiteralPath $configPath'; Count = 0 }
            @{ Case = 'right merge operand'; Code = '$s = @{ Raw = $true } + @{ Path = $file }; Get-Content @s'; Count = 1 }
            @{ Case = 'explicit literal alias'; Code = '$h = @{ PSPath = $file }; Copy-Item @h $dest'; Count = 0 }
            @{ Case = 'unbound after replacement'; Code = '$h = @{ LiteralPath = $file }; if ($other) { $h = @{ Force = $true } }; Copy-Item @h $dest'; Count = 1 }
            @{ Case = 'optional extra key'; Code = '$h = @{ LiteralPath = $file }; if ($force) { $h.Force = $true }; Copy-Item @h $dest'; Count = 0 }
            @{ Case = 'no named source'; Code = '$h = @{ Raw = $true }; Get-Content @h $file'; Count = 1 }
            @{ Case = 'second caller'; Code = '$s = @{ Path = $file }; function Outer { function Inner { Get-Content @s }; if ($ok) { $s = @{ LiteralPath = $file }; Inner } else { Inner } }; Outer'; Count = 1 }
            @{ Case = 'inherited array'; Code = '$a = @("safe.txt"); function F { Copy-Item @a $dest }; F'; Count = 0 }
            @{ Case = 'mixed callers'; Code = 'function F { Copy-Item @a $dest }; $a = @("safe.txt"); F; $a = @{ Force = $true }; F'; Count = 1 }
            @{ Case = 'iterator after body'; Code = '$s = @{ Path = "safe.txt" }; for ($i = 0; $i -lt 2 -and (Test-Path @s); $s.Path = $file) { $s.Path = "safe.txt"; $i++ }'; Count = 1 }
            @{ Case = 'iterator resets path'; Code = '$s = @{ Path = "safe.txt" }; for ($i = 0; $i -lt 2 -and (Test-Path @s); $s.Path = "safe.txt") { $s.Path = $file; $i++ }'; Count = 0 }
            @{ Case = 'loop changes shape'; Code = '$a = @("safe.txt"); foreach ($i in 1,2) { Copy-Item @a $file; $a = @{ Force = $true } }'; Count = 1 }
            @{ Case = 'named source'; Code = '$h = @{ LiteralPath = $file }; Copy-Item @h $dest'; Count = 0 }
            @{ Case = 'named source after destination'; Code = '$h = @{ Path = "safe" }; Copy-Item $dest @h'; Count = 0 }
            @{ Case = 'source mutation'; Code = '$h = @{}; $h.LiteralPath = $file; Copy-Item @h $dest'; Count = 0 }
            @{ Case = 'source removed'; Code = '$h = @{ LiteralPath = $file }; $h.Remove("LiteralPath"); Copy-Item @h $file'; Count = 1 }
            @{ Case = 'script binding'; Code = '$script:s = @{ Path = $file }; Get-Content @s'; Count = 1 }
            @{ Case = 'private local'; Code = 'function F { $private:s = @{ Path = $file }; Get-Content @s }; F'; Count = 1 }
            @{ Case = 'private in caller'; Code = '$private:s = @{ Path = $file }; function F { Get-Content @s }; F'; Count = 0 }
            @{ Case = 'skipped pipeline removal'; Code = '$s = @{ Path = $file }; Write-Output ok || ($s.Remove("Path")); Get-Content @s'; Count = 1 }
            @{ Case = 'dot source exits'; Code = '$s = @{ Path = $file }; . { return; $s = @{ Path = "safe" } }; Get-Content @s'; Count = 1 }
            @{ Case = 'dot source replaces'; Code = '$s = @{ Path = $file }; . { $s = @{ Path = "safe" } }; Get-Content @s'; Count = 0 }
        ) -Test {
            $issues = @(Get-LiteralPathViolation -Source $Code -Path 'Fixture.ps1')
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M2\]' }
        }

        It -Name 'Flags Rename-Item, module-qualified cmdlets, abbreviated switches and -Pa, -OlderThan with dynamic path, array splats, nested value tables, inherited splats, loop-carried writes, and conditional Remove' -Test {
            @(Get-LiteralPathViolation -Source "Rename-Item -Path `$file -NewName 'renamed.txt'" -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'
            @(Get-LiteralPathViolation -Source 'Microsoft.PowerShell.Management\Get-Content -Path $file -Raw' -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'
            @(Get-LiteralPathViolation -Source 'Get-Content -Pa $file -Raw' -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'
            @(Get-LiteralPathViolation -Source 'Get-Content -Ra $file' -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'
            @(Get-LiteralPathViolation -Source "Test-Path -OlderThan '2000-01-01' `$file" -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'
            @(Get-LiteralPathViolation -Source 'ls $file' -Path 'Fixture.ps1' -AliasMap @{ 'ls' = 'Get-ChildItem' }) | Should -Match -RegularExpression '\[M2\]'

            $arraySplat = @'
$a = @($file)
Get-Content @a
'@
            @(Get-LiteralPathViolation -Source $arraySplat -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $nestedValueTable = @'
$s = @{ Path = $( $null = @{ Path = 'safe.txt' }; $file ) }
Get-Content @s
'@
            @(Get-LiteralPathViolation -Source $nestedValueTable -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $inheritedSplat = @'
$s = @{ Path = $file }
function Read-Fixture { Get-Content @s }
Read-Fixture
'@
            @(Get-LiteralPathViolation -Source $inheritedSplat -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $loopCarried = @'
$s = @{ Path = 'safe.txt' }
foreach ($i in 1, 2) {
    Get-Content @s
    $s.Path = $file
}
'@
            @(Get-LiteralPathViolation -Source $loopCarried -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $conditionalRemove = @'
$s = @{ Path = $file }
if ($false) { $s.Remove('Path') }
Get-Content @s
'@
            @(Get-LiteralPathViolation -Source $conditionalRemove -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $selfMerge = @'
$s = @{ Path = $file }
$s = $s + @{ Raw = $true }
Get-Content @s
'@
            @(Get-LiteralPathViolation -Source $selfMerge -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $scriptBlockOwn = '1 | ForEach-Object { $s = @{ Path = $file }; Get-Content @s }'
            @(Get-LiteralPathViolation -Source $scriptBlockOwn -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $wrongRemoveKey = @'
$s = @{ Path = $file }
$s.Remove('Pa')
Get-Content @s
'@
            @(Get-LiteralPathViolation -Source $wrongRemoveKey -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $shortCircuitRemove = @'
$s = @{ Path = $file }
$false -and $s.Remove('Path')
Get-Content @s
'@
            @(Get-LiteralPathViolation -Source $shortCircuitRemove -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $globalScopeSeparate = @'
function Read-LocalSplat {
    $s = @{ Path = $file }
    $global:s = @{ Path = 'safe.txt' }
    Get-Content @s
}
Read-LocalSplat
'@
            @(Get-LiteralPathViolation -Source $globalScopeSeparate -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $inheritedSkippedMut = @'
$s = @{ Path = $file }
function Read-InheritedMut {
    if ($false) { $s.Path = 'safe.txt' }
    Get-Content @s
}
Read-InheritedMut
'@
            @(Get-LiteralPathViolation -Source $inheritedSkippedMut -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $dotSourcedTaint = @'
$s = @{ LiteralPath = $dyn }
. { $s = @{ Path = $dyn } }
Get-Content @s
'@
            @(Get-LiteralPathViolation -Source $dotSourcedTaint -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $forIteratorNoDom = @'
$s = @{ Path = $dyn }
for ($i = 0; $i -lt 2; $s = @{ Path = 'safe.txt' }) {
    Get-Content @s
    break
}
'@
            @(Get-LiteralPathViolation -Source $forIteratorNoDom -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $hashSplatBeforePositional = @'
$h = @{ Raw = $true }
Get-Content @h $file
'@
            @(Get-LiteralPathViolation -Source $hashSplatBeforePositional -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $innerLoopUnreset = @'
foreach ($x in 1, 2) {
    $s = @{ Path = 'safe.txt' }
    foreach ($y in 1, 2) {
        Get-Content @s
        $s.Path = $file
    }
}
'@
            @(Get-LiteralPathViolation -Source $innerLoopUnreset -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            {
                & $script:StyleModule { ConvertFrom-NulDelimitedUtf8Byte -RawBytes ([byte[]]@(0x61, 0xFF, 0x2E, 0x70, 0x73, 0x31, 0x00)) }
            } | Should -Throw -ErrorId '*DecoderFallbackException*'
        }

        It -Name 'Allows native non-alias ls, -OlderThan with constant path, safe and ordered array splats, unconditional Remove(Path), foreach enumerables, loop resets, inherited safe mutations, and -LiteralPath' -Test {
            @(Get-LiteralPathViolation -Source 'ls $file' -Path 'Fixture.ps1' -AliasMap @{}) | Should -BeNullOrEmpty

            $valid = @'
$content = Get-Content -LiteralPath $file -Raw
$byPsPath = Get-Content -PSPath $file -Raw
Rename-Item -LiteralPath $file -NewName 'renamed.txt'
Test-Path -OlderThan $cutoff 'safe.txt'
$files = Get-ChildItem -Path '*.ps1'
$hasTestDrive = Test-Path -Path 'TestDrive:\'
$safeArr = @('safe.txt')
Get-Content @safeArr
$destArr = @($dest)
Copy-Item 'safe.txt' @destArr
$removed = @{ Path = $file }
$removed.Remove('Path')
$removed.LiteralPath = $file
Get-Content @removed
$once = @{ Path = 'safe.txt' }
Get-Content @once
$once.Path = $file
$fe = @{ Path = 'safe.txt' }
foreach ($i in (Get-Content @fe)) {
    $fe.Path = $file
}
foreach ($i in 1, 2) {
    $lr = @{ Path = 'safe.txt' }
    Get-Content @lr
    $lr.Path = $file
}
$outer = @{ Path = $file }
function Read-Shadowed {
    $outer = @{ LiteralPath = $file }
    Get-Content @outer
}
Read-Shadowed
$mutOuter = @{ Path = $file }
function Read-ClearedMut {
    $mutOuter.Path = 'safe.txt'
    Get-Content @mutOuter
}
Read-ClearedMut
$s = @{ Path = $missing }
Get-Content @s -Path 'safe.txt'
'@
            @(Get-LiteralPathViolation -Source $valid -Path 'Fixture.ps1') | Should -BeNullOrEmpty
        }
    }
}
