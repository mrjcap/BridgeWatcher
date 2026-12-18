$script:BridgeImageBytesByUrl = [System.Collections.Generic.Dictionary[string, byte[]]]::new([System.StringComparer]::Ordinal)
$script:BridgeImageHashByUrl = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:BridgeImageCacheOrder = [System.Collections.Generic.List[string]]::new()
$script:ErrorUrlSanitizeRegex = [regex]::new('(?i)(?:(?:[a-z][a-z0-9+.-]*:)?//|mailto:)[^\s''")<>]+', [System.Text.RegularExpressions.RegexOptions]::Compiled)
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

    $parsedBase = [uri]$BaseUrl
    $pathOnly = $parsedBase.GetLeftPart([System.UriPartial]::Path).TrimEnd('/')
    $uriObj = [uri]"$pathOnly/"
    $idnHost = $uriObj.IdnHost
    $hostName = if ($idnHost.StartsWith('www.', [System.StringComparison]::OrdinalIgnoreCase)) { $idnHost.Substring(4) } else { $idnHost }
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
        return "$authority$($parsedUri.PathAndQuery)$($parsedUri.Fragment)"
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
Tests whether a downloaded image byte buffer begins with HTML, SVG, or XML markup after stripping BOMs, comments, and XML declarations.

.DESCRIPTION
Handles UTF-8 and UTF-16 byte-order marks, leading whitespace beyond 64 bytes, XML prologs, and leading HTML comments so disguised WAF or PHP error pages are never hashed or sent to Vision OCR.

.PARAMETER Bytes
The raw response byte array to inspect.
#>
function Test-BridgeHtmlImagePayload {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][byte[]]$Bytes
    )

    $offset = 0
    $encoding = [System.Text.Encoding]::ASCII
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
        $offset = 3
        $encoding = [System.Text.Encoding]::UTF8
    } elseif ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) {
        $offset = 2
        $encoding = [System.Text.Encoding]::Unicode
    } elseif ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) {
        $offset = 2
        $encoding = [System.Text.Encoding]::BigEndianUnicode
    }
    $prefixLen = [System.Math]::Min(512, $Bytes.Length - $offset)
    if ($prefixLen -le 0) {
        return $false
    }
    $prefixText = $encoding.GetString($Bytes, $offset, $prefixLen)
    $stripped = [regex]::Replace($prefixText, '(?is)^(?:\s|<\?xml\b[^>]*\?>|<!--(?:>|->|.*?--!?>|.*$))+', '', [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(1))
    return ($stripped -match '(?i)^(?:<!DOCTYPE\b|<html[\s>]|<head[\s>]|<body[\s>]|<svg[\s>]|<title[\s>]|<script[\s>])')
}

<#
.SYNOPSIS
Extracts raw bytes from an Invoke-WebRequest response object.
.DESCRIPTION
Prefers RawContentStream when it is a non-empty MemoryStream, falls back to byte array Content, and otherwise UTF-8 encodes string Content.
.PARAMETER Response
The HTTP response object returned by Invoke-WebRequest.
.OUTPUTS
[byte[]]
#>
function ConvertTo-BridgeImageByteBuffer {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][object]$Response
    )

    $headersProp = $Response.PSObject.Properties['Headers']
    if ($null -ne $headersProp -and $null -ne $headersProp.Value -and $headersProp.Value -is [System.Collections.IDictionary]) {
        $contentType = $null
        if (([System.Collections.IDictionary]$headersProp.Value).Contains('Content-Type')) {
            $contentType = [string](([System.Collections.IDictionary]$headersProp.Value).get_Item('Content-Type'))
        }
        if (-not [string]::IsNullOrEmpty($contentType) -and $contentType -match '(?i)\b(?:text/html|application/xhtml\+xml|image/svg\+xml)\b') {
            throw [System.IO.IOException]::new("Image download returned unexpected HTML Content-Type '$contentType'.")
        }
    }
    $rawProp = $Response.PSObject.Properties['RawContentStream']
    [byte[]]$bytes = if ($null -ne $rawProp -and $rawProp.Value -is [System.IO.MemoryStream] -and $rawProp.Value.Length -gt 0) {
        [byte[]]($rawProp.Value.ToArray())
    } elseif ($Response.Content -is [byte[]]) {
        $Response.Content
    } else {
        [System.Text.Encoding]::UTF8.GetBytes([string]$Response.Content)
    }
    if ($null -eq $bytes -or $bytes.Length -eq 0) {
        throw [System.IO.IOException]::new('Image download returned an empty response body.')
    }
    if (Test-BridgeHtmlImagePayload -Bytes $bytes) {
        throw [System.IO.IOException]::new('Image download returned an HTML document instead of image bytes.')
    }
    $PSCmdlet.WriteObject($bytes, $false)
}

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
    [OutputType([byte[]])]
    param(
        [string]$Url,
        [int]$TimeoutSec = 60
    )
    if (-not (Test-BridgeHttpsUrl -Url $Url)) {
        throw [System.ArgumentException]::new('The image URL must be an absolute HTTPS URL without embedded credentials.')
    }
    $fatalCodes = @(300, 301, 302, 303, 307, 308, 400, 401, 403, 404)
    $maxRetries = 3
    for ($attempt = 1; $attempt -le $maxRetries; $attempt++) {
        $response = $null
        try {
            $response = Invoke-WebRequest -Uri $Url -TimeoutSec $TimeoutSec -UseBasicParsing -MaximumRedirection 0 -ErrorAction Stop -Method Get
            [byte[]]$bytes = ConvertTo-BridgeImageByteBuffer -Response $response
            $PSCmdlet.WriteObject($bytes, $false)
            return
        } catch {
            $errInfo = Get-BridgeHttpExceptionInfo -Exception $_.Exception -FatalStatusCodes $fatalCodes
            if ($errInfo.Response -is [System.IDisposable]) { $errInfo.Response.Dispose() }
            if ($errInfo.IsFatal -or $attempt -eq $maxRetries -or $_.Exception.Message -match '\((30[012378]|40[0134])\)') { throw }
            Start-Sleep -Milliseconds ((200 * $attempt) + (Get-Random -Minimum 25 -Maximum 125))
        } finally {
            Close-BridgeWebResponse -Response $response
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
    $imageUriObj = $null
    $resolved = [uri]::TryCreate($baseUri, $ImageSrc, [ref]$imageUriObj)
    $imageHost = if ($resolved) {
        $imgIdnHost = $imageUriObj.IdnHost
        if ($imgIdnHost.StartsWith('www.', [System.StringComparison]::OrdinalIgnoreCase)) { $imgIdnHost.Substring(4) } else { $imgIdnHost }
    } else {
        ''
    }
    $isTrusted = $resolved -and
        $imageUriObj.Scheme -eq 'https' -and
        $imageUriObj.Port -eq $baseUri.Port -and
        [string]::IsNullOrEmpty($imageUriObj.UserInfo) -and
        [string]::Equals($imageHost, $baseHost, [System.StringComparison]::OrdinalIgnoreCase)
    if (-not $isTrusted) {
        $displayUrl = Get-BridgeSanitizedDisplayUrl -Url $ImageSrc -BaseUrl $BaseUrl
        $Cmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
            [System.Exception]::new("Untrusted or invalid image URI origin: $displayUrl"),
            'INVALID_IMAGE_HOST',
            [System.Management.Automation.ErrorCategory]::SecurityError,
            $displayUrl
        ))
    }
    $authorityPart = $imageUriObj.GetLeftPart([System.UriPartial]::Authority)
    $suffixPart = $imageUriObj.AbsoluteUri.Substring($authorityPart.Length).Replace('[', '%5B').Replace(']', '%5D')
    $firstHash = $suffixPart.IndexOf('#')
    if ($firstHash -ge 0) {
        $fragBody = $suffixPart.Substring($firstHash + 1).Replace('#', '%23')
        $suffixPart = $suffixPart.Substring(0, $firstHash + 1) + $fragBody
    }
    return "$authorityPart$suffixPart"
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
