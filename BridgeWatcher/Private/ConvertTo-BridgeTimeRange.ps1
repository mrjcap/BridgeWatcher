$script:OcrTokenRegex = [regex]::new('\d+/\d+/\d+\s+\d+:\d+(?::\d+)*', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:OcrRangeRegex = [regex]::new('(?i)(?<From>\d+/\d+/\d+\s+\d+:\d+(?::\d+)*)\s*(?:[-–—]|έως|εως|μέχρι|μεχρι|to)\s*(?<To>\d+/\d+/\d+\s+\d+:\d+(?::\d+)*)', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:OcrWhitespaceRegex = [regex]::new('\s+', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:OcrDateFormats = [string[]]@('dd/MM/yyyy HH:mm', 'dd/MM/yyyy HH:mm:ss')

<#
.SYNOPSIS
Εξάγει χρονικό εύρος από κείμενο OCR.

.DESCRIPTION
Η ConvertTo-BridgeTimeRange αναλύει γραμμές κειμένου από OCR
και εξάγει ημερομηνίες/ώρες για να δημιουργήσει χρονικό εύρος
κλεισίματος γέφυρας.

.PARAMETER Lines
Πίνακας με γραμμές κειμένου από OCR ανάλυση.

.OUTPUTS
[PSCustomObject] - Αντικείμενο με ιδιότητες From, To και ClosedFor, ή $null αν αποτύχει.
#>
function ConvertTo-BridgeTimeRange {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string[]]$Lines
    )
    try {
        $text = $Lines -join ' '

        $bmatches = $script:OcrTokenRegex.Matches($text)

        if ($bmatches.Count -lt 2) {
            Write-Verbose -Message "Δεν βρέθηκαν επαρκείς ημερομηνίες και ώρες για ανάλυση στο κείμενο OCR."
            return $null
        }

        $culture = [System.Globalization.CultureInfo]::InvariantCulture

        if ($bmatches.Count -gt 2) {
            $rangeMatch = $script:OcrRangeRegex.Match($text)
            if ($rangeMatch.Success) {
                $dateStr1 = $script:OcrWhitespaceRegex.Replace($rangeMatch.Groups['From'].Value, ' ')
                $dateStr2 = $script:OcrWhitespaceRegex.Replace($rangeMatch.Groups['To'].Value, ' ')
            } else {
                $dateStr1 = $script:OcrWhitespaceRegex.Replace($bmatches[$bmatches.Count - 2].Value, ' ')
                $dateStr2 = $script:OcrWhitespaceRegex.Replace($bmatches[$bmatches.Count - 1].Value, ' ')
            }
        } else {
            $dateStr1 = $script:OcrWhitespaceRegex.Replace($bmatches[0].Value, ' ')
            $dateStr2 = $script:OcrWhitespaceRegex.Replace($bmatches[1].Value, ' ')
        }

        $date1 = [datetime]::ParseExact($dateStr1, $script:OcrDateFormats, $culture, [System.Globalization.DateTimeStyles]::None)
        $date2 = [datetime]::ParseExact($dateStr2, $script:OcrDateFormats, $culture, [System.Globalization.DateTimeStyles]::None)

        if ($date1 -eq $date2) {
            Write-Verbose -Message 'Οι ημερομηνίες OCR είναι ταυτόσημες και δεν ορίζουν θετικό χρονικό διάστημα.'
            return $null
        }

        if ($date1 -gt $date2) {
            $from = $date2
            $to = $date1
        } else {
            $from = $date1
            $to = $date2
        }

        return [PSCustomObject]@{
            From      = $from
            To        = $to
            ClosedFor = $to - $from
        }
    }
    catch {
        Write-Warning -Message "Αποτυχία ανάλυσης ημερομηνιών OCR: $($_.Exception.Message)"
        return $null
    }
}
