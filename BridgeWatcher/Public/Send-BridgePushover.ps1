$script:PushoverOptionalParamMap = @{
    Device   = 'device'
    Title    = 'title'
    Url      = 'url'
    UrlTitle = 'url_title'
    Priority = 'priority'
    Retry    = 'retry'
    Expire   = 'expire'
    Sound    = 'sound'
}

<#
.SYNOPSIS
Clamps text to a maximum UTF-16 length without splitting surrogate pairs.

.DESCRIPTION
Returns Text unchanged when within MaxLength; otherwise truncates cleanly to MaxLength - 3 characters (backing off before a dangling high surrogate) and appends an ellipsis.

.PARAMETER Text
The text value to clamp.

.PARAMETER MaxLength
The maximum permitted output length (must be at least 4).

.OUTPUTS
[string]
#>
function ConvertTo-BridgeBoundedRuneText {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][ValidateRange(4, 100000)][int]$MaxLength
    )

    if ($Text.Length -le $MaxLength) { return $Text }
    $cut = $MaxLength - 3
    if ($cut -gt 0 -and [char]::IsHighSurrogate($Text[$cut - 1])) {
        $cut--
    }
    return $Text.Substring(0, $cut) + '...'
}

<#
.SYNOPSIS
Resolves effective WhatIf and Confirm preference values for a SupportsShouldProcess function.

.DESCRIPTION
Reads explicit bound -WhatIf/-Confirm overrides or falls back to the caller's ambient preference variables.

.PARAMETER Cmdlet
The calling PSCmdlet.

.PARAMETER BoundParameters
The calling function's $PSBoundParameters dictionary.

.OUTPUTS
[hashtable]
#>
function Resolve-BridgeProcessPreference {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][System.Management.Automation.PSCmdlet]$Cmdlet,
        [Parameter(Mandatory)][ValidateNotNull()][System.Collections.IDictionary]$BoundParameters
    )

    $whatIfPref = if ($BoundParameters.ContainsKey('WhatIf')) {
        [bool]$BoundParameters['WhatIf']
    } else {
        [bool]$Cmdlet.GetVariableValue('WhatIfPreference')
    }
    $confirmPref = if ($BoundParameters.ContainsKey('Confirm')) {
        if ([bool]$BoundParameters['Confirm']) { 'Low' } else { 'None' }
    } else {
        $Cmdlet.GetVariableValue('ConfirmPreference')
    }
    return @{
        WhatIf  = $whatIfPref
        Confirm = $confirmPref
    }
}

<#
    .SYNOPSIS
    Αποστέλλει ειδοποίηση μέσω Pushover για κατάσταση γέφυρας.

    .DESCRIPTION
    Η Send-BridgePushover δημιουργεί payload και αποστέλλει ειδοποίηση
    στο σύστημα Pushover, χρησιμοποιώντας παρεχόμενα διαπιστευτήρια.

    .PARAMETER PoUserKey
    Το User Key του παραλήπτη στο Pushover.

    .PARAMETER PoApiKey
    Το API Token της εφαρμογής.

    .PARAMETER Message
    Το μήνυμα της ειδοποίησης.

    .PARAMETER Device
    Η συσκευή στόχος (προαιρετικό).

    .PARAMETER Title
    Ο τίτλος της ειδοποίησης (προαιρετικό).

    .PARAMETER Url
    URL που θα επισυνάπτεται στην ειδοποίηση (προαιρετικό).

    .PARAMETER UrlTitle
    Ο τίτλος για το επισυναπτόμενο URL (προαιρετικό).

    .PARAMETER Priority
    Η προτεραιότητα ειδοποίησης (προαιρετικό).

    .PARAMETER Retry
    Διάστημα επανάληψης σε δευτερόλεπτα (30-10800), υποχρεωτικό όταν Priority είναι 2.

    .PARAMETER Expire
    Διάρκεια λήξης σε δευτερόλεπτα (1-10800), υποχρεωτικό όταν Priority είναι 2.

    .PARAMETER Sound
    Ο ήχος ειδοποίησης (προαιρετικό).

    .PARAMETER Configuration
    Αντικείμενο ρυθμίσεων που δημιουργείται από New-BridgeConfiguration.

    .OUTPUTS
    None.

    .EXAMPLE
    $config = New-BridgeConfiguration
    Send-BridgePushover -Configuration $config -PoUserKey 'user123' -PoApiKey 'token123' -Message 'Η γέφυρα είναι ανοιχτή.'

    .NOTES
    Χρησιμοποιεί εσωτερικές helper συναρτήσεις για payload και αποστολή.
    #>
function Send-BridgePushover {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'PoUserKey',
        Justification = 'Το κλειδί API διαβάζεται από τα Docker secrets κατά το runtime, όχι από είσοδο χρήστη. Η μετατροπή σε SecureString δεν προσφέρει κανένα όφελος σε αυτό το μη διαδραστικό pipeline.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'PoApiKey',
        Justification = 'Το κλειδί API διαβάζεται από τα Docker secrets κατά το runtime, όχι από είσοδο χρήστη. Η μετατροπή σε SecureString δεν προσφέρει κανένα όφελος σε αυτό το μη διαδραστικό pipeline.')]
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param (
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PoUserKey,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PoApiKey,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Message,
        [ValidateNotNullOrEmpty()][string]$Device,
        [ValidateNotNullOrEmpty()][string]$Title,
        [ValidateScript({
            if (Test-BridgeHttpsUrl -Url $_) {
                $true
            } else {
                throw 'The notification link must be an absolute HTTPS URL without embedded credentials.'
            }
        })]
        [string]$Url,
        [ValidateNotNullOrEmpty()][string]$UrlTitle,
        [ValidateRange(-2, 2)][int]$Priority,
        [ValidateRange(30, 10800)][int]$Retry,
        [ValidateRange(1, 10800)][int]$Expire,
        [ValidateSet('pushover', 'bike', 'bugle', 'cashregister', 'classical', 'cosmic', 'falling', 'gamelan', 'incoming', 'intermission', 'magic', 'mechanical', 'pianobar', 'siren', 'spacealarm', 'tugboat', 'alien', 'climb', 'persistent', 'echo', 'updown', 'none')]
        [string]$Sound,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Configuration
    )
    $Message = ConvertTo-BridgeBoundedRuneText -Text $Message -MaxLength 1024
    if ($PSBoundParameters.ContainsKey('Title')) {
        $Title = ConvertTo-BridgeBoundedRuneText -Text $Title -MaxLength 250
        $PSBoundParameters['Title'] = $Title
    }
    if ($PSBoundParameters.ContainsKey('Url') -and $Url.Length -gt 512) {
        throw [System.ArgumentException]::new('The notification URL must not exceed 512 characters.', 'Url')
    }
    if ($Priority -eq 2 -and (-not $PSBoundParameters.ContainsKey('Retry') -or -not $PSBoundParameters.ContainsKey('Expire'))) {
        $PSCmdlet.ThrowTerminatingError(
            [System.Management.Automation.ErrorRecord]::new(
                [System.ArgumentException]::new('Οι παράμετροι Retry και Expire είναι υποχρεωτικές όταν το Priority είναι 2 (Emergency).'),
                'PushoverEmergencyParamsMissing',
                [System.Management.Automation.ErrorCategory]::InvalidArgument,
                $Priority
            )
        )
    }
    try {
        $payload = @{
            token   = $PoApiKey
            user    = $PoUserKey
            message = $Message
        }
        foreach ($paramName in $PSBoundParameters.Keys) {
            if ($script:PushoverOptionalParamMap.ContainsKey($paramName)) {
                $payload[$script:PushoverOptionalParamMap[$paramName]] = $PSBoundParameters[$paramName]
            }
        }
        $prefs = Resolve-BridgeProcessPreference -Cmdlet $PSCmdlet -BoundParameters $PSBoundParameters
        $WhatIfPreference = $prefs.WhatIf
        $ConfirmPreference = $prefs.Confirm
        if ($PSCmdlet.ShouldProcess('Pushover', 'Send notification')) {
            [void](Send-BridgePushoverRequest -Payload $payload -ErrorAction Stop -Configuration $Configuration)
        }
    } catch {
        $safeMsg = Format-BridgeSafeErrorMessage -Message ([string]$_.Exception.Message) -BaseUrl $Configuration.Urls.BaseImage
        Write-BridgeLogSafe -Stage 'Σφάλμα' -Message "❌ Αποτυχία αποστολής Pushover: $safeMsg" -Level 'Warning' -WarningPrefix 'Pushover error log write failed' -Configuration $Configuration
        $PSCmdlet.ThrowTerminatingError(
            [System.Management.Automation.ErrorRecord]::new(
                ([System.Exception]::new("Αποτυχία αποστολής Pushover: $safeMsg", $_.Exception)),
                'PushoverSendError',
                [System.Management.Automation.ErrorCategory]::ConnectionError,
                $null
            )
        )
    }
}
