BeforeAll -Scriptblock {
    Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force
}

Describe -Name 'Wave 3 Adversarial Hardening Regression Suite' -Fixture {
    Context -Name 'POSIX Lock Reader and Verified Lock Stream' -Fixture {
        It -Name 'Enforces ErrorAction Stop on Add-Type inside Initialize-BridgePosixLockReader when type is unloaded' -Test {
            $res = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                if ($null -ne ('BridgeWatcherNative.PosixLockReader' -as [type])) {
                    return 'ALREADY_LOADED'
                }
                Mock -CommandName Add-Type -MockWith {
                    if ([string]$PesterBoundParameters['ErrorAction'] -ne 'Stop') {
                        return
                    }
                    Write-Error -Message 'addtype non-term' -ErrorAction ([string]$PesterBoundParameters['ErrorAction'])
                }
                $prevEap = $ErrorActionPreference
                try {
                    $ErrorActionPreference = 'Continue'
                    $threw = $false
                    try {
                        Initialize-BridgePosixLockReader
                    } catch {
                        $threw = $true
                    }
                    return $threw
                } finally {
                    $ErrorActionPreference = $prevEap
                }
            }
            if ($res -ne 'ALREADY_LOADED') {
                $res | Should -BeTrue
            }
        }

        It -Name 'Compiles POSIX lock reader via Add-Type MemberDefinition and handles missing libc cleanly on Windows' -Test {
            $lockFile = Join-Path -Path $TestDrive -ChildPath 'posix-token.lock'
            [System.IO.File]::WriteAllText($lockFile, 'tok123456')

            $res = InModuleScope -ModuleName BridgeWatcher -Parameters @{ LockFile = $lockFile } -ScriptBlock {
                param($LockFile)
                $origWin = $script:BridgeLogIsWindows
                try {
                    $script:BridgeLogIsWindows = $false
                    Initialize-BridgePosixLockReader
                    Initialize-BridgePosixLockReader
                    $loaded = $null -ne ('BridgeWatcherNative.PosixLockReader' -as [type])
                    $tok = Read-BridgeLockToken -LockPath $LockFile
                    return [PSCustomObject]@{ Loaded = $loaded; Token = $tok }
                } finally {
                    $script:BridgeLogIsWindows = $origWin
                }
            }

            $res.Loaded | Should -BeTrue
            if ($IsWindows) {
                $res.Token | Should -BeExactly -ExpectedValue ''
            } else {
                $res.Token | Should -BeExactly -ExpectedValue 'tok123456'
            }
        }

        It -Name 'Disposes candidate lock stream when Test-BridgeLockHandleCurrent throws and retries on DirectoryNotFoundException' -Test {
            $target = Join-Path -Path $TestDrive -ChildPath 'adv02-lock-target.json'
            $res = InModuleScope -ModuleName BridgeWatcher -Parameters @{ TargetPath = $target } -ScriptBlock {
                param($TargetPath)
                $origFn = (Get-Command -Name Test-BridgeLockHandleCurrent -CommandType Function).ScriptBlock
                $timedOut = $false
                try {
                    Set-Item -Path Function:script:Test-BridgeLockHandleCurrent -Value {
                        param($LockStream, $LockPath, $ExpectedParentDir)
                        $null = $LockStream, $LockPath, $ExpectedParentDir
                        throw [System.IO.IOException]::new('Simulated verification failure')
                    }
                    try {
                        $null = Wait-BridgePathLock -Prefix 'Adv02' -PathKey $TargetPath -TimeoutSeconds 0.15
                    } catch [System.TimeoutException] {
                        $timedOut = $true
                    }
                } finally {
                    Set-Item -Path Function:script:Test-BridgeLockHandleCurrent -Value $origFn
                }

                $reacquired = $false
                $s = Wait-BridgePathLock -Prefix 'Adv02' -PathKey $TargetPath -TimeoutSeconds 1
                try { $reacquired = ($null -ne $s) } finally { $s.Dispose() }

                $script:Wave3DirRetryCount = 0
                $script:Wave3OrigOpenLock = (Get-Command -Name Open-BridgeVerifiedLockStream -CommandType Function).ScriptBlock
                $dirRecovered = $false
                try {
                    Mock -CommandName Open-BridgeVerifiedLockStream -MockWith {
                        param($LockPath, $ExpectedParentDir)
                        if ($script:Wave3DirRetryCount -eq 0) {
                            $script:Wave3DirRetryCount++
                            throw [System.IO.DirectoryNotFoundException]::new('Simulated directory removal')
                        }
                        return (& $script:Wave3OrigOpenLock -LockPath $LockPath -ExpectedParentDir $ExpectedParentDir)
                    }
                    $s2 = Wait-BridgePathLock -Prefix 'Adv02Dir' -PathKey $TargetPath -TimeoutSeconds 1
                    try { $dirRecovered = ($null -ne $s2) } finally { $s2.Dispose() }
                } finally {
                    Remove-Variable -Name 'Wave3DirRetryCount', 'Wave3OrigOpenLock' -Scope Script -ErrorAction SilentlyContinue
                }

                return [PSCustomObject]@{
                    TimedOut     = $timedOut
                    Reacquired   = $reacquired
                    DirRecovered = $dirRecovered
                }
            }
            $res.TimedOut | Should -BeTrue
            $res.Reacquired | Should -BeTrue
            $res.DirRecovered | Should -BeTrue
        }
    }

    Context -Name 'Durable Pending Checkpoint Recovery and Safe Cleanup' -Fixture {
        It -Name 'Preserves intact journal on UNREADABLE stamp or IOException and selects higher monotonic Sequence' -Test {
            $dir = Join-Path -Path $TestDrive -ChildPath 'adv03-04-journals'
            $null = New-Item -ItemType Directory -Path $dir -Force
            $jPath = Join-Path -Path $dir -ChildPath 'seq.pending.json'
            $oPath = "$jPath.next"
            $snap = Join-Path -Path $dir -ChildPath 'snap.json'
            [System.IO.File]::WriteAllText($snap, '[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]')

            $res = InModuleScope -ModuleName BridgeWatcher -Parameters @{ JPath = $jPath; OPath = $oPath; SnapPath = $snap; DirPath = $dir } -ScriptBlock {
                param($JPath, $OPath, $SnapPath, $DirPath)
                $cfg = New-BridgeConfiguration -LogDirectory (Join-Path -Path $DirPath -ChildPath 'logs')
                $cfg.Defaults.PendingCheckpointDirectory = $DirPath
                $out = @{}

                [System.IO.File]::WriteAllText($JPath, '{"Stamp":"S1","Sequence":10,"Data":[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]}')
                $out['UnreadableReturn'] = Read-BridgePendingCheckpointFile -JournalPath $JPath -CurrentStamp 'UNREADABLE'
                $out['UnreadableKept'] = [System.IO.File]::Exists($JPath)

                [System.IO.File]::WriteAllText($OPath, '{"Stamp":"S1","Sequence":5,"Data":[{"GefyraName":"Ισθμία","GefyraStatus":"Κλειστή"}]}')
                $primaryWins = @(Read-BridgePendingCheckpointFile -JournalPath $JPath -CurrentStamp 'S1')
                $out['PrimaryWinsStatus'] = $primaryWins[0].GefyraStatus
                $out['StaleOverflowDeleted'] = -not [System.IO.File]::Exists($OPath)

                [System.IO.File]::WriteAllText($JPath, '{corrupt-primary')
                [System.IO.File]::WriteAllText($OPath, '{"Stamp":"S1","Sequence":12,"Data":[{"GefyraName":"Ποσειδωνία","GefyraStatus":"Ανοιχτή"}]}')
                $overflowOnly = @(Read-BridgePendingCheckpointFile -JournalPath $JPath -CurrentStamp 'S1')
                $out['OverflowOnlyName'] = $overflowOnly[0].GefyraName
                $out['CorruptPrimaryDeleted'] = -not [System.IO.File]::Exists($JPath)

                $overflowNoPrimary = @(Read-BridgePendingCheckpointFile -JournalPath $JPath -CurrentStamp 'S1')
                $out['OverflowNoPrimaryCount'] = $overflowNoPrimary.Count

                [System.IO.File]::WriteAllText($JPath, '{"Stamp":"S1","Sequence":20,"Data":[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]}')
                [System.IO.File]::WriteAllText($OPath, '{corrupt-overflow')
                $primaryOnly = @(Read-BridgePendingCheckpointFile -JournalPath $JPath -CurrentStamp 'S1')
                $out['PrimaryOnlyCount'] = $primaryOnly.Count
                $out['CorruptOverflowDeleted'] = -not [System.IO.File]::Exists($OPath)

                [System.IO.File]::WriteAllText($JPath, '{corrupt-1')
                [System.IO.File]::WriteAllText($OPath, '{corrupt-2')
                $bothCorrupt = Read-BridgePendingCheckpointFile -JournalPath $JPath -CurrentStamp 'S1'
                $out['BothCorruptNull'] = ($null -eq $bothCorrupt)
                $out['BothCorruptDeleted'] = (-not [System.IO.File]::Exists($JPath)) -and (-not [System.IO.File]::Exists($OPath))

                $bracketPath = Join-Path -Path $DirPath -ChildPath 'j[1].pending.json'
                [System.IO.File]::WriteAllText($bracketPath, '{corrupt-bracket')
                $null = Read-BridgePendingCheckpointFile -JournalPath $bracketPath -CurrentStamp 'S1'
                $out['BracketCorruptDeleted'] = -not [System.IO.File]::Exists($bracketPath)

                [System.IO.File]::WriteAllText($JPath, '{"Stamp":"S1","Sequence":30,"Data":[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]}')
                Mock -CommandName Get-Content -MockWith { throw [System.IO.IOException]::new('locked') }
                $ioRes = Read-BridgePendingJournalCandidate -CandidatePath $JPath -CurrentStamp 'S1' -WarningAction SilentlyContinue
                $out['IoKeepIntact'] = $ioRes.KeepIntact

                $key = [System.IO.Path]::GetFullPath($SnapPath)
                $script:PendingCheckpointBySnapshot[$key] = @{
                    Stamp        = 'PREVSTAMP'
                    JournalStamp = 'J1'
                    Sequence     = [long]1
                    Data         = @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' })
                }
                Mock -CommandName Get-BridgePrimarySnapshotStampSafe -MockWith { return 'UNREADABLE' }
                Save-BridgePendingSnapshot -ResolvedSnapshot $SnapPath -CheckpointState @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' }) -Configuration $cfg
                $out['ReusedExistingStamp'] = $script:PendingCheckpointBySnapshot[$key].Stamp

                $script:PendingCheckpointBySnapshot[$key] = @{
                    Stamp        = 'UNREADABLE'
                    JournalStamp = 'UNREADABLE'
                    Sequence     = [long]2
                    Data         = @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' })
                }
                Mock -CommandName Get-BridgePrimarySnapshotStampSafe -MockWith { return 'REALSTAMP' }
                $promoted = @(Resolve-BridgePreviousSnapshot -OutputFile $SnapPath -ResolvedSnapshot $SnapPath -Configuration $cfg)
                $out['PromotedStamp'] = $script:PendingCheckpointBySnapshot[$key].Stamp
                $out['PromotedCount'] = $promoted.Count

                Mock -CommandName Clear-BridgePendingSnapshot -MockWith { throw [System.UnauthorizedAccessException]::new('denied') }
                $out['SafeClearReturnedFalse'] = -not (Clear-BridgePendingSnapshotSafe -ResolvedSnapshot $SnapPath -Configuration $cfg -WarningAction SilentlyContinue)
                $null = $script:PendingCheckpointBySnapshot.Remove($key)
                return $out
            }

            $res['UnreadableReturn'] | Should -BeNullOrEmpty
            $res['UnreadableKept'] | Should -BeTrue
            $res['PrimaryWinsStatus'] | Should -BeExactly -ExpectedValue 'Ανοιχτή'
            $res['StaleOverflowDeleted'] | Should -BeTrue
            $res['OverflowOnlyName'] | Should -BeExactly -ExpectedValue 'Ποσειδωνία'
            $res['CorruptPrimaryDeleted'] | Should -BeTrue
            $res['OverflowNoPrimaryCount'] | Should -Be -ExpectedValue 1
            $res['PrimaryOnlyCount'] | Should -Be -ExpectedValue 1
            $res['CorruptOverflowDeleted'] | Should -BeTrue
            $res['BothCorruptNull'] | Should -BeTrue
            $res['BothCorruptDeleted'] | Should -BeTrue
            $res['BracketCorruptDeleted'] | Should -BeTrue
            $res['IoKeepIntact'] | Should -BeTrue
            $res['ReusedExistingStamp'] | Should -BeExactly -ExpectedValue 'PREVSTAMP'
            $res['PromotedStamp'] | Should -BeExactly -ExpectedValue 'REALSTAMP'
            $res['PromotedCount'] | Should -Be -ExpectedValue 1
            $res['SafeClearReturnedFalse'] | Should -BeTrue
        }
    }

    Context -Name 'HTTP Transport, HTML Encoding, OCR, and Pushover Guards' -Fixture {
        It -Name 'Rejects non-object OCR responses, HTML image responses, and timeout sockets' -Test {
            $res = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                $ocrErr = $null
                try { Assert-BridgeOcrResponseValid -Response '<html>blocked</html>' } catch { $ocrErr = $_.Exception }

                $htmlCtResp = [PSCustomObject]@{
                    Headers = @{ 'Content-Type' = 'text/html; charset=utf-8' }
                    Content = [byte[]]@(0x89, 0x50, 0x4E, 0x47)
                }
                $ctErr = $null
                try { $null = ConvertTo-BridgeImageByteBuffer -Response $htmlCtResp } catch { $ctErr = $_.Exception }

                $htmlBodyResp = [PSCustomObject]@{
                    Headers = @{ 'Content-Type' = 'application/octet-stream' }
                    Content = [System.Text.Encoding]::ASCII.GetBytes('<!DOCTYPE html><html><body>err</body></html>')
                }
                $bodyErr = $null
                try { $null = ConvertTo-BridgeImageByteBuffer -Response $htmlBodyResp } catch { $bodyErr = $_.Exception }

                $sockEx = [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::TimedOut)
                $sockIsTimeout = Test-BridgeTimeoutException -Exception $sockEx
                $httpIoEx = [System.Net.Http.HttpIOException]::new([System.Net.Http.HttpRequestError]::ResponseEnded, 'eof')
                $httpIoIsTimeout = Test-BridgeTimeoutException -Exception $httpIoEx

                $poArrayErr = $null
                try { Assert-BridgePushoverAcceptedResponse -Response ([PSCustomObject]@{ status = @(1, 0) }) } catch { $poArrayErr = $_.Exception }

                $escapedUrl = Resolve-BridgeTrustedImageUrl -ImageSrc 'img.php?x=1#a#b' -BaseUrl 'https://www.topvision.gr/dioriga' -AllowedHosts @('www.topvision.gr')

                return [PSCustomObject]@{
                    OcrThrew        = ($ocrErr -is [System.IO.IOException])
                    CtThrew         = ($ctErr -is [System.IO.IOException])
                    BodyThrew       = ($bodyErr -is [System.IO.IOException])
                    SockIsTimeout   = $sockIsTimeout
                    HttpIoIsTimeout = $httpIoIsTimeout
                    PoArrayRejected = ($null -ne $poArrayErr)
                    EscapedFragment = ($escapedUrl -like '*#a%23b')
                }
            }

            $res.OcrThrew | Should -BeTrue
            $res.CtThrew | Should -BeTrue
            $res.BodyThrew | Should -BeTrue
            $res.SockIsTimeout | Should -BeTrue
            $res.HttpIoIsTimeout | Should -BeTrue
            $res.PoArrayRejected | Should -BeTrue
            $res.EscapedFragment | Should -BeTrue
        }

        It -Name 'Decodes windows-1253 Content-Type and falls back to UTF-8 on unknown charset' -Test {
            $res = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance)
                $cp1253 = [System.Text.Encoding]::GetEncoding(1253)
                $bytes1253 = $cp1253.GetBytes('Ισθμία')
                $respHeader = [PSCustomObject]@{ Headers = @{ 'Content-Type' = 'text/html; charset=windows-1253' } }
                $decodedHeader = ConvertFrom-BridgeHtmlByteBuffer -Bytes $bytes1253 -Response $respHeader

                $bytesUtf8 = [System.Text.Encoding]::UTF8.GetBytes('Ποσειδωνία')
                $respBad = [PSCustomObject]@{ Headers = @{ 'Content-Type' = 'text/html; charset=bogus-encoding-xyz' } }
                $decodedFallback = ConvertFrom-BridgeHtmlByteBuffer -Bytes $bytesUtf8 -Response $respBad

                $metaBytes = $cp1253.GetBytes('<meta charset="windows-1253"><p>Ισθμία</p>')
                $decodedMeta = ConvertFrom-BridgeHtmlByteBuffer -Bytes $metaBytes -Response $null

                return [PSCustomObject]@{
                    DecodedHeader   = $decodedHeader
                    DecodedFallback = $decodedFallback
                    DecodedMeta     = $decodedMeta
                }
            }

            $res.DecodedHeader | Should -BeExactly -ExpectedValue 'Ισθμία'
            $res.DecodedFallback | Should -BeExactly -ExpectedValue 'Ποσειδωνία'
            $res.DecodedMeta | Should -Match -RegularExpression 'Ισθμία'
        }
    }

    Context -Name 'DST Interval Algebra, Year-9999 Ceil, and Timezone Cache Caps' -Fixture {
        It -Name 'Handles spring-forward gaps, autumn DST folds, year-9999 ceiling, and 64-entry TZ cache caps' -Test {
            $res = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                $zone = [System.TimeZoneInfo]::FindSystemTimeZoneById('GTB Standard Time')

                $gapRange = [PSCustomObject]@{
                    From = [datetime]::new(2026, 3, 29, 3, 30, 0)
                    To   = [datetime]::new(2026, 3, 29, 3, 45, 0)
                }
                $gapBound = ConvertTo-BridgeRangeUtcBound -Range $gapRange -TimeZone $zone

                $crossFoldRange = [PSCustomObject]@{
                    From = [datetime]::new(2026, 10, 25, 3, 40, 0)
                    To   = [datetime]::new(2026, 10, 25, 3, 20, 0)
                }
                $crossBound = ConvertTo-BridgeRangeUtcBound -Range $crossFoldRange -TimeZone $zone

                $sameFoldRange = [PSCustomObject]@{
                    From = [datetime]::new(2026, 10, 25, 3, 10, 0)
                    To   = [datetime]::new(2026, 10, 25, 3, 50, 0)
                }
                $sameBound = ConvertTo-BridgeRangeUtcBound -Range $sameFoldRange -TimeZone $zone

                Mock -CommandName Get-Date -MockWith { return [datetime]::new(2026, 3, 29, 0, 0, 0, [System.DateTimeKind]::Utc) }
                $negClampRange = ConvertTo-BridgeTimeRange -Lines @('29/03/2026 03:30 έως 29/03/2026 04:00 και 29/03/2026 03:45 έως 29/03/2026 04:00')

                $maxCeil = ConvertTo-BridgeCeilDisplayTime -DisplayTo ([datetime]::new(9999, 12, 31, 23, 59, 30)) -TimeZone $zone
                $gapCeil = ConvertTo-BridgeCeilDisplayTime -DisplayTo ([datetime]::new(2026, 3, 29, 2, 59, 30)) -TimeZone $zone

                $sysTzIds = @([System.TimeZoneInfo]::GetSystemTimeZones() | Select-Object -First 70 -ExpandProperty Id)
                foreach ($tzId in $sysTzIds) {
                    $null = Resolve-BridgeTimeRangeZone -TimezoneIds @($tzId)
                    $null = Resolve-BridgeScheduleTimeZone -TimezoneIds @($tzId)
                }

                return [PSCustomObject]@{
                    GapDurationMin   = ($gapBound.ToUtc - $gapBound.FromUtc).TotalMinutes
                    CrossDurationMin = ($crossBound.ToUtc - $crossBound.FromUtc).TotalMinutes
                    SameDurationMin  = ($sameBound.ToUtc - $sameBound.FromUtc).TotalMinutes
                    NegClampNull     = ($null -eq $negClampRange)
                    MaxCeilYear      = $maxCeil.Year
                    MaxCeilMinute    = $maxCeil.Minute
                    GapCeilHour      = $gapCeil.Hour
                    RangeCacheCount  = $script:OcrTimeRangeTzCache.Count
                    SchedCacheCount  = $script:BridgeScheduleTzCache.Count
                }
            }

            $res.GapDurationMin | Should -Be -ExpectedValue 15
            $res.CrossDurationMin | Should -Be -ExpectedValue 40
            $res.SameDurationMin | Should -Be -ExpectedValue 40
            $res.NegClampNull | Should -BeTrue
            $res.MaxCeilYear | Should -Be -ExpectedValue 9999
            $res.MaxCeilMinute | Should -Be -ExpectedValue 59
            $res.GapCeilHour | Should -Be -ExpectedValue 4
            $res.RangeCacheCount | Should -BeLessOrEqual -ExpectedValue 64
            $res.SchedCacheCount | Should -BeLessOrEqual -ExpectedValue 64
        }
    }

    Context -Name 'Optional Property Lookup, Config URLs, Comparison Deduplication, and Monitor WhatIf' -Fixture {
        It -Name 'Handles SortedList, case-sensitive IDictionary, and ExpandoObject IDictionary[string,object] safely' -Test {
            $res = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                $sorted = [System.Collections.SortedList]::new()
                $sorted.Add(1, 'one')
                $sortedVal = Get-BridgeOptionalProperty -InputObject $sorted -PropertyName 'GefyraStatus'

                $csDict = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
                $csDict.Add('GefyraStatus', 'Ανοιχτή')
                $csDict.Add('SingleArr', @('elem-1'))
                $csDict.Add('NullableProp', $null)
                $csMatch = Get-BridgeOptionalProperty -InputObject $csDict -PropertyName 'gefyrastatus'
                $csArr = Get-BridgeOptionalProperty -InputObject $csDict -PropertyName 'singlearr'
                $csNull = Get-BridgeOptionalProperty -InputObject $csDict -PropertyName 'nullableprop'
                $csMiss = Get-BridgeOptionalProperty -InputObject $csDict -PropertyName 'MissingKey'

                $expando = [System.Dynamic.ExpandoObject]::new()
                ([System.Collections.Generic.IDictionary[string, object]]$expando).Add('ExactKey', 'exactVal')
                ([System.Collections.Generic.IDictionary[string, object]]$expando).Add('ExactArr', @('e-1'))
                ([System.Collections.Generic.IDictionary[string, object]]$expando).Add('ExactNull', $null)
                ([System.Collections.Generic.IDictionary[string, object]]$expando).Add('CaseKey', 'caseVal')
                ([System.Collections.Generic.IDictionary[string, object]]$expando).Add('CaseArr', @('c-1'))
                ([System.Collections.Generic.IDictionary[string, object]]$expando).Add('CaseNull', $null)

                $expExactArr = Get-BridgeOptionalProperty -InputObject $expando -PropertyName 'ExactArr'
                $expCaseArr = Get-BridgeOptionalProperty -InputObject $expando -PropertyName 'casearr'

                $imgArr = Get-BridgeQualifiedImageList -BlockHtml '<img src="image-bridge-open-no-schedule.php">'

                return [PSCustomObject]@{
                    SortedVal        = $sortedVal
                    CsMatch          = $csMatch
                    CsArrIsArray     = ($csArr -is [array] -and $csArr.Count -eq 1)
                    CsNull           = $csNull
                    CsMiss           = $csMiss
                    ExpExact         = (Get-BridgeOptionalProperty -InputObject $expando -PropertyName 'ExactKey')
                    ExpExactArrOk    = ($expExactArr -is [array] -and $expExactArr.Count -eq 1)
                    ExpExactNull     = (Get-BridgeOptionalProperty -InputObject $expando -PropertyName 'ExactNull')
                    ExpCase          = (Get-BridgeOptionalProperty -InputObject $expando -PropertyName 'casekey')
                    ExpCaseArrOk     = ($expCaseArr -is [array] -and $expCaseArr.Count -eq 1)
                    ExpCaseNull      = (Get-BridgeOptionalProperty -InputObject $expando -PropertyName 'casenull')
                    ExpMiss          = (Get-BridgeOptionalProperty -InputObject $expando -PropertyName 'Nope')
                    ImgListIsArray   = ($imgArr -is [array] -and $imgArr.Count -eq 1)
                }
            }

            $res.SortedVal | Should -BeNullOrEmpty
            $res.CsMatch | Should -BeExactly -ExpectedValue 'Ανοιχτή'
            $res.CsArrIsArray | Should -BeTrue
            $res.CsNull | Should -BeNullOrEmpty
            $res.CsMiss | Should -BeNullOrEmpty
            $res.ExpExact | Should -BeExactly -ExpectedValue 'exactVal'
            $res.ExpExactArrOk | Should -BeTrue
            $res.ExpExactNull | Should -BeNullOrEmpty
            $res.ExpCase | Should -BeExactly -ExpectedValue 'caseVal'
            $res.ExpCaseArrOk | Should -BeTrue
            $res.ExpCaseNull | Should -BeNullOrEmpty
            $res.ExpMiss | Should -BeNullOrEmpty
            $res.ImgListIsArray | Should -BeTrue
        }

        It -Name 'Preserves BaseUrl query strings, rejects whitespace URLs, and rejects JSON array config files' -Test {
            $cfgQuery = New-BridgeConfiguration -BaseUrl 'https://example.com/dioriga?lang=el'
            $cfgQuery.Urls.Source | Should -BeExactly -ExpectedValue 'https://example.com/dioriga?lang=el'
            $cfgQuery.Urls.BaseImage | Should -BeExactly -ExpectedValue 'https://example.com/dioriga'

            { New-BridgeConfiguration -BaseUrl '   ' } | Should -Throw

            $arrCfg = Join-Path -Path $TestDrive -ChildPath 'array-cfg.json'
            [System.IO.File]::WriteAllText($arrCfg, '[]')
            { New-BridgeConfiguration -ConfigurationPath $arrCfg } | Should -Throw
        }

        It -Name 'Handles duplicate-name ranking, unmapped status deferral, and IDictionary Resolve-BridgeStateForChange' -Test {
            $cfg = New-BridgeConfiguration
            $res = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Config = $cfg } -ScriptBlock {
                param($Config)
                $prevDup = @(
                    [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Config.Statuses.Open },
                    [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Config.Statuses.ClosedWithSchedule; To = '2099-01-01 12:00' }
                )
                $norm = Select-BridgeNormalizedRecordList -Records $prevDup -Configuration $Config

                $fb = Find-BridgeRecordByName -Records @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Config.Statuses.Open }) -Name 'Ισθμία' -PreferredStatus 'Κλειστή'

                $currIdenticalDup = @(
                    [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Config.Statuses.ClosedForMaintenance; ImageUrl = 'https://www.topvision.gr/dioriga/a.php' },
                    [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Config.Statuses.ClosedForMaintenance; ImageUrl = 'https://www.topvision.gr/dioriga/b.php' }
                )
                $evts = @(Invoke-BridgeStatusComparison -PreviousState @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Config.Statuses.Open }) -CurrentState $currIdenticalDup -Configuration $Config)

                $prevUnmapped = @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Config.Statuses.ClosedWithSchedule })
                $currUnmapped = @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Άγνωστη' })
                $snapUnmapped = @(Resolve-BridgeAlertSnapshot -PreviousState $prevUnmapped -CurrentState $currUnmapped -DiffEvents @() -NotifiedBridgeNames @())

                $prevCaseAlert = @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Config.Statuses.Open })
                $currCaseAlert = @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Config.Statuses.Open })
                $diffCaseAlert = @([PSCustomObject]@{ StateInfo = @([PSCustomObject]@{ GefyraName = 'ΙΣΘΜΊΑ'; GefyraStatus = $Config.Statuses.ClosedForMaintenance }) })
                $snapCaseAlert = @(Resolve-BridgeAlertSnapshot -PreviousState $prevCaseAlert -CurrentState $currCaseAlert -DiffEvents $diffCaseAlert -NotifiedBridgeNames @('ισθμία'))

                $dictChange = @{ GefyraName = 'Ισθμία'; SideIndicator = '<='; gefyrastatus = 'Κλειστή' }
                $dictNullStatus = @{ GefyraName = 'Ισθμία'; SideIndicator = '<='; gefyrastatus = $null }
                $dictNoStatus = @{ GefyraName = 'Ισθμία'; SideIndicator = '=>' }
                $stateFromPrev = @(Resolve-BridgeStateForChange -Change $dictChange -PreviousState @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Config.Statuses.Open }) -CurrentState @())
                $stateNullStatus = @(Resolve-BridgeStateForChange -Change $dictNullStatus -PreviousState @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Config.Statuses.Open }) -CurrentState @())
                $stateNoStatus = @(Resolve-BridgeStateForChange -Change $dictNoStatus -PreviousState @() -CurrentState @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Config.Statuses.Open }))

                return [PSCustomObject]@{
                    NormIsArray       = ($norm -is [array])
                    NormStatus        = $norm[0].GefyraStatus
                    FallbackFound     = ($null -ne $fb)
                    IdenticalInfoCnt  = $evts[0].StateInfo.Count
                    UnmappedPreserved = $snapUnmapped[0].GefyraStatus
                    CaseNotifiedStat  = $snapCaseAlert[0].GefyraStatus
                    DictPrevCount     = $stateFromPrev.Count
                    DictNullCount     = $stateNullStatus.Count
                    DictNoStatusCount = $stateNoStatus.Count
                }
            }

            $res.NormIsArray | Should -BeTrue
            $res.NormStatus | Should -BeExactly -ExpectedValue $cfg.Statuses.ClosedWithSchedule
            $res.FallbackFound | Should -BeTrue
            $res.IdenticalInfoCnt | Should -Be -ExpectedValue 1
            $res.UnmappedPreserved | Should -BeExactly -ExpectedValue $cfg.Statuses.ClosedWithSchedule
            $res.CaseNotifiedStat | Should -BeExactly -ExpectedValue $cfg.Statuses.ClosedForMaintenance
            $res.DictPrevCount | Should -Be -ExpectedValue 1
            $res.DictNullCount | Should -Be -ExpectedValue 1
            $res.DictNoStatusCount | Should -Be -ExpectedValue 1
        }

        It -Name 'Forwards caller WhatIfPreference and elevates ErrorActionPreference Ignore in Get-BridgeStatusMonitor' -Test {
            $cfg = New-BridgeConfiguration
            $outFile = Join-Path -Path $TestDrive -ChildPath 'monitor-whatif.json'
            $capturedWhatIf = $false
            $origWhatIf = $WhatIfPreference
            try {
                $WhatIfPreference = $true
                Get-BridgeStatusMonitor -OutputFile $outFile -Configuration $cfg -MaxIterations 1 -IntervalSeconds 1 -Action {
                    param($ActionParams)
                    $script:Wave3MonitorSawWhatIf = [bool]$ActionParams['WhatIf']
                }
                $capturedWhatIf = [bool]$script:Wave3MonitorSawWhatIf
            } finally {
                $WhatIfPreference = $origWhatIf
            }
            $capturedWhatIf | Should -BeTrue

            $origEap = $ErrorActionPreference
            $threwUnderIgnore = $false
            try {
                $ErrorActionPreference = 'Ignore'
                Get-BridgeStatusMonitor -OutputFile $outFile -Configuration $cfg -MaxIterations 1 -IntervalSeconds 1 -Action {
                    param($ActionParams)
                    $null = $ActionParams
                    Write-Error -Message 'adv26 ignore test error'
                }
            } catch {
                $threwUnderIgnore = $true
            } finally {
                $ErrorActionPreference = $origEap
            }
            $threwUnderIgnore | Should -BeTrue
        }
    }
}
