Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1') -Force
. (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelper.ps1')

Describe -Name 'Sanitized HTTP Cassette Replay over Loopback Socket' -Fixture {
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

    It -Name 'Fails fast without retry on 302 redirect cassette in Get-BridgeImageBuffer' -Test {
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/dioriga/img-302.php' -Responses @(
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

        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 1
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

    It -Name 'Retries Pushover 503 cassette and fails fast on 400 reject cassette via real Invoke-RestMethod' -Test {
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
        $seenOk = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seenOk.Count | Should -Be -ExpectedValue 2
        $seenOk[1].Body | Should -Match -RegularExpression 'title=Bridge'

        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/1/messages.json' -Responses @(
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
        $seenBad = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seenBad.Count | Should -Be -ExpectedValue 1
    }
}
