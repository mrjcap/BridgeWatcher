Describe -Name 'Release download integrity checks' -Fixture {
    BeforeAll -Scriptblock {
        $script:root = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..'))
        $script:dockerfile = Get-Content -Path (Join-Path -Path $script:root -ChildPath 'Docker/Dockerfile') -Raw
        $script:ci = Get-Content -Path (Join-Path -Path $script:root -ChildPath '.github/workflows/ci.yml') -Raw
        $script:renovate = Get-Content -Path (Join-Path -Path $script:root -ChildPath 'renovate.json') -Raw | ConvertFrom-Json
    }

    Context -Name 'PowerShell in the Docker image' -Fixture {
        It -Name 'Has no hand-maintained digest next to the version' -Test {
            $script:dockerfile | Should -Not -Match -RegularExpression 'ARG\s+POWERSHELL_SHA256'
        }

        It -Name 'Verifies the tarball against the release hashes.sha256 and aborts when no digest is found' -Test {
            $script:dockerfile | Should -Match -RegularExpression 'releases/download/v\$\{POWERSHELL_VERSION\}'
            $script:dockerfile | Should -Match -RegularExpression 'hashes\.sha256'
            $script:dockerfile | Should -Match -RegularExpression 'test -n "\$\{POWERSHELL_SHA256\}"'
            $script:dockerfile | Should -Match -RegularExpression 'sha256sum\s+-c\s+-'
        }

        It -Name 'Decodes the UTF-16 checksum file published with PowerShell releases' -Test {
            $script:dockerfile | Should -Match -RegularExpression 'iconv -f UTF-16 -t UTF-8'
        }

        It -Name 'Keeps the Renovate directive that tracks POWERSHELL_VERSION' -Test {
            $script:dockerfile | Should -Match -RegularExpression '# renovate: datasource=github-releases depName=PowerShell/PowerShell\r?\nARG POWERSHELL_VERSION='
        }
    }

    Context -Name 'Codacy coverage reporter in CI' -Fixture {
        It -Name 'Has no hand-maintained digest next to the version' -Test {
            $script:ci | Should -Not -Match -RegularExpression 'CODACY_REPORTER_SHA256'
        }

        It -Name 'Verifies the binary against the SHA512SUM published with the release' -Test {
            $script:ci | Should -Match -RegularExpression 'codacy-coverage-reporter-linux\.SHA512SUM'
            $script:ci | Should -Match -RegularExpression 'sha512sum -c -'
            $script:ci | Should -Match -RegularExpression 'verify_reporter\s*\r?\n\s+fi'
        }

        It -Name 'Lets Renovate bump CODACY_REPORTER_VERSION' -Test {
            $manager = $script:renovate.customManagers | Where-Object -FilterScript { $_.matchStrings -match 'CODACY_REPORTER_VERSION' }
            $manager | Should -Not -BeNullOrEmpty
            $sample = "  # renovate: datasource=github-releases depName=codacy/codacy-coverage-reporter`n  CODACY_REPORTER_VERSION: '14.1.3'"
            $sample | Should -Match -RegularExpression $manager.matchStrings[0]
        }
    }

    Context -Name 'Pinned test modules and E2E fixture container image in Renovate' -Fixture {
        It -Name 'Lets Renovate bump Pester and PSScriptAnalyzer versions across workflows' -Test {
            $manager = $script:renovate.customManagers | Where-Object -FilterScript { ($_.matchStrings -join "`n") -match 'PESTER\|PSSA' }
            $manager | Should -Not -BeNullOrEmpty
            $pesterSample = "  # renovate: datasource=nuget depName=Pester registryUrl=https://www.powershellgallery.com/api/v2`n  PESTER_VERSION: '6.2.0'"
            $pssaSample = "  # renovate: datasource=nuget depName=PSScriptAnalyzer registryUrl=https://www.powershellgallery.com/api/v2`n  PSSA_VERSION: '1.25.0'"
            $pesterSample | Should -Match -RegularExpression $manager.matchStrings[0]
            $pssaSample | Should -Match -RegularExpression $manager.matchStrings[0]
        }

        It -Name 'Lets Renovate bump E2E_FIXTURE_IMAGE atomically across workflows and run-contract-parity.sh' -Test {
            $manager = $script:renovate.customManagers | Where-Object -FilterScript { ($_.matchStrings -join "`n") -match 'E2E_FIXTURE_IMAGE' }
            $manager | Should -Not -BeNullOrEmpty
            $digest = 'sha256:' + ('a' * 64)
            $yamlSample = "          E2E_FIXTURE_IMAGE: ghcr.io/astral-sh/uv:python3.13-alpine@$digest"
            $shSample = "E2E_FIXTURE_IMAGE=`"`${E2E_FIXTURE_IMAGE:-ghcr.io/astral-sh/uv:python3.13-alpine@$digest}`""
            $yamlSample | Should -Match -RegularExpression $manager.matchStrings[0]
            $shSample | Should -Match -RegularExpression $manager.matchStrings[1]
            $groupRule = $script:renovate.packageRules | Where-Object -FilterScript { $_.groupName -eq 'E2E fixture container image' }
            $groupRule | Should -Not -BeNullOrEmpty
            $groupRule.matchPackageNames | Should -Contain -ExpectedValue 'ghcr.io/astral-sh/uv'
        }

        It -Name 'Pins CODACY_ANALYSIS_CLI_IMAGE by digest in codequality.yml and tracks it in Renovate' -Test {
            $codeQualityPath = Join-Path -Path $PSScriptRoot -ChildPath '../.github/workflows/codequality.yml'
            $codeQuality = Get-Content -LiteralPath $codeQualityPath -Raw -Encoding utf8
            $codeQuality | Should -Not -Match -RegularExpression 'codacy/codacy-analysis-cli-action'
            $codeQuality | Should -Match -RegularExpression 'CODACY_ANALYSIS_CLI_IMAGE:\s*codacy/codacy-analysis-cli:[^\s@]+@sha256:[0-9a-f]{64}'

            $manager = $script:renovate.customManagers | Where-Object -FilterScript { ($_.matchStrings -join "`n") -match 'CODACY_ANALYSIS_CLI_IMAGE' }
            $manager | Should -Not -BeNullOrEmpty
            $codeQuality | Should -Match -RegularExpression $manager.matchStrings[0]
        }
    }
}
