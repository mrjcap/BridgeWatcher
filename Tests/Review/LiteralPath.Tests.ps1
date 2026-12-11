using namespace System.Management.Automation.Language

Describe -Name 'LiteralPath Filesystem Guardrail (M2)' -Fixture {
    BeforeAll -ScriptBlock {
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
        $script:CmdletAliasMap = @{
            'gc'   = 'Get-Content'
            'cat'  = 'Get-Content'
            'type' = 'Get-Content'
            'sc'   = 'Set-Content'
            'ac'   = 'Add-Content'
            'clc'  = 'Clear-Content'
            'gci'  = 'Get-ChildItem'
            'dir'  = 'Get-ChildItem'
            'ls'   = 'Get-ChildItem'
            'ri'   = 'Remove-Item'
            'rm'   = 'Remove-Item'
            'del'  = 'Remove-Item'
            'mi'   = 'Move-Item'
            'mv'   = 'Move-Item'
            'cpi'  = 'Copy-Item'
            'cp'   = 'Copy-Item'
            'rni'  = 'Rename-Item'
            'ren'  = 'Rename-Item'
            'rvpa' = 'Resolve-Path'
            'gi'   = 'Get-Item'
            'gp'   = 'Get-ItemProperty'
            'sp'   = 'Set-ItemProperty'
            'rp'   = 'Remove-ItemProperty'
        }
        $script:SwitchParamNames = @(
            'Raw', 'Force', 'Recurse', 'File', 'Directory', 'Hidden', 'System', 'ReadOnly',
            'PassThru', 'WhatIf', 'Confirm', 'NoNewline', 'Wait', 'IsValid', 'NewerThan',
            'OlderThan', 'Container', 'FollowSymlink', 'Verbose', 'Debug', 'Stream'
        )

        <#
        .SYNOPSIS
        Normalizes module-qualified command names and built-in filesystem aliases to canonical cmdlet names.
        .DESCRIPTION
        Strips a leading module qualifier prefix and maps known Management aliases so all invocations of target filesystem cmdlets are inspected uniformly.
        .PARAMETER CommandName
        Raw command name returned by CommandAst.GetCommandName().
        #>
        function Resolve-CanonicalPathCmdletName {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter()][AllowNull()][string]$CommandName
            )
            if ([string]::IsNullOrWhiteSpace($CommandName)) { return '' }
            $unqualified = $CommandName -replace '^[^\\]+\\', ''
            $lower = $unqualified.ToLowerInvariant()
            if ($script:CmdletAliasMap.ContainsKey($lower)) {
                return $script:CmdletAliasMap[$lower]
            }
            return $unqualified
        }

        <#
        .SYNOPSIS
        Unwraps single-expression pipelines and parentheses around an AST expression.
        .DESCRIPTION
        Returns the inner expression AST so parenthesized constant strings and hashtable values can be inspected consistently.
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
        AST node representing a hashtable key or index expression.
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
        Allows non-expandable StringConstantExpressionAst values that contain no bracket wildcards, permitting intentional globs (* or ?) and fixed drive roots while rejecting variables, expressions, and bracketed paths.
        .PARAMETER Expression
        The AST expression supplied to -Path or a splatted Path entry.
        #>
        function Test-SafeConstantPathArgument {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter()][AllowNull()][Ast]$Expression
            )
            $unwrapped = Get-UnwrappedExpressionAst -Node $Expression
            if ($unwrapped -isnot [StringConstantExpressionAst]) {
                return $false
            }
            if ($unwrapped.StringConstantType -notin @([StringConstantType]::SingleQuoted, [StringConstantType]::DoubleQuoted, [StringConstantType]::BareWord)) {
                return $false
            }
            return ($unwrapped.Value -notmatch '[\[\]]')
        }

        <#
        .SYNOPSIS
        Returns assignments directly inside ScopeAst, excluding nested FunctionDefinitionAst bodies.
        .DESCRIPTION
        Filters out assignments inside unrelated nested functions so inner assignments cannot shadow or satisfy outer splat analysis.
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
                $cursor = $assign.Parent
                $inNestedFn = $false
                while ($null -ne $cursor -and $cursor -ne $ScopeAst) {
                    if ($cursor -is [FunctionDefinitionAst]) {
                        $inNestedFn = $true
                        break
                    }
                    $cursor = $cursor.Parent
                }
                if (-not $inNestedFn) { $local.Add($assign) }
            }
            return $local.ToArray()
        }

        <#
        .SYNOPSIS
        Tests whether an assignment executes unconditionally relative to CommandOffset.
        .DESCRIPTION
        Returns true only when the assignment is not nested inside a conditional branch (if, switch, loop, catch) that excludes CommandOffset.
        .PARAMETER Assignment
        AssignmentStatementAst preceding the call.
        .PARAMETER CommandOffset
        Source start offset of the invoking command.
        .PARAMETER ScopeAst
        The enclosing function or root AST.
        #>
        function Test-AssignmentUnconditionalBeforeCall {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][AssignmentStatementAst]$Assignment,
                [Parameter(Mandatory)][int]$CommandOffset,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $cursor = $Assignment.Parent
            while ($null -ne $cursor -and $cursor -ne $ScopeAst) {
                $isConditional = ($cursor -is [IfStatementAst]) -or
                    ($cursor -is [SwitchStatementAst]) -or
                    ($cursor -is [LoopStatementAst]) -or
                    ($cursor -is [CatchClauseAst])
                if ($isConditional -and -not ($cursor.Extent.StartOffset -le $CommandOffset -and $CommandOffset -le $cursor.Extent.EndOffset)) {
                    return $false
                }
                $cursor = $cursor.Parent
            }
            return $true
        }

        <#
        .SYNOPSIS
        Evaluates whether a splat assignment right-hand expression defines an unsafe Path key.
        .DESCRIPTION
        Inspects all HashtableAst literals (including hashtable merges via +) in RightAst and returns 'Unsafe', 'Safe', or 'None'.
        .PARAMETER RightAst
        Right-hand AST of a splat variable assignment.
        #>
        function Get-HashtableExprPathState {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][Ast]$RightAst
            )
            $tables = @($RightAst.FindAll({ param($n) $n -is [HashtableAst] }, $true) |
                Sort-Object -Property { $_.Extent.StartOffset })
            $state = 'None'
            foreach ($table in $tables) {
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
        Checks whether an assignment mutates the Path key of SplatName via index or member syntax.
        .DESCRIPTION
        Recognizes both $s['Path'], $s[('Path')], and $s.Path assignments and returns a state descriptor with Matched, IsEquals, and IsSafe.
        .PARAMETER Assignment
        AssignmentStatementAst to inspect.
        .PARAMETER SplatName
        Target splat variable name without leading prefix.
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
                $Assignment.Left.Target.VariablePath.UserPath -eq $SplatName) {
                $matchedKey = Get-ConstantStringKey -KeyAst $Assignment.Left.Index
            } elseif ($Assignment.Left -is [MemberExpressionAst] -and
                $Assignment.Left.Expression -is [VariableExpressionAst] -and
                $Assignment.Left.Expression.VariablePath.UserPath -eq $SplatName -and
                $Assignment.Left.Member -is [StringConstantExpressionAst]) {
                $matchedKey = $Assignment.Left.Member.Value
            }
            $isPathKey = ($null -ne $matchedKey) -and ($matchedKey -match '^Pa(?:t(?:h)?)?$')
            return [PSCustomObject]@{
                Matched  = $isPathKey
                IsEquals = ($Assignment.Operator -eq [TokenKind]::Equals)
                IsSafe   = (Test-SafeConstantPathArgument -Expression $Assignment.Right)
            }
        }

        <#
        .SYNOPSIS
        Tests whether an AST expression references a given variable name.
        .DESCRIPTION
        Used to detect self-referential splat merges such as $s = $s + @{ Raw = $true } so prior unsafe entries are preserved.
        .PARAMETER Node
        AST expression to inspect.
        .PARAMETER VariableName
        Variable name without leading prefix.
        #>
        function Test-AstReferencesVariable {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Node,
                [Parameter(Mandatory)][string]$VariableName
            )
            $vars = @($Node.FindAll({ param($n) $n -is [VariableExpressionAst] }, $true))
            foreach ($v in $vars) {
                if ($v.VariablePath.UserPath -eq $VariableName) { return $true }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Checks whether a splatted hashtable variable may carry a dynamic or bracketed Path entry at CommandOffset.
        .DESCRIPTION
        Tracks local-scope assignments, hashtable merges, self-merges, and indexed or member Path mutations before CommandOffset, allowing only unconditional '=' reassignments to clear a prior unsafe classification.
        .PARAMETER SplatName
        Name of the splatted variable without leading prefix.
        .PARAMETER CommandOffset
        Source start offset of the invoking CommandAst.
        .PARAMETER ScopeAst
        Enclosing function or script AST.
        #>
        function Test-SplatHasUnsafePathEntry {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][int]$CommandOffset,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $assigns = @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)
            $hasUnsafe = $false
            foreach ($assign in $assigns) {
                if ($assign.Extent.StartOffset -ge $CommandOffset) { break }
                $unconditional = Test-AssignmentUnconditionalBeforeCall -Assignment $assign -CommandOffset $CommandOffset -ScopeAst $ScopeAst
                if ($assign.Left -is [VariableExpressionAst] -and $assign.Left.VariablePath.UserPath -eq $SplatName) {
                    $rhsState = Get-HashtableExprPathState -RightAst $assign.Right
                    $selfMerged = Test-AstReferencesVariable -Node $assign.Right -VariableName $SplatName
                    if ($rhsState -eq 'Unsafe') {
                        $hasUnsafe = $true
                    } elseif ($assign.Operator -eq [TokenKind]::Equals -and $unconditional -and ($rhsState -eq 'Safe' -or -not $selfMerged)) {
                        $hasUnsafe = $false
                    }
                    continue
                }
                $mut = Get-SplatPathMutationInfo -Assignment $assign -SplatName $SplatName
                if (-not $mut.Matched) { continue }
                if (-not $mut.IsSafe) {
                    $hasUnsafe = $true
                } elseif ($mut.IsEquals -and $unconditional) {
                    $hasUnsafe = $false
                }
            }
            return $hasUnsafe
        }

        <#
        .SYNOPSIS
        Returns the enclosing FunctionDefinitionAst for an AST node or falls back to the root AST.
        .DESCRIPTION
        Limits splat resolution to the enclosing function so unrelated splat names in other functions do not cross-contaminate checks.
        .PARAMETER Node
        The CommandAst node to scope.
        .PARAMETER RootAst
        Root AST used when the node is at script top level.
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
        Extracts path parameter violations, positional arguments, and splat names from a filesystem CommandAst.
        .DESCRIPTION
        Walks CommandElements tracking switch vs value-taking parameters so positional arguments, abbreviated -Pa/-Pat/-Path bindings, explicit overrides, and splats are accurately separated.
        .PARAMETER Command
        The filesystem CommandAst to parse.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-CommandPathBindingInfo {
            [CmdletBinding()]
            [OutputType([PSCustomObject])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command,
                [Parameter(Mandatory)][string]$Path
            )
            $directViolations = [System.Collections.Generic.List[string]]::new()
            $splatNames = [System.Collections.Generic.List[string]]::new()
            $positionalArgs = [System.Collections.Generic.List[Ast]]::new()
            $hasExplicitPath = $false
            $expectValue = $false
            for ($i = 1; $i -lt $Command.CommandElements.Count; $i++) {
                $el = $Command.CommandElements[$i]
                if ($el -is [CommandParameterAst]) {
                    $pName = $el.ParameterName
                    $hasInline = $null -ne $el.Argument
                    if (Test-IsLiteralPathParameterName -ParameterName $pName) {
                        $hasExplicitPath = $true
                        $expectValue = -not $hasInline
                    } elseif ($pName -match '^Pa(?:t(?:h)?)?$') {
                        $hasExplicitPath = $true
                        $arg = if ($hasInline) { $el.Argument } elseif (($i + 1) -lt $Command.CommandElements.Count) { $Command.CommandElements[$i + 1] } else { $null }
                        if (-not (Test-SafeConstantPathArgument -Expression $arg)) {
                            $directViolations.Add("${Path}:$($Command.Extent.StartLineNumber) [M2] $($Command.GetCommandName()) uses -$pName with a dynamic or bracketed expression; use -LiteralPath.")
                        }
                        $expectValue = -not $hasInline
                    } else {
                        $expectValue = (-not $hasInline) -and ($pName -notin $script:SwitchParamNames)
                    }
                    continue
                }
                if ($expectValue) {
                    $expectValue = $false
                    continue
                }
                if ($el -is [VariableExpressionAst] -and $el.Splatted) {
                    $splatNames.Add($el.VariablePath.UserPath)
                    continue
                }
                $positionalArgs.Add($el)
            }
            return [PSCustomObject]@{
                DirectViolations = $directViolations.ToArray()
                HasExplicitPath  = $hasExplicitPath
                SplatNames       = $splatNames.ToArray()
                PositionalArgs   = $positionalArgs.ToArray()
            }
        }

        <#
        .SYNOPSIS
        Inspects a single filesystem CommandAst for unsafe -Path, positional path, or splatted Path usage.
        .DESCRIPTION
        Evaluates direct parameter violations, positional path bindings, and splatted hashtables while honoring explicit parameter override precedence.
        .PARAMETER Command
        The filesystem CommandAst to inspect.
        .PARAMETER ScopeAst
        The enclosing function or root AST for splat resolution.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-CommandPathViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command,
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [Parameter(Mandatory)][string]$Path
            )
            $info = Get-CommandPathBindingInfo -Command $Command -Path $Path
            $results = [System.Collections.Generic.List[string]]::new()
            foreach ($v in $info.DirectViolations) { $results.Add($v) }
            if ($info.HasExplicitPath) { return $results.ToArray() }
            if ($info.PositionalArgs.Count -gt 0 -and -not (Test-SafeConstantPathArgument -Expression $info.PositionalArgs[0])) {
                $results.Add("${Path}:$($Command.Extent.StartLineNumber) [M2] $($Command.GetCommandName()) binds a dynamic or bracketed positional Path argument; use -LiteralPath.")
            }
            foreach ($splatName in $info.SplatNames) {
                if (Test-SplatHasUnsafePathEntry -SplatName $splatName -CommandOffset $Command.Extent.StartOffset -ScopeAst $ScopeAst) {
                    $results.Add("${Path}:$($Command.Extent.StartLineNumber) [M2] $($Command.GetCommandName()) splats @$splatName with a dynamic Path entry; use LiteralPath.")
                }
            }
            return $results.ToArray()
        }

        <#
        .SYNOPSIS
        Finds filesystem cmdlet calls using -Path instead of -LiteralPath for dynamic or bracketed paths.
        .DESCRIPTION
        Resolves canonical cmdlet names (including module-qualified names and aliases) and inspects direct, positional, and splatted path bindings.
        .PARAMETER Source
        PowerShell source text to analyze.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-LiteralPathViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Source,
                [Parameter(Mandatory)][string]$Path
            )
            $parseErrors = $null
            $ast = [Parser]::ParseInput($Source, [ref]$null, [ref]$parseErrors)
            if ($parseErrors -and $parseErrors.Count -gt 0) {
                throw "Parse error in ${Path}: $($parseErrors[0].Message)"
            }
            $violations = [System.Collections.Generic.List[string]]::new()
            $commands = @($ast.FindAll({
                param($n)
                $n -is [CommandAst] -and (Resolve-CanonicalPathCmdletName -CommandName $n.GetCommandName()) -in $script:TargetPathCmdlets
            }, $true))
            foreach ($cmd in $commands) {
                $scope = Get-EnclosingScopeAst -Node $cmd -RootAst $ast
                foreach ($v in @(Get-CommandPathViolation -Command $cmd -ScopeAst $scope -Path $Path)) {
                    $violations.Add($v)
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Lists exact tracked Git paths using NUL-delimited output without quoting special characters.
        .DESCRIPTION
        Invokes git ls-files -z via ProcessStartInfo with UTF-8 decoding and splits on NUL so filenames with tabs or brackets are preserved verbatim.
        .PARAMETER RepositoryRoot
        Absolute repository root path.
        #>
        function Get-ExactTrackedGitPath {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][string]$RepositoryRoot
            )
            $start = [System.Diagnostics.ProcessStartInfo]::new('git')
            $start.WorkingDirectory = $RepositoryRoot
            $start.UseShellExecute = $false
            $start.RedirectStandardOutput = $true
            $start.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
            foreach ($arg in 'ls-files', '-z', '--cached') { $start.ArgumentList.Add($arg) }
            $proc = [System.Diagnostics.Process]::Start($start)
            try {
                $raw = $proc.StandardOutput.ReadToEnd()
                $proc.WaitForExit()
                if ($proc.ExitCode -ne 0) { throw 'git ls-files -z failed.' }
            } finally {
                $proc.Dispose()
            }
            return [string[]]@($raw.Split([char]0, [System.StringSplitOptions]::RemoveEmptyEntries))
        }
    }

    Context -Name 'Codebase Compliance' -Fixture {
        It -Name 'Uses -LiteralPath for dynamic filesystem paths across tracked BridgeWatcher, run.ps1, and scripts files' -Test {
            $tracked = @(Get-ExactTrackedGitPath -RepositoryRoot $script:RepoRoot | Where-Object -FilterScript {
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
        It -Name 'Flags Rename-Item, module-qualified cmdlets, abbreviated -Pa, positional paths, merges, member writes, compound +=, parenthesized keys, nested functions, and conditional clears' -Test {
            @(Get-LiteralPathViolation -Source "Rename-Item -Path `$file -NewName 'renamed.txt'" -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'
            @(Get-LiteralPathViolation -Source 'Microsoft.PowerShell.Management\Get-Content -Path $file -Raw' -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'
            @(Get-LiteralPathViolation -Source 'Get-Content -Pa $file -Raw' -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'
            @(Get-LiteralPathViolation -Source 'Get-Content $file -Raw' -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $nestedShadow = @'
$s = @{ Path = $file }
function Test-Unrelated { $s = @{ Path = 'safe.txt' } }
Get-Content @s
'@
            @(Get-LiteralPathViolation -Source $nestedShadow -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $mergedTable = @'
$s = @{ Raw = $true } + @{ Path = $file }
Get-Content @s
'@
            @(Get-LiteralPathViolation -Source $mergedTable -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $parenKey = @'
$s = @{ ('Path') = $file }
Get-Content @s
'@
            @(Get-LiteralPathViolation -Source $parenKey -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $memberWrite = @'
$s = @{ Raw = $true }
$s.Path = $file
Get-Content @s
'@
            @(Get-LiteralPathViolation -Source $memberWrite -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $compoundAppend = @'
$s = @{ Path = $base }
$s['Path'] += '.txt'
Get-Content @s
'@
            @(Get-LiteralPathViolation -Source $compoundAppend -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $conditionalClear = @'
$s = @{ Path = $file }
if ($false) { $s['Path'] = 'safe.txt' }
Get-Content @s
'@
            @(Get-LiteralPathViolation -Source $conditionalClear -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $selfMerge = @'
$s = @{ Path = $file }
$s = $s + @{ Raw = $true }
Get-Content @s
'@
            @(Get-LiteralPathViolation -Source $selfMerge -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'
        }

        It -Name 'Allows -LiteralPath, -PSPath, Rename-Item -LiteralPath, explicit overrides, constant globs, and unconditional safe reassignments' -Test {
            $valid = @'
$content = Get-Content -LiteralPath $file -Raw
$byPsPath = Get-Content -PSPath $file -Raw
Rename-Item -LiteralPath $file -NewName 'renamed.txt'
$files = Get-ChildItem -Path '*.ps1'
$hasTestDrive = Test-Path -Path 'TestDrive:\'
$s = @{ Path = $missing }
Get-Content @s -Path 'safe.txt'
$splat = @{ Path = $oldDynamic }
$splat = @{
    LiteralPath = $file
    Force       = $true
}
Remove-Item @splat
'@
            @(Get-LiteralPathViolation -Source $valid -Path 'Fixture.ps1') | Should -BeNullOrEmpty
        }
    }
}
