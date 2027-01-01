<#
.SYNOPSIS
Returns the first non-whitespace trimmed string from a candidate sequence.

.DESCRIPTION
Scans Candidates directly with a foreach loop instead of a Where-Object and Select-Object pipeline to speed up configuration initialization.

.PARAMETER Candidates
Ordered candidate strings evaluated from highest to lowest priority.
#>
function Resolve-BridgeFirstNonEmptyString {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][string[]]$Candidates
    )

    foreach ($candidate in $Candidates) {
        if (-not [string]::IsNullOrWhiteSpace($candidate)) {
            return $candidate.Trim()
        }
    }
    return ''
}

<#
.SYNOPSIS
Validates numeric bounds and required string settings on configuration defaults loaded from overrides.

.DESCRIPTION
Ensures IntervalSeconds, MaxIterations, MaxConsecutiveFailures, HttpRequestTimeout, MaxWaitTimeMinutes, JsonDepth, ScheduledReopenConfirmPolls, UnreadableScheduleReopenPolls, and LogDirectory remain valid after merging external configuration overrides.

.PARAMETER Defaults
The Defaults sub-object from the BridgeWatcher configuration.
#>
function Assert-BridgeConfigurationDefault {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [PSCustomObject]$Defaults
    )

    $defaultBounds = @{
        IntervalSeconds               = @(1, 3600)
        MaxIterations                 = @(0, 1000)
        MaxConsecutiveFailures        = @(1, 1440)
        HttpRequestTimeout            = @(1, 3600)
        MaxWaitTimeMinutes            = @(1, 120)
        JsonDepth                     = @(4, 20)
        ScheduledReopenConfirmPolls   = @(1, 20)
        UnreadableScheduleReopenPolls = @(1, 20)
    }
    foreach ($boundName in $defaultBounds.Keys) {
        $bound = $defaultBounds[$boundName]
        $val = $Defaults.$boundName
        $isInteger = ($val -is [int]) -or ($val -is [long])
        if (-not $isInteger -or $val -lt $bound[0] -or $val -gt $bound[1]) {
            throw [System.ArgumentOutOfRangeException]::new(
                $boundName,
                $val,
                "Configuration Defaults.$boundName must be an integer between $($bound[0]) and $($bound[1])."
            )
        }
    }
    foreach ($dirName in @('LogDirectory', 'PendingCheckpointDirectory')) {
        $dirVal = $Defaults.$dirName
        if ($dirVal -isnot [string] -or [string]::IsNullOrWhiteSpace($dirVal)) {
            throw [System.ArgumentException]::new(
                "Configuration Defaults.$dirName must be a non-empty string.",
                $dirName
            )
        }
        if ($dirVal.StartsWith('\\') -or $dirVal.StartsWith('//')) {
            throw [System.ArgumentException]::new(
                "Configuration Defaults.$dirName must not be a UNC network path.",
                $dirName
            )
        }
    }
    Assert-BridgeConfigurationTimezoneId -TimezoneIds $Defaults.TimezoneIds
}

<#
.SYNOPSIS
Validates that configured timezone IDs are non-empty strings and at least one resolves on this platform.

.DESCRIPTION
Ensures Defaults.TimezoneIds is a non-empty collection of non-empty strings containing at least one valid system timezone identifier.

.PARAMETER TimezoneIds
The timezone identifier list from configuration defaults.
#>
function Assert-BridgeConfigurationTimezoneId {
    [CmdletBinding()]
    param(
        [Parameter()]
        [AllowNull()]
        [object]$TimezoneIds
    )

    $ids = @($TimezoneIds)
    if ($ids.Count -eq 0) {
        throw [System.ArgumentException]::new(
            'Configuration Defaults.TimezoneIds must contain at least one timezone ID.',
            'TimezoneIds'
        )
    }
    $hasResolved = $false
    foreach ($tzId in $ids) {
        if ($tzId -isnot [string] -or [string]::IsNullOrWhiteSpace($tzId)) {
            throw [System.ArgumentException]::new(
                'Configuration Defaults.TimezoneIds entries must be non-empty strings.',
                'TimezoneIds'
            )
        }
        if (-not $hasResolved) {
            try {
                $null = [System.TimeZoneInfo]::FindSystemTimeZoneById($tzId)
                $hasResolved = $true
            } catch {
                continue
            }
        }
    }
    if (-not $hasResolved) {
        throw [System.ArgumentException]::new(
            "Configuration Defaults.TimezoneIds does not contain any resolvable timezone ID: $($ids -join ', ').",
            'TimezoneIds'
        )
    }
}

<#
.SYNOPSIS
Tests whether a URL is suitable for an HTTPS request or notification link.
.DESCRIPTION
Returns true for well-formed absolute HTTPS URLs with a host and without embedded credentials.
.PARAMETER Url
The candidate URL string.
#>
function Test-BridgeHttpsUrl {
    param([object]$Url)

    $parsed = $null
    if (-not ($Url -is [string] -and [uri]::IsWellFormedUriString($Url, [UriKind]::Absolute) -and
        [uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$parsed) -and
        $parsed.Scheme -eq 'https' -and $parsed.Host -and [string]::IsNullOrEmpty($parsed.UserInfo))) {
        return $false
    }
    $ip = $null
    if ([System.Net.IPAddress]::TryParse($parsed.DnsSafeHost, [ref]$ip)) {
        if ($ip.IsIPv4MappedToIPv6) {
            $ip = $ip.MapToIPv4()
        }
        if ($ip.Equals([System.Net.IPAddress]::Any) -or $ip.Equals([System.Net.IPAddress]::IPv6Any)) {
            return $false
        }
        $bytes = $ip.GetAddressBytes()
        if ($ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and $bytes[0] -eq 169 -and $bytes[1] -eq 254) {
            return $false
        }
        if ($ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6 -and $ip.IsIPv6LinkLocal) {
            return $false
        }
    }
    return $true
}

<#
.SYNOPSIS
Validates required endpoint URLs on a BridgeWatcher configuration object.

.DESCRIPTION
Ensures Source, BaseImage, OCRApi, and PushoverApi are well-formed absolute HTTPS URIs without embedded credentials.

.PARAMETER Urls
The Urls sub-object from the BridgeWatcher configuration.
#>
function Assert-BridgeConfigurationUrl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [PSCustomObject]$Urls
    )

    foreach ($urlName in @('Source', 'BaseImage', 'OCRApi', 'PushoverApi')) {
        if (-not (Test-BridgeHttpsUrl -Url $Urls.$urlName)) {
            throw [System.ArgumentException]::new(
                "Configuration Urls.$urlName must be a well-formed absolute HTTPS URI without embedded credentials.",
                $urlName
            )
        }
    }
}

<#
.SYNOPSIS
Validates that an external configuration JSON object contains only supported top-level sections.

.DESCRIPTION
Rejects misspelled or unsupported top-level configuration keys outside Urls and Defaults so configuration typos fail fast instead of falling back to production defaults.

.PARAMETER FileConfig
The parsed PSCustomObject loaded from ConfigurationPath.
#>
function Assert-BridgeConfigurationOverrideTopLevel {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [PSCustomObject]$FileConfig
    )

    foreach ($topProp in $FileConfig.PSObject.Properties) {
        if ($topProp.Name -notin @('Urls', 'Defaults')) {
            throw [System.ArgumentException]::new("Unsupported top-level configuration section '$($topProp.Name)'. Expected only 'Urls' or 'Defaults'.", 'ConfigurationPath')
        }
    }
}

<#
.SYNOPSIS
Imports external JSON configuration overrides into a configuration object.

.DESCRIPTION
Reads a JSON configuration file, validates that the root and any Urls or Defaults sections are JSON objects, merges overrides onto the target configuration, and validates default bounds.

.PARAMETER Config
The BridgeWatcher configuration object to update.

.PARAMETER ConfigurationPath
The path to the JSON override file.
#>
<#
.SYNOPSIS
Merges one validated JSON configuration section (Urls or Defaults) onto the configuration object.

.DESCRIPTION
Rejects non-object sections, blocked member-shadowing names, and unsupported keys before applying properties with Add-Member.

.PARAMETER Config
The target BridgeWatcher configuration object.

.PARAMETER FileConfig
The parsed JSON override root object.

.PARAMETER Section
Section name to merge (Urls or Defaults).

.PARAMETER AllowedKeys
Allowlist of permitted property names for Section.

.PARAMETER BlockedNames
Property names prohibited from overriding .NET/PowerShell metadata members.
#>
function Merge-BridgeConfigOverrideSection {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Config,
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$FileConfig,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Section,
        [Parameter(Mandatory)][string[]]$AllowedKeys,
        [Parameter(Mandatory)][string[]]$BlockedNames
    )

    $sectionProp = $FileConfig.PSObject.Properties[$Section]
    if ($null -eq $sectionProp -or $null -eq $sectionProp.Value) { return }
    if ($sectionProp.Value.PSObject.BaseObject -isnot [System.Management.Automation.PSCustomObject]) {
        throw [System.ArgumentException]::new("Configuration section '$Section' must be a JSON object.", $Section)
    }
    foreach ($prop in $sectionProp.Value.PSObject.Properties) {
        if ($prop.Name -in $BlockedNames -or $prop.Name -notin $AllowedKeys) {
            throw [System.ArgumentException]::new("Unsupported configuration key '$Section.$($prop.Name)'.", 'ConfigurationPath')
        }
        $Config.$Section | Add-Member -MemberType NoteProperty -Name $prop.Name -Value $prop.Value -Force
    }
}

<#
.SYNOPSIS
Re-applies explicit command-line parameter overrides on top of values loaded from ConfigurationPath.

.DESCRIPTION
Ensures parameters explicitly bound by the caller take precedence over defaults imported from an external JSON configuration file.

.PARAMETER Config
The BridgeWatcher configuration object to update in place.

.PARAMETER BoundParameters
The calling New-BridgeConfiguration $PSBoundParameters dictionary.
#>
function Resolve-BridgeBoundConfigurationOverride {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][PSCustomObject]$Config,
        [Parameter(Mandatory)][ValidateNotNull()][System.Collections.IDictionary]$BoundParameters
    )

    if ($BoundParameters.ContainsKey('BaseUrl')) {
        $cliBase = ([string]$BoundParameters['BaseUrl']).Trim()
        $Config.Urls.Source = $cliBase.TrimEnd('/') + '/'
        $Config.Urls.BaseImage = $cliBase.TrimEnd('/')
    }
    foreach ($urlMap in @(@{ Param = 'OCRApiUrl'; Key = 'OCRApi' }, @{ Param = 'PushoverApiUrl'; Key = 'PushoverApi' })) {
        if ($BoundParameters.ContainsKey($urlMap.Param)) {
            $Config.Urls.($urlMap.Key) = ([string]$BoundParameters[$urlMap.Param]).Trim()
        }
    }
    foreach ($defMap in @(@{ Param = 'DefaultIntervalSeconds'; Key = 'IntervalSeconds' }, @{ Param = 'DefaultMaxIterations'; Key = 'MaxIterations' }, @{ Param = 'MaxConsecutiveFailures'; Key = 'MaxConsecutiveFailures' })) {
        if ($BoundParameters.ContainsKey($defMap.Param)) {
            $Config.Defaults.($defMap.Key) = $BoundParameters[$defMap.Param]
        }
    }
    if ($BoundParameters.ContainsKey('LogDirectory') -and -not [string]::IsNullOrWhiteSpace([string]$BoundParameters['LogDirectory'])) {
        $Config.Defaults.LogDirectory = ([string]$BoundParameters['LogDirectory']).Trim()
    }
}

<#
.SYNOPSIS
Loads and validates JSON overrides from ConfigurationPath into the configuration object.

.DESCRIPTION
Rejects UNC paths on Windows, validates top-level and section schemas against allowlists, and re-validates effective Defaults and Urls.

.PARAMETER Config
The BridgeWatcher configuration object to mutate.

.PARAMETER ConfigurationPath
The path to the JSON override file.
#>
function Import-BridgeConfigurationOverride {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [PSCustomObject]$Config,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$ConfigurationPath
    )

    if ($ConfigurationPath.StartsWith('\\') -or $ConfigurationPath.StartsWith('//')) {
        throw [System.ArgumentException]::new('ConfigurationPath must not be a UNC network path.', 'ConfigurationPath')
    }
    if (-not (Test-Path -LiteralPath $ConfigurationPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("Configuration file not found: $ConfigurationPath", $ConfigurationPath)
    }
    $rawJson = Get-Content -LiteralPath $ConfigurationPath -Raw -Encoding utf8
    $isLegacyPowerShell = if ($null -ne $env:IsLegacyPowerShell) { $env:IsLegacyPowerShell -eq 'true' } else { $PSVersionTable.PSVersion.Major -lt 7 }
    $convertFromJsonSplat = @{ InputObject = $rawJson }
    if (-not $isLegacyPowerShell -and (Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey('NoEnumerate')) {
        $convertFromJsonSplat['NoEnumerate'] = $true
    }
    $fileConfig = ConvertFrom-Json @convertFromJsonSplat
    if ($null -eq $fileConfig -or $fileConfig.PSObject.BaseObject -isnot [System.Management.Automation.PSCustomObject]) {
        throw [System.ArgumentException]::new("Configuration file must contain a JSON object: $ConfigurationPath", 'ConfigurationPath')
    }
    Assert-BridgeConfigurationOverrideTopLevel -FileConfig $fileConfig
    $allowedKeys = @{
        Urls     = @('Source', 'BaseImage', 'OCRApi', 'PushoverApi')
        Defaults = @(
            'IntervalSeconds', 'MaxIterations', 'MaxConsecutiveFailures',
            'JsonDepth', 'MaxWaitTimeMinutes', 'HttpRequestTimeout',
            'ScheduledReopenConfirmPolls', 'UnreadableScheduleReopenPolls',
            'LogDirectory', 'PendingCheckpointDirectory', 'TimezoneIds'
        )
    }
    $blockedNames = @('ToString', 'GetType', 'Equals', 'GetHashCode', 'PSObject', 'PSTypeNames')
    foreach ($section in @('Urls', 'Defaults')) {
        Merge-BridgeConfigOverrideSection -Config $Config -FileConfig $fileConfig -Section $section -AllowedKeys $allowedKeys[$section] -BlockedNames $blockedNames
    }
    Assert-BridgeConfigurationDefault -Defaults $Config.Defaults
    Assert-BridgeConfigurationUrl -Urls $Config.Urls
}

<#
.SYNOPSIS
Δημιουργεί ένα configuration object για το BridgeWatcher module.

.DESCRIPTION
Κεντρικοποιεί όλα τα configuration settings, URLs, patterns και mappings
που χρησιμοποιούνται στο BridgeWatcher module. Επιστρέφει ένα αντικείμενο
με Urls, Defaults, Statuses και υπο-αντικείμενα μηνυμάτων.

.PARAMETER BaseUrl
Το base URL για τα δεδομένα και εικόνες γεφυρών.

.PARAMETER OCRApiUrl
Το URL για τη Google Cloud Vision API.

.PARAMETER PushoverApiUrl
Το URL για την αποστολή Pushover notifications.

.PARAMETER DefaultIntervalSeconds
Το προεπιλεγμένο διάστημα σε δευτερόλεπτα για τη παρακολούθηση.

.PARAMETER DefaultMaxIterations
Ο προεπιλεγμένος μέγιστος αριθμός επαναλήψεων.

.PARAMETER MaxConsecutiveFailures
Ο μέγιστος αριθμός διαδοχικών αποτυχιών.

.PARAMETER LogDirectory
Ο κατάλογος αποθήκευσης αρχείων καταγραφής.

.PARAMETER ConfigurationPath
Προαιρετική διαδρομή σε εξωτερικό αρχείο JSON για παράκαμψη των προεπιλογών.

.OUTPUTS
[PSCustomObject] - Αντικείμενο διαμόρφωσης με Urls, Defaults, Statuses και υπο-αντικείμενα μηνυμάτων.

.EXAMPLE
$config = New-BridgeConfiguration -LogDirectory './logs'

Creates a configuration object with a custom log directory.

.NOTES
Αυτή η συνάρτηση δημιουργεί μόνο ένα configuration object στη μνήμη και δεν αλλάζει την κατάσταση του συστήματος.
#>
function New-BridgeConfiguration {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Η συνάρτηση δημιουργεί μόνο το αντικείμενο διαμόρφωσης στη μνήμη, δεν αλλάζει την κατάσταση του συστήματος.')]

    param(
        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$BaseUrl,

        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$OCRApiUrl,

        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$PushoverApiUrl,

        [Parameter()]
        [ValidateRange(1, 3600)]
        [int]$DefaultIntervalSeconds = 300,

        [Parameter()]
        [ValidateRange(0, 1000)]
        [int]$DefaultMaxIterations = 100,

        [Parameter()]
        [ValidateRange(1, 1440)]
        [int]$MaxConsecutiveFailures = 60,

        [Parameter()]
        [AllowNull()][AllowEmptyString()]
        [string]$LogDirectory = '',

        [Parameter()]
        [AllowNull()][AllowEmptyString()]
        [string]$ConfigurationPath = ''
    )

    foreach ($urlParam in @('BaseUrl', 'OCRApiUrl', 'PushoverApiUrl')) {
        if ($PSBoundParameters.ContainsKey($urlParam) -and [string]::IsNullOrWhiteSpace([string]$PSBoundParameters[$urlParam])) {
            throw [System.ArgumentException]::new("Parameter $urlParam must not be blank or whitespace.", $urlParam)
        }
    }

    $hasTestDrive = Test-Path -Path 'TestDrive:\'
    $testDriveLog = if ($hasTestDrive) { 'TestDrive:\logs' } else { '' }
    $localAppData = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::LocalApplicationData)
    $userBase = Resolve-BridgeFirstNonEmptyString -Candidates @($localAppData, [System.IO.Path]::GetTempPath())
    $defaultLogDir = [System.IO.Path]::Combine($userBase, 'BridgeWatcher', 'logs')
    $LogDirectory = Resolve-BridgeFirstNonEmptyString -Candidates @($LogDirectory, $Env:BRIDGEWATCHER_OUT, $testDriveLog, $defaultLogDir)

    $testDrivePending = if ($hasTestDrive) { 'TestDrive:\pending-checkpoints' } else { '' }
    $userPendingBase = Resolve-BridgeFirstNonEmptyString -Candidates @($localAppData, $LogDirectory)
    $defaultPendingDir = [System.IO.Path]::Combine($userPendingBase, 'BridgeWatcher', 'pending-checkpoints')
    $pendingCheckpointDir = Resolve-BridgeFirstNonEmptyString -Candidates @($Env:BRIDGEWATCHER_PENDING_DIR, $testDrivePending, $defaultPendingDir)

    $sourceUrl = Resolve-BridgeFirstNonEmptyString -Candidates @($BaseUrl, 'https://www.topvision.gr/dioriga')
    $ocrUrl = Resolve-BridgeFirstNonEmptyString -Candidates @($OCRApiUrl, 'https://vision.googleapis.com/v1/images:annotate')
    $poUrl = Resolve-BridgeFirstNonEmptyString -Candidates @($PushoverApiUrl, 'https://api.pushover.net/1/messages.json')

    $config = [PSCustomObject]@{
        Urls                      = [PSCustomObject]@{
            Source      = $sourceUrl.TrimEnd('/') + '/'
            BaseImage   = $sourceUrl.TrimEnd('/')
            OCRApi      = $ocrUrl
            PushoverApi = $poUrl
        }
        Defaults                  = [PSCustomObject]@{
            IntervalSeconds               = $DefaultIntervalSeconds
            MaxIterations                 = $DefaultMaxIterations
            MaxConsecutiveFailures        = $MaxConsecutiveFailures
            JsonDepth                     = 5
            MaxWaitTimeMinutes            = 12
            HttpRequestTimeout            = 60
            ScheduledReopenConfirmPolls   = 2
            UnreadableScheduleReopenPolls = 3
            LogDirectory                  = $LogDirectory
            PendingCheckpointDirectory    = $pendingCheckpointDir
            TimezoneIds                   = @('GTB Standard Time', 'Europe/Athens')
        }
        Statuses                  = [PSCustomObject]@{
            Open                 = 'Ανοιχτή'
            Closed               = 'Κλειστή'
            ClosedForMaintenance = 'Κλειστή για συντήρηση'
            ClosedWithSchedule   = 'Κλειστή με πρόγραμμα'
            PermanentlyClosed    = 'Μόνιμα κλειστή'
            Unknown              = 'Άγνωστη'
        }
        BridgeNames               = @{
            'isthmia'    = 'Ισθμία'
            'poseidonia' = 'Ποσειδωνία'
        }
        ErrorMessages             = @{
            MonitoringError      = '❌ Σφάλμα κατά την ανάκτηση της κατάστασης της γέφυρας'
        }
        StatusMessages            = @{
            MonitoringStart    = 'Ξεκίνησε ο κύκλος παρακολούθησης'
            MonitoringComplete = '✅ Ο κύκλος παρακολούθησης ολοκληρώθηκε'
        }
        LoggingConfig             = @{
            ErrorStage   = 'Σφάλμα'
            InfoStage    = 'Ανάλυση'
            WarningLevel = 'Warning'
            DebugLevel   = 'Debug'
            VerboseLevel = 'Verbose'
        }
        ExportMessages            = @{
            Success            = '✅ Επιτυχής εξαγωγή JSON'
            Failed             = '❌ Αποτυχία εξαγωγής JSON'
            DirectoryNotExists = '❌ Ο φάκελος προορισμού δεν υπάρχει'
        }
        OCRMessages               = @{
            StartOCR  = '🔍 Εκκίνηση OCR'
            OCRFailed = '❌ Αποτυχία OCR'
        }
        PushoverMessages          = @{
            SendFailed = '❌ Αποτυχία αποστολής Pushover'
        }
        AdviceMessages            = @{
            DoNotWait = 'Είναι προτιμότερο να μην περιμένεις'
            Wait      = 'Είναι προτιμότερο να περιμένεις'
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($ConfigurationPath)) {
        Import-BridgeConfigurationOverride -Config $config -ConfigurationPath $ConfigurationPath
        Resolve-BridgeBoundConfigurationOverride -Config $config -BoundParameters $PSBoundParameters
    }
    Assert-BridgeConfigurationDefault -Defaults $config.Defaults
    Assert-BridgeConfigurationUrl -Urls $config.Urls

    $config.psobject.TypeNames.Insert(0, 'BridgeWatcher.Configuration')
    return $config
}
