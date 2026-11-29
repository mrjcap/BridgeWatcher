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

        It -Name 'Prefers the panel whose heading matches the bridge instead of bleeding from another panel body' -Test {
            $html = @'
<div class="panel panel-primary">
    <h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4>
    <p>Εναλλακτική διαδρομή μέσω Ισθμίας</p>
    <img src="image-bridge-always-close.php?10">
</div>
<div class="panel panel-primary">
    <h4><b>ΙΣΘΜΊΑ</b></h4>
    <img src="image-bridge-open-no-schedule.php?20">
</div>
'@
            $result = Get-BridgeImage -Configuration $script:Config -HtmlContent $html -Location 'isthmia'
            $result.Count | Should -Be -ExpectedValue 1
            $result[0].src | Should -Be -ExpectedValue 'image-bridge-open-no-schedule.php?20'
        }

        It -Name 'Falls back to matching panel text when no heading tag is present inside panel-primary' -Test {
            $html = @'
<div class="panel panel-primary">
    <div class="panel-heading"><b>ΙΣΘΜΊΑ</b></div>
    <img src="image-bridge-open-no-schedule.php?30">
</div>
'@
            $result = Get-BridgeImage -Configuration $script:Config -HtmlContent $html -Location 'isthmia'
            $result.Count | Should -Be -ExpectedValue 1
            $result[0].src | Should -Be -ExpectedValue 'image-bridge-open-no-schedule.php?30'
        }

        It -Name 'Does not match a bridge name across a closing heading tag into body text and another heading' -Test {
            $html = @'
<div class="panel panel-primary">
    <h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4>
    <p>Εναλλακτική διαδρομή μέσω ΙΣΘΜΊΑ</p>
    <h5>Λεπτομέρειες</h5>
    <img src="image-bridge-always-close.php?40">
</div>
<div class="panel panel-primary">
    <h4><b>ΙΣΘΜΊΑ</b></h4>
    <img src="image-bridge-open-no-schedule.php?41">
</div>
'@
            $result = Get-BridgeImage -Configuration $script:Config -HtmlContent $html -Location 'isthmia'
            $result.Count | Should -Be -ExpectedValue 1
            $result[0].src | Should -Be -ExpectedValue 'image-bridge-open-no-schedule.php?41'
        }

        It -Name 'Excludes panels with another bridge heading during text fallback for headingless panels' -Test {
            $html = @'
<div class="panel panel-primary">
    <h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4>
    <p>Σημείωση για ΙΣΘΜΊΑ</p>
    <img src="image-bridge-always-close.php?50">
</div>
<div class="panel panel-primary">
    <div class="panel-heading"><b>ΙΣΘΜΊΑ</b></div>
    <img src="image-bridge-open-no-schedule.php?51">
</div>
'@
            $result = Get-BridgeImage -Configuration $script:Config -HtmlContent $html -Location 'isthmia'
            $result.Count | Should -Be -ExpectedValue 1
            $result[0].src | Should -Be -ExpectedValue 'image-bridge-open-no-schedule.php?51'
        }
    }
}
