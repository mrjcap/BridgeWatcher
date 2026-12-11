using namespace System.Management.Automation.Language

Describe -Name 'URL Redaction Choke-Point Guardrail (M4)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../../BridgeWatcher/BridgeWatcher.psd1') -Force
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath
        $script:SinkCommands = @('Write-BridgeLog', 'Write-BridgeLogSafe', 'Write-Warning', 'Write-Error')
        $script:RawUrlVariablePattern = '\$(?:\{)?(?:ImageSrc|ApiUrl|Uri|ImageUrl)\b|\$_\.src\b'

        <#
        .SYNOPSIS
        Finds ad-hoc inline URL userinfo-stripping regex replacements outside Get-BridgeSanitizedDisplayUrl.
        .DESCRIPTION
        Scans BinaryExpressionAst -replace/-creplace/-ireplace nodes whose regex pattern strips URL credentials or scheme userinfo instead of calling Get-BridgeSanitizedDisplayUrl.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-AdHocUrlRedactionRegexViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $replaces = @($Ast.FindAll({
                param($n)
                $n -is [BinaryExpressionAst] -and
                $n.Operator -in @([TokenKind]::Replace, [TokenKind]::Creplace, [TokenKind]::Ireplace)
            }, $true))
            foreach ($expr in $replaces) {
                $patternNode = if ($expr.Right -is [ArrayLiteralAst] -and $expr.Right.Elements.Count -gt 0) {
                    $expr.Right.Elements[0]
                } else {
                    $expr.Right
                }
                $patternText = $patternNode.Extent.Text
                $isUserInfoRegex = ($patternText -match '://.*@') -or ($patternText -match '\[\^[^\]]*@[^\]]*\]\+?@')
                if ($isUserInfoRegex) {
                    $violations.Add("${Path}:$($expr.Extent.StartLineNumber) [M4a] Ad-hoc inline URL redaction regex detected; route through Get-BridgeSanitizedDisplayUrl.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Resolves the latest assignment text for a splatted variable before a sink command offset.
        .DESCRIPTION
        Searches assignments in the enclosing function or script AST prior to CommandOffset and returns the latest assignment right-hand text for SplatName.
        .PARAMETER SplatName
        Name of the splatted variable without leading prefix.
        .PARAMETER CommandOffset
        Source start offset of the sink command.
        .PARAMETER ScopeAst
        Enclosing function or script AST.
        #>
        function Get-LatestSplatAssignmentText {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][int]$CommandOffset,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $assignments = @($ScopeAst.FindAll({ param($n) $n -is [AssignmentStatementAst] }, $true) |
                Sort-Object -Property { $_.Extent.StartOffset })
            $latest = ''
            foreach ($assign in $assignments) {
                if ($assign.Extent.StartOffset -ge $CommandOffset) { break }
                if ($assign.Left -is [VariableExpressionAst] -and $assign.Left.VariablePath.UserPath -eq $SplatName) {
                    $latest = $assign.Right.Extent.Text
                }
            }
            return $latest
        }

        <#
        .SYNOPSIS
        Finds diagnostic sinks interpolating raw untrusted URL variables without Get-BridgeSanitizedDisplayUrl.
        .DESCRIPTION
        Inspects logging, warning, error, throw, and ErrorRecord construction sites (including splatted log messages) in module code for raw URL variable interpolation.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-RawUrlDiagnosticSinkViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $commands = @($Ast.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -in $script:SinkCommands
            }, $true))
            foreach ($cmd in $commands) {
                $scope = $cmd.Parent
                while ($null -ne $scope -and $scope -isnot [FunctionDefinitionAst]) { $scope = $scope.Parent }
                if ($null -eq $scope) { $scope = $Ast }
                $parts = [System.Collections.Generic.List[string]]::new()
                $parts.Add($cmd.Extent.Text)
                foreach ($el in $cmd.CommandElements) {
                    if ($el -is [VariableExpressionAst] -and $el.Splatted) {
                        $parts.Add((Get-LatestSplatAssignmentText -SplatName $el.VariablePath.UserPath -CommandOffset $cmd.Extent.StartOffset -ScopeAst $scope))
                    }
                }
                $combined = $parts -join "`n"
                if ($combined -match $script:RawUrlVariablePattern -and $combined -notmatch 'Get-BridgeSanitizedDisplayUrl') {
                    $violations.Add("${Path}:$($cmd.Extent.StartLineNumber) [M4b] $($cmd.GetCommandName()) interpolates a raw URL variable without Get-BridgeSanitizedDisplayUrl.")
                }
            }
            $throws = @($Ast.FindAll({ param($n) $n -is [ThrowStatementAst] }, $true))
            foreach ($thr in $throws) {
                $text = $thr.Extent.Text
                if ($text -match $script:RawUrlVariablePattern -and $text -notmatch 'Get-BridgeSanitizedDisplayUrl') {
                    $violations.Add("${Path}:$($thr.Extent.StartLineNumber) [M4b] throw statement interpolates a raw URL variable without Get-BridgeSanitizedDisplayUrl.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Runs all M4 URL redaction AST checks against one source text.
        .DESCRIPTION
        Combines inline ad-hoc regex detection (M4a) and raw URL sink detection (M4b).
        .PARAMETER Source
        PowerShell source text to analyze.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-UrlRedactionViolation {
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
            $results = [System.Collections.Generic.List[string]]::new()
            foreach ($v in @(Get-AdHocUrlRedactionRegexViolation -Ast $ast -Path $Path)) { $results.Add($v) }
            foreach ($v in @(Get-RawUrlDiagnosticSinkViolation -Ast $ast -Path $Path)) { $results.Add($v) }
            return $results.ToArray()
        }
    }

    Context -Name 'Codebase Compliance' -Fixture {
        It -Name 'Enforces Get-BridgeSanitizedDisplayUrl as the single redaction choke point across tracked BridgeWatcher files' -Test {
            $tracked = @(Get-TrackedPowerShellPath -RepositoryRoot $script:RepoRoot | Where-Object -FilterScript {
                $_ -match '^BridgeWatcher/.*\.ps1$'
            })
            $tracked.Count | Should -BeGreaterThan -ExpectedValue 0

            $allViolations = [System.Collections.Generic.List[string]]::new()
            foreach ($relPath in $tracked) {
                $fullPath = Join-Path -Path $script:RepoRoot -ChildPath $relPath
                $source = Get-Content -LiteralPath $fullPath -Raw -Encoding utf8
                foreach ($v in @(Get-UrlRedactionViolation -Source $source -Path $relPath)) {
                    $allViolations.Add($v)
                }
            }
            if ($allViolations.Count -gt 0) {
                throw ($allViolations -join [Environment]::NewLine)
            }
        }

        It -Name 'Sanitizes scheme-qualified, scheme-relative, opaque, query-with-at, and malformed URIs via Get-BridgeSanitizedDisplayUrl' -Test {
            InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                $base = 'https://www.topvision.gr/dioriga'
                $cred = 'acct' + ':' + 'tok123'
                Get-BridgeSanitizedDisplayUrl -Url "https://$cred@example.invalid/bridge.png?token=abc@SECRET#frag" -BaseUrl $base |
                    Should -BeExactly -ExpectedValue 'https://example.invalid/bridge.png'
                Get-BridgeSanitizedDisplayUrl -Url "//$cred@example.invalid/bridge.png?q=1#f" -BaseUrl $base |
                    Should -BeExactly -ExpectedValue 'https://example.invalid/bridge.png'
                Get-BridgeSanitizedDisplayUrl -Url "mailto:$cred@example.invalid?subject=secret" -BaseUrl $base |
                    Should -BeExactly -ExpectedValue 'mailto:example.invalid'
                Get-BridgeSanitizedDisplayUrl -Url 'data:text/plain;base64,SECRET' -BaseUrl $base |
                    Should -BeExactly -ExpectedValue 'data:<redacted>'
                Get-BridgeSanitizedDisplayUrl -Url "//$cred@[::1" -BaseUrl $base |
                    Should -BeExactly -ExpectedValue '<unparseable-uri>'
            }
        }
    }

    Context -Name 'Rule Checker Adversarial Verification' -Fixture {
        It -Name 'Flags inline userinfo regexes and raw URL interpolation in logs, splatted logs, warnings, and throws' -Test {
            $inlineRegex = '$clean = $raw -replace "^https?://[^/@]+@", "https://"'
            @(Get-UrlRedactionViolation -Source $inlineRegex -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4a\]'

            $rawWarn = 'Write-Warning -Message "Failed to fetch $ImageSrc"'
            @(Get-UrlRedactionViolation -Source $rawWarn -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $splattedLog = @'
$logSplat = @{
    Stage   = 'Error'
    Message = "Failed $ImageSrc"
}
Write-BridgeLogSafe @logSplat -Configuration $Configuration
'@
            @(Get-UrlRedactionViolation -Source $splattedLog -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $rawThrow = 'throw "Rejected $ImageUrl"'
            @(Get-UrlRedactionViolation -Source $rawThrow -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'
        }

        It -Name 'Accepts diagnostic messages routed through Get-BridgeSanitizedDisplayUrl' -Test {
            $safe = @'
$safeUrl = Get-BridgeSanitizedDisplayUrl -Url $ImageSrc -BaseUrl $BaseUrl
Write-Warning -Message "Failed to fetch $safeUrl"
'@
            @(Get-UrlRedactionViolation -Source $safe -Path 'BridgeWatcher/Private/Sample.ps1') | Should -BeNullOrEmpty
        }
    }
}
