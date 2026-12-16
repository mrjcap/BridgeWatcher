BeforeDiscovery -Scriptblock {
    $contractPath = Join-Path -Path $PSScriptRoot -ChildPath 'api-contract.json'
    $rawContract = Get-Content -LiteralPath $contractPath -Raw -Encoding utf8
    $parsedContract = $rawContract | ConvertFrom-Json -AsHashtable
    $script:ContractCases = @(
        foreach ($cmdName in ($parsedContract.Keys | Sort-Object)) {
            @{
                CommandName = $cmdName
                Expected    = $parsedContract[$cmdName]
            }
        }
    )
}

Describe -Name 'Public API Contract Guardrail (BW-01)' -Fixture {
    BeforeAll -Scriptblock {
        $script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..'))
        $script:ManifestPath = Join-Path -Path $script:RepoRoot -ChildPath 'BridgeWatcher' -AdditionalChildPath 'BridgeWatcher.psd1'
        $script:ContractPath = Join-Path -Path $PSScriptRoot -ChildPath 'api-contract.json'
        Import-Module -Name $script:ManifestPath -Force
        $script:ExpectedContract = (Get-Content -LiteralPath $script:ContractPath -Raw -Encoding utf8) | ConvertFrom-Json -AsHashtable
        $script:CommonParameters = [System.Management.Automation.PSCmdlet]::CommonParameters + [System.Management.Automation.PSCmdlet]::OptionalCommonParameters
    }

    It -Name 'Exports the exact frozen command set in BridgeWatcher.psd1' -Test {
        $actualNames = @(Get-Command -Module 'BridgeWatcher' | Select-Object -ExpandProperty 'Name' | Sort-Object)
        $expectedNames = @($script:ExpectedContract.Keys | Sort-Object)
        $actualNames.Count | Should -BeGreaterThan -ExpectedValue 0
        ($actualNames -join ',') | Should -BeExactly -ExpectedValue ($expectedNames -join ',')
    }

    It -Name 'Preserves OutputTypes and parameter contract for <CommandName>' -ForEach $script:ContractCases -Test {
        $cmd = Get-Command -Name $CommandName -Module 'BridgeWatcher' -ErrorAction Stop
        $actualOut = @($cmd.OutputType | ForEach-Object -Process { $_.Name } | Sort-Object -Unique)
        $expectedOut = @($Expected['OutputTypes'] | Sort-Object -Unique)
        ($actualOut -join ',') | Should -BeExactly -ExpectedValue ($expectedOut -join ',')

        $actualParamNames = @($cmd.Parameters.Keys | Where-Object -FilterScript { $_ -notin $script:CommonParameters } | Sort-Object)
        $expectedParamMap = $Expected['Parameters']
        $expectedParamNames = @($expectedParamMap.Keys | Sort-Object)
        ($actualParamNames -join ',') | Should -BeExactly -ExpectedValue ($expectedParamNames -join ',')

        foreach ($paramName in $expectedParamNames) {
            $meta = $cmd.Parameters[$paramName]
            $expParam = $expectedParamMap[$paramName]
            $meta.ParameterType.FullName | Should -BeExactly -ExpectedValue ([string]$expParam['Type'])

            $mandatory = $false
            $fromPipe = $false
            $fromPipeByName = $false
            foreach ($attr in $meta.Attributes) {
                if ($attr -is [System.Management.Automation.ParameterAttribute]) {
                    if ($attr.Mandatory) { $mandatory = $true }
                    if ($attr.ValueFromPipeline) { $fromPipe = $true }
                    if ($attr.ValueFromPipelineByPropertyName) { $fromPipeByName = $true }
                }
            }
            $mandatory | Should -Be -ExpectedValue ([bool]$expParam['Mandatory'])
            $fromPipe | Should -Be -ExpectedValue ([bool]$expParam['ValueFromPipeline'])
            $fromPipeByName | Should -Be -ExpectedValue ([bool]$expParam['ValueFromPipelineByPropertyName'])

            $actualAliases = @($meta.Aliases | Sort-Object)
            $expectedAliases = @($expParam['Aliases'] | Sort-Object)
            ($actualAliases -join ',') | Should -BeExactly -ExpectedValue ($expectedAliases -join ',')
        }
    }
}
