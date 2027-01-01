using namespace System.Management.Automation.Language

$script:DiagnosticOnlyCommands = @(
    'Write-Output', 'Write-Host', 'Write-Verbose', 'Write-Debug', 'Write-Information', 'Write-Warning'
)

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

Export-ModuleMember -Function @(
    'Test-LineHasShellBacktick',
    'Get-WorkflowStepBlock',
    'Get-PwshGitQueryProblem',
    'Test-GitAddCoversLintPattern',
    'Get-WorkflowMarkdownFix',
    'Get-WorkflowDocumentViolation',
    'Get-WorkflowCurlTlsViolation',
    'Get-ReusableWorkflowConcurrencyViolation',
    'Get-UnguardedPSGalleryViolation',
    'Get-WorkflowHygieneViolation',
    'Get-ReleasePipelineIntegrityViolation'
)
