Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force
. "$PSScriptRoot/TestHelper.ps1"

InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
    Describe -Name 'Update-BridgeStatus' -Fixture {
        BeforeAll -Scriptblock {
            $script:Config = New-BridgeConfiguration

            <#
            .SYNOPSIS
            Initializes mocks for two-bridge partial alert tests.

            .DESCRIPTION
            Sets up previous and current bridge entries for tests that exercise partial notification delivery.

            .PARAMETER PreviousEntries
            The bridge entries in the previous snapshot.

            .PARAMETER ExtraCurrentEntries
            Additional entries to include in the current snapshot.
            #>
            function script:Initialize-TwoBridgeDiffMock {
                param(
                    [object[]]$PreviousEntries = @(),
                    [object[]]$ExtraCurrentEntries = @()
                )
                $b1 = [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Κλειστή για συντήρηση'; Timestamp = '2025-04-25T10:00:00' }
                $b2 = [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-04-25T10:00:00' }
                $hasPrevious = $PreviousEntries.Count -gt 0
                Mock -CommandName Test-Path -MockWith { return $hasPrevious }.GetNewClosure()
                if ($hasPrevious) {
                    Mock -CommandName Get-BridgePreviousStatus -MockWith { return $PreviousEntries }.GetNewClosure()
                }
                $allCurrent = @($ExtraCurrentEntries) + @($b1, $b2)
                Mock -CommandName Get-BridgeStatus -MockWith { return $allCurrent }.GetNewClosure()
                Mock -CommandName Invoke-BridgeStatusComparison -MockWith {
                    return @(
                        [PSCustomObject]@{ BridgeName = 'Ποσειδωνία'; Type = 'Closed'; StateInfo = @($b1) },
                        [PSCustomObject]@{ BridgeName = 'Ισθμία'; Type = 'Opened'; StateInfo = @($b2) }
                    )
                }.GetNewClosure()
                $script:capturedExports = @()
                Mock -CommandName Export-BridgeStatusJson -MockWith {
                    $script:capturedExports += , @($Data)
                    return New-BridgeResult -Success $true
                }
                Mock -CommandName Write-BridgeLog -MockWith { }
            }
        }

        It -Name 'Εκτελεί όλες τις βασικές λειτουργίες χωρίς σφάλμα' -Test {
            $jsonFile = 'TestDrive:\bridge_status_test.json'
            Mock -CommandName Get-BridgePreviousStatus -MockWith {
                return @(
                    [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' },
                    [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' }
                )
            } -ParameterFilter { $InputFile -eq $jsonFile }
            Mock -CommandName Get-BridgeStatus -MockWith {
                return @(
                    [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' },
                    [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' }
                )
            }
            Mock -CommandName Invoke-BridgeStatusComparison -MockWith {}
            Mock -CommandName Export-BridgeStatusJson -MockWith {
                New-BridgeResult -Success $true
            }
            Mock -CommandName Write-Verbose -MockWith {}

            {
                Update-BridgeStatus -Configuration $script:Config -OutputFile $jsonFile -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'k'
            } | Should -Not -Throw
        }

        It -Name 'Πρέπει να καλούνται Get-BridgePreviousStatus και Get-BridgeStatus με τα σωστά parameters όταν το αρχείο υπάρχει' -Test {
            $jsonFile = 'TestDrive:\bridge_status_test_exists.json'

            Set-Content -Path $jsonFile -Value '[]'

            Mock -CommandName Get-BridgePreviousStatus -MockWith {
                return @(
                    [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή'; From = '00:00'; ImageHash = 'abc' }
                )
            }
            Mock -CommandName Get-BridgeStatus -MockWith {
                return @(
                    [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' }
                )
            }
            Mock -CommandName Invoke-BridgeStatusComparison -MockWith {
                return @(
                    [PSCustomObject]@{ Type = 'Closed'; StateInfo = @{ GefyraName = 'Ποσειδωνία' } },
                    [PSCustomObject]@{ Type = 'Opened'; StateInfo = @{ GefyraName = 'Ισθμία' } }
                )
            }
            Mock -CommandName Export-BridgeStatusJson -MockWith {
                New-BridgeResult -Success $true
            }
            Mock -CommandName Write-Verbose -MockWith {}
            Mock -CommandName Invoke-BridgeClosedNotification -MockWith {}
            Mock -CommandName Invoke-BridgeOpenedNotification -MockWith {}

            $updateBridgeStatusSplat = @{
                OutputFile    = $jsonFile
                ApiKey        = 'dummyApiKey'
                PoUserKey     = 'dummyPoUserKey'
                PoApiKey      = 'dummyPoApiKey'
                Configuration = $script:Config
            }
            { Update-BridgeStatus @updateBridgeStatusSplat } | Should -Not -Throw

            Should -Invoke -CommandName Get-BridgeStatus -Times 1 -Exactly -Scope It
            Should -Invoke -CommandName Invoke-BridgeStatusComparison -Times 1 -Exactly -Scope It
            Should -Invoke -CommandName Invoke-BridgeClosedNotification -Times 1 -Exactly -Scope It
            Should -Invoke -CommandName Invoke-BridgeOpenedNotification -Times 1 -Exactly -Scope It
        }

        It -Name 'Εκτελείται σωστά με -WhatIf και δεν καλεί Invoke/Export' -Test {
            $missingParent = Join-Path -Path $TestDrive -ChildPath "whatif-missing-$([guid]::NewGuid().ToString('N'))"
            $jsonFile = Join-Path -Path $missingParent -ChildPath 'bridge_status_whatif.json'
            $expectedPreview = @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' })

            Mock -CommandName Get-BridgePreviousStatus -MockWith { return @() }
            Mock -CommandName Get-BridgeStatus -MockWith { return $expectedPreview }.GetNewClosure()
            Mock -CommandName Invoke-BridgeStatusComparison -MockWith {}
            Mock -CommandName Export-BridgeStatusJson -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Wait-BridgePathLock -MockWith { throw 'Should not lock during WhatIf' }

            $preview = @(Update-BridgeStatus -Configuration $script:Config -OutputFile $jsonFile -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'k' -WhatIf)

            $preview.Count | Should -Be -ExpectedValue 1
            $preview[0].GefyraName | Should -Be -ExpectedValue 'Ισθμία'
            Test-Path -LiteralPath $missingParent | Should -BeFalse
            Should -Not -Invoke -CommandName Wait-BridgePathLock -Scope It
            Should -Not -Invoke -CommandName Invoke-BridgeStatusComparison -Scope It
            Should -Not -Invoke -CommandName Export-BridgeStatusJson -Scope It
            Should -Not -Invoke -CommandName Write-BridgeLog -Scope It
        }

        It -Name 'Creates a missing snapshot parent directory before acquiring the path lock on normal runs' -Test {
            $missingParent = Join-Path -Path $TestDrive -ChildPath "normal-missing-$([guid]::NewGuid().ToString('N'))"
            $jsonFile = Join-Path -Path $missingParent -ChildPath 'bridge_status.json'
            $lockCheck = @{ ParentExisted = $false }

            Mock -CommandName Wait-BridgePathLock -MockWith {
                $lockCheck.ParentExisted = Test-Path -LiteralPath $missingParent
                return $null
            }.GetNewClosure()
            Mock -CommandName Get-BridgeStatus -MockWith { return @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' }) }
            Mock -CommandName Invoke-BridgeStatusComparison -MockWith { return @() }
            Mock -CommandName Export-BridgeStatusJson -MockWith { return New-BridgeResult -Success $true }
            Mock -CommandName Write-BridgeLog -MockWith {}

            $null = Update-BridgeStatus -Configuration $script:Config -OutputFile $jsonFile -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'k'

            $lockCheck.ParentExisted | Should -BeTrue
            Should -Invoke -CommandName Wait-BridgePathLock -Times 1 -Exactly -Scope It
        }

        It -Name 'Ρίχνει terminating error όταν η Export-BridgeStatusJson επιστρέφει Success = $false' -Test {
            $jsonFile = 'TestDrive:\bridge_status_export_fail.json'

            if (Test-Path -Path $jsonFile) { Remove-Item -Path $jsonFile -Force }
            Mock -CommandName Get-BridgeStatus -MockWith { return @([PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' }) }
            Mock -CommandName Invoke-BridgeStatusComparison -MockWith { return @() }
            Mock -CommandName Export-BridgeStatusJson -MockWith {
                return New-BridgeResult -Success $false -ErrorMessage 'Disk full' -ErrorCode 'JSON_EXPORT_FAILURE'
            }
            Mock -CommandName Write-BridgeLog -MockWith {}

            {
                Update-BridgeStatus -Configuration $script:Config -OutputFile $jsonFile -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'k'
            } | Should -Throw -ExpectedMessage '*Disk full*'
        }

        It -Name 'Αποθηκεύει μόνο την επιτυχημένη γέφυρα σε cold start όταν αποτυγχάνει η δεύτερη ειδοποίηση και επαναρίχνει το σφάλμα' -Test {
            Initialize-TwoBridgeDiffMock
            Mock -CommandName Invoke-BridgeClosedNotification -MockWith { }
            Mock -CommandName Invoke-BridgeOpenedNotification -MockWith { throw 'Bridge 2 Pushover timeout' }

            {
                Update-BridgeStatus -Configuration $script:Config -OutputFile 'TestDrive:\bridge_status_cold_partial.json' -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'k'
            } | Should -Throw -ExpectedMessage '*Bridge 2 Pushover timeout*'

            Should -Invoke -CommandName Export-BridgeStatusJson -Times 1 -Exactly -Scope It
            $saved = @($script:capturedExports[0])
            $saved.Count | Should -Be -ExpectedValue 1
            $saved[0].GefyraName | Should -Be -ExpectedValue 'Ποσειδωνία'
            $saved[0].GefyraStatus | Should -Be -ExpectedValue 'Κλειστή για συντήρηση'
        }

        It -Name 'Αποθηκεύει τη νέα κατάσταση της πρώτης γέφυρας, τις αμετάβλητες και την προηγούμενη της αποτυχημένης όταν υπάρχει ιστορικό' -Test {
            $prevEntries = @(
                [PSCustomObject]@{ GefyraName = 'Κόρινθος'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-04-25T09:55:00' },
                [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-04-25T09:55:00' },
                [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; Timestamp = '2025-04-25T09:55:00'; From = '10:00' }
            )
            $unchangedCurrent = @([PSCustomObject]@{ GefyraName = 'Κόρινθος'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-04-25T10:00:00' })
            Initialize-TwoBridgeDiffMock -PreviousEntries $prevEntries -ExtraCurrentEntries $unchangedCurrent
            Mock -CommandName Invoke-BridgeClosedNotification -MockWith { }
            Mock -CommandName Invoke-BridgeOpenedNotification -MockWith { throw 'Bridge 2 Pushover HTTP 503' }

            {
                Update-BridgeStatus -Configuration $script:Config -OutputFile 'TestDrive:\bridge_status_warm_partial.json' -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'k'
            } | Should -Throw -ExpectedMessage '*Bridge 2 Pushover HTTP 503*'

            Should -Invoke -CommandName Export-BridgeStatusJson -Times 1 -Exactly -Scope It
            $saved = @($script:capturedExports[0])
            $saved.Count | Should -Be -ExpectedValue 3
            ($saved | Where-Object -FilterScript { $_.GefyraName -eq 'Κόρινθος' }).Timestamp | Should -Be -ExpectedValue '2025-04-25T10:00:00'
            ($saved | Where-Object -FilterScript { $_.GefyraName -eq 'Ποσειδωνία' }).GefyraStatus | Should -Be -ExpectedValue 'Κλειστή για συντήρηση'
            $isthmiaSaved = $saved | Where-Object -FilterScript { $_.GefyraName -eq 'Ισθμία' }
            $isthmiaSaved.GefyraStatus | Should -Be -ExpectedValue 'Κλειστή με πρόγραμμα'
            $isthmiaSaved.From | Should -Be -ExpectedValue '10:00'
        }

        It -Name 'Δεν καλεί Export-BridgeStatusJson όταν αποτύχουν όλες οι ειδοποιήσεις αλλαγών' -Test {
            Initialize-TwoBridgeDiffMock
            Mock -CommandName Invoke-BridgeClosedNotification -MockWith { throw 'First bridge notification failed' }
            Mock -CommandName Invoke-BridgeOpenedNotification -MockWith { throw 'Second bridge notification failed' }

            {
                Update-BridgeStatus -Configuration $script:Config -OutputFile 'TestDrive:\bridge_status_first_fail.json' -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'k'
            } | Should -Throw -ExpectedMessage '*First bridge notification failed*'

            Should -Not -Invoke -CommandName Export-BridgeStatusJson -Scope It
        }

        It -Name 'Retries OCR but delivers the fallback only once per unchanged closure image' -Test {
            $params = @{
                OutputFile = (Join-Path -Path $TestDrive -ChildPath 'retry.json'); Configuration = $script:Config
                ApiKey = 'ocr'; PoUserKey = 'user'; PoApiKey = 'app'
            }
            $poll = @{ Hash = 'first'; FailPush = $true; Recovered = $false }
            Mock -CommandName Get-BridgeStatus -MockWith {
                [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                    ImageUrl = 'https://example.com/schedule'; ImageHash = $poll.Hash }
            }
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith {
                if (-not $poll.Recovered) { throw 'OCR unavailable' }
                [pscustomobject]@{ ScheduleState = 'Future'; From = '10:00'; To = '11:00' }
            }
            Mock -CommandName Send-BridgePushover -MockWith { if ($poll.FailPush) { throw 'Push unavailable' } }

            { Update-BridgeStatus @params } | Should -Throw -ExpectedMessage '*Push unavailable*'
            $poll.FailPush = $false
            $null = Update-BridgeStatus @params
            $null = Update-BridgeStatus @params
            Should -Invoke -CommandName Invoke-BridgeOCRGoogleCloud -Times 3 -Exactly
            Should -Invoke -CommandName Send-BridgePushover -Times 2 -Exactly

            $poll.Hash = 'replacement'
            $null = Update-BridgeStatus @params
            Should -Invoke -CommandName Send-BridgePushover -Times 3 -Exactly
            $poll.Recovered = $true
            $null = Update-BridgeStatus @params
            $null = Update-BridgeStatus @params
            Should -Invoke -CommandName Invoke-BridgeOCRGoogleCloud -Times 5 -Exactly
            Should -Invoke -CommandName Send-BridgePushover -Times 4 -Exactly
            $saved = Get-BridgePreviousStatus -InputFile $params.OutputFile -Configuration $script:Config
            $saved.ScheduleState | Should -Be -ExpectedValue 'Future'
            $saved.ImageHash | Should -Be -ExpectedValue 'replacement'
        }

        It -Name 'Checkpoints an accepted push when only the delivery success log fails' -Test {
            $params = @{
                OutputFile = (Join-Path -Path $TestDrive -ChildPath 'push-checkpoint.json'); Configuration = $script:Config
                ApiKey = 'ocr'; PoUserKey = 'user'; PoApiKey = 'app'
            }
            Mock -CommandName Get-BridgeStatus -MockWith {
                [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $script:Config.Statuses.Open
                    ImageUrl = 'https://example.com/open'; ImageHash = $null; Timestamp = '2030-01-15T11:30:00' }
            }
            Mock -CommandName Invoke-RestMethod -MockWith { @{ status = 1 } }
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Write-BridgeLog -ParameterFilter { $Message -like '*Pushover*' -and $Level -eq 'Verbose' } -MockWith { throw 'Log append failed' }
            Mock -CommandName Write-Warning -MockWith {}

            $null = Update-BridgeStatus @params
            $null = Update-BridgeStatus @params

            Should -Invoke -CommandName Invoke-RestMethod -Times 1 -Exactly -Scope It
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Log append failed*' }
            (Get-BridgePreviousStatus -InputFile $params.OutputFile -Configuration $script:Config).GefyraStatus | Should -BeExactly -ExpectedValue $script:Config.Statuses.Open
        }

        It -Name 'Avoids replaying a delivered schedule after checkpoint failure across both same-process recovery and process restart: <Case>' -ForEach @(
            @{ Case = 'same-process-recovery'; FailCheckpoint = $true; SimulateRestart = $false; FirstHash = 'A'; TotalSends = 1 }
            @{ Case = 'restart-after-failed-checkpoint'; FailCheckpoint = $true; SimulateRestart = $true; FirstHash = 'A'; TotalSends = 1 }
            @{ Case = 'saved'; FailCheckpoint = $false; SimulateRestart = $false; FirstHash = 'B'; TotalSends = 1 }
        ) -Test {
            $snapshot = Join-Path -Path $TestDrive -ChildPath "schedule-$Case.json"
            $params = @{
                OutputFile = $snapshot; Configuration = $script:Config; Confirm = $false
                ApiKey = 'ocr'; PoUserKey = 'user'; PoApiKey = 'app'
            }
            $seed = [pscustomobject]@{
                GefyraName = $script:Config.BridgeNames.isthmia; GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                ImageHash = 'A'; ImageUrl = 'https://example.com/schedule'; Timestamp = '2030-01-15T10:00:00Z'
            }
            Mock -CommandName Write-BridgeLog -MockWith {}
            (Export-BridgeStatusJson -Data $seed -Path $snapshot -Configuration $script:Config -Confirm:$false).Success | Should -BeTrue
            Mock -CommandName Get-BridgeStatus -MockWith {
                $current = $seed.PSObject.Copy()
                $current.ImageHash = 'B'
                $current
            }
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith {
                [pscustomobject]@{ From = '15/01/2030 11:30'; To = '15/01/2030 12:00' }
            }
            Mock -CommandName Send-BridgePushover -MockWith {}
            $detailed = { $Message -like '*15/01/2030 11:30*15/01/2030 12:00*' }
            $fault = @{ Armed = $FailCheckpoint }
            Mock -CommandName Invoke-BridgeFileReplace -MockWith {
                if ($fault.Armed) {
                    $fault.Armed = $false
                    throw [System.IO.IOException]::new('First schedule checkpoint failed before replacement')
                }
                [System.IO.File]::Replace($SourcePath, $DestinationPath, $BackupPath)
            }

            if ($FailCheckpoint) {
                { Update-BridgeStatus @params } | Should -Throw -ExpectedMessage '*First schedule checkpoint failed before replacement*'
            } else {
                $null = Update-BridgeStatus @params
            }
            Should -Invoke -CommandName Send-BridgePushover -Times 1 -Exactly -Scope It -ParameterFilter $detailed
            Should -Invoke -CommandName Invoke-BridgeFileReplace -Times 1 -Exactly -Scope It
            (Get-BridgePreviousStatus -InputFile $snapshot -Configuration $script:Config).ImageHash | Should -BeExactly -ExpectedValue $FirstHash

            if ($SimulateRestart) {
                $script:PendingCheckpointBySnapshot.Clear()
            }
            $null = Update-BridgeStatus @params
            Should -Invoke -CommandName Send-BridgePushover -Times $TotalSends -Exactly -Scope It -ParameterFilter $detailed
            Should -Invoke -CommandName Send-BridgePushover -Times $TotalSends -Exactly -Scope It
            Should -Invoke -CommandName Invoke-BridgeFileReplace -Times 2 -Exactly -Scope It
            (Get-BridgePreviousStatus -InputFile $snapshot -Configuration $script:Config).ImageHash | Should -BeExactly -ExpectedValue 'B'
        }

        It -Name 'Retries an image-level Vision error and sends the recovered schedule' -Test {
            $params = @{
                OutputFile = (Join-Path -Path $TestDrive -ChildPath 'vision-recovery.json'); Configuration = $script:Config
                ApiKey = 'ocr'; PoUserKey = 'user'; PoApiKey = 'app'
            }
            $poll = @{ Recovered = $false }
            Mock -CommandName Get-BridgeStatus -MockWith {
                [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                    ImageUrl = 'https://example.com/schedule'; ImageHash = 'same-image' }
            }
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Get-BridgeCachedImageBytes -MockWith { [byte[]]@(1, 2, 3) }
            Mock -CommandName Invoke-RestMethod -MockWith {
                if ($poll.Recovered) {
                    return ConvertFrom-Json -InputObject '{"responses":[{"textAnnotations":[{"description":"15/01/2030 11:30 to 15/01/2030 12:00"}]}]}'
                }
                return ConvertFrom-Json -InputObject '{"responses":[{"error":{"code":14,"message":"Unavailable"}}]}'
            }
            Mock -CommandName Send-BridgePushover -MockWith {}

            $null = Update-BridgeStatus @params
            $null = Update-BridgeStatus @params
            $poll.Recovered = $true
            $null = Update-BridgeStatus @params
            $null = Update-BridgeStatus @params

            Should -Invoke -CommandName Invoke-RestMethod -Times 3 -Exactly
            Should -Invoke -CommandName Send-BridgePushover -Times 2 -Exactly
            $saved = Get-BridgePreviousStatus -InputFile $params.OutputFile -Configuration $script:Config
            $saved.To | Should -BeExactly -ExpectedValue '15/01/2030 12:00'
        }

        It -Name 'Returns current state and warns when only the post-save completion log fails' -Test {
            $outFile = Join-Path -Path $TestDrive -ChildPath "post-save-completion-$([guid]::NewGuid().ToString('N')).json"
            Mock -CommandName Get-BridgeStatus -MockWith {
                @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $script:Config.Statuses.Open; ImageUrl = 'https://example.com/open'; ImageHash = $null; Timestamp = '2030-01-15T11:30:00' })
            }
            Mock -CommandName Invoke-BridgeStatusComparison -MockWith { return @() }
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Write-BridgeLog -ParameterFilter { $Message -eq 'Finished comparison and saved snapshot.' } -MockWith {
                throw [System.IO.IOException]::new('Log disk full after snapshot save')
            }
            Mock -CommandName Write-Warning -MockWith {}

            $result = @(Update-BridgeStatus -Configuration $script:Config -OutputFile $outFile -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'k')

            $result.Count | Should -Be -ExpectedValue 1
            Test-Path -LiteralPath $outFile | Should -BeTrue
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Log disk full after snapshot save*' }
        }

        Context -Name 'End-to-End Orchestration Pipeline (External HTTP Mocked Only)' -Fixture {
            It -Name 'Εκτελεί πλήρη ροή δύο διαδοχικών κύκλων χωρίς εσωτερικά mocks και αποφεύγει διπλές ειδοποιήσεις' -Test {
                $e2eLogDir = Join-Path -Path $TestDrive -ChildPath 'e2e_logs'
                $e2eConfig = New-BridgeConfiguration -LogDirectory $e2eLogDir
                $e2eStatusFile = 'TestDrive:\e2e_status.json'
                if (Test-Path -Path $e2eStatusFile) {
                    Remove-Item -Path $e2eStatusFile -Force
                }

                $ocrCalls = [System.Collections.Generic.List[string]]::new()
                $pushoverCalls = [System.Collections.Generic.List[hashtable]]::new()

                Mock -CommandName Invoke-WebRequest -MockWith {
                    if ($Uri -like '*image-bridge-open-with-schedule-posidonia.php*') {
                        return [PSCustomObject]@{
                            Content = [byte[]]@(1, 2, 3, 4)
                        }
                    }

                    $htmlPage = @'
<div class="panel panel-primary">
    <h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4>
    <div class="panel-body">
        <div class="form-group">
            <img src="image-bridge-open-with-schedule-posidonia.php?111">
        </div>
    </div>
</div>
<div class="panel panel-primary">
    <h4><b>ΙΣΘΜΊΑ</b></h4>
    <div class="panel-body">
        <div class="form-group">
            <img src="image-bridge-open-no-schedule.php?111">
            <img src="image-bridge-open-no-schedule-info.php?111">
        </div>
    </div>
</div>
'@
                    return [PSCustomObject]@{
                        Content = $htmlPage
                    }
                }

                Mock -CommandName Invoke-RestMethod -MockWith {
                    if ($Uri -like "$($e2eConfig.Urls.OCRApi)*") {
                        $ocrCalls.Add($Uri)
                        return [PSCustomObject]@{
                            responses = @(
                                [PSCustomObject]@{
                                    textAnnotations = @(
                                        [PSCustomObject]@{
                                            description = '25/12/2099 10:00 - 25/12/2099 11:00'
                                        }
                                    )
                                }
                            )
                        }
                    }

                    if ($Uri -eq $e2eConfig.Urls.PushoverApi) {
                        $pushoverCalls.Add($Body)
                        return @{ status = 1 }
                    }

                    throw "Unexpected Invoke-RestMethod URI: $Uri"
                }

                $pollParams = @{
                    OutputFile    = $e2eStatusFile
                    ApiKey        = 'e2e-ocr-key'
                    PoUserKey     = 'e2e-po-user'
                    PoApiKey      = 'e2e-po-token'
                    Configuration = $e2eConfig
                }

                $poll1State = @(Update-BridgeStatus @pollParams)
                $poll1State.Count | Should -Be -ExpectedValue 2
                Test-Path -Path $e2eStatusFile | Should -BeTrue

                $savedRecords = @(Get-Content -Path $e2eStatusFile -Raw -Encoding utf8BOM | ConvertFrom-Json)
                $savedRecords.Count | Should -Be -ExpectedValue 2

                $poseidoniaRecord = $savedRecords | Where-Object -FilterScript { $_.GefyraName -eq 'Ποσειδωνία' }
                $isthmiaRecord = $savedRecords | Where-Object -FilterScript { $_.GefyraName -eq 'Ισθμία' }

                $poseidoniaRecord | Should -Not -BeNullOrEmpty
                $poseidoniaRecord.GefyraStatus | Should -Be -ExpectedValue $e2eConfig.Statuses.ClosedWithSchedule
                $poseidoniaRecord.ImageHash | Should -Not -BeNullOrEmpty

                $isthmiaRecord | Should -Not -BeNullOrEmpty
                $isthmiaRecord.GefyraStatus | Should -Be -ExpectedValue $e2eConfig.Statuses.Open

                $ocrCalls.Count | Should -Be -ExpectedValue 1
                $pushoverCalls.Count | Should -Be -ExpectedValue 2

                $closedPushover = $pushoverCalls | Where-Object -FilterScript { $_.title -match 'Ποσειδωνία' }
                $openedPushover = $pushoverCalls | Where-Object -FilterScript { $_.message -match 'Ισθμία' -and $_.title -eq 'Γέφυρα Ανοιχτή!' }

                $closedPushover | Should -Not -BeNullOrEmpty
                $closedPushover.message | Should -Match -RegularExpression '25/12/2099 10:00'
                $closedPushover.message | Should -Match -RegularExpression '25/12/2099 11:00'
                $openedPushover | Should -Not -BeNullOrEmpty

                $poll2State = @(Update-BridgeStatus @pollParams)
                $poll2State.Count | Should -Be -ExpectedValue 2

                $ocrCalls.Count | Should -Be -ExpectedValue 1
                $pushoverCalls.Count | Should -Be -ExpectedValue 2
                Should -Invoke -CommandName Invoke-RestMethod -Times 3 -Exactly -Scope It
            }

            It -Name 'Serializes concurrent Update-BridgeStatus pollers sharing one snapshot (<Case>)' -ForEach @(
                @{ Case = 'existing parent directory'; MissingParent = $false; ExpectedAlerts = 1 }
                @{ Case = 'missing parent directory on cold start'; MissingParent = $true; ExpectedAlerts = 2 }
            ) -Test {
                $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
                $logDir1 = Join-Path -Path $caseDir -ChildPath 'logs-w1'
                $logDir2 = Join-Path -Path $caseDir -ChildPath 'logs-w2'
                $null = New-Item -ItemType Directory -Path $logDir1 -Force
                $null = New-Item -ItemType Directory -Path $logDir2 -Force
                $snapshotPath = if ($MissingParent) {
                    Join-Path -Path (Join-Path -Path $caseDir -ChildPath 'init-parent') -ChildPath 'shared-status.json'
                } else {
                    Join-Path -Path $caseDir -ChildPath 'shared-status.json'
                }
                $manifestPath = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1')).ProviderPath

                if (-not $MissingParent) {
                    $previousJson = ConvertTo-Json -InputObject @(
                        [PSCustomObject]@{
                            GefyraName   = 'Ισθμία'
                            GefyraStatus = $script:Config.Statuses.ClosedForMaintenance
                            ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-close-for-maintenance.php?1'
                            ImageHash    = $null
                        }
                        [PSCustomObject]@{
                            GefyraName   = 'Ποσειδωνία'
                            GefyraStatus = $script:Config.Statuses.Open
                            ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php?1'
                            ImageHash    = $null
                        }
                    ) -Depth 5 -Compress
                    Set-Content -LiteralPath $snapshotPath -Value $previousJson -Encoding utf8
                }

                $openHtml = @'
<div class="panel panel-primary"><div class="panel-heading"><h3>Γέφυρα Ισθμίας</h3></div><div class="panel-body"><img src="image-bridge-open-no-schedule.php?1" /><img src="info.php?1" /></div></div>
<div class="panel panel-primary"><div class="panel-heading"><h3>Γέφυρα Ποσειδωνίας</h3></div><div class="panel-body"><img src="image-bridge-open-no-schedule.php?2" /><img src="info.php?2" /></div></div>
'@
                $firstInCritical = [System.Threading.ManualResetEventSlim]::new($false)
                $secondContended = [System.Threading.ManualResetEventSlim]::new($false)
                $sync = [hashtable]::Synchronized(@{
                    Active        = 0
                    MaxConcurrent = 0
                    FirstWaitOk   = $false
                    SecondWaitOk  = $false
                })
                $lockEvents = [System.Collections.Concurrent.ConcurrentQueue[PSCustomObject]]::new()
                $pushoverSent = [System.Collections.Concurrent.ConcurrentBag[string]]::new()
                $errors = [System.Collections.Concurrent.ConcurrentBag[string]]::new()

                $workerScript = {
                    param($Manifest, $Snap, $WorkerLogDir, $HtmlPayload, $WorkerRole, $FirstEvent, $ContendedEvent, $SyncState, $LockEventQueue, $SentBag, $ErrorBag)
                    $null = $HtmlPayload, $WorkerRole, $FirstEvent, $ContendedEvent, $SyncState, $LockEventQueue, $SentBag
                    try {
                        Import-Module -Name $Manifest -Force
                        $mod = Get-Module -Name 'BridgeWatcher'
                        $lockState = @{ Tracking = $false; Waited = $false }
                        $realWaitLock = (& $mod { Get-Item -Path 'Function:Wait-BridgePathLock' }).ScriptBlock
                        $sleepStub = {
                            [CmdletBinding()]
                            param([int]$Milliseconds = 0, [int]$Seconds = 0)
                            if ($lockState.Tracking) {
                                $lockState.Waited = $true
                                $ContendedEvent.Set()
                            }
                            if ($Milliseconds -gt 0) {
                                Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds $Milliseconds
                            } elseif ($Seconds -gt 0) {
                                Microsoft.PowerShell.Utility\Start-Sleep -Seconds $Seconds
                            }
                        }.GetNewClosure()
                        $waitLockWrapper = {
                            [CmdletBinding()]
                            param(
                                [Parameter(Mandatory)][string]$Prefix,
                                [Parameter(Mandatory)][string]$PathKey,
                                [Parameter()][double]$TimeoutSeconds = 30
                            )
                            $isSnapshotLock = $Prefix -eq 'BridgeWatcherSnapshot'
                            if ($isSnapshotLock) {
                                $lockState.Tracking = $true
                                $lockState.Waited = $false
                            }
                            try {
                                $stream = & $realWaitLock -Prefix $Prefix -PathKey $PathKey -TimeoutSeconds $TimeoutSeconds
                                if ($isSnapshotLock) {
                                    $LockEventQueue.Enqueue([PSCustomObject]@{
                                        Worker   = $WorkerRole
                                        Waited   = $lockState.Waited
                                        LockPath = $stream.Name
                                    })
                                }
                                return $stream
                            } finally {
                                if ($isSnapshotLock) { $lockState.Tracking = $false }
                            }
                        }.GetNewClosure()
                        $webStub = {
                            [CmdletBinding()]
                            param([string]$Uri, [int]$TimeoutSec, [switch]$UseBasicParsing, [string]$Method, [int]$MaximumRedirection)
                            $null = $Uri, $TimeoutSec, $UseBasicParsing, $Method, $MaximumRedirection
                            [System.Threading.Monitor]::Enter($SyncState.SyncRoot)
                            try {
                                $SyncState.Active++
                                if ($SyncState.Active -gt $SyncState.MaxConcurrent) {
                                    $SyncState.MaxConcurrent = $SyncState.Active
                                }
                            } finally {
                                [System.Threading.Monitor]::Exit($SyncState.SyncRoot)
                            }
                            try {
                                if ($WorkerRole -eq 1) {
                                    $FirstEvent.Set()
                                    $SyncState.FirstWaitOk = $ContendedEvent.Wait(15000)
                                } else {
                                    $ContendedEvent.Set()
                                }
                                return [PSCustomObject]@{ Content = $HtmlPayload }
                            } finally {
                                [System.Threading.Monitor]::Enter($SyncState.SyncRoot)
                                try {
                                    $SyncState.Active--
                                } finally {
                                    [System.Threading.Monitor]::Exit($SyncState.SyncRoot)
                                }
                            }
                        }.GetNewClosure()
                        $restStub = {
                            [CmdletBinding()]
                            param([string]$Uri, [string]$Method, [object]$Body, [int]$TimeoutSec, [int]$MaximumRedirection)
                            $null = $Uri, $Method, $Body, $TimeoutSec, $MaximumRedirection
                            $SentBag.Add('opened')
                            return [PSCustomObject]@{ status = 1 }
                        }.GetNewClosure()
                        & $mod {
                            param($WebBlock, $RestBlock, $WaitLockBlock, $SleepBlock)
                            Set-Item -Path 'Function:script:Invoke-WebRequest' -Value $WebBlock
                            Set-Item -Path 'Function:script:Invoke-RestMethod' -Value $RestBlock
                            Set-Item -Path 'Function:script:Wait-BridgePathLock' -Value $WaitLockBlock
                            Set-Item -Path 'Function:script:Start-Sleep' -Value $SleepBlock
                        } $webStub $restStub $waitLockWrapper $sleepStub

                        $cfg = New-BridgeConfiguration -LogDirectory $WorkerLogDir
                        if ($WorkerRole -eq 2) {
                            $SyncState.SecondWaitOk = $FirstEvent.Wait(15000)
                        }
                        $null = Update-BridgeStatus -OutputFile $Snap -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'k' -Configuration $cfg -WarningAction SilentlyContinue
                    } catch {
                        $ErrorBag.Add($_.Exception.Message)
                    } finally {
                        if ($WorkerRole -eq 1) { $FirstEvent.Set() }
                        if ($WorkerRole -eq 2) { $ContendedEvent.Set() }
                    }
                }

                $ps1 = [powershell]::Create()
                $ps2 = [powershell]::Create()
                try {
                    $null = $ps1.AddScript($workerScript).AddArgument($manifestPath).AddArgument($snapshotPath).AddArgument($logDir1).AddArgument($openHtml).AddArgument(1).AddArgument($firstInCritical).AddArgument($secondContended).AddArgument($sync).AddArgument($lockEvents).AddArgument($pushoverSent).AddArgument($errors)
                    $null = $ps2.AddScript($workerScript).AddArgument($manifestPath).AddArgument($snapshotPath).AddArgument($logDir2).AddArgument($openHtml).AddArgument(2).AddArgument($firstInCritical).AddArgument($secondContended).AddArgument($sync).AddArgument($lockEvents).AddArgument($pushoverSent).AddArgument($errors)
                    $h1 = $ps1.BeginInvoke()
                    $h2 = $ps2.BeginInvoke()
                    $null = $ps1.EndInvoke($h1)
                    $null = $ps2.EndInvoke($h2)
                } finally {
                    $ps1.Dispose()
                    $ps2.Dispose()
                    $firstInCritical.Dispose()
                    $secondContended.Dispose()
                }

                $recordedLocks = @($lockEvents.ToArray())
                $w1Lock = $recordedLocks | Where-Object -FilterScript { $_.Worker -eq 1 } | Select-Object -First 1
                $w2Lock = $recordedLocks | Where-Object -FilterScript { $_.Worker -eq 2 } | Select-Object -First 1

                $sync.FirstWaitOk | Should -BeTrue
                $sync.SecondWaitOk | Should -BeTrue
                $sync.MaxConcurrent | Should -Be -ExpectedValue 1
                $w1Lock | Should -Not -BeNullOrEmpty
                $w2Lock | Should -Not -BeNullOrEmpty
                $w1Lock.Waited | Should -BeFalse
                $w2Lock.Waited | Should -BeTrue
                $w2Lock.LockPath | Should -Be -ExpectedValue $w1Lock.LockPath
                $pushoverSent.Count | Should -Be -ExpectedValue $ExpectedAlerts
                $errors.Count | Should -Be -ExpectedValue 0 -Because "concurrent pollers threw: $($errors -join '; ')"
            }
        }

        Context -Name 'Deep Audit Medium Regressions (WhatIf, Suppressed Fallback, Partial Poll, Envelope & IDictionary)' -Fixture {
            It -Name 'Honors non-global caller WhatIfPreference without creating directories or sending notifications' -Test {
                $subDir = Join-Path -Path $TestDrive -ChildPath "whatif-local-$([guid]::NewGuid().ToString('N'))"
                $outFile = Join-Path -Path $subDir -ChildPath 'status.json'
                Mock -CommandName Get-BridgeStatus -MockWith { return @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' }) }
                Mock -CommandName Export-BridgeStatusJson -MockWith { throw 'Should not export under WhatIfPreference' }

                $dirCreated = & {
                    $WhatIfPreference = $true
                    $null = Update-BridgeStatus -OutputFile $outFile -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'k' -Configuration $script:Config
                    [System.IO.Directory]::Exists($subDir)
                }
                $dirCreated | Should -BeFalse
                Should -Invoke -CommandName Export-BridgeStatusJson -Times 0 -Exactly -Scope It
            }

            It -Name 'Skips blocking per-bridge checkpoint when OCR fallback is suppressed and preserves missing bridges on non-notifying polls' -Test {
                $caseDir = Join-Path -Path $TestDrive -ChildPath "bug21-$([guid]::NewGuid().ToString('N'))"
                $null = New-Item -ItemType Directory -Path $caseDir -Force
                $outFile = Join-Path -Path $caseDir -ChildPath 'status.json'
                $prevRecords = @(
                    [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; ImageUrl = 'https://www.topvision.gr/dioriga/schedule.php?1'; ImageHash = $null; FallbackNotifiedImageHash = 'HASH1' },
                    [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; ImageUrl = 'https://www.topvision.gr/dioriga/open.php?1' }
                )
                ConvertTo-Json -InputObject $prevRecords | Set-Content -LiteralPath $outFile -Encoding utf8

                $b1Curr = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; ImageUrl = 'https://www.topvision.gr/dioriga/schedule.php?1'; ImageHash = 'HASH1'; FallbackNotifiedImageHash = 'HASH1' }
                $b2Curr = [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή για συντήρηση'; ImageUrl = 'https://www.topvision.gr/dioriga/maint.php?1' }
                Mock -CommandName Get-BridgeStatus -MockWith { return @($b1Curr, $b2Curr) }.GetNewClosure()
                Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith { throw 'OCR still down' }
                Mock -CommandName Send-BridgeNotification -MockWith {}
                Mock -CommandName Write-Warning -MockWith {}
                $script:b21Exports = 0
                Mock -CommandName Export-BridgeStatusJson -MockWith {
                    $script:b21Exports++
                    return New-BridgeResult -Success $true
                }

                $null = Update-BridgeStatus -OutputFile $outFile -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'k' -Configuration $script:Config
                $script:b21Exports | Should -Be -ExpectedValue 1
                Should -Invoke -CommandName Send-BridgeNotification -Times 1 -Exactly -Scope It

                $outFile2 = Join-Path -Path $caseDir -ChildPath 'status-partial.json'
                ConvertTo-Json -InputObject $prevRecords | Set-Content -LiteralPath $outFile2 -Encoding utf8
                $script:capturedPartial = $null
                Mock -CommandName Get-BridgeStatus -MockWith { return @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; ImageUrl = 'https://www.topvision.gr/dioriga/open.php?2' }) }
                Mock -CommandName Invoke-BridgeStatusComparison -MockWith { return @() }
                Mock -CommandName Export-BridgeStatusJson -MockWith {
                    param($Data)
                    $script:capturedPartial = @($Data)
                    return New-BridgeResult -Success $true
                }

                $null = Update-BridgeStatus -OutputFile $outFile2 -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'k' -Configuration $script:Config
                $script:capturedPartial.Count | Should -Be -ExpectedValue 2
            }

            It -Name 'Rejects empty Data array in Test-BridgePendingCheckpointEnvelope and handles IDictionary and malformed observation counts' -Test {
                Test-BridgePendingCheckpointEnvelope -Parsed ([pscustomobject]@{ Stamp = 'S1'; Data = @() }) -CurrentStamp 'S1' | Should -BeFalse

                $dictPrev = @{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; Observation = @{ Status = 'Ανοιχτή'; ConsecutiveOpenCount = 1 } }
                $dictReset = Resolve-BridgePendingObservationReset -PreviousRecord $dictPrev -CurrentRecord @{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή για συντήρηση' }
                $dictReset.Contains('Observation') | Should -BeFalse
                $dictPrev.ContainsKey('Observation') | Should -BeTrue

                $deferred = @(Resolve-BridgeDeferredSnapshot -CurrentState @(@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2026-12-17T10:00:00+02:00' }) -DeferredOpenings @{ 'Ισθμία' = @{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; ImageUrl = 'https://www.topvision.gr/dioriga/s.php' } } -Configuration $script:Config)
                $deferred[0]['Observation'].ReopeningConfirmed | Should -BeFalse

                $malformedObs = @([pscustomobject]@{ GefyraName = 'Ισθμία'; Observation = [pscustomobject]@{ ConsecutiveOpenCount = 'bad' } })
                Test-BridgeObservationStateChanged -PreviousState $malformedObs -CandidateState $malformedObs | Should -BeFalse
            }
        }
    }
}
