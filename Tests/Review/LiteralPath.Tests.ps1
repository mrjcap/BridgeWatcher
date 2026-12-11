using namespace System.Management.Automation.Language

Describe -Name 'LiteralPath Filesystem Guardrail (M2)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath
        $script:TargetPathCmdlets = @(
            'Test-Path',
            'Get-Content',
            'Set-Content',
            'Add-Content',
            'Get-ChildItem',
            'Remove-Item',
            'Move-Item',
            'Copy-Item',
            'Resolve-Path',
            'Get-Item'
        )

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
            if ($Expression -isnot [StringConstantExpressionAst]) {
                return $false
            }
            if ($Expression.StringConstantType -notin @([StringConstantType]::SingleQuoted, [StringConstantType]::DoubleQuoted, [StringConstantType]::BareWord)) {
                return $false
            }
            return ($Expression.Value -notmatch '[\[\]]')
        }

        <#
        .SYNOPSIS
        Unwraps a single-expression PipelineAst inside a hashtable value to its inner expression AST.
        .DESCRIPTION
        Extracts the Expression from a single CommandExpressionAst pipeline element when present.
        .PARAMETER ValueAst
        The hashtable value AST node to unwrap.
        #>
        function Get-HashtableValueExpression {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.Ast])]
            param (
                [Parameter(Mandatory)][Ast]$ValueAst
            )
            if ($ValueAst -is [PipelineAst] -and $ValueAst.PipelineElements.Count -eq 1 -and $ValueAst.PipelineElements[0] -is [CommandExpressionAst]) {
                return $ValueAst.PipelineElements[0].Expression
            }
            return $ValueAst
        }

        <#
        .SYNOPSIS
        Checks whether the effective splatted hashtable variable assigns a dynamic or bracketed Path entry before the call.
        .DESCRIPTION
        Resolves the latest assignment to SplatName preceding CommandOffset in ScopeAst, plus subsequent indexed Path key mutations before the call, and flags unsafe Path values.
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
            $allAssignments = @($ScopeAst.FindAll({ param($n) $n -is [AssignmentStatementAst] }, $true) |
                Sort-Object -Property { $_.Extent.StartOffset })
            $latestTable = $null
            $latestAssignOffset = -1
            foreach ($assign in $allAssignments) {
                if ($assign.Extent.StartOffset -ge $CommandOffset) { break }
                if ($assign.Left -is [VariableExpressionAst] -and $assign.Left.VariablePath.UserPath -eq $SplatName) {
                    $latestAssignOffset = $assign.Extent.StartOffset
                    $latestTable = $assign.Right.Find({ param($n) $n -is [HashtableAst] }, $true)
                }
            }
            $hasUnsafe = $false
            if ($null -ne $latestTable) {
                foreach ($pair in $latestTable.KeyValuePairs) {
                    if ($pair.Item1.Extent.Text.Trim("'", '"') -ne 'Path') { continue }
                    $valExpr = Get-HashtableValueExpression -ValueAst $pair.Item2
                    $hasUnsafe = -not (Test-SafeConstantPathArgument -Expression $valExpr)
                }
            }
            foreach ($assign in $allAssignments) {
                if ($assign.Extent.StartOffset -le $latestAssignOffset -or $assign.Extent.StartOffset -ge $CommandOffset) { continue }
                if ($assign.Left -is [IndexExpressionAst] -and $assign.Left.Target -is [VariableExpressionAst] -and
                    $assign.Left.Target.VariablePath.UserPath -eq $SplatName -and
                    $assign.Left.Index.Extent.Text.Trim("'", '"') -eq 'Path') {
                    $valExpr = Get-HashtableValueExpression -ValueAst $assign.Right
                    $hasUnsafe = -not (Test-SafeConstantPathArgument -Expression $valExpr)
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
        Inspects a single filesystem CommandAst for unsafe -Path or splatted Path usage.
        .DESCRIPTION
        Checks direct -Path arguments and splatted hashtable variables against Test-SafeConstantPathArgument.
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
            $results = [System.Collections.Generic.List[string]]::new()
            for ($i = 1; $i -lt $Command.CommandElements.Count; $i++) {
                $el = $Command.CommandElements[$i]
                if ($el -is [CommandParameterAst] -and $el.ParameterName -eq 'Path') {
                    $arg = if ($null -ne $el.Argument) { $el.Argument } elseif (($i + 1) -lt $Command.CommandElements.Count) { $Command.CommandElements[$i + 1] } else { $null }
                    if (-not (Test-SafeConstantPathArgument -Expression $arg)) {
                        $results.Add("${Path}:$($Command.Extent.StartLineNumber) [M2] $($Command.GetCommandName()) uses -Path with a dynamic or bracketed expression; use -LiteralPath.")
                    }
                } elseif ($el -is [VariableExpressionAst] -and $el.Splatted) {
                    if (Test-SplatHasUnsafePathEntry -SplatName $el.VariablePath.UserPath -CommandOffset $Command.Extent.StartOffset -ScopeAst $ScopeAst) {
                        $results.Add("${Path}:$($Command.Extent.StartLineNumber) [M2] $($Command.GetCommandName()) splats @$($el.VariablePath.UserPath) with a dynamic Path entry; use LiteralPath.")
                    }
                }
            }
            return $results.ToArray()
        }

        <#
        .SYNOPSIS
        Finds filesystem cmdlet calls using -Path instead of -LiteralPath for dynamic or bracketed paths.
        .DESCRIPTION
        Inspects direct -Path arguments and splatted hashtable Path keys on filesystem cmdlets that support -LiteralPath.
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
                $n -is [CommandAst] -and $n.GetCommandName() -in $script:TargetPathCmdlets
            }, $true))
            foreach ($cmd in $commands) {
                $scope = Get-EnclosingScopeAst -Node $cmd -RootAst $ast
                foreach ($v in @(Get-CommandPathViolation -Command $cmd -ScopeAst $scope -Path $Path)) {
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
        It -Name 'Flags dynamic -Path, bracketed constant -Path, splatted Path hashtables, and post-init Path key mutations' -Test {
            @(Get-LiteralPathViolation -Source 'Get-Content -Path $file -Raw' -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'
            @(Get-LiteralPathViolation -Source "Remove-Item -Path 'dir/[1]/state.json' -Force" -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'
            $splatted = @'
$readSplat = @{
    Path = $dynamicFile
    Raw  = $true
}
Get-Content @readSplat
'@
            @(Get-LiteralPathViolation -Source $splatted -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'

            $mutatedSplat = @'
$readSplat = @{ Raw = $true }
$readSplat['Path'] = $dynamicFile
Get-Content @readSplat
'@
            @(Get-LiteralPathViolation -Source $mutatedSplat -Path 'Fixture.ps1') | Should -Match -RegularExpression '\[M2\]'
        }

        It -Name 'Allows -LiteralPath, intentional constant globs, fixed drive constants, and reassigned safe splats' -Test {
            $valid = @'
$content = Get-Content -LiteralPath $file -Raw
$files = Get-ChildItem -Path '*.ps1'
$hasTestDrive = Test-Path -Path 'TestDrive:\'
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
