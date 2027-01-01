Set-StrictMode -Version Latest

$privateFiles = Get-ChildItem -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'Private') -Filter '*.ps1' -File |
    Sort-Object -Property Name
foreach ($file in $privateFiles) {
    . $file.FullName
}

$publicFiles = Get-ChildItem -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'Public') -Filter '*.ps1' -File |
    Sort-Object -Property Name
foreach ($file in $publicFiles) {
    . $file.FullName
}

Export-ModuleMember -Function @(
    'Get-BridgeStatus',
    'Get-BridgePreviousStatus',
    'Update-BridgeStatus',
    'Invoke-BridgeStatusComparison',
    'Send-BridgePushover',
    'Get-BridgeStatusMonitor',
    'New-BridgeConfiguration'
)
