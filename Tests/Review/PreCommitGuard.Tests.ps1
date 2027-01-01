BeforeAll -ScriptBlock {
    $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../..')).ProviderPath
    $script:GuardScript = Join-Path -Path $script:RepoRoot -ChildPath '.githooks/Invoke-StagedPreCommitGuard.ps1'
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'NewCodeDuplication.psm1') -Force

    <#
    .SYNOPSIS
    Creates a synthetic staged snapshot directory for exercising Invoke-StagedPreCommitGuard.ps1.
    .DESCRIPTION
    Writes staged files, NUL-delimited workflow-paths and dup-paths manifests, and an optional unified-0 diff file inside TestDrive.
    .PARAMETER Files
    Hashtable mapping snapshot-relative file paths to text contents.
    .PARAMETER WorkflowPaths
    Array of staged workflow paths to include in workflow-paths.
    .PARAMETER DupPaths
    Array of staged code paths to include in dup-paths.
    .PARAMETER DiffText
    Optional unified-0 diff text written to staged-diff.patch.
    #>
    function Initialize-PreCommitSnapshot {
        [CmdletBinding()]
        [OutputType([string])]
        param(
            [Parameter(Mandatory)]
            [hashtable]$Files,

            [Parameter()]
            [AllowEmptyCollection()]
            [string[]]$WorkflowPaths = @(),

            [Parameter()]
            [AllowEmptyCollection()]
            [string[]]$DupPaths = @(),

            [Parameter()]
            [AllowEmptyString()]
            [string]$DiffText = ''
        )

        $snapshot = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $staged = Join-Path -Path $snapshot -ChildPath 'staged'
        $null = New-Item -Path $staged -ItemType Directory -Force
        foreach ($entry in $Files.GetEnumerator()) {
            $dest = Join-Path -Path $staged -ChildPath $entry.Key
            $parent = Split-Path -Path $dest -Parent
            $null = New-Item -Path $parent -ItemType Directory -Force
            [System.IO.File]::WriteAllText($dest, [string]$entry.Value, [System.Text.UTF8Encoding]::new($false))
        }
        $utf8 = [System.Text.UTF8Encoding]::new($false)
        if ($WorkflowPaths.Count -gt 0) {
            [System.IO.File]::WriteAllText((Join-Path -Path $snapshot -ChildPath 'workflow-paths'), ($WorkflowPaths -join "`0") + "`0", $utf8)
        }
        if ($DupPaths.Count -gt 0) {
            [System.IO.File]::WriteAllText((Join-Path -Path $snapshot -ChildPath 'dup-paths'), ($DupPaths -join "`0") + "`0", $utf8)
        }
        if (-not [string]::IsNullOrEmpty($DiffText)) {
            [System.IO.File]::WriteAllText((Join-Path -Path $snapshot -ChildPath 'staged-diff.patch'), $DiffText, $utf8)
        }
        return $snapshot
    }

    <#
    .SYNOPSIS
    Builds a repetitive PowerShell line block of distinct line numbers suitable for duplication tests.
    .DESCRIPTION
    Generates Count non-trivial PowerShell statements sharing a seed prefix so identical blocks exceed the 150-char duplication window.
    .PARAMETER Prefix
    Prefix label embedded into each generated variable name and string literal.
    .PARAMETER Count
    Number of consecutive lines to emit.
    #>
    function Get-TestCodeBlock {
        [CmdletBinding()]
        [OutputType([string[]])]
        param(
            [Parameter(Mandatory)]
            [string]$Prefix,

            [Parameter(Mandatory)]
            [int]$Count
        )

        $lines = [System.Collections.Generic.List[string]]::new()
        for ($i = 1; $i -le $Count; $i++) {
            $lines.Add("`$value_${Prefix}_${i} = Join-Path -Path `$baseDirectoryPath -ChildPath 'segment-${Prefix}-item-${i}'")
        }
        return $lines.ToArray()
    }
}

Describe -Name 'New-code duplication detector' -Fixture {
    It -Name 'Parses multi-hunk, single-line, new-file, and deleted-file unified-0 diffs' -Test {
        $diff = @(
            '+++ b/scripts/Sample.ps1',
            '@@ -1 +1 @@',
            '+line1',
            '@@ -5,0 +6,2 @@',
            '+line6',
            '+line7',
            '+++ b/scripts/New.ps1',
            '@@ -0,0 +1,3 @@',
            '+a',
            '+++ /dev/null',
            '@@ -1,2 +0,0 @@',
            '-gone'
        ) -join "`n"
        $map = Get-AddedLinesByPathFromUnifiedDiff -DiffText $diff
        @($map['scripts/Sample.ps1'] | Sort-Object) | Should -Be -ExpectedValue @(1, 6, 7)
        @($map['scripts/New.ps1'] | Sort-Object) | Should -Be -ExpectedValue @(1, 2, 3)
        $map.Count | Should -Be -ExpectedValue 2
    }

    It -Name 'Ignores PowerShell help blocks and unique additions at 0.0% duplication' -Test {
        $block = @(Get-TestCodeBlock -Prefix 'uniq' -Count 12)
        $help = @('<#', '.SYNOPSIS', 'Identical help line repeated everywhere in repository files.', '.DESCRIPTION', 'Details repeated.', '#>')
        $added = [hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)
        $added['a.ps1'] = [System.Collections.Generic.HashSet[int]]::new([int[]](1..18))
        $corpus = @(
            [PSCustomObject]@{ Path = 'a.ps1'; Language = 'PowerShell'; Content = (($help + $block) -join "`n") },
            [PSCustomObject]@{ Path = 'b.ps1'; Language = 'PowerShell'; Content = (($help + (Get-TestCodeBlock -Prefix 'other' -Count 12)) -join "`n") }
        )
        $report = Get-NewCodeDuplicationReport -CorpusFiles $corpus -AddedLinesByPath $added -MaxDuplicationPercent 3.0
        $report.Passed | Should -BeTrue
        $report.DuplicationPercent | Should -Be -ExpectedValue 0.0
    }

    It -Name 'Passes when only 2 lines are edited inside an existing duplicated block' -Test {
        $dup = @(Get-TestCodeBlock -Prefix 'shared' -Count 12)
        $added = [hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)
        $added['a.ps1'] = [System.Collections.Generic.HashSet[int]]::new([int[]](3, 4))
        $corpus = @(
            [PSCustomObject]@{ Path = 'a.ps1'; Language = 'PowerShell'; Content = ($dup -join "`n") },
            [PSCustomObject]@{ Path = 'b.ps1'; Language = 'PowerShell'; Content = ($dup -join "`n") }
        )
        $report = Get-NewCodeDuplicationReport -CorpusFiles $corpus -AddedLinesByPath $added -MaxDuplicationPercent 3.0
        $report.Passed | Should -BeTrue
        $report.DuplicationPercent | Should -Be -ExpectedValue 0.0
    }

    It -Name 'Fails when added lines duplicate an existing block in the same file or across files' -ForEach @(
        @{ Case = 'same file'; MatchPath = 'a.ps1'; AddedRange = 13..24 }
        @{ Case = 'cross file'; MatchPath = 'b.ps1'; AddedRange = 1..12 }
    ) -Test {
        $dup = @(Get-TestCodeBlock -Prefix 'dup' -Count 12)
        $corpus = if ($MatchPath -eq 'a.ps1') {
            @([PSCustomObject]@{ Path = 'a.ps1'; Language = 'PowerShell'; Content = (($dup + $dup) -join "`n") })
        } else {
            @(
                [PSCustomObject]@{ Path = 'a.ps1'; Language = 'PowerShell'; Content = ($dup -join "`n") },
                [PSCustomObject]@{ Path = 'b.ps1'; Language = 'PowerShell'; Content = ($dup -join "`n") }
            )
        }
        $added = [hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)
        $added['a.ps1'] = [System.Collections.Generic.HashSet[int]]::new([int[]]$AddedRange)
        $report = Get-NewCodeDuplicationReport -CorpusFiles $corpus -AddedLinesByPath $added -MaxDuplicationPercent 3.0
        $report.Passed | Should -BeFalse
        $report.DuplicationPercent | Should -BeGreaterThan -ExpectedValue 3.0
        $report.Findings[0].MatchPath | Should -Be -ExpectedValue $MatchPath
    }
}

Describe -Name 'Staged pre-commit guard runner' -Fixture {
    It -Name 'Rejects staged workflow violations: <Case>' -ForEach @(
        @{
            Case     = 'direct PSGallery Set-PSRepository (M6.11)'
            File     = '.github/workflows/ci.yml'
            Content  = "steps:`n  - run: |`n      Set-PSRepository -Name PSGallery -InstallationPolicy Trusted`n"
            Expected = '\[M6\.11\]'
        }
        @{
            Case     = 'reusable workflow github.workflow concurrency (M6.10)'
            File     = '.github/workflows/ci.yml'
            Content  = "on:`n  workflow_call:`nconcurrency:`n  group: `${{ github.workflow }}-`${{ github.run_id }}`n"
            Expected = '\[M6\.10\].*concurrency group prefix'
        }
        @{
            Case     = 'publish fast-forward drift (M6.10)'
            File     = '.github/workflows/publish.yml'
            Content  = "steps:`n  - run: |`n      git merge --ff-only `"origin/`$REF_NAME`"`n"
            Expected = '\[M6\.10\].*fast-forward'
        }
    ) -Test {
        $files = @{ $File = $Content }
        if ($File -eq '.github/workflows/publish.yml') {
            $files['.github/workflows/powershell-docs.yml'] = "ref: `${{ github.event_name == 'pull_request' && github.ref || github.sha }}"
            $files['.github/workflows/release.yml'] = ''
            $files['.github/workflows/formal-verification.yml'] = "on:`n  workflow_call:`n"
        }
        $snap = Initialize-PreCommitSnapshot -Files $files -WorkflowPaths @($File)
        Push-Location -LiteralPath $snap
        try {
            $caught = $null
            try { & $script:GuardScript } catch { $caught = $_.Exception.Message }
            $caught | Should -Not -BeNullOrEmpty
            $caught | Should -Match -RegularExpression $Expected
        } finally {
            Pop-Location
        }
    }

    It -Name 'Rejects staged PowerShell diffs exceeding 3.0% new-code duplication' -Test {
        $dup = @(Get-TestCodeBlock -Prefix 'guard' -Count 12)
        $diff = "+++ b/scripts/Copy.ps1`n@@ -0,0 +1,12 @@`n" + (($dup | ForEach-Object -Process { "+$_" }) -join "`n")
        $snap = Initialize-PreCommitSnapshot -Files @{
            'scripts/Orig.ps1' = ($dup -join "`n")
            'scripts/Copy.ps1' = ($dup -join "`n")
        } -DupPaths @('scripts/Copy.ps1') -DiffText $diff
        Push-Location -LiteralPath $snap
        try {
            $caught = $null
            try { & $script:GuardScript } catch { $caught = $_.Exception.Message }
            $caught | Should -Not -BeNullOrEmpty
            $caught | Should -Match -RegularExpression '\[DUP\] New-code duplication is 100%'
        } finally {
            Pop-Location
        }
    }

    It -Name 'Passes when staged workflow and code diff comply' -Test {
        $block = @(Get-TestCodeBlock -Prefix 'clean' -Count 12)
        $diff = "+++ b/scripts/Clean.ps1`n@@ -0,0 +1,12 @@`n" + (($block | ForEach-Object -Process { "+$_" }) -join "`n")
        $snap = Initialize-PreCommitSnapshot -Files @{
            '.github/workflows/ci.yml' = "on:`n  workflow_call:`nconcurrency:`n  group: ci-`${{ github.run_id }}`nsteps:`n  - run: |`n      & ./scripts/Initialize-TrustedPSGallery.ps1`n"
            'scripts/Clean.ps1'        = ($block -join "`n")
        } -WorkflowPaths @('.github/workflows/ci.yml') -DupPaths @('scripts/Clean.ps1') -DiffText $diff
        Push-Location -LiteralPath $snap
        try {
            (& $script:GuardScript) | Should -Match -RegularExpression 'PRE-COMMIT PASSED: checked 1 staged workflow\(s\), new-code duplication 0% <= 3\.0%\.'
        } finally {
            Pop-Location
        }
    }
}
