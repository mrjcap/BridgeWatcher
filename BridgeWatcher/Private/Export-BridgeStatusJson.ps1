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
Atomically moves a staged temporary file into DestinationPath without delete-then-move windows.

.DESCRIPTION
Uses single-syscall System.IO.File.Move with overwrite on PowerShell 7+, and uses System.IO.File.Replace (or non-overwriting Move when absent) on legacy PowerShell.

.PARAMETER SourcePath
The staged temporary file path to commit.

.PARAMETER DestinationPath
The target destination path to create or atomically replace.
#>
function Move-BridgeFileAtomic {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SourcePath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath
    )
    $legacyEnv = [System.Environment]::GetEnvironmentVariable('IsLegacyPowerShell')
    $isLegacy = if ($null -ne $legacyEnv) { $legacyEnv -eq 'true' } else { $PSVersionTable.PSVersion.Major -lt 7 }
    if (-not $isLegacy) {
        [System.IO.File]::Move($SourcePath, $DestinationPath, $true)
        return
    }
    if ([System.IO.File]::Exists($DestinationPath)) {
        $backupPath = "$DestinationPath.$([guid]::NewGuid().ToString('N')).bak"
        $replaced = $false
        try {
            [System.IO.File]::Replace($SourcePath, $DestinationPath, $backupPath)
            $replaced = $true
        } finally {
            if ($replaced -and [System.IO.File]::Exists($backupPath)) {
                Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
            }
        }
        return
    }
    [System.IO.File]::Move($SourcePath, $DestinationPath)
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
            Move-BridgeFileAtomic -SourcePath $tmpPath -DestinationPath $destination
        }
    }
    finally {
        if ([System.IO.File]::Exists($tmpPath)) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
        if ($replaced -and [System.IO.File]::Exists($backupPath)) {
            Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
        } elseif (-not $replaced -and [System.IO.File]::Exists($backupPath) -and -not [System.IO.File]::Exists($destination)) {
            $restoreFailure = $null
            try {
                Move-Item -LiteralPath $backupPath -Destination $destination -ErrorAction Stop
            } catch {
                $restoreFailure = $_
            }
            if ($null -ne $restoreFailure) {
                Write-Warning -Message "Failed to restore snapshot backup '$backupPath' to '$destination': $($restoreFailure.Exception.Message)" -WarningAction Continue
            }
        }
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
Appends a pipeline or parameter data item to the export buffer without StrictMode failures on non-ICollection enumerables.

.DESCRIPTION
Preserves dictionaries (including empty hashtables) and strings as single items, skips empty ICollection inputs, and materializes non-ICollection IEnumerable streams before buffering.

.PARAMETER Items
The mutable list collecting export items.

.PARAMETER Data
The incoming object from Export-BridgeStatusJson.
#>
function Add-BridgeExportItem {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Items,
        [Parameter()][AllowNull()][object]$Data
    )
    if ($null -eq $Data) {
        return
    }
    if ($Data -is [System.Collections.IDictionary] -or $Data -is [string]) {
        $Items.Add($Data)
        return
    }
    if ($Data -is [System.Collections.ICollection]) {
        if ($Data.Count -gt 0) {
            $Items.Add($Data)
        }
        return
    }
    if ($Data -is [System.Collections.IEnumerable]) {
        $materialized = [System.Collections.Generic.List[object]]::new()
        foreach ($elem in $Data) {
            $materialized.Add($elem)
        }
        if ($materialized.Count -gt 0) {
            $Items.Add($materialized.ToArray())
        }
        return
    }
    $Items.Add($Data)
}

<#
.SYNOPSIS
Clears the pending snapshot checkpoint after a committed export without reversing export success on cleanup failure.

.DESCRIPTION
Invokes Clear-BridgePendingSnapshot when available, updates PendingClearedByLastExport on success, and emits a warning instead of throwing if post-commit cleanup fails.

.PARAMETER Path
The caller-supplied export path.

.PARAMETER Configuration
The BridgeWatcher configuration object.
#>
function Clear-BridgeExportPendingSafe {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][PSCustomObject]$Configuration
    )
    if ($null -eq $ExecutionContext.InvokeCommand.GetCommand('Clear-BridgePendingSnapshot', [System.Management.Automation.CommandTypes]::Function)) {
        return
    }
    $resolvedPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $clearFailure = $null
    try {
        Clear-BridgePendingSnapshot -ResolvedSnapshot $resolvedPath -Configuration $Configuration
        $script:PendingClearedByLastExport = $resolvedPath
    } catch {
        $clearFailure = $_
    }
    if ($null -ne $clearFailure) {
        Write-Warning -Message "Snapshot saved to '$Path', but clearing its pending checkpoint failed: $($clearFailure.Exception.Message)" -WarningAction Continue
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
        $script:PendingClearedByLastExport = $null
        $items = [System.Collections.Generic.List[object]]::new()
        $resolvedDepth = Get-BridgeExportJsonDepth -JsonDepth $JsonDepth -Configuration $Configuration

        $successMessage = $Configuration.ExportMessages.Success
        $failedMessage = $Configuration.ExportMessages.Failed
        $directoryNotExistsMessage = $Configuration.ExportMessages.DirectoryNotExists
        $analysisStage = $Configuration.LoggingConfig.InfoStage
        $errorStage = $Configuration.LoggingConfig.ErrorStage
    }

    process {
        Add-BridgeExportItem -Items $items -Data $Data
    }

    end {
        try {
            if ($items.Count -eq 1) {
                $dataToExport = $items[0]
            } else {
                $dataToExport = $items.ToArray()
            }

            $wroteFile = $false
            if ($PSCmdlet.ShouldProcess($Path, "Create JSON export")) {
                $dirFailure = Initialize-BridgeExportDirectory -Path $Path -DirectoryNotExistsMessage $directoryNotExistsMessage -ErrorStage $errorStage -Configuration $Configuration
                if ($null -ne $dirFailure) {
                    return $dirFailure
                }

                $json = ConvertTo-Json -InputObject $dataToExport -Depth $resolvedDepth -Compress
                Write-BridgeAtomicJson -Path $Path -JsonContent $json
                $wroteFile = $true
                Clear-BridgeExportPendingSafe -Path $Path -Configuration $Configuration

                $writeBridgeLogSplat = @{
                    Stage   = $analysisStage
                    Message = "$successMessage`: $Path"
                }
                Write-BridgeExportLogSafe @writeBridgeLogSplat -Configuration $Configuration
            }

            $recordCount = Get-BridgeExportRecordCount -DataToExport $dataToExport -BufferedCount $items.Count
            return [PSCustomObject]@{
                Success      = $true
                Written      = $wroteFile
                Data         = @{ ExportedPath = $Path; RecordCount = $recordCount }
                ErrorMessage = ''
                ErrorCode    = ''
                Timestamp    = ([DateTime]::Now.ToString('o'))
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
                Timestamp    = ([DateTime]::Now.ToString('o'))
            }
        }
    }
}
