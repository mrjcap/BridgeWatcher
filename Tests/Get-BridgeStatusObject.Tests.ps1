Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

Describe -Name 'Get-BridgeStatusObject' -Fixture {
    BeforeAll -Scriptblock {

        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeHttpExceptionInfo.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeStatusObject.ps1"
        $script:Config = New-BridgeConfiguration

        <#
        .SYNOPSIS
        Starts a single-response loopback HTTPS server on an ephemeral port.
        .DESCRIPTION
        Binds a TcpListener on 127.0.0.1 without requiring Windows URL ACL reservations and serves one configured HTTP/1.1 response in a background runspace.
        .PARAMETER StatusCode
        HTTP status code to return.
        .PARAMETER BodyBytes
        Raw body bytes to write to the response stream.
        .PARAMETER ContentType
        Optional HTTP Content-Type header.
        .PARAMETER RedirectLocation
        Optional HTTP Location header for 3xx responses.
        #>
        function script:Start-OneShotImageServer {
            [CmdletBinding()]
            [OutputType([PSCustomObject])]
            param(
                [Parameter(Mandatory)][int]$StatusCode,
                [Parameter()][byte[]]$BodyBytes = [byte[]]@(),
                [Parameter()][string]$ContentType = 'application/octet-stream',
                [Parameter()][string]$RedirectLocation = ''
            )

            $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $listener.Start()
            $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
            $requests = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
            $key = [System.Security.Cryptography.RSA]::Create(2048)
            $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
                'CN=localhost', $key, [System.Security.Cryptography.HashAlgorithmName]::SHA256,
                [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $now = [DateTimeOffset]::UtcNow
            $generated = $request.CreateSelfSigned($now.AddMinutes(-1), $now.AddHours(1))
            try {
                $cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
                    $generated.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx))
            } finally {
                $generated.Dispose()
            }
            $ps = [powershell]::Create()
            $null = $ps.AddScript({
                param($ListenerObj, $Code, $Bytes, $Type, $Location, $RequestQueue, $Certificate)
                try {
                    $client = $ListenerObj.AcceptTcpClient()
                    try {
                        $ListenerObj.Stop()
                        $stream = [System.Net.Security.SslStream]::new($client.GetStream())
                        $stream.AuthenticateAsServer($Certificate, $false, [System.Security.Authentication.SslProtocols]::Tls12, $false)
                        $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::ASCII, $false, 1024, $true)
                        try {
                            $requestLine = $reader.ReadLine()
                            $RequestQueue.Enqueue([string]$requestLine)
                            while ($true) {
                                $headerLine = $reader.ReadLine()
                                if ([string]::IsNullOrEmpty($headerLine)) { break }
                            }
                        } finally {
                            $reader.Dispose()
                        }

                        $reason = if ($Code -eq 302) { 'Found' } else { 'OK' }
                        $bodyLength = if ($null -ne $Bytes) { $Bytes.Length } else { 0 }
                        $headers = [System.Text.StringBuilder]::new()
                        $null = $headers.Append("HTTP/1.1 $Code $reason`r`n")
                        if (-not [string]::IsNullOrEmpty($Location)) { $null = $headers.Append("Location: $Location`r`n") }
                        if (-not [string]::IsNullOrEmpty($Type)) { $null = $headers.Append("Content-Type: $Type`r`n") }
                        $null = $headers.Append("Content-Length: $bodyLength`r`nConnection: close`r`n`r`n")
                        $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($headers.ToString())
                        $stream.Write($headerBytes, 0, $headerBytes.Length)
                        if ($bodyLength -gt 0) {
                            $stream.Write($Bytes, 0, $bodyLength)
                        }
                        $stream.Flush()
                    } finally {
                        $client.Close()
                    }
                } catch {
                    $null = $_
                }
            }).AddArgument($listener).AddArgument($StatusCode).AddArgument($BodyBytes).AddArgument($ContentType).AddArgument($RedirectLocation).AddArgument($requests).AddArgument($cert)

            return [PSCustomObject]@{
                Certificate = $cert
                Key         = $key
                Listener   = $listener
                PowerShell = $ps
                Handle     = $ps.BeginInvoke()
                Url        = "https://127.0.0.1:$port/image.php"
                Requests   = $requests
            }
        }

        <#
        .SYNOPSIS
        Stops and disposes a single-response loopback HTTP server.
        .DESCRIPTION
        Stops the TcpListener, finishes the background runspace, and disposes resources.
        .PARAMETER Server
        Server object returned by Start-OneShotImageServer.
        #>
        function script:Stop-OneShotImageServer {
            [CmdletBinding()]
            [OutputType([void])]
            param([Parameter(Mandatory)][PSCustomObject]$Server)

            try {
                $Server.Listener.Stop()
            } catch {
                $null = $_
            }
            try {
                if (-not $Server.Handle.IsCompleted) { $null = $Server.Handle.AsyncWaitHandle.WaitOne(2000) }
                $Server.PowerShell.EndInvoke($Server.Handle) | Out-Null
            } catch {
                $null = $_
            } finally {
                $Server.PowerShell.Dispose()
                $Server.Certificate.Dispose()
                $Server.Key.Dispose()
            }
        }
    }

    It -Name 'Δημιουργεί valid object για Ποσειδωνία' -Test {
        $obj = Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status 'Ανοιχτή' `
            -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'image-bridge-open.php?abc'
        $obj.GefyraName | Should -Be -ExpectedValue 'Ποσειδωνία'
        $obj.imageUrl | Should -Be -ExpectedValue 'https://www.topvision.gr/dioriga/image-bridge-open.php?abc'
    }
    It -Name 'Δημιουργεί valid object για Ισθμία με absolute URL' -Test {
        $obj = Get-BridgeStatusObject -Configuration $script:Config -Location 'isthmia' -Status 'Μόνιμα κλειστή' `
            -Timestamp '2025-04-10T14:00:00Z' -ImageSrc 'https://topvision.gr/direct.png'
        $obj.GefyraName | Should -Be -ExpectedValue 'Ισθμία'
        $obj.imageUrl | Should -Be -ExpectedValue 'https://topvision.gr/direct.png'
    }

    Context -Name 'Parameter Validation' -Fixture {
        It -Name 'Ρίχνει σφάλμα για κενό Location' -Test {
            { Get-BridgeStatusObject -Configuration $script:Config -Location '' -Status 'Ανοιχτή' -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'test.jpg' } | Should -Throw
        }

        It -Name 'Ρίχνει σφάλμα για κενό Status' -Test {
            { Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status '' -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'test.jpg' } | Should -Throw
        }

        It -Name 'Ρίχνει σφάλμα για κενό Timestamp' -Test {
            { Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status 'Ανοιχτή' -Timestamp '' -ImageSrc 'test.jpg' } | Should -Throw
        }

        It -Name 'Ρίχνει σφάλμα για κενό ImageSrc' -Test {
            { Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status 'Ανοιχτή' -Timestamp '2025-04-10T13:00:00Z' -ImageSrc '' } | Should -Throw
        }

        It -Name 'Ρίχνει σφάλμα για άκυρο BaseUrl' -Test {
            { Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status 'Ανοιχτή' -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'test.jpg' -BaseUrl 'not-a-valid-url' } | Should -Throw
        }

        It -Name 'Δέχεται έγκυρο BaseUrl' -Test {
            $obj = Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status 'Ανοιχτή' -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'test.jpg' -BaseUrl 'https://custom.com/'
            $obj.imageUrl | Should -Be -ExpectedValue 'https://custom.com/test.jpg'
        }

        It -Name 'Ρίχνει σφάλμα INVALID_IMAGE_HOST όταν το absolute ImageSrc δείχνει σε μη έγκριτο host' -Test {
            Mock -CommandName Get-BridgeImageBuffer -MockWith { }
            $untrustedSplat = @{
                Configuration = $script:Config
                Location      = 'isthmia'
                Status        = $script:Config.Statuses.ClosedWithSchedule
                Timestamp     = '2025-04-10T13:00:00Z'
                ImageSrc      = 'https://169.254.169.254/latest/meta-data/schedule.php'
            }
            { Get-BridgeStatusObject @untrustedSplat } | Should -Throw -ErrorId '*INVALID_IMAGE_HOST*'
            Should -Invoke -CommandName Get-BridgeImageBuffer -Times 0 -Exactly
        }

        It -Name 'Resolves root-relative ImageSrc against the trusted host without doubling the base path' -Test {
            $obj = Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status $script:Config.Statuses.Open `
                -Timestamp '2025-04-10T13:00:00Z' -ImageSrc '/dioriga/image-bridge-open-no-schedule.php?1'
            $obj.ImageUrl | Should -BeExactly -ExpectedValue 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php?1'
        }

        It -Name 'Rejects ImageSrc with <Case> using INVALID_IMAGE_HOST' -ForEach @(
            @{ Case = 'embedded credentials'; ImageSrc = 'https://user:secret@www.topvision.gr/dioriga/image-bridge-open-no-schedule.php' }
            @{ Case = 'protocol-relative untrusted host'; ImageSrc = '//evil.example/image-bridge-open-no-schedule.php' }
            @{ Case = 'malformed URI syntax'; ImageSrc = 'https://[::1' }
        ) -Test {
            Mock -CommandName Get-BridgeImageBuffer -MockWith { }
            {
                Get-BridgeStatusObject -Configuration $script:Config -Location 'isthmia' -Status $script:Config.Statuses.Open `
                    -Timestamp '2025-04-10T13:00:00Z' -ImageSrc $ImageSrc
            } | Should -Throw -ErrorId '*INVALID_IMAGE_HOST*'
            Should -Invoke -CommandName Get-BridgeImageBuffer -Times 0 -Exactly -Scope It
        }
    }

    Context -Name 'ClosedWithSchedule Hashing' -Fixture {
        It -Name 'Υπολογίζει το ImageHash όταν η κατάσταση είναι Κλειστή με πρόγραμμα' -Test {
            $config = New-BridgeConfiguration
            $contentBytes = [System.Text.Encoding]::UTF8.GetBytes("fake image content")
            Mock -CommandName Get-BridgeImageBuffer -MockWith {
                return $contentBytes
            }
            $obj = Get-BridgeStatusObject -Location 'isthmia' -Status $config.Statuses.ClosedWithSchedule `
                -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'schedule.php' -Configuration $config
            $obj.ImageHash | Should -Not -BeNullOrEmpty
            $obj.ImageHash | Should -Be -ExpectedValue '50E7825D3A7F7EF39C0D330A69E9AC35'
            Should -Invoke -CommandName Get-BridgeImageBuffer -Times 1 -Exactly -ParameterFilter {
                $TimeoutSec -eq $config.Defaults.HttpRequestTimeout
            }
        }

        It -Name 'Invalidates only the failed image so OCR cannot reuse an earlier closure schedule' -Test {
            $parameters = @{
                Configuration = $script:Config
                Location      = 'isthmia'
                Status        = $script:Config.Statuses.ClosedWithSchedule
                Timestamp     = '2025-04-10T13:00:00Z'
                ImageSrc      = 'stale-schedule.php'
            }
            Mock -CommandName Write-BridgeLog -MockWith { }
            Mock -CommandName Get-BridgeImageBuffer -MockWith { return [byte[]]@(1, 2, 3) }
            $previous = Get-BridgeStatusObject @parameters
            $otherUrl = "$($script:Config.Urls.BaseImage)/other-schedule.php"
            $script:BridgeImageBytesByUrl[$otherUrl] = [byte[]]@(9)

            $openParameters = $parameters.Clone()
            $openParameters.Status = $script:Config.Statuses.Open
            $openParameters.ImageSrc = 'image-bridge-open-no-schedule.php?1'
            $null = Get-BridgeStatusObject @openParameters

            Mock -CommandName Get-BridgeImageBuffer -MockWith { throw 'Connection timeout' }
            $current = Get-BridgeStatusObject @parameters
            $current.ImageHash | Should -BeNullOrEmpty
            { Get-BridgeCachedImageBytes -Url $current.ImageUrl } | Should -Throw -ExpectedMessage '*Connection timeout*'
            $script:BridgeImageBytesByUrl.ContainsKey($previous.ImageUrl) | Should -BeFalse
            $script:BridgeImageBytesByUrl[$otherUrl][0] | Should -Be -ExpectedValue 9
        }

        It -Name 'Returns the known status without a hash and redacts query secrets when the image download fails' -Test {
            $config = New-BridgeConfiguration
            $loggedMessages = [System.Collections.Generic.List[string]]::new()
            Mock -CommandName Get-BridgeImageBuffer -MockWith {
                throw 'Redirect refused for https://www.topvision.gr/dioriga/schedule.php?token=secret999#frag'
            }
            Mock -CommandName Write-BridgeLog -MockWith {
                param($Message)
                $loggedMessages.Add([string]$Message)
            }
            $obj = Get-BridgeStatusObject -Location 'isthmia' -Status $config.Statuses.ClosedWithSchedule `
                -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'schedule.php?token=secret999#frag' -Configuration $config
            $obj.GefyraStatus | Should -Be -ExpectedValue $config.Statuses.ClosedWithSchedule
            $obj.ImageHash | Should -BeNullOrEmpty
            Should -Invoke -CommandName Write-BridgeLog -Times 1 -ParameterFilter { $Stage -eq 'Σφάλμα' -and $Level -eq 'Warning' }
            ($loggedMessages -join "`n") | Should -Match -RegularExpression 'https://www\.topvision\.gr/dioriga/schedule\.php'
            ($loggedMessages -join "`n") | Should -Not -Match -RegularExpression 'token=secret999|#frag'
        }

        It -Name 'Preserves null ImageHash fallback and emits a warning when both image download and error logging fail' -Test {
            $config = New-BridgeConfiguration
            Mock -CommandName Get-BridgeImageBuffer -MockWith { throw 'Connection timeout' }
            Mock -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Log disk full') }
            Mock -CommandName Write-Warning -MockWith {}

            $obj = Get-BridgeStatusObject -Location 'isthmia' -Status $config.Statuses.ClosedWithSchedule `
                -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'schedule.php' -Configuration $config

            $obj.GefyraStatus | Should -BeExactly -ExpectedValue $config.Statuses.ClosedWithSchedule
            $obj.ImageHash | Should -BeNullOrEmpty
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Log disk full*' }
        }

        It -Name 'Retains both current-poll schedule images when a warm cache exceeds 4 entries' -Test {
            $script:BridgeImageBytesByUrl.Clear()
            $script:BridgeImageCacheOrder.Clear()
            $script:BridgeImageBytesByUrl["$($script:Config.Urls.BaseImage)/old-1.php"] = [byte[]]@(1)
            $script:BridgeImageBytesByUrl["$($script:Config.Urls.BaseImage)/old-2.php"] = [byte[]]@(2)
            $script:BridgeImageBytesByUrl["$($script:Config.Urls.BaseImage)/old-3.php"] = [byte[]]@(3)

            Mock -CommandName Get-BridgeImageBuffer -MockWith { return [byte[]]@(10, 20, 30) }

            $first = Get-BridgeStatusObject -Location 'poseidonia' -Status $script:Config.Statuses.ClosedWithSchedule `
                -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'pos-current.php?1' -Configuration $script:Config
            $second = Get-BridgeStatusObject -Location 'isthmia' -Status $script:Config.Statuses.ClosedWithSchedule `
                -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'ist-current.php?1' -Configuration $script:Config

            $script:BridgeImageBytesByUrl.Count | Should -Be -ExpectedValue 4
            $script:BridgeImageBytesByUrl.ContainsKey($first.ImageUrl) | Should -BeTrue
            $script:BridgeImageBytesByUrl.ContainsKey($second.ImageUrl) | Should -BeTrue
            $null = Get-BridgeCachedImageBytes -Url $first.ImageUrl -TimeoutSec 60
            Should -Invoke -CommandName Get-BridgeImageBuffer -Times 2 -Exactly -Scope It
        }

        It -Name 'Normalizes host casing across cache refresh and eviction while preserving path casing' -Test {
            $script:BridgeImageBytesByUrl.Clear()
            $script:BridgeImageCacheOrder.Clear()
            $script:FetchCount = 0
            Mock -CommandName Get-BridgeImageBuffer -MockWith {
                $script:FetchCount++
                return [byte[]]@($script:FetchCount)
            }

            $base = $script:Config.Urls.BaseImage.TrimEnd('/')
            $common = @{
                Location      = 'isthmia'
                Status        = $script:Config.Statuses.ClosedWithSchedule
                Timestamp     = '2025-04-10T13:00:00Z'
                Configuration = $script:Config
            }
            foreach ($path in @('CasePath.php', 'casepath.php', 'third.php', 'fourth.php')) {
                $null = Get-BridgeStatusObject @common -ImageSrc "$base/$path"
            }

            $script:BridgeImageBytesByUrl.Count | Should -Be -ExpectedValue 4
            (Get-BridgeCachedImageBytes -Url "$base/CasePath.php")[0] | Should -Be -ExpectedValue 1
            (Get-BridgeCachedImageBytes -Url "$base/casepath.php")[0] | Should -Be -ExpectedValue 2

            $upperHostUrl = ($base -replace 'https://www\.topvision\.gr', 'HTTPS://WWW.TOPVISION.GR') + '/CasePath.php'
            foreach ($src in @($upperHostUrl, "$base/fifth.php")) {
                $null = Get-BridgeStatusObject @common -ImageSrc $src
            }

            $script:BridgeImageBytesByUrl.Count | Should -Be -ExpectedValue 4
            $script:BridgeImageCacheOrder.Count | Should -Be -ExpectedValue 4
            $script:BridgeImageBytesByUrl.ContainsKey("$base/casepath.php") | Should -BeFalse
            $script:BridgeImageBytesByUrl.ContainsKey("$base/CasePath.php") | Should -BeTrue
            (Get-BridgeCachedImageBytes -Url $upperHostUrl)[0] | Should -Be -ExpectedValue 5
            Get-BridgeImageCacheKey -Url 'relative/Schedule.php' | Should -Be -ExpectedValue 'relative/Schedule.php'
            Should -Invoke -CommandName Get-BridgeImageBuffer -Times 6 -Exactly -Scope It
        }

        It -Name 'Rejects a <Case> URL at the image download boundary' -ForEach @(
            @{ Case = 'plaintext'; ImageUrl = [UriBuilder]::new('http', 'example.com', -1, '/image').Uri.AbsoluteUri }
            @{ Case = 'credential-bearing'; ImageUrl = 'https://test-user:test-password@example.com/image' }
            @{ Case = 'relative'; ImageUrl = '/image.png' }
        ) -Test {
            Mock -CommandName Invoke-WebRequest -MockWith { throw 'Unexpected download' }
            { Get-BridgeImageBuffer -Url $ImageUrl } | Should -Throw -ExpectedMessage '*HTTPS*'
            Should -Invoke -CommandName Invoke-WebRequest -Times 0 -Exactly -Scope It
        }

        It -Name 'Does not follow redirects for <Client> requests' -ForEach @(
            @{ Client = 'status' }
            @{ Client = 'image' }
        ) -Test {
            $PSDefaultParameterValues = @{'Invoke-WebRequest:SkipCertificateCheck' = $true}
            $targetServer = Start-OneShotImageServer -StatusCode 200 -BodyBytes ([byte[]]@(1, 2, 3, 4))
            $redirectServer = Start-OneShotImageServer -StatusCode 302 -RedirectLocation $targetServer.Url
            try {
                if ($Client -eq 'status') {
                    . "$PSScriptRoot/../BridgeWatcher/Public/Get-BridgeStatus.ps1"
                    . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeHttpExceptionInfo.ps1"
                    $config = New-BridgeConfiguration
                    $config.Urls.Source = $redirectServer.Url
                    $config.Defaults.HttpRequestTimeout = 2
                    Mock -CommandName Start-Sleep -MockWith {}
                    { Get-BridgeStatus -Configuration $config } | Should -Throw -ErrorId '*HTTP_ERROR*'
                } else {
                    { Get-BridgeImageBuffer -Url $redirectServer.Url -TimeoutSec 5 } | Should -Throw
                }
                $redirectServer.Requests.Count | Should -Be -ExpectedValue 1
                $targetServer.Requests.Count | Should -Be -ExpectedValue 0
            } finally {
                Stop-OneShotImageServer -Server $redirectServer
                Stop-OneShotImageServer -Server $targetServer
            }
        }

        It -Name 'Preserves raw binary image bytes when server responds with text/plain; charset=iso-8859-1' -Test {
            $pngHeader = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
            $PSDefaultParameterValues = @{'Invoke-WebRequest:SkipCertificateCheck' = $true}
            $server = Start-OneShotImageServer -StatusCode 200 -BodyBytes $pngHeader -ContentType 'text/plain; charset=iso-8859-1'
            try {
                $downloaded = Get-BridgeImageBuffer -Url $server.Url -TimeoutSec 5
                $downloaded.Length | Should -Be -ExpectedValue 8
                $downloaded[0] | Should -Be -ExpectedValue 0x89
            } finally {
                Stop-OneShotImageServer -Server $server
            }
        }

        It -Name 'Redacts rejected image URLs in exceptions (<Case>)' -ForEach @(
            @{ Case = 'resolved untrusted URL'; ImageSrc = 'https://user:pass@evil.example/img.php?secret=hidden#frag'; ExpectedDisplay = 'https://evil.example/img.php' }
            @{ Case = 'https without slash and at-sign in query'; ImageSrc = 'https://evil.example?token=prefix@SECRET'; ExpectedDisplay = 'https://evil.example/' }
            @{ Case = 'non-hierarchical URI scheme with credentials'; ImageSrc = 'mailto:user:pass@evil.example?secret=hidden#frag'; ExpectedDisplay = 'mailto:evil.example' }
            @{ Case = 'non-hierarchical URI with at-sign in query'; ImageSrc = 'mailto:foo?token=a@SECRET#frag'; ExpectedDisplay = 'mailto:foo' }
            @{ Case = 'opaque scheme without host'; ImageSrc = 'custom:user:pass@evil.example/img.php?secret=hidden'; ExpectedDisplay = 'custom:<redacted>' }
            @{ Case = 'unparseable malformed URL'; ImageSrc = '//user:pass@[::1'; ExpectedDisplay = '<unparseable-uri>' }
        ) -Test {
            $err = $null
            try {
                Get-BridgeStatusObject -Configuration $script:Config -Location 'isthmia' -Status 'Ανοιχτή' -Timestamp '2025-04-10T13:00:00Z' -ImageSrc $ImageSrc
            } catch {
                $err = $_
            }

            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -Match -RegularExpression ([regex]::Escape($ExpectedDisplay))
            $err.TargetObject | Should -BeExactly -ExpectedValue $ExpectedDisplay
            $err.Exception.Message | Should -Not -Match -RegularExpression 'user:pass|secret=hidden|a@SECRET|#frag'
            Get-BridgeSanitizedDisplayUrl -Url '   ' -BaseUrl $script:Config.Urls.BaseImage | Should -BeExactly -ExpectedValue '<unparseable-uri>'
        }

        It -Name 'Retries transient download failures in Get-BridgeImageBuffer and fails fast on HTTP 404' -Test {
            $script:ImgAttempt = 0
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Invoke-WebRequest -MockWith {
                $script:ImgAttempt++
                if ($script:ImgAttempt -eq 1) {
                    throw [System.Net.Http.HttpRequestException]::new('Transient 503')
                }
                return [pscustomobject]@{ Content = [byte[]]@(7, 8, 9) }
            }

            $bytes = Get-BridgeImageBuffer -Url 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-posidonia.php?2' -TimeoutSec 5
            $bytes.Length | Should -Be -ExpectedValue 3
            $bytes[0] | Should -Be -ExpectedValue 7
            $script:ImgAttempt | Should -Be -ExpectedValue 2

            $script:FatalAttempt = 0
            Mock -CommandName Invoke-WebRequest -MockWith {
                $script:FatalAttempt++
                $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::NotFound)
                throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('404 Not Found', $resp)
            }
            { Get-BridgeImageBuffer -Url 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-posidonia.php?404' -TimeoutSec 5 } | Should -Throw -ExpectedMessage '*404*'
            $script:FatalAttempt | Should -Be -ExpectedValue 1
        }

        It -Name 'Retries empty 200 image responses and succeeds when a later attempt returns bytes' -Test {
            $script:EmptyImgAttempt = 0
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Invoke-WebRequest -MockWith {
                $script:EmptyImgAttempt++
                if ($script:EmptyImgAttempt -eq 1) {
                    return [pscustomobject]@{ Content = [byte[]]@() }
                }
                return [pscustomobject]@{ Content = 'PNGDATA' }
            }

            $bytes = Get-BridgeImageBuffer -Url 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-posidonia.php?empty-retry' -TimeoutSec 5
            $bytes.Length | Should -Be -ExpectedValue 7
            $script:EmptyImgAttempt | Should -Be -ExpectedValue 2

            Mock -CommandName Invoke-WebRequest -MockWith { return [pscustomobject]@{ Content = [byte[]]@() } }
            { Get-BridgeImageBuffer -Url 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-posidonia.php?always-empty' -TimeoutSec 5 } | Should -Throw -ExpectedMessage '*empty response body*'
        }

        It -Name 'Disposes RawContentStream and BaseResponse on non-IDisposable responses and percent-escapes bracketed query strings' -Test {
            $imgStream = [System.IO.MemoryStream]::new([byte[]]@(1, 2, 3, 4))
            $imgBase = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::OK)
            $imgBase.Content = [System.Net.Http.ByteArrayContent]::new([byte[]]@(1, 2, 3, 4))
            Mock -CommandName Invoke-WebRequest -MockWith {
                return [pscustomobject]@{
                    Content          = [byte[]]@(1, 2, 3, 4)
                    RawContentStream = $imgStream
                    BaseResponse     = $imgBase
                }
            }.GetNewClosure()

            $downloaded = Get-BridgeImageBuffer -Url 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-posidonia.php?dispose' -TimeoutSec 5
            $downloaded.Length | Should -Be -ExpectedValue 4
            $imgStream.CanRead | Should -BeFalse
            $imgBaseDisposed = $false
            try { $null = $imgBase.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult() } catch [System.ObjectDisposedException] { $imgBaseDisposed = $true }
            $imgBaseDisposed | Should -BeTrue

            $bracketObj = Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status 'Ανοιχτή' `
                -Timestamp '2026-12-17T10:00:00+02:00' -ImageSrc 'image-bridge-open-no-schedule.php?a[0]=1'
            $bracketObj.ImageUrl | Should -BeExactly -ExpectedValue 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php?a%5B0%5D=1'
            Test-BridgeHttpsUrl -Url $bracketObj.ImageUrl | Should -BeTrue
        }
    }
}
