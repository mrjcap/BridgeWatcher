Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

Describe -Name 'Get-BridgeStatusObject' -Fixture {
    BeforeAll -Scriptblock {

        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeStatusObject.ps1"
        $script:Config = New-BridgeConfiguration
    }

    It -Name 'Δημιουργεί valid object για Ποσειδωνία' -Test {
        $obj = Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status 'Ανοιχτή' `
            -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'image-bridge-open.php?abc'
        $obj.GefyraName | Should -Be -ExpectedValue 'Ποσειδωνία'
        $obj.imageUrl | Should -Be -ExpectedValue 'https://www.topvision.gr/dioriga/image-bridge-open.php?abc'
    }
    It -Name 'Δημιουργεί valid object για Ισθμία με absolute URL' -Test {
        $obj = Get-BridgeStatusObject -Configuration $script:Config -Location 'isthmia' -Status 'Μόνιμα κλειστή' `
            -Timestamp '2025-04-10T14:00:00Z' -ImageSrc 'https://topvision.gr/direct.png'
        $obj.GefyraName | Should -Be -ExpectedValue 'Ισθμία'
        $obj.imageUrl | Should -Be -ExpectedValue 'https://topvision.gr/direct.png'
    }

    Context -Name 'Parameter Validation' -Fixture {
        It -Name 'Ρίχνει σφάλμα για κενό Location' -Test {
            { Get-BridgeStatusObject -Configuration $script:Config -Location '' -Status 'Ανοιχτή' -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'test.jpg' } | Should -Throw
        }

        It -Name 'Ρίχνει σφάλμα για κενό Status' -Test {
            { Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status '' -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'test.jpg' } | Should -Throw
        }

        It -Name 'Ρίχνει σφάλμα για κενό Timestamp' -Test {
            { Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status 'Ανοιχτή' -Timestamp '' -ImageSrc 'test.jpg' } | Should -Throw
        }

        It -Name 'Ρίχνει σφάλμα για κενό ImageSrc' -Test {
            { Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status 'Ανοιχτή' -Timestamp '2025-04-10T13:00:00Z' -ImageSrc '' } | Should -Throw
        }

        It -Name 'Ρίχνει σφάλμα για άκυρο BaseUrl' -Test {
            { Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status 'Ανοιχτή' -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'test.jpg' -BaseUrl 'not-a-valid-url' } | Should -Throw
        }

        It -Name 'Δέχεται έγκυρο BaseUrl' -Test {
            $obj = Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status 'Ανοιχτή' -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'test.jpg' -BaseUrl 'https://custom.com/'
            $obj.imageUrl | Should -Be -ExpectedValue 'https://custom.com/test.jpg'
        }

        It -Name 'Ρίχνει σφάλμα INVALID_IMAGE_HOST όταν το absolute ImageSrc δείχνει σε μη έγκριτο host' -Test {
            Mock -CommandName Get-BridgeImageBuffer -MockWith { }
            $untrustedSplat = @{
                Configuration = $script:Config
                Location      = 'isthmia'
                Status        = $script:Config.Statuses.ClosedWithSchedule
                Timestamp     = '2025-04-10T13:00:00Z'
                ImageSrc      = 'http://169.254.169.254/latest/meta-data/schedule.php'
            }
            { Get-BridgeStatusObject @untrustedSplat } | Should -Throw -ErrorId '*INVALID_IMAGE_HOST*'
            Should -Invoke -CommandName Get-BridgeImageBuffer -Times 0 -Exactly
        }

        It -Name 'Resolves root-relative ImageSrc against the trusted host without doubling the base path' -Test {
            $obj = Get-BridgeStatusObject -Configuration $script:Config -Location 'poseidonia' -Status $script:Config.Statuses.Open `
                -Timestamp '2025-04-10T13:00:00Z' -ImageSrc '/dioriga/image-bridge-open-no-schedule.php?1'
            $obj.ImageUrl | Should -BeExactly -ExpectedValue 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php?1'
        }

        It -Name 'Rejects ImageSrc with <Case> using INVALID_IMAGE_HOST' -ForEach @(
            @{ Case = 'embedded credentials'; ImageSrc = 'https://user:secret@www.topvision.gr/dioriga/image-bridge-open-no-schedule.php' }
            @{ Case = 'protocol-relative untrusted host'; ImageSrc = '//evil.example/image-bridge-open-no-schedule.php' }
            @{ Case = 'malformed URI syntax'; ImageSrc = 'http://[::1' }
        ) -Test {
            Mock -CommandName Get-BridgeImageBuffer -MockWith { }
            {
                Get-BridgeStatusObject -Configuration $script:Config -Location 'isthmia' -Status $script:Config.Statuses.Open `
                    -Timestamp '2025-04-10T13:00:00Z' -ImageSrc $ImageSrc
            } | Should -Throw -ErrorId '*INVALID_IMAGE_HOST*'
            Should -Invoke -CommandName Get-BridgeImageBuffer -Times 0 -Exactly -Scope It
        }
    }

    Context -Name 'ClosedWithSchedule Hashing' -Fixture {
        It -Name 'Υπολογίζει το ImageHash όταν η κατάσταση είναι Κλειστή με πρόγραμμα' -Test {
            $config = New-BridgeConfiguration
            $contentBytes = [System.Text.Encoding]::UTF8.GetBytes("fake image content")
            Mock -CommandName Get-BridgeImageBuffer -MockWith {
                return $contentBytes
            }
            $obj = Get-BridgeStatusObject -Location 'isthmia' -Status $config.Statuses.ClosedWithSchedule `
                -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'schedule.php' -Configuration $config
            $obj.ImageHash | Should -Not -BeNullOrEmpty
            $obj.ImageHash | Should -Be -ExpectedValue '50E7825D3A7F7EF39C0D330A69E9AC35'
            Should -Invoke -CommandName Get-BridgeImageBuffer -Times 1 -Exactly -ParameterFilter {
                $TimeoutSec -eq $config.Defaults.HttpRequestTimeout
            }
        }

        It -Name 'Invalidates only the failed image so OCR cannot reuse an earlier closure schedule' -Test {
            $parameters = @{
                Configuration = $script:Config
                Location      = 'isthmia'
                Status        = $script:Config.Statuses.ClosedWithSchedule
                Timestamp     = '2025-04-10T13:00:00Z'
                ImageSrc      = 'stale-schedule.php'
            }
            Mock -CommandName Write-BridgeLog -MockWith { }
            Mock -CommandName Get-BridgeImageBuffer -MockWith { return [byte[]]@(1, 2, 3) }
            $previous = Get-BridgeStatusObject @parameters
            $otherUrl = "$($script:Config.Urls.BaseImage)/other-schedule.php"
            $script:BridgeImageBytesByUrl[$otherUrl] = [byte[]]@(9)

            $openParameters = $parameters.Clone()
            $openParameters.Status = $script:Config.Statuses.Open
            $openParameters.ImageSrc = 'image-bridge-open-no-schedule.php?1'
            $null = Get-BridgeStatusObject @openParameters

            Mock -CommandName Get-BridgeImageBuffer -MockWith { throw 'Connection timeout' }
            $current = Get-BridgeStatusObject @parameters
            $current.ImageHash | Should -BeNullOrEmpty
            { Get-BridgeCachedImageBytes -Url $current.ImageUrl } | Should -Throw -ExpectedMessage '*Connection timeout*'
            $script:BridgeImageBytesByUrl.ContainsKey($previous.ImageUrl) | Should -BeFalse
            $script:BridgeImageBytesByUrl[$otherUrl][0] | Should -Be -ExpectedValue 9
        }

        It -Name 'Returns the known status without a hash and warns when the image download fails' -Test {
            $config = New-BridgeConfiguration
            Mock -CommandName Get-BridgeImageBuffer -MockWith { throw "Connection timeout" }
            Mock -CommandName Write-BridgeLog -MockWith { }
            $obj = Get-BridgeStatusObject -Location 'isthmia' -Status $config.Statuses.ClosedWithSchedule `
                -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'schedule.php' -Configuration $config
            $obj.GefyraStatus | Should -Be -ExpectedValue $config.Statuses.ClosedWithSchedule
            $obj.ImageHash | Should -BeNullOrEmpty
            Should -Invoke -CommandName Write-BridgeLog -Times 1 -ParameterFilter { $Stage -eq 'Σφάλμα' -and $Level -eq 'Warning' }
        }

        It -Name 'Preserves null ImageHash fallback and emits a warning when both image download and error logging fail' -Test {
            $config = New-BridgeConfiguration
            Mock -CommandName Get-BridgeImageBuffer -MockWith { throw 'Connection timeout' }
            Mock -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Log disk full') }
            Mock -CommandName Write-Warning -MockWith {}

            $obj = Get-BridgeStatusObject -Location 'isthmia' -Status $config.Statuses.ClosedWithSchedule `
                -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'schedule.php' -Configuration $config

            $obj.GefyraStatus | Should -BeExactly -ExpectedValue $config.Statuses.ClosedWithSchedule
            $obj.ImageHash | Should -BeNullOrEmpty
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Log disk full*' }
        }

        It -Name 'Retains both current-poll schedule images when a warm cache exceeds 4 entries' -Test {
            $script:BridgeImageBytesByUrl.Clear()
            $script:BridgeImageCacheOrder.Clear()
            $script:BridgeImageBytesByUrl["$($script:Config.Urls.BaseImage)/old-1.php"] = [byte[]]@(1)
            $script:BridgeImageBytesByUrl["$($script:Config.Urls.BaseImage)/old-2.php"] = [byte[]]@(2)
            $script:BridgeImageBytesByUrl["$($script:Config.Urls.BaseImage)/old-3.php"] = [byte[]]@(3)

            Mock -CommandName Get-BridgeImageBuffer -MockWith { return [byte[]]@(10, 20, 30) }

            $first = Get-BridgeStatusObject -Location 'poseidonia' -Status $script:Config.Statuses.ClosedWithSchedule `
                -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'pos-current.php?1' -Configuration $script:Config
            $second = Get-BridgeStatusObject -Location 'isthmia' -Status $script:Config.Statuses.ClosedWithSchedule `
                -Timestamp '2025-04-10T13:00:00Z' -ImageSrc 'ist-current.php?1' -Configuration $script:Config

            $script:BridgeImageBytesByUrl.Count | Should -Be -ExpectedValue 4
            $script:BridgeImageBytesByUrl.ContainsKey($first.ImageUrl) | Should -BeTrue
            $script:BridgeImageBytesByUrl.ContainsKey($second.ImageUrl) | Should -BeTrue
            $null = Get-BridgeCachedImageBytes -Url $first.ImageUrl -TimeoutSec 60
            Should -Invoke -CommandName Get-BridgeImageBuffer -Times 2 -Exactly -Scope It
        }

        It -Name 'Normalizes host casing across cache refresh and eviction while preserving path casing' -Test {
            $script:BridgeImageBytesByUrl.Clear()
            $script:BridgeImageCacheOrder.Clear()
            $script:FetchCount = 0
            Mock -CommandName Get-BridgeImageBuffer -MockWith {
                $script:FetchCount++
                return [byte[]]@($script:FetchCount)
            }

            $base = $script:Config.Urls.BaseImage.TrimEnd('/')
            $common = @{
                Location      = 'isthmia'
                Status        = $script:Config.Statuses.ClosedWithSchedule
                Timestamp     = '2025-04-10T13:00:00Z'
                Configuration = $script:Config
            }
            foreach ($path in @('CasePath.php', 'casepath.php', 'third.php', 'fourth.php')) {
                $null = Get-BridgeStatusObject @common -ImageSrc "$base/$path"
            }

            $script:BridgeImageBytesByUrl.Count | Should -Be -ExpectedValue 4
            (Get-BridgeCachedImageBytes -Url "$base/CasePath.php")[0] | Should -Be -ExpectedValue 1
            (Get-BridgeCachedImageBytes -Url "$base/casepath.php")[0] | Should -Be -ExpectedValue 2

            $upperHostUrl = ($base -replace 'https://www\.topvision\.gr', 'HTTPS://WWW.TOPVISION.GR') + '/CasePath.php'
            foreach ($src in @($upperHostUrl, "$base/fifth.php")) {
                $null = Get-BridgeStatusObject @common -ImageSrc $src
            }

            $script:BridgeImageBytesByUrl.Count | Should -Be -ExpectedValue 4
            $script:BridgeImageCacheOrder.Count | Should -Be -ExpectedValue 4
            $script:BridgeImageBytesByUrl.ContainsKey("$base/casepath.php") | Should -BeFalse
            $script:BridgeImageBytesByUrl.ContainsKey("$base/CasePath.php") | Should -BeTrue
            (Get-BridgeCachedImageBytes -Url $upperHostUrl)[0] | Should -Be -ExpectedValue 5
            Get-BridgeImageCacheKey -Url 'relative/Schedule.php' | Should -Be -ExpectedValue 'relative/Schedule.php'
            Should -Invoke -CommandName Get-BridgeImageBuffer -Times 6 -Exactly -Scope It
        }
    }
}
