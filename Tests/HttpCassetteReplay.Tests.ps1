Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1') -Force
. (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelper.ps1')

Describe -Name 'Sanitized HTTP Cassette Replay over Loopback TLS 1.2+ Socket' -Fixture {
    BeforeAll -Scriptblock {
        $script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..'))
        $script:ManifestPath = Join-Path -Path $script:RepoRoot -ChildPath 'BridgeWatcher/BridgeWatcher.psd1'
        $script:FixturesDir = Join-Path -Path $script:RepoRoot -ChildPath 'Tests/E2E/fixtures'
        $script:HtmlFixtureBytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $script:FixturesDir -ChildPath 'dioriga.html'))
        $script:PngFixtureBytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $script:FixturesDir -ChildPath 'poseidonia-schedule.png'))
        $script:VisionFixtureBytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $script:FixturesDir -ChildPath 'vision-response.json'))
        $script:PwshPath = (Get-Process -Id $PID).Path
        $script:Server = Start-BridgeLoopbackHttpsServer

        <#
        .SYNOPSIS
        Executes a cassette replay snippet inside an isolated child pwsh process over real TLS 1.2+.

        .DESCRIPTION
        Launches a clean pwsh child process configured with SSL_CERT_FILE and SSL_CERT_DIR pointing to the ephemeral loopback CA so BridgeWatcher URL and origin validators run unmodified, passing scenario parameters via environment variables and returning parsed JSON output.

        .PARAMETER ScriptText
        PowerShell command text executed via -EncodedCommand inside the child process.

        .PARAMETER EnvVars
        Hashtable of additional environment variables injected into the child process.

        .PARAMETER TimeoutMs
        Maximum milliseconds to wait for child process completion.
        #>
        function script:Invoke-BridgeCassetteChild {
            [CmdletBinding()]
            [OutputType([PSCustomObject])]
            param(
                [Parameter(Mandatory)][string]$ScriptText,
                [Parameter()][hashtable]$EnvVars = @{},
                [Parameter()][int]$TimeoutMs = 30000
            )

            $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($ScriptText))
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:PwshPath
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $psi.WorkingDirectory = $script:RepoRoot
            $psi.ArgumentList.Add('-NoLogo')
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-NonInteractive')
            $psi.ArgumentList.Add('-EncodedCommand')
            $psi.ArgumentList.Add($encoded)

            $null = $psi.Environment.Remove('SSL_CERT_FILE')
            $null = $psi.Environment.Remove('SSL_CERT_DIR')
            $psi.Environment['SSL_CERT_FILE'] = [string]$script:Server.CaCertPath
            $psi.Environment['SSL_CERT_DIR'] = [string]$script:Server.EmptyCertDir
            $psi.Environment['BW_MANIFEST_PATH'] = [string]$script:ManifestPath
            foreach ($key in $EnvVars.Keys) {
                $psi.Environment[$key] = [string]$EnvVars[$key]
            }

            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            try {
                $null = $proc.Start()
                $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
                $stderrTask = $proc.StandardError.ReadToEndAsync()
                if (-not $proc.WaitForExit($TimeoutMs)) {
                    try { $proc.Kill($true) } catch { $null = $_ }
                    throw "Cassette replay child process timed out after ${TimeoutMs}ms."
                }
                $stdOut = $stdoutTask.GetAwaiter().GetResult()
                $stdErr = $stderrTask.GetAwaiter().GetResult()
                if ($proc.ExitCode -ne 0) {
                    throw "Cassette replay child exited with code $($proc.ExitCode): $stdErr $stdOut"
                }
                $trimmed = $stdOut.Trim()
                if ([string]::IsNullOrWhiteSpace($trimmed)) {
                    throw 'Cassette replay child returned empty output.'
                }
                return ($trimmed | ConvertFrom-Json -NoEnumerate)
            } finally {
                $proc.Dispose()
            }
        }
    }

    AfterAll -Scriptblock {
        if ($null -ne $script:Server) {
            Stop-BridgeLoopbackHttpsServer -Server $script:Server
        }
    }

    BeforeEach -Scriptblock {
        $null = Clear-BridgeLoopbackRequestLog -Server $script:Server
        $script:CaseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:CaseDir -Force
        $script:Cfg = New-BridgeConfiguration -LogDirectory $script:CaseDir
    }

    It -Name 'Replays sanitized Canal HTML and schedule image cassettes through real Invoke-WebRequest in Get-BridgeStatus' -Skip:($IsWindows -or $IsMacOS) -Test {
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

        $childScript = @'
$ErrorActionPreference = 'Stop'
Import-Module -Name $env:BW_MANIFEST_PATH -Force
$cfg = New-BridgeConfiguration -LogDirectory $env:BW_LOG_DIR
$cfg.Defaults.HttpRequestTimeout = 5
$cfg.Urls.Source = "$($env:BW_BASE_URL)/dioriga/"
$cfg.Urls.BaseImage = "$($env:BW_BASE_URL)/dioriga"
$cfg.Urls.OCRApi = "$($env:BW_BASE_URL)/v1/images:annotate"
$cfg.Urls.PushoverApi = "$($env:BW_BASE_URL)/1/messages.json"
$mod = Get-Module -Name 'BridgeWatcher'
$null = & $mod {
    function Start-Sleep { param($Seconds, $Milliseconds) }
    function Write-BridgeLog { param($Stage, $Message, $Level, $Configuration, $ErrorAction) }
}
$statuses = @(Get-BridgeStatus -Configuration $cfg | ForEach-Object {
    [pscustomobject]@{
        GefyraName   = [string]$_.GefyraName
        GefyraStatus = [string]$_.GefyraStatus
        ImageHash    = [string]$_.ImageHash
    }
})
ConvertTo-Json -InputObject $statuses -Compress -Depth 4
'@
        $statuses = @(Invoke-BridgeCassetteChild -ScriptText $childScript -EnvVars @{
            BW_BASE_URL = $script:Server.BaseUrl
            BW_LOG_DIR  = $script:CaseDir
        })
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

    It -Name 'Fails fast without retry on 302 redirect cassette in Get-BridgeImageBuffer' -Skip:($IsWindows -or $IsMacOS) -Test {
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath '/dioriga/img-302.php' -Responses @(
            @{
                StatusCode  = 302
                ContentType = 'text/plain; charset=utf-8'
                BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('redirect')
                Headers     = @{ Location = "$($script:Server.BaseUrl)/dioriga/other.php" }
            }
        )

        $childScript = @'
$ErrorActionPreference = 'Stop'
Import-Module -Name $env:BW_MANIFEST_PATH -Force
$mod = Get-Module -Name 'BridgeWatcher'
$threw = $false
$errText = ''
try {
    & $mod {
        function Start-Sleep { param($Seconds, $Milliseconds) }
        $null = Get-BridgeImageBuffer -Url $env:BW_TARGET_URL -TimeoutSec 5
    }
} catch {
    $threw = $true
    $errText = $_.Exception.Message
}
ConvertTo-Json -InputObject ([pscustomobject]@{ Threw = $threw; Error = $errText }) -Compress
'@
        $res = Invoke-BridgeCassetteChild -ScriptText $childScript -EnvVars @{
            BW_TARGET_URL = "$($script:Server.BaseUrl)/dioriga/img-302.php"
        }
        $res.Threw | Should -BeTrue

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
    ) -Skip:($IsWindows -or $IsMacOS) -Test {
        Set-BridgeLoopbackRoute -Server $script:Server -RoutePath $Route -Responses @(
            $First
            @{
                StatusCode  = 200
                ContentType = 'image/png'
                BodyBytes   = $script:PngFixtureBytes
            }
        )

        $childScript = @'
$ErrorActionPreference = 'Stop'
Import-Module -Name $env:BW_MANIFEST_PATH -Force
$mod = Get-Module -Name 'BridgeWatcher'
$bytes = & $mod {
    function Start-Sleep { param($Seconds, $Milliseconds) }
    Get-BridgeImageBuffer -Url $env:BW_TARGET_URL -TimeoutSec 5
}
ConvertTo-Json -InputObject ([pscustomobject]@{ Length = $bytes.Length; FirstByte = [int]$bytes[0] }) -Compress
'@
        $res = Invoke-BridgeCassetteChild -ScriptText $childScript -EnvVars @{
            BW_TARGET_URL = "$($script:Server.BaseUrl)$Route"
        }
        $res.Length | Should -Be -ExpectedValue $script:PngFixtureBytes.Length
        $res.FirstByte | Should -Be -ExpectedValue ([int]$script:PngFixtureBytes[0])
        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 2
    }

    It -Name 'Retries Google Vision 429 rate-limit cassette and parses sanitized OCR JSON via real Invoke-RestMethod' -Skip:($IsWindows -or $IsMacOS) -Test {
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
        $childScript = @'
$ErrorActionPreference = 'Stop'
Import-Module -Name $env:BW_MANIFEST_PATH -Force
$cfg = New-BridgeConfiguration -LogDirectory $env:BW_LOG_DIR
$cfg.Defaults.HttpRequestTimeout = 5
$cfg.Urls.OCRApi = "$($env:BW_BASE_URL)/v1/images:annotate"
$mod = Get-Module -Name 'BridgeWatcher'
$ocrResp = & $mod {
    param($ReqJson, $Conf)
    function Start-Sleep { param($Seconds, $Milliseconds) }
    function Write-BridgeLog { param($Stage, $Message, $Level, $Configuration, $ErrorAction) }
    Invoke-BridgeOCRRequest -ApiKey 'cassette-api-key' -RequestBody $ReqJson -Configuration $Conf
} $env:BW_REQ_BODY $cfg
ConvertTo-Json -InputObject ([pscustomobject]@{ Description = [string]$ocrResp.responses[0].textAnnotations[0].description }) -Compress
'@
        $res = Invoke-BridgeCassetteChild -ScriptText $childScript -EnvVars @{
            BW_BASE_URL = $script:Server.BaseUrl
            BW_LOG_DIR  = $script:CaseDir
            BW_REQ_BODY = $reqBody
        }
        $res.Description | Should -Match -RegularExpression '09/07/2026 00:01'
        $seen = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seen.Count | Should -Be -ExpectedValue 2
        $seen[1].ApiKey | Should -Be -ExpectedValue 'cassette-api-key'
    }

    It -Name 'Retries Pushover 503 cassette and fails fast on 400 reject cassette via real Invoke-RestMethod' -Skip:($IsWindows -or $IsMacOS) -Test {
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

        $okScript = @'
$ErrorActionPreference = 'Stop'
Import-Module -Name $env:BW_MANIFEST_PATH -Force
$cfg = New-BridgeConfiguration -LogDirectory $env:BW_LOG_DIR
$cfg.Defaults.HttpRequestTimeout = 5
$cfg.Urls.PushoverApi = "$($env:BW_BASE_URL)/1/messages.json"
$payload = @{
    token   = 'po-tok'
    user    = 'po-usr'
    title   = 'Bridge Alert'
    message = 'Schedule updated'
}
$mod = Get-Module -Name 'BridgeWatcher'
$poResp = & $mod {
    param($Body, $Conf)
    function Start-Sleep { param($Seconds, $Milliseconds) }
    function Write-BridgeLog { param($Stage, $Message, $Level, $Configuration, $ErrorAction) }
    Send-BridgePushoverRequest -Payload $Body -Configuration $Conf
} $payload $cfg
ConvertTo-Json -InputObject ([pscustomobject]@{ Status = [int]$poResp.status }) -Compress
'@
        $resOk = Invoke-BridgeCassetteChild -ScriptText $okScript -EnvVars @{
            BW_BASE_URL = $script:Server.BaseUrl
            BW_LOG_DIR  = $script:CaseDir
        }
        $resOk.Status | Should -Be -ExpectedValue 1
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
        $badScript = @'
$ErrorActionPreference = 'Stop'
Import-Module -Name $env:BW_MANIFEST_PATH -Force
$cfg = New-BridgeConfiguration -LogDirectory $env:BW_LOG_DIR
$cfg.Defaults.HttpRequestTimeout = 5
$cfg.Urls.PushoverApi = "$($env:BW_BASE_URL)/1/messages.json"
$payload = @{
    token   = 'po-tok'
    user    = 'po-usr'
    title   = 'Bridge Alert'
    message = 'Schedule updated'
}
$mod = Get-Module -Name 'BridgeWatcher'
$threw = $false
try {
    & $mod {
        param($Body, $Conf)
        function Start-Sleep { param($Seconds, $Milliseconds) }
        function Write-BridgeLog { param($Stage, $Message, $Level, $Configuration, $ErrorAction) }
        $null = Send-BridgePushoverRequest -Payload $Body -Configuration $Conf
    } $payload $cfg
} catch {
    $threw = $true
}
ConvertTo-Json -InputObject ([pscustomobject]@{ Threw = $threw }) -Compress
'@
        $resBad = Invoke-BridgeCassetteChild -ScriptText $badScript -EnvVars @{
            BW_BASE_URL = $script:Server.BaseUrl
            BW_LOG_DIR  = $script:CaseDir
        }
        $resBad.Threw | Should -BeTrue
        $seenBad = @(Clear-BridgeLoopbackRequestLog -Server $script:Server)
        $seenBad.Count | Should -Be -ExpectedValue 1
    }
}
