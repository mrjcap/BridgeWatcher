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
        JsonDepth                     = @(2, 20)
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
    $afterScheme = $Url.Substring($Url.IndexOf('://') + 3)
    $authorityEnd = $afterScheme.IndexOfAny([char[]]@('/', '?', '#'))
    $rawAuthority = if ($authorityEnd -ge 0) { $afterScheme.Substring(0, $authorityEnd) } else { $afterScheme }
    return ($rawAuthority.IndexOf('@') -lt 0)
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
Reads and deserializes a JSON configuration override file, validating that the root value is a JSON object.

.DESCRIPTION
Enforces file existence, non-empty content, and root PSCustomObject deserialization across PowerShell 7 and legacy compatibility paths.

.PARAMETER ConfigurationPath
The path to the JSON override file.
#>
function Read-BridgeConfigurationOverrideJson {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$ConfigurationPath
    )

    if (-not (Test-Path -LiteralPath $ConfigurationPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("Configuration file not found: $ConfigurationPath", $ConfigurationPath)
    }
    $rawJson = Get-Content -LiteralPath $ConfigurationPath -Raw -Encoding utf8 -ErrorAction Stop
    $leadingTrimmed = if ($null -ne $rawJson) { [regex]::Replace($rawJson, '^(?:\s|//[^\r\n]*|/\*[\s\S]*?\*/)+', '') } else { '' }
    if ([string]::IsNullOrWhiteSpace($leadingTrimmed) -or $leadingTrimmed.StartsWith('[')) {
        throw [System.ArgumentException]::new("Configuration file must contain a JSON object: $ConfigurationPath", 'ConfigurationPath')
    }
    $isLegacy = $null -ne $env:IsLegacyPowerShell
    $isLegacyPowerShell = if ($isLegacy) { $env:IsLegacyPowerShell -eq 'true' } else { $PSVersionTable.PSVersion.Major -lt 7 }
    $convertFromJsonSplat = @{
        InputObject = $rawJson
    }
    if (-not $isLegacyPowerShell -and (Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey('NoEnumerate')) {
        $convertFromJsonSplat['NoEnumerate'] = $true
    }
    $fileConfig = ConvertFrom-Json @convertFromJsonSplat
    if ($null -eq $fileConfig -or $fileConfig.PSObject.BaseObject -isnot [System.Management.Automation.PSCustomObject]) {
        throw [System.ArgumentException]::new("Configuration file must contain a JSON object: $ConfigurationPath", 'ConfigurationPath')
    }
    return $fileConfig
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

    $fileConfig = Read-BridgeConfigurationOverrideJson -ConfigurationPath $ConfigurationPath
    foreach ($section in @('Urls', 'Defaults')) {
        $sectionProp = $fileConfig.PSObject.Properties[$section]
        if ($null -eq $sectionProp -or $null -eq $sectionProp.Value) {
            continue
        }
        if ($sectionProp.Value.PSObject.BaseObject -isnot [System.Management.Automation.PSCustomObject]) {
            throw [System.ArgumentException]::new("Configuration section '$section' must be a JSON object.", $section)
        }
        foreach ($prop in $sectionProp.Value.PSObject.Properties) {
            $Config.$section | Add-Member -MemberType NoteProperty -Name $prop.Name -Value $prop.Value -Force
        }
    }
    Assert-BridgeConfigurationDefault -Defaults $Config.Defaults
    $Config.Defaults.TimezoneIds = [string[]]@($Config.Defaults.TimezoneIds)
    Assert-BridgeConfigurationUrl -Urls $Config.Urls
    $Config.Urls.BaseImage = ([uri]$Config.Urls.BaseImage).GetLeftPart([System.UriPartial]::Path).TrimEnd('/')
}

<#
.SYNOPSIS
Resolves a user-writable default log directory when no explicit log path or TestDrive is configured.

.DESCRIPTION
Prefers a BridgeWatcher logs subdirectory under LocalApplicationData and falls back to the system temporary directory so installations under read-only roots never climb into Program Files or produce relative paths.

.PARAMETER LocalAppData
The platform LocalApplicationData folder path, if available.
#>
function Resolve-BridgeDefaultLogDirectory {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()][AllowNull()][AllowEmptyString()][string]$LocalAppData = ''
    )

    $baseDir = Resolve-BridgeFirstNonEmptyString -Candidates @($LocalAppData, [System.IO.Path]::GetTempPath())
    return [System.IO.Path]::Combine($baseDir, 'BridgeWatcher', 'logs')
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
        [ValidateScript({ -not [string]::IsNullOrWhiteSpace($_) })]
        [string]$BaseUrl,

        [Parameter()]
        [ValidateScript({ -not [string]::IsNullOrWhiteSpace($_) })]
        [string]$OCRApiUrl,

        [Parameter()]
        [ValidateScript({ -not [string]::IsNullOrWhiteSpace($_) })]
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
        [string]$LogDirectory = '',

        [Parameter()]
        [string]$ConfigurationPath = ''
    )

    $hasTestDrive = Test-Path -Path 'TestDrive:\'
    $testDriveLog = if ($hasTestDrive) { 'TestDrive:\logs' } else { '' }
    $localAppData = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::LocalApplicationData)
    $LogDirectory = Resolve-BridgeFirstNonEmptyString -Candidates @($LogDirectory, $Env:BRIDGEWATCHER_OUT, $testDriveLog)
    if ([string]::IsNullOrEmpty($LogDirectory)) {
        $LogDirectory = Resolve-BridgeDefaultLogDirectory -LocalAppData $localAppData
    }

    $testDrivePending = if ($hasTestDrive) { 'TestDrive:\pending-checkpoints' } else { '' }
    $userPendingBase = Resolve-BridgeFirstNonEmptyString -Candidates @($localAppData, [System.IO.Path]::GetTempPath())
    $defaultPendingDir = [System.IO.Path]::Combine($userPendingBase, 'BridgeWatcher', 'pending-checkpoints')
    $pendingCheckpointDir = Resolve-BridgeFirstNonEmptyString -Candidates @($Env:BRIDGEWATCHER_PENDING_DIR, $testDrivePending, $defaultPendingDir)

    $sourceUrl = Resolve-BridgeFirstNonEmptyString -Candidates @($BaseUrl, 'https://www.topvision.gr/dioriga')
    $ocrUrl = Resolve-BridgeFirstNonEmptyString -Candidates @($OCRApiUrl, 'https://vision.googleapis.com/v1/images:annotate')
    $poUrl = Resolve-BridgeFirstNonEmptyString -Candidates @($PushoverApiUrl, 'https://api.pushover.net/1/messages.json')
    $hasQueryOrFragment = ($sourceUrl.IndexOf('?') -ge 0) -or ($sourceUrl.IndexOf('#') -ge 0)
    $normalizedSourceUrl = if ($hasQueryOrFragment) { $sourceUrl } else { $sourceUrl.TrimEnd('/') + '/' }
    $normalizedBaseImage = if ($hasQueryOrFragment) { $sourceUrl.Split([char[]]@('?', '#'), 2)[0].TrimEnd('/') } else { $sourceUrl.TrimEnd('/') }

    $config = [PSCustomObject]@{
        Urls                      = [PSCustomObject]@{
            Source      = $normalizedSourceUrl
            BaseImage   = $normalizedBaseImage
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
    }
    Assert-BridgeConfigurationTimezoneId -TimezoneIds $config.Defaults.TimezoneIds
    Assert-BridgeConfigurationUrl -Urls $config.Urls

    $config.psobject.TypeNames.Insert(0, 'BridgeWatcher.Configuration')
    return $config
}
