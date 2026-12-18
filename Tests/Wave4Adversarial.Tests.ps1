BeforeAll -Scriptblock {
    Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force
}

Describe -Name 'Wave 4 Adversarial Hardening Regression Suite' -Fixture {
    Context -Name 'Locking, Checkpointing, and Logging Hardening' -Fixture {
        It -Name 'Preserves KeepIntact locked primary journals instead of falling back to stale overflow files' -Test {
            $d01 = Join-Path -Path $TestDrive -ChildPath 'w4-01-isolated'
            $null = New-Item -ItemType Directory -Path $d01 -Force
            $res01 = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Dir01 = $d01 } -ScriptBlock {
                param($Dir01)
                $j01 = Join-Path -Path $Dir01 -ChildPath 'j.pending.json'
                $o01 = "$j01.next"
                [System.IO.File]::WriteAllText($j01, '{"Sequence":200,"Stamp":"S1","Data":[{"GefyraName":"Ισθμία","GefyraStatus":"Κλειστή"}]}')
                [System.IO.File]::WriteAllText($o01, '{"Sequence":100,"Stamp":"S1","Data":[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]}')
                $script:W401LockedPath = $j01
                Mock -CommandName Get-Content -ParameterFilter { $LiteralPath -eq $script:W401LockedPath } -MockWith { throw [System.IO.IOException]::new('Simulated locked primary journal') }
                try {
                    $w01 = Read-BridgePendingCheckpointFile -JournalPath $j01 -CurrentStamp 'S1' -WarningAction SilentlyContinue
                } finally {
                    Remove-Variable -Name 'W401LockedPath' -Scope Script -ErrorAction SilentlyContinue
                }
                return @{
                    W401NullWinner  = ($null -eq $w01)
                    W401PrimaryKept = [System.IO.File]::Exists($j01)
                }
            }
            $res01['W401NullWinner'] | Should -BeTrue
            $res01['W401PrimaryKept'] | Should -BeTrue
        }

        It -Name 'Preserves untrusted overflow files, in-memory sequence superiority, composite stamps, and unlock metadata checks' -Test {
            $baseDir = Join-Path -Path $TestDrive -ChildPath 'w4-checkpoints'
            $null = New-Item -ItemType Directory -Path $baseDir -Force
            $res = InModuleScope -ModuleName BridgeWatcher -Parameters @{ BaseDir = $baseDir } -ScriptBlock {
                param($BaseDir)
                $out = @{}

                $d02 = Join-Path -Path $BaseDir -ChildPath 'w4-02'
                $null = New-Item -ItemType Directory -Path $d02 -Force
                $c02 = New-BridgeConfiguration -LogDirectory (Join-Path -Path $d02 -ChildPath 'logs')
                $c02.Defaults.PendingCheckpointDirectory = Join-Path -Path $d02 -ChildPath 'p'
                $s02 = Join-Path -Path $d02 -ChildPath 's.json'
                [System.IO.File]::WriteAllText($s02, '[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"},{"GefyraName":"Ποσειδωνία","GefyraStatus":"Ανοιχτή"}]')
                $j02 = Get-BridgePendingCheckpointPath -ResolvedSnapshot $s02 -Configuration $c02
                $o02 = "$j02.next"
                Save-BridgePendingSnapshot -ResolvedSnapshot $s02 -CheckpointState @(
                    [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' },
                    [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' }
                ) -Configuration $c02
                [System.IO.File]::WriteAllText($o02, 'x')
                $origMoveFn02 = (Get-Command -Name Move-BridgeFileAtomic -CommandType Function).ScriptBlock
                try {
                    $script:W4LockedMovePaths = @($j02, $o02)
                    Set-Item -Path Function:script:Move-BridgeFileAtomic -Value {
                        param([string]$SourcePath, [string]$DestinationPath)
                        if ($script:W4LockedMovePaths -contains $DestinationPath) {
                            throw [System.IO.IOException]::new('Simulated locked journal slot')
                        }
                        [System.IO.File]::Move($SourcePath, $DestinationPath, $true)
                    }
                    Save-BridgePendingSnapshot -ResolvedSnapshot $s02 -CheckpointState @(
                        [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' },
                        [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Κλειστή' }
                    ) -Configuration $c02 -WarningAction SilentlyContinue
                } finally {
                    Set-Item -Path Function:script:Move-BridgeFileAtomic -Value $origMoveFn02
                    Remove-Variable -Name 'W4LockedMovePaths' -Scope Script -ErrorAction SilentlyContinue
                    Remove-Item -LiteralPath $o02 -Force -ErrorAction SilentlyContinue
                }
                $r02 = @(Resolve-BridgePreviousSnapshot -OutputFile $s02 -ResolvedSnapshot $s02 -Configuration $c02)
                $out['W402Poseidonia'] = ($r02 | Where-Object -FilterScript { $_.GefyraName -eq 'Ποσειδωνία' } | Select-Object -First 1).GefyraStatus

                $d03 = Join-Path -Path $BaseDir -ChildPath 'w4-03'
                $null = New-Item -ItemType Directory -Path $d03 -Force
                $c03 = New-BridgeConfiguration -LogDirectory (Join-Path -Path $d03 -ChildPath 'logs')
                $c03.Defaults.PendingCheckpointDirectory = Join-Path -Path $d03 -ChildPath 'p'
                $s03 = Join-Path -Path $d03 -ChildPath 's.json'
                [System.IO.File]::WriteAllText($s03, '[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"},{"GefyraName":"Ποσειδωνία","GefyraStatus":"Ανοιχτή"}]')
                $st03 = Get-BridgeSnapshotFileStamp -Path $s03
                $j03 = Get-BridgePendingCheckpointPath -ResolvedSnapshot $s03 -Configuration $c03
                $null = New-Item -ItemType Directory -Path (Split-Path -Path $j03 -Parent) -Force
                $o03 = "$j03.next"
                [System.IO.File]::WriteAllText($o03, "{`"Sequence`":100,`"Stamp`":`"$st03`",`"Data`":[{`"GefyraName`":`"Ισθμία`",`"GefyraStatus`":`"Κλειστή`"},{`"GefyraName`":`"Ποσειδωνία`",`"GefyraStatus`":`"Ανοιχτή`"}]}")
                $k03 = [System.IO.Path]::GetFullPath($s03)
                $script:PendingCheckpointBySnapshot[$k03] = @{
                    Stamp          = $st03
                    JournalStamp   = (Get-BridgeJournalFileStamp -Path $j03)
                    Sequence       = [long]100
                    UnreadableMeta = $null
                    Data           = @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' }, [PSCustomObject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = 'Ανοιχτή' })
                }
                [System.IO.File]::WriteAllText($j03, "{`"Sequence`":200,`"Stamp`":`"$st03`",`"Data`":[{`"GefyraName`":`"Ισθμία`",`"GefyraStatus`":`"Κλειστή`"},{`"GefyraName`":`"Ποσειδωνία`",`"GefyraStatus`":`"Κλειστή`"}]}")
                $r03 = @(Resolve-BridgePreviousSnapshot -OutputFile $s03 -ResolvedSnapshot $s03 -Configuration $c03)
                $out['W403Poseidonia'] = ($r03 | Where-Object -FilterScript { $_.GefyraName -eq 'Ποσειδωνία' } | Select-Object -First 1).GefyraStatus

                $d04 = Join-Path -Path $BaseDir -ChildPath 'w4-04'
                $null = New-Item -ItemType Directory -Path $d04 -Force
                $c04 = New-BridgeConfiguration -LogDirectory (Join-Path -Path $d04 -ChildPath 'logs')
                $c04.Defaults.PendingCheckpointDirectory = Join-Path -Path $d04 -ChildPath 'p'
                $s04 = Join-Path -Path $d04 -ChildPath 's.json'
                [System.IO.File]::WriteAllText($s04, '[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]')
                $origStampFn04 = (Get-Command -Name Get-BridgeSnapshotFileStamp -CommandType Function).ScriptBlock
                try {
                    $script:W4LockedStampPath = $s04
                    Set-Item -Path Function:script:Get-BridgeSnapshotFileStamp -Value {
                        param([string]$Path)
                        if ($Path -eq $script:W4LockedStampPath) {
                            throw [System.IO.IOException]::new('Simulated locked primary snapshot')
                        }
                        & $origStampFn04 -Path $Path
                    }.GetNewClosure()
                    Save-BridgePendingSnapshot -ResolvedSnapshot $s04 -CheckpointState @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' }) -Configuration $c04 -WarningAction SilentlyContinue
                } finally {
                    Set-Item -Path Function:script:Get-BridgeSnapshotFileStamp -Value $origStampFn04
                    Remove-Variable -Name 'W4LockedStampPath' -Scope Script -ErrorAction SilentlyContinue
                }
                [System.IO.File]::WriteAllText($s04, '[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"},{"GefyraName":"Ποσειδωνία","GefyraStatus":"Μόνιμα κλειστή"}]')
                $r04 = @(Resolve-BridgePreviousSnapshot -OutputFile $s04 -ResolvedSnapshot $s04 -Configuration $c04)
                $out['W404Count'] = $r04.Count
                $out['W404Evicted'] = -not $script:PendingCheckpointBySnapshot.ContainsKey([System.IO.Path]::GetFullPath($s04))

                $d05 = Join-Path -Path $BaseDir -ChildPath 'w4-05'
                $null = New-Item -ItemType Directory -Path $d05 -Force
                $j05 = Join-Path -Path $d05 -ChildPath 'j.pending.json'
                $o05 = "$j05.next"
                [System.IO.File]::WriteAllText($j05, '{}')
                [System.IO.File]::WriteAllText($o05, 'UNTRUSTED')
                $origAttrFn = (Get-Command -Name Get-BridgeFileAttribute -CommandType Function).ScriptBlock
                $origMoveFn05 = (Get-Command -Name Move-BridgeFileAtomic -CommandType Function).ScriptBlock
                try {
                    $script:W4TestUntrustedPath = $o05
                    $script:W4LockedMovePath05 = $j05
                    Set-Item -Path Function:script:Get-BridgeFileAttribute -Value {
                        param([string]$Path)
                        if ($Path -eq $script:W4TestUntrustedPath) { return [System.IO.FileAttributes]::ReparsePoint }
                        [System.IO.File]::GetAttributes($Path)
                    }
                    Set-Item -Path Function:script:Move-BridgeFileAtomic -Value {
                        param([string]$SourcePath, [string]$DestinationPath)
                        if ($DestinationPath -eq $script:W4LockedMovePath05) {
                            throw [System.IO.IOException]::new('Simulated locked primary journal')
                        }
                        [System.IO.File]::Move($SourcePath, $DestinationPath, $true)
                    }
                    Write-BridgePendingCheckpointFile -JournalPath $j05 -Stamp 'S1' -CheckpointState @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' }) -WarningAction SilentlyContinue
                } finally {
                    Set-Item -Path Function:script:Move-BridgeFileAtomic -Value $origMoveFn05
                    Set-Item -Path Function:script:Get-BridgeFileAttribute -Value $origAttrFn
                    Remove-Variable -Name 'W4TestUntrustedPath' -Scope Script -ErrorAction SilentlyContinue
                    Remove-Variable -Name 'W4LockedMovePath05' -Scope Script -ErrorAction SilentlyContinue
                }
                $out['W405OverflowKept'] = [System.IO.File]::Exists($o05)

                $d08 = Join-Path -Path $BaseDir -ChildPath 'w4-08'
                $null = New-Item -ItemType Directory -Path $d08 -Force
                $c08 = New-BridgeConfiguration -LogDirectory (Join-Path -Path $d08 -ChildPath 'logs')
                $c08.Defaults.PendingCheckpointDirectory = Join-Path -Path $d08 -ChildPath 'p'
                $s08 = Join-Path -Path $d08 -ChildPath 's.json'
                [System.IO.File]::WriteAllText($s08, '[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]')
                $ht08 = [ordered]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' }
                Save-BridgePendingSnapshot -ResolvedSnapshot $s08 -CheckpointState @($ht08) -Configuration $c08
                $ht08['GefyraStatus'] = 'MUTATED'
                $r08 = @(Resolve-BridgePreviousSnapshot -OutputFile $s08 -ResolvedSnapshot $s08 -Configuration $c08)
                $out['W408Status'] = $r08[0].GefyraStatus

                $expCopy = [System.Dynamic.ExpandoObject]::new()
                ([System.Collections.Generic.IDictionary[string, object]]$expCopy).Add('GefyraName', 'Ισθμία')
                ([System.Collections.Generic.IDictionary[string, object]]$expCopy).Add('Observation', 'drop-me')
                $clonedExp = Copy-BridgeStateRecord -Record $expCopy -ExcludeKey 'Observation'
                $out['ExpCopyHasName'] = $clonedExp['GefyraName']
                $out['ExpCopyDroppedObs'] = -not $clonedExp.Contains('Observation')

                $out['MissingMeta'] = Get-BridgeSnapshotFileMeta -Path (Join-Path -Path $BaseDir -ChildPath 'no-such-file.json')
                return $out
            }

            $res['W402Poseidonia'] | Should -BeExactly -ExpectedValue 'Κλειστή'
            $res['W403Poseidonia'] | Should -BeExactly -ExpectedValue 'Κλειστή'
            $res['W404Count'] | Should -Be -ExpectedValue 2
            $res['W404Evicted'] | Should -BeTrue
            $res['W405OverflowKept'] | Should -BeTrue
            $res['W408Status'] | Should -BeExactly -ExpectedValue 'Κλειστή'
            $res['ExpCopyHasName'] | Should -BeExactly -ExpectedValue 'Ισθμία'
            $res['ExpCopyDroppedObs'] | Should -BeTrue
            $res['MissingMeta'] | Should -BeExactly -ExpectedValue 'MISSING'
        }

        It -Name 'Fails fast on trailing-separator lock and snapshot paths, honors ConfirmPreference, and isolates WarningAction Stop during logging' -Test {
            $trailDir = Join-Path -Path $TestDrive -ChildPath 'w4-trail'
            $null = New-Item -ItemType Directory -Path $trailDir -Force
            $cfg = New-BridgeConfiguration -LogDirectory (Join-Path -Path $TestDrive -ChildPath 'w4-trail-logs')

            $res = InModuleScope -ModuleName BridgeWatcher -Parameters @{ TrailDir = "$trailDir$([System.IO.Path]::DirectorySeparatorChar)"; Cfg = $cfg; TestRoot = $TestDrive } -ScriptBlock {
                param($TrailDir, $Cfg, $TestRoot)
                $lockErr = ''
                try {
                    $null = Wait-BridgePathLock -Prefix 'W4Trail' -PathKey $TrailDir -TimeoutSeconds 0.2
                } catch {
                    $lockErr = $_.Exception.GetType().Name
                }

                $snapErr = ''
                try {
                    $null = Update-BridgeStatus -OutputFile $TrailDir -ApiKey 'k' -PoUserKey 'u' -PoApiKey 'p' -Configuration $Cfg -Confirm:$false
                } catch {
                    $snapErr = $_.Exception.GetType().Name
                }

                <#
                .SYNOPSIS
                Probes Resolve-BridgeConfirmPreference inside a test cmdlet context.

                .DESCRIPTION
                Invokes Resolve-BridgeConfirmPreference with the active PSCmdlet and supplied BoundMap for Wave-4 regression assertions.

                .PARAMETER BoundMap
                Simulated bound parameter dictionary forwarded to Resolve-BridgeConfirmPreference.
                #>
                function Invoke-W4ConfirmProbe {
                    [CmdletBinding()]
                    param(
                        [Parameter()][hashtable]$BoundMap = @{}
                    )
                    return (Resolve-BridgeConfirmPreference -Cmdlet $PSCmdlet -BoundParameters $BoundMap)
                }
                $cExplicitTrue = Invoke-W4ConfirmProbe -BoundMap @{ Confirm = $true }
                $cExplicitFalse = Invoke-W4ConfirmProbe -BoundMap @{ Confirm = $false }
                $origConfirmPref = $ConfirmPreference
                try {
                    $ConfirmPreference = 'Medium'
                    $cLocalStr = Invoke-W4ConfirmProbe -BoundMap @{}
                } finally {
                    $ConfirmPreference = $origConfirmPref
                }
                $cStringParse = & {
                    $ConfirmPreference = 'Low'
                    return (Invoke-W4ConfirmProbe -BoundMap @{})
                }

                $blkFile = Join-Path -Path $TestRoot -ChildPath 'w4-33-blk'
                [System.IO.File]::WriteAllText($blkFile, 'x')
                $cfgBlk = New-BridgeConfiguration -LogDirectory $blkFile
                $finallyErr = 'NONE'
                try {
                    $null = Invoke-BridgeStatusComparison -PreviousState @() -CurrentState @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $cfgBlk.Statuses.Open }) -Configuration $cfgBlk -WarningAction Stop
                } catch {
                    $finallyErr = $_.Exception.GetType().Name
                }

                $okLogDir = Join-Path -Path $TestRoot -ChildPath 'w4-33-ok'
                $null = New-Item -ItemType Directory -Path $okLogDir -Force
                $cfgOk = New-BridgeConfiguration -LogDirectory $okLogDir
                $origWp = $WarningPreference
                try {
                    $WarningPreference = 'Stop'
                    Write-BridgeLogSafe -Level 'Warning' -Stage 'Σφάλμα' -Message 'w4-warning-stop-disk' -Configuration $cfgOk
                } finally {
                    $WarningPreference = $origWp
                }
                $diskLogged = @(Get-ChildItem -LiteralPath $okLogDir -Filter '*.log').Count -gt 0

                return [PSCustomObject]@{
                    LockErr        = $lockErr
                    SnapErr        = $snapErr
                    ExplicitTrue   = [string]$cExplicitTrue
                    ExplicitFalse  = [string]$cExplicitFalse
                    LocalStr       = [string]$cLocalStr
                    StringParse    = [string]$cStringParse
                    FinallyErr     = $finallyErr
                    DiskLogged     = $diskLogged
                }
            }

            $res.LockErr | Should -BeExactly -ExpectedValue 'IOException'
            $res.SnapErr | Should -BeExactly -ExpectedValue 'IOException'
            $res.ExplicitTrue | Should -BeExactly -ExpectedValue 'Low'
            $res.ExplicitFalse | Should -BeExactly -ExpectedValue 'None'
            $res.LocalStr | Should -BeExactly -ExpectedValue 'Medium'
            $res.StringParse | Should -BeExactly -ExpectedValue 'Low'
            $res.FinallyErr | Should -BeExactly -ExpectedValue 'NONE'
            $res.DiskLogged | Should -BeTrue
        }
    }

    Context -Name 'HTTP Transport, BOM Encoding, HTML5 Parsing, and ReDoS Hardening' -Fixture {
        It -Name 'Handles empty byte[] responses, BOM charset precedence, bogus header fallback, commented meta, BOM/comment image sniffing, and safe disposal' -Test {
            if ($null -eq ('BwW4ThrowDisp' -as [type])) {
                Add-Type -TypeDefinition 'using System; public class BwW4ThrowDisp : IDisposable { public void Dispose() { throw new ObjectDisposedException("raw"); } } public class BwW4TrackDisp : IDisposable { public bool Disposed; public void Dispose() { Disposed = true; } }'
            }
            $res = InModuleScope -ModuleName BridgeWatcher -Parameters @{ TestRoot = $TestDrive } -ScriptBlock {
                param($TestRoot)
                [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance)
                $cp1253 = [System.Text.Encoding]::GetEncoding(1253)

                $emptyCharset = Get-BridgeHtmlCharsetName -Bytes ([byte[]]@())
                $emptyDecoded = ConvertFrom-BridgeHtmlByteBuffer -Bytes ([byte[]]@())

                $utf8BomBytes = [byte[]]([byte[]]@(0xEF, 0xBB, 0xBF) + [System.Text.Encoding]::UTF8.GetBytes('<meta charset="windows-1253"><h3>Ποσειδωνία</h3>'))
                $utf16LeBomBytes = [byte[]]([byte[]]@(0xFF, 0xFE) + [System.Text.Encoding]::Unicode.GetBytes('<h3>Ισθμία</h3>'))
                $utf16BeBomBytes = [byte[]]([byte[]]@(0xFE, 0xFF) + [System.Text.Encoding]::BigEndianUnicode.GetBytes('<h3>Ισθμία</h3>'))

                $bogusHdrBytes = $cp1253.GetBytes('<meta charset="windows-1253"><h3>Ισθμία</h3>')
                $bogusHdrResp = [PSCustomObject]@{ Headers = @{ 'Content-Type' = 'text/html; charset=bogus-xyz' } }
                $cmtMetaBytes = $cp1253.GetBytes('<!-- <meta charset="utf-8"> --><meta charset="windows-1253"><h3>Ισθμία</h3>')

                $bomImgErr = $false
                try { $null = ConvertTo-BridgeImageByteBuffer -Response ([PSCustomObject]@{ Headers = @{ 'Content-Type' = 'image/jpeg' }; Content = [byte[]]([byte[]]@(0xEF, 0xBB, 0xBF) + [System.Text.Encoding]::UTF8.GetBytes('<!DOCTYPE html><html>err</html>')) }) } catch { $bomImgErr = $true }
                $leImgErr = $false
                try { $null = ConvertTo-BridgeImageByteBuffer -Response ([PSCustomObject]@{ Headers = @{ 'Content-Type' = 'image/jpeg' }; Content = [byte[]]([byte[]]@(0xFF, 0xFE) + [System.Text.Encoding]::Unicode.GetBytes('<html>err</html>')) }) } catch { $leImgErr = $true }
                $beImgErr = $false
                try { $null = ConvertTo-BridgeImageByteBuffer -Response ([PSCustomObject]@{ Headers = @{ 'Content-Type' = 'image/jpeg' }; Content = [byte[]]([byte[]]@(0xFE, 0xFF) + [System.Text.Encoding]::BigEndianUnicode.GetBytes('<html>err</html>')) }) } catch { $beImgErr = $true }
                $bareBomOk = -not (Test-BridgeHtmlImagePayload -Bytes ([byte[]]@(0xEF, 0xBB, 0xBF)))
                $cmtImgErr = $false
                try { $null = ConvertTo-BridgeImageByteBuffer -Response ([PSCustomObject]@{ Headers = @{ 'Content-Type' = 'image/jpeg' }; Content = [System.Text.Encoding]::UTF8.GetBytes('<!-- waf --><!DOCTYPE html><html>err</html>') }) } catch { $cmtImgErr = $true }

                $trackDisp = [BwW4TrackDisp]::new()
                $dispThrew = $false
                try {
                    Close-BridgeWebResponse -Response ([PSCustomObject]@{ RawContentStream = [BwW4ThrowDisp]::new(); BaseResponse = $trackDisp })
                } catch {
                    $dispThrew = $true
                }

                $cfgPath = Join-Path -Path $TestRoot -ChildPath 'w4-baseimage.json'
                [System.IO.File]::WriteAllText($cfgPath, '{"Urls":{"BaseImage":"https://www.topvision.gr/dioriga?lang=el"}}')
                $cfgOverride = New-BridgeConfiguration -ConfigurationPath $cfgPath -LogDirectory (Join-Path -Path $TestRoot -ChildPath 'w4-cfg-logs')
                $resolvedImgUrl = (Get-BridgeStatusObject -Location 'isthmia' -Status $cfgOverride.Statuses.Open -Timestamp (Get-Date -Format o) -ImageSrc 'image-bridge-open-no-schedule.php' -Configuration $cfgOverride).ImageUrl

                $emptyUserInfoValid = Test-BridgeHttpsUrl -Url 'https://@example.com/dioriga'

                $cmJsonPath = Join-Path -Path $TestRoot -ChildPath 'w4-comment-arr.json'
                [System.IO.File]::WriteAllText($cmJsonPath, "// comment`n[{`"Defaults`":{`"IntervalSeconds`":10}}]")
                $origLeg = $env:IsLegacyPowerShell
                $cmRejected = $false
                try {
                    $env:IsLegacyPowerShell = 'true'
                    try {
                        $null = New-BridgeConfiguration -ConfigurationPath $cmJsonPath -LogDirectory (Join-Path -Path $TestRoot -ChildPath 'w4-cfg-logs')
                    } catch {
                        $cmRejected = $true
                    }
                } finally {
                    if ($null -eq $origLeg) { Remove-Item -Path Env:IsLegacyPowerShell -ErrorAction SilentlyContinue } else { $env:IsLegacyPowerShell = $origLeg }
                }

                return [PSCustomObject]@{
                    EmptyCharset       = $emptyCharset
                    EmptyDecoded       = $emptyDecoded
                    Utf8BomOk          = ((ConvertFrom-BridgeHtmlByteBuffer -Bytes $utf8BomBytes) -match 'Ποσειδωνία')
                    Utf16LeBomOk       = ((ConvertFrom-BridgeHtmlByteBuffer -Bytes $utf16LeBomBytes) -match 'Ισθμία')
                    Utf16BeBomOk       = ((ConvertFrom-BridgeHtmlByteBuffer -Bytes $utf16BeBomBytes) -match 'Ισθμία')
                    BogusHdrOk         = ((ConvertFrom-BridgeHtmlByteBuffer -Bytes $bogusHdrBytes -Response $bogusHdrResp) -match 'Ισθμία')
                    CmtMetaOk          = ((ConvertFrom-BridgeHtmlByteBuffer -Bytes $cmtMetaBytes) -match 'Ισθμία')
                    BomImgErr          = $bomImgErr
                    LeImgErr           = $leImgErr
                    BeImgErr           = $beImgErr
                    BareBomOk          = $bareBomOk
                    CmtImgErr          = $cmtImgErr
                    BaseDisposed       = $trackDisp.Disposed
                    DispThrew          = $dispThrew
                    ResolvedImgUrl     = $resolvedImgUrl
                    EmptyUserInfoValid = $emptyUserInfoValid
                    CommentArrRejected = $cmRejected
                }
            }

            $res.EmptyCharset | Should -BeExactly -ExpectedValue ''
            $res.EmptyDecoded | Should -BeExactly -ExpectedValue ''
            $res.Utf8BomOk | Should -BeTrue
            $res.Utf16LeBomOk | Should -BeTrue
            $res.Utf16BeBomOk | Should -BeTrue
            $res.BogusHdrOk | Should -BeTrue
            $res.CmtMetaOk | Should -BeTrue
            $res.BomImgErr | Should -BeTrue
            $res.LeImgErr | Should -BeTrue
            $res.BeImgErr | Should -BeTrue
            $res.BareBomOk | Should -BeTrue
            $res.CmtImgErr | Should -BeTrue
            $res.BaseDisposed | Should -BeTrue
            $res.DispThrew | Should -BeFalse
            $res.ResolvedImgUrl | Should -BeExactly -ExpectedValue 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php'
            $res.EmptyUserInfoValid | Should -BeFalse
            $res.CommentArrRejected | Should -BeTrue
        }

        It -Name 'Prevents ReDoS, quoted-attribute spoofing, notice-panel info.php shadowing, nested sub-panel truncation, entity/comment splitting, and slash or apostrophe img attributes' -Test {
            $cfg = New-BridgeConfiguration -LogDirectory (Join-Path -Path $TestDrive -ChildPath 'w4-html-logs')
            $res = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Cfg = $cfg } -ScriptBlock {
                param($Cfg)
                $redosPayload = '<div class="panel-primary"><h3>Ποσειδωνία</h3><img src="image-bridge-open-no-schedule.php"></div>' + ('<div ' * 4000)
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $redosImgs = @(Get-BridgeImage -Configuration $Cfg -HtmlContent $redosPayload -Location poseidonia)
                $sw.Stop()

                $spoofHtml = '<div class="panel panel-primary"><h3>Ποσειδωνία</h3><button data-content=''<img src="image-bridge-always-close.php">''>i</button><img src="image-bridge-open-no-schedule.php"><img src="info.php?1"></div><div class="panel panel-primary"><h3>Ισθμία</h3><img src="image-bridge-open-no-schedule.php"><img src="info.php?2"></div>'
                $spoofStatuses = @(Get-BridgeStatusFromHtml -Html $spoofHtml -Timestamp (Get-Date -Format o) -Configuration $Cfg)

                $noticeHtml = '<div class="panel panel-primary"><h3>Ανακοίνωση Ποσειδωνία</h3><img src="info.php?999"></div><div class="panel panel-primary"><h3>Ποσειδωνία</h3><img src="image-bridge-always-close.php?1"></div><div class="panel panel-primary"><h3>Ισθμία</h3><img src="image-bridge-open-no-schedule.php?2"></div>'
                $noticeStatuses = @(Get-BridgeStatusFromHtml -Html $noticeHtml -Timestamp (Get-Date -Format o) -Configuration $Cfg)

                $nestedHtml = '<div class="panel panel-primary"><div class="panel-heading"><h3>Ποσειδωνία</h3></div><div class="panel-body"><div class="panel panel-warning"><div class="panel-body">Notice</div></div><img src="image-bridge-open-no-schedule.php"></div></div>'
                $nestedImgs = @(Get-BridgeImage -Configuration $Cfg -HtmlContent $nestedHtml -Location poseidonia)

                $entityImgs = @(Get-BridgeImage -Configuration $Cfg -HtmlContent '<div class="panel panel-primary"><h3>Ποσειδων&#943;α</h3><img src="image-bridge-open-no-schedule.php"></div>' -Location poseidonia)
                $commentImgs = @(Get-BridgeImage -Configuration $Cfg -HtmlContent '<div class="panel panel-primary"><h3>Ποσει<!-- -->δωνία</h3><img src="image-bridge-open-no-schedule.php"></div>' -Location poseidonia)

                $slashImgs = @(Get-BridgeImage -Configuration $Cfg -HtmlContent '<div class="panel panel-primary"><h3>Ποσειδωνία</h3><img/src="image-bridge-open-no-schedule.php"></div>' -Location poseidonia)
                $aposImgs = @(Get-BridgeImage -Configuration $Cfg -HtmlContent '<div class="panel panel-primary"><h3>Ποσειδωνία</h3><img alt=don''t src="image-bridge-open-no-schedule.php"></div>' -Location poseidonia)

                return [PSCustomObject]@{
                    RedosMs       = $sw.ElapsedMilliseconds
                    RedosCount    = $redosImgs.Count
                    SpoofStatus   = $spoofStatuses[0].GefyraStatus
                    NoticeStatus  = $noticeStatuses[0].GefyraStatus
                    NestedCount   = $nestedImgs.Count
                    EntityCount   = $entityImgs.Count
                    CommentCount  = $commentImgs.Count
                    SlashCount    = $slashImgs.Count
                    AposCount     = $aposImgs.Count
                }
            }

            $res.RedosMs | Should -BeLessThan -ExpectedValue 500
            $res.RedosCount | Should -Be -ExpectedValue 1
            $res.SpoofStatus | Should -BeExactly -ExpectedValue $cfg.Statuses.Open
            $res.NoticeStatus | Should -BeExactly -ExpectedValue $cfg.Statuses.PermanentlyClosed
            $res.NestedCount | Should -Be -ExpectedValue 1
            $res.EntityCount | Should -Be -ExpectedValue 1
            $res.CommentCount | Should -Be -ExpectedValue 1
            $res.SlashCount | Should -Be -ExpectedValue 1
            $res.AposCount | Should -Be -ExpectedValue 1
        }
    }

    Context -Name 'OCR, Time, DST, and ISO-8601 Formatting Hardening' -Fixture {
        It -Name 'Fixes autumn DST fold multi-range UTC bounds, spring-forward filtering, 30-min DST zones, pre-fold ceiling, OCR connectors, array text, and ISO fractional formatting' -Test {
            $res = InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
                $cfg = New-BridgeConfiguration
                $cfg.Defaults.TimezoneIds = @('GTB Standard Time', 'Europe/Athens')
                $zone = [System.TimeZoneInfo]::FindSystemTimeZoneById('GTB Standard Time')

                $sameFoldRange = [PSCustomObject]@{ From = [datetime]::new(2026, 10, 25, 3, 10, 0); To = [datetime]::new(2026, 10, 25, 3, 40, 0) }
                $firstPassBound = ConvertTo-BridgeRangeUtcBound -Range $sameFoldRange -TimeZone $zone -NowUtc ([datetime]::new(2026, 10, 25, 0, 20, 0, [System.DateTimeKind]::Utc))
                $secondPassBound = ConvertTo-BridgeRangeUtcBound -Range $sameFoldRange -TimeZone $zone -NowUtc ([datetime]::new(2026, 10, 25, 0, 50, 0, [System.DateTimeKind]::Utc))

                Mock -CommandName Get-Date -MockWith { return [datetime]::new(2026, 10, 25, 0, 20, 0, [System.DateTimeKind]::Utc) }
                $r20 = ConvertFrom-BridgeOCRResult -Configuration $cfg -ApiResponse ([PSCustomObject]@{ responses = @([PSCustomObject]@{ textAnnotations = @([PSCustomObject]@{ description = '25/10/2026 03:15 - 25/10/2026 04:30 και 25/10/2026 03:30 - 25/10/2026 03:10' }) }) })

                Mock -CommandName Get-Date -MockWith { return [datetime]::new(2026, 10, 25, 0, 50, 0, [System.DateTimeKind]::Utc) }
                $r21 = ConvertFrom-BridgeOCRResult -Configuration $cfg -ApiResponse ([PSCustomObject]@{ responses = @([PSCustomObject]@{ textAnnotations = @([PSCustomObject]@{ description = '25/10/2026 03:25 - 25/10/2026 03:20 και 25/10/2026 03:10 - 25/10/2026 03:40' }) }) })

                $expWithZone = ConvertTo-BridgeTimeRange -Lines @('01/01/2020 08:00 - 01/01/2020 09:00 και 01/01/2020 14:00 - 01/01/2020 15:00')
                $remNoZone = ConvertTo-BridgeTimeRange -Lines @('15/01/2030 08:00 - 15/01/2030 09:00 και 15/01/2030 14:00 - 15/01/2030 15:00') -TimezoneIds @('NoSuch/Zone')

                Mock -CommandName Get-Date -MockWith { return [datetime]::new(2026, 3, 29, 0, 0, 0, [System.DateTimeKind]::Utc) }
                $r24 = ConvertFrom-BridgeOCRResult -Configuration $cfg -ApiResponse ([PSCustomObject]@{ responses = @([PSCustomObject]@{ textAnnotations = @([PSCustomObject]@{ description = '29/03/2026 03:30 έως 29/03/2026 04:00 και 29/03/2026 05:00 έως 29/03/2026 06:00' }) }) })

                $r22Proto = ConvertTo-BridgeTimeRange -Lines @('Ανακοίνωση 15/01/2030 08:00 - 123/2030 Από 15/01/2030 10:00 έως 15/01/2030 12:00')
                $r22List = ConvertTo-BridgeTimeRange -Lines @('Ανακοίνωση 15/01/2030 08:00 - 1. Γέφυρα 15/01/2030 10:00 έως 15/01/2030 12:00')
                $r22SpaceBad = ConvertTo-BridgeTimeRange -Lines @('Ανακοίνωση 15/01/2030 08:00 Από 15/01/2030 10:00 έως 15 01 2030 12:00')
                $r23Bullet = ConvertTo-BridgeTimeRange -Lines @("Ανακοίνωση 15/01/2030 08:00`n- 15/01/2030 10:00 έως 15/01/2030 12:00")
                $r25Footer = ConvertTo-BridgeTimeRange -Lines @('Ανακοίνωση 15/01/2030 08:00 Από 15/01/2030 10:00 έως την 15/01/2030 12:00 Εκτύπωση 15/01/2030 08:05')
                $r25Multi = ConvertTo-BridgeTimeRange -Lines @('15/01/2030 08:00 έως την 15/01/2030 09:00 και 15/01/2030 14:00 έως την 15/01/2030 15:00')

                $scalarNum = ConvertTo-BridgeOcrTextScalar -Value 42
                $arrJson = '{"responses":[{"textAnnotations":[{"description":["15/01/2030 10:00 - 15/01/2030 12:00",""]}]}]}' | ConvertFrom-Json
                $r27 = ConvertFrom-BridgeOCRResult -Configuration $cfg -ApiResponse $arrJson

                Mock -CommandName Get-Date -MockWith { return [datetime]::new(2026, 10, 25, 0, 5, 0, [System.DateTimeKind]::Utc) }
                $r28 = ConvertFrom-BridgeOCRResult -Configuration $cfg -ApiResponse ([PSCustomObject]@{ responses = @([PSCustomObject]@{ textAnnotations = @([PSCustomObject]@{ description = '25/10/2026 02:30:00 - 25/10/2026 02:59:30' }) }) })
                $r28Passed = (Test-BridgeTimestampPassed -TimestampText $r28.To -Configuration $cfg -ReferenceTimestamp '2026-10-25T00:59:00Z').Passed

                $cfgLh = New-BridgeConfiguration
                $cfgLh.Defaults.TimezoneIds = @('Lord Howe Standard Time')
                $r29 = ConvertFrom-BridgeOCRResult -Configuration $cfgLh -ApiResponse ([PSCustomObject]@{ responses = @([PSCustomObject]@{ textAnnotations = @([PSCustomObject]@{ description = '04/10/2026 02:10 - 04/10/2026 02:45' }) }) }) -WarningAction SilentlyContinue

                return [PSCustomObject]@{
                    FirstPassHour   = $firstPassBound.FromUtc.Hour
                    SecondPassHour  = $secondPassBound.FromUtc.Hour
                    R20State        = $r20.ScheduleState
                    R20From         = $r20.From
                    R21State        = $r21.ScheduleState
                    R21ClosedFor    = $r21.ClosedFor
                    ExpHasUtc       = ($null -ne $expWithZone.ToUtc)
                    RemNoZoneUtc    = ($null -eq $remNoZone.FromUtc)
                    R24From         = $r24.From
                    R22ProtoOk      = ($null -ne $r22Proto -and $r22Proto.From.Hour -eq 10)
                    R22ListOk       = ($null -ne $r22List -and $r22List.From.Hour -eq 10)
                    R22SpaceNull    = ($null -eq $r22SpaceBad)
                    R23FromTo       = "$($r23Bullet.From.Hour)->$($r23Bullet.To.Hour)"
                    R25FooterTo     = $r25Footer.To.Hour
                    R25MultiFrom    = $r25Multi.From.Hour
                    ScalarNum       = $scalarNum
                    R27NotNull      = ($null -ne $r27)
                    R28To           = $r28.To
                    R28Passed       = $r28Passed
                    R29NotNull      = ($null -ne $r29)
                }
            }

            $res.FirstPassHour | Should -Be -ExpectedValue 0
            $res.SecondPassHour | Should -Be -ExpectedValue 1
            $res.R20State | Should -BeExactly -ExpectedValue 'Active'
            $res.R20From | Should -BeLike -ExpectedValue '*03:15*'
            $res.R21State | Should -BeExactly -ExpectedValue 'Active'
            $res.R21ClosedFor | Should -Match -RegularExpression '1 ώρα'
            $res.ExpHasUtc | Should -BeTrue
            $res.RemNoZoneUtc | Should -BeTrue
            $res.R24From | Should -BeLike -ExpectedValue '*05:00*'
            $res.R22ProtoOk | Should -BeTrue
            $res.R22ListOk | Should -BeTrue
            $res.R22SpaceNull | Should -BeTrue
            $res.R23FromTo | Should -BeExactly -ExpectedValue '10->12'
            $res.R25FooterTo | Should -Be -ExpectedValue 12
            $res.R25MultiFrom | Should -Be -ExpectedValue 8
            $res.ScalarNum | Should -BeExactly -ExpectedValue '42'
            $res.R27NotNull | Should -BeTrue
            $res.R28To | Should -BeExactly -ExpectedValue '25/10/2026 02:59'
            $res.R28Passed | Should -BeTrue
            $res.R29NotNull | Should -BeTrue

            $fmtMs = @([PSCustomObject]@{ PSTypeName = 'Bridge.Status'; GefyraName = 'MS'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2026-04-02T10:30:45.123Z' }) | Format-Table | Out-String -Width 120
            $fmtNs = @([PSCustomObject]@{ PSTypeName = 'Bridge.Status'; GefyraName = 'NS'; GefyraStatus = 'Ανοιχτή'; Timestamp = '2026-04-02T10:30:45.123456789+03:00' }) | Format-Table | Out-String -Width 120
            $fmtMs | Should -Match -RegularExpression '2026-04-02 10:30'
            $fmtNs | Should -Match -RegularExpression '2026-04-02 10:30'
        }
    }

    Context -Name 'State Machine, Monitor Scope, Dictionary Compatibility, and Cache Bounds' -Fixture {
        It -Name 'Normalizes CurrentState, resets Observation on unmapped deferral, supports ExpandoObject and SortedList across helpers, and caps BridgeComparisonTzCache' -Test {
            $cfg = New-BridgeConfiguration -LogDirectory (Join-Path -Path $TestDrive -ChildPath 'w4-state-logs')
            $res = InModuleScope -ModuleName BridgeWatcher -Parameters @{ Cfg = $cfg } -ScriptBlock {
                param($Cfg)

                $p30 = @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Cfg.Statuses.ClosedWithSchedule; ImageUrl = 'https://www.topvision.gr/dioriga/s.php'; ImageHash = 'H1'; To = '31/12/2099 12:00' })
                $c30 = @(
                    [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Cfg.Statuses.Open; ImageUrl = 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php' },
                    [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Cfg.Statuses.ClosedForMaintenance; ImageUrl = 'https://www.topvision.gr/dioriga/m.php' }
                )
                $def30 = @{}
                $ev30 = @(Invoke-BridgeStatusComparison -PreviousState $p30 -CurrentState $c30 -Configuration $Cfg -DeferredOpenings $def30)

                $coldCur = @(
                    [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Cfg.Statuses.ClosedForMaintenance; ImageUrl = 'https://www.topvision.gr/dioriga/a.php' },
                    [PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Cfg.Statuses.ClosedForMaintenance; ImageUrl = 'https://www.topvision.gr/dioriga/b.php' }
                )
                $ev34 = @(Invoke-BridgeStatusComparison -PreviousState @() -CurrentState $coldCur -Configuration $Cfg)

                $dupActionable = Test-BridgeChangeIsActionable -Change ([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Cfg.Statuses.Open; SideIndicator = '==' }) -PreviousStateArray @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Cfg.Statuses.Open }) -CurrentStateArray @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Cfg.Statuses.Open }) -Configuration $Cfg
                $dupDiffEvt = ConvertTo-BridgeComparisonDiffEvent -Change ([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Cfg.Statuses.ClosedForMaintenance; SideIndicator = '=>'; SourceRecord = $coldCur[0] }) -PreviousStateArray @() -CurrentStateArray $coldCur -HandlerMap @{ "$($Cfg.Statuses.ClosedForMaintenance)|=>" = 'Closed' } -Configuration $Cfg -DeferredOpenings @{}

                $p31 = @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $Cfg.Statuses.ClosedWithSchedule; To = '01/01/2020 12:00'; Observation = [PSCustomObject]@{ Status = $Cfg.Statuses.Open; ConsecutiveOpenCount = 1; ReopeningConfirmed = $false } })
                $c31 = @([PSCustomObject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Προσωρινή βλάβη' })
                $d31 = @{}
                $null = Invoke-BridgeStatusComparison -PreviousState $p31 -CurrentState $c31 -Configuration $Cfg -DeferredOpenings $d31
                $sc31 = @(Resolve-BridgeDeferredSnapshot -CurrentState $c31 -DeferredOpenings $d31 -Configuration $Cfg)
                $obsAfterUnmapped = Get-BridgeSafeObservationCount -Record $sc31[0]

                $exp = [System.Dynamic.ExpandoObject]::new()
                ([System.Collections.Generic.IDictionary[string, object]]$exp).Add('GefyraName', 'Ισθμία')
                ([System.Collections.Generic.IDictionary[string, object]]$exp).Add('GefyraStatus', 'Ανοιχτή')
                ([System.Collections.Generic.IDictionary[string, object]]$exp).Add('ImageHash', 'H1')
                ([System.Collections.Generic.IDictionary[string, object]]$exp).Add('From', '01/01/2026 10:00')
                Set-BridgeEntryProperty -Entry $exp -PropertyName 'MinimumTo' -Value '01/01/2026 12:00'
                Copy-BridgePropertyIfEmpty -Target $exp -PropertyName 'To' -Value '01/01/2026 14:00'
                $expNull = [System.Dynamic.ExpandoObject]::new()
                ([System.Collections.Generic.IDictionary[string, object]]$expNull).Add('GefyraStatus', $null)
                $expEmpty = [System.Dynamic.ExpandoObject]::new()
                $psNoStatus = [PSCustomObject]@{ GefyraName = 'Ισθμία' }

                $sl = [System.Collections.SortedList]::new()
                $sl.Add(1, 'one')
                $csDict = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
                $csDict.Add('ImageHash', 'H2')

                foreach ($tzId in ([System.TimeZoneInfo]::GetSystemTimeZones() | Select-Object -First 70 -ExpandProperty Id)) {
                    $null = Test-BridgeTimestampPassed -TimestampText '01/01/2026 12:00' -Configuration ([PSCustomObject]@{ Defaults = [PSCustomObject]@{ TimezoneIds = @($tzId) } })
                }

                return [PSCustomObject]@{
                    Ev30Count          = $ev30.Count
                    Def30Count         = $def30.Count
                    Ev34Count          = $ev34.Count
                    DupActionable      = $dupActionable
                    DupDiffCount       = $dupDiffEvt.StateInfo.Count
                    CustomPreserved    = $sc31[0].GefyraStatus
                    ObsAfterUnmapped   = $obsAfterUnmapped
                    ExpHasExact        = (Test-BridgeRecordHasProperty -InputObject $exp -PropertyName 'ImageHash')
                    ExpHasCase         = (Test-BridgeRecordHasProperty -InputObject $exp -PropertyName 'imagehash')
                    ExpHasMiss         = (Test-BridgeRecordHasProperty -InputObject $exp -PropertyName 'NoSuch')
                    SortedHasProp      = (Test-BridgeRecordHasProperty -InputObject $sl -PropertyName 'ImageHash')
                    CsDictHasCase      = (Test-BridgeRecordHasProperty -InputObject $csDict -PropertyName 'imagehash')
                    ExpOcrFrom         = (Get-BridgeOcrFieldMap -InputObject $exp)['From']
                    ExpToSet           = (Get-BridgeOptionalProperty -InputObject $exp -PropertyName 'To')
                    ExpTargetStatus    = (Get-BridgeChangeTargetStatus -Record $exp)
                    ExpNullStatus      = (Get-BridgeChangeTargetStatus -Record $expNull)
                    ExpEmptyStatus     = (Get-BridgeChangeTargetStatus -Record $expEmpty)
                    PsNoStatus         = (Get-BridgeChangeTargetStatus -Record $psNoStatus)
                    SelectSingleExpCnt = (Select-BridgeRecordForChange -Records $exp -TargetName 'Ισθμία' -TargetStatus 'Ανοιχτή').Count
                    NonNullNullCount   = (Get-BridgeNonNullRecordList -Items $null).Count
                    NonNullExpCount    = (Get-BridgeNonNullRecordList -Items $exp).Count
                    TzCacheCount       = $script:BridgeComparisonTzCache.Count
                }
            }

            $res.Ev30Count | Should -Be -ExpectedValue 1
            $res.Def30Count | Should -Be -ExpectedValue 0
            $res.Ev34Count | Should -Be -ExpectedValue 1
            $res.DupActionable | Should -BeFalse
            $res.DupDiffCount | Should -Be -ExpectedValue 1
            $res.CustomPreserved | Should -BeExactly -ExpectedValue $cfg.Statuses.ClosedWithSchedule
            $res.ObsAfterUnmapped | Should -Be -ExpectedValue 0
            $res.ExpHasExact | Should -BeTrue
            $res.ExpHasCase | Should -BeTrue
            $res.ExpHasMiss | Should -BeFalse
            $res.SortedHasProp | Should -BeFalse
            $res.CsDictHasCase | Should -BeTrue
            $res.ExpOcrFrom | Should -BeExactly -ExpectedValue '01/01/2026 10:00'
            $res.ExpToSet | Should -BeExactly -ExpectedValue '01/01/2026 14:00'
            $res.ExpTargetStatus | Should -BeExactly -ExpectedValue 'Ανοιχτή'
            $res.ExpNullStatus | Should -BeExactly -ExpectedValue ''
            $res.ExpEmptyStatus | Should -BeExactly -ExpectedValue ''
            $res.PsNoStatus | Should -BeExactly -ExpectedValue ''
            $res.SelectSingleExpCnt | Should -Be -ExpectedValue 1
            $res.NonNullNullCount | Should -Be -ExpectedValue 0
            $res.NonNullExpCount | Should -Be -ExpectedValue 1
            $res.TzCacheCount | Should -BeLessOrEqual -ExpectedValue 64
        }

        It -Name 'Avoids shadowing caller preferences, tolerates ReadOnly ErrorActionPreference, cleans unset LASTEXITCODE, and catches earlier failing native commands' -Test {
            $cfg = New-BridgeConfiguration -LogDirectory (Join-Path -Path $TestDrive -ChildPath 'w4-mon-logs')
            $outFile = Join-Path -Path $TestDrive -ChildPath 'w4-mon.json'
            $origGlobalNative = $global:PSNativeCommandUseErrorActionPreference
            $origLastExit = Get-Variable -Name 'LASTEXITCODE' -Scope Global -ErrorAction SilentlyContinue
            try {
                Remove-Variable -Name 'LASTEXITCODE' -Scope Global -ErrorAction SilentlyContinue
                $seesGlobalUpdate = & {
                    param($c, $o)
                    $global:PSNativeCommandUseErrorActionPreference = $false
                    $null = Get-BridgeStatusMonitor -Configuration $c -OutputFile $o -MaxIterations 1 -IntervalSeconds 1 -Action { param($s) $null = $s; 'ok' }
                    $global:PSNativeCommandUseErrorActionPreference = $true
                    return [bool]$PSNativeCommandUseErrorActionPreference
                } $cfg $outFile
                $seesGlobalUpdate | Should -BeTrue

                $roResult = & {
                    param($c, $o)
                    Set-Variable -Name ErrorActionPreference -Value Continue -Option ReadOnly -Scope Local
                    $null = Get-BridgeStatusMonitor -Configuration $c -OutputFile $o -MaxIterations 1 -IntervalSeconds 1 -Action { param($s) $null = $s; 'ok' }
                    return 'OK'
                } $cfg $outFile
                $roResult | Should -BeExactly -ExpectedValue 'OK'

                if ($IsWindows) {
                    $threwNative = $false
                    try {
                        $null = Get-BridgeStatusMonitor -Configuration $cfg -OutputFile $outFile -MaxIterations 1 -IntervalSeconds 1 -Action {
                            param($s)
                            $null = $s
                            $PSNativeCommandUseErrorActionPreference = $false
                            & cmd /c 'echo w4-fail 1>&2 & exit /b 1'
                            & cmd /c 'exit /b 0'
                            'should-not-succeed'
                        }
                    } catch {
                        $threwNative = $true
                    }
                    $threwNative | Should -BeTrue
                }
            } finally {
                $global:PSNativeCommandUseErrorActionPreference = $origGlobalNative
                if ($null -ne $origLastExit) {
                    $global:LASTEXITCODE = $origLastExit.Value
                } else {
                    Remove-Variable -Name 'LASTEXITCODE' -Scope Global -ErrorAction SilentlyContinue
                }
            }
        }
    }
}
