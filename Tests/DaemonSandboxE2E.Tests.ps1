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
        Allocates an unused loopback TCP port on 127.0.0.1.

        .DESCRIPTION
        Binds a temporary TcpListener on port 0, reads the assigned port, and stops the listener cleanly.
        #>
        function script:Get-SandboxLoopbackPort {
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
        Starts an isolated loopback HTTP stub server for child-process daemon E2E runs.

        .DESCRIPTION
        Serves scripted Canal, Vision OCR, and Pushover responses and records every Pushover payload and HTTP route hit across child pwsh processes.

        .PARAMETER Port
        Loopback TCP port to listen on.
        #>
        function script:Start-SandboxHttpServer {
            [CmdletBinding()]
            [OutputType([hashtable])]
            param(
                [Parameter(Mandatory)][int]$Port
            )

            $state = [System.Collections.Concurrent.ConcurrentDictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $state['CanalQueue'] = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
            $state['DefaultCanal'] = @{ StatusCode = 200; ContentType = 'text/html; charset=utf-8'; BodyBytes = $script:HtmlFixtureBytes }
            $state['ImageBytes'] = $script:PngFixtureBytes
            $state['VisionBytes'] = $script:VisionFixtureBytes
            $requests = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()

            $listener = [System.Net.HttpListener]::new()
            $listener.Prefixes.Add("http://127.0.0.1:$Port/")
            $listener.Start()

            $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
            $runspace.Open()
            $ps = [powershell]::Create()
            $ps.Runspace = $runspace
            $null = $ps.AddScript({
                param($ListenerObj, $ServerState, $RequestLog)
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
                        $path = $req.Url.AbsolutePath
                        $RequestLog.Enqueue(@{
                            Method = $req.HttpMethod
                            Path   = $path
                            Body   = $bodyText
                        })

                        $statusCode = 200
                        $contentType = 'text/plain; charset=utf-8'
                        [byte[]]$outBytes = [byte[]]@()

                        if ($path -eq '/dioriga/') {
                            $nextCanal = $null
                            $q = $ServerState['CanalQueue']
                            if (-not $q.TryDequeue([ref]$nextCanal)) {
                                $nextCanal = $ServerState['DefaultCanal']
                            }
                            $statusCode = [int]$nextCanal.StatusCode
                            $contentType = [string]$nextCanal.ContentType
                            $outBytes = [byte[]]$nextCanal.BodyBytes
                        } elseif ($path -like '/dioriga/image-*') {
                            $statusCode = 200
                            $contentType = 'image/png'
                            $outBytes = [byte[]]$ServerState['ImageBytes']
                        } elseif ($path -eq '/v1/images:annotate') {
                            $statusCode = 200
                            $contentType = 'application/json; charset=utf-8'
                            $outBytes = [byte[]]$ServerState['VisionBytes']
                        } elseif ($path -eq '/1/messages.json') {
                            $statusCode = 200
                            $contentType = 'application/json; charset=utf-8'
                            $outBytes = [System.Text.Encoding]::UTF8.GetBytes('{"status":1,"request":"sandbox-ok"}')
                        } else {
                            $statusCode = 404
                            $outBytes = [System.Text.Encoding]::UTF8.GetBytes('not found')
                        }

                        $resp = $ctx.Response
                        $resp.StatusCode = $statusCode
                        $resp.ContentType = $contentType
                        $resp.ContentLength64 = $outBytes.Length
                        if ($outBytes.Length -gt 0) {
                            $resp.OutputStream.Write($outBytes, 0, $outBytes.Length)
                        }
                        $resp.OutputStream.Close()
                        $resp.Close()
                    } catch {
                        try { $ctx.Response.Abort() } catch { $null = $_ }
                    }
                }
            }).AddArgument($listener).AddArgument($state).AddArgument($requests)
            $asyncHandle = $ps.BeginInvoke()

            return @{
                BaseUrl     = "http://127.0.0.1:$Port"
                Listener    = $listener
                Runspace    = $runspace
                PowerShell  = $ps
                AsyncHandle = $asyncHandle
                State       = $state
                Requests    = $requests
            }
        }

        <#
        .SYNOPSIS
        Stops and disposes the sandbox loopback HTTP server.

        .DESCRIPTION
        Closes the HttpListener and disposes its background PowerShell and Runspace instances.

        .PARAMETER Server
        Server handle returned by Start-SandboxHttpServer.
        #>
        function script:Stop-SandboxHttpServer {
            [CmdletBinding()]
            param(
                [Parameter(Mandatory)][hashtable]$Server
            )

            try {
                if ($Server.Listener.IsListening) { $Server.Listener.Stop() }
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
        Runs run.ps1 inside an isolated child pwsh OS process with controlled environment variables.

        .DESCRIPTION
        Creates a minimal launcher script that enables loopback HTTP URLs for the sandbox server, sets requested environment variables, executes run.ps1, and captures ExitCode, StdOut, and StdErr.

        .PARAMETER WorkDir
        Temporary working directory for the launcher script.

        .PARAMETER EnvVars
        Hashtable of environment variables to apply in the child process.

        .PARAMETER TimeoutMs
        Maximum milliseconds to wait for child process completion.
        #>
        function script:Invoke-DaemonChildProcess {
            [CmdletBinding()]
            [OutputType([PSCustomObject])]
            param(
                [Parameter(Mandatory)][string]$WorkDir,
                [Parameter(Mandatory)][hashtable]$EnvVars,
                [Parameter()][int]$TimeoutMs = 45000
            )

            $launcherPath = Join-Path -Path $WorkDir -ChildPath 'launch-daemon.ps1'
            $launcherBody = @"
`$ErrorActionPreference = 'Stop'
Import-Module -Name '$($script:ModuleManifestPath -replace "'", "''")' -Force
& (Get-Module -Name 'BridgeWatcher') {
    function script:Test-BridgeHttpsUrl {
        param([object]`$Url)
        return (`$Url -is [string] -and (`$Url -match '^https?://127\.0\.0\.1:\d+/' -or `$Url -match '^https://'))
    }
    function script:Resolve-BridgeTrustedImageUrl {
        param([string]`$BaseUrl, [string]`$ImageSrc, `$Cmdlet)
        `$base = [uri]("`$(`$BaseUrl.TrimEnd('/'))/")
        return ([uri]::new(`$base, `$ImageSrc)).AbsoluteUri
    }
}
`$LASTEXITCODE = 0
& '$($script:RunScriptPath -replace "'", "''")'
if (`$LASTEXITCODE -ne 0) {
    exit `$LASTEXITCODE
}
"@
            Set-Content -LiteralPath $launcherPath -Value $launcherBody -Encoding utf8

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
            $psi.ArgumentList.Add($launcherPath)

            foreach ($clearKey in @('API_KEY', 'POAPI_KEY', 'POUSER_KEY', 'BRIDGEWATCHER_SECRETS_DIR', 'BRIDGEWATCHER_OUT', 'BRIDGEWATCHER_CONFIG_PATH', 'BRIDGEWATCHER_PENDING_DIR')) {
                $null = $psi.Environment.Remove($clearKey)
            }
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
        Drains recorded requests from the sandbox HTTP server.

        .DESCRIPTION
        Dequeues all recorded HTTP requests into an array for assertions.

        .PARAMETER Server
        Active sandbox server handle.
        #>
        function script:Get-SandboxRecordedRequest {
            [CmdletBinding()]
            [OutputType([hashtable[]])]
            param(
                [Parameter(Mandatory)][hashtable]$Server
            )

            $items = [System.Collections.Generic.List[hashtable]]::new()
            $row = $null
            while ($Server.Requests.TryDequeue([ref]$row)) {
                $items.Add($row)
            }
            return $items.ToArray()
        }

        $script:SandboxPort = Get-SandboxLoopbackPort
        $script:SandboxServer = Start-SandboxHttpServer -Port $script:SandboxPort
    }

    AfterAll -Scriptblock {
        if ($null -ne $script:SandboxServer) {
            Stop-SandboxHttpServer -Server $script:SandboxServer
        }
    }

    BeforeEach -Scriptblock {
        $null = Get-SandboxRecordedRequest -Server $script:SandboxServer
        $script:SandboxServer.State['CanalQueue'] = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
        $script:SandboxServer.State['DefaultCanal'] = @{ StatusCode = 200; ContentType = 'text/html; charset=utf-8'; BodyBytes = $script:HtmlFixtureBytes }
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

    It -Name 'Scenario 1: Clean finite daemon run exits 0, writes valid status.json, logs, and delivers Pushover payloads' -Test {
        $cfgPath = Join-Path -Path $script:CaseRoot -ChildPath 'cfg.json'
        $cfgJson = @{
            Urls = @{
                Source      = "$($script:SandboxServer.BaseUrl)/dioriga/"
                BaseImage   = "$($script:SandboxServer.BaseUrl)/dioriga"
                OCRApi      = "$($script:SandboxServer.BaseUrl)/v1/images:annotate"
                PushoverApi = "$($script:SandboxServer.BaseUrl)/1/messages.json"
            }
            Defaults = @{
                IntervalSeconds        = 1
                MaxIterations          = 1
                MaxConsecutiveFailures = 2
                HttpRequestTimeout     = 5
            }
        } | ConvertTo-Json -Depth 5
        Set-Content -LiteralPath $cfgPath -Value $cfgJson -Encoding utf8

        $res = Invoke-DaemonChildProcess -WorkDir $script:CaseRoot -EnvVars @{
            BRIDGEWATCHER_SECRETS_DIR = $script:SecretsDir
            BRIDGEWATCHER_OUT         = $script:OutDir
            BRIDGEWATCHER_PENDING_DIR = $script:PendingDir
            BRIDGEWATCHER_CONFIG_PATH = $cfgPath
        }

        $res.ExitCode | Should -Be -ExpectedValue 0
        $snapPath = Join-Path -Path $script:OutDir -ChildPath 'bridge_status.json'
        Confirm-BridgeAtomicSnapshotValidity -SnapshotPath $snapPath | Should -BeTrue
        $logFiles = @(Get-ChildItem -LiteralPath $script:OutDir -Filter 'BridgeWatcher-*.log' -File)
        $logFiles.Count | Should -BeGreaterOrEqual -ExpectedValue 1

        $reqs = @(Get-SandboxRecordedRequest -Server $script:SandboxServer)
        $pushReqs = @($reqs | Where-Object -FilterScript { $_.Path -eq '/1/messages.json' })
        $pushReqs.Count | Should -BeGreaterOrEqual -ExpectedValue 1
    }

    It -Name 'Scenario 2: Config override LogDirectory redirects status.json and logs away from BRIDGEWATCHER_OUT' -Test {
        $overrideOut = Join-Path -Path $script:CaseRoot -ChildPath 'custom-logs'
        $cfgPath = Join-Path -Path $script:CaseRoot -ChildPath 'override-cfg.json'
        $cfgJson = @{
            Urls = @{
                Source      = "$($script:SandboxServer.BaseUrl)/dioriga/"
                BaseImage   = "$($script:SandboxServer.BaseUrl)/dioriga"
                OCRApi      = "$($script:SandboxServer.BaseUrl)/v1/images:annotate"
                PushoverApi = "$($script:SandboxServer.BaseUrl)/1/messages.json"
            }
            Defaults = @{
                IntervalSeconds        = 1
                MaxIterations          = 1
                MaxConsecutiveFailures = 2
                HttpRequestTimeout     = 5
                LogDirectory           = $overrideOut
            }
        } | ConvertTo-Json -Depth 5
        Set-Content -LiteralPath $cfgPath -Value $cfgJson -Encoding utf8

        $res = Invoke-DaemonChildProcess -WorkDir $script:CaseRoot -EnvVars @{
            BRIDGEWATCHER_SECRETS_DIR = $script:SecretsDir
            BRIDGEWATCHER_OUT         = $script:OutDir
            BRIDGEWATCHER_PENDING_DIR = $script:PendingDir
            BRIDGEWATCHER_CONFIG_PATH = $cfgPath
        }

        $res.ExitCode | Should -Be -ExpectedValue 0
        Test-Path -LiteralPath (Join-Path -Path $overrideOut -ChildPath 'bridge_status.json') -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath (Join-Path -Path $script:OutDir -ChildPath 'bridge_status.json') -PathType Leaf | Should -BeFalse
    }

    It -Name 'Scenario 3: Empty file and directory-mounted secret fail fast with non-zero exit and zero HTTP calls' -Test {
        $badSecrets = Join-Path -Path $script:CaseRoot -ChildPath 'bad-secrets'
        $null = New-Item -ItemType Directory -Path $badSecrets -Force
        Set-Content -LiteralPath (Join-Path -Path $badSecrets -ChildPath 'api_key') -Value '' -Encoding utf8
        $null = New-Item -ItemType Directory -Path (Join-Path -Path $badSecrets -ChildPath 'API_KEY') -Force
        Set-Content -LiteralPath (Join-Path -Path $badSecrets -ChildPath 'pushover_token') -Value 'tok' -Encoding utf8
        Set-Content -LiteralPath (Join-Path -Path $badSecrets -ChildPath 'pushover_user') -Value 'usr' -Encoding utf8

        $res = Invoke-DaemonChildProcess -WorkDir $script:CaseRoot -EnvVars @{
            BRIDGEWATCHER_SECRETS_DIR = $badSecrets
            BRIDGEWATCHER_OUT         = $script:OutDir
            BRIDGEWATCHER_PENDING_DIR = $script:PendingDir
        }

        $res.ExitCode | Should -Not -Be -ExpectedValue 0
        $res.StdErr | Should -Match -RegularExpression 'One or more secrets are missing or empty'
        @(Get-SandboxRecordedRequest -Server $script:SandboxServer).Count | Should -Be -ExpectedValue 0
    }

    It -Name 'Scenario 4: Transient outage recovers and resets consecutive failure counter before finishing cleanly' -Test {
        $q = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
        $q.Enqueue(@{ StatusCode = 404; ContentType = 'text/plain'; BodyBytes = [System.Text.Encoding]::UTF8.GetBytes('down-1') })
        $q.Enqueue(@{ StatusCode = 200; ContentType = 'text/html; charset=utf-8'; BodyBytes = $script:HtmlFixtureBytes })
        $q.Enqueue(@{ StatusCode = 404; ContentType = 'text/plain'; BodyBytes = [System.Text.Encoding]::UTF8.GetBytes('down-2') })
        $script:SandboxServer.State['CanalQueue'] = $q

        $cfgPath = Join-Path -Path $script:CaseRoot -ChildPath 'outage-cfg.json'
        $cfgJson = @{
            Urls = @{
                Source      = "$($script:SandboxServer.BaseUrl)/dioriga/"
                BaseImage   = "$($script:SandboxServer.BaseUrl)/dioriga"
                OCRApi      = "$($script:SandboxServer.BaseUrl)/v1/images:annotate"
                PushoverApi = "$($script:SandboxServer.BaseUrl)/1/messages.json"
            }
            Defaults = @{
                IntervalSeconds        = 1
                MaxIterations          = 3
                MaxConsecutiveFailures = 2
                HttpRequestTimeout     = 5
            }
        } | ConvertTo-Json -Depth 5
        Set-Content -LiteralPath $cfgPath -Value $cfgJson -Encoding utf8

        $res = Invoke-DaemonChildProcess -WorkDir $script:CaseRoot -EnvVars @{
            BRIDGEWATCHER_SECRETS_DIR = $script:SecretsDir
            BRIDGEWATCHER_OUT         = $script:OutDir
            BRIDGEWATCHER_PENDING_DIR = $script:PendingDir
            BRIDGEWATCHER_CONFIG_PATH = $cfgPath
        }

        $res.ExitCode | Should -Be -ExpectedValue 0
        $snapPath = Join-Path -Path $script:OutDir -ChildPath 'bridge_status.json'
        Confirm-BridgeAtomicSnapshotValidity -SnapshotPath $snapPath | Should -BeTrue
    }

    It -Name 'Scenario 5: Repeated fatal errors trigger crash escalation Pushover Priority 1 alert and exit code 1' -Test {
        $script:SandboxServer.State['DefaultCanal'] = @{ StatusCode = 404; ContentType = 'text/plain'; BodyBytes = [System.Text.Encoding]::UTF8.GetBytes('hard-down') }

        $cfgPath = Join-Path -Path $script:CaseRoot -ChildPath 'crash-cfg.json'
        $cfgJson = @{
            Urls = @{
                Source      = "$($script:SandboxServer.BaseUrl)/dioriga/"
                BaseImage   = "$($script:SandboxServer.BaseUrl)/dioriga"
                OCRApi      = "$($script:SandboxServer.BaseUrl)/v1/images:annotate"
                PushoverApi = "$($script:SandboxServer.BaseUrl)/1/messages.json"
            }
            Defaults = @{
                IntervalSeconds        = 1
                MaxIterations          = 4
                MaxConsecutiveFailures = 2
                HttpRequestTimeout     = 5
            }
        } | ConvertTo-Json -Depth 5
        Set-Content -LiteralPath $cfgPath -Value $cfgJson -Encoding utf8

        $res = Invoke-DaemonChildProcess -WorkDir $script:CaseRoot -EnvVars @{
            BRIDGEWATCHER_SECRETS_DIR = $script:SecretsDir
            BRIDGEWATCHER_OUT         = $script:OutDir
            BRIDGEWATCHER_PENDING_DIR = $script:PendingDir
            BRIDGEWATCHER_CONFIG_PATH = $cfgPath
        }

        $res.ExitCode | Should -Be -ExpectedValue 1
        $reqs = @(Get-SandboxRecordedRequest -Server $script:SandboxServer)
        $crashAlerts = @($reqs | Where-Object -FilterScript { $_.Path -eq '/1/messages.json' -and $_.Body -match 'BridgeWatcher\+Alert|BridgeWatcher%20Alert' })
        $crashAlerts.Count | Should -Be -ExpectedValue 1
        $crashAlerts[0].Body | Should -Match -RegularExpression 'priority=1'
    }
}
