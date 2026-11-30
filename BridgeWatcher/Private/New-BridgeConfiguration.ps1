<#
.SYNOPSIS
Validates numeric bounds and required string settings on configuration defaults loaded from overrides.

.DESCRIPTION
Ensures IntervalSeconds, MaxIterations, MaxConsecutiveFailures, HttpRequestTimeout, MaxWaitTimeMinutes, JsonDepth, and LogDirectory remain valid after merging external configuration overrides.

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
        IntervalSeconds        = @(1, 3600)
        MaxIterations          = @(0, 1000)
        MaxConsecutiveFailures = @(1, 1440)
        HttpRequestTimeout     = @(1, 3600)
        MaxWaitTimeMinutes     = @(1, 120)
        JsonDepth              = @(1, 20)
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
    $logDir = $Defaults.LogDirectory
    if ($logDir -isnot [string] -or [string]::IsNullOrWhiteSpace($logDir)) {
        throw [System.ArgumentException]::new(
            'Configuration Defaults.LogDirectory must be a non-empty string.',
            'LogDirectory'
        )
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

    if (-not (Test-Path -LiteralPath $ConfigurationPath)) {
        throw [System.IO.FileNotFoundException]::new("Configuration file not found: $ConfigurationPath", $ConfigurationPath)
    }
    $rawJson = Get-Content -LiteralPath $ConfigurationPath -Raw -Encoding utf8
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
        [string]$LogDirectory = '',

        [Parameter()]
        [string]$ConfigurationPath = ''
    )

    $testDriveLog = if (Test-Path -Path 'TestDrive:\') { 'TestDrive:\logs' } else { '' }
    $defaultLogDir = Join-Path -Path (Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent) -ChildPath 'logs'
    $LogDirectory = @($LogDirectory, $Env:BRIDGEWATCHER_OUT, $testDriveLog, $defaultLogDir) |
        Where-Object -FilterScript { -not [string]::IsNullOrWhiteSpace($_) } |
        ForEach-Object -Process { $_.Trim() } |
        Select-Object -First 1

    $sourceUrl = @($BaseUrl, 'https://www.topvision.gr/dioriga') | Where-Object -FilterScript { $_ } | Select-Object -First 1
    $ocrUrl = @($OCRApiUrl, 'https://vision.googleapis.com/v1/images:annotate') | Where-Object -FilterScript { $_ } | Select-Object -First 1
    $poUrl = @($PushoverApiUrl, 'https://api.pushover.net/1/messages.json') | Where-Object -FilterScript { $_ } | Select-Object -First 1

    $config = [PSCustomObject]@{
        Urls                      = [PSCustomObject]@{
            Source      = $sourceUrl.TrimEnd('/') + '/'
            BaseImage   = $sourceUrl.TrimEnd('/')
            OCRApi      = $ocrUrl
            PushoverApi = $poUrl
        }
        Defaults                  = [PSCustomObject]@{
            IntervalSeconds        = $DefaultIntervalSeconds
            MaxIterations          = $DefaultMaxIterations
            MaxConsecutiveFailures = $MaxConsecutiveFailures
            JsonDepth              = 5
            MaxWaitTimeMinutes     = 12
            HttpRequestTimeout     = 60
            LogDirectory           = $LogDirectory
            TimezoneIds            = @('GTB Standard Time', 'Europe/Athens')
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

    $config.psobject.TypeNames.Insert(0, 'BridgeWatcher.Configuration')
    return $config
}
