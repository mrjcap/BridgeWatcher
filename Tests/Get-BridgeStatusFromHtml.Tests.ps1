Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force



Describe -Name 'Get-BridgeStatusFromHtml' -Fixture {

    BeforeAll -Scriptblock {
        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeStatusFromHtml.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeImage.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Resolve-BridgeStateForChange.ps1"

        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeStatusObject.ps1"
        $script:Config = New-BridgeConfiguration
    }




    Context -Name 'Όταν δεν βρίσκονται εικόνες' -Fixture {

        It -Name 'Πετάει σφάλμα BridgeImagesNotFound όταν δεν επιστρέφονται εικόνες' -Test {


            Mock -CommandName Get-BridgeImage -MockWith { $null }

            $html = '<html><body>no images</body></html>'

            $timestamp = '2025-04-18T08:00:00'

            $errs = @()
            Get-BridgeStatusFromHtml -Configuration $script:Config -Html $html -Timestamp $timestamp -ErrorVariable errs -ErrorAction SilentlyContinue
            $matchFound = [bool]($errs.FullyQualifiedErrorId -match 'BridgeImagesNotFound')
            $matchFound | Should -Be -ExpectedValue $true

        }

        It -Name 'Πετάει σφάλμα BridgeStatusPatternNotFound όταν οι εικόνες δεν ταιριάζουν σε κανένα πρότυπο' -Test {
            Mock -CommandName Get-BridgeImage -MockWith {
                return [System.Collections.ArrayList]@(
                    [pscustomobject]@{ src = 'unknown-banner.jpg' }
                )
            }
            Mock -CommandName Write-BridgeLog -MockWith { }

            $html = '<html><body>unrecognized images</body></html>'
            $timestamp = '2025-04-18T08:00:00'

            $errs = @()
            $result = Get-BridgeStatusFromHtml -Configuration $script:Config -Html $html -Timestamp $timestamp -ErrorVariable errs -ErrorAction SilentlyContinue
            $result | Should -BeNullOrEmpty
            $matchFound = [bool]($errs.FullyQualifiedErrorId -match 'BridgeStatusPatternNotFound')
            $matchFound | Should -Be -ExpectedValue $true
            Should -Invoke -CommandName Write-BridgeLog -ParameterFilter {
                $Message -like '*Η γέφυρα θα θεωρηθεί Ανοιχτή*'
            } -Times 0 -Exactly -Scope It
        }

    }

    Context -Name 'Όταν υπάρχει Open image με ή χωρίς info εικόνα' -Fixture {

        It -Name 'Recognizes open bridge images without a numeric cache-buster query string' -Test {
            Mock -CommandName Write-BridgeLog -MockWith { }

            $html = @'
<div class="panel panel-primary">
    <h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4>
    <img src="image-bridge-open-no-schedule.php">
    <img src="info.php?12345">
</div>
<div class="panel panel-primary">
    <h4><b>ΙΣΘΜΊΑ</b></h4>
    <img src="image-bridge-open-no-schedule.php">
    <img src="info.php?12345">
</div>
'@
            $result = @(Get-BridgeStatusFromHtml -Html $html -Timestamp '2025-04-18T08:00:00' -Configuration $script:Config -ErrorAction Stop)

            $result.Count | Should -Be -ExpectedValue 2
            ($result | Where-Object -FilterScript { $_.GefyraName -eq $script:Config.BridgeNames.poseidonia }).GefyraStatus | Should -BeExactly -ExpectedValue $script:Config.Statuses.Open
            ($result | Where-Object -FilterScript { $_.GefyraName -eq $script:Config.BridgeNames.isthmia }).GefyraStatus | Should -BeExactly -ExpectedValue $script:Config.Statuses.Open
        }

        It -Name 'Δεν καταγράφει προειδοποίηση info.php όταν υπάρχει εικόνα info.php?12345 στο HTML' -Test {
            Mock -CommandName Write-BridgeLog -MockWith { }

            $html = @'
<div class="panel panel-primary">
    <h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4>
    <img src="image-bridge-open-no-schedule.php?12345">
    <img src="info.php?12345">
</div>
<div class="panel panel-primary">
    <h4><b>ΙΣΘΜΊΑ</b></h4>
    <img src="image-bridge-open-no-schedule.php?12345">
    <img src="info.php?12345">
</div>
'@
            $timestamp = '2025-04-18T08:00:00'

            $result = Get-BridgeStatusFromHtml -Html $html -Timestamp $timestamp -Configuration $script:Config

            $result.Count | Should -Be -ExpectedValue 2
            Should -Invoke -CommandName Write-BridgeLog -ParameterFilter {
                $Message -like '*Λείπει η εικόνα info.php*'
            } -Times 0 -Exactly -Scope It
        }

        It -Name 'Δημιουργεί προειδοποίηση για Open κατάσταση χωρίς info εικόνα' -Test {
            $config = New-BridgeConfiguration

            Mock -CommandName Get-BridgeImage -MockWith {
                param($HtmlContent, $Location)
                $null = $HtmlContent
                if ($Location -eq 'poseidonia') {
                    return [System.Collections.ArrayList]@(
                        [pscustomobject]@{ src = 'image-bridge-open-no-schedule.php?123' }
                    )
                }
                return [System.Collections.ArrayList]@(
                    [pscustomobject]@{ src = 'image-bridge-open-no-schedule.php?456' }
                )
            }

            Mock -CommandName Write-BridgeLog -MockWith { }

            $html = '<html><body>dummy</body></html>'
            $timestamp = '2025-04-18T08:00:00'

            $result = Get-BridgeStatusFromHtml -Html $html -Timestamp $timestamp -Configuration $config

            $result.Count | Should -Be -ExpectedValue 2

            Should -Invoke -CommandName Write-BridgeLog -ParameterFilter {
                $Message -like '*Λείπει η εικόνα info.php*'
            } -Times 2 -Scope It
        }

        It -Name 'Strips userinfo, query strings, and fragments from logged image URLs' -Test {
            $loggedMessages = [System.Collections.Generic.List[string]]::new()
            Mock -CommandName Write-BridgeLog -MockWith {
                param($Message)
                $loggedMessages.Add([string]$Message)
            }
            $html = @'
<div class="panel panel-primary"><h4>ΠΟΣΕΙΔΩΝΙΑ</h4><img src="https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php?token=secret123#frag"><img src="info.php?secret=456"></div>
<div class="panel panel-primary"><h4>ΙΣΘΜΙΑ</h4><img src="image-bridge-open-no-schedule.php?secret=789#top"><img src="info.php?secret=000"></div>
'@
            $result = Get-BridgeStatusFromHtml -Html $html -Timestamp '2025-04-18T08:00:00' -Configuration $script:Config

            $result.Count | Should -Be -ExpectedValue 2
            $joined = $loggedMessages -join "`n"
            $joined | Should -Not -Match -RegularExpression 'secret123|secret=456|secret=789|#frag|#top'
        }

        It -Name 'Redacts credentials, whitespace userinfo, and query secrets in diagnostic logs (<Case>)' -ForEach @(
            @{ Case = 'scheme-relative credentials'; Src = '//reader:secret@www.topvision.gr/dioriga/image-bridge-open-no-schedule.php?token=q1#frag'; ExpectedPattern = 'https://www\.topvision\.gr/dioriga/image-bridge-open-no-schedule\.php'; ForbiddenPattern = 'reader:secret|token=q1|#frag' }
            @{ Case = 'whitespace in malformed userinfo'; Src = '//user:secret word@evil.example/image-bridge-open-no-schedule.php?token=q2'; ExpectedPattern = 'https://evil\.example/image-bridge-open-no-schedule\.php'; ForbiddenPattern = 'user:secret|secret word|token=q2' }
            @{ Case = 'at-sign inside query string'; Src = 'https://evil.example/image-bridge-open-no-schedule.php?token=prefix@SECRET-query'; ExpectedPattern = 'https://evil\.example/image-bridge-open-no-schedule\.php'; ForbiddenPattern = 'prefix@SECRET|SECRET-query' }
        ) -Test {
            $loggedMessages = [System.Collections.Generic.List[string]]::new()
            Mock -CommandName Write-BridgeLog -MockWith {
                param($Message)
                $loggedMessages.Add([string]$Message)
            }
            $html = @"
<div class="panel panel-primary"><h4>ΠΟΣΕΙΔΩΝΙΑ</h4><img src="$Src"><img src="info.php?1"></div>
<div class="panel panel-primary"><h4>ΙΣΘΜΙΑ</h4><img src="image-bridge-open-no-schedule.php?2"><img src="info.php?2"></div>
"@
            { Get-BridgeStatusFromHtml -Html $html -Timestamp '2025-04-18T08:00:00' -Configuration $script:Config } | Should -Throw -ErrorId '*INVALID_IMAGE_HOST*'

            $joined = $loggedMessages -join "`n"
            $joined | Should -Match -RegularExpression $ExpectedPattern
            $joined | Should -Not -Match -RegularExpression $ForbiddenPattern
        }

        It -Name 'Continues parsing and warns when diagnostic log writes fail' -Test {
            Mock -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Daily log locked') }
            Mock -CommandName Write-Warning -MockWith {}
            $html = @'
<div class="panel panel-primary"><h4>ΠΟΣΕΙΔΩΝΙΑ</h4><img src="image-bridge-open-no-schedule.php?1"><img src="info.php?1"></div>
<div class="panel panel-primary"><h4>ΙΣΘΜΙΑ</h4><img src="image-bridge-open-no-schedule.php?2"><img src="info.php?2"></div>
'@
            $result = Get-BridgeStatusFromHtml -Html $html -Timestamp '2025-04-18T08:00:00' -Configuration $script:Config

            $result.Count | Should -Be -ExpectedValue 2
            Should -Invoke -CommandName Write-Warning -Scope It -ParameterFilter { $Message -like '*Daily log locked*' }
        }

        It -Name 'Accepts plain string regex patterns in Resolve-BridgeLocationStatus' -Test {
            Mock -CommandName Write-BridgeLog -MockWith {}
            $images = @(
                [pscustomobject]@{ src = 'image-bridge-open-no-schedule.php?1' },
                [pscustomobject]@{ src = 'info.php?1' }
            )
            $stringPatterns = [ordered]@{
                ($script:Config.Statuses.ClosedForMaintenance) = 'image-bridge-close-for-maintenance\.php(\?\d+)?'
                ($script:Config.Statuses.Open)                 = 'image-bridge-open-no-schedule\.php(\?\d+)?'
            }
            $entry = Resolve-BridgeLocationStatus -Location 'isthmia' -BridgeImages $images -StatusPatterns $stringPatterns -Timestamp '2025-04-18T08:00:00' -BaseUrl $script:Config.Urls.BaseImage -Configuration $script:Config
            $entry.GefyraStatus | Should -BeExactly -ExpectedValue $script:Config.Statuses.Open
            $entry.PSObject.Properties['HasScheduleImage'] | Should -BeNullOrEmpty
        }

        It -Name 'Returns null from Find-BridgeStatusPatternMatch without out-of-bounds indexing under StrictMode' -Test {
            $images = @([pscustomobject]@{ src = 'unrelated-image.jpg' })
            $patterns = [ordered]@{ ($script:Config.Statuses.Open) = 'image-bridge-open-no-schedule\.php' }
            Set-StrictMode -Version Latest
            try {
                (Find-BridgeStatusPatternMatch -BridgeImages $images -StatusPatterns $patterns) | Should -BeNullOrEmpty
            } finally {
                Set-StrictMode -Off
            }
        }

        It -Name 'Rejects trailing-space PNG decoys and prevents query-string status poisoning' -Test {
            Mock -CommandName Write-BridgeLog -MockWith {}
            $htmlPng = '<div class="panel panel-primary"><h4>Ποσειδωνία</h4><img src="image-bridge-open-no-schedule.php/decoy.png "><img src="info.php?1"></div><div class="panel panel-primary"><h4>Ισθμία</h4><img src="image-bridge-open-no-schedule.php?1"><img src="info.php?1"></div>'
            $errs = @()
            $resPng = @(Get-BridgeStatusFromHtml -Html $htmlPng -Timestamp '2026-12-17T10:00:00+02:00' -Configuration $script:Config -ErrorVariable errs -ErrorAction SilentlyContinue)
            $resPng.Count | Should -Be -ExpectedValue 1
            $resPng[0].GefyraName | Should -BeExactly -ExpectedValue $script:Config.BridgeNames.isthmia
            ($errs.FullyQualifiedErrorId -join ',') | Should -Match -RegularExpression 'BridgeStatusPatternNotFound'

            $htmlQueryPoison = '<div class="panel panel-primary"><h4>Ποσειδωνία</h4><img src="info.php?123&ref=/image-bridge-always-close.php"><img src="image-bridge-open-no-schedule.php?fallback=placeholder.png"></div><div class="panel panel-primary"><h4>Ισθμία</h4><img src="image-bridge-open-no-schedule.php?1"><img src="info.php?1"></div>'
            $resPoison = @(Get-BridgeStatusFromHtml -Html $htmlQueryPoison -Timestamp '2026-12-17T10:00:00+02:00' -Configuration $script:Config -ErrorAction Stop)
            $resPoison.Count | Should -Be -ExpectedValue 2
            ($resPoison | Where-Object -Property GefyraName -EQ -Value $script:Config.BridgeNames.poseidonia).GefyraStatus | Should -BeExactly -ExpectedValue $script:Config.Statuses.Open
        }

        It -Name 'Formats Bridge.Status Timestamp consistently across el-GR, th-TH, ISO offsets, and fallback strings' -Test {
            $origCulture = [System.Globalization.CultureInfo]::CurrentCulture
            try {
                [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('el-GR')
                $day25 = [pscustomobject]@{ PSTypeName = 'Bridge.Status'; GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = [datetime]::new(2026, 1, 25, 14, 30, 0) }
                $day05 = [pscustomobject]@{ PSTypeName = 'Bridge.Status'; GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = [datetime]::new(2026, 1, 5, 14, 30, 0) }
                $isoOffset = [pscustomobject]@{ PSTypeName = 'Bridge.Status'; GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2026-01-25T14:30:00+02:00' }
                $badTs = [pscustomobject]@{ PSTypeName = 'Bridge.Status'; GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = 'not-a-timestamp' }

                ($day25 | Format-Table | Out-String) | Should -Match -RegularExpression '2026-01-25 14:30'
                ($day05 | Format-Table | Out-String) | Should -Match -RegularExpression '2026-01-05 14:30'
                ($isoOffset | Format-Table | Out-String) | Should -Match -RegularExpression '2026-01-25 14:30'
                ($badTs | Format-Table | Out-String) | Should -Match -RegularExpression 'not-a-timestamp'

                [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('th-TH')
                ($day25 | Format-Table | Out-String) | Should -Match -RegularExpression '2026-01-25 14:30'
            } finally {
                [System.Threading.Thread]::CurrentThread.CurrentCulture = $origCulture
            }
        }

    }

}

