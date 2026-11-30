# Install apps (src\Modules\Kits.ps1). Dot-sourced by tests\Run-Tests.ps1. Faked here: winget
# (Invoke-PcWinget), who is signed in and who runs PitCrew, the log, and the closing of apps an
# installer opened as administrator. The installs use made-up winget ids (PitCrewTest.*) from
# fixture catalogs under $testData, so even a call that reached the real winget would find nothing;
# and the real winget and the real closing must still refuse under the test redirect. Also tested
# here: how winget is waited for and found (src\Modules\Updates.ps1), with harmless programs and a
# faked package list.

if (-not (Get-Command Get-PcKitCatalog -ErrorAction SilentlyContinue)) { . (Join-Path $root 'src\Modules\Kits.ps1') }

$script:KtSaved = @{}
foreach ($name in 'Invoke-PcWinget', 'Get-PcInteractiveUserSid', 'Get-PcCurrentUserSid', 'Write-PcLog', 'Close-PcKitElevatedApps') {
    $script:KtSaved[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock
}
$script:KtDir = Join-Path $testData 'kits'
[void][IO.Directory]::CreateDirectory($script:KtDir)

function New-KtFile([string]$Name, [string]$Text) {
    $path = Join-Path $script:KtDir $Name
    [IO.File]::WriteAllText($path, $Text, (New-Object Text.UTF8Encoding $false))
    return $path
}

function New-KtCmd([string]$Line) {
    # A harmless command line for cmd.exe; "ping -n N 127.0.0.1" waits about N-1 seconds
    New-Object Diagnostics.ProcessStartInfo (Join-Path $env:SystemRoot 'System32\cmd.exe'), ('/d /s /c "' + $Line + '"')
}

# The fakes: every winget call is recorded; "list" answers with the table set by the test, and
# "install" with the exit code set for its id (0 by default)
$script:KtCurrent = 'S-1-5-21-1000-2000-3000-1001'
$script:KtInteractive = $script:KtCurrent
$script:KtCalls = New-Object System.Collections.Generic.List[string]
$script:KtWaits = New-Object System.Collections.Generic.List[int]
$script:KtCloseCalls = New-Object System.Collections.Generic.List[string]
$script:KtLog = New-Object System.Collections.Generic.List[string]
$script:KtSeen = New-Object System.Collections.Generic.List[string]
$script:KtCodes = @{}
$script:KtListOutput = ''
$script:KtListExit = 0
$script:KtSync = $null
$script:KtLastId = ''
$script:KtInvokedAt = [DateTime]::MinValue
function script:Get-PcInteractiveUserSid { $script:KtInteractive }
function script:Get-PcCurrentUserSid { $script:KtCurrent }
function script:Write-PcLog { param([string]$Message, [string]$Level = 'Info') $script:KtLog.Add("$Level $Message") }
function script:Invoke-PcWinget([string[]]$Arguments, [int]$TimeoutSec, [int]$WaitSec) {
    $script:KtCalls.Add(($Arguments -join ' '))
    if ($Arguments[0] -eq 'list') { return [pscustomobject]@{ ExitCode = $script:KtListExit; Output = $script:KtListOutput; TimedOut = $false } }
    $id = $Arguments[[array]::IndexOf($Arguments, '--id') + 1]
    $script:KtLastId = $id
    $script:KtWaits.Add($WaitSec)
    $script:KtInvokedAt = [DateTime]::UtcNow
    if ($script:KtSync) { $script:KtSeen.Add(('{0}|{1}' -f $script:KtSync.Status, $script:KtSync.Percent)) }
    if ($id -eq 'PitCrewTest.Throws') { throw 'fake: winget is not there' }
    if ($id -eq 'PitCrewTest.Slow') { return [pscustomobject]@{ ExitCode = $null; Output = ''; TimedOut = $true } }
    if ($id -eq 'PitCrewTest.CancelAfter' -and $script:KtSync) { $script:KtSync.Cancel = $true }
    $code = if ($script:KtCodes.ContainsKey($id)) { $script:KtCodes[$id] } else { 0 }
    [pscustomobject]@{ ExitCode = $code; Output = "Downloading...`r`n  -`r  \`r`nInstaller failed for $id`r`n"; TimedOut = $false }
}
function script:Close-PcKitElevatedApps([datetime]$SinceUtc) {
    # Records which install it followed and whether its time mark was taken before winget ran
    $script:KtCloseCalls.Add(('{0}|{1}' -f $script:KtLastId, ($SinceUtc -le $script:KtInvokedAt)))
    if ($script:KtLastId -eq 'PitCrewTest.CloseFails') { throw 'fake: could not list processes' }
    if ($script:KtLastId -eq 'PitCrewTest.Elevated') { 'Elevated', 'ElevatedHelper' }
}

# Apps for the install tests, each standing for one answer of winget
$script:KtInstallCatalog = New-KtFile 'install.json' @'
{
  "apps": [
    { "id": "one", "winget": "PitCrewTest.One", "name": "One", "category": "utilities" },
    { "id": "two", "winget": "PitCrewTest.Two", "name": "Two", "category": "utilities" },
    { "id": "busy", "winget": "PitCrewTest.Busy", "name": "Busy", "category": "utilities" },
    { "id": "present", "winget": "PitCrewTest.Present", "name": "Present", "category": "utilities" },
    { "id": "throws", "winget": "PitCrewTest.Throws", "name": "Throws", "category": "utilities" },
    { "id": "cancelafter", "winget": "PitCrewTest.CancelAfter", "name": "Cancel after", "category": "utilities" },
    { "id": "reboot", "winget": "PitCrewTest.Reboot", "name": "Reboot", "category": "utilities" },
    { "id": "slow", "winget": "PitCrewTest.Slow", "name": "Slow", "category": "utilities" },
    { "id": "elevated", "winget": "PitCrewTest.Elevated", "name": "Elevated", "category": "chat" },
    { "id": "closefails", "winget": "PitCrewTest.CloseFails", "name": "Close fails", "category": "chat" }
  ],
  "kits": []
}
'@

try {
    Test-Case 'kits: the catalog leaves out bad entries, logs why, and keeps the rest' {
        $path = New-KtFile 'fixture.json' @'
{
  "apps": [
    { "id": "one", "winget": "PitCrewTest.One", "name": "One", "category": "utilities", "description": { "en": "First app", "pt-BR": "Primeiro app" } },
    { "id": "two", "winget": "PitCrewTest.Two", "name": { "en": "Two", "pt-BR": "Dois" }, "category": "games", "description": { "en": "Second app" } },
    { "id": "bad-winget", "winget": "PitCrewTest.Bad id", "name": "Bad", "category": "utilities" },
    { "id": "quote", "winget": "x\"y", "name": "Quote", "category": "utilities" },
    { "id": "option", "winget": "--override", "name": "Option", "category": "utilities" },
    { "id": "short-option", "winget": "-h", "name": "Short option", "category": "utilities" },
    { "id": "not-ascii", "winget": "Vendor.\u00dcnicode", "name": "Not ASCII", "category": "utilities" },
    { "id": "one", "winget": "PitCrewTest.OneAgain", "name": "One again", "category": "utilities" },
    { "id": "same-winget", "winget": "PitCrewTest.One", "name": "Same winget", "category": "utilities" },
    { "id": "odd", "winget": "PitCrewTest.Odd", "name": "Odd", "category": "weird" },
    { "id": "Upper", "winget": "PitCrewTest.Upper", "name": "Upper", "category": "utilities" },
    { "id": "nameless", "winget": "PitCrewTest.Nameless", "category": "utilities" },
    { "id": "three", "winget": "PitCrewTest.Three", "name": "Three", "category": "creative" }
  ],
  "kits": [
    { "id": "starter", "name": { "en": "Starter", "pt-BR": "Inicial" }, "description": { "en": "To begin" }, "apps": ["one", "missing", "two", "one", "odd"] },
    { "id": "ghost", "name": { "en": "Ghost" }, "apps": ["missing", "bad-winget"] },
    { "id": "starter", "name": { "en": "Starter again" }, "apps": ["three"] },
    { "id": "nameless-kit", "apps": ["one"] }
  ]
}
'@
        $script:KtLog.Clear()
        $c = Get-PcKitCatalog -Path $path
        Assert-Equal 'one|two|three' ((@($c.Apps) | ForEach-Object Id) -join '|') 'only valid apps, the first of a duplicate id'
        Assert-Equal 'PitCrewTest.One|One|utilities|First app' ('{0}|{1}|{2}|{3}' -f $c.Apps[0].Winget, $c.Apps[0].Name, $c.Apps[0].Category, $c.Apps[0].Description) 'app shape'
        Assert-Equal 'starter' ((@($c.Kits) | ForEach-Object Id) -join '|') 'a kit left without apps, a duplicate kit and a kit without a name are dropped'
        Assert-Equal 'one|two' (@($c.Kits[0].Apps) -join '|') 'a kit keeps only catalog apps, once each, in order'
        Assert-Equal 'Starter|To begin' ('{0}|{1}' -f $c.Kits[0].Name, $c.Kits[0].Description) 'kit texts'
        $log = $script:KtLog -join "`n"
        foreach ($why in "app 'bad-winget' left out: bad winget id", "app 'quote' left out: bad winget id", "app 'option' left out: bad winget id",
            "app 'short-option' left out: bad winget id", "app 'not-ascii' left out: bad winget id", "app 'one' left out: id listed twice",
            "app 'same-winget' left out: winget id listed twice", "app 'odd' left out: unknown category 'weird'", "app 'Upper' left out: bad id",
            "app 'nameless' left out: no name", "kit 'starter' names an app that isn't in the catalog: 'missing'", "kit 'ghost' left out: no apps",
            "kit 'starter' left out: id listed twice", "kit 'nameless-kit' left out: no name") {
            Assert-True ($log.Contains($why)) "logged: $why"
        }
    }

    Test-Case 'kits: texts come in the current language, with English when one is missing' {
        $saved = $Pc.Language
        try {
            $Pc.Language = 'pt-BR'
            $c = Get-PcKitCatalog -Path (Join-Path $script:KtDir 'fixture.json')
            Assert-Equal 'Primeiro app|Dois|Second app|Inicial' ('{0}|{1}|{2}|{3}' -f $c.Apps[0].Description, $c.Apps[1].Name, $c.Apps[1].Description, $c.Kits[0].Name) 'pt-BR, falling back to en'
        } finally { $Pc.Language = $saved }
    }

    Test-Case "kits: a catalog that can't be read stops the page; one without entries is just empty" {
        foreach ($bad in (Join-Path $script:KtDir 'nowhere.json'), (New-KtFile 'broken.json' 'not json {')) {
            $threw = $false
            try { [void](Get-PcKitCatalog -Path $bad) } catch { $threw = $true }
            Assert-True $threw "unreadable: $bad"
        }
        $c = Get-PcKitCatalog -Path (New-KtFile 'bare.json' '{ "kits": [ { "id": "k", "name": "K", "apps": ["x"] } ] }')
        Assert-Equal '0|0' ('{0}|{1}' -f @($c.Apps).Count, @($c.Kits).Count) 'no apps, so no kits'
    }

    Test-Case 'kits: the real catalog loads whole, every app in a category, every text in every language' {
        $raw = Read-PcJson (Join-Path $root 'data\kits.json')
        $script:KtLog.Clear()
        $c = Get-PcKitCatalog
        Assert-Equal 0 $script:KtLog.Count "nothing left out: $($script:KtLog -join '; ')"
        Assert-Equal @($raw.apps).Count @($c.Apps).Count 'every app kept'
        Assert-Equal @($raw.kits).Count @($c.Kits).Count 'every kit kept'
        Assert-True (@($c.Apps).Count -ge 45 -and @($c.Apps).Count -le 60) "45 to 60 apps ($(@($c.Apps).Count))"
        foreach ($cat in $script:PcKitCategories) {
            Assert-True (@($c.Apps | Where-Object Category -eq $cat).Count -gt 0) "category $cat has apps"
            Assert-True ((Get-PcText "kits.cat.$cat") -ne "kits.cat.$cat") "category $cat has a text"
        }
        foreach ($k in @($c.Kits)) {
            $listed = @(@($raw.kits) | Where-Object id -eq $k.Id)[0]
            Assert-Equal @($listed.apps).Count @($k.Apps).Count "kit $($k.Id) keeps every app"
            Assert-True (@($k.Apps).Count -ge 5 -and @($k.Apps).Count -le 8) "kit $($k.Id) has 5 to 8 apps"
        }
        Assert-Equal 'essentials|gaming|work|dev|creative' ((@($c.Kits) | ForEach-Object Id) -join '|') 'the five kits'
        $languages = @(Get-ChildItem (Join-Path $root 'locales') -Filter *.json | ForEach-Object BaseName)
        Assert-Equal 8 $languages.Count 'eight languages'
        foreach ($a in @($raw.apps)) {
            Assert-True ($a.name -is [string] -and $a.name) "$($a.id) name"
            foreach ($lang in $languages) { Assert-True ([string]$a.description.$lang) "$($a.id) description in $lang" }
        }
        foreach ($k in @($raw.kits)) {
            foreach ($lang in $languages) { Assert-True ([string]$k.name.$lang -and [string]$k.description.$lang) "kit $($k.id) texts in $lang" }
        }
        # Rufus is only published as a portable copy, with no Start menu entry: not an app to install
        Assert-True (@($c.Apps | Where-Object Winget -eq 'Rufus.Rufus').Count -eq 0) 'no portable-only package'
    }

    Test-Case "kits: installed apps are read from winget's list by column position, in any language" {
        # Saved from a real "winget list --source winget": four columns, Available blank in most
        # rows, a package listed twice, a "+" in an id and a version with a space
        $script:KtListOutput = @(
            'Name                                                         Id                                Version          Available'
            '-----------------------------------------------------------------------------------------------------------------------------'
            '@BIOS                                                        GIGABYTE.BIOS                     4.24.0130.1      4.26.0930.1'
            'Claude                                                       Anthropic.Claude                  7.37095.0.0      '
            'DirectX                                                      Microsoft.DirectX                 9.29.1977.0      '
            'DirectX                                                      Microsoft.DirectX                 9.29.1977.0      '
            'Microsoft Visual C++ v14 Redistributable (x86) - 14.51.36247 Microsoft.VCRedist.2015+.x86      14.51.36247.0    14.52.37029.0'
            'Obsidian                                                     Obsidian.Obsidian                 1.15.1           '
            'Steam                                                        Valve.Steam                       2.10.91.91       '
            'WindowsAppRuntime.1.8                                        Microsoft.WindowsAppRuntime.1.8   < 1.8.12         ') -join "`r`n"
        $script:KtListExit = 0
        $l = Get-PcInstalledWingetIds
        Assert-Equal 'GIGABYTE.BIOS|Anthropic.Claude|Microsoft.DirectX|Microsoft.VCRedist.2015+.x86|Obsidian.Obsidian|Valve.Steam|Microsoft.WindowsAppRuntime.1.8' (@($l.Ids) -join '|') 'rows without an update are read too; each id once'
        Assert-True $l.Complete 'the whole list was read'
        # Nothing to update: winget leaves the Available column out
        $script:KtListOutput = @(
            ('Name'.PadRight(14) + 'Id'.PadRight(21) + 'Version')
            ('-' * 42)
            ('Firefox'.PadRight(14) + 'Mozilla.Firefox'.PadRight(21) + '160.0.1')
            ('7-Zip 26.06'.PadRight(14) + '7zip.7zip'.PadRight(21) + '26.06')) -join "`r`n"
        $l = Get-PcInstalledWingetIds
        Assert-Equal 'Mozilla.Firefox|7zip.7zip|True' ('{0}|{1}' -f (@($l.Ids) -join '|'), $l.Complete) 'three columns'
        # Five columns, with Source
        $script:KtListOutput = @(
            ('Name'.PadRight(12) + 'Id'.PadRight(18) + 'Version'.PadRight(10) + 'Available'.PadRight(10) + 'Source')
            ('-' * 56)
            ('Git'.PadRight(12) + 'Git.Git'.PadRight(18) + '2.54.0'.PadRight(10) + '2.56.1'.PadRight(10) + 'winget')
            ('VLC'.PadRight(12) + 'VideoLAN.VLC'.PadRight(18) + '3.0.24'.PadRight(10) + ''.PadRight(10) + 'winget')) -join "`n"
        $l = Get-PcInstalledWingetIds
        Assert-Equal 'Git.Git|VideoLAN.VLC|True' ('{0}|{1}' -f (@($l.Ids) -join '|'), $l.Complete) 'five columns'
        # Portuguese, with a title of two words, a Chinese name (two cells a character), an id cut
        # short and a row whose emoji winget counts as two cells (this reader as one)
        $chinese = [string][char]0x4E2D + [char]0x6587 + [char]0x8F6F + [char]0x4EF6
        $emoji = 'Festa ' + [char]0x2705
        $pt = @(
            ('Nome'.PadRight(21) + 'Id'.PadRight(22) + 'Versão'.PadRight(9) + 'Versão disponível'.PadRight(18) + 'Origem')
            ('-' * 76)
            ('Git'.PadRight(21) + 'Git.Git'.PadRight(22) + '2.54.0'.PadRight(9) + '2.56.1'.PadRight(18) + 'winget')
            ($chinese + (' ' * 13) + 'Vendor.Chinese'.PadRight(22) + '1.0'.PadRight(9) + ''.PadRight(18) + 'winget')
            ('Programa Comprido'.PadRight(21) + ('Vendor.VeryLongIdent' + [char]0x2026).PadRight(22) + '3.0'.PadRight(9) + ''.PadRight(18) + 'winget')
            ($emoji + (' ' * 13) + 'Fun.Party'.PadRight(22) + '1.0'.PadRight(9) + ''.PadRight(18) + 'winget')
            ('Zed'.PadRight(21) + 'Zed.Zed'.PadRight(22) + '0.1'.PadRight(9) + '0.2'.PadRight(18) + 'winget')
            ''
            'Outra mensagem do winget.') -join "`r`n"
        $script:KtListOutput = $pt
        $l = Get-PcInstalledWingetIds
        Assert-Equal 'Git.Git|Vendor.Chinese|Zed.Zed' (@($l.Ids) -join '|') 'wide characters keep the columns; the cut id and the unreadable row are left out'
        Assert-Equal $false $l.Complete 'incomplete, so no app is said to be missing for sure'
        # A progress spinner rewritten with carriage returns before the table
        $script:KtListOutput = "  -`r  \`r  |`r" + $pt
        Assert-Equal 'Git.Git|Vendor.Chinese|Zed.Zed' (@((Get-PcInstalledWingetIds).Ids) -join '|') 'spinner ignored'
    }

    Test-Case "kits: the list comes from winget's community catalog, and an error is not an empty list" {
        $script:KtCalls.Clear()
        $script:KtListOutput = 'No installed package found matching input criteria.'; $script:KtListExit = -1978335212
        $sync = [hashtable]::Synchronized(@{ Status = '' })
        $l = Get-PcInstalledWingetIds -Sync $sync
        Assert-Equal '0|True' ('{0}|{1}' -f @($l.Ids).Count, $l.Complete) 'nothing installed from the catalog'
        Assert-Equal 'list --source winget --disable-interactivity --accept-source-agreements' $script:KtCalls[0] 'arguments'
        Assert-Equal (Get-PcText 'kits.checking') $sync.Status 'status while winget answers'
        $script:KtListOutput = "Failed when searching source: winget`r`nAn unexpected error occurred"; $script:KtListExit = -1978335217
        $threw = ''
        try { [void](Get-PcInstalledWingetIds) } catch { $threw = $_.Exception.Message }
        Assert-True ($threw -like '*0x8A15000F*searching source*') "a winget error is shown ($threw)"
    }

    Test-Case 'kits: every winget code has a result, and each result a text' {
        $codes = [ordered]@{
            '0' = 'installed'; '-1978335135' = 'alreadyInstalled'; '0x8A15002B' = 'alreadyInstalled'; '2316632333' = 'alreadyInstalled'
            '0x8A15010E' = 'alreadyInstalled'; '0x8A15004F' = 'alreadyInstalled'; '0x8A150050' = 'alreadyInstalled'; '0x8A150068' = 'alreadyInstalled'
            '0x8A15008E' = 'alreadyInstalled'; '0x8A150114' = 'alreadyInstalled'; '0x8A15007D' = 'alreadyInstalled'
            '0x8A150010' = 'notApplicable'; '0x8A150113' = 'notApplicable'; '0x8A150109' = 'restartToFinish'
            '0x8A15010B' = 'restarting'; '0x8A150101' = 'inUse'; '0x8A150103' = 'inUse'; '0x8A150102' = 'busy'; '0x8A15006D' = 'busy'
            '0x8A150107' = 'noNetwork'; '0x8A150008' = 'downloadFailed'; '0x8A150086' = 'downloadFailed'; '0x8A150105' = 'diskFull'
            '0x8A15010F' = 'blocked'; '0x8A15003A' = 'blocked'; '0x8A15010C' = 'cancelled'; '0x8A150011' = 'hashMismatch'
            '0x8A15002D' = 'securityCheck'; '0x8A150060' = 'securityCheck'; '0x8A150104' = 'missingDependency'; '0x8A150110' = 'missingDependency'
            '0x8A150056' = 'adminContext'; '0x8A15010A' = 'restartFirst'; '0x8A150014' = 'notFound'
            '0x8A150017' = 'notFound'; '12345' = 'failed'; '1603' = 'failed'
        }
        foreach ($k in $codes.Keys) {
            $code = if ($k -like '0x*') { [int64][Convert]::ToUInt32($k.Substring(2), 16) } else { [int64]$k }
            Assert-Equal $codes[$k] (Get-PcKitResult $code) "code $k"
        }
        # Whatever either table can answer is a known result with a text in English
        $reachable = @(@($script:PcKitInstallResults.Keys) + @($script:PcWingetResults.Keys) | ForEach-Object { Get-PcKitResult $_ }) + 'installed', 'skipped', 'failed', 'timeout'
        foreach ($r in $reachable | Sort-Object -Unique) { Assert-True ($script:PcKitResultNames -ccontains $r) "result $r is listed" }
        foreach ($r in $script:PcKitResultNames) { Assert-True ((Get-PcText "kits.result.$r") -ne "kits.result.$r") "result $r has a text" }
        Assert-True ((Get-PcText 'kits.result.failed' -FormatArgs '0x00000001') -like '*0x00000001*') 'the failed text shows the code'
        Assert-True ((Get-PcText 'kits.closedElevated' -FormatArgs 'Discord') -like '*Discord*') 'the closed-app text names the app'
        Assert-True ($script:PcKitResultNames -ccontains 'alreadyInstalled' -and $script:PcKitResultNames -ccontains 'installed') '"already installed" is its own result, not "installed"'
    }

    Test-Case 'kits: only catalog apps reach winget, once each, in the order given, with exact arguments' {
        $script:KtCalls.Clear(); $script:KtLog.Clear(); $script:KtSeen.Clear(); $script:KtWaits.Clear(); $script:KtCloseCalls.Clear()
        $script:KtCodes = @{ 'PitCrewTest.Busy' = -1978334975; 'PitCrewTest.Present' = -1978335189 }
        $script:KtSync = [hashtable]::Synchronized(@{ Status = '' })
        $r = @(Install-PcKitApps -Ids 'one', 'nope', 'busy', 'ONE', 'present', 'throws', 'one', 'two', 'nope' -Sync $script:KtSync -Path $script:KtInstallCatalog)
        Assert-Equal 'PitCrewTest.One|PitCrewTest.Busy|PitCrewTest.Present|PitCrewTest.Throws|PitCrewTest.Two' (($script:KtCalls | ForEach-Object { ($_ -split ' ')[2] }) -join '|') 'catalog apps only, each once, in order'
        Assert-Equal 'install --id PitCrewTest.One --exact --source winget --silent --accept-package-agreements --accept-source-agreements --disable-interactivity' $script:KtCalls[0] 'exact id, community catalog, silent, agreements accepted'
        Assert-Equal '3600|3600|3600|3600|3600' ($script:KtWaits -join '|') 'each install is waited for at most an hour'
        Assert-Equal 'one:installed|nope:failed|busy:inUse|present:alreadyInstalled|throws:failed|two:installed' (($r | ForEach-Object { '{0}:{1}' -f $_.Id, $_.Result }) -join '|') 'one result each'
        Assert-Equal 'Id|Winget|Name|Result|ExitCode|Error|ClosedElevated' ($r[0].PSObject.Properties.Name -join '|') 'result shape'
        Assert-Equal 'PitCrewTest.One|One|0|False' ('{0}|{1}|{2}|{3}' -f $r[0].Winget, $r[0].Name, $r[0].ExitCode, $r[0].ClosedElevated) 'what was installed'
        Assert-Equal '|nope|' ('{0}|{1}|{2}' -f $r[1].Winget, $r[1].Name, $r[1].ExitCode) 'an unknown id is named as given and never run'
        Assert-Equal '-1978334975' ([string]$r[2].ExitCode) 'exit code kept'
        Assert-Equal '|fake: winget is not there' ('{0}|{1}' -f $r[4].ExitCode, $r[4].Error) 'a winget that fails to start is reported, and the rest goes on'
        Assert-Equal 'PitCrewTest.One|True;PitCrewTest.Busy|True;PitCrewTest.Present|True;PitCrewTest.Two|True' ($script:KtCloseCalls -join ';') 'after every install that ran, apps it opened as administrator are looked for, from a time taken before winget started'
        $expected = @(for ($i = 1; $i -le 5; $i++) {
                '{0}|{1}' -f (Get-PcText 'kits.progress' -FormatArgs $i, 5, @('One', 'Busy', 'Present', 'Throws', 'Two')[$i - 1]), (20 * ($i - 1))
            })
        Assert-Equal ($expected -join ';') ($script:KtSeen -join ';') 'progress: i of n with the name, percent before each app'
        $log = $script:KtLog -join "`n"
        Assert-True ($log -match 'Warn Install PitCrewTest\.Busy: inUse \(0x8A150101\): .*Installer failed for PitCrewTest\.Busy') 'the end of what winget printed is logged on failure'
        Assert-True ($log -match 'Info Install PitCrewTest\.One: installed \(0x00000000\)') 'success logged without the output'
        Assert-True ($log -match 'Warn Install nope: not in the catalog') 'an unknown id is logged'
    }

    Test-Case 'kits: an app its installer opened as administrator is reported closed; a failed check never fails the install' {
        $script:KtCalls.Clear(); $script:KtLog.Clear(); $script:KtCloseCalls.Clear()
        $script:KtCodes = @{}
        $script:KtSync = $null
        $r = @(Install-PcKitApps -Ids 'elevated', 'closefails' -Path $script:KtInstallCatalog)
        Assert-Equal 'elevated:installed:True|closefails:installed:False' (($r | ForEach-Object { '{0}:{1}:{2}' -f $_.Id, $_.Result, $_.ClosedElevated }) -join '|') 'closed, so the page can say to open it again'
        $log = $script:KtLog -join "`n"
        Assert-True ($log -match 'Install PitCrewTest\.Elevated: closed Elevated, ElevatedHelper') 'what was closed is logged'
        Assert-True ($log -match "Install PitCrewTest\.CloseFails: couldn't look for apps opened as administrator: fake") 'a failed look is logged'
    }

    Test-Case 'kits: cancelling, an installer restarting the PC or one still running after an hour leaves the rest skipped' {
        $script:KtCalls.Clear()
        $script:KtCodes = @{ 'PitCrewTest.Reboot' = -1978334965 }
        $script:KtSync = [hashtable]::Synchronized(@{ Status = ''; Cancel = $false })
        $r = @(Install-PcKitApps -Ids 'one', 'cancelafter', 'two', 'nope' -Sync $script:KtSync -Path $script:KtInstallCatalog)
        Assert-Equal 'one:installed|cancelafter:installed|two:skipped|nope:failed' (($r | ForEach-Object { '{0}:{1}' -f $_.Id, $_.Result }) -join '|') 'cancel stops before the next app'
        Assert-Equal 2 $script:KtCalls.Count 'nothing ran after the cancel'
        $script:KtCalls.Clear()
        $script:KtSync = $null
        $r = @(Install-PcKitApps -Ids 'reboot', 'one' -Path $script:KtInstallCatalog)
        Assert-Equal 'reboot:restarting|one:skipped' (($r | ForEach-Object { '{0}:{1}' -f $_.Id, $_.Result }) -join '|') 'the rest waits for the restart'
        Assert-Equal 1 $script:KtCalls.Count 'nothing ran after the restart started'
        $script:KtCalls.Clear(); $script:KtCloseCalls.Clear(); $script:KtLog.Clear()
        $r = @(Install-PcKitApps -Ids 'slow', 'one' -Path $script:KtInstallCatalog)
        Assert-Equal 'slow:timeout:|one:skipped:' (($r | ForEach-Object { '{0}:{1}:{2}' -f $_.Id, $_.Result, $_.ExitCode }) -join '|') 'stopped waiting; the next would only find winget busy'
        Assert-Equal 1 $script:KtCalls.Count 'nothing ran after it'
        Assert-Equal 0 $script:KtCloseCalls.Count "a running installer's processes are left alone"
        Assert-True (($script:KtLog -join "`n") -match 'Install PitCrewTest\.Slow: still running after 3600 s') 'logged'
    }

    Test-Case 'kits: no ids, nothing happens' {
        $script:KtCalls.Clear()
        $script:KtInteractive = $null
        try {
            Assert-Equal 0 @(Install-PcKitApps -Ids @() -Path $script:KtInstallCatalog).Count 'no results, no error'
            Assert-Equal 0 $script:KtCalls.Count 'winget never ran'
        } finally { $script:KtInteractive = $script:KtCurrent }
    }

    Test-Case "kits: nothing is listed or installed unless the account signed in provably is the one running PitCrew" {
        $script:KtCalls.Clear()
        try {
            foreach ($who in $null, 'S-1-5-21-1000-2000-3000-500') {
                $script:KtInteractive = $who
                foreach ($call in { Install-PcKitApps -Ids 'one' -Path $script:KtInstallCatalog }, { Get-PcInstalledWingetIds }) {
                    $message = ''
                    try { [void](& $call) } catch { $message = $_.Exception.Message }
                    Assert-Equal (Get-PcText 'kits.otherUser') $message "refused with the reason (signed in: '$who')"
                }
            }
            Assert-Equal 0 $script:KtCalls.Count 'winget never ran'
        } finally { $script:KtInteractive = $script:KtCurrent }
    }

    Test-Case "kits: only an elevated app started by the install, in this session, from the user's AppData is picked to close" {
        $since = New-Object DateTime 2026, 11, 30, 12, 0, 0, ([DateTimeKind]::Utc)
        $new = $since.AddSeconds(5)
        $local = 'C:\Users\me\AppData\Local'
        $roots = @($local, 'C:\Users\me\AppData\Roaming')
        $exclude = @("$local\Temp\")
        $make = { param($Id, $Path, $Session = 1, $Start = $new, $Elevated = $true) [pscustomobject]@{ Id = $Id; Name = "p$Id"; SessionId = $Session; Path = $Path; StartUtc = $Start; Elevated = $Elevated } }
        $procs = @(
            (& $make 1 "$local\Discord\app-1.0.9270\Discord.exe")
            (& $make 2 'C:\Users\me\AppData\Roaming\Telegram Desktop\Telegram.exe')
            (& $make 3 "$local\Other\other.exe" 2)
            (& $make 4 "$local\Before\before.exe" 1 $since.AddSeconds(-5))
            (& $make 5 "$local\Plain\plain.exe" 1 $new $false)
            (& $make 6 "$local\Unknown\unknown.exe" 1 $new $null)
            (& $make 7 "$local\Temp\WinGet\Setup.exe")
            (& $make 8 'C:\Program Files\App\app.exe')
            (& $make 9 'C:\Users\me\AppData\LocalLow\low.exe')
            (& $make 10 "$local\..\..\Public\escape.exe")
            (& $make 11 $null)
            (& $make 12 "$local\NoStart\nostart.exe" 1 $null)
            $null)
        Assert-Equal '1|2' ((@(Select-PcKitLaunched $procs $since 1 $roots $exclude) | ForEach-Object Id) -join '|') 'another session, older, not elevated, unknown, the installer itself, Program Files, a look-alike folder and a path that climbs out are all left alone'
    }

    Test-Case 'kits: process facts are read through a query-only handle' {
        Initialize-PcKitNative
        $me = Get-Process -Id $PID
        $f = [PitCrew.KitProcess]::Query($PID)
        Assert-True ([string]::Equals($f.Path, $me.Path, [StringComparison]::OrdinalIgnoreCase)) "image path ($($f.Path))"
        Assert-True ([Math]::Abs(($f.StartUtc - $me.StartTime.ToUniversalTime()).TotalSeconds) -lt 2) 'start time'
        Assert-Equal ([bool](Test-PcAdmin)) ([bool]$f.Elevated) 'elevated exactly when PitCrew has administrator rights'
        Assert-Equal $null ([PitCrew.KitProcess]::Query(0)) 'a process that cannot be opened'
    }

    Test-Case 'kits: an install is waited for within a bound and never cut short; its output only briefly' {
        $r = Invoke-PcCapturedProcess (New-KtCmd 'echo hello& exit 2')
        Assert-Equal 'hello|2|False' ('{0}|{1}|{2}' -f $r.Output.Trim(), $r.ExitCode, $r.TimedOut) 'an ordinary run'
        # Still running after the bound: PitCrew stops waiting, and the program goes on to the end
        $marker = Join-Path $script:KtDir 'finished.txt'
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-PcCapturedProcess (New-KtCmd "ping -n 4 127.0.0.1 >nul & echo done>`"$marker`"") -WaitSec 1
        Assert-True ($r.TimedOut -and $null -eq $r.ExitCode) 'timed out'
        Assert-True ($watch.Elapsed.TotalSeconds -lt 3) "stopped waiting after the bound ($([int]$watch.Elapsed.TotalSeconds) s)"
        $until = (Get-Date).AddSeconds(20)
        while (-not (Test-Path -LiteralPath $marker) -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 200 }
        Assert-True (Test-Path -LiteralPath $marker) 'the program was left to finish, not ended'
        # A program it started inherits the output pipe and holds it open: not waited for
        $watch.Restart()
        $r = Invoke-PcCapturedProcess (New-KtCmd 'start /b ping -n 9 127.0.0.1 & exit 5') -OutputWaitSec 2
        Assert-Equal '5|False' ('{0}|{1}' -f $r.ExitCode, $r.TimedOut) 'the exit code still comes back'
        Assert-True ($watch.Elapsed.TotalSeconds -lt 6) "output awaited only briefly after the end ($([int]$watch.Elapsed.TotalSeconds) s)"
        # Read-only calls are still ended when they take too long
        $message = ''
        try { [void](Invoke-PcCapturedProcess (New-KtCmd 'ping -n 11 127.0.0.1 >nul') -TimeoutSec 1) } catch { $message = $_.Exception.Message }
        Assert-Equal (Get-PcText 'updates.timeout') $message 'a read-only call that takes too long'
    }

    Test-Case "kits: winget comes only from Microsoft's own App Installer, newest by version, inside WindowsApps" {
        # The cmdlet by its module name: an earlier test may have left a Get-AppxPackage fake behind
        $real = @(Appx\Get-AppxPackage -Name 'Microsoft.DesktopAppInstaller' -ErrorAction SilentlyContinue | Where-Object {
                $_.PublisherId -eq '8wekyb3d8bbwe' -and @('Store', 'System') -contains [string]$_.SignatureKind }) |
            Sort-Object { [version]$_.Version } -Descending | Select-Object -First 1
        $programFiles = if ($env:ProgramW6432) { $env:ProgramW6432 } else { [Environment]::GetFolderPath('ProgramFiles') }
        $noWinget = Get-PcText 'updates.noWinget'
        $script:KtAppx = @()
        $before = ${function:script:Get-AppxPackage}
        function script:Get-AppxPackage { [CmdletBinding()] param([string]$Name) $script:KtAppx }
        try {
            $refusal = { param($Packages) $script:KtAppx = $Packages; $m = ''; try { [void](Get-PcWingetPath) } catch { $m = $_.Exception.Message }; $m }
            Assert-Equal $noWinget (& $refusal @([pscustomobject]@{ PublisherId = '8wekyb3d8bbwe'; SignatureKind = 'Store'; Version = '1.0.0.0'; InstallLocation = (Join-Path $programFiles 'WindowsApps\..\PitCrewTest') })) 'a path that only looks like it is inside WindowsApps'
            if ($real) {
                $good = [pscustomobject]@{ PublisherId = '8wekyb3d8bbwe'; SignatureKind = 'Store'; Version = '1.10.0.0'; InstallLocation = $real.InstallLocation }
                $script:KtAppx = @([pscustomobject]@{ PublisherId = '8wekyb3d8bbwe'; SignatureKind = 'Store'; Version = '1.9.0.0'; InstallLocation = 'C:\PitCrewTest\nowhere' }, $good)
                Assert-Equal ([IO.Path]::GetFullPath((Join-Path $real.InstallLocation 'winget.exe'))) (Get-PcWingetPath) 'the newest by version (1.10 after 1.9)'
                foreach ($bad in @{ SignatureKind = 'Developer' }, @{ SignatureKind = 'Enterprise' }, @{ PublisherId = 'abcdefghijklm' }) {
                    # The same real, Microsoft-signed winget.exe, but not from Microsoft's own package
                    $p = $good.PSObject.Copy()
                    $p.Version = '99.0.0.0'
                    foreach ($k in $bad.Keys) { $p.$k = $bad[$k] }
                    Assert-Equal $noWinget (& $refusal @($p)) "not picked: $(($bad.Keys | ForEach-Object { '{0}={1}' -f $_, $bad[$_] }) -join ', ')"
                }
            } else { Write-Host '        App Installer not found: only the path check ran' -ForegroundColor DarkGray }
        } finally {
            # Left as found. ("function:script:Name" is not removed by Remove-Item; "function:\Name" is.)
            if ($before) { Set-Item -LiteralPath 'function:script:Get-AppxPackage' $before }
            else { Remove-Item -LiteralPath 'function:\Get-AppxPackage' -ErrorAction SilentlyContinue }
        }
    }

    Test-Case 'kits: winget and the closing of apps are only reached through guarded calls, which refuse in tests' {
        $refused = $false
        try { [void](& $script:KtSaved['Invoke-PcWinget'] -Arguments @('--version')) } catch { $refused = $_.Exception.Message -like '*Refusing to change the real system*' }
        Assert-True $refused 'the real winget is blocked in tests'
        $refused = $false
        try { [void](& $script:KtSaved['Close-PcKitElevatedApps'] -SinceUtc ([DateTime]::UtcNow)) } catch { $refused = $_.Exception.Message -like '*Refusing to change the real system*' }
        Assert-True $refused 'the real closing of apps is blocked in tests'
        $code = [IO.File]::ReadAllText((Join-Path $root 'src\Modules\Kits.ps1'))
        Assert-True ($code -notmatch 'Get-PcWingetPath|Invoke-PcCapturedProcess|Start-Process|ProcessStartInfo|winget\.exe') 'no other way to winget'
    }
} finally {
    foreach ($name in $script:KtSaved.Keys) { Set-Item -LiteralPath "function:script:$name" $script:KtSaved[$name] }
    $script:KtSync = $null
    Remove-Item -LiteralPath $script:KtDir -Recurse -Force -ErrorAction SilentlyContinue
}

Test-Case 'kits: the real winget, user checks, log and closing are back after the tests' {
    Assert-True ((${function:Invoke-PcWinget}).ToString() -match 'Assert-PcRealSystem') 'guarded winget'
    Assert-True ((${function:Get-PcInteractiveUserSid}).ToString() -match 'explorer\.exe') 'real signed-in user lookup'
    Assert-True ((${function:Get-PcCurrentUserSid}).ToString() -match 'WindowsIdentity') 'real current user'
    Assert-True ((${function:Write-PcLog}).ToString() -match 'AppendAllText') 'real log'
    Assert-True ((${function:Close-PcKitElevatedApps}).ToString() -match 'Assert-PcRealSystem') 'guarded closing'
}
