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
                $splitParts = $trimmed -split '(?:\r?\n){2,}', 2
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
                $isMandatory = $false
                foreach ($attr in $paramAst.Attributes) {
                    if ($attr -isnot [System.Management.Automation.Language.AttributeAst]) { continue }
                    if ($attr.TypeName.Name -ne 'Parameter') { continue }
                    $hasPosMandatory = @($attr.PositionalArguments | Where-Object -FilterScript { $_.Extent.Text -eq 'Mandatory' }).Count -gt 0
                    $hasNamedMandatory = @($attr.NamedArguments | Where-Object -FilterScript { $_.ArgumentName -eq 'Mandatory' -and $_.Extent.Text -notmatch '\$false' }).Count -gt 0
                    if ($hasPosMandatory -or $hasNamedMandatory) {
                        $isMandatory = $true
                        break
                    }
                }
                if ($isMandatory) {
                    $names.Add($paramAst.Name.VariablePath.UserPath)
                }
            }
            return $names.ToArray()
        }

        <#
        .SYNOPSIS
        Checks one .EXAMPLE entry for PlatyPS placeholders, undefined mandatory parameter variables, and undisclosed custom -Action blocks.
        .DESCRIPTION
        Parses example PowerShell code and verifies zero {{...}} placeholders, prior assignment of variables passed to mandatory parameters, and illustrative disclosure for logging-only Get-BridgeStatusMonitor -Action blocks.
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
            }
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($Example.Code, [ref]$null, [ref]$parseErrors)
            if ($parseErrors -and $parseErrors.Count -gt 0) {
                $violations.Add("${FunctionName} [M5b] .EXAMPLE code has a syntax error: $($parseErrors[0].Message)")
                return $violations.ToArray()
            }
            $assignedBefore = @{}
            foreach ($assign in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)) {
                if ($assign.Left -is [System.Management.Automation.Language.VariableExpressionAst]) {
                    $varName = $assign.Left.VariablePath.UserPath.ToLowerInvariant()
                    if (-not $assignedBefore.ContainsKey($varName) -or $assign.Extent.StartOffset -lt $assignedBefore[$varName]) {
                        $assignedBefore[$varName] = $assign.Extent.StartOffset
                    }
                }
            }
            $calls = @($ast.FindAll({
                param($n)
                $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $FunctionName
            }, $true))
            foreach ($call in $calls) {
                for ($i = 1; $i -lt $call.CommandElements.Count; $i++) {
                    $el = $call.CommandElements[$i]
                    if ($el -isnot [System.Management.Automation.Language.CommandParameterAst]) { continue }
                    if ($el.ParameterName -notin $MandatoryParams) { continue }
                    $arg = if ($null -ne $el.Argument) { $el.Argument } elseif (($i + 1) -lt $call.CommandElements.Count) { $call.CommandElements[$i + 1] } else { $null }
                    if ($arg -is [System.Management.Automation.Language.VariableExpressionAst]) {
                        $refName = $arg.VariablePath.UserPath.ToLowerInvariant()
                        if (-not $assignedBefore.ContainsKey($refName) -or $assignedBefore[$refName] -ge $call.Extent.StartOffset) {
                            $violations.Add("${FunctionName} [M5b] .EXAMPLE passes undefined variable `$$($arg.VariablePath.UserPath) to mandatory -$($el.ParameterName).")
                        }
                    }
                }
                if ($FunctionName -eq 'Get-BridgeStatusMonitor' -and $call.Extent.Text -match '-Action\b' -and $call.Extent.Text -notmatch 'Update-BridgeStatus') {
                    if ($Example.Remarks -notmatch '(?i)(illustrative|logging-only|does not call Update-BridgeStatus|no-op)') {
                        $violations.Add("${FunctionName} [M5c] Custom -Action .EXAMPLE omits Update-BridgeStatus without disclosing it is logging-only/illustrative.")
                    }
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
        It -Name 'Flags PlatyPS placeholders, undefined mandatory parameter variables, and undisclosed logging-only -Action examples' -Test {
            $placeholderEx = [PSCustomObject]@{ Raw = '{{ Add example code here }}'; Code = ''; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'New-BridgeConfiguration' -Example $placeholderEx) | Should -Match -RegularExpression '\[M5a\]'

            $undefVarEx = [PSCustomObject]@{ Raw = "Get-BridgePreviousStatus -InputFile 'a.json' -Configuration `$Config"; Code = "Get-BridgePreviousStatus -InputFile 'a.json' -Configuration `$Config"; Remarks = '' }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgePreviousStatus' -Example $undefVarEx -MandatoryParams @('InputFile', 'Configuration')) | Should -Match -RegularExpression '\[M5b\]'

            $undisclosedAction = [PSCustomObject]@{
                Raw     = "`$config = New-BridgeConfiguration`nGet-BridgeStatusMonitor -Configuration `$config -OutputFile 'a.json' -Action { Write-Verbose 'hi' }"
                Code    = "`$config = New-BridgeConfiguration`nGet-BridgeStatusMonitor -Configuration `$config -OutputFile 'a.json' -Action { Write-Verbose 'hi' }"
                Remarks = ''
            }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgeStatusMonitor' -Example $undisclosedAction -MandatoryParams @('Configuration', 'OutputFile')) | Should -Match -RegularExpression '\[M5c\]'

            $docWithPlaceholder = "## EXAMPLES`n### Example 1`n{{ Add example code here }}`n## PARAMETERS"
            @(Get-CmdletDocExampleViolation -MarkdownContent $docWithPlaceholder -FileName 'Sample.md') | Should -Match -RegularExpression '\[M5a\]'
        }

        It -Name 'Accepts self-contained examples with initialized mandatory variables and disclosed custom actions' -Test {
            $validAction = [PSCustomObject]@{
                Raw     = "`$config = New-BridgeConfiguration`nGet-BridgeStatusMonitor -Configuration `$config -OutputFile 'a.json' -Action { Write-Verbose 'hi' }`n`nIllustrative logging-only example."
                Code    = "`$config = New-BridgeConfiguration`nGet-BridgeStatusMonitor -Configuration `$config -OutputFile 'a.json' -Action { Write-Verbose 'hi' }"
                Remarks = 'Illustrative logging-only example.'
            }
            @(Get-SingleExampleViolation -FunctionName 'Get-BridgeStatusMonitor' -Example $validAction -MandatoryParams @('Configuration', 'OutputFile')) | Should -BeNullOrEmpty
        }
    }
}
