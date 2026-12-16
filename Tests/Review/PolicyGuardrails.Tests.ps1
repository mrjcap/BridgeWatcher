Describe -Name 'Standing Policy Structural Guardrails (BW-03, BW-06)' -Fixture {
    BeforeAll -Scriptblock {
        $script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..'))

        <#
        .SYNOPSIS
        Enumerates tracked Git paths matching the given pathspecs using NUL-delimited output.

        .DESCRIPTION
        Invokes git ls-files -z against RepositoryRoot so paths with Unicode or brackets are returned safely without quoting.

        .PARAMETER RepositoryRoot
        Absolute path to the Git repository root.

        .PARAMETER PathSpecs
        One or more Git pathspec patterns to enumerate.
        #>
        function script:Get-PolicyTrackedFile {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][string]$RepositoryRoot,
                [Parameter(Mandatory)][string[]]$PathSpecs
            )
            $gitArgs = @('-C', $RepositoryRoot, 'ls-files', '-z', '--') + $PathSpecs
            $raw = & git @gitArgs
            if ($LASTEXITCODE -ne 0) {
                throw "git ls-files failed with exit code $LASTEXITCODE."
            }
            $joined = ($raw -join '')
            [string[]]$items = $joined.Split([char]0, [System.StringSplitOptions]::RemoveEmptyEntries)
            return $items
        }

        <#
        .SYNOPSIS
        Finds duplicate PowerShell function names across a set of source files.

        .DESCRIPTION
        Parses each PowerShell file AST and returns function names defined more than once across the supplied files.

        .PARAMETER FilePaths
        Absolute paths to PowerShell files to inspect.
        #>
        function script:Find-DuplicateFunctionDefinition {
            [CmdletBinding()]
            [OutputType([string[]])]
            param (
                [Parameter(Mandatory)][string[]]$FilePaths
            )
            $seen = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($filePath in $FilePaths) {
                $tokens = $null
                $parseErrors = $null
                $ast = [System.Management.Automation.Language.Parser]::ParseFile($filePath, [ref]$tokens, [ref]$parseErrors)
                $defs = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
                foreach ($def in $defs) {
                    $locations = $null
                    if (-not $seen.TryGetValue($def.Name, [ref]$locations)) {
                        $locations = [System.Collections.Generic.List[string]]::new()
                        $seen[$def.Name] = $locations
                    }
                    $locations.Add($filePath)
                }
            }
            $dups = [System.Collections.Generic.List[string]]::new()
            foreach ($entry in $seen.GetEnumerator()) {
                if ($entry.Value.Count -gt 1) {
                    $dups.Add("$($entry.Key): $($entry.Value -join ', ')")
                }
            }
            return $dups.ToArray()
        }
    }

    It -Name 'Contains zero duplicate function definitions across tracked BridgeWatcher module files (BW-03)' -Test {
        $relFiles = @(Get-PolicyTrackedFile -RepositoryRoot $script:RepoRoot -PathSpecs @('BridgeWatcher/*.ps1'))
        $relFiles.Count | Should -BeGreaterThan -ExpectedValue 0
        $fullPaths = @($relFiles | ForEach-Object -Process { Join-Path -Path $script:RepoRoot -ChildPath $_ })
        $duplicates = @(Find-DuplicateFunctionDefinition -FilePaths $fullPaths)
        $duplicates | Should -BeNullOrEmpty
    }

    It -Name 'Detects duplicate private function definitions in adversarial fixture (BW-03)' -Test {
        $dir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $dir -Force
        $fileA = Join-Path -Path $dir -ChildPath 'A.ps1'
        $fileB = Join-Path -Path $dir -ChildPath 'B.ps1'
        Set-Content -LiteralPath $fileA -Value 'function Send-Notification { return 1 }' -Encoding utf8
        Set-Content -LiteralPath $fileB -Value 'function Send-Notification { return 2 }' -Encoding utf8

        $duplicates = @(Find-DuplicateFunctionDefinition -FilePaths @($fileA, $fileB))
        $duplicates.Count | Should -Be -ExpectedValue 1
        $duplicates[0] | Should -Match -RegularExpression '^Send-Notification:'
    }

    It -Name 'References every tracked scripts/*.ps1 file from a workflow, hook, gate, script, doc, or test (BW-06)' -Test {
        $trackedScripts = @(Get-PolicyTrackedFile -RepositoryRoot $script:RepoRoot -PathSpecs @('scripts/*.ps1'))
        $trackedScripts.Count | Should -BeGreaterThan -ExpectedValue 0

        $corpusFiles = @(Get-PolicyTrackedFile -RepositoryRoot $script:RepoRoot -PathSpecs @('.github/*', '.githooks/*', 'gate.ps1', 'scripts/*', 'Tests/*', 'Docker/*', 'docs/*', 'README.md'))
        $corpusFiles.Count | Should -BeGreaterThan -ExpectedValue 0

        $corpus = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($rel in $corpusFiles) {
            $full = Join-Path -Path $script:RepoRoot -ChildPath $rel
            if (Test-Path -LiteralPath $full -PathType Leaf) {
                $corpus[$rel] = [System.IO.File]::ReadAllText($full)
            }
        }

        $orphans = [System.Collections.Generic.List[string]]::new()
        foreach ($scriptRel in $trackedScripts) {
            $leaf = [System.IO.Path]::GetFileName($scriptRel)
            $pattern = [regex]::Escape($leaf)
            $found = $false
            foreach ($corpusKey in $corpus.Keys) {
                if ($corpusKey -ne $scriptRel -and $corpus[$corpusKey] -match $pattern) {
                    $found = $true
                    break
                }
            }
            if (-not $found) {
                $orphans.Add($scriptRel)
            }
        }

        $orphans | Should -BeNullOrEmpty
    }
}
