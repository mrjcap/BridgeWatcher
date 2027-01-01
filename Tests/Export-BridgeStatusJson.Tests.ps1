Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

InModuleScope -ModuleName BridgeWatcher -ScriptBlock {
Describe -Name 'Δοκιμές Export-BridgeStatusJson' -Fixture {

    BeforeAll -Scriptblock {
        $script:Config = New-BridgeConfiguration
    }

    Context -Name 'Όταν συμβαίνει σφάλμα κατά την αποθήκευση JSON' -Fixture {

        It -Name 'Επιστρέφει BridgeResult με σφάλμα και γράφει το κατάλληλο μήνυμα' -Test {


            Mock -CommandName Test-Path -MockWith { $true }

            Mock -CommandName New-Item -MockWith { }


            Mock -CommandName ConvertTo-Json -MockWith { throw 'Fake error during file write' }

            Mock -CommandName Move-Item -MockWith {}


            Mock -CommandName Write-BridgeLog -MockWith {}



            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{Bridge = 'Test' }) -Path (Join-Path -Path $TestDrive -ChildPath 'valid/path/file.json')



            $result | Should -Not -BeNullOrEmpty

            $result.Success | Should -Be -ExpectedValue $false

            $result.ErrorMessage | Should -Match -RegularExpression 'Fake error during file write'

            $result.ErrorCode | Should -Be -ExpectedValue 'JSON_EXPORT_FAILURE'




            Should -Invoke -CommandName Write-BridgeLog -Times 1 -Exactly -Scope It

        }

        It -Name 'Διαγράφει το προσωρινό αρχείο .tmp όταν το Move-Item αποτυγχάνει' -Test {
            $targetPath = Join-Path -Path $TestDrive -ChildPath 'atomic-fail.json'
            $null = New-Item -ItemType Directory -Path $targetPath -Force
            Mock -CommandName Write-BridgeLog -MockWith {}

            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ Bridge = 'Test' }) -Path $targetPath
            $result.Success | Should -Be -ExpectedValue $false
            $result.ErrorCode | Should -Be -ExpectedValue 'JSON_EXPORT_FAILURE'

            $leftoverTmp = Get-ChildItem -Path $TestDrive -Filter 'atomic-fail.json.*.tmp'
            $leftoverTmp | Should -BeNullOrEmpty
        }

        It -Name 'Δεν αντικαθιστά το υπάρχον snapshot όταν η εγγραφή temp αποτυγχάνει με non-terminating σφάλμα' -Test {
            $targetPath = Join-Path -Path $TestDrive -ChildPath 'preserve-good-state.json'
            $originalJson = '[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]'
            Microsoft.PowerShell.Management\Set-Content -Path $targetPath -Value $originalJson -Encoding UTF8 -Force

            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Write-BridgeTempFile -MockWith {
                param([string]$Path)
                [System.IO.File]::WriteAllText($Path, '{"corrupt":')
                Write-Error -Message 'Simulated non-terminating disk quota error'
            }

            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' }) -Path $targetPath -ErrorAction Continue
            $result.Success | Should -Be -ExpectedValue $false
            $result.ErrorCode | Should -Be -ExpectedValue 'JSON_EXPORT_FAILURE'
            (Get-Content -Path $targetPath -Raw).Trim() | Should -Be -ExpectedValue $originalJson

            $leftoverTmp = Get-ChildItem -Path $TestDrive -Filter 'preserve-good-state.json.*.tmp'
            $leftoverTmp | Should -BeNullOrEmpty
        }

    }



    Context -Name 'Όταν η αποθήκευση JSON είναι επιτυχής' -Fixture {

        It -Name 'Επιστρέφει BridgeResult με επιτυχία' -Test {
            $targetPath = Join-Path -Path $TestDrive -ChildPath 'valid-export.json'
            Mock -CommandName Write-BridgeLog -MockWith {}

            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{Bridge = 'Test' }) -Path $targetPath

            $result | Should -Not -BeNullOrEmpty
            $result.Success | Should -Be -ExpectedValue $true
            $result.Data.ExportedPath | Should -Be -ExpectedValue $targetPath
            $result.Data.RecordCount | Should -Be -ExpectedValue 1

            Should -Invoke -CommandName Write-BridgeLog -Times 1 -Exactly -Scope It
        }

        It -Name 'Πρέπει να καταγράψει επιτυχές μήνυμα (Write-BridgeLog)' -Test {

            Mock -CommandName Test-Path -MockWith { $true }

            Mock -CommandName New-Item -MockWith { }

            Mock -CommandName Write-BridgeTempFile -MockWith {}

            Mock -CommandName Move-Item -MockWith {}

            Mock -CommandName Write-BridgeLog -MockWith {}

            Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{Bridge = 'Test' }) -Path (Join-Path -Path $TestDrive -ChildPath 'valid/path/file.json')


            Should -Invoke -CommandName Write-BridgeLog -Times 1 -Exactly -Scope It

        }

        It -Name 'Reports accurate RecordCount across array parameter, pipeline, dictionary, and string inputs (<Case>)' -TestCases @(
            @{ Case = 'two-element array parameter'; UsePipeline = $false; Payload = @([pscustomobject]@{ GefyraName = 'A' }, [pscustomobject]@{ GefyraName = 'B' }); ExpectedCount = 2 }
            @{ Case = 'two-element pipeline input'; UsePipeline = $true; Payload = @([pscustomobject]@{ GefyraName = 'A' }, [pscustomobject]@{ GefyraName = 'B' }); ExpectedCount = 2 }
            @{ Case = 'single dictionary input'; UsePipeline = $false; Payload = @{ GefyraName = 'A'; GefyraStatus = 'Open' }; ExpectedCount = 1 }
            @{ Case = 'single string input'; UsePipeline = $false; Payload = 'plain-record'; ExpectedCount = 1 }
        ) -Test {
            param([string]$Case, [bool]$UsePipeline, [object]$Payload, [int]$ExpectedCount)
            $null = $Case
            $targetPath = Join-Path -Path $TestDrive -ChildPath "record-count-$([guid]::NewGuid().ToString('N')).json"
            Mock -CommandName Write-BridgeLog -MockWith {}

            $result = if ($UsePipeline) {
                $Payload | Export-BridgeStatusJson -Configuration $script:Config -Path $targetPath -Confirm:$false
            } else {
                Export-BridgeStatusJson -Configuration $script:Config -Data $Payload -Path $targetPath -Confirm:$false
            }

            $result.Success | Should -BeTrue
            $result.Data.RecordCount | Should -Be -ExpectedValue $ExpectedCount
        }

    }

    Context -Name 'Έλεγχος Validation παραμέτρων' -Fixture { It -Name 'Δέχεται κενό array όταν το Data είναι κενό' -Test {

            Mock -CommandName Test-Path -MockWith { $true }

            Mock -CommandName New-Item -MockWith { }

            Mock -CommandName ConvertTo-Json -MockWith { '[]' }



            Mock -CommandName Move-Item -MockWith {}

            Mock -CommandName Write-BridgeLog -MockWith { }



            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @() -Path (Join-Path -Path $TestDrive -ChildPath 'out.json')

            $result | Should -Not -BeNullOrEmpty

            $result.Success | Should -Be -ExpectedValue $true

            $result.Data.RecordCount | Should -Be -ExpectedValue 0

        }



        It -Name 'Πετάει validation σφάλμα όταν το Path είναι κενό' -Test {

            { Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ gefyra = 'Ισθμία' }) -Path '' } | Should -Throw

        }



        It -Name 'Επιστρέφει BridgeResult με σφάλμα όταν αποτυγχάνει η εγγραφή JSON' -Test {

            Mock -CommandName ConvertTo-Json -MockWith { throw 'Ο φάκελος προορισμού δεν υπάρχει' }

            Mock -CommandName Write-BridgeLog



            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ gefyra = 'Ισθμία' }) -Path (Join-Path -Path $TestDrive -ChildPath 'fake.json') -Verbose



            $result | Should -Not -BeNullOrEmpty

            $result.Success | Should -Be -ExpectedValue $false

            $result.ErrorMessage | Should -Match -RegularExpression 'Ο φάκελος προορισμού δεν υπάρχει'

            $result.ErrorCode | Should -Be -ExpectedValue 'JSON_EXPORT_FAILURE'

        }

    }

    Context -Name 'Configuration Coverage Δοκιμές' -Fixture {

        It -Name 'Καλύπτει Configuration.DefaultJsonDepth path' -Test {

            Mock -CommandName Test-Path -MockWith { $true }

            Mock -CommandName New-Item -MockWith { }



            Mock -CommandName Move-Item -MockWith {}

            Mock -CommandName ConvertTo-Json -MockWith { '{"test": "data"}' }
            Mock -CommandName Write-BridgeLog -MockWith {}

            $config = New-BridgeConfiguration

            $config.Defaults.JsonDepth = 8



            Export-BridgeStatusJson -Data @([pscustomobject]@{Test = 'Data' }) -Path (Join-Path -Path $TestDrive -ChildPath 'test.json') -Configuration $config



            Should -Invoke -CommandName ConvertTo-Json -ParameterFilter { $Depth -eq 8 } -Times 1

        }

        It -Name 'Καλύπτει απουσία Configuration.DefaultJsonDepth (fallback σε 10)' -Test {
            Mock -CommandName Test-Path -MockWith { $true }
            Mock -CommandName New-Item -MockWith { }
            Mock -CommandName Move-Item -MockWith {}
            Mock -CommandName ConvertTo-Json -MockWith { '{"test": "data"}' }
            Mock -CommandName Write-BridgeLog -MockWith {}

            $config = New-BridgeConfiguration
            $config.Defaults = [PSCustomObject]@{ }

            Export-BridgeStatusJson -Data @([pscustomobject]@{Test = 'Data' }) -Path (Join-Path -Path $TestDrive -ChildPath 'test.json') -Configuration $config

            Should -Invoke -CommandName ConvertTo-Json -ParameterFilter { $Depth -eq 10 } -Times 1
        }

        It -Name 'Καλύπτει Configuration.ExportMessages.Success path' -Test {

            Mock -CommandName Test-Path -MockWith { $true }

            Mock -CommandName New-Item -MockWith { }



            Mock -CommandName Move-Item -MockWith {}

            Mock -CommandName Write-BridgeLog -MockWith {}



            $config = New-BridgeConfiguration

            $config.ExportMessages.Success = 'Custom success message'



            Export-BridgeStatusJson -Data @([pscustomobject]@{Test = 'Data' }) -Path (Join-Path -Path $TestDrive -ChildPath 'test.json') -Configuration $config



            Should -Invoke -CommandName Write-BridgeLog -ParameterFilter { $Message -like 'Custom success message*' } -Times 1

        }

        It -Name 'Καλύπτει Configuration.ExportMessages.Failed σε σφάλμα' -Test {

            Mock -CommandName Test-Path -MockWith { $true }

            Mock -CommandName New-Item -MockWith { }

            Mock -CommandName ConvertTo-Json -MockWith { throw 'Test error' }

            Mock -CommandName Move-Item -MockWith {}

            Mock -CommandName Write-BridgeLog -MockWith {}



            $config = New-BridgeConfiguration

            $config.ExportMessages.Failed = 'Custom failed message'



            $result = Export-BridgeStatusJson -Data @([pscustomobject]@{Test = 'Data' }) -Path (Join-Path -Path $TestDrive -ChildPath 'test.json') -Configuration $config



            $result.Success | Should -Be -ExpectedValue $false

            $result.ErrorMessage | Should -Match -RegularExpression 'Custom failed message'



            Should -Invoke -CommandName Write-BridgeLog -ParameterFilter { $Message -like 'Custom failed message*' } -Times 1

        }

        It -Name 'Καλύπτει Configuration.ExportMessages.DirectoryNotExists' -Test {
            $config = New-BridgeConfiguration
            $config.ExportMessages.DirectoryNotExists = 'Custom directory not exists'

            Mock -CommandName Test-Path -MockWith { $false } -ParameterFilter { $Path -notmatch 'config.json' }
            Mock -CommandName Split-Path -MockWith { 'invalid/path' } -ParameterFilter { $Path -like '*test.json*' }
            Mock -CommandName New-Item -MockWith { throw 'Custom directory not exists' }
            Mock -CommandName Write-BridgeLog -MockWith {}



            $result = Export-BridgeStatusJson -Data @([pscustomobject]@{Test = 'Data' }) -Path (Join-Path -Path $TestDrive -ChildPath 'invalid/path/test.json') -Configuration $config



            $result.Success | Should -Be -ExpectedValue $false

            $result.ErrorMessage | Should -Match -RegularExpression 'Custom directory not exists'



            Should -Invoke -CommandName Write-BridgeLog -ParameterFilter { $Message -like 'Custom directory not exists*' } -Times 1

        }

        It -Name 'Καλύπτει Configuration.LoggingConfig paths' -Test {

            Mock -CommandName Test-Path -MockWith { $true }

            Mock -CommandName New-Item -MockWith { }



            Mock -CommandName Move-Item -MockWith {}

            Mock -CommandName Write-BridgeLog -MockWith {}



            $config = New-BridgeConfiguration




            Export-BridgeStatusJson -Data @([pscustomobject]@{Test = 'Data' }) -Path (Join-Path -Path $TestDrive -ChildPath 'test.json') -Configuration $config



            Should -Invoke -CommandName Write-BridgeLog -ParameterFilter { $Stage -eq 'Ανάλυση' } -Times 1

        }

    }

    Context -Name 'Log Write Failure Isolation' -Fixture {
        It -Name 'Returns Success = $true and warns when the post-save success log fails' -Test {
            $targetPath = Join-Path -Path $TestDrive -ChildPath 'post-save-log-fail.json'
            Mock -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Disk full for log') }
            Mock -CommandName Write-Warning -MockWith {}

            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ GefyraName = 'Ισθμία' }) -Path $targetPath -Confirm:$false

            $result.Success | Should -BeTrue
            Test-Path -LiteralPath $targetPath | Should -BeTrue
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Disk full for log*' }
        }

        It -Name 'Returns structured DIRECTORY_NOT_EXISTS result when both directory creation and error logging fail' -Test {
            Mock -CommandName New-Item -MockWith { throw [System.IO.IOException]::new('Cannot create directory') }
            Mock -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Disk full for log') }
            Mock -CommandName Write-Warning -MockWith {}

            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ GefyraName = 'Ισθμία' }) -Path (Join-Path -Path $TestDrive -ChildPath 'bad-parent/out.json') -Confirm:$false

            $result.Success | Should -BeFalse
            $result.ErrorCode | Should -BeExactly -ExpectedValue 'DIRECTORY_NOT_EXISTS'
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Disk full for log*' }
        }

        It -Name 'Returns structured JSON_EXPORT_FAILURE result when both JSON write and error logging fail' -Test {
            $targetPath = Join-Path -Path $TestDrive -ChildPath 'write-and-log-fail.json'
            Mock -CommandName Write-BridgeTempFile -MockWith { throw [System.IO.IOException]::new('Target locked') }
            Mock -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Disk full for log') }
            Mock -CommandName Write-Warning -MockWith {}

            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ GefyraName = 'Ισθμία' }) -Path $targetPath -Confirm:$false

            $result.Success | Should -BeFalse
            $result.ErrorCode | Should -BeExactly -ExpectedValue 'JSON_EXPORT_FAILURE'
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Disk full for log*' }
        }

        It -Name 'Preserves the existing snapshot file when atomic replacement fails' -Test {
            $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $caseDir -Force
            $snapshotPath = Join-Path -Path $caseDir -ChildPath 'status.json'
            Set-Content -LiteralPath $snapshotPath -Value '[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]' -Encoding utf8
            Mock -CommandName Write-BridgeTempFile -MockWith {}
            Mock -CommandName Write-BridgeLog -MockWith {}

            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' }) -Path $snapshotPath -Confirm:$false

            $result.Success | Should -BeFalse
            $result.ErrorCode | Should -BeExactly -ExpectedValue 'JSON_EXPORT_FAILURE'
            Test-Path -LiteralPath $snapshotPath | Should -BeTrue
            (Get-Content -LiteralPath $snapshotPath -Raw -Encoding utf8) | Should -Match -RegularExpression 'Ανοιχτή'
        }

        It -Name 'Handles backup recovery when File.Replace fails after moving the destination (<Case>)' -ForEach @(
            @{ Case = 'restores destination from backup'; RestoreFails = $false }
            @{ Case = 'retains backup and warns when restore fails'; RestoreFails = $true }
        ) -Test {
            $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $caseDir -Force
            $snapshotPath = Join-Path -Path $caseDir -ChildPath 'status.json'
            Set-Content -LiteralPath $snapshotPath -Value '[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]' -Encoding utf8
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Invoke-BridgeFileReplace -MockWith {
                param($SourcePath, $DestinationPath, $BackupPath)
                $null = $SourcePath
                [System.IO.File]::Move($DestinationPath, $BackupPath)
                throw [System.IO.IOException]::new('Simulated ReplaceFile error 1177')
            }
            if ($RestoreFails) {
                Mock -CommandName Move-Item -MockWith { throw [System.IO.IOException]::new('Restore destination locked') }
                Mock -CommandName Write-Warning -MockWith {}
            }

            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' }) -Path $snapshotPath -Confirm:$false

            $result.Success | Should -BeFalse
            $result.ErrorCode | Should -BeExactly -ExpectedValue 'JSON_EXPORT_FAILURE'
            $result.ErrorMessage | Should -Match -RegularExpression 'Simulated ReplaceFile error 1177'
            @(Get-ChildItem -LiteralPath $caseDir -Filter 'status.json.*.tmp').Count | Should -Be -ExpectedValue 0
            if ($RestoreFails) {
                Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Restore destination locked*' }
                $backups = @(Get-ChildItem -LiteralPath $caseDir -Filter 'status.json.*.bak')
                $backups.Count | Should -Be -ExpectedValue 1
                (Get-Content -LiteralPath $backups[0].FullName -Raw -Encoding utf8) | Should -Match -RegularExpression 'Ανοιχτή'
            } else {
                Test-Path -LiteralPath $snapshotPath | Should -BeTrue
                (Get-Content -LiteralPath $snapshotPath -Raw -Encoding utf8) | Should -Match -RegularExpression 'Ανοιχτή'
                @(Get-ChildItem -LiteralPath $caseDir -Filter 'status.json.*.bak').Count | Should -Be -ExpectedValue 0
            }
        }

        It -Name 'Rejects an existing directory path without dropping temporary files inside it' -Test {
            $dirTarget = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $dirTarget -Force
            Mock -CommandName Write-BridgeLog -MockWith {}

            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' }) -Path $dirTarget -Confirm:$false

            $result.Success | Should -BeFalse
            $result.ErrorCode | Should -BeExactly -ExpectedValue 'JSON_EXPORT_FAILURE'
            $result.ErrorMessage | Should -Match -RegularExpression 'existing directory'
            @(Get-ChildItem -LiteralPath $dirTarget -Force).Count | Should -Be -ExpectedValue 0
        }

        It -Name 'Clamps JsonDepth 1 to preserve nested deferred Observation properties' -Test {
            $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $caseDir -Force
            $snapshotPath = Join-Path -Path $caseDir -ChildPath 'deferred.json'
            Mock -CommandName Write-BridgeLog -MockWith {}

            $payload = @(
                [pscustomobject]@{
                    GefyraName   = 'Ισθμία'
                    GefyraStatus = $script:Config.Statuses.ClosedWithSchedule
                    Observation  = [pscustomobject]@{
                        Status             = $script:Config.Statuses.Open
                        ReopeningConfirmed = $false
                    }
                }
            )
            $result = Export-BridgeStatusJson -Configuration $script:Config -Data $payload -Path $snapshotPath -JsonDepth 1 -Confirm:$false

            $result.Success | Should -BeTrue
            $saved = @(Get-Content -LiteralPath $snapshotPath -Raw -Encoding utf8 | ConvertFrom-Json)
            $saved[0].Observation.ReopeningConfirmed | Should -BeFalse
            $saved[0].Observation.Status | Should -Be -ExpectedValue $script:Config.Statuses.Open
        }

        It -Name 'Replaces an existing snapshot via File.Replace fallback and cleans backup when IsLegacyPowerShell is true' -Test {
            $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $caseDir -Force
            $snapshotPath = Join-Path -Path $caseDir -ChildPath 'legacy-replace.json'
            Set-Content -LiteralPath $snapshotPath -Value '[{"GefyraName":"Ισθμία","GefyraStatus":"Ανοιχτή"}]' -Encoding utf8
            Mock -CommandName Write-BridgeLog -MockWith {}
            $savedLegacy = $env:IsLegacyPowerShell
            try {
                $env:IsLegacyPowerShell = 'true'
                $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' }) -Path $snapshotPath -Confirm:$false
                $result.Success | Should -BeTrue
                (Get-Content -LiteralPath $snapshotPath -Raw -Encoding utf8) | Should -Match -RegularExpression 'Κλειστή'
                @(Get-ChildItem -LiteralPath $caseDir -Filter 'legacy-replace.json.*.bak').Count | Should -Be -ExpectedValue 0
            } finally {
                $env:IsLegacyPowerShell = $savedLegacy
            }
        }

        It -Name 'Writes staged snapshot bytes via FileStream.Flush(true) without UTF-8 BOM' -Test {
            $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $caseDir -Force
            $tmpFile = Join-Path -Path $caseDir -ChildPath 'fsync-stage.tmp'
            Write-BridgeTempFile -Path $tmpFile -Content '{"Bridge":"Ισθμία"}'
            $bytes = [System.IO.File]::ReadAllBytes($tmpFile)
            ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
            [System.Text.Encoding]::UTF8.GetString($bytes) | Should -BeExactly -ExpectedValue '{"Bridge":"Ισθμία"}'

            $fnBody = (Get-Item -Path 'Function:Write-BridgeTempFile').ScriptBlock.Ast.Extent.Text
            $fnBody | Should -Match -RegularExpression '\.Flush\(\$true\)'
        }

        It -Name 'Selects platform-specific POSIX directory fsync specs for macOS, Linux X64, and Linux Arm64' -Test {
            $macSpec = Get-BridgePosixDirectorySyncSpec -IsMacOSPlatform $true -Architecture ([System.Runtime.InteropServices.Architecture]::Arm64)
            $macSpec.LibraryName | Should -BeExactly -ExpectedValue 'libSystem.dylib'
            $macSpec.OpenFlags | Should -Be -ExpectedValue 0x100000
            $macSpec.TypeName | Should -BeExactly -ExpectedValue 'BridgeWatcherNative.PosixDirSyncDarwin'

            $x64Spec = Get-BridgePosixDirectorySyncSpec -IsMacOSPlatform $false -Architecture ([System.Runtime.InteropServices.Architecture]::X64)
            $x64Spec.LibraryName | Should -BeExactly -ExpectedValue 'libc'
            $x64Spec.OpenFlags | Should -Be -ExpectedValue 0x10000
            $x64Spec.TypeName | Should -BeExactly -ExpectedValue 'BridgeWatcherNative.PosixDirSyncLinux'

            $armSpec = Get-BridgePosixDirectorySyncSpec -IsMacOSPlatform $false -Architecture ([System.Runtime.InteropServices.Architecture]::Arm64)
            $armSpec.LibraryName | Should -BeExactly -ExpectedValue 'libc'
            $armSpec.OpenFlags | Should -Be -ExpectedValue 0x4000
            $armSpec.TypeName | Should -BeExactly -ExpectedValue 'BridgeWatcherNative.PosixDirSyncLinux'
        }

        It -Name 'Compiles, caches, executes, and fails stop on POSIX directory fsync open/fsync errors' -Test {
            $t1 = Get-BridgePosixDirSyncType -LibraryName 'libc' -TypeName 'BridgeWatcherNative.PosixDirSyncLinux'
            $t2 = Get-BridgePosixDirSyncType -LibraryName 'libc' -TypeName 'BridgeWatcherNative.PosixDirSyncLinux'
            $t1 | Should -Not -BeNullOrEmpty
            $t2.FullName | Should -BeExactly -ExpectedValue $t1.FullName

            $stubName = 'BridgePosixSyncStub_' + ([guid]::NewGuid().ToString('N'))
            $stubDef = @'
public static int OpenReturn = 7;
public static int FsyncReturn = 0;
public static int LastClosedFd = -1;
public static int OpenDir(string pathname, int flags) { return OpenReturn; }
public static int FsyncDir(int fd) { return FsyncReturn; }
public static int CloseDir(int fd) { LastClosedFd = fd; return 0; }
'@
            $stubType = Add-Type -MemberDefinition $stubDef -Name $stubName -Namespace 'BridgeWatcherTests' -PassThru

            $stubType::OpenReturn = 7
            $stubType::FsyncReturn = 0
            $stubType::LastClosedFd = -1
            { Invoke-BridgePosixDirectorySync -SyncType $stubType -DirectoryPath '/tmp/ok' -OpenFlags 0x10000 } | Should -Not -Throw
            $stubType::LastClosedFd | Should -Be -ExpectedValue 7

            $stubType::OpenReturn = -1
            $stubType::LastClosedFd = -1
            { Invoke-BridgePosixDirectorySync -SyncType $stubType -DirectoryPath '/tmp/no-open' -OpenFlags 0x10000 } | Should -Throw -ExpectedMessage '*Failed to open directory*'
            $stubType::LastClosedFd | Should -Be -ExpectedValue -1

            $stubType::OpenReturn = 9
            $stubType::FsyncReturn = -1
            $stubType::LastClosedFd = -1
            { Invoke-BridgePosixDirectorySync -SyncType $stubType -DirectoryPath '/tmp/no-fsync' -OpenFlags 0x10000 } | Should -Throw -ExpectedMessage '*Failed to fsync directory*'
            $stubType::LastClosedFd | Should -Be -ExpectedValue 9
        }

        It -Name 'Guards Sync-BridgeParentDirectory across Windows, blank parent, and POSIX execution' -Test {
            Mock -CommandName Invoke-BridgePosixDirectorySync -MockWith {}
            { Sync-BridgeParentDirectory -Path 'C:\tmp\status.json' -IsWindowsPlatform $true } | Should -Not -Throw
            Should -Invoke -CommandName Invoke-BridgePosixDirectorySync -Times 0 -Exactly -Scope It

            { Sync-BridgeParentDirectory -Path 'status-only.json' -IsWindowsPlatform $false } | Should -Not -Throw
            Should -Invoke -CommandName Invoke-BridgePosixDirectorySync -Times 0 -Exactly -Scope It

            $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $caseDir -Force
            $targetFile = Join-Path -Path $caseDir -ChildPath 'status.json'
            { Sync-BridgeParentDirectory -Path $targetFile -IsWindowsPlatform $false } | Should -Not -Throw
            Should -Invoke -CommandName Invoke-BridgePosixDirectorySync -Times 1 -Exactly -Scope It
        }
    }

}
}

