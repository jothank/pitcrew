# Install apps: pick programs from a short catalog of free, well-known apps (data\kits.json), or a
# ready-made kit, and install them in one go through winget. As with updates (Updates.ps1), PitCrew
# downloads nothing itself: winget fetches each installer from its community catalog and checks the
# file's hash before running it. Only apps in the catalog are installed, by their exact winget id.
#
# Every catalog entry was checked against microsoft/winget-pkgs: the id exists, and its installer
# runs from an administrator context (PitCrew always runs elevated) with no extra arguments.

# Category order on the page; each has a text "kits.cat.<category>"
$script:PcKitCategories = @('browser', 'chat', 'media', 'games', 'utilities', 'work', 'dev', 'creative')

# What a winget code means when installing, where that differs from updating (Updates.ps1). Without
# --no-upgrade, "install" on a package that is already there tries to upgrade it, so every "nothing
# newer" or "can't upgrade that one" answer means the app is installed already.
# (doc/windows/package-manager/winget/returnCodes.md in microsoft/winget-cli)
$script:PcKitInstallResults = @{
    0x8A150061 = 'alreadyInstalled'   # found an installed version
    0x8A15010D = 'alreadyInstalled'   # another version is installed
    0x8A15010E = 'alreadyInstalled'   # a higher version is installed
    0x8A15002B = 'alreadyInstalled'   # no applicable update
    0x8A15004F = 'alreadyInstalled'   # the catalog's version is not newer
    0x8A150068 = 'alreadyInstalled'   # pinned, so not upgraded
    0x8A15008E = 'alreadyInstalled'; 0x8A150114 = 'alreadyInstalled'   # installed by another kind of installer
    # None of the installers fits this PC (processor, Windows version)
    0x8A150010 = 'notApplicable'; 0x8A150113 = 'notApplicable'
    0x8A150017 = 'notFound'
    0x8A150008 = 'downloadFailed'; 0x8A150086 = 'downloadFailed'; 0x8A15002E = 'downloadFailed'
    0x8A15002D = 'securityCheck'; 0x8A150060 = 'securityCheck'
    0x8A150104 = 'missingDependency'; 0x8A150110 = 'missingDependency'; 0x8A15006B = 'missingDependency'
    0x8A15006D = 'busy'
}

# Every result Install-PcKitApps gives; each has a text "kits.result.<name>" ("failed" takes the code)
$script:PcKitResultNames = @('installed', 'alreadyInstalled', 'restartToFinish', 'restarting', 'skipped', 'failed',
    'notApplicable', 'notFound', 'inUse', 'busy', 'noNetwork', 'downloadFailed', 'diskFull', 'blocked', 'cancelled',
    'hashMismatch', 'securityCheck', 'missingDependency', 'adminContext', 'restartFirst')

function Get-PcKitResult([int64]$ExitCode) {
    if ($ExitCode -eq 0) { return 'installed' }
    $code = ConvertTo-PcUInt32 $ExitCode
    foreach ($k in $script:PcKitInstallResults.Keys) { if ((ConvertTo-PcUInt32 $k) -eq $code) { return $script:PcKitInstallResults[$k] } }
    return Get-PcWingetResult $ExitCode
}

function Get-PcKitCatalog {
    # The catalog in the current language: { Apps = { Id; Winget; Name; Category; Description }[];
    # Kits = { Id; Name; Description; Apps = catalog ids }[] }. Apps are checked first (a later
    # duplicate id or winget id is left out); then each kit keeps only the apps that survived, and a
    # kit left with none is dropped. A bad entry is logged and left out; only a file that can't be
    # read throws.
    param([string]$Path = (Join-Path $Pc.Root 'data\kits.json'))
    $data = Read-PcJson $Path
    if ($null -eq $data) { throw "Kits: $Path is empty" }

    $apps = New-Object System.Collections.Generic.List[object]
    $byId = @{}
    $wingets = @{}
    foreach ($a in @($data.apps)) {
        if ($null -eq $a) { continue }
        $id = $a.id
        $name = Resolve-PcLocalized $a.name
        $why = if (-not ($id -is [string]) -or $id -cnotmatch '^[a-z0-9][a-z0-9-]{0,39}\z') { 'bad id' }
        elseif ($byId.ContainsKey($id)) { 'id listed twice' }
        elseif (-not ($a.winget -is [string]) -or -not (Test-PcWingetId $a.winget)) { 'bad winget id' }
        elseif ($wingets.ContainsKey($a.winget)) { 'winget id listed twice' }
        elseif ($script:PcKitCategories -cnotcontains $a.category) { "unknown category '$($a.category)'" }
        elseif (-not $name) { 'no name' }
        else { '' }
        if ($why) { Write-PcLog "Kits: app '$id' left out: $why" 'Warn'; continue }
        $app = [pscustomobject]@{ Id = $id; Winget = $a.winget; Name = $name; Category = $a.category; Description = Resolve-PcLocalized $a.description }
        $byId[$id] = $app
        $wingets[$a.winget] = $true
        $apps.Add($app)
    }

    $kits = New-Object System.Collections.Generic.List[object]
    $kitIds = @{}
    foreach ($k in @($data.kits)) {
        if ($null -eq $k) { continue }
        $id = $k.id
        $name = Resolve-PcLocalized $k.name
        $why = if (-not ($id -is [string]) -or $id -cnotmatch '^[a-z0-9][a-z0-9-]{0,39}\z') { 'bad id' }
        elseif ($kitIds.ContainsKey($id)) { 'id listed twice' }
        elseif (-not $name) { 'no name' }
        else { '' }
        if ($why) { Write-PcLog "Kits: kit '$id' left out: $why" 'Warn'; continue }
        $members = New-Object System.Collections.Generic.List[string]
        foreach ($m in @($k.apps)) {
            if ($m -is [string] -and $byId.ContainsKey($m)) {
                if (-not $members.Contains($byId[$m].Id)) { $members.Add($byId[$m].Id) }
            } else { Write-PcLog "Kits: kit '$id' names an app that isn't in the catalog: '$m'" 'Warn' }
        }
        if ($members.Count -eq 0) { Write-PcLog "Kits: kit '$id' left out: no apps" 'Warn'; continue }
        $kitIds[$id] = $true
        $kits.Add([pscustomobject]@{ Id = $id; Name = $name; Description = Resolve-PcLocalized $k.description; Apps = $members.ToArray() })
    }
    [pscustomobject]@{ Apps = $apps.ToArray(); Kits = $kits.ToArray() }
}

# --- What is installed ----------------------------------------------------------------------------

function ConvertFrom-PcWingetList([string]$Text) {
    # The winget ids in the table "winget list" prints: { Ids; Complete }, or $null when there is no
    # table. Read by column position like the upgrade table (ConvertFrom-PcWingetTable), but here the
    # Available column (and Source, when shown) is blank in most rows, and with nothing to update it
    # isn't printed at all: a row only has to line up under the name, id and version titles.
    # Complete is false when a line that names a package couldn't be read (an emoji in a name, say)
    # or an id was cut short, so the page never says for sure that such an app is missing.
    $lines = @($Text -split "`n" | ForEach-Object {
            # A progress spinner rewrites the line with carriage returns: keep what was written last
            $l = $_.TrimEnd("`r")
            $cut = $l.LastIndexOf("`r")
            if ($cut -ge 0) { $l = $l.Substring($cut + 1) }
            $l
        })
    $sep = -1
    for ($i = 1; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*-{3,}\s*$') { $sep = $i; break } }
    if ($sep -lt 0) { return $null }

    $header = ConvertTo-PcCells $lines[$sep - 1]
    $starts = @(for ($c = 0; $c -lt $header.Count; $c++) {
            if (-not (Test-PcCellBlank $header $c) -and ($c -eq 0 -or (Test-PcCellBlank $header ($c - 1)))) { $c }
        })
    if ($starts.Count -lt 3) { throw 'winget: unexpected table header' }

    $rows = New-Object System.Collections.Generic.List[object]
    $unreadable = 0
    for ($i = $sep + 1; $i -lt $lines.Count; $i++) {
        if (-not $lines[$i].Trim()) { break }
        $cells = ConvertTo-PcCells $lines[$i]
        $found = @($starts | Where-Object { $_ -eq 0 -or ((Test-PcCellBlank $cells ($_ - 1)) -and -not (Test-PcCellBlank $cells $_)) })
        if ($found.Count -ge 3) { $rows.Add([pscustomobject]@{ Cells = $cells; Found = $found }) }
        # Not lined up but naming something like an id: a row this reader couldn't measure. Anything
        # else is a message, such as a footer.
        elseif ($lines[$i] -match '[\p{L}\p{N}][\p{L}\p{N}_+-]*(\.[\p{L}\p{N}_+-]+)+') { $unreadable++ }
    }
    if ($rows.Count -eq 0) { return [pscustomobject]@{ Ids = @(); Complete = ($unreadable -eq 0) } }

    # The id column is the first title after the name that every row lines up with; it ends where
    # the next one (the version) starts. A title of two words gives a candidate some row misses.
    $shared = @($starts | Where-Object { $c = $_; $c -gt 0 -and @($rows | Where-Object { $_.Found -notcontains $c }).Count -eq 0 })
    if ($shared.Count -lt 2) { throw 'winget: could not find the Id column' }
    # "--source winget" lists only packages matched to the community catalog, so every id here is
    # one from that source
    $ids = New-Object System.Collections.Generic.List[string]
    $complete = $unreadable -eq 0
    foreach ($row in $rows) {
        $id = Get-PcCellText $row.Cells $shared[0] $shared[1]
        # Cut short with an ellipsis, or not an id at all: that package can't be told apart
        if ($id.EndsWith([string][char]0x2026) -or -not (Test-PcWingetId $id)) { $complete = $false; continue }
        if (-not $ids.Contains($id)) { $ids.Add($id) }
    }
    [pscustomobject]@{ Ids = $ids.ToArray(); Complete = $complete }
}

function Get-PcInstalledWingetIds {
    # The winget ids winget reports as installed: { Ids = string[]; Complete }. Goes online to
    # refresh winget's catalog, so only on the user's click. Complete is false when part of winget's
    # list couldn't be read.
    param($Sync)
    # As another account, winget would list that account's per-user apps, not the user's
    if (Test-PcUserMismatch) { throw (Get-PcText 'kits.otherUser') }
    if ($Sync) { $Sync.Status = Get-PcText 'kits.checking' }
    $r = Invoke-PcWinget -Arguments @('list', '--source', $script:PcWingetSource, '--disable-interactivity', '--accept-source-agreements') -TimeoutSec 300
    $list = ConvertFrom-PcWingetList $r.Output
    if ($null -eq $list) {
        # No table: nothing from the catalog is installed, or winget stopped with a message to show
        if (@('updated', 'notFound') -contains (Get-PcWingetResult $r.ExitCode)) { return [pscustomobject]@{ Ids = @(); Complete = $true } }
        throw ('winget (0x{0:X8}): {1}' -f $r.ExitCode, (Get-PcWingetTail $r.Output))
    }
    return $list
}

# --- Installing -----------------------------------------------------------------------------------

function Install-PcKitApps {
    # Installs the given catalog apps one by one, in the order given, each once. Returns one
    # { Id; Winget; Name; Result; ExitCode; Error } each; Result is one of $script:PcKitResultNames.
    # An id that isn't in the catalog is "failed" and never reaches winget. $Sync.Cancel stops before
    # the next app, and an installer restarting the PC stops the batch: the rest is "skipped".
    param([Parameter(Mandatory)][string[]]$Ids, $Sync, [string]$Path)
    # Per-user installers (Discord, Signal, Telegram...) would land in the profile of whoever runs
    # PitCrew, not in the profile of the person signed in
    if (Test-PcUserMismatch) { throw (Get-PcText 'kits.otherUser') }
    $catalog = if ($Path) { Get-PcKitCatalog -Path $Path } else { Get-PcKitCatalog }
    $byId = @{}
    foreach ($a in $catalog.Apps) { $byId[$a.Id] = $a }
    $seen = @{}
    $queue = @(foreach ($raw in $Ids) {
            $app = if ($raw -and $byId.ContainsKey($raw)) { $byId[$raw] } else { $null }
            $key = if ($app) { $app.Id } else { [string]$raw }
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            [pscustomobject]@{ Raw = [string]$raw; App = $app }
        })
    $total = @($queue | Where-Object { $_.App }).Count
    $i = 0
    $stop = $false
    foreach ($q in $queue) {
        $app = $q.App
        if (-not $app) {
            Write-PcLog "Install $($q.Raw): not in the catalog" 'Warn'
            [pscustomobject]@{ Id = $q.Raw; Winget = $null; Name = $q.Raw; Result = 'failed'; ExitCode = $null; Error = $null }
            continue
        }
        if (-not $stop -and $Sync -and $Sync.Cancel) { $stop = $true; Write-PcLog 'Install apps: cancelled' }
        if ($stop) { [pscustomobject]@{ Id = $app.Id; Winget = $app.Winget; Name = $app.Name; Result = 'skipped'; ExitCode = $null; Error = $null }; continue }
        $i++
        if ($Sync) {
            $Sync.Status = Get-PcText 'kits.progress' -FormatArgs $i, $total, $app.Name
            $Sync.Percent = [int][Math]::Min(99, [Math]::Floor(100 * ($i - 1) / $total))
        }
        try {
            # The user agreed in PitCrew's confirmation, which says the licenses are accepted here
            $r = Invoke-PcWinget -Arguments @('install', '--id', $app.Winget, '--exact', '--source', $script:PcWingetSource, '--silent',
                '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
            $result = Get-PcKitResult $r.ExitCode
            $ok = @('installed', 'alreadyInstalled', 'restartToFinish', 'restarting') -contains $result
            $line = 'Install {0}: {1} (0x{2:X8})' -f $app.Winget, $result, $r.ExitCode
            if (-not $ok) { $line += ': ' + (Get-PcWingetTail $r.Output 5) }
            Write-PcLog $line $(if ($ok) { 'Info' } else { 'Warn' })
            if ($result -eq 'restarting') { $stop = $true }
            [pscustomobject]@{ Id = $app.Id; Winget = $app.Winget; Name = $app.Name; Result = $result; ExitCode = $r.ExitCode; Error = $null }
        } catch {
            Write-PcLog "Install $($app.Winget) failed: $($_.Exception.Message)" 'Error'
            [pscustomobject]@{ Id = $app.Id; Winget = $app.Winget; Name = $app.Name; Result = 'failed'; ExitCode = $null; Error = $_.Exception.Message }
        }
    }
}
