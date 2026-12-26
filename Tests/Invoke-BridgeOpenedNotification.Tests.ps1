Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force



Describe -Name 'Invoke-BridgeOpenedNotification' -Fixture {

    BeforeAll -Scriptblock {

        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeOptionalProperty.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeStatusObject.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Send-BridgeNotification.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Invoke-BridgeOpenedNotification.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeHttpExceptionInfo.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Send-BridgePushoverRequest.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Public/Send-BridgePushover.ps1"
        $script:Config = New-BridgeConfiguration
    }

    Context -Name 'Όταν η γέφυρα είναι ανοιχτή' -Fixture {



        It -Name 'Εκτελεί custom NotificationProvider αντί για Send-BridgePushover' -Test {

            $providerCalled = $false

            $mockProvider = {

                $script:providerCalled = $true

            }

            Mock -CommandName Write-BridgeLog -MockWith { }

            $params = @{

                CurrentState         = @(

                    @{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; imageUrl = 'img.jpg'; timestamp = (Get-Date) }

                )

                Configuration = $script:Config

                NotificationProvider = $mockProvider

            }

            Invoke-BridgeOpenedNotification @params -Configuration $script:Config

            $script:providerCalled | Should -Be -ExpectedValue $true

        }



        It -Name 'Στέλνει Pushover ειδοποίηση και γράφει log' -Test {

            Mock -CommandName Send-BridgePushover -MockWith { }

            Mock -CommandName Write-BridgeLog -MockWith { }

            $params = @{

                CurrentState = @(

                    @{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; imageUrl = 'img.jpg'; timestamp = (Get-Date) }

                )

                PoUserKey    = 'dummy'

                PoApiKey = 'dummy'; Configuration = $script:Config

            }

            Invoke-BridgeOpenedNotification @params -Configuration $script:Config

            Should -Invoke -CommandName Send-BridgePushover -Times 1 -Exactly

            Should -Invoke -CommandName Write-BridgeLog -Times 1 -Exactly

        }



        It -Name 'Γράφει error log και ρίχνει terminating error όταν αποτυγχάνει η αποστολή Pushover' -Test {

            Mock -CommandName Send-BridgePushover -MockWith { throw [System.Net.WebException]::new('Pushover API failure') }

            Mock -CommandName Write-BridgeLog -MockWith { }

            $params = @{

                CurrentState = @(

                    @{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; imageUrl = 'img.jpg'; timestamp = (Get-Date) }

                )

                PoUserKey    = 'dummy'

                PoApiKey = 'dummy'; Configuration = $script:Config

            }



            { Invoke-BridgeOpenedNotification @params -Configuration $script:Config } | Should -Throw -ExpectedMessage '*Αποτυχία αποστολής ειδοποίησης ανοίγματος*'

            Should -Invoke -CommandName Write-BridgeLog -Times 2 -Exactly -Scope It

            Should -Invoke -CommandName Write-BridgeLog -ParameterFilter {

                $Stage -eq 'Σφάλμα' -and $Message -like '*Αποτυχία αποστολής ειδοποίησης ανοίγματος για Ισθμία*'

            } -Times 1 -Exactly -Scope It

        }

        It -Name 'Delivers opened alert cleanly when optional Timestamp and ImageUrl properties are omitted' -Test {
            $script:minimalProviderCalled = $false
            Mock -CommandName Write-BridgeLog -MockWith { }

            $minimalEntry = [pscustomobject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = $script:Config.Statuses.Open
            }
            $provider = {
                param($Title, $Message, $Type)
                $null = $Title, $Message, $Type
                $script:minimalProviderCalled = $true
            }

            { Invoke-BridgeOpenedNotification -CurrentState @($minimalEntry) -NotificationProvider $provider -Configuration $script:Config } | Should -Not -Throw
            $script:minimalProviderCalled | Should -BeTrue
        }

        It -Name 'Send-BridgeNotification omits empty Title when routing to Send-BridgePushover' -Test {
            Mock -CommandName Send-BridgePushoverRequest -MockWith { return @{ status = 1 } }
            Mock -CommandName Write-BridgeLog -MockWith { }

            { Send-BridgeNotification -Configuration $script:Config -Message 'Bridge open' -Type 'Opened' -PoUser 'user123' -PoApi 'token123' } | Should -Not -Throw
            Should -Invoke -CommandName Send-BridgePushoverRequest -Times 1 -Exactly -Scope It -ParameterFilter {
                -not $Payload.ContainsKey('title') -and $Payload['message'] -eq 'Bridge open'
            }
        }

        It -Name 'Preserves NotificationFailed when error logging fails' -Test {
            Mock -CommandName Send-BridgePushover -MockWith { throw [System.Net.WebException]::new('Pushover API failure') }
            Mock -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Log disk full') }
            Mock -CommandName Write-Warning -MockWith { }

            $entry = [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $script:Config.Statuses.Open }
            { Invoke-BridgeOpenedNotification -CurrentState @($entry) -PoUserKey 'u' -PoApiKey 'k' -Configuration $script:Config } | Should -Throw -ErrorId '*NotificationFailed*'
            Should -Invoke -CommandName Write-Warning -Times 2 -Exactly -Scope It -ParameterFilter { $Message -like '*Log disk full*' }
        }

        It -Name 'Skips null entries and non-Open entries without invoking Send-BridgePushover' -Test {
            Mock -CommandName Send-BridgePushover -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}
            $closedEntry = [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $script:Config.Statuses.ClosedForMaintenance }
            Invoke-BridgeOpenedNotification -CurrentState @($null, $closedEntry) -PoUserKey 'u' -PoApiKey 'k' -Configuration $script:Config
            Should -Invoke -CommandName Send-BridgePushover -Times 0 -Exactly -Scope It
        }

    }

}

