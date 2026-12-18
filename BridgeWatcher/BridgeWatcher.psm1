Set-StrictMode -Version Latest

$publicFiles = Get-ChildItem -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'Public') -Filter '*.ps1' -File -ErrorAction Stop
foreach ($file in $publicFiles) {
    . $file.FullName
}

$privateFiles = Get-ChildItem -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'Private') -Filter '*.ps1' -File -ErrorAction Stop
foreach ($file in $privateFiles) {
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
