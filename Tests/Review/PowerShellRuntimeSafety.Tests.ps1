using namespace System.Management.Automation.Language

Describe -Name 'PowerShell Runtime Safety Guardrails (M3)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath

        <#
        .SYNOPSIS
        Inspects ConvertFrom-Json calls for root container preservation and PS 6.2 compatibility guards.
        .DESCRIPTION
        Flags ConvertFrom-Json calls in New-BridgeConfiguration that omit NoEnumerate support, and flags unconditional -NoEnumerate usage without a parameter-capability probe when RequireLegacyProbe is enabled.
        .PARAMETER Ast
        Parsed AST of the file under inspection.
        .PARAMETER Path
        Display path for violation messages.
        .PARAMETER RequireLegacyProbe
        When true, requires a Parameters.ContainsKey('NoEnumerate') guard whenever NoEnumerate is used.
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
            $sourceText = $Ast.Extent.Text
            $hasProbe = $sourceText -match "Parameters\.ContainsKey\(['""]NoEnumerate['""]\)"
            $calls = @($Ast.FindAll({
                param($n)
                $n -is [CommandAst] -and $n.GetCommandName() -eq 'ConvertFrom-Json'
            }, $true))
            foreach ($call in $calls) {
                $usesDirectNoEnum = @($call.CommandElements | Where-Object -FilterScript {
                    $_ -is [CommandParameterAst] -and $_.ParameterName -eq 'NoEnumerate'
                }).Count -gt 0
                if ($RequireLegacyProbe -and $usesDirectNoEnum -and -not $hasProbe) {
                    $violations.Add("${Path}:$($call.Extent.StartLineNumber) [M3a] ConvertFrom-Json uses -NoEnumerate without a Parameters.ContainsKey('NoEnumerate') compatibility probe.")
                }
            }
            if ($Path -like '*New-BridgeConfiguration.ps1' -and $calls.Count -gt 0 -and $sourceText -notmatch 'NoEnumerate') {
                $violations.Add("${Path}:1 [M3a] New-BridgeConfiguration.ps1 must preserve JSON root container types with NoEnumerate.")
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Finds unsafe member access directly on Get-Command results without collapsing multiple matches.
        .DESCRIPTION
        Flags expressions accessing .Source, .Path, or .Definition on a Get-Command subexpression unless the pipeline collapses matches with Select-Object -First 1 or [0].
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
                $hasCollapse = ($expr -is [IndexExpressionAst]) -or ($expr.Extent.Text -match 'Select-Object\b.*-First\s+1')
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
        Checks whether an HTTP command AST disables automatic redirects with MaximumRedirection = 0.
        .DESCRIPTION
        Inspects direct -MaximumRedirection 0 arguments and any splatted hashtable variable assigned in the enclosing scope for MaximumRedirection = 0.
        .PARAMETER Command
        The Invoke-RestMethod or Invoke-WebRequest CommandAst.
        .PARAMETER ScopeAst
        The enclosing script or function AST used to resolve splatted hashtables.
        #>
        function Test-HttpCommandDisablesRedirect {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command,
                [Parameter(Mandatory)][Ast]$ScopeAst
            )
            for ($i = 1; $i -lt $Command.CommandElements.Count; $i++) {
                $el = $Command.CommandElements[$i]
                if ($el -is [CommandParameterAst] -and $el.ParameterName -eq 'MaximumRedirection') {
                    $arg = if ($null -ne $el.Argument) { $el.Argument } elseif (($i + 1) -lt $Command.CommandElements.Count) { $Command.CommandElements[$i + 1] } else { $null }
                    if ($null -ne $arg -and $arg.Extent.Text.Trim() -eq '0') { return $true }
                }
                if ($el -is [VariableExpressionAst] -and $el.Splatted) {
                    $splatName = $el.VariablePath.UserPath
                    $hasSplatZero = @($ScopeAst.FindAll({
                        param($n)
                        $n -is [AssignmentStatementAst] -and
                        $n.Left -is [VariableExpressionAst] -and
                        $n.Left.VariablePath.UserPath -eq $splatName -and
                        $n.Right.Extent.Text -match 'MaximumRedirection\s*=\s*0\b'
                    }, $true)).Count -gt 0
                    if ($hasSplatZero) { return $true }
                }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Finds outbound HTTP requests in module code that do not disable redirects.
        .DESCRIPTION
        Flags Invoke-RestMethod and Invoke-WebRequest calls lacking MaximumRedirection = 0 inline or in their splatted hashtable.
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
                $scope = $call.Parent
                while ($null -ne $scope -and $scope -isnot [FunctionDefinitionAst]) {
                    $scope = $scope.Parent
                }
                if ($null -eq $scope) { $scope = $Ast }
                if (-not (Test-HttpCommandDisablesRedirect -Command $call -ScopeAst $scope)) {
                    $violations.Add("${Path}:$($call.Extent.StartLineNumber) [M3d] $($call.GetCommandName()) must explicitly set MaximumRedirection = 0.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Finds Mutex WaitOne calls lacking AbandonedMutexException handling.
        .DESCRIPTION
        Verifies that every WaitOne invocation on a mutex-like expression sits inside a try statement catching System.Threading.AbandonedMutexException.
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
                        $catchesAbandoned = @($parent.CatchClauses | Where-Object -FilterScript {
                            $_.CatchTypes | Where-Object -FilterScript { $_.TypeName.FullName -match 'AbandonedMutexException$' }
                        }).Count -gt 0
                        if ($catchesAbandoned) {
                            $handled = $true
                            break
                        }
                    }
                    $parent = $parent.Parent
                }
                if (-not $handled) {
                    $violations.Add("${Path}:$($call.Extent.StartLineNumber) [M3e] Mutex WaitOne call must catch [System.Threading.AbandonedMutexException] to release acquired ownership.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks whether a backup-deletion AST node inside a finally block is guarded by a non-existence condition.
        .DESCRIPTION
        Walks enclosing IfStatementAst nodes up to FinallyAst and returns true when an enclosing condition checks more than bare file existence.
        .PARAMETER DeleteNode
        The Remove-Item or File.Delete AST node inside the finally block.
        .PARAMETER FinallyBlock
        The enclosing Finally StatementBlockAst.
        #>
        function Test-BackupDeleteGuardedByFlag {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][Ast]$DeleteNode,
                [Parameter(Mandatory)][StatementBlockAst]$FinallyBlock
            )
            $cursor = $DeleteNode.Parent
            while ($null -ne $cursor -and $cursor -ne $FinallyBlock) {
                if ($cursor -is [IfStatementAst]) {
                    $condText = ($cursor.Clauses | ForEach-Object -Process { $_.Item1.Extent.Text }) -join ' '
                    if ($condText -notmatch '^\s*Test-Path\b' -and $condText -notmatch '^\s*\[System\.IO\.File\]::Exists\(') {
                        return $true
                    }
                }
                $cursor = $cursor.Parent
            }
            return $false
        }

        <#
        .SYNOPSIS
        Finds File.Replace calls whose finally block unconditionally deletes the backup file.
        .DESCRIPTION
        Inspects [System.IO.File]::Replace(..., ..., $backup) calls and verifies any deletion of the backup variable inside the enclosing finally block is guarded by an if condition.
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
                $deletes = @($parent.Finally.FindAll({
                    param($n)
                    ($n -is [CommandAst] -and $n.GetCommandName() -eq 'Remove-Item' -and $n.Extent.Text -match "\`$$backupVar\b") -or
                    ($n -is [InvokeMemberExpressionAst] -and $n.Member.Value -eq 'Delete' -and $n.Extent.Text -match "\`$$backupVar\b")
                }, $true))
                foreach ($del in $deletes) {
                    if (-not (Test-BackupDeleteGuardedByFlag -DeleteNode $del -FinallyBlock $parent.Finally)) {
                        $violations.Add("${Path}:$($del.Extent.StartLineNumber) [M3f] File.Replace finally block deletes backup `$$backupVar without guarding on replacement success.")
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
        When true, enforces M3a Parameters.ContainsKey('NoEnumerate') checks.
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
        It -Name 'Detects M3a ConvertFrom-Json missing NoEnumerate or legacy probe' -Test {
            $noProbe = 'ConvertFrom-Json -InputObject $raw -NoEnumerate'
            @(Get-RuntimeSafetyViolation -Source $noProbe -Path 'BridgeWatcher/Private/Sample.ps1' -RequireLegacyJsonProbe $true) | Should -Match -RegularExpression '\[M3a\]'

            $configNoNoEnum = 'ConvertFrom-Json -InputObject $raw'
            @(Get-RuntimeSafetyViolation -Source $configNoNoEnum -Path 'BridgeWatcher/Private/New-BridgeConfiguration.ps1') | Should -Match -RegularExpression '\[M3a\]'

            $withProbe = @'
$cmd = Get-Command -Name ConvertFrom-Json
if ($cmd.Parameters.ContainsKey('NoEnumerate')) {
    ConvertFrom-Json -InputObject $raw -NoEnumerate
}
'@
            @(Get-RuntimeSafetyViolation -Source $withProbe -Path 'BridgeWatcher/Private/New-BridgeConfiguration.ps1' -RequireLegacyJsonProbe $true) | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3b unsafe Get-Command array property access and accepts Select-Object -First 1' -Test {
            $unsafe = '$bin = (Get-Command -Name docker -CommandType Application).Source'
            @(Get-RuntimeSafetyViolation -Source $unsafe -Path 'scripts/Sample.ps1') | Should -Match -RegularExpression '\[M3b\]'

            $safe = '$bin = (Get-Command -Name docker -CommandType Application | Select-Object -First 1).Source'
            @(Get-RuntimeSafetyViolation -Source $safe -Path 'scripts/Sample.ps1') | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3c piped Write-Error without -ErrorRecord and accepts explicit -ErrorRecord' -Test {
            $unsafe = '$errors | Write-Error -ErrorAction Stop'
            @(Get-RuntimeSafetyViolation -Source $unsafe -Path 'BridgeWatcher/Public/Sample.ps1') | Should -Match -RegularExpression '\[M3c\]'

            $safe = '$errors | ForEach-Object -Process { Write-Error -ErrorRecord $_ -ErrorAction Stop }'
            @(Get-RuntimeSafetyViolation -Source $safe -Path 'BridgeWatcher/Public/Sample.ps1') | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3d outbound HTTP calls missing MaximumRedirection = 0 and accepts splatted or inline zero' -Test {
            $unsafe = 'Invoke-RestMethod -Uri $url -Method Post'
            @(Get-RuntimeSafetyViolation -Source $unsafe -Path 'BridgeWatcher/Private/Sample.ps1' -IncludeHttpRedirectCheck $true) | Should -Match -RegularExpression '\[M3d\]'

            $safeSplat = @'
$req = @{
    Uri                = $url
    MaximumRedirection = 0
}
Invoke-WebRequest @req
'@
            @(Get-RuntimeSafetyViolation -Source $safeSplat -Path 'BridgeWatcher/Private/Sample.ps1' -IncludeHttpRedirectCheck $true) | Should -BeNullOrEmpty
        }

        It -Name 'Detects M3e Mutex WaitOne without AbandonedMutexException catch and accepts handled WaitOne' -Test {
            $unsafe = @'
$mutex = [System.Threading.Mutex]::new($false, 'Global\bw')
$locked = $mutex.WaitOne(5000)
'@
            @(Get-RuntimeSafetyViolation -Source $unsafe -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M3e\]'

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

        It -Name 'Detects M3f File.Replace finally deleting backup unconditionally and accepts replacement-flag guard' -Test {
            $unsafe = @'
try {
    [System.IO.File]::Replace($tmp, $dest, $backup, $true)
} finally {
    if (Test-Path -LiteralPath $backup) {
        Remove-Item -LiteralPath $backup -Force
    }
}
'@
            @(Get-RuntimeSafetyViolation -Source $unsafe -Path 'BridgeWatcher/Private/Sample.ps1') | Should -Match -RegularExpression '\[M3f\]'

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
