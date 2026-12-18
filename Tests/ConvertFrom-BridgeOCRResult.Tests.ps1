

Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
Describe -Name 'Δοκιμές ConvertFrom-BridgeOCRResult' -Fixture {

    BeforeAll -Scriptblock {
        $script:Config = New-BridgeConfiguration
    }

    Mock -CommandName Write-BridgeLog -MockWith {}

    Context -Name 'Όταν η ανάλυση OCR κειμένου αποτυγχάνει' -Fixture {

        It -Name 'Πρέπει να επιστρέφει $null όταν δεν βρίσκονται textAnnotations' -Test {
            $mockApiResponse = @{
                responses = @(
                    @{
                        textAnnotations = @()
                    }
                )
            }
            $res = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $mockApiResponse
            $res | Should -BeNullOrEmpty
        }





        It -Name 'Warns and returns no result when <Shape> omits textAnnotations' -ForEach @(
            @{ Shape = 'JSON'; Response = ('{"responses":[{}]}' | ConvertFrom-Json) }
            @{ Shape = 'a hashtable'; Response = @{ responses = @(@{}) } }
        ) -Test {
            Mock -CommandName Write-BridgeLog -MockWith {}

            $result = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $Response -ErrorAction Stop

            $result | Should -BeNullOrEmpty
            Should -Invoke -CommandName Write-BridgeLog -Times 1 -Exactly -Scope It -ParameterFilter {
                $Level -eq 'Warning' -and $Message -like '*textAnnotations*'
            }
        }

        It -Name 'Retains a usable schedule when an image also reports an error' -Test {
            Mock -CommandName Write-BridgeLog -MockWith {}
            $response = ConvertFrom-Json -InputObject '{"responses":[{"error":{"code":14},"textAnnotations":[{"description":"15/01/2030 11:30 to 15/01/2030 12:00"}]}]}'
            $result = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $response
            $result.To | Should -BeExactly -ExpectedValue '15/01/2030 12:00'
        }

        It -Name 'Πρέπει να επιστρέφει $null για κενό κείμενο OCR' -Test {
            $mockApiResponse = @{
                responses = @(
                    @{
                        textAnnotations = @(
                            @{ description = '' }
                        )
                    }
                )
            }
            Mock -CommandName Write-Verbose -MockWith {}
            Mock -CommandName Write-Warning -MockWith {}
            $res = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $mockApiResponse
            $res | Should -BeNullOrEmpty
        }

    }

    It -Name 'πρέπει να καλεί το Write-BridgeLog όταν δεν βρίσκεται το εύρος χρόνου' -Test {
        $mockApiResponse = @{
            responses = @(
                @{
                    textAnnotations = @(
                        @{ description = 'Από 01/01/2025 10:00 Έως 01/01/2025 10:30' }
                    )
                }
            )
        }
        Mock -CommandName ConvertTo-BridgeTimeRange -MockWith { return $null }
        Mock -CommandName Write-BridgeLog -MockWith {}

        ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $mockApiResponse

        Should -Invoke -CommandName Write-BridgeLog -ParameterFilter { $Message -like '*Δεν κατέστη δυνατή η ανάλυση χρονικού διαστήματος*' } -Times 1 -Exactly -Scope It
    }

    It -Name 'πρέπει να επιστρέφει κενό πίνακα όταν δεν βρίσκεται το εύρος χρόνου' -Test {


        $mockApiResponse = @{

            responses = @(

                @{

                    textAnnotations = @(

                        @{ description = 'Από 01/01/2025 10:00 Έως 01/01/2025 10:30' }

                    )

                }

            )

        }


        Mock -CommandName ConvertTo-BridgeTimeRange -MockWith { return $null }


        $result = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $mockApiResponse


        $result | Should -Be -ExpectedValue @()

    }

    It -Name 'Keeps a closure active with twenty seconds left' -Test {
        $config = New-BridgeConfiguration
        $config.Defaults.TimezoneIds = @('UTC')
        Mock -CommandName Get-Date -MockWith { [datetime]::new(2030, 1, 15, 11, 59, 40, [DateTimeKind]::Utc) }
        Mock -CommandName Write-BridgeLog -MockWith {}
        $response = @{ responses = @(@{ textAnnotations = @(@{ description = '15/01/2030 11:30 to 15/01/2030 12:00' }) }) }

        $result = ConvertFrom-BridgeOCRResult -Configuration $config -ApiResponse $response

        $result.ScheduleState | Should -BeExactly -ExpectedValue 'Active'
        $result.Note1 | Should -BeExactly -ExpectedValue $config.AdviceMessages.Wait
    }

        It -Name 'Returns Expired exactly at the scheduled reopening time' -Test {
        $config = New-BridgeConfiguration
        $config.Defaults.TimezoneIds = @('UTC')
        Mock -CommandName Get-Date -MockWith { [datetime]::new(2030, 1, 15, 12, 0, 0, [DateTimeKind]::Utc) }
        Mock -CommandName Write-BridgeLog -MockWith {}
        $response = @{ responses = @(@{ textAnnotations = @(@{ description = '15/01/2030 11:30 έως 15/01/2030 12:00' }) }) }

        $result = ConvertFrom-BridgeOCRResult -Configuration $config -ApiResponse $response

        $result.ScheduleState | Should -BeExactly -ExpectedValue 'Expired'
        $result.OpensIn | Should -BeExactly -ExpectedValue 'Τώρα'
    }

    It -Name 'Returns $null and warns when logging an empty OCR response fails' -Test {
        Mock -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Log disk full') }
        Mock -CommandName Write-Warning -MockWith {}

        $result = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse ([pscustomobject]@{ responses = @([pscustomobject]@{}) })

        $result | Should -BeNullOrEmpty
        Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Log disk full*' }
    }

    It -Name 'Applies DST schedule rules consistently (<Case>)' -ForEach @(
        @{ Case = 'ambiguous end time during first pass'; NowUtc = [datetime]::new(2026, 10, 25, 0, 45, 0, [DateTimeKind]::Utc); Description = '25/10/2026 01:00 25/10/2026 03:30'; ExpectedState = 'Active'; ExpectedOpensIn = '45 λεπτά'; ExpectedClosedFor = '3 ώρες, 30 λεπτά' }
        @{ Case = 'ambiguous start time during first pass'; NowUtc = [datetime]::new(2026, 10, 25, 0, 30, 0, [DateTimeKind]::Utc); Description = '25/10/2026 03:15 25/10/2026 04:30'; ExpectedState = 'Active'; ExpectedOpensIn = '120 λεπτά'; ExpectedClosedFor = '2 ώρες, 15 λεπτά' }
        @{ Case = 'both bounds ambiguous same order keeps 30m duration'; NowUtc = [datetime]::new(2026, 10, 25, 1, 20, 0, [DateTimeKind]::Utc); Description = '25/10/2026 03:10 - 25/10/2026 03:40'; ExpectedState = 'Active'; ExpectedOpensIn = '20 λεπτά'; ExpectedClosedFor = '30 λεπτά' }
        @{ Case = 'fold-crossing 03:30 to 03:15 keeps 45m duration'; NowUtc = [datetime]::new(2026, 10, 25, 0, 45, 0, [DateTimeKind]::Utc); Description = 'Από 25/10/2026 03:30 έως 25/10/2026 03:15'; ExpectedState = 'Active'; ExpectedOpensIn = '30 λεπτά'; ExpectedClosedFor = '45 λεπτά' }
        @{ Case = 'fold-crossing 03:30 to 03:30 keeps 60m duration'; NowUtc = [datetime]::new(2026, 10, 25, 0, 45, 0, [DateTimeKind]::Utc); Description = 'Από 25/10/2026 03:30 έως 25/10/2026 03:30'; ExpectedState = 'Active'; ExpectedOpensIn = '45 λεπτά'; ExpectedClosedFor = '1 ώρα' }
        @{ Case = 'spring-forward invalid wall time'; NowUtc = [datetime]::new(2030, 3, 31, 1, 15, 0, [DateTimeKind]::Utc); Description = '31/03/2030 02:30 31/03/2030 03:30'; ExpectedState = 'Active'; ExpectedOpensIn = '15 λεπτά'; ExpectedClosedFor = '1 ώρα' }
        @{ Case = 'spring-forward positive interval after normalization'; NowUtc = [datetime]::new(2030, 3, 31, 1, 30, 0, [DateTimeKind]::Utc); Description = '31/03/2030 03:15 31/03/2030 05:00'; ExpectedState = 'Active'; ExpectedOpensIn = '30 λεπτά'; ExpectedClosedFor = '45 λεπτά' }
        @{ Case = 'spring-forward reversed UTC interval rejected'; NowUtc = [datetime]::new(2030, 3, 31, 1, 0, 0, [DateTimeKind]::Utc); Description = '31/03/2030 03:45 31/03/2030 04:15'; ExpectedState = $null; ExpectedOpensIn = $null; ExpectedClosedFor = $null }
        @{ Case = 'spring-forward collapsed UTC interval rejected'; NowUtc = [datetime]::new(2030, 3, 31, 1, 0, 0, [DateTimeKind]::Utc); Description = '31/03/2030 03:59 31/03/2030 04:59'; ExpectedState = $null; ExpectedOpensIn = $null; ExpectedClosedFor = $null }
    ) -Test {
        $config = New-BridgeConfiguration
        $config.Defaults.TimezoneIds = @('GTB Standard Time', 'Europe/Athens')
        Mock -CommandName Get-Date -MockWith { return $NowUtc }.GetNewClosure()
        Mock -CommandName Write-BridgeLog -MockWith {}
        $result = ConvertFrom-BridgeOCRResult -Configuration $config -ApiResponse @{ responses = @(@{ textAnnotations = @(@{ description = $Description }) }) }

        if ($null -eq $ExpectedState) {
            $result | Should -BeNullOrEmpty
            Should -Invoke -CommandName Write-BridgeLog -Times 1 -Exactly -Scope It -ParameterFilter { $Stage -eq 'Σφάλμα' -and $Level -eq 'Warning' }
            return
        }
        $result.ScheduleState | Should -BeExactly -ExpectedValue $ExpectedState
        $result.OpensIn | Should -BeExactly -ExpectedValue $ExpectedOpensIn
        $result.ClosedFor | Should -BeExactly -ExpectedValue $ExpectedClosedFor
    }

    It -Name 'επιστρέφει προειδοποίηση με ώρα κλεισίματος' -Test {

        $mockResponse = @{

            responses = @(

                @{ textAnnotations = @(@{ description = '25/04/2025 23:00 έως 26/04/2025 00:00' }) }

            )

        }



        Mock -CommandName ConvertTo-BridgeTimeRange -MockWith {
            $tz = try { [System.TimeZoneInfo]::FindSystemTimeZoneById('Europe/Athens') } catch { [System.TimeZoneInfo]::FindSystemTimeZoneById('GTB Standard Time') }
            $athensNow = [System.TimeZoneInfo]::ConvertTimeFromUtc((Get-Date).ToUniversalTime(), $tz)
            [pscustomobject]@{
                From      = $athensNow.AddMinutes(60)
                To        = $athensNow.AddMinutes(90)
                ClosedFor = [timespan]::FromMinutes(30)
            }
        }



        Mock -CommandName ConvertTo-BridgeClosedDuration -MockWith { '30 λεπτά' }

        Mock -CommandName Get-BridgeStatusAdvice -MockWith { 'Επέστρεψε μετά τις 00:00' }

        $result = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $mockResponse

        $result.Note2 | Should -Match -RegularExpression 'θα κλείσει στις'
        $result.ScheduleState | Should -Be -ExpectedValue 'Future'
        $result.OpensIn | Should -BeNullOrEmpty

    }

    It -Name 'επιστρέφει μήνυμα ότι η γέφυρα είναι ήδη κλειστή' -Test {

        $mockResponse = @{

            responses = @(

                @{ textAnnotations = @(@{ description = '25/04/2025 14:00 έως 25/04/2025 14:30' }) }

            )

        }



        Mock -CommandName ConvertTo-BridgeTimeRange -MockWith {
            $tz = try { [System.TimeZoneInfo]::FindSystemTimeZoneById('Europe/Athens') } catch { [System.TimeZoneInfo]::FindSystemTimeZoneById('GTB Standard Time') }
            $athensNow = [System.TimeZoneInfo]::ConvertTimeFromUtc((Get-Date).ToUniversalTime(), $tz)
            [pscustomobject]@{
                From      = $athensNow.AddMinutes(-20)
                To        = $athensNow.AddMinutes(10)
                ClosedFor = [timespan]::FromMinutes(30)
            }
        }



        Mock -CommandName ConvertTo-BridgeClosedDuration -MockWith { '30 λεπτά' }

        Mock -CommandName Get-BridgeStatusAdvice -MockWith { 'Κατέβα για καφέ' }

        $result = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $mockResponse

        $result.Note2 | Should -Match -RegularExpression 'ήδη κλειστή από τις'
        $result.ScheduleState | Should -Be -ExpectedValue 'Active'
        $result.OpensIn | Should -Match -RegularExpression 'λεπτά'

    }

    It -Name 'Καταγράφει επιτυχές μήνυμα κατά την επιτυχή OCR ανάλυση' -Test {

        $calledMessage = $null

        Mock -CommandName Write-BridgeLog -MockWith {

            param($Stage, $Message, $Level, $Configuration)

            $null = $Stage; $null = $Level; $null = $Configuration

            if ($Message -like '*Επιτυχής ανάλυση*' -or $Message -like '*No text annotations*') {

                $script:calledMessage = $Message

            }

        }

        $mockResponse = @{

            responses = @(

                @{ textAnnotations = @(@{ description = '25/04/2025 14:00 έως 25/04/2025 14:30' }) }

            )

        }

        Mock -CommandName ConvertTo-BridgeTimeRange -MockWith { [pscustomobject]@{

                From      = [datetime]::ParseExact('25/04/2025 14:00', 'dd/MM/yyyy HH:mm', $null)

                To        = [datetime]::ParseExact('25/04/2025 14:30', 'dd/MM/yyyy HH:mm', $null)

                ClosedFor = [timespan]::FromMinutes(30)

            } }

        Mock -CommandName ConvertTo-BridgeClosedDuration -MockWith { '30 λεπτά' }

        Mock -CommandName Get-BridgeStatusAdvice -MockWith { 'Επέστρεψε μετά τις 00:00' }



        $null = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $mockResponse



        $script:calledMessage | Should -Not -Match -RegularExpression 'No text annotations'

        $script:calledMessage | Should -Match -RegularExpression 'Επιτυχής ανάλυση'

    }

}

Describe -Name 'ConvertFrom-BridgeOCRResult - Καταγραφή σφάλματος ανάλυσης κειμένου' -Fixture {

    BeforeAll -Scriptblock {
        $script:Config = New-BridgeConfiguration
    }

    It -Name 'Πρέπει να καλει το Write-BridgeLog και να επιστρέφει $null όταν αποτυγχάνει η ανάλυση OCR' -Test {
        Mock -CommandName Write-BridgeLog -MockWith {}
        $mockApiResponse = @{
            responses = @(
                @{
                    textAnnotations = @(
                        @{ description = $null }
                    )
                }
            )
        }
        $res = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $mockApiResponse
        $res | Should -BeNullOrEmpty
        Should -Invoke -CommandName Write-BridgeLog -ParameterFilter { $Stage -eq 'Σφάλμα' } -Times 1 -Exactly -Scope It
    }

    It -Name 'Formats persisted From and To with InvariantCulture under de-DE so scheduled reopening triggers' -Test {
        Mock -CommandName Write-BridgeLog -MockWith {}
        $prevCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('de-DE')
            Mock -CommandName Get-Date -MockWith { [datetime]::new(2026, 4, 2, 10, 0, 0, [DateTimeKind]::Utc) }
            $apiResponse = @{
                responses = @(
                    @{
                        textAnnotations = @(
                            @{ description = '02/04/2026 10:00 - 02/04/2026 12:00' }
                        )
                    }
                )
            }
            $parsed = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $apiResponse
        } finally {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture
        }

        $parsed | Should -Not -BeNullOrEmpty
        $parsed.From | Should -Be -ExpectedValue '02/04/2026 10:00'
        $parsed.To | Should -Be -ExpectedValue '02/04/2026 12:00'

        Mock -CommandName Get-Date -MockWith { [datetime]::new(2026, 4, 2, 15, 0, 0, [DateTimeKind]::Utc) }
        $prevBridge = [PSCustomObject]@{
            GefyraName   = 'Ισθμία'
            GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
            ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-isthmia.php?1'
            To           = $parsed.To
        }
        $currBridge = [PSCustomObject]@{
            GefyraName   = 'Ισθμία'
            GefyraStatus = $script:Config.Statuses.Open
            ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php?2'
        }
        Test-BridgeScheduledOpening -PreviousBridge $prevBridge -CurrentBridge $currBridge -Configuration $script:Config | Should -BeFalse
        $prevBridge | Add-Member -NotePropertyName Observation -NotePropertyValue ([PSCustomObject]@{ Status = $script:Config.Statuses.Open; ReopeningConfirmed = $false; ConsecutiveOpenCount = 1 }) -Force
        Test-BridgeScheduledOpening -PreviousBridge $prevBridge -CurrentBridge $currBridge -Configuration $script:Config | Should -BeTrue
    }

    It -Name 'Normalizes invalid Athens DST spring-forward end time so reopening triggers after closure ends' -Test {
        Mock -CommandName Write-BridgeLog -MockWith {}
        Mock -CommandName Get-Date -MockWith { [datetime]::new(2026, 3, 29, 0, 15, 0, [DateTimeKind]::Utc) }
        $apiResponse = @{
            responses = @(
                @{
                    textAnnotations = @(
                        @{ description = '29/03/2026 02:00 - 29/03/2026 03:30' }
                    )
                }
            )
        }
        $parsed = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $apiResponse

        $parsed | Should -Not -BeNullOrEmpty
        $parsed.To | Should -Be -ExpectedValue '29/03/2026 04:30'

        Mock -CommandName Get-Date -MockWith { [datetime]::new(2026, 3, 30, 10, 0, 0, [DateTimeKind]::Utc) }
        $prevBridge = [PSCustomObject]@{
            GefyraName   = 'Ισθμία'
            GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
            ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-isthmia.php?1'
            To           = $parsed.To
        }
        $currBridge = [PSCustomObject]@{
            GefyraName   = 'Ισθμία'
            GefyraStatus = $script:Config.Statuses.Open
            ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php?2'
        }
        Test-BridgeScheduledOpening -PreviousBridge $prevBridge -CurrentBridge $currBridge -Configuration $script:Config | Should -BeFalse
        $prevBridge | Add-Member -NotePropertyName Observation -NotePropertyValue ([PSCustomObject]@{ Status = $script:Config.Statuses.Open; ReopeningConfirmed = $false; ConsecutiveOpenCount = 1 }) -Force
        Test-BridgeScheduledOpening -PreviousBridge $prevBridge -CurrentBridge $currBridge -Configuration $script:Config | Should -BeTrue
    }

    It -Name 'Falls back to default Athens timezones on empty array, guards empty responses under StrictMode, and marks exact now == From as Active' -Test {
        $tz = Resolve-BridgeScheduleTimeZone -TimezoneIds @()
        $tz | Should -Not -BeNullOrEmpty

        Set-StrictMode -Version Latest
        try {
            $emptyResp = [PSCustomObject]@{ responses = @() }
            (ConvertFrom-BridgeOCRResult -ApiResponse $emptyResp -Configuration $script:Config) | Should -BeNullOrEmpty
        } finally {
            Set-StrictMode -Off
        }

        Mock -CommandName Get-Date -MockWith { [datetime]::new(2030, 1, 15, 8, 0, 0, [DateTimeKind]::Utc) }
        $exactFromApi = [PSCustomObject]@{
            responses = @(
                [PSCustomObject]@{
                    textAnnotations = @(
                        [PSCustomObject]@{ description = "15/01/2030 10:00 έως 15/01/2030 12:00" }
                    )
                }
            )
        }
        $exactRes = ConvertFrom-BridgeOCRResult -ApiResponse $exactFromApi -Configuration $script:Config
        $exactRes | Should -Not -BeNullOrEmpty
        $exactRes.ScheduleState | Should -BeExactly -ExpectedValue 'Active'
    }

    It -Name 'Ceils non-zero seconds on serialized To to keep parity with Test-BridgeTimestampPassed' -Test {
        Mock -CommandName Write-BridgeLog -MockWith {}
        $config = New-BridgeConfiguration
        $config.Defaults.TimezoneIds = @('UTC')
        Mock -CommandName Get-Date -MockWith { [datetime]::new(2030, 1, 15, 11, 59, 30, [DateTimeKind]::Utc) }
        $apiResponse = [pscustomobject]@{
            responses = @([pscustomobject]@{
                textAnnotations = @([pscustomobject]@{ description = '15/01/2030 11:30:00 - 15/01/2030 11:59:59' })
            })
        }
        $parsed = ConvertFrom-BridgeOCRResult -Configuration $config -ApiResponse $apiResponse
        $parsed.ScheduleState | Should -BeExactly -ExpectedValue 'Active'
        $parsed.To | Should -BeExactly -ExpectedValue '15/01/2030 12:00'

        $check = Test-BridgeTimestampPassed -TimestampText $parsed.To -Configuration $config -ReferenceTimestamp '2030-01-15T11:59:30+00:00'
        $check.Valid | Should -BeTrue
        $check.Passed | Should -BeFalse
    }

    It -Name 'Falls back to fullTextAnnotation.text and handles empty responses safely' -Test {
        Mock -CommandName Write-BridgeLog -MockWith {}
        $fullTextResp = [pscustomobject]@{
            responses = @([pscustomobject]@{
                fullTextAnnotation = [pscustomobject]@{ text = '15/01/2030 10:00 - 15/01/2030 12:00' }
            })
        }
        $parsed = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $fullTextResp
        $parsed | Should -Not -BeNullOrEmpty
        $parsed.To | Should -BeExactly -ExpectedValue '15/01/2030 12:00'

        $emptyResp = [pscustomobject]@{ responses = @() }
        ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $emptyResp | Should -BeNullOrEmpty
    }

    It -Name 'Returns Valid false from Test-BridgeTimestampPassed when all configured timezones fail to resolve' -Test {
        $badTzCfg = New-BridgeConfiguration
        $badTzCfg.Defaults.TimezoneIds = @('NoSuch/Zone')
        $check = Test-BridgeTimestampPassed -TimestampText '01/01/2020 11:00' -Configuration $badTzCfg
        $check.Valid | Should -BeFalse
        $check.Passed | Should -BeFalse
    }

    It -Name 'Clamps far-future OCR schedule durations to Int32.MaxValue and shifts spring-forward gaps in Test-BridgeTimestampPassed' -Test {
        Mock -CommandName Write-BridgeLog -MockWith {}
        $farFutureResp = [pscustomobject]@{
            responses = @([pscustomobject]@{
                textAnnotations = @([pscustomobject]@{ description = '01/01/2020 10:00 - 01/01/7026 11:00' })
            })
        }
        $farResult = ConvertFrom-BridgeOCRResult -Configuration $script:Config -ApiResponse $farFutureResp
        $farResult | Should -Not -BeNullOrEmpty
        $farResult.ScheduleState | Should -BeExactly -ExpectedValue 'Active'
        $farResult.OpensIn | Should -BeExactly -ExpectedValue "$([int]::MaxValue) λεπτά"

        $beforeNormalized = Test-BridgeTimestampPassed -TimestampText '29/03/2026 03:30' -Configuration $script:Config -ReferenceTimestamp '2026-03-29T01:15:00Z'
        $beforeNormalized.Valid | Should -BeTrue
        $beforeNormalized.Passed | Should -BeFalse

        $afterNormalized = Test-BridgeTimestampPassed -TimestampText '29/03/2026 03:30' -Configuration $script:Config -ReferenceTimestamp '2030-01-01T00:00:00Z'
        $afterNormalized.Valid | Should -BeTrue
        $afterNormalized.Passed | Should -BeTrue
    }
}
}

