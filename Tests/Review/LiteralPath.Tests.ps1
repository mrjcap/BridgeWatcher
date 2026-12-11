using namespace System.Management.Automation.Language

Describe -Name 'LiteralPath Filesystem Guardrail (M2)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'ReviewAstHelpers.psm1') -Force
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
            'Resolve-Path',
            'Get-Item',
            'Get-ItemProperty',
            'Set-ItemProperty',
            'Remove-ItemProperty'
        )
        $script:CandidateAliasNames = @(
            'gc', 'cat', 'type', 'sc', 'ac', 'clc', 'gci', 'dir', 'ls',
            'ri', 'rm', 'del', 'mi', 'mv', 'cpi', 'cp', 'rni', 'ren',
            'rvpa', 'gi', 'gp', 'sp', 'rp'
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
        Evaluates Path entries across an ordered list of top-level merged hashtables.
        .DESCRIPTION
        Returns 'Unsafe', 'Safe', or 'None' based on the last Path/-Pa/-Pat key defined in Tables.
        .PARAMETER Tables
        Top-level HashtableAst nodes supplying splat entries.
        #>
        function Get-HashtablePathState {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][HashtableAst[]]$Tables
            )
            $state = 'None'
            foreach ($table in $Tables) {
                foreach ($pair in $table.KeyValuePairs) {
                    $key = Get-ConstantStringKey -KeyAst $pair.Item1
                    if ($null -eq $key -or $key -notmatch '^Pa(?:t(?:h)?)?$') { continue }
                    $state = if (Test-SafeConstantPathArgument -Expression $pair.Item2) { 'Safe' } else { 'Unsafe' }
                }
            }
            return $state
        }

        <#
        .SYNOPSIS
        Evaluates whether a splat assignment right-hand expression defines an unsafe Path key or unsafe positional array element.
        .DESCRIPTION
        Inspects top-level merged hashtables for Path entries and static array splats for first positional arguments, returning 'Unsafe', 'Safe', or 'None'.
        .PARAMETER RightAst
        Right-hand AST of a splat variable assignment.
        #>
        function Get-SplatRhsPathState {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][Ast]$RightAst
            )
            $tables = @(Get-TopLevelMergedHashtable -Node $RightAst)
            if ($tables.Count -gt 0) {
                return (Get-HashtablePathState -Tables $tables)
            }
            $firstElem = Get-StaticArrayFirstElement -Node $RightAst
            if ($null -eq $firstElem) { return 'None' }
            if (Test-SafeConstantPathArgument -Expression $firstElem) { return 'Safe' }
            return 'Unsafe'
        }

        <#
        .SYNOPSIS
        Checks whether an assignment mutates the Path key of SplatName via index or member syntax.
        .DESCRIPTION
        Recognizes $s['Path'], $s[('Path')], and $s.Path assignments and returns a descriptor with Matched, IsEquals, and IsSafe.
        .PARAMETER Assignment
        AssignmentStatementAst to inspect.
        .PARAMETER SplatName
        Target unqualified splat variable name.
        #>
        function Get-SplatPathMutationInfo {
            [CmdletBinding()]
            [OutputType([PSCustomObject])]
            param (
                [Parameter(Mandatory)][AssignmentStatementAst]$Assignment,
                [Parameter(Mandatory)][string]$SplatName
            )
            $matchedKey = $null
            if ($Assignment.Left -is [IndexExpressionAst] -and
                $Assignment.Left.Target -is [VariableExpressionAst] -and
                (Get-UnqualifiedVariableName -UserPath $Assignment.Left.Target.VariablePath.UserPath) -eq $SplatName) {
                $matchedKey = Get-ConstantStringKey -KeyAst $Assignment.Left.Index
            } elseif ($Assignment.Left -is [MemberExpressionAst] -and
                $Assignment.Left.Expression -is [VariableExpressionAst] -and
                (Get-UnqualifiedVariableName -UserPath $Assignment.Left.Expression.VariablePath.UserPath) -eq $SplatName -and
                $Assignment.Left.Member -is [StringConstantExpressionAst]) {
                $matchedKey = $Assignment.Left.Member.Value
            }
            return [PSCustomObject]@{
                Matched  = ($null -ne $matchedKey) -and ($matchedKey -match '^Pa(?:t(?:h)?)?$')
                IsEquals = ($Assignment.Operator -eq [TokenKind]::Equals)
                IsSafe   = (Test-SafeConstantPathArgument -Expression $Assignment.Right)
            }
        }

        <#
        .SYNOPSIS
        Tests whether an AST expression references a given unqualified variable name.
        .DESCRIPTION
        Detects self-referential splat merges such as $s = $s + @{ Raw = $true } so prior unsafe entries are preserved.
        .PARAMETER Node
        AST expression to inspect.
        .PARAMETER VariableName
        Unqualified variable name.
        #>
        function Test-AstReferencesVariable {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][string]$VariableName
            )
            foreach ($v in @($Node.FindAll({ param($n) $n -is [VariableExpressionAst] }, $true))) {
                if ((Get-UnqualifiedVariableName -UserPath $v.VariablePath.UserPath) -eq $VariableName) { return $true }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Collects assignments and .Remove('Path') method calls targeting SplatName directly inside ScopeAst, ordered by source offset.
        .DESCRIPTION
        Combines local-scope AssignmentStatementAst nodes with InvokeMemberExpressionAst calls matching $s.Remove('Path') for chronological state evaluation.
        .PARAMETER ScopeAst
        Enclosing function or root AST.
        .PARAMETER SplatName
        Target unqualified splat variable name.
        #>
        function Get-SplatScopeAction {
            [CmdletBinding()]
            [OutputType([PSCustomObject[]])]
            param (
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [Parameter(Mandatory)][string]$SplatName
            )
            $actions = [System.Collections.Generic.List[PSCustomObject]]::new()
            foreach ($assign in @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)) {
                $actions.Add([PSCustomObject]@{ Kind = 'Assign'; Offset = $assign.Extent.StartOffset; Node = $assign })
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
                if ((Get-UnqualifiedVariableName -UserPath $inv.Expression.VariablePath.UserPath) -ne $SplatName) { continue }
                $removedKey = Get-ConstantStringKey -KeyAst $inv.Arguments[0]
                if ($null -ne $removedKey -and $removedKey -match '^Pa(?:t(?:h)?)?$') {
                    $actions.Add([PSCustomObject]@{ Kind = 'RemovePath'; Offset = $inv.Extent.StartOffset; Node = $inv })
                }
            }
            return [PSCustomObject[]]@($actions | Sort-Object -Property Offset)
        }

        <#
        .SYNOPSIS
        Applies one assignment or Remove('Path') action to the tracked splat safety state.
        .DESCRIPTION
        Updates HasUnsafe and SawLocalBinding based on whole-splat assignments, Path key mutations, and Path removals while honoring branch domination for clearing.
        .PARAMETER Action
        Chronological splat action object (Assign or RemovePath).
        .PARAMETER SplatName
        Target unqualified splat variable name.
        .PARAMETER CommandNode
        CommandAst being evaluated.
        .PARAMETER ScopeAst
        Enclosing function or root AST.
        .PARAMETER State
        Mutable hashtable holding HasUnsafe and SawLocalBinding booleans.
        #>
        function Step-SplatPathActionState {
            [CmdletBinding()]
            [OutputType([void])]
            param (
                [Parameter(Mandatory)][PSCustomObject]$Action,
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][Ast]$CommandNode,
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [Parameter(Mandatory)][hashtable]$State
            )
            $dominates = Test-StatementDominatesCommand -StatementNode $Action.Node -CommandNode $CommandNode -ScopeAst $ScopeAst
            if ($Action.Kind -eq 'RemovePath') {
                if ($dominates) { $State.HasUnsafe = $false }
                return
            }
            $assign = $Action.Node
            if ($assign.Left -is [VariableExpressionAst] -and
                (Get-UnqualifiedVariableName -UserPath $assign.Left.VariablePath.UserPath) -eq $SplatName) {
                $State.SawLocalBinding = $true
                $rhsState = Get-SplatRhsPathState -RightAst $assign.Right
                $selfMerged = Test-AstReferencesVariable -Node $assign.Right -VariableName $SplatName
                if ($rhsState -eq 'Unsafe') {
                    $State.HasUnsafe = $true
                } elseif ($assign.Operator -eq [TokenKind]::Equals -and $dominates -and ($rhsState -eq 'Safe' -or -not $selfMerged)) {
                    $State.HasUnsafe = $false
                }
                return
            }
            $mut = Get-SplatPathMutationInfo -Assignment $assign -SplatName $SplatName
            if (-not $mut.Matched) { return }
            $State.SawLocalBinding = $true
            if (-not $mut.IsSafe) {
                $State.HasUnsafe = $true
            } elseif ($mut.IsEquals -and $dominates) {
                $State.HasUnsafe = $false
            }
        }

        <#
        .SYNOPSIS
        Returns the outermost LoopStatementAst enclosing Node within ScopeAst, or $null when outside loops.
        .DESCRIPTION
        Identifies loop-carried execution contexts so post-call splat mutations within the same loop body are checked for subsequent iterations.
        .PARAMETER Node
        CommandAst being checked.
        .PARAMETER ScopeAst
        Enclosing function or root AST boundary.
        #>
        function Get-OutermostEnclosingLoop {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.Ast])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $loop = $null
            $cursor = $Node.Parent
            while ($null -ne $cursor -and $cursor -ne $ScopeAst) {
                if ($cursor -is [LoopStatementAst]) { $loop = $cursor }
                $cursor = $cursor.Parent
            }
            return $loop
        }

        <#
        .SYNOPSIS
        Tests whether SplatName is declared as a parameter on a FunctionDefinitionAst.
        .DESCRIPTION
        Prevents caller-scope dynamic variable lookup when the function declares its own parameter with the same name.
        .PARAMETER FunctionAst
        Enclosing FunctionDefinitionAst.
        .PARAMETER SplatName
        Unqualified splat variable name.
        #>
        function Test-FunctionDeclaresParameter {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][FunctionDefinitionAst]$FunctionAst,
                [Parameter(Mandatory)][string]$SplatName
            )
            $allParams = @($FunctionAst.Parameters)
            if ($null -ne $FunctionAst.Body.ParamBlock) {
                $allParams += @($FunctionAst.Body.ParamBlock.Parameters)
            }
            foreach ($p in $allParams) {
                if ($null -ne $p -and $p.Name.VariablePath.UserPath -eq $SplatName) { return $true }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Returns the enclosing FunctionDefinitionAst for an AST node or falls back to RootAst.
        .DESCRIPTION
        Scopes local splat tracking to the nearest enclosing function definition.
        .PARAMETER Node
        AST node to locate scope for.
        .PARAMETER RootAst
        Root script AST fallback.
        #>
        function Get-EnclosingScopeAst {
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
        Checks whether an inherited caller-scope splat variable carries an unsafe Path entry at any call site of FunctionAst.
        .DESCRIPTION
        Resolves statically identifiable call sites of FunctionAst in its enclosing parent scope and inspects the caller's binding of SplatName.
        .PARAMETER SplatName
        Unqualified splat variable name.
        .PARAMETER FunctionAst
        Function lacking a local binding for SplatName.
        .PARAMETER RootAst
        Root script AST.
        #>
        function Test-InheritedCallerSplatUnsafe {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][FunctionDefinitionAst]$FunctionAst,
                [Parameter(Mandatory)][Ast]$RootAst
            )
            if (Test-FunctionDeclaresParameter -FunctionAst $FunctionAst -SplatName $SplatName) { return $false }
            $parentScope = Get-EnclosingScopeAst -Node $FunctionAst -RootAst $RootAst
            $fnName = $FunctionAst.Name
            $callSites = @($parentScope.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -eq $fnName
            }, $true) | Where-Object -FilterScript { -not (Test-NodeInsideDeferredBody -Node $_ -ScopeAst $parentScope) })
            foreach ($site in $callSites) {
                if (Test-SplatHasUnsafePathEntry -SplatName $SplatName -CommandNode $site -ScopeAst $parentScope -RootAst $RootAst) {
                    return $true
                }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Checks whether a splatted hashtable or array variable may carry an unsafe Path entry at CommandNode.
        .DESCRIPTION
        Evaluates chronological local assignments, Path mutations, Remove('Path') calls, loop-carried writes from earlier iterations, and inherited caller-scope bindings when no local binding exists.
        .PARAMETER SplatName
        Unqualified splat variable name.
        .PARAMETER CommandNode
        The invoking CommandAst.
        .PARAMETER ScopeAst
        Enclosing function or root AST.
        .PARAMETER RootAst
        Root script AST.
        #>
        function Test-SplatHasUnsafePathEntry {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][Ast]$CommandNode,
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [Parameter(Mandatory)][Ast]$RootAst
            )
            $actions = @(Get-SplatScopeAction -ScopeAst $ScopeAst -SplatName $SplatName)
            $state = @{ HasUnsafe = $false; SawLocalBinding = $false }
            foreach ($act in $actions) {
                if ($act.Offset -ge $CommandNode.Extent.StartOffset) { break }
                Step-SplatPathActionState -Action $act -SplatName $SplatName -CommandNode $CommandNode -ScopeAst $ScopeAst -State $state
            }
            if ($state.HasUnsafe) { return $true }
            $loop = Get-OutermostEnclosingLoop -Node $CommandNode -ScopeAst $ScopeAst
            if ($null -ne $loop) {
                $loopState = @{ HasUnsafe = $false; SawLocalBinding = $state.SawLocalBinding }
                foreach ($act in $actions) {
                    if ($act.Offset -ge $CommandNode.Extent.StartOffset -and (Test-AstDescendantOf -CandidateNode $act.Node -AncestorNode $loop)) {
                        Step-SplatPathActionState -Action $act -SplatName $SplatName -CommandNode $CommandNode -ScopeAst $ScopeAst -State $loopState
                    }
                }
                if ($loopState.HasUnsafe) { return $true }
            }
            if (-not $state.SawLocalBinding -and $ScopeAst -is [FunctionDefinitionAst]) {
                return (Test-InheritedCallerSplatUnsafe -SplatName $SplatName -FunctionAst $ScopeAst -RootAst $RootAst)
            }
            return $false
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
        Extracts path parameter violations, positional arguments, and splat names from a filesystem CommandAst.
        .DESCRIPTION
        Walks CommandElements using real cmdlet switch metadata so switch abbreviations, value-taking parameters such as -OlderThan, explicit overrides, positional args, and splats are accurately separated.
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
            $splatNames = [System.Collections.Generic.List[string]]::new()
            $positionalArgs = [System.Collections.Generic.List[Ast]]::new()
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
                    $splatNames.Add((Get-UnqualifiedVariableName -UserPath $el.VariablePath.UserPath))
                    continue
                }
                $positionalArgs.Add($el)
            }
            return [PSCustomObject]@{
                DirectViolations = $state.DirectViolations.ToArray()
                HasExplicitPath  = $state.HasExplicitPath
                SplatNames       = $splatNames.ToArray()
                PositionalArgs   = $positionalArgs.ToArray()
            }
        }

        <#
        .SYNOPSIS
        Inspects a single filesystem CommandAst for unsafe -Path, positional path, or splatted Path usage.
        .DESCRIPTION
        Evaluates direct parameter violations, positional path bindings, and splatted hashtables or arrays while honoring explicit parameter override precedence.
        .PARAMETER Command
        The filesystem CommandAst to inspect.
        .PARAMETER CmdletName
        Canonical cmdlet name.
        .PARAMETER ScopeAst
        The enclosing function or root AST for splat resolution.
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
            if ($info.PositionalArgs.Count -gt 0 -and -not (Test-SafeConstantPathArgument -Expression $info.PositionalArgs[0])) {
                $results.Add("${Path}:$($Command.Extent.StartLineNumber) [M2] $($Command.GetCommandName()) binds a dynamic or bracketed positional Path argument; use -LiteralPath.")
            }
            foreach ($splatName in $info.SplatNames) {
                if (Test-SplatHasUnsafePathEntry -SplatName $splatName -CommandNode $Command -ScopeAst $ScopeAst -RootAst $RootAst) {
                    $results.Add("${Path}:$($Command.Extent.StartLineNumber) [M2] $($Command.GetCommandName()) splats @$splatName with a dynamic Path entry; use LiteralPath.")
                }
            }
            return $results.ToArray()
        }

        <#
        .SYNOPSIS
        Finds filesystem cmdlet calls using -Path instead of -LiteralPath for dynamic or bracketed paths.
        .DESCRIPTION
        Resolves canonical cmdlet names (including module-qualified names and active environment aliases) and inspects direct, positional, and splatted path bindings.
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
                $scope = Get-EnclosingScopeAst -Node $cmd -RootAst $ast
                foreach ($v in @(Get-CommandPathViolation -Command $cmd -CmdletName $canonical -ScopeAst $scope -RootAst $ast -Path $Path)) {
                    $violations.Add($v)
                }
            }
            return $violations.ToArray()
        }
    }

    Context -Name 'Codebase Compliance' -Fixture {
        It -Name 'Uses -LiteralPath for dynamic filesystem paths across tracked BridgeWatcher, run.ps1, and scripts files' -Test {
            $tracked = @(Get-StrictTrackedGitPath -RepositoryRoot $script:RepoRoot | Where-Object -FilterScript {
                $_ -match '^(BridgeWatcher/|scripts/|run\.ps1$)' -and $_ -match '\.(ps1|psm1)$'
            })
            $tracked.Count | Should -BeGreaterThan -ExpectedValue 0

            $allViolations = [System.Collections.Generic.List[string]]::new()
            foreach ($relPath in $tracked) {
                $fullPath = Join-Path -Path $script:RepoRoot -ChildPath $relPath
                $source = Get-Content -LiteralPath $fullPath -Raw -Encoding utf8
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

            { ConvertFrom-NulDelimitedUtf8Byte -RawBytes ([byte[]]@(0x61, 0xFF, 0x2E, 0x70, 0x73, 0x31, 0x00)) } | Should -Throw
        }

        It -Name 'Allows native non-alias ls, -OlderThan with constant path, safe array splats, unconditional Remove(Path), local shadow, non-loop post-writes, and -LiteralPath' -Test {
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
$removed = @{ Path = $file }
$removed.Remove('Path')
$removed.LiteralPath = $file
Get-Content @removed
$once = @{ Path = 'safe.txt' }
Get-Content @once
$once.Path = $file
$outer = @{ Path = $file }
function Read-Shadowed {
    $outer = @{ LiteralPath = $file }
    Get-Content @outer
}
Read-Shadowed
$s = @{ Path = $missing }
Get-Content @s -Path 'safe.txt'
'@
            @(Get-LiteralPathViolation -Source $valid -Path 'Fixture.ps1') | Should -BeNullOrEmpty
        }
    }
}
