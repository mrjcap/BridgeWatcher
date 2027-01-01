$script:BridgeImageBytesByUrl = [System.Collections.Generic.Dictionary[string, byte[]]]::new([System.StringComparer]::Ordinal)
$script:BridgeImageHashByUrl = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:BridgeImageCacheOrder = [System.Collections.Generic.List[string]]::new()
$script:ErrorUrlSanitizeRegex = [regex]::new('(?:(?:[a-z][a-z0-9+.-]*:)?//|mailto:)[^\s''")<>]+', ([System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase), [TimeSpan]::FromSeconds(1))
$script:LastBaseUrlString = $null
$script:LastBaseUriObject = $null
$script:LastBaseHostStripped = $null

<#
.SYNOPSIS
Resolves and caches the normalized trailing-slash base URI and www-stripped host name for BaseUrl.

.DESCRIPTION
Reparses BaseUrl only when it differs from the previously cached base URL string so hot-path callers avoid repeated Uri construction.

.PARAMETER BaseUrl
The trusted base URL string.
#>
function Resolve-BridgeCachedBaseUri {
    param (
        [string]$BaseUrl
    )

    if ([string]::IsNullOrWhiteSpace($BaseUrl)) {
        $script:LastBaseUrlString = $BaseUrl
        $script:LastBaseUriObject = $null
        $script:LastBaseHostStripped = ''
        return
    }
    $rawUri = $null
    if (-not [uri]::TryCreate($BaseUrl, [UriKind]::Absolute, [ref]$rawUri)) {
        $script:LastBaseUrlString = $BaseUrl
        $script:LastBaseUriObject = $null
        $script:LastBaseHostStripped = ''
        return
    }
    $builder = [System.UriBuilder]::new($rawUri)
    $builder.Query = ''
    $builder.Fragment = ''
    $builder.Path = $builder.Path.TrimEnd('/') + '/'
    $uriObj = $builder.Uri
    $hostName = if ($uriObj.Host.StartsWith('www.', [System.StringComparison]::OrdinalIgnoreCase)) { $uriObj.Host.Substring(4) } else { $uriObj.Host }
    $script:LastBaseUrlString = $BaseUrl
    $script:LastBaseUriObject = $uriObj
    $script:LastBaseHostStripped = $hostName
}

<#
.SYNOPSIS
Normalizes a bridge image URL into a canonical cache key.

.DESCRIPTION
Lowercases the URI scheme and authority while preserving path, query, and fragment casing so cache lookup, refresh, removal, and eviction share one identity.

.PARAMETER Url
The image URL to normalize.
#>
function Get-BridgeImageCacheKey {
    param(
        [string]$Url
    )

    $parsedUri = $null
    if ([uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$parsedUri)) {
        $authority = $parsedUri.GetLeftPart([System.UriPartial]::Authority).ToLowerInvariant()
        return "$authority$($parsedUri.PathAndQuery)"
    }
    return $Url
}

<#
.SYNOPSIS
Computes an uppercase hexadecimal MD5 hash for raw image bytes.

.DESCRIPTION
Hashes the provided byte array with MD5 and disposes the hash provider before returning the hexadecimal digest.

.PARAMETER Bytes
The raw image bytes to hash.
#>
function Get-BridgeImageMd5Hash {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][byte[]]$Bytes
    )

    $md5 = [System.Security.Cryptography.MD5]::Create()
    try {
        $hashBytes = $md5.ComputeHash($Bytes)
        return ([System.BitConverter]::ToString($hashBytes) -replace '-')
    } finally {
        if ($null -ne $md5) { $md5.Dispose() }
    }
}

<#
.SYNOPSIS
Stores downloaded image bytes in the bounded in-memory cache.

.DESCRIPTION
Inserts or refreshes image bytes and optional MD5 hash under a normalized cache key, moves the key to the tail of the eviction queue, and evicts untracked or oldest entries when the cache exceeds four items.

.PARAMETER Url
The image URL associated with the downloaded bytes.

.PARAMETER Bytes
The raw image bytes to cache.

.PARAMETER ImageHash
Optional precomputed uppercase hexadecimal MD5 hash for Bytes.
#>
function Save-BridgeImageCacheEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Url,
        [Parameter(Mandatory)][byte[]]$Bytes,
        [Parameter()][AllowEmptyString()][string]$ImageHash = ''
    )

    $cacheKey = Get-BridgeImageCacheKey -Url $Url
    $script:BridgeImageBytesByUrl[$cacheKey] = [byte[]]$Bytes
    $script:BridgeImageHashByUrl[$cacheKey] = $ImageHash
    $null = $script:BridgeImageCacheOrder.Remove($cacheKey)
    $script:BridgeImageCacheOrder.Add($cacheKey)
    while ($script:BridgeImageBytesByUrl.Count -gt 4) {
        $evictKey = $null
        foreach ($candidateKey in $script:BridgeImageBytesByUrl.Keys) {
            if (-not $script:BridgeImageCacheOrder.Contains($candidateKey)) {
                $evictKey = $candidateKey
                break
            }
        }
        if ($null -eq $evictKey) {
            foreach ($orderedKey in $script:BridgeImageCacheOrder) {
                if ($script:BridgeImageBytesByUrl.ContainsKey($orderedKey)) {
                    $evictKey = $orderedKey
                    break
                }
            }
        }
        $null = $script:BridgeImageCacheOrder.Remove($evictKey)
        $null = $script:BridgeImageBytesByUrl.Remove($evictKey)
        $null = $script:BridgeImageHashByUrl.Remove($evictKey)
    }
}

<#
.SYNOPSIS
Returns the cached MD5 hash for Url when Bytes is the identical cached byte buffer.

.DESCRIPTION
Avoids recomputing MD5 on schedule images that were just downloaded and hashed during status retrieval while refusing to reuse a hash if Bytes differs from the cached buffer.

.PARAMETER Url
The schedule image URL.

.PARAMETER Bytes
The raw image byte array whose cached hash is requested.
#>
function Get-BridgeCachedImageHash {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Url,
        [Parameter(Mandatory)][byte[]]$Bytes
    )

    $cacheKey = Get-BridgeImageCacheKey -Url $Url
    [byte[]]$cachedBytes = $null
    [string]$cachedHash = $null
    if ($script:BridgeImageBytesByUrl.TryGetValue($cacheKey, [ref]$cachedBytes) -and
        [object]::ReferenceEquals($Bytes, $cachedBytes) -and
        $script:BridgeImageHashByUrl.TryGetValue($cacheKey, [ref]$cachedHash) -and
        -not [string]::IsNullOrEmpty($cachedHash)) {
        return $cachedHash
    }
    return (Get-BridgeImageMd5Hash -Bytes $Bytes)
}

<#
.SYNOPSIS
Tests whether a byte array starts with a supported raster image magic header.

.DESCRIPTION
Accepts PNG, JPEG, GIF, BMP, and WebP magic-byte signatures while rejecting HTML, SVG, XML, and arbitrary non-image payloads.

.PARAMETER Bytes
The raw response bytes to validate.
#>
function Test-BridgeImageMagicByte {
    param (
        [byte[]]$Bytes
    )

    if ($null -eq $Bytes -or $Bytes.Length -lt 4) {
        return $false
    }
    if ($Bytes.Length -ge 8 -and $Bytes[0] -eq 0x89 -and $Bytes[1] -eq 0x50 -and $Bytes[2] -eq 0x4E -and $Bytes[3] -eq 0x47 -and $Bytes[4] -eq 0x0D -and $Bytes[5] -eq 0x0A -and $Bytes[6] -eq 0x1A -and $Bytes[7] -eq 0x0A) {
        return $true
    }
    if ($Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xD8 -and $Bytes[2] -eq 0xFF) {
        return $true
    }
    if ($Bytes.Length -ge 6 -and $Bytes[0] -eq 0x47 -and $Bytes[1] -eq 0x49 -and $Bytes[2] -eq 0x46 -and $Bytes[3] -eq 0x38 -and ($Bytes[4] -eq 0x37 -or $Bytes[4] -eq 0x39) -and $Bytes[5] -eq 0x61) {
        return $true
    }
    if ($Bytes.Length -ge 12 -and $Bytes[0] -eq 0x52 -and $Bytes[1] -eq 0x49 -and $Bytes[2] -eq 0x46 -and $Bytes[3] -eq 0x46 -and $Bytes[8] -eq 0x57 -and $Bytes[9] -eq 0x45 -and $Bytes[10] -eq 0x42 -and $Bytes[11] -eq 0x50) {
        return $true
    }
    if ($Bytes[0] -eq 0x42 -and $Bytes[1] -eq 0x4D) {
        return $true
    }
    return $false
}

<#
.SYNOPSIS
Extracts raw bytes from a web response stream, byte array, or string content.

.DESCRIPTION
Prefers RawContentStream to preserve binary payloads even when served with text content types, enforcing the 7.4 MB size cap before copying to a byte array.

.PARAMETER Response
The response object returned by Invoke-WebRequest.

.OUTPUTS
[byte[]]
#>
function Get-BridgeResponseRawByte {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param (
        [Parameter(Mandatory)][object]$Response
    )

    $rawProp = $Response.PSObject.Properties['RawContentStream']
    if ($null -ne $rawProp -and $rawProp.Value -is [System.IO.MemoryStream] -and $rawProp.Value.Length -gt 0) {
        if ($rawProp.Value.Length -gt 7400000) {
            throw [System.IO.InvalidDataException]::new('Schedule image response exceeded 7.4 MB limit.')
        }
        return $rawProp.Value.ToArray()
    }
    if ($Response.Content -is [byte[]]) {
        return $Response.Content
    }
    return [System.Text.Encoding]::UTF8.GetBytes([string]$Response.Content)
}

<#
.SYNOPSIS
Extracts non-empty raw image bytes from a web response and disposes the response object.

.DESCRIPTION
Prefers RawContentStream to preserve binary image payloads even when served with text content types, falls back to byte array or UTF-8 string content, rejects zero-byte or non-image bodies with InvalidDataException, and always disposes IDisposable responses.

.PARAMETER Response
The response object returned by Invoke-WebRequest.
#>
function Read-BridgeImageResponseBytes {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Returns a non-empty raw image byte array from an HTTP response.')]
    [CmdletBinding()]
    [OutputType([byte[]])]
    param (
        [Parameter(Mandatory)][object]$Response
    )

    try {
        $scProp = $Response.PSObject.Properties['StatusCode']
        if ($null -ne $scProp -and $null -ne $scProp.Value -and [int]$scProp.Value -ne 200) {
            throw [System.IO.InvalidDataException]::new("Unexpected HTTP status code $([int]$scProp.Value) fetching schedule image.")
        }
        [byte[]]$bytes = Get-BridgeResponseRawByte -Response $Response
        if ($null -eq $bytes -or $bytes.Length -eq 0) {
            throw [System.IO.InvalidDataException]::new('Schedule image response body was empty.')
        }
        if ($bytes.Length -gt 7400000) {
            throw [System.IO.InvalidDataException]::new('Schedule image response exceeded 7.4 MB limit.')
        }
        if (-not (Test-BridgeImageMagicByte -Bytes $bytes)) {
            $badMagic = [System.IO.InvalidDataException]::new('Schedule image response body did not match supported image magic bytes.')
            $badMagic.Data['BridgeBadImageMagic'] = $true
            throw $badMagic
        }
        $PSCmdlet.WriteObject($bytes, $false)
    } finally {
        if ($Response -is [System.IDisposable]) {
            $Response.Dispose()
        }
        $rawDisp = $Response.PSObject.Properties['RawContentStream']
        if ($null -ne $rawDisp -and $rawDisp.Value -is [System.IDisposable]) {
            $rawDisp.Value.Dispose()
        }
        $baseDisp = $Response.PSObject.Properties['BaseResponse']
        if ($null -ne $baseDisp -and $baseDisp.Value -is [System.IDisposable]) {
            $baseDisp.Value.Dispose()
        }
    }
}

<#
.SYNOPSIS
Λήψη δεδομένων εικόνας.
.DESCRIPTION
Κατεβάζει την εικόνα και επιστρέφει τα bytes της, απορρίπτοντας κενές αποκρίσεις.

.PARAMETER Url
Η διεύθυνση της εικόνας προς λήψη.

.PARAMETER TimeoutSec
Το χρονικό όριο της λήψης σε δευτερόλεπτα.
#>
function Get-BridgeImageBuffer {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param(
        [string]$Url,
        [int]$TimeoutSec = 60
    )
    if (-not (Test-BridgeHttpsUrl -Url $Url)) {
        throw [System.ArgumentException]::new('The image URL must be an absolute HTTPS URL without embedded credentials.')
    }
    $effectiveTimeout = [Math]::Max(1, $TimeoutSec)
    $fatalCodes = @(300, 301, 302, 303, 307, 308, 400, 401, 403, 404)
    $maxRetries = 3
    for ($attempt = 1; $attempt -le $maxRetries; $attempt++) {
        try {
            $response = Invoke-WebRequest -Uri $Url -TimeoutSec $effectiveTimeout -OperationTimeoutSeconds $effectiveTimeout -UseBasicParsing -MaximumRedirection 0 -Debug:$false -ErrorAction Stop -Method Get
            [byte[]]$imageBytes = Read-BridgeImageResponseBytes -Response $response
            $PSCmdlet.WriteObject($imageBytes, $false)
            return
        } catch {
            $errInfo = Get-BridgeHttpExceptionInfo -Exception $_.Exception -FatalStatusCodes $fatalCodes
            if ($errInfo.Response -is [System.IDisposable]) { $errInfo.Response.Dispose() }
            if ($errInfo.IsFatal -or ($_.Exception.Data['BridgeBadImageMagic'] -eq $true) -or $attempt -eq $maxRetries -or $_.Exception.Message -match '\((30[012378]|40[0134])\)') { throw }
            $sleepMs = if ($null -ne $errInfo.RetryAfterSeconds) { [Math]::Min(60000, [int]($errInfo.RetryAfterSeconds * 1000)) } else { (200 * $attempt) + (Get-Random -Minimum 25 -Maximum 125) }
            Start-Sleep -Milliseconds $sleepMs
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

    $cacheKey = Get-BridgeImageCacheKey -Url $Url
    [byte[]]$cachedBytes = $null
    if ($script:BridgeImageBytesByUrl.TryGetValue($cacheKey, [ref]$cachedBytes) -and $null -ne $cachedBytes -and $cachedBytes.Count -gt 0) {
        $PSCmdlet.WriteObject($cachedBytes, $false)
        return
    }

    [byte[]]$downloadedBytes = Get-BridgeImageBuffer -Url $Url -TimeoutSec $TimeoutSec
    $PSCmdlet.WriteObject($downloadedBytes, $false)
}

<#
.SYNOPSIS
Formats a raw or resolved URL for logs and error messages without credentials, query strings, or fragments.

.DESCRIPTION
Resolves Url against BaseUrl with System.Uri.TryCreate and returns only scheme, host, port, and path for host-bearing URIs, a scheme-only redacted token for opaque URIs without a host, or a fixed placeholder when parsing fails.

.PARAMETER Url
The raw or resolved URL string to sanitize for diagnostic output.

.PARAMETER BaseUrl
The trusted base URL used to resolve relative and scheme-relative image URLs.
#>
function Get-BridgeSanitizedDisplayUrl {
    param (
        [string]$Url,
        [string]$BaseUrl
    )

    if ([string]::IsNullOrWhiteSpace($Url)) {
        return '<unparseable-uri>'
    }
    if ($BaseUrl -cne $script:LastBaseUrlString) {
        Resolve-BridgeCachedBaseUri -BaseUrl $BaseUrl
    }
    $baseUri = $script:LastBaseUriObject
    if ($null -eq $baseUri) {
        return '<unparseable-uri>'
    }
    $parsedUri = $null
    $resolved = [uri]::TryCreate($baseUri, $Url, [ref]$parsedUri)
    if (-not $resolved -or $null -eq $parsedUri -or -not $parsedUri.IsAbsoluteUri) {
        return '<unparseable-uri>'
    }
    if ([string]::IsNullOrEmpty($parsedUri.Host)) {
        return "$($parsedUri.Scheme):<redacted>"
    }
    return $parsedUri.GetComponents(
        [System.UriComponents]::SchemeAndServer -bor [System.UriComponents]::Path,
        [System.UriFormat]::UriEscaped
    )
}

<#
.SYNOPSIS
Resolves a bridge image source against the trusted base URL and validates its origin.

.DESCRIPTION
Uses RFC-compliant URI resolution against BaseUrl, enforces HTTPS and matching host and port, and rejects embedded UserInfo credentials.

.PARAMETER BaseUrl
The trusted base URL used to resolve relative and root-relative image paths.

.PARAMETER ImageSrc
The raw image src attribute value from the bridge webpage.

.PARAMETER Cmdlet
The calling PSCmdlet used to emit INVALID_IMAGE_HOST terminating errors.
#>
function Resolve-BridgeTrustedImageUrl {
    param (
        [string]$BaseUrl,
        [string]$ImageSrc,
        [System.Management.Automation.PSCmdlet]$Cmdlet
    )

    if ($BaseUrl -cne $script:LastBaseUrlString) {
        Resolve-BridgeCachedBaseUri -BaseUrl $BaseUrl
    }
    $baseUri = $script:LastBaseUriObject
    $baseHost = $script:LastBaseHostStripped
    if ($null -eq $baseUri) {
        $Cmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
            [System.Exception]::new('Untrusted or invalid BaseUrl for image origin validation.'),
            'INVALID_IMAGE_HOST',
            [System.Management.Automation.ErrorCategory]::SecurityError,
            '<unparseable-uri>'
        ))
    }
    $imageUriObj = $null
    $resolved = [uri]::TryCreate($baseUri, $ImageSrc, [ref]$imageUriObj)
    $hostMatches = $false
    if ($resolved) {
        $candHost = $imageUriObj.Host.ToLowerInvariant()
        $baseFullHost = $baseUri.Host.ToLowerInvariant()
        $hostMatches = ($candHost -ceq $baseFullHost) -or ($baseUri.Host.StartsWith('www.', [System.StringComparison]::OrdinalIgnoreCase) -and $candHost -ceq $baseHost.ToLowerInvariant())
    }
    $isTrusted = $resolved -and
        $imageUriObj.Scheme -eq 'https' -and
        $imageUriObj.Port -eq $baseUri.Port -and
        [string]::IsNullOrEmpty($imageUriObj.UserInfo) -and
        $hostMatches
    if (-not $isTrusted) {
        $displayUrl = Get-BridgeSanitizedDisplayUrl -Url $ImageSrc -BaseUrl $BaseUrl
        $Cmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
            [System.Exception]::new("Untrusted or invalid image URI origin: $displayUrl"),
            'INVALID_IMAGE_HOST',
            [System.Management.Automation.ErrorCategory]::SecurityError,
            $displayUrl
        ))
    }
    return $imageUriObj.AbsoluteUri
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
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ImageSrc,
        [Parameter()][ValidateNotNull()][string]$BaseUrl,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )

    if ([string]::IsNullOrEmpty($BaseUrl)) {
        $BaseUrl = $Configuration.Urls.BaseImage
    } elseif (-not [Uri]::IsWellFormedUriString($BaseUrl, [UriKind]::Absolute)) {
        throw [System.ArgumentException]::new("The parameter '$BaseUrl' is not a valid absolute URI.", 'BaseUrl')
    }
    $ImageUrl = Resolve-BridgeTrustedImageUrl -BaseUrl $BaseUrl -ImageSrc $ImageSrc -Cmdlet $PSCmdlet

    $ImageHash = $null
    if ($Status -eq $Configuration.Statuses.ClosedWithSchedule) {
        try {
            [byte[]]$bytes = Get-BridgeImageBuffer -Url $ImageUrl -TimeoutSec $Configuration.Defaults.HttpRequestTimeout
            $ImageHash = Get-BridgeImageMd5Hash -Bytes $bytes
            Save-BridgeImageCacheEntry -Url $ImageUrl -Bytes $bytes -ImageHash $ImageHash
        } catch {
            $cacheKey = Get-BridgeImageCacheKey -Url $ImageUrl
            $null = $script:BridgeImageCacheOrder.Remove($cacheKey)
            $null = $script:BridgeImageBytesByUrl.Remove($cacheKey)
            $null = $script:BridgeImageHashByUrl.Remove($cacheKey)
            $safeImageUrl = Get-BridgeSanitizedDisplayUrl -Url $ImageUrl -BaseUrl $BaseUrl
            $safeErrorMessage = $script:ErrorUrlSanitizeRegex.Replace(
                [string]$_.Exception.Message,
                { param($match) Get-BridgeSanitizedDisplayUrl -Url $match.Value -BaseUrl $BaseUrl }
            )
            $writeBridgeLogSplat = @{
                Stage         = 'Σφάλμα'
                Message       = "❌ Αποτυχία λήψης/hashing εικόνας για $safeImageUrl`: $safeErrorMessage"
                Level         = 'Warning'
                WarningPrefix = 'Image hash error log write failed'
            }
            Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration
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
