BeforeAll -ScriptBlock {
    Import-Module -Name 'PowerShellGet' -ErrorAction Stop
    $script:ScriptPath = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '../scripts/Initialize-TrustedPSGallery.ps1'))
    . $script:ScriptPath
}

Describe -Name 'Initialize-TrustedPSGallery' -Fixture {
    It -Name 'Skips registration and trust update when PSGallery is already trusted' -Test {
        Mock -CommandName Get-PSRepository -MockWith { [pscustomobject]@{ Name = 'PSGallery'; InstallationPolicy = 'Trusted' } }
        Mock -CommandName Register-PSRepository -MockWith {}
        Mock -CommandName Set-PSRepository -MockWith {}

        Initialize-TrustedPSGallery -MaxAttempts 2 -BaseDelaySeconds 0

        Should -Invoke -CommandName Register-PSRepository -Times 0 -Exactly -Scope It
        Should -Invoke -CommandName Set-PSRepository -Times 0 -Exactly -Scope It
    }

    It -Name 'Trusts an existing untrusted PSGallery without re-registering it' -Test {
        Mock -CommandName Get-PSRepository -MockWith { [pscustomobject]@{ Name = 'PSGallery'; InstallationPolicy = 'Untrusted' } }
        Mock -CommandName Register-PSRepository -MockWith {}
        Mock -CommandName Set-PSRepository -MockWith {}

        Initialize-TrustedPSGallery -MaxAttempts 2 -BaseDelaySeconds 0

        Should -Invoke -CommandName Register-PSRepository -Times 0 -Exactly -Scope It
        Should -Invoke -CommandName Set-PSRepository -Times 1 -Exactly -Scope It -ParameterFilter {
            $Name -eq 'PSGallery' -and $InstallationPolicy -eq 'Trusted'
        }
    }

    It -Name 'Retries with jittered backoff when registration throws transiently and succeeds as trusted' -Test {
        $script:regState = @{ Ready = $false; Calls = 0 }
        Mock -CommandName Get-PSRepository -MockWith {
            if ($script:regState.Ready) {
                return [pscustomobject]@{ Name = 'PSGallery'; InstallationPolicy = 'Trusted' }
            }
            return $null
        }
        Mock -CommandName Register-PSRepository -MockWith {
            $script:regState.Calls++
            if ($script:regState.Calls -eq 1) {
                throw 'Transient gallery probe failure.'
            }
            $script:regState.Ready = $true
        }
        Mock -CommandName Get-Random -MockWith { return 1 }
        Mock -CommandName Start-Sleep -MockWith {}
        Mock -CommandName Set-PSRepository -MockWith {}

        Initialize-TrustedPSGallery -MaxAttempts 3 -BaseDelaySeconds 2

        Should -Invoke -CommandName Register-PSRepository -Times 2 -Exactly -Scope It
        Should -Invoke -CommandName Start-Sleep -Times 1 -Exactly -Scope It -ParameterFilter { $Seconds -eq 5 }
        Should -Invoke -CommandName Set-PSRepository -Times 0 -Exactly -Scope It
    }

    It -Name 'Promotes trust when silent registration eventually registers PSGallery as untrusted' -Test {
        $script:silentState = @{ Ready = $false; Calls = 0 }
        Mock -CommandName Get-PSRepository -MockWith {
            if ($script:silentState.Ready) {
                return [pscustomobject]@{ Name = 'PSGallery'; InstallationPolicy = 'Untrusted' }
            }
            return $null
        }
        Mock -CommandName Register-PSRepository -MockWith {
            $script:silentState.Calls++
            if ($script:silentState.Calls -ge 2) {
                $script:silentState.Ready = $true
            }
        }
        Mock -CommandName Start-Sleep -MockWith {}
        Mock -CommandName Set-PSRepository -MockWith {}

        Initialize-TrustedPSGallery -MaxAttempts 2 -BaseDelaySeconds 0

        Should -Invoke -CommandName Register-PSRepository -Times 2 -Exactly -Scope It
        Should -Invoke -CommandName Start-Sleep -Times 0 -Exactly -Scope It
        Should -Invoke -CommandName Set-PSRepository -Times 1 -Exactly -Scope It -ParameterFilter {
            $Name -eq 'PSGallery' -and $InstallationPolicy -eq 'Trusted'
        }
    }

    It -Name 'Throws with the last error when PSGallery remains unavailable across all attempts' -Test {
        Mock -CommandName Get-PSRepository -MockWith { return $null }
        Mock -CommandName Register-PSRepository -MockWith { throw 'Gallery unreachable.' }
        Mock -CommandName Start-Sleep -MockWith {}

        { Initialize-TrustedPSGallery -MaxAttempts 2 -BaseDelaySeconds 0 } |
            Should -Throw -ExpectedMessage '*after 2 attempt(s)*Gallery unreachable.*'
        Should -Invoke -CommandName Register-PSRepository -Times 2 -Exactly -Scope It
    }

    It -Name 'Executes directly as a script when PSGallery is already trusted' -Test {
        Mock -CommandName Get-PSRepository -MockWith { [pscustomobject]@{ Name = 'PSGallery'; InstallationPolicy = 'Trusted' } }
        Mock -CommandName Register-PSRepository -MockWith {}
        Mock -CommandName Set-PSRepository -MockWith {}

        & $script:ScriptPath -MaxAttempts 1 -BaseDelaySeconds 0

        Should -Invoke -CommandName Register-PSRepository -Times 0 -Exactly -Scope It
        Should -Invoke -CommandName Set-PSRepository -Times 0 -Exactly -Scope It
    }
}
