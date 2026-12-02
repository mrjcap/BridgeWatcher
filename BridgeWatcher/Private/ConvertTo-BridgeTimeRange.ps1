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
        $tokenPattern = '\d+/\d+/\d+\s+\d+:\d+(?::\d+)*'

        $bmatches = [regex]::Matches($text, $tokenPattern)

        if ($bmatches.Count -lt 2) {
            Write-Verbose -Message "Δεν βρέθηκαν επαρκείς ημερομηνίες και ώρες για ανάλυση στο κείμενο OCR."
            return $null
        }

        $culture = [System.Globalization.CultureInfo]::InvariantCulture

        if ($bmatches.Count -gt 2) {
            $rangePattern = "(?i)(?<From>$tokenPattern)\s*(?:[-–—]|έως|εως|μέχρι|μεχρι|to)\s*(?<To>$tokenPattern)"
            $rangeMatch = [regex]::Match($text, $rangePattern)
            if ($rangeMatch.Success) {
                $dateStr1 = $rangeMatch.Groups['From'].Value -replace '\s+', ' '
                $dateStr2 = $rangeMatch.Groups['To'].Value -replace '\s+', ' '
            } else {
                $dateStr1 = $bmatches[$bmatches.Count - 2].Value -replace '\s+', ' '
                $dateStr2 = $bmatches[$bmatches.Count - 1].Value -replace '\s+', ' '
            }
        } else {
            $dateStr1 = $bmatches[0].Value -replace '\s+', ' '
            $dateStr2 = $bmatches[1].Value -replace '\s+', ' '
        }

        $date1 = [datetime]::ParseExact($dateStr1, 'dd/MM/yyyy HH:mm', $culture)
        $date2 = [datetime]::ParseExact($dateStr2, 'dd/MM/yyyy HH:mm', $culture)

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
