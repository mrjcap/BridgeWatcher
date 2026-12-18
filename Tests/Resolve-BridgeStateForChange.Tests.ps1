Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force



Describe -Name 'Resolve-BridgeStateForChange' -Fixture {

    BeforeAll -Scriptblock {
        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Resolve-BridgeStateForChange.ps1"
        $script:Config = New-BridgeConfiguration

    }

    Context -Name 'Όταν SideIndicator είναι =>' -Fixture {

        It -Name 'Επιστρέφει state από CurrentState για νέα κατάσταση' -Test {


            $mockPreviousState = @(

                [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-01-01T10:00:00' },

                [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Κλειστή για συντήρηση'; Timestamp = '2025-01-01T10:00:00' }

            )

            $mockCurrentState = @(

                [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; Timestamp = '2025-01-01T11:00:00' },

                [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-01-01T11:00:00' }

            )

            $mockChange = [PSCustomObject]@{

                GefyraName    = 'Ισθμία'

                GefyraStatus  = 'Κλειστή με πρόγραμμα'

                SideIndicator = '=>'

            }



            $result = Resolve-BridgeStateForChange -Change $mockChange -PreviousState $mockPreviousState -CurrentState $mockCurrentState



            $result.Count | Should -Be -ExpectedValue 1

            $result[0].GefyraName | Should -Be -ExpectedValue 'Ισθμία'

            $result[0].GefyraStatus | Should -Be -ExpectedValue 'Κλειστή με πρόγραμμα'

            $result[0].Timestamp | Should -Be -ExpectedValue '2025-01-01T11:00:00'

        }



        It -Name 'Επιστρέφει κενό array όταν δεν βρίσκει την γέφυρα στο CurrentState' -Test {


            $mockPreviousState = @(

                [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-01-01T10:00:00' },

                [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Κλειστή για συντήρηση'; Timestamp = '2025-01-01T10:00:00' }

            )

            $mockCurrentState = @(

                [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; Timestamp = '2025-01-01T11:00:00' },

                [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-01-01T11:00:00' }

            )

            $mockChange = [PSCustomObject]@{

                GefyraName    = 'ΆγνωστηΓέφυρα'

                GefyraStatus  = 'Ανοιχτή'

                SideIndicator = '=>'

            }

            $resolveBridgeStateForChangeSplat = @{

                Change        = $mockChange

                PreviousState = $mockPreviousState

                CurrentState  = $mockCurrentState

            }



            $result = Resolve-BridgeStateForChange @resolveBridgeStateForChangeSplat


            @($result).Count | Should -Be -ExpectedValue 0

        }

    }



    Context -Name 'Όταν SideIndicator είναι <=' -Fixture {

        It -Name 'Επιστρέφει state από CurrentState πρώτα για παλιά κατάσταση' -Test {


            $mockPreviousState = @(

                [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-01-01T10:00:00' },

                [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Κλειστή για συντήρηση'; Timestamp = '2025-01-01T10:00:00' }

            )

            $mockCurrentState = @(

                [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; Timestamp = '2025-01-01T11:00:00' },

                [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-01-01T11:00:00' }

            )

            $mockChange = [PSCustomObject]@{

                GefyraName    = 'Ποσειδωνία'

                GefyraStatus  = 'Κλειστή για συντήρηση'

                SideIndicator = '<='

            }



            $result = Resolve-BridgeStateForChange -Change $mockChange -PreviousState $mockPreviousState -CurrentState $mockCurrentState



            $result.Count | Should -Be -ExpectedValue 1

            $result[0].GefyraName | Should -Be -ExpectedValue 'Ποσειδωνία'

            $result[0].GefyraStatus | Should -Be -ExpectedValue 'Ανοιχτή'

            $result[0].Timestamp | Should -Be -ExpectedValue '2025-01-01T11:00:00'

        }



        It -Name 'Επιστρέφει state από PreviousState όταν δεν υπάρχει στο CurrentState (fallback)' -Test {


            $mockPreviousState = @(

                [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-01-01T10:00:00' },

                [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Κλειστή για συντήρηση'; Timestamp = '2025-01-01T10:00:00' }

            )


            $mockCurrentStateWithoutBridge = @(

                [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; Timestamp = '2025-01-01T11:00:00' }

            )



            $mockChange = [PSCustomObject]@{

                GefyraName    = 'Ποσειδωνία'

                GefyraStatus  = 'Κλειστή για συντήρηση'

                SideIndicator = '<='

            }



            $result = Resolve-BridgeStateForChange -Change $mockChange -PreviousState $mockPreviousState -CurrentState $mockCurrentStateWithoutBridge



            $result.Count | Should -Be -ExpectedValue 1

            $result[0].GefyraName | Should -Be -ExpectedValue 'Ποσειδωνία'

            $result[0].GefyraStatus | Should -Be -ExpectedValue 'Κλειστή για συντήρηση'

            $result[0].Timestamp | Should -Be -ExpectedValue '2025-01-01T10:00:00'

        }

    }



    Context -Name 'Edge Cases' -Fixture {

        It -Name 'Επιστρέφει πάντα array ακόμα και για single result' -Test {


            $mockPreviousState = @(

                [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-01-01T10:00:00' },

                [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Κλειστή για συντήρηση'; Timestamp = '2025-01-01T10:00:00' }

            )

            $mockCurrentState = @(

                [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; Timestamp = '2025-01-01T11:00:00' },

                [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-01-01T11:00:00' }

            )

            $mockChange = [PSCustomObject]@{

                GefyraName    = 'Ισθμία'

                GefyraStatus  = 'Κλειστή με πρόγραμμα'

                SideIndicator = '=>'

            }



            $resolveBridgeStateForChangeSplat = @{

                Change        = $mockChange

                PreviousState = $mockPreviousState

                CurrentState  = $mockCurrentState

            }

            $result = Resolve-BridgeStateForChange @resolveBridgeStateForChangeSplat




            @($result).Count | Should -Be -ExpectedValue 1

            $result.GefyraName | Should -Be -ExpectedValue 'Ισθμία'

        }



        It -Name 'Χειρίζεται case-insensitive σύγκριση ονομάτων' -Test {


            $mockPreviousState = @(

                [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-01-01T10:00:00' },

                [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Κλειστή για συντήρηση'; Timestamp = '2025-01-01T10:00:00' }

            )

            $mockCurrentState = @(

                [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; Timestamp = '2025-01-01T11:00:00' },

                [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2025-01-01T11:00:00' }

            )

            $mockChange = [PSCustomObject]@{

                GefyraName    = 'ισθμία'

                GefyraStatus  = 'Ανοιχτή'

                SideIndicator = '=>'

            }



            $resolveBridgeStateForChangeSplat = @{

                Change        = $mockChange

                PreviousState = $mockPreviousState

                CurrentState  = $mockCurrentState

            }

            $result = Resolve-BridgeStateForChange @resolveBridgeStateForChangeSplat




            @($result).Count | Should -Be -ExpectedValue 1

            $result.GefyraName | Should -Be -ExpectedValue 'Ισθμία'

        }

        It -Name 'Resolves duplicate GefyraName records deterministically by GefyraStatus regardless of array order' -Test {
            $prev = @(
                [PSCustomObject]@{
                    GefyraName   = 'Ισθμία'
                    GefyraStatus = 'Κλειστή με πρόγραμμα'
                    ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-isthmia.php?1'
                    ImageHash    = 'H1'
                    To           = '01/01/2020 10:00'
                    Observation  = [PSCustomObject]@{ Status = 'Ανοιχτή'; ConsecutiveOpenCount = 1 }
                }
            )
            $openRec = [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2026-12-17T10:00:00+02:00'; ImageUrl = 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php?2'; ImageHash = $null }
            $schedRec = [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; Timestamp = '2026-12-17T10:00:00+02:00'; ImageUrl = 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-isthmia.php?2'; ImageHash = 'H2' }

            $defA = @{}
            $evA = @(Invoke-BridgeStatusComparison -PreviousState $prev -CurrentState @($openRec, $schedRec) -Configuration $script:Config -DeferredOpenings $defA)
            $defB = @{}
            $evB = @(Invoke-BridgeStatusComparison -PreviousState $prev -CurrentState @($schedRec, $openRec) -Configuration $script:Config -DeferredOpenings $defB)

            $defA.Count | Should -Be -ExpectedValue 0
            $defB.Count | Should -Be -ExpectedValue 0
            ($evA.Type | Sort-Object) -join ',' | Should -BeExactly -ExpectedValue 'Closed'
            ($evB.Type | Sort-Object) -join ',' | Should -BeExactly -ExpectedValue 'Closed'

            $noStatusChange = [PSCustomObject]@{ GefyraName = 'Ισθμία'; SideIndicator = '=>' }
            $resolvedNoStatus = Resolve-BridgeStateForChange -Change $noStatusChange -PreviousState $prev -CurrentState @($openRec)
            $resolvedNoStatus -is [object[]] | Should -BeTrue
            $resolvedNoStatus.Count | Should -Be -ExpectedValue 1

            $nameOnly = Select-BridgeRecordForChange -Records @($openRec) -TargetName 'Ισθμία' -TargetStatus ''
            $nameOnly -is [object[]] | Should -BeTrue
            $nameOnly.Count | Should -Be -ExpectedValue 1

            $fallbackChange = [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; SideIndicator = '<=' }
            $fallbackRes = Resolve-BridgeStateForChange -Change $fallbackChange -PreviousState $prev -CurrentState @()
            $fallbackRes -is [object[]] | Should -BeTrue
            $fallbackRes.Count | Should -Be -ExpectedValue 1
        }

    }

}

