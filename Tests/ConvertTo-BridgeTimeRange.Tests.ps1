Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force



Describe -Name 'ConvertTo-BridgeTimeRange' -Fixture {

    BeforeAll -Scriptblock {
        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/ConvertTo-BridgeTimeRange.ps1"
        $script:Config = New-BridgeConfiguration

    }

    Context -Name 'Όταν το OCR κείμενο δεν περιέχει έγκυρες ημερομηνίες' -Fixture {

        It -Name 'Πρέπει να επιστρέφει $null "Δεν βρέθηκαν επαρκείς ημερομηνίες"' -Test {
            $fakeLines = @('άκυρο κείμενο χωρίς ημερομηνίες')
            $res = ConvertTo-BridgeTimeRange -Lines $fakeLines
            $res | Should -BeNullOrEmpty
        }

        It -Name 'Επιστρέφει $null όταν δίνονται μη αναγνωρίσιμες ημερομηνίες' -Test {
            $res = ConvertTo-BridgeTimeRange -Lines @('ΗμερομηνίεςΠουΔενΥπάρχουνΣανFormat')
            $res | Should -BeNullOrEmpty
        }

    }

    Context -Name 'Όταν οι ημερομηνίες είναι εκτός χρονολογικής σειράς στο OCR' -Fixture {

        It -Name 'Πρέπει να ταξινομεί τις ημερομηνίες χρονολογικά και να επιστρέφει θετικό ClosedFor' -Test {

            $lines = @(

                'Έως 25/04/2025 14:30',

                'Από 25/04/2025 14:00'

            )

            $result = ConvertTo-BridgeTimeRange -Lines $lines

            $result.From | Should -Be -ExpectedValue ([datetime]::ParseExact('25/04/2025 14:00', 'dd/MM/yyyy HH:mm', $null))

            $result.To | Should -Be -ExpectedValue ([datetime]::ParseExact('25/04/2025 14:30', 'dd/MM/yyyy HH:mm', $null))

            $result.ClosedFor | Should -Be -ExpectedValue ([timespan]'00:30:00')

        }

    }

    Context -Name 'Έλεγχος ανεπαρκών matches και εξαιρέσεων' -Fixture {

        It -Name 'Επιστρέφει $null όταν υπάρχει μόνο 1 ημερομηνία' -Test {
            $res = ConvertTo-BridgeTimeRange -Lines @('Μόνο μία: 25/04/2025 14:00')
            $res | Should -BeNullOrEmpty
        }

        It -Name 'Επιστρέφει $null όταν αποτυγχάνει το parse' -Test {
            $res = ConvertTo-BridgeTimeRange -Lines @('99/99/2025 14:00', '25/04/2025 14:00')
            $res | Should -BeNullOrEmpty
        }

        It -Name 'Returns $null when both parsed timestamps are identical' -Test {
            $res = ConvertTo-BridgeTimeRange -Lines @('15/01/2030 12:00 - 15/01/2030 12:00')
            $res | Should -BeNullOrEmpty
        }

        It -Name 'Selects the closure window rather than pairing a preceding header timestamp (<Case>)' -TestCases @(
            @{ Case = 'with Greek range keyword'; Text = 'Ανακοίνωση 15/01/2030 08:00 Από 15/01/2030 10:00 έως 15/01/2030 12:00' }
            @{ Case = 'without range separator'; Text = '15/01/2030 08:00 15/01/2030 10:00 15/01/2030 12:00' }
        ) -Test {
            param([string]$Case, [string]$Text)
            $null = $Case
            $result = ConvertTo-BridgeTimeRange -Lines @($Text)
            $result | Should -Not -BeNullOrEmpty
            $result.From | Should -Be -ExpectedValue ([datetime]::ParseExact('15/01/2030 10:00', 'dd/MM/yyyy HH:mm', $null))
            $result.To | Should -Be -ExpectedValue ([datetime]::ParseExact('15/01/2030 12:00', 'dd/MM/yyyy HH:mm', $null))
            $result.ClosedFor | Should -Be -ExpectedValue ([timespan]'02:00:00')
        }

    }

    Context -Name 'Όταν η πρώτη ημερομηνία είναι μεγαλύτερη της δεύτερης' -Fixture {

        It -Name 'Πρέπει να αντιστρέφει from και to' -Test {

            $lines = @(

                'Πρώτη: 25/04/2025 14:30',

                'Δεύτερη: 25/04/2025 14:00'

            )

            $result = ConvertTo-BridgeTimeRange -Lines $lines

            $result.From | Should -Be -ExpectedValue ([datetime]::ParseExact('25/04/2025 14:00', 'dd/MM/yyyy HH:mm', $null))

            $result.To | Should -Be -ExpectedValue ([datetime]::ParseExact('25/04/2025 14:30', 'dd/MM/yyyy HH:mm', $null))

        }

    }

    Context -Name 'Όταν τα ψηφία ημερομηνίας ή ώρας έχουν επιπλέον γειτονικά ψηφία' -Fixture {
        It -Name 'Rejects malformed timestamp digits without pairing a header timestamp (<Case>)' -ForEach @(
            @{ Case = 'both endpoints malformed'; Text = '115/01/2024 10:000 to 115/01/2024 12:000' }
            @{ Case = 'header with malformed range start'; Text = '15/01/2030 08:00 Από 15/01/2030 10:000 έως 15/01/2030 12:00' }
            @{ Case = 'header with malformed range end'; Text = '15/01/2030 08:00 Από 15/01/2030 10:00 έως 15/01/2030 12:000' }
            @{ Case = 'header with malformed start and no separator'; Text = '15/01/2030 08:00 15/01/2030 10:000 15/01/2030 12:00' }
            @{ Case = 'invalid seconds in range'; Text = '15/01/2030 10:00:99 - 15/01/2030 12:00:00' }
        ) -Test {
            $result = ConvertTo-BridgeTimeRange -Lines @($Text)
            $result | Should -BeNullOrEmpty
        }

        It -Name 'Parses valid HH:mm:ss timestamps cleanly' -Test {
            $result = ConvertTo-BridgeTimeRange -Lines @('15/01/2030 10:00:15 έως 15/01/2030 12:00:45')
            $result | Should -Not -BeNullOrEmpty
            $result.From | Should -Be -ExpectedValue ([datetime]::ParseExact('15/01/2030 10:00:15', 'dd/MM/yyyy HH:mm:ss', $null))
            $result.To | Should -Be -ExpectedValue ([datetime]::ParseExact('15/01/2030 12:00:45', 'dd/MM/yyyy HH:mm:ss', $null))
            $result.ClosedFor | Should -Be -ExpectedValue ([timespan]'02:00:30')
        }

        It -Name 'Rejects malformed To after a range connector and handles multi-word Greek connectors' -Test {
            ConvertTo-BridgeTimeRange -Lines @('Ανακοίνωση 15/01/2030 08:00 Από 15/01/2030 10:00 έως 15/01/2030 12.00') | Should -BeNullOrEmpty

            $greekRes = ConvertTo-BridgeTimeRange -Lines @('Ανακοίνωση 15/01/2030 08:00 Από 15/01/2030 10:00 έως και 15/01/2030 12:00 Εκτύπωση 15/01/2030 08:05')
            $greekRes | Should -Not -BeNullOrEmpty
            $greekRes.From.ToString('HH:mm') | Should -BeExactly -ExpectedValue '10:00'
            $greekRes.To.ToString('HH:mm') | Should -BeExactly -ExpectedValue '12:00'
        }

        It -Name 'Preserves autumn DST fall-back fold crossings and falls back cleanly when timezone IDs fail' -Test {
            $fold45 = ConvertTo-BridgeTimeRange -Lines @('Από 25/10/2026 03:30 έως 25/10/2026 03:15')
            $fold45 | Should -Not -BeNullOrEmpty
            $fold45.From.ToString('HH:mm') | Should -BeExactly -ExpectedValue '03:30'
            $fold45.To.ToString('HH:mm') | Should -BeExactly -ExpectedValue '03:15'
            $fold45.ClosedFor | Should -Be -ExpectedValue ([timespan]::FromMinutes(45))

            $fold60 = ConvertTo-BridgeTimeRange -Lines @('Από 25/10/2026 03:30 έως 25/10/2026 03:30') -TimezoneIds $null
            $fold60 | Should -Not -BeNullOrEmpty
            $fold60.ClosedFor | Should -Be -ExpectedValue ([timespan]::FromMinutes(60))

            $diffDayReversed = ConvertTo-BridgeTimeRange -Lines @('26/10/2026 03:30', '25/10/2026 03:15')
            $diffDayReversed.From.Day | Should -Be -ExpectedValue 25
            $diffDayReversed.To.Day | Should -Be -ExpectedValue 26

            ConvertTo-BridgeTimeRange -Lines @('Από 25/10/2026 03:30 έως 25/10/2026 03:30') -TimezoneIds @('NoSuch/Zone') | Should -BeNullOrEmpty
        }

        It -Name 'Parses single-digit dates and hours, 24:00 end-of-day, and multi-range OCR notices' -Test {
            $singleDigit = ConvertTo-BridgeTimeRange -Lines @('5/4/2026 9:30 - 5/4/2026 10:30')
            $singleDigit | Should -Not -BeNullOrEmpty
            $singleDigit.From.ToString('dd/MM/yyyy HH:mm') | Should -BeExactly -ExpectedValue '05/04/2026 09:30'
            $singleDigit.To.ToString('dd/MM/yyyy HH:mm') | Should -BeExactly -ExpectedValue '05/04/2026 10:30'

            $midnight24 = ConvertTo-BridgeTimeRange -Lines @('10/04/2026 22:00 - 10/04/2026 24:00')
            $midnight24 | Should -Not -BeNullOrEmpty
            $midnight24.To.ToString('dd/MM/yyyy HH:mm') | Should -BeExactly -ExpectedValue '11/04/2026 00:00'
            $midnight24.ClosedFor | Should -Be -ExpectedValue ([timespan]::FromHours(2))

            $multiFuture = ConvertTo-BridgeTimeRange -Lines @('15/01/2030 08:00 - 15/01/2030 09:00 και 15/01/2030 14:00 - 15/01/2030 15:00')
            $multiFuture | Should -Not -BeNullOrEmpty
            $multiFuture.From.ToString('HH:mm') | Should -BeExactly -ExpectedValue '08:00'
            $multiFuture.To.ToString('HH:mm') | Should -BeExactly -ExpectedValue '15:00'

            $multiMixed = ConvertTo-BridgeTimeRange -Lines @('01/01/2020 08:00 - 01/01/2020 09:00 και 15/01/2030 14:00 - 15/01/2030 15:00')
            $multiMixed.From.Year | Should -Be -ExpectedValue 2030
            $multiMixed.To.ToString('HH:mm') | Should -BeExactly -ExpectedValue '15:00'

            $multiExpired = ConvertTo-BridgeTimeRange -Lines @('01/01/2020 08:00 - 01/01/2020 09:00 και 01/01/2020 14:00 - 01/01/2020 15:00') -TimezoneIds @('NoSuch/Zone')
            $multiExpired.From.ToString('HH:mm') | Should -BeExactly -ExpectedValue '14:00'
            $multiExpired.To.ToString('HH:mm') | Should -BeExactly -ExpectedValue '15:00'

            ConvertTo-BridgeTimeRange -Lines @('15/01/2030 08:00 - 15/01/2030 08:00 και 15/01/2030 14:00 - 15/01/2030 15:00') | Should -BeNullOrEmpty
        }
    }

}

