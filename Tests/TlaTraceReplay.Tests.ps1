Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1') -Force
. (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelper.ps1')

Describe -Name 'TLA+ Execution-Path Trace Replay' -Fixture {
    BeforeAll -Scriptblock {
        $script:BaseImage = 'https://www.topvision.gr/dioriga'

        <#
        .SYNOPSIS
        Builds two-panel Canal HTML for TLA+ lifecycle trace replay polls.

        .DESCRIPTION
        Constructs realistic BridgeWatcher HTML panels for Poseidonia and Isthmia using the supplied image tags.

        .PARAMETER PoseidoniaImages
        One or more img tags to place inside the Poseidonia panel.

        .PARAMETER IsthmiaImages
        One or more img tags to place inside the Isthmia panel.
        #>
        function script:New-TlaReplayHtml {
            [CmdletBinding()]
            [OutputType([string])]
            param(
                [Parameter(Mandatory)][string]$PoseidoniaImages,
                [Parameter()][string]$IsthmiaImages = '<img src="image-bridge-open-no-schedule.php?1">'
            )
            return @"
<div class="panel panel-primary">
    <h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4>
    <div class="panel-body"><div class="form-group">$PoseidoniaImages</div></div>
</div>
<div class="panel panel-primary">
    <h4><b>ΙΣΘΜΊΑ</b></h4>
    <div class="panel-body"><div class="form-group">$IsthmiaImages</div></div>
</div>
"@
        }

        <#
        .SYNOPSIS
        Simulates a BridgeWatcher process restart by clearing in-memory pending checkpoint caches.

        .DESCRIPTION
        Clears the module-scoped pending checkpoint dictionary inside BridgeWatcher while preserving on-disk snapshot and pending journal files.
        #>
        function script:Reset-BridgeInMemoryPendingCache {
            [CmdletBinding()]
            param()
            InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                $script:PendingCheckpointBySnapshot.Clear()
                $script:PendingClearedByLastExport = $null
            }
        }
    }

    Context -Name 'BridgeStatusLifecycle.tla replay traces' -Fixture {
        BeforeEach -Scriptblock {
            $script:CaseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -Path $script:CaseDir -ItemType Directory -Force
            $script:Cfg = New-BridgeConfiguration -LogDirectory $script:CaseDir
            $script:Cfg.Defaults.TimezoneIds = @('Europe/Athens')
            $script:SnapPath = Join-Path -Path $script:CaseDir -ChildPath 'status.json'
            $script:UpdateParams = @{
                OutputFile    = $script:SnapPath
                ApiKey        = 'tla-ocr'
                PoUserKey     = 'tla-user'
                PoApiKey      = 'tla-token'
                Configuration = $script:Cfg
                Confirm       = $false
            }
            $script:PushLog = [System.Collections.Generic.List[hashtable]]::new()
            $script:ClockState = @{
                Now      = [datetime]::new(2030, 1, 15, 7, 30, 0, [DateTimeKind]::Utc)
                Html     = ''
                ImageMap = @{}
                OcrText  = ''
            }
            Mock -ModuleName BridgeWatcher -CommandName Get-Date -MockWith {
                if ($Format) { $script:ClockState.Now.ToString($Format) } else { $script:ClockState.Now }
            }
            Mock -ModuleName BridgeWatcher -CommandName Invoke-WebRequest -MockWith {
                if ($Uri -eq $script:Cfg.Urls.Source) {
                    return @{ Content = $script:ClockState.Html }
                }
                foreach ($key in $script:ClockState.ImageMap.Keys) {
                    if ($Uri -like "*$key*") {
                        return @{ Content = $script:ClockState.ImageMap[$key] }
                    }
                }
                throw "Unexpected HTTP URI in TLA replay: $Uri"
            }
            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOCRRequest -MockWith {
                if ([string]::IsNullOrWhiteSpace($script:ClockState.OcrText)) {
                    return [pscustomobject]@{ responses = @([pscustomobject]@{}) }
                }
                return [pscustomobject]@{
                    responses = @(
                        [pscustomobject]@{
                            textAnnotations = @(
                                [pscustomobject]@{ description = $script:ClockState.OcrText }
                            )
                        }
                    )
                }
            }
            Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith {
                param($Body)
                $script:PushLog.Add(@{
                    Title   = [string]$Body.title
                    Message = [string]$Body.message
                })
                return [pscustomobject]@{ status = 1; request = 'tla-ok' }
            }
            Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }
        }

        It -Name 'Replays Lifecycle_Schedule1_DeferBeforeBound_StrayImage_ConfirmOpen (s0->s2->s5->s8->s10->s11->s0)' -Test {
            $script:ClockState.ImageMap = @{
                'posidonia.php?1' = [byte[]]@(11, 22, 33, 44)
            }
            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-no-schedule.php?0">'
            $null = Update-BridgeStatus @script:UpdateParams
            $null = Invoke-BridgeRuntimeInvariantCheck -SnapshotPath $script:SnapPath -Configuration $script:Cfg

            $script:PushLog.Clear()
            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-with-schedule-posidonia.php?1">'
            $script:ClockState.OcrText = '15/01/2030 10:00 15/01/2030 12:00'
            $prev0 = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            $null = Update-BridgeStatus @script:UpdateParams
            $snap1 = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            $null = Invoke-BridgeRuntimeInvariantCheck -PreviousState $prev0 -PersistedState $snap1 -SnapshotPath $script:SnapPath -Configuration $script:Cfg
            $p1 = $snap1 | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia
            $p1.GefyraStatus | Should -Be -ExpectedValue $script:Cfg.Statuses.ClosedWithSchedule
            $p1.To | Should -Be -ExpectedValue '15/01/2030 12:00'
            $script:PushLog.Count | Should -Be -ExpectedValue 1

            $script:ClockState.Now = [datetime]::new(2030, 1, 15, 9, 55, 0, [DateTimeKind]::Utc)
            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-no-schedule.php?2">'
            $null = Update-BridgeStatus @script:UpdateParams
            $snap2 = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            $null = Invoke-BridgeRuntimeInvariantCheck -PreviousState $snap1 -PersistedState $snap2 -SnapshotPath $script:SnapPath -Configuration $script:Cfg
            ($snap2 | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia).GefyraStatus | Should -Be -ExpectedValue $script:Cfg.Statuses.ClosedWithSchedule
            $script:PushLog.Count | Should -Be -ExpectedValue 1

            $script:ClockState.Now = [datetime]::new(2030, 1, 15, 10, 5, 0, [DateTimeKind]::Utc)
            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-no-schedule.php?3"><img src="image-bridge-open-with-schedule-posidonia.php?1">'
            $null = Update-BridgeStatus @script:UpdateParams
            $snap3 = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            $null = Invoke-BridgeRuntimeInvariantCheck -PreviousState $snap2 -PersistedState $snap3 -SnapshotPath $script:SnapPath -Configuration $script:Cfg
            ($snap3 | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia).GefyraStatus | Should -Be -ExpectedValue $script:Cfg.Statuses.ClosedWithSchedule
            $script:PushLog.Count | Should -Be -ExpectedValue 1

            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-no-schedule.php?4">'
            $null = Update-BridgeStatus @script:UpdateParams
            $snap4 = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            $p4 = $snap4 | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia
            $p4.GefyraStatus | Should -Be -ExpectedValue $script:Cfg.Statuses.ClosedWithSchedule
            $p4.Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 1
            $script:PushLog.Count | Should -Be -ExpectedValue 1

            $null = Update-BridgeStatus @script:UpdateParams
            $snap5 = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            $null = Invoke-BridgeRuntimeInvariantCheck -PreviousState $snap4 -PersistedState $snap5 -SnapshotPath $script:SnapPath -Configuration $script:Cfg
            $p5 = $snap5 | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia
            $p5.GefyraStatus | Should -Be -ExpectedValue $script:Cfg.Statuses.Open
            $script:PushLog.Count | Should -Be -ExpectedValue 2
        }

        It -Name 'Replays Lifecycle_Schedule1_UpdatedToSchedule2_OcrFails_MinimumToPreserved (s0->s2->s5->s9->s12->s8->s10->s11->s0)' -Test {
            $script:ClockState.ImageMap = @{
                'posidonia.php?1' = [byte[]]@(1, 2, 3, 4)
                'posidonia.php?2' = [byte[]]@(5, 6, 7, 8)
            }
            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-no-schedule.php?0">'
            $null = Update-BridgeStatus @script:UpdateParams
            $script:PushLog.Clear()

            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-with-schedule-posidonia.php?1">'
            $script:ClockState.OcrText = '15/01/2030 10:00 15/01/2030 12:00'
            $null = Update-BridgeStatus @script:UpdateParams
            $snapH1 = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            $script:PushLog.Count | Should -Be -ExpectedValue 1

            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-with-schedule-posidonia.php?2">'
            $script:ClockState.OcrText = ''
            $null = Update-BridgeStatus @script:UpdateParams
            $snapH2 = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            $null = Invoke-BridgeRuntimeInvariantCheck -PreviousState $snapH1 -PersistedState $snapH2 -SnapshotPath $script:SnapPath -Configuration $script:Cfg
            $pH2 = $snapH2 | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia
            $pH2.GefyraStatus | Should -Be -ExpectedValue $script:Cfg.Statuses.ClosedWithSchedule
            $pH2.MinimumTo | Should -Be -ExpectedValue '15/01/2030 12:00'
            $pH2.To | Should -BeNullOrEmpty
            $pH2.FallbackNotifiedImageHash | Should -Not -BeNullOrEmpty
            $script:PushLog.Count | Should -Be -ExpectedValue 2

            $null = Update-BridgeStatus @script:UpdateParams
            $script:PushLog.Count | Should -Be -ExpectedValue 2

            $script:ClockState.Now = [datetime]::new(2030, 1, 15, 9, 50, 0, [DateTimeKind]::Utc)
            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-no-schedule.php?3">'
            $null = Update-BridgeStatus @script:UpdateParams
            $snapEarly = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            $null = Invoke-BridgeRuntimeInvariantCheck -PreviousState $snapH2 -PersistedState $snapEarly -SnapshotPath $script:SnapPath -Configuration $script:Cfg
            ($snapEarly | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia).GefyraStatus | Should -Be -ExpectedValue $script:Cfg.Statuses.ClosedWithSchedule
            $script:PushLog.Count | Should -Be -ExpectedValue 2

            $script:ClockState.Now = [datetime]::new(2030, 1, 15, 10, 5, 0, [DateTimeKind]::Utc)
            $null = Update-BridgeStatus @script:UpdateParams
            $snapPoll1 = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            ($snapPoll1 | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia).Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 1
            $script:PushLog.Count | Should -Be -ExpectedValue 2

            $null = Update-BridgeStatus @script:UpdateParams
            $snapPoll2 = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            ($snapPoll2 | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia).Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 2
            $script:PushLog.Count | Should -Be -ExpectedValue 2

            $null = Update-BridgeStatus @script:UpdateParams
            $snapPoll3 = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            $null = Invoke-BridgeRuntimeInvariantCheck -PreviousState $snapPoll2 -PersistedState $snapPoll3 -SnapshotPath $script:SnapPath -Configuration $script:Cfg
            ($snapPoll3 | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia).GefyraStatus | Should -Be -ExpectedValue $script:Cfg.Statuses.Open
            $script:PushLog.Count | Should -Be -ExpectedValue 3
        }

        It -Name 'Replays Lifecycle_Maintenance_Close_And_Clean_Reopen (s0->s1->s3->s8->s0)' -Test {
            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-no-schedule.php?0">'
            $null = Update-BridgeStatus @script:UpdateParams
            $script:PushLog.Clear()

            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-close-for-maintenance.php?1">'
            $null = Update-BridgeStatus @script:UpdateParams
            $snapMaint = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            ($snapMaint | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia).GefyraStatus | Should -Be -ExpectedValue $script:Cfg.Statuses.ClosedForMaintenance
            $script:PushLog.Count | Should -Be -ExpectedValue 1

            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-no-schedule.php?1">'
            $null = Update-BridgeStatus @script:UpdateParams
            $snapOpen = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            $null = Invoke-BridgeRuntimeInvariantCheck -PreviousState $snapMaint -PersistedState $snapOpen -SnapshotPath $script:SnapPath -Configuration $script:Cfg
            ($snapOpen | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia).GefyraStatus | Should -Be -ExpectedValue $script:Cfg.Statuses.Open
            $script:PushLog.Count | Should -Be -ExpectedValue 2
        }

        It -Name 'Replays Lifecycle_Schedule1_UpdatedToSchedule2_OcrSucceeds (s0->s2->s5->s9->s5)' -Test {
            $script:ClockState.ImageMap = @{
                'posidonia.php?1' = [byte[]]@(10, 20, 30, 40)
                'posidonia.php?2' = [byte[]]@(50, 60, 70, 80)
            }
            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-no-schedule.php?0">'
            $null = Update-BridgeStatus @script:UpdateParams
            $script:PushLog.Clear()

            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-with-schedule-posidonia.php?1">'
            $script:ClockState.OcrText = '15/01/2030 10:00 15/01/2030 12:00'
            $null = Update-BridgeStatus @script:UpdateParams
            $snap1 = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)

            $script:ClockState.Html = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-open-with-schedule-posidonia.php?2">'
            $script:ClockState.OcrText = '15/01/2030 10:00 15/01/2030 13:00'
            $null = Update-BridgeStatus @script:UpdateParams
            $snap2 = @(Get-BridgePreviousStatus -InputFile $script:SnapPath -Configuration $script:Cfg)
            $null = Invoke-BridgeRuntimeInvariantCheck -PreviousState $snap1 -PersistedState $snap2 -SnapshotPath $script:SnapPath -Configuration $script:Cfg
            $p2 = $snap2 | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia
            $p2.To | Should -Be -ExpectedValue '15/01/2030 13:00'
            $p2.MinimumTo | Should -BeNullOrEmpty
            $script:PushLog.Count | Should -Be -ExpectedValue 2
        }
    }

    Context -Name 'TwoBridgeCheckpoint.tla replay traces' -Fixture {
        BeforeEach -Scriptblock {
            $script:TbDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -Path $script:TbDir -ItemType Directory -Force
            $script:TbCfg = New-BridgeConfiguration -LogDirectory $script:TbDir
            $script:TbSnap = Join-Path -Path $script:TbDir -ChildPath 'status.json'
            $script:TbUpdate = @{
                OutputFile    = $script:TbSnap
                ApiKey        = 'tla-ocr'
                PoUserKey     = 'tla-user'
                PoApiKey      = 'tla-token'
                Configuration = $script:TbCfg
                Confirm       = $false
            }
            Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }
            Reset-BridgeInMemoryPendingCache
        }

        It -Name 'Replays TwoBridge_PartialDelivery_FirstFails_SecondCheckpoints_RetrySettles' -Test {
            $prev = @(
                [pscustomobject]@{ GefyraName = $script:TbCfg.BridgeNames.poseidonia; GefyraStatus = $script:TbCfg.Statuses.ClosedForMaintenance; ImageUrl = "$script:BaseImage/p.jpg" }
                [pscustomobject]@{ GefyraName = $script:TbCfg.BridgeNames.isthmia; GefyraStatus = $script:TbCfg.Statuses.ClosedForMaintenance; ImageUrl = "$script:BaseImage/i.jpg" }
            )
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Prev = $prev; Out = $script:TbSnap; Cfg = $script:TbCfg } -ScriptBlock {
                $null = Export-BridgeStatusJson -Data $Prev -Path $Out -Configuration $Cfg -Confirm:$false
            }
            $curr = @(
                [pscustomobject]@{ GefyraName = $script:TbCfg.BridgeNames.poseidonia; GefyraStatus = $script:TbCfg.Statuses.Open; ImageUrl = "$script:BaseImage/image-bridge-open-no-schedule.php" }
                [pscustomobject]@{ GefyraName = $script:TbCfg.BridgeNames.isthmia; GefyraStatus = $script:TbCfg.Statuses.Open; ImageUrl = "$script:BaseImage/image-bridge-open-no-schedule.php" }
            )
            $script:FailPoseidoniaOnce = $true
            $script:DeliveredNames = [System.Collections.Generic.List[string]]::new()
            Mock -ModuleName BridgeWatcher -CommandName Get-BridgeStatus -MockWith { return $curr }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {
                param($CurrentState)
                $name = $CurrentState[0].GefyraName
                if ($name -eq $script:TbCfg.BridgeNames.poseidonia -and $script:FailPoseidoniaOnce) {
                    $script:FailPoseidoniaOnce = $false
                    throw 'Synthetic Poseidonia Pushover outage'
                }
                $script:DeliveredNames.Add($name)
            }

            { Update-BridgeStatus @script:TbUpdate } | Should -Throw -ExpectedMessage '*Poseidonia Pushover outage*'
            $script:DeliveredNames | Should -Be -ExpectedValue @($script:TbCfg.BridgeNames.isthmia)

            $null = Update-BridgeStatus @script:TbUpdate
            $null = Invoke-BridgeRuntimeInvariantCheck -SnapshotPath $script:TbSnap -Configuration $script:TbCfg
            $script:DeliveredNames | Should -Be -ExpectedValue @($script:TbCfg.BridgeNames.isthmia, $script:TbCfg.BridgeNames.poseidonia)
        }

        It -Name 'Replays TwoBridge_CheckpointDiskFails_ProcessRestart_JournalRecovers' -Test {
            $prev = @(
                [pscustomobject]@{ GefyraName = $script:TbCfg.BridgeNames.poseidonia; GefyraStatus = $script:TbCfg.Statuses.ClosedForMaintenance; ImageUrl = "$script:BaseImage/p.jpg" }
                [pscustomobject]@{ GefyraName = $script:TbCfg.BridgeNames.isthmia; GefyraStatus = $script:TbCfg.Statuses.ClosedForMaintenance; ImageUrl = "$script:BaseImage/i.jpg" }
            )
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Prev = $prev; Out = $script:TbSnap; Cfg = $script:TbCfg } -ScriptBlock {
                $null = Export-BridgeStatusJson -Data $Prev -Path $Out -Configuration $Cfg -Confirm:$false
            }
            $curr = @(
                [pscustomobject]@{ GefyraName = $script:TbCfg.BridgeNames.poseidonia; GefyraStatus = $script:TbCfg.Statuses.Open; ImageUrl = "$script:BaseImage/image-bridge-open-no-schedule.php" }
                [pscustomobject]@{ GefyraName = $script:TbCfg.BridgeNames.isthmia; GefyraStatus = $script:TbCfg.Statuses.Open; ImageUrl = "$script:BaseImage/image-bridge-open-no-schedule.php" }
            )
            $script:ArmedReplaceFault = $true
            $script:DeliveredAfterRestart = [System.Collections.Generic.List[string]]::new()
            Mock -ModuleName BridgeWatcher -CommandName Get-BridgeStatus -MockWith { return $curr }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {
                param($CurrentState)
                $script:DeliveredAfterRestart.Add($CurrentState[0].GefyraName)
            }
            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeFileReplace -MockWith {
                if ($script:ArmedReplaceFault) {
                    $script:ArmedReplaceFault = $false
                    throw [System.IO.IOException]::new('Simulated primary snapshot replace fault')
                }
                [System.IO.File]::Replace($SourcePath, $DestinationPath, $BackupPath)
            }

            { Update-BridgeStatus @script:TbUpdate } | Should -Throw -ExpectedMessage '*Simulated primary snapshot replace fault*'
            $script:DeliveredAfterRestart | Should -Be -ExpectedValue @($script:TbCfg.BridgeNames.poseidonia)

            Reset-BridgeInMemoryPendingCache
            $null = Update-BridgeStatus @script:TbUpdate
            $null = Invoke-BridgeRuntimeInvariantCheck -SnapshotPath $script:TbSnap -Configuration $script:TbCfg
            $script:DeliveredAfterRestart | Should -Be -ExpectedValue @($script:TbCfg.BridgeNames.poseidonia, $script:TbCfg.BridgeNames.isthmia)
        }

        It -Name 'Replays TwoBridge_PoseidoniaDeferred_IsthmiaOpens_DeferredProtected' -Test {
            $script:TbCfg.Defaults.TimezoneIds = @('Europe/Athens')
            $nowUtc = [datetime]::new(2030, 1, 15, 9, 0, 0, [DateTimeKind]::Utc)
            Mock -ModuleName BridgeWatcher -CommandName Get-Date -MockWith {
                if ($Format) { $nowUtc.ToString($Format) } else { $nowUtc }
            }.GetNewClosure()

            $prev = @(
                [pscustomobject]@{
                    GefyraName   = $script:TbCfg.BridgeNames.poseidonia
                    GefyraStatus = $script:TbCfg.Statuses.ClosedWithSchedule
                    ImageUrl     = "$script:BaseImage/image-bridge-open-with-schedule-posidonia.php?1"
                    ImageHash    = 'HASH-P1'
                    From         = '15/01/2030 10:00'
                    To           = '15/01/2030 12:00'
                }
                [pscustomobject]@{
                    GefyraName   = $script:TbCfg.BridgeNames.isthmia
                    GefyraStatus = $script:TbCfg.Statuses.ClosedForMaintenance
                    ImageUrl     = "$script:BaseImage/i.jpg"
                }
            )
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Prev = $prev; Out = $script:TbSnap; Cfg = $script:TbCfg } -ScriptBlock {
                $null = Export-BridgeStatusJson -Data $Prev -Path $Out -Configuration $Cfg -Confirm:$false
            }
            $curr = @(
                [pscustomobject]@{ GefyraName = $script:TbCfg.BridgeNames.poseidonia; GefyraStatus = $script:TbCfg.Statuses.Open; ImageUrl = "$script:BaseImage/image-bridge-open-no-schedule.php" }
                [pscustomobject]@{ GefyraName = $script:TbCfg.BridgeNames.isthmia; GefyraStatus = $script:TbCfg.Statuses.Open; ImageUrl = "$script:BaseImage/image-bridge-open-no-schedule.php" }
            )
            $script:SentProt = [System.Collections.Generic.List[string]]::new()
            Mock -ModuleName BridgeWatcher -CommandName Get-BridgeStatus -MockWith { return $curr }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {
                param($CurrentState)
                $script:SentProt.Add($CurrentState[0].GefyraName)
            }

            $null = Update-BridgeStatus @script:TbUpdate
            $persisted = @(Get-BridgePreviousStatus -InputFile $script:TbSnap -Configuration $script:TbCfg)
            $null = Invoke-BridgeRuntimeInvariantCheck -PreviousState $prev -CurrentState $curr -PersistedState $persisted -DiffResult @([pscustomobject]@{ BridgeName = $script:TbCfg.BridgeNames.isthmia; Type = 'Opened' }) -SnapshotPath $script:TbSnap -Configuration $script:TbCfg
            $script:SentProt | Should -Be -ExpectedValue @($script:TbCfg.BridgeNames.isthmia)
            ($persisted | Where-Object -Property GefyraName -EQ -Value $script:TbCfg.BridgeNames.poseidonia).GefyraStatus | Should -Be -ExpectedValue $script:TbCfg.Statuses.ClosedWithSchedule
            ($persisted | Where-Object -Property GefyraName -EQ -Value $script:TbCfg.BridgeNames.isthmia).GefyraStatus | Should -Be -ExpectedValue $script:TbCfg.Statuses.Open
        }
    }

    Context -Name 'TwoBridgeObservationJournal.tla replay traces' -Fixture {
        BeforeEach -Scriptblock {
            $script:OjDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -Path $script:OjDir -ItemType Directory -Force
            $script:OjCfg = New-BridgeConfiguration -LogDirectory $script:OjDir
            $script:OjCfg.Defaults.TimezoneIds = @('Europe/Athens')
            $script:OjSnap = Join-Path -Path $script:OjDir -ChildPath 'status.json'
            $script:OjUpdate = @{
                OutputFile    = $script:OjSnap
                ApiKey        = 'tla-ocr'
                PoUserKey     = 'tla-user'
                PoApiKey      = 'tla-token'
                Configuration = $script:OjCfg
                Confirm       = $false
            }
            Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }
            Reset-BridgeInMemoryPendingCache
        }

        It -Name 'Replays ObsJournal_RevertOnSiblingFail_ResetsStreak and prevents phantom open alert' -Test {
            $pastUtc = [datetime]::new(2030, 1, 15, 11, 0, 0, [DateTimeKind]::Utc)
            Mock -ModuleName BridgeWatcher -CommandName Get-Date -MockWith {
                if ($Format) { $pastUtc.ToString($Format) } else { $pastUtc }
            }.GetNewClosure()

            $seed = @(
                [pscustomobject]@{
                    GefyraName   = $script:OjCfg.BridgeNames.poseidonia
                    GefyraStatus = $script:OjCfg.Statuses.ClosedWithSchedule
                    ImageUrl     = "$script:BaseImage/image-bridge-open-with-schedule-posidonia.php?1"
                    ImageHash    = 'HASH-P1'
                    From         = '15/01/2030 10:00'
                    To           = '15/01/2030 12:00'
                    Observation  = [pscustomobject]@{ ConsecutiveOpenCount = 1 }
                }
                [pscustomobject]@{
                    GefyraName   = $script:OjCfg.BridgeNames.isthmia
                    GefyraStatus = $script:OjCfg.Statuses.ClosedForMaintenance
                    ImageUrl     = "$script:BaseImage/i.jpg"
                }
            )
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Prev = $seed; Out = $script:OjSnap; Cfg = $script:OjCfg } -ScriptBlock {
                $null = Export-BridgeStatusJson -Data $Prev -Path $Out -Configuration $Cfg -Confirm:$false
            }

            $poll1Curr = @(
                [pscustomobject]@{
                    GefyraName   = $script:OjCfg.BridgeNames.poseidonia
                    GefyraStatus = $script:OjCfg.Statuses.ClosedWithSchedule
                    ImageUrl     = "$script:BaseImage/image-bridge-open-with-schedule-posidonia.php?1"
                    ImageHash    = 'HASH-P1'
                }
                [pscustomobject]@{
                    GefyraName   = $script:OjCfg.BridgeNames.isthmia
                    GefyraStatus = $script:OjCfg.Statuses.Open
                    ImageUrl     = "$script:BaseImage/image-bridge-open-no-schedule.php"
                }
            )
            $poll2Curr = @(
                [pscustomobject]@{
                    GefyraName   = $script:OjCfg.BridgeNames.poseidonia
                    GefyraStatus = $script:OjCfg.Statuses.Open
                    ImageUrl     = "$script:BaseImage/image-bridge-open-no-schedule.php"
                }
                [pscustomobject]@{
                    GefyraName   = $script:OjCfg.BridgeNames.isthmia
                    GefyraStatus = $script:OjCfg.Statuses.ClosedForMaintenance
                    ImageUrl     = "$script:BaseImage/i.jpg"
                }
            )
            $ojState = @{ Poll = 1 }
            $istName = $script:OjCfg.BridgeNames.isthmia
            Mock -ModuleName BridgeWatcher -CommandName Get-BridgeStatus -MockWith {
                if ($ojState.Poll -eq 1) { return $poll1Curr }
                return $poll2Curr
            }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {
                param($CurrentState)
                if ($CurrentState[0].GefyraName -eq $istName) {
                    throw 'Sibling Isthmia Pushover failure'
                }
                throw 'Phantom Poseidonia Open alert fired'
            }.GetNewClosure()

            { Update-BridgeStatus @script:OjUpdate } | Should -Throw -ExpectedMessage '*Sibling Isthmia Pushover failure*'

            $ojState.Poll = 2
            $null = Update-BridgeStatus @script:OjUpdate
            $afterPoll2 = @(Get-BridgePreviousStatus -InputFile $script:OjSnap -Configuration $script:OjCfg)
            $null = Invoke-BridgeRuntimeInvariantCheck -SnapshotPath $script:OjSnap -Configuration $script:OjCfg
            $pFinal = $afterPoll2 | Where-Object -Property GefyraName -EQ -Value $script:OjCfg.BridgeNames.poseidonia
            $pFinal.GefyraStatus | Should -Be -ExpectedValue $script:OjCfg.Statuses.ClosedWithSchedule
            $pFinal.Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 1
        }

        It -Name 'Replays ObsJournal_RevertExportFails_RestartRecoversReset across process restart' -Test {
            $pastUtc = [datetime]::new(2030, 1, 15, 11, 0, 0, [DateTimeKind]::Utc)
            Mock -ModuleName BridgeWatcher -CommandName Get-Date -MockWith {
                if ($Format) { $pastUtc.ToString($Format) } else { $pastUtc }
            }.GetNewClosure()

            $seed = @(
                [pscustomobject]@{
                    GefyraName   = $script:OjCfg.BridgeNames.poseidonia
                    GefyraStatus = $script:OjCfg.Statuses.ClosedWithSchedule
                    ImageUrl     = "$script:BaseImage/image-bridge-open-with-schedule-posidonia.php?1"
                    ImageHash    = 'HASH-P1'
                    From         = '15/01/2030 10:00'
                    To           = '15/01/2030 12:00'
                    Observation  = [pscustomobject]@{ ConsecutiveOpenCount = 1 }
                }
                [pscustomobject]@{
                    GefyraName   = $script:OjCfg.BridgeNames.isthmia
                    GefyraStatus = $script:OjCfg.Statuses.Open
                    ImageUrl     = "$script:BaseImage/image-bridge-open-no-schedule.php"
                }
            )
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Prev = $seed; Out = $script:OjSnap; Cfg = $script:OjCfg } -ScriptBlock {
                $null = Export-BridgeStatusJson -Data $Prev -Path $Out -Configuration $Cfg -Confirm:$false
            }

            $poll1Curr = @(
                [pscustomobject]@{
                    GefyraName   = $script:OjCfg.BridgeNames.poseidonia
                    GefyraStatus = $script:OjCfg.Statuses.ClosedForMaintenance
                    ImageUrl     = "$script:BaseImage/bridge-closed-maintance.jpg"
                }
                [pscustomobject]@{
                    GefyraName   = $script:OjCfg.BridgeNames.isthmia
                    GefyraStatus = $script:OjCfg.Statuses.Open
                    ImageUrl     = "$script:BaseImage/image-bridge-open-no-schedule.php"
                }
            )
            $poll2Curr = @(
                [pscustomobject]@{
                    GefyraName   = $script:OjCfg.BridgeNames.poseidonia
                    GefyraStatus = $script:OjCfg.Statuses.Open
                    ImageUrl     = "$script:BaseImage/image-bridge-open-no-schedule.php"
                }
                [pscustomobject]@{
                    GefyraName   = $script:OjCfg.BridgeNames.isthmia
                    GefyraStatus = $script:OjCfg.Statuses.Open
                    ImageUrl     = "$script:BaseImage/image-bridge-open-no-schedule.php"
                }
            )
            $ojState2 = @{ Poll = 1; DiskFaultArmed = $true }
            Mock -ModuleName BridgeWatcher -CommandName Get-BridgeStatus -MockWith {
                if ($ojState2.Poll -eq 1) { return $poll1Curr }
                return $poll2Curr
            }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeClosedNotification -MockWith {
                throw 'Own Poseidonia diff Pushover failure'
            }
            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {
                throw 'Phantom Poseidonia Open alert fired after restart'
            }
            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeFileReplace -MockWith {
                param($SourcePath, $DestinationPath, $BackupPath)
                if ($ojState2.DiskFaultArmed) {
                    $ojState2.DiskFaultArmed = $false
                    throw [System.IO.IOException]::new('Simulated reset export failure')
                }
                [System.IO.File]::Replace($SourcePath, $DestinationPath, $BackupPath)
            }.GetNewClosure()

            { Update-BridgeStatus @script:OjUpdate } | Should -Throw -ExpectedMessage '*Own Poseidonia diff Pushover failure*'

            Reset-BridgeInMemoryPendingCache
            $ojState2.Poll = 2
            $null = Update-BridgeStatus @script:OjUpdate
            $afterRestart = @(Get-BridgePreviousStatus -InputFile $script:OjSnap -Configuration $script:OjCfg)
            $pRestart = $afterRestart | Where-Object -Property GefyraName -EQ -Value $script:OjCfg.BridgeNames.poseidonia
            $pRestart.GefyraStatus | Should -Be -ExpectedValue $script:OjCfg.Statuses.ClosedWithSchedule
            $pRestart.Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 1
        }

        It -Name 'Replays ObsJournal_CrossWorkerFresherJournal_And_PrimaryBumpEviction' -Test {
            $seedV1 = @(
                [pscustomobject]@{ GefyraName = $script:OjCfg.BridgeNames.poseidonia; GefyraStatus = $script:OjCfg.Statuses.ClosedWithSchedule; To = '15/01/2030 12:00'; ImageHash = 'H1' }
                [pscustomobject]@{ GefyraName = $script:OjCfg.BridgeNames.isthmia; GefyraStatus = $script:OjCfg.Statuses.ClosedForMaintenance }
            )
            $worker2JournalData = @(
                [pscustomobject]@{ GefyraName = $script:OjCfg.BridgeNames.poseidonia; GefyraStatus = $script:OjCfg.Statuses.ClosedWithSchedule; To = '15/01/2030 12:00'; ImageHash = 'H1' }
                [pscustomobject]@{ GefyraName = $script:OjCfg.BridgeNames.isthmia; GefyraStatus = $script:OjCfg.Statuses.Open }
            )
            $seedV2 = @(
                [pscustomobject]@{ GefyraName = $script:OjCfg.BridgeNames.poseidonia; GefyraStatus = $script:OjCfg.Statuses.Open }
                [pscustomobject]@{ GefyraName = $script:OjCfg.BridgeNames.isthmia; GefyraStatus = $script:OjCfg.Statuses.Open }
            )

            $resolvedAfterWorker2 = InModuleScope -ModuleName BridgeWatcher -Parameters @{
                Snap = $script:OjSnap
                Cfg  = $script:OjCfg
                V1   = $seedV1
                W2   = $worker2JournalData
                V2   = $seedV2
            } -ScriptBlock {
                $null = Export-BridgeStatusJson -Data $V1 -Path $Snap -Configuration $Cfg -Confirm:$false
                Save-BridgePendingSnapshot -ResolvedSnapshot $Snap -CheckpointState $V1 -Configuration $Cfg
                Start-Sleep -Milliseconds 30
                $stampV1 = Get-BridgeSnapshotFileStamp -Path $Snap
                $journalPath = Get-BridgePendingCheckpointPath -ResolvedSnapshot $Snap -Configuration $Cfg
                Write-BridgePendingCheckpointFile -JournalPath $journalPath -Stamp $stampV1 -CheckpointState $W2
                $afterW2 = @(Resolve-BridgePreviousSnapshot -OutputFile $Snap -ResolvedSnapshot $Snap -Configuration $Cfg)

                $null = Export-BridgeStatusJson -Data $V2 -Path $Snap -Configuration $Cfg -Confirm:$false
                $afterBump = @(Resolve-BridgePreviousSnapshot -OutputFile $Snap -ResolvedSnapshot $Snap -Configuration $Cfg)
                return [pscustomobject]@{
                    AfterW2   = $afterW2
                    AfterBump = $afterBump
                }
            }

            ($resolvedAfterWorker2.AfterW2 | Where-Object -Property GefyraName -EQ -Value $script:OjCfg.BridgeNames.isthmia).GefyraStatus | Should -Be -ExpectedValue $script:OjCfg.Statuses.Open
            ($resolvedAfterWorker2.AfterBump | Where-Object -Property GefyraName -EQ -Value $script:OjCfg.BridgeNames.poseidonia).GefyraStatus | Should -Be -ExpectedValue $script:OjCfg.Statuses.Open
        }
    }

    Context -Name 'Optional external TLA+ trace manifest validation' -Fixture {
        It -Name 'Validates exported trace manifest structure when BRIDGEWATCHER_TLA_TRACES_PATH is supplied' -Test {
            if (-not [string]::IsNullOrWhiteSpace($env:BRIDGEWATCHER_TLA_TRACES_PATH) -and (Test-Path -LiteralPath $env:BRIDGEWATCHER_TLA_TRACES_PATH -PathType Leaf)) {
                $manifest = Get-Content -LiteralPath $env:BRIDGEWATCHER_TLA_TRACES_PATH -Raw -Encoding utf8 | ConvertFrom-Json
                @($manifest.scenarios).Count | Should -BeGreaterOrEqual -ExpectedValue 10
                foreach ($specKey in @('BridgeStatusLifecycle', 'TwoBridgeCheckpoint', 'TwoBridgeObservationJournal')) {
                    $specSummary = $manifest.specs.$specKey
                    $specSummary.coveredEdges | Should -Be -ExpectedValue $specSummary.edgeCount
                }
            } else {
                $true | Should -BeTrue
            }
        }
    }
}
