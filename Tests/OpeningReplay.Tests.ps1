BeforeAll -Scriptblock {
    Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

    <#
    .SYNOPSIS
    Returns the HTML for a simulated two-bridge poll.
    .DESCRIPTION
    Varies the first panel's images and keeps the second bridge on a scheduled closure.
    .PARAMETER PoseidoniaImages
    Image tags to place in the first bridge panel.
    .PARAMETER IsthmiaOpen
    Uses the open image for the second bridge instead of a scheduled closure.
    #>
    function Get-OpeningReplayHtml {
        param([string]$PoseidoniaImages, [switch]$IsthmiaOpen)
        $isthmiaImage = if ($IsthmiaOpen) { 'image-bridge-open-no-schedule.php?1' } else { 'image-bridge-open-with-schedule-isthmia.php?1' }
        @"
<div class="panel panel-primary">
    <h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4>
    <div class="panel-body"><div class="form-group">$PoseidoniaImages</div></div>
</div>
<div class="panel panel-primary">
    <h4><b>ΙΣΘΜΊΑ</b></h4>
    <div class="panel-body"><div class="form-group"><img src="$isthmiaImage"></div></div>
</div>
"@
    }
}

Describe -Name 'Scheduled opening replay through Update-BridgeStatus' -Fixture {
    BeforeEach -Scriptblock {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -Path $caseDir -ItemType Directory -Force
        $cfg = New-BridgeConfiguration -LogDirectory $caseDir
        $cfg.Defaults.TimezoneIds = @('Europe/Athens')
        $path = Join-Path -Path $caseDir -ChildPath 'status.json'
        $script:params = @{ OutputFile = $path; ApiKey = 'ocr'; PoUserKey = 'user'; PoApiKey = 'token'; Configuration = $cfg }
        $script:saved = [pscustomobject]@{
            GefyraName = $cfg.BridgeNames.poseidonia; GefyraStatus = $cfg.Statuses.ClosedWithSchedule
            ImageUrl = "$($cfg.Urls.BaseImage.TrimEnd('/'))/image-bridge-open-with-schedule-posidonia.php?1"
            ImageHash = 'original'; From = '15/01/2030 10:00'; To = '15/01/2030 12:00'
            ScheduleState = 'Expired'; OpensIn = 'Τώρα'
        }
        $plainImage = '<img src="image-bridge-open-no-schedule.php?2">'
        $endUtc = [datetime]::new(2030, 1, 15, 10, 0, 0, [DateTimeKind]::Utc)
        $poll = @{ Now = $endUtc.AddMinutes(-1); Html = (Get-OpeningReplayHtml -PoseidoniaImages $plainImage); Writes = [System.Collections.Generic.List[object]]::new(); HasText = $false }
        Mock -ModuleName BridgeWatcher -CommandName Get-Date -MockWith { if ($Format) { $poll.Now.ToString($Format) } else { $poll.Now } }
        Mock -ModuleName BridgeWatcher -CommandName Invoke-WebRequest -MockWith {
            if ($Uri -eq $cfg.Urls.Source) { return @{ Content = $poll.Html } }
            if ($Uri -like '*with-schedule-*.php*') { return @{ Content = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A) } }
            throw "Unexpected network request: $Uri"
        }
        Mock -ModuleName BridgeWatcher -CommandName Invoke-RestMethod -MockWith { throw 'Unexpected REST request' }
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {}
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgeNotification -MockWith {}
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOCRRequest -MockWith {
            [pscustomobject]@{ responses = @(@{ textAnnotations = @(@{ description = '15/01/2030 10:00 15/01/2030 12:00' }) }) }
        }
        Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith {
            if ($Message -eq "$($cfg.ExportMessages.Success): $path") {
                $poll.Writes.Add(@(Get-Content -LiteralPath $path -Raw | ConvertFrom-Json))
            }
        }
    }

    It -Name 'Preserves the schedule through the other bridge checkpoint and final write, then opens exactly once' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeClosedNotification -MockWith {}
        ConvertTo-Json -InputObject @($saved, @{ GefyraName = $cfg.BridgeNames.isthmia; GefyraStatus = $cfg.Statuses.Open }) |
            Set-Content -LiteralPath $path -Encoding utf8BOM
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly
        Should -Invoke -CommandName Invoke-BridgeClosedNotification -ModuleName BridgeWatcher -Times 1 -Exactly
        $poll.Writes.Count | Should -Be -ExpectedValue 1
        $poll.Now = $endUtc
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly
        $poll.Writes.Count | Should -Be -ExpectedValue 2
        foreach ($snapshot in $poll.Writes) {
            $bridge = $snapshot | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
            foreach ($property in $saved.PSObject.Properties.Name) {
                $bridge.$property | Should -BeExactly -ExpectedValue $saved.$property
            }
            ($snapshot | Where-Object -Property GefyraName -EQ -Value $cfg.BridgeNames.isthmia).GefyraStatus | Should -Be -ExpectedValue $cfg.Statuses.ClosedWithSchedule
        }
        $poll.Now = $endUtc.AddSeconds(1)
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly
        $pendingConfirm = Get-BridgePreviousStatus -InputFile $path -Configuration $cfg | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $pendingConfirm.Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 1
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 1 -Exactly -ParameterFilter { $CurrentState[0].GefyraName -eq $saved.GefyraName }
        $confirmed = Get-BridgePreviousStatus -InputFile $path -Configuration $cfg | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $confirmed.GefyraStatus | Should -Be -ExpectedValue $cfg.Statuses.Open
        $confirmed.PSObject.Properties.Name | Should -Not -Contain -ExpectedValue 'Observation'
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 1 -Exactly
        Should -Invoke -CommandName Invoke-BridgeClosedNotification -ModuleName BridgeWatcher -Times 1 -Exactly
    }

    It -Name 'Writes and reuses the snapshot at a path containing brackets' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeClosedNotification -MockWith {}
        $params.OutputFile = Join-Path -Path $caseDir -ChildPath 'monitor[1]/bridge[1].json'
        $null = Update-BridgeStatus @params
        $null = Update-BridgeStatus @params

        (Test-Path -LiteralPath $params.OutputFile -PathType Leaf) | Should -BeTrue
        $records = @(Get-BridgePreviousStatus -InputFile $params.OutputFile -Configuration $cfg)
        $records.Count | Should -Be -ExpectedValue 2
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 1 -Exactly
        Should -Invoke -CommandName Invoke-BridgeClosedNotification -ModuleName BridgeWatcher -Times 1 -Exactly
    }

    It -Name 'Saves the schedule when OCR later succeeds for the same image' -Test {
        $poll.Html = Get-OpeningReplayHtml -PoseidoniaImages '<img src="image-bridge-open-with-schedule-posidonia.php?1">' -IsthmiaOpen
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOCRRequest -MockWith {
            if ($poll.HasText) {
                return [pscustomobject]@{ responses = @(@{ textAnnotations = @(@{ description = '15/01/2030 10:00 15/01/2030 12:00' }) }) }
            }
            throw [System.Net.Http.HttpRequestException]::new('Transient 503')
        }

        $null = Update-BridgeStatus @params
        $bridgeAfterEmpty = Get-BridgePreviousStatus -InputFile $path -Configuration $cfg | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $bridgeAfterEmpty.ImageHash | Should -BeNullOrEmpty
        $bridgeAfterEmpty.FallbackNotifiedImageHash | Should -Not -BeNullOrEmpty

        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOCRRequest -ModuleName BridgeWatcher -Times 2 -Exactly
        Should -Invoke -CommandName Send-BridgeNotification -ModuleName BridgeWatcher -Times 1 -Exactly

        $poll.HasText = $true
        $null = Update-BridgeStatus @params
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOCRRequest -ModuleName BridgeWatcher -Times 3 -Exactly
        Should -Invoke -CommandName Send-BridgeNotification -ModuleName BridgeWatcher -Times 2 -Exactly
        $bridge = Get-BridgePreviousStatus -InputFile $path -Configuration $cfg | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $bridge.To | Should -BeExactly -ExpectedValue $saved.To
        $bridge.ImageHash | Should -Not -BeNullOrEmpty
        $bridge.FallbackNotifiedImageHash | Should -BeNullOrEmpty
    }

    It -Name 'Waits until the later occurrence of a repeated Athens reopening time has passed' -Test {
        $saved.To = '25/10/2026 03:30'
        $wallTime = [datetime]::new(2026, 10, 25, 3, 30, 0)
        $zone = [TimeZoneInfo]::FindSystemTimeZoneById($cfg.Defaults.TimezoneIds[0])
        $instants = @($zone.GetAmbiguousTimeOffsets($wallTime) | ForEach-Object -Process {
            [datetimeoffset]::new($wallTime, $_).UtcDateTime
        } | Sort-Object)
        ConvertTo-Json -InputObject @($saved, @{ GefyraName = $cfg.BridgeNames.isthmia; GefyraStatus = $cfg.Statuses.ClosedWithSchedule }) |
            Set-Content -LiteralPath $path -Encoding utf8BOM

        foreach ($now in @($instants[0].AddMinutes(15), $instants[1])) {
            $poll.Now = $now
            $null = Update-BridgeStatus @params
            Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly
            $bridge = Get-BridgePreviousStatus -InputFile $path -Configuration $cfg | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
            $bridge.GefyraStatus | Should -Be -ExpectedValue $saved.GefyraStatus
            $bridge.To | Should -BeExactly -ExpectedValue $saved.To
            $bridge.ImageUrl | Should -BeExactly -ExpectedValue $saved.ImageUrl
        }
        $poll.Now = $instants[1].AddSeconds(1)
        $null = Update-BridgeStatus @params
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 1 -Exactly
    }

    It -Name 'Uses <Case> to determine when to reopen' -ForEach @(
        @{ Case = 'the default Athens time when no zones are configured'; Zones = @(); UtcHour = 10 }
        @{ Case = 'the next usable zone when the first is unknown'; Zones = @('Test/UnknownZone', 'UTC'); UtcHour = 12 }
    ) -Test {
        $cfg.Defaults.TimezoneIds = $Zones
        ConvertTo-Json -InputObject @($saved) | Set-Content -LiteralPath $path -Encoding utf8BOM
        $poll.Now = [datetime]::new(2030, 1, 15, $UtcHour, 0, 0, [DateTimeKind]::Utc)
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly

        $poll.Now = $poll.Now.AddSeconds(1)
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 1 -Exactly -ParameterFilter { $CurrentState[0].GefyraName -eq $saved.GefyraName }
    }

    It -Name 'Keeps the saved closure when <Case>' -ForEach @(
        @{ Case = 'no configured zone can be resolved'; Zones = @('Test/UnknownZone'); End = '15/01/2030 12:00' }
        @{ Case = 'the saved time falls in the Athens spring-forward gap'; Zones = @('Europe/Athens'); End = '31/03/2030 03:30' }
    ) -Test {
        $cfg.Defaults.TimezoneIds = $Zones
        $saved.To = $End
        ConvertTo-Json -InputObject @($saved) | Set-Content -LiteralPath $path -Encoding utf8BOM
        $poll.Now = [datetime]::new(2030, 4, 1, 12, 0, 0, [DateTimeKind]::Utc)
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly
        $bridge = Get-BridgePreviousStatus -InputFile $path -Configuration $cfg | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $bridge.GefyraStatus | Should -BeExactly -ExpectedValue $saved.GefyraStatus
        $bridge.To | Should -BeExactly -ExpectedValue $End
    }

    It -Name 'Defers the first two clean open observations on an unreadable closure and confirms reopening on the third consecutive clean open poll' -Test {
        $saved.PSObject.Properties.Remove('To')
        ConvertTo-Json -InputObject @($saved) | Set-Content -LiteralPath $path -Encoding utf8BOM
        foreach ($offset in 1..2) {
            $poll.Now = $endUtc.AddDays($offset)
            $null = Update-BridgeStatus @params
            $bridge = Get-BridgePreviousStatus -InputFile $path -Configuration $cfg | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
            $bridge.GefyraStatus | Should -BeExactly -ExpectedValue $saved.GefyraStatus
            $bridge.Observation.Status | Should -BeExactly -ExpectedValue $cfg.Statuses.Open
            $bridge.Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue $offset
            Get-Content -LiteralPath $path -Raw | Should -Match -RegularExpression ([regex]::Escape($poll.Now.ToString('o')))
            $bridge.Observation.ReopeningConfirmed | Should -BeFalse
        }
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly
        foreach ($snapshot in $poll.Writes) {
            ($snapshot | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName).Observation.ReopeningConfirmed | Should -BeFalse
        }

        $poll.Now = $endUtc.AddDays(3)
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 1 -Exactly -ParameterFilter { $CurrentState[0].GefyraName -eq $saved.GefyraName }
        $reopened = Get-BridgePreviousStatus -InputFile $path -Configuration $cfg | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $reopened.GefyraStatus | Should -BeExactly -ExpectedValue $cfg.Statuses.Open
        $reopened.PSObject.Properties['Observation'] | Should -BeNullOrEmpty
    }

    It -Name 'Does not open after the scheduled time when <Case>' -ForEach @(
        @{ Case = 'To is missing'; End = $null; Extra = ''; QueryOnly = $false }
        @{ Case = 'To is invalid'; End = '31/02/2030 12:00'; Extra = ''; QueryOnly = $false }
        @{ Case = 'the same panel still shows a schedule'; End = '15/01/2030 12:00'; Extra = '<img src="image-bridge-open-with-schedule-posidonia.php?2">'; QueryOnly = $false }
        @{ Case = 'the same panel contains a schedule image with an unexpected suffix'; End = '15/01/2030 12:00'; Extra = '<img src="image-bridge-open-with-schedule-isthmia.php?2">'; QueryOnly = $false }
        @{ Case = 'only the URL query changes'; End = '15/01/2030 12:00'; Extra = ''; QueryOnly = $true }
    ) -Test {
        $saved.To = $End
        if ($null -eq $End) { $saved.PSObject.Properties.Remove('To') }
        if ($QueryOnly) { $saved.ImageUrl = "$($cfg.Urls.BaseImage.TrimEnd('/'))/image-bridge-open-no-schedule.php?1" }
        ConvertTo-Json -InputObject @($saved) | Set-Content -LiteralPath $path -Encoding utf8BOM
        $poll.Now = $endUtc.AddSeconds(1)
        $poll.Html = Get-OpeningReplayHtml -PoseidoniaImages ($plainImage + $Extra)
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly
    }

    It -Name 'Returns the deferred closed state matching the persisted snapshot when a premature opening is held back' -Test {
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeClosedNotification -MockWith {}
        ConvertTo-Json -InputObject @($saved, @{ GefyraName = $cfg.BridgeNames.isthmia; GefyraStatus = $cfg.Statuses.Open }) |
            Set-Content -LiteralPath $path -Encoding utf8BOM
        $returned = @(Update-BridgeStatus @params)
        $retPos = $returned | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName | Select-Object -First 1
        $savedPos = @(Get-BridgePreviousStatus -InputFile $path -Configuration $cfg) | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName | Select-Object -First 1

        $retPos.GefyraStatus | Should -BeExactly -ExpectedValue $savedPos.GefyraStatus
        $retPos.GefyraStatus | Should -BeExactly -ExpectedValue $cfg.Statuses.ClosedWithSchedule
        $retPos.Observation.ReopeningConfirmed | Should -BeFalse
    }

    It -Name 'Defers a single-poll transient Open flap after H1 end time so an unseen H2 extension is read without a premature Open alert' -Test {
        $script:imgBytes = [byte[]]@(1, 2, 3, 4)
        $script:ocrDesc = '15/01/2030 10:00 15/01/2030 12:00'
        Mock -ModuleName BridgeWatcher -CommandName Get-BridgeImageBuffer -MockWith { return [byte[]]$script:imgBytes }
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOCRRequest -MockWith {
            [pscustomobject]@{ responses = @(@{ textAnnotations = @(@{ description = $script:ocrDesc }) }) }
        }
        ConvertTo-Json -InputObject @(
            @{ GefyraName = $cfg.BridgeNames.poseidonia; GefyraStatus = $cfg.Statuses.Open; ImageUrl = "$($cfg.Urls.BaseImage.TrimEnd('/'))/image-bridge-open-no-schedule.php?1"; ImageHash = $null },
            @{ GefyraName = $cfg.BridgeNames.isthmia; GefyraStatus = $cfg.Statuses.Open; ImageUrl = "$($cfg.Urls.BaseImage.TrimEnd('/'))/image-bridge-open-no-schedule.php?1"; ImageHash = $null }
        ) | Set-Content -LiteralPath $path -Encoding utf8BOM

        $poll.Html = Get-OpeningReplayHtml -PoseidoniaImages '<img src="image-bridge-open-with-schedule-posidonia.php?1">' -IsthmiaOpen
        $null = Update-BridgeStatus @params

        $poll.Now = $endUtc.AddMinutes(5)
        $poll.Html = Get-OpeningReplayHtml -PoseidoniaImages '<img src="image-bridge-open-no-schedule.php?2">' -IsthmiaOpen
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly -Scope It

        $script:imgBytes = [byte[]]@(9, 8, 7, 6)
        $script:ocrDesc = '15/01/2030 10:00 15/01/2030 14:00'
        $poll.Html = Get-OpeningReplayHtml -PoseidoniaImages '<img src="image-bridge-open-with-schedule-posidonia.php?3">' -IsthmiaOpen
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly -Scope It
        $afterH2 = @(Get-BridgePreviousStatus -InputFile $path -Configuration $cfg) | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $afterH2.To | Should -BeExactly -ExpectedValue '15/01/2030 14:00'
        $afterH2.PSObject.Properties['Observation'] | Should -BeNullOrEmpty
    }

    It -Name 'Sends a distinct image-unavailable notice during download outage and an OCR-unreadable fallback once downloadable, then deduplicates per hash' -Test {
        $poll.Html = Get-OpeningReplayHtml -PoseidoniaImages '<img src="image-bridge-open-with-schedule-posidonia.php?1">' -IsthmiaOpen
        $script:imgState = @{ Available = $false; Bytes = [byte[]]@(1, 2, 3, 4) }
        $script:sentMessages = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgeNotification -MockWith {
            $script:sentMessages.Add([string]$Message)
        }
        Mock -ModuleName BridgeWatcher -CommandName Get-BridgeImageBuffer -MockWith {
            if (-not $script:imgState.Available) { throw [System.Net.Http.HttpRequestException]::new('Transient 503') }
            return [byte[]]$script:imgState.Bytes
        }
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOCRRequest -MockWith {
            if ($poll.HasText) {
                return [pscustomobject]@{ responses = @(@{ textAnnotations = @(@{ description = '15/01/2030 10:00 15/01/2030 12:00' }) }) }
            }
            throw [System.Net.Http.HttpRequestException]::new('Transient 503')
        }
        ConvertTo-Json -InputObject @(
            @{ GefyraName = $cfg.BridgeNames.poseidonia; GefyraStatus = $cfg.Statuses.Open; ImageUrl = "$($cfg.Urls.BaseImage.TrimEnd('/'))/image-bridge-open-no-schedule.php?1"; ImageHash = $null },
            @{ GefyraName = $cfg.BridgeNames.isthmia; GefyraStatus = $cfg.Statuses.Open; ImageUrl = "$($cfg.Urls.BaseImage.TrimEnd('/'))/image-bridge-open-no-schedule.php?1"; ImageHash = $null }
        ) | Set-Content -LiteralPath $path -Encoding utf8BOM

        $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
        $afterPoll1 = @(Get-BridgePreviousStatus -InputFile $path -Configuration $cfg) | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $afterPoll1.PSObject.Properties['FallbackNotifiedImageHash'] | Should -BeNullOrEmpty
        $script:sentMessages.Count | Should -Be -ExpectedValue 1
        $script:sentMessages[0] | Should -Match -RegularExpression 'δεν ήταν προσωρινά διαθέσιμη'

        $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
        $script:sentMessages.Count | Should -Be -ExpectedValue 1

        $script:imgState.Available = $true
        $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
        $afterPoll3 = @(Get-BridgePreviousStatus -InputFile $path -Configuration $cfg) | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $afterPoll3.FallbackNotifiedImageHash | Should -Not -BeNullOrEmpty
        $afterPoll3.FallbackNotifiedImageHash | Should -Not -BeExactly -ExpectedValue '*'
        $script:sentMessages.Count | Should -Be -ExpectedValue 2
        $script:sentMessages[1] | Should -Match -RegularExpression 'Δεν κατέστη δυνατή η αυτόματη ανάγνωση'

        $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
        $script:sentMessages.Count | Should -Be -ExpectedValue 2

        $script:imgState.Bytes = [byte[]]@(5, 6, 7, 8)
        $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
        $afterPoll5 = @(Get-BridgePreviousStatus -InputFile $path -Configuration $cfg) | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $afterPoll5.FallbackNotifiedImageHash | Should -Not -BeExactly -ExpectedValue $afterPoll3.FallbackNotifiedImageHash
        $script:sentMessages.Count | Should -Be -ExpectedValue 3

        $poll.HasText = $true
        $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
        $script:sentMessages.Count | Should -Be -ExpectedValue 4
        $afterPoll6 = @(Get-BridgePreviousStatus -InputFile $path -Configuration $cfg) | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $afterPoll6.To | Should -BeExactly -ExpectedValue '15/01/2030 12:00'
        $afterPoll6.FallbackNotifiedImageHash | Should -BeNullOrEmpty
    }

    Context -Name 'Updated schedule OCR failures' -Fixture {
        BeforeEach -Scriptblock {
            $script:imgState = @{ Bytes = [byte[]]@(1, 2, 3, 4) }
            $script:ocrPlan = @{ Text = '15/01/2030 10:00 15/01/2030 12:00' }
            $poll.Html = Get-OpeningReplayHtml -PoseidoniaImages '<img src="image-bridge-open-with-schedule-posidonia.php?1">' -IsthmiaOpen
            Mock -ModuleName BridgeWatcher -CommandName Get-BridgeImageBuffer -MockWith {
                return [byte[]]$script:imgState.Bytes
            }
            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOCRRequest -MockWith {
                if ([string]::IsNullOrEmpty($script:ocrPlan.Text)) {
                    throw [System.Net.Http.HttpRequestException]::new('Transient 503')
                }
                return [pscustomobject]@{ responses = @(@{ textAnnotations = @(@{ description = $script:ocrPlan.Text }) }) }
            }
            ConvertTo-Json -InputObject @(
                @{ GefyraName = $cfg.BridgeNames.poseidonia; GefyraStatus = $cfg.Statuses.Open; ImageUrl = "$($cfg.Urls.BaseImage.TrimEnd('/'))/image-bridge-open-no-schedule.php?1"; ImageHash = $null },
                @{ GefyraName = $cfg.BridgeNames.isthmia; GefyraStatus = $cfg.Statuses.Open; ImageUrl = "$($cfg.Urls.BaseImage.TrimEnd('/'))/image-bridge-open-no-schedule.php?1"; ImageHash = $null }
            ) | Set-Content -LiteralPath $path -Encoding utf8BOM

            $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
            $script:imgState.Bytes = [byte[]]@(9, 8, 7, 6)
            $script:ocrPlan.Text = $null
            $poll.Html = Get-OpeningReplayHtml -PoseidoniaImages '<img src="image-bridge-open-with-schedule-posidonia.php?2">' -IsthmiaOpen
            $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
            $script:afterH2Fail = @(Get-BridgePreviousStatus -InputFile $path -Configuration $cfg) | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        }

        It -Name 'Stores prior To as lower-bound MinimumTo when H2 fails OCR, defers flaps before and right after H1 end, and confirms after sustained clean Open polls' -Test {
            $script:afterH2Fail.ImageHash | Should -BeNullOrEmpty
            $script:afterH2Fail.FallbackNotifiedImageHash | Should -Not -BeNullOrEmpty
            $script:afterH2Fail.PSObject.Properties['To'] | Should -BeNullOrEmpty
            $script:afterH2Fail.MinimumTo | Should -BeExactly -ExpectedValue '15/01/2030 12:00'

            $poll.Now = $endUtc.AddMinutes(-5)
            $poll.Html = Get-OpeningReplayHtml -PoseidoniaImages '<img src="image-bridge-open-no-schedule.php?3">' -IsthmiaOpen
            $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
            $beforeBound = @(Get-BridgePreviousStatus -InputFile $path -Configuration $cfg) | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
            $beforeBound.Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 0
            Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly -Scope It

            $poll.Now = $endUtc.AddSeconds(1)
            $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
            $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
            Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly -Scope It

            $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
            Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 1 -Exactly -Scope It -ParameterFilter {
                $CurrentState[0].GefyraName -eq $saved.GefyraName
            }
            $afterReopen = @(Get-BridgePreviousStatus -InputFile $path -Configuration $cfg) | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
            $afterReopen.GefyraStatus | Should -BeExactly -ExpectedValue $cfg.Statuses.Open
            $afterReopen.PSObject.Properties['Observation'] | Should -BeNullOrEmpty
        }

        It -Name 'Clears MinimumTo and stores H2 To once OCR later succeeds on the updated schedule image' -Test {
            $script:afterH2Fail.MinimumTo | Should -BeExactly -ExpectedValue '15/01/2030 12:00'

            $script:ocrPlan.Text = '15/01/2030 10:00 15/01/2030 14:00'
            $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
            $afterH2Ok = @(Get-BridgePreviousStatus -InputFile $path -Configuration $cfg) | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
            $afterH2Ok.To | Should -BeExactly -ExpectedValue '15/01/2030 14:00'
            $afterH2Ok.ImageHash | Should -Not -BeNullOrEmpty
            $afterH2Ok.FallbackNotifiedImageHash | Should -BeNullOrEmpty
            $afterH2Ok.MinimumTo | Should -BeNullOrEmpty
        }
    }

    It -Name 'Uses CurrentBridge.Timestamp rather than later wall clock when image downloads cross the scheduled end time' -Test {
        ConvertTo-Json -InputObject @(
            $saved,
            @{ GefyraName = $cfg.BridgeNames.isthmia; GefyraStatus = $cfg.Statuses.ClosedWithSchedule; ImageUrl = "$($cfg.Urls.BaseImage.TrimEnd('/'))/image-bridge-open-with-schedule-isthmia.php?1"; ImageHash = 'ist-h1'; To = '15/01/2030 14:00' }
        ) | Set-Content -LiteralPath $path -Encoding utf8BOM

        $poll.Now = $endUtc.AddSeconds(-1)
        $poll.Html = Get-OpeningReplayHtml -PoseidoniaImages $plainImage
        Mock -ModuleName BridgeWatcher -CommandName Invoke-WebRequest -MockWith {
            if ($Uri -eq $cfg.Urls.Source) { return @{ Content = $poll.Html } }
            if ($Uri -like '*with-schedule-isthmia*.php*') {
                $poll.Now = $endUtc.AddSeconds(30)
                return @{ Content = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A) }
            }
            throw "Unexpected network request: $Uri"
        }

        $null = Update-BridgeStatus @params
        $afterPreEnd = @(Get-BridgePreviousStatus -InputFile $path -Configuration $cfg) | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $afterPreEnd.Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 0
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly -Scope It

        $poll.Now = $endUtc.AddSeconds(60)
        $null = Update-BridgeStatus @params
        $afterFirstPostEnd = @(Get-BridgePreviousStatus -InputFile $path -Configuration $cfg) | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $afterFirstPostEnd.Observation.ConsecutiveOpenCount | Should -Be -ExpectedValue 1
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 0 -Exactly -Scope It

        $poll.Now = $endUtc.AddSeconds(120)
        $null = Update-BridgeStatus @params
        Should -Invoke -CommandName Invoke-BridgeOpenedNotification -ModuleName BridgeWatcher -Times 1 -Exactly -Scope It
    }

    It -Name 'Sends the unreadable-schedule fallback and pins FallbackNotifiedImageHash when status-fetch download fails but OCR download succeeds' -Test {
        $script:sentMessages = [System.Collections.Generic.List[string]]::new()
        $script:fetchAttempt = 0
        Mock -ModuleName BridgeWatcher -CommandName Send-BridgeNotification -MockWith {
            $script:sentMessages.Add($Message)
        }
        Mock -ModuleName BridgeWatcher -CommandName Get-BridgeImageBuffer -MockWith {
            $script:fetchAttempt++
            if ($script:fetchAttempt -eq 1) {
                throw 'HTTP 503 during status fetch'
            }
            return [byte[]]@(42, 43, 44, 45)
        }
        Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOCRRequest -MockWith {
            return [pscustomobject]@{ responses = @([pscustomobject]@{}) }
        }
        ConvertTo-Json -InputObject @(
            @{ GefyraName = $cfg.BridgeNames.poseidonia; GefyraStatus = $cfg.Statuses.Open; ImageUrl = "$($cfg.Urls.BaseImage.TrimEnd('/'))/image-bridge-open-no-schedule.php?1"; ImageHash = $null },
            @{ GefyraName = $cfg.BridgeNames.isthmia; GefyraStatus = $cfg.Statuses.Open; ImageUrl = "$($cfg.Urls.BaseImage.TrimEnd('/'))/image-bridge-open-no-schedule.php?1"; ImageHash = $null }
        ) | Set-Content -LiteralPath $path -Encoding utf8BOM

        $poll.Html = Get-OpeningReplayHtml -PoseidoniaImages '<img src="image-bridge-open-with-schedule-posidonia.php?1">' -IsthmiaOpen
        $null = Update-BridgeStatus @params -WarningAction SilentlyContinue

        $script:sentMessages.Count | Should -Be -ExpectedValue 1
        $script:sentMessages[0] | Should -BeLike -ExpectedValue '*Δεν κατέστη δυνατή η αυτόματη ανάγνωση*'
        $afterOcrDownload = @(Get-BridgePreviousStatus -InputFile $path -Configuration $cfg) | Where-Object -Property GefyraName -EQ -Value $saved.GefyraName
        $afterOcrDownload.FallbackNotifiedImageHash | Should -Not -BeNullOrEmpty

        $null = Update-BridgeStatus @params -WarningAction SilentlyContinue
        $script:sentMessages.Count | Should -Be -ExpectedValue 1
    }
}
