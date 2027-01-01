BeforeDiscovery -Scriptblock {
    $rootPath = Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath "..\..\BridgeWatcher")
    $script:ApiValidationFiles = @(Get-ChildItem -Path (Join-Path -Path $rootPath -ChildPath "Public\*.ps1"), (Join-Path -Path $rootPath -ChildPath "Private\*.ps1") | Sort-Object -Property Name | ForEach-Object -Process {
        @{
            Name     = $_.Name
            FullName = $_.FullName
        }
    })
}

Describe -Name "API Contract Validation Strictness" -Fixture {
    Context -Name "<Name>" -ForEach $script:ApiValidationFiles -Fixture {
        BeforeAll -Scriptblock {
            $script:ast = [System.Management.Automation.Language.Parser]::ParseFile($FullName, [ref]$null, [ref]$null)
            $script:paramBlocks = $script:ast.FindAll({ $args[0] -is [System.Management.Automation.Language.ParamBlockAst] }, $true)
        }

        It -Name "Should not have mandatory string parameters without ValidateNotNullOrEmpty" -Test {
            $script:ast.Extent.Text.Length | Should -BeGreaterThan -ExpectedValue 0
            $violations = @()
            foreach ($block in $script:paramBlocks) {
                foreach ($param in $block.Parameters) {
                    if ($param.StaticType.FullName -eq 'System.String') {
                        $isMandatory = $false
                        foreach ($attr in $param.Attributes) {
                            if ($attr.TypeName.FullName -eq 'Parameter' -or $attr.TypeName.FullName -eq 'System.Management.Automation.ParameterAttribute') {
                                $mandatoryArg = $attr.NamedArguments | Where-Object -FilterScript { $_.ArgumentName -eq 'Mandatory' }
                                if ($mandatoryArg) {
                                    if ($mandatoryArg.Argument -is [System.Management.Automation.Language.ConstantExpressionAst]) {
                                        $isMandatory = [bool]$mandatoryArg.Argument.Value
                                    } else {
                                        $isMandatory = $true
                                    }
                                }
                            }
                        }

                        if ($isMandatory) {
                            $hasValidateNotNullOrEmpty = $false
                            foreach ($attr in $param.Attributes) {
                                if ($attr.TypeName.FullName -in @('ValidateNotNullOrEmpty', 'System.Management.Automation.ValidateNotNullOrEmptyAttribute', 'AllowEmptyString', 'System.Management.Automation.AllowEmptyStringAttribute')) {
                                    $hasValidateNotNullOrEmpty = $true
                                }
                            }
                            if (-not $hasValidateNotNullOrEmpty) {
                                $violations += $param.Name.VariablePath.UserPath
                            }
                        }
                    }
                }
            }
            $violations.Count | Should -Be -ExpectedValue 0 -Because ($violations -join '; ')
        }

        It -Name "Should have consistent validation attributes for sibling string parameters" -Test {
            $script:ast.Extent.Text.Length | Should -BeGreaterThan -ExpectedValue 0
            $violations = @()
            foreach ($block in $script:paramBlocks) {
                $stringParams = @()
                foreach ($param in $block.Parameters) {
                    if ($param.StaticType.FullName -eq 'System.String') {
                        $stringParams += $param
                    }
                }

                if ($stringParams.Count -gt 1) {
                    $validated = @()
                    $unvalidated = @()
                    foreach ($param in $stringParams) {
                        $hasValidation = $false
                        foreach ($attr in $param.Attributes) {
                            $attrName = $attr.TypeName.FullName
                            if ($attrName -like 'Validate*' -or $attrName -in @('AllowNull', 'AllowNullAttribute', 'AllowEmptyString', 'AllowEmptyStringAttribute')) {
                                $hasValidation = $true
                            }
                        }
                        if ($hasValidation) {
                            $validated += $param.Name.VariablePath.UserPath
                        } else {
                            $unvalidated += $param.Name.VariablePath.UserPath
                        }
                    }

                    if ($validated.Count -gt 0 -and $unvalidated.Count -gt 0) {
                        $violations += "Inconsistent sibling validation: Validated ($($validated -join ', ')), Unvalidated ($($unvalidated -join ', '))"
                    }
                }
            }
            $violations.Count | Should -Be -ExpectedValue 0 -Because ($violations -join '; ')
        }
    }
}
