$script:BridgeImageBytesByUrl = @{}
$script:BridgeImageCacheOrder = [System.Collections.Generic.List[string]]::new()

<#
.SYNOPSIS
Λήψη δεδομένων εικόνας.
.DESCRIPTION
Κατεβάζει την εικόνα και επιστρέφει τα bytes της.

.PARAMETER Url
Η διεύθυνση της εικόνας προς λήψη.

.PARAMETER TimeoutSec
Το χρονικό όριο της λήψης σε δευτερόλεπτα.
#>
function Get-BridgeImageBuffer {
    [CmdletBinding()]
    param(
        [string]$Url,
        [int]$TimeoutSec = 60
    )
    $response = Invoke-WebRequest -Uri $Url -TimeoutSec $TimeoutSec -UseBasicParsing -ErrorAction Stop -Method Get
    try {
        if ($response.Content -is [byte[]]) {
            return $response.Content
        } else {
            return [System.Text.Encoding]::UTF8.GetBytes($response.Content)
        }
    } finally {
        if ($response -is [System.IDisposable]) {
            $response.Dispose()
        }
    }
}

<#
.SYNOPSIS
Ανακτά τα bytes εικόνας από τη μνήμη cache ή μέσω HTTP.

.DESCRIPTION
Η Get-BridgeCachedImageBytes επιστρέφει τα αποθηκευμένα bytes από το
$script:BridgeImageBytesByUrl αν υπάρχουν και δεν είναι κενά, διαφορετικά
καλεί την Get-BridgeImageBuffer για λήψη τους.

.PARAMETER Url
Το πλήρες URL της εικόνας προς ανάκτηση.

.PARAMETER TimeoutSec
Το χρονικό όριο αναμονής HTTP σε δευτερόλεπτα.

.OUTPUTS
[byte[]]
#>
function Get-BridgeCachedImageBytes {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Returns raw image byte array from cache or HTTP')]
    [CmdletBinding()]
    [OutputType([byte[]])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Url,
        [int]$TimeoutSec = 60
    )

    $cachedBytes = $script:BridgeImageBytesByUrl[$Url]
    if ($null -ne $cachedBytes -and $cachedBytes.Count -gt 0) {
        return [byte[]]$cachedBytes
    }

    return [byte[]](Get-BridgeImageBuffer -Url $Url -TimeoutSec $TimeoutSec)
}

<#
.SYNOPSIS
Δημιουργεί αντικείμενο κατάστασης γέφυρας.

.DESCRIPTION
Η Get-BridgeStatusObject δημιουργεί structured αντικείμενο που περιέχει
όνομα γέφυρας, κατάσταση, χρονική σφραγίδα και URL εικόνας.

.PARAMETER Location
Το αναγνωριστικό της γέφυρας ('poseidonia' ή 'isthmia').

.PARAMETER Status
Η κατάσταση της γέφυρας ('Ανοιχτή', 'Κλειστή', 'Άγνωστη').

.PARAMETER Timestamp
Η χρονική στιγμή καταγραφής.

.PARAMETER ImageSrc
Το URL ή το σχετικό path της εικόνας.

.PARAMETER BaseUrl
Το base URL για συμπλήρωση εικόνων (προεπιλογή https://www.topvision.gr/dioriga/).

.OUTPUTS
Αντικείμενο κατάστασης.

.EXAMPLE
Get-BridgeStatusObject -Location 'poseidonia' -Status 'Closed' -Timestamp (Get-Date) -ImageSrc 'bridge1.jpg'

.NOTES
Επιστρέφει πάντα πλήρες αντικείμενο με σωστά πεδία.

.PARAMETER Configuration
Η διαμόρφωση της BridgeWatcher που χρησιμοποιεί η συνάρτηση.
#>
function Get-BridgeStatusObject {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Location,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Status,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Timestamp,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ImageSrc, [Parameter()][ValidateScript({
                if ([string]::IsNullOrEmpty($_) -or [Uri]::IsWellFormedUriString($_, [UriKind]::Absolute)) {
                    $true
                } else {
                    throw "The parameter '$_' is not a valid absolute URI."
                }
            })][string]$BaseUrl,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )


    if (-not $BaseUrl) {
        $BaseUrl = $Configuration.Urls.BaseImage
    }
    $ImageUrl = if ($ImageSrc -match '^https?://') { $ImageSrc } else { "$($BaseUrl.TrimEnd('/'))/$ImageSrc" }
    $baseUri = [uri]$BaseUrl
    $baseHost = $baseUri.Host -replace '^www\.', ''
    $imageUriObj = $null
    if (-not [uri]::TryCreate($ImageUrl, [UriKind]::Absolute, [ref]$imageUriObj) -or
        $imageUriObj.Scheme -ne 'https' -or $imageUriObj.Port -ne $baseUri.Port -or
        ($imageUriObj.Host -replace '^www\.', '') -ne $baseHost) {
        $PSCmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
            [System.Exception]::new("Untrusted or invalid image URI origin: $ImageUrl"),
            'INVALID_IMAGE_HOST',
            [System.Management.Automation.ErrorCategory]::SecurityError,
            $ImageUrl
        ))
    }

    $ImageHash = $null
    if ($Status -eq $Configuration.Statuses.ClosedWithSchedule) {
        try {
            $bytes = Get-BridgeImageBuffer -Url $ImageUrl -TimeoutSec $Configuration.Defaults.HttpRequestTimeout
            $md5 = [System.Security.Cryptography.MD5]::Create()
            try {
                $hashBytes = $md5.ComputeHash($bytes)
                $ImageHash = [System.BitConverter]::ToString($hashBytes) -replace '-'
            } finally {
                if ($null -ne $md5) { $md5.Dispose() }
            }
            $script:BridgeImageBytesByUrl[$ImageUrl] = [byte[]]$bytes
            $null = $script:BridgeImageCacheOrder.Remove($ImageUrl)
            $script:BridgeImageCacheOrder.Add($ImageUrl)
            while ($script:BridgeImageBytesByUrl.Count -gt 4) {
                $untracked = @($script:BridgeImageBytesByUrl.Keys | Where-Object -FilterScript { -not $script:BridgeImageCacheOrder.Contains($_) })
                $evictKey = if ($untracked.Count -gt 0) {
                    $untracked[0]
                } else {
                    $script:BridgeImageCacheOrder | Where-Object -FilterScript { $script:BridgeImageBytesByUrl.ContainsKey($_) } | Select-Object -First 1
                }
                $null = $script:BridgeImageCacheOrder.Remove($evictKey)
                $script:BridgeImageBytesByUrl.Remove($evictKey)
            }
        } catch {
            $null = $script:BridgeImageCacheOrder.Remove($ImageUrl)
            $script:BridgeImageBytesByUrl.Remove($ImageUrl)
            $writeBridgeLogSplat = @{
                Stage   = 'Σφάλμα'
                Message = "❌ Αποτυχία λήψης/hashing εικόνας για $ImageUrl`: $($_.Exception.Message)"
                Level   = 'Warning'
            }
            Write-BridgeLog @writeBridgeLogSplat -Configuration $Configuration
            $ImageHash = $null
        }
    }

    return [pscustomobject]@{
        PSTypeName   = 'Bridge.Status'
        GefyraName   = $Configuration.BridgeNames.$Location
        GefyraStatus = $Status
        Timestamp    = $Timestamp
        ImageUrl     = $ImageUrl
        ImageHash    = $ImageHash
    }
}
