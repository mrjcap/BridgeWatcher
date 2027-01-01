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
                'posidonia.php?1' = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 11)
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
                'posidonia.php?1' = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1)
                'posidonia.php?2' = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 2)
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
                'posidonia.php?1' = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 10)
                'posidonia.php?2' = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 50)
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

    Context -Name 'DaemonOperations.tla replay traces' -Fixture {
        It -Name 'Replays Daemon_DirectFiniteMonitor_OutageThenRecovery_CrossesMidnight (s0->s7->s8->s10->s13->s16->s8->s9)' -Test {
            $dDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -Path $dDir -ItemType Directory -Force
            $dSnap = Join-Path -Path $dDir -ChildPath 'status.json'
            $expiredLog = Join-Path -Path $dDir -ChildPath 'BridgeWatcher-2020-01-01.log'
            Set-Content -LiteralPath $expiredLog -Value 'stale' -Encoding utf8
            (Get-Item -LiteralPath $expiredLog).LastWriteTime = [datetime]::new(2020, 1, 1, 12, 0, 0)

            $dCfg = New-BridgeConfiguration -LogDirectory $dDir
            $dCfg.Defaults.MaxConsecutiveFailures = 2
            $day1Now = [DateTime]::Now
            $day2Now = $day1Now.Date.AddDays(1).AddMinutes(2)
            $dState = @{
                Poll = 0
                Now  = $day1Now
            }
            Mock -ModuleName BridgeWatcher -CommandName Get-Date -MockWith {
                if ($Format) { $dState.Now.ToString($Format) } else { $dState.Now }
            }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Start-Sleep -MockWith {
                $dState.Now = $day2Now
            }.GetNewClosure()

            $monitorAction = {
                $dState.Poll++
                if ($dState.Poll -eq 1) {
                    InModuleScope -ModuleName BridgeWatcher -Parameters @{ Cfg = $dCfg } -ScriptBlock {
                        Enter-BridgeLogBatch
                        try {
                            Write-BridgeLog -Stage 'Σφάλμα' -Message 'Transient Day 1 poll failure' -Level 'Warning' -Configuration $Cfg
                            throw 'Transient Day 1 outage'
                        } finally {
                            Exit-BridgeLogBatch
                        }
                    }
                }
                InModuleScope -ModuleName BridgeWatcher -Parameters @{ Cfg = $dCfg } -ScriptBlock {
                    Write-BridgeLog -Stage 'Ανάλυση' -Message 'Day 2 recovery poll ok' -Level 'Verbose' -Configuration $Cfg
                }
                return [pscustomobject]@{ Recovered = $true }
            }.GetNewClosure()

            $res = @(Get-BridgeStatusMonitor -MaxIterations 2 -IntervalSeconds 1 -OutputFile $dSnap -Configuration $dCfg -Action $monitorAction -WarningAction SilentlyContinue)
            $res.Count | Should -Be -ExpectedValue 1
            $res[0].Recovered | Should -BeTrue
            Test-Path -LiteralPath (Join-Path -Path $dDir -ChildPath "BridgeWatcher-$($day1Now.ToString('yyyy-MM-dd')).log") | Should -BeTrue
            Test-Path -LiteralPath (Join-Path -Path $dDir -ChildPath "BridgeWatcher-$($day2Now.ToString('yyyy-MM-dd')).log") | Should -BeTrue
            Test-Path -LiteralPath $expiredLog | Should -BeFalse
            @(Get-ChildItem -LiteralPath $dDir -Filter '.BridgeWatcherLog_*.lock' -File -Force).Count | Should -Be -ExpectedValue 1
        }

        It -Name 'Replays Daemon_BindingError_FastFailsWithoutSleep (s0->s7->s8->s12)' -Test {
            $bDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -Path $bDir -ItemType Directory -Force
            $bSnap = Join-Path -Path $bDir -ChildPath 'status.json'
            $bCfg = New-BridgeConfiguration -LogDirectory $bDir
            $bCfg.Defaults.MaxConsecutiveFailures = 3
            $sleepCalls = @{ Count = 0 }
            Mock -ModuleName BridgeWatcher -CommandName Start-Sleep -MockWith { $sleepCalls.Count++ }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }

            {
                Get-BridgeStatusMonitor -MaxIterations 3 -IntervalSeconds 60 -OutputFile $bSnap -Configuration $bCfg -Action {
                    throw [System.Management.Automation.ParameterBindingException]::new('Synthetic parameter binding failure')
                }
            } | Should -Throw -ExpectedMessage '*Synthetic parameter binding failure*'
            $sleepCalls.Count | Should -Be -ExpectedValue 0
        }
    }

    Context -Name 'ReleasePipeline.tla replay traces' -Fixture {
        It -Name 'Replays Release_SemverTagFilter_And_DryRunZeroSideEffects (s0->s3->s6->s8->s12->s15->s17->s19->s21->s4)' -Test {
            $repoRoot = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..'))
            $nextVerScript = Join-Path -Path $repoRoot -ChildPath 'scripts/Get-PotentialNextVersion.ps1'
            $updateVerScript = Join-Path -Path $repoRoot -ChildPath 'scripts/Update-ModuleVersion.ps1'
            $tmpRepo = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -Path $tmpRepo -ItemType Directory -Force
            $null = git -C $tmpRepo init -q
            $null = git -C $tmpRepo config user.name 'TLA Replay'
            $null = git -C $tmpRepo config user.email 'tla@example.invalid'
            $null = git -C $tmpRepo config commit.gpgsign false
            $null = git -C $tmpRepo config tag.gpgsign false
            $null = git -C $tmpRepo config core.hooksPath .git/hooks
            Set-Content -LiteralPath (Join-Path -Path $tmpRepo -ChildPath 'seed.txt') -Value 'v1' -Encoding utf8
            $null = git -C $tmpRepo add -A
            $null = git -C $tmpRepo commit -q -m 'chore: seed'
            $null = git -C $tmpRepo tag 'v1.0.100'
            $null = git -C $tmpRepo tag 'v1.0.101-rc.1'

            Push-Location -LiteralPath $tmpRepo
            try {
                $nextVer = & $nextVerScript -BumpType 'patch'
            } finally {
                Pop-Location
            }
            $nextVer | Should -Be -ExpectedValue '1.0.101'

            $psdPath = Join-Path -Path $tmpRepo -ChildPath 'TestMod.psd1'
            Set-Content -LiteralPath $psdPath -Value "@{`n    ModuleVersion = '1.0.100'`n}" -Encoding utf8
            $null = & $updateVerScript -Path $psdPath -Version $nextVer
            (Get-Content -LiteralPath $psdPath -Raw) | Should -Match -RegularExpression "ModuleVersion\s*=\s*'1\.0\.101'"
        }

        It -Name 'Replays Release_WorkflowGates_BlockPublishOnDocsFailure_And_GuardResumes (s1->s3->s7->s9->s13->s16->s18->s20->s22->s24)' -Test {
            $repoRoot = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..'))
            $releaseYml = Get-Content -LiteralPath (Join-Path -Path $repoRoot -ChildPath '.github/workflows/release.yml') -Raw
            $publishYml = Get-Content -LiteralPath (Join-Path -Path $repoRoot -ChildPath '.github/workflows/publish.yml') -Raw

            $releaseYml | Should -Match -RegularExpression 'needs:\s*\[gatekeeper,\s*security-analysis,\s*docs-generation,\s*ci,\s*formal-verification\]'
            $releaseYml | Should -Match -RegularExpression "needs\.formal-verification\.result\s*==\s*'success'"
            $releaseYml | Should -Match -RegularExpression "needs\.docs-generation\.result\s*==\s*'success'"
            $publishYml | Should -Match -RegularExpression '(?s)WhatIf\s*=\s*\$true.*?Publish-Module\s+@publishSplat'
            $publishYml | Should -Match -RegularExpression 'target_commitish:'
            $publishYml | Should -Match -RegularExpression 'Refusing to downgrade BridgeWatcher\.psd1'
        }
    }

    Context -Name 'CrossProcessLocking.tla replay traces' -Fixture {
        It -Name 'Replays Locks_ToctouDeletedParentRecovery_And_TimeoutContention (s0->s1->s2->s1->s3->s4->s6->s9)' -Test {
            $lockRoot = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $targetKey = Join-Path -Path $lockRoot -ChildPath 'BridgeWatcher.log'

            $outcome = InModuleScope -ModuleName BridgeWatcher -Parameters @{ LockDir = $lockRoot; Key = $targetKey } -ScriptBlock {
                $first = Wait-BridgePathLock -Prefix 'TlaLock' -PathKey $Key -TimeoutSeconds 2
                $first.Dispose()
                [System.IO.Directory]::Delete($LockDir, $true)
                $recovered = Wait-BridgePathLock -Prefix 'TlaLock' -PathKey $Key -TimeoutSeconds 2
                $timedOut = $false
                try {
                    try {
                        $null = Wait-BridgePathLock -Prefix 'TlaLock' -PathKey $Key -TimeoutSeconds 0.05
                    } catch [System.TimeoutException] {
                        $timedOut = $true
                    }
                } finally {
                    $recovered.Dispose()
                }
                $reacquired = Wait-BridgePathLock -Prefix 'TlaLock' -PathKey $Key -TimeoutSeconds 2
                $reacquired.Dispose()
                return [pscustomobject]@{
                    DirExists  = [System.IO.Directory]::Exists($LockDir)
                    TimedOut   = $timedOut
                    Reacquired = $true
                }
            }

            $outcome.DirExists | Should -BeTrue
            $outcome.TimedOut | Should -BeTrue
            $outcome.Reacquired | Should -BeTrue
        }

        It -Name 'Replays Locks_DailyRolloverSingleBom_And_RetentionReapsOnlyStaleLock (s0->s1->s3->s5->s8->s1->s3->s9->s11)' -Test {
            $rollDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -Path $rollDir -ItemType Directory -Force
            $rollCfg = New-BridgeConfiguration -LogDirectory $rollDir
            $staleLock = Join-Path -Path $rollDir -ChildPath '.BridgeWatcherLog_0000000000000000.lock'
            Set-Content -LiteralPath $staleLock -Value '' -Encoding utf8
            (Get-Item -LiteralPath $staleLock -Force).LastWriteTime = [datetime]::new(2020, 1, 1, 0, 0, 0)

            $rollDay1 = [DateTime]::Now.Date.AddHours(23).AddMinutes(58)
            $rollDay2 = $rollDay1.Date.AddDays(1).AddMinutes(1)
            $rollClock = @{ Now = $rollDay1 }
            Mock -ModuleName BridgeWatcher -CommandName Get-Date -MockWith {
                if ($Format) { $rollClock.Now.ToString($Format) } else { $rollClock.Now }
            }.GetNewClosure()

            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Cfg = $rollCfg; Clock = $rollClock; NextDay = $rollDay2 } -ScriptBlock {
                Write-BridgeLog -Stage 'Ανάλυση' -Message 'Day1-Line1' -Configuration $Cfg
                Write-BridgeLog -Stage 'Ανάλυση' -Message 'Day1-Line2' -Configuration $Cfg
                $Clock.Now = $NextDay
                Write-BridgeLog -Stage 'Ανάλυση' -Message 'Day2-Line1' -Configuration $Cfg
                Write-BridgeLog -Stage 'Ανάλυση' -Message 'Day2-Line2' -Configuration $Cfg
            }

            foreach ($dayFile in @("BridgeWatcher-$($rollDay1.ToString('yyyy-MM-dd')).log", "BridgeWatcher-$($rollDay2.ToString('yyyy-MM-dd')).log")) {
                $bytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $rollDir -ChildPath $dayFile))
                $bytes[0] | Should -Be -ExpectedValue 0xEF
                $bytes[1] | Should -Be -ExpectedValue 0xBB
                $bytes[2] | Should -Be -ExpectedValue 0xBF
                $bomCount = 0
                for ($idx = 0; $idx -le ($bytes.Length - 3); $idx++) {
                    if ($bytes[$idx] -eq 0xEF -and $bytes[$idx + 1] -eq 0xBB -and $bytes[$idx + 2] -eq 0xBF) {
                        $bomCount++
                    }
                }
                $bomCount | Should -Be -ExpectedValue 1
            }
            Test-Path -LiteralPath $staleLock | Should -BeTrue
            @(Get-ChildItem -LiteralPath $rollDir -Filter '.BridgeWatcherLog_*.lock' -File -Force).Count | Should -Be -ExpectedValue 2
        }
    }

    Context -Name 'HttpRetryAndFailFast.tla replay traces' -Fixture {
        BeforeEach -Scriptblock {
            $script:HttpCfg = New-BridgeConfiguration
            Mock -ModuleName BridgeWatcher -CommandName Start-Sleep -MockWith { }
            Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }
        }

        It -Name 'Replays Http_InvalidUrlRejectedPreFlight_And_FatalStatusesFailFast (s0->s2, s1->s3->s7/s8/s9)' -Test {
            $httpCalls = @{ Web = 0; Rest = 0 }
            $disposedHandles = [System.Collections.Generic.List[System.Net.Http.HttpResponseMessage]]::new()
            Mock -ModuleName BridgeWatcher -CommandName Invoke-WebRequest -MockWith {
                $httpCalls.Web++
                $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Found)
                $resp.Content = [System.Net.Http.StringContent]::new('redirect')
                $disposedHandles.Add($resp)
                throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('302 Found', $resp)
            }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Invoke-RestMethod -MockWith {
                param($Uri)
                $httpCalls.Rest++
                $code = if ($Uri -like '*vision*') { [System.Net.HttpStatusCode]::UnprocessableEntity } else { [System.Net.HttpStatusCode]::BadRequest }
                $resp = [System.Net.Http.HttpResponseMessage]::new($code)
                $resp.Content = [System.Net.Http.StringContent]::new('fatal')
                $disposedHandles.Add($resp)
                throw [Microsoft.PowerShell.Commands.HttpResponseException]::new("Fatal $([int]$code)", $resp)
            }.GetNewClosure()

            {
                InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                    $null = Get-BridgeImageBuffer -Url 'http://insecure.example.invalid/bridge.jpg' -TimeoutSec 5
                }
            } | Should -Throw -ExpectedMessage '*HTTPS*'
            $httpCalls.Web | Should -Be -ExpectedValue 0

            {
                InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                    $null = Get-BridgeImageBuffer -Url 'https://www.topvision.gr/dioriga/image-bridge.php?302' -TimeoutSec 5
                }
            } | Should -Throw -ExpectedMessage '*302*'
            $httpCalls.Web | Should -Be -ExpectedValue 1

            {
                InModuleScope -ModuleName BridgeWatcher -Parameters @{ Cfg = $script:HttpCfg } -ScriptBlock {
                    $null = Invoke-BridgeOCRRequest -ApiKey 'k' -RequestBody '{"requests":[]}' -Configuration $Cfg
                }
            } | Should -Throw -ExpectedMessage '*422*'
            $httpCalls.Rest | Should -Be -ExpectedValue 1

            {
                InModuleScope -ModuleName BridgeWatcher -Parameters @{ Cfg = $script:HttpCfg } -ScriptBlock {
                    $null = Send-BridgePushoverRequest -Payload @{ title = 't'; message = 'm' } -Configuration $Cfg
                }
            } | Should -Throw -ExpectedMessage '*400*'
            $httpCalls.Rest | Should -Be -ExpectedValue 2

            $disposedHandles.Count | Should -Be -ExpectedValue 3
            foreach ($h in $disposedHandles) {
                { $null = $h.Content.ReadAsStringAsync() } | Should -Throw -ExpectedMessage '*disposed*'
            }
        }

        It -Name 'Replays Http_Transient503And429_RetryAndRecover_Or_ExhaustAt3 (s1->s3->s5->s11->s15, s4->s12->s16->s17)' -Test {
            $retryState = @{ WebCalls = 0; RestCalls = 0 }
            $retryHandles = [System.Collections.Generic.List[System.Net.Http.HttpResponseMessage]]::new()
            Mock -ModuleName BridgeWatcher -CommandName Invoke-WebRequest -MockWith {
                $retryState.WebCalls++
                if ($retryState.WebCalls -eq 1) {
                    $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::ServiceUnavailable)
                    $resp.Content = [System.Net.Http.StringContent]::new('503')
                    $retryHandles.Add($resp)
                    throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('503 Transient', $resp)
                }
                return [pscustomobject]@{ Content = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 3) }
            }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Invoke-RestMethod -MockWith {
                $retryState.RestCalls++
                $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
                $resp.Content = [System.Net.Http.StringContent]::new('429')
                $retryHandles.Add($resp)
                throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('429 Rate Limited', $resp)
            }.GetNewClosure()

            $bytes = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                Get-BridgeImageBuffer -Url 'https://www.topvision.gr/dioriga/image-bridge.php?503' -TimeoutSec 5
            }
            $bytes.Length | Should -Be -ExpectedValue 9
            $retryState.WebCalls | Should -Be -ExpectedValue 2

            {
                InModuleScope -ModuleName BridgeWatcher -Parameters @{ Cfg = $script:HttpCfg } -ScriptBlock {
                    $null = Invoke-BridgeOCRRequest -ApiKey 'k' -RequestBody '{"requests":[]}' -Configuration $Cfg
                }
            } | Should -Throw -ExpectedMessage '*429*'
            $retryState.RestCalls | Should -Be -ExpectedValue 3

            $retryHandles.Count | Should -Be -ExpectedValue 4
            foreach ($h in $retryHandles) {
                { $null = $h.Content.ReadAsStringAsync() } | Should -Throw -ExpectedMessage '*disposed*'
            }
        }
    }

    Context -Name 'HtmlOcrDstPipeline.tla replay traces' -Fixture {
        BeforeEach -Scriptblock {
            $script:PipeCfg = New-BridgeConfiguration
            $script:PipeCfg.Defaults.TimezoneIds = @('Europe/Athens')
            Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }
        }

        It -Name 'Replays HtmlOcrDst_FullPipeline_DstWindows_And_ExactEndParity (s0->s4->s6->s12->s9->s8->s13->s14->s15->s16)' -Test {
            $html = New-TlaReplayHtml -PoseidoniaImages '<!-- <img src="image-bridge-comment.php"> --><img src="image-bridge-decoy.png"><img src="image-bridge-open-with-schedule-posidonia.php?9">'
            $imgs = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Cfg = $script:PipeCfg; Raw = $html } -ScriptBlock {
                Get-BridgeImage -Configuration $Cfg -HtmlContent $Raw -Location 'poseidonia'
            }
            $imgs.Count | Should -Be -ExpectedValue 1
            $imgs[0].src | Should -Be -ExpectedValue 'image-bridge-open-with-schedule-posidonia.php?9'

            $dstChecks = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                $spring = Resolve-BridgeScheduleComparableWindow -From ([datetime]::new(2026, 3, 29, 3, 15, 0)) -To ([datetime]::new(2026, 3, 29, 5, 0, 0)) -TimezoneIds @('Europe/Athens')
                $autumn = Resolve-BridgeScheduleComparableWindow -From ([datetime]::new(2026, 10, 25, 3, 15, 0)) -To ([datetime]::new(2026, 10, 25, 3, 45, 0)) -TimezoneIds @('Europe/Athens')
                $collapsed = Resolve-BridgeScheduleComparableWindow -From ([datetime]::new(2026, 3, 29, 3, 30, 0)) -To ([datetime]::new(2026, 3, 29, 4, 10, 0)) -TimezoneIds @('Europe/Athens')
                return [pscustomobject]@{
                    SpringFromHour = $spring.DisplayFrom.Hour
                    SpringMinutes  = [int]$spring.Duration.TotalMinutes
                    AutumnMinutes  = [int]$autumn.Duration.TotalMinutes
                    CollapsedNull  = ($null -eq $collapsed)
                }
            }
            $dstChecks.SpringFromHour | Should -Be -ExpectedValue 4
            $dstChecks.SpringMinutes | Should -Be -ExpectedValue 45
            $dstChecks.AutumnMinutes | Should -Be -ExpectedValue 30
            $dstChecks.CollapsedNull | Should -BeTrue

            $ocrPayload = [pscustomobject]@{
                responses = @(
                    [pscustomobject]@{
                        textAnnotations = @(
                            [pscustomobject]@{ description = '15/01/2030 10:00 έως 15/01/2030 12:00' }
                        )
                    }
                )
            }
            $clockProbe = @{ Now = [datetime]::new(2030, 1, 15, 7, 30, 0, [DateTimeKind]::Utc) }
            Mock -ModuleName BridgeWatcher -CommandName Get-Date -MockWith {
                if ($Format) { $clockProbe.Now.ToString($Format) } else { $clockProbe.Now }
            }.GetNewClosure()

            $evalPoints = @(
                @{ Utc = [datetime]::new(2030, 1, 15, 7, 30, 0, [DateTimeKind]::Utc); ExpectedState = 'Future'; ExpectedPassed = $false }
                @{ Utc = [datetime]::new(2030, 1, 15, 9, 0, 0, [DateTimeKind]::Utc); ExpectedState = 'Active'; ExpectedPassed = $false }
                @{ Utc = [datetime]::new(2030, 1, 15, 10, 0, 0, [DateTimeKind]::Utc); ExpectedState = 'Expired'; ExpectedPassed = $false }
                @{ Utc = [datetime]::new(2030, 1, 15, 10, 0, 1, [DateTimeKind]::Utc); ExpectedState = 'Expired'; ExpectedPassed = $true }
            )
            foreach ($pt in $evalPoints) {
                $clockProbe.Now = $pt.Utc
                $res = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Cfg = $script:PipeCfg; Api = $ocrPayload } -ScriptBlock {
                    $ocrObj = ConvertFrom-BridgeOCRResult -Configuration $Cfg -ApiResponse $Api
                    $passedInfo = Test-BridgeTimestampPassed -TimestampText '15/01/2030 12:00' -Configuration $Cfg
                    return [pscustomobject]@{ State = $ocrObj.ScheduleState; Passed = $passedInfo.Passed }
                }
                $res.State | Should -Be -ExpectedValue $pt.ExpectedState
                $res.Passed | Should -Be -ExpectedValue $pt.ExpectedPassed
            }
        }

        It -Name 'Replays HtmlOcrDst_RejectsPngOnly_MissingPanel_And_G1MalformedTo (s2->s5, s3->s5, s1->s4->s7)' -Test {
            {
                InModuleScope -ModuleName BridgeWatcher -Parameters @{ Cfg = $script:PipeCfg } -ScriptBlock {
                    $null = Get-BridgeImage -Configuration $Cfg -HtmlContent '<div class="panel panel-primary"><h4>Other</h4></div>' -Location 'poseidonia'
                }
            } | Should -Throw -ExpectedMessage '*Δεν βρέθηκε block*'

            $pngOnlyHtml = New-TlaReplayHtml -PoseidoniaImages '<img src="image-bridge-decoy.png">'
            $pngImgs = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Cfg = $script:PipeCfg; Raw = $pngOnlyHtml } -ScriptBlock {
                Get-BridgeImage -Configuration $Cfg -HtmlContent $Raw -Location 'poseidonia'
            }
            $pngImgs.Count | Should -Be -ExpectedValue 0

            $g1Result = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                ConvertTo-BridgeTimeRange -Lines @('Εκτυπώθηκε 15/03/2026 09:00', 'Κλείσιμο 15/03/2026 10:00 έως 32/03/2026 12:00') -WarningAction SilentlyContinue
            }
            $g1Result | Should -BeNullOrEmpty
        }
    }

    Context -Name 'Tracked TLA+ specification suite validation' -Fixture {
        It -Name 'Tracks all formal TLA+ specifications, configs, statechart views, verify.mjs, and SYNC_MANIFEST.json in spec/' -Test {
            $repoRoot = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..'))
            $specDir = Join-Path -Path $repoRoot -ChildPath 'spec'
            Test-Path -LiteralPath $specDir -PathType Container | Should -BeTrue
            Test-Path -LiteralPath (Join-Path -Path $specDir -ChildPath 'verify.mjs') -PathType Leaf | Should -BeTrue
            Test-Path -LiteralPath (Join-Path -Path $specDir -ChildPath 'SYNC_COMMIT') -PathType Leaf | Should -BeFalse
            $manifestPath = Join-Path -Path $specDir -ChildPath 'SYNC_MANIFEST.json'
            Test-Path -LiteralPath $manifestPath -PathType Leaf | Should -BeTrue
            $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding utf8 | ConvertFrom-Json -NoEnumerate
            $manifest.schemaVersion | Should -Be -ExpectedValue 1
            $manifestProps = @($manifest.files.PSObject.Properties)
            $manifestProps.Count | Should -BeGreaterOrEqual -ExpectedValue 28
            foreach ($prop in $manifestProps) {
                [string]$prop.Value | Should -Match -RegularExpression '^[0-9a-f]{64}$'
            }

            $trackedSpecs = @(
                'BridgeStatusLifecycle',
                'TwoBridgeCheckpointJournal',
                'PushoverAndOcrFailStop',
                'CrossProcessLockingAndLogs',
                'DaemonAndConfigSafety'
            )
            foreach ($specName in $trackedSpecs) {
                $tlaPath = Join-Path -Path $specDir -ChildPath "$specName.tla"
                $cfgPath = Join-Path -Path $specDir -ChildPath "$specName.cfg"
                $viewPath = Join-Path -Path $specDir -ChildPath "$specName.view.mjs"
                Test-Path -LiteralPath $tlaPath -PathType Leaf | Should -BeTrue
                Test-Path -LiteralPath $cfgPath -PathType Leaf | Should -BeTrue
                Test-Path -LiteralPath $viewPath -PathType Leaf | Should -BeTrue
                $cfgContent = Get-Content -LiteralPath $cfgPath -Raw -Encoding utf8
                $cfgContent | Should -Match -RegularExpression '(?m)^SPECIFICATION\s+Spec\s*$'
                $cfgContent | Should -Not -Match -RegularExpression 'CHECK_DEADLOCK\s+FALSE'
                $tlaContent = Get-Content -LiteralPath $tlaPath -Raw -Encoding utf8
                $tlaContent | Should -Match -RegularExpression 'WF_vars'
            }
            $fairnessCfgPath = Join-Path -Path $specDir -ChildPath 'CrossProcessLockingFairness.cfg'
            Test-Path -LiteralPath $fairnessCfgPath -PathType Leaf | Should -BeTrue
            $fairnessCfg = Get-Content -LiteralPath $fairnessCfgPath -Raw -Encoding utf8
            $fairnessCfg | Should -Match -RegularExpression '(?m)^SPECIFICATION\s+SpecWithJitterFairness\s*$'
            $fairnessCfg | Should -Match -RegularExpression 'NoWorkerStarvation'
        }
    }
}
