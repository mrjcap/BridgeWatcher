if (-not (Get-Module -Name 'BridgeWatcher')) {
    $ModulePath = "$PSScriptRoot/modules/BridgeWatcher/BridgeWatcher.psd1"
    if (-not (Test-Path -LiteralPath $ModulePath)) {
        $ModulePath = "$PSScriptRoot/BridgeWatcher/BridgeWatcher.psd1"
    }
    Import-Module -Name $ModulePath -Force -Verbose
}

<#
.SYNOPSIS
Reads one trimmed secret value from an environment variable or ordered candidate secret files.

.DESCRIPTION
Returns the trimmed environment variable when non-whitespace; otherwise scans CandidateNames inside SecretsDir for the first existing regular file with non-whitespace content, safely skipping empty files and directory mounts.

.PARAMETER EnvValue
Optional environment variable value taking precedence over secret files.

.PARAMETER SecretsDir
Directory containing mounted secret files.

.PARAMETER CandidateNames
Ordered secret filenames checked inside SecretsDir.

.OUTPUTS
[string]
#>
function Read-BridgeSecretValue {
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter()][AllowNull()][AllowEmptyString()][string]$EnvValue,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SecretsDir,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string[]]$CandidateNames
    )

    if (-not [string]::IsNullOrWhiteSpace($EnvValue)) {
        return $EnvValue.Trim()
    }
    foreach ($secretName in $CandidateNames) {
        $secretPath = Join-Path -Path $SecretsDir -ChildPath $secretName
        if (-not (Test-Path -LiteralPath $secretPath -PathType Leaf)) {
            continue
        }
        $rawSecret = Get-Content -LiteralPath $secretPath -Raw
        if (-not [string]::IsNullOrWhiteSpace($rawSecret)) {
            return $rawSecret.Trim()
        }
    }
    return $null
}

$SecretsDir = $Env:BRIDGEWATCHER_SECRETS_DIR
if ([string]::IsNullOrWhiteSpace($SecretsDir)) {
    $SecretsDir = '/run/secrets'
}

$API_KEY = Read-BridgeSecretValue -EnvValue $Env:API_KEY -SecretsDir $SecretsDir -CandidateNames @('api_key', 'API_KEY')
$POAPI_KEY = Read-BridgeSecretValue -EnvValue $Env:POAPI_KEY -SecretsDir $SecretsDir -CandidateNames @('pushover_token', 'PUSHOVER_TOKEN')
$POUSER_KEY = Read-BridgeSecretValue -EnvValue $Env:POUSER_KEY -SecretsDir $SecretsDir -CandidateNames @('pushover_user', 'PUSHOVER_USER')

if ([string]::IsNullOrWhiteSpace($API_KEY) -or [string]::IsNullOrWhiteSpace($POAPI_KEY) -or [string]::IsNullOrWhiteSpace($POUSER_KEY)) {
    throw 'One or more secrets are missing or empty'
}

$OutDir = $Env:BRIDGEWATCHER_OUT
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = '/app/logs'
}

$ConfigurationPath = $Env:BRIDGEWATCHER_CONFIG_PATH
if (-not [string]::IsNullOrWhiteSpace($ConfigurationPath)) {
    $ConfigurationPath = $ConfigurationPath.Trim()
    if (-not (Test-Path -LiteralPath $ConfigurationPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("BRIDGEWATCHER_CONFIG_PATH does not point to a file: $ConfigurationPath", $ConfigurationPath)
    }
    $Configuration = New-BridgeConfiguration -ConfigurationPath $ConfigurationPath
    $rawConfigJson = Get-Content -LiteralPath $ConfigurationPath -Raw -Encoding utf8 | ConvertFrom-Json
    $hasMaxIterationsOverride = ($null -ne $rawConfigJson.PSObject.Properties['Defaults']) -and ($null -ne $rawConfigJson.Defaults.PSObject.Properties['MaxIterations'])
    $hasLogDirectoryOverride = ($null -ne $rawConfigJson.PSObject.Properties['Defaults']) -and ($null -ne $rawConfigJson.Defaults.PSObject.Properties['LogDirectory'])
    if (-not $hasMaxIterationsOverride) {
        $Configuration.Defaults.MaxIterations = 0
    }
    if (-not $hasLogDirectoryOverride) {
        $Configuration.Defaults.LogDirectory = $OutDir
    }
} else {
    $Configuration = New-BridgeConfiguration -DefaultIntervalSeconds 300 -DefaultMaxIterations 0 -LogDirectory $OutDir
}
$EffectiveOutDir = $Configuration.Defaults.LogDirectory
if (-not (Test-Path -LiteralPath $EffectiveOutDir)) {
    New-Item -ItemType Directory -Path $EffectiveOutDir -Force | Out-Null
}
if (Test-Path -LiteralPath '/tmp' -PathType Container) {
    try {
        $healthMaxMinutes = [Math]::Max(10, [int][Math]::Ceiling(($Configuration.Defaults.IntervalSeconds * 2) / 60.0))
        [System.IO.File]::WriteAllText('/tmp/.bridgewatcher-health', "$EffectiveOutDir|$healthMaxMinutes`n", [System.Text.UTF8Encoding]::new($false))
    } catch {
        $null = $_
    }
}
try {
    $startBridgeStatusMonitorSplat = @{
        Configuration   = $Configuration
        IntervalSeconds = $Configuration.Defaults.IntervalSeconds
        MaxIterations   = $Configuration.Defaults.MaxIterations
        OutputFile      = (Join-Path -Path $EffectiveOutDir -ChildPath 'bridge_status.json')
        ApiKey          = $API_KEY
        PoApiKey        = $POAPI_KEY
        PoUserKey       = $POUSER_KEY
        Verbose         = $true
    }
    Get-BridgeStatusMonitor @startBridgeStatusMonitorSplat
} catch {
    Write-Error -Message "Monitor failed: $_" -ErrorAction Continue
    try {
        Send-BridgePushover -Configuration $Configuration -PoUserKey $POUSER_KEY -PoApiKey $POAPI_KEY -Message "⚠️ BridgeWatcher monitor failed: $($_.Exception.Message)" -Title 'BridgeWatcher Alert' -Priority 1
    } catch {
        Write-Warning -Message "Failed to send failure alert: $($_.Exception.Message)"
    }
    exit 1
}

