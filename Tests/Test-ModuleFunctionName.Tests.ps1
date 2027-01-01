BeforeAll -ScriptBlock {
    $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '..')).ProviderPath
    $script:CheckerPath = Join-Path -Path $script:RepoRoot -ChildPath 'scripts/Test-ModuleFunctionName.ps1'
    $script:HistoryScriptPath = Join-Path -Path $script:RepoRoot -ChildPath 'scripts/check-module-function-history.sh'
    $script:PreCommitPath = Join-Path -Path $script:RepoRoot -ChildPath '.githooks/pre-commit'
    $script:BashTestPath = Join-Path -Path $script:RepoRoot -ChildPath 'Tests/module-function-names.sh'
    $script:BashExe = if ($IsWindows -and (Test-Path -LiteralPath 'C:\Program Files\Git\usr\bin\bash.exe')) {
        'C:\Program Files\Git\usr\bin\bash.exe'
    } elseif ($IsWindows -and (Test-Path -LiteralPath 'C:\Program Files\Git\bin\bash.exe')) {
        'C:\Program Files\Git\bin\bash.exe'
    } else {
        (Get-Command -Name bash -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    }

    <#
    .SYNOPSIS
    Runs a Git command inside an isolated fixture repository without host config.
    .DESCRIPTION
    Overrides global and system Git config so host hooks and signing settings never leak into test commits.
    .PARAMETER RepoDir
    Absolute path to the temporary Git repository.
    .PARAMETER Arguments
    Arguments passed to git.
    .PARAMETER GlobalConfigPath
    Optional path to an empty or custom Git global config file.
    #>
    function script:Invoke-IsolatedGit {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$RepoDir,
            [Parameter(Mandatory)][string[]]$Arguments,
            [Parameter()][string]$GlobalConfigPath
        )

        $prevNoSystem = $env:GIT_CONFIG_NOSYSTEM
        $prevGlobal = $env:GIT_CONFIG_GLOBAL
        try {
            $env:GIT_CONFIG_NOSYSTEM = '1'
            $env:GIT_CONFIG_GLOBAL = if ($GlobalConfigPath) { $GlobalConfigPath } else { Join-Path -Path $RepoDir -ChildPath '.empty-gitconfig' }
            if (-not (Test-Path -LiteralPath $env:GIT_CONFIG_GLOBAL)) {
                Set-Content -LiteralPath $env:GIT_CONFIG_GLOBAL -Value '' -Encoding ascii
            }
            $output = & git -C $RepoDir @Arguments 2>&1
            return [PSCustomObject]@{
                ExitCode = $LASTEXITCODE
                Output   = ($output -join "`n")
            }
        } finally {
            $env:GIT_CONFIG_NOSYSTEM = $prevNoSystem
            $env:GIT_CONFIG_GLOBAL = $prevGlobal
        }
    }

    <#
    .SYNOPSIS
    Runs a Bash script inside a working directory with optional Git config and PATH overrides.
    .DESCRIPTION
    Executes the resolved Bash binary and returns exit code plus combined output.
    .PARAMETER WorkingDirectory
    Directory to execute Bash from.
    .PARAMETER Arguments
    Arguments passed to Bash.
    .PARAMETER GlobalConfigPath
    Optional GIT_CONFIG_GLOBAL override.
    .PARAMETER PathOverride
    Optional PATH override.
    #>
    function script:Invoke-FixtureBash {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$WorkingDirectory,
            [Parameter(Mandatory)][string[]]$Arguments,
            [Parameter()][string]$GlobalConfigPath,
            [Parameter()][string]$PathOverride
        )

        $prevNoSystem = $env:GIT_CONFIG_NOSYSTEM
        $prevGlobal = $env:GIT_CONFIG_GLOBAL
        $prevPath = $env:PATH
        $prevWd = [Environment]::CurrentDirectory
        Push-Location -LiteralPath $WorkingDirectory
        try {
            [Environment]::CurrentDirectory = $WorkingDirectory
            $env:GIT_CONFIG_NOSYSTEM = '1'
            $env:GIT_CONFIG_GLOBAL = if ($GlobalConfigPath) { $GlobalConfigPath } else { Join-Path -Path $WorkingDirectory -ChildPath '.empty-gitconfig' }
            if (-not (Test-Path -LiteralPath $env:GIT_CONFIG_GLOBAL)) {
                Set-Content -LiteralPath $env:GIT_CONFIG_GLOBAL -Value '' -Encoding ascii
            }
            if ($PathOverride) {
                $env:PATH = $PathOverride
            } elseif ($IsWindows) {
                $bashDir = Split-Path -Path $script:BashExe -Parent
                $env:PATH = "$bashDir$([IO.Path]::PathSeparator)$prevPath"
            }
            $exitCode = 0
            $joined = ''
            for ($attempt = 1; $attempt -le 3; $attempt++) {
                $output = & $script:BashExe @Arguments 2>&1
                $exitCode = $LASTEXITCODE
                $joined = ($output -join "`n")
                if (-not ($IsWindows -and $exitCode -ne 0 -and $joined -match 'cygheap read copy failed')) {
                    break
                }
            }
            return [PSCustomObject]@{
                ExitCode = $exitCode
                Output   = $joined
            }
        } finally {
            Pop-Location
            [Environment]::CurrentDirectory = $prevWd
            $env:GIT_CONFIG_NOSYSTEM = $prevNoSystem
            $env:GIT_CONFIG_GLOBAL = $prevGlobal
            $env:PATH = $prevPath
        }
    }

    <#
    .SYNOPSIS
    Commits staged fixture changes with deterministic author metadata.
    .DESCRIPTION
    Stages the specified path and creates a local commit inside the isolated fixture repository.
    .PARAMETER RepoDir
    Path to the fixture Git repository.
    .PARAMETER StagePath
    Relative path to stage before committing.
    .PARAMETER Message
    Commit message for the fixture commit.
    #>
    function script:New-FixtureCommit {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$RepoDir,
            [Parameter(Mandatory)][string]$StagePath,
            [Parameter(Mandatory)][string]$Message
        )

        $null = Invoke-IsolatedGit -RepoDir $RepoDir -Arguments @('add', $StagePath)
        $null = Invoke-IsolatedGit -RepoDir $RepoDir -Arguments @('-c', 'user.name=Fixture', '-c', 'user.email=user@example.com', 'commit', '-qm', $Message)
    }
}

Describe -Name 'Module function name guardrails' -Fixture {
    BeforeEach -ScriptBlock {
        $script:FixtureDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:FixtureDir -Force
        $null = Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('init', '-q', '--template=', '-b', 'main')
        $null = New-Item -ItemType Directory -Path (Join-Path -Path $script:FixtureDir -ChildPath 'BridgeWatcher/Private') -Force
        $null = New-Item -ItemType Directory -Path (Join-Path -Path $script:FixtureDir -ChildPath 'scripts') -Force
        $null = New-Item -ItemType Directory -Path (Join-Path -Path $script:FixtureDir -ChildPath '.githooks') -Force
        Copy-Item -LiteralPath $script:CheckerPath -Destination (Join-Path -Path $script:FixtureDir -ChildPath 'scripts/Test-ModuleFunctionName.ps1')
        Copy-Item -LiteralPath $script:PreCommitPath -Destination (Join-Path -Path $script:FixtureDir -ChildPath '.githooks/pre-commit')
    }

    It -Name 'rejects invalid Git tree references in Test-ModuleFunctionName.ps1' -Test {
        Push-Location -LiteralPath $script:RepoRoot
        try {
            { & $script:CheckerPath -BaseTree 'HEAD' -TargetTree 'nonexistent-ref-xyz' } | Should -Throw -ExpectedMessage '*Cannot enumerate Git tree*'
        } finally {
            Pop-Location
        }
    }

    It -Name 'treats all-zero base SHA on a clean tip commit as passing instead of walking pre-base history' -Test {
        Set-Content -LiteralPath (Join-Path -Path $script:FixtureDir -ChildPath 'BridgeWatcher/Private/Alpha.ps1') -Value 'function Get-Alpha {}'
        New-FixtureCommit -RepoDir $script:FixtureDir -StagePath 'BridgeWatcher' -Message 'add-alpha'
        $null = Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('rm', '-q', 'BridgeWatcher/Private/Alpha.ps1')
        $null = Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('-c', 'user.name=Fixture', '-c', 'user.email=user@example.com', 'commit', '-qm', 'drop-alpha-historically')
        Set-Content -LiteralPath (Join-Path -Path $script:FixtureDir -ChildPath 'README.txt') -Value 'clean'
        New-FixtureCommit -RepoDir $script:FixtureDir -StagePath 'README.txt' -Message 'clean-tip'

        $result = Invoke-FixtureBash -WorkingDirectory $script:FixtureDir -Arguments @($script:HistoryScriptPath, ('0' * 40), 'HEAD')
        $result.ExitCode | Should -Be -ExpectedValue 0 -Because "all-zero base should check tip only, but output was: $($result.Output)"
    }

    It -Name 'rejects a deleted function even when check-module-function-history.sh runs from a subdirectory' -Test {
        Set-Content -LiteralPath (Join-Path -Path $script:FixtureDir -ChildPath 'BridgeWatcher/Private/Alpha.ps1') -Value 'function Get-Alpha {}'
        New-FixtureCommit -RepoDir $script:FixtureDir -StagePath 'BridgeWatcher' -Message 'baseline'
        $baseSha = (Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('rev-parse', 'HEAD')).Output.Trim()
        $null = Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('rm', '-q', 'BridgeWatcher/Private/Alpha.ps1')
        $null = Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('-c', 'user.name=Fixture', '-c', 'user.email=user@example.com', 'commit', '-qm', 'drop-alpha')
        $subDir = Join-Path -Path $script:FixtureDir -ChildPath 'Subdir'
        $null = New-Item -ItemType Directory -Path $subDir -Force

        $result = Invoke-FixtureBash -WorkingDirectory $subDir -Arguments @($script:HistoryScriptPath, $baseSha, 'HEAD')
        $result.ExitCode | Should -Not -Be -ExpectedValue 0 -Because 'running from a subdirectory must not silently skip BridgeWatcher diffs'
    }

    It -Name 'saves scripts/Test-ModuleFunctionName.ps1 with consistent CRLF line endings and no double CR' -Test {
        $bytes = [System.IO.File]::ReadAllBytes($script:CheckerPath)
        $bareLf = 0
        $doubleCr = 0
        for ($i = 0; $i -lt $bytes.Length; $i++) {
            if ($bytes[$i] -eq 10 -and ($i -eq 0 -or $bytes[$i - 1] -ne 13)) {
                $bareLf++
            }
            if ($bytes[$i] -eq 13 -and $i + 1 -lt $bytes.Length -and $bytes[$i + 1] -eq 13) {
                $doubleCr++
            }
        }
        $bareLf | Should -Be -ExpectedValue 0 -Because 'repository rules require CRLF line endings for .ps1 files'
        $doubleCr | Should -Be -ExpectedValue 0 -Because 'PowerShell files must not contain corrupt CR-CR-LF sequences'
    }

    It -Name 'rejects a conflicted merge resolved to HEAD when a function from MERGE_HEAD is dropped' -Test {
        $baseFile = Join-Path -Path $script:FixtureDir -ChildPath 'BridgeWatcher/Private/Base.ps1'
        Set-Content -LiteralPath $baseFile -Value 'function Get-Base {}'
        New-FixtureCommit -RepoDir $script:FixtureDir -StagePath 'BridgeWatcher' -Message 'c0'
        $null = Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('checkout', '-q', '-b', 'topic')
        Set-Content -LiteralPath $baseFile -Value "function Get-Base {}`nfunction Get-Topic {}"
        New-FixtureCommit -RepoDir $script:FixtureDir -StagePath 'BridgeWatcher' -Message 'add-topic'
        $null = Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('checkout', '-q', 'main')
        Set-Content -LiteralPath $baseFile -Value "function Get-Base {}`nfunction Get-Main {}"
        New-FixtureCommit -RepoDir $script:FixtureDir -StagePath 'BridgeWatcher' -Message 'add-main'
        $null = Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('-c', 'user.name=Fixture', '-c', 'user.email=user@example.com', 'merge', '--no-commit', '--no-ff', 'topic')
        (Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('rev-parse', '--verify', '-q', 'MERGE_HEAD')).ExitCode | Should -Be -ExpectedValue 0
        $null = Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('checkout', '--ours', '--', 'BridgeWatcher/Private/Base.ps1')
        $null = Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('add', 'BridgeWatcher/Private/Base.ps1')

        $result = Invoke-FixtureBash -WorkingDirectory $script:FixtureDir -Arguments @('.githooks/pre-commit')
        $result.ExitCode | Should -Not -Be -ExpectedValue 0 -Because 'pre-commit must check MERGE_HEAD as well as HEAD'
    }

    It -Name 'pre-push checks the outgoing content: <Case>' -ForEach @(
        @{ Case = 'clean match'; Ref = 'HEAD'; Dirty = $false; ExitCode = 0; Expected = 'fixture gate ran' }
        @{ Case = 'different tree'; Ref = 'HEAD^'; Dirty = $false; ExitCode = 1; Expected = 'outgoing tree' }
        @{ Case = 'dirty checkout'; Ref = 'HEAD'; Dirty = $true; ExitCode = 1; Expected = 'working tree' }
        @{ Case = 'deletion only'; Ref = ''; Dirty = $true; ExitCode = 0; Expected = '^$' }
    ) -Test {
        $gate = Join-Path -Path $script:FixtureDir -ChildPath 'gate.ps1'
        Copy-Item -LiteralPath (Join-Path -Path $script:RepoRoot -ChildPath '.githooks/pre-push') -Destination (Join-Path -Path $script:FixtureDir -ChildPath '.githooks/pre-push')
        New-FixtureCommit -RepoDir $script:FixtureDir -StagePath '.' -Message 'initial hook'
        Set-Content -LiteralPath $gate -Value 'Write-Output -InputObject "fixture gate ran"'
        New-FixtureCommit -RepoDir $script:FixtureDir -StagePath 'gate.ps1' -Message 'add gate'
        if ($Dirty) { Add-Content -LiteralPath $gate -Value 'exit 0' }
        $oid = if ($Ref) { (Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('rev-parse', $Ref)).Output } else { '0' * 40 }
        $inputPath = Join-Path -Path $script:FixtureDir -ChildPath '.git/push-input'
        [IO.File]::WriteAllText($inputPath, "refs/heads/main $oid refs/heads/main $('0' * 40)`n")
        $result = Invoke-FixtureBash -WorkingDirectory $script:FixtureDir -Arguments @('-c', 'bash .githooks/pre-push < .git/push-input')
        $result.ExitCode | Should -Be -ExpectedValue $ExitCode
        $result.Output | Should -Match -RegularExpression $Expected
    }

    It -Name 'reports PRE-COMMIT FAILED when pwsh is missing from PATH' -Test {
        $baseFile = Join-Path -Path $script:FixtureDir -ChildPath 'BridgeWatcher/Private/Base.ps1'
        Set-Content -LiteralPath $baseFile -Value 'function Get-Base {}'
        New-FixtureCommit -RepoDir $script:FixtureDir -StagePath 'BridgeWatcher' -Message 'c0'
        Set-Content -LiteralPath $baseFile -Value "function Get-Base {}`nfunction Get-New {}"
        $null = Invoke-IsolatedGit -RepoDir $script:FixtureDir -Arguments @('add', 'BridgeWatcher')

        $gitExe = (Get-Command -Name git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
        if ($IsWindows) {
            $fakeBinDir = Join-Path -Path $script:FixtureDir -ChildPath 'fake-bin'
            $null = New-Item -ItemType Directory -Path $fakeBinDir -Force
            $gitPosix = ($gitExe -replace '\\', '/') -replace '^([A-Za-z]):/', { "/$($_.Groups[1].Value.ToLowerInvariant())/" }
            $gitShim = "#!/usr/bin/env bash`nexec '$gitPosix' `"`$@`"`n"
            [System.IO.File]::WriteAllText((Join-Path -Path $fakeBinDir -ChildPath 'git'), $gitShim, [System.Text.UTF8Encoding]::new($false))
            $gitDir = Split-Path -Path $gitExe -Parent
            $bashDir = Split-Path -Path $script:BashExe -Parent
            $gitBinDir = Join-Path -Path (Split-Path -Path (Split-Path -Path $bashDir -Parent) -Parent) -ChildPath 'bin'
            $extraDirs = @($gitDir, $bashDir, $gitBinDir) | Where-Object -FilterScript { (Test-Path -LiteralPath $_) -and -not (Test-Path -LiteralPath (Join-Path -Path $_ -ChildPath 'pwsh.exe')) -and -not (Test-Path -LiteralPath (Join-Path -Path $_ -ChildPath 'pwsh')) }
            $noPwshPath = (@($fakeBinDir) + @($extraDirs)) -join [IO.Path]::PathSeparator
        } else {
            $fakeBinDir = Join-Path -Path $script:FixtureDir -ChildPath 'fake-bin'
            $null = New-Item -ItemType Directory -Path $fakeBinDir -Force
            $null = New-Item -ItemType SymbolicLink -Path (Join-Path -Path $fakeBinDir -ChildPath 'git') -Target $gitExe
            $noPwshPath = $fakeBinDir
        }

        $result = Invoke-FixtureBash -WorkingDirectory $script:FixtureDir -Arguments @('.githooks/pre-commit') -PathOverride $noPwshPath
        $result.ExitCode | Should -Be -ExpectedValue 1 -Because "expected exit 1 with friendly error, got output: $($result.Output)"
        $result.Output | Should -Match -RegularExpression 'PRE-COMMIT FAILED: pwsh was not found on PATH\.'
    }

    It -Name 'works after Set-Location when .NET CurrentDirectory is outside the repository' -Test {
        $prevWd = [Environment]::CurrentDirectory
        Push-Location -LiteralPath $script:RepoRoot
        try {
            [Environment]::CurrentDirectory = [System.IO.Path]::GetTempPath()
            { & $script:CheckerPath -BaseTree 'HEAD' -TargetTree 'HEAD' } | Should -Not -Throw
        } finally {
            Pop-Location
            [Environment]::CurrentDirectory = $prevWd
        }
    }

    It -Name 'isolates Tests/module-function-names.sh from host commit.gpgsign and core.hooksPath' -Test {
        $hooksDir = Join-Path -Path $script:FixtureDir -ChildPath 'host-hooks'
        $null = New-Item -ItemType Directory -Path $hooksDir -Force
        $hostHook = Join-Path -Path $hooksDir -ChildPath 'pre-commit'
        Set-Content -LiteralPath $hostHook -Value "#!/usr/bin/env bash`necho 'HOST_HOOK_RAN' >&2`nexit 1`n" -NoNewline
        $globalCfg = Join-Path -Path $script:FixtureDir -ChildPath 'host.gitconfig'
        $hooksPosix = $hooksDir -replace '\\', '/'
        Set-Content -LiteralPath $globalCfg -Value "[core]`n`thooksPath = $hooksPosix`n[commit]`n`tgpgsign = true`n" -NoNewline

        $result = Invoke-FixtureBash -WorkingDirectory $script:RepoRoot -Arguments @($script:BashTestPath) -GlobalConfigPath $globalCfg
        $result.ExitCode | Should -Be -ExpectedValue 0 -Because "test suite must ignore host git config, got output: $($result.Output)"
    }
}
