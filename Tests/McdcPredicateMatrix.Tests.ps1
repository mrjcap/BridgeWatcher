Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1') -Force
. (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelper.ps1')

Describe -Name 'MC/DC Compound Predicate Truth-Table Matrix' -Fixture {
    BeforeAll -Scriptblock {
        $script:Config = New-BridgeConfiguration
        $script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..'))
        $script:RunScriptPath = Join-Path -Path $script:RepoRoot -ChildPath 'run.ps1'
    }

    Context -Name 'Update-BridgeStatus.ps1 compound predicates' -Fixture {
        It -Name 'Exercises all 5 MC/DC rows of Test-BridgePendingCheckpointEnvelope header guard (L308)' -Test {
            $results = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                $validItem = [pscustomobject]@{ GefyraName = 'Poseidonia'; GefyraStatus = 'Open' }
                return [pscustomobject]@{
                    MissingStamp    = Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Data = @($validItem) }) -CurrentStamp 'S1'
                    MissingData     = Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1' }) -CurrentStamp 'S1'
                    MismatchedStamp = Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S2'; Data = @($validItem) }) -CurrentStamp 'S1'
                    NullData        = Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = $null }) -CurrentStamp 'S1'
                    AllValid        = Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = @($validItem) }) -CurrentStamp 'S1'
                }
            }
            $results.MissingStamp | Should -BeFalse
            $results.MissingData | Should -BeFalse
            $results.MismatchedStamp | Should -BeFalse
            $results.NullData | Should -BeFalse
            $results.AllValid | Should -BeTrue
        }

        It -Name 'Exercises all 5 MC/DC rows of Test-BridgePendingCheckpointEnvelope item guard (L317)' -Test {
            $results = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                return [pscustomobject]@{
                    MissingName   = Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = @([pscustomobject]@{ GefyraStatus = 'Open' }) }) -CurrentStamp 'S1'
                    BlankName     = Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = @([pscustomobject]@{ GefyraName = '   '; GefyraStatus = 'Open' }) }) -CurrentStamp 'S1'
                    MissingStatus = Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = @([pscustomobject]@{ GefyraName = 'P' }) }) -CurrentStamp 'S1'
                    BlankStatus   = Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = @([pscustomobject]@{ GefyraName = 'P'; GefyraStatus = '  ' }) }) -CurrentStamp 'S1'
                    AllValid      = Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = @([pscustomobject]@{ GefyraName = 'P'; GefyraStatus = 'Open' }) }) -CurrentStamp 'S1'
                }
            }
            $results.MissingName | Should -BeFalse
            $results.BlankName | Should -BeFalse
            $results.MissingStatus | Should -BeFalse
            $results.BlankStatus | Should -BeFalse
            $results.AllValid | Should -BeTrue
        }

        It -Name 'Exercises all 4 MC/DC rows of Test-BridgeOwnedPrivatePath Unix ownership and mode predicate (L277)' -Test {
            $probeFile = Join-Path -Path $TestDrive -ChildPath 'mcdc-owned.json'
            Set-Content -LiteralPath $probeFile -Value '{}' -Encoding utf8

            $metaBox = @{ Value = $null }
            Mock -ModuleName BridgeWatcher -CommandName Get-BridgeUnixPathMeta -MockWith {
                return $metaBox.Value
            }.GetNewClosure()

            $rNullMeta = InModuleScope -ModuleName BridgeWatcher -Parameters @{ P = $probeFile } -ScriptBlock {
                Test-BridgeOwnedPrivatePath -Path $P
            }
            $metaBox.Value = [pscustomobject]@{ OwnerUid = 1001; CurrentUid = 1000; Mode = 0x180 }
            $rWrongOwner = InModuleScope -ModuleName BridgeWatcher -Parameters @{ P = $probeFile } -ScriptBlock {
                Test-BridgeOwnedPrivatePath -Path $P
            }
            $metaBox.Value = [pscustomobject]@{ OwnerUid = 1000; CurrentUid = 1000; Mode = 0x192 }
            $rWritableMode = InModuleScope -ModuleName BridgeWatcher -Parameters @{ P = $probeFile } -ScriptBlock {
                Test-BridgeOwnedPrivatePath -Path $P
            }
            $metaBox.Value = [pscustomobject]@{ OwnerUid = 1000; CurrentUid = 1000; Mode = 0x180 }
            $rSafe = InModuleScope -ModuleName BridgeWatcher -Parameters @{ P = $probeFile } -ScriptBlock {
                Test-BridgeOwnedPrivatePath -Path $P
            }

            $rNullMeta | Should -BeTrue
            $rWrongOwner | Should -BeFalse
            $rWritableMode | Should -BeFalse
            $rSafe | Should -BeTrue
        }

        It -Name 'Exercises all 4 MC/DC rows of Resolve-BridgePendingObservationReset predicate (L746)' -Test {
            $res = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Cfg = $script:Config } -ScriptBlock {
                $openStatus = $Cfg.Statuses.Open
                $schedStatus = $Cfg.Statuses.ClosedWithSchedule
                $maintStatus = $Cfg.Statuses.ClosedForMaintenance
                $obs = [pscustomobject]@{ Status = $openStatus; ConsecutiveOpenCount = 1 }

                $rNoPrevObs = Resolve-BridgePendingObservationReset `
                    -PreviousRecord ([pscustomobject]@{ GefyraName = 'P'; GefyraStatus = $schedStatus }) `
                    -CurrentRecord ([pscustomobject]@{ GefyraName = 'P'; GefyraStatus = $maintStatus })
                $rHasCurrObs = Resolve-BridgePendingObservationReset `
                    -PreviousRecord ([pscustomobject]@{ GefyraName = 'P'; GefyraStatus = $schedStatus; Observation = $obs }) `
                    -CurrentRecord ([pscustomobject]@{ GefyraName = 'P'; GefyraStatus = $maintStatus; Observation = $obs })
                $rSameObsStatus = Resolve-BridgePendingObservationReset `
                    -PreviousRecord ([pscustomobject]@{ GefyraName = 'P'; GefyraStatus = $schedStatus; Observation = $obs }) `
                    -CurrentRecord ([pscustomobject]@{ GefyraName = 'P'; GefyraStatus = $openStatus })
                $rStripsObs = Resolve-BridgePendingObservationReset `
                    -PreviousRecord ([pscustomobject]@{ GefyraName = 'P'; GefyraStatus = $schedStatus; Observation = $obs }) `
                    -CurrentRecord ([pscustomobject]@{ GefyraName = 'P'; GefyraStatus = $maintStatus })

                return [pscustomobject]@{
                    NoPrevObsHasObs     = ($null -ne $rNoPrevObs.PSObject.Properties['Observation'])
                    HasCurrObsHasObs    = ($null -ne $rHasCurrObs.PSObject.Properties['Observation'])
                    SameObsStatusHasObs = ($null -ne $rSameObsStatus.PSObject.Properties['Observation'])
                    StripsObsHasObs     = ($null -ne $rStripsObs.PSObject.Properties['Observation'])
                }
            }
            $res.NoPrevObsHasObs | Should -BeFalse
            $res.HasCurrObsHasObs | Should -BeTrue
            $res.SameObsStatusHasObs | Should -BeTrue
            $res.StripsObsHasObs | Should -BeFalse
        }
    }

    Context -Name 'Invoke-BridgeStatusComparison.ps1 compound predicates' -Fixture {
        It -Name 'Exercises all 5 MC/DC rows of Test-BridgeCleanOpenPage predicate (L423)' -Test {
            $res = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                $schedUrl = 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-posidonia.php?1'
                $openUrl = 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php?2'
                $otherUrl = 'https://www.topvision.gr/dioriga/image-bridge-close-for-maintenance.php?1'

                return [pscustomobject]@{
                    NoPrevPath   = Test-BridgeCleanOpenPage -PreviousBridge ([pscustomobject]@{ ImageUrl = '' }) -CurrentBridge ([pscustomobject]@{ ImageUrl = $openUrl; HasScheduleImage = $false })
                    SamePath     = Test-BridgeCleanOpenPage -PreviousBridge ([pscustomobject]@{ ImageUrl = $openUrl }) -CurrentBridge ([pscustomobject]@{ ImageUrl = $openUrl; HasScheduleImage = $false })
                    NotCleanUrl  = Test-BridgeCleanOpenPage -PreviousBridge ([pscustomobject]@{ ImageUrl = $schedUrl }) -CurrentBridge ([pscustomobject]@{ ImageUrl = $otherUrl; HasScheduleImage = $false })
                    HasSchedImg  = Test-BridgeCleanOpenPage -PreviousBridge ([pscustomobject]@{ ImageUrl = $schedUrl }) -CurrentBridge ([pscustomobject]@{ ImageUrl = $openUrl; HasScheduleImage = $true })
                    AllFourTrue  = Test-BridgeCleanOpenPage -PreviousBridge ([pscustomobject]@{ ImageUrl = $schedUrl }) -CurrentBridge ([pscustomobject]@{ ImageUrl = $openUrl; HasScheduleImage = $false })
                }
            }
            $res.NoPrevPath | Should -BeFalse
            $res.SamePath | Should -BeFalse
            $res.NotCleanUrl | Should -BeFalse
            $res.HasSchedImg | Should -BeFalse
            $res.AllFourTrue | Should -BeTrue
        }

        It -Name 'Exercises all 4 MC/DC rows of deferred opening gate in Invoke-BridgeStatusComparison (L749)' -Test {
            $cfg = New-BridgeConfiguration
            $cfg.Defaults.TimezoneIds = @('Europe/Athens')
            $beforeBoundUtc = [datetime]::new(2030, 1, 15, 9, 0, 0, [DateTimeKind]::Utc)
            $afterBoundUtc = [datetime]::new(2030, 1, 15, 11, 0, 0, [DateTimeKind]::Utc)
            $clockBox = @{ Now = $beforeBoundUtc }
            Mock -ModuleName BridgeWatcher -CommandName Get-Date -MockWith {
                if ($Format) { $clockBox.Now.ToString($Format) } else { $clockBox.Now }
            }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }

            $openBridge = [pscustomobject]@{
                GefyraName   = $cfg.BridgeNames.poseidonia
                GefyraStatus = $cfg.Statuses.Open
                ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php?2'
            }

            $diffNoSaved = @(Invoke-BridgeStatusComparison -PreviousState @() -CurrentState @($openBridge) -Configuration $cfg)
            $diffNoSaved.Count | Should -Be -ExpectedValue 1
            $diffNoSaved[0].Type | Should -Be -ExpectedValue 'Opened'

            $prevMaint = [pscustomobject]@{
                GefyraName   = $cfg.BridgeNames.poseidonia
                GefyraStatus = $cfg.Statuses.ClosedForMaintenance
                ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-close-for-maintenance.php?1'
            }
            $diffFromMaint = @(Invoke-BridgeStatusComparison -PreviousState @($prevMaint) -CurrentState @($openBridge) -Configuration $cfg)
            $diffFromMaint.Count | Should -Be -ExpectedValue 1
            $diffFromMaint[0].Type | Should -Be -ExpectedValue 'Opened'

            $prevSchedUnconfirmed = [pscustomobject]@{
                GefyraName   = $cfg.BridgeNames.poseidonia
                GefyraStatus = $cfg.Statuses.ClosedWithSchedule
                ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-posidonia.php?1'
                ImageHash    = 'H1'
                To           = '15/01/2030 12:00'
            }
            $deferredMap = @{}
            $diffDeferred = @(Invoke-BridgeStatusComparison -PreviousState @($prevSchedUnconfirmed) -CurrentState @($openBridge) -Configuration $cfg -DeferredOpenings $deferredMap)
            $diffDeferred.Count | Should -Be -ExpectedValue 0
            $deferredMap.ContainsKey($cfg.BridgeNames.poseidonia) | Should -BeTrue

            $clockBox.Now = $afterBoundUtc
            $prevSchedConfirmed = [pscustomobject]@{
                GefyraName   = $cfg.BridgeNames.poseidonia
                GefyraStatus = $cfg.Statuses.ClosedWithSchedule
                ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-posidonia.php?1'
                ImageHash    = 'H1'
                To           = '15/01/2030 12:00'
                Observation  = [pscustomobject]@{ Status = $cfg.Statuses.Open; ConsecutiveOpenCount = 1 }
            }
            $diffConfirmed = @(Invoke-BridgeStatusComparison -PreviousState @($prevSchedConfirmed) -CurrentState @($openBridge) -Configuration $cfg)
            $diffConfirmed.Count | Should -Be -ExpectedValue 1
            $diffConfirmed[0].Type | Should -Be -ExpectedValue 'Opened'
        }
    }

    Context -Name 'Write-BridgeLog.ps1 drive-root path predicate' -Fixture {
        It -Name 'Exercises all 5 MC/DC rows of Resolve-BridgeLogDirectory Windows drive-root guard (L416)' -Test {
            $res = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                $createdDriveC = $false
                if ($null -eq (Get-PSDrive -Name 'C' -ErrorAction SilentlyContinue)) {
                    $null = New-PSDrive -Name 'C' -PSProvider FileSystem -Root ([System.IO.Path]::GetTempPath())
                    $createdDriveC = $true
                }
                try {
                    return [pscustomobject]@{
                        ShortRelative = Resolve-BridgeLogDirectory -RawLogDirectory 'ab'
                        NonDrive      = Resolve-BridgeLogDirectory -RawLogDirectory 'abc'
                        DriveRelative = Resolve-BridgeLogDirectory -RawLogDirectory 'C:logs'
                        DriveBack     = Resolve-BridgeLogDirectory -RawLogDirectory 'C:\bw-mcdc-logs'
                        DriveForward  = Resolve-BridgeLogDirectory -RawLogDirectory 'C:/bw-mcdc-logs'
                    }
                } finally {
                    if ($createdDriveC) {
                        Remove-PSDrive -Name 'C' -Force -ErrorAction SilentlyContinue
                    }
                }
            }
            $res.ShortRelative | Should -Not -BeNullOrEmpty
            $res.NonDrive | Should -Not -BeNullOrEmpty
            $res.DriveRelative | Should -Not -BeNullOrEmpty
            $res.DriveBack | Should -Match -RegularExpression 'bw-mcdc-logs$'
            $res.DriveForward | Should -Match -RegularExpression 'bw-mcdc-logs$'
        }
    }

    Context -Name 'run.ps1 missing secret 3-clause OR predicate (L62)' -Fixture {
        It -Name 'Throws when <MissingName> is missing while the other two secrets are populated' -ForEach @(
            @{ MissingName = 'API_KEY'; ApiKey = ''; PoApi = 'po-token'; PoUser = 'po-user' }
            @{ MissingName = 'POAPI_KEY'; ApiKey = 'ocr-key'; PoApi = ''; PoUser = 'po-user' }
            @{ MissingName = 'POUSER_KEY'; ApiKey = 'ocr-key'; PoApi = 'po-token'; PoUser = '' }
        ) -Test {
            $emptySecrets = Join-Path -Path $TestDrive -ChildPath "mcdc-sec-$MissingName"
            $null = New-Item -ItemType Directory -Path $emptySecrets -Force
            $origApi = $env:API_KEY
            $origPoApi = $env:POAPI_KEY
            $origPoUser = $env:POUSER_KEY
            $origDir = $env:BRIDGEWATCHER_SECRETS_DIR
            try {
                $env:API_KEY = $ApiKey
                $env:POAPI_KEY = $PoApi
                $env:POUSER_KEY = $PoUser
                $env:BRIDGEWATCHER_SECRETS_DIR = $emptySecrets
                { & $script:RunScriptPath } | Should -Throw -ExpectedMessage '*One or more secrets are missing or empty*'
            } finally {
                $env:API_KEY = $origApi
                $env:POAPI_KEY = $origPoApi
                $env:POUSER_KEY = $origPoUser
                $env:BRIDGEWATCHER_SECRETS_DIR = $origDir
            }
        }
    }
}
