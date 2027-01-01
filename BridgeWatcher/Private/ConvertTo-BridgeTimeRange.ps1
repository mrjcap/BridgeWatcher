$script:OcrRegexOpts = [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
$script:OcrRegexTimeout = [TimeSpan]::FromSeconds(1)
$script:OcrTokenRegex = [regex]::new('[0-9]{1,4}/[0-9]{1,4}/[0-9]{1,6}\s+[0-9]{1,4}:[0-9]{1,4}(?::[0-9]{1,4}){0,2}', $script:OcrRegexOpts, $script:OcrRegexTimeout)
$script:OcrRangeRegex = [regex]::new('(?<From>[0-9]{1,4}/[0-9]{1,4}/[0-9]{1,6}\s+[0-9]{1,4}:[0-9]{1,4}(?::[0-9]{1,4}){0,2})\s*(?:[-–—]|έω[ςσΣ]|εω[ςσΣ]|μέχρι|μεχρι|to)\s*(?<To>[0-9]{1,4}/[0-9]{1,4}/[0-9]{1,6}\s+[0-9]{1,4}:[0-9]{1,4}(?::[0-9]{1,4}){0,2})', $script:OcrRegexOpts, $script:OcrRegexTimeout)
$script:OcrWhitespaceRegex = [regex]::new('\s+', $script:OcrRegexOpts, $script:OcrRegexTimeout)
$script:OcrDateFormats = [string[]]@('dd/MM/yyyy HH:mm', 'dd/MM/yyyy HH:mm:ss', 'd/M/yyyy H:mm', 'd/M/yyyy H:mm:ss')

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
        $text = ($Lines -join ' ').Normalize([System.Text.NormalizationForm]::FormKC)
        if ($text.Length -gt 65536) {
            $text = $text.Substring(0, 65536)
        }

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

        $closedFor = $to - $from
        if ($closedFor.TotalDays -gt 30) {
            Write-Warning -Message "Αποτυχία ανάλυσης ημερομηνιών OCR: μη ρεαλιστική διάρκεια ($([Math]::Round($closedFor.TotalDays, 1)) ημέρες)."
            return $null
        }

        return [PSCustomObject]@{
            From      = $from
            To        = $to
            ClosedFor = $closedFor
        }
    }
    catch {
        Write-Warning -Message "Αποτυχία ανάλυσης ημερομηνιών OCR: $($_.Exception.Message)"
        return $null
    }
}
