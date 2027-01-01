using namespace System.Management.Automation.Language

Describe -Name 'Workflow and Repository Hygiene Guardrails (M6)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath
        $script:LocalOnlyPattern = '^(\.agents/|docs/adr/|AGENTS\.md$|CONTEXT\.md$|CLAUDE\.md$|\.claude/|\.cursorrules$|\.cursor/|GEMINI\.md$|\.gemini/|\.github/copilot-instructions\.md$|\.github/instructions/|\.windsurfrules$|\.clinerules$|\.aider|\.coderabbit\.yaml$|LESSONS_LEARNT\.md$|HANDOFF\.md$|prompts/|scratch/)'
        $script:DiagnosticOnlyCommands = @(
            'Write-Output', 'Write-Host', 'Write-Verbose', 'Write-Debug', 'Write-Information', 'Write-Warning'
        )

        <#
        .SYNOPSIS
        Checks tracked file paths for forbidden local-only files or directories.
        .DESCRIPTION
        Filters repository-relative paths against the BridgeWatcher local-only exclusion pattern.
        .PARAMETER TrackedPaths
        Array of git-tracked repository-relative paths.
        #>
        function Get-LocalOnlyLeakViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter()][AllowEmptyCollection()][string[]]$TrackedPaths = @()
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            foreach ($p in $TrackedPaths) {
                if ($p -match $script:LocalOnlyPattern) {
                    $violations.Add("${p} [M6.1] Local-only path must never be tracked in Git.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Tests whether a shell line contains an unescaped backtick command substitution outside single quotes.
        .DESCRIPTION
        Strips single-quoted literal segments and checks for unescaped backtick pairs on non-comment lines.
        .PARAMETER Line
        Single line of shell code.
        #>
        function Test-LineHasShellBacktick {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Line
            )
            if ($Line -match '^\s*#') { return $false }
            $withoutSingleQuoted = $Line -replace "'[^']*'", ''
            return ($withoutSingleQuoted -match '(?<!\\)`[^`]+(?<!\\)`')
        }

        <#
        .SYNOPSIS
        Checks shell scripts for legacy backtick command substitution.
        .DESCRIPTION
        Reports lines containing unescaped backtick command substitution outside comments and single-quoted strings.
        .PARAMETER Content
        Shell script text.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-ShellBacktickViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $lines = $Content -split '\r?\n'
            for ($i = 0; $i -lt $lines.Count; $i++) {
                if (Test-LineHasShellBacktick -Line $lines[$i]) {
                    $violations.Add("${Path}:$($i + 1) [M6.2] Use `$(...) instead of legacy backtick command substitution.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Tests whether a YAML line continues an active run block scalar body.
        .DESCRIPTION
        Returns true when State.InRun is active and the line is blank or indented deeper than State.RunIndent.
        .PARAMETER Line
        Current YAML line text.
        .PARAMETER State
        Mutable workflow step parser state hashtable.
        #>
        function Test-IsRunBlockBodyLine {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Line,
                [Parameter(Mandatory)][hashtable]$State
            )
            if (-not $State.InRun) { return $false }
            if ($Line -match '^\s*$') { return $true }
            return (($Line -match '^(\s+)') -and $Matches[1].Length -gt $State.RunIndent)
        }

        <#
        .SYNOPSIS
        Applies one YAML line to the active workflow step parser state.
        .DESCRIPTION
        Consumes active run block-scalar body lines before checking step metadata so heredocs containing shell:, uses:, or run: are never misparsed as step keys.
        .PARAMETER Line
        Current YAML line text.
        .PARAMETER State
        Mutable hashtable holding Current step, InRun flag, and RunIndent column.
        #>
        function Step-WorkflowLineParser {
            [CmdletBinding()]
            [OutputType([void])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Line,
                [Parameter(Mandatory)][hashtable]$State
            )
            $step = $State.Current
            $step.RawLines.Add($Line)
            if (Test-IsRunBlockBodyLine -Line $Line -State $State) {
                $step.RunLines.Add($Line)
                return
            }
            $State.InRun = $false
            if ($Line -match '^\s*(?:-\s+)?shell:\s*([^\s#]+)') { $step.Shell = $Matches[1].Trim("'", '"') }
            if ($Line -match '^\s*(?:-\s+)?uses:\s*([^\s#]+)') { $step.Uses = $Matches[1].Trim("'", '"') }
            if ($Line -match '^(\s*(?:-\s+)?)run:\s*[|>][+-]?\d*[+-]?\s*(?:#.*)?$') {
                $State.InRun = $true
                $State.RunIndent = $Matches[1].Length
                return
            }
            if ($Line -match '^\s*(?:-\s+)?run:\s*([^|>#\s].*)$') {
                $step.RunLines.Add($Matches[1])
            }
        }

        <#
        .SYNOPSIS
        Extracts workflow step run blocks along with their effective shell and step metadata.
        .DESCRIPTION
        Parses GitHub Actions workflow YAML lines into step entries with StartLine, Shell, Uses, RunLines, and RawLines without splitting on lines inside an active run block scalar.
        .PARAMETER Content
        Raw workflow YAML text.
        #>
        function Get-WorkflowStepBlock {
            [CmdletBinding()]
            [OutputType([PSCustomObject[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Content
            )
            $lines = $Content -split '\r?\n'
            $steps = [System.Collections.Generic.List[PSCustomObject]]::new()
            $state = @{ Current = $null; InRun = $false; RunIndent = -1 }
            for ($i = 0; $i -lt $lines.Count; $i++) {
                $line = $lines[$i]
                if (-not (Test-IsRunBlockBodyLine -Line $line -State $state) -and $line -match '^(\s*)-\s+(name|id|uses|run|shell|if):\s*(.*)$') {
                    if ($null -ne $state.Current) { $steps.Add($state.Current) }
                    $state.Current = [PSCustomObject]@{
                        StartLine = $i + 1
                        Shell     = 'bash'
                        Uses      = ''
                        RunLines  = [System.Collections.Generic.List[string]]::new()
                        RawLines  = [System.Collections.Generic.List[string]]::new()
                    }
                    $state.InRun = $false
                }
                if ($null -ne $state.Current) {
                    Step-WorkflowLineParser -Line $line -State $state
                }
            }
            if ($null -ne $state.Current) { $steps.Add($state.Current) }
            return $steps.ToArray()
        }

        <#
        .SYNOPSIS
        Identifies native Git queries that require an exit-code check.
        .DESCRIPTION
        Recognizes rev-parse, diff --quiet and tag --list including the release tag lookup.
        .PARAMETER Command
        Parsed CommandAst inside a pwsh step.
        #>
        function Test-IsPwshGitQueryCommand {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][CommandAst]$Command
            )
            if ($Command.GetCommandName() -ne 'git') { return $false }
            $argTexts = @($Command.CommandElements | Select-Object -Skip 1 | ForEach-Object -Process { $_.Extent.Text.Trim("'", '"') })
            if ($argTexts -contains 'rev-parse') { return $true }
            if ($argTexts -contains 'tag' -and ($argTexts -contains '--list' -or $argTexts -ccontains '-l')) { return $true }
            return (($argTexts -contains 'diff') -and ($argTexts -contains '--quiet'))
        }

        <#
        .SYNOPSIS
        Checks for a decision based on an exit code, not just diagnostic output.
        .DESCRIPTION
        Finds comparisons, conditionals and exits outside diagnostic commands.
        .PARAMETER ExitVar
        VariableExpressionAst referencing LASTEXITCODE.
        .PARAMETER Statement
        Enclosing StatementAst boundary.
        #>
        function Test-ExitVarIsActiveGuard {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][VariableExpressionAst]$ExitVar,
                [Parameter(Mandatory)][StatementAst]$Statement
            )
            $cursor = $ExitVar.Parent
            $inControl = $false
            while ($null -ne $cursor) {
                if ($cursor -is [CommandAst] -and $cursor.GetCommandName() -in $script:DiagnosticOnlyCommands) {
                    return $false
                }
                if ($cursor -is [BinaryExpressionAst] -or
                    $cursor -is [IfStatementAst] -or
                    $cursor -is [SwitchStatementAst] -or
                    $cursor -is [ExitStatementAst]) {
                    $inControl = $true
                }
                if ($cursor -eq $Statement) { break }
                $cursor = $cursor.Parent
            }
            return $inControl
        }

        <#
        .SYNOPSIS
        Tests whether a statement checks this Git result.
        .DESCRIPTION
        Tracks direct captures across native commands. Saving a result is not a guard,
        and assigning a different value invalidates the saved result.
        .PARAMETER Statement
        Statement following a Git query.
        .PARAMETER Results
        Variables that still hold this query's exit code.
        #>
        function Test-StatementHandlesLastExitCode {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][StatementAst]$Statement,
                [Parameter(Mandatory)][hashtable]$Results
            )
            if ($Statement -is [ExitStatementAst]) { return $true }
            if ($Statement -is [AssignmentStatementAst] -and $Statement.Left -is [VariableExpressionAst]) {
                $target = $Statement.Left.VariablePath.UserPath -replace '^global:', ''
                $right = if ($Statement.Right -is [CommandExpressionAst]) { $Statement.Right.Expression }
                if ($target -eq 'LASTEXITCODE' -and $right -is [ConstantExpressionAst] -and $right.Value -eq 0) { return $true }
                $Results.Remove($target)
                if ($right -is [VariableExpressionAst] -and $Results.ContainsKey(($right.VariablePath.UserPath -replace '^global:', ''))) {
                    $Results[$target] = $true
                }
                return $false
            }
            $exitVars = @($Statement.FindAll({
                param($n)
                $n -is [VariableExpressionAst] -and $Results.ContainsKey(($n.VariablePath.UserPath -replace '^global:', ''))
            }, $false))
            foreach ($ev in $exitVars) {
                if (Test-ExitVarIsActiveGuard -ExitVar $ev -Statement $Statement) { return $true }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether a statement executes an external native command that could overwrite LASTEXITCODE.
        .DESCRIPTION
        Detects CommandAst invocations whose command name has no PowerShell verb-noun hyphen (excluding built-in aliases).
        .PARAMETER Statement
        StatementAst to inspect.
        #>
        function Test-StatementRunsNativeCommand {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][StatementAst]$Statement
            )
            $cmds = @($Statement.FindAll({ param($n) $n -is [CommandAst] }, $true))
            foreach ($cmd in $cmds) {
                $name = $cmd.GetCommandName()
                if (-not [string]::IsNullOrWhiteSpace($name) -and $name -notmatch '-' -and $name -notin @('echo', 'cd', 'pwd', 'exit', 'return', 'throw')) {
                    return $true
                }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Scans a sequence for the next use or loss of the Git result.
        .DESCRIPTION
        Follows captures until a guard, break or loss of the last copy, including in finally blocks.
        .PARAMETER Statements
        Ordered statements after the query.
        .PARAMETER Results
        Variables that still hold this query's exit code.
        #>
        function Get-StatementExitOutcome {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][AllowEmptyCollection()][StatementAst[]]$Statements,
                [Parameter(Mandatory)][hashtable]$Results
            )
            foreach ($next in $Statements) {
                if ($next -is [BreakStatementAst]) { return 'Break' }
                if (Test-StatementHandlesLastExitCode -Statement $next -Results $Results) { return 'Handled' }
                if (Test-StatementRunsNativeCommand -Statement $next) { $Results.Remove('LASTEXITCODE') }
                if (-not $Results.Count) { return 'Overwritten' }
            }
            return 'FallThrough'
        }

        <#
        .SYNOPSIS
        Checks whether a switch can overwrite a Git result before an outer guard.
        .DESCRIPTION
        A break leaves the switch. Otherwise another input or a later matching clause can run a native command.
        .PARAMETER SwitchAst
        Enclosing switch statement.
        .PARAMETER Block
        Clause containing the query.
        #>
        function Test-SwitchPreservesGitResult {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][SwitchStatementAst]$SwitchAst,
                [Parameter(Mandatory)][StatementBlockAst]$Block
            )
            if ($SwitchAst.Condition -isnot [PipelineAst] -or $SwitchAst.Condition.GetPureExpression() -isnot [ConstantExpressionAst]) { return $false }
            foreach ($clause in $SwitchAst.Clauses) {
                if ($clause.Item2.Extent.StartOffset -le $Block.Extent.StartOffset) { continue }
                foreach ($stmt in $clause.Item2.Statements) {
                    if (Test-StatementRunsNativeCommand -Statement $stmt) { return $false }
                }
            }
            return $true
        }

        <#
        .SYNOPSIS
        Checks subsequent siblings and mandatory cleanup on the way out of a block.
        .DESCRIPTION
        Examines finally after try or catch, and switch fall-through before trusting an outer handler.
        .PARAMETER CurrentStmt
        Statement containing the query or a completed inner block.
        .PARAMETER Results
        Variables that still hold this query's exit code.
        #>
        function Get-FollowingStatementExitOutcome {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][Ast]$CurrentStmt,
                [Parameter(Mandatory)][hashtable]$Results
            )
            $block = $CurrentStmt.Parent
            $owner = $block.Parent
            $rest = @($block.Statements | Select-Object -Skip (1 + $block.Statements.IndexOf($CurrentStmt)))
            $outcome = Get-StatementExitOutcome -Statements $rest -Results $Results
            if ($outcome -in @('Handled', 'Overwritten')) { return $outcome }
            if ($owner -is [CatchClauseAst]) { $owner = $owner.Parent }
            if ($owner -is [TryStatementAst] -and $null -ne $owner.Finally -and $block -ne $owner.Finally) {
                return (Get-StatementExitOutcome -Statements $owner.Finally.Statements -Results $Results)
            }
            if ($owner -is [SwitchStatementAst] -and $outcome -ne 'Break' -and
                -not (Test-SwitchPreservesGitResult -SwitchAst $owner -Block $block)) { return 'Overwritten' }
            return 'FallThrough'
        }

        <#
        .SYNOPSIS
        Tests whether the workflow handles the result of one Git query.
        .DESCRIPTION
        Follows the result out of array expressions and enclosing control flow. A later
        native command replaces LASTEXITCODE but does not replace a saved copy.
        .PARAMETER QueryCmd
        Git query CommandAst to verify.
        #>
        function Test-SingleGitQueryHandled {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][CommandAst]$QueryCmd
            )
            $results = @{ LASTEXITCODE = $true }
            $stmt = $QueryCmd
            while ($null -ne $stmt) {
                if ($stmt.Parent -isnot [StatementBlockAst] -and $stmt.Parent -isnot [NamedBlockAst]) {
                    $stmt = $stmt.Parent
                    continue
                }
                $outcome = Get-FollowingStatementExitOutcome -CurrentStmt $stmt -Results $results
                if ($outcome -eq 'Handled') { return $true }
                if ($outcome -eq 'Overwritten') { return $false }
                $owner = $stmt.Parent.Parent
                if ($owner -is [CatchClauseAst]) { $owner = $owner.Parent }
                if ($owner.GetType() -in @([IfStatementAst], [SwitchStatementAst], [TryStatementAst], [ArrayExpressionAst], [SubExpressionAst])) {
                    $stmt = $owner
                    continue
                }
                break
            }
            return $false
        }

        <#
        .SYNOPSIS
        Reports an unchecked PowerShell step or a Git query with an unhandled result.
        .DESCRIPTION
        Replaces Actions expressions with a scalar valid both inside and outside quotes.
        A parse failure cannot establish that the step handles each query's LASTEXITCODE.
        .PARAMETER RunText
        Raw PowerShell script body from a shell: pwsh workflow step.
        #>
        function Get-PwshGitQueryProblem {
            [CmdletBinding()]
            [OutputType([string])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$RunText
            )
            $sanitized = $RunText -replace '\$\{\{.*?\}\}', '0'
            $parseErrors = $null
            $ast = [Parser]::ParseInput($sanitized, [ref]$null, [ref]$parseErrors)
            if ($parseErrors.Count) { return "could not parse PowerShell ($($parseErrors[0].ErrorId)); Git queries unchecked." }
            $gitQueries = @($ast.FindAll({
                param($n)
                $n -is [CommandAst] -and (Test-IsPwshGitQueryCommand -Command $n)
            }, $true))
            foreach ($q in $gitQueries) {
                if (-not (Test-SingleGitQueryHandled -QueryCmd $q)) {
                    return 'runs git query without handling $LASTEXITCODE for that invocation.'
                }
            }
        }

        <#
        .SYNOPSIS
        Finds the line index and indentation of a step's with: mapping header, or $null when absent.
        .DESCRIPTION
        Scans RawLines for an indented with: YAML key and returns its StartIndex and WithIndent.
        .PARAMETER RawLines
        Raw YAML lines belonging to a single workflow step.
        #>
        function Find-WorkflowWithHeader {
            [CmdletBinding()]
            [OutputType([PSCustomObject])]
            param (
                [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$RawLines
            )
            for ($i = 0; $i -lt $RawLines.Count; $i++) {
                if ($RawLines[$i] -match '^(\s+)with:\s*(?:#.*)?$') {
                    return [PSCustomObject]@{ StartIndex = $i + 1; WithIndent = $Matches[1].Length }
                }
            }
            return $null
        }

        <#
        .SYNOPSIS
        Extracts immediate key-value entries directly under a workflow step's with: mapping, excluding nested block-scalar bodies.
        .DESCRIPTION
        Tracks indentation under with: so lines inside a multiline body: | block are never misread as step input keys.
        .PARAMETER RawLines
        Raw YAML lines belonging to a single workflow step.
        #>
        function Get-WorkflowStepWithKeyMap {
            [CmdletBinding()]
            [OutputType([hashtable])]
            param (
                [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$RawLines
            )
            $map = @{}
            $header = Find-WorkflowWithHeader -RawLines $RawLines
            if ($null -eq $header) { return $map }
            $keyIndent = -1
            for ($i = $header.StartIndex; $i -lt $RawLines.Count; $i++) {
                $line = $RawLines[$i]
                if ($line -match '^\s*(?:#.*)?$') { continue }
                if ($line -notmatch '^(\s+)' -or $Matches[1].Length -le $header.WithIndent) { break }
                $indent = $Matches[1].Length
                if ($keyIndent -lt 0) { $keyIndent = $indent }
                if ($indent -eq $keyIndent -and $line -match '^\s+([A-Za-z0-9_-]+):\s*(.*)$') {
                    $value = $Matches[2] -replace '(?:^|\s+)#.*$', ''
                    $map[$Matches[1]] = $value.Trim().Trim("'", '"').Trim()
                }
            }
            return $map
        }

        <#
        .SYNOPSIS
        Checks softprops/action-gh-release workflow step inputs against M6.5 contracts.
        .DESCRIPTION
        Inspects immediate with: mapping keys (excluding multiline body text) to enforce explicit token when secrets.RELEASE_TOKEN is in scope, generate_release_notes: false when body is provided, and explicit target_commitish pinning.
        .PARAMETER Step
        Parsed workflow step object.
        .PARAMETER WorkflowContent
        Full workflow YAML text.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-GhReleaseStepViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][PSCustomObject]$Step,
                [Parameter(Mandatory)][string]$WorkflowContent,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $withKeys = Get-WorkflowStepWithKeyMap -RawLines $Step.RawLines.ToArray()
            if ($WorkflowContent -match 'secrets\.RELEASE_TOKEN' -and [string]::IsNullOrWhiteSpace($withKeys['token'])) {
                $violations.Add("${Path}:$($Step.StartLine) [M6.5] softprops/action-gh-release must pass explicit with.token when secrets.RELEASE_TOKEN is in scope.")
            }
            if ($withKeys.ContainsKey('body') -and ($withKeys['generate_release_notes'] -notmatch '^false(?:\s*#.*)?$')) {
                $violations.Add("${Path}:$($Step.StartLine) [M6.5] softprops/action-gh-release with body must set generate_release_notes: false.")
            }
            if ([string]::IsNullOrWhiteSpace($withKeys['target_commitish'])) {
                $violations.Add("${Path}:$($Step.StartLine) [M6.5] softprops/action-gh-release must pin target_commitish.")
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks one workflow step against M6.2, M6.4, and M6.5 step-level hygiene rules.
        .DESCRIPTION
        Validates non-pwsh backticks, pwsh git LASTEXITCODE handling, and softprops/action-gh-release input contracts.
        .PARAMETER Step
        Parsed workflow step object.
        .PARAMETER WorkflowContent
        Full workflow YAML text for job-level secret scope checks.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-SingleWorkflowStepViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][PSCustomObject]$Step,
                [Parameter(Mandatory)][string]$WorkflowContent,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $runText = $Step.RunLines -join "`n"
            $commands = $runText -replace '(?m)^[ \t]*#.*$', ''
            $compare = $commands.IndexOf('origin/$REF_NAME..HEAD', [StringComparison]::Ordinal)
            $fetch = '(?m)^[ \t]*git[ \t]+fetch[ \t]+origin(?=\s|$)(?![^\r\n#]*\|\|[ \t]*(?:true|:)(?=\s|;|$))'
            if ($compare -ge 0 -and $commands.Substring(0, $compare) -notmatch $fetch) {
                $violations.Add("${Path}:$($Step.StartLine) [M6.5] Workflow compares origin/`$REF_NAME..HEAD without fetching origin first.")
            }
            if ($Step.Shell -ne 'pwsh') {
                foreach ($runLine in $Step.RunLines) {
                    if (Test-LineHasShellBacktick -Line $runLine) {
                        $violations.Add("${Path}:$($Step.StartLine) [M6.2] Non-pwsh workflow step uses legacy backticks; use `$(...).")
                        break
                    }
                }
            }
            if ($Step.Shell -eq 'pwsh') {
                $problem = Get-PwshGitQueryProblem -RunText $runText
                if ($problem) { $violations.Add("${Path}:$($Step.StartLine) [M6.4] shell: pwsh step $problem") }
            }
            if ($Step.Uses -like 'softprops/action-gh-release*') {
                foreach ($v in @(Get-GhReleaseStepViolation -Step $Step -WorkflowContent $WorkflowContent -Path $Path)) {
                    $violations.Add($v)
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Tests whether a single normalized git add token covers NormLintPattern.
        .DESCRIPTION
        Accepts repository-wide tokens, exact equality, wildcard-free parent directories, and recursive glob prefixes.
        .PARAMETER Token
        Normalized git add pathspec token.
        .PARAMETER NormLintPattern
        Normalized markdownlint-cli2 target pattern.
        #>
        function Test-SingleStagedArgCoversPattern {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$Token,
                [Parameter(Mandatory)][string]$NormLintPattern
            )
            if ($Token -cin @('.', '-A', '--all') -or $Token -ceq $NormLintPattern) { return $true }
            if ($Token -notmatch '[\*\?\[]') {
                return $NormLintPattern.StartsWith("$($Token.TrimEnd('/'))/", [System.StringComparison]::Ordinal)
            }
            if ($Token -match '^(.+?)/\*\*(?:/\*(\.[A-Za-z0-9]+))?$') {
                $prefix = $Matches[1] + '/'
                $extension = $Matches[2]
                if (-not $NormLintPattern.StartsWith($prefix, [StringComparison]::Ordinal)) { return $false }
                if (-not $extension) { return $true }
                return $NormLintPattern.Substring($prefix.Length).Contains('/') -and
                    $NormLintPattern.EndsWith($extension, [StringComparison]::Ordinal)
            }
            return $false
        }

        <#
        .SYNOPSIS
        Tests whether any git add pathspec in StagedArgs covers LintPattern completely.
        .DESCRIPTION
        Accepts repository-wide staging (., -A, --all), exact glob equality, recursive globs, and wildcard-free parent directories (such as docs/ covering docs/cmdlets/*.md), while rejecting narrower globs such as docs/*.md for docs/cmdlets/*.md.
        .PARAMETER LintPattern
        Glob or file path passed to markdownlint-cli2.
        .PARAMETER StagedArgs
        Normalized pathspec tokens collected from git add lines.
        #>
        function Test-GitAddCoversLintPattern {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter(Mandatory)][string]$LintPattern,
                [Parameter()][AllowEmptyCollection()][string[]]$StagedArgs = @()
            )
            $normLint = ($LintPattern -replace '\\', '/') -replace '^\./', ''
            foreach ($raw in $StagedArgs) {
                $token = ($raw.Trim('"', "'") -replace '\\', '/') -replace '^\./', ''
                if (-not [string]::IsNullOrWhiteSpace($token) -and (Test-SingleStagedArgCoversPattern -Token $token -NormLintPattern $normLint)) {
                    return $true
                }
            }
            return $false
        }

        <#
        .SYNOPSIS
        Checks that the gate runs the Markdown linter without writing files.
        .DESCRIPTION
        Examines the Markdown linter invocation in the gate script.
        .PARAMETER Content
        PowerShell gate source.
        #>
        function Test-GateMarkdownLintReadOnly {
            [CmdletBinding()]
            [OutputType([bool])]
            param ([Parameter(Mandatory)][string]$Content)
            $errors = $null
            $ast = [Parser]::ParseInput($Content, [ref]$null, [ref]$errors)
            if ($errors.Count) { return $false }
            $calls = $ast.FindAll({
                param($node)
                $node -is [CommandAst] -and $node.GetCommandName() -eq 'Invoke-ExternalLinterCommand'
            }, $true)
            $seen = $false
            foreach ($call in $calls) {
                $bound = [StaticParameterBinder]::BindCommand($call, $false).BoundParameters
                if ($bound['CommandName'].Value.Value -ne 'markdownlint-cli2') { continue }
                $seen = $true
                $arguments = $bound['Arguments'].Value
                if ($null -eq $arguments -or (Get-AstStringConstantValue -Node $arguments) -ccontains '--fix') { return $false }
            }
            return $seen
        }

        <#
        .SYNOPSIS
        Identifies Markdown fixes in a documentation generator.
        .DESCRIPTION
        Requires the generator to ask markdownlint-cli2 to fix its targets.
        .PARAMETER Content
        Workflow YAML text.
        #>
        function Test-GeneratorMarkdownFix {
            [CmdletBinding()]
            [OutputType([bool])]
            param ([Parameter(Mandatory)][string]$Content)
            return @(Get-WorkflowMarkdownFix -Content $Content).Count -gt 0
        }

        <#
        .SYNOPSIS
        Reads Markdown lint and staging commands in documentation workflows.
        .DESCRIPTION
        Matches escaped character pairs and backslash-newline continuations in
        the original source. Joins only the arguments so End stays a raw offset.
        .PARAMETER Content
        Workflow YAML text.
        .PARAMETER Command
        Command whose quoted or unquoted arguments to collect.
        #>
        function Get-WorkflowDocumentCommand {
            [CmdletBinding()]
            [OutputType([PSCustomObject[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
                [Parameter(Mandatory)][ValidateSet('markdownlint-cli2', 'git add')][string]$Command
            )
            $name = if ($Command -eq 'git add') { 'git[ \t]+add' } else { '(?:\S*/)?markdownlint-cli2' }
            $pattern = '(?m)^[ \t]*(?:-[ \t]+)?(?:run:[ \t]*)?' + $name + '[ \t]+((?:\\(?:\r?\n|[^\r\n])|[^\\\r\n|&;#])+)'
            foreach ($m in [regex]::Matches($Content, $pattern)) {
                $options = $m.Groups[1].Value -replace '\\\r?\n', ''
                $tokens = @([regex]::Matches($options, '"[^"]+"|''[^'']+''|\S+') |
                    ForEach-Object -Process { $_.Value.Trim('"', "'") })
                [pscustomobject]@{ Arguments = $tokens; End = $m.Index + $m.Length }
            }
        }

        <#
        .SYNOPSIS
        Extracts a Markdown generator's targets and command boundary.
        .DESCRIPTION
        Reads single-quoted, double-quoted and unquoted options. Validation-only
        commands never require staging.
        .PARAMETER Content
        Workflow YAML text.
        #>
        function Get-WorkflowMarkdownFix {
            [CmdletBinding()]
            [OutputType([PSCustomObject[]])]
            param ([Parameter(Mandatory)][AllowEmptyString()][string]$Content)
            Get-WorkflowDocumentCommand -Content $Content -Command 'markdownlint-cli2' |
                Where-Object -FilterScript { $_.Arguments -ccontains '--fix' }
        }

        <#
        .SYNOPSIS
        Collects pathspecs from git add commands that can change the index.
        .DESCRIPTION
        Excludes dry runs before combining pathspecs across commands.
        .PARAMETER Content
        Raw workflow YAML text.
        #>
        function Get-WorkflowGitAddArg {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Content
            )
            $stagedArgs = [System.Collections.Generic.List[string]]::new()
            foreach ($add in (Get-WorkflowDocumentCommand -Content $Content -Command 'git add')) {
                $tokens = $add.Arguments
                if ($tokens -ccontains '-n' -or $tokens -ccontains '--dry-run') { continue }
                $stagedArgs.AddRange([string[]]$tokens)
            }
            return $stagedArgs.ToArray()
        }

        <#
        .SYNOPSIS
        Checks staging parity for workflow Markdown auto-fixes.
        .DESCRIPTION
        Requires a subsequent git add in the same job. Validation-only runs need no staging.
        .PARAMETER Content
        Raw workflow YAML text.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-WorkflowDocumentViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            foreach ($fix in (Get-WorkflowMarkdownFix -Content $Content)) {
                $remainingSteps = ($Content.Substring($fix.End) -split '(?m)^[ \t]*steps:[ \t]*(?:#.*)?\r?$', 2)[0]
                $stagedArgs = @(Get-WorkflowGitAddArg -Content $remainingSteps)
                foreach ($g in $fix.Arguments) {
                    if ($g.StartsWith('-')) { continue }
                    if (-not (Test-GitAddCoversLintPattern -LintPattern $g -StagedArgs $stagedArgs)) {
                        $violations.Add("${Path}:1 [M6.6] markdownlint-cli2 lints '$g' but git add does not stage full coverage for '$g'.")
                    }
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks workflow YAML content for curl invocations missing strict HTTPS and TLS 1.2+ flags.
        .DESCRIPTION
        Joins backslash-continued shell lines inside workflow steps, ignores comment lines, and reports [M6.9] for any curl invocation missing --proto '=https' (or "=https") or --tlsv1.2.
        .PARAMETER Content
        Raw workflow YAML text.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-WorkflowCurlTlsViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $lines = $Content -split '\r?\n'
            $i = 0
            while ($i -lt $lines.Length) {
                $line = $lines[$i]
                $startLine = $i + 1
                if ($line -match '^\s*#') {
                    $i++
                    continue
                }
                $combined = $line
                while ($lines[$i] -match '\\\s*$' -and ($i + 1) -lt $lines.Length) {
                    $i++
                    $combined = ($combined -replace '\\\s*$', ' ') + $lines[$i].Trim()
                }
                $i++
                if ($combined -notmatch '(^|[;|&]\s*|\s)curl\s+') {
                    continue
                }
                $hasProto = ($combined -match "--proto\s+'=https'" -or $combined -match '--proto\s+"=https"' -or $combined -match '--proto\s+=https\b')
                $hasTls12 = ($combined -match '--tlsv1\.2\b')
                if (-not $hasProto -or -not $hasTls12) {
                    $violations.Add("${Path}:${startLine} [M6.9] Workflow curl invocation must include --proto '=https' and --tlsv1.2.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks reusable workflows for shared github.workflow concurrency group keys.
        .DESCRIPTION
        Under workflow_call, github.workflow resolves to the caller workflow name, causing parallel reusable
        workflows to collide on one concurrency group and cancel jobs. Requires a static prefix instead.
        .PARAMETER Content
        Raw workflow YAML text.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-ReusableWorkflowConcurrencyViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $isReusable = ($Content -match '(?m)^  workflow_call:')
            $usesCallerName = ($Content -match '(?ms)^concurrency:\r?\n[ \t]+group:[^\r\n]*\$\{\{\s*github\.workflow\s*\}\}')
            if ($isReusable -and $usesCallerName) {
                $violations.Add("${Path}:1 [M6.10] Reusable workflow must use a static concurrency group prefix instead of github.workflow to avoid workflow_call collisions.")
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks workflow YAML content for direct Set-PSRepository calls targeting PSGallery.
        .DESCRIPTION
        Reports [M6.11] for any non-comment line calling Set-PSRepository on PSGallery instead of using ./scripts/Initialize-TrustedPSGallery.ps1.
        .PARAMETER Content
        Raw workflow YAML text.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-UnguardedPSGalleryViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            if ($Content -match '(?im)^[ \t]*[^#\r\n]*\bSet-PSRepository\b[^\r\n]*PSGallery') {
                $violations.Add("${Path}:1 [M6.11] Workflow must use ./scripts/Initialize-TrustedPSGallery.ps1 instead of calling Set-PSRepository directly on PSGallery.")
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks GitHub Actions workflow content for all M6 workflow hygiene rules.
        .DESCRIPTION
        Combines per-step rules (M6.2, M6.4, M6.5), document-level rules (M6.5, M6.6), curl TLS enforcement (M6.9), reusable workflow concurrency prefix checks (M6.10), and guarded PSGallery initialization checks (M6.11).
        .PARAMETER Content
        Raw workflow YAML text.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-WorkflowHygieneViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            foreach ($step in @(Get-WorkflowStepBlock -Content $Content)) {
                foreach ($v in @(Get-SingleWorkflowStepViolation -Step $step -WorkflowContent $Content -Path $Path)) {
                    $violations.Add($v)
                }
            }
            foreach ($v in @(Get-WorkflowDocumentViolation -Content $Content -Path $Path)) {
                $violations.Add($v)
            }
            foreach ($v in @(Get-WorkflowCurlTlsViolation -Content $Content -Path $Path)) {
                $violations.Add($v)
            }
            foreach ($v in @(Get-ReusableWorkflowConcurrencyViolation -Content $Content -Path $Path)) {
                $violations.Add($v)
            }
            foreach ($v in @(Get-UnguardedPSGalleryViolation -Content $Content -Path $Path)) {
                $violations.Add($v)
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Extracts string constant token values from a PowerShell AST subtree.
        .DESCRIPTION
        Returns all StringConstantExpressionAst values inside Node for inspecting git command argument lists and ProcessStartInfo argument arrays.
        .PARAMETER Node
        AST node to inspect.
        #>
        function Get-AstStringConstantValue {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$Node
            )
            return [string[]]@($Node.FindAll({ param($n) $n -is [StringConstantExpressionAst] }, $true) |
                ForEach-Object -Process { $_.Value })
        }

        <#
        .SYNOPSIS
        Checks whether an extracted git argument token list invokes git log --name-only without both -z and --encoding=UTF-8.
        .DESCRIPTION
        Returns true when Values contains both 'log' and '--name-only' while omitting either '-z' or '--encoding=UTF-8'.
        .PARAMETER Values
        String constant token values extracted from a git CommandAst or ProcessStartInfo argument array.
        #>
        function Test-IsUnsafeGitLogNameOnlyArgList {
            [CmdletBinding()]
            [OutputType([bool])]
            param (
                [Parameter()][AllowEmptyCollection()][string[]]$Values = @()
            )
            if (($Values -notcontains 'log') -or ($Values -notcontains '--name-only')) { return $false }
            return (-not ($Values -contains '-z') -or -not ($Values -contains '--encoding=UTF-8'))
        }

        <#
        .SYNOPSIS
        Collects string arguments emitted directly by an array subexpression.
        .DESCRIPTION
        A standalone nested @() emits its elements. A comma group emits its immediate
        elements, so an array retained with a unary comma does not supply individual flags.
        .PARAMETER ArrayExpr
        Argument expression or comma group to inspect.
        #>
        function Get-DirectArrayExpressionStringValue {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][Ast]$ArrayExpr
            )
            if ($ArrayExpr -is [ArrayExpressionAst]) {
                foreach ($stmt in $ArrayExpr.SubExpression.Statements) {
                    if ($stmt -isnot [PipelineAst]) { continue }
                    $expr = $stmt.GetPureExpression()
                    if ($null -ne $expr) { Get-DirectArrayExpressionStringValue -ArrayExpr $expr }
                }
                return
            }
            $elements = if ($ArrayExpr -is [ArrayLiteralAst]) { $ArrayExpr.Elements } else { $ArrayExpr }
            foreach ($element in $elements) {
                if ($element -is [StringConstantExpressionAst]) { $element.Value }
            }
        }

        <#
        .SYNOPSIS
        Checks PowerShell scripts for exact semver git-describe filtering and safe git-log NUL/UTF-8 framing.
        .DESCRIPTION
        Enforces M6.7 rules on git describe --match and direct git log --name-only commands as well as both comma-separated ArrayLiteralAst and newline-separated ArrayExpressionAst argument builders.
        .PARAMETER Content
        PowerShell script text.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-ScriptGitCliViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            if ($Content -match '\bgit\s+describe\b[^\r\n]*--match\b' -and $Content -notmatch '\^v\[0-9\]\+\\\.\[0-9\]\+\\\.\[0-9\]\+\$') {
                $violations.Add("${Path}:1 [M6.7] git describe --match must validate matched tags with exact semver regex ^v[0-9]+\.[0-9]+\.[0-9]+$.")
            }
            $parseErrors = $null
            $ast = [Parser]::ParseInput($Content, [ref]$null, [ref]$parseErrors)
            if ($parseErrors -and $parseErrors.Count -gt 0) { return $violations.ToArray() }
            foreach ($cmd in @($ast.FindAll({ param($n) $n -is [CommandAst] -and $n.GetCommandName() -eq 'git' }, $true))) {
                if (Test-IsUnsafeGitLogNameOnlyArgList -Values @(Get-AstStringConstantValue -Node $cmd)) {
                    $violations.Add("${Path}:$($cmd.Extent.StartLineNumber) [M6.7] git log --name-only must use -z and --encoding=UTF-8.")
                }
            }
            $argumentArrays = $ast.FindAll({
                param($n)
                ($n -is [ArrayLiteralAst] -or $n -is [ArrayExpressionAst]) -and
                    -not ($n.Parent -is [CommandExpressionAst] -and $n.Parent.Parent.Parent.Parent -is [ArrayExpressionAst])
            }, $true)
            foreach ($arr in $argumentArrays) {
                $values = @(Get-DirectArrayExpressionStringValue -ArrayExpr $arr)
                if (Test-IsUnsafeGitLogNameOnlyArgList -Values $values) {
                    $violations.Add("${Path}:$($arr.Extent.StartLineNumber) [M6.7] ProcessStartInfo git log --name-only argument array must include -z and --encoding=UTF-8.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Updates Dockerfile stage instruction and pipefail shell tracking state for one line.
        .DESCRIPTION
        Resets pipefail on FROM boundaries, updates pipefail on every SHELL instruction (including multi-line SHELL continuations), and tracks active instruction names.
        .PARAMETER Line
        Current Dockerfile line text.
        .PARAMETER State
        Mutable hashtable tracking HasPipefail, CurrentInstr, and InContinuation.
        #>
        function Step-DockerfileLineParser {
            [CmdletBinding()]
            [OutputType([void])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Line,
                [Parameter(Mandatory)][hashtable]$State
            )
            if ($State.InContinuation) {
                if ($State.CurrentInstr -eq 'SHELL' -and $Line -match 'pipefail') { $State.HasPipefail = $true }
                return
            }
            if ($Line -match '^\s*$') {
                $State.CurrentInstr = ''
                return
            }
            if ($Line -match '^\s*FROM\s+') {
                $State.HasPipefail = $false
                $State.CurrentInstr = 'FROM'
            } elseif ($Line -match '^\s*SHELL\s+') {
                $State.HasPipefail = ($Line -match 'pipefail')
                $State.CurrentInstr = 'SHELL'
            } elseif ($Line -match '^\s*([A-Za-z]+)\s+') {
                $State.CurrentInstr = $Matches[1].ToUpperInvariant()
            }
        }

        <#
        .SYNOPSIS
        Checks Dockerfile content for effective pipefail SHELL before piped RUN instructions and <= 120 char RUN/ENV/ARG/COPY lines.
        .DESCRIPTION
        Enforces M6.8 container hygiene rules on Docker/Dockerfile, preserving continuation state across Docker full-line comments, updating pipefail on every SHELL instruction, and resetting it on every FROM stage boundary.
        .PARAMETER Content
        Raw Dockerfile text.
        .PARAMETER Path
        Display path for violation messages.
        #>
        function Get-DockerfileHygieneViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
                [Parameter(Mandatory)][string]$Path
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            $lines = $Content -split '\r?\n'
            $state = @{ HasPipefail = $false; CurrentInstr = ''; InContinuation = $false }
            for ($i = 0; $i -lt $lines.Count; $i++) {
                $line = $lines[$i]
                if ($line -match '^\s*#') { continue }
                Step-DockerfileLineParser -Line $line -State $state
                if ($state.CurrentInstr -eq 'RUN' -and $line -match '(?<!\|)\|(?!\|)' -and -not $state.HasPipefail) {
                    $violations.Add("${Path}:$($i + 1) [M6.8] Piped RUN instruction appears without an active pipefail SHELL.")
                }
                if ($state.CurrentInstr -in @('RUN', 'ENV', 'ARG', 'COPY') -and $line.Length -gt 120) {
                    $violations.Add("${Path}:$($i + 1) [M6.8] $($state.CurrentInstr) line length ($($line.Length)) exceeds 120 characters.")
                }
                $state.InContinuation = ($line -match '\\\s*$')
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks release-pipeline workflows for commit pinning, formal verification gating, and Docker summary integrity.
        .DESCRIPTION
        Verifies M6.10 invariants across publish.yml, powershell-docs.yml, release.yml, and formal-verification.yml so releases cannot drift across commits, skip formal verification, or report success when Docker fails.
        .PARAMETER PublishContent
        Raw content of .github/workflows/publish.yml.
        .PARAMETER DocsContent
        Raw content of .github/workflows/powershell-docs.yml.
        .PARAMETER ReleaseContent
        Raw content of .github/workflows/release.yml.
        .PARAMETER FormalContent
        Raw content of .github/workflows/formal-verification.yml.
        #>
        function Get-ReleasePipelineIntegrityViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][AllowEmptyString()][string]$PublishContent,
                [Parameter(Mandatory)][AllowEmptyString()][string]$DocsContent,
                [Parameter(Mandatory)][AllowEmptyString()][string]$ReleaseContent,
                [Parameter(Mandatory)][AllowEmptyString()][string]$FormalContent
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            if ($PublishContent -match 'git\s+merge\s+--ff-only\s+["'']?origin/') {
                $violations.Add('.github/workflows/publish.yml [M6.10] publish.yml must not fast-forward HEAD to origin before tagging a release.')
            }
            if ($DocsContent -notmatch "ref:\s*\$\{\{\s*github\.event_name\s*==\s*'pull_request'\s*&&\s*github\.ref\s*\|\|\s*github\.sha\s*\}\}") {
                $violations.Add('.github/workflows/powershell-docs.yml [M6.10] powershell-docs.yml must pin non-PR checkout ref to github.sha.')
            }
            $hasWorkflowCall = ($FormalContent -match '(?m)^  workflow_call:\s*$')
            $hasFormalJob = ($ReleaseContent -match '(?s)formal-verification:.*?uses:\s*\./\.github/workflows/formal-verification\.yml')
            $hasGatekeeperGate = ($ReleaseContent -match "needs:\s*\[ci,\s*security-analysis,\s*formal-verification\]") -and
                ($ReleaseContent -match "needs\.formal-verification\.result\s*==\s*'success'")
            $hasPublishGate = ($ReleaseContent -match 'needs:\s*\[gatekeeper,\s*security-analysis,\s*docs-generation,\s*ci,\s*formal-verification\]')
            if (-not ($hasWorkflowCall -and $hasFormalJob -and $hasGatekeeperGate -and $hasPublishGate)) {
                $violations.Add('.github/workflows/release.yml [M6.10] release.yml must invoke formal-verification.yml via workflow_call and gate gatekeeper and publish-module on its success.')
            }
            if ($ReleaseContent -notmatch '"\$PROCEED_WITH_RELEASE"\s*==\s*"true"\s*&&\s*"\$MODULE_PUBLISH_RESULT"\s*==\s*"success"\s*&&\s*"\$DOCKER_BUILD_RESULT"\s*==\s*"success"') {
                $violations.Add(".github/workflows/release.yml [M6.10] release.yml Release Summary must require DOCKER_BUILD_RESULT == 'success' before reporting SUCCESS.")
            }
            return $violations.ToArray()
        }
    }

    Context -Name 'Codebase Compliance' -Fixture {
        It -Name 'Keeps gate lint read-only and limits automatic fixes to document generation' -Test {
            $config = Get-Content -LiteralPath (Join-Path -Path $script:RepoRoot -ChildPath '.markdownlint-cli2.yaml') -Raw
            $config | Should -Not -Match -RegularExpression '(?m)^fix:\s*true\b'
            $gate = Get-Content -LiteralPath (Join-Path -Path $script:RepoRoot -ChildPath 'gate.ps1') -Raw
            Test-GateMarkdownLintReadOnly -Content $gate | Should -BeTrue
            foreach ($name in 'powershell-docs', 'prepare-release') {
                $workflow = Get-Content -LiteralPath (Join-Path -Path $script:RepoRoot -ChildPath ".github/workflows/$name.yml") -Raw
                Test-GeneratorMarkdownFix -Content $workflow | Should -BeTrue
            }
        }

        It -Name 'Tracks zero local-only files in Git (M6.1)' -Test {
            $tracked = @(Get-TrackedGitPath -RepositoryRoot $script:RepoRoot)
            $tracked.Count | Should -BeGreaterThan -ExpectedValue 0
            @(Get-LocalOnlyLeakViolation -TrackedPaths $tracked) | Should -BeNullOrEmpty
        }

        It -Name 'Contains zero legacy backticks in tracked shell scripts and hooks (M6.2)' -Test {
            $shellFiles = @(Get-TrackedGitPath -RepositoryRoot $script:RepoRoot -PathSpecs @('*.sh', '.githooks/pre-commit', '.githooks/pre-push'))
            $shellFiles.Count | Should -BeGreaterThan -ExpectedValue 0
            $violations = [System.Collections.Generic.List[string]]::new()
            foreach ($rel in $shellFiles) {
                $content = Get-Content -LiteralPath (Join-Path -Path $script:RepoRoot -ChildPath $rel) -Raw -Encoding utf8
                foreach ($v in @(Get-ShellBacktickViolation -Content $content -Path $rel)) { $violations.Add($v) }
            }
            if ($violations.Count -gt 0) { throw ($violations -join [Environment]::NewLine) }
        }

        It -Name 'Satisfies workflow hygiene rules across all .github/workflows/*.yml files (M6.2, M6.4-M6.6)' -Test {
            $workflows = @(Get-ChildItem -LiteralPath (Join-Path -Path $script:RepoRoot -ChildPath '.github/workflows') -File -Filter '*.yml')
            $workflows.Count | Should -BeGreaterThan -ExpectedValue 0
            $violations = [System.Collections.Generic.List[string]]::new()
            foreach ($wf in $workflows) {
                $content = Get-Content -LiteralPath $wf.FullName -Raw -Encoding utf8
                foreach ($v in @(Get-WorkflowHygieneViolation -Content $content -Path ".github/workflows/$($wf.Name)")) {
                    $violations.Add($v)
                }
            }
            if ($violations.Count -gt 0) { throw ($violations -join [Environment]::NewLine) }
        }

        It -Name 'Satisfies Git CLI framing rules across scripts/*.ps1 (M6.7)' -Test {
            $scripts = @(Get-ChildItem -LiteralPath (Join-Path -Path $script:RepoRoot -ChildPath 'scripts') -File -Filter '*.ps1')
            $scripts.Count | Should -BeGreaterThan -ExpectedValue 0
            $violations = [System.Collections.Generic.List[string]]::new()
            foreach ($sc in $scripts) {
                $content = Get-Content -LiteralPath $sc.FullName -Raw -Encoding utf8
                foreach ($v in @(Get-ScriptGitCliViolation -Content $content -Path "scripts/$($sc.Name)")) {
                    $violations.Add($v)
                }
            }
            if ($violations.Count -gt 0) { throw ($violations -join [Environment]::NewLine) }
        }

        It -Name 'Satisfies Dockerfile pipefail and line-length hygiene rules (M6.8)' -Test {
            $dockerfile = Join-Path -Path $script:RepoRoot -ChildPath 'Docker/Dockerfile'
            Test-Path -LiteralPath $dockerfile | Should -BeTrue
            $content = Get-Content -LiteralPath $dockerfile -Raw -Encoding utf8
            @(Get-DockerfileHygieneViolation -Content $content -Path 'Docker/Dockerfile') | Should -BeNullOrEmpty
        }

        It -Name 'Enforces release commit pinning, formal verification gating, and Docker summary integrity (M6.10)' -Test {
            $publishContent = Get-Content -LiteralPath (Join-Path -Path $script:RepoRoot -ChildPath '.github/workflows/publish.yml') -Raw -Encoding utf8
            $docsContent = Get-Content -LiteralPath (Join-Path -Path $script:RepoRoot -ChildPath '.github/workflows/powershell-docs.yml') -Raw -Encoding utf8
            $releaseContent = Get-Content -LiteralPath (Join-Path -Path $script:RepoRoot -ChildPath '.github/workflows/release.yml') -Raw -Encoding utf8
            $formalContent = Get-Content -LiteralPath (Join-Path -Path $script:RepoRoot -ChildPath '.github/workflows/formal-verification.yml') -Raw -Encoding utf8
            $violations = @(Get-ReleasePipelineIntegrityViolation -PublishContent $publishContent -DocsContent $docsContent -ReleaseContent $releaseContent -FormalContent $formalContent)
            $violations | Should -BeNullOrEmpty
        }
    }

    Context -Name 'Rule Checker Adversarial Verification' -Fixture {
        It -Name 'Checks multiline Markdown linter arguments in the gate: <Case>' -ForEach @(
            @{ Case = 'validation'; Extra = ''; ReadOnly = $true }
            @{ Case = 'fix on another line'; Extra = "'--fix'"; ReadOnly = $false }
        ) -Test {
            $source = "Invoke-ExternalLinterCommand -CommandName 'markdownlint-cli2' -Arguments @(`n    'README.md'`n    $Extra`n)"
            Test-GateMarkdownLintReadOnly -Content $source | Should -Be -ExpectedValue $ReadOnly
        }

        It -Name 'Recognizes generator options independently of glob quoting: <Case>' -ForEach @(
            @{ Case = 'single quotes'; Options = "'docs/*.md' --fix"; Fix = $true }
            @{ Case = 'double quotes'; Options = '"docs/*.md" --fix'; Fix = $true }
            @{ Case = 'flag first'; Options = '--fix "docs/*.md"'; Fix = $true }
            @{ Case = 'validation'; Options = '"docs/*.md"'; Fix = $false }
            @{ Case = 'comment'; Options = '"docs/*.md" # --fix'; Fix = $false }
        ) -Test {
            Test-GeneratorMarkdownFix -Content "- run: ./node_modules/.bin/markdownlint-cli2 $Options" | Should -Be -ExpectedValue $Fix
        }

        It -Name 'Keeps continued Markdown arguments and their original boundary: <Ending>' -ForEach @(
            @{ Ending = 'LF'; Eol = "`n" }
            @{ Ending = 'CRLF'; Eol = "`r`n" }
        ) -Test {
            $command = "- run: |$Eol    ./node_modules/.bin/markdownlint-cli2 \$Eol      " + '"docs/*.md" "docs/cmdlets/*.md" --fix'
            $workflow = $command + ' || EXIT_CODE=$?' + $Eol + '    git add docs/*.md docs/cmdlets/*.md'
            Test-GeneratorMarkdownFix -Content $workflow | Should -BeTrue
            $fix = Get-WorkflowMarkdownFix -Content $workflow
            $fix.End | Should -Be -ExpectedValue ($command.Length + 1)
            $fix.Arguments | Should -Be -ExpectedValue @('docs/*.md', 'docs/cmdlets/*.md', '--fix')
            @(Get-WorkflowDocumentViolation -Content $workflow -Path 'docs.yml') | Should -BeNullOrEmpty
        }

        It -Name 'Checks all continued Markdown and staging arguments: <Case>' -ForEach @(
            @{ Case = 'missing target'; Stage = 'git add docs/*.md'; Count = 1 }
            @{ Case = 'staged on next line'; Stage = "git add docs/*.md \`n      docs/cmdlets/*.md"; Count = 0 }
            @{ Case = 'dry run on next line'; Stage = "git add docs/ \`n      --dry-run"; Count = 2 }
        ) -Test {
            $workflow = "- run: |`n    git add docs/`n    markdownlint-cli2 --fix \`n      'docs/*.md' \`n      'docs/cmdlets/*.md'`n    $Stage"
            $issues = @(Get-WorkflowDocumentViolation -Content $workflow -Path 'docs.yml')
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { ($issues -join "`n") | Should -Match -RegularExpression '\[M6\.6\].*docs/cmdlets/\*\.md' }
        }

        It -Name 'Does not read --fix across a shell boundary: <Case>' -ForEach @(
            @{ Case = 'trailing space'; End = '\ ' }
            @{ Case = 'escaped backslash'; End = '\\' }
            @{ Case = 'comment'; End = '# \' }
            @{ Case = 'other command'; End = '|| echo \' }
        ) -Test {
            Test-GeneratorMarkdownFix -Content "- run: |`n    markdownlint-cli2 docs/*.md $End`n      --fix" | Should -BeFalse
        }

        It -Name 'Checks the release tag lookup: <Case>' -ForEach @(
            @{ Case = 'without guard'; Guard = ''; Count = 1 }
            @{ Case = 'guarded'; Guard = 'if ($LASTEXITCODE -ne 0) { throw "tag lookup failed" }'; Count = 0 }
        ) -Test {
            $query = '$tagExists = @(git tag --list "v$next")'
            $workflow = "- shell: pwsh`n  run: |`n    $query`n    $Guard`n    Write-Output 'next_version'"
            $issues = @(Get-WorkflowHygieneViolation -Content $workflow -Path 'prepare-release.yml')
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M6\.4\].*without handling' }
        }

        It -Name 'Keeps Markdown staging in the generator job: <Case>' -ForEach @(
            @{ Case = 'next step'; Boundary = ''; Count = 0 }
            @{ Case = 'next job'; Boundary = "`n  commit:`n    runs-on: ubuntu-26.04`n    steps:"; Count = 1 }
        ) -Test {
            $workflow = "jobs:`n  generate:`n    runs-on: ubuntu-26.04`n    steps:`n      - run: markdownlint-cli2 'docs/*.md' --fix$Boundary`n      - run: git add docs/*.md"
            $issues = @(Get-WorkflowHygieneViolation -Content $workflow -Path 'docs.yml')
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M6\.6\].*docs/\*\.md' }
        }

        It -Name 'Accepts a saved Git result only if checked before reassignment: <Case>' -ForEach @(
            @{ Case = 'tested'; Guard = 'if ($rc) { throw "query failed" }'; Valid = $true }
            @{ Case = 'diagnostic'; Guard = 'Write-Output $rc'; Valid = $false }
            @{ Case = 'reassigned'; Guard = '$rc = 0; if ($rc) { throw "query failed" }'; Valid = $false }
        ) -Test {
            $code = 'try { git diff --quiet } finally { $rc = $LASTEXITCODE; git status }; ' + $Guard
            $problem = Get-PwshGitQueryProblem -RunText $code
            if ($Valid) { $problem | Should -BeNullOrEmpty }
            else { $problem | Should -Match -RegularExpression 'without handling' }
        }

        It -Name 'Starts a separate shell-first step and checks its own run block' -Test {
            $workflow = "- run: echo ok`n- shell: pwsh`n  run: |`n    git diff --quiet"
            $steps = @(Get-WorkflowStepBlock -Content $workflow)
            $steps.Count | Should -Be -ExpectedValue 2
            $steps[1].Shell | Should -Be -ExpectedValue 'pwsh'
            $steps[1].RunLines[0].Trim() | Should -Be -ExpectedValue 'git diff --quiet'
            @(Get-WorkflowHygieneViolation -Content $workflow -Path 'shell.yml') | Should -Match -RegularExpression 'shell.yml:2 \[M6\.4\]'
        }

        It -Name 'Audits PowerShell workflow expressions: <Case>' -ForEach @(
            @{ Case = 'single quotes'; Code = '$tag = ''${{ inputs.tag }}''; git diff --quiet'; Reason = 'without handling' }
            @{ Case = 'double quotes'; Code = '$tag = "${{ inputs.tag }}"; git diff --quiet'; Reason = 'without handling' }
            @{ Case = 'handled'; Code = '$tag = ''${{ inputs.tag }}''; git diff --quiet; if ($LASTEXITCODE) { throw "diff" }'; Reason = '' }
            @{ Case = 'invalid syntax'; Code = 'if ( { git diff --quiet'; Reason = 'could not parse' }
        ) -Test {
            $wf = "- name: Tag`n  shell: pwsh`n  run: |`n    $Code"
            $issues = @(Get-WorkflowHygieneViolation -Content $wf -Path 'tag.yml')
            if ($Reason) { $issues | Should -Match -RegularExpression "\[M6\.4\].*$Reason" }
            else { $issues | Should -BeNullOrEmpty }
        }

        It -Name 'Checks the release target after scalar normalization: <Case>' -ForEach @(
            @{ Case = 'empty'; Target = "''"; Count = 1 }
            @{ Case = 'spaces'; Target = '"   " # empty'; Count = 1 }
            @{ Case = 'comment'; Target = '# unset'; Count = 1 }
            @{ Case = 'commit reference'; Target = '${{ steps.push_changes.outputs.commit_sha }}'; Count = 0 }
        ) -Test {
            $wf = "- uses: softprops/action-gh-release@sha`n  with:`n    target_commitish: $Target"
            $issues = @(Get-WorkflowHygieneViolation -Content $wf -Path 'release.yml')
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M6\.5\].*target_commitish' }
        }

        It -Name 'Checks fetch order within the comparing step: <Case>' -ForEach @(
            @{ Case = 'publish order'; First = $true; Split = $false; Mask = ''; Count = 0 }
            @{ Case = 'reversed'; First = $false; Split = $false; Mask = ''; Count = 1 }
            @{ Case = 'unrelated step'; First = $true; Split = $true; Mask = ''; Count = 1 }
            @{ Case = 'masked failure'; First = $true; Split = $false; Mask = ' || true'; Count = 1 }
        ) -Test {
            $fetch = 'set -e' + "`n    " + 'git fetch origin "$REF_NAME"' + $Mask
            $compare = 'AHEAD_COUNT=$(git rev-list --count "origin/$REF_NAME..HEAD")'
            $separator = if ($Split) { "`n- run: |`n    " } else { "`n    " }
            $commands = if ($First) { $fetch, $compare } else { $compare, $fetch }
            $wf = "- run: |`n    " + ($commands -join $separator)
            $issues = @(Get-WorkflowHygieneViolation -Content $wf -Path 'publish.yml')
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M6\.5\].*fetching origin' }
        }

        It -Name 'Checks staging for Markdown generators: <Case>' -ForEach @(
            @{ Case = 'no staging'; Flags = '--fix'; Stage = ''; Count = 1 }
            @{ Case = 'short dry run'; Flags = '--fix'; Stage = 'git add -n docs/'; Count = 1 }
            @{ Case = 'long dry run'; Flags = '--fix'; Stage = 'git add --dry-run docs/'; Count = 1 }
            @{ Case = 'wrong extension'; Flags = '--fix'; Stage = "git add 'docs/**/*.txt'"; Count = 1 }
            @{ Case = 'wrong directory'; Flags = '--fix'; Stage = 'git add elsewhere/**/*.md'; Count = 1 }
            @{ Case = 'recursive'; Flags = '--fix'; Stage = "git add 'docs/**/*.md'"; Count = 0 }
            @{ Case = 'exact'; Flags = '--fix'; Stage = 'git add docs/cmdlets/*.md'; Count = 0 }
            @{ Case = 'continued staging'; Flags = '--fix'; Stage = "git add docs/*.md \`n      docs/cmdlets/*.md"; Count = 0 }
            @{ Case = 'continued dry run'; Flags = '--fix'; Stage = "git add docs/ \`n      -n"; Count = 1 }
            @{ Case = 'parent'; Flags = '--fix'; Stage = 'git add docs/'; Count = 0 }
            @{ Case = 'validation only'; Flags = ''; Stage = 'git add CHANGELOG.md'; Count = 0 }
        ) -Test {
            $wf = "- run: |`n    markdownlint-cli2 `"docs/cmdlets/*.md`" $Flags`n    $Stage"
            $issues = @(Get-WorkflowHygieneViolation -Content $wf -Path 'docs.yml')
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M6\.6\].*docs/cmdlets/\*\.md' }
        }

        It -Name 'Keeps shell metadata outside a run-first scalar and body text inside it' -Test {
            $workflow = "      - run: |`n          git diff --quiet`n        shell: pwsh"
            $steps = @(Get-WorkflowStepBlock -Content $workflow)
            $steps[0].Shell | Should -Be -ExpectedValue 'pwsh'
            $steps[0].RunLines.Count | Should -Be -ExpectedValue 1
            @(Get-WorkflowHygieneViolation -Content $workflow -Path 'run.yml') | Should -Match -RegularExpression '\[M6\.4\]'
        }

        It -Name 'Does not let a recursive Git glob claim files at the directory root' -Test {
            Test-GitAddCoversLintPattern -LintPattern 'docs/*.md' -StagedArgs 'docs/**/*.md' | Should -BeFalse
            Test-GitAddCoversLintPattern -LintPattern 'docs/*.md' -StagedArgs 'docs/**' | Should -BeTrue
        }

        It -Name 'Checks staging after the fix and accepts single-quoted globs' -Test {
            $wf = "- run: |`n    git add docs/`n    markdownlint-cli2 --fix 'docs/cmdlets/*.md'"
            @(Get-WorkflowHygieneViolation -Content $wf -Path 'docs.yml') | Should -Match -RegularExpression '\[M6\.6\].*docs/cmdlets'
        }

        It -Name 'Requires a nonempty release token when the workflow supplies one' -Test {
            $wf = @'
env:
  RELEASE: ${{ secrets.RELEASE_TOKEN }}
steps:
  - uses: softprops/action-gh-release@sha
    with:
      target_commitish: main
      token: '' # empty
'@
            @(Get-WorkflowHygieneViolation -Content $wf -Path 'token.yml') | Should -Match -RegularExpression '\[M6\.5\].*with.token'
        }

        It -Name 'Tracks the git result through <Case>' -ForEach @(
            @{ Case = 'overwriting finally'; Code = 'try { git diff --quiet } finally { git status --short | Out-Null }'; Valid = $false }
            @{ Case = 'transparent finally'; Code = 'try { git diff --quiet } finally { Write-Verbose done }'; Valid = $true }
            @{ Case = 'unused capture in finally'; Code = 'try { git diff --quiet } finally { $rc = $LASTEXITCODE; git status }'; Valid = $false }
            @{ Case = 'subsequent switch clause'; Code = 'switch (1) { 1 { git diff --quiet } 1 { git status } }'; Valid = $false }
            @{ Case = 'repeated switch input'; Code = 'switch ($items) { 1 { git diff --quiet } }'; Valid = $false }
            @{ Case = 'switch with break'; Code = 'switch ($items) { 1 { git diff --quiet; break } 1 { git status } }'; Valid = $true }
            @{ Case = 'single switch value'; Code = 'switch (1) { 1 { git diff --quiet } 1 { Write-Verbose done } }'; Valid = $true }
        ) -Test {
            $problem = Get-PwshGitQueryProblem -RunText ($Code + '; if ($LASTEXITCODE) { throw "failed" }')
            if ($Valid) { $problem | Should -BeNullOrEmpty }
            else { $problem | Should -Match -RegularExpression 'without handling' }
        }

        It -Name 'Collects direct Git argument groups: <Case>' -ForEach @(
            @{ Case = 'comma flags'; ArgsText = "'log'`n'--name-only'`n'-z', '--encoding=UTF-8'"; Count = 0 }
            @{ Case = 'comma command'; ArgsText = "'log', '--name-only'`n'-z'`n'--encoding=UTF-8'"; Count = 0 }
            @{ Case = 'missing flag'; ArgsText = "'log', '-z'`n'--name-only'"; Count = 1 }
            @{ Case = 'direct nested flags'; ArgsText = "'log'`n'--name-only'`n@('-z', '--encoding=UTF-8')"; Count = 0 }
            @{ Case = 'direct nested command'; ArgsText = "@('log', '--name-only')`n'-z', '--encoding=UTF-8'"; Count = 0 }
            @{ Case = 'nested command missing z'; ArgsText = "@('log', '--name-only')`n'--encoding=UTF-8'"; Count = 1 }
            @{ Case = 'retained nested object'; ArgsText = "'log'`n'--name-only'`n,@('-z', '--encoding=UTF-8')"; Count = 1 }
            @{ Case = 'missing flag in nested group'; ArgsText = "'log'`n'--name-only'`n@('--encoding=UTF-8')"; Count = 1 }
        ) -Test {
            $issues = @(Get-ScriptGitCliViolation -Content ('$gitArgs = @(' + $ArgsText + ')') -Path 'query.ps1')
            $issues.Count | Should -Be -ExpectedValue $Count
            if ($Count) { $issues[0] | Should -Match -RegularExpression '\[M6\.7\]' }
        }

        It -Name 'Detects local-only leaks and legacy shell backticks across run: |, run: |-, and heredocs mentioning shell: pwsh while allowing escaped Markdown backticks (M6.1, M6.2)' -Test {
            @(Get-LocalOnlyLeakViolation -TrackedPaths @('BridgeWatcher/BridgeWatcher.psd1', '.agents/skills/foo/SKILL.md', 'AGENTS.md')).Count | Should -Be -ExpectedValue 2
            $bt = [char]96
            $badSh = "TAG=v1`nOUT=${bt}echo hi${bt}"
            @(Get-ShellBacktickViolation -Content $badSh -Path 'test.sh') | Should -Match -RegularExpression '\[M6\.2\]'

            $escapedMd = "echo `"- Event: \${bt}push\${bt}`""
            @(Get-ShellBacktickViolation -Content $escapedMd -Path 'test.sh') | Should -BeNullOrEmpty

            $wfPipe = "jobs:`n  b:`n    steps:`n      - name: Pipe`n        run: |`n          OUT=${bt}echo hi${bt}"
            $wfPipeStrip = "jobs:`n  b:`n    steps:`n      - name: PipeStrip`n        run: |-`n          OUT=${bt}echo hi${bt}"
            $wfHeredoc = "jobs:`n  b:`n    steps:`n      - name: Heredoc`n        run: |`n          cat <<'EOF'`n          shell: pwsh`n          EOF`n          OUT=${bt}echo hi${bt}"
            @(Get-WorkflowHygieneViolation -Content $wfPipe -Path 'pipe.yml') | Should -Match -RegularExpression '\[M6\.2\]'
            @(Get-WorkflowHygieneViolation -Content $wfPipeStrip -Path 'pipestrip.yml') | Should -Match -RegularExpression '\[M6\.2\]'
            @(Get-WorkflowHygieneViolation -Content $wfHeredoc -Path 'heredoc.yml') | Should -Match -RegularExpression '\[M6\.2\]'
        }

        It -Name 'Detects pwsh LASTEXITCODE leaks, spoofed release-body keys, and partial staging while accepting conditional fall-through handlers and parent-dir staging (M6.4-M6.6)' -Test {
            $badWf = @'
jobs:
  release:
    env:
      T: ${{ secrets.RELEASE_TOKEN }}
    steps:
      - name: Check ref
        shell: pwsh
        run: |
          git rev-parse --verify refs/tags/v1.0.0
      - name: Check ahead
        run: |
          git rev-list --count "origin/$REF_NAME..HEAD"
      - name: Release
        uses: softprops/action-gh-release@sha
        with:
          tag_name: v1.0.0
          body: |
            target_commitish: notes
            token: fake
      - name: Lint partial
        run: |
          markdownlint-cli2 "docs/*.md" "docs/cmdlets/*.md" --fix
          git add docs/*.md
'@
            $v = @(Get-WorkflowHygieneViolation -Content $badWf -Path 'bad.yml')
            ($v -join "`n") | Should -Match -RegularExpression '\[M6\.4\]'
            ($v -join "`n") | Should -Match -RegularExpression '\[M6\.5\].*token'
            ($v -join "`n") | Should -Match -RegularExpression '\[M6\.5\].*generate_release_notes'
            ($v -join "`n") | Should -Match -RegularExpression '\[M6\.5\].*target_commitish'
            ($v -join "`n") | Should -Match -RegularExpression '\[M6\.5\].*fetching origin'
            ($v -join "`n") | Should -Match -RegularExpression '\[M6\.6\].*docs/cmdlets/\*\.md'

            $diagMentionWf = @'
jobs:
  check:
    steps:
      - name: Diagnostic mention only
        shell: pwsh
        run: |
          git diff --quiet
          Write-Output '$LASTEXITCODE'
'@
            @(Get-WorkflowHygieneViolation -Content $diagMentionWf -Path 'diag.yml') | Should -Match -RegularExpression '\[M6\.4\]'

            $unrelatedGuardWf = @'
jobs:
  check:
    steps:
      - name: Guard belongs to second git command
        shell: pwsh
        run: |
          git diff --quiet
          git status --short
          if ($LASTEXITCODE -ne 0) { throw 'status failed' }
'@
            @(Get-WorkflowHygieneViolation -Content $unrelatedGuardWf -Path 'unrelated.yml') | Should -Match -RegularExpression '\[M6\.4\]'

            $parentDirStageWf = @'
jobs:
  docs:
    steps:
      - name: Lint and stage parent dir
        run: |
          markdownlint-cli2 "docs/*.md" "docs/cmdlets/*.md" --fix
          git add docs/
      - name: Handled pwsh git query after conditional
        shell: pwsh
        run: |
          if ($true) { git diff --quiet }
          if ($LASTEXITCODE -ne 0) { Write-Output 'changed' }
          $global:LASTEXITCODE = 0
'@
            @(Get-WorkflowHygieneViolation -Content $parentDirStageWf -Path 'good.yml') | Should -BeNullOrEmpty
        }

        It -Name 'Detects missing -z or --encoding=UTF-8 in comma or newline ProcessStartInfo arrays and Dockerfile shell replacements while preserving comment continuations (M6.7, M6.8)' -Test {
            @(Get-ScriptGitCliViolation -Content "git describe --tags --match 'v*'" -Path 's.ps1') | Should -Match -RegularExpression '\[M6\.7\]'
            @(Get-ScriptGitCliViolation -Content 'git log --name-only HEAD~1..HEAD' -Path 's.ps1') | Should -Match -RegularExpression '\[M6\.7\]'

            $missingZ = @'
$startInfo = [System.Diagnostics.ProcessStartInfo]::new('git')
$gitArgs = @('-C', $RepositoryPath, 'log', $RangeSpec, '--no-merges', '--encoding=UTF-8', '--name-only')
'@
            @(Get-ScriptGitCliViolation -Content $missingZ -Path 's.ps1') | Should -Match -RegularExpression '\[M6\.7\]'

            $missingUtf8 = @'
$startInfo = [System.Diagnostics.ProcessStartInfo]::new('git')
$gitArgs = @('-C', $RepositoryPath, 'log', $RangeSpec, '--no-merges', '--name-only', '-z')
'@
            @(Get-ScriptGitCliViolation -Content $missingUtf8 -Path 's.ps1') | Should -Match -RegularExpression '\[M6\.7\]'

            $newlineMissing = @'
$gitArgs = @(
    'log'
    '--name-only'
)
'@
            @(Get-ScriptGitCliViolation -Content $newlineMissing -Path 's.ps1') | Should -Match -RegularExpression '\[M6\.7\]'

            $validGitArgs = @'
$startInfo = [System.Diagnostics.ProcessStartInfo]::new('git')
$gitArgs = @('-C', $RepositoryPath, 'log', $RangeSpec, '--no-merges', '--encoding=UTF-8', '--name-only', '-z')
'@
            @(Get-ScriptGitCliViolation -Content $validGitArgs -Path 's.ps1') | Should -BeNullOrEmpty

            $goodDocker = "FROM alpine:3.20`nSHELL [`"/bin/ash`", \`n# Explain shell options`n`"-eo`", `"pipefail`", `"-c`"]`nRUN false | true"
            @(Get-DockerfileHygieneViolation -Content $goodDocker -Path 'Dockerfile') | Should -BeNullOrEmpty

            $replacedShellDocker = "FROM alpine:3.20`nSHELL [`"/bin/ash`", `"-eo`", `"pipefail`", `"-c`"]`nSHELL [`"/bin/sh`", `"-c`"]`nRUN false | true"
            @(Get-DockerfileHygieneViolation -Content $replacedShellDocker -Path 'Dockerfile') | Should -Match -RegularExpression '\[M6\.8\].*pipefail'

            $newStageDocker = "FROM alpine:3.20 AS build`nSHELL [`"/bin/ash`", `"-eo`", `"pipefail`", `"-c`"]`nFROM alpine:3.20`nRUN false | true"
            @(Get-DockerfileHygieneViolation -Content $newStageDocker -Path 'Dockerfile') | Should -Match -RegularExpression '\[M6\.8\].*pipefail'

            $longLineDocker = "FROM alpine:3.20`nRUN " + ('x' * 125)
            @(Get-DockerfileHygieneViolation -Content $longLineDocker -Path 'Dockerfile') | Should -Match -RegularExpression 'exceeds 120'
        }

        It -Name 'Requires strict HTTPS and TLS 1.2+ flags on workflow curl invocations (M6.9)' -Test {
            $insecureCurl = "steps:`n  - run: |`n      curl -fsSL https://example.com/file.tar.gz -o file.tar.gz"
            @(Get-WorkflowCurlTlsViolation -Content $insecureCurl -Path 'wf.yml') | Should -Match -RegularExpression '\[M6\.9\]'

            $missingTls = "steps:`n  - run: curl --proto '=https' -fsSL https://example.com/file.tar.gz"
            @(Get-WorkflowCurlTlsViolation -Content $missingTls -Path 'wf.yml') | Should -Match -RegularExpression '\[M6\.9\]'

            $secureMultiline = "steps:`n  - run: |`n      curl --proto '=https' --tlsv1.2 \`n        -fsSL https://example.com/file.tar.gz -o file.tar.gz"
            @(Get-WorkflowCurlTlsViolation -Content $secureMultiline -Path 'wf.yml') | Should -BeNullOrEmpty

            $commentOnly = "# curl -fsSL https://example.com"
            @(Get-WorkflowCurlTlsViolation -Content $commentOnly -Path 'wf.yml') | Should -BeNullOrEmpty
        }

        It -Name 'Detects release fast-forward drift, moving docs ref, missing formal gate, and Docker-blind summary (M6.10)' -Test {
            $validPublish = 'echo "No version commit to push; keeping HEAD pinned at $(git rev-parse HEAD)."'
            $validDocs = "ref: `${{ github.event_name == 'pull_request' && github.ref || github.sha }}"
            $validFormal = "on:`n  workflow_dispatch:`n  workflow_call:`n"
            $validRelease = @'
jobs:
  formal-verification:
    uses: ./.github/workflows/formal-verification.yml
  gatekeeper:
    needs: [ci, security-analysis, formal-verification]
    if: needs.ci.result == 'success' && needs.security-analysis.result == 'success' && needs.formal-verification.result == 'success'
  publish-module:
    needs: [gatekeeper, security-analysis, docs-generation, ci, formal-verification]
  release-summary:
    steps:
      - run: |
          if [[ "$PROCEED_WITH_RELEASE" == "true" && "$MODULE_PUBLISH_RESULT" == "success" && "$DOCKER_BUILD_RESULT" == "success" ]]; then
            echo ok
          fi
'@
            @(Get-ReleasePipelineIntegrityViolation -PublishContent $validPublish -DocsContent $validDocs -ReleaseContent $validRelease -FormalContent $validFormal) | Should -BeNullOrEmpty

            $driftPublish = 'git merge --ff-only "origin/$REF_NAME"'
            @(Get-ReleasePipelineIntegrityViolation -PublishContent $driftPublish -DocsContent $validDocs -ReleaseContent $validRelease -FormalContent $validFormal) | Should -Match -RegularExpression '\[M6\.10\].*fast-forward'

            $movingDocs = "ref: `${{ github.event_name == 'pull_request' && github.ref || (github.head_ref || github.ref_name) }}"
            @(Get-ReleasePipelineIntegrityViolation -PublishContent $validPublish -DocsContent $movingDocs -ReleaseContent $validRelease -FormalContent $validFormal) | Should -Match -RegularExpression '\[M6\.10\].*github\.sha'

            $noWorkflowCallFormal = "on:`n  workflow_dispatch:`n"
            @(Get-ReleasePipelineIntegrityViolation -PublishContent $validPublish -DocsContent $validDocs -ReleaseContent $validRelease -FormalContent $noWorkflowCallFormal) | Should -Match -RegularExpression '\[M6\.10\].*formal-verification\.yml'

            $missingGatekeeperFormal = $validRelease -replace 'needs: \[ci, security-analysis, formal-verification\]', 'needs: [ci, security-analysis]'
            @(Get-ReleasePipelineIntegrityViolation -PublishContent $validPublish -DocsContent $validDocs -ReleaseContent $missingGatekeeperFormal -FormalContent $validFormal) | Should -Match -RegularExpression '\[M6\.10\].*formal-verification\.yml'

            $dockerBlindRelease = $validRelease -replace ' && "\$DOCKER_BUILD_RESULT" == "success"', ''
            @(Get-ReleasePipelineIntegrityViolation -PublishContent $validPublish -DocsContent $validDocs -ReleaseContent $dockerBlindRelease -FormalContent $validFormal) | Should -Match -RegularExpression '\[M6\.10\].*DOCKER_BUILD_RESULT'
        }

        It -Name 'Detects shared github.workflow concurrency groups in reusable workflows (M6.10)' -Test {
            $badReusable = "on:`n  workflow_call:`nconcurrency:`n  group: `${{ github.workflow }}-`${{ github.run_id }}`n"
            @(Get-ReusableWorkflowConcurrencyViolation -Content $badReusable -Path 'ci.yml') | Should -Match -RegularExpression '\[M6\.10\].*concurrency group prefix'

            $goodReusable = "on:`n  workflow_call:`nconcurrency:`n  group: ci-`${{ github.run_id }}`n"
            @(Get-ReusableWorkflowConcurrencyViolation -Content $goodReusable -Path 'ci.yml') | Should -BeNullOrEmpty
        }

        It -Name 'Requires guarded PSGallery initialization instead of direct Set-PSRepository calls (M6.11)' -Test {
            foreach ($bad in @(
                'Set-PSRepository -Name PSGallery -InstallationPolicy Trusted',
                "Set-PSRepository -Name 'PSGallery' -InstallationPolicy Trusted"
            )) {
                @(Get-UnguardedPSGalleryViolation -Content "steps:`n  - run: |`n      $bad`n" -Path 'ci.yml') |
                    Should -Match -RegularExpression '\[M6\.11\].*Initialize-TrustedPSGallery\.ps1'
            }

            @(Get-UnguardedPSGalleryViolation -Content "steps:`n  - run: |`n      & ./scripts/Initialize-TrustedPSGallery.ps1`n" -Path 'ci.yml') |
                Should -BeNullOrEmpty
        }
    }
}
