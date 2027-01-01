Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
Describe -Name 'Invoke-BridgeClosedNotification' -Fixture {

    BeforeAll -Scriptblock {
        $script:Config = New-BridgeConfiguration
    }



    Context -Name 'Όταν η γέφυρα είναι κλειστή' -Fixture {

        It -Name 'Καλεί OCR και στέλνει Pushover' -Test {

            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith {
                return [pscustomobject]@{
                    From = '10:00'
                    To = '11:00'
                    ClosedFor = '1 ώρα'
                    OpensIn = '30 λεπτά'
                    Note1 = 'Test Note'
                }
            }

            Mock -CommandName Send-BridgePushover -MockWith { }

            $params = @{

                CurrentState = @(

                    @{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; imageUrl = 'https://example.com/img.jpg'; timestamp = (Get-Date) }

                )

                ApiKey       = 'dummy'
                PoUserKey    = 'dummy'
                PoApiKey     = 'dummy'
                Configuration = $script:Config

            }

            Invoke-BridgeClosedNotification @params -Configuration $script:Config

            Should -Invoke -CommandName Invoke-BridgeOCRGoogleCloud -Times 1 -Exactly

            Should -Invoke -CommandName Send-BridgePushover -Times 1 -Exactly

        }

        It -Name 'Στέλνει debug log και Pushover notification χωρίς OCR' -Test {

            $entry = [pscustomobject]@{

                GefyraName   = 'Ισθμία'

                GefyraStatus = 'Κλειστή για συντήρηση'

                timestamp    = (Get-Date)

                imageUrl     = 'https://example.com/image.jpg'

            }

            Mock -CommandName Send-BridgePushover -MockWith { }

            Mock -CommandName Write-BridgeLog -MockWith { }

            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith { throw 'Δεν πρέπει να κληθεί OCR!' }

            Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($entry) -ApiKey 'x' -PoUserKey 'x' -PoApiKey 'x' -Verbose -Debug

            Should -Invoke -CommandName Send-BridgePushover -Times 1 -Exactly

            Should -Invoke -CommandName Write-BridgeLog -Times 1 -Exactly -ParameterFilter { $Message -like '*κλειστή για συντήρηση*' }

            Should -Invoke -CommandName Invoke-BridgeOCRGoogleCloud -Times 0 -Exactly

        }

        It -Name 'Γράφει debug για μόνιμα κλειστή γέφυρα' -Test {

            $entry = [pscustomobject]@{

                GefyraName   = 'Ισθμία'

                GefyraStatus = 'Μόνιμα κλειστή'

            }

            Mock -CommandName Send-BridgePushover

            Mock -CommandName Write-Debug

            Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($entry) -ApiKey 'x' -PoUserKey 'x' -PoApiKey 'x' -Verbose

            Should -Invoke -CommandName Write-Debug -Times 1 -Exactly -Scope It

        }

        It -Name 'Propagates delivery failures without sending an OCR-failure fallback' -Test {
            Mock -CommandName Write-BridgeLog -MockWith { }
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith {
                [pscustomobject]@{
                    ScheduleState = 'Future'
                    From          = '25/12/2099 10:00'
                    To            = '25/12/2099 11:00'
                    ClosedFor     = '1 ώρα'
                }
            }
            $attempts = [System.Collections.Generic.List[string]]::new()
            Mock -CommandName Send-BridgePushover -MockWith {
                $attempts.Add($Title)
                if ($attempts.Count -eq 1) { throw 'Notification transport failed' }
            }
            $entry = [pscustomobject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                ImageUrl     = 'https://example.com/schedule.png'
            }
            $parameters = @{
                Configuration = $script:Config
                CurrentState  = @($entry)
                ApiKey        = 'dummy'
                PoUserKey     = 'dummy'
                PoApiKey      = 'dummy'
            }

            { Invoke-BridgeClosedNotification @parameters } | Should -Throw -ExpectedMessage '*Notification transport failed*'
            $attempts.Count | Should -Be -ExpectedValue 1
            $attempts[0] | Should -Match -RegularExpression 'θα κλείσει'
            $entry.ScheduleState | Should -Be -ExpectedValue 'Future'
            Should -Invoke -CommandName Invoke-BridgeOCRGoogleCloud -Times 1 -Exactly
        }

        It -Name 'Γράφει warning όταν αποτυγχάνει η OCR' -Test {

            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith { throw 'Fake OCR failure' }
            Mock -CommandName Send-BridgePushover -MockWith { }

            $entry = @{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; timestamp = Get-Date; imageUrl = 'https://example.com/x.jpg'; ImageHash = 'first' }

            { Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($entry) -ApiKey 'x' -PoUserKey 'x' -PoApiKey 'x' -Verbose } | Should -Not -Throw

            $entry.ImageHash | Should -BeNullOrEmpty
            $entry.FallbackNotifiedImageHash | Should -Be -ExpectedValue 'first'
            Should -Invoke -CommandName Send-BridgePushover -Times 1 -Exactly
        }

        It -Name 'Preserves ImageHash on empty OCR result to avoid infinite retries and sends only one fallback for the same image' -Test {
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith { $null }
            Mock -CommandName Send-BridgePushover -MockWith {}
            $entry = @{
                GefyraName   = 'Ισθμία'
                GefyraStatus = 'Κλειστή με πρόγραμμα'
                ImageUrl     = 'https://example.com/schedule.jpg'
                ImageHash    = 'unchanged'
            }
            $fixtureKey = 'dummy-key'
            $call = @{
                Configuration = $script:Config
                CurrentState  = @($entry)
                ApiKey        = $fixtureKey
                PoUserKey     = $fixtureKey
                PoApiKey      = $fixtureKey
            }

            Invoke-BridgeClosedNotification @call
            $entry.ImageHash | Should -BeExactly -ExpectedValue 'unchanged'
            $entry.FallbackNotifiedImageHash | Should -BeExactly -ExpectedValue 'unchanged'

            Invoke-BridgeClosedNotification @call
            Should -Invoke -CommandName Invoke-BridgeOCRGoogleCloud -Times 2 -Exactly
            Should -Invoke -CommandName Send-BridgePushover -Times 1 -Exactly
        }

        It -Name 'Clears ImageHash on transient OCR failure for retry while sending only one fallback for the same image' -Test {
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith { throw [System.Net.Http.HttpRequestException]::new('Transient 503') }
            Mock -CommandName Send-BridgePushover -MockWith {}
            $entry = @{
                GefyraName   = 'Ισθμία'
                GefyraStatus = 'Κλειστή με πρόγραμμα'
                ImageUrl     = 'https://example.com/schedule.jpg'
                ImageHash    = 'transient-hash'
            }
            $fixtureKey = 'dummy-key'
            $call = @{
                Configuration = $script:Config
                CurrentState  = @($entry)
                ApiKey        = $fixtureKey
                PoUserKey     = $fixtureKey
                PoApiKey      = $fixtureKey
            }

            Invoke-BridgeClosedNotification @call
            $entry.ImageHash | Should -BeNullOrEmpty
            $entry.FallbackNotifiedImageHash | Should -BeExactly -ExpectedValue 'transient-hash'

            $entry.ImageHash = 'transient-hash'
            Invoke-BridgeClosedNotification @call
            Should -Invoke -CommandName Invoke-BridgeOCRGoogleCloud -Times 2 -Exactly
            Should -Invoke -CommandName Send-BridgePushover -Times 1 -Exactly
        }

        It -Name 'Στέλνει fallback ειδοποίηση όταν το OCR επιστρέφει $null' -Test {

            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith { $null }
            Mock -CommandName Send-BridgePushover -MockWith { }

            $entry = @{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή με πρόγραμμα'; timestamp = Get-Date; imageUrl = 'https://example.com/x.jpg' }

            { Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($entry) -ApiKey 'x' -PoUserKey 'x' -PoApiKey 'x' -Verbose } | Should -Not -Throw

            Should -Invoke -CommandName Send-BridgePushover -Times 1 -Exactly
        }


        It -Name 'Γράφει debug και δεν καλεί Send-BridgePushover για άγνωστη κατάσταση' -Test {


            $entry = [pscustomobject]@{

                GefyraName   = 'Ισθμία'

                GefyraStatus = 'Μπερδεμένη'

                timestamp    = (Get-Date)

                imageUrl     = 'https://example.com/image.jpg'

            }

            Mock -CommandName Send-BridgePushover -MockWith { throw 'Δεν έπρεπε να εκτελεστεί!' }


            { Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($entry) -ApiKey 'x' -PoUserKey 'x' -PoApiKey 'x' -Verbose -Debug } | Should -Not -Throw

        }

        It -Name 'Αγνοεί κενές εγγραφές (null) στο CurrentState χωρίς σφάλμα' -Test {
        $state = @( $null, [PSCustomObject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = $script:Config.Statuses.ClosedForMaintenance
                timestamp    = '2023-10-27 10:00'
                imageUrl     = 'https://example.com/nulltest.jpg'
            } )

        $providerMock = {
            param($Title, $Message, $Type)
            $script:ProviderCalled = $true
            $script:ProviderArgs = @{ Title = $Title; Message = $Message; Type = $Type }
        }

        Invoke-BridgeClosedNotification -CurrentState $state -ApiKey 'fakekey' -Configuration $script:Config -NotificationProvider $providerMock

        $script:ProviderCalled | Should -BeTrue
    }

    It -Name 'Χρησιμοποιεί NotificationProvider αντί Pushover όταν παρέχεται' -Test {

            $script:providerCalled = $false
            $script:providerTitle = ''
            $script:providerMessage = ''

            $provider = {
                param([string]$Title, [string]$Message, [string]$Type)
                $null = $Type
                $script:providerCalled = $true
                $script:providerTitle = $Title
                $script:providerMessage = $Message
            }

            $entry = [pscustomobject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = 'Κλειστή για συντήρηση'
                timestamp    = (Get-Date)
                imageUrl     = 'https://example.com/image.jpg'
            }

            Mock -CommandName Send-BridgePushover -MockWith { throw 'Δεν έπρεπε να κληθεί Pushover!' }
            Mock -CommandName Write-BridgeLog -MockWith { }

            Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($entry) -ApiKey 'x' -NotificationProvider $provider

            $script:providerCalled | Should -BeTrue
            $script:providerTitle | Should -BeLike -ExpectedValue '*κλειστή για συντήρηση*'
        }

        It -Name 'Ξεχωρίζει μελλοντικό πρόγραμμα κλεισίματος χωρίς να δηλώνει ότι η γέφυρα έκλεισε ήδη' -Test {
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith {
                return [pscustomobject]@{
                    ScheduleState = 'Future'
                    From          = '25/04/2025 10:00'
                    To            = '25/04/2025 11:00'
                    ClosedFor     = '1 ώρα'
                    OpensIn       = ''
                    Note1         = ''
                    Note2         = 'Η γέφυρα θα κλείσει στις 10:00 για 1 ώρα.'
                }
            }
            Mock -CommandName Write-BridgeLog -MockWith { }

            $script:futureTitle = ''
            $script:futureMessage = ''
            $provider = {
                param([string]$Title, [string]$Message, [string]$Type)
                $null = $Type
                $script:futureTitle = $Title
                $script:futureMessage = $Message
            }

            $entry = [pscustomobject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = 'Κλειστή με πρόγραμμα'
                Timestamp    = '2025-04-25T09:00:00'
                ImageUrl     = 'https://example.com/future.jpg'
            }

            Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($entry) -ApiKey 'x' -NotificationProvider $provider

            $script:futureTitle | Should -Match -RegularExpression 'θα κλείσει'
            $script:futureTitle | Should -Not -Match -RegularExpression 'έκλεισε$'
            $script:futureMessage | Should -Match -RegularExpression 'Η γέφυρα θα κλείσει στις 10:00'
            $script:futureMessage | Should -Not -Match -RegularExpression 'Ανοίγει σε:'
        }

        It -Name 'Συμπεριλαμβάνει το Note2 και το Ανοίγει σε για ενεργό κλείσιμο' -Test {
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith {
                return [pscustomobject]@{
                    ScheduleState = 'Active'
                    From          = '25/04/2025 10:00'
                    To            = '25/04/2025 11:00'
                    ClosedFor     = '1 ώρα'
                    OpensIn       = '45 λεπτά'
                    Note1         = 'Είναι προτιμότερο να μην περιμένεις'
                    Note2         = 'Η γέφυρα είναι ήδη κλειστή από τις 10:00.'
                }
            }
            Mock -CommandName Write-BridgeLog -MockWith { }

            $script:activeTitle = ''
            $script:activeMessage = ''
            $provider = {
                param([string]$Title, [string]$Message, [string]$Type)
                $null = $Type
                $script:activeTitle = $Title
                $script:activeMessage = $Message
            }

            $entry = [pscustomobject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = 'Κλειστή με πρόγραμμα'
                Timestamp    = '2025-04-25T10:15:00'
                ImageUrl     = 'https://example.com/active.jpg'
            }

            Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($entry) -ApiKey 'x' -NotificationProvider $provider

            $script:activeTitle | Should -Be -ExpectedValue '🚧 Η γέφυρα Ισθμία έκλεισε'
            $script:activeMessage | Should -Match -RegularExpression 'Ανοίγει σε: 45 λεπτά'
            $script:activeMessage | Should -Match -RegularExpression 'Σημείωση: Είναι προτιμότερο να μην περιμένεις'
            $script:activeMessage | Should -Match -RegularExpression 'Η γέφυρα είναι ήδη κλειστή από τις 10:00\.'
        }

        It -Name 'Ξεχωρίζει ληγμένο πρόγραμμα κλεισίματος χωρίς να δηλώνει ότι η γέφυρα έκλεισε' -Test {
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith {
                return [pscustomobject]@{
                    ScheduleState = 'Expired'
                    From          = '25/04/2025 10:00'
                    To            = '25/04/2025 11:00'
                    ClosedFor     = 'Ολοκληρώθηκε'
                    OpensIn       = 'Τώρα'
                    Note1         = 'Η γέφυρα έχει ανοίξει ή το χρονικό διάστημα έχει παρέλθει.'
                    Note2         = 'Η γέφυρα είναι ανοιχτή.'
                }
            }
            Mock -CommandName Write-BridgeLog -MockWith { }

            $script:expiredTitle = ''
            $script:expiredMessage = ''
            $provider = {
                param([string]$Title, [string]$Message, [string]$Type)
                $null = $Type
                $script:expiredTitle = $Title
                $script:expiredMessage = $Message
            }

            $entry = [pscustomobject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = 'Κλειστή με πρόγραμμα'
                Timestamp    = '2025-04-25T11:15:00'
                ImageUrl     = 'https://example.com/expired.jpg'
            }

            Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($entry) -ApiKey 'x' -NotificationProvider $provider

            $script:expiredTitle | Should -Match -RegularExpression 'ολοκληρώθηκε'
            $script:expiredTitle | Should -Not -Match -RegularExpression 'έκλεισε$'
            $script:expiredMessage | Should -Match -RegularExpression 'Η γέφυρα είναι ανοιχτή\.'
        }

        It -Name 'Εμπλουτίζει επιτόπου εγγραφή PSCustomObject με όλα τα πεδία OCR' -Test {
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith {
                return [pscustomobject]@{
                    Bridge        = 'Ισθμία'
                    ScheduleState = 'Active'
                    From          = '25/04/2025 10:00'
                    To            = '25/04/2025 11:00'
                    ClosedFor     = '1 ώρα'
                    OpensIn       = '45 λεπτά'
                    Note1         = 'Σημείωση 1'
                    Note2         = 'Σημείωση 2'
                }
            }
            Mock -CommandName Send-BridgePushover -MockWith { }
            Mock -CommandName Write-BridgeLog -MockWith { }

            $entry = [pscustomobject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = 'Κλειστή με πρόγραμμα'
                Timestamp    = '2025-04-25T10:15:00'
                ImageUrl     = 'https://example.com/active.jpg'
            }

            Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($entry) -ApiKey 'x' -PoUserKey 'u' -PoApiKey 'p'

            $entry.ScheduleState | Should -Be -ExpectedValue 'Active'
            $entry.From | Should -Be -ExpectedValue '25/04/2025 10:00'
            $entry.To | Should -Be -ExpectedValue '25/04/2025 11:00'
            $entry.ClosedFor | Should -Be -ExpectedValue '1 ώρα'
            $entry.OpensIn | Should -Be -ExpectedValue '45 λεπτά'
            $entry.Note1 | Should -Be -ExpectedValue 'Σημείωση 1'
            $entry.Note2 | Should -Be -ExpectedValue 'Σημείωση 2'
        }

        It -Name 'Εμπλουτίζει επιτόπου εγγραφή hashtable με όλα τα πεδία OCR' -Test {
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith {
                return [pscustomobject]@{
                    Bridge        = 'Ποσειδωνία'
                    ScheduleState = 'Future'
                    From          = '25/04/2025 12:00'
                    To            = '25/04/2025 13:00'
                    ClosedFor     = '1 ώρα'
                    OpensIn       = ''
                    Note1         = ''
                    Note2         = 'Η γέφυρα θα κλείσει στις 12:00 για 1 ώρα.'
                }
            }
            Mock -CommandName Send-BridgePushover -MockWith { }
            Mock -CommandName Write-BridgeLog -MockWith { }

            $entry = @{
                GefyraName   = 'Ποσειδωνία'
                GefyraStatus = 'Κλειστή με πρόγραμμα'
                Timestamp    = '2025-04-25T11:30:00'
                ImageUrl     = 'https://example.com/future.jpg'
            }

            Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($entry) -ApiKey 'x' -PoUserKey 'u' -PoApiKey 'p'

            $entry['ScheduleState'] | Should -Be -ExpectedValue 'Future'
            $entry['From'] | Should -Be -ExpectedValue '25/04/2025 12:00'
            $entry['To'] | Should -Be -ExpectedValue '25/04/2025 13:00'
            $entry['ClosedFor'] | Should -Be -ExpectedValue '1 ώρα'
            $entry['OpensIn'] | Should -Be -ExpectedValue ''
            $entry['Note1'] | Should -Be -ExpectedValue ''
            $entry['Note2'] | Should -Be -ExpectedValue 'Η γέφυρα θα κλείσει στις 12:00 για 1 ώρα.'
        }

        It -Name 'Δεν τροποποιεί την εγγραφή όταν το OCR επιστρέφει $null' -Test {
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith { return $null }
            Mock -CommandName Send-BridgePushover -MockWith { }
            Mock -CommandName Write-BridgeLog -MockWith { }

            $psEntry = [pscustomobject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = 'Κλειστή με πρόγραμμα'
                Timestamp    = '2025-04-25T10:15:00'
                ImageUrl     = 'https://example.com/null.jpg'
            }
            $htEntry = @{
                GefyraName   = 'Ποσειδωνία'
                GefyraStatus = 'Κλειστή με πρόγραμμα'
                Timestamp    = '2025-04-25T10:15:00'
                ImageUrl     = 'https://example.com/null2.jpg'
            }

            { Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($psEntry, $htEntry) -ApiKey 'x' -PoUserKey 'u' -PoApiKey 'p' } | Should -Not -Throw

            $psEntry.PSObject.Properties['ScheduleState'] | Should -BeNullOrEmpty
            $psEntry.PSObject.Properties['From'] | Should -BeNullOrEmpty
            $htEntry.ContainsKey('ScheduleState') | Should -BeFalse
            $htEntry.ContainsKey('From') | Should -BeFalse
        }

        It -Name 'Backfills missing ImageHash from OCR result for both PSCustomObject and hashtable entries' -Test {
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith {
                return [pscustomobject]@{
                    ScheduleState = 'Future'
                    From          = '25/12/2099 10:00'
                    To            = '25/12/2099 11:00'
                    ClosedFor     = '1 ώρα'
                    OpensIn       = ''
                    Note1         = ''
                    Note2         = 'Η γέφυρα θα κλείσει στις 10:00 για 1 ώρα.'
                    ImageHash     = 'BACKFILLEDHASH123'
                }
            }
            Mock -CommandName Send-BridgePushover -MockWith { }
            Mock -CommandName Write-BridgeLog -MockWith { }

            $psEntry = [pscustomobject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                Timestamp    = '2025-04-25T10:15:00'
                ImageUrl     = 'https://example.com/schedule.jpg'
                ImageHash    = $null
            }
            $htEntry = @{
                GefyraName   = 'Ποσειδωνία'
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                Timestamp    = '2025-04-25T10:15:00'
                ImageUrl     = 'https://example.com/schedule2.jpg'
                ImageHash    = $null
            }

            Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($psEntry, $htEntry) -ApiKey 'x' -PoUserKey 'u' -PoApiKey 'p'

            $psEntry.ImageHash | Should -BeExactly -ExpectedValue 'BACKFILLEDHASH123'
            $htEntry['ImageHash'] | Should -BeExactly -ExpectedValue 'BACKFILLEDHASH123'
        }

        It -Name 'Still delivers the OCR fallback alert and records FallbackNotifiedImageHash when error logging fails' -Test {
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith { throw [System.Net.Http.HttpRequestException]::new('Transient OCR outage') }
            Mock -CommandName Send-BridgePushover -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Write-BridgeLog -ParameterFilter { $Stage -eq 'Σφάλμα' } -MockWith {
                throw [System.IO.IOException]::new('Disk full during OCR error log')
            }
            Mock -CommandName Write-Warning -MockWith {}

            $entry = [pscustomobject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                ImageUrl     = 'https://example.com/schedule.jpg'
                ImageHash    = 'HASHLOGFAIL'
            }

            { Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($entry) -ApiKey 'x' -PoUserKey 'u' -PoApiKey 'p' } | Should -Not -Throw

            $entry.ImageHash | Should -BeNullOrEmpty
            $entry.FallbackNotifiedImageHash | Should -BeExactly -ExpectedValue 'HASHLOGFAIL'
            Should -Invoke -CommandName Send-BridgePushover -Times 1 -Exactly -Scope It
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Disk full during OCR error log*' }
        }

        It -Name 'Extracts schedule fields when OCR result is an IDictionary hashtable' -Test {
            $dictOcr = @{
                ScheduleState = 'Active'
                From          = '01/01/2030 10:00'
                To            = '01/01/2030 11:00'
                ClosedFor     = '1 ώρα'
                OpensIn       = '30 λεπτά'
                Note1         = 'Σημείωση 1'
                Note2         = 'Σημείωση 2'
            }
            $entry = [pscustomobject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
            }
            Set-BridgeEntryOcrMetadata -Entry $entry -OcrResult $dictOcr
            $content = Get-BridgeScheduledNotificationContent -Entry $entry -OcrResult $dictOcr
            $entry.From | Should -BeExactly -ExpectedValue '01/01/2030 10:00'
            $content.Message | Should -Match -RegularExpression '01/01/2030 11:00'
        }

        It -Name 'Classifies expired closures via either ScheduleState or ClosedFor and suppresses OpensIn and Note1 when Future or empty' -Test {
            $entry = [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $script:Config.Statuses.ClosedWithSchedule }

            $expByState = @{ ScheduleState = 'Expired'; From = '01/01/2020 10:00'; To = '01/01/2020 12:00'; ClosedFor = '2 ώρες'; OpensIn = '10 λεπτά'; Note1 = 'Ν1'; Note2 = '' }
            $c1 = Get-BridgeScheduledNotificationContent -Entry $entry -OcrResult $expByState
            $c1.Message | Should -Not -Match -RegularExpression 'Ανοίγει σε:'

            $expByText = @{ ScheduleState = 'Active'; From = '01/01/2020 10:00'; To = '01/01/2020 12:00'; ClosedFor = 'Ολοκληρώθηκε'; OpensIn = '10 λεπτά'; Note1 = 'Ν1'; Note2 = '' }
            $c2 = Get-BridgeScheduledNotificationContent -Entry $entry -OcrResult $expByText
            $c2.Message | Should -Not -Match -RegularExpression 'Ανοίγει σε:'

            $activeNoOpensIn = @{ ScheduleState = 'Active'; From = '01/01/2030 10:00'; To = '01/01/2030 12:00'; ClosedFor = '2 ώρες'; OpensIn = ''; Note1 = ''; Note2 = '' }
            $c3 = Get-BridgeScheduledNotificationContent -Entry $entry -OcrResult $activeNoOpensIn
            $c3.Message | Should -Not -Match -RegularExpression 'Ανοίγει σε:'
            $c3.Message | Should -Not -Match -RegularExpression 'Σημείωση:'

            $futureWithNotes = @{ ScheduleState = 'Future'; From = '01/01/2030 10:00'; To = '01/01/2030 12:00'; ClosedFor = '2 ώρες'; OpensIn = '3 ώρες'; Note1 = 'Προσωρινή'; Note2 = '' }
            $c4 = Get-BridgeScheduledNotificationContent -Entry $entry -OcrResult $futureWithNotes
            $c4.Title | Should -Match -RegularExpression 'θα κλείσει'
            $c4.Message | Should -Not -Match -RegularExpression 'Ανοίγει σε:'
            $c4.Message | Should -Not -Match -RegularExpression 'Σημείωση:'
        }

        It -Name 'Redacts URL credentials, queries, and fragments in diagnostic logs and warnings during OCR failure' -Test {
            $captured = [System.Collections.Generic.List[string]]::new()
            Mock -CommandName Write-BridgeLog -MockWith { param($Message) $captured.Add([string]$Message) }
            Mock -CommandName Write-Warning -MockWith { param($Message) $captured.Add([string]$Message) }
            Mock -CommandName Send-BridgePushover -MockWith {}
            Mock -CommandName Invoke-BridgeOCRGoogleCloud -MockWith {
                throw 'Request failed for https://user:secret99@www.topvision.gr/dioriga/schedule.php?token=LEAK123#frag'
            }

            $entry = [pscustomobject]@{
                GefyraName   = 'Ισθμία'
                GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                Timestamp    = '2026-12-25T10:00:00Z'
                ImageUrl     = 'https://user:secret99@www.topvision.gr/dioriga/schedule.php?token=LEAK123#frag'
                ImageHash    = 'REDACTHASH'
            }
            Invoke-BridgeClosedNotification -Configuration $script:Config -CurrentState @($entry) -ApiKey 'x' -PoUserKey 'u' -PoApiKey 'p'

            $combined = $captured -join "`n"
            $combined | Should -Match -RegularExpression 'https://www\.topvision\.gr/dioriga/schedule\.php'
            $combined | Should -Not -Match -RegularExpression 'secret99|LEAK123|#frag'
        }

    }

}
}

