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

        <#
        .SYNOPSIS
        Splits a comment-based help block into structured .EXAMPLE code and remarks entries.
        .DESCRIPTION
        Extracts each .EXAMPLE section from a PowerShell comment-based help block and splits code lines from description remarks at the first blank line.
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
                $splitParts = $trimmed -split '\r?\n[\t ]*\r?\n', 2
                $code = ($splitParts[0] -replace '(?m)^[\t ]*PS[^>]*>\s*', '').Trim()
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
        Tests whether a single ParameterAst declares a Mandatory parameter attribute.
        .DESCRIPTION
        Checks positional and named Mandatory arguments on Parameter attributes attached to ParameterAst.
        .PARAMETER ParameterAst
        Parameter AST node from a function param block.
        #>
        function Test-ParameterAstIsMandatory {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][System.Management.Automation.Language.ParameterAst]$ParameterAst
            )
            foreach ($attr in $ParameterAst.Attributes) {
                if ($attr -isnot [System.Management.Automation.Language.AttributeAst] -or $attr.TypeName.Name -ne 'Parameter') { continue }
                $hasPos = @($attr.PositionalArguments | Where-Object -FilterScript { $_.Extent.Text -eq 'Mandatory' }).Count -gt 0
                $hasNamed = @($attr.NamedArguments | Where-Object -FilterScript { $_.ArgumentName -eq 'Mandatory' -and $_.Extent.Text -notmatch '\$false' }).Count -gt 0
                if ($hasPos -or $hasNamed) { return $true }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Collects names of mandatory parameters declared on a FunctionDefinitionAst.
        .DESCRIPTION
        Inspects ParameterAttribute nodes on the function param block and returns parameter names where Mandatory is true.
        .PARAMETER FunctionAst
        The FunctionDefinitionAst to inspect.
        #>
        function Get-MandatoryParameterName {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][System.Management.Automation.Language.FunctionDefinitionAst]$FunctionAst
            )
            $names = [System.Collections.Generic.List[string]]::new()
            if ($null -eq $FunctionAst.Body.ParamBlock) { return [string[]]@() }
            foreach ($paramAst in $FunctionAst.Body.ParamBlock.Parameters) {
                if (Test-ParameterAstIsMandatory -ParameterAst $paramAst) {
                    $names.Add($paramAst.Name.VariablePath.UserPath)
                }
            }
            return $names.ToArray()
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
            if ($Statement.Right -isnot [CommandExpressionAst] -or $Statement.Right.Expression -isnot [HashtableAst]) { return $entries }
            $defined = @($Bindings.Keys)
            foreach ($pair in $Statement.Right.Expression.KeyValuePairs) {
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
        Resolves explicit and splatted arguments of a help example command.
        .DESCRIPTION
        Walks visible scopes up to the call, excluding incomplete and deferred assignments.
        Explicit parameters take precedence over values supplied by a splat.
        .PARAMETER RootAst
        Root AST of the parsed example code.
        .PARAMETER Call
        Command in the example being checked.
        #>
        function Get-ExampleCallArgument {
            [CmdletBinding()]
            [OutputType([hashtable])]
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
            $result = @{}
            foreach ($el in $Call.CommandElements) {
                if ($el -isnot [VariableExpressionAst] -or -not $el.Splatted) { continue }
                $entries = $bindings[$el.VariablePath.UserPath]
                foreach ($key in $entries.Keys) { $result[$key] = $entries[$key] }
            }
            for ($i = 1; $i -lt $Call.CommandElements.Count; $i++) {
                $el = $Call.CommandElements[$i]
                if ($el -isnot [CommandParameterAst]) { continue }
                $arg = $el.Argument ?? $Call.CommandElements[$i + 1]
                $result[$el.ParameterName] = @{ Argument = $arg; Defined = $bindings.Keys }
            }
            return $result
        }

        <#
        .SYNOPSIS
        Checks one cmdlet invocation inside an .EXAMPLE block for undefined mandatory parameter variables and undisclosed custom -Action blocks.
        .DESCRIPTION
        Verifies that every variable passed to a mandatory parameter has a completed same-or-ancestor-scope assignment preceding the call, and enforces logging-only disclosure for Get-BridgeStatusMonitor -Action blocks.
        .PARAMETER Call
        The CommandAst invoking FunctionName.
        .PARAMETER RootAst
        Root AST of the parsed example code.
        .PARAMETER FunctionName
        Name of the exported function documented by the example.
        .PARAMETER Example
        Structured example object with Raw, Code, and Remarks properties.
        .PARAMETER MandatoryParams
        Names of mandatory parameters on FunctionName.
        #>
        function Get-ExampleCallViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][System.Management.Automation.Language.CommandAst]$Call,
                [Parameter(Mandatory)][System.Management.Automation.Language.Ast]$RootAst,
                [Parameter(Mandatory)][string]$FunctionName,
                [Parameter(Mandatory)][PSCustomObject]$Example,
                [Parameter()][AllowEmptyCollection()][string[]]$MandatoryParams = @()
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $params = Get-ExampleCallArgument -RootAst $RootAst -Call $Call
            foreach ($name in $MandatoryParams) {
                $arg = $params[$name].Argument
                if ($arg -isnot [VariableExpressionAst] -or $arg.Splatted) { continue }
                if ($arg.VariablePath.UserPath -notin $params[$name].Defined) {
                    $violations.Add("${FunctionName} [M5b] .EXAMPLE passes undefined variable `$$($arg.VariablePath.UserPath) to mandatory -$name.")
                }
            }
            $action = $params['Action'].Argument
            $callsUpdate = $action -is [ScriptBlockExpressionAst] -and $null -ne $action.ScriptBlock.Find({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -eq 'Update-BridgeStatus'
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
        .PARAMETER MandatoryParams
        Names of mandatory parameters on FunctionName.
        #>
        function Get-SingleExampleViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][string]$FunctionName,
                [Parameter(Mandatory)][PSCustomObject]$Example,
                [Parameter()][AllowEmptyCollection()][string[]]$MandatoryParams = @()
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
                $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $FunctionName
            }, $true))
            foreach ($call in $calls) {
                foreach ($v in @(Get-ExampleCallViolation -Call $call -RootAst $ast -FunctionName $FunctionName -Example $Example -MandatoryParams $MandatoryParams)) {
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
            if ($match.Groups[1].Value -match '\{\{.*?\}\}') {
                return [string[]]@("${FileName} [M5a] ## EXAMPLES contains unfilled PlatyPS placeholder.")
            }
            return [string[]]@()
        }
    }

    Context -Name 'Codebase Compliance' -Fixture {
        It -Name 'Validates exported cmdlet .EXAMPLE blocks and docs/cmdlets/*.md examples have no placeholders or undefined mandatory variables' -Test {
            $manifest = Import-PowerShellDataFile -Path (Join-Path -Path $script:M5RepoRoot -ChildPath 'BridgeWatcher/BridgeWatcher.psd1')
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
                    $mandatory = @(Get-MandatoryParameterName -FunctionAst $fn)
                    foreach ($ex in $examples) {
                        foreach ($v in @(Get-SingleExampleViolation -FunctionName $fn.Name -Example $ex -MandatoryParams $mandatory)) {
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
        It -Name 'Checks mandatory variables where the literal splat reads them: <Case>' -ForEach @(
            @{ Case = 'missing initializer'; Setup = '$updateParams = @{ Configuration = $config }'; Count = 1 }
            @{ Case = 'initialized'; Setup = '$config = New-BridgeConfiguration; $updateParams = @{ Configuration = $config }'; Count = 0 }
            @{ Case = 'initialized too late'; Setup = '$updateParams = @{ Configuration = $config }; $config = 1'; Count = 1 }
            @{ Case = 'replaced table'; Setup = '$updateParams = @{ Configuration = $config }; $updateParams = @{ Configuration = 1 }'; Count = 0 }
            @{ Case = 'quoted key'; Setup = '$updateParams = @{ "Configuration" = $config }'; Count = 1 }
            @{ Case = 'optional key'; Setup = '$updateParams = @{ Optional = $config }'; Count = 0 }
        ) -Test {
            $code = $Setup + '; Update-BridgeStatus @updateParams'
            $example = [pscustomobject]@{ Raw = $code; Code = $code; Remarks = '' }
            $issues = @(Get-SingleExampleViolation -FunctionName 'Update-BridgeStatus' -Example $example -MandatoryParams 'Configuration')
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M5b\].*undefined variable \$config to mandatory -Configuration' }
        }

        It -Name 'Checks the action command, not text mentioning it: <Case>' -ForEach @(
            @{ Case = 'log message'; Action = '{ Write-Verbose "Update-BridgeStatus" }'; Count = 1 }
            @{ Case = 'actual call'; Action = '{ Update-BridgeStatus @params }'; Count = 0 }
            @{ Case = 'similar name'; Action = '{ Update-BridgeStatusLog }'; Count = 1 }
        ) -Test {
            $code = 'Get-BridgeStatusMonitor -Action ' + $Action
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
            $issues = @(Get-SingleExampleViolation -FunctionName 'Get-BridgeStatus' -Example $example -MandatoryParams @('Configuration'))
            $issues.Count | Should -Be -ExpectedValue $Missing
            if ($Missing) { $issues[0] | Should -Match -RegularExpression '\[M5b\].*undefined variable \$config' }
        }

        It -Name 'Flags PlatyPS placeholders, undefined, nested-function, or self-referential mandatory variables, and undisclosed custom -Action examples' -Test {
            $placeholderEx = [PSCustomObject]@{ Raw = '{{ Add example code here }}'; Code = ''; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'New-BridgeConfiguration' -Example $placeholderEx) | Should -Match -RegularExpression '\[M5a\]'

            $undefVarEx = [PSCustomObject]@{ Raw = "Get-BridgePreviousStatus -InputFile 'a.json' -Configuration `$Config"; Code = "Get-BridgePreviousStatus -InputFile 'a.json' -Configuration `$Config"; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $undefVarEx -MandatoryParams @('InputFile', 'Configuration')) | Should -Match -RegularExpression '\[M5b\]'

            $nestedFnCode = "function Initialize-Config { `$config = [pscustomobject]@{} }`nGet-BridgePreviousStatus -InputFile 'a.json' -Configuration `$config"
            $nestedFnEx = [PSCustomObject]@{ Raw = $nestedFnCode; Code = $nestedFnCode; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $nestedFnEx -MandatoryParams @('InputFile', 'Configuration')) | Should -Match -RegularExpression '\[M5b\]'

            $deferredSbCode = "`$initialize = { `$config = [pscustomobject]@{} }`nGet-BridgePreviousStatus -InputFile 'a.json' -Configuration `$config"
            $deferredSbEx = [PSCustomObject]@{ Raw = $deferredSbCode; Code = $deferredSbCode; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $deferredSbEx -MandatoryParams @('InputFile', 'Configuration')) | Should -Match -RegularExpression '\[M5b\]'

            $selfRefCode = "`$config = Get-BridgePreviousStatus -InputFile 'a.json' -Configuration `$config"
            $selfRefEx = [PSCustomObject]@{ Raw = $selfRefCode; Code = $selfRefCode; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $selfRefEx -MandatoryParams @('InputFile', 'Configuration')) | Should -Match -RegularExpression '\[M5b\]'

            $undisclosedAction = [PSCustomObject]@{
                Raw     = "`$config = New-BridgeConfiguration`nGet-BridgeStatusMonitor -Configuration `$config -OutputFile 'a.json' -Action { Write-Verbose 'hi' }"
                Code    = "`$config = New-BridgeConfiguration`nGet-BridgeStatusMonitor -Configuration `$config -OutputFile 'a.json' -Action { Write-Verbose 'hi' }"
                Remarks = ''
            }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgeStatusMonitor' -Example $undisclosedAction -MandatoryParams @('Configuration', 'OutputFile')) | Should -Match -RegularExpression '\[M5c\]'

            $docWithPlaceholder = "## EXAMPLES`n### Example 1`n{{ Add example code here }}`n## PARAMETERS"
            @(Get-CmdletDocExampleViolation -MarkdownContent $docWithPlaceholder -FileName 'Sample.md') | Should -Match -RegularExpression '\[M5a\]'
        }

        It -Name 'Splits whitespace-only blank lines and accepts self-contained examples with prior or dot-sourced mandatory variables and disclosed custom actions' -Test {
            $blockWithWhitespaceBlank = "<#`n.EXAMPLE`n`$config = New-BridgeConfiguration`nGet-BridgePreviousStatus -InputFile 'a.json' -Configuration `$config`n   `t  `nReads the previous status snapshot.`n#>"
            $parsed = @(Get-HelpExampleBlock -BlockText $blockWithWhitespaceBlank)
            $parsed.Count | Should -Be -ExpectedValue 1
            $parsed[0].Code | Should -BeExactly -ExpectedValue "`$config = New-BridgeConfiguration`nGet-BridgePreviousStatus -InputFile 'a.json' -Configuration `$config"
            $parsed[0].Remarks | Should -BeExactly -ExpectedValue 'Reads the previous status snapshot.'
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $parsed[0] -MandatoryParams @('InputFile', 'Configuration')) | Should -BeNullOrEmpty

            $dotSourcedCode = "function Initialize-Config { `$config = [pscustomobject]@{} }`n. Initialize-Config`nGet-BridgePreviousStatus -InputFile 'a.json' -Configuration `$config"
            $dotSourcedEx = [PSCustomObject]@{ Raw = $dotSourcedCode; Code = $dotSourcedCode; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $dotSourcedEx -MandatoryParams @('InputFile', 'Configuration')) | Should -BeNullOrEmpty

            $validAction = [PSCustomObject]@{
                Raw     = "`$config = New-BridgeConfiguration`nGet-BridgeStatusMonitor -Configuration `$config -OutputFile 'a.json' -Action { Write-Verbose 'hi' }`n`nIllustrative logging-only example."
                Code    = "`$config = New-BridgeConfiguration`nGet-BridgeStatusMonitor -Configuration `$config -OutputFile 'a.json' -Action { Write-Verbose 'hi' }"
                Remarks = 'Illustrative logging-only example.'
            }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgeStatusMonitor' -Example $validAction -MandatoryParams @('Configuration', 'OutputFile')) | Should -BeNullOrEmpty
        }
    }
}
