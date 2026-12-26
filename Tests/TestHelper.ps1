<#
.SYNOPSIS
Δημιουργεί ένα αντικείμενο αποτελέσματος.

.DESCRIPTION
Δημιουργεί αντικείμενο αποτελέσματος για δοκιμές με δεδομένα ή πληροφορίες αποτυχίας.

.PARAMETER Success
Δηλώνει αν η λειτουργία ολοκληρώθηκε επιτυχώς.

.PARAMETER Data
Τα δεδομένα που επιστρέφει μια επιτυχής λειτουργία.

.PARAMETER ErrorMessage
Το μήνυμα που περιγράφει την αποτυχία.

.PARAMETER ErrorCode
Ο κωδικός της αποτυχίας.
#>
function global:New-BridgeResult {
    param(
        [bool]$Success,
        $Data,
        $ErrorMessage = '',
        $ErrorCode = ''
    )
    return [PSCustomObject]@{
        Success      = $Success
        Data         = $Data
        ErrorMessage = $ErrorMessage
        ErrorCode    = $ErrorCode
        Timestamp    = (Get-Date -Format o)
    }
}

<#
.SYNOPSIS
Ελέγχει αν το αποτέλεσμα είναι επιτυχές.

.DESCRIPTION
Ελέγχει ότι το αποτέλεσμα δοκιμής έχει την αναμενόμενη δομή.

.PARAMETER Result
Το αντικείμενο αποτελέσματος που ελέγχεται.
#>
function global:Test-BridgeResult {
    param($Result)
    if (-not $Result.Success) {
        $errorMessage = if ([string]::IsNullOrWhiteSpace($Result.ErrorMessage)) {
            'Άγνωστο σφάλμα'
        } else {
            $Result.ErrorMessage
        }
        Write-BridgeLog -Configuration $script:Config -Stage 'Σφάλμα' -Message $errorMessage -Level 'Warning'
        return $false
    }
    return $true
}

<#
.SYNOPSIS
Returns the shared invariant monitor counter table stored on the current AppDomain.

.DESCRIPTION
Retrieves or initializes the process-scoped hashtable tracking invariant monitor checks and violations without using global variables.
#>
function global:Get-BridgeInvariantStatStore {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $store = [System.AppDomain]::CurrentDomain.GetData('BridgeInvariantMonitorStat')
    if ($null -eq $store) {
        $store = @{
            Checks     = 0
            Violations = 0
        }
        [System.AppDomain]::CurrentDomain.SetData('BridgeInvariantMonitorStat', $store)
    }
    return $store
}

<#
.SYNOPSIS
Returns whether runtime invariant monitoring is enabled via environment variable.

.DESCRIPTION
Checks whether BRIDGEWATCHER_VERIFY_INVARIANTS is set to 1 so tests can run extra state invariants on demand.
#>
function global:Test-BridgeInvariantMonitorEnabled {
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    return ($env:BRIDGEWATCHER_VERIFY_INVARIANTS -eq '1')
}

<#
.SYNOPSIS
Resets runtime invariant monitor counters.

.DESCRIPTION
Clears accumulated check and violation counters stored in process-scoped monitor statistics.
#>
function global:Reset-BridgeInvariantMonitorStat {
    [CmdletBinding()]
    param()

    $store = Get-BridgeInvariantStatStore
    $store.Checks = 0
    $store.Violations = 0
}

<#
.SYNOPSIS
Returns a snapshot of runtime invariant monitor counters.

.DESCRIPTION
Returns a PSCustomObject containing Checks and Violations counts recorded during the session.
#>
function global:Get-BridgeInvariantMonitorStat {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param()

    $store = Get-BridgeInvariantStatStore
    return [PSCustomObject]@{
        Checks     = [int]$store.Checks
        Violations = [int]$store.Violations
    }
}

<#
.SYNOPSIS
Parses a BridgeWatcher dd/MM/yyyy HH:mm schedule timestamp into a DateTime.

.DESCRIPTION
Attempts exact invariant-culture parsing of a schedule timestamp string and returns null when empty or unparseable.

.PARAMETER Value
Candidate schedule timestamp string.
#>
function global:ConvertFrom-BridgeInvariantTimestamp {
    [CmdletBinding()]
    [OutputType([datetime])]
    param(
        [Parameter()][AllowNull()][AllowEmptyString()][string]$Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $null
    }
    $parsed = [datetime]::MinValue
    $ok = [datetime]::TryParseExact(
        $Value.Trim(),
        'dd/MM/yyyy HH:mm',
        [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::None,
        [ref]$parsed
    )
    if ($ok) {
        return $parsed
    }
    return $null
}

<#
.SYNOPSIS
Reads a named property value safely from a bridge status record.

.DESCRIPTION
Returns the property value when present on a non-null record, or null when absent.

.PARAMETER Record
Bridge status object or hashtable.

.PARAMETER PropertyName
Property name to retrieve.
#>
function global:Get-BridgeInvariantRecordValue {
    [CmdletBinding()]
    param(
        [Parameter()][AllowNull()][object]$Record,
        [Parameter(Mandatory)][string]$PropertyName
    )

    if ($null -eq $Record) {
        return $null
    }
    if ($Record -is [System.Collections.IDictionary]) {
        if ($Record.Contains($PropertyName)) {
            return $Record[$PropertyName]
        }
        return $null
    }
    $prop = $Record.PSObject.Properties[$PropertyName]
    if ($null -ne $prop) {
        return $prop.Value
    }
    return $null
}

<#
.SYNOPSIS
Verifies MinimumTo schedule-bound monotonicity across ClosedWithSchedule transitions.

.DESCRIPTION
Ensures a bridge remaining in ClosedWithSchedule never loses or decreases its known schedule lower bound (To or MinimumTo) and never stamps a stale To when OCR fails without an ImageHash.

.PARAMETER PreviousRecord
Previous bridge status record.

.PARAMETER CurrentRecord
Next bridge status record.

.PARAMETER Configuration
BridgeWatcher configuration object providing localized status strings.
#>
function global:Confirm-BridgeMinimumToMonotonicity {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter()][AllowNull()][object]$PreviousRecord,
        [Parameter()][AllowNull()][object]$CurrentRecord,
        [Parameter()][PSCustomObject]$Configuration
    )

    $statStore = Get-BridgeInvariantStatStore
    $statStore.Checks++
    if ($null -eq $PreviousRecord -or $null -eq $CurrentRecord) {
        return $true
    }
    $cfg = if ($null -ne $Configuration) { $Configuration } else { New-BridgeConfiguration }
    $schedStatus = $cfg.Statuses.ClosedWithSchedule
    $prevStatus = [string](Get-BridgeInvariantRecordValue -Record $PreviousRecord -PropertyName 'GefyraStatus')
    $currStatus = [string](Get-BridgeInvariantRecordValue -Record $CurrentRecord -PropertyName 'GefyraStatus')
    if ($prevStatus -ne $schedStatus -or $currStatus -ne $schedStatus) {
        return $true
    }

    $prevToRaw = [string](Get-BridgeInvariantRecordValue -Record $PreviousRecord -PropertyName 'To')
    $prevMinRaw = [string](Get-BridgeInvariantRecordValue -Record $PreviousRecord -PropertyName 'MinimumTo')
    $prevTo = ConvertFrom-BridgeInvariantTimestamp -Value $prevToRaw
    $prevMin = ConvertFrom-BridgeInvariantTimestamp -Value $prevMinRaw
    $prevBound = if ($null -ne $prevTo) { $prevTo } else { $prevMin }
    if ($null -eq $prevBound) {
        return $true
    }

    $currToRaw = [string](Get-BridgeInvariantRecordValue -Record $CurrentRecord -PropertyName 'To')
    $currMinRaw = [string](Get-BridgeInvariantRecordValue -Record $CurrentRecord -PropertyName 'MinimumTo')
    $currHash = [string](Get-BridgeInvariantRecordValue -Record $CurrentRecord -PropertyName 'ImageHash')
    $currTo = ConvertFrom-BridgeInvariantTimestamp -Value $currToRaw
    $currMin = ConvertFrom-BridgeInvariantTimestamp -Value $currMinRaw
    $currBound = if ($null -ne $currTo) { $currTo } else { $currMin }

    if ($null -eq $currBound) {
        $statStore.Violations++
        throw "Invariant violation (MinimumToMonotonicity): bridge '$($CurrentRecord.GefyraName)' lost schedule bound '$($prevBound.ToString('dd/MM/yyyy HH:mm'))' while remaining in ClosedWithSchedule."
    }
    if ($currBound -lt $prevBound) {
        $statStore.Violations++
        throw "Invariant violation (MinimumToMonotonicity): bridge '$($CurrentRecord.GefyraName)' schedule bound regressed from '$($prevBound.ToString('dd/MM/yyyy HH:mm'))' to '$($currBound.ToString('dd/MM/yyyy HH:mm'))'."
    }
    if ([string]::IsNullOrWhiteSpace($currHash) -and -not [string]::IsNullOrWhiteSpace($currToRaw)) {
        $statStore.Violations++
        throw "Invariant violation (MinimumToMonotonicity): bridge '$($CurrentRecord.GefyraName)' stamped To='$currToRaw' despite empty ImageHash (OCR failure must carry MinimumTo only)."
    }
    return $true
}

<#
.SYNOPSIS
Verifies on-disk atomic JSON snapshot integrity and hygiene.

.DESCRIPTION
Validates that SnapshotPath exists, parses as a JSON array of well-formed bridge entries, leaves no stray temporary sibling files, and carries no stale Observation streak on Open bridges.

.PARAMETER SnapshotPath
Filesystem path to the persisted status.json snapshot file.

.PARAMETER Configuration
BridgeWatcher configuration object providing localized status strings.
#>
function global:Confirm-BridgeAtomicSnapshotValidity {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$SnapshotPath,
        [Parameter()][PSCustomObject]$Configuration
    )

    $statStore = Get-BridgeInvariantStatStore
    $statStore.Checks++
    $cfg = if ($null -ne $Configuration) { $Configuration } else { New-BridgeConfiguration }
    if (-not (Test-Path -LiteralPath $SnapshotPath -PathType Leaf)) {
        $statStore.Violations++
        throw "Invariant violation (AtomicSnapshotValidity): snapshot file missing at '$SnapshotPath'."
    }

    $raw = Get-Content -LiteralPath $SnapshotPath -Raw -Encoding utf8
    if ([string]::IsNullOrWhiteSpace($raw)) {
        $statStore.Violations++
        throw "Invariant violation (AtomicSnapshotValidity): snapshot file '$SnapshotPath' is empty."
    }

    try {
        $parsed = @($raw | ConvertFrom-Json -ErrorAction Stop)
    } catch {
        $statStore.Violations++
        throw "Invariant violation (AtomicSnapshotValidity): snapshot file '$SnapshotPath' contains invalid JSON: $($_.Exception.Message)"
    }

    foreach ($entry in $parsed) {
        $name = [string](Get-BridgeInvariantRecordValue -Record $entry -PropertyName 'GefyraName')
        $status = [string](Get-BridgeInvariantRecordValue -Record $entry -PropertyName 'GefyraStatus')
        if ([string]::IsNullOrWhiteSpace($name) -or [string]::IsNullOrWhiteSpace($status)) {
            $statStore.Violations++
            throw "Invariant violation (AtomicSnapshotValidity): snapshot entry missing GefyraName or GefyraStatus."
        }
        if ($status -eq $cfg.Statuses.Open) {
            $obs = Get-BridgeInvariantRecordValue -Record $entry -PropertyName 'Observation'
            $obsCount = Get-BridgeInvariantRecordValue -Record $obs -PropertyName 'ConsecutiveOpenCount'
            if ($null -ne $obsCount -and [int]$obsCount -gt 0) {
                $statStore.Violations++
                throw "Invariant violation (AtomicSnapshotValidity): Open bridge '$name' retained stale Observation.ConsecutiveOpenCount=$obsCount."
            }
        }
    }

    $parentDir = Split-Path -Path $SnapshotPath -Parent
    $leaf = Split-Path -Path $SnapshotPath -Leaf
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and (Test-Path -LiteralPath $parentDir -PathType Container)) {
        $strayTmps = @(Get-ChildItem -LiteralPath $parentDir -Filter "$leaf.*.tmp" -File -ErrorAction SilentlyContinue)
        if ($strayTmps.Count -gt 0) {
            $statStore.Violations++
            throw "Invariant violation (AtomicSnapshotValidity): leftover temp file(s) found alongside '$SnapshotPath'."
        }
    }
    return $true
}

<#
.SYNOPSIS
Verifies deferred-opening preservation across a ClosedWithSchedule to Open poll.

.DESCRIPTION
Ensures that when a scheduled closure sees an unconfirmed Open observation (no actionable Opened diff), the persisted state keeps ClosedWithSchedule and preserves the schedule lower bound.

.PARAMETER PreviousState
Previous bridge status collection.

.PARAMETER CurrentState
Observed current bridge status collection.

.PARAMETER PersistedState
Resulting persisted snapshot bridge collection.

.PARAMETER DiffResult
Diff events returned by Invoke-BridgeStatusComparison.

.PARAMETER Configuration
BridgeWatcher configuration object providing localized status strings.
#>
function global:Confirm-BridgeDeferredOpeningPreservation {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter()][AllowEmptyCollection()][object[]]$PreviousState = @(),
        [Parameter()][AllowEmptyCollection()][object[]]$CurrentState = @(),
        [Parameter()][AllowEmptyCollection()][object[]]$PersistedState = @(),
        [Parameter()][AllowEmptyCollection()][object[]]$DiffResult = @(),
        [Parameter()][PSCustomObject]$Configuration
    )

    $statStore = Get-BridgeInvariantStatStore
    $statStore.Checks++
    $cfg = if ($null -ne $Configuration) { $Configuration } else { New-BridgeConfiguration }
    $schedStatus = $cfg.Statuses.ClosedWithSchedule
    $openStatus = $cfg.Statuses.Open

    foreach ($prev in @($PreviousState)) {
        if ($null -eq $prev) { continue }
        $name = [string](Get-BridgeInvariantRecordValue -Record $prev -PropertyName 'GefyraName')
        $prevStatus = [string](Get-BridgeInvariantRecordValue -Record $prev -PropertyName 'GefyraStatus')
        if ($prevStatus -ne $schedStatus) { continue }

        $curr = @($CurrentState | Where-Object -FilterScript { $null -ne $_ -and $_.GefyraName -eq $name }) | Select-Object -First 1
        if ($null -eq $curr -or [string]$curr.GefyraStatus -ne $openStatus) { continue }

        $openedDiff = @($DiffResult | Where-Object -FilterScript {
            $null -ne $_ -and $_.BridgeName -eq $name -and $_.Type -eq 'Opened'
        })
        if ($openedDiff.Count -gt 0) { continue }

        $persisted = @($PersistedState | Where-Object -FilterScript { $null -ne $_ -and $_.GefyraName -eq $name }) | Select-Object -First 1
        if ($null -eq $persisted) {
            $statStore.Violations++
            throw "Invariant violation (DeferredOpeningPreservation): bridge '$name' missing from persisted state during deferred opening."
        }
        $persistedStatus = [string](Get-BridgeInvariantRecordValue -Record $persisted -PropertyName 'GefyraStatus')
        if ($persistedStatus -ne $schedStatus) {
            $statStore.Violations++
            throw "Invariant violation (DeferredOpeningPreservation): bridge '$name' prematurely flipped to '$persistedStatus' without an actionable Opened diff."
        }
        $null = Confirm-BridgeMinimumToMonotonicity -PreviousRecord $prev -CurrentRecord $persisted -Configuration $cfg
    }
    return $true
}

<#
.SYNOPSIS
Executes all applicable BridgeWatcher runtime invariant monitors when enabled.

.DESCRIPTION
Runs MinimumTo monotonicity, atomic snapshot validity, and deferred-opening preservation checks when BRIDGEWATCHER_VERIFY_INVARIANTS=1 or -Force is specified.

.PARAMETER PreviousState
Previous bridge status collection.

.PARAMETER CurrentState
Observed current bridge status collection.

.PARAMETER PersistedState
Resulting persisted snapshot bridge collection.

.PARAMETER DiffResult
Diff events returned by Invoke-BridgeStatusComparison.

.PARAMETER SnapshotPath
Optional path to the on-disk status.json snapshot file.

.PARAMETER Configuration
BridgeWatcher configuration object.

.PARAMETER Force
Executes checks regardless of BRIDGEWATCHER_VERIFY_INVARIANTS.
#>
function global:Invoke-BridgeRuntimeInvariantCheck {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter()][AllowEmptyCollection()][object[]]$PreviousState = @(),
        [Parameter()][AllowEmptyCollection()][object[]]$CurrentState = @(),
        [Parameter()][AllowEmptyCollection()][object[]]$PersistedState = @(),
        [Parameter()][AllowEmptyCollection()][object[]]$DiffResult = @(),
        [Parameter()][AllowEmptyString()][string]$SnapshotPath = '',
        [Parameter()][PSCustomObject]$Configuration,
        [Parameter()][switch]$Force
    )

    if (-not $Force -and -not (Test-BridgeInvariantMonitorEnabled)) {
        return $true
    }

    $cfg = if ($null -ne $Configuration) { $Configuration } else { New-BridgeConfiguration }
    $effectivePersisted = @($PersistedState)
    if ($effectivePersisted.Count -eq 0 -and -not [string]::IsNullOrWhiteSpace($SnapshotPath) -and (Test-Path -LiteralPath $SnapshotPath -PathType Leaf)) {
        $rawSnap = Get-Content -LiteralPath $SnapshotPath -Raw -Encoding utf8
        if (-not [string]::IsNullOrWhiteSpace($rawSnap)) {
            $effectivePersisted = @($rawSnap | ConvertFrom-Json)
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($SnapshotPath)) {
        $null = Confirm-BridgeAtomicSnapshotValidity -SnapshotPath $SnapshotPath -Configuration $cfg
    }

    foreach ($prev in @($PreviousState)) {
        if ($null -eq $prev) { continue }
        $name = [string](Get-BridgeInvariantRecordValue -Record $prev -PropertyName 'GefyraName')
        $nextRec = @($effectivePersisted | Where-Object -FilterScript { $null -ne $_ -and $_.GefyraName -eq $name }) | Select-Object -First 1
        if ($null -ne $nextRec) {
            $null = Confirm-BridgeMinimumToMonotonicity -PreviousRecord $prev -CurrentRecord $nextRec -Configuration $cfg
        }
    }

    if (@($PreviousState).Count -gt 0 -and @($CurrentState).Count -gt 0 -and $effectivePersisted.Count -gt 0) {
        $null = Confirm-BridgeDeferredOpeningPreservation -PreviousState $PreviousState -CurrentState $CurrentState -PersistedState $effectivePersisted -DiffResult $DiffResult -Configuration $cfg
    }
    return $true
}

<#
.SYNOPSIS
Allocates an unused loopback TCP port on 127.0.0.1.

.DESCRIPTION
Briefly binds a TcpListener to port 0 on loopback, captures the assigned port, and stops the listener cleanly.
#>
function global:Get-BridgeLoopbackPort {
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
Starts a background loopback HttpListener serving scripted cassettes and default route responses.

.DESCRIPTION
Launches an HttpListener inside a dedicated PowerShell runspace that pops per-route queued cassettes, falls back to exact or wildcard DefaultRoutes entries, and records every incoming HTTP request.

.PARAMETER Port
Optional loopback TCP port to bind; allocates a free port when omitted or zero.
#>
function global:Start-BridgeLoopbackHttpServer {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test helper starting an isolated loopback HTTP stub server')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter()][int]$Port = 0
    )

    if ($Port -le 0) {
        $Port = Get-BridgeLoopbackPort
    }

    $routes = [System.Collections.Concurrent.ConcurrentDictionary[string, System.Collections.Concurrent.ConcurrentQueue[hashtable]]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $defaultRoutes = [System.Collections.Concurrent.ConcurrentDictionary[string, hashtable]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $requests = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add("http://127.0.0.1:$Port/")
    $listener.Start()

    $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    $null = $ps.AddScript({
        param($ListenerObj, $RouteMap, $DefaultMap, $RequestLog)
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
                $hdrVal = [string]$req.Headers['X-Goog-Api-Key']
                $pathKey = $req.Url.AbsolutePath
                $RequestLog.Enqueue(@{
                    Method = $req.HttpMethod
                    Path   = $pathKey
                    Query  = $req.Url.Query
                    ApiKey = $hdrVal
                    Body   = $bodyText
                })

                $queue = $null
                $cassette = $null
                if ($RouteMap.TryGetValue($pathKey, [ref]$queue)) {
                    $null = $queue.TryDequeue([ref]$cassette)
                }
                if ($null -eq $cassette) {
                    $null = $DefaultMap.TryGetValue($pathKey, [ref]$cassette)
                }
                if ($null -eq $cassette) {
                    foreach ($entry in $DefaultMap.GetEnumerator()) {
                        if ($entry.Key.Contains('*') -and $pathKey -like $entry.Key) {
                            $cassette = $entry.Value
                            break
                        }
                    }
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
    }).AddArgument($listener).AddArgument($routes).AddArgument($defaultRoutes).AddArgument($requests)
    $asyncHandle = $ps.BeginInvoke()

    return @{
        BaseUrl       = "http://127.0.0.1:$Port"
        Port          = $Port
        Listener      = $listener
        Runspace      = $runspace
        PowerShell    = $ps
        AsyncHandle   = $asyncHandle
        Routes        = $routes
        DefaultRoutes = $defaultRoutes
        Requests      = $requests
    }
}

<#
.SYNOPSIS
Stops and disposes a background loopback HttpListener test server.

.DESCRIPTION
Closes the HttpListener and disposes its background PowerShell and Runspace instances cleanly.

.PARAMETER Server
Hashtable handle returned by Start-BridgeLoopbackHttpServer.
#>
function global:Stop-BridgeLoopbackHttpServer {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test helper stopping an isolated loopback HTTP stub server')]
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
Queues one or more scripted HTTP responses for a loopback server route path.

.DESCRIPTION
Replaces any queued responses on RoutePath with the ordered cassette descriptors provided.

.PARAMETER Server
Active loopback server handle from Start-BridgeLoopbackHttpServer.

.PARAMETER RoutePath
Absolute URI path such as /dioriga/ or /1/messages.json.

.PARAMETER Responses
Ordered array of cassette response hashtables.
#>
function global:Set-BridgeLoopbackRoute {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test helper configuring routes on an isolated loopback HTTP stub server')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Server,
        [Parameter(Mandatory)][string]$RoutePath,
        [Parameter()][AllowEmptyCollection()][hashtable[]]$Responses = @()
    )

    $q = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
    foreach ($r in $Responses) {
        $q.Enqueue($r)
    }
    $Server.Routes[$RoutePath] = $q
}

<#
.SYNOPSIS
Drains and returns recorded incoming HTTP requests from a loopback test server.

.DESCRIPTION
Dequeues all recorded HTTP request entries from the server's concurrent queue into an array.

.PARAMETER Server
Active loopback server handle from Start-BridgeLoopbackHttpServer.
#>
function global:Clear-BridgeLoopbackRequestLog {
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

<#
.SYNOPSIS
Creates an ephemeral P-256 CA certificate and leaf server certificate for 127.0.0.1.

.DESCRIPTION
Generates an isolated certificate authority and leaf certificate with IP SAN 127.0.0.1 using .NET CertificateRequest, writes the CA PEM to a temporary directory, and creates an empty directory for SSL_CERT_DIR isolation.
#>
function global:New-BridgeLoopbackTlsMaterial {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test helper generating ephemeral loopback TLS certificates in temp directory')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $certDir = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('bw-tls-' + [guid]::NewGuid().ToString('N'))
    $emptyDir = Join-Path -Path $certDir -ChildPath 'empty-ca'
    $null = New-Item -ItemType Directory -Path $emptyDir -Force
    $caPath = Join-Path -Path $certDir -ChildPath 'ca.pem'
    $now = [DateTimeOffset]::UtcNow
    $caKey = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    $srvKey = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    $caCert = $null
    $srvLeaf = $null
    try {
        $caReq = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
            'CN=BridgeWatcher Sandbox CA',
            $caKey,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256
        )
        $caReq.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true, $false, 0, $true))
        $caReq.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new(
            [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyCertSign -bor [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::CrlSign,
            $true
        ))
        $caCert = $caReq.CreateSelfSigned($now.AddMinutes(-5), $now.AddDays(1))
        [System.IO.File]::WriteAllText($caPath, $caCert.ExportCertificatePem(), [System.Text.UTF8Encoding]::new($false))

        $srvReq = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
            'CN=127.0.0.1',
            $srvKey,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256
        )
        $srvReq.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($false, $false, 0, $true))
        $san = [System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
        $san.AddIpAddress([System.Net.IPAddress]::Loopback)
        $srvReq.CertificateExtensions.Add($san.Build())
        $serial = [byte[]]::new(8)
        [System.Security.Cryptography.RandomNumberGenerator]::Fill($serial)
        $serial[0] = $serial[0] -band 0x7F
        $srvLeaf = $srvReq.Create($caCert, $now.AddMinutes(-5), $now.AddDays(1), $serial)
        $srvCert = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::CopyWithPrivateKey($srvLeaf, $srvKey)
    } finally {
        if ($null -ne $srvLeaf) { $srvLeaf.Dispose() }
        if ($null -ne $caCert) { $caCert.Dispose() }
        $srvKey.Dispose()
        $caKey.Dispose()
    }
    return @{
        CertDir           = $certDir
        CaCertPath        = $caPath
        EmptyCertDir      = $emptyDir
        ServerCertificate = $srvCert
    }
}

<#
.SYNOPSIS
Starts a background loopback TLS 1.2+ HTTPS server serving scripted cassettes and default routes.

.DESCRIPTION
Binds a loopback TcpListener with an ephemeral CA-signed TLS 1.2+/1.3 certificate for 127.0.0.1 inside a dedicated PowerShell runspace so sandbox tests exercise real unmodified HTTPS and origin validation without monkey-patching.

.PARAMETER Port
Optional loopback TCP port to bind; allocates a free ephemeral port when omitted or zero.
#>
function global:Start-BridgeLoopbackHttpsServer {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test helper starting an isolated loopback HTTPS server')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter()][int]$Port = 0
    )

    $tlsMaterial = New-BridgeLoopbackTlsMaterial
    $routes = [System.Collections.Concurrent.ConcurrentDictionary[string, System.Collections.Concurrent.ConcurrentQueue[hashtable]]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $defaultRoutes = [System.Collections.Concurrent.ConcurrentDictionary[string, hashtable]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $requests = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
    $listener.Start()
    $boundPort = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port

    $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    $null = $ps.AddScript({
        param($TcpListener, $ServerCert, $RouteMap, $DefaultMap, $RequestLog)
        $tlsProtocols = [System.Security.Authentication.SslProtocols]::Tls12 -bor [System.Security.Authentication.SslProtocols]::Tls13
        $crlf2 = [byte[]]@(13, 10, 13, 10)
        while ($true) {
            $client = $null
            try {
                $client = $TcpListener.AcceptTcpClient()
            } catch {
                break
            }
            $ssl = $null
            $ms = $null
            try {
                $client.ReceiveTimeout = 10000
                $client.SendTimeout = 10000
                $ssl = [System.Net.Security.SslStream]::new($client.GetStream(), $false)
                $ssl.AuthenticateAsServer($ServerCert, $false, $tlsProtocols, $false)
                $ms = [System.IO.MemoryStream]::new()
                $buf = [byte[]]::new(4096)
                $headerEnd = -1
                while ($headerEnd -lt 0) {
                    $read = $ssl.Read($buf, 0, $buf.Length)
                    if ($read -le 0) { break }
                    $ms.Write($buf, 0, $read)
                    $arr = $ms.ToArray()
                    for ($idx = 0; $idx -le ($arr.Length - 4); $idx++) {
                        if ($arr[$idx] -eq $crlf2[0] -and $arr[$idx + 1] -eq $crlf2[1] -and $arr[$idx + 2] -eq $crlf2[2] -and $arr[$idx + 3] -eq $crlf2[3]) {
                            $headerEnd = $idx
                            break
                        }
                    }
                }
                if ($headerEnd -lt 0) { continue }
                $rawAll = $ms.ToArray()
                $headerText = [System.Text.Encoding]::ASCII.GetString($rawAll, 0, $headerEnd)
                $headerLines = $headerText -split "`r`n"
                $reqParts = $headerLines[0] -split ' '
                $method = $reqParts[0]
                $target = if ($reqParts.Length -gt 1) { $reqParts[1] } else { '/' }
                $qIndex = $target.IndexOf('?')
                $pathKey = if ($qIndex -ge 0) { $target.Substring(0, $qIndex) } else { $target }
                $query = if ($qIndex -ge 0) { $target.Substring($qIndex) } else { '' }
                $contentLength = 0
                $apiKey = ''
                for ($h = 1; $h -lt $headerLines.Length; $h++) {
                    $colon = $headerLines[$h].IndexOf(':')
                    if ($colon -gt 0) {
                        $hName = $headerLines[$h].Substring(0, $colon).Trim()
                        $hVal = $headerLines[$h].Substring($colon + 1).Trim()
                        if ($hName.Equals('Content-Length', [System.StringComparison]::OrdinalIgnoreCase)) {
                            $null = [int]::TryParse($hVal, [ref]$contentLength)
                        } elseif ($hName.Equals('X-Goog-Api-Key', [System.StringComparison]::OrdinalIgnoreCase)) {
                            $apiKey = $hVal
                        }
                    }
                }
                $bodyStart = $headerEnd + 4
                while (($ms.Length - $bodyStart) -lt $contentLength) {
                    $read = $ssl.Read($buf, 0, $buf.Length)
                    if ($read -le 0) { break }
                    $ms.Write($buf, 0, $read)
                }
                $finalRaw = $ms.ToArray()
                $bodyLen = [Math]::Max(0, [Math]::Min($contentLength, $finalRaw.Length - $bodyStart))
                $bodyText = if ($bodyLen -gt 0) { [System.Text.Encoding]::UTF8.GetString($finalRaw, $bodyStart, $bodyLen) } else { '' }
                $RequestLog.Enqueue(@{
                    Method = $method
                    Path   = $pathKey
                    Query  = $query
                    ApiKey = $apiKey
                    Body   = $bodyText
                })

                $queue = $null
                $cassette = $null
                if ($RouteMap.TryGetValue($pathKey, [ref]$queue)) {
                    $null = $queue.TryDequeue([ref]$cassette)
                }
                if ($null -eq $cassette) {
                    $null = $DefaultMap.TryGetValue($pathKey, [ref]$cassette)
                }
                if ($null -eq $cassette) {
                    foreach ($entry in $DefaultMap.GetEnumerator()) {
                        if ($entry.Key.Contains('*') -and $pathKey -like $entry.Key) {
                            $cassette = $entry.Value
                            break
                        }
                    }
                }
                if ($null -eq $cassette) {
                    $cassette = @{
                        StatusCode  = 404
                        ContentType = 'text/plain; charset=utf-8'
                        BodyBytes   = [System.Text.Encoding]::UTF8.GetBytes('no cassette queued')
                        Headers     = @{}
                    }
                }
                [byte[]]$outBytes = if ($cassette.ContainsKey('BodyBytes') -and $null -ne $cassette.BodyBytes) {
                    [byte[]]$cassette.BodyBytes
                } else {
                    [byte[]]@()
                }
                $ctype = if ($cassette.ContainsKey('ContentType') -and -not [string]::IsNullOrWhiteSpace([string]$cassette.ContentType)) {
                    [string]$cassette.ContentType
                } else {
                    'application/octet-stream'
                }
                $sb = [System.Text.StringBuilder]::new()
                $null = $sb.Append("HTTP/1.1 $([int]$cassette.StatusCode) Status`r`n")
                $null = $sb.Append("Content-Type: $ctype`r`n")
                $null = $sb.Append("Content-Length: $($outBytes.Length)`r`n")
                if ($cassette.ContainsKey('Headers') -and $null -ne $cassette.Headers) {
                    foreach ($hk in $cassette.Headers.Keys) {
                        $null = $sb.Append("${hk}: $([string]$cassette.Headers[$hk])`r`n")
                    }
                }
                $null = $sb.Append("Connection: close`r`n`r`n")
                $hdrBytes = [System.Text.Encoding]::ASCII.GetBytes($sb.ToString())
                $ssl.Write($hdrBytes, 0, $hdrBytes.Length)
                if ($outBytes.Length -gt 0) {
                    $ssl.Write($outBytes, 0, $outBytes.Length)
                }
                $ssl.Flush()
            } catch {
                $null = $_
            } finally {
                if ($null -ne $ms) { $ms.Dispose() }
                if ($null -ne $ssl) { $ssl.Dispose() }
                if ($null -ne $client) { $client.Dispose() }
            }
        }
    }).AddArgument($listener).AddArgument($tlsMaterial.ServerCertificate).AddArgument($routes).AddArgument($defaultRoutes).AddArgument($requests)
    $asyncHandle = $ps.BeginInvoke()

    return @{
        BaseUrl           = "https://127.0.0.1:$boundPort"
        Port              = $boundPort
        Listener          = $listener
        Runspace          = $runspace
        PowerShell        = $ps
        AsyncHandle       = $asyncHandle
        Routes            = $routes
        DefaultRoutes     = $defaultRoutes
        Requests          = $requests
        CertDir           = $tlsMaterial.CertDir
        CaCertPath        = $tlsMaterial.CaCertPath
        EmptyCertDir      = $tlsMaterial.EmptyCertDir
        ServerCertificate = $tlsMaterial.ServerCertificate
    }
}

<#
.SYNOPSIS
Stops and disposes a background loopback HTTPS test server and removes its ephemeral certificates.

.DESCRIPTION
Stops the TcpListener, disposes the background PowerShell runspace and TLS certificate, and removes the temporary CA directory cleanly.

.PARAMETER Server
Hashtable handle returned by Start-BridgeLoopbackHttpsServer.
#>
function global:Stop-BridgeLoopbackHttpsServer {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test helper stopping an isolated loopback HTTPS server')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Server
    )

    try { $Server.Listener.Stop() } catch { $null = $_ }
    try { $Server.PowerShell.Stop() } catch { $null = $_ }
    try { $Server.PowerShell.Dispose() } catch { $null = $_ }
    try { $Server.Runspace.Close() } catch { $null = $_ }
    try { $Server.Runspace.Dispose() } catch { $null = $_ }
    try {
        if ($null -ne $Server.ServerCertificate) {
            $Server.ServerCertificate.Dispose()
        }
    } catch {
        $null = $_
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Server.CertDir)) {
        Remove-Item -LiteralPath $Server.CertDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
