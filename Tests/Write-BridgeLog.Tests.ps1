Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

Describe -Name 'Write-BridgeLog' -Fixture {
    BeforeAll -Scriptblock {

        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"
        $script:Config = New-BridgeConfiguration
    }

    BeforeEach -Scriptblock {
        Mock -CommandName Write-Verbose
        Mock -CommandName Write-Debug
        Mock -CommandName Write-Warning
        Mock -CommandName Add-BridgeLogLine
        Mock -CommandName Initialize-BridgeLogDirectory
    }
    It -Name 'Γράφει log με Verbose level και δημιουργεί τον φάκελο' -Test {
        Write-BridgeLog -Configuration $script:Config -Stage 'Ανάλυση' -Message 'δοκιμή' -Level 'Verbose'
        Should -Invoke -CommandName Write-Verbose -Times 1 -Exactly
        Should -Invoke -CommandName Add-BridgeLogLine -Times 1 -Exactly
        Should -Invoke -CommandName Initialize-BridgeLogDirectory -Times 1 -Exactly
    }
    It -Name 'Γράφει log με Debug level' -Test {
        Write-BridgeLog -Configuration $script:Config -Stage 'Απόφαση' -Message 'λογική' -Level 'Debug'
        Should -Invoke -CommandName Write-Debug -Times 1 -Exactly
    }
    It -Name 'Γράφει log με Warning level' -Test {
        Write-BridgeLog -Configuration $script:Config -Stage 'Σφάλμα' -Message 'κάτι πήγε στραβά' -Level 'Warning'
        Should -Invoke -CommandName Write-Warning -Times 1 -Exactly
    }

    Context -Name 'Parameter Validation' -Fixture {
        It -Name 'Ρίχνει σφάλμα για άκυρο Stage' -Test {
            { Write-BridgeLog -Configuration $script:Config -Stage 'InvalidStage' -Message 'test' -Level 'Verbose' } | Should -Throw
        }

        It -Name 'Ρίχνει σφάλμα για άκυρο Level' -Test {
            { Write-BridgeLog -Configuration $script:Config -Stage 'Ανάλυση' -Message 'test' -Level 'InvalidLevel' } | Should -Throw
        }

        It -Name 'Ρίχνει σφάλμα για κενό Message' -Test {
            { Write-BridgeLog -Configuration $script:Config -Stage 'Ανάλυση' -Message '' -Level 'Verbose' } | Should -Throw
        }

        It -Name 'Δέχεται όλα τα έγκυρα Stages' -Test {
            $validStages = @('Ανάλυση', 'Απόφαση', 'Ειδοποίηση', 'Σφάλμα')
            foreach ($stage in $validStages) {
                { Write-BridgeLog -Configuration $script:Config -Stage $stage -Message 'test' -Level 'Verbose' } | Should -Not -Throw
            }
        }
        It -Name 'Δέχεται όλα τα έγκυρα Levels' -Test {
            $validLevels = @('Verbose', 'Debug', 'Warning')
            foreach ($level in $validLevels) {
                { Write-BridgeLog -Configuration $script:Config -Stage 'Ανάλυση' -Message 'test' -Level $level } | Should -Not -Throw
            }
        }
    }

    Context -Name 'Error Handling για File Operations' -Fixture {
        It -Name 'Γράφει Write-Warning όταν αποτυγχάνει η εγγραφή γραμμής log' -Test {
            Mock -CommandName Add-BridgeLogLine -MockWith { throw [System.IO.IOException]::new('Access denied') }
            Mock -CommandName Write-Warning -MockWith {}

            { Write-BridgeLog -Configuration $script:Config -Stage 'Ανάλυση' -Message 'Test message' } | Should -Throw

            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -ParameterFilter {
                $Message -like '*Failed to write to log file*Access denied*'
            }
        }

        It -Name 'Stops cleanly inside try/catch with one warning when log directory creation fails' -Test {
            Mock -CommandName Initialize-BridgeLogDirectory -MockWith { Write-Error -Message 'Cannot create log directory' }
            Mock -CommandName Add-BridgeLogLine -MockWith {}
            Mock -CommandName Write-Warning -MockWith {}

            { Write-BridgeLog -Configuration $script:Config -Stage 'Ανάλυση' -Message 'Test message' -ErrorAction Continue } | Should -Throw -ExpectedMessage '*Cannot create log directory*'

            Should -Invoke -CommandName Add-BridgeLogLine -Times 0 -Exactly -Scope It
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter {
                $Message -like '*Failed to write to log file*Cannot create log directory*'
            }
        }

        It -Name 'Write-BridgeLogSafe warns instead of throwing when Write-BridgeLog fails' -Test {
            Mock -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Log disk full') }
            Mock -CommandName Write-Warning -MockWith {}

            { Write-BridgeLogSafe -Configuration $script:Config -Stage 'Ανάλυση' -Message 'Safe test' -WarningPrefix 'Safe prefix' } | Should -Not -Throw

            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter {
                $Message -eq 'Safe prefix: Log disk full'
            }
        }
    }

    Context -Name 'Legacy Encoding' -Fixture {
        It -Name 'Χρησιμοποιεί utf8 σε Legacy PowerShell' -Test {
            $env:IsLegacyPowerShell = 'true'
            try {
                { Write-BridgeLog -Configuration $script:Config -Stage 'Ανάλυση' -Message 'Legacy encoding test' } | Should -Not -Throw
            }
            finally {
                Remove-Item -Path env:IsLegacyPowerShell -ErrorAction SilentlyContinue
            }
        }
    }
}

Describe -Name 'Write-BridgeLog Retention Pruning' -Fixture {
    BeforeAll -Scriptblock {
        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"
    }

    It -Name 'Διαγράφει BridgeWatcher-*.log αρχεία παλαιότερα από 7 ημέρες κατά τη δημιουργία νέου ημερήσιου log' -Test {
        $logDir = Join-Path -Path $TestDrive -ChildPath 'retention-new'
        New-Item -Path $logDir -ItemType Directory -Force | Out-Null

        $expiredLog = Join-Path -Path $logDir -ChildPath 'BridgeWatcher-2020-01-01.log'
        $recentLog = Join-Path -Path $logDir -ChildPath 'BridgeWatcher-2020-01-02.log'
        $unrelatedFile = Join-Path -Path $logDir -ChildPath 'custom-audit.log'

        Set-Content -Path $expiredLog -Value 'expired log entry' -Encoding utf8
        (Get-Item -Path $expiredLog).LastWriteTime = (Get-Date).AddDays(-8)

        Set-Content -Path $recentLog -Value 'recent log entry' -Encoding utf8
        (Get-Item -Path $recentLog).LastWriteTime = (Get-Date).AddDays(-3)

        Set-Content -Path $unrelatedFile -Value 'unrelated file' -Encoding utf8
        (Get-Item -Path $unrelatedFile).LastWriteTime = (Get-Date).AddDays(-30)

        $cfg = New-BridgeConfiguration -LogDirectory $logDir
        Write-BridgeLog -Configuration $cfg -Stage 'Ανάλυση' -Message 'First daily log entry'

        $todayStr = (Get-Date).ToString('yyyy-MM-dd')
        $todayLog = Join-Path -Path $logDir -ChildPath "BridgeWatcher-$todayStr.log"

        $todayLog | Should -Exist
        $expiredLog | Should -Not -Exist
        $recentLog | Should -Exist
        $unrelatedFile | Should -Exist
    }

    It -Name 'Δεν εκτελεί εκκαθάριση όταν το ημερήσιο αρχείο καταγραφής υπάρχει ήδη' -Test {
        $logDir = Join-Path -Path $TestDrive -ChildPath 'retention-existing'
        New-Item -Path $logDir -ItemType Directory -Force | Out-Null

        $todayStr = (Get-Date).ToString('yyyy-MM-dd')
        $todayLog = Join-Path -Path $logDir -ChildPath "BridgeWatcher-$todayStr.log"
        Set-Content -Path $todayLog -Value 'existing entry' -Encoding utf8

        $expiredLog = Join-Path -Path $logDir -ChildPath 'BridgeWatcher-2020-01-01.log'
        Set-Content -Path $expiredLog -Value 'expired log entry' -Encoding utf8
        (Get-Item -Path $expiredLog).LastWriteTime = (Get-Date).AddDays(-10)

        $cfg = New-BridgeConfiguration -LogDirectory $logDir
        Write-BridgeLog -Configuration $cfg -Stage 'Ανάλυση' -Message 'Second daily log entry'

        $expiredLog | Should -Exist
        (Get-Content -Path $todayLog -Raw) | Should -Match -RegularExpression 'Second daily log entry'
    }

    It -Name 'Writes and prunes logs literally when LogDirectory contains wildcard brackets' -Test {
        $bracketRoot = Join-Path -Path $TestDrive -ChildPath 'bracket-isolation'
        $bracketDir = Join-Path -Path $bracketRoot -ChildPath (Join-Path -Path 'monitor[1]' -ChildPath 'logs')
        $siblingDir = Join-Path -Path $bracketRoot -ChildPath (Join-Path -Path 'monitor1' -ChildPath 'logs')
        $null = New-Item -Path $bracketDir -ItemType Directory -Force
        $null = New-Item -Path $siblingDir -ItemType Directory -Force

        $todayStr = (Get-Date).ToString('yyyy-MM-dd')
        $siblingToday = Join-Path -Path $siblingDir -ChildPath "BridgeWatcher-$todayStr.log"
        $siblingExpired = Join-Path -Path $siblingDir -ChildPath 'BridgeWatcher-2020-01-01.log'
        $bracketExpired = Join-Path -Path $bracketDir -ChildPath 'BridgeWatcher-2020-01-01.log'

        Set-Content -LiteralPath $siblingToday -Value 'sibling-only' -Encoding utf8
        Set-Content -LiteralPath $siblingExpired -Value 'sibling-expired' -Encoding utf8
        (Get-Item -LiteralPath $siblingExpired).LastWriteTime = (Get-Date).AddDays(-30)
        Set-Content -LiteralPath $bracketExpired -Value 'bracket-expired' -Encoding utf8
        (Get-Item -LiteralPath $bracketExpired).LastWriteTime = (Get-Date).AddDays(-30)

        $cfg = New-BridgeConfiguration -LogDirectory $bracketDir
        Write-BridgeLog -Configuration $cfg -Stage 'Ανάλυση' -Message 'literal bracket entry'

        $bracketToday = Join-Path -Path $bracketDir -ChildPath "BridgeWatcher-$todayStr.log"
        Test-Path -LiteralPath $bracketToday | Should -BeTrue
        (Get-Content -LiteralPath $bracketToday -Raw) | Should -Match -RegularExpression 'literal bracket entry'
        (Get-Content -LiteralPath $siblingToday -Raw) | Should -Not -Match -RegularExpression 'literal bracket entry'
        Test-Path -LiteralPath $bracketExpired | Should -BeFalse
        Test-Path -LiteralPath $siblingExpired | Should -BeTrue
    }

    It -Name 'Uses a single clock read so date filename and line timestamp stay aligned across midnight' -Test {
        $midnightDir = Join-Path -Path $TestDrive -ChildPath 'midnight-single-read'
        $null = New-Item -Path $midnightDir -ItemType Directory -Force
        $script:clockReads = 0
        Mock -CommandName Get-Date -MockWith {
            $script:clockReads++
            if ($script:clockReads -eq 1) {
                return [datetime]::new(2026, 11, 29, 23, 59, 59)
            }
            return [datetime]::new(2026, 11, 30, 0, 0, 0)
        }

        $cfg = New-BridgeConfiguration -LogDirectory $midnightDir
        Write-BridgeLog -Configuration $cfg -Stage 'Ανάλυση' -Message 'midnight single read'

        $day1File = Join-Path -Path $midnightDir -ChildPath 'BridgeWatcher-2026-11-29.log'
        Test-Path -LiteralPath $day1File | Should -BeTrue
        (Get-Content -LiteralPath $day1File -Raw) | Should -Match -RegularExpression '^\[23:59:59\] \[Ανάλυση\] midnight single read'
    }

    It -Name 'Serializes concurrent Write-BridgeLog writers without losing entries or throwing sharing errors' -Test {
        $concurrentDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $concurrentDir -Force
        $manifestPath = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1')).ProviderPath
        $ready = [System.Threading.CountdownEvent]::new(3)
        $errors = [System.Collections.Concurrent.ConcurrentBag[string]]::new()
        $workerScript = {
            param($Manifest, $LogDirPath, $WorkerId, $ReadyEvent, $ErrorBag)
            Import-Module -Name $Manifest -Force
            $cfg = New-BridgeConfiguration -LogDirectory $LogDirPath
            $mod = Get-Module -Name 'BridgeWatcher'
            $ReadyEvent.Signal() | Out-Null
            $null = $ReadyEvent.Wait(5000)
            for ($m = 1; $m -le 12; $m++) {
                try {
                    & $mod {
                        param($StageName, $Msg, $ConfigObj)
                        Write-BridgeLog -Stage $StageName -Message $Msg -Level 'Verbose' -Configuration $ConfigObj
                    } 'Ανάλυση' "CONCURRENT-W$WorkerId-M$m" $cfg
                } catch {
                    $ErrorBag.Add("W$WorkerId-M$m`: $($_.Exception.Message)")
                }
            }
        }

        $workers = @()
        $handles = @()
        try {
            for ($w = 1; $w -le 3; $w++) {
                $ps = [powershell]::Create()
                $null = $ps.AddScript($workerScript).AddArgument($manifestPath).AddArgument($concurrentDir).AddArgument($w).AddArgument($ready).AddArgument($errors)
                $workers += $ps
                $handles += $ps.BeginInvoke()
            }
            for ($i = 0; $i -lt $workers.Count; $i++) {
                $null = $workers[$i].EndInvoke($handles[$i])
            }
        } finally {
            foreach ($ps in $workers) { $ps.Dispose() }
            $ready.Dispose()
        }

        $todayLog = Join-Path -Path $concurrentDir -ChildPath ("BridgeWatcher-{0}.log" -f (Get-Date -Format 'yyyy-MM-dd'))
        $writtenMatches = @(Get-Content -LiteralPath $todayLog -Encoding utf8 | Where-Object -FilterScript { $_ -match 'CONCURRENT-W\d+-M\d+' })
        $errors.Count | Should -Be -ExpectedValue 0 -Because "concurrent Write-BridgeLog failed: $($errors -join '; ')"
        $writtenMatches.Count | Should -Be -ExpectedValue 36
    }

    It -Name 'Keeps the same log lock identity when creating a missing log directory before releasing' -Test {
        $freshLogDir = Join-Path -Path (Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))) -ChildPath 'created-on-demand'
        $script:observedLockContention = $false
        Mock -CommandName Add-BridgeLogLine -MockWith {
            param([string]$Path)
            $targetPath = $Path
            [System.IO.Directory]::Exists([System.IO.Path]::GetDirectoryName($targetPath)) | Should -BeTrue
            $dirLockKey = [System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($targetPath), 'BridgeWatcher.log')
            { Wait-BridgePathLock -Prefix 'BridgeWatcherLog' -PathKey $dirLockKey -TimeoutSeconds 0.08 } | Should -Throw -ExceptionType ([System.TimeoutException])
            $script:observedLockContention = $true
        }

        $cfg = New-BridgeConfiguration -LogDirectory $freshLogDir
        Write-BridgeLog -Configuration $cfg -Stage 'Ανάλυση' -Message 'init lock test'

        $script:observedLockContention | Should -BeTrue
    }

    It -Name 'Bounds the lock hash cache at 64 entries and preserves UTF-8 BOM on daily log creation' -Test {
        $script:BridgeLockHashByInput.Clear()
        for ($idx = 0; $idx -le 65; $idx++) {
            $hex = Get-BridgeLockHashHex -InputKey "lock-key-$idx"
            $hex.Length | Should -Be -ExpectedValue 64
        }
        $script:BridgeLockHashByInput.Count | Should -BeLessOrEqual -ExpectedValue 64

        $bomDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $cfg = New-BridgeConfiguration -LogDirectory $bomDir
        Write-BridgeLog -Configuration $cfg -Stage 'Ανάλυση' -Message 'Πρώτη εγγραφή'
        Write-BridgeLog -Configuration $cfg -Stage 'Ανάλυση' -Message 'Δεύτερη εγγραφή'
        $todayLog = Join-Path -Path $bomDir -ChildPath ("BridgeWatcher-{0}.log" -f (Get-Date -Format 'yyyy-MM-dd'))
        $rawBytes = [System.IO.File]::ReadAllBytes($todayLog)
        $rawBytes[0] | Should -Be -ExpectedValue 0xEF
        $rawBytes[1] | Should -Be -ExpectedValue 0xBB
        $rawBytes[2] | Should -Be -ExpectedValue 0xBF
        @(Get-Content -LiteralPath $todayLog -Encoding utf8).Count | Should -Be -ExpectedValue 2
    }

    It -Name 'Retries Wait-BridgePathLock on contention, places locks beside existing targets, and falls back when parent is absent' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force
        $lockKey = Join-Path -Path $caseDir -ChildPath 'status.json'
        $held = Wait-BridgePathLock -Prefix 'BridgeWatcherUnitLock' -PathKey $lockKey -TimeoutSeconds 5
        try {
            [System.IO.Path]::GetDirectoryName($held.Name) | Should -Be -ExpectedValue ([System.IO.Path]::GetFullPath($caseDir))
            { Wait-BridgePathLock -Prefix 'BridgeWatcherUnitLock' -PathKey $lockKey -TimeoutSeconds 0.08 } | Should -Throw -ExceptionType ([System.TimeoutException])
        } finally {
            $held.Dispose()
        }

        $missingParentDir = Join-Path -Path $caseDir -ChildPath 'not-created-yet'
        $missingParentKey = Join-Path -Path $missingParentDir -ChildPath 'future.log'
        $createdParentLock = Wait-BridgePathLock -Prefix 'BridgeWatcherUnitLock' -PathKey $missingParentKey -TimeoutSeconds 5
        try {
            [System.IO.Directory]::Exists($missingParentDir) | Should -BeTrue
            [System.IO.Path]::GetDirectoryName($createdParentLock.Name) | Should -Be -ExpectedValue ([System.IO.Path]::GetFullPath($missingParentDir))
            { Wait-BridgePathLock -Prefix 'BridgeWatcherUnitLock' -PathKey $missingParentKey -TimeoutSeconds 0.08 } | Should -Throw -ExceptionType ([System.TimeoutException])
        } finally {
            $createdParentLock.Dispose()
        }

        $blockingFile = Join-Path -Path $caseDir -ChildPath 'blocked-parent'
        Set-Content -LiteralPath $blockingFile -Value 'file' -Encoding utf8
        $uncreatableParentKey = Join-Path -Path $blockingFile -ChildPath 'future.log'
        $fallbackLock = Wait-BridgePathLock -Prefix 'BridgeWatcherUnitLock' -PathKey $uncreatableParentKey -TimeoutSeconds 5
        try {
            [System.IO.Path]::GetDirectoryName($fallbackLock.Name).TrimEnd([System.IO.Path]::DirectorySeparatorChar) | Should -Be -ExpectedValue ([System.IO.Path]::GetTempPath().TrimEnd([System.IO.Path]::DirectorySeparatorChar))
        } finally {
            $fallbackLock.Dispose()
        }

        $manifestPath = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1')).ProviderPath
        $acquiredEvent = [System.Threading.ManualResetEventSlim]::new($false)
        $ps = [powershell]::Create()
        try {
            $null = $ps.AddScript({
                param($Manifest, $Key, $ReadySignal)
                Import-Module -Name $Manifest -Force
                $mod = Get-Module -Name 'BridgeWatcher'
                $stream = & $mod { param($K) Wait-BridgePathLock -Prefix 'BridgeWatcherUnitLock' -PathKey $K -TimeoutSeconds 5 } $Key
                try {
                    $ReadySignal.Set()
                    Start-Sleep -Milliseconds 120
                } finally {
                    $stream.Dispose()
                }
            }).AddArgument($manifestPath).AddArgument($lockKey).AddArgument($acquiredEvent)
            $handle = $ps.BeginInvoke()
            $acquiredEvent.Wait(5000) | Should -BeTrue
            $reacquired = Wait-BridgePathLock -Prefix 'BridgeWatcherUnitLock' -PathKey $lockKey -TimeoutSeconds 5
            try {
                $reacquired | Should -BeOfType -ExpectedType ([System.IO.FileStream])
            } finally {
                $reacquired.Dispose()
            }
            $null = $ps.EndInvoke($handle)
        } finally {
            $ps.Dispose()
            $acquiredEvent.Dispose()
        }
    }

    It -Name 'Batches nested log writes into a single locked append, isolates flush warnings, prunes expired logs, and bounds the lock path cache' -Test {
        $batchDirA = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $batchDirB = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $batchDirA, $batchDirB -Force
        $expiredLog = Join-Path -Path $batchDirA -ChildPath 'BridgeWatcher-2020-01-01.log'
        Set-Content -LiteralPath $expiredLog -Value 'old' -Encoding utf8
        (Get-Item -LiteralPath $expiredLog).LastWriteTime = (Get-Date).AddDays(-10)

        $cfgA = New-BridgeConfiguration -LogDirectory $batchDirA
        $cfgB = New-BridgeConfiguration -LogDirectory $batchDirB

        Enter-BridgeLogBatch
        Enter-BridgeLogBatch
        Write-BridgeLog -Configuration $cfgA -Stage 'Ανάλυση' -Message 'Batch line 1' -Level 'Verbose'
        Write-BridgeLog -Configuration $cfgA -Stage 'Ανάλυση' -Message 'Batch line 2' -Level 'Debug'
        Write-BridgeLog -Configuration $cfgB -Stage 'Σφάλμα' -Message 'Batch dir B' -Level 'Warning' -WarningAction SilentlyContinue
        Exit-BridgeLogBatch
        $todayStr = (Get-Date).ToString('yyyy-MM-dd')
        $logA = Join-Path -Path $batchDirA -ChildPath "BridgeWatcher-$todayStr.log"
        $logB = Join-Path -Path $batchDirB -ChildPath "BridgeWatcher-$todayStr.log"
        Test-Path -LiteralPath $logA | Should -BeFalse
        Test-Path -LiteralPath $logB | Should -BeTrue
        @(Get-Content -LiteralPath $logB -Encoding utf8).Count | Should -Be -ExpectedValue 1
        Exit-BridgeLogBatch

        @(Get-Content -LiteralPath $logA -Encoding utf8).Count | Should -Be -ExpectedValue 2
        @(Get-Content -LiteralPath $logB -Encoding utf8).Count | Should -Be -ExpectedValue 1
        Test-Path -LiteralPath $expiredLog | Should -BeFalse

        Mock -CommandName Add-BridgeLogLine -MockWith { throw [System.IO.IOException]::new('Batch disk full') }
        Mock -CommandName Write-Warning -MockWith {}
        Enter-BridgeLogBatch
        Write-BridgeLog -Configuration $cfgA -Stage 'Ανάλυση' -Message 'Flush error line' -Level 'Verbose'
        { Exit-BridgeLogBatch } | Should -Not -Throw
        Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Batch disk full*' }

        $script:BridgeLockPathByKey.Clear()
        for ($idx = 0; $idx -le 65; $idx++) {
            $keyFile = Join-Path -Path $batchDirA -ChildPath "item-$idx.json"
            $resolvedLock = Resolve-BridgeLockFilePath -Prefix 'BridgeWatcherCap' -FullKey $keyFile -LockCacheKey "BridgeWatcherCap`0$keyFile"
            $resolvedLock | Should -Not -BeNullOrEmpty
        }
        $script:BridgeLockPathByKey.Count | Should -BeLessOrEqual -ExpectedValue 64
    }

    It -Name 'Flushes batched Warning logs immediately in chronological order and bounds daily lock files across rollover' -Test {
        $rolloverDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $rolloverDir -Force
        $legacyExpiredLock = Join-Path -Path $rolloverDir -ChildPath '.BridgeWatcherLog_0000000000000000000000000000000000000000000000000000000000000001.lock'
        Set-Content -LiteralPath $legacyExpiredLock -Value '' -Encoding ascii
        (Get-Item -LiteralPath $legacyExpiredLock -Force).LastWriteTime = (Get-Date).AddDays(-10)

        $cfgRoll = New-BridgeConfiguration -LogDirectory $rolloverDir
        $todayStr = (Get-Date).ToString('yyyy-MM-dd')
        $todayLog = Join-Path -Path $rolloverDir -ChildPath "BridgeWatcher-$todayStr.log"

        Enter-BridgeLogBatch
        try {
            Write-BridgeLog -Configuration $cfgRoll -Stage 'Ανάλυση' -Message 'Before warning context' -Level 'Verbose'
            Write-BridgeLog -Configuration $cfgRoll -Stage 'Σφάλμα' -Message 'Mid-poll warning' -Level 'Warning' -WarningAction SilentlyContinue
            Test-Path -LiteralPath $todayLog | Should -BeTrue
            $linesNow = @(Get-Content -LiteralPath $todayLog -Encoding utf8)
            $linesNow.Count | Should -Be -ExpectedValue 2
            $linesNow[0] | Should -Match -RegularExpression 'Before warning context'
            $linesNow[1] | Should -Match -RegularExpression 'Mid-poll warning'
            Write-BridgeLog -Configuration $cfgRoll -Stage 'Ανάλυση' -Message 'After warning entry' -Level 'Verbose'
        } finally {
            Exit-BridgeLogBatch
        }
        @(Get-Content -LiteralPath $todayLog -Encoding utf8).Count | Should -Be -ExpectedValue 3

        $dayClock = @{ Current = [datetime]::new(2030, 5, 1, 23, 59, 0) }
        Mock -CommandName Get-Date -MockWith {
            param([string]$Format)
            if ($Format) { return $dayClock.Current.ToString($Format) }
            return $dayClock.Current
        }
        Write-BridgeLog -Configuration $cfgRoll -Stage 'Ανάλυση' -Message 'Day 1 rollover entry' -Level 'Verbose'
        $dayClock.Current = [datetime]::new(2030, 5, 2, 0, 5, 0)
        Write-BridgeLog -Configuration $cfgRoll -Stage 'Ανάλυση' -Message 'Day 2 rollover entry' -Level 'Verbose'

        $locks = @(Get-ChildItem -LiteralPath $rolloverDir -Filter '.BridgeWatcherLog_*.lock' -File -Force)
        $locks.Count | Should -Be -ExpectedValue 1
        Test-Path -LiteralPath $legacyExpiredLock | Should -BeFalse
    }

    It -Name 'Invalidates cached lock path and recreates parent directory when deleted before File.Open' -Test {
        $toctouDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $targetFile = Join-Path -Path $toctouDir -ChildPath 'status.json'
        $script:ToctouCallCount = 0
        $script:ToctouDirPath = $toctouDir
        Mock -CommandName Resolve-BridgeLockFilePath -MockWith {
            param([string]$Prefix, [string]$FullKey, [string]$LockCacheKey)
            $null = $Prefix, $FullKey
            $script:ToctouCallCount++
            $lockFile = Join-Path -Path $script:ToctouDirPath -ChildPath '.toctou.lock'
            if ($script:ToctouCallCount -eq 1) {
                if ([System.IO.Directory]::Exists($script:ToctouDirPath)) {
                    [System.IO.Directory]::Delete($script:ToctouDirPath, $true)
                }
            } else {
                $null = [System.IO.Directory]::CreateDirectory($script:ToctouDirPath)
            }
            $script:BridgeLockPathByKey[$LockCacheKey] = @{ ParentDir = $script:ToctouDirPath; LockPath = $lockFile }
            return $lockFile
        }

        $stream = Wait-BridgePathLock -Prefix 'BridgeWatcherToctouTest' -PathKey $targetFile -TimeoutSeconds 0.4
        try {
            $stream | Should -Not -BeNullOrEmpty
            $script:ToctouCallCount | Should -Be -ExpectedValue 2
            Test-Path -LiteralPath $toctouDir | Should -BeTrue
        } finally {
            if ($null -ne $stream) { $stream.Dispose() }
        }
    }

    It -Name 'Enforces rooted-path caching rules, cache caps, exact retention cutoffs, lock disposal, and case-sensitive batch guards' -Test {
        $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDir -Force

        $newInitDir = Join-Path -Path $caseDir -ChildPath 'fresh-init-dir'
        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"
        Initialize-BridgeLogDirectory -LogDirectory $newInitDir
        Test-Path -LiteralPath $newInitDir | Should -BeTrue

        $script:BridgeLogBatchDepth = 0
        Exit-BridgeLogBatch
        $script:BridgeLogBatchDepth | Should -Be -ExpectedValue 0

        $script:BridgeLogBatchActivePath = 'C:\Temp\MixedCase.log'
        $script:BridgeLogBatchActiveList = [System.Collections.Generic.List[string]]::new()
        $script:BridgeLogBatchByPath.Clear()
        $script:BridgeLogBatchDirByPath.Clear()
        $script:BridgeLogBatchByPath['c:\temp\mixedcase.log'] = [System.Collections.Generic.List[string]]::new()
        $null = Get-BridgeLogBatchPendingItem -LogPath 'c:\temp\mixedcase.log'
        if ($script:BridgeLogIsWindows) {
            $script:BridgeLogBatchActivePath | Should -BeNullOrEmpty
        } else {
            $script:BridgeLogBatchActivePath | Should -BeExactly -ExpectedValue 'C:\Temp\MixedCase.log'
        }
        $script:BridgeLogBatchActivePath = 'C:\Temp\MixedCase.log'
        $script:BridgeLogBatchActiveList = [System.Collections.Generic.List[string]]::new()
        $script:BridgeLogBatchByPath['C:\Temp\Other.log'] = [System.Collections.Generic.List[string]]::new()
        $null = Get-BridgeLogBatchPendingItem -LogPath 'C:\Temp\Other.log'
        $script:BridgeLogBatchActivePath | Should -BeExactly -ExpectedValue 'C:\Temp\MixedCase.log'
        $script:BridgeLogBatchActivePath = $null
        $script:BridgeLogBatchActiveList = $null

        $flushDir = Join-Path -Path $caseDir -ChildPath 'flush-unlock'
        $null = New-Item -ItemType Directory -Path $flushDir -Force
        $flushLog = Join-Path -Path $flushDir -ChildPath 'BridgeWatcher-2030-01-15.log'
        Enter-BridgeLogBatch
        try {
            Add-BridgeLogBatchEntry -LogPath $flushLog -LogDirectory $flushDir -LogLine 'batched-line'
            Write-BridgeLogBatchFlush -LogPath $flushLog
        } finally {
            Exit-BridgeLogBatch
        }
        $lockFiles = @(Get-ChildItem -LiteralPath $flushDir -Filter '.BridgeWatcherLog_*.lock' -Force)
        $lockFiles.Count | Should -Be -ExpectedValue 1
        $verifyStream = [System.IO.File]::Open($lockFiles[0].FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $verifyStream.Dispose()

        $script:BridgeLockHashByInput.Clear()
        for ($i = 0; $i -lt 64; $i++) { $null = Get-BridgeLockHashHex -InputKey "lock-hash-$i" }
        $script:BridgeLockHashByInput.Count | Should -Be -ExpectedValue 64
        $null = Get-BridgeLockHashHex -InputKey 'lock-hash-64'
        $script:BridgeLockHashByInput.Count | Should -Be -ExpectedValue 1

        $script:BridgeLockPathByKey.Clear()
        for ($j = 0; $j -lt 64; $j++) {
            $k = Join-Path -Path $caseDir -ChildPath "lp-$j.log"
            $null = Resolve-BridgeLockFilePath -Prefix 'CapTest' -FullKey $k -LockCacheKey "cap-$j"
        }
        $script:BridgeLockPathByKey.Count | Should -Be -ExpectedValue 64
        $null = Resolve-BridgeLockFilePath -Prefix 'CapTest' -FullKey (Join-Path -Path $caseDir -ChildPath 'lp-64.log') -LockCacheKey 'cap-64'
        $script:BridgeLockPathByKey.Count | Should -Be -ExpectedValue 1

        $bareLock = Resolve-BridgeLockFilePath -Prefix 'BareTest' -FullKey 'bareleaf.log' -LockCacheKey 'bare-key'
        [System.IO.Path]::GetDirectoryName($bareLock) | Should -BeExactly -ExpectedValue ([System.IO.Path]::GetTempPath().TrimEnd('\', '/'))
        $trailingSlashLock = Resolve-BridgeLockFilePath -Prefix 'TrailTest' -FullKey ($caseDir.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar) -LockCacheKey 'trail-key'
        [System.IO.Path]::GetDirectoryName($trailingSlashLock) | Should -BeExactly -ExpectedValue ([System.IO.Path]::GetTempPath().TrimEnd('\', '/'))

        $retDir = Join-Path -Path $caseDir -ChildPath 'exact-cutoff'
        $null = New-Item -ItemType Directory -Path $retDir -Force
        $fixedNow = [datetime]::new(2030, 6, 15, 12, 0, 0)
        $exactCutoff = $fixedNow.AddDays(-7)
        $boundaryLog = Join-Path -Path $retDir -ChildPath 'BridgeWatcher-2030-06-08.log'
        $boundaryLock = Join-Path -Path $retDir -ChildPath '.BridgeWatcherLog_1111111111111111111111111111111111111111111111111111111111111111.lock'
        Set-Content -LiteralPath $boundaryLog -Value 'keep' -Encoding utf8
        Set-Content -LiteralPath $boundaryLock -Value '' -Encoding utf8
        (Get-Item -LiteralPath $boundaryLog).LastWriteTime = $exactCutoff
        (Get-Item -LiteralPath $boundaryLock -Force).LastWriteTime = $exactCutoff
        Mock -CommandName Get-Date -MockWith { return $fixedNow }
        Remove-BridgeExpiredLogFile -LogDirectory $retDir -RetentionDays 7
        Test-Path -LiteralPath $boundaryLog | Should -BeTrue
        Test-Path -LiteralPath $boundaryLock | Should -BeTrue

        $createdDriveC = $false
        if ($null -eq (Get-PSDrive -Name 'C' -ErrorAction SilentlyContinue)) {
            $null = New-PSDrive -Name 'C' -PSProvider FileSystem -Root $caseDir
            $createdDriveC = $true
        }
        try {
            foreach ($rooted in @('C:\', 'C:/logs')) {
                $script:BridgeLogLastRawDir = $null
                $script:BridgeLogLastResolvedDir = $null
                $null = Resolve-BridgeLogDirectory -RawLogDirectory $rooted
                $script:BridgeLogLastRawDir | Should -BeExactly -ExpectedValue $rooted
            }
            $script:BridgeLogLastRawDir = $null
            $script:BridgeLogLastResolvedDir = $null
            $null = Resolve-BridgeLogDirectory -RawLogDirectory '/'
            if ($script:BridgeLogIsWindows) {
                $script:BridgeLogLastRawDir | Should -BeNullOrEmpty
            } else {
                $script:BridgeLogLastRawDir | Should -BeExactly -ExpectedValue '/'
            }
            foreach ($relative in @('ab', 'C:rel', 'ab/sub', 'sub\dir')) {
                $script:BridgeLogLastRawDir = $null
                $script:BridgeLogLastResolvedDir = $null
                $null = Resolve-BridgeLogDirectory -RawLogDirectory $relative
                $script:BridgeLogLastRawDir | Should -BeNullOrEmpty
            }
        } finally {
            if ($createdDriveC) {
                Remove-PSDrive -Name 'C' -Force -ErrorAction SilentlyContinue
            }
        }

        $d1 = [datetime]::new(2030, 1, 15, 10, 0, 0)
        $d2 = [datetime]::new(2030, 1, 16, 10, 0, 0)
        $script:BridgeLogLastPathDateTicks = -1L
        $script:BridgeLogLastPathDir = $null
        Resolve-BridgeLogPathCache -Now $d1 -SecondTicks $d1.Ticks -LogDirectory $caseDir
        $script:BridgeLogLastLogPath | Should -Match -RegularExpression '2030-01-15\.log$'
        Resolve-BridgeLogPathCache -Now $d2 -SecondTicks $d2.Ticks -LogDirectory $caseDir
        $script:BridgeLogLastLogPath | Should -Match -RegularExpression '2030-01-16\.log$'

        $cfgLog = New-BridgeConfiguration -LogDirectory $caseDir
        $savedVerb = $VerbosePreference
        try {
            Mock -CommandName Write-Verbose -MockWith {}
            Enter-BridgeLogBatch
            try {
                $VerbosePreference = 'SilentlyContinue'
                Write-BridgeLog -Configuration $cfgLog -Stage 'Ανάλυση' -Message 'quiet' -Level 'Verbose'
                Should -Invoke -CommandName Write-Verbose -Times 0 -Exactly -Scope It

                $VerbosePreference = 'Continue'
                Write-BridgeLog -Configuration $cfgLog -Stage 'Ανάλυση' -Message 'loud' -Level 'Verbose'
                Should -Invoke -CommandName Write-Verbose -Times 1 -Exactly -Scope It
            } finally {
                Exit-BridgeLogBatch
            }
        } finally {
            $VerbosePreference = $savedVerb
        }

        $fracNow = [datetime]::new(2030, 1, 15, 10, 0, 0, 500)
        $nextSec = [datetime]::new(2030, 1, 15, 10, 0, 1, 200)
        Mock -CommandName Get-Date -MockWith { return $fracNow }
        $sentinelDir = Join-Path -Path $caseDir -ChildPath 'wrong-sentinel-dir'
        $caseSubLower = Join-Path -Path $caseDir -ChildPath 'caseleaf'
        $caseSubUpper = Join-Path -Path $caseDir -ChildPath 'CASELEAF'
        $script:BridgeLogLastRawDir = $caseSubLower
        $script:BridgeLogLastResolvedDir = $sentinelDir
        $cfgUpper = New-BridgeConfiguration -LogDirectory $caseSubUpper
        Write-BridgeLog -Configuration $cfgUpper -Stage 'Ανάλυση' -Message 'case-check' -Level 'Verbose'
        $script:BridgeLogLastResolvedDir | Should -Not -BeExactly -ExpectedValue $sentinelDir
        ($script:BridgeLogLastSecondTicks % 10000000L) | Should -Be -ExpectedValue 0
        $script:BridgeLogLastSecondTicks | Should -BeLessOrEqual -ExpectedValue $fracNow.Ticks
        $ts1 = $script:BridgeLogLastTimeStr
        Mock -CommandName Get-Date -MockWith { return $nextSec }
        Write-BridgeLog -Configuration $cfgUpper -Stage 'Ανάλυση' -Message 'sec-check' -Level 'Verbose'
        $script:BridgeLogLastTimeStr | Should -Not -BeExactly -ExpectedValue $ts1

        Enter-BridgeLogBatch
        try {
            Mock -CommandName Add-BridgeLogBatchEntry -MockWith {}
            $cfgLower = New-BridgeConfiguration -LogDirectory $caseSubLower
            $script:BridgeLogLastRawDir = $null
            $script:BridgeLogLastPathDir = $null
            $script:BridgeLogBatchActivePath = (Join-Path -Path $caseSubUpper -ChildPath "BRIDGEWATCHER-$([DateTime]::Now.ToString('yyyy-MM-dd')).LOG")
            $script:BridgeLogBatchActiveList = [System.Collections.Generic.List[string]]::new()
            Write-BridgeLog -Configuration $cfgLower -Stage 'Ανάλυση' -Message 'case-batch' -Level 'Verbose'
            if ($script:BridgeLogIsWindows) {
                $script:BridgeLogBatchActiveList.Count | Should -Be -ExpectedValue 1
                Should -Invoke -CommandName Add-BridgeLogBatchEntry -Times 0 -Exactly -Scope It
            } else {
                Should -Invoke -CommandName Add-BridgeLogBatchEntry -Times 1 -Exactly -Scope It
            }
        } finally {
            $script:BridgeLogBatchActivePath = $null
            $script:BridgeLogBatchActiveList = $null
            Exit-BridgeLogBatch
        }
    }

    It -Name 'Uses InvariantCulture for log dates and times, skips caching drive-relative paths on Windows, and resolves relative lock paths against PWD' -Test {
        $origCulture = [System.Globalization.CultureInfo]::CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('fi-FI')
            $script:BridgeLogLastDateTicks = -1
            $script:BridgeLogLastSecondTicks = -1
            Resolve-BridgeLogPathCache -Now ([datetime]::new(2026, 1, 25, 14, 30, 5)) -SecondTicks 1 -LogDirectory 'C:\logs'
            $script:BridgeLogLastTimeStr | Should -BeExactly -ExpectedValue '14:30:05'

            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('th-TH')
            $script:BridgeLogLastDateTicks = -1
            $script:BridgeLogLastSecondTicks = -1
            Resolve-BridgeLogPathCache -Now ([datetime]::new(2026, 1, 25, 14, 30, 5)) -SecondTicks 2 -LogDirectory 'C:\logs'
            $script:BridgeLogLastDateStr | Should -BeExactly -ExpectedValue '2026-01-25'
        } finally {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $origCulture
        }

        if ($PSVersionTable.PSEdition -eq 'Desktop' -or [bool]$IsWindows) {
            $script:BridgeLogLastRawDir = $null
            $null = Resolve-BridgeLogDirectory -RawLogDirectory '/logs'
            $script:BridgeLogLastRawDir | Should -BeNullOrEmpty
        }

        $relDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $relDir -Force
        Push-Location -LiteralPath $relDir
        try {
            $relLock = Wait-BridgePathLock -Prefix 'BridgeWatcherPwdLock' -PathKey '.\status.json' -TimeoutSeconds 5
            try {
                [System.IO.Path]::GetDirectoryName($relLock.Name) | Should -Be -ExpectedValue ([System.IO.Path]::GetFullPath($relDir))
            } finally {
                $relLock.Dispose()
            }
        } finally {
            Pop-Location
        }
    }

    It -Name 'Enforces LiteralPath cleanup, no-BOM append, lock disposal, case-sensitive lock keys, and ErrorAction Stop' -Test {
        $bracketDir = Join-Path -Path $TestDrive -ChildPath 'logdir[1]'
        $null = New-Item -ItemType Directory -Path $bracketDir -Force
        $staleLock = Join-Path -Path $bracketDir -ChildPath '.BridgeWatcherLog_stale.lock'
        [System.IO.File]::WriteAllText($staleLock, '')
        [System.IO.File]::SetLastWriteTime($staleLock, (Get-Date).AddDays(-10))
        Remove-BridgeExpiredLogFile -LogDirectory $bracketDir
        [System.IO.File]::Exists($staleLock) | Should -BeFalse

        $noBomPath = Join-Path -Path $bracketDir -ChildPath 'append-nobom.log'
        Add-BridgeLogLine -Path $noBomPath -Line 'plain-line' -IsNewFile $false
        $rawBytes = [System.IO.File]::ReadAllBytes($noBomPath)
        $rawBytes[0] | Should -Be -ExpectedValue 0x70

        $lockTarget = Join-Path -Path $bracketDir -ChildPath 'case.log'
        $s1 = Wait-BridgePathLock -Prefix 'CaseLock' -PathKey $lockTarget -TimeoutSeconds 5
        try {
            $s1.Name | Should -BeLikeExactly -ExpectedValue '*.CaseLock_*'
        } finally {
            $s1.Dispose()
        }
        $s2 = Wait-BridgePathLock -Prefix 'caselock' -PathKey $lockTarget -TimeoutSeconds 5
        try {
            $s2.Name | Should -BeLikeExactly -ExpectedValue '*.caselock_*'
        } finally {
            $s2.Dispose()
        }

        if ($PSVersionTable.PSEdition -eq 'Desktop' -or [bool]$IsWindows) {
            $cfgUpper = New-BridgeConfiguration -LogDirectory (Join-Path -Path $bracketDir -ChildPath 'SubCase')
            $cfgLower = New-BridgeConfiguration -LogDirectory (Join-Path -Path $bracketDir -ChildPath 'subcase')
            Enter-BridgeLogBatch
            try {
                Write-BridgeLog -Stage 'Ανάλυση' -Message 'line-1' -Configuration $cfgUpper
                Write-BridgeLog -Stage 'Ανάλυση' -Message 'line-2' -Configuration $cfgLower
                $script:BridgeLogBatchByPath.Count | Should -Be -ExpectedValue 1
            } finally {
                Exit-BridgeLogBatch
            }
        }

        $script:BatchMockLock = [System.IO.MemoryStream]::new()
        Mock -CommandName Wait-BridgePathLock -MockWith { return $script:BatchMockLock }
        $cfgBatch = New-BridgeConfiguration -LogDirectory (Join-Path -Path $bracketDir -ChildPath 'batchdisp')
        Enter-BridgeLogBatch
        Write-BridgeLog -Stage 'Ανάλυση' -Message 'dispose-check' -Configuration $cfgBatch
        Exit-BridgeLogBatch
        $script:BatchMockLock.CanRead | Should -BeFalse
    }

    It -Name 'Enforces ErrorAction Stop across batch flush, disk write, and Write-BridgeLogSafe under Continue preference' -Test {
        $prevEap = $ErrorActionPreference
        $eapDir = Join-Path -Path $TestDrive -ChildPath 'log-eap'
        $cfgEap = New-BridgeConfiguration -LogDirectory $eapDir
        try {
            $ErrorActionPreference = 'Continue'
            Mock -CommandName Write-Warning -MockWith {}

            Mock -CommandName Initialize-BridgeLogDirectory -MockWith { Write-Error -Message 'batch init non-term' -ErrorAction ([string]$PesterBoundParameters['ErrorAction']) }
            Enter-BridgeLogBatch
            Write-BridgeLog -Stage 'Ανάλυση' -Message 'b1' -Configuration $cfgEap
            Exit-BridgeLogBatch
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*batch init non-term*' }

            Mock -CommandName Initialize-BridgeLogDirectory -MockWith {}
            Mock -CommandName Add-BridgeLogLine -MockWith { Write-Error -Message 'batch add non-term' -ErrorAction ([string]$PesterBoundParameters['ErrorAction']) }
            Enter-BridgeLogBatch
            Write-BridgeLog -Stage 'Ανάλυση' -Message 'b2' -Configuration $cfgEap
            Exit-BridgeLogBatch
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*batch add non-term*' }

            { Write-BridgeLog -Stage 'Ανάλυση' -Message 'direct-add' -Configuration $cfgEap } | Should -Throw

            Mock -CommandName Write-BridgeLog -MockWith { Write-Error -Message 'safe non-term' -ErrorAction ([string]$PesterBoundParameters['ErrorAction']) }
            Write-BridgeLogSafe -Stage 'Ανάλυση' -Message 'safe' -Configuration $cfgEap -WarningPrefix 'SafePrefix'
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like 'SafePrefix:*safe non-term*' }
        } finally {
            $ErrorActionPreference = $prevEap
        }
    }

    It -Name 'Detects POSIX unlinked lock inodes and converges TEMP fallback locks onto newly created parent directories' -Test {
        $convDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $convDir -Force
        $targetFile = Join-Path -Path $convDir -ChildPath 'status.json'
        $script:ConvTempFallbackLock = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ("bw-conv-temp-$([guid]::NewGuid().ToString('N')).lock")
        $script:ConvCanonicalLock = Join-Path -Path $convDir -ChildPath '.BridgeWatcherConv.lock'

        $script:ConvResolveCalls = 0
        Mock -CommandName Resolve-BridgeLockFilePath -MockWith {
            param($Prefix, $FullKey, $LockCacheKey)
            $null = $Prefix, $FullKey, $LockCacheKey
            $script:ConvResolveCalls++
            if ($script:ConvResolveCalls -eq 1) {
                return $script:ConvTempFallbackLock
            }
            return $script:ConvCanonicalLock
        }

        $convStream = Wait-BridgePathLock -Prefix 'BridgeWatcherConv' -PathKey $targetFile -TimeoutSeconds 2
        try {
            $script:ConvResolveCalls | Should -Be -ExpectedValue 2
            $convStream.Name | Should -BeExactly -ExpectedValue $script:ConvCanonicalLock
            $reopenTemp = [System.IO.File]::Open($script:ConvTempFallbackLock, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            $reopenTemp.Dispose()
        } finally {
            $convStream.Dispose()
            Remove-Item -LiteralPath $script:ConvTempFallbackLock -Force -ErrorAction SilentlyContinue
        }

        $posixDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $posixDir -Force
        $posixLockFile = Join-Path -Path $posixDir -ChildPath 'posix.lock'
        Read-BridgeLockToken -LockPath $posixLockFile | Should -BeExactly -ExpectedValue ''

        [System.IO.File]::WriteAllText($posixLockFile, 'tok-ok', [System.Text.Encoding]::ASCII)
        Read-BridgeLockToken -LockPath $posixLockFile | Should -BeExactly -ExpectedValue 'tok-ok'

        $exclusiveHolder = [System.IO.File]::Open($posixLockFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            if ($script:BridgeLogIsWindows) {
                Read-BridgeLockToken -LockPath $posixLockFile | Should -BeExactly -ExpectedValue ''
            } else {
                Read-BridgeLockToken -LockPath $posixLockFile | Should -BeExactly -ExpectedValue 'tok-ok'
                Mock -CommandName Initialize-BridgePosixLockReader -MockWith { throw [System.DllNotFoundException]::new('Simulated missing libc') }
                Read-BridgeLockToken -LockPath $posixLockFile | Should -BeExactly -ExpectedValue ''
            }
        } finally {
            $exclusiveHolder.Dispose()
        }

        $savedIsWin = $script:BridgeLogIsWindows
        try {
            $script:BridgeLogIsWindows = $false
            Mock -CommandName Read-BridgeLockToken -MockWith {
                param($LockPath)
                $null = $LockPath
                return ''
            }
            $script:PosixCheckStream = [System.IO.File]::Open($posixLockFile, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            try {
                Test-BridgeLockHandleCurrent -LockStream $script:PosixCheckStream -LockPath $posixLockFile -ExpectedParentDir $posixDir | Should -BeFalse
                $null = $script:PosixCheckStream.Seek(0, [System.IO.SeekOrigin]::Begin)
                $buf = [byte[]]::new([int]$script:PosixCheckStream.Length)
                $null = $script:PosixCheckStream.Read($buf, 0, $buf.Length)
                [System.Text.Encoding]::ASCII.GetString($buf).Length | Should -Be -ExpectedValue 32

                Mock -CommandName Read-BridgeLockToken -MockWith {
                    param($LockPath)
                    $null = $LockPath
                    $null = $script:PosixCheckStream.Seek(0, [System.IO.SeekOrigin]::Begin)
                    $b = [byte[]]::new([int]$script:PosixCheckStream.Length)
                    $null = $script:PosixCheckStream.Read($b, 0, $b.Length)
                    return [System.Text.Encoding]::ASCII.GetString($b)
                }
                Test-BridgeLockHandleCurrent -LockStream $script:PosixCheckStream -LockPath $posixLockFile -ExpectedParentDir $posixDir | Should -BeTrue
            } finally {
                $script:PosixCheckStream.Dispose()
            }
        } finally {
            $script:BridgeLogIsWindows = $savedIsWin
        }
    }
}









