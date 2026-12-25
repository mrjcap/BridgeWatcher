using namespace System.Management.Automation.Language

<#
.SYNOPSIS
Maps each function or filter token offset to the immediately preceding non-newline token.
.DESCRIPTION
Walks parsed tokens in order so help placement checks can inspect the adjacent comment block without scanning backward.
.PARAMETER Tokens
Tokens from the parsed PowerShell source.
#>
function Get-PreviousTokenByFunctionOffset {
    param([Token[]]$Tokens)

    $previousByOffset = @{}
    $previous = $null
    foreach ($token in $Tokens) {
        if ($token.Kind -eq [TokenKind]::NewLine) { continue }
        if ($token.Kind -eq [TokenKind]::Function -or $token.Kind -eq [TokenKind]::Filter) {
            $previousByOffset[$token.Extent.StartOffset] = $previous
        }
        $previous = $token
    }
    return $previousByOffset
}

<#
.SYNOPSIS
Tests whether a token is a block comment immediately above a function line.
.DESCRIPTION
Verifies the token kind is Comment, starts with a block comment marker, and ends on the line preceding the function definition.
.PARAMETER Block
Candidate token immediately before the function definition.
.PARAMETER StartLine
Starting line number of the function definition.
#>
function Test-AdjacentHelpBlock {
    param($Block, [int]$StartLine)

    if ($null -eq $Block) { return $false }
    return (
        $Block.Kind -eq [TokenKind]::Comment -and
        $Block.Text.StartsWith('<#') -and
        $Block.Extent.EndLineNumber -eq ($StartLine - 1)
    )
}

<#
.SYNOPSIS
Parses comment-based help sections from a block comment string.
.DESCRIPTION
Splits the block comment body on dot-prefixed help headings and records whether each heading has nonblank content.
.PARAMETER BlockText
Full text of the block comment token including delimiters.
#>
function Get-HelpCommentSectionMap {
    param([string]$BlockText)

    $body = $BlockText.Substring(2, $BlockText.Length - 4)
    $sections = @{}
    foreach ($section in ($body -split '(?m)^[\t ]*\.(?=\w+(?:[\t \r\n]|$))' | Select-Object -Skip 1)) {
        $header, $content = $section -split '\r?\n', 2
        $key = $header.Trim() -replace '[\t ]+', ' '
        $sections[$key] += @(-not [string]::IsNullOrWhiteSpace($content))
    }
    return $sections
}

<#
.SYNOPSIS
Evaluates comment-based help rules for a single function definition.
.DESCRIPTION
Checks adjacent block comment placement, required SYNOPSIS and DESCRIPTION headings, and exact nonblank PARAMETER entries.
.PARAMETER Function
Function definition AST to inspect.
.PARAMETER Block
Token immediately preceding the function definition.
.PARAMETER Path
Display path associated with the parsed source.
#>
function Get-SingleFunctionHelpFinding {
    param([FunctionDefinitionAst]$Function, $Block, [string]$Path)

    $line = $Function.Extent.StartLineNumber
    if (-not (Test-AdjacentHelpBlock -Block $Block -StartLine $line)) {
        [pscustomobject]@{ Path = $Path; Line = $line; Rule = 'HelpPlacement'; Message = "$($Function.Name) needs a block comment immediately above its definition." }
        return
    }

    $sections = Get-HelpCommentSectionMap -BlockText $Block.Text
    foreach ($heading in 'SYNOPSIS', 'DESCRIPTION') {
        if ($true -notin $sections[$heading]) {
            [pscustomobject]@{ Path = $Path; Line = $line; Rule = 'HelpSection'; Message = "$($Function.Name) needs nonblank .$heading text in its help block." }
        }
    }
    foreach ($parameter in @($Function.Parameters) + @($Function.Body.ParamBlock.Parameters)) {
        if ($null -eq $parameter) { continue }
        $name = $parameter.Name.VariablePath.UserPath
        $entries = $sections["PARAMETER $name"]
        if ($entries.Count -ne 1 -or -not $entries[0]) {
            [pscustomobject]@{ Path = $Path; Line = $line; Rule = 'HelpParameter'; Message = "$($Function.Name) needs exactly one nonblank .PARAMETER $name entry." }
        }
    }
}

<#
.SYNOPSIS
Finds help violations using the tokens immediately before each function.
.DESCRIPTION
Checks placement before reading headings and parameter entries from the block. A body comment is never used as a fallback.
.PARAMETER Functions
Function definitions, including those in nested script blocks.
.PARAMETER Tokens
Tokens from the same parsed source.
.PARAMETER Path
Display path associated with the parsed source.
#>
function Get-FunctionHelpFinding {
    param([array]$Functions, [Token[]]$Tokens, [string]$Path)

    $previousByOffset = Get-PreviousTokenByFunctionOffset -Tokens $Tokens
    foreach ($function in $Functions) {
        $block = $previousByOffset[$function.Extent.StartOffset]
        Get-SingleFunctionHelpFinding -Function $function -Block $block -Path $Path
    }
}

<#
.SYNOPSIS
Selects scoped function definitions matching an exact enclosing ScriptBlockAst or top-level scope.
.DESCRIPTION
Iterates candidate definitions directly without pipeline allocation and returns matching entries for the target scope.
.PARAMETER Definitions
Candidate function definition records registered under a command name.
.PARAMETER Scope
Enclosing ScriptBlockAst to match, or null to select top-level definitions.
#>
function Select-ScopedCommandDefinition {
    param([object]$Definitions, [ScriptBlockAst]$Scope)

    $matched = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $Scope) {
        foreach ($def in $Definitions) {
            if ($null -eq $def.Scope.Parent) { $matched.Add($def) }
        }
        return $matched.ToArray()
    }
    foreach ($def in $Definitions) {
        if ($def.Scope -eq $Scope) { $matched.Add($def) }
    }
    return $matched.ToArray()
}

<#
.SYNOPSIS
Finds repository-defined functions visible at a command call site.
.DESCRIPTION
Walks enclosing script block scopes from innermost to outermost and falls back to top-level definitions.
.PARAMETER Command
Command AST being evaluated.
.PARAMETER CommandName
Name of the invoked command.
.PARAMETER LocalDefinitions
Map from function names to scoped definition entries.
#>
function Resolve-LocalCommandDefinition {
    param([CommandAst]$Command, [string]$CommandName, [hashtable]$LocalDefinitions)

    $colonIdx = $CommandName.IndexOf(':')
    $key = if ($colonIdx -gt 0) { $CommandName -replace '^(global|script|local|private):' } else { $CommandName }
    $definitions = $LocalDefinitions[$key]
    if (-not $definitions) { return @() }

    for ($scope = $Command.Parent; $scope; $scope = $scope.Parent) {
        if ($scope -isnot [ScriptBlockAst]) { continue }
        $visible = @(Select-ScopedCommandDefinition -Definitions $definitions -Scope $scope)
        if ($visible.Count -gt 0) { return $visible }
    }
    return @(Select-ScopedCommandDefinition -Definitions $definitions -Scope $null)
}

<#
.SYNOPSIS
Resolves and caches parameter switch flags for a runtime command.
.DESCRIPTION
Queries PowerShell command metadata once per command name and records parameter names and aliases with their switch status.
.PARAMETER CommandName
Command name to resolve.
.PARAMETER RuntimeParameters
Cache of resolved runtime parameter maps.
#>
function Get-RuntimeParameterMap {
    param([string]$CommandName, [hashtable]$RuntimeParameters)

    if ($RuntimeParameters.ContainsKey($CommandName)) {
        return $RuntimeParameters[$CommandName]
    }

    $metadata = Get-Command -Name $CommandName -CommandType Alias, Cmdlet, Function, Filter -ErrorAction Ignore |
        Select-Object -First 1
    if ($metadata.CommandType -eq 'Alias') {
        $metadata = $metadata.ResolvedCommand
    }
    if ($metadata.CommandType -notin 'Cmdlet', 'Function', 'Filter') {
        $RuntimeParameters[$CommandName] = $null
        return $null
    }

    $map = @{}
    foreach ($parameter in $metadata.Parameters.Values) {
        $isSwitch = $parameter.ParameterType -eq [switch]
        $map[$parameter.Name] = $isSwitch
        foreach ($alias in $parameter.Aliases) {
            $map[$alias] = $isSwitch
        }
    }
    $RuntimeParameters[$CommandName] = $map
    return $map
}

<#
.SYNOPSIS
Resolves parameter metadata for a command from local or runtime definitions.
.DESCRIPTION
Prefers local lexical definitions, flags ambiguous definitions in the same scope, and falls back to runtime command metadata.
.PARAMETER Command
Command AST being checked.
.PARAMETER CommandName
Static command name extracted from the AST.
.PARAMETER LocalDefinitions
Map from repository function names to definitions with their lexical scope and parameter flags.
.PARAMETER RuntimeParameters
Cache of command metadata and failed lookups for this scan.
#>
function Resolve-CommandParameterMap {
    param([CommandAst]$Command, [string]$CommandName, [hashtable]$LocalDefinitions, [hashtable]$RuntimeParameters)

    $visible = @(Resolve-LocalCommandDefinition -Command $Command -CommandName $CommandName -LocalDefinitions $LocalDefinitions)
    if ($visible.Count -gt 1) {
        return @{ Ambiguous = $true; Parameters = $null }
    }
    if ($visible.Count -eq 1) {
        return @{ Ambiguous = $false; Parameters = $visible[0].Parameters }
    }
    $runtimeMap = Get-RuntimeParameterMap -CommandName $CommandName -RuntimeParameters $RuntimeParameters
    return @{ Ambiguous = $false; Parameters = $runtimeMap }
}

<#
.SYNOPSIS
Determines whether a parameter name matches a switch parameter.
.DESCRIPTION
Checks exact parameter names first and falls back to unambiguous prefix matches against the command parameter map.
.PARAMETER Parameters
Map of parameter names and aliases to boolean switch flags.
.PARAMETER ParameterName
Parameter name used at the call site.
#>
function Test-SwitchParameterName {
    param([hashtable]$Parameters, [string]$ParameterName)

    if ($Parameters.ContainsKey($ParameterName)) {
        return [bool]$Parameters[$ParameterName]
    }
    $matchedKey = $null
    foreach ($key in $Parameters.Keys) {
        if ($key.StartsWith($ParameterName, [StringComparison]::OrdinalIgnoreCase)) {
            if ($null -ne $matchedKey) { return $false }
            $matchedKey = $key
        }
    }
    return ($null -ne $matchedKey -and [bool]$Parameters[$matchedKey])
}

<#
.SYNOPSIS
Tests whether a named parameter element consumes the following command element as its value.
.DESCRIPTION
Returns true when the parameter has no inline argument, is not a switch, and is followed by a non-parameter, non-splatted value.
.PARAMETER Elements
Command element AST array.
.PARAMETER Index
Index of the current parameter element.
.PARAMETER Parameters
Parameter switch map for the invoked command.
.PARAMETER Element
Current command parameter AST element.
#>
function Test-ConsumesParameterValue {
    param([array]$Elements, [int]$Index, [hashtable]$Parameters, [CommandParameterAst]$Element)

    if ($Element.Argument) { return $false }
    if (Test-SwitchParameterName -Parameters $Parameters -ParameterName $Element.ParameterName) { return $false }
    if ($Index + 1 -ge $Elements.Count) { return $false }

    $next = $Elements[$Index + 1]
    if ($next -is [CommandParameterAst]) { return $false }
    return -not ($next -is [VariableExpressionAst] -and $next.Splatted)
}

<#
.SYNOPSIS
Reports positional argument violations for a single command invocation.
.DESCRIPTION
Walks command elements after the command name, skipping named parameters, their consumed values, and splatted variables.
.PARAMETER Command
Command AST being checked.
.PARAMETER CommandName
Resolved command name for error messages.
.PARAMETER Parameters
Parameter switch map for the command.
.PARAMETER Path
Display path associated with the parsed source.
#>
function Get-CommandPositionalArgumentFinding {
    param([CommandAst]$Command, [string]$CommandName, [hashtable]$Parameters, [string]$Path)

    $elements = $Command.CommandElements
    for ($index = 1; $index -lt $elements.Count; $index++) {
        $element = $elements[$index]
        if ($element -is [CommandParameterAst]) {
            if (Test-ConsumesParameterValue -Elements $elements -Index $index -Parameters $Parameters -Element $element) {
                $index++
            }
            continue
        }
        if ($element -is [VariableExpressionAst] -and $element.Splatted) { continue }
        [pscustomobject]@{
            Path     = $Path
            Line     = $element.Extent.StartLineNumber
            Rule     = 'PositionalArgument'
            Message  = "Use a named argument or splat for $CommandName (column $($element.Extent.StartColumnNumber))."
            Command  = $Command
            Argument = $element
        }
    }
}

$script:DynamicCommandPathChars = [char[]]@('[', ']', '*', '?', '/')

<#
.SYNOPSIS
Finds positional arguments to statically identifiable PowerShell commands.
.DESCRIPTION
Uses command metadata to distinguish switches from named arguments that consume a value. Dynamic invocations are not resolved.
.PARAMETER Commands
Command ASTs from the source being checked.
.PARAMETER LocalDefinitions
Map from repository function names to definitions with their lexical scope and parameter flags.
.PARAMETER RuntimeParameters
Cache of command metadata and failed lookups for this scan.
.PARAMETER Path
Display path associated with the parsed source.
#>
function Get-PositionalCommandFinding {
    param([array]$Commands, [hashtable]$LocalDefinitions, [hashtable]$RuntimeParameters, [string]$Path)

    foreach ($command in $Commands) {
        if ($command.CommandElements.Count -lt 2) { continue }
        $name = $command.GetCommandName()
        if ([string]::IsNullOrEmpty($name) -or $name.IndexOfAny($script:DynamicCommandPathChars) -ge 0) { continue }

        $resolved = Resolve-CommandParameterMap -Command $command -CommandName $name -LocalDefinitions $LocalDefinitions -RuntimeParameters $RuntimeParameters
        if ($resolved.Ambiguous) {
            [pscustomobject]@{ Path = $Path; Line = $command.Extent.StartLineNumber; Rule = 'CommandAmbiguity'; Message = "Multiple definitions of $name are in scope; cannot check its arguments." }
            continue
        }
        if ($null -eq $resolved.Parameters) { continue }

        Get-CommandPositionalArgumentFinding -Command $command -CommandName $name -Parameters $resolved.Parameters -Path $Path
    }
}

<#
.SYNOPSIS
Adds parameter alias entries from Alias attributes into a parameter switch map.
.DESCRIPTION
Inspects parameter attributes for Alias declarations and records string constant alias names with the parameter's switch flag.
.PARAMETER Map
Parameter switch map to update.
.PARAMETER Parameter
Parameter AST whose attributes are inspected.
.PARAMETER IsSwitch
Whether the parameter is a switch parameter.
#>
function Add-ParameterAliasEntry {
    param([hashtable]$Map, [ParameterAst]$Parameter, [bool]$IsSwitch)

    foreach ($attribute in $Parameter.Attributes) {
        $isAliasAttribute = $attribute -is [AttributeAst] -and $attribute.TypeName.Name -in 'Alias', 'AliasAttribute'
        if (-not $isAliasAttribute) { continue }
        foreach ($argument in $attribute.PositionalArguments) {
            if ($argument -is [StringConstantExpressionAst]) {
                $Map[$argument.Value] = $IsSwitch
            }
        }
    }
}

<#
.SYNOPSIS
Builds a parameter switch map for a parsed function definition.
.DESCRIPTION
Starts with PowerShell common switch parameters and adds each declared parameter and alias from the function AST.
.PARAMETER Function
Function definition AST to inspect.
#>
function Get-FunctionParameterMap {
    param([FunctionDefinitionAst]$Function)

    $map = @{ Verbose = $true; Debug = $true; WhatIf = $true; Confirm = $true; vb = $true; db = $true; wi = $true; cf = $true }
    if ($null -ne $Function.Parameters) {
        foreach ($parameter in $Function.Parameters) {
            $isSwitch = $parameter.StaticType -eq [switch]
            $map[$parameter.Name.VariablePath.UserPath] = $isSwitch
            Add-ParameterAliasEntry -Map $map -Parameter $parameter -IsSwitch $isSwitch
        }
    }
    if ($null -ne $Function.Body.ParamBlock) {
        foreach ($parameter in $Function.Body.ParamBlock.Parameters) {
            $isSwitch = $parameter.StaticType -eq [switch]
            $map[$parameter.Name.VariablePath.UserPath] = $isSwitch
            Add-ParameterAliasEntry -Map $map -Parameter $parameter -IsSwitch $isSwitch
        }
    }
    return $map
}

<#
.SYNOPSIS
Registers parsed function definitions in the local scope lookup table.
.DESCRIPTION
Determines each function's lexical script block scope and stores its parameter switch map under its normalized name.
.PARAMETER Functions
Function definition ASTs discovered in the file.
.PARAMETER Ast
Root script block AST of the file.
.PARAMETER LocalDefinitions
Shared map from function names to scoped definition entries.
#>
function Register-FunctionDefinition {
    param([array]$Functions, [ScriptBlockAst]$Ast, [hashtable]$LocalDefinitions)

    foreach ($function in $Functions) {
        $colonIdx = $function.Name.IndexOf(':')
        $name = if ($colonIdx -gt 0) { $function.Name -replace '^(global|script|local|private):' } else { $function.Name }
        $scope = $function.Parent
        if ($colonIdx -gt 0 -and $function.Name -match '^(global|script):') {
            $scope = $Ast
        } else {
            while ($scope -isnot [ScriptBlockAst]) { $scope = $scope.Parent }
        }
        $map = Get-FunctionParameterMap -Function $function
        $list = $LocalDefinitions[$name]
        if ($null -eq $list) {
            $list = [System.Collections.Generic.List[object]]::new()
            $LocalDefinitions[$name] = $list
        }
        $list.Add(@{ Scope = $scope; Parameters = $map })
    }
}

<#
.SYNOPSIS
Parses a PowerShell source string or repository file into AST, tokens, and parse errors.
.DESCRIPTION
Dispatches to Parser::ParseInput for inline fixtures or Parser::ParseFile for repository paths without executing code.
.PARAMETER ParameterSetName
Active parameter set name ('Source' or 'Repository').
.PARAMETER Source
Inline PowerShell source text when using the Source parameter set.
.PARAMETER RepositoryRoot
Repository root directory when using the Repository parameter set.
.PARAMETER File
Display path or repository-relative path of the PowerShell source.
#>
function Read-PowerShellSourceFile {
    param([string]$ParameterSetName, [string]$Source, [string]$RepositoryRoot, [string]$File)

    $tokens = $null
    $errors = $null
    $ast = if ($ParameterSetName -eq 'Source') {
        [Parser]::ParseInput($Source, [ref]$tokens, [ref]$errors)
    } else {
        [Parser]::ParseFile((Join-Path -Path $RepositoryRoot -ChildPath $File), [ref]$tokens, [ref]$errors)
    }
    return @{ Path = $File; Ast = $ast; Tokens = $tokens; Errors = $errors }
}

<#
.SYNOPSIS
Reports PowerShell source style violations.
.DESCRIPTION
Parses source without executing it. Checks comment help and calls to PowerShell functions and cmdlets, including calls to functions defined in other files in the supplied inventory.
.PARAMETER Source
PowerShell text to check.
.PARAMETER Path
Name to display for a source fixture.
.PARAMETER RepositoryRoot
Directory containing the repository files.
.PARAMETER Paths
Repository-relative PowerShell paths.
#>
function Get-PowerShellStyleFinding {
    [CmdletBinding(DefaultParameterSetName = 'Source')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Source')][AllowEmptyString()][string]$Source,
        [Parameter(Mandatory, ParameterSetName = 'Source')][string]$Path,
        [Parameter(Mandatory, ParameterSetName = 'Repository')][string]$RepositoryRoot,
        [Parameter(Mandatory, ParameterSetName = 'Repository')][string[]]$Paths
    )

    $parsedFiles = [System.Collections.Generic.List[object]]::new()
    $localDefinitions = @{}
    $runtimeParameters = @{}
    foreach ($file in @($Path) + @($Paths)) {
        if (-not $file) { continue }
        $parsed = Read-PowerShellSourceFile -ParameterSetName $PSCmdlet.ParameterSetName -Source $Source -RepositoryRoot $RepositoryRoot -File $file
        foreach ($parseError in $parsed.Errors) {
            [pscustomobject]@{ Path = $file; Line = $parseError.Extent.StartLineNumber; Rule = 'ParseError'; Message = $parseError.Message }
        }
        if ($parsed.Errors.Count -gt 0) { continue }

        $functions = $parsed.Ast.FindAll({ $args[0] -is [FunctionDefinitionAst] }, $true)
        $parsedFiles.Add(@{ Path = $file; Ast = $parsed.Ast; Tokens = $parsed.Tokens; Functions = $functions })
        Register-FunctionDefinition -Functions $functions -Ast $parsed.Ast -LocalDefinitions $localDefinitions
    }

    foreach ($parsed in $parsedFiles) {
        $commands = $parsed.Ast.FindAll({ $args[0] -is [CommandAst] }, $true)
        Get-FunctionHelpFinding -Functions $parsed.Functions -Tokens $parsed.Tokens -Path $parsed.Path
        Get-PositionalCommandFinding -Commands $commands -LocalDefinitions $localDefinitions -RuntimeParameters $runtimeParameters -Path $parsed.Path
    }
}

<#
.SYNOPSIS
Decodes NUL-delimited UTF-8 byte output strictly, throwing on invalid UTF-8 byte sequences.
.DESCRIPTION
Uses UTF8Encoding(false, true) so non-UTF8 filenames trigger a DecoderFallbackException instead of silently substituting replacement characters.
.PARAMETER RawBytes
Raw stdout bytes produced by git ls-files -z.
#>
function ConvertFrom-NulDelimitedUtf8Byte {
    [CmdletBinding()]
    [OutputType([string[]])]
    param (
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$RawBytes
    )
    if ($RawBytes.Length -eq 0) { return [string[]]@() }
    $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
    $decoded = $strictUtf8.GetString($RawBytes)
    return [string[]]@($decoded.Split([char]0, [System.StringSplitOptions]::RemoveEmptyEntries))
}

<#
.SYNOPSIS
Lists exact tracked Git paths using NUL-delimited UTF-8 output without C-quoting.
.DESCRIPTION
Invokes git ls-files -z --cached via ProcessStartInfo with UTF-8 stdout decoding and optional pathspecs so filenames with special characters are preserved verbatim.
.PARAMETER RepositoryRoot
Directory at the root of the Git checkout.
.PARAMETER PathSpecs
Optional pathspec filters appended after --.
#>
function Get-TrackedGitPath {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [Parameter()][AllowEmptyCollection()][string[]]$PathSpecs = @()
    )

    $start = [System.Diagnostics.ProcessStartInfo]::new('git')
    $start.WorkingDirectory = $RepositoryRoot
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    foreach ($arg in 'ls-files', '-z', '--cached') { $start.ArgumentList.Add($arg) }
    if ($PathSpecs.Count -gt 0) {
        $start.ArgumentList.Add('--')
        foreach ($spec in $PathSpecs) { $start.ArgumentList.Add($spec) }
    }
    $proc = [System.Diagnostics.Process]::Start($start)
    $ms = [System.IO.MemoryStream]::new()
    try {
        $proc.StandardOutput.BaseStream.CopyTo($ms)
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) {
            throw 'Could not list tracked Git files.'
        }
        $rawBytes = $ms.ToArray()
    } finally {
        $ms.Dispose()
        $proc.Dispose()
    }
    return [string[]]@(ConvertFrom-NulDelimitedUtf8Byte -RawBytes $rawBytes)
}

<#
.SYNOPSIS
Lists the PowerShell files in the repository index.
.DESCRIPTION
Uses the index as the inventory, without reading ignored or untracked paths. Callers read the contents from the supplied checkout.
.PARAMETER RepositoryRoot
Directory at the root of the Git checkout.
#>
function Get-TrackedPowerShellPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$RepositoryRoot)

    $paths = @(Get-TrackedGitPath -RepositoryRoot $RepositoryRoot -PathSpecs @('*.ps1', '*.psm1', '*.psd1'))
    if ($paths.Count -eq 0) {
        throw 'Could not list tracked PowerShell files.'
    }
    foreach ($path in $paths) {
        [string]$path
    }
}

<#
.SYNOPSIS
Runs PSScriptAnalyzer with BridgeWatcher's path and severity policy.
.DESCRIPTION
Uses the supplied path inventory and pre-loads PSScriptAnalyzerSettings.psd1 once. Reports Error, Warning, and Information except under scripts/, where only Error and Warning apply.
.PARAMETER RepositoryRoot
Directory containing the files and PSScriptAnalyzer settings.
.PARAMETER Paths
Repository-relative PowerShell files to lint.
#>
function Invoke-PowerShellPolicyLint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [Parameter(Mandatory)][string[]]$Paths
    )

    $settingsPath = Join-Path -Path $RepositoryRoot -ChildPath 'PSScriptAnalyzerSettings.psd1'
    $settings = Import-PowerShellDataFile -LiteralPath $settingsPath
    $scriptFiles = [System.Collections.Generic.List[string]]::new()
    $defaultFiles = [System.Collections.Generic.List[string]]::new()
    foreach ($path in $Paths) {
        $file = Join-Path -Path $RepositoryRoot -ChildPath $path
        if ($path -like 'scripts/*') {
            $scriptFiles.Add($file)
        } else {
            $defaultFiles.Add($file)
        }
    }
    if ($scriptFiles.Count -gt 0) {
        $scriptFiles | Invoke-ScriptAnalyzer -Settings $settings -Severity @('Error', 'Warning') -ErrorAction Stop
    }
    if ($defaultFiles.Count -gt 0) {
        $defaultFiles | Invoke-ScriptAnalyzer -Settings $settings -Severity @('Error', 'Warning', 'Information') -ErrorAction Stop
    }
}

Export-ModuleMember -Function Get-TrackedGitPath, Get-TrackedPowerShellPath, Get-PowerShellStyleFinding, Invoke-PowerShellPolicyLint
