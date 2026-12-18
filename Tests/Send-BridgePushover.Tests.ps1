Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

Describe -Name 'Send-Pushover' -Fixture {
    BeforeAll -Scriptblock {
        $script:Config = New-BridgeConfiguration
    }

    It -Name 'Καλεί helper functions και στέλνει μήνυμα' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith {
            return @{ status = 'ok' }
        }
        Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }
        $sendPushoverSplat = @{
            PoUserKey = 'U'
            PoApiKey  = 'T'
            Message   = 'hello'
        }
        Send-BridgePushover @sendPushoverSplat -Configuration $script:Config
        Should -Invoke -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -Times 1 -Exactly -ParameterFilter {
            $Payload.token -eq 'T' -and $Payload.user -eq 'U' -and $Payload.message -eq 'hello'
        }
    }

    It -Name 'Γράφει error log και ρίχνει terminating error όταν αποτυγχάνει η αποστολή' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith { throw 'API Error' }
        Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }

        $sendPushoverSplat = @{
            PoUserKey = 'U'
            PoApiKey  = 'T'
            Message   = 'hello'
        }

        { Send-BridgePushover @sendPushoverSplat -Configuration $script:Config } | Should -Throw -ExpectedMessage '*Αποτυχία αποστολής Pushover*'

        Should -Invoke -ModuleName BridgeWatcher -CommandName Write-BridgeLog -ParameterFilter {
            $Stage -eq 'Σφάλμα' -and $Message -like '*Αποτυχία αποστολής Pushover*'
        } -Times 1 -Exactly -Scope It
    }

    It -Name 'Αποδέχεται έγκυρο URL με https' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith { return @{ status = 'ok' } }
        Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }

        $sendPushoverSplat = @{
            PoUserKey = 'U'
            PoApiKey  = 'T'
            Message   = 'hello'
            Url       = 'https://example.com'
        }

        { Send-BridgePushover @sendPushoverSplat -Configuration $script:Config } | Should -Not -Throw
    }

    It -Name 'Rejects a plaintext notification link before sending' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith { return @{ status = 'ok' } }
        Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }

        $sendPushoverSplat = @{
            PoUserKey = 'U'
            PoApiKey  = 'T'
            Message   = 'hello'
            Url       = ([UriBuilder]::new('http', 'example.com').Uri.AbsoluteUri)
        }

        { Send-BridgePushover @sendPushoverSplat -Configuration $script:Config } | Should -Throw -ExpectedMessage '*HTTPS*'
        Should -Invoke -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -Times 0 -Exactly -Scope It
    }

    It -Name 'Απορρίπτει άκυρο URL (<BadUrl>)' -TestCases @(
        @{ BadUrl = 'invalid-url' }
        @{ BadUrl = 'https://bad url with spaces' }
        @{ BadUrl = 'https://user:secret@example.com/status' }
        @{ BadUrl = 'ftp://example.com/status' }
    ) -Test {
        param([string]$BadUrl)
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith { throw 'Unexpected notification' }
        $sendPushoverSplat = @{
            PoUserKey = 'U'
            PoApiKey  = 'T'
            Message   = 'hello'
            Url       = $BadUrl
        }

        { Send-BridgePushover @sendPushoverSplat -Configuration $script:Config } | Should -Throw -ExpectedMessage '*HTTPS*'
        Should -Not -Invoke -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -Scope It
    }

    It -Name 'Preserves PushoverSendError when catch-block error logging fails' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith { throw [System.Exception]::new('Pushover 500') }
        Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Log disk full') }
        Mock -ModuleName BridgeWatcher -CommandName Write-Warning -MockWith {}

        { Send-BridgePushover -PoUserKey 'U' -PoApiKey 'T' -Message 'hello' -Configuration $script:Config } | Should -Throw -ErrorId '*PushoverSendError*'
        Should -Invoke -ModuleName BridgeWatcher -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Log disk full*' }
    }

    It -Name 'Περνάει όλες τις προαιρετικές παραμέτρους στο payload' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith {
            return @{ status = 'ok' }
        }
        Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }

        $sendPushoverSplat = @{
            PoUserKey = 'U'
            PoApiKey  = 'T'
            Message   = 'hello'
            Device    = 'myphone'
            Title     = 'Test Title'
            Url       = 'https://example.com'
            UrlTitle  = 'Click Here'
            Priority  = 1
            Sound     = 'siren'
        }

        Send-BridgePushover @sendPushoverSplat -Configuration $script:Config

        Should -Invoke -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -Times 1 -Exactly -ParameterFilter {
            $Payload.device -eq 'myphone' -and
            $Payload.title -eq 'Test Title' -and
            $Payload.url -eq 'https://example.com' -and
            $Payload.url_title -eq 'Click Here' -and
            $Payload.priority -eq 1 -and
            $Payload.sound -eq 'siren'
        }
    }

    It -Name 'Απορρίπτει Priority 2 (Emergency) όταν λείπουν τα Retry και Expire' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith { return @{ status = 'ok' } }
        Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }

        { Send-BridgePushover -PoUserKey 'U' -PoApiKey 'T' -Message 'emergency' -Priority 2 -Configuration $script:Config } | Should -Throw -ExpectedMessage '*Retry*Expire*'
        { Send-BridgePushover -PoUserKey 'U' -PoApiKey 'T' -Message 'emergency' -Priority 2 -Retry 60 -Configuration $script:Config } | Should -Throw -ExpectedMessage '*Retry*Expire*'
        { Send-BridgePushover -PoUserKey 'U' -PoApiKey 'T' -Message 'emergency' -Priority 2 -Expire 3600 -Configuration $script:Config } | Should -Throw -ExpectedMessage '*Retry*Expire*'
        Should -Not -Invoke -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -Scope It
    }

    It -Name 'Classifies missing Priority 2 Retry/Expire parameters as InvalidArgument rather than ConnectionError' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith { return @{ status = 'ok' } }
        Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }

        $err = $null
        try {
            Send-BridgePushover -PoUserKey 'U' -PoApiKey 'T' -Message 'emergency' -Priority 2 -Configuration $script:Config
        } catch {
            $err = $_
        }

        $err | Should -Not -BeNullOrEmpty
        $err.Exception | Should -BeOfType -ExpectedType ([System.ArgumentException])
        $err.CategoryInfo.Category | Should -Be -ExpectedValue ([System.Management.Automation.ErrorCategory]::InvalidArgument)
        ($err.FullyQualifiedErrorId -split ',')[0] | Should -BeExactly -ExpectedValue 'PushoverEmergencyParamsMissing'
        Should -Not -Invoke -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -Scope It
    }

    It -Name 'Περνάει τα retry και expire στο payload όταν Priority είναι 2' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith {
            return @{ status = 'ok' }
        }
        Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }

        $sendPushoverSplat = @{
            PoUserKey     = 'U'
            PoApiKey      = 'T'
            Message       = 'emergency bridge alert'
            Priority      = 2
            Retry         = 60
            Expire        = 3600
            Configuration = $script:Config
        }

        Send-BridgePushover @sendPushoverSplat

        Should -Invoke -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -Times 1 -Exactly -ParameterFilter {
            $Payload.priority -eq 2 -and
            $Payload.retry -eq 60 -and
            $Payload.expire -eq 3600
        }
    }

    It -Name 'Honors caller WhatIfPreference and explicit WhatIf switches without sending requests' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith { return @{ status = 1 } }

        $prevWhatIf = $WhatIfPreference
        try {
            $WhatIfPreference = $true
            Send-BridgePushover -Configuration $script:Config -PoUserKey 'u' -PoApiKey 'k' -Message 'skip via preference'
            Should -Invoke -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -Times 0 -Exactly -Scope It

            Send-BridgePushover -Configuration $script:Config -PoUserKey 'u' -PoApiKey 'k' -Message 'override preference' -WhatIf:$false
            Should -Invoke -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -Times 1 -Exactly -Scope It

            $WhatIfPreference = $false
            Send-BridgePushover -Configuration $script:Config -PoUserKey 'u' -PoApiKey 'k' -Message 'skip via switch' -WhatIf
            Should -Invoke -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -Times 1 -Exactly -Scope It
        } finally {
            $WhatIfPreference = $prevWhatIf
        }
    }

    It -Name 'Accepts valid Pushover low priority <PriorityValue>' -ForEach @(
        @{ PriorityValue = -2 }
        @{ PriorityValue = -1 }
    ) -Test {
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith { return @{ status = 1 } }

        {
            Send-BridgePushover -Configuration $script:Config -PoUserKey 'u' -PoApiKey 'k' -Message 'low priority' -Priority $PriorityValue
        } | Should -Not -Throw

        Should -Invoke -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -Times 1 -Exactly -Scope It -ParameterFilter {
            $Payload.priority -eq $PriorityValue
        }
    }

    It -Name 'Enforces ErrorAction Stop on Send-BridgePushoverRequest under Continue preference' -Test {
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith {}
            Mock -ModuleName BridgeWatcher -CommandName Send-BridgePushoverRequest -MockWith {
                Write-Error -Message 'send request non-terminating' -ErrorAction ([string]$PesterBoundParameters['ErrorAction'])
                return @{ status = 1 }
            }
            { Send-BridgePushover -Configuration $script:Config -PoUserKey 'u' -PoApiKey 'k' -Message 'eap test' } | Should -Throw
        } finally {
            $ErrorActionPreference = $prevEap
        }
    }
}
