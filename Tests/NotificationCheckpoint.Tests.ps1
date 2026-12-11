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
                Save-BridgePendingSnapshot -ResolvedSnapshot $lower -CheckpointState @([pscustomobject]@{ GefyraName = 'Lower' })
                @(Resolve-BridgePreviousSnapshot -OutputFile $upper -ResolvedSnapshot $upper -Configuration $Cfg).Count | Should -Be -ExpectedValue 0

                Save-BridgePendingSnapshot -ResolvedSnapshot $upper -CheckpointState @([pscustomobject]@{ GefyraName = 'Upper' })
                (Resolve-BridgePreviousSnapshot -OutputFile $lower -ResolvedSnapshot $lower -Configuration $Cfg).GefyraName | Should -Be -ExpectedValue 'Lower'
                (Resolve-BridgePreviousSnapshot -OutputFile $upper -ResolvedSnapshot $upper -Configuration $Cfg).GefyraName | Should -Be -ExpectedValue 'Upper'

                Clear-BridgePendingSnapshot -ResolvedSnapshot $upper
                @(Resolve-BridgePreviousSnapshot -OutputFile $upper -ResolvedSnapshot $upper -Configuration $Cfg).Count | Should -Be -ExpectedValue 0
                (Resolve-BridgePreviousSnapshot -OutputFile $lower -ResolvedSnapshot $lower -Configuration $Cfg).GefyraName | Should -Be -ExpectedValue 'Lower'
            } finally {
                Clear-BridgePendingSnapshot -ResolvedSnapshot $lower
                Clear-BridgePendingSnapshot -ResolvedSnapshot $upper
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
            $journal = Get-BridgePendingCheckpointPath -ResolvedSnapshot $snap
            try {
                $recordNoHash = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = $Cfg.Statuses.Open }
                Save-BridgePendingSnapshot -ResolvedSnapshot $snap -CheckpointState @($recordNoHash)
                $script:PendingCheckpointBySnapshot.Clear()

                $recovered = @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg)
                $recovered.Count | Should -Be -ExpectedValue 1
                $recovered[0].GefyraStatus | Should -BeExactly -ExpectedValue $Cfg.Statuses.Open
                ($recovered[0].PSObject.Properties.Name -contains 'ImageHash') | Should -BeTrue
                $recovered[0].ImageHash | Should -BeNullOrEmpty

                $script:PendingCheckpointBySnapshot.Clear()
                Set-Content -LiteralPath $journal -Value '{invalid json' -Encoding utf8BOM
                @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg).Count | Should -Be -ExpectedValue 0
                Test-Path -LiteralPath $journal | Should -BeFalse

                Write-BridgePendingCheckpointFile -JournalPath $journal -Stamp 'STALE_STAMP' -CheckpointState @($recordNoHash)
                @(Resolve-BridgePreviousSnapshot -OutputFile $snap -ResolvedSnapshot $snap -Configuration $Cfg).Count | Should -Be -ExpectedValue 0
                Test-Path -LiteralPath $journal | Should -BeFalse

                Mock -CommandName Move-Item -MockWith { throw [System.IO.IOException]::new('Temp journal move blocked') }
                Mock -CommandName Write-Warning -MockWith {}
                Write-BridgePendingCheckpointFile -JournalPath $journal -Stamp 'MISSING' -CheckpointState @($recordNoHash)
                Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Temp journal move blocked*' }
            } finally {
                Clear-BridgePendingSnapshot -ResolvedSnapshot $snap
            }
        }
    }
}
