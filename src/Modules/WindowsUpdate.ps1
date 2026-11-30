# Windows Update on the "Update programs" page: the software updates Windows Update offers this PC
# (security and quality updates, .NET, Defender definitions, Office from Microsoft Update), listed
# only on a click and installed only when ticked. Left out on purpose:
# - drivers: they have their own page, with backups and a restore point;
# - feature upgrades (a new Windows version): a big, long change that belongs in Settings;
# - optional previews (BrowseOnly), which Windows itself only installs when asked.
# The search follows the PC's own update source (Windows Update, or the organization's WSUS), as
# Settings does: a managed PC keeps its rules.

# Windows Update's category for feature upgrades
$script:PcWuUpgradeCategory = '3689bdc8-b205-4af4-8d4a-a63924c5e9d5'

function Search-PcWuSoftware {
    # The raw search, separate so tests can hand in their own updates. Goes online.
    Assert-PcRealSystem 'search Windows Update'
    $session = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = 'PitCrew'
    $searcher = $session.CreateUpdateSearcher()
    $result = $searcher.Search("IsInstalled=0 and Type='Software' and IsHidden=0")
    $updates = @(for ($i = 0; $i -lt $result.Updates.Count; $i++) { $result.Updates.Item($i) })
    return @{ Session = $session; Updates = $updates }
}

function ConvertTo-PcWuOffer($Update) {
    # A plain object for the page; $null for what is left out (see the top of the file)
    $categories = @(foreach ($c in @($Update.Categories)) { if ($c) { $c } })
    $categoryIds = @($categories | ForEach-Object { [string]$_.CategoryID })
    if ($categoryIds -contains $script:PcWuUpgradeCategory) { return $null }
    if ([bool]$Update.BrowseOnly) { return $null }
    if ([string]$Update.Type -eq '2' -or [string]$Update.Type -eq 'Driver') { return $null }
    $kb = @($Update.KBArticleIDs | Where-Object { $_ } | ForEach-Object { "KB$_" }) -join ', '
    $reboot = $false
    try { $reboot = [int]$Update.InstallationBehavior.RebootBehavior -ne 0 } catch { }
    [pscustomobject]@{
        Id         = [string]$Update.Identity.UpdateID
        Title      = [string]$Update.Title
        Kb         = $kb
        Bytes      = [int64]$Update.MaxDownloadSize
        Category   = @($categories | Where-Object { [string]$_.Type -eq 'UpdateClassification' } | ForEach-Object { [string]$_.Name } | Select-Object -First 1) -join ''
        Severity   = [string]$Update.MsrcSeverity
        Mandatory  = [bool]$Update.IsMandatory
        Restart    = $reboot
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
    # installed. The caller offers the restore point first. Returns one { Id; Title; Result;
    # HResult; Restart } per update.
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Ids, $Sync)
    if (@($Ids).Count -eq 0) { return }
    $search = Search-PcWuSoftware
    $chosen = @(foreach ($u in $search.Updates) {
            $o = ConvertTo-PcWuOffer $u
            if ($o -and $Ids -contains $o.Id) { [pscustomobject]@{ Update = $u; Offer = $o } }
        })
    foreach ($missing in @($Ids | Where-Object { @($chosen | ForEach-Object { $_.Offer.Id }) -notcontains $_ })) {
        [pscustomobject]@{ Id = $missing; Title = $missing; Result = 'notOffered'; HResult = $null; Restart = $false }
    }
    if ($chosen.Count -eq 0) { return }

    if ($Sync) { $Sync.Status = Get-PcText 'wu.downloading' -FormatArgs $chosen.Count }
    $toDownload = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach ($c in $chosen) {
        if (-not $c.Update.EulaAccepted) { $c.Update.AcceptEula() }
        [void]$toDownload.Add($c.Update)
    }
    $downloader = $search.Session.CreateUpdateDownloader()
    $downloader.Updates = $toDownload
    try { [void]$downloader.Download() } catch { Write-PcLog "Windows Update download: $($_.Exception.Message)" 'Warn' }

    $toInstall = New-Object -ComObject Microsoft.Update.UpdateColl
    $installing = @()
    foreach ($c in $chosen) {
        if ($c.Update.IsDownloaded) { [void]$toInstall.Add($c.Update); $installing += $c }
        else { [pscustomobject]@{ Id = $c.Offer.Id; Title = $c.Offer.Title; Result = 'downloadFailed'; HResult = $null; Restart = $false } }
    }
    if ($installing.Count -eq 0) { return }
    if ($Sync) { $Sync.Status = Get-PcText 'wu.installing' -FormatArgs $installing.Count }
    $installer = $search.Session.CreateUpdateInstaller()
    $installer.Updates = $toInstall
    $result = $installer.Install()
    $installed = 0
    for ($i = 0; $i -lt $installing.Count; $i++) {
        $r = $result.GetUpdateResult($i)
        $code = Get-PcWuResultName ([int]$r.ResultCode)
        if (@('installed', 'installedWithErrors') -contains $code) { $installed++ }
        Write-PcLog ('Windows Update {0}: {1} (0x{2:X8})' -f $installing[$i].Offer.Title, $code, [int]$r.HResult)
        [pscustomobject]@{ Id = $installing[$i].Offer.Id; Title = $installing[$i].Offer.Title; Result = $code; HResult = [int]$r.HResult; Restart = [bool]$r.RebootRequired }
    }
}

function Get-PcWuResultName([int]$Code) {
    # OperationResultCode: 2 succeeded, 3 succeeded with errors, 4 failed, 5 aborted
    switch ($Code) { 2 { 'installed' } 3 { 'installedWithErrors' } 4 { 'failed' } 5 { 'aborted' } default { 'failed' } }
}
