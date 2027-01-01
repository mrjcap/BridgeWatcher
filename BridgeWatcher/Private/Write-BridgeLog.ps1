$script:BridgeLockHashByInput = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:BridgeLockPathByKey = [System.Collections.Generic.Dictionary[string, hashtable]]::new([System.StringComparer]::Ordinal)
$script:BridgeLogUtf8Bom = [System.Text.UTF8Encoding]::new($true)
$script:BridgeLogUtf8NoBom = [System.Text.UTF8Encoding]::new($false)
$script:BridgeLogBatchDepth = 0
$script:BridgeLogBatchByPath = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]]::new([System.StringComparer]::Ordinal)
$script:BridgeLogBatchDirByPath = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:BridgeLogLastRawDir = $null
$script:BridgeLogLastResolvedDir = $null
$script:BridgeLogLastDateTicks = [long]-1
$script:BridgeLogLastDateStr = $null
$script:BridgeLogLastSecondTicks = [long]-1
$script:BridgeLogLastTimeStr = $null
$script:BridgeLogLastPathDir = $null
$script:BridgeLogLastPathDateTicks = [long]-1
$script:BridgeLogLastLogPath = $null
$script:BridgeLogBatchActivePath = $null
$script:BridgeLogBatchActiveList = $null

<#
.SYNOPSIS
Begins a nested scoped log batch so synchronous bursts of log lines flush in one locked disk append.

.DESCRIPTION
Increments the module-scoped log batch depth counter. Nested calls remain balanced with Exit-BridgeLogBatch.

.OUTPUTS
None.
#>
function Enter-BridgeLogBatch {
    $script:BridgeLogBatchDepth++
}

<#
.SYNOPSIS
Drains queued log batch entries for one log path or all buffered paths.

.DESCRIPTION
Removes and returns pending log batch records from BridgeLogBatchByPath for a specific LogPath when supplied, or drains every buffered path when LogPath is empty, resetting the active path cache accordingly.

.PARAMETER LogPath
Optional resolved daily log path to drain individually; empty drains all buffered paths.

.OUTPUTS
[object[]]
#>
function Get-BridgeLogBatchPendingItem {
    [CmdletBinding()]
    [OutputType([object[]])]
    param (
        [Parameter()][AllowEmptyString()][string]$LogPath = ''
    )

    $pendingItems = [System.Collections.Generic.List[object]]::new()
    if (-not [string]::IsNullOrEmpty($LogPath)) {
        $singleEntries = $null
        if ($script:BridgeLogBatchByPath.TryGetValue($LogPath, [ref]$singleEntries)) {
            $pendingItems.Add(@{
                LogPath = $LogPath
                LogDir  = $script:BridgeLogBatchDirByPath[$LogPath]
                Line    = ($singleEntries.ToArray() -join [System.Environment]::NewLine)
            })
            $null = $script:BridgeLogBatchByPath.Remove($LogPath)
            $null = $script:BridgeLogBatchDirByPath.Remove($LogPath)
            if ($LogPath -ceq $script:BridgeLogBatchActivePath) {
                $script:BridgeLogBatchActivePath = $null
                $script:BridgeLogBatchActiveList = $null
            }
        }
        return $pendingItems.ToArray()
    }

    foreach ($entry in $script:BridgeLogBatchByPath.GetEnumerator()) {
        $pendingItems.Add(@{
            LogPath = $entry.Key
            LogDir  = $script:BridgeLogBatchDirByPath[$entry.Key]
            Line    = ($entry.Value.ToArray() -join [System.Environment]::NewLine)
        })
    }
    $script:BridgeLogBatchByPath.Clear()
    $script:BridgeLogBatchDirByPath.Clear()
    $script:BridgeLogBatchActivePath = $null
    $script:BridgeLogBatchActiveList = $null
    return $pendingItems.ToArray()
}

<#
.SYNOPSIS
Flushes any buffered log entries to their daily log files under Wait-BridgePathLock.

.DESCRIPTION
Drains one buffered daily log path or all in-memory log batch buffers and appends each file's queued lines in a single locked File.AppendAllText operation, emitting a warning instead of throwing if a flush fails.

.PARAMETER LogPath
Optional resolved daily log path to flush immediately while leaving other buffered paths queued.

.OUTPUTS
None.
#>
function Write-BridgeLogBatchFlush {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter()][AllowEmptyString()][string]$LogPath = ''
    )

    if ($script:BridgeLogBatchByPath.Count -eq 0) {
        return
    }

    $pendingItems = @(Get-BridgeLogBatchPendingItem -LogPath $LogPath)
    foreach ($item in $pendingItems) {
        $targetLogPath = $item.LogPath
        $logDir = $item.LogDir
        $joinedLine = $item.Line
        $lockKey = [System.IO.Path]::Combine($logDir, 'BridgeWatcher.log')
        $lockStream = $null
        $isNewDailyLog = $false
        $flushFailure = $null
        try {
            Initialize-BridgeLogDirectory -LogDirectory $logDir -ErrorAction Stop
            $lockStream = Wait-BridgePathLock -Prefix 'BridgeWatcherLog' -PathKey $lockKey -TimeoutSeconds 30
            $isNewDailyLog = -not [System.IO.File]::Exists($targetLogPath)
            Add-BridgeLogLine -Path $targetLogPath -Line $joinedLine -IsNewFile $isNewDailyLog -ErrorAction Stop
        } catch {
            $flushFailure = $_
        } finally {
            if ($null -ne $lockStream) {
                $lockStream.Dispose()
            }
        }
        if ($null -ne $flushFailure) {
            Write-Warning -Message "Failed to write to log file '$targetLogPath': $($flushFailure.Exception.Message)" -WarningAction Continue
        } elseif ($isNewDailyLog) {
            Remove-BridgeExpiredLogFile -LogDirectory $logDir
        }
    }
}

<#
.SYNOPSIS
Ends a nested scoped log batch and flushes buffered lines when the outermost scope closes.

.DESCRIPTION
Decrements the module-scoped log batch depth counter and invokes Write-BridgeLogBatchFlush once depth returns to zero.

.OUTPUTS
None.
#>
function Exit-BridgeLogBatch {
    if ($script:BridgeLogBatchDepth -gt 0) {
        $script:BridgeLogBatchDepth--
    }
    if ($script:BridgeLogBatchDepth -eq 0) {
        Write-BridgeLogBatchFlush
    }
}

<#
.SYNOPSIS
Computes and caches the uppercase SHA-256 hex digest for a lock key input.

.DESCRIPTION
Returns a cached SHA-256 hex digest for the lowercased lock input string, evicting the cache when it reaches 64 entries so memory stays bounded.

.PARAMETER InputKey
The logical lock key string to hash.

.OUTPUTS
[string]
#>
function Get-BridgeLockHashHex {
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$InputKey
    )

    $normalizedKey = $InputKey.ToLowerInvariant()
    $hashHex = $null
    if ($script:BridgeLockHashByInput.TryGetValue($normalizedKey, [ref]$hashHex)) {
        return $hashHex
    }

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashHex = ([System.BitConverter]::ToString($sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($normalizedKey))) -replace '-')
    } finally {
        $sha256.Dispose()
    }

    if ($script:BridgeLockHashByInput.Count -ge 64) {
        $script:BridgeLockHashByInput.Clear()
    }
    $script:BridgeLockHashByInput[$normalizedKey] = $hashHex
    return $hashHex
}

<#
.SYNOPSIS
Ensures the target log directory exists on disk.

.DESCRIPTION
Creates the specified directory tree via .NET Directory.CreateDirectory when it does not already exist.

.PARAMETER LogDirectory
The resolved filesystem path of the log directory.

.OUTPUTS
None.
#>
function Initialize-BridgeLogDirectory {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$LogDirectory
    )

    if (-not [System.IO.Directory]::Exists($LogDirectory)) {
        $null = [System.IO.Directory]::CreateDirectory($LogDirectory)
    }
}

<#
.SYNOPSIS
Appends a single log line to the daily log file with UTF-8 BOM on creation.

.DESCRIPTION
Writes one formatted log entry terminated by Environment.NewLine using UTF-8 with BOM when creating a new daily file and UTF-8 without BOM when appending to an existing file.

.PARAMETER Path
The resolved filesystem path of the daily log file.

.PARAMETER Line
The formatted log entry text to append.

.PARAMETER IsNewFile
Indicates whether the log file did not exist prior to this append.

.OUTPUTS
None.
#>
function Add-BridgeLogLine {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Line,
        [Parameter(Mandatory)][bool]$IsNewFile
    )

    $encoding = if ($IsNewFile) { $script:BridgeLogUtf8Bom } else { $script:BridgeLogUtf8NoBom }
    $payload = $encoding.GetBytes("$Line$([System.Environment]::NewLine)")
    $fs = [System.IO.File]::Open(
        $Path,
        [System.IO.FileMode]::Append,
        [System.IO.FileAccess]::Write,
        [System.IO.FileShare]::ReadWrite
    )
    try {
        if ($IsNewFile -and $fs.Length -eq 0) {
            $preamble = $script:BridgeLogUtf8Bom.GetPreamble()
            if ($preamble.Length -gt 0) {
                $fs.Write($preamble, 0, $preamble.Length)
            }
        }
        $fs.Write($payload, 0, $payload.Length)
    } finally {
        $fs.Dispose()
    }
}

<#
.SYNOPSIS
Resolves and caches the deterministic lock file path for a prefix and full target key.

.DESCRIPTION
Creates the target parent directory when missing so concurrent workers share one canonical lock path beside the target (caching the result in a bounded 64-entry map), falling back to the system temporary directory only if the parent directory cannot be created.

.PARAMETER Prefix
Short namespace prefix for the lock file name.

.PARAMETER FullKey
Normalized full filesystem path of the locked resource.

.PARAMETER LockCacheKey
Composite cache key combining Prefix and FullKey.
#>
function Resolve-BridgeLockFilePath {
    param (
        [string]$Prefix,
        [string]$FullKey,
        [string]$LockCacheKey
    )

    $parentDir = [System.IO.Path]::GetDirectoryName($FullKey)
    $leafName = [System.IO.Path]::GetFileName($FullKey)
    if ([string]::IsNullOrEmpty($parentDir) -or [string]::IsNullOrEmpty($leafName)) {
        throw [System.ArgumentException]::new("Cannot derive canonical lock path for '$FullKey'.", 'FullKey')
    }
    if (-not [System.IO.Directory]::Exists($parentDir)) {
        $null = [System.IO.Directory]::CreateDirectory($parentDir)
    }
    $resolvedTarget = [System.IO.DirectoryInfo]::new($parentDir).ResolveLinkTarget($true)
    if ($null -ne $resolvedTarget) {
        $parentDir = $resolvedTarget.FullName
    }
    $hashHex = Get-BridgeLockHashHex -InputKey $leafName
    $lockPath = [System.IO.Path]::Combine($parentDir, ".${Prefix}_$hashHex.lock")
    if ($script:BridgeLockPathByKey.Count -ge 64) {
        $script:BridgeLockPathByKey.Clear()
    }
    $script:BridgeLockPathByKey[$LockCacheKey] = @{ ParentDir = $parentDir; LockPath = $lockPath }
    return $lockPath
}

<#
.SYNOPSIS
Determines whether an IOException represents a permanent filesystem failure that should not be retried.

.DESCRIPTION
Returns true for PathTooLongException and disk-full, read-only, or invalid-path HResult values on Windows and Unix.

.PARAMETER Exception
The caught IOException instance.

.OUTPUTS
[bool]
#>
function Test-BridgePermanentLockException {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][System.IO.IOException]$Exception
    )

    if ($Exception -is [System.IO.PathTooLongException]) { return $true }
    return ($Exception.HResult -in @(-2147024784, -2147024857, 30, 28))
}

<#
.SYNOPSIS
Acquires an exclusive cross-process file lock for a logical target file path.

.DESCRIPTION
Places a deterministic SHA-256 lock file beside the target file (creating its parent directory when absent so concurrent workers share the same underlying lock inode regardless of temporary-directory settings, initialization ordering, or directory symlinks). Retries with jitter until an exclusive FileStream handle is obtained or the timeout elapses.

.PARAMETER Prefix
Short namespace prefix for the lock file name.

.PARAMETER PathKey
Logical target path used to derive the lock file location and hash.

.PARAMETER TimeoutSeconds
Maximum time in seconds to wait before throwing a TimeoutException.

.OUTPUTS
[System.IO.FileStream]
#>
function Wait-BridgePathLock {
    [CmdletBinding()]
    [OutputType([System.IO.FileStream])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Prefix,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PathKey,
        [Parameter()][ValidateRange(0.01, 3600)][double]$TimeoutSeconds = 30
    )

    $fullKey = [System.IO.Path]::GetFullPath($PathKey)
    $lockCacheKey = "$Prefix`0$fullKey"
    $cachedEntry = $null
    if ($script:BridgeLockPathByKey.TryGetValue($lockCacheKey, [ref]$cachedEntry) -and [System.IO.Directory]::Exists($cachedEntry.ParentDir)) {
        $lockPath = $cachedEntry.LockPath
    } else {
        $lockPath = Resolve-BridgeLockFilePath -Prefix $Prefix -FullKey $fullKey -LockCacheKey $lockCacheKey
    }
    $lockStream = $null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $timeoutMs = $TimeoutSeconds * 1000.0
    while ($null -eq $lockStream) {
        try {
            $lockStream = [System.IO.File]::Open(
                $lockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None
            )
        } catch [System.IO.IOException] {
            if (Test-BridgePermanentLockException -Exception $_.Exception) { throw }
            if ($sw.Elapsed.TotalMilliseconds -ge $timeoutMs) {
                throw [System.TimeoutException]::new("Timed out waiting for lock '$lockPath'.", $_.Exception)
            }
            if ($_.Exception -is [System.IO.DirectoryNotFoundException]) {
                $null = $script:BridgeLockPathByKey.Remove($lockCacheKey)
                $lockPath = Resolve-BridgeLockFilePath -Prefix $Prefix -FullKey $fullKey -LockCacheKey $lockCacheKey
            }
            Start-Sleep -Milliseconds (Get-Random -Minimum 10 -Maximum 40)
        }
    }
    return $lockStream
}
<#
.SYNOPSIS
Διαγράφει ημερήσια αρχεία καταγραφής BridgeWatcher παλαιότερα από το όριο διατήρησης.

.DESCRIPTION
Αναζητά αρχεία με πρότυπο BridgeWatcher-*.log στον φάκελο καταγραφής και διαγράφει
όσα έχουν LastWriteTime παλαιότερο από τον καθορισμένο αριθμό ημερών διατήρησης.

.PARAMETER LogDirectory
Ο φάκελος αποθήκευσης των αρχείων καταγραφής.

.PARAMETER RetentionDays
Ο αριθμός ημερών διατήρησης των αρχείων καταγραφής (προεπιλογή: 7).

.OUTPUTS
None.
#>
function Remove-BridgeExpiredLogFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Εσωτερική βοηθητική συνάρτηση αυτόματου καθαρισμού ληγμένων αρχείων καταγραφής.')]
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$LogDirectory,
        [Parameter()][ValidateRange(1, 3650)][int]$RetentionDays = 7
    )

    $cutoff = (Get-Date).AddDays(-$RetentionDays).Date
    $dateRegex = [regex]::new('^BridgeWatcher-(\d{4}-\d{2}-\d{2})\.log$', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $invariant = [System.Globalization.CultureInfo]::InvariantCulture
    Get-ChildItem -LiteralPath $LogDirectory -Filter 'BridgeWatcher-*.log' -File -ErrorAction SilentlyContinue |
        Where-Object -FilterScript {
            $m = $dateRegex.Match($_.Name)
            if (-not $m.Success) { return $false }
            $fileDate = [datetime]::MinValue
            if (-not [datetime]::TryParseExact($m.Groups[1].Value, 'yyyy-MM-dd', $invariant, [System.Globalization.DateTimeStyles]::None, [ref]$fileDate)) {
                return $false
            }
            return ($fileDate -lt $cutoff -and $_.LastWriteTime -lt $cutoff)
        } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

<#
.SYNOPSIS
Resolves a configured log directory path and caches rooted filesystem paths.

.DESCRIPTION
Translates RawLogDirectory via GetUnresolvedProviderPathFromPSPath and caches absolute filesystem paths (excluding PowerShell drives such as TestDrive) to avoid repeated provider resolution during poll bursts.

.PARAMETER RawLogDirectory
The raw LogDirectory string from configuration defaults.
#>
function Resolve-BridgeLogDirectory {
    param (
        [string]$RawLogDirectory
    )

    $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RawLogDirectory)
    $isWinRooted = $RawLogDirectory.Length -ge 3 -and $RawLogDirectory[1] -eq ':' -and ($RawLogDirectory[2] -eq '\' -or $RawLogDirectory[2] -eq '/')
    $isUnixRooted = (-not $IsWindows) -and $RawLogDirectory.Length -ge 1 -and $RawLogDirectory[0] -eq '/'
    if ($isWinRooted -or $isUnixRooted) {
        $script:BridgeLogLastRawDir = $RawLogDirectory
        $script:BridgeLogLastResolvedDir = $resolved
    }
    return $resolved
}

<#
.SYNOPSIS
Resolves and caches the formatted date, second timestamp, and daily log file path for Write-BridgeLog.

.DESCRIPTION
Refreshes the cached yyyy-MM-dd date string, HH:mm:ss time string, and combined daily log path only when the current second or target directory changes.

.PARAMETER Now
The current DateTime reading.

.PARAMETER SecondTicks
The DateTime ticks truncated to whole seconds.

.PARAMETER LogDirectory
The resolved filesystem directory for daily log files.
#>
function Resolve-BridgeLogPathCache {
    param (
        [datetime]$Now,
        [long]$SecondTicks,
        [string]$LogDirectory
    )

    $invariant = [System.Globalization.CultureInfo]::InvariantCulture
    $dateTicks = $Now.Date.Ticks
    if ($dateTicks -ne $script:BridgeLogLastDateTicks) {
        $script:BridgeLogLastDateStr = $Now.ToString('yyyy-MM-dd', $invariant)
        $script:BridgeLogLastDateTicks = $dateTicks
    }
    if ($SecondTicks -ne $script:BridgeLogLastSecondTicks) {
        $script:BridgeLogLastTimeStr = $Now.ToString('HH:mm:ss', $invariant)
        $script:BridgeLogLastSecondTicks = $SecondTicks
    }
    if ($dateTicks -ne $script:BridgeLogLastPathDateTicks -or $LogDirectory -cne $script:BridgeLogLastPathDir) {
        $script:BridgeLogLastLogPath = [System.IO.Path]::Combine($LogDirectory, "BridgeWatcher-$($script:BridgeLogLastDateStr).log")
        $script:BridgeLogLastPathDir = $LogDirectory
        $script:BridgeLogLastPathDateTicks = $dateTicks
    }
}

<#
.SYNOPSIS
Appends a log entry into the batch buffer dictionary for a daily log path and updates the active path cache.

.DESCRIPTION
Initializes the per-path list in BridgeLogBatchByPath on first encounter during a batch, caches it as the active batch target, and appends LogLine.

.PARAMETER LogPath
The resolved daily log file path.

.PARAMETER LogDirectory
The resolved log directory path.

.PARAMETER LogLine
The formatted log entry text to enqueue.
#>
function Add-BridgeLogBatchEntry {
    param (
        [string]$LogPath,
        [string]$LogDirectory,
        [string]$LogLine
    )

    $entries = $null
    if (-not $script:BridgeLogBatchByPath.TryGetValue($LogPath, [ref]$entries)) {
        $entries = [System.Collections.Generic.List[string]]::new()
        $script:BridgeLogBatchByPath[$LogPath] = $entries
        $script:BridgeLogBatchDirByPath[$LogPath] = $LogDirectory
    }
    $script:BridgeLogBatchActivePath = $LogPath
    $script:BridgeLogBatchActiveList = $entries
    $entries.Add($LogLine)
}

<#
.SYNOPSIS
Emits a formatted bridge log message to the matching PowerShell stream.

.DESCRIPTION
Dispatches Verbose, Debug, or Warning stream output for Write-BridgeLog while inheriting the caller's stream preferences.

.PARAMETER Stage
The operation stage label.

.PARAMETER Message
The sanitized single-line log message.

.PARAMETER Level
The PowerShell stream level (Verbose, Debug, or Warning).
#>
function Write-BridgeLogStream {
    param (
        [string]$Stage,
        [string]$Message,
        [string]$Level
    )

    $output = "[Bridge:$Stage] $Message"
    switch ($Level) {
        'Verbose' { Write-Verbose -Message $output }
        'Debug' { Write-Debug -Message $output }
        'Warning' { Write-Warning -Message $output }
    }
}

<#
.SYNOPSIS
Appends a single log line directly to disk under Wait-BridgePathLock and prunes expired logs on daily rollover.

.DESCRIPTION
Handles unbatched Write-BridgeLog disk persistence, propagating I/O failures as terminating errors via the caller's PSCmdlet after emitting a warning.

.PARAMETER LogDirectory
The resolved filesystem path of the log directory.

.PARAMETER LogPath
The resolved filesystem path of the daily log file.

.PARAMETER LogLine
The formatted log entry text to append.

.PARAMETER Cmdlet
The calling PSCmdlet used to emit terminating errors on write failure.
#>
function Write-BridgeLogEntryToDisk {
    param (
        [string]$LogDirectory,
        [string]$LogPath,
        [string]$LogLine,
        [System.Management.Automation.PSCmdlet]$Cmdlet
    )

    $lockKey = [System.IO.Path]::Combine($LogDirectory, 'BridgeWatcher.log')
    $lockStream = $null
    $isNewDailyLog = $false
    try {
        Initialize-BridgeLogDirectory -LogDirectory $LogDirectory -ErrorAction Stop
        $lockStream = Wait-BridgePathLock -Prefix 'BridgeWatcherLog' -PathKey $lockKey -TimeoutSeconds 30
        $isNewDailyLog = -not [System.IO.File]::Exists($LogPath)
        Add-BridgeLogLine -Path $LogPath -Line $LogLine -IsNewFile $isNewDailyLog -ErrorAction Stop
    }
    catch {
        Write-Warning -Message "Failed to write to log file '$LogPath': $($_.Exception.Message)"
        $Cmdlet.ThrowTerminatingError($_)
    }
    finally {
        if ($null -ne $lockStream) {
            $lockStream.Dispose()
        }
    }

    if ($isNewDailyLog) {
        Remove-BridgeExpiredLogFile -LogDirectory $LogDirectory
    }
}

<#
.SYNOPSIS
Sanitizes control characters, ANSI escape sequences, BiDi overrides, and line breaks in log text.

.DESCRIPTION
Strips ANSI/BiDi/control sequences, flattens line breaks to single spaces, and truncates messages above 8,192 characters.

.PARAMETER Message
The raw log message string.

.OUTPUTS
[string]
#>
function Format-BridgeSanitizedLogText {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Message
    )

    if ($Message -match '[\r\n\x1b\u0085\u2028\u2029\u202A-\u202E\u2066-\u2069]') {
        $Message = $Message -replace '\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)', ''
        $Message = $Message -replace '\r\n|[\r\n\u0085\u2028\u2029]', ' '
        $Message = $Message -replace '[\x00-\x1f\u202A-\u202E\u2066-\u2069]', ''
    }
    if ($Message.Length -gt 8192) {
        return $Message.Substring(0, 8189) + '...'
    }
    return $Message
}

<#
.SYNOPSIS
Καταγράφει μηνύματα λειτουργίας του συστήματος.

.DESCRIPTION
Η Write-BridgeLog γράφει μηνύματα με κατάλληλη κατηγοριοποίηση
(Verbose, Debug, Warning) και αποθηκεύει σε ημερήσια αρχεία καταγραφής.

.PARAMETER Stage
The operation stage (Ανάλυση, Απόφαση, Ειδοποίηση, Σφάλμα).

.PARAMETER Message
Το μήνυμα που θα καταγραφεί.

.PARAMETER Level
Το επίπεδο λογιστικού μηνύματος (Verbose, Debug, Warning).

.PARAMETER Configuration
Το configuration object που περιέχει τις ρυθμίσεις.

.OUTPUTS
None.

.EXAMPLE
Write-BridgeLog -Stage 'Ανάλυση' -Message 'Έλεγχος OCR...' -Level 'Verbose'

.NOTES
Δημιουργεί log directory αν δεν υπάρχει και καταγράφει ημερήσια αρχεία.
#>
function Write-BridgeLog {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][ValidateSet('Ανάλυση', 'Απόφαση', 'Ειδοποίηση', 'Σφάλμα')]
        [string]$Stage,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Message,
        [Parameter()][ValidateSet('Verbose', 'Debug', 'Warning')]
        [string]$Level = 'Verbose',
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )

    $Message = Format-BridgeSanitizedLogText -Message $Message
    $isBatched = $script:BridgeLogBatchDepth -gt 0
    $rawLogDir = $Configuration.Defaults.LogDirectory
    $logDir = if ($rawLogDir -ceq $script:BridgeLogLastRawDir) { $script:BridgeLogLastResolvedDir } else { Resolve-BridgeLogDirectory -RawLogDirectory $rawLogDir }
    $now = if ($isBatched) { [DateTime]::Now } else { Get-Date }
    $secTicks = $now.Ticks - ($now.Ticks % 10000000L)
    if ($secTicks -ne $script:BridgeLogLastSecondTicks -or $logDir -cne $script:BridgeLogLastPathDir) {
        Resolve-BridgeLogPathCache -Now $now -SecondTicks $secTicks -LogDirectory $logDir
    }

    $logPath = $script:BridgeLogLastLogPath
    $logLine = "[$($script:BridgeLogLastTimeStr)] [$Stage] $Message"
    if (-not $isBatched) {
        Write-BridgeLogEntryToDisk -LogDirectory $logDir -LogPath $logPath -LogLine $logLine -Cmdlet $PSCmdlet
    } else {
        if ($logPath -ceq $script:BridgeLogBatchActivePath) {
            $script:BridgeLogBatchActiveList.Add($logLine)
        } else {
            Add-BridgeLogBatchEntry -LogPath $logPath -LogDirectory $logDir -LogLine $logLine
        }
        if ($Level -eq 'Warning') { Write-BridgeLogBatchFlush -LogPath $logPath }
    }

    $streamPrefByLevel = @{
        Verbose = $VerbosePreference
        Debug   = $DebugPreference
        Warning = 'Continue'
    }
    if ((-not $isBatched) -or ($streamPrefByLevel[$Level] -ne 'SilentlyContinue')) {
        Write-BridgeLogStream -Stage $Stage -Message $Message -Level $Level
    }
}

<#
.SYNOPSIS
Writes a bridge log entry and converts log file write failures into a warning.

.DESCRIPTION
Calls Write-BridgeLog with ErrorAction Stop and emits a warning instead of throwing when appending to the log file fails, preserving fallback and post-commit paths.

.PARAMETER Stage
The operation stage (Ανάλυση, Απόφαση, Ειδοποίηση, Σφάλμα).

.PARAMETER Message
The log message to write.

.PARAMETER Level
The log level (Verbose, Debug, Warning).

.PARAMETER Configuration
The BridgeWatcher configuration object.

.PARAMETER WarningPrefix
Prefix prepended to the warning message if writing the log file fails.
#>
function Write-BridgeLogSafe {
    param (
        [string]$Stage,
        [string]$Message,
        [string]$Level = 'Verbose',
        [PSCustomObject]$Configuration,
        [string]$WarningPrefix = 'Log write failed'
    )

    $appendFailure = $null
    try {
        Write-BridgeLog -Stage $Stage -Message $Message -Level $Level -Configuration $Configuration -ErrorAction Stop
    } catch {
        $appendFailure = $_
    }
    if ($null -ne $appendFailure) {
        Write-Warning -Message "${WarningPrefix}: $($appendFailure.Exception.Message)" -WarningAction Continue
    }
}



