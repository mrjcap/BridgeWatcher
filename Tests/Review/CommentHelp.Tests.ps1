using namespace System.Management.Automation.Language

BeforeAll -ScriptBlock {
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force
}

Describe -Name 'PowerShell style rules' -Fixture {
    It -Name 'rejects <Name>' -ForEach @(
        @{ Name = 'inside-body help'; Code = "function Get-Example {`n<#`n.SYNOPSIS`nExample.`n.DESCRIPTION`nDetails.`n#>`n}"; Rule = 'HelpPlacement' }
        @{ Name = 'a line comment'; Code = "# .SYNOPSIS`nfunction Get-Example {}"; Rule = 'HelpPlacement' }
        @{ Name = 'a blank line between help and function'; Code = "<#`n.SYNOPSIS`nExample.`n.DESCRIPTION`nDetails.`n#>`n`nfunction Get-Example {}"; Rule = 'HelpPlacement' }
        @{ Name = 'omitted headings'; Code = "<#`n.PARAMETER Value`nInput.`n#>`nfunction Get-Example { param(`$Value) `$Value }"; Rule = 'HelpSection' }
        @{ Name = 'an empty synopsis'; Code = "<#`n.SYNOPSIS`n.DESCRIPTION`nDetails.`n#>`nfunction Get-Example {}"; Rule = 'HelpSection' }
        @{ Name = 'a whitespace-only description'; Code = "<#`n.SYNOPSIS`nExample.`n.DESCRIPTION`n  `t`n.EXAMPLE`nGet-Example`n#>`nfunction Get-Example {}"; Rule = 'HelpSection' }
        @{ Name = 'an empty parameter description'; Code = "<#`n.SYNOPSIS`nExample.`n.DESCRIPTION`nDetails.`n.PARAMETER Value`n.EXAMPLE`nGet-Example -Value sample`n#>`nfunction Get-Example(`$Value) { `$Value }"; Rule = 'HelpParameter' }
        @{ Name = 'an undocumented signature parameter'; Code = "<#`n.SYNOPSIS`nExample.`n.DESCRIPTION`nDetails.`n#>`nfunction Get-Example(`$Value) { `$Value }"; Rule = 'HelpParameter' }
        @{ Name = 'duplicate entries'; Code = "<#`n.SYNOPSIS`nExample.`n.DESCRIPTION`nDetails.`n.PARAMETER Value`nInput.`n.PARAMETER Value`nAgain.`n#>`nfunction Get-Example { param(`$Value) `$Value }"; Rule = 'HelpParameter' }
        @{ Name = 'no block for a nested helper'; Code = "<#`n.SYNOPSIS`nExample.`n.DESCRIPTION`nDetails.`n#>`nfunction Get-Outer {`nfunction Get-Inner {}`n}"; Rule = 'HelpPlacement' }
        @{ Name = 'one positional argument'; Code = 'Get-Item .'; Rule = 'PositionalArgument' }
        @{ Name = 'two positional arguments'; Code = 'Join-Path . child'; Rule = 'PositionalArgument' }
        @{ Name = 'a positional argument after a switch'; Code = 'Get-Item -Force .'; Rule = 'PositionalArgument' }
        @{ Name = 'a positional argument alongside a splat'; Code = 'Get-Item @options .'; Rule = 'PositionalArgument' }
        @{ Name = 'a positional argument to a local function'; Code = 'function Get-Example { param([switch]$Force, $Path) }; Get-Example -Force .'; Rule = 'PositionalArgument' }
        @{ Name = 'a positional argument to a cmdlet alias'; Code = 'gi .'; Rule = 'PositionalArgument' }
        @{ Name = 'ambiguous definitions in one scope'; Code = 'function Get-Example([switch]$Force) {}; function Get-Example([string]$Force) {}; Get-Example -Force sample'; Rule = 'CommandAmbiguity' }
    ) -Test {
        $issues = @(Get-PowerShellStyleFinding -Source $Code -Path 'scripts/Fixture.ps1')
        $issues.Rule | Should -Contain -ExpectedValue $Rule
        ($issues | Where-Object -FilterScript { $_.Rule -eq $Rule }).Line | Should -Not -BeNullOrEmpty
    }

    It -Name 'accepts <Name>' -ForEach @(
        @{ Name = 'adjacent blocks including a nested helper'; Code = "<#`n.SYNOPSIS`nOuter.`n.DESCRIPTION`nDetails.`n#>`nfunction Get-Outer {`n<#`n.SYNOPSIS`nInner.`n.DESCRIPTION`nDetails.`n.PARAMETER Value`nInput.`n#>`nfunction Get-Inner(`$Value) { `$Value }`nGet-Inner -Value 'value'`n}" }
        @{ Name = 'named parameters and a splat'; Code = 'Get-Item -LiteralPath:. -Force; Get-Item @options -Force; Get-Item -Path (Join-Path -Path . -ChildPath child)' }
        @{ Name = 'native command arguments'; Code = 'git status --short' }
    ) -Test {
        @(Get-PowerShellStyleFinding -Source $Code -Path 'Fixture.ps1') | Should -BeNullOrEmpty
    }

    It -Name 'uses the nearest function scope to classify arguments' -Test {
        $source = @'
function Get-Example([switch]$Force, $Name) { $Name }
Get-Example -Force sample
function Invoke-Wrapper {
    function Get-Example([string]$Force) { $Force }
    Get-Example -Force sample
}
'@
        $issues = @(Get-PowerShellStyleFinding -Source $source -Path 'Fixture.ps1' |
            Where-Object -FilterScript { $_.Rule -in 'PositionalArgument', 'CommandAmbiguity' })
        $issues.Count | Should -Be -ExpectedValue 1
        $issues[0].Rule | Should -Be -ExpectedValue 'PositionalArgument'
        $issues[0].Line | Should -Be -ExpectedValue 2
    }

    It -Name 'staged analyzer reports <Rule> in scripts independently of general lint' -ForEach @(
        @{ Code = 'function Get-LintFixture {}'; Rule = 'HelpPlacement' }
        @{ Code = "Get-StagedFixture -Enabled 'bare'"; Rule = 'PositionalArgument' }
        @{ Code = "Get-StagedFixture -Enabled -Value 'named'"; Rule = '' }
    ) -Test {
        $repoRoot = Join-Path -Path $PSScriptRoot -ChildPath '../..'
        $analyzer = Join-Path -Path $repoRoot -ChildPath '.githooks/Invoke-StagedScriptAnalyzer.ps1'
        $snapshot = Join-Path -Path $TestDrive -ChildPath 'snapshot'
        $null = New-Item -Path "$snapshot/staged/scripts", "$snapshot/staged/Tests/Review" -ItemType Directory -Force
        Copy-Item -LiteralPath "$PSScriptRoot/PowerShellStyle.psm1" -Destination "$snapshot/staged/Tests/Review"
        Copy-Item -LiteralPath "$repoRoot/PSScriptAnalyzerSettings.psd1" -Destination "$snapshot/staged"
        $helper = @'
<#
.SYNOPSIS
Echoes a value.
.DESCRIPTION
Returns the provided value when enabled.
.PARAMETER Enabled
Enables output.
.PARAMETER Value
Text to return.
#>
function Get-StagedFixture {
    param([switch]$Enabled, [string]$Value)
    if ($Enabled) { $Value }
}
'@
        Set-Content -LiteralPath "$snapshot/staged/scripts/Definition.ps1" -Value $helper
        Set-Content -LiteralPath "$snapshot/staged/scripts/Fixture.ps1" -Value $Code
        [IO.File]::WriteAllText("$snapshot/paths", "scripts/Fixture.ps1`0")

        Push-Location -LiteralPath $snapshot
        try {
            if ($Rule) {
                { & $analyzer } | Should -Throw -ExpectedMessage "*$Rule*"
            } else {
                (& $analyzer) | Should -Match -RegularExpression 'PRE-COMMIT PASSED: checked 1 staged PowerShell file'
            }
        } finally {
            Pop-Location
        }
    }

    It -Name 'finds no style violations in tracked PowerShell files' -Test {
        $repoRoot = Join-Path -Path $PSScriptRoot -ChildPath '../..'
        $paths = @(Get-TrackedPowerShellPath -RepositoryRoot $repoRoot)
        $findings = @(Get-PowerShellStyleFinding -RepositoryRoot $repoRoot -Paths $paths)
        if ($findings.Count -gt 0) {
            $messages = $findings | ForEach-Object -Process { "$($_.Path):$($_.Line) [$($_.Rule)] $($_.Message)" }
            throw ($messages -join [Environment]::NewLine)
        }
    }
}

Describe -Name 'Public Cmdlet Help and Example Integrity (M5)' -Fixture {
    BeforeAll -ScriptBlock {
        $script:M5RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath
        $module = Import-Module -Name (Join-Path -Path $script:M5RepoRoot -ChildPath 'BridgeWatcher/BridgeWatcher.psd1') -Scope Local -PassThru
        $script:ExampleCommands = $module.ExportedFunctions

        <#
        .SYNOPSIS
        Splits a comment-based help block into structured .EXAMPLE code and remarks entries.
        .DESCRIPTION
        Keeps internal blank lines before PowerShell commands and assignments, separating the trailing prose from the code.
        .PARAMETER BlockText
        Full comment block text including opening and closing delimiters.
        #>
        function Get-HelpExampleBlock {
            [CmdletBinding()]
            [OutputType([PSCustomObject[]])]
            param (
                [Parameter(Mandatory)][string]$BlockText
            )
            $body = $BlockText.Substring(2, $BlockText.Length - 4)
            $sections = @($body -split '(?m)^[\t ]*\.(?=\w+(?:[\t \r\n]|$))' | Select-Object -Skip 1)
            $results = [System.Collections.Generic.List[PSCustomObject]]::new()
            foreach ($sec in $sections) {
                $header, $rest = $sec -split '\r?\n', 2
                if ($header.Trim() -ne 'EXAMPLE') { continue }
                $trimmed = if ($null -ne $rest) { $rest.Trim() } else { '' }
                $splitParts = $trimmed -split '\r?\n[\t ]*\r?\n(?!\s*(?:[$#@&.{}]|PS[^\r\n>]*>|\w+-Bridge\w+))', 2
                $code = ($splitParts[0] -replace '(?m)^[\t ]*PS[^\r\n>]*>[\t ]*', '').Trim()
                $remarks = if ($splitParts.Count -gt 1) { $splitParts[1].Trim() } else { '' }
                $results.Add([PSCustomObject]@{
                    Raw     = $trimmed
                    Code    = $code
                    Remarks = $remarks
                })
            }
            return $results.ToArray()
        }

        <#
        .SYNOPSIS
        Lists mandatory parameters for the exported command's selected parameter set.
        .DESCRIPTION
        Prefers the default set when more than one matches. In particular, supplying
        Action selects CustomAction without requiring the default action's credentials.
        .PARAMETER FunctionName
        Exported command invoked by the example.
        .PARAMETER Arguments
        Named arguments after binding explicit arguments and literal splats.
        #>
        function Get-MandatoryParameterName {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][string]$FunctionName,
                [Parameter(Mandatory)][hashtable]$Arguments
            )
            $sets = $script:ExampleCommands[$FunctionName].ParameterSets
            $selected = $sets[0]
            foreach ($set in $sets) {
                $names = $set.Parameters.Name
                if (@($Arguments.Keys | Where-Object -FilterScript { $_ -notin $names }).Count) { continue }
                $selected = $set
                if ($set.IsDefault) { break }
            }
            $selected.Parameters | Where-Object -Property IsMandatory | Select-Object -ExpandProperty Name
        }

        <#
        .SYNOPSIS
        Checks whether an update command can serve as a custom action.
        .DESCRIPTION
        Excludes the body of a literal if ($false) without excluding its else block.
        .PARAMETER Command
        Command in the action script block.
        #>
        function Test-ExampleUpdateCall {
            [CmdletBinding()]
            [OutputType([bool])]
            param ([Parameter(Mandatory)][CommandAst]$Command)
            if ($Command.GetCommandName() -ne 'Update-BridgeStatus') { return $false }
            for ($block = $Command.Parent; $null -ne $block; $block = $block.Parent) {
                if ($block.Parent -isnot [IfStatementAst]) { continue }
                foreach ($clause in $block.Parent.Clauses) {
                    if ($clause.Item2 -eq $block -and $clause.Item1.Extent.Text.Trim() -eq '$false') { return $false }
                }
            }
            return $true
        }

        <#
        .SYNOPSIS
        Returns the nearest enclosing FunctionDefinitionAst or ScriptBlockExpressionAst for a node, or RootAst when at top level.
        .DESCRIPTION
        Isolates variable initialization records inside nested functions and unexecuted scriptblocks from outer example scopes.
        .PARAMETER Node
        AST node to inspect.
        .PARAMETER RootAst
        Root AST of the parsed example code.
        #>
        function Get-ExampleEnclosingFunctionScope {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.Ast])]
            param (
                [Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Node,
                [Parameter(Mandatory)][System.Management.Automation.Language.Ast]$RootAst
            )
            $cursor = $Node.Parent
            while ($null -ne $cursor -and $cursor -ne $RootAst) {
                if ($cursor -is [System.Management.Automation.Language.FunctionDefinitionAst] -or
                    $cursor -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) {
                    return $cursor
                }
                $cursor = $cursor.Parent
            }
            return $RootAst
        }

        <#
        .SYNOPSIS
        Captures the arguments supplied by a literal example splat.
        .DESCRIPTION
        A hashtable reads its variables when built, not when passed to the cmdlet.
        Keep the visible names at that point. A replacement discards the old keys.
        .PARAMETER Statement
        Completed variable assignment in the example.
        .PARAMETER Bindings
        Variables initialized before the assignment.
        #>
        function Get-ExampleSplatArgument {
            [CmdletBinding()]
            [OutputType([hashtable])]
            param (
                [Parameter(Mandatory)][AssignmentStatementAst]$Statement,
                [Parameter(Mandatory)][hashtable]$Bindings
            )
            $entries = @{}
            if ($Statement.Right -isnot [CommandExpressionAst]) { return $entries }
            $table = $Statement.Right.Expression
            if ($table -is [ConvertExpressionAst] -and $table.Type.TypeName.Name -eq 'ordered') { $table = $table.Child }
            if ($table -isnot [HashtableAst]) { return $entries }
            $defined = @($Bindings.Keys)
            foreach ($pair in $table.KeyValuePairs) {
                if ($pair.Item1 -isnot [StringConstantExpressionAst] -or $pair.Item2 -isnot [PipelineAst]) { continue }
                $entries[$pair.Item1.Value] = @{ Argument = $pair.Item2.GetPureExpression(); Defined = $defined }
            }
            return $entries
        }

        <#
        .SYNOPSIS
        Resolves a direct dot-sourced initializer in a help example.
        .DESCRIPTION
        Returns the inline block or the body of the function visible at this statement.
        .PARAMETER Statement
        Statement to inspect for a dot call.
        .PARAMETER FunctionByName
        Function definitions executed so far.
        #>
        function Resolve-DotSourcedTargetBody {
            [CmdletBinding()]
            [OutputType([System.Management.Automation.Language.ScriptBlockAst])]
            param (
                [Parameter(Mandatory)][StatementAst]$Statement,
                [Parameter(Mandatory)][hashtable]$FunctionByName
            )
            if ($Statement -isnot [PipelineAst]) { return $null }
            $cmd = $Statement.PipelineElements[0]
            if ($cmd -isnot [CommandAst] -or $cmd.InvocationOperator -ne [TokenKind]::Dot) { return $null }
            $first = $cmd.CommandElements[0]
            if ($first -is [ScriptBlockExpressionAst]) { return $first.ScriptBlock }
            $name = $cmd.GetCommandName()
            if ($name -and $FunctionByName.ContainsKey($name)) { return $FunctionByName[$name].Body }
            return $null
        }

        <#
        .SYNOPSIS
        Records straight-line initialization in a help example.
        .DESCRIPTION
        Visits definitions and dot calls in order. A dot call shares the caller's bindings,
        but a return ends only that body. Do not follow a recursive call already on the stack.
        .PARAMETER Body
        Example or invoked script body.
        .PARAMETER Functions
        Function definitions visible so far.
        .PARAMETER Bindings
        Maps each initialized name to its literal splat entries, if any.
        .PARAMETER Before
        Only statements completed before this command offset are visible.
        .PARAMETER Active
        Bodies currently being visited.
        #>
        function Add-ExampleInitialization {
            [CmdletBinding()]
            [OutputType([void])]
            param (
                [Parameter(Mandatory)][ScriptBlockAst]$Body,
                [Parameter(Mandatory)][hashtable]$Functions,
                [Parameter(Mandatory)][hashtable]$Bindings,
                [Parameter(Mandatory)][int]$Before,
                [ScriptBlockAst[]]$Active = @()
            )
            if ($Body -in $Active -or $null -eq $Body.EndBlock) { return }
            foreach ($stmt in $Body.EndBlock.Statements) {
                if ($stmt.Extent.EndOffset -gt $Before) { break }
                if ($stmt.GetType() -in @([ReturnStatementAst], [ThrowStatementAst], [ExitStatementAst])) { break }
                if ($stmt -is [FunctionDefinitionAst]) {
                    $Functions[$stmt.Name] = $stmt
                    continue
                }
                if ($stmt -is [AssignmentStatementAst] -and $stmt.Left -is [VariableExpressionAst]) {
                    $Bindings[$stmt.Left.VariablePath.UserPath] = Get-ExampleSplatArgument -Statement $stmt -Bindings $Bindings
                    continue
                }
                $nested = Resolve-DotSourcedTargetBody -Statement $stmt -FunctionByName $Functions
                if ($null -ne $nested) {
                    Add-ExampleInitialization -Body $nested -Functions $Functions -Bindings $Bindings -Before $Before -Active ($Active + $Body)
                }
            }
        }

        <#
        .SYNOPSIS
        Merges literal splats into an example's bound arguments.
        .DESCRIPTION
        Resolves names, aliases and abbreviations against the exported command.
        Reports invalid keys and any duplicate parameters not overridden explicitly.
        .PARAMETER Command
        Exported function invoked by the example.
        .PARAMETER Splats
        Literal argument tables visible at the call.
        .PARAMETER Arguments
        Explicit arguments to extend in place with the resolved splat values.
        #>
        function Merge-ExampleSplatArgument {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][System.Management.Automation.CommandInfo]$Command,
                [Parameter(Mandatory)][AllowEmptyCollection()][hashtable[]]$Splats,
                [Parameter(Mandatory)][hashtable]$Arguments
            )
            $explicitNames = @($Arguments.Keys)
            foreach ($table in $Splats) {
                foreach ($entry in $table.GetEnumerator()) {
                    try { $name = $Command.ResolveParameter($entry.Key).Name }
                    catch [System.Management.Automation.ParameterBindingException] {
                        "$($_.Exception.GetBaseException().ErrorId) for splat key '$($entry.Key)'."
                        continue
                    }
                    catch [System.ArgumentException] {
                        "InvalidParameterName for splat key '$($entry.Key)'."
                        continue
                    }
                    if ($name -in $explicitNames) { continue }
                    if ($Arguments.ContainsKey($name)) {
                        "ParameterAlreadyBound for splatted -$name."
                        continue
                    }
                    $Arguments[$name] = $entry.Value
                }
            }
        }

        <#
        .SYNOPSIS
        Resolves explicit and splatted arguments of a help example command.
        .DESCRIPTION
        Walks visible scopes up to the call, excluding incomplete and deferred assignments.
        Resolves literal splats separately because the static binder can mistake
        them for positional arguments. Returns binding errors alongside the
        merged arguments. Explicit values override splats.
        .PARAMETER RootAst
        Root AST of the parsed example code.
        .PARAMETER Call
        Command in the example being checked.
        #>
        function Get-ExampleCallArgument {
            [CmdletBinding()]
            [OutputType([PSCustomObject])]
            param (
                [Parameter(Mandatory)][System.Management.Automation.Language.Ast]$RootAst,
                [Parameter(Mandatory)][CommandAst]$Call
            )
            $bindings = @{}
            $bodies = @()
            $scope = Get-ExampleEnclosingFunctionScope -Node $Call -RootAst $RootAst
            while ($scope -ne $RootAst) {
                $body = if ($scope -is [FunctionDefinitionAst]) { $scope.Body } else { $scope.ScriptBlock }
                $bodies = @($body) + $bodies
                $scope = Get-ExampleEnclosingFunctionScope -Node $scope -RootAst $RootAst
            }
            $functions = @{}
            foreach ($body in (@($RootAst) + $bodies)) {
                Add-ExampleInitialization -Body $body -Functions $functions -Bindings $bindings -Before $Call.Extent.StartOffset
            }
            $splats = [System.Collections.Generic.List[hashtable]]::new()
            $explicit = [System.Collections.Generic.List[CommandElementAst]]::new()
            foreach ($el in $Call.CommandElements) {
                if ($el -isnot [VariableExpressionAst] -or -not $el.Splatted) {
                    $explicit.Add($el.Copy())
                    continue
                }
                $entries = $bindings[$el.VariablePath.UserPath]
                if ($null -ne $entries) { $splats.Add($entries) }
            }
            $command = [CommandAst]::new($Call.Extent, $explicit, $Call.InvocationOperator, $null)
            $pipeline = [PipelineAst]::new($Call.Extent, $command)
            $bound = [StaticParameterBinder]::BindCommand($pipeline.PipelineElements[0], $true)
            $result = @{}
            foreach ($entry in $bound.BoundParameters.GetEnumerator()) {
                $result[$entry.Key] = @{ Argument = $entry.Value.Value; Defined = $bindings.Keys }
            }
            $metadata = $script:ExampleCommands[$Call.GetCommandName()]
            $splatErrors = @(Merge-ExampleSplatArgument -Command $metadata -Splats $splats -Arguments $result)
            return [pscustomobject]@{ Arguments = $result; BindingExceptions = $bound.BindingExceptions; SplatErrors = $splatErrors }
        }

        <#
        .SYNOPSIS
        Checks a help example command for binding errors, undefined mandatory variables and undisclosed custom actions.
        .DESCRIPTION
        Verifies that every variable passed to a mandatory parameter has a completed same-or-ancestor-scope assignment preceding the call, and enforces logging-only disclosure for Get-BridgeStatusMonitor -Action blocks.
        .PARAMETER Call
        The CommandAst invoking FunctionName.
        .PARAMETER RootAst
        Root AST of the parsed example code.
        .PARAMETER FunctionName
        Name of the exported function called in the example.
        .PARAMETER Example
        Structured example object with Raw, Code, and Remarks properties.
        #>
        function Get-ExampleCallViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][System.Management.Automation.Language.CommandAst]$Call,
                [Parameter(Mandatory)][System.Management.Automation.Language.Ast]$RootAst,
                [Parameter(Mandatory)][string]$FunctionName,
                [Parameter(Mandatory)][PSCustomObject]$Example
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $binding = Get-ExampleCallArgument -RootAst $RootAst -Call $Call
            foreach ($failure in $binding.BindingExceptions.GetEnumerator()) {
                $exception = $failure.Value.BindingException
                $violations.Add("${FunctionName} [M5b] .EXAMPLE $($exception.ErrorId) for $($failure.Key): $($exception.Message)")
            }
            foreach ($failure in $binding.SplatErrors) {
                $violations.Add("${FunctionName} [M5b] .EXAMPLE $failure")
            }
            $params = $binding.Arguments
            foreach ($name in (Get-MandatoryParameterName -FunctionName $FunctionName -Arguments $params)) {
                if (-not $params.ContainsKey($name)) {
                    $violations.Add("${FunctionName} [M5b] .EXAMPLE is missing mandatory -$name.")
                    continue
                }
                $arg = $params[$name].Argument
                if ($arg -isnot [VariableExpressionAst] -or $arg.Splatted) { continue }
                if ($arg.VariablePath.UserPath -notin $params[$name].Defined) {
                    $violations.Add("${FunctionName} [M5b] .EXAMPLE passes undefined variable `$$($arg.VariablePath.UserPath) to mandatory -$name.")
                }
            }
            $action = $params['Action'].Argument
            $callsUpdate = $action -is [ScriptBlockExpressionAst] -and $null -ne $action.ScriptBlock.Find({
                param($n)
                $n -is [CommandAst] -and (Test-ExampleUpdateCall -Command $n)
            }, $false)
            $isUndisclosedAction = ($FunctionName -eq 'Get-BridgeStatusMonitor') -and
                $params.ContainsKey('Action') -and -not $callsUpdate -and
                ($Example.Remarks -notmatch '(?i)(illustrative|logging-only|does not call Update-BridgeStatus|no-op)')
            if ($isUndisclosedAction) {
                $violations.Add("${FunctionName} [M5c] Custom -Action .EXAMPLE omits Update-BridgeStatus without disclosing it is logging-only/illustrative.")
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks one .EXAMPLE entry for PlatyPS placeholders, undefined mandatory parameter variables, and undisclosed custom -Action blocks.
        .DESCRIPTION
        Parses example PowerShell code and verifies zero {{...}} placeholders, completed prior same-or-ancestor-scope assignment of variables passed to mandatory parameters, and illustrative disclosure for logging-only Get-BridgeStatusMonitor -Action blocks.
        .PARAMETER FunctionName
        Name of the exported function documented by the example.
        .PARAMETER Example
        Structured example object with Raw, Code, and Remarks properties.
        #>
        function Get-SingleExampleViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][string]$FunctionName,
                [Parameter(Mandatory)][PSCustomObject]$Example
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            if ($Example.Raw -match '\{\{.*?\}\}') {
                $violations.Add("${FunctionName} [M5a] .EXAMPLE contains an unfilled PlatyPS placeholder.")
            } elseif ([string]::IsNullOrWhiteSpace($Example.Code)) {
                $violations.Add("${FunctionName} [M5a] .EXAMPLE has empty code.")
                return $violations.ToArray()
            }
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($Example.Code, [ref]$null, [ref]$parseErrors)
            if ($parseErrors -and $parseErrors.Count -gt 0) {
                $violations.Add("${FunctionName} [M5b] .EXAMPLE code has a syntax error: $($parseErrors[0].Message)")
                return $violations.ToArray()
            }
            $calls = @($ast.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -in $script:ExampleCommands.Keys
            }, $true))
            foreach ($call in $calls) {
                if ($call.GetCommandName() -ne $FunctionName -and (Get-ExampleEnclosingFunctionScope -Node $call -RootAst $ast) -ne $ast) { continue }
                foreach ($v in @(Get-ExampleCallViolation -Call $call -RootAst $ast -FunctionName $call.GetCommandName() -Example $Example)) {
                    $violations.Add($v)
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks Markdown cmdlet documentation files for unfilled PlatyPS placeholders inside ## EXAMPLES.
        .DESCRIPTION
        Extracts the ## EXAMPLES section from a generated cmdlet Markdown file and reports any {{...}} placeholders.
        .PARAMETER MarkdownContent
        Raw Markdown content of one cmdlet doc file.
        .PARAMETER FileName
        Display filename for violation messages.
        #>
        function Get-CmdletDocExampleViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$MarkdownContent,
                [Parameter(Mandatory)][string]$FileName
            )
            $match = [regex]::Match($MarkdownContent, '(?ms)^## EXAMPLES\s*\r?\n(.*?)(?=^## |\z)')
            if (-not $match.Success) {
                return [string[]]@("${FileName} [M5a] Missing ## EXAMPLES section.")
            }
            if ($MarkdownContent -match '\{\{.*?\}\}') {
                return [string[]]@("${FileName} [M5a] Cmdlet documentation contains unfilled PlatyPS placeholder.")
            }
            return [string[]]@()
        }
    }

    Context -Name 'Codebase Compliance' -Fixture {
        It -Name 'Validates exported cmdlet .EXAMPLE blocks and docs/cmdlets/*.md examples have no placeholders or undefined mandatory variables' -Test {
            $manifest = Import-PowerShellDataFile -LiteralPath (Join-Path -Path $script:M5RepoRoot -ChildPath 'BridgeWatcher/BridgeWatcher.psd1')
            $exported = @($manifest.FunctionsToExport)
            $exported.Count | Should -BeGreaterThan -ExpectedValue 0

            $sourceFiles = @(Get-ChildItem -LiteralPath (Join-Path -Path $script:M5RepoRoot -ChildPath 'BridgeWatcher') -Recurse -File -Filter '*.ps1')
            $foundExported = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $violations = [System.Collections.Generic.List[string]]::new()

            foreach ($file in $sourceFiles) {
                $tokens = $null
                $errors = $null
                $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
                $prevByOffset = @{}
                $prevTok = $null
                foreach ($tok in $tokens) {
                    if ($tok.Kind -eq [System.Management.Automation.Language.TokenKind]::NewLine) { continue }
                    if ($tok.Kind -eq [System.Management.Automation.Language.TokenKind]::Function) {
                        $prevByOffset[$tok.Extent.StartOffset] = $prevTok
                    }
                    $prevTok = $tok
                }
                foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
                    if ($fn.Name -notin $exported) { continue }
                    $null = $foundExported.Add($fn.Name)
                    $block = $prevByOffset[$fn.Extent.StartOffset]
                    $examples = if ($null -ne $block) { @(Get-HelpExampleBlock -BlockText $block.Text) } else { @() }
                    if ($examples.Count -eq 0) {
                        $violations.Add("$($fn.Name) [M5a] Exported cmdlet is missing an .EXAMPLE block.")
                        continue
                    }
                    foreach ($ex in $examples) {
                        foreach ($v in @(Get-SingleExampleViolation -FunctionName $fn.Name -Example $ex)) {
                            $violations.Add($v)
                        }
                    }
                }
            }
            $foundExported.Count | Should -Be -ExpectedValue $exported.Count

            $docFiles = @(Get-ChildItem -LiteralPath (Join-Path -Path $script:M5RepoRoot -ChildPath 'docs/cmdlets') -File -Filter '*.md')
            $docFiles.Count | Should -BeGreaterThan -ExpectedValue 0
            foreach ($doc in $docFiles) {
                $content = Get-Content -LiteralPath $doc.FullName -Raw -Encoding utf8
                foreach ($v in @(Get-CmdletDocExampleViolation -MarkdownContent $content -FileName $doc.Name)) {
                    $violations.Add($v)
                }
            }
            if ($violations.Count -gt 0) {
                throw ($violations -join [Environment]::NewLine)
            }
        }
    }

    Context -Name 'Rule Checker Adversarial Verification' -Fixture {
        It -Name 'Keeps an invocation after a blank line and separates its remarks' -Test {
            $setup = '$cfg = New-BridgeConfiguration'
            $call = 'Get-BridgePreviousStatus -InputFile snap -Configuration $missing'
            $example = Get-HelpExampleBlock -BlockText "<#`n.EXAMPLE`n$setup`n`n$call`n `t`nReads a snapshot.`n#>"
            $issues = @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $example)
            $issues | Should -Match -RegularExpression '\[M5b\].*undefined variable \$missing to mandatory -Configuration'
            $example.Code | Should -BeExactly -ExpectedValue "$setup`n`n$call"
            $example.Remarks | Should -BeExactly -ExpectedValue 'Reads a snapshot.'
        }

        It -Name 'Checks exported example arguments: <Case>' -ForEach @(
            @{ Case = 'single configuration'; Call = '-InputFile snap -Configuration $cfg'; ErrorText = '' }
            @{ Case = 'duplicate'; Call = '-InputFile snap -Configuration $cfg -Configuration $missing'; ErrorText = 'ParameterAlreadyBound.*Configuration' }
            @{ Case = 'duplicate abbreviation'; Call = '-InputFile snap -Configuration $cfg -Conf $missing'; ErrorText = 'ParameterAlreadyBound.*Conf' }
            @{ Case = 'unknown name'; Call = '-InputFile snap -Configuration $cfg -JsonLimit 4'; ErrorText = 'NamedParameterNotFound.*JsonLimit' }
            @{ Case = 'missing value'; Call = '-InputFile snap -Configuration $cfg -JsonDepth'; ErrorText = 'MissingArgument' }
            @{ Case = 'extra positional'; Call = '-InputFile snap -JsonDepth 10 -Configuration $cfg extra'; ErrorText = 'PositionalParameterNotFound.*extra' }
            @{ Case = 'positional'; Call = '$missing -Configuration $cfg'; ErrorText = 'undefined variable \$missing to mandatory -InputFile' }
            @{ Case = 'positional literal'; Call = '"snap" -Configuration $cfg'; ErrorText = '' }
            @{ Case = 'abbreviated'; Call = '-InputFile snap -Conf $missing'; ErrorText = 'undefined variable \$missing to mandatory -Configuration' }
            @{ Case = 'omitted'; Call = '-InputFile snap'; ErrorText = 'missing mandatory -Configuration' }
            @{ Case = 'ordered'; Call = '@lookup'; ErrorText = 'undefined variable \$missing to mandatory -Configuration' }
            @{ Case = 'explicit override'; Call = '@lookup -Conf $cfg'; ErrorText = '' }
        ) -Test {
            $code = '$cfg = New-BridgeConfiguration; $lookup = [ordered]@{ InputFile = "snap"; Configuration = $missing }; Get-BridgePreviousStatus ' + $Call
            $example = [pscustomobject]@{ Raw = $code; Code = $code; Remarks = '' }
            $issues = @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $example)
            if ($ErrorText) { $issues | Should -Match -RegularExpression "\[M5b\].*$ErrorText" }
            else { $issues | Should -BeNullOrEmpty }
        }

        It -Name 'Resolves literal update splat keys against exported parameters: <Case>' -ForEach @(
            @{ Case = 'known'; Keys = 'Configuration = $cfg'; Suffix = ''; Issue = '' }
            @{ Case = 'unknown'; Keys = 'Configuration = $cfg; JsonLimit = 4'; Suffix = ''; Issue = 'NamedParameterNotFound.*JsonLimit' }
            @{ Case = 'member name'; Keys = 'Configuration = $cfg; Keys = 4'; Suffix = ''; Issue = 'NamedParameterNotFound.*Keys' }
            @{ Case = 'empty key'; Keys = 'Configuration = $cfg; "" = 4'; Suffix = ''; Issue = 'InvalidParameterName' }
            @{ Case = 'override leaves unknown'; Keys = '"JsonLimit" = 4'; Suffix = '-Configuration $cfg'; Issue = 'NamedParameterNotFound.*JsonLimit' }
            @{ Case = 'ambiguous'; Keys = 'Configuration = $cfg; Po = 1'; Suffix = ''; Issue = 'AmbiguousParameter.*Po' }
            @{ Case = 'abbreviation and alias'; Keys = 'Config = $cfg; vb = $true; WhatIf = $true'; Suffix = ''; Issue = '' }
            @{ Case = 'undefined abbreviated'; Keys = 'Config = $missing'; Suffix = ''; Issue = 'undefined variable \$missing to mandatory -Configuration' }
            @{ Case = 'duplicate key aliases'; Keys = 'Config = $cfg; Configuration = $cfg'; Suffix = ''; Issue = 'ParameterAlreadyBound.*Configuration' }
            @{ Case = 'two tables'; Keys = 'Configuration = $cfg'; Suffix = '@extra'; Issue = 'ParameterAlreadyBound.*Configuration' }
            @{ Case = 'explicit override'; Keys = 'Config = $missing'; Suffix = '@extra -Configuration $cfg'; Issue = '' }
        ) -Test {
            $code = '$cfg = New-BridgeConfiguration; $extra = @{ Configuration = $cfg }; $updateParams = @{ OutputFile = "snap"; ApiKey = "a"; PoUserKey = "u"; PoApiKey = "p"; ' + $Keys + ' }; Update-BridgeStatus @updateParams ' + $Suffix
            $example = [pscustomobject]@{ Raw = $code; Code = $code; Remarks = '' }
            $issues = @(Get-SingleExampleViolation -FunctionName 'Update-BridgeStatus' -Example $example)
            if ($Issue) {
                $issues.Count | Should -Be -ExpectedValue 1
                $issues[0] | Should -Match -RegularExpression "\[M5b\].*$Issue"
            } else { $issues | Should -BeNullOrEmpty }
        }

        It -Name 'Checks BridgeWatcher setup commands but not unrelated commands: <Case>' -ForEach @(
            @{ Case = 'missing variable'; Setup = 'Get-BridgePreviousStatus -InputFile snap -Configuration $missing'; Count = 1 }
            @{ Case = 'initialized'; Setup = 'Get-BridgePreviousStatus -InputFile snap -Configuration $cfg'; Count = 0 }
            @{ Case = 'other command'; Setup = 'Get-OtherStatus -Configuration $missing'; Count = 0 }
        ) -Test {
            $code = '$cfg = New-BridgeConfiguration; $prev = ' + $Setup + '; $curr = Get-BridgeStatus -Configuration $cfg; Invoke-BridgeStatusComparison -PreviousState $prev -CurrentState $curr -Configuration $cfg'
            $example = [pscustomobject]@{ Raw = $code; Code = $code; Remarks = '' }
            $issues = @(Get-SingleExampleViolation -FunctionName 'Invoke-BridgeStatusComparison' -Example $example)
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression 'Get-BridgePreviousStatus \[M5b\].*undefined variable \$missing' }
        }

        It -Name 'Binds explicit arguments separately from the monitor splat: <Case>' -ForEach @(
            @{ Case = 'table alone'; Suffix = ''; Count = 0 }
            @{ Case = 'one override'; Suffix = '-OutputFile other'; Count = 0 }
            @{ Case = 'duplicate override'; Suffix = '-OutputFile other -OutputFile snap'; Count = 1 }
        ) -Test {
            $code = '$monitorParams = @{ Configuration = 1; OutputFile = "snap"; Action = { Update-BridgeStatus @params } }; Get-BridgeStatusMonitor @monitorParams ' + $Suffix
            $example = [pscustomobject]@{ Raw = $code; Code = $code; Remarks = '' }
            $issues = @(Get-SingleExampleViolation -FunctionName 'Get-BridgeStatusMonitor' -Example $example)
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M5b\].*ParameterAlreadyBound.*OutputFile' }
        }

        It -Name 'Uses the monitor parameter set for required example arguments: <Case>' -ForEach @(
            @{ Case = 'default'; Suffix = ''; Issue = 'missing mandatory -ApiKey' }
            @{ Case = 'abbreviated custom'; Suffix = '-Act { Write-Verbose done }'; Issue = '\[M5c\]' }
            @{ Case = 'custom update'; Suffix = '-Action { Update-BridgeStatus @params }'; Issue = '' }
        ) -Test {
            $code = '$cfg = New-BridgeConfiguration; Get-BridgeStatusMonitor -Configuration $cfg -OutputFile snap ' + $Suffix
            $example = [pscustomobject]@{ Raw = $code; Code = $code; Remarks = '' }
            $issues = @(Get-SingleExampleViolation -FunctionName 'Get-BridgeStatusMonitor' -Example $example)
            if ($Issue) { ($issues -join "`n") | Should -Match -RegularExpression $Issue }
            else { $issues | Should -BeNullOrEmpty }
        }

        It -Name 'Checks mandatory variables where the literal splat reads them: <Case>' -ForEach @(
            @{ Case = 'missing initializer'; Setup = '$updateParams = @{ Configuration = $config }'; Count = 1 }
            @{ Case = 'initialized'; Setup = '$config = New-BridgeConfiguration; $updateParams = @{ Configuration = $config }'; Count = 0 }
            @{ Case = 'initialized too late'; Setup = '$updateParams = @{ Configuration = $config }; $config = 1'; Count = 1 }
            @{ Case = 'replaced table'; Setup = '$updateParams = @{ Configuration = $config }; $updateParams = @{ Configuration = 1 }'; Count = 0 }
            @{ Case = 'quoted key'; Setup = '$updateParams = @{ "Configuration" = $config }'; Count = 1 }
            @{ Case = 'optional key'; Setup = '$updateParams = @{ Configuration = 1; Verbose = $config }'; Count = 0 }
        ) -Test {
            $code = $Setup + '; Update-BridgeStatus @updateParams -OutputFile snap -ApiKey a -PoUserKey u -PoApiKey p'
            $example = [pscustomobject]@{ Raw = $code; Code = $code; Remarks = '' }
            $issues = @(Get-SingleExampleViolation -FunctionName 'Update-BridgeStatus' -Example $example)
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M5b\].*undefined variable \$config to mandatory -Configuration' }
        }

        It -Name 'Checks the action command, not text mentioning it: <Case>' -ForEach @(
            @{ Case = 'log message'; Action = '{ Write-Verbose "Update-BridgeStatus" }'; Count = 1 }
            @{ Case = 'actual call'; Action = '{ Update-BridgeStatus @params }'; Count = 0 }
            @{ Case = 'unreachable update'; Action = '{ if ($false) { Update-BridgeStatus }; Write-Verbose done }'; Count = 1 }
            @{ Case = 'reachable else'; Action = '{ if ($false) { Write-Verbose done } else { Update-BridgeStatus @params } }'; Count = 0 }
            @{ Case = 'similar name'; Action = '{ Update-BridgeStatusLog }'; Count = 1 }
        ) -Test {
            $code = '$cfg = New-BridgeConfiguration; Get-BridgeStatusMonitor -Configuration $cfg -OutputFile snap -Action ' + $Action
            $example = [pscustomobject]@{ Raw = $code; Code = $code; Remarks = '' }
            $issues = @(Get-SingleExampleViolation -FunctionName 'Get-BridgeStatusMonitor' -Example $example)
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M5c\]' }
        }

        It -Name 'Requires code under .EXAMPLE: <Case>' -ForEach @(
            @{ Case = 'blank'; Snippet = '   '; Count = 1 }
            @{ Case = 'executable'; Snippet = 'New-BridgeConfiguration'; Count = 0 }
        ) -Test {
            $examples = @(Get-HelpExampleBlock -BlockText "<#`n.EXAMPLE`n$Snippet`n#>")
            $examples.Count | Should -Be -ExpectedValue 1
            $issues = @(Get-SingleExampleViolation -FunctionName 'New-BridgeConfiguration' -Example $examples[0])
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M5a\].*empty' }
        }

        It -Name 'Checks initialization at the dot call: <Case>' -ForEach @(
            @{ Case = 'later definition'; Setup = 'function Init {}; . Init; function Init { $config = 1 }'; Missing = 1 }
            @{ Case = 'hidden definition'; Setup = 'function Init {}; function Other { function Init { $config = 1 } }; . Init'; Missing = 1 }
            @{ Case = 'unreachable write'; Setup = 'function Init { return; $config = 1 }; . Init'; Missing = 1 }
            @{ Case = 'nested dot blocks'; Setup = '. { . { $config = 1 } }'; Missing = 0 }
            @{ Case = 'definition before replacement'; Setup = 'function Init { $config = 1 }; . Init; function Init {}'; Missing = 0 }
            @{ Case = 'assignment before return'; Setup = '. { $config = 1; return }'; Missing = 0 }
            @{ Case = 'nested named initializer'; Setup = 'function Init { . Inner }; function Inner { $config = 1 }; . Init'; Missing = 0 }
        ) -Test {
            $code = $Setup + '; Get-BridgeStatus -Configuration $config'
            $example = [pscustomobject]@{ Raw = $code; Code = $code; Remarks = '' }
            $issues = @(Get-SingleExampleViolation -FunctionName 'Get-BridgeStatus' -Example $example)
            $issues.Count | Should -Be -ExpectedValue $Missing
            if ($Missing) { $issues[0] | Should -Match -RegularExpression '\[M5b\].*undefined variable \$config' }
        }

        It -Name 'Flags PlatyPS placeholders, undefined, nested-function, or self-referential mandatory variables, and undisclosed custom -Action examples' -Test {
            $placeholderEx = [PSCustomObject]@{ Raw = '{{ Add example code here }}'; Code = ''; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'New-BridgeConfiguration' -Example $placeholderEx) | Should -Match -RegularExpression '\[M5a\]'

            $undefVarEx = [PSCustomObject]@{ Raw = "Get-BridgePreviousStatus -InputFile 'a.json' -Configuration `$Config"; Code = "Get-BridgePreviousStatus -InputFile 'a.json' -Configuration `$Config"; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $undefVarEx) | Should -Match -RegularExpression '\[M5b\]'

            $nestedFnCode = "function Initialize-Config { `$config = [pscustomobject]@{} }`nGet-BridgePreviousStatus -InputFile 'a.json' -Configuration `$config"
            $nestedFnEx = [PSCustomObject]@{ Raw = $nestedFnCode; Code = $nestedFnCode; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $nestedFnEx) | Should -Match -RegularExpression '\[M5b\]'

            $deferredSbCode = "`$initialize = { `$config = [pscustomobject]@{} }`nGet-BridgePreviousStatus -InputFile 'a.json' -Configuration `$config"
            $deferredSbEx = [PSCustomObject]@{ Raw = $deferredSbCode; Code = $deferredSbCode; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $deferredSbEx) | Should -Match -RegularExpression '\[M5b\]'

            $selfRefCode = "`$config = Get-BridgePreviousStatus -InputFile 'a.json' -Configuration `$config"
            $selfRefEx = [PSCustomObject]@{ Raw = $selfRefCode; Code = $selfRefCode; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $selfRefEx) | Should -Match -RegularExpression '\[M5b\]'

            $undisclosedAction = [PSCustomObject]@{
                Raw     = "`$config = New-BridgeConfiguration`nGet-BridgeStatusMonitor -Configuration `$config -OutputFile 'a.json' -Action { Write-Verbose 'hi' }"
                Code    = "`$config = New-BridgeConfiguration`nGet-BridgeStatusMonitor -Configuration `$config -OutputFile 'a.json' -Action { Write-Verbose 'hi' }"
                Remarks = ''
            }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgeStatusMonitor' -Example $undisclosedAction) | Should -Match -RegularExpression '\[M5c\]'

            $docWithPlaceholder = "## EXAMPLES`n### Example 1`n{{ Add example code here }}`n## PARAMETERS"
            @(Get-CmdletDocExampleViolation -MarkdownContent $docWithPlaceholder -FileName 'Sample.md') | Should -Match -RegularExpression '\[M5a\]'
        }

        It -Name 'Splits whitespace-only blank lines and accepts self-contained examples with prior or dot-sourced mandatory variables and disclosed custom actions' -Test {
            $blockWithWhitespaceBlank = "<#`n.EXAMPLE`n`$config = New-BridgeConfiguration`nGet-BridgePreviousStatus -InputFile 'a.json' -Configuration `$config`n   `t  `nReads the previous status snapshot.`n#>"
            $parsed = @(Get-HelpExampleBlock -BlockText $blockWithWhitespaceBlank)
            $parsed.Count | Should -Be -ExpectedValue 1
            $parsed[0].Code | Should -BeExactly -ExpectedValue "`$config = New-BridgeConfiguration`nGet-BridgePreviousStatus -InputFile 'a.json' -Configuration `$config"
            $parsed[0].Remarks | Should -BeExactly -ExpectedValue 'Reads the previous status snapshot.'
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $parsed[0]) | Should -BeNullOrEmpty

            $dotSourcedCode = "function Initialize-Config { `$config = [pscustomobject]@{} }`n. Initialize-Config`nGet-BridgePreviousStatus -InputFile 'a.json' -Configuration `$config"
            $dotSourcedEx = [PSCustomObject]@{ Raw = $dotSourcedCode; Code = $dotSourcedCode; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $dotSourcedEx) | Should -BeNullOrEmpty

            $validAction = [PSCustomObject]@{
                Raw     = "`$config = New-BridgeConfiguration`nGet-BridgeStatusMonitor -Configuration `$config -OutputFile 'a.json' -Action { Write-Verbose 'hi' }`n`nIllustrative logging-only example."
                Code    = "`$config = New-BridgeConfiguration`nGet-BridgeStatusMonitor -Configuration `$config -OutputFile 'a.json' -Action { Write-Verbose 'hi' }"
                Remarks = 'Illustrative logging-only example.'
            }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgeStatusMonitor' -Example $validAction) | Should -BeNullOrEmpty
        }
    }
}
