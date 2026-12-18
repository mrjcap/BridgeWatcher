Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

Describe -Name 'New-BridgeConfiguration' -Fixture {
    BeforeAll -Scriptblock {
        $script:Config = New-BridgeConfiguration
    }

    BeforeEach -Scriptblock {
        $script:SavedOutEnv = $Env:BRIDGEWATCHER_OUT
        $script:SavedPendingEnv = $Env:BRIDGEWATCHER_PENDING_DIR
        $Env:BRIDGEWATCHER_OUT = $null
        $Env:BRIDGEWATCHER_PENDING_DIR = $null
    }

    AfterEach -Scriptblock {
        $Env:BRIDGEWATCHER_OUT = $script:SavedOutEnv
        $Env:BRIDGEWATCHER_PENDING_DIR = $script:SavedPendingEnv
    }

    Context -Name 'Default Instantiation' -Fixture {
        It -Name 'Returns an object with the correct type name' -Test {
            $config = New-BridgeConfiguration
            $config.PSObject.TypeNames | Should -Contain -ExpectedValue 'BridgeWatcher.Configuration'
        }

        It -Name 'Has default intervals and iterations configured' -Test {
            $config = New-BridgeConfiguration
            $config.Defaults.IntervalSeconds | Should -Be -ExpectedValue 300
            $config.Defaults.MaxIterations | Should -Be -ExpectedValue 100
            $config.Defaults.ScheduledReopenConfirmPolls | Should -Be -ExpectedValue 2
            $config.Defaults.UnreadableScheduleReopenPolls | Should -Be -ExpectedValue 3
        }

        It -Name 'Normalizes URLs' -Test {
            $config = New-BridgeConfiguration -BaseUrl 'https://example.com'
            $config.Urls.Source | Should -Be -ExpectedValue 'https://example.com/'
            $config.Urls.BaseImage | Should -Be -ExpectedValue 'https://example.com'
        }

        It -Name 'Defaults LogDirectory to BRIDGEWATCHER_OUT when set' -Test {
            $Env:BRIDGEWATCHER_OUT = '/app/logs'
            $config = New-BridgeConfiguration
            $config.Defaults.LogDirectory | Should -Be -ExpectedValue '/app/logs'
        }

        It -Name 'Defaults PendingCheckpointDirectory to BRIDGEWATCHER_PENDING_DIR when set and TestDrive otherwise' -Test {
            $configDefault = New-BridgeConfiguration
            $configDefault.Defaults.PendingCheckpointDirectory | Should -Be -ExpectedValue 'TestDrive:\pending-checkpoints'

            $Env:BRIDGEWATCHER_PENDING_DIR = '/app/checkpoints'
            $configEnv = New-BridgeConfiguration
            $configEnv.Defaults.PendingCheckpointDirectory | Should -Be -ExpectedValue '/app/checkpoints'
        }

        It -Name 'Defaults LogDirectory to TestDrive:\logs when running in Pester' -Test {
            $config = New-BridgeConfiguration
            $config.Defaults.LogDirectory | Should -Be -ExpectedValue 'TestDrive:\logs'
        }

        It -Name 'Χρησιμοποιεί το PSScriptRoot όταν δεν υπάρχει TestDrive' -Test {
            Mock -ModuleName BridgeWatcher -CommandName Test-Path -MockWith { return $false } -ParameterFilter { $Path -eq 'TestDrive:\' }
            $config = New-BridgeConfiguration
            $config.Defaults.LogDirectory | Should -Match -RegularExpression 'logs$'
        }

        It -Name 'Contains a unified Statuses dictionary with Greek translations' -Test {
            $config = New-BridgeConfiguration
            $config.Statuses | Should -Not -BeNullOrEmpty
            $config.Statuses.Open | Should -Be -ExpectedValue 'Ανοιχτή'
            $config.Statuses.Closed | Should -Be -ExpectedValue 'Κλειστή'
            $config.Statuses.ClosedForMaintenance | Should -Be -ExpectedValue 'Κλειστή για συντήρηση'
            $config.Statuses.ClosedWithSchedule | Should -Be -ExpectedValue 'Κλειστή με πρόγραμμα'
            $config.Statuses.PermanentlyClosed | Should -Be -ExpectedValue 'Μόνιμα κλειστή'
            $config.Statuses.Unknown | Should -Be -ExpectedValue 'Άγνωστη'
        }

        It -Name 'Defines only LoggingConfig stages and levels accepted by Write-BridgeLog ValidateSet' -Test {
            $config = New-BridgeConfiguration
            $validSets = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                $cmd = Get-Command -Name Write-BridgeLog -CommandType Function
                $stageAttr = $cmd.Parameters['Stage'].Attributes |
                    Where-Object -FilterScript { $_ -is [System.Management.Automation.ValidateSetAttribute] } |
                    Select-Object -First 1
                $levelAttr = $cmd.Parameters['Level'].Attributes |
                    Where-Object -FilterScript { $_ -is [System.Management.Automation.ValidateSetAttribute] } |
                    Select-Object -First 1
                @{
                    Stages = @($stageAttr.ValidValues)
                    Levels = @($levelAttr.ValidValues)
                }
            }

            $stageKeys = @($config.LoggingConfig.Keys | Where-Object -FilterScript { $_ -like '*Stage' })
            $levelKeys = @($config.LoggingConfig.Keys | Where-Object -FilterScript { $_ -like '*Level' })

            $stageKeys.Count | Should -BeGreaterThan -ExpectedValue 0
            $levelKeys.Count | Should -BeGreaterThan -ExpectedValue 0
            ($stageKeys.Count + $levelKeys.Count) | Should -Be -ExpectedValue $config.LoggingConfig.Keys.Count

            foreach ($key in $stageKeys) {
                $validSets.Stages | Should -Contain -ExpectedValue $config.LoggingConfig[$key]
            }
            foreach ($key in $levelKeys) {
                $validSets.Levels | Should -Contain -ExpectedValue $config.LoggingConfig[$key]
            }

            $config.LoggingConfig.Keys | Should -Not -Contain -ExpectedValue 'DebugStage'
            $config.LoggingConfig.Keys | Should -Not -Contain -ExpectedValue 'ErrorLevel'
            $config.LoggingConfig.Keys | Should -Not -Contain -ExpectedValue 'InfoLevel'
        }
    }

    Context -Name 'Optional ConfigurationPath parameter' -Fixture {
        It -Name 'Loads and overlays settings when valid JSON path is provided' -Test {
            $customConfigPath = 'TestDrive:\custom-config.json'
            $json = @'
{
    "Urls": {
        "Source": "https://custom.example.com",
        "CustomUrl": "https://custom.example.com/extra"
    },
    "Defaults": {
        "IntervalSeconds": 60,
        "CustomFlag": true
    }
}
'@
            Set-Content -Path $customConfigPath -Value $json -Encoding utf8
            $config = New-BridgeConfiguration -ConfigurationPath $customConfigPath
            $config.Urls.Source | Should -Be -ExpectedValue 'https://custom.example.com'
            $config.Urls.CustomUrl | Should -Be -ExpectedValue 'https://custom.example.com/extra'
            $config.Defaults.IntervalSeconds | Should -Be -ExpectedValue 60
            $config.Defaults.CustomFlag | Should -Be -ExpectedValue $true
        }

        It -Name 'Throws FileNotFoundException when configuration path does not exist' -Test {
            { New-BridgeConfiguration -ConfigurationPath 'TestDrive:\missing.json' } | Should -Throw
        }

        It -Name 'Loads partial JSON override containing only Defaults without Urls under strict mode' -Test {
            $partialDefaultsPath = 'TestDrive:\partial-defaults.json'
            Set-Content -Path $partialDefaultsPath -Value '{"Defaults":{"IntervalSeconds":60}}' -Encoding utf8
            $config = New-BridgeConfiguration -ConfigurationPath $partialDefaultsPath
            $config.Defaults.IntervalSeconds | Should -Be -ExpectedValue 60
            $config.Urls.Source | Should -Be -ExpectedValue 'https://www.topvision.gr/dioriga/'
        }

        It -Name 'Loads partial JSON override containing only Urls without Defaults under strict mode' -Test {
            $partialUrlsPath = 'TestDrive:\partial-urls.json'
            Set-Content -Path $partialUrlsPath -Value '{"Urls":{"Source":"https://partial.example.com/"}}' -Encoding utf8
            $config = New-BridgeConfiguration -ConfigurationPath $partialUrlsPath
            $config.Urls.Source | Should -Be -ExpectedValue 'https://partial.example.com/'
            $config.Defaults.IntervalSeconds | Should -Be -ExpectedValue 300
        }

        It -Name 'Rejects invalid ConfigurationPath JSON (<Case>)' -ForEach @(
            @'
negative IntervalSeconds|{"Defaults":{"IntervalSeconds":-1}}|*IntervalSeconds*
negative MaxIterations|{"Defaults":{"MaxIterations":-1}}|*MaxIterations*
zero MaxConsecutiveFailures|{"Defaults":{"MaxConsecutiveFailures":0}}|*MaxConsecutiveFailures*
non-integer IntervalSeconds|{"Defaults":{"IntervalSeconds":"fast"}}|*IntervalSeconds*
zero HttpRequestTimeout|{"Defaults":{"HttpRequestTimeout":0}}|*HttpRequestTimeout*
negative MaxWaitTimeMinutes|{"Defaults":{"MaxWaitTimeMinutes":-5}}|*MaxWaitTimeMinutes*
zero JsonDepth|{"Defaults":{"JsonDepth":0}}|*JsonDepth*
zero ScheduledReopenConfirmPolls|{"Defaults":{"ScheduledReopenConfirmPolls":0}}|*ScheduledReopenConfirmPolls*
zero UnreadableScheduleReopenPolls|{"Defaults":{"UnreadableScheduleReopenPolls":0}}|*UnreadableScheduleReopenPolls*
blank LogDirectory|{"Defaults":{"LogDirectory":"   "}}|*LogDirectory*
null JSON root|null|*JSON object*
singleton-array JSON root|[{"Defaults":{"IntervalSeconds":60}}]|*JSON object*
empty-array JSON root|[]|*JSON object*
string JSON root|"hello"|*JSON object*
numeric JSON root|123|*JSON object*
boolean JSON root|true|*JSON object*
non-object Defaults section|{"Defaults":"oops"}|*Defaults*JSON object*
array Defaults section|{"Defaults":[{"IntervalSeconds":60}]}|*Defaults*JSON object*
non-object Urls section|{"Urls":123}|*Urls*JSON object*
invalid Urls.Source|{"Urls":{"Source":"not-a-uri"}}|*Urls.Source*
non-string Urls.Source|{"Urls":{"Source":123}}|*Urls.Source*
missing host in Urls.Source|{"Urls":{"Source":"https:///status"}}|*Urls.Source*
empty Urls.BaseImage|{"Urls":{"BaseImage":""}}|*Urls.BaseImage*
embedded credentials in Urls.OCRApi|{"Urls":{"OCRApi":"https://user:pass@vision.googleapis.com/v1"}}|*Urls.OCRApi*
non-http scheme in Urls.PushoverApi|{"Urls":{"PushoverApi":"ftp://api.pushover.net/1/messages.json"}}|*Urls.PushoverApi*
empty TimezoneIds|{"Defaults":{"TimezoneIds":[]}}|*TimezoneIds*
blank TimezoneIds entry|{"Defaults":{"TimezoneIds":["UTC","   "]}}|*TimezoneIds*
unresolvable TimezoneIds|{"Defaults":{"TimezoneIds":["Invalid/Zone"]}}|*TimezoneIds*
'@ -split '\r?\n' | Where-Object -FilterScript { $_ } | ForEach-Object -Process {
                $parts = $_ -split '\|', 3
                @{ Case = $parts[0]; Json = $parts[1]; Expected = $parts[2] }
            }
        ) -Test {
            $badPath = Join-Path -Path $TestDrive -ChildPath "invalid-defaults-$([guid]::NewGuid().ToString('N')).json"
            Set-Content -LiteralPath $badPath -Value $Json -Encoding utf8
            { New-BridgeConfiguration -ConfigurationPath $badPath } | Should -Throw -ExpectedMessage $Expected
        }

        It -Name 'Throws FileNotFoundException when ConfigurationPath points to a directory' -Test {
            $dirPath = Join-Path -Path $TestDrive -ChildPath "cfg-dir-$([guid]::NewGuid().ToString('N'))"
            $null = New-Item -Path $dirPath -ItemType Directory -Force
            $err = $null
            try {
                $null = New-BridgeConfiguration -ConfigurationPath $dirPath
            } catch {
                $err = $_
            }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception | Should -BeOfType -ExpectedType ([System.IO.FileNotFoundException])
        }

        It -Name 'Accepts TimezoneIds override when at least one fallback ID resolves' -Test {
            $tzPath = Join-Path -Path $TestDrive -ChildPath "tz-fallback-$([guid]::NewGuid().ToString('N')).json"
            Set-Content -LiteralPath $tzPath -Value '{"Defaults":{"TimezoneIds":["Invalid/PlatformOnly","UTC"]}}' -Encoding utf8
            $config = New-BridgeConfiguration -ConfigurationPath $tzPath
            @($config.Defaults.TimezoneIds) | Should -Be -ExpectedValue @('Invalid/PlatformOnly', 'UTC')
        }

        It -Name 'Loads valid JSON override when IsLegacyPowerShell is true' -Test {
            $savedLegacyEnv = $env:IsLegacyPowerShell
            try {
                $env:IsLegacyPowerShell = 'true'
                $legacyConfigPath = Join-Path -Path $TestDrive -ChildPath 'legacy-config.json'
                Set-Content -LiteralPath $legacyConfigPath -Value '{"Defaults":{"IntervalSeconds":60}}' -Encoding utf8
                $config = New-BridgeConfiguration -ConfigurationPath $legacyConfigPath
                $config.Defaults.IntervalSeconds | Should -Be -ExpectedValue 60
            } finally {
                $env:IsLegacyPowerShell = $savedLegacyEnv
            }
        }
    }

    Context -Name 'Parameter overrides' -Fixture {
        It -Name 'Χρησιμοποιεί DefaultMaxIterations αν παρασχεθεί' -Test {
            $config = New-BridgeConfiguration -BaseUrl 'https://test.com' -OCRApiUrl 'https://ocr.com' -PushoverApiUrl 'https://po.com' -DefaultMaxIterations 500
            $config.Defaults.MaxIterations | Should -Be -ExpectedValue 500
        }

        It -Name 'Θέτει MaxConsecutiveFailures αν παρασχεθεί' -Test {
            $config = New-BridgeConfiguration -BaseUrl 'https://test.com' -OCRApiUrl 'https://ocr.com' -PushoverApiUrl 'https://po.com' -MaxConsecutiveFailures 20
            $config.Defaults.MaxConsecutiveFailures | Should -Be -ExpectedValue 20
        }

        It -Name 'Allows overriding default intervals and iterations' -Test {
            $config = New-BridgeConfiguration -DefaultIntervalSeconds 120 -DefaultMaxIterations 50
            $config.Defaults.IntervalSeconds | Should -Be -ExpectedValue 120
            $config.Defaults.MaxIterations | Should -Be -ExpectedValue 50
        }

        It -Name 'Applies ValidateRange constraint on DefaultIntervalSeconds' -Test {
            { New-BridgeConfiguration -DefaultIntervalSeconds 0 } | Should -Throw
            { New-BridgeConfiguration -DefaultIntervalSeconds 3601 } | Should -Throw
        }

        It -Name 'Applies ValidateRange constraint on DefaultMaxIterations' -Test {
            { New-BridgeConfiguration -DefaultMaxIterations -1 } | Should -Throw
            { New-BridgeConfiguration -DefaultMaxIterations 1001 } | Should -Throw
        }

        It -Name 'Allows overriding PushoverApiUrl' -Test {
            $config = New-BridgeConfiguration -PushoverApiUrl 'https://custom.pushover.example/messages'
            $config.Urls.PushoverApi | Should -Be -ExpectedValue 'https://custom.pushover.example/messages'
        }

        It -Name 'Uses default PushoverApiUrl when not specified' -Test {
            $config = New-BridgeConfiguration
            $config.Urls.PushoverApi | Should -Be -ExpectedValue 'https://api.pushover.net/1/messages.json'
        }

        It -Name 'Rejects plaintext HTTP endpoint for <ParameterName> at configuration time' -ForEach @(
            @{ ParameterName = 'BaseUrl'; Value = ([UriBuilder]::new('http', 'www.topvision.gr', -1, '/dioriga').Uri.AbsoluteUri) }
            @{ ParameterName = 'OCRApiUrl'; Value = ([UriBuilder]::new('http', 'vision.googleapis.com', -1, '/v1/images:annotate').Uri.AbsoluteUri) }
            @{ ParameterName = 'PushoverApiUrl'; Value = ([UriBuilder]::new('http', 'api.pushover.net', -1, '/1/messages.json').Uri.AbsoluteUri) }
        ) -Test {
            $params = @{ $ParameterName = $Value }
            { New-BridgeConfiguration @params } | Should -Throw -ExpectedMessage '*https*'
        }

        It -Name 'Rejects a plaintext Source override even when BaseImage is HTTPS' -Test {
            $path = Join-Path -Path $TestDrive -ChildPath 'source.json'
            Set-Content -LiteralPath $path -Value (@{ Urls = @{ Source = [UriBuilder]::new('http', 'example.com').Uri.AbsoluteUri } } | ConvertTo-Json) -Encoding utf8
            { New-BridgeConfiguration -ConfigurationPath $path } | Should -Throw -ExpectedMessage '*Urls.Source*https*'
        }

        It -Name 'Rejects JsonDepth 1 in external configuration JSON' -Test {
            $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $caseDir -Force
            $cfgPath = Join-Path -Path $caseDir -ChildPath 'bad-depth.json'
            Set-Content -LiteralPath $cfgPath -Value '{"Defaults":{"JsonDepth":1}}' -Encoding utf8

            { New-BridgeConfiguration -ConfigurationPath $cfgPath } | Should -Throw -ExpectedMessage '*JsonDepth*'
        }

        It -Name 'Returns an empty string from Resolve-BridgeFirstNonEmptyString when all candidates are blank' -Test {
            InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                Resolve-BridgeFirstNonEmptyString -Candidates @('', '   ') | Should -BeExactly -ExpectedValue ''
            }
        }

        It -Name 'Accepts exact upper bounds in Assert-BridgeConfigurationDefault, rejects non-string URLs in Test-BridgeHttpsUrl, and honors IsLegacyPowerShell in Import-BridgeConfigurationOverride' -Test {
            $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $caseDir -Force
            $maxCfgPath = Join-Path -Path $caseDir -ChildPath 'max-bounds.json'
            Set-Content -LiteralPath $maxCfgPath -Value '{"Defaults":{"IntervalSeconds":3600,"MaxIterations":1000,"MaxConsecutiveFailures":1440,"HttpRequestTimeout":3600,"MaxWaitTimeMinutes":120,"JsonDepth":20,"ScheduledReopenConfirmPolls":20,"UnreadableScheduleReopenPolls":20}}' -Encoding utf8

            $maxCfg = New-BridgeConfiguration -ConfigurationPath $maxCfgPath
            $maxCfg.Defaults.IntervalSeconds | Should -Be -ExpectedValue 3600
            $maxCfg.Defaults.JsonDepth | Should -Be -ExpectedValue 20

            $savedLegacy = $env:IsLegacyPowerShell
            try {
                InModuleScope -ModuleName BridgeWatcher -Parameters @{ CfgPath = $maxCfgPath } -ScriptBlock {
                    Test-BridgeHttpsUrl -Url 12345 | Should -BeFalse
                    Test-BridgeHttpsUrl -Url ([pscustomobject]@{ Value = 'https://example.com' }) | Should -BeFalse

                    $script:NoEnumCaptured = [System.Collections.Generic.List[bool]]::new()
                    Mock -CommandName ConvertFrom-Json -MockWith {
                        param([string]$InputObject, [switch]$NoEnumerate)
                        $null = $InputObject
                        $script:NoEnumCaptured.Add([bool]$NoEnumerate)
                        return [pscustomobject]@{ Defaults = [pscustomobject]@{ JsonDepth = 10 } }
                    }

                    $baseCfg = New-BridgeConfiguration
                    $env:IsLegacyPowerShell = 'true'
                    $null = Import-BridgeConfigurationOverride -Config $baseCfg -ConfigurationPath $CfgPath
                    $env:IsLegacyPowerShell = 'false'
                    $null = Import-BridgeConfigurationOverride -Config $baseCfg -ConfigurationPath $CfgPath
                    Remove-Item -Path 'Env:IsLegacyPowerShell' -ErrorAction SilentlyContinue
                    $null = Import-BridgeConfigurationOverride -Config $baseCfg -ConfigurationPath $CfgPath

                    $script:NoEnumCaptured.Count | Should -Be -ExpectedValue 3
                    $script:NoEnumCaptured[0] | Should -BeFalse
                    $script:NoEnumCaptured[1] | Should -BeTrue
                    $script:NoEnumCaptured[2] | Should -BeTrue
                }
            } finally {
                if ($null -eq $savedLegacy) {
                    Remove-Item -Path 'Env:IsLegacyPowerShell' -ErrorAction SilentlyContinue
                } else {
                    $env:IsLegacyPowerShell = $savedLegacy
                }
            }
        }

        It -Name 'Rejects 0-byte configuration files with ArgumentException and normalizes scalar TimezoneIds to string array' -Test {
            $zeroPath = Join-Path -Path $TestDrive -ChildPath "zero-$([guid]::NewGuid().ToString('N')).json"
            [System.IO.File]::WriteAllText($zeroPath, '')
            $err = $null
            try { $null = New-BridgeConfiguration -ConfigurationPath $zeroPath } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception | Should -BeOfType -ExpectedType ([System.ArgumentException])

            $scalarPath = Join-Path -Path $TestDrive -ChildPath "scalar-tz-$([guid]::NewGuid().ToString('N')).json"
            Set-Content -LiteralPath $scalarPath -Value '{"Defaults":{"TimezoneIds":"UTC"}}' -Encoding utf8
            $cfgScalar = New-BridgeConfiguration -ConfigurationPath $scalarPath
            $cfgScalar.Defaults.TimezoneIds | Should -BeOfType -ExpectedType ([string])
            ($cfgScalar.Defaults.TimezoneIds -is [string[]]) | Should -BeTrue
            $cfgScalar.Defaults.TimezoneIds.Count | Should -Be -ExpectedValue 1
        }

        It -Name 'Handles empty PropertyName, typed non-string IDictionary, null dictionary values, and single-element arrays in Get-BridgeOptionalProperty' -Test {
            InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                Get-BridgeOptionalProperty -InputObject ([pscustomobject]@{ a = 1 }) -PropertyName '' | Should -BeNullOrEmpty
                $intDict = [System.Collections.Generic.Dictionary[int, string]]::new()
                $intDict[1] = 'x'
                Get-BridgeOptionalProperty -InputObject $intDict -PropertyName 'a' | Should -BeNullOrEmpty

                $ht = @{ missingNull = $null; items = @('only') }
                Get-BridgeOptionalProperty -InputObject $ht -PropertyName 'missingNull' | Should -BeNullOrEmpty
                $htArr = Get-BridgeOptionalProperty -InputObject $ht -PropertyName 'items'
                ($htArr -is [array]) | Should -BeTrue
                $htArr.Count | Should -Be -ExpectedValue 1
                $htArr[0] | Should -BeExactly -ExpectedValue 'only'

                $objArr = Get-BridgeOptionalProperty -InputObject ([pscustomobject]@{ items = @('only') }) -PropertyName 'items'
                ($objArr -is [array]) | Should -BeTrue
                $objArr.Count | Should -Be -ExpectedValue 1
                $objArr[0] | Should -BeExactly -ExpectedValue 'only'
            }
        }

        It -Name 'Resolves user-writable LocalApplicationData or temp fallback log directories without climbing above Private' -Test {
            InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                $fromLocal = Resolve-BridgeDefaultLogDirectory -LocalAppData 'C:\Users\demo\AppData\Local'
                $fromLocal | Should -BeExactly -ExpectedValue ([System.IO.Path]::Combine('C:\Users\demo\AppData\Local', 'BridgeWatcher', 'logs'))

                $fromTemp = Resolve-BridgeDefaultLogDirectory -LocalAppData ''
                $fromTemp | Should -BeExactly -ExpectedValue ([System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), 'BridgeWatcher', 'logs'))
                [System.IO.Path]::IsPathRooted($fromTemp) | Should -BeTrue

                $prevEap = $ErrorActionPreference
                $cfgFile = Join-Path -Path $TestDrive -ChildPath 'eap-override.json'
                '{}' | Set-Content -LiteralPath $cfgFile -Encoding utf8
                try {
                    $ErrorActionPreference = 'Continue'
                    Mock -CommandName Get-Content -MockWith {
                        Write-Error -Message 'read non-terminating' -ErrorAction ([string]$PesterBoundParameters['ErrorAction'])
                        return '{"Defaults":{"IntervalSeconds":60}}'
                    }
                    { Read-BridgeConfigurationOverrideJson -ConfigurationPath $cfgFile } | Should -Throw
                } finally {
                    $ErrorActionPreference = $prevEap
                }
            }
        }
    }
}
