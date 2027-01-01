using namespace System.Management.Automation.Language

Describe -Name 'Workflow and Repository Hygiene Guardrails (M6)' -Fixture {
    BeforeAll -ScriptBlock {
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'PowerShellStyle.psm1') -Force
        Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'WorkflowHygiene.psm1') -Force
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath
        $script:LocalOnlyPattern = '^(\.agents/|docs/adr/|AGENTS\.md$|CONTEXT\.md$|CLAUDE\.md$|\.claude/|\.cursorrules$|\.cursor/|GEMINI\.md$|\.gemini/|\.github/copilot-instructions\.md$|\.github/instructions/|\.windsurfrules$|\.clinerules$|\.aider|\.coderabbit\.yaml$|LESSONS_LEARNT\.md$|HANDOFF\.md$|prompts/|scratch/)'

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
