$script:BridgeJsonUtf8NoBom = [System.Text.UTF8Encoding]::new($false)
$script:PendingClearedByLastExport = $null

<#
.SYNOPSIS
Writes serialized JSON text to a staged temporary file using UTF-8 without BOM.

.DESCRIPTION
Persists staged JSON content via System.IO.File.WriteAllText to avoid provider cmdlet overhead during atomic snapshot writes.

.PARAMETER Path
The resolved filesystem path of the staged temporary file.

.PARAMETER Content
The serialized JSON string to write.
#>
function Write-BridgeTempFile {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$Content
    )
    $bytes = $script:BridgeJsonUtf8NoBom.GetBytes([string]$Content)
    $stream = $null
    try {
        $stream = [System.IO.FileStream]::new(
            $Path,
            [System.IO.FileMode]::Create,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None
        )
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    } finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }
}

<#
.SYNOPSIS
Ensures the parent directory of an export path exists and returns a structured failure object if creation fails.

.DESCRIPTION
Splits the parent directory of Path, creates it via New-Item when missing on disk, and returns a DIRECTORY_NOT_EXISTS result after logging a warning if directory creation fails.

.PARAMETER Path
The target JSON export file path.

.PARAMETER DirectoryNotExistsMessage
The localized error prefix from configuration.

.PARAMETER ErrorStage
The error logging stage label from configuration.

.PARAMETER Configuration
The BridgeWatcher configuration object.
#>
function Initialize-BridgeExportDirectory {
    param (
        [string]$Path,
        [string]$DirectoryNotExistsMessage,
        [string]$ErrorStage,
        [PSCustomObject]$Configuration
    )

    $parentDir = Split-Path -Parent -Path $Path
    if ([string]::IsNullOrWhiteSpace($parentDir)) {
        return $null
    }
    $resolvedParentDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($parentDir)
    if ([System.IO.Directory]::Exists($resolvedParentDir)) {
        return $null
    }
    try {
        $null = New-Item -ItemType Directory -Force -Path $parentDir -ErrorAction Stop
        return $null
    } catch {
        $errorMessage = "$DirectoryNotExistsMessage ($parentDir): $($_.Exception.Message)"
        Write-BridgeExportLogSafe -Stage $ErrorStage -Message $errorMessage -Level 'Warning' -Configuration $Configuration
        return [PSCustomObject]@{
            Success      = $false
            Data         = $null
            ErrorMessage = $errorMessage
            ErrorCode    = 'DIRECTORY_NOT_EXISTS'
            Timestamp    = ([DateTime]::Now.ToString('o'))
        }
    }
}

<#
.SYNOPSIS
Υπολογίζει το ενεργό βάθος σειριοποίησης JSON από τις παραμέτρους και τις ρυθμίσεις.

.DESCRIPTION
Χρησιμοποιεί το ρητό βάθος JSON όταν δίνεται, αλλιώς διαβάζει την προεπιλογή από τη διαμόρφωση.

.PARAMETER JsonDepth
Ρητό βάθος σειριοποίησης JSON, όταν δίνεται.

.PARAMETER Configuration
Η διαμόρφωση που παρέχει το προεπιλεγμένο βάθος JSON.
#>
function Get-BridgeExportJsonDepth {
    param (
        [Parameter()][int]$JsonDepth,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )
    $configJsonDepthProp = $Configuration.Defaults.PSObject.Properties['JsonDepth']
    $configJsonDepth = if ($null -ne $configJsonDepthProp) { $configJsonDepthProp.Value } else { 0 }
    $resolved = 10
    if ($JsonDepth -gt 0) {
        $resolved = $JsonDepth
    } elseif ($configJsonDepth -gt 0) {
        $resolved = [int]$configJsonDepth
    }
    return [Math]::Max(2, $resolved)
}

<#
.SYNOPSIS
Replaces an existing snapshot file atomically with a staged temporary file and backup path.

.DESCRIPTION
Wraps System.IO.File.Replace so atomic file replacement can be exercised and fault-injected in unit tests.

.PARAMETER SourcePath
The staged temporary file containing the new JSON payload.

.PARAMETER DestinationPath
The existing snapshot file path to replace.

.PARAMETER BackupPath
The unique backup file path created beside the destination during replacement.
#>
function Invoke-BridgeFileReplace {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SourcePath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$BackupPath
    )
    $legacyEnv = [System.Environment]::GetEnvironmentVariable('IsLegacyPowerShell')
    $isLegacy = if ($null -ne $legacyEnv) { $legacyEnv -eq 'true' } else { $PSVersionTable.PSVersion.Major -lt 7 }
    if ($isLegacy) {
        [System.IO.File]::Replace($SourcePath, $DestinationPath, $BackupPath)
    } else {
        [System.IO.File]::Move($SourcePath, $DestinationPath, $true)
    }
}

<#
.SYNOPSIS
Cleans up staged temporary and backup files after an atomic snapshot write attempt.

.DESCRIPTION
Removes any leftover temp file, deletes the backup file after a committed replacement, or restores the backup if replacement failed and the destination is missing.

.PARAMETER TmpPath
Staged temporary file path.

.PARAMETER BackupPath
Backup file path created by File.Replace.

.PARAMETER Destination
Resolved target snapshot path.

.PARAMETER Replaced
Whether the atomic replacement committed successfully.
#>
function Complete-BridgeAtomicWriteCleanup {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$TmpPath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$BackupPath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Destination,
        [Parameter(Mandatory)][bool]$Replaced
    )

    if ([System.IO.File]::Exists($TmpPath)) {
        Remove-Item -LiteralPath $TmpPath -Force -ErrorAction SilentlyContinue
    }
    if ($Replaced -and [System.IO.File]::Exists($BackupPath)) {
        $backupCleanupError = $null
        try {
            [System.IO.File]::Delete($BackupPath)
        } catch {
            $backupCleanupError = $_
        }
        if ($null -ne $backupCleanupError) {
            Write-Warning -Message "Failed to delete committed snapshot backup '$BackupPath': $($backupCleanupError.Exception.Message)" -WarningAction Continue
        }
    } elseif (-not $Replaced -and [System.IO.File]::Exists($BackupPath) -and -not [System.IO.File]::Exists($Destination)) {
        $restoreFailure = $null
        try {
            Move-Item -LiteralPath $BackupPath -Destination $Destination -ErrorAction Stop
        } catch {
            $restoreFailure = $_
        }
        if ($null -ne $restoreFailure) {
            Write-Warning -Message "Failed to restore snapshot backup '$BackupPath' to '$Destination': $($restoreFailure.Exception.Message)"
        }
    }
}

<#
.SYNOPSIS
Returns the native POSIX library name, O_DIRECTORY flag, and P/Invoke type name for directory fsync.

.DESCRIPTION
Selects libSystem.dylib with Darwin O_DIRECTORY (0x100000) on macOS, and libc with architecture-specific Linux O_DIRECTORY (0x4000 on ARM/ARM64, 0x10000 on x86/x64) on Linux.

.PARAMETER IsMacOSPlatform
Indicates whether the target platform is macOS.

.PARAMETER Architecture
Processor architecture used to choose the Linux O_DIRECTORY flag value.

.OUTPUTS
[hashtable]
#>
function Get-BridgePosixDirectorySyncSpec {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter()][bool]$IsMacOSPlatform = [bool]$IsMacOS,
        [Parameter()][System.Runtime.InteropServices.Architecture]$Architecture = [System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture
    )
    if ($IsMacOSPlatform) {
        return @{
            LibraryName = 'libSystem.dylib'
            OpenFlags   = 0x100000
            TypeName    = 'BridgeWatcherNative.PosixDirSyncDarwin'
        }
    }
    $linuxFlags = if ($Architecture -in @([System.Runtime.InteropServices.Architecture]::Arm, [System.Runtime.InteropServices.Architecture]::Arm64)) {
        0x4000
    } else {
        0x10000
    }
    return @{
        LibraryName = 'libc'
        OpenFlags   = $linuxFlags
        TypeName    = 'BridgeWatcherNative.PosixDirSyncLinux'
    }
}

<#
.SYNOPSIS
Loads or retrieves the cached P/Invoke type providing POSIX open, fsync, and close calls.

.DESCRIPTION
Compiles a minimal DllImport member definition using Add-Type -MemberDefinition when the named type is not yet loaded in the current AppDomain.

.PARAMETER LibraryName
Native shared library name (libc on Linux, libSystem.dylib on macOS).

.PARAMETER TypeName
Fully qualified namespace.type name for the generated P/Invoke host type.

.OUTPUTS
[type]
#>
function Get-BridgePosixDirSyncType {
    [CmdletBinding()]
    [OutputType([type])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$LibraryName,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$TypeName
    )
    $existing = $TypeName -as [type]
    if ($null -ne $existing) {
        return [type]$existing
    }
    $dotIdx = $TypeName.LastIndexOf('.')
    $ns = $TypeName.Substring(0, $dotIdx)
    $name = $TypeName.Substring($dotIdx + 1)
    $memberDef = @"
[System.Runtime.InteropServices.DllImport("$LibraryName", EntryPoint = "open", SetLastError = true, CharSet = System.Runtime.InteropServices.CharSet.Ansi)]
public static extern int OpenDir(string pathname, int flags);
[System.Runtime.InteropServices.DllImport("$LibraryName", EntryPoint = "fsync", SetLastError = true)]
public static extern int FsyncDir(int fd);
[System.Runtime.InteropServices.DllImport("$LibraryName", EntryPoint = "close", SetLastError = true)]
public static extern int CloseDir(int fd);
"@
    return [type](Add-Type -MemberDefinition $memberDef -Name $name -Namespace $ns -PassThru -ErrorAction Stop)
}

<#
.SYNOPSIS
Opens a POSIX directory descriptor, calls fsync on it, and closes the descriptor.

.DESCRIPTION
Invokes OpenDir, FsyncDir, and CloseDir on SyncType and throws IOException carrying the native errno value if opening or syncing fails.

.PARAMETER SyncType
Type exposing static OpenDir, FsyncDir, and CloseDir methods.

.PARAMETER DirectoryPath
Full filesystem path of the directory to synchronize.

.PARAMETER OpenFlags
Platform-specific open(2) flags including O_RDONLY and O_DIRECTORY.
#>
function Invoke-BridgePosixDirectorySync {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][type]$SyncType,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DirectoryPath,
        [Parameter(Mandatory)][int]$OpenFlags
    )
    $fd = $SyncType::OpenDir($DirectoryPath, $OpenFlags)
    if ($fd -lt 0) {
        $openErrno = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw [System.IO.IOException]::new("Failed to open directory '$DirectoryPath' for fsync (errno=$openErrno).")
    }
    try {
        $syncRc = $SyncType::FsyncDir($fd)
        if ($syncRc -ne 0) {
            $syncErrno = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
            throw [System.IO.IOException]::new("Failed to fsync directory '$DirectoryPath' (errno=$syncErrno).")
        }
    } finally {
        $null = $SyncType::CloseDir($fd)
    }
}

<#
.SYNOPSIS
Flushes the parent directory entry of a renamed file on POSIX platforms.

.DESCRIPTION
Returns immediately on Windows (where FlushFileBuffers covers file durability) and on Linux/macOS opens and fsyncs the parent directory so atomic rename metadata survives power loss.

.PARAMETER Path
Full path of the target file whose parent directory must be synchronized.

.PARAMETER IsWindowsPlatform
Optional override indicating whether the current platform is Windows.
#>
function Sync-BridgeParentDirectory {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path,
        [Parameter()][bool]$IsWindowsPlatform = ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
    )
    if ($IsWindowsPlatform) {
        return
    }
    $parentDir = [System.IO.Path]::GetDirectoryName($Path)
    if ([string]::IsNullOrEmpty($parentDir)) {
        return
    }
    $spec = Get-BridgePosixDirectorySyncSpec
    $syncType = Get-BridgePosixDirSyncType -LibraryName $spec.LibraryName -TypeName $spec.TypeName
    Invoke-BridgePosixDirectorySync -SyncType $syncType -DirectoryPath $parentDir -OpenFlags $spec.OpenFlags
}

<#
.SYNOPSIS
Εγγράφει περιεχόμενο JSON ατομικά μέσω προσωρινού αρχείου.

.DESCRIPTION
Γράφει το JSON σε προσωρινό αρχείο δίπλα στον προορισμό πριν το δημοσιεύσει με μετακίνηση. Καθαρίζει το προσωρινό αρχείο μετά την προσπάθεια.

.PARAMETER Path
Η διαδρομή του τελικού αρχείου JSON.

.PARAMETER JsonContent
Το σειριοποιημένο περιεχόμενο που θα γραφτεί στο αρχείο.
#>
function Write-BridgeAtomicJson {
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path,
        [Parameter()][AllowNull()][object]$JsonContent
    )
    $destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if ([System.IO.Directory]::Exists($destination)) {
        throw [System.IO.IOException]::new("Snapshot destination '$Path' is an existing directory.")
    }
    $nonce = [guid]::NewGuid().ToString('N')
    $tmpPath = "$destination.$nonce.tmp"
    $backupPath = "$destination.$nonce.bak"
    $replaced = $false
    try {
        Write-BridgeTempFile -Path $tmpPath -Content ([string]$JsonContent) -ErrorAction Stop
        if ([System.IO.File]::Exists($destination)) {
            Invoke-BridgeFileReplace -SourcePath $tmpPath -DestinationPath $destination -BackupPath $backupPath
            $replaced = $true
        } else {
            [System.IO.File]::Move($tmpPath, $destination, $true)
            $replaced = $true
        }
        Sync-BridgeParentDirectory -Path $destination
    } finally {
        Complete-BridgeAtomicWriteCleanup -TmpPath $tmpPath -BackupPath $backupPath -Destination $destination -Replaced $replaced
    }
}

<#
.SYNOPSIS
Calculates the number of records exported in a JSON snapshot payload.

.DESCRIPTION
Returns 0 when no items were buffered, 1 for a single string or dictionary object, and the element count for arrays or other objects.

.PARAMETER DataToExport
The payload object passed to ConvertTo-Json.

.PARAMETER BufferedCount
The number of non-empty items collected during pipeline processing.
#>
function Get-BridgeExportRecordCount {
    param (
        [object]$DataToExport,
        [int]$BufferedCount
    )
    if ($BufferedCount -eq 0) {
        return 0
    }
    if ($DataToExport -is [System.Collections.IDictionary] -or $DataToExport -is [string]) {
        return 1
    }
    return @($DataToExport).Count
}

<#
.SYNOPSIS
Writes an export log message without aborting snapshot persistence or structured error returns.

.DESCRIPTION
Calls Write-BridgeLogSafe so export callers receive the export outcome even if writing the log file fails.

.PARAMETER Stage
The logging stage name.

.PARAMETER Message
The log message to write.

.PARAMETER Level
The logging level to use.

.PARAMETER Configuration
The BridgeWatcher configuration object.
#>
function Write-BridgeExportLogSafe {
    param (
        [string]$Stage,
        [string]$Message,
        [string]$Level = 'Verbose',
        [PSCustomObject]$Configuration
    )
    $appendFailure = $null
    try {
        Write-BridgeLog -Stage $Stage -Message $Message -Level $Level -Configuration $Configuration -ErrorAction Stop
    } catch {
        $appendFailure = $_
    }
    if ($null -ne $appendFailure) {
        Write-Warning -Message "Export log write failed: $($appendFailure.Exception.Message)" -WarningAction Continue
    }
}

<#
.SYNOPSIS
Εξάγει την κατάσταση γέφυρας σε αρχείο JSON.

.DESCRIPTION
Η Export-BridgeStatusJson αποθηκεύει δεδομένα κατάστασης γέφυρας σε μορφή JSON
σε καθορισμένη διαδρομή.

.PARAMETER Data
Το αντικείμενο ή η λίστα αντικειμένων που θα εξαχθεί.

.PARAMETER Path
Η πλήρης διαδρομή του αρχείου εξόδου.

.PARAMETER JsonDepth
Το βάθος σειριοποίησης (serialization) του JSON.

.PARAMETER Configuration
Το αντικείμενο διαμόρφωσης που περιέχει τις ρυθμίσεις.

.OUTPUTS
[PSCustomObject] - Αντικείμενο αποτελέσματος.
#>
function Export-BridgeStatusJson {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory, ValueFromPipeline)]
        [object]$Data,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [Parameter()]
        [int]$JsonDepth,

        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )

    begin {
        $items = [System.Collections.Generic.List[object]]::new()
        $resolvedDepth = Get-BridgeExportJsonDepth -JsonDepth $JsonDepth -Configuration $Configuration

        $successMessage = $Configuration.ExportMessages.Success
        $failedMessage = $Configuration.ExportMessages.Failed
        $directoryNotExistsMessage = $Configuration.ExportMessages.DirectoryNotExists
        $analysisStage = $Configuration.LoggingConfig.InfoStage
        $errorStage = $Configuration.LoggingConfig.ErrorStage
    }

    process {
        $isEmptyCollection = ($Data -is [System.Collections.ICollection]) -and ($Data -isnot [System.Collections.IDictionary]) -and ($Data -isnot [string]) -and ($Data.Count -eq 0)
        if ($null -ne $Data -and -not $isEmptyCollection) {
            $items.Add($Data)
        }
    }

    end {
        try {
            $dataToExport = if ($items.Count -eq 1) { $items[0] } else { $items.ToArray() }

            if (-not $PSCmdlet.ShouldProcess($Path, "Create JSON export")) {
                return [PSCustomObject]@{
                    Success      = $false
                    Skipped      = $true
                    Data         = @{ ExportedPath = $Path; RecordCount = 0 }
                    ErrorMessage = 'Skipped by ShouldProcess (-WhatIf or declined -Confirm).'
                    ErrorCode    = 'SKIPPED_SHOULD_PROCESS'
                    Timestamp    = ([DateTime]::Now.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture))
                }
            }
            $dirFailure = Initialize-BridgeExportDirectory -Path $Path -DirectoryNotExistsMessage $directoryNotExistsMessage -ErrorStage $errorStage -Configuration $Configuration
            if ($null -ne $dirFailure) {
                return $dirFailure
            }

            $json = ConvertTo-Json -InputObject $dataToExport -Depth $resolvedDepth -Compress
            Write-BridgeAtomicJson -Path $Path -JsonContent $json
            if ($null -ne $ExecutionContext.InvokeCommand.GetCommand('Clear-BridgePendingSnapshot', [System.Management.Automation.CommandTypes]::Function)) {
                $resolvedPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
                Clear-BridgePendingSnapshot -ResolvedSnapshot $resolvedPath -Configuration $Configuration
                $script:PendingClearedByLastExport = $resolvedPath
            }

            $writeBridgeLogSplat = @{
                Stage   = $analysisStage
                Message = "$successMessage`: $Path"
            }
            Write-BridgeExportLogSafe @writeBridgeLogSplat -Configuration $Configuration

            $recordCount = Get-BridgeExportRecordCount -DataToExport $dataToExport -BufferedCount $items.Count
            return [PSCustomObject]@{
                Success      = $true
                Data         = @{ ExportedPath = $Path; RecordCount = $recordCount }
                ErrorMessage = ''
                ErrorCode    = ''
                Timestamp    = ([DateTime]::Now.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture))
            }
        }
        catch {
            $errorMessage = "$failedMessage`: $($_.Exception.Message)"
            $writeBridgeLogSplat = @{
                Stage   = $errorStage
                Message = $errorMessage
                Level   = 'Warning'
            }
            Write-BridgeExportLogSafe @writeBridgeLogSplat -Configuration $Configuration

            return [PSCustomObject]@{
                Success      = $false
                Data         = $null
                ErrorMessage = $errorMessage
                ErrorCode    = 'JSON_EXPORT_FAILURE'
                Exception    = $_.Exception
                Timestamp    = ([DateTime]::Now.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture))
            }
        }
    }
}
