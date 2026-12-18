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

            Mock -CommandName Move-BridgeFileAtomic -MockWith {}


            Mock -CommandName Write-BridgeLog -MockWith {}



            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{Bridge = 'Test' }) -Path 'valid/path/file.json'



            $result | Should -Not -BeNullOrEmpty

            $result.Success | Should -Be -ExpectedValue $false

            $result.ErrorMessage | Should -Match -RegularExpression 'Fake error during file write'

            $result.ErrorCode | Should -Be -ExpectedValue 'JSON_EXPORT_FAILURE'




            Should -Invoke -CommandName Write-BridgeLog -Times 1 -Exactly -Scope It

        }

        It -Name 'Διαγράφει το προσωρινό αρχείο .tmp όταν το Move-Item αποτυγχάνει' -Test {
            $targetPath = Join-Path -Path $TestDrive -ChildPath 'atomic-fail.json'
            Mock -CommandName Move-BridgeFileAtomic -MockWith { throw 'Simulated atomic move failure' }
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

            Mock -CommandName Test-Path -MockWith { $true }

            Mock -CommandName New-Item -MockWith { }

            Mock -CommandName Write-BridgeTempFile -MockWith {}

            Mock -CommandName Move-BridgeFileAtomic -MockWith {}

            Mock -CommandName Write-BridgeLog -MockWith {}



            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{Bridge = 'Test' }) -Path 'valid/path/file.json'



            $result | Should -Not -BeNullOrEmpty

            $result.Success | Should -Be -ExpectedValue $true

            $result.Data.ExportedPath | Should -Be -ExpectedValue 'valid/path/file.json'

            $result.Data.RecordCount | Should -Be -ExpectedValue 1




            Should -Invoke -CommandName Write-BridgeLog -Times 1 -Exactly -Scope It

        }

        It -Name 'Πρέπει να καταγράψει επιτυχές μήνυμα (Write-BridgeLog)' -Test {

            Mock -CommandName Test-Path -MockWith { $true }

            Mock -CommandName New-Item -MockWith { }

            Mock -CommandName Write-BridgeTempFile -MockWith {}

            Mock -CommandName Move-BridgeFileAtomic -MockWith {}

            Mock -CommandName Write-BridgeLog -MockWith {}

            Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{Bridge = 'Test' }) -Path 'valid/path/file.json'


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



            Mock -CommandName Move-BridgeFileAtomic -MockWith {}

            Mock -CommandName Write-BridgeLog -MockWith { }



            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @() -Path 'out.json'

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



            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ gefyra = 'Ισθμία' }) -Path 'fake.json' -Verbose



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



            Mock -CommandName Move-BridgeFileAtomic -MockWith {}

            Mock -CommandName ConvertTo-Json -MockWith { '{"test": "data"}' }
            Mock -CommandName Write-BridgeLog -MockWith {}

            $config = New-BridgeConfiguration

            $config.Defaults.JsonDepth = 8



            Export-BridgeStatusJson -Data @([pscustomobject]@{Test = 'Data' }) -Path 'test.json' -Configuration $config



            Should -Invoke -CommandName ConvertTo-Json -ParameterFilter { $Depth -eq 8 } -Times 1

        }

        It -Name 'Καλύπτει απουσία Configuration.DefaultJsonDepth (fallback σε 10)' -Test {
            Mock -CommandName Test-Path -MockWith { $true }
            Mock -CommandName New-Item -MockWith { }
            Mock -CommandName Move-BridgeFileAtomic -MockWith {}
            Mock -CommandName ConvertTo-Json -MockWith { '{"test": "data"}' }
            Mock -CommandName Write-BridgeLog -MockWith {}

            $config = New-BridgeConfiguration
            $config.Defaults = [PSCustomObject]@{ }

            Export-BridgeStatusJson -Data @([pscustomobject]@{Test = 'Data' }) -Path 'test.json' -Configuration $config

            Should -Invoke -CommandName ConvertTo-Json -ParameterFilter { $Depth -eq 10 } -Times 1
        }

        It -Name 'Καλύπτει Configuration.ExportMessages.Success path' -Test {

            Mock -CommandName Test-Path -MockWith { $true }

            Mock -CommandName New-Item -MockWith { }



            Mock -CommandName Move-BridgeFileAtomic -MockWith {}

            Mock -CommandName Write-BridgeLog -MockWith {}



            $config = New-BridgeConfiguration

            $config.ExportMessages.Success = 'Custom success message'



            Export-BridgeStatusJson -Data @([pscustomobject]@{Test = 'Data' }) -Path 'test.json' -Configuration $config



            Should -Invoke -CommandName Write-BridgeLog -ParameterFilter { $Message -like 'Custom success message*' } -Times 1

        }

        It -Name 'Καλύπτει Configuration.ExportMessages.Failed σε σφάλμα' -Test {

            Mock -CommandName Test-Path -MockWith { $true }

            Mock -CommandName New-Item -MockWith { }

            Mock -CommandName ConvertTo-Json -MockWith { throw 'Test error' }

            Mock -CommandName Move-BridgeFileAtomic -MockWith {}

            Mock -CommandName Write-BridgeLog -MockWith {}



            $config = New-BridgeConfiguration

            $config.ExportMessages.Failed = 'Custom failed message'



            $result = Export-BridgeStatusJson -Data @([pscustomobject]@{Test = 'Data' }) -Path 'test.json' -Configuration $config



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



            $result = Export-BridgeStatusJson -Data @([pscustomobject]@{Test = 'Data' }) -Path 'invalid/path/test.json' -Configuration $config



            $result.Success | Should -Be -ExpectedValue $false

            $result.ErrorMessage | Should -Match -RegularExpression 'Custom directory not exists'



            Should -Invoke -CommandName Write-BridgeLog -ParameterFilter { $Message -like 'Custom directory not exists*' } -Times 1

        }

        It -Name 'Καλύπτει Configuration.LoggingConfig paths' -Test {

            Mock -CommandName Test-Path -MockWith { $true }

            Mock -CommandName New-Item -MockWith { }



            Mock -CommandName Move-BridgeFileAtomic -MockWith {}

            Mock -CommandName Write-BridgeLog -MockWith {}



            $config = New-BridgeConfiguration




            Export-BridgeStatusJson -Data @([pscustomobject]@{Test = 'Data' }) -Path 'test.json' -Configuration $config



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

            $result = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ GefyraName = 'Ισθμία' }) -Path 'bad-parent/out.json' -Confirm:$false

            $result.Success | Should -BeFalse
            $result.ErrorCode | Should -BeExactly -ExpectedValue 'DIRECTORY_NOT_EXISTS'
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Disk full for log*' }
        }

        It -Name 'Returns structured JSON_EXPORT_FAILURE result when both JSON write and error logging fail' -Test {
            $targetPath = Join-Path -Path $TestDrive -ChildPath 'write-and-log-fail.json'
            Mock -CommandName Move-BridgeFileAtomic -MockWith { throw [System.IO.IOException]::new('Target locked') }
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

        It -Name 'Serializes empty arrays, empty hashtables, single-element arrays, and LINQ enumerables without unrolling or StrictMode crashes' -Test {
            $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $caseDir -Force
            Mock -CommandName Write-BridgeLog -MockWith {}

            $emptyArrPath = Join-Path -Path $caseDir -ChildPath 'empty-arr.json'
            $resEmptyArr = Export-BridgeStatusJson -Configuration $script:Config -Data @() -Path $emptyArrPath -Confirm:$false
            $resEmptyArr.Success | Should -BeTrue
            $resEmptyArr.Data.RecordCount | Should -Be -ExpectedValue 0
            (Get-Content -LiteralPath $emptyArrPath -Raw).Trim() | Should -BeExactly -ExpectedValue '[]'

            $emptyDictPath = Join-Path -Path $caseDir -ChildPath 'empty-dict.json'
            $resEmptyDict = Export-BridgeStatusJson -Configuration $script:Config -Data @{} -Path $emptyDictPath -Confirm:$false
            $resEmptyDict.Success | Should -BeTrue
            $resEmptyDict.Data.RecordCount | Should -Be -ExpectedValue 1
            (Get-Content -LiteralPath $emptyDictPath -Raw).Trim() | Should -BeExactly -ExpectedValue '{}'

            $singleArrPath = Join-Path -Path $caseDir -ChildPath 'single-arr.json'
            $resSingleArr = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' }) -Path $singleArrPath -Confirm:$false
            $resSingleArr.Success | Should -BeTrue
            $resSingleArr.Data.RecordCount | Should -Be -ExpectedValue 1
            (Get-Content -LiteralPath $singleArrPath -Raw).Trim().StartsWith('[') | Should -BeTrue

            $linqNonEmpty = [System.Linq.Enumerable]::Where([object[]]@(1, 2), [Func[object, bool]]{ param($x) $x -gt 0 })
            $linqPath = Join-Path -Path $caseDir -ChildPath 'linq.json'
            $resLinq = Export-BridgeStatusJson -Configuration $script:Config -Data $linqNonEmpty -Path $linqPath -Confirm:$false
            $resLinq.Success | Should -BeTrue
            $resLinq.Data.RecordCount | Should -Be -ExpectedValue 2
            (Get-Content -LiteralPath $linqPath -Raw).Trim() | Should -BeExactly -ExpectedValue '[1,2]'

            $linqEmpty = [System.Linq.Enumerable]::Where([object[]]@(1, 2), [Func[object, bool]]{ param($x) $x -gt 99 })
            $linqEmptyPath = Join-Path -Path $caseDir -ChildPath 'linq-empty.json'
            $resLinqEmpty = Export-BridgeStatusJson -Configuration $script:Config -Data $linqEmpty -Path $linqEmptyPath -Confirm:$false
            $resLinqEmpty.Success | Should -BeTrue
            $resLinqEmpty.Data.RecordCount | Should -Be -ExpectedValue 0
            (Get-Content -LiteralPath $linqEmptyPath -Raw).Trim() | Should -BeExactly -ExpectedValue '[]'

            $buf = [System.Collections.Generic.List[object]]::new()
            Add-BridgeExportItem -Items $buf -Data $null
            $buf.Count | Should -Be -ExpectedValue 0
        }

        It -Name 'Resets PendingClearedByLastExport on WhatIf, isolates post-commit clear errors, and supports legacy atomic move' -Test {
            $caseDir = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $caseDir -Force
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Write-Warning -MockWith {}

            $snapPath = Join-Path -Path $caseDir -ChildPath 'clear-reset.json'
            $okRes = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' }) -Path $snapPath -Confirm:$false
            $okRes.Success | Should -BeTrue
            $script:PendingClearedByLastExport | Should -Not -BeNullOrEmpty

            $whatIfRes = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Κλειστή' }) -Path $snapPath -WhatIf
            $whatIfRes.Success | Should -BeTrue
            $script:PendingClearedByLastExport | Should -BeNullOrEmpty

            Mock -CommandName Clear-BridgePendingSnapshot -MockWith { throw [System.IO.IOException]::new('Journal unlink failed') }
            $postCommitRes = Export-BridgeStatusJson -Configuration $script:Config -Data @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή' }) -Path $snapPath -Confirm:$false
            $postCommitRes.Success | Should -BeTrue
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Journal unlink failed*' }

            $savedLegacy = $env:IsLegacyPowerShell
            try {
                $env:IsLegacyPowerShell = 'true'
                $legacyNewSrc = Join-Path -Path $caseDir -ChildPath 'legacy-new.tmp'
                $legacyNewDst = Join-Path -Path $caseDir -ChildPath 'legacy-new.json'
                Write-BridgeTempFile -Path $legacyNewSrc -Content '[]'
                Move-BridgeFileAtomic -SourcePath $legacyNewSrc -DestinationPath $legacyNewDst
                (Get-Content -LiteralPath $legacyNewDst -Raw).Trim() | Should -BeExactly -ExpectedValue '[]'

                $legacyOverSrc = Join-Path -Path $caseDir -ChildPath 'legacy-over.tmp'
                Write-BridgeTempFile -Path $legacyOverSrc -Content '{}'
                Move-BridgeFileAtomic -SourcePath $legacyOverSrc -DestinationPath $legacyNewDst
                (Get-Content -LiteralPath $legacyNewDst -Raw).Trim() | Should -BeExactly -ExpectedValue '{}'
            } finally {
                $env:IsLegacyPowerShell = $savedLegacy
            }
        }

        It -Name 'Enforces ErrorAction Stop, FileShare.None, and LiteralPath wildcard safety across export helpers' -Test {
            $bracketDir = Join-Path -Path $TestDrive -ChildPath 'exp[1]'
            $null = New-Item -ItemType Directory -Path $bracketDir -Force
            Mock -CommandName Write-BridgeLog -MockWith {}
            Mock -CommandName Write-Warning -MockWith {}

            $lockFile = Join-Path -Path $bracketDir -ChildPath 'lock[1].tmp'
            $holder = [System.IO.File]::Open($lockFile, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::ReadWrite)
            try {
                { Write-BridgeTempFile -Path $lockFile -Content '{}' } | Should -Throw
            } finally {
                $holder.Dispose()
            }

            $savedLegacy = $env:IsLegacyPowerShell
            $prevEap = $ErrorActionPreference
            try {
                $env:IsLegacyPowerShell = 'true'
                $legacyDst = Join-Path -Path $bracketDir -ChildPath 'snap[1].json'
                [System.IO.File]::WriteAllText($legacyDst, '{"old":1}')
                $legacySrc = Join-Path -Path $bracketDir -ChildPath 'snap[1].src'
                Write-BridgeTempFile -Path $legacySrc -Content '{"new":2}'
                Move-BridgeFileAtomic -SourcePath $legacySrc -DestinationPath $legacyDst
                @(Get-ChildItem -LiteralPath $bracketDir -Filter 'snap[1].json.*.bak').Count | Should -Be -ExpectedValue 0

                Write-BridgeAtomicJson -Path $legacyDst -JsonContent '{"new":3}'
                @(Get-ChildItem -LiteralPath $bracketDir -Filter 'snap[1].json.*.bak').Count | Should -Be -ExpectedValue 0

                $env:IsLegacyPowerShell = 'false'
                $failTmpDst = Join-Path -Path $bracketDir -ChildPath 'failtmp[1].json'
                Mock -CommandName Move-BridgeFileAtomic -MockWith { throw [System.IO.IOException]::new('move failed') }
                { Write-BridgeAtomicJson -Path $failTmpDst -JsonContent '{}' } | Should -Throw
                @(Get-ChildItem -LiteralPath $bracketDir -Filter 'failtmp[1].json.*.tmp').Count | Should -Be -ExpectedValue 0

                $restoreDst = Join-Path -Path $bracketDir -ChildPath 'restore[1].json'
                [System.IO.File]::WriteAllText($restoreDst, '{"keep":true}')
                Mock -CommandName Invoke-BridgeFileReplace -MockWith {
                    param($SourcePath, $DestinationPath, $BackupPath)
                    $null = $SourcePath
                    [System.IO.File]::Move($DestinationPath, $BackupPath)
                    throw [System.IO.IOException]::new('replace interrupted')
                }
                { Write-BridgeAtomicJson -Path $restoreDst -JsonContent '{"new":4}' } | Should -Throw
                [System.IO.File]::Exists($restoreDst) | Should -BeTrue
                (Get-Content -LiteralPath $restoreDst -Raw).Trim() | Should -BeExactly -ExpectedValue '{"keep":true}'

                $ErrorActionPreference = 'Continue'
                Mock -CommandName Move-Item -MockWith { Write-Error -Message 'restore non-terminating' -ErrorAction ([string]$PesterBoundParameters['ErrorAction']) }
                { Write-BridgeAtomicJson -Path $restoreDst -JsonContent '{"new":5}' } | Should -Throw
                Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Failed to restore snapshot backup*' }

                $missingParentFile = Join-Path -Path (Join-Path -Path $TestDrive -ChildPath 'missing-dir-eap') -ChildPath 'out.json'
                Mock -CommandName New-Item -MockWith { Write-Error -Message 'mkdir non-terminating' -ErrorAction ([string]$PesterBoundParameters['ErrorAction']) }
                $dirRes = Initialize-BridgeExportDirectory -Path $missingParentFile -DirectoryNotExistsMessage 'No dir' -ErrorStage 'Σφάλμα' -Configuration $script:Config
                $dirRes | Should -Not -BeNullOrEmpty
                $dirRes.Success | Should -BeFalse
                $dirRes.ErrorCode | Should -BeExactly -ExpectedValue 'DIRECTORY_NOT_EXISTS'

                Mock -CommandName Write-BridgeLog -MockWith { Write-Error -Message 'export log non-terminating' -ErrorAction ([string]$PesterBoundParameters['ErrorAction']) }
                Write-BridgeExportLogSafe -Stage 'Ανάλυση' -Message 'hi' -Level 'Verbose' -Configuration $script:Config
                Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Export log write failed*' }
            } finally {
                $ErrorActionPreference = $prevEap
                $env:IsLegacyPowerShell = $savedLegacy
            }
        }
    }

}
}

