BeforeAll -Scriptblock {
    Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

    <#
    .SYNOPSIS
    Asserts the exact number of opened notifications sent for one bridge.

    .DESCRIPTION
    Checks Invoke-BridgeOpenedNotification call count inside the BridgeWatcher module for the given bridge name.

    .PARAMETER BridgeName
    The localized bridge name to match in the parameter filter.

    .PARAMETER Times
    The expected exact invocation count.
    #>
    function Assert-OpenedAlertCount {
        param(
            [Parameter(Mandatory)][string]$BridgeName,
            [Parameter(Mandatory)][int]$Times
        )
        $script:ExpectedOpenedBridge = $BridgeName
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times $Times -Exactly -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:ExpectedOpenedBridge
        }
    }

    <#
    .SYNOPSIS
    Mocks Invoke-BridgeFileReplace to throw once while armed and otherwise perform real atomic replacement.

    .DESCRIPTION
    Configures a module-scoped Invoke-BridgeFileReplace mock driven by a mutable hashtable so checkpoint failure recovery tests share one fault-injection path.

    .PARAMETER FaultState
    Hashtable containing an Armed boolean key that resets to false after throwing.

    .PARAMETER ErrorMessage
    The IOException message thrown when FaultState.Armed is true.
    #>
    function Register-SingleReplaceFailureMock {
        param(
            [Parameter(Mandatory)][hashtable]$FaultState,
            [Parameter(Mandatory)][string]$ErrorMessage
        )
        $script:ReplaceFaultState = $FaultState
        $script:ReplaceFaultMessage = $ErrorMessage
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeFileReplace -MockWith {
            if ($script:ReplaceFaultState.Armed) {
                $script:ReplaceFaultState.Armed = $false
                throw [System.IO.IOException]::new($script:ReplaceFaultMessage)
            }
            [System.IO.File]::Replace($SourcePath, $DestinationPath, $BackupPath)
        }
    }
}

Describe -Name 'Per-bridge notification checkpoints' -Fixture {
    BeforeEach -Scriptblock {
        $script:Config = New-BridgeConfiguration -LogDirectory (Join-Path -Path $TestDrive -ChildPath 'logs')
        $script:OutputFile = Join-Path -Path $TestDrive -ChildPath 'status.json'
        Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }
        $previous = foreach ($location in @('poseidonia', 'isthmia')) {
            [pscustomobject]@{
                GefyraName = $script:Config.BridgeNames.$location
                GefyraStatus = $script:Config.Statuses.ClosedForMaintenance
                ImageUrl = "https://www.topvision.gr/dioriga/$location.php"
                ImageHash = $null
                Timestamp = '2026-11-12T10:00:00Z'
            }
        }
        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Prev = $previous; Out = $script:OutputFile; Cfg = $script:Config } -ScriptBlock {
            $null = Export-BridgeStatusJson -Data $Prev -Path $Out -Configuration $Cfg -Confirm:$false
        }
        $script:Current = foreach ($entry in $previous) {
            [pscustomobject]@{
                GefyraName = $entry.GefyraName
                GefyraStatus = $script:Config.Statuses.Open
                ImageUrl = $entry.ImageUrl
                ImageHash = $null
                Timestamp = '2026-11-12T10:05:00Z'
            }
        }
        $script:Update = @{
            OutputFile = $script:OutputFile
            Configuration = $script:Config
            ApiKey = 'test'
            PoUserKey = 'test'
            PoApiKey = 'test'
            Confirm = $false
        }
        Mock -ModuleName BridgeWatcher -CommandName Get-BridgeStatus -MockWith { $script:Current }
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith { }
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeClosedNotification -MockWith { }
    }

    It -Name 'Does not replay a delivered alert when a later bridge keeps failing' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {
            param($CurrentState)
            if ($CurrentState[0].GefyraName -eq $script:Config.BridgeNames.isthmia) {
                throw 'Synthetic delivery failure'
            }
        }
        foreach ($poll in 1..3) {
            { Update-BridgeStatus @script:Update } | Should -Throw -ExpectedMessage '*delivery failure*'
        }
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 1 -Exactly -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.poseidonia
        }
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 3 -Exactly -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.isthmia
        }
        $saved = @(Get-BridgePreviousStatus -InputFile $script:OutputFile -Configuration $script:Config)
        ($saved | Where-Object -Property GefyraName -EQ -Value $script:Config.BridgeNames.poseidonia).GefyraStatus | Should -Be -ExpectedValue $script:Config.Statuses.Open
        ($saved | Where-Object -Property GefyraName -EQ -Value $script:Config.BridgeNames.isthmia).GefyraStatus | Should -Be -ExpectedValue $script:Config.Statuses.ClosedForMaintenance
    }

    It -Name 'Continues with the other bridge after the first notification fails' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {
            param($CurrentState)
            if ($CurrentState[0].GefyraName -eq $script:Config.BridgeNames.poseidonia) {
                throw 'Synthetic delivery failure'
            }
        }
        { Update-BridgeStatus @script:Update } | Should -Throw -ExpectedMessage '*delivery failure*'
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 1 -Exactly -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.isthmia
        }
        $saved = @(Get-BridgePreviousStatus -InputFile $script:OutputFile -Configuration $script:Config)
        ($saved | Where-Object -Property GefyraName -EQ -Value $script:Config.BridgeNames.isthmia).GefyraStatus | Should -Be -ExpectedValue $script:Config.Statuses.Open
        ($saved | Where-Object -Property GefyraName -EQ -Value $script:Config.BridgeNames.poseidonia).GefyraStatus | Should -Be -ExpectedValue $script:Config.Statuses.ClosedForMaintenance
    }

    It -Name 'Retries only the failed bridge when delivery recovers' -Test {
        $script:FailSecond = $true
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {
            param($CurrentState)
            if ($script:FailSecond -and $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.isthmia) {
                throw 'Synthetic delivery failure'
            }
        }
        { Update-BridgeStatus @script:Update } | Should -Throw -ExpectedMessage '*delivery failure*'
        $script:FailSecond = $false
        $null = Update-BridgeStatus @script:Update
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 1 -Exactly -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.poseidonia
        }
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 2 -Exactly -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.isthmia
        }
        $saved = @(Get-BridgePreviousStatus -InputFile $script:OutputFile -Configuration $script:Config)
        @($saved | Where-Object -Property GefyraStatus -EQ -Value $script:Config.Statuses.Open).Count | Should -Be -ExpectedValue 2
    }

    It -Name 'Stops sending when a successful notification cannot be checkpointed' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Export-BridgeStatusJson -MockWith {
            [pscustomobject]@{Success=$false; ErrorCode='JSON_EXPORT_FAILURE'; ErrorMessage='Synthetic disk failure'}
        }
        { Update-BridgeStatus @script:Update } | Should -Throw -ExpectedMessage '*disk failure*'
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 1 -Exactly
    }

    It -Name 'Keeps cold-start progress across a failed first broadcast' -Test {
        Remove-Item -LiteralPath $script:OutputFile -Confirm:$false
        $script:FailSecond = $true
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {
            param($CurrentState)
            if ($script:FailSecond -and $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.isthmia) {
                throw 'Synthetic delivery failure'
            }
        }
        { Update-BridgeStatus @script:Update } | Should -Throw -ExpectedMessage '*delivery failure*'
        $script:FailSecond = $false
        $null = Update-BridgeStatus @script:Update
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 1 -Exactly -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.poseidonia
        }
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 2 -Exactly -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.isthmia
        }
    }

    It -Name 'Does not perform a redundant final snapshot write after per-bridge checkpoints already persisted all changes' -Test {
        $script:WriteCount = 0
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeFileReplace -MockWith {
            $script:WriteCount++
            if ($script:WriteCount -gt 2) {
                throw [System.IO.IOException]::new('Unexpected redundant snapshot replace')
            }
            [System.IO.File]::Replace($SourcePath, $DestinationPath, $BackupPath)
        }
        $null = Update-BridgeStatus @script:Update
        $script:WriteCount | Should -Be -ExpectedValue 2
        $saved = @(Get-BridgePreviousStatus -InputFile $script:OutputFile -Configuration $script:Config)
        @($saved | Where-Object -Property GefyraStatus -EQ -Value $script:Config.Statuses.Open).Count | Should -Be -ExpectedValue 2
    }

    It -Name 'Does not replay Poseidonia on same-process recovery after its checkpoint fails, and delivers Isthmia once' -Test {
        $fault = @{ Armed = $true }
        Register-SingleReplaceFailureMock -FaultState $fault -ErrorMessage 'Transient disk error on Poseidonia checkpoint'

        { Update-BridgeStatus @script:Update } | Should -Throw -ExpectedMessage '*Transient disk error*'
        Assert-OpenedAlertCount -BridgeName $script:Config.BridgeNames.poseidonia -Times 1
        Assert-OpenedAlertCount -BridgeName $script:Config.BridgeNames.isthmia -Times 0

        $null = Update-BridgeStatus @script:Update
        Assert-OpenedAlertCount -BridgeName $script:Config.BridgeNames.poseidonia -Times 1
        Assert-OpenedAlertCount -BridgeName $script:Config.BridgeNames.isthmia -Times 1
        $saved = @(Get-BridgePreviousStatus -InputFile $script:OutputFile -Configuration $script:Config)
        @($saved | Where-Object -Property GefyraStatus -EQ -Value $script:Config.Statuses.Open).Count | Should -Be -ExpectedValue 2
    }

    It -Name 'Does not replay Poseidonia on cold-start recovery after its checkpoint fails' -Test {
        Remove-Item -LiteralPath $script:OutputFile -Confirm:$false
        $script:FailFirstExport = $true
        Mock -ModuleName BridgeWatcher -CommandName Export-BridgeStatusJson -MockWith {
            if ($script:FailFirstExport) {
                $script:FailFirstExport = $false
                return [pscustomobject]@{ Success = $false; ErrorCode = 'JSON_EXPORT_FAILURE'; ErrorMessage = 'Cold start disk full' }
            }
            $json = ConvertTo-Json -InputObject $Data -Depth 5 -Compress
            Set-Content -LiteralPath $Path -Value $json -Encoding utf8BOM
            return [pscustomobject]@{ Success = $true; Data = @{ ExportedPath = $Path; RecordCount = @($Data).Count }; ErrorMessage = ''; ErrorCode = '' }
        }

        { Update-BridgeStatus @script:Update } | Should -Throw -ExpectedMessage '*Cold start disk full*'
        $null = Update-BridgeStatus @script:Update
        Assert-OpenedAlertCount -BridgeName $script:Config.BridgeNames.poseidonia -Times 1
        Assert-OpenedAlertCount -BridgeName $script:Config.BridgeNames.isthmia -Times 1
    }

    It -Name 'Keeps pending checkpoints separate for Linux snapshot paths that differ only by case' -Skip:($IsLinux -ne $true) -Test {
        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Dir = $TestDrive; Cfg = $script:Config } -ScriptBlock {
            $lower = Join-Path -Path $Dir -ChildPath 'case-checkpoint.json'
            $upper = Join-Path -Path $Dir -ChildPath 'Case-checkpoint.json'
            try {
                Save-BridgePendingSnapshot -ResolvedSnapshot $lower -CheckpointState @([pscustomobject]@{ GefyraName = 'Lower'; GefyraStatus = $Cfg.Statuses.Open }) -Configuration $Cfg
                @(Resolve-BridgePreviousSnapshot -OutputFile $upper -ResolvedSnapshot $upper -Configuration $Cfg).Count | Should -Be -ExpectedValue 0

                Save-BridgePendingSnapshot -ResolvedSnapshot $upper -CheckpointState @([pscustomobject]@{ GefyraName = 'Upper'; GefyraStatus = $Cfg.Statuses.Open }) -Configuration $Cfg
                (Resolve-BridgePreviousSnapshot -OutputFile $lower -ResolvedSnapshot $lower -Configuration $Cfg).GefyraName | Should -Be -ExpectedValue 'Lower'
                (Resolve-BridgePreviousSnapshot -OutputFile $upper -ResolvedSnapshot $upper -Configuration $Cfg).GefyraName | Should -Be -ExpectedValue 'Upper'

                Clear-BridgePendingSnapshot -ResolvedSnapshot $upper -Configuration $Cfg
                @(Resolve-BridgePreviousSnapshot -OutputFile $upper -ResolvedSnapshot $upper -Configuration $Cfg).Count | Should -Be -ExpectedValue 0
                (Resolve-BridgePreviousSnapshot -OutputFile $lower -ResolvedSnapshot $lower -Configuration $Cfg).GefyraName | Should -Be -ExpectedValue 'Lower'
            } finally {
                Clear-BridgePendingSnapshot -ResolvedSnapshot $lower -Configuration $Cfg
                Clear-BridgePendingSnapshot -ResolvedSnapshot $upper -Configuration $Cfg
            }
        }
    }

    It -Name 'Discards a stale pending checkpoint when the snapshot file changes externally and bounds cache entries' -Test {
        $fault = @{ Armed = $true }
        Register-SingleReplaceFailureMock -FaultState $fault -ErrorMessage 'Simulated disk error'
        { Update-BridgeStatus @script:Update } | Should -Throw -ExpectedMessage '*Simulated disk error*'

        Remove-Item -LiteralPath $script:OutputFile -Confirm:$false
        $null = Update-BridgeStatus @script:Update
        Assert-OpenedAlertCount -BridgeName $script:Config.BridgeNames.poseidonia -Times 2

        $prevSeed = @(Get-BridgePreviousStatus -InputFile $script:OutputFile -Configuration $script:Config)
        $prevSeed[0].GefyraStatus = $script:Config.Statuses.ClosedForMaintenance
        $writeSeed = {
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Prev = $prevSeed; Out = $script:OutputFile; Cfg = $script:Config } -ScriptBlock {
                $null = Export-BridgeStatusJson -Data $Prev -Path $Out -Configuration $Cfg -Confirm:$false
            }
        }
        & $writeSeed
        $fault.Armed = $true
        { Update-BridgeStatus @script:Update } | Should -Throw -ExpectedMessage '*Simulated disk error*'
        & $writeSeed
        $null = Update-BridgeStatus @script:Update
        Assert-OpenedAlertCount -BridgeName $script:Config.BridgeNames.poseidonia -Times 4

        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Dir = $TestDrive } -ScriptBlock {
            $script:PendingCheckpointBySnapshot.Clear()
            $dummy = @([pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' })
            $created = [System.Collections.Generic.List[string]]::new()
            try {
                foreach ($i in 1..17) {
                    $p = Join-Path -Path $Dir -ChildPath "cap-$i.json"
                    $created.Add($p)
                    Save-BridgePendingSnapshot -ResolvedSnapshot $p -CheckpointState $dummy
                }
                $script:PendingCheckpointBySnapshot.Count | Should -Be -ExpectedValue 1
            } finally {
                foreach ($p in $created) {
                    Clear-BridgePendingSnapshot -ResolvedSnapshot $p
                }
                $script:PendingCheckpointBySnapshot.Clear()
            }
        }
    }

    It -Name 'Recovers durable pending checkpoint across restart, discards corrupt or stale journals, and warns if journal write fails' -Test {
        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Dir = $TestDrive; Cfg = $script:Config } -ScriptBlock {
            $snap = Join-Path -Path $Dir -ChildPath 'durable-journal-test.json'
            $journal = Get-BridgePendingCheckpointPath -ResolvedSnapshot $snap -Configuration $Cfg
            $savedLegacy = $env:IsLegacyPowerShell
            try {
                $recordNoHash = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = $Cfg.Statuses.Open }
                Save-BridgePendingSnapshot -ResolvedSnapshot $snap -CheckpointState @($recordNoHash) -Configuration $Cfg
                $script:PendingCheckpointBySnapshot.Clear()

                $recovered = @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg)
                $recovered.Count | Should -Be -ExpectedValue 1
                $recovered[0].GefyraStatus | Should -BeExactly -ExpectedValue $Cfg.Statuses.Open
                ($recovered[0].PSObject.Properties.Name -contains 'ImageHash') | Should -BeTrue
                $recovered[0].ImageHash | Should -BeNullOrEmpty

                $env:IsLegacyPowerShell = 'true'
                Save-BridgePendingSnapshot -ResolvedSnapshot $snap -CheckpointState @($recordNoHash) -Configuration $Cfg
                $script:PendingCheckpointBySnapshot.Clear()
                @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg).Count | Should -Be -ExpectedValue 1
                $env:IsLegacyPowerShell = $savedLegacy

                $script:PendingCheckpointBySnapshot.Clear()
                Set-Content -LiteralPath $journal -Value '{invalid json' -Encoding utf8BOM
                @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg).Count | Should -Be -ExpectedValue 0
                Test-Path -LiteralPath $journal | Should -BeFalse

                Set-Content -LiteralPath $journal -Value '{}' -Encoding utf8BOM
                @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg).Count | Should -Be -ExpectedValue 0
                Test-Path -LiteralPath $journal | Should -BeFalse

                Test-BridgePendingCheckpointEnvelope -Parsed $null -CurrentStamp 'MISSING' | Should -BeFalse
                Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'MISSING'; Data = @($null) }) -CurrentStamp 'MISSING' | Should -BeFalse
                Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'MISSING'; Data = @([pscustomobject]@{ GefyraName = '' }) }) -CurrentStamp 'MISSING' | Should -BeFalse

                Write-BridgePendingCheckpointFile -JournalPath $journal -Stamp 'STALE_STAMP' -CheckpointState @($recordNoHash)
                @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg).Count | Should -Be -ExpectedValue 0
                Test-Path -LiteralPath $journal | Should -BeFalse

                Mock -CommandName Move-BridgeFileAtomic -MockWith { throw [System.IO.IOException]::new('Temp journal move blocked') }
                Mock -CommandName Write-Warning -MockWith {}
                Write-BridgePendingCheckpointFile -JournalPath $journal -Stamp 'MISSING' -CheckpointState @($recordNoHash)
                Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Temp journal move blocked*' }
            } finally {
                $env:IsLegacyPowerShell = $savedLegacy
                Clear-BridgePendingSnapshot -ResolvedSnapshot $snap -Configuration $Cfg
            }
        }
    }

    It -Name 'Reloads a newer shared journal when primary or journal stamp changes and preserves memory-only fallback on journal write failure' -Test {
        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Dir = $TestDrive; Cfg = $script:Config } -ScriptBlock {
            $snap = Join-Path -Path $Dir -ChildPath 'shared-journal-test.json'
            $journal = Get-BridgePendingCheckpointPath -ResolvedSnapshot $snap -Configuration $Cfg
            try {
                $recS0 = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = $Cfg.Statuses.ClosedForMaintenance; ImageHash = $null }
                $recCount1 = [pscustomobject]@{
                    GefyraName   = 'Ποσειδωνία'
                    GefyraStatus = $Cfg.Statuses.ClosedWithSchedule
                    ImageHash    = 'h1'
                    Observation  = [pscustomobject]@{ Status = $Cfg.Statuses.Open; ReopeningConfirmed = $false; ConsecutiveOpenCount = 1 }
                }
                $recS1 = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = $Cfg.Statuses.Open; ImageHash = $null }
                Set-Content -LiteralPath $snap -Value (ConvertTo-Json -InputObject @($recS0) -Compress) -Encoding utf8BOM
                $stampS0 = Get-BridgeSnapshotFileStamp -Path $snap
                Save-BridgePendingSnapshot -ResolvedSnapshot $snap -CheckpointState @($recCount1) -Configuration $Cfg

                Write-BridgePendingCheckpointFile -JournalPath $journal -Stamp $stampS0 -CheckpointState @($recS1)
                $reloadedSamePrimary = @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg)
                $reloadedSamePrimary.Count | Should -Be -ExpectedValue 1
                $reloadedSamePrimary[0].GefyraStatus | Should -BeExactly -ExpectedValue $Cfg.Statuses.Open

                Save-BridgePendingSnapshot -ResolvedSnapshot $snap -CheckpointState @($recS0) -Configuration $Cfg
                Set-Content -LiteralPath $snap -Value (ConvertTo-Json -InputObject @($recS0) -Depth 5) -Encoding utf8BOM
                $stampS1 = Get-BridgeSnapshotFileStamp -Path $snap
                Write-BridgePendingCheckpointFile -JournalPath $journal -Stamp $stampS1 -CheckpointState @($recS1)

                $resolved = @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg)
                $resolved.Count | Should -Be -ExpectedValue 1
                $resolved[0].GefyraStatus | Should -BeExactly -ExpectedValue $Cfg.Statuses.Open
                Test-Path -LiteralPath $journal | Should -BeTrue

                Clear-BridgePendingSnapshot -ResolvedSnapshot $snap -Configuration $Cfg
                Mock -CommandName Write-BridgePendingCheckpointFile -MockWith {}
                Save-BridgePendingSnapshot -ResolvedSnapshot $snap -CheckpointState @($recS1) -Configuration $Cfg
                Test-Path -LiteralPath $journal | Should -BeFalse
                $memFallback = @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg)
                $memFallback.Count | Should -Be -ExpectedValue 1
                $memFallback[0].GefyraStatus | Should -BeExactly -ExpectedValue $Cfg.Statuses.Open
            } finally {
                Clear-BridgePendingSnapshot -ResolvedSnapshot $snap -Configuration $Cfg
            }
        }
    }

    It -Name 'Handles journal-stamping I/O failures without aborting polling and preserves in-memory and primary-snapshot recovery' -Test {
        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Dir = $TestDrive; Cfg = $script:Config } -ScriptBlock {
            $snap = Join-Path -Path $Dir -ChildPath 'unreadable-journal-stamp.json'
            $journal = Get-BridgePendingCheckpointPath -ResolvedSnapshot $snap -Configuration $Cfg
            try {
                $primaryRec = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = $Cfg.Statuses.ClosedForMaintenance; ImageHash = $null }
                $deliveredRec = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = $Cfg.Statuses.Open; ImageHash = $null }
                Set-Content -LiteralPath $snap -Value (ConvertTo-Json -InputObject @($primaryRec) -Compress) -Encoding utf8BOM

                Mock -CommandName Write-Warning -MockWith {}
                Mock -CommandName Get-BridgeSnapshotFileStamp -MockWith {
                    param($Path)
                    if ($Path -eq $journal) {
                        throw [System.IO.IOException]::new('Journal I/O read failure')
                    }
                    return 'PRIMARY_STAMP'
                }

                Save-BridgePendingSnapshot -ResolvedSnapshot $snap -CheckpointState @($deliveredRec) -Configuration $Cfg
                $fromMemory = @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg)
                $fromMemory.Count | Should -Be -ExpectedValue 1
                $fromMemory[0].GefyraStatus | Should -BeExactly -ExpectedValue $Cfg.Statuses.Open

                $script:PendingCheckpointBySnapshot.Clear()
                Mock -CommandName Read-BridgePendingCheckpointFile -MockWith { return $null }
                $fromPrimary = @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg)
                $fromPrimary.Count | Should -Be -ExpectedValue 1
                $fromPrimary[0].GefyraStatus | Should -BeExactly -ExpectedValue $Cfg.Statuses.ClosedForMaintenance
                Should -Invoke -CommandName Read-BridgePendingCheckpointFile -Times 1 -Exactly -Scope It
                Should -Invoke -CommandName Write-Warning -Times 3 -Exactly -Scope It -ParameterFilter { $Message -like '*Journal I/O read failure*' }
            } finally {
                Clear-BridgePendingSnapshot -ResolvedSnapshot $snap -Configuration $Cfg
            }
        }
    }

    It -Name 'Retains primary-valid memory checkpoint across J0 to UNREADABLE or corrupt journal transitions and reloads later readable changes' -Test {
        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Dir = $TestDrive; Cfg = $script:Config } -ScriptBlock {
            $snap = Join-Path -Path $Dir -ChildPath 'journal-transition-matrix.json'
            $journal = Get-BridgePendingCheckpointPath -ResolvedSnapshot $snap -Configuration $Cfg
            try {
                $primaryRec = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = $Cfg.Statuses.ClosedForMaintenance; ImageHash = $null }
                $deliveredRec = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = $Cfg.Statuses.Open; ImageHash = $null }
                $newerRec = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = $Cfg.Statuses.ClosedWithSchedule; ImageHash = 'h2' }
                Set-Content -LiteralPath $snap -Value (ConvertTo-Json -InputObject @($primaryRec) -Compress) -Encoding utf8BOM
                $primaryStamp = Get-BridgeSnapshotFileStamp -Path $snap

                Save-BridgePendingSnapshot -ResolvedSnapshot $snap -CheckpointState @($deliveredRec) -Configuration $Cfg
                $savedKey = [System.IO.Path]::GetFullPath($snap)
                $script:PendingCheckpointBySnapshot[$savedKey].JournalStamp | Should -Not -BeIn -ExpectedValue @('MISSING', 'UNREADABLE')

                Mock -CommandName Write-Warning -MockWith {}
                $script:failJournalStamp = $true
                Mock -CommandName Get-BridgeSnapshotFileStamp -MockWith {
                    param($Path)
                    if ($script:failJournalStamp -and $Path -eq $journal) {
                        throw [System.UnauthorizedAccessException]::new('Journal became unreadable')
                    }
                    $info = [System.IO.FileInfo]::new($Path)
                    if (-not $info.Exists) {
                        return 'MISSING'
                    }
                    $bytes = [System.IO.File]::ReadAllBytes($Path)
                    $sha = [System.Security.Cryptography.SHA256]::Create()
                    try {
                        $digest = ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-')
                        return "$($info.LastWriteTimeUtc.Ticks):$($info.Length):$digest"
                    } finally {
                        $sha.Dispose()
                    }
                }

                $retainedOnUnreadable = @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg)
                $retainedOnUnreadable.Count | Should -Be -ExpectedValue 1
                $retainedOnUnreadable[0].GefyraStatus | Should -BeExactly -ExpectedValue $Cfg.Statuses.Open
                $script:PendingCheckpointBySnapshot.ContainsKey($savedKey) | Should -BeTrue
                Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Journal became unreadable*' }

                $script:failJournalStamp = $false
                Set-Content -LiteralPath $journal -Value '{corrupt json' -Encoding utf8BOM
                $retainedOnCorrupt = @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg)
                $retainedOnCorrupt.Count | Should -Be -ExpectedValue 1
                $retainedOnCorrupt[0].GefyraStatus | Should -BeExactly -ExpectedValue $Cfg.Statuses.Open
                Test-Path -LiteralPath $journal | Should -BeFalse

                Write-BridgePendingCheckpointFile -JournalPath $journal -Stamp $primaryStamp -CheckpointState @($newerRec)
                $reloadedNewer = @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg)
                $reloadedNewer.Count | Should -Be -ExpectedValue 1
                $reloadedNewer[0].GefyraStatus | Should -BeExactly -ExpectedValue $Cfg.Statuses.ClosedWithSchedule
            } finally {
                $script:failJournalStamp = $false
                Clear-BridgePendingSnapshot -ResolvedSnapshot $snap -Configuration $Cfg
            }
        }
    }

    It -Name 'Skips journal byte stamping when the pending checkpoint path or parent directory is untrusted' -Test {
        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Dir = $TestDrive; Cfg = $script:Config } -ScriptBlock {
            $snap = Join-Path -Path $Dir -ChildPath 'untrusted-journal-stamp.json'
            $journal = Get-BridgePendingCheckpointPath -ResolvedSnapshot $snap -Configuration $Cfg
            try {
                $parentDir = [System.IO.Path]::GetDirectoryName($journal)
                if (-not [System.IO.Directory]::Exists($parentDir)) {
                    $null = [System.IO.Directory]::CreateDirectory($parentDir)
                }
                Set-Content -LiteralPath $journal -Value '{}' -Encoding utf8BOM

                Mock -CommandName Write-Warning -MockWith {}
                Mock -CommandName Test-BridgeOwnedPrivatePath -MockWith { return $false }
                Mock -CommandName Get-BridgeSnapshotFileStamp -MockWith { throw 'Should not read untrusted journal bytes' }

                Get-BridgeJournalFileStamp -Path $journal | Should -BeExactly -ExpectedValue 'UNREADABLE'
                Should -Invoke -CommandName Get-BridgeSnapshotFileStamp -Times 0 -Exactly -Scope It
                Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Skipping stamp inspection for untrusted pending checkpoint journal*' }
            } finally {
                Clear-BridgePendingSnapshot -ResolvedSnapshot $snap -Configuration $Cfg
            }
        }
    }

    It -Name 'Rejects world-writable or symlinked Unix pending checkpoint paths and still sends initial alerts' -Skip:($IsWindows -eq $true) -Test {
        $untrustedDir = Join-Path -Path $TestDrive -ChildPath 'untrusted-pending'
        $null = New-Item -ItemType Directory -Path $untrustedDir -Force
        $cfgUntrusted = New-BridgeConfiguration -LogDirectory $TestDrive
        $cfgUntrusted.Defaults.PendingCheckpointDirectory = $untrustedDir
        $freshSnap = Join-Path -Path $TestDrive -ChildPath 'fresh-cold-start.json'

        InModuleScope -ModuleName BridgeWatcher -Parameters @{ UntrustedDir = $untrustedDir; FreshSnap = $freshSnap; Cfg = $cfgUntrusted; LinkDir = $TestDrive } -ScriptBlock {
            $script:PendingCheckpointBySnapshot.Clear()
            $journalPath = Get-BridgePendingCheckpointPath -ResolvedSnapshot $FreshSnap -Configuration $Cfg
            $forgedPayload = [pscustomobject]@{
                Stamp = 'MISSING'
                Data  = @(
                    [pscustomobject]@{ GefyraName = $Cfg.BridgeNames.poseidonia; GefyraStatus = $Cfg.Statuses.Open; ImageUrl = "$($Cfg.Urls.BaseImage)/image-bridge-open-no-schedule.php?1"; ImageHash = $null },
                    [pscustomobject]@{ GefyraName = $Cfg.BridgeNames.isthmia; GefyraStatus = $Cfg.Statuses.Open; ImageUrl = "$($Cfg.Urls.BaseImage)/image-bridge-open-no-schedule.php?1"; ImageHash = $null }
                )
            }
            Set-Content -LiteralPath $journalPath -Value (ConvertTo-Json -InputObject $forgedPayload -Depth 5 -Compress) -Encoding utf8BOM
            Set-BridgePrivatePathMode -Path $UntrustedDir -Mode '777'

            Mock -CommandName Write-Warning -MockWith {}
            Test-BridgeOwnedPrivatePath -Path $UntrustedDir | Should -BeFalse
            (Read-BridgePendingCheckpointFile -JournalPath $journalPath -CurrentStamp 'MISSING') | Should -BeNullOrEmpty
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Ignoring untrusted pending checkpoint*' }

            Write-BridgePendingCheckpointFile -JournalPath $journalPath -Stamp 'MISSING' -CheckpointState @($forgedPayload.Data[0])
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*not privately owned*' }

            Set-BridgePrivatePathMode -Path $UntrustedDir -Mode '700'
            Set-BridgePrivatePathMode -Path $journalPath -Mode '666'
            Write-BridgePendingCheckpointFile -JournalPath $journalPath -Stamp 'MISSING' -CheckpointState @($forgedPayload.Data[0])
            Should -Invoke -CommandName Write-Warning -Times 2 -Exactly -Scope It -ParameterFilter { $Message -like '*not privately owned*' }

            $symTarget = Join-Path -Path $LinkDir -ChildPath 'symlink-target.txt'
            $symLink = Join-Path -Path $LinkDir -ChildPath 'symlink-journal.json'
            Set-Content -LiteralPath $symTarget -Value 'x' -Encoding utf8
            $null = New-Item -ItemType SymbolicLink -Path $symLink -Target $symTarget -Force
            Test-BridgeOwnedPrivatePath -Path $symLink | Should -BeFalse

            $missingMeta = Get-BridgeUnixPathMeta -Path (Join-Path -Path $LinkDir -ChildPath 'does-not-exist-stat')
            $missingMeta.OwnerUid | Should -Be -ExpectedValue -1
        }

        $updateUntrusted = @{ OutputFile = $freshSnap; ApiKey = 'a'; PoUserKey = 'u'; PoApiKey = 'k'; Configuration = $cfgUntrusted }
        $null = Update-BridgeStatus @updateUntrusted -WarningAction SilentlyContinue
        Assert-OpenedAlertCount -BridgeName $cfgUntrusted.BridgeNames.poseidonia -Times 1
        Assert-OpenedAlertCount -BridgeName $cfgUntrusted.BridgeNames.isthmia -Times 1
    }

    It -Name 'Rejects missing or foreign-owned pending checkpoint paths and handles absent Unix stat tools cross-platform' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $probeDir = Join-Path -Path $caseDir -ChildPath 'probe-pending'
        $reparseTarget = Join-Path -Path $caseDir -ChildPath 'reparse-target'
        $reparsePath = Join-Path -Path $caseDir -ChildPath 'reparse-link'
        $chmodProbeFile = Join-Path -Path $caseDir -ChildPath 'chmod-probe.txt'
        $journalPath = Join-Path -Path $probeDir -ChildPath 'pending-journal.json'
        $null = New-Item -ItemType Directory -Path $probeDir -Force
        $null = New-Item -ItemType Directory -Path $reparseTarget -Force
        Set-Content -LiteralPath $chmodProbeFile -Value '' -Encoding utf8
        Set-Content -LiteralPath $journalPath -Value '{}' -Encoding utf8
        if ($IsWindows) {
            $null = New-Item -ItemType Junction -Path $reparsePath -Target $reparseTarget -Force
        } else {
            $null = New-Item -ItemType SymbolicLink -Path $reparsePath -Target $reparseTarget -Force
        }
        try {
            $scopeParams = @{
                ProbeDir       = $probeDir
                RootDir        = $caseDir
                ReparsePath    = $reparsePath
                ChmodProbeFile = $chmodProbeFile
                JournalPath    = $journalPath
            }
            InModuleScope -ModuleName BridgeWatcher -Parameters $scopeParams -ScriptBlock {
                Test-BridgeOwnedPrivatePath -Path (Join-Path -Path $RootDir -ChildPath 'nonexistent-checkpoint-path') | Should -BeFalse
                Test-BridgeOwnedPrivatePath -Path $ReparsePath | Should -BeFalse

                $savedIsWin = $script:IsWindowsPlatform
                try {
                    $script:IsWindowsPlatform = $true
                    Mock -CommandName Get-Command -MockWith { throw 'Should not resolve Unix tools on Windows' } -ParameterFilter { $Name -in @('stat', 'id', 'chmod') }
                    Get-BridgeUnixPathMeta -Path $ProbeDir | Should -BeNullOrEmpty
                    Set-BridgePrivatePathMode -Path $ChmodProbeFile -Mode '600'
                    [System.IO.File]::ReadAllText($ChmodProbeFile).Trim() | Should -BeExactly -ExpectedValue ''

                    $script:IsWindowsPlatform = $false
                    Mock -CommandName Get-Command -MockWith { $null } -ParameterFilter { $Name -in @('stat', 'id', 'chmod') }
                    Get-BridgeUnixPathMeta -Path $ProbeDir | Should -BeNullOrEmpty
                    Set-BridgePrivatePathMode -Path $ProbeDir -Mode '700'

                    Mock -CommandName Get-Command -ParameterFilter { $Name -eq 'id' } -MockWith {
                        [pscustomobject]@{ Source = { '1000' } }
                    }
                    Mock -CommandName Get-Command -ParameterFilter { $Name -eq 'stat' } -MockWith {
                        [pscustomobject]@{ Source = { if ($args[0] -eq '-c') { '1000:700' } } }
                    }
                    $gnuMeta = Get-BridgeUnixPathMeta -Path $ProbeDir
                    $gnuMeta.OwnerUid | Should -Be -ExpectedValue 1000
                    $gnuMeta.CurrentUid | Should -Be -ExpectedValue 1000
                    $gnuMeta.Mode | Should -Be -ExpectedValue 0x1C0

                    Mock -CommandName Get-Command -ParameterFilter { $Name -eq 'stat' } -MockWith {
                        [pscustomobject]@{ Source = { if ($args[0] -eq '-f') { '1000:600' } else { '' } } }
                    }
                    $bsdMeta = Get-BridgeUnixPathMeta -Path $ProbeDir
                    $bsdMeta.OwnerUid | Should -Be -ExpectedValue 1000
                    $bsdMeta.Mode | Should -Be -ExpectedValue 0x180

                    Mock -CommandName Get-Command -ParameterFilter { $Name -eq 'stat' } -MockWith {
                        [pscustomobject]@{ Source = { '' } }
                    }
                    $invalidMeta = Get-BridgeUnixPathMeta -Path $ProbeDir
                    $invalidMeta.OwnerUid | Should -Be -ExpectedValue -1
                    $invalidMeta.Mode | Should -Be -ExpectedValue 0x1FF

                    Mock -CommandName Get-Command -ParameterFilter { $Name -eq 'chmod' } -MockWith {
                        [pscustomobject]@{ Source = { param($ModeArg, $PathArg) Set-Content -LiteralPath $PathArg -Value $ModeArg -Encoding utf8 } }
                    }
                    Set-BridgePrivatePathMode -Path $ChmodProbeFile -Mode '600'
                    (Get-Content -LiteralPath $ChmodProbeFile -Raw).Trim() | Should -Be -ExpectedValue '600'
                } finally {
                    $script:IsWindowsPlatform = $savedIsWin
                }

                Mock -CommandName Get-BridgeUnixPathMeta -MockWith { [pscustomobject]@{ OwnerUid = 99999; CurrentUid = 1001; Mode = 0x180 } }
                Test-BridgeOwnedPrivatePath -Path $ProbeDir | Should -BeFalse

                Mock -CommandName Write-Warning -MockWith {}
                Mock -CommandName Test-BridgeOwnedPrivatePath -MockWith { $Path -eq $JournalPath }
                Read-BridgePendingCheckpointFile -JournalPath $JournalPath -CurrentStamp 'MISSING' | Should -BeNullOrEmpty
                Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Ignoring untrusted pending checkpoint*' }

                $beforeWrite = [System.IO.File]::ReadAllText($JournalPath)
                Write-BridgePendingCheckpointFile -JournalPath $JournalPath -Stamp 'MISSING' -CheckpointState @([pscustomobject]@{ GefyraName = 'probe' })
                Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Pending checkpoint directory*not privately owned*' }
                [System.IO.File]::ReadAllText($JournalPath) | Should -BeExactly -ExpectedValue $beforeWrite

                Mock -CommandName Test-BridgeOwnedPrivatePath -MockWith { $true }
                Mock -CommandName Test-BridgeOwnedPrivatePath -ParameterFilter { $Path -eq $JournalPath } -MockWith { $false }
                $beforeWrite = [System.IO.File]::ReadAllText($JournalPath)
                Write-BridgePendingCheckpointFile -JournalPath $JournalPath -Stamp 'MISSING' -CheckpointState @([pscustomobject]@{ GefyraName = 'probe' })
                Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Pending checkpoint file*not privately owned*' }
                [System.IO.File]::ReadAllText($JournalPath) | Should -BeExactly -ExpectedValue $beforeWrite

                $orderProbe = @{ SizeAtChmod = -1 }
                $orderJournal = Join-Path -Path $ProbeDir -ChildPath 'order-check.pending.json'
                Mock -CommandName Set-BridgePrivatePathMode -MockWith {
                    param($Path, $Mode)
                    if ($Mode -eq '600') {
                        $orderProbe.SizeAtChmod = ([System.IO.FileInfo]::new($Path)).Length
                    }
                }
                Write-BridgePendingCheckpointFile -JournalPath $orderJournal -Stamp 'MISSING' -CheckpointState @([pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' })
                $orderProbe.SizeAtChmod | Should -Be -ExpectedValue 0
                Test-Path -LiteralPath $orderJournal | Should -BeTrue
                Remove-Item -LiteralPath $orderJournal -Force -ErrorAction SilentlyContinue
            }
        } finally {
            if (Test-Path -LiteralPath $reparsePath) {
                if ($IsWindows) {
                    [System.IO.Directory]::Delete($reparsePath)
                } else {
                    Remove-Item -LiteralPath $reparsePath -Force
                }
            }
        }
    }

    It -Name 'Persists observation reset via pending checkpoint when final non-notifying snapshot export fails' -Test {
        $caseSnap = Join-Path -Path $TestDrive -ChildPath 'final-export-reset-fail.json'
        $cfgFinal = New-BridgeConfiguration -LogDirectory $TestDrive
        $cfgFinal.Defaults.TimezoneIds = @('Europe/Athens')
        $base = $cfgFinal.Urls.BaseImage.TrimEnd('/')
        $pastTo = '01/01/2020 12:00'

        $seed = @(
            [pscustomobject]@{
                GefyraName   = $cfgFinal.BridgeNames.poseidonia
                GefyraStatus = $cfgFinal.Statuses.ClosedWithSchedule
                ImageUrl     = "$base/image-bridge-open-with-schedule-posidonia.php?1"
                ImageHash    = 'h1'
                To           = $pastTo
                Observation  = [pscustomobject]@{ Status = $cfgFinal.Statuses.Open; ReopeningConfirmed = $false; ConsecutiveOpenCount = 1 }
            },
            [pscustomobject]@{
                GefyraName   = $cfgFinal.BridgeNames.isthmia
                GefyraStatus = $cfgFinal.Statuses.Open
                ImageUrl     = "$base/image-bridge-open-no-schedule.php?1"
                ImageHash    = $null
            }
        )
        ConvertTo-Json -InputObject $seed -Depth 6 | Set-Content -LiteralPath $caseSnap -Encoding utf8BOM

        $script:finalPoll = @{ Phase = 'reset-disk-fail' }
        Mock -ModuleName BridgeWatcher -CommandName Get-BridgeStatus -MockWith {
            if ($script:finalPoll.Phase -eq 'reset-disk-fail') {
                return @(
                    [pscustomobject]@{ GefyraName = $cfgFinal.BridgeNames.poseidonia; GefyraStatus = $cfgFinal.Statuses.ClosedWithSchedule; ImageUrl = "$base/image-bridge-open-with-schedule-posidonia.php?1"; ImageHash = 'h1'; HasScheduleImage = $true; Timestamp = (Get-Date -Format o) },
                    [pscustomobject]@{ GefyraName = $cfgFinal.BridgeNames.isthmia; GefyraStatus = $cfgFinal.Statuses.Open; ImageUrl = "$base/image-bridge-open-no-schedule.php?1"; ImageHash = $null; HasScheduleImage = $false; Timestamp = (Get-Date -Format o) }
                )
            }
            return @(
                [pscustomobject]@{ GefyraName = $cfgFinal.BridgeNames.poseidonia; GefyraStatus = $cfgFinal.Statuses.Open; ImageUrl = "$base/image-bridge-open-no-schedule.php?2"; ImageHash = $null; HasScheduleImage = $false; Timestamp = (Get-Date -Format o) },
                [pscustomobject]@{ GefyraName = $cfgFinal.BridgeNames.isthmia; GefyraStatus = $cfgFinal.Statuses.Open; ImageUrl = "$base/image-bridge-open-no-schedule.php?1"; ImageHash = $null; HasScheduleImage = $false; Timestamp = (Get-Date -Format o) }
            )
        }
        $fault = @{ Armed = $true }
        Register-SingleReplaceFailureMock -FaultState $fault -ErrorMessage 'Final snapshot replace failed'
        $updateFinal = @{ OutputFile = $caseSnap; ApiKey = 'a'; PoUserKey = 'u'; PoApiKey = 'k'; Configuration = $cfgFinal }

        { Update-BridgeStatus @updateFinal } | Should -Throw -ExpectedMessage '*Final snapshot replace failed*'

        InModuleScope -ModuleName BridgeWatcher -ScriptBlock { $script:PendingCheckpointBySnapshot.Clear() }
        $script:finalPoll.Phase = 'single-open'
        $null = Update-BridgeStatus @updateFinal
        Assert-OpenedAlertCount -BridgeName $cfgFinal.BridgeNames.poseidonia -Times 0

        $afterSingleOpen = @(Get-BridgePreviousStatus -InputFile $caseSnap -Configuration $cfgFinal) | Where-Object -Property GefyraName -EQ -Value $cfgFinal.BridgeNames.poseidonia
        $afterSingleOpen.Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 1
    }

    It -Name 'Persists bridge A observation reset before rethrowing bridge B notification failure and falls back to pending checkpoint when export fails' -Test {
        $caseSnap = Join-Path -Path $TestDrive -ChildPath 'obs-reset-on-peer-fail.json'
        $cfgReset = New-BridgeConfiguration -LogDirectory $TestDrive
        $cfgReset.Defaults.TimezoneIds = @('Europe/Athens')
        $base = $cfgReset.Urls.BaseImage.TrimEnd('/')
        $pastTo = '01/01/2020 12:00'

        $seed = @(
            [pscustomobject]@{
                GefyraName   = $cfgReset.BridgeNames.poseidonia
                GefyraStatus = $cfgReset.Statuses.ClosedWithSchedule
                ImageUrl     = "$base/image-bridge-open-with-schedule-posidonia.php?1"
                ImageHash    = 'h1'
                To           = $pastTo
                Observation  = [pscustomobject]@{ Status = $cfgReset.Statuses.Open; ReopeningConfirmed = $false; ConsecutiveOpenCount = 1 }
            },
            [pscustomobject]@{
                GefyraName   = $cfgReset.BridgeNames.isthmia
                GefyraStatus = $cfgReset.Statuses.ClosedForMaintenance
                ImageUrl     = "$base/image-bridge-close-for-maintenance.php?1"
                ImageHash    = $null
            }
        )
        ConvertTo-Json -InputObject $seed -Depth 6 | Set-Content -LiteralPath $caseSnap -Encoding utf8BOM

        $script:peerPoll = @{ Phase = 'reset-and-fail'; FailIsthmia = $true }
        Mock -ModuleName BridgeWatcher -CommandName Get-BridgeStatus -MockWith {
            if ($script:peerPoll.Phase -eq 'reset-and-fail') {
                return @(
                    [pscustomobject]@{ GefyraName = $cfgReset.BridgeNames.poseidonia; GefyraStatus = $cfgReset.Statuses.ClosedWithSchedule; ImageUrl = "$base/image-bridge-open-with-schedule-posidonia.php?1"; ImageHash = 'h1'; HasScheduleImage = $true; Timestamp = (Get-Date -Format o) },
                    [pscustomobject]@{ GefyraName = $cfgReset.BridgeNames.isthmia; GefyraStatus = $cfgReset.Statuses.Open; ImageUrl = "$base/image-bridge-open-no-schedule.php?2"; ImageHash = $null; HasScheduleImage = $false; Timestamp = (Get-Date -Format o) }
                )
            }
            return @(
                [pscustomobject]@{ GefyraName = $cfgReset.BridgeNames.poseidonia; GefyraStatus = $cfgReset.Statuses.Open; ImageUrl = "$base/image-bridge-open-no-schedule.php?3"; ImageHash = $null; HasScheduleImage = $false; Timestamp = (Get-Date -Format o) },
                [pscustomobject]@{ GefyraName = $cfgReset.BridgeNames.isthmia; GefyraStatus = $cfgReset.Statuses.Open; ImageUrl = "$base/image-bridge-open-no-schedule.php?2"; ImageHash = $null; HasScheduleImage = $false; Timestamp = (Get-Date -Format o) }
            )
        }
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {
            param($CurrentState)
            if ($script:peerPoll.FailIsthmia -and $CurrentState[0].GefyraName -eq $cfgReset.BridgeNames.isthmia) {
                throw 'Peer Isthmia delivery failure'
            }
        }

        $updateReset = @{ OutputFile = $caseSnap; ApiKey = 'a'; PoUserKey = 'u'; PoApiKey = 'k'; Configuration = $cfgReset }
        { Update-BridgeStatus @updateReset } | Should -Throw -ExpectedMessage '*Peer Isthmia delivery failure*'

        $afterFail = @(Get-BridgePreviousStatus -InputFile $caseSnap -Configuration $cfgReset)
        $posAfterFail = $afterFail | Where-Object -Property GefyraName -EQ -Value $cfgReset.BridgeNames.poseidonia
        $istAfterFail = $afterFail | Where-Object -Property GefyraName -EQ -Value $cfgReset.BridgeNames.isthmia
        $posAfterFail.PSObject.Properties['Observation'] | Should -BeNullOrEmpty
        $istAfterFail.GefyraStatus | Should -BeExactly -ExpectedValue $cfgReset.Statuses.ClosedForMaintenance

        $script:peerPoll.Phase = 'next-open'
        $script:peerPoll.FailIsthmia = $false
        $null = Update-BridgeStatus @updateReset
        Assert-OpenedAlertCount -BridgeName $cfgReset.BridgeNames.poseidonia -Times 0
        Assert-OpenedAlertCount -BridgeName $cfgReset.BridgeNames.isthmia -Times 2

        $afterFirstOpen = @(Get-BridgePreviousStatus -InputFile $caseSnap -Configuration $cfgReset) | Where-Object -Property GefyraName -EQ -Value $cfgReset.BridgeNames.poseidonia
        $afterFirstOpen.Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 1

        ConvertTo-Json -InputObject $seed -Depth 6 | Set-Content -LiteralPath $caseSnap -Encoding utf8BOM
        $script:peerPoll.Phase = 'reset-and-fail'
        $script:peerPoll.FailIsthmia = $true
        Mock -ModuleName BridgeWatcher -CommandName Export-BridgeStatusJson -MockWith {
            [pscustomobject]@{ Success = $false; ErrorCode = 'JSON_EXPORT_FAILURE'; ErrorMessage = 'Disk full during reset save' }
        }
        { Update-BridgeStatus @updateReset } | Should -Throw -ExpectedMessage '*Peer Isthmia delivery failure*'

        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Snap = $caseSnap; Cfg = $cfgReset } -ScriptBlock {
            $script:PendingCheckpointBySnapshot.Clear()
            $recoveredReset = @(Resolve-BridgePreviousSnapshot -OutputFile $Snap -ResolvedSnapshot $Snap -Configuration $Cfg)
            $posRecovered = $recoveredReset | Where-Object -Property GefyraName -EQ -Value $Cfg.BridgeNames.poseidonia
            $posRecovered.PSObject.Properties['Observation'] | Should -BeNullOrEmpty
            Test-BridgeObservationStateChanged -PreviousState @() -CandidateState @([pscustomobject]@{ GefyraName = $Cfg.BridgeNames.poseidonia; Observation = [pscustomobject]@{ ConsecutiveOpenCount = 1 } }) | Should -BeTrue
            Clear-BridgePendingSnapshot -ResolvedSnapshot $Snap -Configuration $Cfg
        }
    }

    It -Name 'Resets a broken open-observation streak when a new Closed notification fails while preserving Observation when an Opened retry fails' -Test {
        $caseSnap = Join-Path -Path $TestDrive -ChildPath 'failed-closed-resets-obs.json'
        $cfgBreak = New-BridgeConfiguration -LogDirectory $TestDrive
        $cfgBreak.Defaults.TimezoneIds = @('Europe/Athens')
        $base = $cfgBreak.Urls.BaseImage.TrimEnd('/')
        $pastTo = '01/01/2020 12:00'

        $seed = @(
            [pscustomobject]@{
                GefyraName   = $cfgBreak.BridgeNames.poseidonia
                GefyraStatus = $cfgBreak.Statuses.ClosedWithSchedule
                ImageUrl     = "$base/image-bridge-open-with-schedule-posidonia.php?1"
                ImageHash    = 'h1'
                To           = $pastTo
                Observation  = [pscustomobject]@{ Status = $cfgBreak.Statuses.Open; ReopeningConfirmed = $false; ConsecutiveOpenCount = 1 }
            },
            [pscustomobject]@{
                GefyraName   = $cfgBreak.BridgeNames.isthmia
                GefyraStatus = $cfgBreak.Statuses.Open
                ImageUrl     = "$base/image-bridge-open-no-schedule.php?1"
                ImageHash    = $null
            }
        )
        ConvertTo-Json -InputObject $seed -Depth 6 | Set-Content -LiteralPath $caseSnap -Encoding utf8BOM

        $script:streakPoll = @{ Phase = 'changed-schedule-fail' }
        Mock -ModuleName BridgeWatcher -CommandName Get-BridgeStatus -MockWith {
            if ($script:streakPoll.Phase -eq 'changed-schedule-fail') {
                return @(
                    [pscustomobject]@{ GefyraName = $cfgBreak.BridgeNames.poseidonia; GefyraStatus = $cfgBreak.Statuses.ClosedWithSchedule; ImageUrl = "$base/image-bridge-open-with-schedule-posidonia.php?2"; ImageHash = 'h2'; HasScheduleImage = $true; Timestamp = (Get-Date -Format o) },
                    [pscustomobject]@{ GefyraName = $cfgBreak.BridgeNames.isthmia; GefyraStatus = $cfgBreak.Statuses.Open; ImageUrl = "$base/image-bridge-open-no-schedule.php?1"; ImageHash = $null; HasScheduleImage = $false; Timestamp = (Get-Date -Format o) }
                )
            }
            return @(
                [pscustomobject]@{ GefyraName = $cfgBreak.BridgeNames.poseidonia; GefyraStatus = $cfgBreak.Statuses.Open; ImageUrl = "$base/image-bridge-open-no-schedule.php?3"; ImageHash = $null; HasScheduleImage = $false; Timestamp = (Get-Date -Format o) },
                [pscustomobject]@{ GefyraName = $cfgBreak.BridgeNames.isthmia; GefyraStatus = $cfgBreak.Statuses.Open; ImageUrl = "$base/image-bridge-open-no-schedule.php?1"; ImageHash = $null; HasScheduleImage = $false; Timestamp = (Get-Date -Format o) }
            )
        }
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeClosedNotification -MockWith {
            throw 'Closed alert delivery failure'
        }

        $updateBreak = @{ OutputFile = $caseSnap; ApiKey = 'a'; PoUserKey = 'u'; PoApiKey = 'k'; Configuration = $cfgBreak }
        { Update-BridgeStatus @updateBreak } | Should -Throw -ExpectedMessage '*Closed alert delivery failure*'

        $afterFailedClosed = @(Get-BridgePreviousStatus -InputFile $caseSnap -Configuration $cfgBreak) | Where-Object -Property GefyraName -EQ -Value $cfgBreak.BridgeNames.poseidonia
        $afterFailedClosed.ImageHash | Should -BeExactly -ExpectedValue 'h1'
        $afterFailedClosed.PSObject.Properties['Observation'] | Should -BeNullOrEmpty

        $script:streakPoll.Phase = 'single-open'
        $null = Update-BridgeStatus @updateBreak
        Assert-OpenedAlertCount -BridgeName $cfgBreak.BridgeNames.poseidonia -Times 0
        $afterSingleOpen = @(Get-BridgePreviousStatus -InputFile $caseSnap -Configuration $cfgBreak) | Where-Object -Property GefyraName -EQ -Value $cfgBreak.BridgeNames.poseidonia
        $afterSingleOpen.Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 1

        $failOnce = @{ Armed = $true }
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {
            if ($failOnce.Armed) {
                $failOnce.Armed = $false
                throw 'Opened retry delivery failure'
            }
        }
        { Update-BridgeStatus @updateBreak } | Should -Throw -ExpectedMessage '*Opened retry delivery failure*'
        $afterFailedOpen = @(Get-BridgePreviousStatus -InputFile $caseSnap -Configuration $cfgBreak) | Where-Object -Property GefyraName -EQ -Value $cfgBreak.BridgeNames.poseidonia
        $afterFailedOpen.Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 1
    }

    It -Name 'Bounds pending checkpoint path caches at 64 entries and returns null when reading a missing journal file directly' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force
        $cfgCap = New-BridgeConfiguration -LogDirectory $caseDir
        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Dir = $caseDir; Cfg = $cfgCap } -ScriptBlock {
            $script:PendingPathHashByKey.Clear()
            $script:PendingJournalPathByKey.Clear()
            for ($idx = 0; $idx -le 65; $idx++) {
                $snapPath = Join-Path -Path $Dir -ChildPath "snap-$idx.json"
                $jPath = Get-BridgePendingCheckpointPath -ResolvedSnapshot $snapPath -Configuration $Cfg
                $jPath | Should -Match -RegularExpression '\.pending\.json$'
            }
            $script:PendingPathHashByKey.Count | Should -BeLessOrEqual -ExpectedValue 64
            $script:PendingJournalPathByKey.Count | Should -BeLessOrEqual -ExpectedValue 64

            $missingJournal = Join-Path -Path $Dir -ChildPath 'does-not-exist.pending.json'
            (Read-BridgePendingCheckpointFile -JournalPath $missingJournal -CurrentStamp 'MISSING') | Should -BeNullOrEmpty
        }
    }

    It -Name 'Flushes pending journal bytes to disk and retries a single transient IOException on Move-Item' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force
        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Dir = $caseDir } -ScriptBlock {
            $journal = Join-Path -Path $Dir -ChildPath 'retry-move.pending.json'
            $record = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή'; ImageHash = $null }
            $script:JournalMoveAttempts = 0
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Write-Warning -MockWith {}
            Mock -CommandName Move-BridgeFileAtomic -MockWith {
                param($SourcePath, $DestinationPath)
                $script:JournalMoveAttempts++
                if ($script:JournalMoveAttempts -eq 1) {
                    throw [System.IO.IOException]::new('Transient indexer lock on pending journal')
                }
                [System.IO.File]::Move($SourcePath, $DestinationPath, $true)
            }

            Write-BridgePendingCheckpointFile -JournalPath $journal -Stamp 'STAMP_1' -CheckpointState @($record)

            $script:JournalMoveAttempts | Should -Be -ExpectedValue 2
            Should -Invoke -CommandName Write-Warning -Times 0 -Exactly -Scope It
            Test-Path -LiteralPath $journal | Should -BeTrue
            $recovered = @(Read-BridgePendingCheckpointFile -JournalPath $journal -CurrentStamp 'STAMP_1')
            $recovered.Count | Should -Be -ExpectedValue 1
            $recovered[0].GefyraStatus | Should -BeExactly -ExpectedValue 'Ανοιχτή'

            $fnBody = (Get-Item -Path 'Function:Write-BridgePendingCheckpointFile').ScriptBlock.Ast.Extent.Text
            $fnBody | Should -Match -RegularExpression 'Write-BridgeTempFile'
        }
    }

    It -Name 'Rejects single-sided untrusted journal paths, Unix 022 writable modes, and partially malformed checkpoint envelopes' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force
        $journalFile = Join-Path -Path $caseDir -ChildPath 'partial-trust.pending.json'
        Set-Content -LiteralPath $journalFile -Value '{}' -Encoding utf8BOM
        $params = @{ CaseDir = $caseDir; JournalFile = $journalFile }

        InModuleScope -ModuleName BridgeWatcher -Parameters $params -ScriptBlock {
            $expectedParent = [System.IO.Path]::GetDirectoryName($JournalFile)
            Mock -CommandName Write-Warning -MockWith {}
            Mock -CommandName Get-BridgeSnapshotFileStamp -MockWith { throw 'Should not read untrusted journal' }

            Mock -CommandName Test-BridgeOwnedPrivatePath -MockWith { $true }
            Mock -CommandName Test-BridgeOwnedPrivatePath -ParameterFilter { $Path -eq $JournalFile } -MockWith { $false }
            Get-BridgeJournalFileStamp -Path $JournalFile | Should -BeExactly -ExpectedValue 'UNREADABLE'

            Mock -CommandName Test-BridgeOwnedPrivatePath -MockWith { $true }
            Mock -CommandName Test-BridgeOwnedPrivatePath -ParameterFilter { $Path -eq $expectedParent } -MockWith { $false }
            Get-BridgeJournalFileStamp -Path $JournalFile | Should -BeExactly -ExpectedValue 'UNREADABLE'
            Should -Invoke -CommandName Get-BridgeSnapshotFileStamp -Times 0 -Exactly -Scope It
        }
    }

    It -Name 'Rejects Unix 022 group or world-writable modes and partially malformed checkpoint envelopes' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force
        $journalFile = Join-Path -Path $caseDir -ChildPath 'unix-mode-envelope.pending.json'
        Set-Content -LiteralPath $journalFile -Value '{}' -Encoding utf8BOM

        InModuleScope -ModuleName BridgeWatcher -Parameters @{ JournalFile = $journalFile } -ScriptBlock {
            $script:IsWindowsPlatform | Should -Be -ExpectedValue ([bool]$IsWindows)
            Mock -CommandName Get-BridgeUnixPathMeta -MockWith { [pscustomobject]@{ OwnerUid = 1000; CurrentUid = 1000; Mode = 0x192 } }
            Test-BridgeOwnedPrivatePath -Path $JournalFile | Should -BeFalse

            Mock -CommandName Get-BridgeUnixPathMeta -MockWith { [pscustomobject]@{ OwnerUid = 1000; CurrentUid = 1000; Mode = 0x182 } }
            Test-BridgeOwnedPrivatePath -Path $JournalFile | Should -BeFalse

            Mock -CommandName Get-BridgeUnixPathMeta -MockWith { [pscustomobject]@{ OwnerUid = 1000; CurrentUid = 1000; Mode = 0x180 } }
            Test-BridgeOwnedPrivatePath -Path $JournalFile | Should -BeTrue

            Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1' }) -CurrentStamp 'S1' | Should -BeFalse
            Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = $null }) -CurrentStamp 'S1' | Should -BeFalse
            Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Data = @([pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' }) }) -CurrentStamp 'S1' | Should -BeFalse
            Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = @([pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = '   ' }) }) -CurrentStamp 'S1' | Should -BeFalse
            Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = @([pscustomobject]@{ GefyraName = '   '; GefyraStatus = 'Ανοιχτή' }) }) -CurrentStamp 'S1' | Should -BeFalse
            Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = @([pscustomobject]@{ GefyraName = 'Ποσειδωνία' }) }) -CurrentStamp 'S1' | Should -BeFalse
            Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = @([pscustomobject]@{ GefyraStatus = 'Ανοιχτή' }) }) -CurrentStamp 'S1' | Should -BeFalse
            Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = @([pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' }) }) -CurrentStamp 'S1' | Should -BeTrue
        }
    }

    It -Name 'Resolves Configuration.Defaults.PendingCheckpointDirectory and partitions journal path cache when BRIDGEWATCHER_PENDING_DIR is unset' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $customPendingDirA = Join-Path -Path $caseDir -ChildPath 'custom-pending-dir-a'
        $customPendingDirB = Join-Path -Path $caseDir -ChildPath 'custom-pending-dir-b'
        $null = New-Item -ItemType Directory -Path $customPendingDirA -Force
        $null = New-Item -ItemType Directory -Path $customPendingDirB -Force
        $snapPath = Join-Path -Path $caseDir -ChildPath 'cfg-pending-snap.json'
        $cfgWithDirA = New-BridgeConfiguration -LogDirectory $caseDir
        $cfgWithDirA.Defaults | Add-Member -NotePropertyName 'PendingCheckpointDirectory' -NotePropertyValue $customPendingDirA -Force
        $cfgWithDirB = New-BridgeConfiguration -LogDirectory $caseDir
        $cfgWithDirB.Defaults | Add-Member -NotePropertyName 'PendingCheckpointDirectory' -NotePropertyValue $customPendingDirB -Force

        $savedEnv = $env:BRIDGEWATCHER_PENDING_DIR
        try {
            Remove-Item -Path 'Env:BRIDGEWATCHER_PENDING_DIR' -ErrorAction SilentlyContinue
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Snap = $snapPath; CfgA = $cfgWithDirA; CfgB = $cfgWithDirB; ExpectedDirA = $customPendingDirA; ExpectedDirB = $customPendingDirB } -ScriptBlock {
                $script:PendingJournalPathByKey.Clear()
                $resolvedA = Get-BridgePendingCheckpointPath -ResolvedSnapshot $Snap -Configuration $CfgA
                $resolvedB = Get-BridgePendingCheckpointPath -ResolvedSnapshot $Snap -Configuration $CfgB
                [System.IO.Path]::GetDirectoryName($resolvedA) | Should -BeExactly -ExpectedValue ([System.IO.Path]::GetFullPath($ExpectedDirA))
                [System.IO.Path]::GetDirectoryName($resolvedB) | Should -BeExactly -ExpectedValue ([System.IO.Path]::GetFullPath($ExpectedDirB))

                Set-StrictMode -Version Latest
                try {
                    $cfgNoDefaults = [pscustomobject]@{}
                    $cfgNullDefaults = [pscustomobject]@{ Defaults = $null }
                    $cfgEmptyDefaults = [pscustomobject]@{ Defaults = [pscustomobject]@{} }
                    $cfgNullDir = [pscustomobject]@{ Defaults = [pscustomobject]@{ PendingCheckpointDirectory = $null } }
                    (Get-BridgePendingCheckpointPath -ResolvedSnapshot $Snap -Configuration $cfgNoDefaults) | Should -Match -RegularExpression '\.pending\.json$'
                    (Get-BridgePendingCheckpointPath -ResolvedSnapshot $Snap -Configuration $cfgNullDefaults) | Should -Match -RegularExpression '\.pending\.json$'
                    (Get-BridgePendingCheckpointPath -ResolvedSnapshot $Snap -Configuration $cfgEmptyDefaults) | Should -Match -RegularExpression '\.pending\.json$'
                    (Get-BridgePendingCheckpointPath -ResolvedSnapshot $Snap -Configuration $cfgNullDir) | Should -Match -RegularExpression '\.pending\.json$'
                } finally {
                    Set-StrictMode -Off
                }
            }
        } finally {
            if ($null -eq $savedEnv) {
                Remove-Item -Path 'Env:BRIDGEWATCHER_PENDING_DIR' -ErrorAction SilentlyContinue
            } else {
                $env:BRIDGEWATCHER_PENDING_DIR = $savedEnv
            }
        }
    }

    It -Name 'Invokes Clear-BridgePendingSnapshot in Confirm-BridgeSnapshotExport unless PendingClearedByLastExport matches case-sensitively' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $snapA = Join-Path -Path $caseDir -ChildPath 'confirm-a.json'
        $snapB = Join-Path -Path $caseDir -ChildPath 'confirm-b.json'
        $cfgConfirm = New-BridgeConfiguration -LogDirectory $caseDir

        InModuleScope -ModuleName BridgeWatcher -Parameters @{ SnapA = $snapA; SnapB = $snapB; Cfg = $cfgConfirm } -ScriptBlock {
            $savedCleared = $script:PendingClearedByLastExport
            try {
                Mock -CommandName Clear-BridgePendingSnapshot -MockWith {}
                Mock -CommandName Assert-BridgeSnapshotExport -MockWith {}
                $okRes = [pscustomobject]@{ Success = $true }

                $script:PendingClearedByLastExport = $null
                Confirm-BridgeSnapshotExport -ExportResult $okRes -OutputFile $SnapA -ResolvedSnapshot $SnapA -CheckpointState @() -Configuration $Cfg -Cmdlet $null
                Should -Invoke -CommandName Clear-BridgePendingSnapshot -Times 1 -Exactly -Scope It

                $script:PendingClearedByLastExport = $SnapA
                Confirm-BridgeSnapshotExport -ExportResult $okRes -OutputFile $SnapA -ResolvedSnapshot $SnapA -CheckpointState @() -Configuration $Cfg -Cmdlet $null
                Should -Invoke -CommandName Clear-BridgePendingSnapshot -Times 1 -Exactly -Scope It

                $script:PendingClearedByLastExport = $SnapA.ToUpperInvariant()
                Confirm-BridgeSnapshotExport -ExportResult $okRes -OutputFile $SnapA -ResolvedSnapshot $SnapA -CheckpointState @() -Configuration $Cfg -Cmdlet $null
                Should -Invoke -CommandName Clear-BridgePendingSnapshot -Times 2 -Exactly -Scope It

                $script:PendingClearedByLastExport = $SnapB
                Confirm-BridgeSnapshotExport -ExportResult $okRes -OutputFile $SnapA -ResolvedSnapshot $SnapA -CheckpointState @() -Configuration $Cfg -Cmdlet $null
                Should -Invoke -CommandName Clear-BridgePendingSnapshot -Times 3 -Exactly -Scope It
            } finally {
                $script:PendingClearedByLastExport = $savedCleared
            }
        }
    }

    It -Name 'Preserves continuing Observation streaks, avoids redundant journal reads on matching/missing stamps, and enforces exact cache eviction and encoding toggles' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force
        $cfgExtra = New-BridgeConfiguration -LogDirectory $caseDir
        $savedLegacy = $env:IsLegacyPowerShell

        try {
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Dir = $caseDir; Cfg = $cfgExtra } -ScriptBlock {
                $prevWithObs = [pscustomobject]@{
                    GefyraName   = 'Ποσειδωνία'
                    GefyraStatus = $Cfg.Statuses.ClosedWithSchedule
                    Observation  = [pscustomobject]@{ Status = $Cfg.Statuses.Open; ConsecutiveOpenCount = 1 }
                }
                $currWithObs = [pscustomobject]@{
                    GefyraName   = 'Ποσειδωνία'
                    GefyraStatus = $Cfg.Statuses.ClosedWithSchedule
                    Observation  = [pscustomobject]@{ Status = $Cfg.Statuses.Open; ConsecutiveOpenCount = 2 }
                }
                $kept = Resolve-BridgePendingObservationReset -PreviousRecord $prevWithObs -CurrentRecord $currWithObs
                $kept.Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 1

                $snap = Join-Path -Path $Dir -ChildPath 'fast-path-journal.json'
                $key = [System.IO.Path]::GetFullPath($snap)
                $cachedRec = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = $Cfg.Statuses.Open }
                $script:PendingCheckpointBySnapshot[$key] = @{ Stamp = 'P1'; JournalStamp = 'J1'; Data = @($cachedRec) }
                try {
                    Mock -CommandName Get-BridgeSnapshotFileStamp -MockWith { 'P1' }
                    Mock -CommandName Get-BridgeJournalFileStamp -MockWith { 'J1' }
                    Mock -CommandName Read-BridgePendingCheckpointFile -MockWith { throw 'Should not reread matching journal' }
                    $r1 = @(Resolve-BridgePreviousSnapshot -ResolvedSnapshot $snap -PreviousState @() -Configuration $Cfg)
                    $r1.Count | Should -Be -ExpectedValue 1

                    Mock -CommandName Get-BridgeJournalFileStamp -MockWith { 'MISSING' }
                    $r2 = @(Resolve-BridgePreviousSnapshot -ResolvedSnapshot $snap -PreviousState @() -Configuration $Cfg)
                    $r2.Count | Should -Be -ExpectedValue 1
                    Should -Invoke -CommandName Read-BridgePendingCheckpointFile -Times 0 -Exactly -Scope It
                } finally {
                    $null = $script:PendingCheckpointBySnapshot.Remove($key)
                }

                $script:PendingPathHashByKey.Clear()
                $script:PendingJournalPathByKey.Clear()
                for ($i = 0; $i -lt 64; $i++) {
                    $null = Get-BridgePendingCheckpointPath -ResolvedSnapshot (Join-Path -Path $Dir -ChildPath "exact-cap-$i.json") -Configuration $Cfg
                }
                $script:PendingPathHashByKey.Count | Should -Be -ExpectedValue 64
                $script:PendingJournalPathByKey.Count | Should -Be -ExpectedValue 64
                $null = Get-BridgePendingCheckpointPath -ResolvedSnapshot (Join-Path -Path $Dir -ChildPath 'exact-cap-64.json') -Configuration $Cfg
                $script:PendingPathHashByKey.Count | Should -Be -ExpectedValue 1
                $script:PendingJournalPathByKey.Count | Should -Be -ExpectedValue 1

                $script:PendingCheckpointBySnapshot.Clear()
                Mock -CommandName Write-BridgePendingCheckpointFile -MockWith {}
                for ($j = 0; $j -lt 16; $j++) {
                    Save-BridgePendingSnapshot -ResolvedSnapshot (Join-Path -Path $Dir -ChildPath "mem-cap-$j.json") -CheckpointState @($cachedRec) -Configuration $Cfg
                }
                $script:PendingCheckpointBySnapshot.Count | Should -Be -ExpectedValue 16
                Save-BridgePendingSnapshot -ResolvedSnapshot (Join-Path -Path $Dir -ChildPath 'mem-cap-0.json') -CheckpointState @($cachedRec) -Configuration $Cfg
                $script:PendingCheckpointBySnapshot.Count | Should -Be -ExpectedValue 16
                Save-BridgePendingSnapshot -ResolvedSnapshot (Join-Path -Path $Dir -ChildPath 'mem-cap-16.json') -CheckpointState @($cachedRec) -Configuration $Cfg
                $script:PendingCheckpointBySnapshot.Count | Should -Be -ExpectedValue 1
                Clear-BridgePendingSnapshot -ResolvedSnapshot (Join-Path -Path $Dir -ChildPath 'mem-cap-16.json') -Configuration $Cfg
                $script:PendingCheckpointBySnapshot.Count | Should -Be -ExpectedValue 0
                $script:PendingCheckpointBySnapshot.Clear()

                $env:IsLegacyPowerShell = 'true'
                Get-BridgeJournalEncoding | Should -BeExactly -ExpectedValue 'utf8'
                $env:IsLegacyPowerShell = 'false'
                Get-BridgeJournalEncoding | Should -BeExactly -ExpectedValue 'utf8BOM'
                Remove-Item -Path 'Env:IsLegacyPowerShell' -ErrorAction SilentlyContinue
                Get-BridgeJournalEncoding | Should -BeExactly -ExpectedValue 'utf8BOM'

                $savedWin = $script:IsWindowsPlatform
                try {
                    $script:IsWindowsPlatform = $false
                    Mock -CommandName Get-Command -ParameterFilter { $Name -eq 'stat' } -MockWith { [pscustomobject]@{ Source = { '1000:700' } } }
                    Mock -CommandName Get-Command -ParameterFilter { $Name -eq 'id' } -MockWith { $null }
                    Get-BridgeUnixPathMeta -Path $Dir | Should -BeNullOrEmpty
                } finally {
                    $script:IsWindowsPlatform = $savedWin
                }
            }
        } finally {
            if ($null -eq $savedLegacy) {
                Remove-Item -Path 'Env:IsLegacyPowerShell' -ErrorAction SilentlyContinue
            } else {
                $env:IsLegacyPowerShell = $savedLegacy
            }
        }
    }

    It -Name 'Skips Resolve-BridgeDeferredSnapshot when Update-BridgeStatus has no deferred openings' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force
        $snapFile = Join-Path -Path $caseDir -ChildPath 'no-deferred.json'
        $cfgNoDef = New-BridgeConfiguration -LogDirectory $caseDir
        $base = $cfgNoDef.Urls.BaseImage.TrimEnd('/')
        $openState = @(
            [pscustomobject]@{ GefyraName = $cfgNoDef.BridgeNames.poseidonia; GefyraStatus = $cfgNoDef.Statuses.Open; ImageUrl = "$base/image-bridge-open-no-schedule.php?1"; ImageHash = $null },
            [pscustomobject]@{ GefyraName = $cfgNoDef.BridgeNames.isthmia; GefyraStatus = $cfgNoDef.Statuses.Open; ImageUrl = "$base/image-bridge-open-no-schedule.php?1"; ImageHash = $null }
        )
        ConvertTo-Json -InputObject $openState -Depth 5 | Set-Content -LiteralPath $snapFile -Encoding utf8BOM

        Mock -ModuleName BridgeWatcher -CommandName Get-BridgeStatus -MockWith { return $openState }
        Mock -ModuleName BridgeWatcher -CommandName Resolve-BridgeDeferredSnapshot -MockWith { throw 'Should not invoke Resolve-BridgeDeferredSnapshot when DeferredOpenings is empty' }

        $null = Update-BridgeStatus -OutputFile $snapFile -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'k' -Configuration $cfgNoDef
        Should -Invoke -ModuleName BridgeWatcher -CommandName Resolve-BridgeDeferredSnapshot -Times 0 -Exactly -Scope It
    }

    It -Name 'Recovers via overflow journal when primary journal is locked, survives locked primary stamp, validates octal modes, and tightens 0775 dirs' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force
        $cfgCase = New-BridgeConfiguration -LogDirectory $caseDir
        $cfgCase.Defaults.PendingCheckpointDirectory = Join-Path -Path $caseDir -ChildPath 'pending'
        $snap = Join-Path -Path $caseDir -ChildPath 'status.json'
        '[{"GefyraName":"Ποσειδωνία","GefyraStatus":"Κλειστή"}]' | Set-Content -LiteralPath $snap -Encoding utf8

        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Snap = $snap; Cfg = $cfgCase; CaseDir = $caseDir } -ScriptBlock {
            $st1 = @(
                [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' },
                [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' }
            )
            $st2 = @(
                [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' },
                [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' }
            )
            $journal = Get-BridgePendingCheckpointPath -ResolvedSnapshot $Snap -Configuration $Cfg
            $overflow = "$journal.next"
            try {
                Save-BridgePendingSnapshot -ResolvedSnapshot $Snap -CheckpointState $st1 -Configuration $Cfg
                $origMoveFn = (Get-Command -Name Move-BridgeFileAtomic -CommandType Function).ScriptBlock
                try {
                    $script:NcLockedJournal = $journal
                    Set-Item -Path Function:script:Move-BridgeFileAtomic -Value {
                        param([string]$SourcePath, [string]$DestinationPath)
                        if ($DestinationPath -eq $script:NcLockedJournal) {
                            throw [System.IO.IOException]::new('Simulated locked primary journal')
                        }
                        [System.IO.File]::Move($SourcePath, $DestinationPath, $true)
                    }
                    Save-BridgePendingSnapshot -ResolvedSnapshot $Snap -CheckpointState $st2 -Configuration $Cfg
                } finally {
                    Set-Item -Path Function:script:Move-BridgeFileAtomic -Value $origMoveFn
                    Remove-Variable -Name 'NcLockedJournal' -Scope Script -ErrorAction SilentlyContinue
                }
                Test-Path -LiteralPath $overflow | Should -BeTrue

                $script:PendingCheckpointBySnapshot.Clear()
                $reloaded = @(Resolve-BridgePreviousSnapshot -OutputFile $Snap -ResolvedSnapshot $Snap -Configuration $Cfg)
                ($reloaded | Where-Object -Property GefyraName -EQ -Value 'Ισθμία').GefyraStatus | Should -BeExactly -ExpectedValue 'Ανοιχτή'
                Test-Path -LiteralPath $journal | Should -BeFalse

                Save-BridgePendingSnapshot -ResolvedSnapshot $Snap -CheckpointState $st2 -Configuration $Cfg
                Test-Path -LiteralPath $journal | Should -BeTrue
                Test-Path -LiteralPath $overflow | Should -BeFalse

                Mock -CommandName Write-Warning -MockWith {}
                $origStampFn = (Get-Command -Name Get-BridgeSnapshotFileStamp -CommandType Function).ScriptBlock
                try {
                    $script:NcLockedSnap = $Snap
                    Set-Item -Path Function:script:Get-BridgeSnapshotFileStamp -Value {
                        param([string]$Path)
                        if ($Path -eq $script:NcLockedSnap) {
                            throw [System.IO.IOException]::new('Simulated locked primary snapshot')
                        }
                        & $origStampFn -Path $Path
                    }.GetNewClosure()
                    $script:PendingCheckpointBySnapshot.Clear()
                    { Save-BridgePendingSnapshot -ResolvedSnapshot $Snap -CheckpointState $st2 -Configuration $Cfg } | Should -Not -Throw
                    $script:PendingCheckpointBySnapshot.ContainsKey([System.IO.Path]::GetFullPath($Snap)) | Should -BeTrue
                } finally {
                    Set-Item -Path Function:script:Get-BridgeSnapshotFileStamp -Value $origStampFn
                    Remove-Variable -Name 'NcLockedSnap' -Scope Script -ErrorAction SilentlyContinue
                }

                Set-Content -LiteralPath $overflow -Value '{}' -Encoding utf8
                Mock -CommandName Move-BridgeFileAtomic -MockWith { throw [System.IO.IOException]::new('Primary locked') }
                Mock -CommandName Test-BridgeOwnedPrivatePath -MockWith { $true }
                Mock -CommandName Test-BridgeOwnedPrivatePath -ParameterFilter { $Path -eq $overflow } -MockWith { $false }
                Write-BridgePendingCheckpointFile -JournalPath $journal -Stamp 'S1' -CheckpointState $st2
                Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*overflow file*not privately owned*' }
            } finally {
                Clear-BridgePendingSnapshot -ResolvedSnapshot $Snap -Configuration $Cfg
            }
        }
    }

    It -Name 'Handles delete-TOCTOU in Test-BridgeOwnedPrivatePath, validates stat octal modes, and tightens owned 0775 directories' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force
        $snap = Join-Path -Path $caseDir -ChildPath 'toctou.json'
        '[]' | Set-Content -LiteralPath $snap -Encoding utf8

        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Snap = $snap; CaseDir = $caseDir } -ScriptBlock {
            Mock -CommandName Get-BridgeFileAttribute -MockWith { throw [System.IO.FileNotFoundException]::new('Deleted mid-check') }
            Test-BridgeOwnedPrivatePath -Path $Snap | Should -BeFalse

            $savedIsWin = $script:IsWindowsPlatform
            try {
                $script:IsWindowsPlatform = $false
                Mock -CommandName Get-Command -ParameterFilter { $Name -eq 'id' } -MockWith { [pscustomobject]@{ Source = { '99' } } }
                Mock -CommandName Get-Command -ParameterFilter { $Name -eq 'stat' } -MockWith { [pscustomobject]@{ Source = { '99:' } } }
                $badOctal = Get-BridgeUnixPathMeta -Path $CaseDir
                $badOctal.OwnerUid | Should -Be -ExpectedValue -1
                $badOctal.Mode | Should -Be -ExpectedValue 0x1FF

                $mountDir = Join-Path -Path $CaseDir -ChildPath 'unraid-0775'
                $null = New-Item -ItemType Directory -Path $mountDir -Force
                $script:ChmodCalled = $false
                Mock -CommandName Get-BridgeUnixPathMeta -MockWith {
                    if ($script:ChmodCalled) {
                        return [pscustomobject]@{ OwnerUid = 99; CurrentUid = 99; Mode = 0x1C0 }
                    }
                    return [pscustomobject]@{ OwnerUid = 99; CurrentUid = 99; Mode = 0x1FD }
                }
                Mock -CommandName Set-BridgePrivatePathMode -MockWith {
                    param($Path, $Mode)
                    if ($Path -eq $mountDir -and $Mode -eq '700') {
                        $script:ChmodCalled = $true
                    }
                }
                Mock -CommandName Get-BridgeFileAttribute -MockWith { [System.IO.FileAttributes]::Directory }
                { Initialize-BridgeJournalDirectory -ParentDir $mountDir } | Should -Not -Throw
                $script:ChmodCalled | Should -BeTrue
            } finally {
                $script:IsWindowsPlatform = $savedIsWin
            }
        }
    }

    It -Name 'Enforces LiteralPath journal safety, SHA-256 disposal, cache key casing, and case-insensitive alert sets' -Test {
        $bracketDir = Join-Path -Path $TestDrive -ChildPath 'chk[1]'
        $null = New-Item -ItemType Directory -Path $bracketDir -Force
        $bJournal = Join-Path -Path $bracketDir -ChildPath 'j[1].pending.json'
        $bOverflow = "$bJournal.next"

        InModuleScope -ModuleName BridgeWatcher -Parameters @{ BDir = $bracketDir; BJournal = $bJournal; BOverflow = $bOverflow } -ScriptBlock {
            Mock -CommandName Write-Warning -MockWith {}

            $h1 = Get-BridgePendingPathHashHex -NormalizedKey 'CaseHashKeyA'
            $h2 = Get-BridgePendingPathHashHex -NormalizedKey 'casehashkeya'
            ($h1 -is [string]) | Should -BeTrue
            $h1 | Should -Match -RegularExpression '^[0-9A-F]{64}$'
            $h1 | Should -Not -BeExactly -ExpectedValue $h2

            $cfgA = New-BridgeConfiguration -LogDirectory $BDir
            $cfgA.Defaults.PendingCheckpointDirectory = Join-Path -Path $BDir -ChildPath 'SubDir'
            $cfgB = New-BridgeConfiguration -LogDirectory $BDir
            $cfgB.Defaults.PendingCheckpointDirectory = Join-Path -Path $BDir -ChildPath 'subdir'
            $p1 = Get-BridgePendingCheckpointPath -ResolvedSnapshot (Join-Path -Path $BDir -ChildPath 'snap.json') -Configuration $cfgA
            $p2 = Get-BridgePendingCheckpointPath -ResolvedSnapshot (Join-Path -Path $BDir -ChildPath 'snap.json') -Configuration $cfgB
            ($p1 -cne $p2) | Should -BeTrue

            if ($script:IsWindowsPlatform) {
                $snapUpper = Join-Path -Path $BDir -ChildPath 'CaseSnap.json'
                $snapLower = Join-Path -Path $BDir -ChildPath 'casesnap.json'
                Save-BridgePendingSnapshot -ResolvedSnapshot $snapUpper -CheckpointState @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' }) -Configuration $cfgA
                $script:PendingCheckpointBySnapshot.ContainsKey([System.IO.Path]::GetFullPath($snapLower)) | Should -BeTrue
                Clear-BridgePendingSnapshot -ResolvedSnapshot $snapLower -Configuration $cfgA
                $script:PendingCheckpointBySnapshot.ContainsKey([System.IO.Path]::GetFullPath($snapUpper)) | Should -BeFalse
            }

            [System.IO.File]::WriteAllText($BJournal, '{}')
            [System.IO.File]::WriteAllText($BOverflow, '{}')
            Remove-BridgePendingCheckpointFile -JournalPath $BJournal
            [System.IO.File]::Exists($BJournal) | Should -BeFalse
            [System.IO.File]::Exists($BOverflow) | Should -BeFalse

            [System.IO.File]::WriteAllText($BOverflow, '{"old":1}')
            $bTmp = "$BJournal.move.tmp"
            [System.IO.File]::WriteAllText($bTmp, '{"Stamp":"S1","Data":[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]}')
            Move-BridgePendingJournalFile -TempPath $bTmp -JournalPath $BJournal
            [System.IO.File]::Exists($BOverflow) | Should -BeFalse
            [System.IO.File]::Exists($BJournal) | Should -BeTrue

            [System.IO.File]::WriteAllText($BOverflow, '{"Stamp":"S1","Data":[{"GefyraName":"Ποσειδωνία","GefyraStatus":"Ανοιχτή"}]}')
            $readFromOverflow = @(Read-BridgePendingCheckpointFile -JournalPath $BJournal -CurrentStamp 'S1')
            $readFromOverflow.Count | Should -Be -ExpectedValue 1
            $readFromOverflow[0].GefyraName | Should -BeExactly -ExpectedValue 'Ποσειδωνία'
            [System.IO.File]::Exists($BJournal) | Should -BeFalse
            Remove-BridgePendingCheckpointFile -JournalPath $BJournal

            Mock -CommandName Move-BridgePendingJournalFile -MockWith { throw [System.IO.IOException]::new('move fail') }
            Write-BridgePendingCheckpointFile -JournalPath $BJournal -Stamp 'S1' -CheckpointState @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' })
            @(Get-ChildItem -LiteralPath $BDir -Filter 'j[1].pending.json.*.tmp').Count | Should -Be -ExpectedValue 0

            $prevAlert = @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' })
            $currAlert = @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' })
            $diffEvt = @([pscustomobject]@{ StateInfo = @([pscustomobject]@{ GefyraName = 'Ισθμία' }) })
            $resNotified = @(Resolve-BridgeAlertSnapshot -PreviousState $prevAlert -CurrentState $currAlert -DiffEvents $diffEvt -NotifiedBridgeNames @('ισθμία'))
            $resNotified[0].GefyraStatus | Should -BeExactly -ExpectedValue 'Ανοιχτή'

            $prevLower = @([pscustomobject]@{ GefyraName = 'ισθμία'; GefyraStatus = 'Κλειστή' })
            $currLower = @([pscustomobject]@{ GefyraName = 'ισθμία'; GefyraStatus = 'Ανοιχτή' })
            $diffUpper = @([pscustomobject]@{ StateInfo = @([pscustomobject]@{ GefyraName = 'ΙΣΘΜΊΑ' }) })
            $resPending = @(Resolve-BridgeAlertSnapshot -PreviousState $prevLower -CurrentState $currLower -DiffEvents $diffUpper -NotifiedBridgeNames @())
            $resPending[0].GefyraStatus | Should -BeExactly -ExpectedValue 'Κλειστή'
        }
    }

    It -Name 'Enforces ErrorAction Stop on Get-Content in Read-BridgePendingCheckpointFile under Continue preference' -Test {
        $eapDir = Join-Path -Path $TestDrive -ChildPath 'chk-eap-gc'
        $null = New-Item -ItemType Directory -Path $eapDir -Force
        $j1 = Join-Path -Path $eapDir -ChildPath 'j1.pending.json'
        $validJson = '{"Stamp":"S1","Data":[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]}'
        [System.IO.File]::WriteAllText($j1, $validJson)

        InModuleScope -ModuleName BridgeWatcher -Parameters @{ J1 = $j1 } -ScriptBlock {
            $prevEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                Mock -CommandName Get-Content -MockWith {
                    Write-Error -Message 'gc non-term' -ErrorAction ([string]$PesterBoundParameters['ErrorAction'])
                    return '{"Stamp":"S1","Data":[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]}'
                }
                Read-BridgePendingCheckpointFile -JournalPath $J1 -CurrentStamp 'S1' | Should -BeNullOrEmpty
                [System.IO.File]::Exists($J1) | Should -BeFalse
            } finally {
                $ErrorActionPreference = $prevEap
            }
        }
    }

    It -Name 'Enforces ErrorAction Stop on ConvertFrom-Json in Read-BridgePendingCheckpointFile under Continue preference' -Test {
        $eapDir = Join-Path -Path $TestDrive -ChildPath 'chk-eap-cfj'
        $null = New-Item -ItemType Directory -Path $eapDir -Force
        $j2 = Join-Path -Path $eapDir -ChildPath 'j2.pending.json'
        $validJson = '{"Stamp":"S1","Data":[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]}'
        [System.IO.File]::WriteAllText($j2, $validJson)

        InModuleScope -ModuleName BridgeWatcher -Parameters @{ J2 = $j2 } -ScriptBlock {
            $prevEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                Mock -CommandName ConvertFrom-Json -MockWith {
                    Write-Error -Message 'cfj non-term' -ErrorAction ([string]$PesterBoundParameters['ErrorAction'])
                    return [pscustomobject]@{ Stamp = 'S1'; Data = @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' }) }
                }
                Read-BridgePendingCheckpointFile -JournalPath $J2 -CurrentStamp 'S1' | Should -BeNullOrEmpty
                [System.IO.File]::Exists($J2) | Should -BeFalse
            } finally {
                $ErrorActionPreference = $prevEap
            }
        }
    }
}
