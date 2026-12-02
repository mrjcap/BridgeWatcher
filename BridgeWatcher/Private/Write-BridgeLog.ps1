<#
.SYNOPSIS
Acquires an exclusive cross-process file lock for a logical target file path.

.DESCRIPTION
Places a deterministic SHA-256 lock file beside the target file when its parent directory exists so workers share the same underlying lock inode regardless of temporary-directory settings or directory symlinks, falling back to the system temporary directory only when the parent directory does not yet exist. Retries with jitter until an exclusive FileStream handle is obtained or the timeout elapses.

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
    $parentDir = [System.IO.Path]::GetDirectoryName($fullKey)
    $leafName = [System.IO.Path]::GetFileName($fullKey)
    $useParentDir = -not [string]::IsNullOrEmpty($parentDir) -and -not [string]::IsNullOrEmpty($leafName) -and [System.IO.Directory]::Exists($parentDir)
    $lockDir = if ($useParentDir) { $parentDir } else { [System.IO.Path]::GetTempPath() }
    $hashInput = if ($useParentDir) { $leafName } else { $fullKey }

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashHex = ([System.BitConverter]::ToString($sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($hashInput.ToLowerInvariant()))) -replace '-')
    } finally {
        $sha256.Dispose()
    }

    $lockPath = Join-Path -Path $lockDir -ChildPath ".${Prefix}_$hashHex.lock"
    $lockStream = $null
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ($null -eq $lockStream) {
        try {
            $lockStream = [System.IO.File]::Open(
                $lockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None
            )
        } catch [System.IO.IOException] {
            $lastError = $_
            if ([DateTime]::UtcNow -ge $deadline) {
                throw [System.TimeoutException]::new("Timed out waiting for lock '$lockPath'.", $lastError.Exception)
            }
            $delayMs = Get-Random -Minimum 10 -Maximum 40
            Start-Sleep -Milliseconds $delayMs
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

    $cutoff = (Get-Date).AddDays(-$RetentionDays)
    Get-ChildItem -LiteralPath $LogDirectory -Filter 'BridgeWatcher-*.log' -File -ErrorAction SilentlyContinue |
        Where-Object -FilterScript { $_.LastWriteTime -lt $cutoff } |
        Remove-Item -Force -ErrorAction SilentlyContinue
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

    $Message = $Message -replace "`r`n", " " -replace "`n", " " -replace "`r", " "
    $prefix = "[Bridge:$Stage]"
    $output = "$prefix $Message"
    switch ($Level) {
        'Verbose' { Write-Verbose -Message $output }
        'Debug' { Write-Debug -Message $output }
        'Warning' { Write-Warning -Message $output }
    }
    $logDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Configuration.Defaults.LogDirectory)
    $now = Get-Date
    $dateStr = $now.ToString('yyyy-MM-dd')
    $timeStr = $now.ToString('HH:mm:ss')

    $joinPathSplat = @{
        Path      = $logDir
        ChildPath = "BridgeWatcher-$dateStr.log"
    }
    $logPath = Join-Path @joinPathSplat
    $logLine = "[$timeStr] [$Stage] $Message"

    $lockStream = $null
    try {
        $lockStream = Wait-BridgePathLock -Prefix 'BridgeWatcherLog' -PathKey $logPath -TimeoutSeconds 30
        if (-not (Test-Path -LiteralPath $logDir)) {
            $newItemSplat = @{
                Path        = $logDir
                ItemType    = 'Directory'
                Force       = $true
                ErrorAction = 'Stop'
            }
            [void](New-Item @newItemSplat)
        }
        $isNewDailyLog = -not (Test-Path -LiteralPath $logPath)
        $isLegacy = $null -ne $env:IsLegacyPowerShell
        $isLegacyPowerShell = if ($isLegacy) { $env:IsLegacyPowerShell -eq 'true' } else { $PSVersionTable.PSVersion.Major -lt 6 }
        $encodingVal = if ($isLegacyPowerShell) { 'utf8' } else { 'utf8BOM' }
        $addContentSplat = @{
            LiteralPath = $logPath
            Value       = $logLine
            Encoding    = $encodingVal
            ErrorAction = 'Stop'
        }
        Add-Content @addContentSplat
    }
    catch {
        Write-Warning -Message "Failed to write to log file '$logPath': $($_.Exception.Message)"
        $PSCmdlet.ThrowTerminatingError($_)
    }
    finally {
        if ($null -ne $lockStream) {
            $lockStream.Dispose()
        }
    }

    if ($isNewDailyLog) {
        Remove-BridgeExpiredLogFile -LogDirectory $logDir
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
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][ValidateSet('Ανάλυση', 'Απόφαση', 'Ειδοποίηση', 'Σφάλμα')]
        [string]$Stage,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Message,
        [Parameter()][ValidateSet('Verbose', 'Debug', 'Warning')]
        [string]$Level = 'Verbose',
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration,
        [Parameter()][ValidateNotNullOrEmpty()][string]$WarningPrefix = 'Log write failed'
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



