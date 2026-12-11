Describe -Name 'Workflow and Repository Hygiene Guardrails (M6)' -Fixture {
    BeforeAll -ScriptBlock {
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath
        $script:LocalOnlyPattern = '^(\.agents/|docs/adr/|AGENTS\.md$|LESSONS_LEARNT\.md$|HANDOFF\.md$|prompts/|scratch/)'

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
        Extracts workflow step run blocks along with their effective shell and step metadata.
        .DESCRIPTION
        Parses GitHub Actions workflow YAML lines into step entries with StartLine, Shell, Uses, RunLines, and RawLines.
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
            $current = $null
            $inRun = $false
            $runIndent = -1
            for ($i = 0; $i -lt $lines.Count; $i++) {
                $line = $lines[$i]
                if ($line -match '^(\s*)-\s+(name|id|uses|run|if):\s*(.*)$') {
                    if ($null -ne $current) { $steps.Add($current) }
                    $current = [PSCustomObject]@{
                        StartLine = $i + 1
                        Shell     = 'bash'
                        Uses      = ''
                        RunLines  = [System.Collections.Generic.List[string]]::new()
                        RawLines  = [System.Collections.Generic.List[string]]::new()
                    }
                    $inRun = $false
                }
                if ($null -eq $current) { continue }
                $current.RawLines.Add($line)
                if ($line -match '^\s+shell:\s*([^\s#]+)') { $current.Shell = $Matches[1].Trim("'", '"') }
                if ($line -match '^\s+(?:-\s+)?uses:\s*([^\s#]+)') { $current.Uses = $Matches[1].Trim("'", '"') }
                if ($line -match '^(\s+)(?:-\s+)?run:\s*\|\s*$') {
                    $inRun = $true
                    $runIndent = $Matches[1].Length
                } elseif ($line -match '^\s+(?:-\s+)?run:\s*([^|].*)$') {
                    $current.RunLines.Add($Matches[1])
                    $inRun = $false
                } elseif ($inRun) {
                    $isRunBody = ($line -match '^\s*$') -or (($line -match '^(\s+)') -and $Matches[1].Length -gt $runIndent)
                    if ($isRunBody) { $current.RunLines.Add($line) } else { $inRun = $false }
                }
            }
            if ($null -ne $current) { $steps.Add($current) }
            return $steps.ToArray()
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
            $rawText = $Step.RawLines -join "`n"
            if ($Step.Shell -ne 'pwsh') {
                foreach ($runLine in $Step.RunLines) {
                    if (Test-LineHasShellBacktick -Line $runLine) {
                        $violations.Add("${Path}:$($Step.StartLine) [M6.2] Non-pwsh workflow step uses legacy backticks; use `$(...).")
                        break
                    }
                }
            }
            if ($Step.Shell -eq 'pwsh' -and $runText -match '\bgit\s+(rev-parse|diff\b[^\r\n]*--quiet)' -and
                $runText -notmatch '\$LASTEXITCODE|exit\s+0') {
                $violations.Add("${Path}:$($Step.StartLine) [M6.4] shell: pwsh step runs git query without handling `$LASTEXITCODE or exiting cleanly.")
            }
            if ($Step.Uses -like 'softprops/action-gh-release*') {
                if ($WorkflowContent -match 'secrets\.RELEASE_TOKEN' -and $rawText -notmatch '(?m)^\s+token:\s*') {
                    $violations.Add("${Path}:$($Step.StartLine) [M6.5] softprops/action-gh-release must pass explicit with.token when secrets.RELEASE_TOKEN is in scope.")
                }
                if ($rawText -match '(?m)^\s+body:\s*' -and $rawText -notmatch '(?m)^\s+generate_release_notes:\s*false\b') {
                    $violations.Add("${Path}:$($Step.StartLine) [M6.5] softprops/action-gh-release with body must set generate_release_notes: false.")
                }
                if ($rawText -notmatch '(?m)^\s+target_commitish:\s*') {
                    $violations.Add("${Path}:$($Step.StartLine) [M6.5] softprops/action-gh-release must pin target_commitish.")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks workflow-wide markdownlint staging parity and ref-freshness rules.
        .DESCRIPTION
        Ensures origin/$REF_NAME..HEAD comparisons run git fetch origin first and git add covers every directory linted by markdownlint-cli2.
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
            if ($Content -match 'origin/\$REF_NAME\.\.HEAD' -and $Content -notmatch 'git\s+fetch\s+origin') {
                $violations.Add("${Path}:1 [M6.5] Workflow compares origin/`$REF_NAME..HEAD without fetching origin first.")
            }
            $lintMatches = [regex]::Matches($Content, 'markdownlint-cli2\s+([^\r\n|&;]+)')
            if ($lintMatches.Count -gt 0 -and $Content -match '\bgit\s+add\b') {
                $gitAddLines = ([regex]::Matches($Content, '(?m)^\s*git\s+add\s+([^\r\n]+)') | ForEach-Object -Process { $_.Groups[1].Value }) -join ' '
                foreach ($m in $lintMatches) {
                    foreach ($g in ([regex]::Matches($m.Groups[1].Value, '"([^"]+)"') | ForEach-Object -Process { $_.Groups[1].Value })) {
                        $dirPrefix = ($g -split '/')[0]
                        if ($gitAddLines -notmatch [regex]::Escape($dirPrefix)) {
                            $violations.Add("${Path}:1 [M6.6] markdownlint-cli2 lints '$g' but git add does not stage '$dirPrefix'.")
                        }
                    }
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks GitHub Actions workflow content for all M6 workflow hygiene rules.
        .DESCRIPTION
        Combines per-step rules (M6.2, M6.4, M6.5) and document-level rules (M6.5, M6.6).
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
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks PowerShell scripts for exact semver git-describe filtering and safe git-log NUL/UTF-8 framing.
        .DESCRIPTION
        Enforces M6.7 rules on git describe --match and git log --name-only invocations inside scripts.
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
            if ($Content -match '\bgit\s+log\b[^\r\n]*--name-only\b' -and ($Content -notmatch '-z' -or $Content -notmatch '--encoding=UTF-8')) {
                $violations.Add("${Path}:1 [M6.7] git log --name-only must use -z and --encoding=UTF-8.")
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Checks Dockerfile content for pipefail SHELL before piped RUN instructions and <= 120 char RUN/ENV/ARG/COPY lines.
        .DESCRIPTION
        Enforces M6.8 container hygiene rules on Docker/Dockerfile.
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
            $hasPipefail = $false
            $currentInstr = ''
            for ($i = 0; $i -lt $lines.Count; $i++) {
                $line = $lines[$i]
                if ($line -match '^\s*SHELL\s+.*pipefail') {
                    $hasPipefail = $true
                }
                if ($line -match '^\s*([A-Z]+)\s+') {
                    $currentInstr = $Matches[1]
                }
                if ($currentInstr -eq 'RUN' -and $line -match '(?<!\|)\|(?!\|)' -and -not $hasPipefail) {
                    $violations.Add("${Path}:$($i + 1) [M6.8] Piped RUN instruction appears before SHELL with pipefail.")
                }
                if ($currentInstr -in @('RUN', 'ENV', 'ARG', 'COPY') -and $line.Length -gt 120) {
                    $violations.Add("${Path}:$($i + 1) [M6.8] $currentInstr line length ($($line.Length)) exceeds 120 characters.")
                }
            }
            return $violations.ToArray()
        }
    }

    Context -Name 'Codebase Compliance' -Fixture {
        It -Name 'Tracks zero local-only files in Git (M6.1)' -Test {
            $tracked = @(git -C $script:RepoRoot -c core.quotepath=false ls-files --cached)
            $LASTEXITCODE | Should -Be -ExpectedValue 0
            $tracked.Count | Should -BeGreaterThan -ExpectedValue 0
            @(Get-LocalOnlyLeakViolation -TrackedPaths $tracked) | Should -BeNullOrEmpty
        }

        It -Name 'Contains zero legacy backticks in tracked shell scripts and hooks (M6.2)' -Test {
            $shellFiles = @(git -C $script:RepoRoot -c core.quotepath=false ls-files --cached -- '*.sh' '.githooks/pre-commit')
            $LASTEXITCODE | Should -Be -ExpectedValue 0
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
    }

    Context -Name 'Rule Checker Adversarial Verification' -Fixture {
        It -Name 'Detects local-only leaks and legacy shell backticks while allowing escaped Markdown backticks (M6.1, M6.2)' -Test {
            @(Get-LocalOnlyLeakViolation -TrackedPaths @('BridgeWatcher/BridgeWatcher.psd1', '.agents/skills/foo/SKILL.md', 'AGENTS.md')).Count | Should -Be -ExpectedValue 2
            $bt = [char]96
            $badSh = "TAG=v1`nOUT=${bt}echo hi${bt}"
            @(Get-ShellBacktickViolation -Content $badSh -Path 'test.sh') | Should -Match -RegularExpression '\[M6\.2\]'

            $escapedMd = "echo `"- Event: \${bt}push\${bt}`""
            @(Get-ShellBacktickViolation -Content $escapedMd -Path 'test.sh') | Should -BeNullOrEmpty
        }

        It -Name 'Detects pwsh LASTEXITCODE leaks, misconfigured action-gh-release, and markdownlint staging mismatches (M6.4-M6.6)' -Test {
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
          body: notes
      - name: Lint
        run: |
          markdownlint-cli2 "docs/*.md" "README.md"
          git add docs/
'@
            $v = @(Get-WorkflowHygieneViolation -Content $badWf -Path 'bad.yml')
            ($v -join "`n") | Should -Match -RegularExpression '\[M6\.4\]'
            ($v -join "`n") | Should -Match -RegularExpression '\[M6\.5\].*token'
            ($v -join "`n") | Should -Match -RegularExpression '\[M6\.5\].*generate_release_notes'
            ($v -join "`n") | Should -Match -RegularExpression '\[M6\.5\].*target_commitish'
            ($v -join "`n") | Should -Match -RegularExpression '\[M6\.5\].*fetching origin'
            ($v -join "`n") | Should -Match -RegularExpression '\[M6\.6\].*README\.md'
        }

        It -Name 'Detects unsafe git CLI usage and Dockerfile pipefail or line-length violations (M6.7, M6.8)' -Test {
            @(Get-ScriptGitCliViolation -Content "git describe --tags --match 'v*'" -Path 's.ps1') | Should -Match -RegularExpression '\[M6\.7\]'
            @(Get-ScriptGitCliViolation -Content 'git log --name-only HEAD~1..HEAD' -Path 's.ps1') | Should -Match -RegularExpression '\[M6\.7\]'

            $badDocker = "FROM alpine:3.20`nRUN echo a | grep a`nRUN " + ('x' * 125)
            $dv = @(Get-DockerfileHygieneViolation -Content $badDocker -Path 'Dockerfile')
            ($dv -join "`n") | Should -Match -RegularExpression 'pipefail'
            ($dv -join "`n") | Should -Match -RegularExpression 'exceeds 120'
        }
    }
}
