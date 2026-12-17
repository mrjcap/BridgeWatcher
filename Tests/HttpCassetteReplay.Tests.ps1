Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1') -Force
. (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelper.ps1')

Describe -Name 'Sanitized HTTP Cassette Replay over Loopback Socket' -Fixture {
    BeforeAll -Scriptblock {
        $script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..'))
        $script:FixturesDir = Join-Path -Path $script:RepoRoot -ChildPath 'Tests/E2E/fixtures'
        $script:HtmlFixtureBytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $script:FixturesDir -ChildPath 'dioriga.html'))
        $script:PngFixtureBytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $script:FixturesDir -ChildPath 'poseidonia-schedule.png'))
        $script:VisionFixtureBytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $script:FixturesDir -ChildPath 'vision-response.json'))

        <#
        .SYNOPSIS
        Allocates an unused loopback TCP port on 127.0.0.1.

        .DESCRIPTION
        Briefly binds a TcpListener to port 0 on loopback, captures the assigned port, and stops the listener cleanly.
        #>
        function script:Get-FreeLoopbackPort {
            [CmdletBinding()]
            [OutputType([int])]
            param()

            $tcp = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            try {
                $tcp.Start()
                return ([System.Net.IPEndPoint]$tcp.LocalEndpoint).Port
            } finally {
                $tcp.Stop()
            }
        }

        <#
        .SYNOPSIS
        Starts a background loopback HttpListener serving scripted HTTP cassettes.

        .DESCRIPTION
        Launches an HttpListener inside a dedicated PowerShell runspace that pops scripted responses per route path and records every incoming HTTP request.

        .PARAMETER Port
        Loopback TCP port to bind.
        #>
        function script:Start-HttpCassetteServer {
            [CmdletBinding()]
            [OutputType([hashtable])]
            param(
                [Parameter(Mandatory)][int]$Port
            )

            $routes = [System.Collections.Concurrent.ConcurrentDictionary[string, System.Collections.Concurrent.ConcurrentQueue[hashtable]]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $requests = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
            $listener = [System.Net.HttpListener]::new()
            $prefix = "http://127.0.0.1:$Port/"
            $listener.Prefixes.Add($prefix)
            $listener.Start()

            $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
            $runspace.Open()
            $ps = [powershell]::Create()
            $ps.Runspace = $runspace
            $null = $ps.AddScript({
                param($ListenerObj, $RouteMap, $RequestLog)
                while ($ListenerObj.IsListening) {
                    $ctx = $null
                    try {
                        $ctx = $ListenerObj.GetContext()
                    } catch {
                        break
                    }
                    try {
                        $req = $ctx.Request
                        $bodyText = ''
                        if ($req.HasEntityBody) {
                            $reader = [System.IO.StreamReader]::new($req.InputStream, [System.Text.Encoding]::UTF8)
                            try {
                                $bodyText = $reader.ReadToEnd()
                            } finally {
                                $reader.Dispose()
                            }
                        }
                        $apiKeyHeader = [string]$req.Headers['X-Goog-Api-Key']
                        $pathKey = $req.Url.AbsolutePath
                        $RequestLog.Enqueue(@{
                            Method  = $req.HttpMethod
                            Path    = $pathKey
                            Query   = $req.Url.Query
                            ApiKey  = $apiKeyHeader
                            Body    = $bodyText
                        })

                        $queue = $null
                        $cassette = $null
                        if ($RouteMap.TryGetValue($pathKey, [ref]$queue)) {
                            $null = $queue.TryDequeue([ref]$cassette)
                        }
                        if ($null -eq $cassette) {
                            $cassette = @{
                                StatusCode  = 404
                                ContentType = 'text/plain; charset=utf-8'
                                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('no cassette queued')
                                Headers     = @{}
                                Truncate    = $false
                            }
                        }

                        $resp = $ctx.Response
                        $resp.StatusCode = [int]$cassette.StatusCode
                        if ($cassette.ContainsKey('ContentType') -and -not [string]::IsNullOrWhiteSpace([string]$cassette.ContentType)) {
                            $resp.ContentType = [string]$cassette.ContentType
                        }
                        if ($cassette.ContainsKey('Headers') -and $null -ne $cassette.Headers) {
                            foreach ($hk in $cassette.Headers.Keys) {
                                $resp.Headers[$hk] = [string]$cassette.Headers[$hk]
                            }
                        }
                        if ($cassette.ContainsKey('Truncate') -and $cassette.Truncate) {
                            $resp.ContentLength64 = 1024
                            $partial = [byte[]]@(0x89, 0x50, 0x4E, 0x47)
                            $resp.OutputStream.Write($partial, 0, $partial.Length)
                            $resp.OutputStream.Flush()
                            $resp.Abort()
                        } else {
                            [byte[]]$outBytes = if ($cassette.ContainsKey('BodyBytes') -and $null -ne $cassette.BodyBytes) {
                                [byte[]]$cassette.BodyBytes
                            } else {
                                [byte[]]@()
                            }
                            $resp.ContentLength64 = $outBytes.Length
                            if ($outBytes.Length -gt 0) {
                                $resp.OutputStream.Write($outBytes, 0, $outBytes.Length)
                            }
                            $resp.OutputStream.Close()
                            $resp.Close()
                        }
                    } catch {
                        try { $ctx.Response.Abort() } catch { $null = $_ }
                    }
                }
            }).AddArgument($listener).AddArgument($routes).AddArgument($requests)
            $asyncHandle = $ps.BeginInvoke()

            return @{
                BaseUrl     = "http://127.0.0.1:$Port"
                Listener    = $listener
                Runspace    = $runspace
                PowerShell  = $ps
                AsyncHandle = $asyncHandle
                Routes      = $routes
                Requests    = $requests
            }
        }

        <#
        .SYNOPSIS
        Stops and disposes a background loopback HttpListener cassette server.

        .DESCRIPTION
        Closes the HttpListener, waits briefly for the worker runspace to exit, and disposes PowerShell and Runspace instances.

        .PARAMETER Server
        Hashtable returned by Start-HttpCassetteServer.
        #>
        function script:Stop-HttpCassetteServer {
            [CmdletBinding()]
            param(
                [Parameter(Mandatory)][hashtable]$Server
            )

            try {
                if ($Server.Listener.IsListening) {
                    $Server.Listener.Stop()
                }
            } catch {
                $null = $_
            }
            try { $Server.Listener.Close() } catch { $null = $_ }
            try { $Server.PowerShell.Stop() } catch { $null = $_ }
            try { $Server.PowerShell.Dispose() } catch { $null = $_ }
            try { $Server.Runspace.Close() } catch { $null = $_ }
            try { $Server.Runspace.Dispose() } catch { $null = $_ }
        }

        <#
        .SYNOPSIS
        Queues one or more scripted HTTP cassette responses for a route path.

        .DESCRIPTION
        Clears existing queued cassettes on RoutePath and enqueues the supplied cassette response descriptors in order.

        .PARAMETER Server
        Active cassette server handle.

        .PARAMETER RoutePath
        Absolute URI path such as /dioriga/ or /1/messages.json.

        .PARAMETER Responses
        Ordered array of cassette response hashtables.
        #>
        function script:Set-HttpCassetteRoute {
            [CmdletBinding()]
            param(
                [Parameter(Mandatory)][hashtable]$Server,
                [Parameter(Mandatory)][string]$RoutePath,
                [Parameter(Mandatory)][hashtable[]]$Responses
            )

            $q = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
            foreach ($r in $Responses) {
                $q.Enqueue($r)
            }
            $Server.Routes[$RoutePath] = $q
        }

        <#
        .SYNOPSIS
        Drains and returns recorded incoming HTTP requests from the cassette server.

        .DESCRIPTION
        Removes all recorded request entries from the concurrent request queue and returns them as an array.

        .PARAMETER Server
        Active cassette server handle.
        #>
        function script:Clear-HttpCassetteRequestLog {
            [CmdletBinding()]
            [OutputType([hashtable[]])]
            param(
                [Parameter(Mandatory)][hashtable]$Server
            )

            $drained = [System.Collections.Generic.List[hashtable]]::new()
            $item = $null
            while ($Server.Requests.TryDequeue([ref]$item)) {
                $drained.Add($item)
            }
            return $drained.ToArray()
        }

        $script:Port = Get-FreeLoopbackPort
        $script:Server = Start-HttpCassetteServer -Port $script:Port
    }

    AfterAll -Scriptblock {
        if ($null -ne $script:Server) {
            Stop-HttpCassetteServer -Server $script:Server
        }
    }

    BeforeEach -Scriptblock {
        $null = Clear-HttpCassetteRequestLog -Server $script:Server
        $script:CaseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:CaseDir -Force
        $script:Cfg = New-BridgeConfiguration -LogDirectory $script:CaseDir
        $script:Cfg.Defaults.HttpRequestTimeout = 5
        $script:Cfg.Urls.Source = "$($script:Server.BaseUrl)/dioriga/"
        $script:Cfg.Urls.BaseImage = "$($script:Server.BaseUrl)/dioriga"
        $script:Cfg.Urls.OCRApi = "$($script:Server.BaseUrl)/v1/images:annotate"
        $script:Cfg.Urls.PushoverApi = "$($script:Server.BaseUrl)/1/messages.json"
        Mock -ModuleName BridgeWatcher -CommandName Test-BridgeHttpsUrl -MockWith { return $true }
        Mock -ModuleName BridgeWatcher -CommandName Resolve-BridgeTrustedImageUrl -MockWith {
            param($BaseUrl, $ImageSrc)
            $base = [uri]("$($BaseUrl.TrimEnd('/'))/")
            return ([uri]::new($base, $ImageSrc)).AbsoluteUri
        }
        Mock -ModuleName BridgeWatcher -CommandName Start-Sleep -MockWith { }
        Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }
    }

    It -Name 'Replays sanitized Canal HTML and schedule image cassettes through real Invoke-WebRequest in Get-BridgeStatus' -Test {
        Set-HttpCassetteRoute -Server $script:Server -RoutePath '/dioriga/' -Responses @(
            @{
                StatusCode  = 200
                ContentType = 'text/html; charset=utf-8'
                BodyBytes   = $script:HtmlFixtureBytes
            }
        )
        Set-HttpCassetteRoute -Server $script:Server -RoutePath '/dioriga/image-bridge-open-with-schedule-posidonia.php' -Responses @(
            @{
                StatusCode  = 200
                ContentType = 'image/png'
                BodyBytes   = $script:PngFixtureBytes
            }
        )

        $statuses = @(Get-BridgeStatus -Configuration $script:Cfg)
        $statuses.Count | Should -Be -ExpectedValue 2
        $pos = $statuses | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia
        $pos.GefyraStatus | Should -Be -ExpectedValue $script:Cfg.Statuses.ClosedWithSchedule
        $pos.ImageHash | Should -Be -ExpectedValue 'CD918AA95F316456C5D42A80D4DC7D75'
        ($statuses | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.isthmia).GefyraStatus | Should -Be -ExpectedValue $script:Cfg.Statuses.Open

        $seen = @(Clear-HttpCassetteRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 2
        $seen[0].Method | Should -Be -ExpectedValue 'GET'
        $seen[0].Path | Should -Be -ExpectedValue '/dioriga/'
        $seen[1].Path | Should -Be -ExpectedValue '/dioriga/image-bridge-open-with-schedule-posidonia.php'
    }

    It -Name 'Fails fast without retry on 302 redirect cassette in Get-BridgeImageBuffer' -Test {
        Set-HttpCassetteRoute -Server $script:Server -RoutePath '/dioriga/img-302.php' -Responses @(
            @{
                StatusCode  = 302
                ContentType = 'text/plain; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('redirect')
                Headers     = @{ Location = "$($script:Server.BaseUrl)/dioriga/other.php" }
            }
        )

        {
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Url = "$($script:Server.BaseUrl)/dioriga/img-302.php" } -ScriptBlock {
                $null = Get-BridgeImageBuffer -Url $Url -TimeoutSec 5
            }
        } | Should -Throw

        $seen = @(Clear-HttpCassetteRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 1
    }

    It -Name 'Retries transient 503 cassette and recovers exact PNG bytes in Get-BridgeImageBuffer' -Test {
        Set-HttpCassetteRoute -Server $script:Server -RoutePath '/dioriga/img-503.php' -Responses @(
            @{
                StatusCode  = 503
                ContentType = 'text/plain; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('overloaded')
            }
            @{
                StatusCode  = 200
                ContentType = 'image/png'
                BodyBytes   = $script:PngFixtureBytes
            }
        )

        $bytes = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Url = "$($script:Server.BaseUrl)/dioriga/img-503.php" } -ScriptBlock {
            Get-BridgeImageBuffer -Url $Url -TimeoutSec 5
        }

        $bytes.Length | Should -Be -ExpectedValue $script:PngFixtureBytes.Length
        $bytes[0] | Should -Be -ExpectedValue $script:PngFixtureBytes[0]
        $seen = @(Clear-HttpCassetteRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 2
    }

    It -Name 'Retries truncated image stream cassette and recovers on next attempt in Get-BridgeImageBuffer' -Test {
        Set-HttpCassetteRoute -Server $script:Server -RoutePath '/dioriga/img-trunc.php' -Responses @(
            @{
                StatusCode  = 200
                ContentType = 'image/png'
                Truncate    = $true
            }
            @{
                StatusCode  = 200
                ContentType = 'image/png'
                BodyBytes   = $script:PngFixtureBytes
            }
        )

        $bytes = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Url = "$($script:Server.BaseUrl)/dioriga/img-trunc.php" } -ScriptBlock {
            Get-BridgeImageBuffer -Url $Url -TimeoutSec 5
        }

        $bytes.Length | Should -Be -ExpectedValue $script:PngFixtureBytes.Length
        $seen = @(Clear-HttpCassetteRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 2
    }

    It -Name 'Retries Google Vision 429 rate-limit cassette and parses sanitized OCR JSON via real Invoke-RestMethod' -Test {
        Set-HttpCassetteRoute -Server $script:Server -RoutePath '/v1/images:annotate' -Responses @(
            @{
                StatusCode  = 429
                ContentType = 'application/json; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('{"error":{"code":429,"message":"rate limit"}}')
            }
            @{
                StatusCode  = 200
                ContentType = 'application/json; charset=utf-8'
                BodyBytes   = $script:VisionFixtureBytes
            }
        )

        $reqBody = '{"requests":[{"image":{"content":"AA=="},"features":[{"type":"DOCUMENT_TEXT_DETECTION"}]}]}'
        $ocrResp = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Body = $reqBody; Cfg = $script:Cfg } -ScriptBlock {
            Invoke-BridgeOCRRequest -ApiKey 'cassette-api-key' -RequestBody $Body -Configuration $Cfg
        }

        $ocrResp.responses[0].textAnnotations[0].description | Should -Match -RegularExpression '09/07/2026 00:01'
        $seen = @(Clear-HttpCassetteRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 2
        $seen[1].ApiKey | Should -Be -ExpectedValue 'cassette-api-key'
    }

    It -Name 'Retries Pushover 503 cassette and fails fast on 400 reject cassette via real Invoke-RestMethod' -Test {
        Set-HttpCassetteRoute -Server $script:Server -RoutePath '/1/messages.json' -Responses @(
            @{
                StatusCode  = 503
                ContentType = 'application/json; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('{"status":0}')
            }
            @{
                StatusCode  = 200
                ContentType = 'application/json; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('{"status":1,"request":"cassette-ok"}')
            }
        )

        $payload = @{
            token   = 'po-tok'
            user    = 'po-usr'
            title   = 'Bridge Alert'
            message = 'Schedule updated'
        }
        $poResp = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Body = $payload; Cfg = $script:Cfg } -ScriptBlock {
            Send-BridgePushoverRequest -Payload $Body -Configuration $Cfg
        }
        $poResp.status | Should -Be -ExpectedValue 1
        $seenOk = @(Clear-HttpCassetteRequestLog -Server $script:Server)
        $seenOk.Count | Should -Be -ExpectedValue 2
        $seenOk[1].Body | Should -Match -RegularExpression 'title=Bridge'

        Set-HttpCassetteRoute -Server $script:Server -RoutePath '/1/messages.json' -Responses @(
            @{
                StatusCode  = 400
                ContentType = 'application/json; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('{"status":0,"errors":["invalid user"]}')
            }
        )
        {
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Body = $payload; Cfg = $script:Cfg } -ScriptBlock {
                $null = Send-BridgePushoverRequest -Payload $Body -Configuration $Cfg
            }
        } | Should -Throw
        $seenBad = @(Clear-HttpCassetteRequestLog -Server $script:Server)
        $seenBad.Count | Should -Be -ExpectedValue 1
    }
}
