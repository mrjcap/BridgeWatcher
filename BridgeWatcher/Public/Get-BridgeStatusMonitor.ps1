<#
    .SYNOPSIS
    Επιλύει τις ενεργές επιλογές εκτέλεσης του βρόχου παρακολούθησης.

    .DESCRIPTION
    Συνδυάζει τις παραμέτρους κλήσης με τις προεπιλεγμένες τιμές του Configuration.

    .PARAMETER BoundParameters
    Το λεξικό PSBoundParameters της κλήσης Get-BridgeStatusMonitor.

    .PARAMETER Configuration
    Το αντικείμενο διαμόρφωσης.
    #>
function Resolve-BridgeMonitorOption {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][System.Collections.IDictionary]$BoundParameters,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )
    $maxIter = if ($BoundParameters.ContainsKey('MaxIterations')) {
        [int]$BoundParameters['MaxIterations']
    } else {
        [int]$Configuration.Defaults.MaxIterations
    }
    $interval = if ($BoundParameters.ContainsKey('IntervalSeconds')) {
        [int]$BoundParameters['IntervalSeconds']
    } else {
        [int]$Configuration.Defaults.IntervalSeconds
    }
    $actionBlock = if ($BoundParameters.ContainsKey('Action')) {
        [scriptblock]$BoundParameters['Action']
    } else {
        {
            param($splat)
            Update-BridgeStatus @splat
        }
    }
    return @{
        MaxIterations   = $maxIter
        IntervalSeconds = $interval
        Action          = $actionBlock
    }
}

<#
    .SYNOPSIS
    Συνθέτει το hashtable παραμέτρων που μεταβιβάζεται στην ενέργεια παρακολούθησης.

    .DESCRIPTION
    Δημιουργεί τον πίνακα παραμέτρων με OutputFile και Configuration και προσθέτει
    τα κλειδιά API μόνο όταν έχουν παρασχεθεί στην κλήση.

    .PARAMETER OutputFile
    Η διαδρομή αποθήκευσης των τρεχουσών καταστάσεων.

    .PARAMETER Configuration
    Το αντικείμενο διαμόρφωσης.

    .PARAMETER BoundParameters
    Το λεξικό PSBoundParameters της κλήσης Get-BridgeStatusMonitor.

    .PARAMETER Cmdlet
    Το ενεργό αντικείμενο PSCmdlet για ανάγνωση της caller τιμής WhatIfPreference.
    #>
function Get-BridgeMonitorActionSplat {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$OutputFile,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration,
        [Parameter(Mandatory)][ValidateNotNull()][System.Collections.IDictionary]$BoundParameters,
        [Parameter()][AllowNull()][System.Management.Automation.PSCmdlet]$Cmdlet = $null
    )
    $splat = @{
        OutputFile    = $OutputFile
        Configuration = $Configuration
    }
    foreach ($keyName in @('ApiKey', 'PoUserKey', 'PoApiKey')) {
        if ($BoundParameters.ContainsKey($keyName)) {
            $splat[$keyName] = $BoundParameters[$keyName]
        }
    }
    if ($null -ne $Cmdlet -and [bool]$Cmdlet.GetVariableValue('WhatIfPreference')) {
        $splat['WhatIf'] = $true
    }
    return $splat
}

<#
    .SYNOPSIS
    Ελέγχει αν απομένουν επαναλήψεις στον βρόχο παρακολούθησης.

    .DESCRIPTION
    Επιστρέφει $true όταν ο βρόχος είναι ατέρμονος ή όταν ο μετρητής υπολείπεται του ορίου.

    .PARAMETER InfiniteLoop
    Υποδεικνύει αν η παρακολούθηση εκτελείται επ' αόριστον.

    .PARAMETER Iteration
    Ο τρέχων αριθμός ολοκληρωμένων επαναλήψεων.

    .PARAMETER MaxIterations
    Ο μέγιστος αριθμός επαναλήψεων.
    #>
function Test-BridgeMonitorIterationPending {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][bool]$InfiniteLoop,
        [Parameter(Mandatory)][int]$Iteration,
        [Parameter(Mandatory)][int]$MaxIterations
    )
    return ($InfiniteLoop -or $Iteration -lt $MaxIterations)
}

<#
.SYNOPSIS
Writes a monitoring loop failure to the bridge log with a warning fallback.

.DESCRIPTION
Logs a failed poll iteration via Write-BridgeLog and emits a warning without throwing if writing the log file itself fails.

.PARAMETER Configuration
The BridgeWatcher configuration object.

.PARAMETER PollError
The error record captured from the failed monitoring iteration.

.PARAMETER Iteration
The 1-based iteration number that failed.
#>
function Write-BridgeMonitorErrorLog {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration,
        [Parameter(Mandatory)][object]$PollError,
        [Parameter(Mandatory)][int]$Iteration
    )

    $errorMessage = $Configuration.ErrorMessages.MonitoringError
    $writeBridgeLogSplat = @{
        Stage         = $Configuration.LoggingConfig.ErrorStage
        Message       = "${errorMessage}: $PollError $Iteration"
        Level         = $Configuration.LoggingConfig.WarningLevel
        WarningPrefix = 'Monitoring error could not be written to log file'
    }
    Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration
}

<#
.SYNOPSIS
Sleeps between monitoring iterations when more iterations remain.

.DESCRIPTION
Checks whether the monitor loop has another pending iteration and waits for the configured interval before the next poll.

.PARAMETER InfiniteLoop
Indicates whether the monitor runs indefinitely.

.PARAMETER Iteration
The current completed iteration count.

.PARAMETER MaxIterations
The configured maximum number of iterations.

.PARAMETER IntervalSeconds
The delay in seconds between iterations.
#>
function Wait-BridgeMonitorNextIteration {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][bool]$InfiniteLoop,
        [Parameter(Mandatory)][int]$Iteration,
        [Parameter(Mandatory)][int]$MaxIterations,
        [Parameter(Mandatory)][int]$IntervalSeconds
    )

    if (Test-BridgeMonitorIterationPending -InfiniteLoop $InfiniteLoop -Iteration $Iteration -MaxIterations $MaxIterations) {
        $startSleepSplat = @{
            Seconds = $IntervalSeconds
        }
        Start-Sleep @startSleepSplat
    }
}

<#
.SYNOPSIS
Tests whether a monitor action scriptblock references or overrides PSNativeCommandUseErrorActionPreference.

.DESCRIPTION
Inspects the scriptblock AST for variable or string references to PSNativeCommandUseErrorActionPreference so Assert-BridgeMonitorActionOutput does not discard NativeCommandError records when the action disables native exit-code error promotion.

.PARAMETER Action
The monitor action scriptblock to inspect.
#>
function Test-BridgeActionOverridesNativeErrorPref {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)][scriptblock]$Action
    )

    $astMatches = $Action.Ast.FindAll({
        param($node)
        ($node -is [System.Management.Automation.Language.VariableExpressionAst] -and
            [string]::Equals(($node.VariablePath.UserPath -replace '^(?:local|script|global|private):', ''), 'PSNativeCommandUseErrorActionPreference', [System.StringComparison]::OrdinalIgnoreCase)) -or
        ($node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
            [string]::Equals($node.Value, 'PSNativeCommandUseErrorActionPreference', [System.StringComparison]::OrdinalIgnoreCase))
    }, $true)
    return ($astMatches.Count -gt 0)
}

<#
.SYNOPSIS
Promotes any captured ErrorRecord in monitoring action output into a terminating error.

.DESCRIPTION
Scans ActionOutput directly without pipeline overhead, ignores benign exit-0 native command stderr records only when PSNativeCommandUseErrorActionPreference remained active, and calls Write-Error -ErrorAction Stop on the first real ErrorRecord found.

.PARAMETER ActionOutput
The merged output and error stream array captured from the monitoring action scriptblock.

.PARAMETER NativeExitCode
Optional native process exit code captured immediately after running the monitoring action.

.PARAMETER AllowBenignNativeStderr
Indicates whether PSNativeCommandUseErrorActionPreference remained enabled throughout the action so exit-0 NativeCommandError records are guaranteed benign.
#>
function Assert-BridgeMonitorActionOutput {
    param (
        [object[]]$ActionOutput = @(),
        [Nullable[int]]$NativeExitCode = $null,
        [bool]$AllowBenignNativeStderr = $true
    )

    foreach ($item in $ActionOutput) {
        if ($item -is [System.Management.Automation.ErrorRecord]) {
            $isBenignNativeStderr = $AllowBenignNativeStderr -and
                ($item.Exception -is [System.Management.Automation.RemoteException]) -and
                ($item.FullyQualifiedErrorId -in @('NativeCommandError', 'NativeCommandErrorMessage')) -and
                ($null -ne $NativeExitCode -and $NativeExitCode -eq 0)
            if ($isBenignNativeStderr) {
                continue
            }
            Write-Error -ErrorRecord $item -ErrorAction Stop
        }
    }
}

<#
.SYNOPSIS
Restores or removes a temporarily elevated caller SessionState preference variable without leaking local shadows.

.DESCRIPTION
Writes back OriginalValue only when HadLocalVariable was true and removes the temporary local variable otherwise so inherited global or parent preferences remain live in the caller's scope.

.PARAMETER Cmdlet
The calling PSCmdlet whose SessionState was temporarily modified.

.PARAMETER Name
The preference variable name.

.PARAMETER HadLocalVariable
Indicates whether the variable existed in the caller's local scope before elevation.

.PARAMETER OriginalValue
The value stored in the caller's local variable before elevation.
#>
function Restore-BridgeCallerPreference {
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][System.Management.Automation.PSCmdlet]$Cmdlet,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][bool]$HadLocalVariable,
        [Parameter()][AllowNull()][object]$OriginalValue = $null
    )

    if ($HadLocalVariable) {
        $Cmdlet.SessionState.PSVariable.Set($Name, $OriginalValue)
    } else {
        $Cmdlet.SessionState.PSVariable.Remove($Name)
    }
}

<#
.SYNOPSIS
Invokes a monitor action scriptblock with reliable error-stream capture and benign exit-0 native stderr filtering.

.DESCRIPTION
Temporarily elevates caller SilentlyContinue or Ignore ErrorActionPreference and disabled PSNativeCommandUseErrorActionPreference only when needed, cleans up temporary local overrides in finally without shadowing inherited preferences or touching ReadOnly variables, clears LASTEXITCODE before execution, and promotes real ErrorRecords via Assert-BridgeMonitorActionOutput.

.PARAMETER Action
The monitoring action scriptblock to run.

.PARAMETER ActionParams
The parameter hashtable passed to Action.

.PARAMETER Cmdlet
The calling PSCmdlet whose SessionState holds the caller's ErrorActionPreference.
#>
function Invoke-BridgeMonitorAction {
    [CmdletBinding()]
    [OutputType([object[]])]
    param (
        [Parameter(Mandatory)][scriptblock]$Action,
        [Parameter(Mandatory)][hashtable]$ActionParams,
        [Parameter(Mandatory)][System.Management.Automation.PSCmdlet]$Cmdlet
    )

    $localEapVar = $Cmdlet.SessionState.PSVariable.Get('local:ErrorActionPreference')
    $origEap = $Cmdlet.GetVariableValue('ErrorActionPreference')
    $localNativeVar = $Cmdlet.SessionState.PSVariable.Get('local:PSNativeCommandUseErrorActionPreference')
    $origNativePref = $Cmdlet.GetVariableValue('PSNativeCommandUseErrorActionPreference', $false)
    $origLastExit = Get-Variable -Name 'LASTEXITCODE' -Scope Global -ErrorAction SilentlyContinue
    $hadGlobalLastExit = $null -ne $origLastExit
    $prevLastExitVal = if ($hadGlobalLastExit) { $origLastExit.Value } else { $null }
    $elevatedEap = $false
    $elevatedNative = $false
    $ErrorActionPreference = 'Continue'
    $PSNativeCommandUseErrorActionPreference = $true
    $allowBenignNativeStderr = -not (Test-BridgeActionOverridesNativeErrorPref -Action $Action)
    try {
        if ($origEap -in @('SilentlyContinue', 'Ignore')) {
            $Cmdlet.SessionState.PSVariable.Set('ErrorActionPreference', 'Continue')
            $elevatedEap = $true
        }
        if ($origNativePref -ne $true) {
            $Cmdlet.SessionState.PSVariable.Set('PSNativeCommandUseErrorActionPreference', $true)
            $elevatedNative = $true
        }
        $global:LASTEXITCODE = $null
        $actionOutput = @(& $Action $ActionParams 2>&1)
        $afterNativePref = [bool]$Cmdlet.GetVariableValue('PSNativeCommandUseErrorActionPreference', $false)
        $allowBenignNativeStderr = $allowBenignNativeStderr -and $afterNativePref
        $nativeExitCode = if ($null -ne $global:LASTEXITCODE) { [int]$global:LASTEXITCODE } else { $null }
    } finally {
        if ($elevatedEap) {
            Restore-BridgeCallerPreference -Cmdlet $Cmdlet -Name 'ErrorActionPreference' -HadLocalVariable ($null -ne $localEapVar) -OriginalValue $origEap
        }
        if ($elevatedNative) {
            Restore-BridgeCallerPreference -Cmdlet $Cmdlet -Name 'PSNativeCommandUseErrorActionPreference' -HadLocalVariable ($null -ne $localNativeVar) -OriginalValue $origNativePref
        }
        if ($hadGlobalLastExit) {
            $global:LASTEXITCODE = $prevLastExitVal
        } else {
            Remove-Variable -Name 'LASTEXITCODE' -Scope Global -ErrorAction SilentlyContinue
        }
    }
    Assert-BridgeMonitorActionOutput -ActionOutput $actionOutput -NativeExitCode $nativeExitCode -AllowBenignNativeStderr $allowBenignNativeStderr
    $cleanOutput = @($actionOutput | Where-Object -FilterScript { $_ -isnot [System.Management.Automation.ErrorRecord] })
    return ,$cleanOutput
}

<#
    .SYNOPSIS
    Ξεκινά συνεχή παρακολούθηση της κατάστασης γεφυρών.

    .DESCRIPTION
    Get-BridgeStatusMonitor performs continuous monitoring of bridge statuses,
    periodically fetching and analyzing the status and storing results.

    Η Get-BridgeStatusMonitor εκτελεί ατέρμονο monitoring της κατάστασης γεφυρών,
    κάνοντας περιοδικά λήψη και ανάλυση της κατάστασης και αποθηκεύοντας αποτελέσματα.

    .PARAMETER MaxIterations
    Ο μέγιστος αριθμός επαναλήψεων πριν τερματιστεί (0 για άπειρες).

    .PARAMETER IntervalSeconds
    Το διάστημα (σε δευτερόλεπτα) ανάμεσα σε κάθε έλεγχο (1-3600 δευτερόλεπτα, μέγιστο 1 ώρα).

    .PARAMETER OutputFile
    Η διαδρομή αποθήκευσης των τρεχουσών καταστάσεων.

    .PARAMETER ApiKey
    Το API Key που χρησιμοποιείται για OCR αναλύσεις.

    .PARAMETER PoUserKey
    Το User Key για αποστολή Pushover ειδοποιήσεων.

    .PARAMETER PoApiKey
    Το API Token της εφαρμογής Pushover.

    .PARAMETER Configuration
    Αντικείμενο διαμόρφωσης από τη New-BridgeConfiguration.

    .PARAMETER Action
    (Προαιρετικό) Scriptblock που εκτελείται κατά τη διάρκεια του monitoring αντί για την προεπιλεγμένη Update-BridgeStatus.

    .OUTPUTS
    None.

    .EXAMPLE
    $config = New-BridgeConfiguration
    $monitorParams = @{
        Configuration   = $config
        MaxIterations   = 100
        IntervalSeconds = 60
        OutputFile      = 'C:\Logs\bridge.json'
        ApiKey          = 'api123'
        PoUserKey       = 'user123'
        PoApiKey        = 'token123'
    }
    Get-BridgeStatusMonitor @monitorParams

    .EXAMPLE
    $config = New-BridgeConfiguration
    Get-BridgeStatusMonitor -Configuration $config -OutputFile 'C:\Logs\bridge.json' -Action {
        param($splat)
        Write-Verbose "Custom monitoring action running for $($splat.OutputFile)"
    }

    Illustrative logging-only custom action example; does not call Update-BridgeStatus or send notifications.

    .NOTES
    Το monitoring συνεχίζει μέχρι να ολοκληρωθούν οι επαναλήψεις ή να τερματιστεί χειροκίνητα.
    #>
function Get-BridgeStatusMonitor {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'ApiKey',
        Justification = 'Το κλειδί API διαβάζεται από τα Docker secrets κατά το runtime, όχι από είσοδο χρήστη. Η μετατροπή σε SecureString δεν προσφέρει κανένα όφελος σε αυτό το μη διαδραστικό pipeline.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'PoUserKey',
        Justification = 'Το κλειδί API διαβάζεται από τα Docker secrets κατά το runtime, όχι από είσοδο χρήστη. Η μετατροπή σε SecureString δεν προσφέρει κανένα όφελος σε αυτό το μη διαδραστικό pipeline.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'PoApiKey',
        Justification = 'Το κλειδί API διαβάζεται από τα Docker secrets κατά το runtime, όχι από είσοδο χρήστη. Η μετατροπή σε SecureString δεν προσφέρει κανένα όφελος σε αυτό το μη διαδραστικό pipeline.')]
    [CmdletBinding(DefaultParameterSetName = 'DefaultAction')]
    [OutputType([object[]])]
    param (
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration,
        [Parameter()][ValidateRange(0, [int]::MaxValue)][int]$MaxIterations,
        [Parameter()][ValidateRange(1, 3600)][int]$IntervalSeconds,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$OutputFile,
        [Parameter(Mandatory, ParameterSetName = 'DefaultAction')][Parameter(ParameterSetName = 'CustomAction')][ValidateNotNullOrEmpty()][string]$ApiKey,
        [Parameter(Mandatory, ParameterSetName = 'DefaultAction')][Parameter(ParameterSetName = 'CustomAction')][ValidateNotNullOrEmpty()][string]$PoUserKey,
        [Parameter(Mandatory, ParameterSetName = 'DefaultAction')][Parameter(ParameterSetName = 'CustomAction')][ValidateNotNullOrEmpty()][string]$PoApiKey,
        [Parameter(Mandatory, ParameterSetName = 'CustomAction')][ValidateNotNull()][scriptblock]$Action
    )

    begin {
        $resolvedOptions = Resolve-BridgeMonitorOption -BoundParameters $PSBoundParameters -Configuration $Configuration
        $MaxIterations = $resolvedOptions.MaxIterations
        $IntervalSeconds = $resolvedOptions.IntervalSeconds
        $Action = $resolvedOptions.Action

        $iteration = 0
        $infiniteLoop = $MaxIterations -eq 0

        $writeBridgeLogSplat = @{
            Stage         = $Configuration.LoggingConfig.InfoStage
            Message       = "$($Configuration.StatusMessages.MonitoringStart): Διάστημα = $IntervalSeconds δευτ., Μέγιστες επαναλήψεις = $MaxIterations"
            Level         = $Configuration.LoggingConfig.VerboseLevel
            WarningPrefix = 'Monitoring startup log write failed'
        }
        Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration
    }
    process {
        $consecutiveFailures = 0
        $maxConsecutiveFailures = $Configuration.Defaults.MaxConsecutiveFailures

        while (Test-BridgeMonitorIterationPending -InfiniteLoop $infiniteLoop -Iteration $iteration -MaxIterations $MaxIterations) {
            try {
                $iteration++
                $updateBridgeStatusSplat = Get-BridgeMonitorActionSplat -OutputFile $OutputFile -Configuration $Configuration -BoundParameters $PSBoundParameters -Cmdlet $PSCmdlet

                $actionOutput = Invoke-BridgeMonitorAction -Action $Action -ActionParams $updateBridgeStatusSplat -Cmdlet $PSCmdlet
                $actionOutput
                $consecutiveFailures = 0
            } catch {
                if ($_.Exception -is [System.Management.Automation.ParameterBindingException]) {
                    Write-BridgeMonitorErrorLog -Configuration $Configuration -PollError $_ -Iteration $iteration
                    $PSCmdlet.ThrowTerminatingError($_)
                }
                $pollError = $_
                $consecutiveFailures++
                Write-BridgeMonitorErrorLog -Configuration $Configuration -PollError $pollError -Iteration $iteration

                if ($consecutiveFailures -ge $maxConsecutiveFailures) {
                    $PSCmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
                        [System.Exception]::new("Monitoring failed $consecutiveFailures consecutive times. Halting.", $pollError.Exception),
                        'MONITOR_LOOP_FAILED',
                        [System.Management.Automation.ErrorCategory]::OperationStopped,
                        $null
                    ))
                }
            }

            Wait-BridgeMonitorNextIteration -InfiniteLoop $infiniteLoop -Iteration $iteration -MaxIterations $MaxIterations -IntervalSeconds $IntervalSeconds
        }

        if ($iteration -gt 0 -and $consecutiveFailures -eq $iteration) {
            $errorRecord = [System.Management.Automation.ErrorRecord]::new(
                [System.Exception]::new("All monitoring iterations failed ($consecutiveFailures failed of $iteration ran)."),
                'MONITOR_LOOP_ALL_FAILED',
                [System.Management.Automation.ErrorCategory]::OperationStopped,
                $null
            )
            $PSCmdlet.ThrowTerminatingError($errorRecord)
        }

        $writeBridgeLogSplat = @{
            Stage         = $Configuration.LoggingConfig.InfoStage
            Message       = "$($Configuration.StatusMessages.MonitoringComplete) μετά από $iteration επανάληψη(εις)."
            Level         = $Configuration.LoggingConfig.VerboseLevel
            WarningPrefix = 'Monitoring completion log write failed'
        }
        Write-BridgeLogSafe @writeBridgeLogSplat -Configuration $Configuration
    }
}
