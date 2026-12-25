using namespace System.Management.Automation.Language

Describe -Name 'URL Redaction Choke-Point Guardrail (M4)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'ReviewAstHelpers.psm1') -Force
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../../BridgeWatcher/BridgeWatcher.psd1') -Force
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath
        $script:SinkCommands = @('Write-BridgeLog', 'Write-BridgeLogSafe', 'Write-Warning', 'Write-Error')
        $script:RawUrlVariableNames = @('ImageSrc', 'ApiUrl', 'Uri', 'ImageUrl', 'entryImageUrl', 'currUrl', 'prevUrl')

        <#
        .SYNOPSIS
        Finds ad-hoc inline URL userinfo-stripping regex replacements outside Get-BridgeSanitizedDisplayUrl.
        .DESCRIPTION
        Checks the pattern operand of replacement operators and static Regex.Replace calls, not the replacement text.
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
                if ($n -is [InvokeMemberExpressionAst]) {
                    return $n.Static -and $n.Expression -is [TypeExpressionAst] -and
                        $n.Expression.TypeName.FullName -in @('regex', 'System.Text.RegularExpressions.Regex') -and
                        $n.Member.Value -eq 'Replace' -and $n.Arguments.Count -ge 3
                }
                $n -is [BinaryExpressionAst] -and
                $n.Operator -in @([TokenKind]::Replace, [TokenKind]::Creplace, [TokenKind]::Ireplace)
            }, $true))
            foreach ($expr in $replaces) {
                $patternNode = if ($expr -is [InvokeMemberExpressionAst]) {
                    $expr.Arguments[1]
                } elseif ($expr.Right -is [ArrayLiteralAst] -and $expr.Right.Elements.Count -gt 0) {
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
        Normalizes scope qualifiers on VariableExpressionAst ($ImageSrc, $local:ImageSrc, $ApiUrl, $Uri, $ImageUrl) and inspects $_.src MemberExpressionAst nodes independently so unrelated sanitizer-name strings or sibling sanitizer calls cannot hide an unsanitized raw URL.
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
                $n -is [VariableExpressionAst] -and
                (Get-UnqualifiedVariableName -UserPath $n.VariablePath.UserPath) -in $script:RawUrlVariableNames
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
        Tests whether an assignment targets a member or index entry of SplatIdentity.
        .DESCRIPTION
        Matches both $s.Message and $s['Message'] style mutations preserving scope identity.
        .PARAMETER LeftAst
        Left-hand AST of an assignment.
        .PARAMETER SplatIdentity
        Canonical scope-preserving splat identifier.
        #>
        function Test-IsSplatEntryTarget {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$LeftAst,
                [Parameter(Mandatory)][string]$SplatIdentity
            )
            if ($LeftAst -is [MemberExpressionAst] -and $LeftAst.Expression -is [VariableExpressionAst]) {
                return ((Get-CanonicalSplatIdentity -Variable $LeftAst.Expression) -eq $SplatIdentity)
            }
            if ($LeftAst -is [IndexExpressionAst] -and $LeftAst.Target -is [VariableExpressionAst]) {
                return ((Get-CanonicalSplatIdentity -Variable $LeftAst.Target) -eq $SplatIdentity)
            }
            return $false
        }

        <#
        .SYNOPSIS
        Checks whether a directly invoked block reads a raw splat from its caller.
        .DESCRIPTION
        Follows only immediate call-operator blocks. Parameters shadow the caller's binding.
        .PARAMETER SplatIdentity
        Name of the splat at the sink.
        .PARAMETER ScopeAst
        Scope containing the sink.
        .PARAMETER RootAst
        Root script containing the invocation.
        #>
        function Test-InheritedRawUrlSplat {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$SplatIdentity,
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [Parameter(Mandatory)][Ast]$RootAst
            )
            if ($ScopeAst -isnot [ScriptBlockExpressionAst] -or $ScopeAst.Parent -isnot [CommandAst] -or
                $ScopeAst.Parent.InvocationOperator -ne [TokenKind]::Ampersand -or $ScopeAst.Parent.CommandElements[0] -ne $ScopeAst) {
                return $false
            }
            if (Test-ScopeDeclaresParameter -ScopeAst $ScopeAst -SplatIdentity $SplatIdentity) { return $false }
            $parent = Get-EnclosingExecutionScope -Node $ScopeAst -RootAst $RootAst
            return (Test-SplatCarriesUnsanitizedUrl -SplatIdentity $SplatIdentity -CommandNode $ScopeAst -ScopeAst $parent -RootAst $RootAst -ForChild)
        }

        <#
        .SYNOPSIS
        Checks whether a splatted hashtable variable carries an unsanitized raw URL at CommandNode.
        .DESCRIPTION
        Tracks local-scope initializers and member or indexed mutations preceding CommandNode while preserving scope identity (local vs global:/script:) and allowing only dominating whole-splat '=' reassignments without self-merge to clear prior raw URL taint.
        .PARAMETER SplatIdentity
        Canonical scope-preserving splat identifier.
        .PARAMETER CommandNode
        Sink CommandAst being inspected.
        .PARAMETER ScopeAst
        Enclosing function, scriptblock, or script AST.
        .PARAMETER RootAst
        Root script used to resolve parent execution scopes.
        .PARAMETER ForChild
        Exclude private caller assignments when seeding a child scope.
        #>
        function Test-SplatCarriesUnsanitizedUrl {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$SplatIdentity,
                [Parameter(Mandatory)][Ast]$CommandNode,
                [Parameter(Mandatory)][Ast]$ScopeAst,
                [Parameter(Mandatory)][Ast]$RootAst,
                [switch]$ForChild
            )
            $assigns = @(Get-LocalScopeAssignment -ScopeAst $ScopeAst -ForChild:$ForChild)
            $carriesRaw = Test-InheritedRawUrlSplat -SplatIdentity $SplatIdentity -ScopeAst $ScopeAst -RootAst $RootAst
            foreach ($a in $assigns) {
                if ($a.Extent.StartOffset -ge $CommandNode.Extent.StartOffset) { break }
                $dominates = Test-StatementDominatesCommand -StatementNode $a -CommandNode $CommandNode -ScopeAst $ScopeAst
                if ($a.Left -is [VariableExpressionAst] -and (Get-CanonicalSplatIdentity -Variable $a.Left) -eq $SplatIdentity) {
                    $rhsRaw = Test-AstContainsUnsanitizedRawUrl -Node $a.Right
                    $selfMerged = @($a.Right.FindAll({ param($n) $n -is [VariableExpressionAst] }, $true) |
                        Where-Object -FilterScript { (Get-CanonicalSplatIdentity -Variable $_) -eq $SplatIdentity }).Count -gt 0
                    if ($rhsRaw) {
                        $carriesRaw = $true
                    } elseif ($a.Operator -eq [TokenKind]::Equals -and $dominates -and -not $selfMerged) {
                        $carriesRaw = $false
                    }
                    continue
                }
                if ((Test-IsSplatEntryTarget -LeftAst $a.Left -SplatIdentity $SplatIdentity) -and (Test-AstContainsUnsanitizedRawUrl -Node $a.Right)) {
                    $carriesRaw = $true
                }
            }
            return $carriesRaw
        }

        <#
        .SYNOPSIS
        Checks whether a sink CommandAst passes an unsanitized raw URL directly or through a splat.
        .DESCRIPTION
        Evaluates direct raw URL tokens in the command and inspects any splatted hashtable variables in the command's own enclosing function or scriptblock scope.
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
            $scope = Get-EnclosingExecutionScope -Node $Command -RootAst $RootAst
            foreach ($el in $Command.CommandElements) {
                if ($el -is [VariableExpressionAst] -and $el.Splatted) {
                    $identity = Get-CanonicalSplatIdentity -Variable $el
                    if (Test-SplatCarriesUnsanitizedUrl -SplatIdentity $identity -CommandNode $Command -ScopeAst $scope -RootAst $RootAst) {
                        return $true
                    }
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
                $_ -match '(?s)^BridgeWatcher/.*\.ps(m)?1$'
            })
            $tracked.Count | Should -BeGreaterThan -ExpectedValue 0
            $tracked | Should -Contain -ExpectedValue 'BridgeWatcher/BridgeWatcher.psm1'

            $allViolations = [System.Collections.Generic.List[string]]::new()
            foreach ($relPath in $tracked) {
                $source = Get-ReviewFileContent -RepositoryRoot $script:RepoRoot -RelativePath $relPath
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
        It -Name 'Keeps tabbed and bracketed script names in the Git inventory' -Test {
            $repo = Join-Path -Path $TestDrive -ChildPath 'inventory'
            git init --quiet "$repo"
            $LASTEXITCODE | Should -Be -ExpectedValue 0
            $blob = 'fixture' | git -C "$repo" hash-object -w --stdin
            $LASTEXITCODE | Should -Be -ExpectedValue 0
            $name = "BridgeWatcher/Private/a`tb[1].ps1"
            git -C "$repo" -c core.protectNTFS=false update-index --add --cacheinfo "100644,$blob,$name"
            $LASTEXITCODE | Should -Be -ExpectedValue 0
            $paths = @(Get-TrackedPowerShellPath -RepositoryRoot $repo)
            $paths.Count | Should -Be -ExpectedValue 1
            $paths[0] | Should -BeExactly -ExpectedValue $name
        }

        It -Name 'Checks static regex replacements: <Case>' -ForEach @(
            @{ Case = 'inline credentials'; Code = '[regex]::Replace($ImageSrc, "://[^/?#@]+@", "://")'; Count = 1 }
            @{ Case = 'full type'; Code = '[System.Text.RegularExpressions.Regex]::Replace($Uri, "://[^@]+@", "://")'; Count = 1 }
            @{ Case = 'sanitizer callback'; Code = '[regex]::Replace($msg, "https?://\S+", { param($m) Get-BridgeSanitizedDisplayUrl -Url $m.Value -BaseUrl $base })'; Count = 0 }
            @{ Case = 'unrelated replacement'; Code = '[regex]::Replace($text, "a", "://x@")'; Count = 0 }
        ) -Test {
            $issues = @(Get-UrlRedactionViolation -Source $Code -Path 'BridgeWatcher/Private/Sample.ps1')
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M4a\]' }
        }

        It -Name 'Resolves diagnostic splats for <Case>' -ForEach @(
            @{ Case = 'current image'; Code = '$logSplat = @{}; $logSplat.Message = "new $currUrl"; Write-BridgeLogSafe @logSplat'; Count = 1 }
            @{ Case = 'previous image'; Code = '$logSplat = @{}; $logSplat.Message = "old $prevUrl"; Write-BridgeLogSafe @logSplat'; Count = 1 }
            @{ Case = 'sanitized image'; Code = '$logSplat = @{}; $logSplat.Message = Get-BridgeSanitizedDisplayUrl -Url $currUrl -BaseUrl $base; Write-BridgeLogSafe @logSplat'; Count = 0 }
            @{ Case = 'script binding'; Code = '$script:s = @{ Message = $ImageSrc }; Write-Warning @s'; Count = 1 }
            @{ Case = 'private local'; Code = 'function F { $private:s = @{ Message = $ImageSrc }; Write-Warning @s }; F'; Count = 1 }
            @{ Case = 'child inherits'; Code = '$s = @{ Message = $ImageSrc }; & { Write-Warning @s }'; Count = 1 }
            @{ Case = 'local replacement'; Code = '$s = @{ Message = $ImageSrc }; & { $s = @{ Message = "ok" }; Write-Warning @s }'; Count = 0 }
            @{ Case = 'private parent'; Code = '$private:s = @{ Message = $ImageSrc }; & { Write-Warning @s }'; Count = 0 }
            @{ Case = 'child parameter'; Code = '$s = @{ Message = $ImageSrc }; & { param($s) Write-Warning @s } @{ Message = "ok" }'; Count = 0 }
            @{ Case = 'dot source exits'; Code = '$s = @{ Message = $ImageSrc }; . { return; $s = @{ Message = "ok" } }; Write-Warning @s'; Count = 1 }
            @{ Case = 'dot source replaces'; Code = '$s = @{ Message = $ImageSrc }; . { $s = @{ Message = "ok" } }; Write-Warning @s'; Count = 0 }
        ) -Test {
            $issues = @(Get-UrlRedactionViolation -Source $Code -Path 'BridgeWatcher/Private/Sample.ps1')
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M4b\]' }
        }

        It -Name 'Flags inline regexes, scoped and raw logs, splat mutations, deferred scriptblocks, try-body clears, opposite-branch clears, ErrorRecord constructors, sibling raw URLs, and sanitizer-name spoofing' -Test {
            $inlineRegex = '$clean = $raw -replace "^https?://[^/@]+@", "https://"'
            @(Get-UrlRedactionViolation -Source $inlineRegex -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4a\]'

            $rawWarn = 'Write-Warning -Message "Failed to fetch $ImageSrc"'
            @(Get-UrlRedactionViolation -Source $rawWarn -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $scopedWarn = 'Write-Warning -Message "Failed to fetch $local:ImageSrc"'
            @(Get-UrlRedactionViolation -Source $scopedWarn -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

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

            $deferredBlock = @'
$s = @{ Message = "Failed $ImageSrc" }
$deferred = { $s = @{ Message = 'ok' } }
Write-Warning @s
'@
            @(Get-UrlRedactionViolation -Source $deferredBlock -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $tryBodyClear = @'
$s = @{ Message = "Failed $ImageSrc" }
try {
    throw 'fail'
    $s = @{ Message = 'ok' }
} catch {}
Write-Warning @s
'@
            @(Get-UrlRedactionViolation -Source $tryBodyClear -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $oppositeBranchClear = @'
$s = @{ Message = "Failed $ImageSrc" }
if ($false) {
    $s = @{ Message = 'ok' }
} else {
    Write-Warning @s
}
'@
            @(Get-UrlRedactionViolation -Source $oppositeBranchClear -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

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

            $errorRecordRaw = @'
$r = [System.Management.Automation.ErrorRecord]::new(
    [System.Exception]::new("Failed $ImageSrc"), 'id', 0, $null
)
Write-Error -ErrorRecord $r
'@
            @(Get-UrlRedactionViolation -Source $errorRecordRaw -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $rawThrow = 'throw "Rejected $ImageUrl"'
            @(Get-UrlRedactionViolation -Source $rawThrow -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $scopedOverwrite = @'
function Emit-Sample {
    $s = @{ Message = "Failed $ImageSrc" }
    $script:s = @{ Message = 'ok' }
    Write-Warning @s
}
Emit-Sample
'@
            @(Get-UrlRedactionViolation -Source $scopedOverwrite -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $scriptBlockSplat = @'
& {
    $s = @{ Message = "Failed $ImageSrc" }
    Write-Warning @s
}
'@
            @(Get-UrlRedactionViolation -Source $scriptBlockSplat -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'

            $dotSourcedSplat = @'
$s = @{ Message = 'ok' }
. { $s = @{ Message = "Failed $ImageSrc" } }
Write-Warning @s
'@
            @(Get-UrlRedactionViolation -Source $dotSourcedSplat -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M4b\]'
        }

        It -Name 'Accepts diagnostic messages, clean splats, and dominating same-branch or unconditional replacements routed through Get-BridgeSanitizedDisplayUrl' -Test {
            $safe = @'
$safeUrl = Get-BridgeSanitizedDisplayUrl -Url $ImageSrc -BaseUrl $BaseUrl
Write-Warning -Message "Failed to fetch $safeUrl"
Write-Warning -Message "Direct $(Get-BridgeSanitizedDisplayUrl -Url $local:ImageSrc -BaseUrl $BaseUrl)"
$s = @{ Message = 'ok' }
$s.Message = "Safe $safeUrl"
Write-Warning @s
$replaced = @{ Message = "Failed $ImageSrc" }
$replaced = @{ Message = 'ok' }
Write-Warning @replaced
$localReplaced = @{ Message = "Failed $ImageSrc" }
$local:localReplaced = @{ Message = 'ok' }
Write-Warning @localReplaced
$branchSafe = @{ Message = "Failed $ImageSrc" }
if ($true) {
    $branchSafe = @{ Message = 'ok' }
    Write-Warning @branchSafe
}
'@
            @(Get-UrlRedactionViolation -Source $safe -Path 'BridgeWatcher/Private/Sample.ps1') | Should -BeNullOrEmpty
        }
    }
}
