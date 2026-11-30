# Windows Update on the "Update programs" page: the software updates Windows Update offers this PC
# (security and quality updates, .NET, Defender definitions, Office from Microsoft Update), listed
# only on a click and installed only when ticked. Left out on purpose:
# - drivers: they have their own page, with backups and a restore point;
# - feature upgrades (a new Windows version): a big, long change that belongs in Settings;
# - optional previews (BrowseOnly), which Windows itself only installs when asked;
# - updates that may ask the person something while installing (CanRequestUserInput): PitCrew
#   installs in a hidden background job, where a question would wait forever.
# The search follows the PC's own update source (Windows Update, or the organization's WSUS), as
# Settings does, and nothing is searched while the person has paused updates in Settings.

# Windows Update's category for feature upgrades
$script:PcWuUpgradeCategory = '3689bdc8-b205-4af4-8d4a-a63924c5e9d5'

function Get-PcWuPausedUntil {
    # When the person paused updates in Settings > Windows Update, until when ($null when not paused).
    # Reads only. A paused PC is left as the person set it.
    try {
        $v = Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings' -Name 'PauseUpdatesExpiryTime' -ErrorAction Stop
        $until = [datetime]::MinValue
        if ([datetime]::TryParse([string]$v, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$until) -and $until -gt [datetime]::UtcNow) { return $until.ToLocalTime() }
    } catch { }
    return $null
}

function Search-PcWuSoftware {
    # The raw search, separate so tests can hand in their own updates. Goes online.
    Assert-PcRealSystem 'search Windows Update'
    $session = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = 'PitCrew'
    $searcher = $session.CreateUpdateSearcher()
    # Previews left out by Windows Update itself too, not only by the check below
    $result = $searcher.Search("IsInstalled=0 and Type='Software' and IsHidden=0 and BrowseOnly=0")
    $updates = @(for ($i = 0; $i -lt $result.Updates.Count; $i++) { $result.Updates.Item($i) })
    return @{ Session = $session; Updates = $updates }
}

function ConvertTo-PcWuOffer($Update) {
    # A plain object for the page; $null for what is left out (see the top of the file). Bundled
    # updates install with the top-level one and carry no categories of their own, so the top-level
    # update is where this is decided.
    $categories = @(foreach ($c in @($Update.Categories)) { if ($c) { $c } })
    $categoryIds = @($categories | ForEach-Object { [string]$_.CategoryID })
    if ($categoryIds -contains $script:PcWuUpgradeCategory) { return $null }
    if ([bool]$Update.BrowseOnly) { return $null }
    if ([string]$Update.Type -eq '2' -or [string]$Update.Type -eq 'Driver') { return $null }
    $behavior = $Update.InstallationBehavior
    $asks = $false
    try { $asks = [bool]$behavior.CanRequestUserInput } catch { $asks = $true }
    if ($asks) { return $null }
    $kb = @($Update.KBArticleIDs | Where-Object { $_ } | ForEach-Object { "KB$_" }) -join ', '
    $reboot = $false
    try { $reboot = [int]$behavior.RebootBehavior -ne 0 } catch { }
    $exclusive = $false
    try { $exclusive = [int]$behavior.Impact -eq 2 } catch { }
    [pscustomobject]@{
        Id         = [string]$Update.Identity.UpdateID
        Title      = [string]$Update.Title
        Kb         = $kb
        Bytes      = [int64]$Update.MaxDownloadSize
        Category   = @($categories | Where-Object { [string]$_.Type -eq 'UpdateClassification' } | ForEach-Object { [string]$_.Name } | Select-Object -First 1) -join ''
        Severity   = [string]$Update.MsrcSeverity
        Mandatory  = [bool]$Update.IsMandatory
        Restart    = $reboot
        # Needs to be installed on its own (InstallationImpact.RequiresExclusiveHandling)
        Exclusive  = $exclusive
        Downloaded = [bool]$Update.IsDownloaded
    }
}

function Find-PcWindowsUpdates {
    # What can be installed, newest search every time; never on page open (it goes online)
    $search = Search-PcWuSoftware
    @(foreach ($u in $search.Updates) { $o = ConvertTo-PcWuOffer $u; if ($o) { $o } })
}

function Install-PcWindowsUpdates {
    # The ticked updates, by UpdateID. COM objects can't cross runspaces, so the search is done
    # again here and only updates that are still offered (and still pass ConvertTo-PcWuOffer) are
    # installed. -BeforeInstall runs once, after the download and only when something is about to be
    # installed (the restore point); its answer is in each record's RestorePoint. Returns one
    # { Id; Title; Result; HResult; Restart; RestorePoint } per update. Never throws for a single
    # update: a whole batch that Windows refuses comes back as one result per update.
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Ids, $Sync, [scriptblock]$BeforeInstall)
    if (@($Ids).Count -eq 0) { return }
    $record = { param($Id, $Title, $Result, $HResult = $null, $Restart = $false, $Point = $null) [pscustomobject]@{ Id = $Id; Title = $Title; Result = $Result; HResult = $HResult; Restart = [bool]$Restart; RestorePoint = $Point } }
    $search = Search-PcWuSoftware
    $chosen = @(foreach ($u in $search.Updates) {
            $o = ConvertTo-PcWuOffer $u
            if ($o -and $Ids -contains $o.Id) { [pscustomobject]@{ Update = $u; Offer = $o } }
        })
    foreach ($missing in @($Ids | Where-Object { @($chosen | ForEach-Object { $_.Offer.Id }) -notcontains $_ })) { & $record $missing $missing 'notOffered' }
    if ($chosen.Count -eq 0) { return }
    Assert-PcRealSystem 'install Windows updates'

    $installer = $search.Session.CreateUpdateInstaller()
    # Windows is installing something itself, or wants a restart first: nothing is started
    $wait = if ($installer.IsBusy) { 'busy' } elseif ($installer.RebootRequiredBeforeInstallation) { 'restartFirst' } else { $null }
    if ($wait) { foreach ($c in $chosen) { & $record $c.Offer.Id $c.Offer.Title $wait }; return }

    if ($Sync) { $Sync.Status = Get-PcText 'wu.downloading' -FormatArgs $chosen.Count }
    $toDownload = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach ($c in $chosen) {
        # The confirmation says the license terms that come with some updates are accepted here
        if (-not $c.Update.EulaAccepted) { $c.Update.AcceptEula() }
        [void]$toDownload.Add($c.Update)
    }
    $downloader = $search.Session.CreateUpdateDownloader()
    $downloader.Updates = $toDownload
    try { [void]$downloader.Download() } catch { Write-PcLog "Windows Update download: $($_.Exception.Message)" 'Warn' }

    $installing = New-Object System.Collections.Generic.List[object]
    foreach ($c in $chosen) {
        if ($c.Update.IsDownloaded) { $installing.Add($c) } else { & $record $c.Offer.Id $c.Offer.Title 'downloadFailed' }
    }
    if ($installing.Count -eq 0) { return }
    $point = if ($BeforeInstall) { try { [bool](& $BeforeInstall) } catch { $false } } else { $null }

    # An update that needs exclusive handling goes in a batch of its own (Windows refuses it mixed)
    $batches = New-Object System.Collections.Generic.List[object]
    foreach ($c in @($installing | Where-Object { $_.Offer.Exclusive })) { $batches.Add(@($c)) }
    $rest = @($installing | Where-Object { -not $_.Offer.Exclusive })
    if ($rest.Count -gt 0) { $batches.Add($rest) }
    $done = 0
    foreach ($batch in $batches) {
        $batch = @($batch)
        $done += $batch.Count
        if ($Sync) { $Sync.Status = Get-PcText 'wu.installing' -FormatArgs $done }
        $coll = New-Object -ComObject Microsoft.Update.UpdateColl
        foreach ($c in $batch) { [void]$coll.Add($c.Update) }
        $installer = $search.Session.CreateUpdateInstaller()
        $installer.Updates = $coll
        try { $result = $installer.Install() } catch {
            # Windows refused the whole batch (another install started, a restart is pending...)
            $hr = $_.Exception.HResult
            Write-PcLog ('Windows Update install refused (0x{0:X8}): {1}' -f $hr, $_.Exception.Message) 'Warn'
            foreach ($c in $batch) { & $record $c.Offer.Id $c.Offer.Title 'failed' $hr $false $point }
            continue
        }
        for ($i = 0; $i -lt $batch.Count; $i++) {
            $r = $result.GetUpdateResult($i)
            $code = Get-PcWuResultName ([int]$r.ResultCode)
            Write-PcLog ('Windows Update {0}: {1} (0x{2:X8})' -f $batch[$i].Offer.Title, $code, [int]$r.HResult)
            & $record $batch[$i].Offer.Id $batch[$i].Offer.Title $code ([int]$r.HResult) ([bool]$r.RebootRequired) $point
        }
    }
}

function Get-PcWuResultName([int]$Code) {
    # OperationResultCode: 2 succeeded, 3 succeeded with errors, 4 failed, 5 aborted
    switch ($Code) { 2 { 'installed' } 3 { 'installedWithErrors' } 4 { 'failed' } 5 { 'aborted' } default { 'failed' } }
}
