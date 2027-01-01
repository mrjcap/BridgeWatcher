$here = Split-Path -Parent -Path $MyInvocation.MyCommand.Path

$sut = Join-Path -Path (Split-Path -Parent -Path $here) -ChildPath 'BridgeWatcher/BridgeWatcher.psd1'

Import-Module -Name $sut -Force



Describe -Name "Integration - Live Bridge HTML Parsing" -Tag 'Integration' -Fixture {

    BeforeAll -Scriptblock {
        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"



        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeStatusFromHtml.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeImage.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Resolve-BridgeStateForChange.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeStatusObject.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeHttpExceptionInfo.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Invoke-BridgeOCRRequest.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/ConvertFrom-BridgeOCRResult.ps1"
        $script:Config = New-BridgeConfiguration

    }



    It -Name "Should successfully fetch and parse the live HTML from topvision.gr" -Test {
        $config = New-BridgeConfiguration
        $useOfflineFixture = ($env:BRIDGEWATCHER_OFFLINE_INTEGRATION -eq '1')
        $htmlResultData = ''
        $sourceBaseUrl = $config.Urls.BaseImage

        if (-not $useOfflineFixture) {
            $response = Invoke-WebRequest -Uri $config.Urls.Source -UseBasicParsing -SkipHttpErrorCheck -ErrorAction 'Stop'
            $htmlResultData = $response.Content
            $blocked = $response.StatusCode -in 403, 429, 503, 508 -or
                ($htmlResultData -notmatch 'panel-primary' -and $htmlResultData -match '<title>\s*One moment, please')
            if ($blocked) {
                $useOfflineFixture = $true
            } else {
                $response.StatusCode | Should -BeLessThan -ExpectedValue 400
            }
        }

        if ($useOfflineFixture) {
            if ($IsWindows -or $IsMacOS) {
                $htmlResultData = [System.IO.File]::ReadAllText((Join-Path -Path $PSScriptRoot -ChildPath 'E2E/fixtures/dioriga.html'), [System.Text.Encoding]::UTF8)
            } else {
                . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelper.ps1')
                $fixtureBytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $PSScriptRoot -ChildPath 'E2E/fixtures/dioriga.html'))
                $srv = Start-BridgeLoopbackHttpsServer
                try {
                    Set-BridgeLoopbackRoute -Server $srv -RoutePath '/dioriga/' -Responses @(
                        @{ StatusCode = 200; ContentType = 'text/html; charset=utf-8'; BodyBytes = $fixtureBytes }
                    )
                    $pwshExe = (Get-Process -Id $PID).Path
                    $fetchCmd = '[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false); (Invoke-WebRequest -Uri $env:BW_LOOP_URL -UseBasicParsing -ErrorAction Stop).Content'
                    $psi = [System.Diagnostics.ProcessStartInfo]::new($pwshExe)
                    $psi.UseShellExecute = $false
                    $psi.RedirectStandardOutput = $true
                    $psi.RedirectStandardError = $true
                    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
                    foreach ($arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-Command', $fetchCmd)) {
                        $psi.ArgumentList.Add($arg)
                    }
                    $psi.Environment['SSL_CERT_FILE'] = [string]$srv.CaCertPath
                    $psi.Environment['SSL_CERT_DIR'] = [string]$srv.EmptyCertDir
                    $psi.Environment['BW_LOOP_URL'] = "$($srv.BaseUrl)/dioriga/"
                    $proc = [System.Diagnostics.Process]::Start($psi)
                    try {
                        $stderrTask = $proc.StandardError.ReadToEndAsync()
                        $htmlResultData = $proc.StandardOutput.ReadToEnd()
                        $exited = $proc.WaitForExit(30000)
                        if (-not $exited) {
                            $proc.Kill($true)
                            throw 'Loopback HTTPS integration fetch timed out.'
                        }
                        $stderrText = $stderrTask.GetAwaiter().GetResult()
                        $proc.ExitCode | Should -Be -ExpectedValue 0 -Because $stderrText
                    } finally {
                        if ($null -ne $proc) { $proc.Dispose() }
                    }
                    $sourceBaseUrl = "$($srv.BaseUrl)/dioriga"
                } finally {
                    Stop-BridgeLoopbackHttpsServer -Server $srv
                }
            }
        }

        $htmlResultData | Should -Not -BeNullOrEmpty
        $config.Urls.BaseImage = $sourceBaseUrl

        $getBridgeStatusFromHtmlSplat = @{
            Html          = $htmlResultData
            Timestamp     = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            Configuration = $config
        }

        $statusResults = Get-BridgeStatusFromHtml @getBridgeStatusFromHtmlSplat
        $statusResults | Should -Not -BeNullOrEmpty
        $statusResults.Count | Should -BeGreaterThan -ExpectedValue 0

        foreach ($status in $statusResults) {
            $status.GefyraName | Should -Match -RegularExpression '^(Ποσειδων[ιί]α|Ισθμ[ιί]α)$'
            $status.GefyraStatus | Should -Not -BeNullOrEmpty
        }
    }

}

