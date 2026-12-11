using namespace System.Management.Automation.Language

Describe -Name 'URL Redaction Choke-Point Guardrail (M4)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../../BridgeWatcher/BridgeWatcher.psd1') -Force
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath
        $script:SinkCommands = @('Write-BridgeLog', 'Write-BridgeLogSafe', 'Write-Warning', 'Write-Error')
        $script:RawUrlVariableNames = @('ImageSrc', 'ApiUrl', 'Uri', 'ImageUrl')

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
        Tests whether an AST node sits inside an invocation of Get-BridgeSanitizedDisplayUrl.
        .DESCRIPTION
        Walks Parent pointers from Candidate up to RootAst and returns true only when an enclosing CommandAst invokes Get-BridgeSanitizedDisplayUrl (including module-qualified calls).
        .PARAMETER Candidate
        The raw URL variable or member AST node.
        .PARAMETER RootAst
        Boundary AST stopping parent traversal.
        #>
        function Test-NodeInsideUrlSanitizerCall {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Candidate,
                [Parameter(Mandatory)][Ast]$RootAst
            )
            $cursor = $Candidate.Parent
            while ($null -ne $cursor -and $cursor -ne $RootAst) {
                if ($cursor -is [CommandAst]) {
                    $cmdName = $cursor.GetCommandName()
                    if ($null -ne $cmdName -and ($cmdName -replace '^[^\\]+\\', '') -eq 'Get-BridgeSanitizedDisplayUrl') {
                        return $true
                    }
                }
                $cursor = $cursor.Parent
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether an AST subtree contains any raw untrusted URL variable outside Get-BridgeSanitizedDisplayUrl.
        .DESCRIPTION
        Inspects each VariableExpressionAst ($ImageSrc, $ApiUrl, $Uri, $ImageUrl) and $_.src MemberExpressionAst independently so unrelated sanitizer-name strings or sibling sanitizer calls cannot hide an unsanitized raw URL.
        .PARAMETER Node
        AST subtree to inspect.
        #>
        function Test-AstContainsUnsanitizedRawUrl {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter()][AllowNull()][Ast]$Node
            )
            if ($null -eq $Node) { return $false }
            $rawVars = @($Node.FindAll({
                param($n)
                $n -is [VariableExpressionAst] -and $n.VariablePath.UserPath -in $script:RawUrlVariableNames
            }, $true))
            foreach ($rv in $rawVars) {
                if (-not (Test-NodeInsideUrlSanitizerCall -Candidate $rv -RootAst $Node)) {
                    return $true
                }
            }
            $srcMembers = @($Node.FindAll({
                param($n)
                $n -is [MemberExpressionAst] -and
                $n.Expression -is [VariableExpressionAst] -and
                $n.Expression.VariablePath.UserPath -eq '_' -and
                $n.Member -is [StringConstantExpressionAst] -and
                $n.Member.Value -eq 'src'
            }, $true))
            foreach ($sm in $srcMembers) {
                if (-not (Test-NodeInsideUrlSanitizerCall -Candidate $sm -RootAst $Node)) {
                    return $true
                }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Returns assignments directly inside ScopeAst, excluding nested FunctionDefinitionAst bodies.
        .DESCRIPTION
        Ensures assignments inside unrelated nested functions cannot overwrite outer splat tracking.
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
        Returns true only when the assignment is not inside a conditional branch (if, switch, loop, catch) that excludes CommandOffset.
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
        Tests whether an assignment targets a member or index entry of SplatName.
        .DESCRIPTION
        Matches both $s.Message and $s['Message'] style mutations on SplatName.
        .PARAMETER LeftAst
        Left-hand AST of an assignment.
        .PARAMETER SplatName
        Splat variable name without leading prefix.
        #>
        function Test-IsSplatEntryTarget {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$LeftAst,
                [Parameter(Mandatory)][string]$SplatName
            )
            if ($LeftAst -is [MemberExpressionAst] -and $LeftAst.Expression -is [VariableExpressionAst]) {
                return ($LeftAst.Expression.VariablePath.UserPath -eq $SplatName)
            }
            if ($LeftAst -is [IndexExpressionAst] -and $LeftAst.Target -is [VariableExpressionAst]) {
                return ($LeftAst.Target.VariablePath.UserPath -eq $SplatName)
            }
            return $false
        }

        <#
        .SYNOPSIS
        Checks whether a splatted hashtable variable carries an unsanitized raw URL before CommandOffset.
        .DESCRIPTION
        Tracks local-scope initializers and member or indexed mutations preceding CommandOffset, allowing only unconditional whole-splat '=' reassignments without self-merge to clear prior raw URL taint.
        .PARAMETER SplatName
        Name of the splatted variable without leading prefix.
        .PARAMETER CommandOffset
        Source start offset of the sink command.
        .PARAMETER ScopeAst
        Enclosing function or script AST.
        #>
        function Test-SplatCarriesUnsanitizedUrl {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][int]$CommandOffset,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $assigns = @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)
            $carriesRaw = $false
            foreach ($a in $assigns) {
                if ($a.Extent.StartOffset -ge $CommandOffset) { break }
                $unconditional = Test-AssignmentUnconditionalBeforeCall -Assignment $a -CommandOffset $CommandOffset -ScopeAst $ScopeAst
                if ($a.Left -is [VariableExpressionAst] -and $a.Left.VariablePath.UserPath -eq $SplatName) {
                    $rhsRaw = Test-AstContainsUnsanitizedRawUrl -Node $a.Right
                    $selfMerged = @($a.Right.FindAll({ param($n) $n -is [VariableExpressionAst] }, $true) |
                        Where-Object -FilterScript { $_.VariablePath.UserPath -eq $SplatName }).Count -gt 0
                    if ($rhsRaw) {
                        $carriesRaw = $true
                    } elseif ($a.Operator -eq [TokenKind]::Equals -and $unconditional -and -not $selfMerged) {
                        $carriesRaw = $false
                    }
                    continue
                }
                if ((Test-IsSplatEntryTarget -LeftAst $a.Left -SplatName $SplatName) -and (Test-AstContainsUnsanitizedRawUrl -Node $a.Right)) {
                    $carriesRaw = $true
                }
            }
            return $carriesRaw
        }

        <#
        .SYNOPSIS
        Checks whether a sink CommandAst passes an unsanitized raw URL directly or through a splat.
        .DESCRIPTION
        Evaluates direct raw URL tokens in the command and inspects any splatted hashtable variables in the enclosing function or script scope.
        .PARAMETER Command
        Sink CommandAst to inspect.
        .PARAMETER RootAst
        Root AST of the file under inspection.
        #>
        function Test-SinkCommandHasRawUrl {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command,
                [Parameter(Mandatory)][Ast]$RootAst
            )
            if (Test-AstContainsUnsanitizedRawUrl -Node $Command) { return $true }
            $scope = $Command.Parent
            while ($null -ne $scope -and $scope -isnot [FunctionDefinitionAst]) { $scope = $scope.Parent }
            if ($null -eq $scope) { $scope = $RootAst }
            foreach ($el in $Command.CommandElements) {
                if ($el -is [VariableExpressionAst] -and $el.Splatted -and
                    (Test-SplatCarriesUnsanitizedUrl -SplatName $el.VariablePath.UserPath -CommandOffset $Command.Extent.StartOffset -ScopeAst $scope)) {
                    return $true
                }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Finds ErrorRecord construction sites (::new and New-Object) interpolating raw URL variables.
        .DESCRIPTION
        Inspects static ErrorRecord::new calls and New-Object ErrorRecord calls for unsanitized raw URL references.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-ErrorRecordRawUrlViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $errorCtors = @($Ast.FindAll({
                param($n)
                $n -is [InvokeMemberExpressionAst] -and
                $n.Member -is [StringConstantExpressionAst] -and
                $n.Member.Value -eq 'new' -and
                $n.Expression -is [TypeExpressionAst] -and
                $n.Expression.TypeName.FullName -match '(^|\.)ErrorRecord$'
            }, $true))
            foreach ($ctor in $errorCtors) {
                if (Test-AstContainsUnsanitizedRawUrl -Node $ctor) {
                    $violations.Add("${Path}:$($ctor.Extent.StartLineNumber) [M4b] ErrorRecord construction interpolates a raw URL variable without Get-BridgeSanitizedDisplayUrl.")
                }
            }
            $newObjects = @($Ast.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -eq 'New-Object' -and $n.Extent.Text -match '(^|[^A-Za-z0-9_])ErrorRecord\b'
            }, $true))
            foreach ($obj in $newObjects) {
                if (Test-AstContainsUnsanitizedRawUrl -Node $obj) {
                    $violations.Add("${Path}:$($obj.Extent.StartLineNumber) [M4b] New-Object ErrorRecord interpolates a raw URL variable without Get-BridgeSanitizedDisplayUrl.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Finds diagnostic sinks interpolating raw untrusted URL variables without Get-BridgeSanitizedDisplayUrl.
        .DESCRIPTION
        Inspects logging, warning, error, throw, and ErrorRecord construction sites (including splatted log messages and member/indexed mutations) for raw URL variables outside Get-BridgeSanitizedDisplayUrl.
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
                if (Test-SinkCommandHasRawUrl -Command $cmd -RootAst $Ast) {
                    $violations.Add("${Path}:$($cmd.Extent.StartLineNumber) [M4b] $($cmd.GetCommandName()) interpolates a raw URL variable without Get-BridgeSanitizedDisplayUrl.")
                }
            }
            $throws = @($Ast.FindAll({ param($n) $n -is [ThrowStatementAst] }, $true))
            foreach ($thr in $throws) {
                if (Test-AstContainsUnsanitizedRawUrl -Node $thr) {
                    $violations.Add("${Path}:$($thr.Extent.StartLineNumber) [M4b] throw statement interpolates a raw URL variable without Get-BridgeSanitizedDisplayUrl.")
                }
            }
            foreach ($v in @(Get-ErrorRecordRawUrlViolation -Ast $Ast -Path $Path)) {
                $violations.Add($v)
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
        It -Name 'Flags inline regexes, raw logs, splatted mutations, nested-function shadows, ErrorRecord constructors, sibling raw URLs, and sanitizer-name spoofing' -Test {
            $inlineRegex = '$clean = $raw -replace "^https?://[^/@]+@", "https://"'
            @(Get-UrlRedactionViolation -Source $inlineRegex -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4a\]'

            $rawWarn = 'Write-Warning -Message "Failed to fetch $ImageSrc"'
            @(Get-UrlRedactionViolation -Source $rawWarn -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $spoofedName = 'Write-Warning -Message "Get-BridgeSanitizedDisplayUrl $ImageSrc"'
            @(Get-UrlRedactionViolation -Source $spoofedName -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $siblingRaw = 'Write-Warning -Message "Safe $(Get-BridgeSanitizedDisplayUrl -Url $ImageSrc -BaseUrl $BaseUrl) raw $ApiUrl"'
            @(Get-UrlRedactionViolation -Source $siblingRaw -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $nestedShadow = @'
$s = @{ Message = "Failed $ImageSrc" }
function Invoke-Unrelated { $s = @{ Message = 'ok' } }
Write-Warning @s
'@
            @(Get-UrlRedactionViolation -Source $nestedShadow -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $mutatedSplat = @'
$s = @{ Message = 'ok' }
$s.Message = "Failed $ImageSrc"
Write-Warning @s
'@
            @(Get-UrlRedactionViolation -Source $mutatedSplat -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $indexedMutatedSplat = @'
$s = @{ Message = 'ok' }
$s['Message'] = "Failed $ImageSrc"
Write-Warning @s
'@
            @(Get-UrlRedactionViolation -Source $indexedMutatedSplat -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $conditionalClearSplat = @'
$s = @{ Message = "Failed $ImageSrc" }
if ($false) { $s = @{ Message = 'ok' } }
Write-Warning @s
'@
            @(Get-UrlRedactionViolation -Source $conditionalClearSplat -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $errorRecordRaw = @'
$r = [System.Management.Automation.ErrorRecord]::new(
    [System.Exception]::new("Failed $ImageSrc"), 'id', 0, $null
)
Write-Error -ErrorRecord $r
'@
            @(Get-UrlRedactionViolation -Source $errorRecordRaw -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $rawThrow = 'throw "Rejected $ImageUrl"'
            @(Get-UrlRedactionViolation -Source $rawThrow -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'
        }

        It -Name 'Accepts diagnostic messages and clean splats routed through Get-BridgeSanitizedDisplayUrl' -Test {
            $safe = @'
$safeUrl = Get-BridgeSanitizedDisplayUrl -Url $ImageSrc -BaseUrl $BaseUrl
Write-Warning -Message "Failed to fetch $safeUrl"
Write-Warning -Message "Direct $(Get-BridgeSanitizedDisplayUrl -Url $ImageSrc -BaseUrl $BaseUrl)"
$s = @{ Message = 'ok' }
$s.Message = "Safe $safeUrl"
Write-Warning @s
'@
            @(Get-UrlRedactionViolation -Source $safe -Path 'BridgeWatcher/Private/Sample.ps1') | Should -BeNullOrEmpty
        }
    }
}
