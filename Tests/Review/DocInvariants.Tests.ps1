Describe -Name 'Documentation and Changelog Invariants' -Fixture {
    BeforeAll -Scriptblock {
        $script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '../..'))

        <#
        .SYNOPSIS
        Returns broken relative Markdown links found in a document string.

        .DESCRIPTION
        Extracts inline Markdown link and image targets, ignores external URLs, mailto links, and pure anchors, and verifies each relative file target resolves to an existing path on disk.

        .PARAMETER Content
        Raw Markdown content to inspect.

        .PARAMETER FilePath
        Absolute path of the Markdown file used to resolve relative targets.

        .PARAMETER DisplayPath
        Repository-relative path reported in violation messages.
        #>
        function script:Get-BrokenMarkdownLinkViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param(
                [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
                [Parameter(Mandatory)][string]$FilePath,
                [Parameter(Mandatory)][string]$DisplayPath
            )

            $violations = [System.Collections.Generic.List[string]]::new()
            $baseDir = Split-Path -Path $FilePath -Parent
            $linkMatches = [regex]::Matches($Content, '!?\[[^\]]*\]\(([^)]+)\)')
            foreach ($match in $linkMatches) {
                $rawTarget = $match.Groups[1].Value.Trim()
                if ([string]::IsNullOrWhiteSpace($rawTarget)) {
                    continue
                }
                $target = ($rawTarget -split '\s+')[0]
                if ($target -match '^(https?://|mailto:|#)') {
                    continue
                }
                $relativePart = ($target -split '#')[0]
                if ([string]::IsNullOrWhiteSpace($relativePart)) {
                    continue
                }
                $resolved = [System.IO.Path]::GetFullPath((Join-Path -Path $baseDir -ChildPath $relativePart))
                if (-not (Test-Path -LiteralPath $resolved)) {
                    $violations.Add("${DisplayPath}: broken relative link '$target'")
                }
            }
            return $violations.ToArray()
        }

        <#
        .SYNOPSIS
        Returns obsolete architectural symbol hits found in documentation text.

        .DESCRIPTION
        Scans documentation text for retired or debunked BridgeWatcher symbols and security claims that must not reappear in current documentation.

        .PARAMETER Content
        Raw document text to inspect.

        .PARAMETER DisplayPath
        Repository-relative path reported in violation messages.
        #>
        function script:Get-ObsoleteDocSymbolViolation {
            [CmdletBinding()]
            [OutputType([string[]])]
            param(
                [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
                [Parameter(Mandatory)][string]$DisplayPath
            )

            $bannedPatterns = @(
                'New-BridgeResult',
                'Test-BridgeResult',
                'ServicePointManager',
                'chmod a-s',
                'Dependabot',
                'entrypoint\.sh'
            )
            $violations = [System.Collections.Generic.List[string]]::new()
            foreach ($pattern in $bannedPatterns) {
                if ($Content -match $pattern) {
                    $violations.Add("${DisplayPath}: contains obsolete reference matching '$pattern'")
                }
            }
            return $violations.ToArray()
        }
    }

    Context -Name 'Codebase Compliance' -Fixture {
        It -Name 'Resolves every relative Markdown link in README.md, docs/*.md, and spec/README.md' -Test {
            $docFiles = [System.Collections.Generic.List[string]]::new()
            $docFiles.Add((Join-Path -Path $script:RepoRoot -ChildPath 'README.md'))
            foreach ($doc in @(Get-ChildItem -LiteralPath (Join-Path -Path $script:RepoRoot -ChildPath 'docs') -File -Filter '*.md' | Sort-Object -Property Name)) {
                $docFiles.Add($doc.FullName)
            }
            $docFiles.Add((Join-Path -Path $script:RepoRoot -ChildPath 'spec/README.md'))
            $docFiles.Count | Should -BeGreaterOrEqual -ExpectedValue 10

            $violations = [System.Collections.Generic.List[string]]::new()
            foreach ($filePath in $docFiles) {
                $relPath = [System.IO.Path]::GetRelativePath($script:RepoRoot, $filePath).Replace('\', '/')
                $content = [System.IO.File]::ReadAllText($filePath, [System.Text.Encoding]::UTF8)
                foreach ($v in @(Get-BrokenMarkdownLinkViolation -Content $content -FilePath $filePath -DisplayPath $relPath)) {
                    $violations.Add($v)
                }
            }
            if ($violations.Count -gt 0) {
                throw ($violations -join [Environment]::NewLine)
            }
        }

        It -Name 'Contains zero obsolete or debunked architectural symbols in README.md, docs/*.md, and compliance_dashboard.html' -Test {
            $targets = [System.Collections.Generic.List[string]]::new()
            $targets.Add((Join-Path -Path $script:RepoRoot -ChildPath 'README.md'))
            foreach ($doc in @(Get-ChildItem -LiteralPath (Join-Path -Path $script:RepoRoot -ChildPath 'docs') -File -Filter '*.md' | Sort-Object -Property Name)) {
                $targets.Add($doc.FullName)
            }
            $targets.Add((Join-Path -Path $script:RepoRoot -ChildPath 'docs/compliance_dashboard.html'))
            $targets.Count | Should -BeGreaterOrEqual -ExpectedValue 10

            $violations = [System.Collections.Generic.List[string]]::new()
            foreach ($filePath in $targets) {
                $relPath = [System.IO.Path]::GetRelativePath($script:RepoRoot, $filePath).Replace('\', '/')
                $content = [System.IO.File]::ReadAllText($filePath, [System.Text.Encoding]::UTF8)
                foreach ($v in @(Get-ObsoleteDocSymbolViolation -Content $content -DisplayPath $relPath)) {
                    $violations.Add($v)
                }
            }
            if ($violations.Count -gt 0) {
                throw ($violations -join [Environment]::NewLine)
            }
        }

        It -Name 'Preserves UTF-8 BOM on CHANGELOG.md' -Test {
            $changelogPath = Join-Path -Path $script:RepoRoot -ChildPath 'CHANGELOG.md'
            $bytes = [System.IO.File]::ReadAllBytes($changelogPath)
            $bytes.Length | Should -BeGreaterOrEqual -ExpectedValue 3
            ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeTrue
        }
    }

    Context -Name 'Rule Checker Adversarial Verification' -Fixture {
        It -Name 'Detects broken relative links and obsolete architectural symbols while ignoring external links' -Test {
            $fixtureFile = Join-Path -Path $script:RepoRoot -ChildPath 'docs/PRODUCT.md'
            $broken = @(Get-BrokenMarkdownLinkViolation -Content 'See [missing](./does-not-exist.md) and [ok](https://example.com) and [anchor](#top).' -FilePath $fixtureFile -DisplayPath 'docs/fixture.md')
            $broken.Count | Should -Be -ExpectedValue 1
            $broken[0] | Should -Match -RegularExpression 'does-not-exist\.md'

            $obsolete = @(Get-ObsoleteDocSymbolViolation -Content 'Legacy script used New-BridgeResult and chmod a-s.' -DisplayPath 'docs/fixture.md')
            $obsolete.Count | Should -Be -ExpectedValue 2
            ($obsolete -join "`n") | Should -Match -RegularExpression 'New-BridgeResult'
            ($obsolete -join "`n") | Should -Match -RegularExpression 'chmod a-s'
        }
    }
}
