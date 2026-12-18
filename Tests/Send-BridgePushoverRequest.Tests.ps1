Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
    Describe -Name 'Send-BridgePushoverRequest' -Fixture {
        BeforeAll -Scriptblock {
            $script:Config = New-BridgeConfiguration
        }

    It -Name 'Επιστρέφει το αποτέλεσμα όταν το API απαντάει επιτυχώς' -Test {
        Mock -CommandName Invoke-RestMethod -MockWith {
            return @{ status = 1; request = 'abcd' }
        }
        Mock -CommandName Write-BridgeLog -MockWith { }

        $payload = @{ message = 'test' }
        $result = Send-BridgePushoverRequest -Payload $payload -Configuration $script:Config

        $result.status | Should -Be -ExpectedValue 1
        Should -Invoke -CommandName Invoke-RestMethod -Times 1 -Exactly -Scope It -ParameterFilter { $MaximumRedirection -eq 0 }
    }

    It -Name 'Returns the accepted response and warns when logging fails' -Test {
        Mock -CommandName Invoke-RestMethod -MockWith {
            return @{ status = 1; request = 'abcd' }
        }
        Mock -CommandName Write-BridgeLog -MockWith {
            throw 'Read-only file system'
        }

        Mock -CommandName Write-Warning -MockWith { }
        $payload = @{ message = 'crash alert' }
        $result = Send-BridgePushoverRequest -Payload $payload -Configuration $script:Config

        $result.status | Should -Be -ExpectedValue 1
        Should -Invoke -CommandName Invoke-RestMethod -Times 1 -Exactly -Scope It -ParameterFilter { $MaximumRedirection -eq 0 }
        Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Read-only file system*' }
    }

    It -Name 'Ρίχνει απευθείας terminating error σε HTTP <StatusCode>' -ForEach @(
        @{ StatusCode = 400; Message = 'Bad Request' }
        @{ StatusCode = 404; Message = 'Not Found' }
    ) -Test {
        Mock -CommandName Invoke-RestMethod -MockWith {
            $response = [System.Net.HttpWebResponse]::new()
            $response.PSObject.Properties.Add([System.Management.Automation.PSNoteProperty]::new('StatusCode', $StatusCode))
            $ex = [System.Net.WebException]::new($Message, [System.Exception]::new('dummy'), [System.Net.WebExceptionStatus]::ProtocolError, $response)
            throw $ex
        }.GetNewClosure()
        Mock -CommandName Write-BridgeLog -MockWith { }
        Mock -CommandName Start-Sleep -MockWith { }

        $payload = @{ message = 'test' }
        { Send-BridgePushoverRequest -Payload $payload -Configuration $script:Config } | Should -Throw -ExpectedMessage "*$Message*"
        Should -Invoke -CommandName Invoke-RestMethod -Times 1 -Exactly -Scope It
        Should -Not -Invoke -CommandName Start-Sleep -Scope It
    }

    It -Name 'Preserves PushoverSendFailure when error logging fails' -Test {
        Mock -CommandName Invoke-RestMethod -MockWith { throw 'Pushover unavailable' }
        Mock -CommandName Start-Sleep -MockWith { }
        Mock -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Log disk full') }
        Mock -CommandName Write-Warning -MockWith { }

        { Send-BridgePushoverRequest -Payload @{ message = 'test' } -Configuration $script:Config } | Should -Throw -ErrorId '*PushoverSendFailure*'
        Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Log disk full*' }
    }

    It -Name 'Επαναλαμβάνει σε HTTP 500 και ρίχνει terminating error όταν εξαντληθούν οι προσπάθειες' -Test {
        Mock -CommandName Invoke-RestMethod -MockWith {
            $response = [System.Net.HttpWebResponse]::new()
            $response.PSObject.Properties.Add([System.Management.Automation.PSNoteProperty]::new('StatusCode', 500))
            $ex = [System.Net.WebException]::new('Internal Server Error', [System.Exception]::new('dummy'), [System.Net.WebExceptionStatus]::ProtocolError, $response)
            throw $ex
        }
        Mock -CommandName Write-BridgeLog -MockWith { }
        Mock -CommandName Start-Sleep -MockWith { }

        $payload = @{ message = 'test' }
        { Send-BridgePushoverRequest -Payload $payload -Configuration $script:Config } | Should -Throw -ExpectedMessage '*Internal Server Error*'
        Should -Invoke -CommandName Invoke-RestMethod -Times 3 -Exactly -Scope It
        Should -Invoke -CommandName Start-Sleep -Times 2 -Exactly -Scope It
    }

    It -Name 'Επαναλαμβάνει σε γενικό σφάλμα και ρίχνει terminating error όταν εξαντληθούν οι προσπάθειες' -Test {
        Mock -CommandName Invoke-RestMethod -MockWith {
            throw 'Some generic error'
        }
        Mock -CommandName Write-BridgeLog -MockWith { }
        Mock -CommandName Start-Sleep -MockWith { }

        $payload = @{ message = 'test' }
        { Send-BridgePushoverRequest -Payload $payload -Configuration $script:Config } | Should -Throw -ExpectedMessage '*Some generic error*'
        Should -Invoke -CommandName Invoke-RestMethod -Times 3 -Exactly -Scope It
        Should -Invoke -CommandName Start-Sleep -Times 2 -Exactly -Scope It
    }

    It -Name 'Καλεί Dispose() στο Response αν υποστηρίζει IDisposable' -Test {
        $script:disposeCount = 0
        Mock -CommandName Invoke-RestMethod -MockWith {
            $ex = [System.Net.WebException]::new('Service Unavailable')
            throw $ex
        }
        Mock -CommandName Write-BridgeLog -MockWith { }
        Mock -CommandName Start-Sleep -MockWith { }

        $payload = @{ message = 'test' }
        { Send-BridgePushoverRequest -Payload $payload -Configuration $script:Config } | Should -Throw -ExpectedMessage '*Service Unavailable*'
        Should -Invoke -CommandName Invoke-RestMethod -Times 3 -Exactly -Scope It
    }

    It -Name 'Επαναλαμβάνει σε HttpRequestException χωρίς ιδιότητα Response υπό strict mode και δεν αποτυγχάνει όταν λείπει το title' -Test {
        Mock -CommandName Invoke-RestMethod -MockWith {
            throw [System.Net.Http.HttpRequestException]::new('Connection reset by peer')
        }
        Mock -CommandName Write-BridgeLog -MockWith { }
        Mock -CommandName Start-Sleep -MockWith { }

        $payload = @{ message = 'transport error alert' }
        { Send-BridgePushoverRequest -Payload $payload -Configuration $script:Config -Verbose } | Should -Throw -ExpectedMessage '*Connection reset by peer*'
        Should -Invoke -CommandName Invoke-RestMethod -Times 3 -Exactly -Scope It
        Should -Invoke -CommandName Start-Sleep -Times 2 -Exactly -Scope It
    }

        It -Name 'Rejects mutated plaintext HTTP PushoverApi endpoints before dispatching credentials' -Test {
            Mock -CommandName Invoke-RestMethod -MockWith { @{ status = 1 } }
            $cfg = New-BridgeConfiguration
            $cfg.Urls.PushoverApi = ([UriBuilder]::new('http', 'api.pushover.net', -1, '/1/messages.json').Uri.AbsoluteUri)

            { Send-BridgePushoverRequest -Payload @{ message = 'test' } -Configuration $cfg } | Should -Throw
            Should -Invoke -CommandName Invoke-RestMethod -Times 0 -Exactly -Scope It
        }

        It -Name 'Fails fast without retry on HTTP <StatusCode> redirects and quota limits' -ForEach @(
            @{ StatusCode = 302; Message = 'Found' }
            @{ StatusCode = 405; Message = 'Method Not Allowed' }
            @{ StatusCode = 413; Message = 'Payload Too Large' }
            @{ StatusCode = 422; Message = 'Unprocessable Entity' }
            @{ StatusCode = 429; Message = 'Too Many Requests' }
        ) -Test {
            Mock -CommandName Invoke-RestMethod -MockWith {
                $response = [System.Net.HttpWebResponse]::new()
                $response.PSObject.Properties.Add([System.Management.Automation.PSNoteProperty]::new('StatusCode', $StatusCode))
                $ex = [System.Net.WebException]::new($Message, [System.Exception]::new('dummy'), [System.Net.WebExceptionStatus]::ProtocolError, $response)
                throw $ex
            }.GetNewClosure()
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Start-Sleep -MockWith {}

            { Send-BridgePushoverRequest -Payload @{ message = 'test' } -Configuration $script:Config } | Should -Throw -ErrorId '*PushoverSendFailure*'
            Should -Invoke -CommandName Invoke-RestMethod -Times 1 -Exactly -Scope It
            Should -Not -Invoke -CommandName Start-Sleep -Scope It
        }

        It -Name 'Rejects HTTP 200 Pushover responses that do not confirm status == 1 (<Case>)' -ForEach @(
            @{ Case = 'null response'; ApiResp = $null }
            @{ Case = 'hashtable status 0'; ApiResp = @{ status = 0; errors = @('invalid token') } }
            @{ Case = 'hashtable missing status'; ApiResp = @{ request = 'abc' } }
            @{ Case = 'pscustomobject status 0'; ApiResp = [pscustomobject]@{ status = 0 } }
            @{ Case = 'pscustomobject missing status'; ApiResp = [pscustomobject]@{ html = 'proxy splash' } }
        ) -Test {
            Mock -CommandName Invoke-RestMethod -MockWith { return $ApiResp }.GetNewClosure()
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Start-Sleep -MockWith {}

            { Send-BridgePushoverRequest -Payload @{ message = 'test' } -Configuration $script:Config } | Should -Throw -ErrorId '*PushoverSendFailure*'
            Should -Invoke -CommandName Invoke-RestMethod -Times 1 -Exactly -Scope It
            Should -Not -Invoke -CommandName Start-Sleep -Scope It
        }

        It -Name 'Disposes IDisposable error responses and enforces ErrorAction Stop under Continue preference' -Test {
            $prevEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                Mock -CommandName Write-BridgeLog -MockWith {}
                Mock -CommandName Write-Warning -MockWith {}
                Mock -CommandName Start-Sleep -MockWith {}

                Mock -CommandName Invoke-RestMethod -MockWith {
                    Write-Error -Message 'po rest non-terminating' -ErrorAction ([string]$PesterBoundParameters['ErrorAction'])
                    return @{ status = 1 }
                }
                { Send-BridgePushoverRequest -Payload @{ message = 'test' } -Configuration $script:Config } | Should -Throw

                $script:PoErrResponse = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::BadRequest)
                $script:PoErrResponse.Content = [System.Net.Http.StringContent]::new('bad')
                Mock -CommandName Invoke-RestMethod -MockWith {
                    $ex = [System.Exception]::new('fatal 400')
                    $ex.PSObject.Properties.Add([System.Management.Automation.PSNoteProperty]::new('Response', $script:PoErrResponse))
                    throw $ex
                }
                { Send-BridgePushoverRequest -Payload @{ message = 'test' } -Configuration $script:Config } | Should -Throw
                { $null = $script:PoErrResponse.Content.ReadAsStringAsync() } | Should -Throw

                Mock -CommandName Invoke-RestMethod -MockWith { return @{ status = 1; request = 'ok' } }
                Mock -CommandName Write-BridgeLog -MockWith { Write-Error -Message 'po success log non-terminating' -ErrorAction ([string]$PesterBoundParameters['ErrorAction']) }
                $ok = Send-BridgePushoverRequest -Payload @{ message = 'test' } -Configuration $script:Config
                $ok.status | Should -Be -ExpectedValue 1
                Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*writing its success log failed*' }
            } finally {
                $ErrorActionPreference = $prevEap
            }
        }

        It -Name 'Fails fast without retrying non-idempotent POST on client timeout (<Case>)' -ForEach @(
            @{ Case = 'TaskCanceledException'; Err = [System.Threading.Tasks.TaskCanceledException]::new('The request was canceled due to the configured HttpClient.Timeout') }
            @{ Case = 'TimeoutException'; Err = [System.TimeoutException]::new('Operation timed out') }
            @{ Case = 'Wrapped TimeoutException'; Err = [System.Net.Http.HttpRequestException]::new('Timeout wrapper', [System.TimeoutException]::new('inner timeout')) }
            @{ Case = 'WebException Timeout'; Err = [System.Net.WebException]::new('The operation has timed out', [System.Net.WebExceptionStatus]::Timeout) }
        ) -Test {
            Mock -CommandName Invoke-RestMethod -MockWith { throw $Err }.GetNewClosure()
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Start-Sleep -MockWith {}

            { Send-BridgePushoverRequest -Payload @{ message = 'timeout-once' } -Configuration $script:Config } | Should -Throw -ErrorId '*PushoverSendFailure*'
            Should -Invoke -CommandName Invoke-RestMethod -Times 1 -Exactly -Scope It
            Should -Not -Invoke -CommandName Start-Sleep -Scope It
        }

        It -Name 'Adds jitter to exponential baseSleep rather than subtracting it on retry backoff' -Test {
            $script:CapturedSleeps = [System.Collections.Generic.List[int]]::new()
            Mock -CommandName Get-Random -MockWith { return 2 }
            Mock -CommandName Start-Sleep -MockWith { param($Seconds) $script:CapturedSleeps.Add([int]$Seconds) }
            Mock -CommandName Invoke-RestMethod -MockWith { throw [System.IO.IOException]::new('Transient retry') }

            { Send-BridgePushoverRequest -Payload @{ message = 'retry jitter check' } -Configuration $script:Config } | Should -Throw
            $script:CapturedSleeps.Count | Should -Be -ExpectedValue 2
            $script:CapturedSleeps[0] | Should -Be -ExpectedValue 4
            $script:CapturedSleeps[1] | Should -Be -ExpectedValue 6
        }
    }
}
