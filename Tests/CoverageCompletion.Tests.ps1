Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1') -Force

Describe -Name 'Phase 2A helper and edge-branch coverage verification' -Fixture {
    BeforeAll -Scriptblock {
        $script:Mod = Get-Module -Name 'BridgeWatcher'
        $script:CfgDir = Join-Path -Path $TestDrive -ChildPath 'cov-cfg'
        $null = New-Item -ItemType Directory -Path $script:CfgDir -Force
        $script:Cfg = New-BridgeConfiguration -LogDirectory (Join-Path -Path $script:CfgDir -ChildPath 'logs')
    }

    It -Name 'Falls back to fullTextAnnotation.text in ConvertFrom-BridgeOCRResult' -Test {
        $resp = [pscustomobject]@{
            responses = @(
                [pscustomobject]@{
                    fullTextAnnotation = [pscustomobject]@{
                        text = 'Από 10/07/2027 10:00 Έως 10/07/2027 11:00'
                    }
                }
            )
        }
        $payload = & $script:Mod { param($r) Get-BridgeOcrResponsePayload -ApiResponse $r } $resp
        $payload.OcrText | Should -Match -RegularExpression '10/07/2027'
        $payload.HasError | Should -BeFalse
    }

    It -Name 'Truncates oversized OCR text and rejects unrealistic >30 day durations in ConvertTo-BridgeTimeRange' -Test {
        $longLine = ('x' * 70000) + ' 10/07/2027 10:00 10/07/2027 11:00'
        $null = & $script:Mod { param($l) ConvertTo-BridgeTimeRange -Lines @($l) } $longLine
        $tooLong = & $script:Mod { ConvertTo-BridgeTimeRange -Lines @('01/01/2027 10:00 - 15/03/2027 10:00') -WarningAction SilentlyContinue }
        $tooLong | Should -BeNullOrEmpty
    }

    It -Name 'Covers Export-BridgeStatusJson blank parent, backup delete warning, and -WhatIf return object' -Test {
        $dirRes = & $script:Mod { param($c) Initialize-BridgeExportDirectory -Path 'snapshot-only.json' -DirectoryNotExistsMessage 'missing' -ErrorStage 'err' -Configuration $c } $script:Cfg
        $dirRes | Should -BeNullOrEmpty

        $bakPath = Join-Path -Path $TestDrive -ChildPath 'locked-bak'
        $null = New-Item -ItemType Directory -Path $bakPath -Force
        $bakFile = Join-Path -Path $bakPath -ChildPath 's.bak'
        [System.IO.File]::WriteAllText($bakFile, 'bak')
        $tmpFile = Join-Path -Path $bakPath -ChildPath 's.tmp'
        $destFile = Join-Path -Path $bakPath -ChildPath 's.json'
        $fsLock = [System.IO.File]::Open($bakFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            $warns = @(& $script:Mod {
                param($t, $b, $d)
                Complete-BridgeAtomicWriteCleanup -TmpPath $t -BackupPath $b -Destination $d -Replaced $true 3>&1
            } $tmpFile $bakFile $destFile)
            if ($IsWindows) {
                $warns.Count | Should -BeGreaterThan -ExpectedValue 0
            }
        } finally {
            $fsLock.Dispose()
        }

        $roBakDir = Join-Path -Path $TestDrive -ChildPath 'ro-bak'
        $null = New-Item -ItemType Directory -Path $roBakDir -Force
        $roBakFile = Join-Path -Path $roBakDir -ChildPath 's.bak'
        [System.IO.File]::WriteAllText($roBakFile, 'bak')
        $roTmpFile = Join-Path -Path $roBakDir -ChildPath 's.tmp'
        $roDestFile = Join-Path -Path $roBakDir -ChildPath 's.json'
        Mock -ModuleName 'BridgeWatcher' -CommandName Test-Path -MockWith { $true }
        & $script:Mod {
            param($t, $b, $d)
            Complete-BridgeAtomicWriteCleanup -TmpPath $t -BackupPath $b -Destination $d -Replaced $true -WarningAction SilentlyContinue
        } $roTmpFile $roBakFile $roDestFile

        if (-not $IsWindows) {
            $roDir2 = Join-Path -Path $TestDrive -ChildPath 'ro-bak-chmod'
            $null = New-Item -ItemType Directory -Path $roDir2 -Force
            $roFile2 = Join-Path -Path $roDir2 -ChildPath 'x.bak'
            [System.IO.File]::WriteAllText($roFile2, 'bak')
            $null = & chmod 500 $roDir2
            try {
                $warns2 = @(& $script:Mod {
                    param($t, $b, $d)
                    Complete-BridgeAtomicWriteCleanup -TmpPath $t -BackupPath $b -Destination $d -Replaced $true -WarningAction Continue 3>&1
                } (Join-Path -Path $roDir2 -ChildPath 'x.tmp') $roFile2 (Join-Path -Path $roDir2 -ChildPath 'x.json'))
                $warns2.Count | Should -BeGreaterThan -ExpectedValue 0
            } finally {
                $null = & chmod 700 $roDir2
            }
        }

        $wiPath = Join-Path -Path $TestDrive -ChildPath 'whatif-export.json'
        $wiRes = & $script:Mod {
            param($p, $c)
            Export-BridgeStatusJson -Data @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' }) -Path $p -Configuration $c -WhatIf
        } $wiPath $script:Cfg
        $wiRes.Success | Should -BeFalse
        $wiRes.Skipped | Should -BeTrue
        $wiRes.ErrorCode | Should -BeExactly -ExpectedValue 'SKIPPED_SHOULD_PROCESS'
    }

    It -Name 'Covers Get-BridgeRetryAfterSecond Delta, Date, empty, and InnerException.Response' -Test {
        $rDelta = [pscustomobject]@{ Headers = [pscustomobject]@{ RetryAfter = [pscustomobject]@{ Delta = [timespan]::FromSeconds(4); Date = $null } } }
        (& $script:Mod { param($r) Get-BridgeRetryAfterSecond -Response $r } $rDelta) | Should -Be -ExpectedValue 4

        $futureDate = [datetimeoffset]::UtcNow.AddSeconds(5)
        $rDate = [pscustomobject]@{ Headers = [pscustomobject]@{ RetryAfter = [pscustomobject]@{ Delta = $null; Date = $futureDate } } }
        (& $script:Mod { param($r) Get-BridgeRetryAfterSecond -Response $r } $rDate) | Should -BeGreaterOrEqual -ExpectedValue 1

        $rEmpty = [pscustomobject]@{ Headers = [pscustomobject]@{ RetryAfter = [pscustomobject]@{ Delta = $null; Date = $null } } }
        (& $script:Mod { param($r) Get-BridgeRetryAfterSecond -Response $r } $rEmpty) | Should -BeNullOrEmpty

        $innerResp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
        $innerEx = [Microsoft.PowerShell.Commands.HttpResponseException]::new('429', $innerResp)
        $outerEx = [System.Exception]::new('outer', $innerEx)
        try {
            $info = & $script:Mod { param($e) Get-BridgeHttpExceptionInfo -Exception $e -FatalStatusCodes @(400) } $outerEx
            $info.StatusCode | Should -Be -ExpectedValue 429
            $info.IsFatal | Should -BeFalse
        } finally {
            $innerResp.Dispose()
        }
    }

    It -Name 'Covers Get-BridgeImage normalization, heading-close, and trailing-slash trimming' -Test {
        (& $script:Mod { ConvertTo-BridgeNormalizedGreekText -Text '' }) | Should -BeExactly -ExpectedValue ''
        $tag = [regex]::Match('</div>', '</div>')
        (& $script:Mod { param($t) Test-BridgeMalformedHeadingClose -ScanHtml '<h3>x</h3></div>' -Tag $t -SeenPanelBody $true } $tag) | Should -BeFalse
        $html = '<div class="panel-primary"><h3>Ισθμία</h3><img src="image-bridge-open-no-schedule.php/"></div>'
        $imgs = & $script:Mod { param($h, $c) Get-BridgeImage -HtmlContent $h -Location 'isthmia' -Configuration $c } $html $script:Cfg
        $imgs[0].src | Should -BeExactly -ExpectedValue 'image-bridge-open-no-schedule.php'
    }

    It -Name 'Covers Test-BridgeCandidateImageOrigin edge branches' -Test {
        (& $script:Mod { Test-BridgeCandidateImageOrigin -Src '' -BaseUrl 'https://www.topvision.gr/dioriga' }) | Should -BeFalse
        (& $script:Mod { Test-BridgeCandidateImageOrigin -Src 'a.php' -BaseUrl 'not-a-uri' }) | Should -BeTrue
        (& $script:Mod { Test-BridgeCandidateImageOrigin -Src 'http://[::bad' -BaseUrl 'https://www.topvision.gr/dioriga' }) | Should -BeFalse
        (& $script:Mod { Test-BridgeCandidateImageOrigin -Src 'http://www.topvision.gr/a.php' -BaseUrl 'https://www.topvision.gr/dioriga' }) | Should -BeFalse
    }

    It -Name 'Covers Get-BridgeStatusObject base URI cache, magic bytes, size caps, and invalid BaseUrl' -Test {
        & $script:Mod {
            Resolve-BridgeCachedBaseUri -BaseUrl ''
            $script:LastBaseUriObject | Should -BeNullOrEmpty
            Resolve-BridgeCachedBaseUri -BaseUrl 'not-a-uri'
            $script:LastBaseUriObject | Should -BeNullOrEmpty
            (Test-BridgeImageMagicByte -Bytes ([byte[]]@(1, 2))) | Should -BeFalse
            (Test-BridgeImageMagicByte -Bytes ([byte[]]@(0xFF, 0xD8, 0xFF, 0xE0))) | Should -BeTrue
            (Test-BridgeImageMagicByte -Bytes ([byte[]]@(0x47, 0x49, 0x46, 0x38, 0x39, 0x61))) | Should -BeTrue
            (Test-BridgeImageMagicByte -Bytes ([byte[]]@(0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50))) | Should -BeTrue
            (Test-BridgeImageMagicByte -Bytes ([byte[]]@(0x42, 0x4D, 0, 0))) | Should -BeTrue
            (Get-BridgeSanitizedDisplayUrl -Url 'image.php' -BaseUrl 'not-a-uri') | Should -BeExactly -ExpectedValue '<unparseable-uri>'
        }

        $tooBigStream = [System.IO.MemoryStream]::new([byte[]]::new(7400001))
        try {
            { & $script:Mod { param($s) Get-BridgeResponseRawByte -Response ([pscustomobject]@{ RawContentStream = $s; Content = '' }) } $tooBigStream } | Should -Throw -ExpectedMessage '*7.4 MB*'
        } finally {
            $tooBigStream.Dispose()
        }

        { & $script:Mod { Read-BridgeImageResponseBytes -Response ([pscustomobject]@{ StatusCode = 500; Content = [byte[]]@(1, 2, 3, 4) }) } } | Should -Throw -ExpectedMessage '*500*'
        { & $script:Mod { Read-BridgeImageResponseBytes -Response ([pscustomobject]@{ StatusCode = 200; Content = [byte[]]::new(7400001) }) } } | Should -Throw -ExpectedMessage '*7.4 MB*'

        { & $script:Mod {
            $caller = & { [CmdletBinding()] param(); $PSCmdlet }
            Resolve-BridgeTrustedImageUrl -BaseUrl 'not-a-uri' -ImageSrc 'a.php' -Cmdlet $caller
        } } | Should -Throw -ExpectedMessage '*Untrusted*'
    }

    It -Name 'Covers Invoke-BridgeOCRGoogleCloud catch sanitization and Confirm-BridgeVisionResponse guards' -Test {
        Mock -ModuleName 'BridgeWatcher' -CommandName Get-BridgeImageBuffer -MockWith { return ,([byte[]](0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)) }
        Mock -ModuleName 'BridgeWatcher' -CommandName Invoke-BridgeOCRRequest -MockWith { throw 'boom https://user:secret@example.com/path?key=abc' }
        { & $script:Mod { param($c) Invoke-BridgeOCRGoogleCloud -Configuration $c -ApiKey 'k' -ImageUri 'https://www.topvision.gr/dioriga/a.php' -WarningAction SilentlyContinue } $script:Cfg } | Should -Throw -ExpectedMessage '*secret*'
        $savedRx = & $script:Mod { $script:ErrorUrlSanitizeRegex }
        try {
            & $script:Mod { $script:ErrorUrlSanitizeRegex = $null }
            { & $script:Mod { param($c) Invoke-BridgeOCRGoogleCloud -Configuration $c -ApiKey 'k' -ImageUri 'https://www.topvision.gr/dioriga/a.php' -WarningAction SilentlyContinue } $script:Cfg } | Should -Throw -ExpectedMessage '*secret*'
        } finally {
            & $script:Mod { param($rx) $script:ErrorUrlSanitizeRegex = $rx } $savedRx
        }

        { & $script:Mod { Confirm-BridgeVisionResponse -Response $null -TransientGrpcCodes @(14) } } | Should -Throw -ExpectedMessage '*empty*'
        $nonTransient = [pscustomobject]@{ error = [pscustomobject]@{ code = 'BAD'; message = 'nope' } }
        $caught = $null
        try {
            & $script:Mod { param($r) Confirm-BridgeVisionResponse -Response $r -TransientGrpcCodes @(14) } $nonTransient
        } catch {
            $caught = $_.Exception
        }
        $caught.Data['BridgeOcrFatal'] | Should -BeTrue
    }

    It -Name 'Covers New-BridgeConfiguration UNC/SSRF checks, section allowlist, and CLI override precedence' -Test {
        $badUncCfg = New-BridgeConfiguration -LogDirectory (Join-Path -Path $script:CfgDir -ChildPath 'unc')
        $badUncCfg.Defaults.LogDirectory = '//server/share/logs'
        { & $script:Mod { param($d) Assert-BridgeConfigurationDefault -Defaults $d } $badUncCfg.Defaults } | Should -Throw -ExpectedMessage '*UNC*'

        (& $script:Mod { Test-BridgeHttpsUrl -Url 'https://user@example.com/' }) | Should -BeFalse
        (& $script:Mod { Test-BridgeHttpsUrl -Url 'https://[::ffff:169.254.169.254]/' }) | Should -BeFalse
        (& $script:Mod { Test-BridgeHttpsUrl -Url 'https://0.0.0.0/' }) | Should -BeFalse
        (& $script:Mod { Test-BridgeHttpsUrl -Url 'https://169.254.169.254/latest/meta-data/' }) | Should -BeFalse
        (& $script:Mod { Test-BridgeHttpsUrl -Url 'https://[fe80::1]/' }) | Should -BeFalse

        $badSection = [pscustomobject]@{ Defaults = [pscustomobject]@{ UnknownKey = 1 } }
        { & $script:Mod { param($c, $f) Merge-BridgeConfigOverrideSection -Config $c -FileConfig $f -Section 'Defaults' -AllowedKeys @('IntervalSeconds') -BlockedNames @('ToString') } $script:Cfg $badSection } | Should -Throw -ExpectedMessage '*Unsupported*'

        $overrideCfg = New-BridgeConfiguration -LogDirectory (Join-Path -Path $script:CfgDir -ChildPath 'ov')
        $bound = @{
            BaseUrl                = 'https://override.example.test/dioriga/'
            OCRApiUrl              = 'https://ocr.example.test/v1'
            PushoverApiUrl         = 'https://po.example.test/1'
            DefaultIntervalSeconds = 45
            LogDirectory           = (Join-Path -Path $script:CfgDir -ChildPath 'ov-cli')
        }
        & $script:Mod { param($c, $b) Resolve-BridgeBoundConfigurationOverride -Config $c -BoundParameters $b } $overrideCfg $bound
        $overrideCfg.Urls.BaseImage | Should -BeExactly -ExpectedValue 'https://override.example.test/dioriga'
        $overrideCfg.Urls.OCRApi | Should -BeExactly -ExpectedValue 'https://ocr.example.test/v1'
        $overrideCfg.Defaults.IntervalSeconds | Should -Be -ExpectedValue 45

        { & $script:Mod { param($c) Import-BridgeConfigurationOverride -Config $c -ConfigurationPath '//server/share/cfg.json' } $script:Cfg } | Should -Throw -ExpectedMessage '*UNC*'
        { New-BridgeConfiguration -BaseUrl '   ' } | Should -Throw -ExpectedMessage '*blank*'
    }

    It -Name 'Covers Write-BridgeLog invalid log date skip and long message truncation' -Test {
        $logDir = Join-Path -Path $TestDrive -ChildPath 'log-rot'
        $null = New-Item -ItemType Directory -Path $logDir -Force
        $badDateLog = Join-Path -Path $logDir -ChildPath 'BridgeWatcher-2026-99-99.log'
        [System.IO.File]::WriteAllText($badDateLog, 'keep')
        (Get-Item -LiteralPath $badDateLog).LastWriteTime = (Get-Date).AddDays(-60)
        & $script:Mod { param($d) Remove-BridgeExpiredLogFile -LogDirectory $d -RetentionDays 7 } $logDir
        Test-Path -LiteralPath $badDateLog | Should -BeTrue

        $longMsg = 'a' * 9000
        $san = & $script:Mod { param($m) Format-BridgeSanitizedLogText -Message $m } $longMsg
        $san.Length | Should -Be -ExpectedValue 8192
        $san.EndsWith('...') | Should -BeTrue
    }

    It -Name 'Covers Get-BridgePreviousStatus stream cleanup and invalid record skipping' -Test {
        $missing = Join-Path -Path $TestDrive -ChildPath 'missing-prev.json'
        $badJson = Join-Path -Path $TestDrive -ChildPath 'bad-prev.json'
        [System.IO.File]::WriteAllText($badJson, '[{"GefyraName":"","GefyraStatus":"Open"},{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]')
        $recs = @(Get-BridgePreviousStatus -InputFile $badJson -Configuration $script:Cfg)
        $recs.Count | Should -Be -ExpectedValue 1
        $recs[0].GefyraName | Should -BeExactly -ExpectedValue 'Ισθμία'
        $null = $missing
    }

    It -Name 'Covers Get-BridgeStatus error details redaction and Confirm-BridgeStatusWebResponse limits' -Test {
        $ex = [System.Exception]::new('HTTP fail')
        $er = [System.Management.Automation.ErrorRecord]::new($ex, 'E', [System.Management.Automation.ErrorCategory]::ConnectionError, $null)
        $er.ErrorDetails = [System.Management.Automation.ErrorDetails]::new('details https://user:pw@example.com/a?k=1')
        $outEr = & $script:Mod { param($e, $c) Get-BridgeStatusWebErrorRecord -HttpError $e -Configuration $c } $er $script:Cfg
        $outEr.FullyQualifiedErrorId | Should -Match -RegularExpression '^HTTP_ERROR'

        { & $script:Mod { Confirm-BridgeStatusWebResponse -Response ([pscustomobject]@{ StatusCode = 503; Content = 'err' }) } } | Should -Throw -ExpectedMessage '*503*'
        { & $script:Mod { Confirm-BridgeStatusWebResponse -Response ([pscustomobject]@{ StatusCode = 200; Content = ('x' * 5242881) }) } } | Should -Throw -ExpectedMessage '*5 MB*'
    }

    It -Name 'Covers ConsecutiveOpenCount string parsing in Invoke-BridgeStatusComparison' -Test {
        $obs = [pscustomobject]@{ Observation = [pscustomobject]@{ Status = 'Ανοιχτή'; ConsecutiveOpenCount = '3' } }
        (& $script:Mod { param($r) Get-BridgeOpenObservationCount -Bridge $r -ExpectedStatus 'Ανοιχτή' } $obs) | Should -Be -ExpectedValue 3
    }

    It -Name 'Covers ConvertTo-BridgeBoundedRuneText surrogate boundary and Send-BridgePushover >512 URL' -Test {
        (& $script:Mod { ConvertTo-BridgeBoundedRuneText -Text 'short' -MaxLength 10 }) | Should -BeExactly -ExpectedValue 'short'
        $emojiStr = 'ab' + [char]::ConvertFromUtf32(0x1F600) + 'cde'
        $cut = & $script:Mod { param($t) ConvertTo-BridgeBoundedRuneText -Text $t -MaxLength 6 } $emojiStr
        $cut.EndsWith('...') | Should -BeTrue
        $cut.Length | Should -BeLessOrEqual -ExpectedValue 6

        $longUrl = 'https://example.com/' + ('a' * 510)
        { Send-BridgePushover -PoUserKey 'u' -PoApiKey 'k' -Message 'hi' -Url $longUrl -Configuration $script:Cfg -Confirm:$false } | Should -Throw -ExpectedMessage '*512*'
    }

    It -Name 'Covers Update-BridgeStatus locked stamp, untrusted tool fallback, envelope array check, transient journal read, and lock dispose warning' -Test {
        $lkSnap = Join-Path -Path $TestDrive -ChildPath 'locked-stamp.json'
        [System.IO.File]::WriteAllText($lkSnap, '[]')
        $lkFs = [System.IO.File]::Open($lkSnap, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            if ($IsWindows) {
                $stamp = & $script:Mod { param($p) Get-BridgeSnapshotFileStamp -Path $p -WarningAction SilentlyContinue } $lkSnap
                $stamp | Should -BeExactly -ExpectedValue 'UNREADABLE'
            }
        } finally {
            $lkFs.Dispose()
        }
        if (-not $IsWindows) {
            $unrSnap = Join-Path -Path $TestDrive -ChildPath 'unreadable-stamp.json'
            [System.IO.File]::WriteAllText($unrSnap, '[]')
            $null = & chmod 000 $unrSnap
            try {
                $stampU = & $script:Mod { param($p) Get-BridgeSnapshotFileStamp -Path $p -WarningAction SilentlyContinue } $unrSnap
                $stampU | Should -BeExactly -ExpectedValue 'UNREADABLE'
            } finally {
                $null = & chmod 600 $unrSnap
            }
        }

        if (-not $IsWindows) {
            & $script:Mod { $script:UnixToolSourceCache.Clear() }
            Mock -ModuleName 'BridgeWatcher' -CommandName Get-Command -ParameterFilter { $Name -eq 'stat' } -MockWith { [pscustomobject]@{ Source = '/tmp/untrusted/stat' } }
            $resolved = & $script:Mod { Get-BridgeUnixToolSource -Name 'stat' }
            $resolved | Should -Match -RegularExpression '^/(usr/)?bin/stat$'
            & $script:Mod { $script:UnixToolSourceCache.Clear() }
        }

        $badEnv = [pscustomobject]@{ Stamp = 'ABC'; Data = 'not-an-array' }
        (& $script:Mod { param($p) Test-BridgePendingCheckpointEnvelope -Parsed $p -CurrentStamp 'ABC' } $badEnv) | Should -BeFalse

        $jDir = Join-Path -Path $TestDrive -ChildPath 'j-read-err'
        $null = New-Item -ItemType Directory -Path $jDir -Force
        $jFile = Join-Path -Path $jDir -ChildPath 'a.pending.json'
        [System.IO.File]::WriteAllText($jFile, '{}')
        Mock -ModuleName 'BridgeWatcher' -CommandName Test-BridgeOwnedPrivatePath -MockWith { $true }
        Mock -ModuleName 'BridgeWatcher' -CommandName Get-Content -MockWith { throw [System.IO.IOException]::new('busy') }
        $jWarns = @(& $script:Mod { param($j) Read-BridgePendingCheckpointFile -JournalPath $j -CurrentStamp 'ABC' -WarningAction Continue 3>&1 } $jFile)
        $jWarns.Count | Should -BeGreaterThan -ExpectedValue 0

        $updSnap = Join-Path -Path $TestDrive -ChildPath 'disp-err.json'
        $badLock = [pscustomobject]@{}
        $badLock | Add-Member -MemberType ScriptMethod -Name 'Dispose' -Value { throw [System.IO.IOException]::new('dispose boom') }
        Mock -ModuleName 'BridgeWatcher' -CommandName Wait-BridgePathLock -ParameterFilter { $Prefix -eq 'BridgeWatcherSnapshot' } -MockWith { return $badLock }
        Mock -ModuleName 'BridgeWatcher' -CommandName Get-BridgeStatus -MockWith { return @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; ImageUrl = 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php'; ImageHash = $null }) }
        Mock -ModuleName 'BridgeWatcher' -CommandName Invoke-BridgeOpenedNotification -MockWith { }
        Mock -ModuleName 'BridgeWatcher' -CommandName Invoke-BridgeQuietPollCheckpoint -MockWith { }
        $dWarns = @(Update-BridgeStatus -OutputFile $updSnap -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'p' -Configuration $script:Cfg -Confirm:$false -WarningAction Continue 3>&1)
        ($dWarns | Out-String) | Should -Match -RegularExpression 'dispose boom'
    }

    It -Name 'Closes final 25 edge-branch coverage lines across helpers' -Test {
        (& $script:Mod { Format-BridgeSafeTargetUrl -Url '' }) | Should -BeExactly -ExpectedValue ''
        (& $script:Mod { Format-BridgeSafeErrorMessage -Message '' }) | Should -BeExactly -ExpectedValue ''
        $savedErrRx = & $script:Mod { $script:ErrorUrlSanitizeRegex }
        try {
            & $script:Mod { $script:ErrorUrlSanitizeRegex = $null }
            (& $script:Mod { Format-BridgeSafeErrorMessage -Message 'plain' }) | Should -BeExactly -ExpectedValue 'plain'
        } finally {
            & $script:Mod { param($r) $script:ErrorUrlSanitizeRegex = $r } $savedErrRx
        }
        $exNoInnerResp = [System.Exception]::new('outer', [System.InvalidOperationException]::new('inner'))
        (& $script:Mod { param($e) Get-BridgeHttpExceptionInfo -Exception $e -FatalStatusCodes @(400) } $exNoInnerResp).Response | Should -BeNullOrEmpty

        $cand = & $script:Mod { Get-BridgeTrustedImageCandidate -BridgeImages @([pscustomobject]@{ src = 'https://evil.example/image-bridge-open-with-schedule-x.php' }) -BaseUrl 'https://www.topvision.gr/dioriga' }
        $cand.TrustedImages.Count | Should -Be -ExpectedValue 0

        $raResp = [pscustomobject]@{ Headers = [pscustomobject]@{ RetryAfter = [pscustomobject]@{ Delta = [timespan]::FromSeconds(2); Date = $null } } }
        $raEx = [System.Exception]::new('429')
        $raEx | Add-Member -MemberType NoteProperty -Name 'Response' -Value $raResp -Force
        Mock -ModuleName 'BridgeWatcher' -CommandName Start-Sleep -MockWith { }
        $script:RetryHit = 0
        Mock -ModuleName 'BridgeWatcher' -CommandName Invoke-WebRequest -MockWith {
            $script:RetryHit++
            if ($script:RetryHit -eq 1) { throw $raEx }
            $png = [byte[]](0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
            return [pscustomobject]@{ StatusCode = 200; RawContentStream = [System.IO.MemoryStream]::new($png); Content = $png }
        }
        $buf = & $script:Mod { Get-BridgeImageBuffer -Url 'https://www.topvision.gr/dioriga/a.php' -TimeoutSec 5 }
        $buf.Length | Should -Be -ExpectedValue 8

        $erRa = [System.Management.Automation.ErrorRecord]::new($raEx, 'E', [System.Management.Automation.ErrorCategory]::ConnectionError, $null)
        (& $script:Mod { param($e) Invoke-BridgeOcrRetryWait -CaughtError $e -Attempt 1 -MaxRetries 3 } $erRa) | Should -BeTrue
        (& $script:Mod { param($e) Invoke-BridgePushoverRetryWait -CaughtError $e -Attempt 1 -MaxRetries 3 } $erRa) | Should -BeTrue

        $chgNoStatus = [pscustomobject]@{ GefyraName = 'Ισθμία'; SideIndicator = '=>' }
        $resNoStatus = & $script:Mod { param($c) Resolve-BridgeStateForChange -Change $c -PreviousState @() -CurrentState @() } $chgNoStatus
        @($resNoStatus).Count | Should -Be -ExpectedValue 0

        (& $script:Mod { Test-BridgePermanentLockException -Exception ([System.IO.PathTooLongException]::new('too long')) }) | Should -BeTrue
        $permLockKey = Join-Path -Path $TestDrive -ChildPath 'perm-lock.json'
        $heldLock = & $script:Mod { param($p) Wait-BridgePathLock -Prefix 'BW' -PathKey $p -TimeoutSeconds 2 } $permLockKey
        try {
            Mock -ModuleName 'BridgeWatcher' -CommandName Test-BridgePermanentLockException -MockWith { $true }
            { & $script:Mod { param($p) Wait-BridgePathLock -Prefix 'BW' -PathKey $p -TimeoutSeconds 1 } $permLockKey } | Should -Throw
        } finally {
            $heldLock.Dispose()
        }

        $logDir2 = Join-Path -Path $TestDrive -ChildPath 'log-nonmatch'
        $null = New-Item -ItemType Directory -Path $logDir2 -Force
        $nonDateLog = Join-Path -Path $logDir2 -ChildPath 'BridgeWatcher-notes.log'
        [System.IO.File]::WriteAllText($nonDateLog, 'keep')
        & $script:Mod { param($d) Remove-BridgeExpiredLogFile -LogDirectory $d -RetentionDays 7 } $logDir2
        Test-Path -LiteralPath $nonDateLog | Should -BeTrue

        { & $script:Mod { ConvertTo-BridgeValidatedStatusRecord -ParsedJson 'scalar' -InputFile 'bad.json' } } | Should -Throw -ExpectedMessage '*JSON array*'

        $dispMs1 = [System.IO.MemoryStream]::new()
        $dispMs2 = [System.IO.MemoryStream]::new()
        & $script:Mod { param($s) Close-BridgeWebResponse -Response $s } $dispMs1
        & $script:Mod { param($s) Close-BridgeWebResponse -Response ([pscustomobject]@{ RawContentStream = $s }) } $dispMs2

        $script:StatusRetryHit = 0
        Mock -ModuleName 'BridgeWatcher' -CommandName Invoke-WebRequest -MockWith {
            $script:StatusRetryHit++
            if ($script:StatusRetryHit -eq 1) { throw $raEx }
            return [pscustomobject]@{ StatusCode = 200; Content = '<html>ok</html>' }
        }
        $callerCmdlet = & { [CmdletBinding()] param(); $PSCmdlet }
        $stResp = & $script:Mod { param($c, $cmd) Invoke-BridgeStatusWebRequest -Uri 'https://www.topvision.gr/dioriga/' -Configuration $c -Cmdlet $cmd } $script:Cfg $callerCmdlet
        $stResp.StatusCode | Should -Be -ExpectedValue 200

        if (-not $IsWindows) {
            & $script:Mod { $script:UnixToolSourceCache.Clear() }
            Mock -ModuleName 'BridgeWatcher' -CommandName Get-Command -ParameterFilter { $Name -eq 'bw-nonexistent-tool-xyz' } -MockWith { [pscustomobject]@{ Source = '/tmp/untrusted/bw-nonexistent-tool-xyz' } }
            (& $script:Mod { Get-BridgeUnixToolSource -Name 'bw-nonexistent-tool-xyz' }) | Should -BeNullOrEmpty
        }

        Mock -ModuleName 'BridgeWatcher' -CommandName Get-Command -ParameterFilter { $Name -eq 'Get-BridgeSanitizedDisplayUrl' } -MockWith { $null }
        (& $script:Mod { Format-BridgeSafeErrorMessage -Message 'plain' }) | Should -BeExactly -ExpectedValue 'plain'

        $prefRes = & $script:Mod { param($cmd) Resolve-BridgeProcessPreference -Cmdlet $cmd -BoundParameters @{ WhatIf = $false; Confirm = $true } } $callerCmdlet
        $prefRes.Confirm | Should -BeExactly -ExpectedValue 'Low'

        Mock -ModuleName 'BridgeWatcher' -CommandName Invoke-BridgeStatusWebRequest -MockWith { [pscustomobject]@{ StatusCode = 200; Content = '<html>ok</html>' } }
        Mock -ModuleName 'BridgeWatcher' -CommandName Get-BridgeStatusFromHtml -MockWith {
            throw [System.Management.Automation.ErrorRecord]::new([System.Exception]::new('bad host'), 'INVALID_IMAGE_HOST', [System.Management.Automation.ErrorCategory]::SecurityError, $null)
        }
        $caughtHost = $null
        try {
            $null = Get-BridgeStatus -Configuration $script:Cfg
        } catch {
            $caughtHost = $_
        }
        $caughtHost.FullyQualifiedErrorId | Should -Match -RegularExpression '^INVALID_IMAGE_HOST'
    }

    It -Name 'Covers canonical symlink parent path resolution for pending journals and lock paths' -Test {
        $rootPath = if ($IsWindows) { 'C:\' } else { '/' }
        (& $script:Mod { param($p) Resolve-BridgeCanonicalParentPath -Path $p } $rootPath) | Should -BeExactly -ExpectedValue $rootPath

        $realDir = Join-Path -Path $TestDrive -ChildPath 'real-parent-dir'
        $linkDir = Join-Path -Path $TestDrive -ChildPath 'link-parent-dir'
        $null = New-Item -ItemType Directory -Path $realDir -Force
        $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
        $null = New-Item -ItemType $linkType -Path $linkDir -Target $realDir -Force

        $realLeaf = Join-Path -Path $realDir -ChildPath 'status.json'
        $linkLeaf = Join-Path -Path $linkDir -ChildPath 'status.json'
        $canonReal = & $script:Mod { param($p) Resolve-BridgeCanonicalParentPath -Path $p } $realLeaf
        $canonLink = & $script:Mod { param($p) Resolve-BridgeCanonicalParentPath -Path $p } $linkLeaf
        $canonLink | Should -BeExactly -ExpectedValue $canonReal

        $lockReal = & $script:Mod { param($p) Resolve-BridgeLockFilePath -Prefix 'Sym' -FullKey $p -LockCacheKey "Sym`0$p" } $realLeaf
        $lockLink = & $script:Mod { param($p) Resolve-BridgeLockFilePath -Prefix 'Sym' -FullKey $p -LockCacheKey "Sym`0$p" } $linkLeaf
        $lockLink | Should -BeExactly -ExpectedValue $lockReal
    }
}
