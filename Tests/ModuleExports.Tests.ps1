Describe -Name 'Module Cmdlet Exports' -Fixture {
    BeforeAll -Scriptblock {
        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"
        $script:Config = New-BridgeConfiguration
        Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force
    }

    It -Name 'Exports Update-BridgeStatus cmdlet' -Test {
        (Get-Command -Module BridgeWatcher).Name | Should -Contain -ExpectedValue 'Update-BridgeStatus'
    }

    It -Name 'Does not export Get-BridgeStatusComparison cmdlet' -Test {
        (Get-Command -Module BridgeWatcher).Name | Should -Not -Contain -ExpectedValue 'Get-BridgeStatusComparison'
    }

    It -Name 'Exports all 7 manifest functions when imported from a bracketed directory path' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $bracketParent = Join-Path -Path $caseDir -ChildPath 'fixture[1]'
        $copiedModuleDir = Join-Path -Path $bracketParent -ChildPath 'BridgeWatcher'
        $sourceModuleDir = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher')).ProviderPath
        $null = New-Item -ItemType Directory -Path $bracketParent -Force
        Copy-Item -LiteralPath $sourceModuleDir -Destination $copiedModuleDir -Recurse
        $copiedManifest = Join-Path -Path $copiedModuleDir -ChildPath 'BridgeWatcher.psd1'

        $exportedCount = & pwsh -NoProfile -NonInteractive -Command "Import-Module -Name '$copiedManifest' -Force -ErrorAction Stop; (Get-Command -Module 'BridgeWatcher').Count"
        $LASTEXITCODE | Should -Be -ExpectedValue 0
        [int]$exportedCount | Should -Be -ExpectedValue 7
    }

    It -Name 'Declares PowerShell 7.0+ and Core edition compatibility in BridgeWatcher.psd1' -Test {
        $manifestPath = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1')).ProviderPath
        $manifest = Test-ModuleManifest -Path $manifestPath -ErrorAction Stop
        $manifest.PowerShellVersion | Should -BeGreaterOrEqual -ExpectedValue ([version]'7.0')
        @($manifest.CompatiblePSEditions) | Should -Contain -ExpectedValue 'Core'
        @($manifest.CompatiblePSEditions) | Should -Not -Contain -ExpectedValue 'Desktop'
    }
}
