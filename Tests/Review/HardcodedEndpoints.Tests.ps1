BeforeDiscovery -Scriptblock {
    $modulePath = Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath "..\..\BridgeWatcher")
    $publicPath = Join-Path -Path $modulePath -ChildPath "Public"
    $privatePath = Join-Path -Path $modulePath -ChildPath "Private"
    $script:EndpointReviewFiles = @(Get-ChildItem -Path $publicPath, $privatePath -Recurse -Filter *.ps1 | Sort-Object -Property Name | ForEach-Object -Process {
        @{
            Name     = $_.Name
            FullName = $_.FullName
        }
    })
}

Describe -Name "Hardcoded Service Endpoints in Defaults Review" -Fixture {
    Context -Name "<Name>" -ForEach $script:EndpointReviewFiles -Fixture {
        It -Name "Should not contain hardcoded URLs, file paths, or API endpoints as default values" -Test {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($FullName, [ref]$null, [ref]$null)
            $ast.Extent.Text.Length | Should -BeGreaterThan -ExpectedValue 0
            $params = $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.ParameterAst] }, $true)
            $violations = @()

            foreach ($p in $params) {
                if ($p.DefaultValue) {
                    $stringNodes = $p.DefaultValue.FindAll({
                        $args[0] -is [System.Management.Automation.Language.StringConstantExpressionAst] -or
                        $args[0] -is [System.Management.Automation.Language.ExpandableStringExpressionAst]
                    }, $true)

                    foreach ($node in $stringNodes) {
                        $val = $node.Value
                        if ($val) {
                            $isUrl = $val -match 'https?://'
                            $isPath = ($val -match '^[a-zA-Z]:[\\/]') -or ($val -match '^\\\\[a-zA-Z0-9]') -or ($val -match '^/[a-zA-Z0-9_-]+/[a-zA-Z0-9_.-]+')
                            if ($isUrl -or $isPath) {
                                $violations += [PSCustomObject]@{
                                    Parameter    = $p.Name.VariablePath.UserPath
                                    DefaultValue = $p.DefaultValue.Extent.Text
                                    MatchedValue = $val
                                    Type         = if ($isUrl) { "URL" } else { "Path" }
                                }
                            }
                        }
                    }
                }
            }

            if ($violations.Count -gt 0) {
                $details = $violations | ForEach-Object -Process {
                    "Parameter '$($_.Parameter)' has default value '$($_.DefaultValue)' containing hardcoded $($_.Type) '$($_.MatchedValue)'"
                }
                throw "Found violations in ${Name}:`n$($details -join "`n")"
            }

            $violations.Count | Should -Be -ExpectedValue 0
        }
    }
}
