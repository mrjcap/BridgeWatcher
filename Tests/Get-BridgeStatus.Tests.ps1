Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

Describe -Name 'Test Get-BridgeStatus function' -Fixture {
    BeforeAll -Scriptblock {

        . "$PSScriptRoot/TestHelper.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeHttpExceptionInfo.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Export-BridgeStatusJson.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeStatusFromHtml.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Public/Get-BridgeStatus.ps1"
        $script:Config = New-BridgeConfiguration

        Mock -CommandName Export-BridgeStatusJson -MockWith {
    }
        Mock -CommandName Write-Warning -MockWith {}
    }

    Context -Name 'Επιτυχής ανάκτηση HTML και αποθήκευση JSON' -Fixture {
        It -Name 'Πρέπει να καλείται Export-BridgeStatusJson με τα σωστά params' -Test {
            $OutputFile = 'C:\mock\path\to\output.json'
            $timestamp = Get-Date -Format o

            Mock -CommandName Invoke-WebRequest -MockWith {
                return [pscustomobject]@{ Content = '<html></html>' }
            }
            Mock -CommandName Get-BridgeStatusFromHtml -MockWith {
                return @(
                    [pscustomobject]@{Location = 'Isthmia'; Status = 'Ανοιχτή'; Timestamp = $timestamp; ImageSrc = 'image1.jpg'; BaseUrl = 'https://localhost' }
                )
            }
            Mock -CommandName Export-BridgeStatusJson -MockWith {
                New-BridgeResult -Success $true
            }
            Mock -CommandName Write-Warning -MockWith { }

            $result = Get-BridgeStatus -OutputFile $OutputFile -Configuration $script:Config

            $result | Should -Not -BeNullOrEmpty
            $result.Count | Should -Be -ExpectedValue 1
            $result[0].Location | Should -Be -ExpectedValue 'Isthmia'
            $result[0].Status | Should -Be -ExpectedValue 'Ανοιχτή'

            Should -Invoke -CommandName Invoke-WebRequest -Times 1 -Exactly -Scope It -ParameterFilter {
                $TimeoutSec -eq $script:Config.Defaults.HttpRequestTimeout -and $MaximumRedirection -eq 0
            }
            Should -Invoke -CommandName Get-BridgeStatusFromHtml -Times 1 -Exactly -Scope It
            Should -Invoke -CommandName Export-BridgeStatusJson -Times 1 -Exactly -Scope It
        }
    }

    It -Name 'Rejects a mutated <Case> source before sending a request' -ForEach @(
        @{ Case = 'plaintext'; Source = [UriBuilder]::new('http', 'example.com').Uri.AbsoluteUri }
        @{ Case = 'credential-bearing'; Source = 'https://test-user:test-password@example.com/status' }
        @{ Case = 'relative'; Source = '/status' }
    ) -Test {
        $config = New-BridgeConfiguration
        $config.Urls.Source = $Source
        Mock -CommandName Invoke-WebRequest -MockWith { throw 'Unexpected request' }
        Mock -CommandName Start-Sleep -MockWith {}
        { Get-BridgeStatus -Configuration $config } | Should -Throw -ExpectedMessage '*HTTPS*'
        Should -Invoke -CommandName Invoke-WebRequest -Times 0 -Exactly -Scope It
    }

    It -Name 'Logs a fetch start without recording the source query' -Test {
        $config = New-BridgeConfiguration
        $config.Urls.Source = 'https://example.com:8443/status?token=fixture-token'
        Mock -CommandName Write-BridgeLogSafe -MockWith {}
        Mock -CommandName Invoke-WebRequest -MockWith { [pscustomobject]@{ Content = '<html></html>' } }
        Mock -CommandName Get-BridgeStatusFromHtml -MockWith { [pscustomobject]@{ Location = 'Isthmia' } }

        $null = Get-BridgeStatus -Configuration $config

        Should -Invoke -CommandName Invoke-WebRequest -Times 1 -Exactly -Scope It -ParameterFilter {
            [string]$Uri -eq 'https://example.com:8443/status?token=fixture-token'
        }
        Should -Invoke -CommandName Write-BridgeLogSafe -Times 1 -Exactly -Scope It -ParameterFilter {
            $WarningPrefix -eq 'Status fetch start log write failed'
        }
        Should -Not -Invoke -CommandName Write-BridgeLogSafe -Scope It -ParameterFilter {
            $Message -like '*fixture-token*'
        }
    }

    Context -Name 'Αποτυχία ανάκτησης HTML' -Fixture {
        It -Name 'Πρέπει να ρίχνει terminating error όταν το Invoke-WebRequest αποτυγχάνει' -Test {
            Mock -CommandName Invoke-WebRequest -MockWith { throw 'Σφάλμα δικτύου' }
            Mock -CommandName Start-Sleep -MockWith {}
            { Get-BridgeStatus -Configuration $script:Config } | Should -Throw -ExpectedMessage "*Σφάλμα δικτύου*"
            Should -Invoke -CommandName Invoke-WebRequest -Times 3 -Exactly -Scope It
            Should -Invoke -CommandName Start-Sleep -Times 2 -Exactly -Scope It
        }
        It -Name 'Πρέπει να ρίχνει terminating error όταν το response είναι κενό' -Test {
            Mock -CommandName Invoke-WebRequest -MockWith { return [pscustomobject]@{ Content = $null } }
            { Get-BridgeStatus -Configuration $script:Config } | Should -Throw -ExpectedMessage "*The argument is null or empty*"
        }

        It -Name 'Fails fast without retrying on fatal HTTP <StatusCode> and disposes the error response' -ForEach @(
            @{ StatusCode = [System.Net.HttpStatusCode]::MovedPermanently; Message = '301 Moved Permanently' }
            @{ StatusCode = [System.Net.HttpStatusCode]::Found; Message = '302 Found' }
            @{ StatusCode = [System.Net.HttpStatusCode]::BadRequest; Message = '400 Bad Request' }
            @{ StatusCode = [System.Net.HttpStatusCode]::Forbidden; Message = '403 Forbidden' }
            @{ StatusCode = [System.Net.HttpStatusCode]::NotFound; Message = '404 Not Found' }
        ) -Test {
            $fatalResponse = [System.Net.Http.HttpResponseMessage]::new($StatusCode)
            $fatalResponse.Content = [System.Net.Http.StringContent]::new('denied')
            Mock -CommandName Invoke-WebRequest -MockWith {
                $ex = [System.Net.Http.HttpRequestException]::new($Message)
                $ex | Add-Member -MemberType NoteProperty -Name Response -Value $fatalResponse -Force
                throw $ex
            }.GetNewClosure()
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}

            { Get-BridgeStatus -Configuration $script:Config } | Should -Throw -ErrorId '*HTTP_ERROR*'
            Should -Invoke -CommandName Invoke-WebRequest -Times 1 -Exactly -Scope It
            Should -Invoke -CommandName Start-Sleep -Times 0 -Exactly -Scope It
            $wasDisposed = $false
            try { $null = $fatalResponse.Content.ReadAsStringAsync().GetAwaiter().GetResult() } catch [System.ObjectDisposedException] { $wasDisposed = $true }
            $wasDisposed | Should -BeTrue
        }

        It -Name 'Preserves <ExpectedErrorId> when error logging fails' -TestCases @(
            @{ ExpectedErrorId = 'HTTP_ERROR'; FailHttp = $true }
            @{ ExpectedErrorId = 'PARSING_ERROR'; FailHttp = $false }
        ) -Test {
            param([string]$ExpectedErrorId, [bool]$FailHttp)
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {
                param($Stage)
                if ($Stage -eq 'Σφάλμα') { throw [System.IO.IOException]::new('Log disk full') }
            }
            Mock -CommandName Write-Warning -MockWith {}
            if ($FailHttp) {
                Mock -CommandName Invoke-WebRequest -MockWith { throw [System.Net.Http.HttpRequestException]::new('503 Unavailable') }
            } else {
                Mock -CommandName Invoke-WebRequest -MockWith { return [pscustomobject]@{ Content = '<html></html>' } }
                Mock -CommandName Get-BridgeStatusFromHtml -MockWith { return @() }
            }

            { Get-BridgeStatus -Configuration $script:Config } | Should -Throw -ErrorId "*$ExpectedErrorId*"
            Should -Invoke -CommandName Write-Warning -Times 1 -Scope It -ParameterFilter { $Message -like '*Log disk full*' }
        }

        It -Name 'Fails fast without retrying on .NET HttpRequestException.StatusCode when Response is absent' -Test {
            Mock -CommandName Invoke-WebRequest -MockWith {
                throw [System.Net.Http.HttpRequestException]::new('Proxy 403', $null, [System.Net.HttpStatusCode]::Forbidden)
            }
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}

            { Get-BridgeStatus -Configuration $script:Config } | Should -Throw -ErrorId '*HTTP_ERROR*'
            Should -Invoke -CommandName Invoke-WebRequest -Times 1 -Exactly -Scope It
            Should -Invoke -CommandName Start-Sleep -Times 0 -Exactly -Scope It
        }

        It -Name 'Decodes byte array HTML responses as UTF-8 when Content-Type is missing or octet-stream' -Test {
            $htmlBytes = [System.Text.Encoding]::UTF8.GetBytes('<div class="panel panel-primary"><h4>Ποσειδωνία</h4></div>')
            $script:CapturedHtml = $null
            Mock -CommandName Invoke-WebRequest -MockWith { return [pscustomobject]@{ Content = $htmlBytes } }
            Mock -CommandName Get-BridgeStatusFromHtml -MockWith {
                param($Html)
                $script:CapturedHtml = $Html
                return @([pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' })
            }

            $result = Get-BridgeStatus -Configuration $script:Config
            $result.Count | Should -Be -ExpectedValue 1
            $script:CapturedHtml | Should -BeLike -ExpectedValue '*Ποσειδωνία*'
            $script:CapturedHtml | Should -Not -Match -RegularExpression '^60 100 105'
        }

        It -Name 'Disposes RawContentStream and BaseResponse on PowerShell 7 WebResponse objects in Get-BridgeStatus' -Test {
            $rawStream = [System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes('<html></html>'))
            $baseMsg = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::OK)
            $baseMsg.Content = [System.Net.Http.StringContent]::new('ok')
            Mock -CommandName Invoke-WebRequest -MockWith {
                return [pscustomobject]@{
                    Content          = '<html></html>'
                    RawContentStream = $rawStream
                    BaseResponse     = $baseMsg
                }
            }.GetNewClosure()
            Mock -CommandName Get-BridgeStatusFromHtml -MockWith {
                return @([pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' })
            }

            $null = Get-BridgeStatus -Configuration $script:Config
            $rawStream.CanRead | Should -BeFalse
            $baseDisposed = $false
            try { $null = $baseMsg.Content.ReadAsStringAsync().GetAwaiter().GetResult() } catch [System.ObjectDisposedException] { $baseDisposed = $true }
            $baseDisposed | Should -BeTrue
        }
    }

    Context -Name 'Get-BridgeStatusFromHtml επιστρέφει κενό' -Fixture {
        It -Name 'Πρέπει να ρίχνει terminating error όταν δεν υπάρχει διαθέσιμο status για αποθήκευση' -Test {
            Mock -CommandName Invoke-WebRequest -MockWith { return [pscustomobject]@{ Content = '<html></html>' } }
            Mock -CommandName Get-BridgeStatusFromHtml -MockWith { return @() }

            { Get-BridgeStatus -Configuration $script:Config } | Should -Throw -ExpectedMessage "*Δεν βρέθηκαν γέφυρες στο HTML περιεχόμενο*"
        }
    }

    Context -Name 'Σφάλμα κατά την αποθήκευση JSON' -Fixture {
        It -Name 'Πρέπει να ρίχνει terminating error όταν η αποθήκευση JSON αποτύχει' -Test {
            Mock -CommandName Invoke-WebRequest -MockWith { return [pscustomobject]@{ Content = '<html></html>' } }
            Mock -CommandName Get-BridgeStatusFromHtml -MockWith {
                return @( [pscustomobject]@{ Status = 'Open'; Location = 'Isthmia' } )
            }
            Mock -CommandName Export-BridgeStatusJson -MockWith {
                return New-BridgeResult -Success $false -ErrorMessage "Error during saving" -ErrorCode 'JSON_EXPORT_FAILURE'
            }

            { Get-BridgeStatus -Configuration $script:Config -OutputFile 'C:\path\to\output.json' } | Should -Throw -ExpectedMessage "*Error during saving*"
        }
    }
}

Describe -Name 'Get-BridgeStatus Integration' -Fixture {
    BeforeAll -Scriptblock {

        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeHttpExceptionInfo.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Export-BridgeStatusJson.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeStatusFromHtml.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeImage.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeStatusObject.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Resolve-BridgeStateForChange.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Public/Get-BridgeStatus.ps1"
        $script:Config = New-BridgeConfiguration
    }

    It -Name 'Επιστρέφει σωστά αποτελέσματα για Ποσειδωνία και Ισθμία από mocked HTML' -Test {
        $mockHtml = @'
<div class="panel panel-primary ">
        <h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4>
    </div>
    <div         class="panel-body">
    <div         class="form-group">
    <center><img style="width:100%;" src="image-bridge-open-with-schedule-posidonia.php?1744355551"></center>
        </div>
    </div>
</div>
<div class="panel panel-primary">
        <h4><b>ΙΣΘΜΊΑ</b></h4>
    </div>
<div         class="panel-body">
<div         class="form-group">
<center><img style="width:100%;" src="image-bridge-open-with-schedule-isthmia.php?1744355551"></center>
        </div>
    </div>
</div>
'@
        Mock -CommandName Invoke-WebRequest -MockWith {
            return [pscustomobject]@{ Content = $mockHtml }
        }
        $result = Get-BridgeStatus -Configuration $script:Config
        $result.Count | Should -Be -ExpectedValue 2

        if ($result[0].GefyraName -eq 'Ποσειδωνία') {
            $result[0].GefyraName | Should -Be -ExpectedValue 'Ποσειδωνία'
            $result[0].GefyraStatus | Should -Be -ExpectedValue 'Κλειστή με πρόγραμμα'
        }
    }

    It -Name 'Ρίχνει σφάλμα όταν το html δεν περιέχει καμία γέφυρα' -Test {
        $html = @'
    <div class="panel panel-primary">
    <div class="panel-heading"><b>ΑΛΛΗΓΕΦΥΡΑ</b></div>
    </div>
'@
        Mock -CommandName Invoke-WebRequest -MockWith { return [pscustomobject]@{ Content = $html } }
        { Get-BridgeStatus -Configuration $script:Config } | Should -Throw -ExpectedMessage "*Δεν βρέθηκε block*"
    }

    It -Name 'Ρίχνει σφάλμα PARSING_ERROR όταν η μία γέφυρα δεν έχει έγκυρη εικόνα κατάστασης (partial scrape)' -Test {
        $partialHtml = @'
<div class="panel panel-primary ">
        <h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4>
    </div>
    <div class="panel-body">
    <div class="form-group">
    <center><img style="width:100%;" src="image-bridge-open-no-schedule.php?1744355551"></center>
    <img src="info.php?1744355551">
        </div>
    </div>
</div>
<div class="panel panel-primary">
        <h4><b>ΙΣΘΜΊΑ</b></h4>
    </div>
<div class="panel-body">
<div class="form-group">
<center><img style="width:100%;" src="unrecognized-placeholder.png"></center>
        </div>
    </div>
</div>
'@
        Mock -CommandName Invoke-WebRequest -MockWith { return [pscustomobject]@{ Content = $partialHtml } }
        { Get-BridgeStatus -Configuration $script:Config } | Should -Throw -ErrorId '*PARSING_ERROR*'
    }
}

Describe -Name 'Get-BridgeStatus Configuration Fallbacks' -Fixture {
    BeforeAll -Scriptblock {
        . "$PSScriptRoot/TestHelper.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeHttpExceptionInfo.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Export-BridgeStatusJson.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeStatusFromHtml.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Public/Get-BridgeStatus.ps1"
    }



    It -Name 'Χρησιμοποιεί σωστό configuration όταν περνιέται ρητά' -Test {
        Mock -CommandName Invoke-WebRequest -MockWith { return [pscustomobject]@{ Content = '<html>test</html>' } }
        Mock -CommandName Get-BridgeStatusFromHtml -MockWith {
            return @( [pscustomobject]@{ Status = 'Open'; Location = 'Isthmia' } )
        }
        Mock -CommandName Export-BridgeStatusJson -MockWith {
            return New-BridgeResult -Success $true
        }
        Mock -CommandName Write-BridgeLog -MockWith { }

        $config = New-BridgeConfiguration
        { Get-BridgeStatus -Configuration $config -OutputFile 'test.json' } | Should -Not -Throw
        Should -Invoke -CommandName Invoke-WebRequest -Times 1 -Exactly
        Should -Invoke -CommandName Get-BridgeStatusFromHtml -Times 1 -Exactly
    }
    It -Name 'Adds jitter to baseSleep during transient web retries and rejects null HTML parse results under StrictMode' -Test {
        $script:StatusSleeps = [System.Collections.Generic.List[int]]::new()
        $script:WebAttempts = 0
        Mock -CommandName Get-Random -MockWith { return 2 }
        Mock -CommandName Start-Sleep -MockWith { param($Seconds) $script:StatusSleeps.Add([int]$Seconds) }
        Mock -CommandName Write-BridgeLog -MockWith {}
        Mock -CommandName Invoke-WebRequest -MockWith {
            $script:WebAttempts++
            if ($script:WebAttempts -lt 3) {
                throw [System.IO.IOException]::new('Transient status fetch failure')
            }
            return [pscustomobject]@{ Content = '<html>ok</html>' }
        }
        Mock -CommandName Get-BridgeStatusFromHtml -MockWith { return $null }

        $cfg = New-BridgeConfiguration -LogDirectory $TestDrive
        Set-StrictMode -Version Latest
        try {
            { Get-BridgeStatus -Configuration $cfg } | Should -Throw -ExpectedMessage '*Δεν βρέθηκαν γέφυρες στο HTML περιεχόμενο*'
        } finally {
            Set-StrictMode -Off
        }
        $script:StatusSleeps.Count | Should -Be -ExpectedValue 2
        $script:StatusSleeps[0] | Should -Be -ExpectedValue 4
        $script:StatusSleeps[1] | Should -Be -ExpectedValue 6
    }

    It -Name 'Enforces ErrorAction Stop on Invoke-WebRequest under Continue preference' -Test {
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            Mock -CommandName Start-Sleep -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Get-BridgeStatusFromHtml -MockWith {
                return @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' })
            }
            Mock -CommandName Invoke-WebRequest -MockWith {
                Write-Error -Message 'web non-terminating' -ErrorAction ([string]$PesterBoundParameters['ErrorAction'])
                return [pscustomobject]@{ Content = '<html>ok</html>' }
            }
            $config = New-BridgeConfiguration
            { Get-BridgeStatus -Configuration $config } | Should -Throw
        } finally {
            $ErrorActionPreference = $prevEap
        }
    }
}
