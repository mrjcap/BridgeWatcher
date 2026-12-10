BeforeAll -Scriptblock {
    Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force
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
        $script:FailReplace = $true
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeFileReplace -MockWith {
            if ($script:FailReplace) {
                $script:FailReplace = $false
                throw [System.IO.IOException]::new('Transient disk error on Poseidonia checkpoint')
            }
            [System.IO.File]::Replace($SourcePath, $DestinationPath, $BackupPath)
        }

        { Update-BridgeStatus @script:Update } | Should -Throw -ExpectedMessage '*Transient disk error*'
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 1 -Exactly -Scope It -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.poseidonia
        }
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 0 -Exactly -Scope It -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.isthmia
        }

        $null = Update-BridgeStatus @script:Update
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 1 -Exactly -Scope It -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.poseidonia
        }
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 1 -Exactly -Scope It -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.isthmia
        }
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
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 1 -Exactly -Scope It -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.poseidonia
        }
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 1 -Exactly -Scope It -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.isthmia
        }
    }

    It -Name 'Discards a stale pending checkpoint when the snapshot file changes externally and bounds cache entries' -Test {
        $script:FailOnce = $true
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeFileReplace -MockWith {
            if ($script:FailOnce) {
                $script:FailOnce = $false
                throw [System.IO.IOException]::new('Simulated disk error')
            }
            [System.IO.File]::Replace($SourcePath, $DestinationPath, $BackupPath)
        }
        { Update-BridgeStatus @script:Update } | Should -Throw -ExpectedMessage '*Simulated disk error*'

        Remove-Item -LiteralPath $script:OutputFile -Confirm:$false
        $null = Update-BridgeStatus @script:Update
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 2 -Exactly -Scope It -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.poseidonia
        }

        $prevSeed = @(Get-BridgePreviousStatus -InputFile $script:OutputFile -Configuration $script:Config)
        $prevSeed[0].GefyraStatus = $script:Config.Statuses.ClosedForMaintenance
        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Prev = $prevSeed; Out = $script:OutputFile; Cfg = $script:Config } -ScriptBlock {
            $null = Export-BridgeStatusJson -Data $Prev -Path $Out -Configuration $Cfg -Confirm:$false
        }
        $script:FailOnce = $true
        { Update-BridgeStatus @script:Update } | Should -Throw -ExpectedMessage '*Simulated disk error*'
        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Prev = $prevSeed; Out = $script:OutputFile; Cfg = $script:Config } -ScriptBlock {
            $null = Export-BridgeStatusJson -Data $Prev -Path $Out -Configuration $Cfg -Confirm:$false
        }
        $null = Update-BridgeStatus @script:Update
        Should -Invoke -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -Times 4 -Exactly -Scope It -ParameterFilter {
            $CurrentState[0].GefyraName -eq $script:Config.BridgeNames.poseidonia
        }

        InModuleScope -ModuleName BridgeWatcher -Parameters @{ Dir = $TestDrive } -ScriptBlock {
            $script:PendingCheckpointBySnapshot.Clear()
            $dummy = @([pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' })
            foreach ($i in 1..17) {
                $p = Join-Path -Path $Dir -ChildPath "cap-$i.json"
                Save-BridgePendingSnapshot -ResolvedSnapshot $p -CheckpointState $dummy
            }
            $script:PendingCheckpointBySnapshot.Count | Should -Be -ExpectedValue 1
            $script:PendingCheckpointBySnapshot.Clear()
        }
    }
}
