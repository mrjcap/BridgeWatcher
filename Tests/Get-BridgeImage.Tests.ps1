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

        It -Name 'Selects the isolated bridge panel when <Case>' -ForEach @(
            @'
another panel mentions the bridge name in its body|image-bridge-open-no-schedule.php?20|<div class="panel panel-primary"><h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4><p>Εναλλακτική διαδρομή μέσω Ισθμίας</p><img src="image-bridge-always-close.php?10"></div><div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?20"></div>
the matching panel has no heading tag|image-bridge-open-no-schedule.php?30|<div class="panel panel-primary"><div class="panel-heading"><b>ΙΣΘΜΊΑ</b></div><img src="image-bridge-open-no-schedule.php?30"></div>
another panel has a bridge mention between two headings|image-bridge-open-no-schedule.php?41|<div class="panel panel-primary"><h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4><p>Εναλλακτική διαδρομή μέσω ΙΣΘΜΊΑ</p><h5>Λεπτομέρειες</h5><img src="image-bridge-always-close.php?40"></div><div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?41"></div>
a panel with another bridge heading precedes a headingless matching panel|image-bridge-open-no-schedule.php?51|<div class="panel panel-primary"><h4><b>ΠΟΣΕΙΔΩΝΊΑ</b></h4><p>Σημείωση για ΙΣΘΜΊΑ</p><img src="image-bridge-always-close.php?50"></div><div class="panel panel-primary"><div class="panel-heading"><b>ΙΣΘΜΊΑ</b></div><img src="image-bridge-open-no-schedule.php?51"></div>
a trailing panel-default footer contains a bridge closure icon|image-bridge-open-no-schedule.php?61|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><div class="panel-body"><img src="image-bridge-open-no-schedule.php?61"></div></div><div class="panel panel-default"><footer><img src="image-bridge-always-close.php?99"></footer></div>
a trailing plain div after the panel close contains a bridge closure icon|image-bridge-open-no-schedule.php?62|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><div class="panel-body"><img src="image-bridge-open-no-schedule.php?62"></div></div><div><img src="image-bridge-always-close.php?98"></div>
an unclosed panel-primary is followed by a footer element|image-bridge-open-no-schedule.php?63|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?63"><footer><img src="image-bridge-always-close.php?97"></footer>
a malformed panel closes its heading early before panel-body and a footer follows|image-bridge-open-no-schedule.php?64|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4></div><div class="panel-body"><img src="image-bridge-open-no-schedule.php?64"></div></div><footer><img src="image-bridge-always-close.php?96"></footer>
a balanced bridge panel wraps its image inside a section element|image-bridge-open-no-schedule.php?65|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><section><img src="image-bridge-open-no-schedule.php?65"></section></div><footer><img src="image-bridge-always-close.php?95"></footer>
a complete bridge panel with panel-body is followed by an unrelated sibling panel-body|image-bridge-open-no-schedule.php?66|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><div class="panel-body"><img src="image-bridge-open-no-schedule.php?66"></div></div><div class="panel-body"><img src="image-bridge-always-close.php?94"></div>
an unclosed panel-primary is followed by a panel-default div inside a container|image-bridge-open-no-schedule.php?67|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?67"><div class="panel panel-default"><img src="image-bridge-always-close.php?93"></div></div>
a valid panel contains a commented closing div before the image|image-bridge-open-no-schedule.php?68|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><!-- </div> --><img src="image-bridge-open-no-schedule.php?68"></div><div class="panel panel-default"><img src="image-bridge-always-close.php?92"></div>
a complete bodyless panel is followed by an unrelated sibling panel-body|image-bridge-open-no-schedule.php?69|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?69"></div><div class="panel-body"><img src="image-bridge-always-close.php?91"></div>
an unclosed panel-primary ends at EOF with no trailing landmark|image-bridge-open-no-schedule.php?70|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?70">
a panel contains a commented-out closure icon alongside the active open icon|image-bridge-open-no-schedule.php?71|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><!-- <img src="image-bridge-always-close.php?90"> --><img src="image-bridge-open-no-schedule.php?71"></div>
a panel image tag has a data-src closure icon before the real src attribute|image-bridge-open-no-schedule.php?72|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img data-src="image-bridge-always-close.php?89" src="image-bridge-open-no-schedule.php?72"></div>
a script before the panels contains an unclosed HTML comment marker|image-bridge-open-no-schedule.php?73|<script>const marker = "<!--";</script><div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?73"></div>
an earlier attribute before the panels contains an unclosed HTML comment marker|image-bridge-open-no-schedule.php?74|<div data-marker="<!--">intro</div><div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?74"></div>
an img tag has a decoy src inside an earlier quoted attribute value|image-bridge-open-no-schedule.php?75|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img alt="spacer"><img alt=" src='image-bridge-always-close.php?89'" src="image-bridge-open-no-schedule.php?75"></div>
a quoted attribute comment marker coexists with a real commented-out closure icon|image-bridge-open-no-schedule.php?76|<div data-marker="<!--">intro</div><div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><!-- <img src="image-bridge-always-close.php?88"> --><img src="image-bridge-open-no-schedule.php?76"></div>
a style block hides a decoy bridge panel and closure icon before the real panel|image-bridge-open-no-schedule.php?77|<style>.x::after{content:'<div class="panel panel-primary"><h4>ΙΣΘΜΊΑ</h4><img src="image-bridge-always-close.php?87"></div>';}</style><div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?77"></div>
a textarea element contains a decoy bridge panel with a closure icon|image-bridge-open-no-schedule.php?78|<textarea><div class="panel panel-primary"><h4>ΙΣΘΜΊΑ</h4><img src="image-bridge-always-close.php?86"></div></textarea><div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?78"></div>
a panel-primary opening div has a quoted greater-than sign before class|image-bridge-open-no-schedule.php?79|<div title="a>b" class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><div class="panel-body"><img src="image-bridge-open-no-schedule.php?79"></div></div>
an inner div attribute contains quoted greater-than and closing div tags|image-bridge-open-no-schedule.php?80|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><div title="a></div></div>b">ok</div><div class="panel-body"><img src="image-bridge-open-no-schedule.php?80"></div></div>
a non-div span attribute contains a quoted closing div tag inside the panel|image-bridge-open-no-schedule.php?81|<div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><span title="</div>">note</span><img src="image-bridge-open-no-schedule.php?81"></div>
a decoy div has data-class panel-primary before the real panel-primary|image-bridge-open-no-schedule.php?82|<div data-class="panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-always-close.php?85"></div><div class="panel panel-primary"><h4><b>ΙΣΘΜΊΑ</b></h4><img src="image-bridge-open-no-schedule.php?82"></div>
'@ -split '\r?\n' | Where-Object -FilterScript { $_ } | ForEach-Object -Process {
                $parts = $_ -split '\|', 3
                @{ Case = $parts[0]; Expected = $parts[1]; Html = $parts[2] }
            }
        ) -Test {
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

        It -Name 'Strips inline comments when Select-BridgePanelScopeHtml is invoked directly without SkipCommentStrip' -Test {
            $fragment = '<!-- </div> --><h4>Ισθμία</h4><img src="image-bridge-open-no-schedule.php?99"></div><div class="footer"><img src="image-bridge-always-close.php?1"></div>'
            $scoped = Select-BridgePanelScopeHtml -BlockHtml $fragment
            $scoped | Should -Match -RegularExpression 'image-bridge-open-no-schedule\.php\?99'
            $scoped | Should -Not -Match -RegularExpression 'image-bridge-always-close'
        }
        It -Name 'Preserves sticky panel-body tracking across nested divs and avoids returning null when panel cache is uninitialized' -Test {
            $nestedPanel = '<div class="panel-heading"><h4>Ισθμία</h4></div><div class="panel-body"><div class="inner"><img src="image-bridge-open-no-schedule.php?7"></div></div></div><div class="panel-body"><img src="image-bridge-always-close.php?9"></div>'
            $scoped = Select-BridgePanelScopeHtml -BlockHtml $nestedPanel -SkipCommentStrip
            $scoped | Should -Match -RegularExpression 'image-bridge-open-no-schedule\.php\?7'
            $scoped | Should -Not -Match -RegularExpression 'image-bridge-always-close'

            $html = '<div class="panel panel-primary"><div class="panel-heading"><h4>Ισθμία</h4></div><div class="panel-body"><img src="image-bridge-open-no-schedule.php?5"></div></div>'
            $script:LastParsedPanelBlocks = $null
            $script:LastParsedHtml = $html
            $blocks = Get-BridgePanelBlockList -HtmlContent $html
            $blocks | Should -Not -BeNullOrEmpty
            $blocks.Count | Should -Be -ExpectedValue 1
        }

        It -Name 'Handles Bootstrap panel-collapse, heading attributes, notice panels, HTML5 comments, and PNG query strings' -Test {
            $collapseHtml = '<div class="panel panel-primary"><div class="panel-heading"><h4>Ποσειδωνία</h4></div><div class="panel-collapse collapse in"><div class="card-footer" data-class="panel-footer"><div class="panel-body"><img src="image-bridge-open-no-schedule.php?fallback=placeholder.png"></div></div></div></div>'
            $collapseRes = @(Get-BridgeImage -Configuration $script:Config -HtmlContent $collapseHtml -Location 'poseidonia')
            $collapseRes.Count | Should -Be -ExpectedValue 1
            $collapseRes[0].src | Should -BeExactly -ExpectedValue 'image-bridge-open-no-schedule.php?fallback=placeholder.png'

            $headingAttrHtml = '<div class="panel panel-primary"><h4><span data-other="Ποσειδωνία">Ισθμία</span></h4><img src="image-bridge-always-close.php?999"></div><div class="panel panel-primary"><h4>Ποσειδωνία</h4><img src="image-bridge-open-no-schedule.php?111"></div>'
            $headingAttrRes = @(Get-BridgeImage -Configuration $script:Config -HtmlContent $headingAttrHtml -Location 'poseidonia')
            $headingAttrRes.Count | Should -Be -ExpectedValue 1
            $headingAttrRes[0].src | Should -BeExactly -ExpectedValue 'image-bridge-open-no-schedule.php?111'

            $noticeThenReal = '<div class="panel panel-primary"><h4>Ενημέρωση Ποσειδωνία</h4><p>Ανακοίνωση</p></div><div class="panel panel-primary"><h4>Ποσειδωνία</h4><img src="image-bridge-open-no-schedule.php?222"></div>'
            $noticeRes = @(Get-BridgeImage -Configuration $script:Config -HtmlContent $noticeThenReal -Location 'poseidonia')
            $noticeRes.Count | Should -Be -ExpectedValue 1
            $noticeRes[0].src | Should -BeExactly -ExpectedValue 'image-bridge-open-no-schedule.php?222'

            $emptyMatchHtml = '<div class="panel panel-primary"><h4>Ποσειδωνία</h4><p>Χωρίς εικόνες</p></div>'
            @(Get-BridgeImage -Configuration $script:Config -HtmlContent $emptyMatchHtml -Location 'poseidonia').Count | Should -Be -ExpectedValue 0

            $abruptHtml = '<!--><!---><div class="panel panel-primary"><h4>Ποσειδωνία</h4><img src="image-bridge-open-no-schedule.php?333"></div><!-- footer --!>'
            $abruptRes = @(Get-BridgeImage -Configuration $script:Config -HtmlContent $abruptHtml -Location 'poseidonia')
            $abruptRes.Count | Should -Be -ExpectedValue 1
            $abruptRes[0].src | Should -BeExactly -ExpectedValue 'image-bridge-open-no-schedule.php?333'

            $apostropheHtml = '<div title="a < b"></div><p>x <y''s note</p><!-- <div class="panel panel-primary"><h4>Ποσειδωνία</h4><img src="image-bridge-always-close.php?99"></div> --><p>bridge''s ok</p><div class="panel panel-primary"><h4>Ποσειδωνία</h4><img src="image-bridge-open-no-schedule.php?444"></div>'
            $apostropheRes = @(Get-BridgeImage -Configuration $script:Config -HtmlContent $apostropheHtml -Location 'poseidonia')
            $apostropheRes.Count | Should -Be -ExpectedValue 1
            $apostropheRes[0].src | Should -BeExactly -ExpectedValue 'image-bridge-open-no-schedule.php?444'

            $trailingPngHtml = '<div class="panel panel-primary"><h4>Ποσειδωνία</h4><img src="image-bridge-open-no-schedule.php/decoy.png "></div>'
            @(Get-BridgeImage -Configuration $script:Config -HtmlContent $trailingPngHtml -Location 'poseidonia').Count | Should -Be -ExpectedValue 0
        }

        It -Name 'Handles unquoted self-closing src, HTML entities, initial-accented Ίσθμια, unquoted panel-primary, and template or noscript blocks' -Test {
            $unquotedHtml = '<div class=panel-primary><h3>Ίσθμια</h3><img src=image-bridge-open-no-schedule.php/></div>'
            $unquotedRes = @(Get-BridgeImage -Configuration $script:Config -HtmlContent $unquotedHtml -Location 'isthmia')
            $unquotedRes.Count | Should -Be -ExpectedValue 1
            $unquotedRes[0].src | Should -BeExactly -ExpectedValue 'image-bridge-open-no-schedule.php'

            $entityHtml = '<div class="panel panel-primary"><h4>Ποσειδωνία</h4><img src="image-bridge-open-with-schedule-posidonia.php?t=1&amp;v=2"></div>'
            $entityRes = @(Get-BridgeImage -Configuration $script:Config -HtmlContent $entityHtml -Location 'poseidonia')
            $entityRes.Count | Should -Be -ExpectedValue 1
            $entityRes[0].src | Should -BeExactly -ExpectedValue 'image-bridge-open-with-schedule-posidonia.php?t=1&v=2'

            $templateHtml = '<template><div class="panel panel-primary"><h3>Ισθμία</h3><img src="image-bridge-always-close.php"></div></template><noscript><div class="panel panel-primary"><h3>Ισθμία</h3><img src="image-bridge-always-close.php?2"></div></noscript><div class="panel panel-primary"><h3>Ισθμία</h3><img src="image-bridge-open-no-schedule.php?ok"></div>'
            $templateRes = @(Get-BridgeImage -Configuration $script:Config -HtmlContent $templateHtml -Location 'isthmia')
            $templateRes.Count | Should -Be -ExpectedValue 1
            $templateRes[0].src | Should -BeExactly -ExpectedValue 'image-bridge-open-no-schedule.php?ok'

            $cmdInfo = Get-Command -Name Get-BridgeImage
            $cmdInfo.OutputType[0].Type | Should -Be -ExpectedValue ([PSCustomObject[]])

            $singlePanelHtml = '<div class="panel panel-primary"><h3>Ισθμία</h3><img src="image-bridge-open-no-schedule.php?single"></div>'
            $firstPanels = Get-BridgePanelBlockList -HtmlContent $singlePanelHtml
            $firstPanels -is [string[]] | Should -BeTrue
            $firstPanels.Count | Should -Be -ExpectedValue 1
            $cachedPanels = Get-BridgePanelBlockList -HtmlContent $singlePanelHtml
            $cachedPanels -is [string[]] | Should -BeTrue
            $cachedPanels.Count | Should -Be -ExpectedValue 1
        }
    }
}
