Describe -Name 'Release Automation and Unreleased Changelog Rollup' -Fixture {
    BeforeAll -Scriptblock {
        $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..'))
        $script:promoteScript = Join-Path -Path $script:repoRoot -ChildPath 'scripts/Promote-UnreleasedChangelog.ps1'
        $script:collectorScript = Join-Path -Path $script:repoRoot -ChildPath 'scripts/Get-ReleasableChangelogEntry.ps1'
        $script:releaseNotesScript = Join-Path -Path $script:repoRoot -ChildPath 'scripts/Get-ReleaseNotes.ps1'
        $script:prepareWorkflow = Get-Content -LiteralPath (Join-Path -Path $script:repoRoot -ChildPath '.github/workflows/prepare-release.yml') -Raw
        $script:releaseWorkflow = Get-Content -LiteralPath (Join-Path -Path $script:repoRoot -ChildPath '.github/workflows/release.yml') -Raw
        $script:publishWorkflow = Get-Content -LiteralPath (Join-Path -Path $script:repoRoot -ChildPath '.github/workflows/publish.yml') -Raw
        $script:repoChangelog = Get-Content -LiteralPath (Join-Path -Path $script:repoRoot -ChildPath 'CHANGELOG.md') -Raw

        <#
        .SYNOPSIS
        Initializes an isolated git repository with a baseline v1.0.102 tag for changelog tests.
        .DESCRIPTION
        Creates a temporary repository directory, configures local git identity, writes a seed file,
        commits it, and tags v1.0.102 so tests can commit realistic runtime and housekeeping changes.
        .PARAMETER RepoPath
        Target directory path for the temporary git repository.
        #>
        function script:Initialize-ReleaseTestRepo {
            param([Parameter(Mandatory)][string]$RepoPath)
            $null = New-Item -Path $RepoPath -ItemType Directory -Force
            $null = git -C $RepoPath init -q
            $null = git -C $RepoPath config user.name 'Test User'
            $null = git -C $RepoPath config user.email 'test@example.com'
            $null = git -C $RepoPath config commit.gpgsign false
            $null = git -C $RepoPath config tag.gpgsign false
            $null = git -C $RepoPath config core.hooksPath .git/hooks
            $seedDir = Join-Path -Path $RepoPath -ChildPath 'BridgeWatcher'
            $null = New-Item -Path $seedDir -ItemType Directory -Force
            Set-Content -LiteralPath (Join-Path -Path $seedDir -ChildPath 'seed.ps1') -Value '1' -Encoding utf8
            $null = git -C $RepoPath add -A
            $null = git -C $RepoPath commit -q -m 'chore: initial baseline'
            $null = git -C $RepoPath tag 'v1.0.102'
        }

        <#
        .SYNOPSIS
        Writes a file and commits it in a temporary test git repository.
        .DESCRIPTION
        Creates parent directories as needed, updates the specified relative file path, stages it,
        and commits it with the provided commit subject message.
        .PARAMETER RepoPath
        Root directory of the temporary git repository.
        .PARAMETER RelativePath
        Repository-relative path of the file to write.
        .PARAMETER Content
        File contents to write.
        .PARAMETER Message
        Git commit subject line.
        #>
        function script:Add-ReleaseTestCommit {
            param(
                [Parameter(Mandatory)][string]$RepoPath,
                [Parameter(Mandatory)][string]$RelativePath,
                [Parameter(Mandatory)][string]$Content,
                [Parameter(Mandatory)][string]$Message
            )
            $target = Join-Path -Path $RepoPath -ChildPath $RelativePath
            $parent = Split-Path -Path $target -Parent
            if (-not (Test-Path -LiteralPath $parent)) {
                $null = New-Item -Path $parent -ItemType Directory -Force
            }
            Set-Content -LiteralPath $target -Value $Content -Encoding utf8
            $null = git -C $RepoPath add -A
            $null = git -C $RepoPath commit -q -m $Message
        }

        <#
        .SYNOPSIS
        Writes a baseline Greek CHANGELOG.md fixture for promotion tests.
        .DESCRIPTION
        Creates CHANGELOG.md in the specified directory with optional Unreleased fix bullets
        above a baseline 1.0.102 entry, encoded as UTF-8 with BOM and LF line endings.
        .PARAMETER Directory
        Target directory where CHANGELOG.md will be written.
        .PARAMETER UnreleasedFixBullets
        Optional bullet lines placed under the Unreleased Fixes subsection.
        #>
        function script:New-ReleaseTestChangelog {
            param(
                [Parameter(Mandatory)][string]$Directory,
                [Parameter()][string[]]$UnreleasedFixBullets = @()
            )
            $changelogPath = Join-Path -Path $Directory -ChildPath 'CHANGELOG.md'
            $lines = [System.Collections.Generic.List[string]]::new()
            foreach ($line in @('# Αρχείο Αλλαγών', '', '## [Unreleased]', '', '### ✨ Χαρακτηριστικά', '', '### 🐛 Διορθώσεις', '')) {
                $lines.Add($line)
            }
            if ($UnreleasedFixBullets.Count -gt 0) {
                foreach ($bullet in $UnreleasedFixBullets) {
                    $lines.Add($bullet)
                }
                $lines.Add('')
            }
            foreach ($line in @('### 🔒 Ασφάλεια', '', '### 🔄 Αλλαγές', '', '## [1.0.102] - 2026-11-28', '', '### 🐛 Διορθώσεις', '', '- Προηγούμενη διόρθωση.', '')) {
                $lines.Add($line)
            }
            [System.IO.File]::WriteAllText($changelogPath, ($lines -join "`n"), [System.Text.UTF8Encoding]::new($true))
            return $changelogPath
        }
    }

    Context -Name 'Promote-UnreleasedChangelog.ps1' -Fixture {
        It -Name 'Promotes populated subsections, drops empty headings, and resets the Greek Unreleased template' -Test {
            $changelogPath = Join-Path -Path $TestDrive -ChildPath 'CHANGELOG.md'
            $initial = @(
                '# Αρχείο Αλλαγών (Changelog)'
                ''
                '## [Unreleased]'
                ''
                '### ✨ Χαρακτηριστικά'
                ''
                '- Προσθήκη νέας επιλογής με περιγραφή'
                '  σε δεύτερη γραμμή.'
                ''
                '### 🐛 Διορθώσεις'
                ''
                '### 🔒 Ασφάλεια'
                ''
                '- Ενίσχυση ελέγχου διαδρομής.'
                ''
                '### 🔄 Αλλαγές'
                ''
                '## [1.0.102] - 2026-11-28'
                ''
                '### 🐛 Διορθώσεις'
                ''
                '- Προηγούμενη διόρθωση.'
                ''
            ) -join "`n"
            [System.IO.File]::WriteAllText($changelogPath, $initial, [System.Text.UTF8Encoding]::new($true))

            $result = & $script:promoteScript -Version '1.0.103' -ChangelogPath $changelogPath -Date '2026-12-01'

            $result.Updated | Should -BeTrue
            $result.AlreadyPresent | Should -BeFalse
            $result.Version | Should -Be -ExpectedValue '1.0.103'
            $result.BulletCount | Should -Be -ExpectedValue 2

            $bytes = [System.IO.File]::ReadAllBytes($changelogPath)
            $bytes[0] | Should -Be -ExpectedValue 0xEF
            $bytes[1] | Should -Be -ExpectedValue 0xBB
            $bytes[2] | Should -Be -ExpectedValue 0xBF

            $updated = [System.IO.File]::ReadAllText($changelogPath)
            $updated | Should -Not -Match -RegularExpression "`r"
            $updated | Should -Match -RegularExpression '(?s)## \[Unreleased\]\n\n### ✨ Χαρακτηριστικά\n\n### 🐛 Διορθώσεις\n\n### 🔒 Ασφάλεια\n\n### 🔄 Αλλαγές\n\n## \[1\.0\.103\] - 2026-12-01'

            $notes = & $script:releaseNotesScript -Version 'v1.0.103' -Path $changelogPath -IncludeCompareLink -WarningAction Stop
            $notes | Should -Match -RegularExpression '### ✨ Χαρακτηριστικά'
            $notes | Should -Match -RegularExpression 'σε δεύτερη γραμμή\.'
            $notes | Should -Match -RegularExpression '### 🔒 Ασφάλεια'
            $notes | Should -Not -Match -RegularExpression '### 🐛 Διορθώσεις'
            $notes | Should -Not -Match -RegularExpression '### 🔄 Αλλαγές'
            $notes | Should -Match -RegularExpression '\*\*Πλήρες Αρχείο Αλλαγών\*\*: https://github\.com/mrjcap/BridgeWatcher/compare/v1\.0\.102\.\.\.v1\.0\.103'
        }

        It -Name 'Throws when Unreleased has no bullet items and AllowEmpty is not set' -Test {
            $changelogPath = Join-Path -Path $TestDrive -ChildPath 'CHANGELOG-empty.md'
            $initial = @(
                '# Αρχείο Αλλαγών (Changelog)'
                ''
                '## [Unreleased]'
                ''
                '### ✨ Χαρακτηριστικά'
                ''
                '### 🐛 Διορθώσεις'
                ''
                '## [1.0.102] - 2026-11-28'
                ''
                '### 🐛 Διορθώσεις'
                ''
                '- Προηγούμενη διόρθωση.'
                ''
            ) -join "`n"
            [System.IO.File]::WriteAllText($changelogPath, $initial, [System.Text.UTF8Encoding]::new($true))

            { & $script:promoteScript -Version '1.0.103' -ChangelogPath $changelogPath -Date '2026-12-01' } | Should -Throw -ExpectedMessage '*No unreleased changelog entries found*'
        }

        It -Name 'Skips without modifying CHANGELOG.md when the target version already exists' -Test {
            $changelogPath = Join-Path -Path $TestDrive -ChildPath 'CHANGELOG-existing.md'
            $initial = @(
                '# Αρχείο Αλλαγών (Changelog)'
                ''
                '## [Unreleased]'
                ''
                '## [1.0.103] - 2026-12-01'
                ''
                '### 🐛 Διορθώσεις'
                ''
                '- Υπάρχουσα εγγραφή.'
                ''
            ) -join "`n"
            [System.IO.File]::WriteAllText($changelogPath, $initial, [System.Text.UTF8Encoding]::new($true))

            $result = & $script:promoteScript -Version 'v1.0.103' -ChangelogPath $changelogPath -Date '2026-12-02'

            $result.Updated | Should -BeFalse
            $result.AlreadyPresent | Should -BeTrue
            [System.IO.File]::ReadAllText($changelogPath) | Should -Be -ExpectedValue $initial
        }

        It -Name 'Throws FileNotFoundException when CHANGELOG.md does not exist' -Test {
            $missingPath = Join-Path -Path $TestDrive -ChildPath 'missing-changelog.md'
            { & $script:promoteScript -Version '1.0.103' -ChangelogPath $missingPath } | Should -Throw -ExceptionType ([System.IO.FileNotFoundException])
        }
    }

    Context -Name 'Get-ReleaseNotes.ps1' -Fixture {
        It -Name 'Extracts release notes without a compare link by default and appends the Greek compare link when requested' -Test {
            $changelogPath = Join-Path -Path $TestDrive -ChildPath 'CHANGELOG-notes.md'
            $content = @(
                '# Αρχείο Αλλαγών (Changelog)'
                ''
                '## [1.0.103] - 2026-12-01'
                ''
                '### Διορθώθηκαν'
                ''
                '- Διόρθωση απόκρισης OCR.'
                ''
                '## [1.0.102] - 2026-11-28'
                ''
                '### 🐛 Διορθώσεις'
                ''
                '- Προηγούμενη έκδοση.'
                ''
            ) -join "`n"
            [System.IO.File]::WriteAllText($changelogPath, $content, [System.Text.UTF8Encoding]::new($true))

            $plain = & $script:releaseNotesScript -Version 'v1.0.103' -Path $changelogPath -WarningAction Stop
            $plain | Should -Match -RegularExpression '### 🐛 Διορθώθηκαν'
            $plain | Should -Not -Match -RegularExpression 'Πλήρες Αρχείο Αλλαγών'

            $withLink = & $script:releaseNotesScript -Version 'v1.0.103' -Path $changelogPath -IncludeCompareLink -WarningAction Stop
            $withLink | Should -Match -RegularExpression '\*\*Πλήρες Αρχείο Αλλαγών\*\*: https://github\.com/mrjcap/BridgeWatcher/compare/v1\.0\.102\.\.\.v1\.0\.103'

            $customLink = & $script:releaseNotesScript -Version '1.0.103' -Path $changelogPath -IncludeCompareLink -PreviousVersion 'v1.0.100' -RepositoryUrl 'https://github.com/example/repo/' -WarningAction Stop
            $customLink | Should -Match -RegularExpression '\*\*Πλήρες Αρχείο Αλλαγών\*\*: https://github\.com/example/repo/compare/v1\.0\.100\.\.\.v1\.0\.103'
        }
        It -Name 'Does not append a compare link to a version section that has no release note body' -Test {
            $changelogPath = Join-Path -Path $TestDrive -ChildPath 'CHANGELOG-empty-version.md'
            $content = @(
                '# Αρχείο Αλλαγών (Changelog)'
                ''
                '## [1.0.103] - 2026-12-01'
                ''
                '## [1.0.102] - 2026-11-28'
                ''
                '### 🐛 Διορθώσεις'
                ''
                '- Προηγούμενη έκδοση.'
                ''
            ) -join "`n"
            [System.IO.File]::WriteAllText($changelogPath, $content, [System.Text.UTF8Encoding]::new($true))

            $notes = & $script:releaseNotesScript -Version 'v1.0.103' -Path $changelogPath -IncludeCompareLink -WarningAction Stop
            $notes | Should -Be -ExpectedValue '## [1.0.103] - 2026-12-01'
        }

        It -Name 'Extracts the final version section at EOF without a trailing newline' -Test {
            $changelogPath = Join-Path -Path $TestDrive -ChildPath 'CHANGELOG-eof.md'
            $content = "## [1.0.100] - 2026-11-01`n`n### Διορθώθηκαν`n`n- Τελική σημείωση."
            [System.IO.File]::WriteAllText($changelogPath, $content, [System.Text.UTF8Encoding]::new($false))

            $notes = & $script:releaseNotesScript -Version 'v1.0.100' -Path $changelogPath -WarningAction Stop
            $notes | Should -Match -RegularExpression '### 🐛 Διορθώθηκαν'
            $notes | Should -Match -RegularExpression 'Τελική σημείωση\.'
        }
    }

    Context -Name 'Get-ReleasableChangelogEntry.ps1 and deterministic git fallback' -Fixture {
        It -Name 'Collects only runtime commits, handles Unicode paths, classifies Greek and English titles, and wraps lines' -Test {
            $repo = Join-Path -Path $TestDrive -ChildPath "repo-$(([guid]::NewGuid()).ToString('N'))"
            Initialize-ReleaseTestRepo -RepoPath $repo

            Add-ReleaseTestCommit -RepoPath $repo -RelativePath '.github/workflows/ci.yml' -Content 'ci: 1' -Message 'chore(ci): update workflow'
            Add-ReleaseTestCommit -RepoPath $repo -RelativePath 'Tests/Unit.Tests.ps1' -Content 'test: 1' -Message 'test(unit): isolate temp state'
            Add-ReleaseTestCommit -RepoPath $repo -RelativePath 'scripts/helper.ps1' -Content '1' -Message 'feat(release): add helper script'
            Add-ReleaseTestCommit -RepoPath $repo -RelativePath 'Docker/Dockerfile' -Content 'FROM alpine' -Message 'refactor(lint): wrap long dockerfile line'
            Add-ReleaseTestCommit -RepoPath $repo -RelativePath 'BridgeWatcher/Private/Write-BridgeLog.ps1' -Content '2' -Message 'fix(logging): resolve literal log paths (#142)'
            Add-ReleaseTestCommit -RepoPath $repo -RelativePath 'BridgeWatcher/Private/Δοκιμή.ps1' -Content '5' -Message 'Διόρθωση απόκρισης OCR'
            $null = git -C $repo tag 'v1.0.103-rc.1'
            $null = git -C $repo config i18n.logOutputEncoding 'ISO-8859-7'
            Add-ReleaseTestCommit -RepoPath $repo -RelativePath 'BridgeWatcher/Public/Send-BridgePushover.ps1' -Content '3' -Message 'feat(alerts): προσθήκη ελέγχου προτεραιότητας με αναλυτική περιγραφή που υπερβαίνει το όριο των εκατόν είκοσι χαρακτήρων για αυτόματη αναδίπλωση γραμμής (#150)'
            Add-ReleaseTestCommit -RepoPath $repo -RelativePath 'Docker/Dockerfile' -Content 'FROM alpine:3.24' -Message 'fix(security): upgrade Alpine packages for CVE-2026-9999 (#151)'
            Add-ReleaseTestCommit -RepoPath $repo -RelativePath 'run.ps1' -Content '4' -Message 'refactor(monitor): simplify startup polling loop (#152)'

            $collected = & $script:collectorScript -RepositoryPath $repo -MaxLineLength 120

            $collected.FromRef | Should -Be -ExpectedValue 'v1.0.102'
            $collected.BulletCount | Should -Be -ExpectedValue 5
            $collected.CommitCount | Should -Be -ExpectedValue 5
            $collected.Body | Should -Match -RegularExpression '(?m)^### ✨ Χαρακτηριστικά$'
            $collected.Body | Should -Match -RegularExpression '(?m)^### 🐛 Διορθώσεις$'
            $collected.Body | Should -Match -RegularExpression '(?m)^### 🔒 Ασφάλεια$'
            $collected.Body | Should -Match -RegularExpression '(?m)^### 🔄 Αλλαγές$'
            $collected.Body | Should -Match -RegularExpression '(?s)### 🐛 Διορθώσεις\n\n.*?- Διόρθωση απόκρισης OCR\..*?### 🔒 Ασφάλεια'
            $collected.Body | Should -Match -RegularExpression '- Resolve literal log paths \(#142\)\.'
            $collected.Body | Should -Match -RegularExpression '- Προσθήκη ελέγχου προτεραιότητας'
            $collected.Body | Should -Match -RegularExpression '- Upgrade Alpine packages for CVE-2026-9999 \(#151\)\.'
            $collected.Body | Should -Match -RegularExpression '- Simplify startup polling loop \(#152\)\.'
            $collected.Body | Should -Not -Match -RegularExpression 'fix\(logging\):|feat\(alerts\):|update workflow|isolate temp state|add helper script|wrap long dockerfile line'

            foreach ($line in ($collected.Body -split "`n")) {
                $line.Length | Should -BeLessOrEqual -ExpectedValue 120
            }
        }

        It -Name 'Auto-populates CHANGELOG.md from git commits when Unreleased is empty and AutoPopulateFromGit is set' -Test {
            $repo = Join-Path -Path $TestDrive -ChildPath "repo-$(([guid]::NewGuid()).ToString('N'))"
            Initialize-ReleaseTestRepo -RepoPath $repo
            Add-ReleaseTestCommit -RepoPath $repo -RelativePath 'BridgeWatcher/Public/Update-BridgeStatus.ps1' -Content '2' -Message 'fix(export): απομόνωση σφαλμάτων καταγραφής (#146)'
            $changelogPath = New-ReleaseTestChangelog -Directory $repo

            $result = & $script:promoteScript -Version '1.0.103' -ChangelogPath $changelogPath -Date '2026-12-01' -AutoPopulateFromGit -RepositoryPath $repo

            $result.Updated | Should -BeTrue
            $result.Source | Should -Be -ExpectedValue 'GitFallback'
            $result.BulletCount | Should -Be -ExpectedValue 1

            $notes = & $script:releaseNotesScript -Version 'v1.0.103' -Path $changelogPath -IncludeCompareLink -WarningAction Stop
            $notes | Should -Match -RegularExpression '### 🐛 Διορθώσεις'
            $notes | Should -Match -RegularExpression '- Απομόνωση σφαλμάτων καταγραφής \(#146\)\.'
            $notes | Should -Match -RegularExpression '\*\*Πλήρες Αρχείο Αλλαγών\*\*: https://github\.com/mrjcap/BridgeWatcher/compare/v1\.0\.102\.\.\.v1\.0\.103'
        }

        It -Name 'Prefers existing Unreleased bullets over git fallback when both exist' -Test {
            $repo = Join-Path -Path $TestDrive -ChildPath "repo-$(([guid]::NewGuid()).ToString('N'))"
            Initialize-ReleaseTestRepo -RepoPath $repo
            Add-ReleaseTestCommit -RepoPath $repo -RelativePath 'BridgeWatcher/Public/Update-BridgeStatus.ps1' -Content '2' -Message 'fix(export): fallback commit that should not override'
            $changelogPath = New-ReleaseTestChangelog -Directory $repo -UnreleasedFixBullets @('- Χειροκίνητη ελληνική σημείωση.')

            $result = & $script:promoteScript -Version '1.0.103' -ChangelogPath $changelogPath -Date '2026-12-01' -AutoPopulateFromGit -RepositoryPath $repo

            $result.Updated | Should -BeTrue
            $result.Source | Should -Be -ExpectedValue 'Unreleased'
            $notes = & $script:releaseNotesScript -Version 'v1.0.103' -Path $changelogPath -WarningAction Stop
            $notes | Should -Match -RegularExpression 'Χειροκίνητη ελληνική σημείωση'
            $notes | Should -Not -Match -RegularExpression 'fallback commit'
        }

        It -Name 'Throws when Unreleased is empty and only non-runtime commits exist under AutoPopulateFromGit' -Test {
            $repo = Join-Path -Path $TestDrive -ChildPath "repo-$(([guid]::NewGuid()).ToString('N'))"
            Initialize-ReleaseTestRepo -RepoPath $repo
            Add-ReleaseTestCommit -RepoPath $repo -RelativePath 'Tests/Unit.Tests.ps1' -Content '1' -Message 'test: update unit test'
            $changelogPath = New-ReleaseTestChangelog -Directory $repo

            { & $script:promoteScript -Version '1.0.103' -ChangelogPath $changelogPath -AutoPopulateFromGit -RepositoryPath $repo } |
                Should -Throw -ExpectedMessage '*no releasable runtime commits*'
        }
    }

    Context -Name 'Repository CHANGELOG.md and two-stage release workflows' -Fixture {
        BeforeAll -Scriptblock {
            $script:unreleasedHeading = '(?m)^## \[Unreleased\]\r?$'
        }

        It -Name 'Matches only the exact Unreleased heading (<Case>)' -ForEach @(
            @{ Case = 'LF'; Text = "## [Unreleased]`nbody"; Expected = $true }
            @{ Case = 'CRLF'; Text = "## [Unreleased]`r`nbody"; Expected = $true }
            @{ Case = 'trailing text'; Text = "## [Unreleased] notes`r`n"; Expected = $false }
            @{ Case = 'trailing space'; Text = "## [Unreleased] `n"; Expected = $false }
        ) -Test {
            ($Text -cmatch $script:unreleasedHeading) | Should -Be -ExpectedValue $Expected
        }

        It -Name 'Keeps an Unreleased section at the top of CHANGELOG.md (<Case>)' -ForEach @(
            @{ Case = 'repository'; Fixture = $null; Expected = $true }
            @{ Case = 'misplaced exact heading'; Fixture = "## [Unreleased] notes`r`n## [1.0.102]`r`n## [Unreleased]"; Expected = $false }
        ) -Test {
            $content = if ($null -eq $Fixture) { $script:repoChangelog } else { $Fixture }
            $heading = [regex]::Match($content, $script:unreleasedHeading)
            $releaseIdx = $content.IndexOf('## [1.0.102]')
            ($heading.Success -and $heading.Index -lt $releaseIdx) | Should -Be -ExpectedValue $Expected
        }

        It -Name 'Configures prepare-release.yml to promote Unreleased, bump manifest, regenerate and lint docs, and open a PR with token fallback' -Test {
            $script:prepareWorkflow | Should -Match -RegularExpression 'git tag --list "v\$next"'
            $script:prepareWorkflow | Should -Match -RegularExpression 'Promote-UnreleasedChangelog\.ps1[^\r\n]*-AutoPopulateFromGit'
            $script:prepareWorkflow | Should -Match -RegularExpression 'Update-ModuleVersion\.ps1'
            $script:prepareWorkflow | Should -Match -RegularExpression 'Format-PlatyPSMarkdown\.ps1'
            $script:prepareWorkflow | Should -Match -RegularExpression 'markdownlint-cli2 "docs/cmdlets/\*\.md"'
            $script:prepareWorkflow | Should -Match -RegularExpression 'Get-ReleaseNotes\.ps1[^\r\n]*-IncludeCompareLink'
            $script:prepareWorkflow | Should -Match -RegularExpression 'secrets\.RELEASE_TOKEN\s*\|\|\s*secrets\.GITHUB_TOKEN'
            $script:prepareWorkflow | Should -Match -RegularExpression 'GH_TOKEN="\$GITHUB_TOKEN" gh "\$@"'
            $script:prepareWorkflow | Should -Match -RegularExpression 'run_gh_with_fallback pr create --base main --head "\$RELEASE_BRANCH"'
            $script:prepareWorkflow | Should -Not -Match -RegularExpression 'git push[^\r\n]*\bmain\b'
        }

        It -Name 'Triggers release.yml automatically on main pushes to BridgeWatcher.psd1 without breaking workflow_dispatch' -Test {
            $script:releaseWorkflow | Should -Match -RegularExpression "(?s)push:\s+branches:\s*\[main\]\s+paths:\s+-\s*'BridgeWatcher/BridgeWatcher\.psd1'"
            $script:releaseWorkflow | Should -Match -RegularExpression 'workflow_dispatch:'
            $script:releaseWorkflow | Should -Match -RegularExpression 'dry_run:\s*\$\{\{\s*inputs\.dry_run == true\s*\}\}'
        }

        It -Name 'Publishes Greek-only GitHub Release notes without auto-appended English PR lists and pins release target_commitish' -Test {
            $script:publishWorkflow | Should -Match -RegularExpression '(?s)Get-ReleaseNotes\.ps1.{0,200}-IncludeCompareLink'
            $script:publishWorkflow | Should -Match -RegularExpression 'generate_release_notes:\s*false'
            $script:publishWorkflow | Should -Match -RegularExpression 'git fetch origin "\+refs/heads/\$REF_NAME:refs/remotes/origin/\$REF_NAME"'
            $script:publishWorkflow | Should -Not -Match -RegularExpression 'git merge --ff-only'
            $script:publishWorkflow | Should -Match -RegularExpression 'keeping HEAD pinned at \$\(git rev-parse HEAD\)'
            $script:publishWorkflow | Should -Match -RegularExpression 'target_commitish:\s*\$\{\{\s*steps\.push_changes\.outputs\.commit_sha\s*\}\}'
            $script:publishWorkflow | Should -Match -RegularExpression 'steps\.set_failure_output\.outputs\.published'
            $script:publishWorkflow | Should -Not -Match -RegularExpression 'Find-Module[^\r\n]*-ErrorAction\s+SilentlyContinue'
            $script:publishWorkflow.IndexOf('- name: Create GitHub Release') | Should -BeGreaterThan -ExpectedValue ($script:publishWorkflow.IndexOf('- name: Verify module publication'))
            $script:releaseWorkflow | Should -Match -RegularExpression "needs\.docs-generation\.result\s*==\s*'success'"
            $script:releaseWorkflow | Should -Not -Match -RegularExpression 'git describe --tags --abbrev=0'
            $script:releaseWorkflow | Should -Match -RegularExpression 'resume_version:'
            $script:releaseWorkflow | Should -Match -RegularExpression 'git pull --rebase origin "\$REF_NAME"'
            $script:publishWorkflow | Should -Match -RegularExpression '\[version\]\$currentVersion\s*-gt\s*\[version\]\$env:NEXT_VERSION'
            $script:publishWorkflow | Should -Match -RegularExpression 'git tag --list "v\$env:NEXT_VERSION"'
        }

        It -Name 'Scopes release jobs to the main-only release environment and removes unused Docker Hub login from build-and-test-image' -Test {
            $prepareWorkflow = $script:prepareWorkflow
            $releaseWorkflow = $script:releaseWorkflow
            $publishWorkflow = $script:publishWorkflow
            $dockerWorkflow = Get-Content -LiteralPath (Join-Path -Path $script:repoRoot -ChildPath '.github/workflows/docker-build.yml') -Raw
            $docsWorkflow = Get-Content -LiteralPath (Join-Path -Path $script:repoRoot -ChildPath '.github/workflows/powershell-docs.yml') -Raw

            $releaseWorkflow | Should -Match -RegularExpression "(?s)  gatekeeper:\r?\n.*?runs-on:\s*ubuntu-26\.04\r?\n\s+environment:\s*release\r?\n"
            $prepareWorkflow | Should -Match -RegularExpression "(?s)  prepare-release:\r?\n.*?runs-on:\s*ubuntu-26\.04\r?\n\s+environment:\s*release\r?\n"
            $publishWorkflow | Should -Match -RegularExpression "(?s)  publish:\r?\n.*?runs-on:\s*ubuntu-26\.04\r?\n\s+environment:\s*release\r?\n"
            $dockerWorkflow | Should -Match -RegularExpression "(?s)  push:\r?\n.*?runs-on:\s*ubuntu-26\.04\r?\n\s+environment:\s*release\r?\n"
            $buildSection = (($dockerWorkflow -split '(?m)^  build-and-test-image:\r?\n')[1] -split '(?m)^  build-and-test:\r?\n')[0]
            $buildSection | Should -Not -Match -RegularExpression 'docker/login-action'
            $docsWorkflow | Should -Match -RegularExpression "(?s)  generate-docs:\r?\n.*?runs-on:\s*ubuntu-26\.04\r?\n\s+environment:\s*\$\{\{\s*github\.event_name\s*!=\s*'pull_request'\s*&&\s*'release'\s*\|\|\s*''\s*\}\}\r?\n"
        }
    }

    Context -Name 'Local Bare-Repo Release and Docs Scenario Matrix' -Fixture {
        It -Name 'Rejects untagged downgrade in publish.yml guard while allowing tagged resume' -Test {
            $repoDir = Join-Path -Path $TestDrive -ChildPath 'bare-downgrade-repo'
            Initialize-ReleaseTestRepo -RepoPath $repoDir
            $manifestPath = Join-Path -Path $repoDir -ChildPath 'BridgeWatcher/BridgeWatcher.psd1'
            Set-Content -LiteralPath $manifestPath -Value "@{ ModuleVersion = '1.0.106'; RootModule = 'BridgeWatcher.psm1' }" -Encoding utf8BOM
            $null = git -C $repoDir add -A
            $null = git -C $repoDir commit --no-verify -q -m 'chore: bump to 1.0.106'

            $script:publishWorkflow | Should -Match -RegularExpression 'Refusing to downgrade BridgeWatcher\.psd1 from \$currentVersion to untagged \$env:NEXT_VERSION\.'

            $currentVersion = [string](Import-PowerShellDataFile -LiteralPath $manifestPath).ModuleVersion
            $targetUntagged = '1.0.105'
            ([version]$currentVersion -gt [version]$targetUntagged) | Should -BeTrue
            $untaggedList = (git -C $repoDir tag --list "v$targetUntagged") -join ''
            [string]::IsNullOrWhiteSpace($untaggedList) | Should -BeTrue

            $null = git -C $repoDir tag 'v1.0.105'
            $taggedList = (git -C $repoDir tag --list "v$targetUntagged") -join ''
            [string]::IsNullOrWhiteSpace($taggedList) | Should -BeFalse
        }

        It -Name 'Handles empty Unreleased sections deterministically in Promote-UnreleasedChangelog.ps1' -Test {
            $repoDir = Join-Path -Path $TestDrive -ChildPath 'empty-unreleased-repo'
            Initialize-ReleaseTestRepo -RepoPath $repoDir
            $changelogPath = Join-Path -Path $repoDir -ChildPath 'CHANGELOG.md'
            $emptyChangelog = @(
                '# Changelog'
                ''
                '## [Unreleased]'
                ''
                '### Features'
                ''
                '## [1.0.102] - 2026-11-01'
                ''
                '- Baseline entry'
            ) -join "`n"
            Set-Content -LiteralPath $changelogPath -Value $emptyChangelog -Encoding utf8BOM

            { & $script:promoteScript -Version '1.0.103' -ChangelogPath $changelogPath -Date '2026-12-01' } | Should -Throw -ExpectedMessage '*No unreleased changelog entries found*'
            (Get-Content -LiteralPath $changelogPath -Raw -Encoding utf8) | Should -Not -Match -RegularExpression '## \[1\.0\.103\]'

            { & $script:promoteScript -Version '1.0.103' -ChangelogPath $changelogPath -Date '2026-12-01' -AutoPopulateFromGit -RepositoryPath $repoDir } | Should -Throw -ExpectedMessage '*no releasable runtime commits*'

            $allowed = & $script:promoteScript -Version '1.0.103' -ChangelogPath $changelogPath -Date '2026-12-01' -AllowEmpty
            $allowed.Updated | Should -BeTrue
            $allowed.Source | Should -Be -ExpectedValue 'Empty'
            $allowed.BulletCount | Should -Be -ExpectedValue 0
            (Get-Content -LiteralPath $changelogPath -Raw -Encoding utf8) | Should -Match -RegularExpression '## \[1\.0\.103\] - 2026-12-01'
        }

        It -Name 'Rebases non-overlapping concurrent docs push cleanly and aborts overlapping conflict without corrupting origin' -Test {
            $matrixDir = Join-Path -Path $TestDrive -ChildPath 'docs-rebase-matrix'
            $bareRemote = Join-Path -Path $matrixDir -ChildPath 'origin.git'
            $workerMain = Join-Path -Path $matrixDir -ChildPath 'worker-main'
            $workerDocs = Join-Path -Path $matrixDir -ChildPath 'worker-docs'
            $null = New-Item -ItemType Directory -Path $matrixDir -Force
            $null = git init --bare -q $bareRemote
            $null = git -C $bareRemote symbolic-ref HEAD refs/heads/main

            $null = git clone -q $bareRemote $workerMain 2>&1
            $null = git -C $workerMain checkout -q -B main 2>&1
            $null = git -C $workerMain config user.name 'Release Bot'
            $null = git -C $workerMain config user.email 'bot@example.com'
            $null = git -C $workerMain config commit.gpgsign false
            $docsSubdir = Join-Path -Path $workerMain -ChildPath 'docs/cmdlets'
            $null = New-Item -ItemType Directory -Path $docsSubdir -Force
            Set-Content -LiteralPath (Join-Path -Path $docsSubdir -ChildPath 'Update-BridgeStatus.md') -Value 'v1 doc line' -Encoding utf8
            Set-Content -LiteralPath (Join-Path -Path $workerMain -ChildPath 'README.md') -Value 'baseline readme' -Encoding utf8
            $null = git -C $workerMain add -A
            $null = git -C $workerMain commit --no-verify -q -m 'chore: seed docs'
            $null = git -C $workerMain push -q -u origin main 2>&1
            $LASTEXITCODE | Should -Be -ExpectedValue 0

            $null = git clone -q -b main $bareRemote $workerDocs 2>&1
            $LASTEXITCODE | Should -Be -ExpectedValue 0
            $null = git -C $workerDocs config user.name 'Docs Bot'
            $null = git -C $workerDocs config user.email 'docs@example.com'
            $null = git -C $workerDocs config commit.gpgsign false

            Set-Content -LiteralPath (Join-Path -Path $workerMain -ChildPath 'README.md') -Value 'concurrent main update' -Encoding utf8
            $null = git -C $workerMain add -A
            $null = git -C $workerMain commit --no-verify -q -m 'docs: concurrent readme tweak'
            $null = git -C $workerMain push -q origin main 2>&1

            Set-Content -LiteralPath (Join-Path -Path $workerDocs -ChildPath 'docs/cmdlets/Update-BridgeStatus.md') -Value 'v2 regenerated doc' -Encoding utf8
            $null = git -C $workerDocs add -A
            $null = git -C $workerDocs commit --no-verify -q -m 'docs: regenerate cmdlet reference'

            $null = git -C $workerDocs pull --rebase -q origin main 2>&1
            $LASTEXITCODE | Should -Be -ExpectedValue 0
            $null = git -C $workerDocs push -q origin 'HEAD:main' 2>&1
            $LASTEXITCODE | Should -Be -ExpectedValue 0

            $null = git -C $workerMain pull -q origin main 2>&1
            Set-Content -LiteralPath (Join-Path -Path $workerMain -ChildPath 'docs/cmdlets/Update-BridgeStatus.md') -Value 'main conflicting edit' -Encoding utf8
            $null = git -C $workerMain add -A
            $null = git -C $workerMain commit --no-verify -q -m 'docs: main overlapping edit'
            $null = git -C $workerMain push -q origin main 2>&1
            $originBeforeConflict = (git -C $bareRemote rev-parse main).Trim()

            Set-Content -LiteralPath (Join-Path -Path $workerDocs -ChildPath 'docs/cmdlets/Update-BridgeStatus.md') -Value 'docs conflicting edit' -Encoding utf8
            $null = git -C $workerDocs add -A
            $null = git -C $workerDocs commit --no-verify -q -m 'docs: overlapping regenerated edit'
            $null = git -C $workerDocs pull --rebase -q origin main 2>&1
            $rebaseExit = $LASTEXITCODE
            $rebaseExit | Should -Not -Be -ExpectedValue 0
            $null = git -C $workerDocs rebase --abort 2>&1
            (git -C $bareRemote rev-parse main).Trim() | Should -Be -ExpectedValue $originBeforeConflict
        }

        It -Name 'Keeps detached release HEAD pinned on concurrent main merge and rebases detached docs commit cleanly' -Test {
            $matrixDir = Join-Path -Path $TestDrive -ChildPath 'detached-pin-matrix'
            $bareRemote = Join-Path -Path $matrixDir -ChildPath 'origin.git'
            $workerMain = Join-Path -Path $matrixDir -ChildPath 'worker-main'
            $workerPin = Join-Path -Path $matrixDir -ChildPath 'worker-pin'
            $null = New-Item -ItemType Directory -Path $matrixDir -Force
            $null = git init --bare -q $bareRemote
            $null = git -C $bareRemote symbolic-ref HEAD refs/heads/main

            $null = git clone -q $bareRemote $workerMain 2>&1
            $null = git -C $workerMain checkout -q -B main 2>&1
            $null = git -C $workerMain config user.name 'Release Bot'
            $null = git -C $workerMain config user.email 'bot@example.com'
            $null = git -C $workerMain config commit.gpgsign false
            $docsSubdir = Join-Path -Path $workerMain -ChildPath 'docs/cmdlets'
            $null = New-Item -ItemType Directory -Path $docsSubdir -Force
            Set-Content -LiteralPath (Join-Path -Path $docsSubdir -ChildPath 'Update-BridgeStatus.md') -Value 'v1 doc' -Encoding utf8
            Set-Content -LiteralPath (Join-Path -Path $workerMain -ChildPath 'README.md') -Value 'v1 readme' -Encoding utf8
            $null = git -C $workerMain add -A
            $null = git -C $workerMain commit --no-verify -q -m 'chore: seed release commit'
            $null = git -C $workerMain push -q -u origin main 2>&1
            $LASTEXITCODE | Should -Be -ExpectedValue 0
            $releaseSha = (git -C $workerMain rev-parse HEAD).Trim()

            $null = git clone -q $bareRemote $workerPin 2>&1
            $null = git -C $workerPin checkout -q --detach $releaseSha 2>&1
            $LASTEXITCODE | Should -Be -ExpectedValue 0
            $null = git -C $workerPin config user.name 'Release Bot'
            $null = git -C $workerPin config user.email 'bot@example.com'
            $null = git -C $workerPin config commit.gpgsign false

            Set-Content -LiteralPath (Join-Path -Path $workerMain -ChildPath 'README.md') -Value 'concurrent main commit' -Encoding utf8
            $null = git -C $workerMain add -A
            $null = git -C $workerMain commit --no-verify -q -m 'ci: concurrent merge'
            $null = git -C $workerMain push -q origin main 2>&1
            $LASTEXITCODE | Should -Be -ExpectedValue 0

            $null = git -C $workerPin fetch origin '+refs/heads/main:refs/remotes/origin/main' 2>&1
            $LASTEXITCODE | Should -Be -ExpectedValue 0
            $aheadCount = [int](git -C $workerPin rev-list --count 'origin/main..HEAD').Trim()
            $aheadCount | Should -Be -ExpectedValue 0
            (git -C $workerPin rev-parse HEAD).Trim() | Should -Be -ExpectedValue $releaseSha

            Set-Content -LiteralPath (Join-Path -Path $workerPin -ChildPath 'docs/cmdlets/Update-BridgeStatus.md') -Value 'v2 regenerated doc' -Encoding utf8
            $null = git -C $workerPin add -A
            $null = git -C $workerPin commit --no-verify -q -m 'docs: regenerate cmdlet reference'
            $LASTEXITCODE | Should -Be -ExpectedValue 0
            $null = git -C $workerPin pull --rebase -q origin main 2>&1
            $LASTEXITCODE | Should -Be -ExpectedValue 0
            $null = git -C $workerPin push -q origin 'HEAD:main' 2>&1
            $LASTEXITCODE | Should -Be -ExpectedValue 0
        }
    }
}
