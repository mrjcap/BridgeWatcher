Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1') -Force
. (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelper.ps1')

Describe -Name 'Daemon Lifecycle and Container Sandbox E2E Harness (DaemonOperations.tla)' -Fixture {
    BeforeAll -Scriptblock {
        $script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..'))
        $script:RunScriptPath = Join-Path -Path $script:RepoRoot -ChildPath 'run.ps1'
        $script:ModuleManifestPath = Join-Path -Path $script:RepoRoot -ChildPath 'BridgeWatcher/BridgeWatcher.psd1'
        $script:FixturesDir = Join-Path -Path $script:RepoRoot -ChildPath 'Tests/E2E/fixtures'
        $script:HtmlFixtureBytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $script:FixturesDir -ChildPath 'dioriga.html'))
        $script:PngFixtureBytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $script:FixturesDir -ChildPath 'poseidonia-schedule.png'))
        $script:VisionFixtureBytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $script:FixturesDir -ChildPath 'vision-response.json'))
        $script:PwshPath = (Get-Process -Id $PID).Path

        <#
        .SYNOPSIS
        Runs run.ps1 directly inside an isolated child pwsh OS process over real TLS 1.2+.

        .DESCRIPTION
        Executes run.ps1 without monkey-patching BridgeWatcher URL or origin validators by passing SSL_CERT_FILE and SSL_CERT_DIR for the ephemeral loopback test CA, capturing ExitCode, StdOut, and StdErr.

        .PARAMETER EnvVars
        Hashtable of environment variables to apply in the child process.

        .PARAMETER TimeoutMs
        Maximum milliseconds to wait for child process completion.
        #>
        function script:Invoke-DaemonChildProcess {
            [CmdletBinding()]
            [OutputType([PSCustomObject])]
            param(
                [Parameter(Mandatory)][hashtable]$EnvVars,
                [Parameter()][int]$TimeoutMs = 45000
            )

            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:PwshPath
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $psi.WorkingDirectory = $script:RepoRoot
            $psi.ArgumentList.Add('-NoProfile')
            $psi.ArgumentList.Add('-NonInteractive')
            $psi.ArgumentList.Add('-File')
            $psi.ArgumentList.Add($script:RunScriptPath)

            foreach ($clearKey in @('API_KEY', 'POAPI_KEY', 'POUSER_KEY', 'BRIDGEWATCHER_SECRETS_DIR', 'BRIDGEWATCHER_OUT', 'BRIDGEWATCHER_CONFIG_PATH', 'BRIDGEWATCHER_PENDING_DIR', 'SSL_CERT_FILE', 'SSL_CERT_DIR')) {
                $null = $psi.Environment.Remove($clearKey)
            }
            $psi.Environment['SSL_CERT_FILE'] = [string]$script:SandboxServer.CaCertPath
            $psi.Environment['SSL_CERT_DIR'] = [string]$script:SandboxServer.EmptyCertDir
            foreach ($k in $EnvVars.Keys) {
                $psi.Environment[$k] = [string]$EnvVars[$k]
            }

            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            try {
                $null = $proc.Start()
                $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
                $stderrTask = $proc.StandardError.ReadToEndAsync()
                $exited = $proc.WaitForExit($TimeoutMs)
                if (-not $exited) {
                    try { $proc.Kill($true) } catch { $null = $_ }
                    throw "Daemon child process timed out after ${TimeoutMs}ms."
                }
                return [PSCustomObject]@{
                    ExitCode = $proc.ExitCode
                    StdOut   = $stdoutTask.GetAwaiter().GetResult()
                    StdErr   = $stderrTask.GetAwaiter().GetResult()
                }
            } finally {
                $proc.Dispose()
            }
        }

        <#
        .SYNOPSIS
        Writes a sandbox daemon override JSON file and executes run.ps1 in an isolated child process.

        .DESCRIPTION
        Generates a configuration JSON targeting the local loopback TLS 1.2+ server with optional MaxIterations and LogDirectory overrides and launches unmodified run.ps1 with standard sandbox environment variables.

        .PARAMETER ConfigFileName
        File name to write inside CaseRoot for BRIDGEWATCHER_CONFIG_PATH.

        .PARAMETER MaxIterations
        Number of monitor iterations for the child daemon run.

        .PARAMETER LogDirectory
        Optional LogDirectory override inside Configuration.Defaults.
        #>
        function script:Invoke-SandboxDaemonScenario {
            [CmdletBinding()]
            [OutputType([PSCustomObject])]
            param(
                [Parameter(Mandatory)][string]$ConfigFileName,
                [Parameter()][int]$MaxIterations = 1,
                [Parameter()][string]$LogDirectory = ''
            )

            $defaults = @{
                IntervalSeconds        = 1
                MaxIterations          = $MaxIterations
                MaxConsecutiveFailures = 2
                HttpRequestTimeout     = 5
            }
            if (-not [string]::IsNullOrWhiteSpace($LogDirectory)) {
                $defaults['LogDirectory'] = $LogDirectory
            }
            $cfgPath = Join-Path -Path $script:CaseRoot -ChildPath $ConfigFileName
            $cfgJson = @{
                Urls = @{
                    Source      = "$($script:SandboxServer.BaseUrl)/dioriga/"
                    BaseImage   = "$($script:SandboxServer.BaseUrl)/dioriga"
                    OCRApi      = "$($script:SandboxServer.BaseUrl)/v1/images:annotate"
                    PushoverApi = "$($script:SandboxServer.BaseUrl)/1/messages.json"
                }
                Defaults = $defaults
            } | ConvertTo-Json -Depth 5
            Set-Content -LiteralPath $cfgPath -Value $cfgJson -Encoding utf8

            return Invoke-DaemonChildProcess -EnvVars @{
                BRIDGEWATCHER_SECRETS_DIR = $script:SecretsDir
                BRIDGEWATCHER_OUT         = $script:OutDir
                BRIDGEWATCHER_PENDING_DIR = $script:PendingDir
                BRIDGEWATCHER_CONFIG_PATH = $cfgPath
            }
        }

        $script:SandboxServer = Start-BridgeLoopbackHttpsServer
        $script:SandboxServer.DefaultRoutes['/dioriga/image-*'] = @{ StatusCode = 200; ContentType = 'image/png'; BodyBytes = $script:PngFixtureBytes }
        $script:SandboxServer.DefaultRoutes['/v1/images:annotate'] = @{ StatusCode = 200; ContentType = 'application/json; charset=utf-8'; BodyBytes = $script:VisionFixtureBytes }
        $script:SandboxServer.DefaultRoutes['/1/messages.json'] = @{ StatusCode = 200; ContentType = 'application/json; charset=utf-8'; BodyBytes = [System.Text.Encoding]::UTF8.GetBytes('{"status":1,"request":"sandbox-ok"}') }
    }

    AfterAll -Scriptblock {
        if ($null -ne $script:SandboxServer) {
            Stop-BridgeLoopbackHttpsServer -Server $script:SandboxServer
        }
    }

    BeforeEach -Scriptblock {
        $null = Clear-BridgeLoopbackRequestLog -Server $script:SandboxServer
        Set-BridgeLoopbackRoute -Server $script:SandboxServer -RoutePath '/dioriga/' -Responses @()
        $script:SandboxServer.DefaultRoutes['/dioriga/'] = @{ StatusCode = 200; ContentType = 'text/html; charset=utf-8'; BodyBytes = $script:HtmlFixtureBytes }
        $script:CaseRoot = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:CaseRoot -Force
        $script:SecretsDir = Join-Path -Path $script:CaseRoot -ChildPath 'secrets'
        $script:OutDir = Join-Path -Path $script:CaseRoot -ChildPath 'logs'
        $script:PendingDir = Join-Path -Path $script:CaseRoot -ChildPath 'pending'
        $null = New-Item -ItemType Directory -Path $script:SecretsDir -Force
        $null = New-Item -ItemType Directory -Path $script:OutDir -Force
        $null = New-Item -ItemType Directory -Path $script:PendingDir -Force
        Set-Content -LiteralPath (Join-Path -Path $script:SecretsDir -ChildPath 'api_key') -Value 'sandbox-ocr-key' -Encoding utf8
        Set-Content -LiteralPath (Join-Path -Path $script:SecretsDir -ChildPath 'pushover_token') -Value 'sandbox-po-token' -Encoding utf8
        Set-Content -LiteralPath (Join-Path -Path $script:SecretsDir -ChildPath 'pushover_user') -Value 'sandbox-po-user' -Encoding utf8
    }

    It -Name 'Scenario 1: Clean finite daemon run exits 0, writes valid status.json, logs, and delivers Pushover payloads over real TLS 1.2+' -Skip:($IsWindows -or $IsMacOS) -Test {
        $res = Invoke-SandboxDaemonScenario -ConfigFileName 'cfg.json' -MaxIterations 1

        $res.ExitCode | Should -Be -ExpectedValue 0
        $snapPath = Join-Path -Path $script:OutDir -ChildPath 'bridge_status.json'
        Confirm-BridgeAtomicSnapshotValidity -SnapshotPath $snapPath | Should -BeTrue
        $logFiles = @(Get-ChildItem -LiteralPath $script:OutDir -Filter 'BridgeWatcher-*.log' -File)
        $logFiles.Count | Should -BeGreaterOrEqual -ExpectedValue 1

        $reqs = @(Clear-BridgeLoopbackRequestLog -Server $script:SandboxServer)
        $pushReqs = @($reqs | Where-Object -FilterScript { $_.Path -eq '/1/messages.json' })
        $pushReqs.Count | Should -BeGreaterOrEqual -ExpectedValue 1
    }

    It -Name 'Scenario 2: Config override LogDirectory redirects status.json and logs away from BRIDGEWATCHER_OUT' -Skip:($IsWindows -or $IsMacOS) -Test {
        $overrideOut = Join-Path -Path $script:CaseRoot -ChildPath 'custom-logs'
        $res = Invoke-SandboxDaemonScenario -ConfigFileName 'override-cfg.json' -MaxIterations 1 -LogDirectory $overrideOut

        $res.ExitCode | Should -Be -ExpectedValue 0
        Test-Path -LiteralPath (Join-Path -Path $overrideOut -ChildPath 'bridge_status.json') -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath (Join-Path -Path $script:OutDir -ChildPath 'bridge_status.json') -PathType Leaf | Should -BeFalse
    }

    It -Name 'Scenario 3: Empty file and directory-mounted secret fail fast with non-zero exit and zero HTTP calls' -Test {
        $badSecrets = Join-Path -Path $script:CaseRoot -ChildPath 'bad-secrets'
        $null = New-Item -ItemType Directory -Path $badSecrets -Force
        Set-Content -LiteralPath (Join-Path -Path $badSecrets -ChildPath 'api_key') -Value '' -Encoding utf8
        $null = New-Item -ItemType Directory -Path (Join-Path -Path $badSecrets -ChildPath 'pushover_token') -Force
        Set-Content -LiteralPath (Join-Path -Path $badSecrets -ChildPath 'pushover_user') -Value 'usr' -Encoding utf8

        $res = Invoke-DaemonChildProcess -EnvVars @{
            BRIDGEWATCHER_SECRETS_DIR = $badSecrets
            BRIDGEWATCHER_OUT         = $script:OutDir
            BRIDGEWATCHER_PENDING_DIR = $script:PendingDir
        }

        $res.ExitCode | Should -Not -Be -ExpectedValue 0
        $res.StdErr | Should -Match -RegularExpression 'One or more secrets are missing or empty'
        @(Clear-BridgeLoopbackRequestLog -Server $script:SandboxServer).Count | Should -Be -ExpectedValue 0
    }

    It -Name 'Scenario 4: Transient outage recovers and resets consecutive failure counter before finishing cleanly' -Skip:($IsWindows -or $IsMacOS) -Test {
        Set-BridgeLoopbackRoute -Server $script:SandboxServer -RoutePath '/dioriga/' -Responses @(
            @{ StatusCode = 404; ContentType = 'text/plain'; BodyBytes = [System.Text.Encoding]::UTF8.GetBytes('down-1') }
            @{ StatusCode = 200; ContentType = 'text/html; charset=utf-8'; BodyBytes = $script:HtmlFixtureBytes }
            @{ StatusCode = 404; ContentType = 'text/plain'; BodyBytes = [System.Text.Encoding]::UTF8.GetBytes('down-2') }
        )

        $res = Invoke-SandboxDaemonScenario -ConfigFileName 'outage-cfg.json' -MaxIterations 3

        $res.ExitCode | Should -Be -ExpectedValue 0
        $snapPath = Join-Path -Path $script:OutDir -ChildPath 'bridge_status.json'
        Confirm-BridgeAtomicSnapshotValidity -SnapshotPath $snapPath | Should -BeTrue
    }

    It -Name 'Scenario 5: Repeated fatal errors trigger crash escalation Pushover Priority 1 alert and exit code 1' -Skip:($IsWindows -or $IsMacOS) -Test {
        $script:SandboxServer.DefaultRoutes['/dioriga/'] = @{ StatusCode = 404; ContentType = 'text/plain'; BodyBytes = [System.Text.Encoding]::UTF8.GetBytes('hard-down') }

        $res = Invoke-SandboxDaemonScenario -ConfigFileName 'crash-cfg.json' -MaxIterations 4

        $res.ExitCode | Should -Be -ExpectedValue 1
        $reqs = @(Clear-BridgeLoopbackRequestLog -Server $script:SandboxServer)
        $crashAlerts = @($reqs | Where-Object -FilterScript { $_.Path -eq '/1/messages.json' -and $_.Body -match 'BridgeWatcher\+Alert|BridgeWatcher%20Alert' })
        $crashAlerts.Count | Should -Be -ExpectedValue 1
        $crashAlerts[0].Body | Should -Match -RegularExpression 'priority=1'
    }

    It -Name 'Scenario 6: Unmodified HTTPS validator rejects plaintext http:// override before any outbound request' -Test {
        $cfgPath = Join-Path -Path $script:CaseRoot -ChildPath 'plaintext-cfg.json'
        $cfgJson = @{
            Urls = @{
                Source = "http://127.0.0.1:$($script:SandboxServer.Port)/dioriga/"
            }
            Defaults = @{
                MaxIterations = 1
            }
        } | ConvertTo-Json -Depth 5
        Set-Content -LiteralPath $cfgPath -Value $cfgJson -Encoding utf8

        $res = Invoke-DaemonChildProcess -EnvVars @{
            BRIDGEWATCHER_SECRETS_DIR = $script:SecretsDir
            BRIDGEWATCHER_OUT         = $script:OutDir
            BRIDGEWATCHER_PENDING_DIR = $script:PendingDir
            BRIDGEWATCHER_CONFIG_PATH = $cfgPath
        }

        $res.ExitCode | Should -Not -Be -ExpectedValue 0
        $res.StdErr | Should -Match -RegularExpression 'absolute HTTPS URI'
        @(Clear-BridgeLoopbackRequestLog -Server $script:SandboxServer).Count | Should -Be -ExpectedValue 0
    }
}
