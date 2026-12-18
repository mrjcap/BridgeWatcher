Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

Describe -Name 'Get-BridgeStatusMonitor' -Fixture {
    BeforeAll -Scriptblock {

        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Public/Update-BridgeStatus.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Public/Get-BridgeStatusMonitor.ps1"
        $script:Config = New-BridgeConfiguration
    }

    Context -Name 'Default Parameters' -Fixture {
        It -Name 'Καλεί Update-BridgeStatus και Start-Sleep σε loop' -Test {
            Mock -CommandName Update-BridgeStatus -MockWith { @{ dummy = $true } }
            Mock -CommandName Start-Sleep

            $monitorParams = @{
                OutputFile = 'test.json'
                ApiKey     = 'dummy-api-key'
                PoUserKey  = 'dummy-user-key'
                PoApiKey   = 'dummy-app-key'
            }

            Get-BridgeStatusMonitor @monitorParams -MaxIterations 2 -IntervalSeconds 1 -Configuration $script:Config
            Should -Invoke -CommandName Update-BridgeStatus -Times 2 -Exactly
            Should -Invoke -CommandName Start-Sleep -Times 1 -Exactly
        }
    }

    Context -Name 'Όταν ζητείται μόνο μία επανάληψη' -Fixture {
        It -Name 'Δεν κάνει Sleep μετά την πρώτη' -Test {
            Mock -CommandName Update-BridgeStatus -MockWith { @{ dummy = $true } }
            Mock -CommandName Start-Sleep

            $monitorParams = @{
                OutputFile = 'test.json'
                ApiKey     = 'dummy-api-key'
                PoUserKey  = 'dummy-user-key'
                PoApiKey   = 'dummy-app-key'
            }

            Get-BridgeStatusMonitor @monitorParams -MaxIterations 1 -IntervalSeconds 10 -Configuration $script:Config
            Should -Invoke -CommandName Update-BridgeStatus -Times 1 -Exactly
            Should -Invoke -CommandName Start-Sleep -Times 0 -Exactly
        }
    }

    Context -Name 'Με ενεργοποιημένο Verbose' -Fixture {
        It -Name 'Εκτυπώνει verbose μηνύματα' -Test {
            Mock -CommandName Update-BridgeStatus -MockWith { @{ dummy = $true } }
            Mock -CommandName Start-Sleep

            $monitorParams = @{
                OutputFile = 'test.json'
                ApiKey     = 'dummy-api-key'
                PoUserKey  = 'dummy-user-key'
                PoApiKey   = 'dummy-app-key'
            }

            { Get-BridgeStatusMonitor @monitorParams -MaxIterations 1 -IntervalSeconds 1 -Verbose -Configuration $script:Config } | Should -Not -Throw
        }
    }

    Context -Name 'Ελέγχει παραμέτρους' -Fixture {
        It -Name 'Χρησιμοποιεί την τιμή του IntervalSeconds' -Test {
            Mock -CommandName Update-BridgeStatus -MockWith { @{ dummy = $true } }
            Mock -CommandName Start-Sleep

            $monitorParams = @{
                OutputFile = 'test.json'
                ApiKey     = 'dummy-api-key'
                PoUserKey  = 'dummy-user-key'
                PoApiKey   = 'dummy-app-key'
            }

            Get-BridgeStatusMonitor @monitorParams -MaxIterations 2 -IntervalSeconds 123 -Configuration $script:Config
            Should -Invoke -CommandName Start-Sleep -ParameterFilter { $Seconds -eq 123 } -Times 1 -Exactly
        }
    }

    Context -Name 'Custom Action Parameter' -Fixture {
        It -Name 'Executes custom Action instead of Update-BridgeStatus' -Test {
            Mock -CommandName Update-BridgeStatus -MockWith { }
            Mock -CommandName Start-Sleep

            $tracker = @{ Called = $false }
            $customAction = {
                $tracker.Called = $true
            }

            $monitorParams = @{
                OutputFile = 'test.json'
                ApiKey     = 'dummy-api-key'
                PoUserKey  = 'dummy-user-key'
                PoApiKey   = 'dummy-app-key'
                Action     = $customAction
            }

            Get-BridgeStatusMonitor @monitorParams -MaxIterations 2 -IntervalSeconds 1 -Configuration $script:Config
            $tracker.Called | Should -Be -ExpectedValue $true
            Should -Invoke -CommandName Update-BridgeStatus -Times 0 -Exactly
        }

        It -Name 'Executes custom Action without ApiKey, PoUserKey, or PoApiKey and omits unbound keys from splat' -Test {
            Mock -CommandName Update-BridgeStatus -MockWith { }
            Mock -CommandName Start-Sleep
            Mock -CommandName Write-BridgeLog

            $script:capturedSplat = $null
            $customAction = {
                param($splat)
                $script:capturedSplat = $splat
            }

            { Get-BridgeStatusMonitor -Configuration $script:Config -OutputFile 'test.json' -MaxIterations 1 -IntervalSeconds 1 -Action $customAction } | Should -Not -Throw
            $script:capturedSplat | Should -Not -BeNullOrEmpty
            $script:capturedSplat.OutputFile | Should -Be -ExpectedValue 'test.json'
            $script:capturedSplat.ContainsKey('ApiKey') | Should -BeFalse
            $script:capturedSplat.ContainsKey('PoUserKey') | Should -BeFalse
            $script:capturedSplat.ContainsKey('PoApiKey') | Should -BeFalse
            Should -Invoke -CommandName Update-BridgeStatus -Times 0 -Exactly
        }

        It -Name 'Enforces DefaultAction mandatory keys and CustomAction optional keys via ParameterSets' -Test {
            $cmdInfo = Get-Command -Name Get-BridgeStatusMonitor
            $cmdInfo.DefaultParameterSet | Should -Be -ExpectedValue 'DefaultAction'

            $defaultSet = $cmdInfo.ParameterSets | Where-Object -FilterScript { $_.Name -eq 'DefaultAction' }
            ($defaultSet.Parameters | Where-Object -FilterScript { $_.Name -eq 'ApiKey' }).IsMandatory | Should -BeTrue
            ($defaultSet.Parameters | Where-Object -FilterScript { $_.Name -eq 'PoUserKey' }).IsMandatory | Should -BeTrue
            ($defaultSet.Parameters | Where-Object -FilterScript { $_.Name -eq 'PoApiKey' }).IsMandatory | Should -BeTrue

            $customSet = $cmdInfo.ParameterSets | Where-Object -FilterScript { $_.Name -eq 'CustomAction' }
            ($customSet.Parameters | Where-Object -FilterScript { $_.Name -eq 'Action' }).IsMandatory | Should -BeTrue
            ($customSet.Parameters | Where-Object -FilterScript { $_.Name -eq 'ApiKey' }).IsMandatory | Should -BeFalse
            ($customSet.Parameters | Where-Object -FilterScript { $_.Name -eq 'PoUserKey' }).IsMandatory | Should -BeFalse
            ($customSet.Parameters | Where-Object -FilterScript { $_.Name -eq 'PoApiKey' }).IsMandatory | Should -BeFalse

            { Get-BridgeStatusMonitor -Configuration $script:Config -OutputFile 'test.json' -ApiKey '' -PoUserKey 'u' -PoApiKey 'p' } | Should -Throw
        }
    }

    Context -Name 'Exception Handling' -Fixture {
        It -Name 'Συνεχίζει την εκτέλεση όταν αποτυγχάνει η Update-BridgeStatus αλλά τουλάχιστον μία πετυχαίνει' -Test {
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Start-Sleep
            $script:callCount = 0
            Mock -CommandName Update-BridgeStatus -MockWith {
                $script:callCount++
                if ($script:callCount -eq 2) {
                    return @{ dummy = $true }
                } else {
                    throw 'Test Exception'
                }
            }

            $startBridgeStatusMonitorSplat = @{
                MaxIterations   = 3
                IntervalSeconds = 1
                OutputFile      = 'C:\Logs\bridge.json'
                ApiKey          = 'api123'
                PoUserKey       = 'user123'
                PoApiKey        = 'token123'
            }

            { Get-BridgeStatusMonitor @startBridgeStatusMonitorSplat -Configuration $script:Config } | Should -Not -Throw
            Should -Invoke -CommandName Write-BridgeLog -Times 1 -Exactly -ParameterFilter {
                $Stage -eq $script:Config.LoggingConfig.InfoStage -and
                $Level -eq $script:Config.LoggingConfig.VerboseLevel -and
                $Message -like "$($script:Config.StatusMessages.MonitoringStart)*"
            }
            Should -Invoke -CommandName Write-BridgeLog -Times 2 -Exactly -ParameterFilter {
                $Stage -eq $script:Config.LoggingConfig.ErrorStage -and
                $Level -eq $script:Config.LoggingConfig.WarningLevel -and
                $Message -like "$($script:Config.ErrorMessages.MonitoringError)*Test Exception*"
            }
            Should -Invoke -CommandName Write-BridgeLog -Times 1 -Exactly -ParameterFilter {
                $Stage -eq $script:Config.LoggingConfig.InfoStage -and
                $Level -eq $script:Config.LoggingConfig.VerboseLevel -and
                $Message -like "$($script:Config.StatusMessages.MonitoringComplete)*"
            }
        }
    }
    Context -Name 'Προεπιλεγμένες Παράμετροι' -Fixture {
        It -Name 'Χρησιμοποιεί DefaultMaxIterations και DefaultIntervalSeconds αν δεν δοθούν' -Test {
            Mock -CommandName Update-BridgeStatus -MockWith { @{ dummy = $true } }

            $mockConfig = New-BridgeConfiguration
            $mockConfig.Defaults.MaxIterations = 1
            $mockConfig.Defaults.IntervalSeconds = 1

            Get-BridgeStatusMonitor -Configuration $mockConfig -OutputFile 'test.json' -ApiKey 'dummy' -PoUserKey 'dummy' -PoApiKey 'dummy'
            Should -Invoke -CommandName Update-BridgeStatus -Times 1 -Exactly
        }
    }



    Context -Name 'Loop Failure Contract' -Fixture {
        It -Name 'Throws a terminating error if the maximum consecutive failures are reached' -Test {
            Mock -CommandName Update-BridgeStatus -MockWith { throw "Simulated API Failure" }
            Mock -CommandName Start-Sleep
            Mock -CommandName Write-BridgeLog

            $script:Config.Defaults.MaxConsecutiveFailures = 5

            $monitorParams = @{
                OutputFile = 'test.json'
                ApiKey     = 'dummy'
                PoUserKey  = 'dummy'
                PoApiKey   = 'dummy'
                Configuration = $script:Config
            }

            { Get-BridgeStatusMonitor @monitorParams -MaxIterations 10 -IntervalSeconds 1 -Configuration $script:Config } | Should -Throw -ExpectedMessage "Monitoring failed 5 consecutive times. Halting."
            Should -Invoke -CommandName Update-BridgeStatus -Times 5 -Exactly
        }

        It -Name 'Terminates immediately on iteration 1 with zero Start-Sleep calls on ParameterBindingException' -Test {
            Mock -CommandName Start-Sleep
            Mock -CommandName Write-BridgeLog

            $script:bindingAttemptCount = 0
            $failingAction = {
                $script:bindingAttemptCount++
                Update-BridgeStatus -Configuration $script:Config -OutputFile '' -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'p'
            }

            { Get-BridgeStatusMonitor -Configuration $script:Config -OutputFile 'test.json' -MaxIterations 5 -IntervalSeconds 10 -Action $failingAction } | Should -Throw
            $script:bindingAttemptCount | Should -Be -ExpectedValue 1
            Should -Invoke -CommandName Start-Sleep -Times 0 -Exactly
        }

        It -Name 'Honors outage tolerance and recovers when error log write fails during a transient poll error' -Test {
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Write-Warning -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Write-BridgeLog -ParameterFilter { $Level -eq $script:Config.LoggingConfig.WarningLevel } -MockWith {
                throw [System.IO.IOException]::new('Disk full during error log')
            }

            $cfg = New-BridgeConfiguration -MaxConsecutiveFailures 3 -DefaultIntervalSeconds 1
            $script:attemptCounter = 0
            $flakyAction = {
                $script:attemptCounter++
                if ($script:attemptCounter -eq 1) {
                    throw 'Transient upstream outage'
                }
                return 'recovered'
            }

            { Get-BridgeStatusMonitor -Configuration $cfg -OutputFile 'test.json' -MaxIterations 2 -IntervalSeconds 1 -Action $flakyAction } | Should -Not -Throw
            $script:attemptCounter | Should -Be -ExpectedValue 2
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Disk full during error log*' }
        }

        It -Name 'Preserves MONITOR_LOOP_FAILED with poll inner exception when outage tolerance is reached and error logging also fails' -Test {
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Write-Warning -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Write-BridgeLog -ParameterFilter { $Level -eq $script:Config.LoggingConfig.WarningLevel } -MockWith {
                throw [System.IO.IOException]::new('Disk full during error log')
            }

            $cfg = New-BridgeConfiguration -MaxConsecutiveFailures 2 -DefaultIntervalSeconds 1
            $err = $null
            try {
                Get-BridgeStatusMonitor -Configuration $cfg -OutputFile 'test.json' -MaxIterations 5 -IntervalSeconds 1 -Action { throw 'Upstream 503' }
            } catch {
                $err = $_
            }

            $err | Should -Not -BeNullOrEmpty
            ($err.FullyQualifiedErrorId -split ',')[0] | Should -BeExactly -ExpectedValue 'MONITOR_LOOP_FAILED'
            $err.Exception.InnerException.Message | Should -BeExactly -ExpectedValue 'Upstream 503'
        }

        It -Name 'Completes cleanly with a warning when only the MonitoringComplete log write fails' -Test {
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Write-Warning -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Write-BridgeLog -ParameterFilter { $Message -like "$($script:Config.StatusMessages.MonitoringComplete)*" } -MockWith {
                throw [System.IO.IOException]::new('Disk full on completion log')
            }

            $script:completedPolls = 0
            { Get-BridgeStatusMonitor -Configuration $script:Config -OutputFile 'test.json' -MaxIterations 2 -IntervalSeconds 1 -Action { $script:completedPolls++ } } | Should -Not -Throw

            $script:completedPolls | Should -Be -ExpectedValue 2
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Disk full on completion log*' }
        }

        It -Name 'Continues into polling and warns when startup log write fails' -Test {
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Write-Warning -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Disk full on startup log') }

            $script:startupPolls = 0
            { Get-BridgeStatusMonitor -Configuration $script:Config -OutputFile 'test.json' -MaxIterations 1 -IntervalSeconds 1 -Action { $script:startupPolls++ } } | Should -Not -Throw

            $script:startupPolls | Should -Be -ExpectedValue 1
            Should -Invoke -CommandName Write-Warning -Times 2 -Exactly -Scope It -ParameterFilter { $Message -like '*Disk full on startup log*' }
        }

        It -Name 'Keeps polling and writes snapshot when the daily log file path is unwritable' -Test {
            $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $logDir = Join-Path -Path $caseDir -ChildPath 'logs'
            $todayLog = Join-Path -Path $logDir -ChildPath ("BridgeWatcher-{0}.log" -f (Get-Date -Format 'yyyy-MM-dd'))
            $null = New-Item -ItemType Directory -Path $todayLog -Force
            $snapshotPath = Join-Path -Path $caseDir -ChildPath 'status.json'
            $cfg = New-BridgeConfiguration -LogDirectory $logDir -MaxConsecutiveFailures 2 -DefaultIntervalSeconds 1

            $healthyHtml = @'
<div class="panel panel-primary"><div class="panel-heading"><h3>Γέφυρα Ισθμίας</h3></div><div class="panel-body"><img src="image-bridge-open-no-schedule.php?1" /><img src="info.php?1" /></div></div>
<div class="panel panel-primary"><div class="panel-heading"><h3>Γέφυρα Ποσειδωνίας</h3></div><div class="panel-body"><img src="image-bridge-open-no-schedule.php?2" /><img src="info.php?2" /></div></div>
'@
            Mock -CommandName Start-Sleep -ModuleName 'BridgeWatcher' -MockWith {}
            Mock -CommandName Invoke-WebRequest -ModuleName 'BridgeWatcher' -MockWith { [PSCustomObject]@{ Content = $healthyHtml } }
            Mock -CommandName Invoke-RestMethod -ModuleName 'BridgeWatcher' -MockWith { [PSCustomObject]@{ status = 1 } }

            $monitorParams = @{
                Configuration   = $cfg
                MaxIterations   = 2
                IntervalSeconds = 1
                OutputFile      = $snapshotPath
                ApiKey          = 'a'
                PoUserKey       = 'u'
                PoApiKey        = 'k'
            }
            { BridgeWatcher\Get-BridgeStatusMonitor @monitorParams -WarningAction SilentlyContinue } | Should -Not -Throw
            Should -Invoke -CommandName Invoke-WebRequest -ModuleName 'BridgeWatcher' -Times 2 -Exactly -Scope It
            Test-Path -LiteralPath $snapshotPath | Should -BeTrue
            @(Get-Content -LiteralPath $snapshotPath -Raw -Encoding utf8 | ConvertFrom-Json).Count | Should -Be -ExpectedValue 2
        }

        It -Name 'Halts with MONITOR_LOOP_FAILED when a custom Action emits non-terminating Write-Error on every iteration' -Test {
            $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $caseDir -Force
            $snapshotPath = Join-Path -Path $caseDir -ChildPath 'status.json'
            $cfg = New-BridgeConfiguration -MaxConsecutiveFailures 2 -DefaultIntervalSeconds 1
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}

            $script:nonTermCount = 0
            $err = $null
            $prevEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                try {
                    Get-BridgeStatusMonitor -Configuration $cfg -OutputFile $snapshotPath -MaxIterations 5 -IntervalSeconds 1 -Action {
                        param($ActionParams)
                        $null = $ActionParams
                        $script:nonTermCount++
                        Write-Error -Exception ([System.IO.IOException]::new("Simulated non-terminating failure $($script:nonTermCount)")) -ErrorId 'DISK_IO_FAIL'
                    }
                } catch {
                    $err = $_
                }
            } finally {
                $ErrorActionPreference = $prevEap
            }

            $err | Should -Not -BeNullOrEmpty
            ($err.FullyQualifiedErrorId -split ',')[0] | Should -BeExactly -ExpectedValue 'MONITOR_LOOP_FAILED'
            $err.Exception.InnerException | Should -BeOfType -ExpectedType ([System.IO.IOException])
            $err.Exception.InnerException.Message | Should -Match -RegularExpression 'Simulated non-terminating failure 2'
            $script:nonTermCount | Should -Be -ExpectedValue 2
        }
        It -Name 'Does not raise MONITOR_LOOP_ALL_FAILED when zero iterations execute' -Test {
            Mock -CommandName Test-BridgeMonitorIterationPending -MockWith { return $false }
            Mock -CommandName Write-BridgeLog -MockWith {}

            { Get-BridgeStatusMonitor -Configuration $script:Config -MaxIterations 1 -IntervalSeconds 1 -OutputFile "$TestDrive\zero-iter.json" -Action { 'noop' } } | Should -Not -Throw
        }

        It -Name 'Allows exit-0 native stderr without failing and still fails on non-zero native stderr' -Test {
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}
            $cfg = New-BridgeConfiguration -MaxConsecutiveFailures 1 -DefaultIntervalSeconds 1

            $okOut = Get-BridgeStatusMonitor -Configuration $cfg -OutputFile 'test.json' -MaxIterations 1 -IntervalSeconds 1 -Action {
                param($ActionParams)
                $null = $ActionParams
                & pwsh -NoProfile -Command "[Console]::Error.WriteLine('benign stderr'); exit 0"
                'clean-output'
            }
            @($okOut) | Should -Be -ExpectedValue @('clean-output')

            {
                Get-BridgeStatusMonitor -Configuration $cfg -OutputFile 'test.json' -MaxIterations 1 -IntervalSeconds 1 -Action {
                    param($ActionParams)
                    $null = $ActionParams
                    & pwsh -NoProfile -Command "[Console]::Error.WriteLine('fatal stderr'); exit 1"
                }
            } | Should -Throw -ErrorId '*MONITOR_LOOP_*'
        }

        It -Name 'Detects Write-Error failures even when caller sets ErrorActionPreference to SilentlyContinue' -Test {
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}
            $cfg = New-BridgeConfiguration -MaxConsecutiveFailures 1 -DefaultIntervalSeconds 1

            $prevEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'SilentlyContinue'
                {
                    Get-BridgeStatusMonitor -Configuration $cfg -OutputFile 'test.json' -MaxIterations 1 -IntervalSeconds 1 -Action {
                        param($ActionParams)
                        $null = $ActionParams
                        Write-Error -Message 'silently-masked failure'
                    }
                } | Should -Throw -ErrorId '*MONITOR_LOOP_*'
                $ErrorActionPreference | Should -Be -ExpectedValue 'SilentlyContinue'
            } finally {
                $ErrorActionPreference = $prevEap
            }
        }

        It -Name 'Logs ParameterBindingException before halting immediately' -Test {
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}
            $cfg = New-BridgeConfiguration -MaxConsecutiveFailures 3 -DefaultIntervalSeconds 1

            {
                Get-BridgeStatusMonitor -Configuration $cfg -OutputFile 'test.json' -MaxIterations 3 -IntervalSeconds 1 -Action {
                    param($ActionParams)
                    $null = $ActionParams
                    Update-BridgeStatus -Configuration $cfg -OutputFile '' -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'p'
                }
            } | Should -Throw
            Should -Invoke -CommandName Write-BridgeLog -Times 1 -Exactly -Scope It -ParameterFilter {
                $Stage -eq $cfg.LoggingConfig.ErrorStage -and $Level -eq $cfg.LoggingConfig.WarningLevel
            }

            & {
                [CmdletBinding()]
                param()
                $res = Invoke-BridgeMonitorAction -Action { param($p) $null = $p; 'single-monitor-output' } -ActionParams @{} -Cmdlet $PSCmdlet
                $res -is [object[]] | Should -BeTrue
                $res.Count | Should -Be -ExpectedValue 1
            }
        }
    }
}



