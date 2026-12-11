using namespace System.Management.Automation.Language

Describe -Name 'PowerShell Runtime Safety Guardrails (M3)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath

        <#
        .SYNOPSIS
        Returns assignments directly inside ScopeAst, excluding nested FunctionDefinitionAst bodies.
        .DESCRIPTION
        Filters AssignmentStatementAst nodes so variable assignments inside unrelated nested functions cannot shadow or satisfy outer scope checks.
        .PARAMETER ScopeAst
        The enclosing function or root AST to inspect.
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
        Resolves the enclosing FunctionDefinitionAst for a node or falls back to the root AST.
        .DESCRIPTION
        Walks Parent references to find the innermost FunctionDefinitionAst containing Node.
        .PARAMETER Node
        AST node whose scope is needed.
        .PARAMETER RootAst
        Root AST used when Node is top-level.
        #>
        function Get-EnclosingFunctionOrRoot {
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
        Tests whether a ConvertFrom-Json call passes NoEnumerate directly or via an effective splat hashtable.
        .DESCRIPTION
        Inspects direct -NoEnumerate arguments and splatted hashtable entries/mutations preceding the call in the enclosing scope.
        .PARAMETER Call
        The ConvertFrom-Json CommandAst.
        .PARAMETER ScopeAst
        The enclosing function or root AST.
        #>
        function Test-JsonCallUsesNoEnumerate {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][CommandAst]$Call,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            foreach ($el in $Call.CommandElements) {
                if ($el -is [CommandParameterAst] -and $el.ParameterName -eq 'NoEnumerate') { return $true }
                if ($el -is [VariableExpressionAst] -and $el.Splatted) {
                    $splatName = $el.VariablePath.UserPath
                    $assigns = @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)
                    $effective = $false
                    foreach ($a in $assigns) {
                        if ($a.Extent.StartOffset -ge $Call.Extent.StartOffset) { break }
                        if ($a.Left -is [VariableExpressionAst] -and $a.Left.VariablePath.UserPath -eq $splatName) {
                            $effective = $a.Right.Extent.Text -match '\bNoEnumerate\s*='
                        } elseif ($a.Left -is [IndexExpressionAst] -and $a.Left.Target -is [VariableExpressionAst] -and
                            $a.Left.Target.VariablePath.UserPath -eq $splatName -and
                            $a.Left.Index.Extent.Text.Trim("'", '"') -eq 'NoEnumerate') {
                            $effective = $true
                        } elseif ($a.Left -is [MemberExpressionAst] -and $a.Left.Expression -is [VariableExpressionAst] -and
                            $a.Left.Expression.VariablePath.UserPath -eq $splatName -and
                            $a.Left.Member -is [StringConstantExpressionAst] -and
                            $a.Left.Member.Value -eq 'NoEnumerate') {
                            $effective = $true
                        }
                    }
                    if ($effective) { return $true }
                }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether a ConvertFrom-Json -NoEnumerate call is protected by an enclosing capability probe.
        .DESCRIPTION
        Verifies the call sits inside an IfStatementAst branch whose condition checks Parameters.ContainsKey('NoEnumerate') directly or via a boolean variable assigned from that probe.
        .PARAMETER Call
        The ConvertFrom-Json CommandAst.
        .PARAMETER ScopeAst
        The enclosing function or root AST.
        #>
        function Test-JsonNoEnumerateProtectedByProbe {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][CommandAst]$Call,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $probeVars = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($assign in @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)) {
                if ($assign.Extent.StartOffset -ge $Call.Extent.StartOffset) { break }
                if ($assign.Left -is [VariableExpressionAst] -and
                    $assign.Right.Extent.Text -match "Parameters\.ContainsKey\(['""]NoEnumerate['""]\)") {
                    $null = $probeVars.Add($assign.Left.VariablePath.UserPath)
                }
            }
            $cursor = $Call.Parent
            while ($null -ne $cursor -and $cursor -ne $ScopeAst) {
                if ($cursor -is [IfStatementAst]) {
                    foreach ($clause in $cursor.Clauses) {
                        $body = $clause.Item2
                        if ($body.Extent.StartOffset -le $Call.Extent.StartOffset -and $Call.Extent.EndOffset -le $body.Extent.EndOffset) {
                            $condText = $clause.Item1.Extent.Text
                            if ($condText -match "Parameters\.ContainsKey\(['""]NoEnumerate['""]\)") { return $true }
                            foreach ($v in $probeVars) {
                                if ($condText -match "\`$$([regex]::Escape($v))\b") { return $true }
                            }
                        }
                    }
                }
                $cursor = $cursor.Parent
            }
            return $false
        }

        <#
        .SYNOPSIS
        Inspects ConvertFrom-Json calls for root container preservation and PS 6.2 compatibility guards.
        .DESCRIPTION
        Verifies New-BridgeConfiguration executes ConvertFrom-Json with NoEnumerate support, and requires an enclosing Parameters.ContainsKey('NoEnumerate') guard on direct -NoEnumerate calls when RequireLegacyProbe is enabled.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        .PARAMETER RequireLegacyProbe
        When true, requires an enclosing capability probe for direct -NoEnumerate calls.
        #>
        function Get-ConvertFromJsonSafetyViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path,
                [Parameter()][bool]$RequireLegacyProbe = $false
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $calls = @($Ast.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -eq 'ConvertFrom-Json'
            }, $true))
            $anyCallHasNoEnum = $false
            foreach ($call in $calls) {
                $scope = Get-EnclosingFunctionOrRoot -Node $call -RootAst $Ast
                $usesDirectNoEnum = @($call.CommandElements | Where-Object -FilterScript {
                    $_ -is [CommandParameterAst] -and $_.ParameterName -eq 'NoEnumerate'
                }).Count -gt 0
                if (Test-JsonCallUsesNoEnumerate -Call $call -ScopeAst $scope) {
                    $anyCallHasNoEnum = $true
                }
                if ($RequireLegacyProbe -and $usesDirectNoEnum -and -not (Test-JsonNoEnumerateProtectedByProbe -Call $call -ScopeAst $scope)) {
                    $violations.Add("${Path}:$($call.Extent.StartLineNumber) [M3a] ConvertFrom-Json uses -NoEnumerate without an enclosing Parameters.ContainsKey('NoEnumerate') guard.")
                }
            }
            if ($Path -like '*New-BridgeConfiguration.ps1' -and $calls.Count -gt 0 -and -not $anyCallHasNoEnum) {
                $violations.Add("${Path}:1 [M3a] New-BridgeConfiguration.ps1 must invoke ConvertFrom-Json with executable NoEnumerate support.")
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks whether a pipeline expression collapses results to a single item using Select-Object -First 1.
        .DESCRIPTION
        Inspects Select-Object CommandAst elements to confirm the -First argument is the exact integer literal 1.
        .PARAMETER Expression
        The receiver expression AST of a member access.
        #>
        function Test-ExpressionHasSelectFirstOne {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$Expression
            )
            $selects = @($Expression.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -in @('Select-Object', 'select')
            }, $false))
            foreach ($sel in $selects) {
                for ($i = 1; $i -lt $sel.CommandElements.Count; $i++) {
                    $el = $sel.CommandElements[$i]
                    if ($el -is [CommandParameterAst] -and $el.ParameterName -eq 'First') {
                        $arg = if ($null -ne $el.Argument) { $el.Argument } elseif (($i + 1) -lt $sel.CommandElements.Count) { $sel.CommandElements[$i + 1] } else { $null }
                        if ($arg -is [ConstantExpressionAst] -and "$($arg.Value)" -eq '1') {
                            return $true
                        }
                    }
                }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Finds unsafe member access directly on Get-Command results without collapsing multiple matches.
        .DESCRIPTION
        Flags expressions accessing .Source, .Path, or .Definition on a Get-Command subexpression unless the pipeline collapses matches with Select-Object -First 1 or indexing.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-CommandArrayPropertyViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $members = @($Ast.FindAll({
                param($n)
                $n -is [MemberExpressionAst] -and
                $n.Member -is [StringConstantExpressionAst] -and
                $n.Member.Value -in @('Source', 'Path', 'Definition')
            }, $true))
            foreach ($member in $members) {
                $expr = $member.Expression
                $getCmds = @($expr.FindAll({
                    param($n)
                    $n -is [CommandAst] -and $n.GetCommandName() -eq 'Get-Command'
                }, $false))
                if ($getCmds.Count -eq 0) { continue }
                $hasCollapse = ($expr -is [IndexExpressionAst]) -or (Test-ExpressionHasSelectFirstOne -Expression $expr)
                if (-not $hasCollapse) {
                    $violations.Add("${Path}:$($member.Extent.StartLineNumber) [M3b] Direct .$($member.Member.Value) access on Get-Command without Select-Object -First 1 or indexing.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Finds piped Write-Error invocations missing explicit -ErrorRecord.
        .DESCRIPTION
        Flags PipelineAst nodes where Write-Error appears after the first pipeline element without an explicit -ErrorRecord parameter.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-PipedWriteErrorViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $pipelines = @($Ast.FindAll({ param($n) $n -is [PipelineAst] -and $n.PipelineElements.Count -gt 1 }, $true))
            foreach ($pipeline in $pipelines) {
                for ($i = 1; $i -lt $pipeline.PipelineElements.Count; $i++) {
                    $cmd = $pipeline.PipelineElements[$i]
                    if ($cmd -isnot [CommandAst] -or $cmd.GetCommandName() -ne 'Write-Error') { continue }
                    $hasErrorRecord = @($cmd.CommandElements | Where-Object -FilterScript {
                        $_ -is [CommandParameterAst] -and $_.ParameterName -eq 'ErrorRecord'
                    }).Count -gt 0
                    if (-not $hasErrorRecord) {
                        $violations.Add("${Path}:$($cmd.Extent.StartLineNumber) [M3c] Piped Write-Error coerces records to strings; pass -ErrorRecord explicitly.")
                    }
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Resolves whether a splatted hashtable effectively sets MaximumRedirection = 0 at CommandOffset.
        .DESCRIPTION
        Tracks the latest assignment to SplatName and any subsequent indexed or member MaximumRedirection writes before CommandOffset in ScopeAst.
        .PARAMETER SplatName
        Name of the splatted variable without leading prefix.
        .PARAMETER CommandOffset
        Start offset of the HTTP command call.
        .PARAMETER ScopeAst
        The enclosing function or root AST.
        #>
        function Test-SplatSetsZeroRedirection {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$SplatName,
                [Parameter(Mandatory)][int]$CommandOffset,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $assigns = @(Get-LocalScopeAssignment -ScopeAst $ScopeAst)
            $effectiveZero = $false
            foreach ($a in $assigns) {
                if ($a.Extent.StartOffset -ge $CommandOffset) { break }
                if ($a.Left -is [VariableExpressionAst] -and $a.Left.VariablePath.UserPath -eq $SplatName) {
                    $effectiveZero = $a.Right.Extent.Text -match 'MaximumRedirection\s*=\s*0\b'
                } elseif ($a.Left -is [IndexExpressionAst] -and $a.Left.Target -is [VariableExpressionAst] -and
                    $a.Left.Target.VariablePath.UserPath -eq $SplatName -and
                    $a.Left.Index.Extent.Text.Trim("'", '"') -eq 'MaximumRedirection') {
                    $effectiveZero = ($a.Operator -eq [TokenKind]::Equals) -and ($a.Right.Extent.Text.Trim() -eq '0')
                } elseif ($a.Left -is [MemberExpressionAst] -and $a.Left.Expression -is [VariableExpressionAst] -and
                    $a.Left.Expression.VariablePath.UserPath -eq $SplatName -and
                    $a.Left.Member -is [StringConstantExpressionAst] -and
                    $a.Left.Member.Value -eq 'MaximumRedirection') {
                    $effectiveZero = ($a.Operator -eq [TokenKind]::Equals) -and ($a.Right.Extent.Text.Trim() -eq '0')
                }
            }
            return $effectiveZero
        }

        <#
        .SYNOPSIS
        Checks whether an HTTP command AST disables automatic redirects with MaximumRedirection = 0.
        .DESCRIPTION
        Inspects direct -MaximumRedirection arguments (taking precedence over splats) and effective splatted hashtable values in ScopeAst.
        .PARAMETER Command
        The Invoke-RestMethod or Invoke-WebRequest CommandAst.
        .PARAMETER ScopeAst
        The enclosing function or script AST used to resolve splatted hashtables.
        #>
        function Test-HttpCommandDisablesRedirect {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            $splatZero = $false
            for ($i = 1; $i -lt $Command.CommandElements.Count; $i++) {
                $el = $Command.CommandElements[$i]
                if ($el -is [CommandParameterAst] -and $el.ParameterName -eq 'MaximumRedirection') {
                    $arg = if ($null -ne $el.Argument) { $el.Argument } elseif (($i + 1) -lt $Command.CommandElements.Count) { $Command.CommandElements[$i + 1] } else { $null }
                    return ($null -ne $arg -and $arg.Extent.Text.Trim() -eq '0')
                }
                if ($el -is [VariableExpressionAst] -and $el.Splatted) {
                    if (Test-SplatSetsZeroRedirection -SplatName $el.VariablePath.UserPath -CommandOffset $Command.Extent.StartOffset -ScopeAst $ScopeAst) {
                        $splatZero = $true
                    }
                }
            }
            return $splatZero
        }

        <#
        .SYNOPSIS
        Finds outbound HTTP requests in module code that do not disable redirects.
        .DESCRIPTION
        Flags Invoke-RestMethod and Invoke-WebRequest calls lacking MaximumRedirection = 0 inline or in their effective splatted hashtable.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-HttpRedirectLockViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $calls = @($Ast.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -in @('Invoke-RestMethod', 'Invoke-WebRequest')
            }, $true))
            foreach ($call in $calls) {
                $scope = Get-EnclosingFunctionOrRoot -Node $call -RootAst $Ast
                if (-not (Test-HttpCommandDisablesRedirect -Command $call -ScopeAst $scope)) {
                    $violations.Add("${Path}:$($call.Extent.StartLineNumber) [M3d] $($call.GetCommandName()) must explicitly set MaximumRedirection = 0.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Finds Mutex WaitOne calls lacking AbandonedMutexException handling covering the try body.
        .DESCRIPTION
        Verifies that every WaitOne invocation on a mutex-like expression sits inside the protected Body of a try statement catching System.Threading.AbandonedMutexException, not inside a sibling catch clause.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-MutexAbandonmentViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $waitCalls = @($Ast.FindAll({
                param($n)
                $n -is [InvokeMemberExpressionAst] -and
                $n.Member -is [StringConstantExpressionAst] -and
                $n.Member.Value -eq 'WaitOne' -and
                $n.Expression.Extent.Text -match 'mutex'
            }, $true))
            foreach ($call in $waitCalls) {
                $parent = $call.Parent
                $handled = $false
                while ($null -ne $parent) {
                    if ($parent -is [TryStatementAst]) {
                        $inTryBody = ($parent.Body.Extent.StartOffset -le $call.Extent.StartOffset) -and ($call.Extent.EndOffset -le $parent.Body.Extent.EndOffset)
                        if ($inTryBody) {
                            $catchesAbandoned = @($parent.CatchClauses | Where-Object -FilterScript {
                                $_.CatchTypes | Where-Object -FilterScript { $_.TypeName.FullName -match 'AbandonedMutexException$' }
                            }).Count -gt 0
                            if ($catchesAbandoned) {
                                $handled = $true
                                break
                            }
                        }
                    }
                    $parent = $parent.Parent
                }
                if (-not $handled) {
                    $violations.Add("${Path}:$($call.Extent.StartLineNumber) [M3e] Mutex WaitOne call must sit inside a try body catching [System.Threading.AbandonedMutexException].")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks whether a backup-deletion AST node inside a finally block is guarded by a post-replace success flag variable.
        .DESCRIPTION
        Walks enclosing IfStatementAst nodes up to FinallyBlock and verifies an enclosing condition references a variable assigned after File.Replace inside the try body.
        .PARAMETER DeleteNode
        The Remove-Item or File.Delete AST node inside the finally block.
        .PARAMETER FinallyBlock
        The enclosing Finally StatementBlockAst.
        .PARAMETER SuccessFlags
        Variable names assigned inside the try body after File.Replace succeeded.
        #>
        function Test-BackupDeleteGuardedByFlag {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$DeleteNode,
                [Parameter(Mandatory)][StatementBlockAst]$FinallyBlock,
                [Parameter()][AllowEmptyCollection()][string[]]$SuccessFlags = @()
            )
            if ($SuccessFlags.Count -eq 0) { return $false }
            $cursor = $DeleteNode.Parent
            while ($null -ne $cursor -and $cursor -ne $FinallyBlock) {
                if ($cursor -is [IfStatementAst]) {
                    foreach ($clause in $cursor.Clauses) {
                        $body = $clause.Item2
                        if ($body.Extent.StartOffset -le $DeleteNode.Extent.StartOffset -and $DeleteNode.Extent.EndOffset -le $body.Extent.EndOffset) {
                            $condVars = @($clause.Item1.FindAll({ param($n) $n -is [VariableExpressionAst] }, $false) |
                                ForEach-Object -Process { $_.VariablePath.UserPath })
                            foreach ($flag in $SuccessFlags) {
                                if ($flag -in $condVars) { return $true }
                            }
                        }
                    }
                }
                $cursor = $cursor.Parent
            }
            return $false
        }

        <#
        .SYNOPSIS
        Finds File.Replace calls whose finally block deletes the backup file without guarding on a post-replace success flag.
        .DESCRIPTION
        Collects variables assigned inside the try body after File.Replace and verifies any backup deletion inside Finally is enclosed by an if referencing one of those flags.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-FileReplaceBackupViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Ast,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $replaces = @($Ast.FindAll({
                param($n)
                $n -is [InvokeMemberExpressionAst] -and
                $n.Member -is [StringConstantExpressionAst] -and
                $n.Member.Value -eq 'Replace' -and
                $n.Expression -is [TypeExpressionAst] -and
                $n.Expression.TypeName.FullName -match '(^|\.)File$' -and
                $n.Arguments.Count -ge 3
            }, $true))
            foreach ($replace in $replaces) {
                $backupArg = $replace.Arguments[2]
                if ($backupArg -isnot [VariableExpressionAst]) { continue }
                $backupVar = $backupArg.VariablePath.UserPath
                $parent = $replace.Parent
                while ($null -ne $parent -and $parent -isnot [TryStatementAst]) { $parent = $parent.Parent }
                if ($null -eq $parent -or $null -eq $parent.Finally) { continue }
                $successFlags = @($parent.Body.FindAll({
                    param($n)
                    $n -is [AssignmentStatementAst] -and
                    $n.Left -is [VariableExpressionAst] -and
                    $n.Extent.StartOffset -gt $replace.Extent.EndOffset
                }, $false) | ForEach-Object -Process { $_.Left.VariablePath.UserPath } | Select-Object -Unique)
                $deletes = @($parent.Finally.FindAll({
                    param($n)
                    ($n -is [CommandAst] -and $n.GetCommandName() -eq 'Remove-Item' -and $n.Extent.Text -match "\`$$backupVar\b") -or
                    ($n -is [InvokeMemberExpressionAst] -and $n.Member -is [StringConstantExpressionAst] -and $n.Member.Value -eq 'Delete' -and $n.Extent.Text -match "\`$$backupVar\b")
                }, $true))
                foreach ($del in $deletes) {
                    if (-not (Test-BackupDeleteGuardedByFlag -DeleteNode $del -FinallyBlock $parent.Finally -SuccessFlags $successFlags)) {
                        $violations.Add("${Path}:$($del.Extent.StartLineNumber) [M3f] File.Replace finally block deletes backup `$$backupVar without guarding on a post-replace success flag.")
                    }
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Runs all M3 PowerShell runtime safety checks against a single source text.
        .DESCRIPTION
        Aggregates M3a through M3f AST checks for one file or fixture.
        .PARAMETER Source
        The PowerShell source text to analyze.
        .PARAMETER Path
        Display path used to scope module-only checks and format violation messages.
        .PARAMETER IncludeHttpRedirectCheck
        When true, enforces M3d outbound HTTP MaximumRedirection = 0 checks.
        .PARAMETER RequireLegacyJsonProbe
        When true, enforces M3a enclosing capability probe checks.
        #>
        function Get-RuntimeSafetyViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Source,
                [Parameter(Mandatory)][string]$Path,
                [Parameter()][bool]$IncludeHttpRedirectCheck = $false,
                [Parameter()][bool]$RequireLegacyJsonProbe = $false
            )
            $parseErrors = $null
            $ast = [Parser]::ParseInput($Source, [ref]$null, [ref]$parseErrors)
            if ($parseErrors -and $parseErrors.Count -gt 0) {
                throw "Parse error in ${Path}: $($parseErrors[0].Message)"
            }
            $results = [System.Collections.Generic.List[string]]::new()
            foreach ($v in @(Get-ConvertFromJsonSafetyViolation -Ast $ast -Path $Path -RequireLegacyProbe $RequireLegacyJsonProbe)) { $results.Add($v) }
            foreach ($v in @(Get-CommandArrayPropertyViolation -Ast $ast -Path $Path)) { $results.Add($v) }
            foreach ($v in @(Get-PipedWriteErrorViolation -Ast $ast -Path $Path)) { $results.Add($v) }
            if ($IncludeHttpRedirectCheck) {
                foreach ($v in @(Get-HttpRedirectLockViolation -Ast $ast -Path $Path)) { $results.Add($v) }
            }
            foreach ($v in @(Get-MutexAbandonmentViolation -Ast $ast -Path $Path)) { $results.Add($v) }
            foreach ($v in @(Get-FileReplaceBackupViolation -Ast $ast -Path $Path)) { $results.Add($v) }
            return $results.ToArray()
        }
    }

    Context -Name 'Codebase Compliance' -Fixture {
        It -Name 'Passes all M3 runtime safety checks across tracked BridgeWatcher and scripts files' -Test {
            $manifest = Import-PowerShellDataFile -Path (Join-Path -Path $script:RepoRoot -ChildPath 'BridgeWatcher/BridgeWatcher.psd1')
            $requireLegacyJsonProbe = ([version]$manifest.PowerShellVersion) -lt ([version]'7.0')
            $tracked = @(Get-TrackedPowerShellPath -RepositoryRoot $script:RepoRoot | Where-Object -FilterScript {
                $_ -match '^(BridgeWatcher/|scripts/)' -and $_ -match '\.(ps1|psm1)$'
            })
            $tracked.Count | Should -BeGreaterThan -ExpectedValue 0

            $allViolations = [System.Collections.Generic.List[string]]::new()
            foreach ($relPath in $tracked) {
                $fullPath = Join-Path -Path $script:RepoRoot -ChildPath $relPath
                $source = Get-Content -LiteralPath $fullPath -Raw -Encoding utf8
                $isModuleCode = $relPath -like 'BridgeWatcher/*'
                $violations = @(Get-RuntimeSafetyViolation -Source $source -Path $relPath -IncludeHttpRedirectCheck $isModuleCode -RequireLegacyJsonProbe $requireLegacyJsonProbe)
                foreach ($v in $violations) {
                    $allViolations.Add($v)
                }
            }
            if ($allViolations.Count -gt 0) {
                throw ($allViolations -join [Environment]::NewLine)
            }
        }
    }

    Context -Name 'Rule Checker Adversarial Verification' -Fixture {
        It -Name 'Detects M3a unguarded NoEnumerate, dead sibling probes, and comment-only NoEnumerate mentions' -Test {
            $deadSiblingProbe = @'
$cmd = Get-Command -Name ConvertFrom-Json
if ($cmd.Parameters.ContainsKey('NoEnumerate')) {}
ConvertFrom-Json -InputObject $raw -NoEnumerate
'@
            @(Get-RuntimeSafetyViolation -Source $deadSiblingProbe -Path 'BridgeWatcher/Private/Sample.ps1' -RequireLegacyJsonProbe $true) | Should -Match -RegularExpression '\[M3a\]'

            $commentOnly = "ConvertFrom-Json -InputObject `$raw " + [char]35 + ' NoEnumerate'
            @(Get-RuntimeSafetyViolation -Source $commentOnly -Path 'BridgeWatcher/Private/New-BridgeConfiguration.ps1') | Should -Match -RegularExpression '\[M3a\]'

            $withProbe = @'
$cmd = Get-Command -Name ConvertFrom-Json
if ($cmd.Parameters.ContainsKey('NoEnumerate')) {
    ConvertFrom-Json -InputObject $raw -NoEnumerate
}
'@
            @(Get-RuntimeSafetyViolation -Source $withProbe -Path 'BridgeWatcher/Private/New-BridgeConfiguration.ps1' -RequireLegacyJsonProbe $true) | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3b unsafe Get-Command array property access including Select-Object -First 10 and accepts -First 1' -Test {
            $unsafe = '$bin = (Get-Command -Name docker -CommandType Application).Source'
            @(Get-RuntimeSafetyViolation -Source $unsafe -Path 'scripts/Sample.ps1') | Should -Match -RegularExpression '\[M3b\]'

            $firstTen = '$bin = (Get-Command -Name docker -CommandType Application | Select-Object -First 10).Source'
            @(Get-RuntimeSafetyViolation -Source $firstTen -Path 'scripts/Sample.ps1') | Should -Match -RegularExpression '\[M3b\]'

            $safe = '$bin = (Get-Command -Name docker -CommandType Application | Select-Object -First 1).Source'
            @(Get-RuntimeSafetyViolation -Source $safe -Path 'scripts/Sample.ps1') | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3c piped Write-Error without -ErrorRecord and accepts explicit -ErrorRecord' -Test {
            $unsafe = '$errors | Write-Error -ErrorAction Stop'
            @(Get-RuntimeSafetyViolation -Source $unsafe -Path 'BridgeWatcher/Public/Sample.ps1') | Should -Match -RegularExpression '\[M3c\]'

            $safe = '$errors | ForEach-Object -Process { Write-Error -ErrorRecord $_ -ErrorAction Stop }'
            @(Get-RuntimeSafetyViolation -Source $safe -Path 'BridgeWatcher/Public/Sample.ps1') | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3d missing or overwritten splat MaximumRedirection = 0 and accepts effective zero' -Test {
            $overwritten = @'
$req = @{ MaximumRedirection = 0 }
$req = @{ Uri = $url }
Invoke-WebRequest @req
'@
            @(Get-RuntimeSafetyViolation -Source $overwritten -Path 'BridgeWatcher/Private/Sample.ps1' -IncludeHttpRedirectCheck $true) | Should -Match -RegularExpression '\[M3d\]'

            $safeSplat = @'
$req = @{
    Uri                = $url
    MaximumRedirection = 0
}
Invoke-WebRequest @req
'@
            @(Get-RuntimeSafetyViolation -Source $safeSplat -Path 'BridgeWatcher/Private/Sample.ps1' -IncludeHttpRedirectCheck $true) | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3e Mutex WaitOne outside protected try body (including sibling catch) and accepts try-body WaitOne' -Test {
            $siblingCatch = @'
$mutex = [System.Threading.Mutex]::new($false, 'Global\bw')
try {
    $null = $true
} catch [System.Threading.AbandonedMutexException] {
    $locked = $true
} catch {
    $locked = $mutex.WaitOne(5000)
}
'@
            @(Get-RuntimeSafetyViolation -Source $siblingCatch -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M3e\]'

            $safe = @'
$mutex = [System.Threading.Mutex]::new($false, 'Global\bw')
try {
    $locked = $mutex.WaitOne(5000)
} catch [System.Threading.AbandonedMutexException] {
    $locked = $true
}
'@
            @(Get-RuntimeSafetyViolation -Source $safe -Path 'BridgeWatcher/Private/Sample.ps1') | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3f constant-true or bare-existence backup deletion in finally and accepts post-replace success flag' -Test {
            $constTrue = @'
try {
    [System.IO.File]::Replace($tmp, $dest, $backup, $true)
} finally {
    if ($true) {
        Remove-Item -LiteralPath $backup -Force
    }
}
'@
            @(Get-RuntimeSafetyViolation -Source $constTrue -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M3f\]'

            $safe = @'
$replaced = $false
try {
    [System.IO.File]::Replace($tmp, $dest, $backup, $true)
    $replaced = $true
} finally {
    if ($replaced -and (Test-Path -LiteralPath $backup)) {
        Remove-Item -LiteralPath $backup -Force
    }
}
'@
            @(Get-RuntimeSafetyViolation -Source $safe -Path 'BridgeWatcher/Private/Sample.ps1') | Should -BeNullOrEmpty
        }
    }
}
