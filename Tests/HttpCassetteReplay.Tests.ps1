Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1') -Force
. (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelper.ps1')

Describe -Name 'Real PowerShell 7 Loopback HTTP Transport, 3xx/429 & Pushover Contract Suite' -Fixture {
    BeforeAll -Scriptblock {
        $script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..'))
        $script:FixturesDir = Join-Path -Path $script:RepoRoot -ChildPath 'Tests/E2E/fixtures'
        $script:HtmlFixtureBytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $script:FixturesDir -ChildPath 'dioriga.html'))
        $script:PngFixtureBytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $script:FixturesDir -ChildPath 'poseidonia-schedule.png'))
        $script:VisionFixtureBytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $script:FixturesDir -ChildPath 'vision-response.json'))
        $script:Server = Start-BridgeLoopbackHttpServer
    }

    AfterAll -Scriptblock {
        if ($null -ne $script:Server) {
            Stop-BridgeLoopbackHttpServer -Server $script:Server
        }
    }

    BeforeEach -Scriptblock {
        $null = Clear-BridgeLoopbackRequestLog -Server $script:Server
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
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/dioriga/' -Responses @(
            @{
                StatusCode  = 200
                ContentType = 'text/html; charset=utf-8'
                BodyBytes   = $script:HtmlFixtureBytes
            }
        )
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/dioriga/image-bridge-open-with-schedule-posidonia.php' -Responses @(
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

        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 2
        $seen[0].Method | Should -Be -ExpectedValue 'GET'
        $seen[0].Path | Should -Be -ExpectedValue '/dioriga/'
        $seen[1].Path | Should -Be -ExpectedValue '/dioriga/image-bridge-open-with-schedule-posidonia.php'
    }

    It -Name 'Decodes byte-array HTML as UTF-8 when server sends <Label> over real loopback HTTP' -ForEach @(
        @{ Label = 'application/octet-stream Content-Type'; ContentType = 'application/octet-stream' }
        @{ Label = 'no Content-Type header'; ContentType = '' }
    ) -Test {
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/dioriga/' -Responses @(
            @{
                StatusCode  = 200
                ContentType = $ContentType
                BodyBytes   = $script:HtmlFixtureBytes
            }
        )
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/dioriga/image-bridge-open-with-schedule-posidonia.php' -Responses @(
            @{
                StatusCode  = 200
                ContentType = 'image/png'
                BodyBytes   = $script:PngFixtureBytes
            }
        )

        $statuses = @(Get-BridgeStatus -Configuration $script:Cfg)
        $statuses.Count | Should -Be -ExpectedValue 2
        ($statuses | Where-Object -Property GefyraName -EQ -Value $script:Cfg.BridgeNames.poseidonia).GefyraStatus | Should -Be -ExpectedValue $script:Cfg.Statuses.ClosedWithSchedule
    }

    It -Name 'Does not follow 302 redirects and fails fast on attempt 1 in Get-BridgeStatus' -Test {
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/dioriga/' -Responses @(
            @{
                StatusCode  = 302
                ContentType = 'text/plain; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('redirect')
                Headers     = @{ Location = "$($script:Server.BaseUrl)/dioriga/redirected-ok" }
            }
        )
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/dioriga/redirected-ok' -Responses @(
            @{
                StatusCode  = 200
                ContentType = 'text/html; charset=utf-8'
                BodyBytes   = $script:HtmlFixtureBytes
            }
        )

        { Get-BridgeStatus -Configuration $script:Cfg } | Should -Throw
        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 1
        $seen[0].Path | Should -Be -ExpectedValue '/dioriga/'
    }

    It -Name 'Does not follow 302 redirects and fails fast on attempt 1 in Get-BridgeImageBuffer' -Test {
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/dioriga/img-302.php' -Responses @(
            @{
                StatusCode  = 302
                ContentType = 'text/plain; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('redirect')
                Headers     = @{ Location = "$($script:Server.BaseUrl)/dioriga/img-target.php" }
            }
        )
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/dioriga/img-target.php' -Responses @(
            @{
                StatusCode  = 200
                ContentType = 'image/png'
                BodyBytes   = $script:PngFixtureBytes
            }
        )

        {
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Url = "$($script:Server.BaseUrl)/dioriga/img-302.php" } -ScriptBlock {
                $null = Get-BridgeImageBuffer -Url $Url -TimeoutSec 5
            }
        } | Should -Throw

        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 1
        $seen[0].Path | Should -Be -ExpectedValue '/dioriga/img-302.php'
    }

    It -Name 'Retries zero-byte 200 OK image 3 times and throws when all attempts are empty in Get-BridgeImageBuffer' -Test {
        $emptyResp = @{ StatusCode = 200; ContentType = 'image/png'; BodyBytes = [byte[]]@() }
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/dioriga/img-empty.php' -Responses @($emptyResp, $emptyResp, $emptyResp)

        {
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Url = "$($script:Server.BaseUrl)/dioriga/img-empty.php" } -ScriptBlock {
                $null = Get-BridgeImageBuffer -Url $Url -TimeoutSec 5
            }
        } | Should -Throw

        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 3
    }

    It -Name 'Retries <Scenario> cassette and recovers exact PNG bytes in Get-BridgeImageBuffer' -ForEach @(
        @{
            Scenario = 'transient 503'
            Route    = '/dioriga/img-503.php'
            First    = @{ StatusCode = 503; ContentType = 'text/plain; charset=utf-8'; BodyBytes = [System.Text.Encoding]::UTF8.GetBytes('overloaded') }
        }
        @{
            Scenario = 'truncated image stream'
            Route    = '/dioriga/img-trunc.php'
            First    = @{ StatusCode = 200; ContentType = 'image/png'; Truncate = $true }
        }
        @{
            Scenario = 'zero-byte 200 OK'
            Route    = '/dioriga/img-zero-then-ok.php'
            First    = @{ StatusCode = 200; ContentType = 'image/png'; BodyBytes = [byte[]]@() }
        }
    ) -Test {
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath $Route -Responses @(
            $First
            @{
                StatusCode  = 200
                ContentType = 'image/png'
                BodyBytes   = $script:PngFixtureBytes
            }
        )

        $bytes = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Url = "$($script:Server.BaseUrl)$Route" } -ScriptBlock {
            Get-BridgeImageBuffer -Url $Url -TimeoutSec 5
        }

        $bytes.Length | Should -Be -ExpectedValue $script:PngFixtureBytes.Length
        $bytes[0] | Should -Be -ExpectedValue $script:PngFixtureBytes[0]
        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 2
    }

    It -Name 'Does not follow 307 redirects and fails fast on attempt 1 in Invoke-BridgeOCRRequest' -Test {
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/v1/images:annotate' -Responses @(
            @{
                StatusCode  = 307
                ContentType = 'application/json; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('{}')
                Headers     = @{ Location = "$($script:Server.BaseUrl)/v1/images:redirected" }
            }
        )
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/v1/images:redirected' -Responses @(
            @{
                StatusCode  = 200
                ContentType = 'application/json; charset=utf-8'
                BodyBytes   = $script:VisionFixtureBytes
            }
        )

        $reqBody = '{"requests":[{"image":{"content":"AA=="},"features":[{"type":"DOCUMENT_TEXT_DETECTION"}]}]}'
        {
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Body = $reqBody; Cfg = $script:Cfg } -ScriptBlock {
                $null = Invoke-BridgeOCRRequest -ApiKey 'cassette-api-key' -RequestBody $Body -Configuration $Cfg
            }
        } | Should -Throw

        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 1
        $seen[0].Path | Should -Be -ExpectedValue '/v1/images:annotate'
    }

    It -Name 'Retries JSON null OCR response 3 times and throws when all attempts return null' -Test {
        $nullResp = @{ StatusCode = 200; ContentType = 'application/json; charset=utf-8'; BodyBytes = [System.Text.Encoding]::UTF8.GetBytes('null') }
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/v1/images:annotate' -Responses @($nullResp, $nullResp, $nullResp)

        $reqBody = '{"requests":[{"image":{"content":"AA=="},"features":[{"type":"DOCUMENT_TEXT_DETECTION"}]}]}'
        {
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Body = $reqBody; Cfg = $script:Cfg } -ScriptBlock {
                $null = Invoke-BridgeOCRRequest -ApiKey 'cassette-api-key' -RequestBody $Body -Configuration $Cfg
            }
        } | Should -Throw

        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 3
    }

    It -Name 'Retries Google Vision 429 rate-limit cassette and parses sanitized OCR JSON via real Invoke-RestMethod' -Test {
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/v1/images:annotate' -Responses @(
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
        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 2
        $seen[1].ApiKey | Should -Be -ExpectedValue 'cassette-api-key'
    }

    It -Name 'Does not follow 307 redirects and fails fast on attempt 1 in Send-BridgePushoverRequest' -Test {
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/1/messages.json' -Responses @(
            @{
                StatusCode  = 307
                ContentType = 'application/json; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('{"status":0}')
                Headers     = @{ Location = "$($script:Server.BaseUrl)/1/messages-redirected.json" }
            }
        )
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/1/messages-redirected.json' -Responses @(
            @{
                StatusCode  = 200
                ContentType = 'application/json; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('{"status":1,"request":"redirected"}')
            }
        )

        $payload = @{ token = 'po-tok'; user = 'po-usr'; title = 'Bridge Alert'; message = 'Redirect test' }
        {
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Body = $payload; Cfg = $script:Cfg } -ScriptBlock {
                $null = Send-BridgePushoverRequest -Payload $Body -Configuration $Cfg
            }
        } | Should -Throw

        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 1
        $seen[0].Path | Should -Be -ExpectedValue '/1/messages.json'
    }

    It -Name 'Fails fast without retry on Pushover <Code> and rejects HTTP 200 status=0 via real Invoke-RestMethod' -ForEach @(
        @{ Code = 400; Body = '{"status":0,"errors":["invalid user"]}' }
        @{ Code = 429; Body = '{"status":0,"errors":["application over limit"]}' }
        @{ Code = 200; Body = '{"status":0,"errors":["delivery rejected"]}' }
    ) -Test {
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/1/messages.json' -Responses @(
            @{
                StatusCode  = $Code
                ContentType = 'application/json; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes($Body)
            }
        )

        $payload = @{ token = 'po-tok'; user = 'po-usr'; title = 'Bridge Alert'; message = 'Contract test' }
        {
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Body = $payload; Cfg = $script:Cfg } -ScriptBlock {
                $null = Send-BridgePushoverRequest -Payload $Body -Configuration $Cfg
            }
        } | Should -Throw

        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 1
    }

    It -Name 'Retries Pushover 503 cassette and confirms status=1 via real Invoke-RestMethod' -Test {
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/1/messages.json' -Responses @(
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

        $payload = @{ token = 'po-tok'; user = 'po-usr'; title = 'Bridge Alert'; message = 'Schedule updated' }
        $poResp = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Body = $payload; Cfg = $script:Cfg } -ScriptBlock {
            Send-BridgePushoverRequest -Payload $Body -Configuration $Cfg
        }
        $poResp.status | Should -Be -ExpectedValue 1
        $seenOk = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seenOk.Count | Should -Be -ExpectedValue 2
        $seenOk[1].Body | Should -Match -RegularExpression 'title=Bridge'
    }

    It -Name 'Fails fast without duplicating non-idempotent POST when Pushover times out over real loopback HTTP' -Test {
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/1/messages.json' -Responses @(
            @{
                StatusCode  = 200
                ContentType = 'application/json; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('{"status":1,"request":"late-ok"}')
                DelayMs     = 1800
            }
        )

        $script:Cfg.Defaults.HttpRequestTimeout = 1
        $payload = @{ token = 'po-tok'; user = 'po-usr'; title = 'Bridge Alert'; message = 'Timeout at-most-once' }
        {
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Body = $payload; Cfg = $script:Cfg } -ScriptBlock {
                $null = Send-BridgePushoverRequest -Payload $Body -Configuration $Cfg
            }
        } | Should -Throw -ErrorId '*PushoverSendFailure*'

        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 1
    }
}
