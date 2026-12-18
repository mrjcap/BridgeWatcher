Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

Describe -Name 'Get-BridgePreviousStatus' -Fixture {
    BeforeAll -Scriptblock {
        $script:Config = New-BridgeConfiguration
    }

    It -Name 'Επιστρέφει αντικείμενα από έγκυρο JSON αρχείο' -Test {
        $mockData = @(
            @{
                GefyraName   = 'Ποσειδωνία'
                GefyraStatus = 'Κλειστή με πρόγραμμα'
                ImageUrl     = 'https://example.com/image.png'
            },
            @{
                GefyraName   = 'Ισθμία'
                GefyraStatus = 'Ανοιχτή'
                ImageUrl     = 'https://example.com/image2.png'
            }
        )
        $jsonPath = "TestDrive:\mock_previous_status.json"
        $mockData | ConvertTo-Json -Depth 3 | Set-Content -Path $jsonPath -Encoding UTF8
        $result = Get-BridgePreviousStatus -Configuration $script:Config -InputFile $jsonPath
        $result.Count | Should -Be -ExpectedValue 2
        $result[0].GefyraName | Should -Be -ExpectedValue 'Ποσειδωνία'
        $result[1].GefyraStatus | Should -Be -ExpectedValue 'Ανοιχτή'
    }
    It -Name 'Round-trips a literal snapshot path containing brackets in the directory and filename' -Test {
        $config = New-BridgeConfiguration -LogDirectory $TestDrive
        $path = Join-Path -Path $TestDrive -ChildPath 'monitor[1]/status[2].json'
        $module = Get-Module -Name BridgeWatcher
        $data = [pscustomobject]@{ GefyraName = 'Fixture'; GefyraStatus = $config.Statuses.Open }
        $result = & $module {
            param($Data, $Path, $Configuration)
            Export-BridgeStatusJson -Data $Data -Path $Path -Configuration $Configuration
        } -Data $data -Path $path -Configuration $config
        $result.Success | Should -BeTrue
        Test-Path -LiteralPath $path | Should -BeTrue
        (Get-BridgePreviousStatus -InputFile $path -Configuration $config).GefyraName | Should -BeExactly -ExpectedValue 'Fixture'
    }
    It -Name 'Επιστρέφει κενό array αν το αρχείο δεν υπάρχει' -Test {
        $path = "TestDrive:\nonexistent.json"
        $result = Get-BridgePreviousStatus -Configuration $script:Config -InputFile $path
        $result | Should -Be -ExpectedValue @()
    }
    It -Name 'Ρίχνει σφάλμα αν το JSON είναι άκυρο' -Test {
        $badFile = "TestDrive:\invalid.json"
        '💩 not valid json' | Set-Content -Path $badFile -Encoding UTF8
        { Get-BridgePreviousStatus -Configuration $script:Config -InputFile $badFile } | Should -Throw
    }
    It -Name 'Throws BridgeJsonParseError when an existing snapshot file is empty or whitespace (<Case>)' -TestCases @(
        @{ Case = 'zero bytes'; Content = '' }
        @{ Case = 'whitespace only'; Content = "   `r`n  " }
    ) -Test {
        param([string]$Case, [string]$Content)
        $null = $Case
        $emptyFile = Join-Path -Path $TestDrive -ChildPath "empty-$([guid]::NewGuid().ToString('N')).json"
        [System.IO.File]::WriteAllText($emptyFile, $Content)
        { Get-BridgePreviousStatus -Configuration $script:Config -InputFile $emptyFile } | Should -Throw -ErrorId '*BridgeJsonParseError*'
    }
    It -Name 'Survives log write failures on missing snapshots and preserves BridgeJsonParseError on corrupt JSON' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Log disk full') }
        Mock -ModuleName BridgeWatcher -CommandName Write-Warning -MockWith {}

        $missingPath = Join-Path -Path $TestDrive -ChildPath "missing-$([guid]::NewGuid().ToString('N')).json"
        $coldResult = @(Get-BridgePreviousStatus -Configuration $script:Config -InputFile $missingPath)
        $coldResult.Count | Should -Be -ExpectedValue 0

        $corruptPath = Join-Path -Path $TestDrive -ChildPath "corrupt-$([guid]::NewGuid().ToString('N')).json"
        Set-Content -LiteralPath $corruptPath -Value '{invalid' -Encoding utf8
        { Get-BridgePreviousStatus -Configuration $script:Config -InputFile $corruptPath } | Should -Throw -ErrorId '*BridgeJsonParseError*'
        Should -Invoke -ModuleName BridgeWatcher -CommandName Write-Warning -Times 2 -Exactly -Scope It -ParameterFilter { $Message -like '*Log disk full*' }
    }
    It -Name 'Backfills ImageHash as $null when property is missing from old state files' -Test {
        $legacyData = @(
            @{
                GefyraName   = 'Ποσειδωνία'
                GefyraStatus = 'Ανοιχτή'
                ImageUrl     = 'https://example.com/img.png'
            }
        )
        $jsonPath = "TestDrive:\legacy_no_hash.json"
        $legacyData | ConvertTo-Json -Depth 3 | Set-Content -Path $jsonPath -Encoding UTF8
        $result = Get-BridgePreviousStatus -Configuration $script:Config -InputFile $jsonPath
        $result.ImageHash | Should -BeNullOrEmpty
        $result.PSObject.Properties.Name | Should -Contain -ExpectedValue 'ImageHash'
    }
    It -Name 'Επιστρέφει κενό array αν το JSON είναι έγκυρο αλλά δεν περιέχει εγγραφές με GefyraName' -Test {
        $mockData = @(
            @{ foo = 'bar' },
            @{ something = 'else' }
        )
        $jsonPath = "TestDrive:\valid_but_no_gefyraname.json"
        $mockData | ConvertTo-Json -Depth 3 | Set-Content -Path $jsonPath -Encoding UTF8
        $result = Get-BridgePreviousStatus -Configuration $script:Config -InputFile $jsonPath
        $result | Should -Be -ExpectedValue @()
    }

    It -Name 'Χρησιμοποιεί συμβατές παραμέτρους ανάγνωσης JSON όταν IsLegacyPowerShell είναι true' -Test {
        $savedLegacyEnv = $env:IsLegacyPowerShell
        try {
            $env:IsLegacyPowerShell = 'true'
            $mockData = @(
                @{
                    GefyraName   = 'Ισθμία'
                    GefyraStatus = 'Ανοιχτή'
                    ImageUrl     = 'https://example.com/isthmia.png'
                }
            )
            $jsonPath = 'TestDrive:\legacy_ps51_branch.json'
            $mockData | ConvertTo-Json -Depth 3 | Set-Content -Path $jsonPath -Encoding utf8BOM
            $result = Get-BridgePreviousStatus -Configuration $script:Config -InputFile $jsonPath
            $result.Count | Should -Be -ExpectedValue 1
            $result[0].GefyraName | Should -Be -ExpectedValue 'Ισθμία'
        } finally {
            $env:IsLegacyPowerShell = $savedLegacyEnv
        }
    }

    It -Name 'Απορρίπτει την εισαγωγή του module σε Windows PowerShell 5.1 (powershell.exe) λόγω απαίτησης PowerShell 7.0+' -Skip:(-not (Get-Command -Name powershell.exe -ErrorAction SilentlyContinue)) -Test {
        $moduleManifest = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1'))
        $ps51Script = @"
`$ErrorActionPreference = 'Stop'
Import-Module '$moduleManifest' -Force
"@
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($ps51Script))
        $output = & powershell.exe -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1
        $LASTEXITCODE | Should -Not -Be -ExpectedValue 0 -Because ($output | Out-String)
        ($output | Out-String) | Should -Match -RegularExpression '7\.0|PowerShellVersion'
    }

    It -Name 'Filters out malformed snapshot rows missing GefyraStatus so comparison succeeds' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force
        $malformedPath = Join-Path -Path $caseDir -ChildPath 'malformed.json'
        Set-Content -LiteralPath $malformedPath -Value '[{"GefyraName":"Ισθμία"}]' -Encoding utf8

        $previous = @(Get-BridgePreviousStatus -InputFile $malformedPath -Configuration $script:Config -WarningAction SilentlyContinue)
        $current = @(
            [PSCustomObject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = $script:Config.Statuses.Open
                ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php?1'
                ImageHash    = $null
            }
        )

        $previous.Count | Should -Be -ExpectedValue 0
        { Invoke-BridgeStatusComparison -PreviousState $previous -CurrentState $current -Configuration $script:Config } | Should -Not -Throw
    }

    It -Name 'Skips null array entries in snapshot JSON while keeping valid bridge records' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force
        $nullRowPath = Join-Path -Path $caseDir -ChildPath 'with-null.json'
        Set-Content -LiteralPath $nullRowPath -Value '[null,{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]' -Encoding utf8

        $previous = @(Get-BridgePreviousStatus -InputFile $nullRowPath -Configuration $script:Config)
        $previous.Count | Should -Be -ExpectedValue 1
        $previous[0].GefyraName | Should -BeExactly -ExpectedValue 'Ισθμία'
    }
    It -Name 'Passes Depth to ConvertFrom-Json on PowerShell 6+ and omits Depth when IsLegacyPowerShell is true' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force
        $snapFile = Join-Path -Path $caseDir -ChildPath 'legacy-depth.json'
        Set-Content -LiteralPath $snapFile -Value '[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]' -Encoding utf8

        $savedLegacy = $env:IsLegacyPowerShell
        try {
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Snap = $snapFile; Cfg = $script:Config } -ScriptBlock {
                $script:DepthPassedList = [System.Collections.Generic.List[bool]]::new()
                Mock -CommandName ConvertFrom-Json -MockWith {
                    param([string]$InputObject, [int]$Depth)
                    $null = $InputObject
                    $null = $Depth
                    $script:DepthPassedList.Add($PSBoundParameters.ContainsKey('Depth'))
                    return @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' })
                }

                $env:IsLegacyPowerShell = 'true'
                $null = Get-BridgePreviousStatus -InputFile $Snap -Configuration $Cfg
                $env:IsLegacyPowerShell = 'false'
                $null = Get-BridgePreviousStatus -InputFile $Snap -Configuration $Cfg
                Remove-Item -Path 'Env:IsLegacyPowerShell' -ErrorAction SilentlyContinue
                $null = Get-BridgePreviousStatus -InputFile $Snap -Configuration $Cfg

                $script:DepthPassedList.Count | Should -Be -ExpectedValue 3
                $script:DepthPassedList[0] | Should -BeFalse
                $script:DepthPassedList[1] | Should -BeTrue
                $script:DepthPassedList[2] | Should -BeTrue
            }
        } finally {
            if ($null -eq $savedLegacy) {
                Remove-Item -Path 'Env:IsLegacyPowerShell' -ErrorAction SilentlyContinue
            } else {
                $env:IsLegacyPowerShell = $savedLegacy
            }
        }
    }

    It -Name 'Rejects non-string GefyraName or GefyraStatus schema fields and corrupt UTF-8 byte sequences' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force

        $badSchemaPath = Join-Path -Path $caseDir -ChildPath 'bad-schema.json'
        Set-Content -LiteralPath $badSchemaPath -Value '[{"GefyraName":{"x":1},"GefyraStatus":[1,2]}]' -Encoding utf8
        @(Get-BridgePreviousStatus -InputFile $badSchemaPath -Configuration $script:Config).Count | Should -Be -ExpectedValue 0

        $badUtf8Path = Join-Path -Path $caseDir -ChildPath 'bad-utf8.json'
        $utfBytes = [System.Text.Encoding]::UTF8.GetBytes('[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]')
        $utfBytes[[Array]::IndexOf($utfBytes, [byte]0xCE)] = [byte]0xFF
        [System.IO.File]::WriteAllBytes($badUtf8Path, $utfBytes)
        { Get-BridgePreviousStatus -InputFile $badUtf8Path -Configuration $script:Config } | Should -Throw -ErrorId '*BridgeJsonParseError*'

        $badBomPath = Join-Path -Path $caseDir -ChildPath 'bad-utf8-bom.json'
        $bomBytes = [byte[]]@(0xEF, 0xBB, 0xBF) + $utfBytes
        [System.IO.File]::WriteAllBytes($badBomPath, $bomBytes)
        { Get-BridgePreviousStatus -InputFile $badBomPath -Configuration $script:Config } | Should -Throw -ErrorId '*BridgeJsonParseError*'
    }
}
