Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../BridgeWatcher/BridgeWatcher.psd1') -Force
. (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelper.ps1')

Describe -Name 'Deterministic Fault-Injection and Chaos I/O Matrix' -Fixture {
    BeforeAll -Scriptblock {
        $script:BaseUrl = 'https://www.topvision.gr/dioriga'

        <#
        .SYNOPSIS
        Clears in-memory pending checkpoint state inside the BridgeWatcher module.

        .DESCRIPTION
        Simulates a process restart by clearing module-scoped pending checkpoint caches while keeping disk files intact.
        #>
        function script:Clear-ChaosInMemoryPendingState {
            [CmdletBinding()]
            param()
            InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                $script:PendingCheckpointBySnapshot.Clear()
                $script:PendingClearedByLastExport = $null
            }
        }
    }

    Context -Name 'Get-BridgeImageBuffer transient vs fatal HTTP fault matrix' -Fixture {
        BeforeEach -Scriptblock {
            Mock -ModuleName BridgeWatcher -CommandName Start-Sleep -MockWith { }
        }

        It -Name 'Recovers from <Failures> transient HTTP 503 failure(s) before returning bytes' -ForEach @(
            @{ Failures = 1; ExpectedCalls = 2 }
            @{ Failures = 2; ExpectedCalls = 3 }
        ) -Test {
            $state = @{ Calls = 0; Failures = $Failures }
            Mock -ModuleName BridgeWatcher -CommandName Invoke-WebRequest -MockWith {
                $state.Calls++
                if ($state.Calls -le $state.Failures) {
                    $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::ServiceUnavailable)
                    throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('503 Service Unavailable', $resp)
                }
                return [pscustomobject]@{ Content = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A) }
            }.GetNewClosure()

            $bytes = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                Get-BridgeImageBuffer -Url 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-posidonia.php?503' -TimeoutSec 5
            }
            $state.Calls | Should -Be -ExpectedValue $ExpectedCalls
            $bytes.Length | Should -Be -ExpectedValue 8
            $bytes[0] | Should -Be -ExpectedValue 0x89
        }

        It -Name 'Exhausts all 3 attempts on persistent HTTP 503 and rethrows' -Test {
            $state = @{ Calls = 0 }
            Mock -ModuleName BridgeWatcher -CommandName Invoke-WebRequest -MockWith {
                $state.Calls++
                $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::ServiceUnavailable)
                throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Persistent 503', $resp)
            }.GetNewClosure()

            {
                InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                    $null = Get-BridgeImageBuffer -Url 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-posidonia.php?503all' -TimeoutSec 5
                }
            } | Should -Throw -ExpectedMessage '*Persistent 503*'
            $state.Calls | Should -Be -ExpectedValue 3
        }

        It -Name 'Fails fast without retry on fatal HTTP <Code>' -ForEach @(
            @{ Code = 404; Status = [System.Net.HttpStatusCode]::NotFound }
            @{ Code = 302; Status = [System.Net.HttpStatusCode]::Found }
            @{ Code = 403; Status = [System.Net.HttpStatusCode]::Forbidden }
        ) -Test {
            $state = @{ Calls = 0; Status = $Status; Code = $Code }
            Mock -ModuleName BridgeWatcher -CommandName Invoke-WebRequest -MockWith {
                $state.Calls++
                $resp = [System.Net.Http.HttpResponseMessage]::new($state.Status)
                throw [Microsoft.PowerShell.Commands.HttpResponseException]::new("Fatal HTTP $($state.Code)", $resp)
            }.GetNewClosure()

            {
                InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                    $null = Get-BridgeImageBuffer -Url 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-posidonia.php?fatal' -TimeoutSec 5
                }
            } | Should -Throw -ExpectedMessage "*Fatal HTTP $Code*"
            $state.Calls | Should -Be -ExpectedValue 1
        }
    }

    Context -Name 'Write-BridgeTempFile Flush failure and pairwise log-failure chaos' -Fixture {
        It -Name 'Preserves existing status.json and cleans up temp files when Write-BridgeTempFile fails alongside Write-BridgeLog' -Test {
            $dir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $dir -Force
            $cfg = New-BridgeConfiguration -LogDirectory $dir
            $snapPath = Join-Path -Path $dir -ChildPath 'status.json'
            $originalJson = '[{"GefyraName":"Poseidonia","GefyraStatus":"Open"}]'
            Set-Content -LiteralPath $snapPath -Value $originalJson -Encoding utf8

            Mock -ModuleName BridgeWatcher -CommandName Write-BridgeTempFile -MockWith {
                param($Path)
                Set-Content -LiteralPath $Path -Value 'partial-corrupt' -Encoding utf8
                throw [System.IO.IOException]::new('Simulated Flush disk-full IOException')
            }
            Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith {
                throw [System.IO.IOException]::new('Simulated concurrent log write failure')
            }

            $res = InModuleScope -ModuleName BridgeWatcher -Parameters @{ P = $snapPath; C = $cfg } -ScriptBlock {
                Export-BridgeStatusJson -Data @([pscustomobject]@{ GefyraName = 'Poseidonia'; GefyraStatus = 'Closed' }) -Path $P -Configuration $C -Confirm:$false -WarningAction SilentlyContinue
            }

            $res.Success | Should -BeFalse
            $res.ErrorCode | Should -Be -ExpectedValue 'JSON_EXPORT_FAILURE'
            (Get-Content -LiteralPath $snapPath -Raw -Encoding utf8).Trim() | Should -Be -ExpectedValue $originalJson
            @(Get-ChildItem -LiteralPath $dir -Filter 'status.json.*.tmp' -File).Count | Should -Be -ExpectedValue 0
            $null = Invoke-BridgeRuntimeInvariantCheck -SnapshotPath $snapPath -Configuration $cfg
        }
    }

    Context -Name 'Write-BridgePendingCheckpointFile Move-Item retry chaos' -Fixture {
        BeforeEach -Scriptblock {
            Mock -ModuleName BridgeWatcher -CommandName Start-Sleep -MockWith { }
        }

        It -Name 'Recovers when Move-Item throws IOException once then succeeds on attempt 2' -Test {
            $dir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $dir -Force
            $journalPath = Join-Path -Path $dir -ChildPath 'retry-ok.pending.json'
            $moveState = @{ Calls = 0 }

            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgePendingFileMove -MockWith {
                param($SourcePath, $DestinationPath)
                $moveState.Calls++
                if ($moveState.Calls -eq 1) {
                    throw [System.IO.IOException]::new('Transient sharing violation on attempt 1')
                }
                [System.IO.File]::Move($SourcePath, $DestinationPath, $true)
            }.GetNewClosure()

            InModuleScope -ModuleName BridgeWatcher -Parameters @{ J = $journalPath } -ScriptBlock {
                Write-BridgePendingCheckpointFile -JournalPath $J -Stamp 'STAMP-1' -CheckpointState @([pscustomobject]@{ GefyraName = 'P'; GefyraStatus = 'Open' })
            }

            $moveState.Calls | Should -Be -ExpectedValue 2
            Test-Path -LiteralPath $journalPath -PathType Leaf | Should -BeTrue
            @(Get-ChildItem -LiteralPath $dir -Filter '*.tmp' -File).Count | Should -Be -ExpectedValue 0
            $parsed = Get-Content -LiteralPath $journalPath -Raw -Encoding utf8 | ConvertFrom-Json
            $parsed.Stamp | Should -Be -ExpectedValue 'STAMP-1'
        }

        It -Name 'Cleans temp file and warns without crashing when Move-Item fails on both attempts' -Test {
            $dir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $dir -Force
            $journalPath = Join-Path -Path $dir -ChildPath 'retry-fail.pending.json'
            $moveState = @{ Calls = 0 }

            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgePendingFileMove -MockWith {
                $moveState.Calls++
                throw [System.IO.IOException]::new('Persistent sharing violation')
            }.GetNewClosure()

            $warnings = $null
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ J = $journalPath } -ScriptBlock {
                Write-BridgePendingCheckpointFile -JournalPath $J -Stamp 'STAMP-2' -CheckpointState @([pscustomobject]@{ GefyraName = 'P'; GefyraStatus = 'Open' })
            } -WarningVariable warnings -WarningAction SilentlyContinue

            $moveState.Calls | Should -Be -ExpectedValue 2
            Test-Path -LiteralPath $journalPath -PathType Leaf | Should -BeFalse
            @(Get-ChildItem -LiteralPath $dir -Filter '*.tmp' -File).Count | Should -Be -ExpectedValue 0
            @($warnings).Count | Should -BeGreaterOrEqual -ExpectedValue 1
        }
    }

    Context -Name 'Pairwise Update-BridgeStatus chaos combos (Pushover + primary replace + journal move)' -Fixture {
        BeforeEach -Scriptblock {
            $script:ChaosDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $script:ChaosDir -Force
            $script:ChaosCfg = New-BridgeConfiguration -LogDirectory $script:ChaosDir
            $script:ChaosSnap = Join-Path -Path $script:ChaosDir -ChildPath 'status.json'
            $script:ChaosUpdate = @{
                OutputFile    = $script:ChaosSnap
                ApiKey        = 'chaos-ocr'
                PoUserKey     = 'chaos-user'
                PoApiKey      = 'chaos-token'
                Configuration = $script:ChaosCfg
                Confirm       = $false
            }
            Mock -ModuleName BridgeWatcher -CommandName Write-BridgeLog -MockWith { }
            Mock -ModuleName BridgeWatcher -CommandName Start-Sleep -MockWith { }
            Clear-ChaosInMemoryPendingState
        }

        It -Name 'Pairwise fault: primary replace fails AND journal Move-Item fails once -> recovers across restart without replay' -Test {
            $prev = @(
                [pscustomobject]@{ GefyraName = $script:ChaosCfg.BridgeNames.poseidonia; GefyraStatus = $script:ChaosCfg.Statuses.ClosedForMaintenance; ImageUrl = "$script:BaseUrl/p.php" }
                [pscustomobject]@{ GefyraName = $script:ChaosCfg.BridgeNames.isthmia; GefyraStatus = $script:ChaosCfg.Statuses.ClosedForMaintenance; ImageUrl = "$script:BaseUrl/i.php" }
            )
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Prev = $prev; Out = $script:ChaosSnap; Cfg = $script:ChaosCfg } -ScriptBlock {
                $null = Export-BridgeStatusJson -Data $Prev -Path $Out -Configuration $Cfg -Confirm:$false
            }
            $curr = @(
                [pscustomobject]@{ GefyraName = $script:ChaosCfg.BridgeNames.poseidonia; GefyraStatus = $script:ChaosCfg.Statuses.Open; ImageUrl = "$script:BaseUrl/image-bridge-open-no-schedule.php" }
                [pscustomobject]@{ GefyraName = $script:ChaosCfg.BridgeNames.isthmia; GefyraStatus = $script:ChaosCfg.Statuses.Open; ImageUrl = "$script:BaseUrl/image-bridge-open-no-schedule.php" }
            )
            $faults = @{
                ReplaceArmed = $true
                MoveFailsLeft = 1
                Sent = [System.Collections.Generic.List[string]]::new()
            }
            Mock -ModuleName BridgeWatcher -CommandName Get-BridgeStatus -MockWith { return $curr }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {
                param($CurrentState)
                $faults.Sent.Add($CurrentState[0].GefyraName)
            }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeFileReplace -MockWith {
                param($SourcePath, $DestinationPath, $BackupPath)
                $null = $BackupPath
                if ($faults.ReplaceArmed) {
                    $faults.ReplaceArmed = $false
                    throw [System.IO.IOException]::new('Chaos primary replace fault')
                }
                [System.IO.File]::Move($SourcePath, $DestinationPath, $true)
            }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Move-Item -MockWith {
                param($LiteralPath, $Destination)
                if ($Destination -like '*.pending.json' -and $faults.MoveFailsLeft -gt 0) {
                    $faults.MoveFailsLeft--
                    throw [System.IO.IOException]::new('Chaos journal transient move fault')
                }
                [System.IO.File]::Move($LiteralPath, $Destination, $true)
            }.GetNewClosure()

            { Update-BridgeStatus @script:ChaosUpdate } | Should -Throw -ExpectedMessage '*Chaos primary replace fault*'
            $faults.Sent | Should -Be -ExpectedValue @($script:ChaosCfg.BridgeNames.poseidonia)

            Clear-ChaosInMemoryPendingState
            $null = Update-BridgeStatus @script:ChaosUpdate
            $null = Invoke-BridgeRuntimeInvariantCheck -SnapshotPath $script:ChaosSnap -Configuration $script:ChaosCfg
            $faults.Sent | Should -Be -ExpectedValue @($script:ChaosCfg.BridgeNames.poseidonia, $script:ChaosCfg.BridgeNames.isthmia)
        }

        It -Name 'Pairwise fault: both bridges fail Pushover simultaneously -> leaves snapshot unchanged then recovers on next poll' -Test {
            $prev = @(
                [pscustomobject]@{ GefyraName = $script:ChaosCfg.BridgeNames.poseidonia; GefyraStatus = $script:ChaosCfg.Statuses.ClosedForMaintenance; ImageUrl = "$script:BaseUrl/p.php" }
                [pscustomobject]@{ GefyraName = $script:ChaosCfg.BridgeNames.isthmia; GefyraStatus = $script:ChaosCfg.Statuses.ClosedForMaintenance; ImageUrl = "$script:BaseUrl/i.php" }
            )
            InModuleScope -ModuleName BridgeWatcher -Parameters @{ Prev = $prev; Out = $script:ChaosSnap; Cfg = $script:ChaosCfg } -ScriptBlock {
                $null = Export-BridgeStatusJson -Data $Prev -Path $Out -Configuration $Cfg -Confirm:$false
            }
            $curr = @(
                [pscustomobject]@{ GefyraName = $script:ChaosCfg.BridgeNames.poseidonia; GefyraStatus = $script:ChaosCfg.Statuses.Open; ImageUrl = "$script:BaseUrl/image-bridge-open-no-schedule.php" }
                [pscustomobject]@{ GefyraName = $script:ChaosCfg.BridgeNames.isthmia; GefyraStatus = $script:ChaosCfg.Statuses.Open; ImageUrl = "$script:BaseUrl/image-bridge-open-no-schedule.php" }
            )
            $pushState = @{ OutageActive = $true; Sent = [System.Collections.Generic.List[string]]::new() }
            Mock -ModuleName BridgeWatcher -CommandName Get-BridgeStatus -MockWith { return $curr }.GetNewClosure()
            Mock -ModuleName BridgeWatcher -CommandName Invoke-BridgeOpenedNotification -MockWith {
                param($CurrentState)
                if ($pushState.OutageActive) {
                    throw "Pushover outage for $($CurrentState[0].GefyraName)"
                }
                $pushState.Sent.Add($CurrentState[0].GefyraName)
            }.GetNewClosure()

            { Update-BridgeStatus @script:ChaosUpdate } | Should -Throw -ExpectedMessage '*Pushover outage*'
            $midSnap = @(Get-BridgePreviousStatus -InputFile $script:ChaosSnap -Configuration $script:ChaosCfg)
            ($midSnap | Where-Object -Property GefyraName -EQ -Value $script:ChaosCfg.BridgeNames.poseidonia).GefyraStatus | Should -Be -ExpectedValue $script:ChaosCfg.Statuses.ClosedForMaintenance
            ($midSnap | Where-Object -Property GefyraName -EQ -Value $script:ChaosCfg.BridgeNames.isthmia).GefyraStatus | Should -Be -ExpectedValue $script:ChaosCfg.Statuses.ClosedForMaintenance

            $pushState.OutageActive = $false
            $null = Update-BridgeStatus @script:ChaosUpdate
            $null = Invoke-BridgeRuntimeInvariantCheck -SnapshotPath $script:ChaosSnap -Configuration $script:ChaosCfg
            $pushState.Sent.Count | Should -Be -ExpectedValue 2
            $finalSnap = @(Get-BridgePreviousStatus -InputFile $script:ChaosSnap -Configuration $script:ChaosCfg)
            ($finalSnap | Where-Object -Property GefyraName -EQ -Value $script:ChaosCfg.BridgeNames.poseidonia).GefyraStatus | Should -Be -ExpectedValue $script:ChaosCfg.Statuses.Open
            ($finalSnap | Where-Object -Property GefyraName -EQ -Value $script:ChaosCfg.BridgeNames.isthmia).GefyraStatus | Should -Be -ExpectedValue $script:ChaosCfg.Statuses.Open
        }
    }
}
