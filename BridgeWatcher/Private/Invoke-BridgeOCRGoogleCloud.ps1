<#
.SYNOPSIS
Αναλύει εικόνα με OCR μέσω Google Cloud.

.DESCRIPTION
Η Invoke-BridgeOCRGoogleCloud στέλνει Base64 εικόνα σε Google Vision OCR
και επιστρέφει τα αναγνωρισμένα αποτελέσματα.

.PARAMETER ApiKey
Το API Key της υπηρεσίας Google Cloud.

.PARAMETER ImageUri
Το URI της εικόνας που θα αναλυθεί.

.OUTPUTS
[pscustomobject[]] - Αποτελέσματα OCR σε μορφή αντικειμένων.

.EXAMPLE
Invoke-BridgeOCRGoogleCloud -ApiKey 'your-api-key' -ImageUri 'https://example.com/image.jpg'

.NOTES
Απαιτεί έγκυρο API Key και δημόσια προσβάσιμες εικόνες.

.PARAMETER Configuration
Η διαμόρφωση της BridgeWatcher που χρησιμοποιεί η συνάρτηση.

.PARAMETER DownloadedImageHash
Προαιρετική αναφορά που λαμβάνει το MD5 hash μόλις ολοκληρωθεί επιτυχώς η λήψη της εικόνας.
#>
function Invoke-BridgeOCRGoogleCloud {
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ApiKey,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ImageUri,
        [Parameter()][ref]$DownloadedImageHash
    )

    if (-not (Test-BridgeHttpsUrl -Url $ImageUri)) {
        throw [System.ArgumentException]::new('The OCR image must have an absolute HTTPS URL without embedded credentials.', 'ImageUri')
    }

    try {
        [byte[]]$imageBytes = Get-BridgeCachedImageBytes -Url $ImageUri -TimeoutSec $Configuration.Defaults.HttpRequestTimeout
        $imageHash = Get-BridgeCachedImageHash -Url $ImageUri -Bytes $imageBytes
        if ($PSBoundParameters.ContainsKey('DownloadedImageHash')) {
            $DownloadedImageHash.Value = $imageHash
        }
        $base64Image = [System.Convert]::ToBase64String($imageBytes)
        $requestBody = '{"requests":[{"image":{"content":"' + $base64Image + '"},"features":[{"type":"DOCUMENT_TEXT_DETECTION","model":"builtin/latest","maxResults":50}]}]}'
        $invokeOCRRequestSplat = @{
            ApiKey        = $ApiKey
            RequestBody   = $requestBody
            Configuration = $Configuration
        }
        $script:LastGeneratedOcrRequestBody = $requestBody
        try {
            $apiResponse = Invoke-BridgeOCRRequest @invokeOCRRequestSplat
        } finally {
            $script:LastGeneratedOcrRequestBody = $null
        }
        $convertFromOCRResultSplat = @{
            ApiResponse   = $apiResponse
            Configuration = $Configuration
        }
        $result = ConvertFrom-BridgeOCRResult @convertFromOCRResultSplat
        if ($null -ne $result) {
            if ($result -is [System.Collections.IDictionary]) {
                $result['ImageHash'] = $imageHash
            } else {
                $result.PSObject.Properties.Add([System.Management.Automation.PSNoteProperty]::new('ImageHash', $imageHash))
            }
        }
        return $result
    } catch {
        $writeBridgeLogSplat = @{
            Stage         = 'Σφάλμα'
            Message       = "❌ Η αίτηση OCR απέτυχε: $_"
            Level         = 'Warning'
            WarningPrefix = 'OCR orchestration error log write failed'
        }
        Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration
        throw
    }
}
