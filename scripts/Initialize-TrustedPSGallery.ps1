<#
.SYNOPSIS
Ensures the PSGallery repository is registered and trusted before installing PowerShell modules.

.DESCRIPTION
Checks whether PSGallery is already registered in PowerShellGet. When missing (for example after a
transient first-run probe failure on a fresh CI runner), retries Register-PSRepository -Default with
jittered backoff until PSGallery is present, then sets InstallationPolicy to Trusted when needed.

.PARAMETER MaxAttempts
Maximum number of registration attempts when PSGallery is missing.

.PARAMETER BaseDelaySeconds
Base delay in seconds multiplied by the attempt number plus random jitter between retries.
#>
[CmdletBinding()]
param(
    [Parameter()]
    [ValidateRange(1, 10)]
    [int]$MaxAttempts = 3,

    [Parameter()]
    [ValidateRange(0, 60)]
    [int]$BaseDelaySeconds = 2
)

$ErrorActionPreference = 'Stop'

<#
.SYNOPSIS
Registers the default PSGallery repository with retry and jittered backoff.

.DESCRIPTION
Calls Register-PSRepository -Default -InstallationPolicy Trusted up to Attempts times, checking
Get-PSRepository after each attempt because PowerShellGet can leave PSRepositories unpopulated
without throwing on transient probe failures.

.PARAMETER Attempts
Maximum number of registration attempts.

.PARAMETER DelaySeconds
Base delay in seconds before retrying after a failed attempt.
#>
function Invoke-PSGalleryRegistration {
    [CmdletBinding()]
    [OutputType([psobject])]
    param(
        [Parameter(Mandatory)]
        [int]$Attempts,

        [Parameter(Mandatory)]
        [int]$DelaySeconds
    )

    $lastError = 'Get-PSRepository returned no PSGallery entry.'
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        if ($attempt -gt 1 -and $DelaySeconds -gt 0) {
            $jitter = Get-Random -Minimum 0 -Maximum 3
            Start-Sleep -Seconds (($DelaySeconds * $attempt) + $jitter)
        }

        try {
            $null = Register-PSRepository -Default -InstallationPolicy Trusted -ErrorAction Stop
        } catch {
            $lastError = $_.Exception.Message
        }

        $registered = Get-PSRepository -Name 'PSGallery' -ErrorAction SilentlyContinue
        if ($registered) {
            return $registered
        }
    }

    throw "PSGallery repository is not available after $Attempts attempt(s): $lastError"
}

<#
.SYNOPSIS
Ensures PSGallery exists and has InstallationPolicy set to Trusted.

.DESCRIPTION
Queries Get-PSRepository for PSGallery, invokes registration with retries when absent, and promotes
InstallationPolicy to Trusted if the repository is currently untrusted.

.PARAMETER MaxAttempts
Maximum number of registration attempts when PSGallery is missing.

.PARAMETER BaseDelaySeconds
Base delay in seconds multiplied by the attempt number plus random jitter between retries.
#>
function Initialize-TrustedPSGallery {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter()]
        [ValidateRange(1, 10)]
        [int]$MaxAttempts = 3,

        [Parameter()]
        [ValidateRange(0, 60)]
        [int]$BaseDelaySeconds = 2
    )

    $repository = Get-PSRepository -Name 'PSGallery' -ErrorAction SilentlyContinue
    if (-not $repository) {
        $repository = Invoke-PSGalleryRegistration -Attempts $MaxAttempts -DelaySeconds $BaseDelaySeconds
    }

    if ($repository.InstallationPolicy -ne 'Trusted') {
        Set-PSRepository -Name 'PSGallery' -InstallationPolicy Trusted -ErrorAction Stop
    }
}

if ($MyInvocation.InvocationName -eq '.') {
    return
}

Initialize-TrustedPSGallery -MaxAttempts $MaxAttempts -BaseDelaySeconds $BaseDelaySeconds
