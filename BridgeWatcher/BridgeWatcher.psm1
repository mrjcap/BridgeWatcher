Set-StrictMode -Version Latest

$publicFiles = Get-ChildItem -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'Public') -Filter '*.ps1' -File
foreach ($file in $publicFiles) {
    . $file.FullName
}

$privateFiles = Get-ChildItem -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'Private') -Filter '*.ps1' -File
foreach ($file in $privateFiles) {
    . $file.FullName
}
