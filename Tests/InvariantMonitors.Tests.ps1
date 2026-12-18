Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1') -Force
. (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelper.ps1')

Describe -Name 'Opt-In Runtime Invariant Monitors (BRIDGEWATCHER_VERIFY_INVARIANTS)' -Fixture {
    BeforeAll -Scriptblock {
        $script:Config = New-BridgeConfiguration
        $script:OrigEnv = $env:BRIDGEWATCHER_VERIFY_INVARIANTS
    }

    AfterAll -Scriptblock {
        $env:BRIDGEWATCHER_VERIFY_INVARIANTS = $script:OrigEnv
    }

    BeforeEach -Scriptblock {
        Reset-BridgeInvariantMonitorStat
        $env:BRIDGEWATCHER_VERIFY_INVARIANTS = $script:OrigEnv
    }

    Context -Name 'Environment gating and stats tracking' -Fixture {
        It -Name 'Stays inactive when BRIDGEWATCHER_VERIFY_INVARIANTS is unset or 0' -Test {
            $env:BRIDGEWATCHER_VERIFY_INVARIANTS = $null
            Test-BridgeInvariantMonitorEnabled | Should -BeFalse

            $env:BRIDGEWATCHER_VERIFY_INVARIANTS = '0'
            Test-BridgeInvariantMonitorEnabled | Should -BeFalse

            $badPrev = [PSCustomObject]@{
                GefyraName   = $script:Config.BridgeNames.poseidonia
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                To           = '09/07/2026 12:00'
            }
            $badCurr = [PSCustomObject]@{
                GefyraName   = $script:Config.BridgeNames.poseidonia
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                To           = ''
                MinimumTo    = ''
            }
            Invoke-BridgeRuntimeInvariantCheck -PreviousState @($badPrev) -PersistedState @($badCurr) -Configuration $script:Config | Should -BeTrue
            (Get-BridgeInvariantMonitorStat).Checks | Should -Be -ExpectedValue 0
        }

        It -Name 'Activates when BRIDGEWATCHER_VERIFY_INVARIANTS=1' -Test {
            $env:BRIDGEWATCHER_VERIFY_INVARIANTS = '1'
            Test-BridgeInvariantMonitorEnabled | Should -BeTrue

            $prev = [PSCustomObject]@{
                GefyraName   = $script:Config.BridgeNames.poseidonia
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                To           = '09/07/2026 12:00'
            }
            $curr = [PSCustomObject]@{
                GefyraName   = $script:Config.BridgeNames.poseidonia
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                MinimumTo    = '09/07/2026 12:00'
                ImageHash    = ''
            }
            Invoke-BridgeRuntimeInvariantCheck -PreviousState @($prev) -PersistedState @($curr) -Configuration $script:Config | Should -BeTrue
            (Get-BridgeInvariantMonitorStat).Checks | Should -BeGreaterOrEqual -ExpectedValue 1
            (Get-BridgeInvariantMonitorStat).Violations | Should -Be -ExpectedValue 0
        }
    }

    Context -Name 'MinimumTo monotonicity monitor' -Fixture {
        It -Name 'Passes when schedule bound advances or is preserved in MinimumTo on failed OCR' -Test {
            $prev = [PSCustomObject]@{
                GefyraName   = $script:Config.BridgeNames.poseidonia
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                To           = '09/07/2026 12:00'
                ImageHash    = 'HASH1'
            }
            $nextFailedOcr = [PSCustomObject]@{
                GefyraName   = $script:Config.BridgeNames.poseidonia
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                To           = ''
                MinimumTo    = '09/07/2026 12:00'
                ImageHash    = ''
            }
            $nextExtended = [PSCustomObject]@{
                GefyraName   = $script:Config.BridgeNames.poseidonia
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                To           = '09/07/2026 13:30'
                MinimumTo    = ''
                ImageHash    = 'HASH2'
            }
            Confirm-BridgeMinimumToMonotonicity -PreviousRecord $prev -CurrentRecord $nextFailedOcr -Configuration $script:Config | Should -BeTrue
            Confirm-BridgeMinimumToMonotonicity -PreviousRecord $nextFailedOcr -CurrentRecord $nextExtended -Configuration $script:Config | Should -BeTrue
        }

        It -Name 'Throws when schedule bound is lost, regresses, or stamps stale To without ImageHash' -Test {
            $prev = [PSCustomObject]@{
                GefyraName   = $script:Config.BridgeNames.poseidonia
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                To           = '09/07/2026 12:00'
                ImageHash    = 'HASH1'
            }
            $lost = [PSCustomObject]@{
                GefyraName   = $script:Config.BridgeNames.poseidonia
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                To           = ''
                MinimumTo    = ''
                ImageHash    = ''
            }
            $regressed = [PSCustomObject]@{
                GefyraName   = $script:Config.BridgeNames.poseidonia
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                To           = '09/07/2026 11:00'
                ImageHash    = 'HASH2'
            }
            $staleTo = [PSCustomObject]@{
                GefyraName   = $script:Config.BridgeNames.poseidonia
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                To           = '09/07/2026 12:00'
                MinimumTo    = '09/07/2026 12:00'
                ImageHash    = ''
            }
            { Confirm-BridgeMinimumToMonotonicity -PreviousRecord $prev -CurrentRecord $lost -Configuration $script:Config } | Should -Throw -ExpectedMessage '*lost schedule bound*'
            { Confirm-BridgeMinimumToMonotonicity -PreviousRecord $prev -CurrentRecord $regressed -Configuration $script:Config } | Should -Throw -ExpectedMessage '*regressed*'
            { Confirm-BridgeMinimumToMonotonicity -PreviousRecord $prev -CurrentRecord $staleTo -Configuration $script:Config } | Should -Throw -ExpectedMessage '*despite empty ImageHash*'
            (Get-BridgeInvariantMonitorStat).Violations | Should -Be -ExpectedValue 3
        }
    }

    Context -Name 'Atomic snapshot validity monitor' -Fixture {
        It -Name 'Accepts valid snapshot and rejects corrupt JSON, stray temp files, and stale Open Observation' -Test {
            $workDir = Join-Path -Path $TestDrive -ChildPath 'inv-snap'
            $null = New-Item -ItemType Directory -Path $workDir -Force
            $snapPath = Join-Path -Path $workDir -ChildPath 'status.json'

            $validPayload = @(
                [PSCustomObject]@{
                    GefyraName   = $script:Config.BridgeNames.poseidonia
                    GefyraStatus = $script:Config.Statuses.Open
                }
            )
            Set-Content -LiteralPath $snapPath -Value ($validPayload | ConvertTo-Json -Depth 5) -Encoding utf8
            Confirm-BridgeAtomicSnapshotValidity -SnapshotPath $snapPath -Configuration $script:Config | Should -BeTrue

            $strayTmp = Join-Path -Path $workDir -ChildPath 'status.json.12345.tmp'
            Set-Content -LiteralPath $strayTmp -Value 'partial' -Encoding utf8
            { Confirm-BridgeAtomicSnapshotValidity -SnapshotPath $snapPath -Configuration $script:Config } | Should -Throw -ExpectedMessage '*leftover temp file*'
            Remove-Item -LiteralPath $strayTmp -Force

            $staleObsPayload = @(
                [PSCustomObject]@{
                    GefyraName   = $script:Config.BridgeNames.poseidonia
                    GefyraStatus = $script:Config.Statuses.Open
                    Observation  = [PSCustomObject]@{ ConsecutiveOpenCount = 1 }
                }
            )
            Set-Content -LiteralPath $snapPath -Value ($staleObsPayload | ConvertTo-Json -Depth 5) -Encoding utf8
            { Confirm-BridgeAtomicSnapshotValidity -SnapshotPath $snapPath -Configuration $script:Config } | Should -Throw -ExpectedMessage '*stale Observation.ConsecutiveOpenCount*'

            Set-Content -LiteralPath $snapPath -Value '{corrupt json' -Encoding utf8
            { Confirm-BridgeAtomicSnapshotValidity -SnapshotPath $snapPath -Configuration $script:Config } | Should -Throw -ExpectedMessage '*invalid JSON*'
        }
    }

    Context -Name 'Deferred-opening preservation monitor' -Fixture {
        It -Name 'Accepts deferred ClosedWithSchedule preservation and flags premature Open persistence' -Test {
            $prev = @(
                [PSCustomObject]@{
                    GefyraName   = $script:Config.BridgeNames.poseidonia
                    GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                    To           = '09/07/2026 12:00'
                    ImageHash    = 'HASH1'
                }
            )
            $curr = @(
                [PSCustomObject]@{
                    GefyraName   = $script:Config.BridgeNames.poseidonia
                    GefyraStatus = $script:Config.Statuses.Open
                    ImageUrl     = 'https://example.test/image-bridge-open-no-schedule.php'
                }
            )
            $deferredPersisted = @(
                [PSCustomObject]@{
                    GefyraName   = $script:Config.BridgeNames.poseidonia
                    GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                    To           = '09/07/2026 12:00'
                    ImageHash    = 'HASH1'
                    Observation  = [PSCustomObject]@{ ConsecutiveOpenCount = 1 }
                }
            )
            Confirm-BridgeDeferredOpeningPreservation -PreviousState $prev -CurrentState $curr -PersistedState $deferredPersisted -DiffResult @() -Configuration $script:Config | Should -BeTrue

            $prematurePersisted = @(
                [PSCustomObject]@{
                    GefyraName   = $script:Config.BridgeNames.poseidonia
                    GefyraStatus = $script:Config.Statuses.Open
                }
            )
            { Confirm-BridgeDeferredOpeningPreservation -PreviousState $prev -CurrentState $curr -PersistedState $prematurePersisted -DiffResult @() -Configuration $script:Config } | Should -Throw -ExpectedMessage '*prematurely flipped*'
        }
    }
}
