Import-Module -Name "$PSScriptRoot/../BridgeWatcher/BridgeWatcher.psd1" -Force

Describe -Name 'Get-BridgeImage' -Fixture {
    BeforeAll -Scriptblock {
        . "$PSScriptRoot/../BridgeWatcher/Private/New-BridgeConfiguration.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Write-BridgeLog.ps1"
        . "$PSScriptRoot/../BridgeWatcher/Private/Get-BridgeImage.ps1"
        $script:Config = New-BridgeConfiguration
    }

    Context -Name 'Ισθμία' -Fixture {
        It -Name 'Επιστρέφει εικόνες από valid HTML block' -Test {
            $html = @'
<div class="panel panel-primary">
<div class="panel-heading">
    <h4><b>ΙΣΘΜΊΑ</b></h4>
</div>
<div class="panel-body">
<div class="form-group">
<center>
        <img src="image-bridge-open-no-schedule.php?123456">
        <img src="image-bridge-open-no-schedule-info.php?123456">
      </center>
    </div>
  </div>
</div>
'@
            $result = Get-BridgeImage -Configuration $script:Config -HtmlContent $html -Location 'isthmia'
            $result.Count | Should -Be -ExpectedValue 2
            $result[0].src | Should -Match -RegularExpression 'no-schedule'
        }
        It -Name 'Επιστρέφει Exception αν δεν βρεθεί matching block' -Test {
            $html = '<div>Κάτι άλλο</div>'
            { Get-BridgeImage -Configuration $script:Config -HtmlContent $html -Location 'isthmia' } | Should -Throw -ExpectedMessage "Δεν βρέθηκε block για τη θέση isthmia."
        }


        It -Name 'Επιστρέφει εικόνες όταν η HTML χρησιμοποιεί μονά εισαγωγικά, επιπλέον classes, ή lowercase tags' -Test {
            $html = @'
<DIV class='panel panel-primary flex-row'>
<div class="panel-heading">
    <h4><b>ισθμία</b></h4>
</div>
<div class="panel-body">
    <img class="img-fluid" src='image-bridge-open-no-schedule.php?123456' />
</div>
</DIV>
'@
            $result = Get-BridgeImage -Configuration $script:Config -HtmlContent $html -Location 'isthmia'
            $result.Count | Should -Be -ExpectedValue 1
            $result[0].src | Should -Be -ExpectedValue 'image-bridge-open-no-schedule.php?123456'
        }

        It -Name 'Διατηρεί την εικόνα info.php?12345 από πραγματικό HTML ανοιχτής γέφυρας' -Test {
            $html = @'
<div class="panel panel-primary">
<div class="panel-heading">
    <h4><b>ΙΣΘΜΊΑ</b></h4>
</div>
<div class="panel-body">
    <img src="image-bridge-open-no-schedule.php?12345">
    <img src="info.php?12345">
    <img src="logo.png">
</div>
</div>
'@
            $result = Get-BridgeImage -Configuration $script:Config -HtmlContent $html -Location 'isthmia'
            $result.Count | Should -Be -ExpectedValue 2
            $result[0].src | Should -Be -ExpectedValue 'image-bridge-open-no-schedule.php?12345'
            $result[1].src | Should -Be -ExpectedValue 'info.php?12345'
        }

        It -Name 'Ignores bridge names and images in HTML preamble before the first panel-primary block' -Test {
            $html = @'
<div class="header">Ποσειδωνία και Ισθμία <img src="image-bridge-always-close.php?99"></div>
<div class="panel panel-primary">
    <h4><b>ΙΣΘΜΊΑ</b></h4>
    <img src="image-bridge-open-no-schedule.php?1">
    <img src="info.php?1">
</div>
'@
            $result = Get-BridgeImage -Configuration $script:Config -HtmlContent $html -Location 'isthmia'
            $result.Count | Should -Be -ExpectedValue 2
            $result.src | Should -Not -Contain -ExpectedValue 'image-bridge-always-close.php?99'
            { Get-BridgeImage -Configuration $script:Config -HtmlContent $html -Location 'poseidonia' } | Should -Throw -ErrorId '*BridgeImageBlockNotFound*'
        }

        It -Name 'Selects the isolated bridge panel when <Case>' -TestCases @(
            @{
                Case     = 'another panel mentions the bridge name in its body'
                Expected = 'image-bridge-open-no-schedule.php?20'
                Html     = '<div class="panel panel-primary"><h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4><p>Εναλλακτική διαδρομή μέσω Ισθμίας</p><img src="image-bridge-always-close.php?10"></div><div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?20"></div>'
            }
            @{
                Case     = 'the matching panel has no heading tag'
                Expected = 'image-bridge-open-no-schedule.php?30'
                Html     = '<div class="panel panel-primary"><div class="panel-heading"><b>ΙΣΘΜΊΑ</b></div><img src="image-bridge-open-no-schedule.php?30"></div>'
            }
            @{
                Case     = 'another panel has a bridge mention between two headings'
                Expected = 'image-bridge-open-no-schedule.php?41'
                Html     = '<div class="panel panel-primary"><h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4><p>Εναλλακτική διαδρομή μέσω ΙΣΘΜΊΑ</p><h5>Λεπτομέρειες</h5><img src="image-bridge-always-close.php?40"></div><div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?41"></div>'
            }
            @{
                Case     = 'a panel with another bridge heading precedes a headingless matching panel'
                Expected = 'image-bridge-open-no-schedule.php?51'
                Html     = '<div class="panel panel-primary"><h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4><p>Σημείωση για ΙΣΘΜΊΑ</p><img src="image-bridge-always-close.php?50"></div><div class="panel panel-primary"><div class="panel-heading"><b>ΙΣΘΜΊΑ</b></div><img src="image-bridge-open-no-schedule.php?51"></div>'
            }
            @{
                Case     = 'a trailing panel-default footer contains a bridge closure icon'
                Expected = 'image-bridge-open-no-schedule.php?61'
                Html     = '<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><div class="panel-body"><img src="image-bridge-open-no-schedule.php?61"></div></div><div class="panel panel-default"><footer><img src="image-bridge-always-close.php?99"></footer></div>'
            }
            @{
                Case     = 'a trailing plain div after the panel close contains a bridge closure icon'
                Expected = 'image-bridge-open-no-schedule.php?62'
                Html     = '<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><div class="panel-body"><img src="image-bridge-open-no-schedule.php?62"></div></div><div><img src="image-bridge-always-close.php?98"></div>'
            }
            @{
                Case     = 'an unclosed panel-primary is followed by a footer element'
                Expected = 'image-bridge-open-no-schedule.php?63'
                Html     = '<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?63"><footer><img src="image-bridge-always-close.php?97"></footer>'
            }
            @{
                Case     = 'a malformed panel closes its heading early before panel-body and a footer follows'
                Expected = 'image-bridge-open-no-schedule.php?64'
                Html     = '<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4></div><div class="panel-body"><img src="image-bridge-open-no-schedule.php?64"></div></div><footer><img src="image-bridge-always-close.php?96"></footer>'
            }
            @{
                Case     = 'a balanced bridge panel wraps its image inside a section element'
                Expected = 'image-bridge-open-no-schedule.php?65'
                Html     = '<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><section><img src="image-bridge-open-no-schedule.php?65"></section></div><footer><img src="image-bridge-always-close.php?95"></footer>'
            }
            @{
                Case     = 'a complete bridge panel with panel-body is followed by an unrelated sibling panel-body'
                Expected = 'image-bridge-open-no-schedule.php?66'
                Html     = '<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><div class="panel-body"><img src="image-bridge-open-no-schedule.php?66"></div></div><div class="panel-body"><img src="image-bridge-always-close.php?94"></div>'
            }
            @{
                Case     = 'an unclosed panel-primary is followed by a panel-default div inside a container'
                Expected = 'image-bridge-open-no-schedule.php?67'
                Html     = '<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?67"><div class="panel panel-default"><img src="image-bridge-always-close.php?93"></div></div>'
            }
        ) -Test {
            param([string]$Html, [string]$Expected)
            $result = Get-BridgeImage -Configuration $script:Config -HtmlContent $Html -Location 'isthmia'
            $result.Count | Should -Be -ExpectedValue 1
            $result[0].src | Should -Be -ExpectedValue $Expected
        }

        It -Name 'Preserves BridgeImageBlockNotFound when error logging fails' -Test {
            Mock -CommandName Write-BridgeLog -MockWith { throw [System.IO.IOException]::new('Log disk full') }
            Mock -CommandName Write-Warning -MockWith {}

            { Get-BridgeImage -Configuration $script:Config -HtmlContent '<div>No panels</div>' -Location 'isthmia' } | Should -Throw -ErrorId '*BridgeImageBlockNotFound*'
            Should -Invoke -CommandName Write-Warning -Times 1 -Exactly -Scope It -ParameterFilter { $Message -like '*Log disk full*' }
        }
    }
}
