<#
.SYNOPSIS
    Drives the window's read-only background jobs without showing the window: cleanup analysis,
    app list, driver summary and a Windows Update driver search. Nothing is changed on the PC.
    Run in an STA process: powershell -STA -File tests\Smoke-Window.ps1
#>
param([string]$Language = 'en')
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'src\Load.ps1')
Initialize-PcContext -Root $root -Language $Language
. (Join-Path $root 'src\UI\Window.ps1')
# Message boxes would block a headless run; print them instead
function Show-PcMessage([string]$Text, [string]$Icon = 'Information') { Write-Host "[message/$Icon] $Text" }

$failures = 0
# Choices made in the window go to a throwaway key, never to the real preferences
$script:PcPreferencesKey = 'HKCU:\Software\PitCrewTest\smoke-' + [guid]::NewGuid().ToString('N')
# The data folder as it is before the window opens on the dashboard, which must only read it
function Get-DataFolderPrint {
    $files = foreach ($name in 'stats.json', 'journal.json') {
        $f = Get-Item -LiteralPath (Join-Path $Pc.DataDir $name) -ErrorAction SilentlyContinue
        if ($f) { '{0}={1}' -f $name, $f.LastWriteTimeUtc.Ticks } else { "$name=none" }
    }
    '{0}|{1}' -f (Test-Path -LiteralPath $Pc.DataDir), ($files -join '|')
}
$dataBefore = Get-DataFolderPrint
$window = New-PcWindow
$Ui.Timer.Stop()

# The updates search asks winget (up to 5 minutes) and then Windows Update
function Wait-PcJob([int]$TimeoutSec = 600) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($script:PcJob -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200; Complete-PcJob }
    if ($script:PcJob) { throw 'job timed out' }
}

# The window opens on the first page (the dashboard), which loads in the background
Wait-PcJob

function Test-Page([string]$Name, [scriptblock]$Start, [scriptblock]$Check) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    & $Start
    Wait-PcJob
    $items = @($Ui.Items.ItemsSource)
    $ok = & $Check $items
    $color = if ($ok) { 'Green' } else { 'Red' }
    # "FAIL" in the text too: a log file keeps no colors
    Write-Host ('{0}{1,-16} {2} items, {3:N1}s, status "{4}"' -f $(if ($ok) { '' } else { 'FAIL ' }), $Name, $items.Count, $sw.Elapsed.TotalSeconds, $Ui.StatusText.Text) -ForegroundColor $color
    if (-not $ok) { $script:failures++ }
}

Test-Page 'dashboard' { Show-PcPage 'dashboard' } {
    param($items)
    $rows = @($Ui.DashSystem.ItemsSource)
    $tiles = @($Ui.DashOptimized.ItemsSource) + @($Ui.DashTotals.ItemsSource)
    foreach ($r in $rows) { Write-Host "    $($r.Title): $($r.Detail -replace "`n", ' | ')" }
    foreach ($t in $tiles) { Write-Host "    [$($t.Badge)] $($t.Title) $($t.Detail)" }
    foreach ($i in $items) { Write-Host "    $($i.Title) | $($i.Badge) | $($i.Detail -replace "`n", ' | ')" }
    # Every text in the current language, and opening it wrote nothing
    $texts = @($rows | ForEach-Object { $_.Title; $_.Detail }) + @($tiles | ForEach-Object { $_.Title; $_.Detail }) + @($items | ForEach-Object { $_.Detail; $_.Badge; $_.Meta }) +
        @($Ui.DashSystemTitle.Text, $Ui.DashOptimizedTitle.Text, $Ui.DashOptimizedNote.Text, $Ui.DashTotalsTitle.Text, $Ui.DashTotalsNote.Text, $Ui.DashChangesTitle.Text, $Ui.DashChangesIntro.Text)
    $untranslated = @($texts | Where-Object { $_ -match '^(dashboard|nav|state|history|disk)\.' })
    if ($untranslated) { Write-Host "    untranslated: $($untranslated -join ', ')" }
    $Ui.DashboardPanel.Visibility -eq 'Visible' -and $rows.Count -ge 5 -and @($Ui.DashOptimized.ItemsSource).Count -eq 4 -and
        @($Ui.DashTotals.ItemsSource).Count -eq 4 -and $untranslated.Count -eq 0 -and (Get-DataFolderPrint) -eq $dataBefore -and
        @($items | Where-Object Selectable).Count -eq 0
}
Test-Page 'dashboard cards' { } {
    param($items)
    Write-Host "    [$($Ui.DashAnalysisButton.Content)]  $($Ui.DashMemoryText.Text) [$($Ui.DashMemoryButton.Content)]"
    $Ui.DashMemoryBar.Visibility -eq 'Visible' -and $Ui.DashMemoryBar.Value -gt 0 -and $Ui.DashMemoryText.Text -notlike 'memory.*' -and
        $Ui.DashAnalysisButton.Content -notlike 'dashboard.*' -and $Ui.DashAnalysisButton.IsEnabled
}
Test-Page 'dashboard button opens the analysis' { $Ui.DashAnalysisButton.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))) } {
    param($items)
    # Opens the page and waits: no profile is ticked and nothing is analyzed until a click
    $profiles = @($Ui.AnalysisProfiles.ItemsSource)
    Write-Host "    page '$script:PcPage', profiles: $(($profiles | ForEach-Object Title) -join ', '), Analyze enabled: $($Ui.AnalysisRun.IsEnabled), hint '$($Ui.AnalysisHint.Text)'"
    $script:PcPage -eq 'analysis' -and $Ui.AnalysisPanel.Visibility -eq 'Visible' -and $profiles.Count -eq @(Get-PcPresets).Count -and
        @($profiles | Where-Object IsSelected).Count -eq 0 -and -not $Ui.AnalysisRun.IsEnabled -and $items.Count -eq 0 -and
        $Ui.EmptyText.Visibility -eq 'Visible' -and $Ui.FilterBar.Visibility -eq 'Collapsed' -and $Ui.AnalysisNotice.Text -notlike 'analysis.*'
}
Test-Page 'analysis (read only)' {
    foreach ($p in @($Ui.AnalysisProfiles.ItemsSource)) { $p.IsSelected = $true }
    Update-PcAnalysisRunButton
    $Ui.AnalysisRun.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
} {
    param($items)
    Write-Host "    $($Ui.AnalysisSummary.Text -replace "`n", ' | ')"
    foreach ($i in $items | Select-Object -First 12) { Write-Host ("    [{0}] {1} | {2} | {3}" -f $(if ($i.IsSelected) { 'x' } else { ' ' }), $i.Title, $i.Tag, $i.Badge) }
    $texts = @($items | ForEach-Object { $_.Tag; $_.Badge; $_.Meta }) + @($Ui.AnalysisSummary.Text)
    $untranslated = @($texts | Where-Object { $_ -match '(^|\s)(analysis|nav|risk|cleanup|tweak|filter)\.[a-zA-Z]' })
    if ($untranslated) { Write-Host "    untranslated: $($untranslated -join ', ')" }
    # Only safe tweaks and cleanup other than the Recycle Bin come ticked; apps and startup never
    $wrongTick = @($items | Where-Object { $_.IsSelected -and ($_.State -in 'AreaApp', 'AreaStartup' -or $_.Id -eq 'cleanup|recycle-bin' -or ($_.State -eq 'AreaTweak' -and $_.Data.Risk -ne 'safe')) })
    $items.Count -gt 0 -and $untranslated.Count -eq 0 -and $wrongTick.Count -eq 0 -and $Ui.FilterBar.Visibility -eq 'Visible' -and
        (Get-DataFolderPrint) -eq $dataBefore
}
Test-Page 'analysis area filter' { $Ui.StatusFilter.SelectedItem = @($Ui.StatusFilter.Items | Where-Object { $_.Tag -eq 'areaCleanup' })[0] } {
    param($items)
    $visible = @($items | Where-Object { Test-PcItemVisible $_ })
    Write-Host "    '$($Ui.StatusFilter.SelectedItem.Content)' shows $($visible.Count) of $($items.Count)"
    @($visible | Where-Object { $_.State -ne 'AreaCleanup' }).Count -eq 0
}
Test-Page 'security and privacy' { Show-PcPage 'security' } {
    param($items)
    foreach ($i in $items) { Write-Host "    [$($i.Tag)] $($i.Title): $($i.Badge) | $($i.Detail -replace "`n", ' | ')" }
    $texts = @($items | ForEach-Object { $_.Title; $_.Badge; $_.Tag; $_.Detail })
    $untranslated = @($texts | Where-Object { $_ -match '(^|\s)(security|state|nav)\.[a-zA-Z]' })
    if ($untranslated) { Write-Host "    untranslated: $($untranslated -join ', ')" }
    $items.Count -ge 10 -and $untranslated.Count -eq 0 -and @($items | Where-Object Selectable).Count -eq 0 -and (Get-DataFolderPrint) -eq $dataBefore
}
Test-Page 'updates page waits for a click' { Show-PcPage 'updates' } {
    param($items)
    # Searching goes online, so opening the page runs nothing
    $items.Count -eq 0 -and -not $script:PcJob -and $Ui.EmptyText.Visibility -eq 'Visible' -and $Ui.EmptyText.Text -notlike 'updates.*' -and
        $Ui.SecondaryAction.IsEnabled -and $Ui.FilterBar.Visibility -eq 'Collapsed' -and $Ui.StoreCard.Visibility -eq 'Visible' -and $Ui.StoreText.Text -notlike 'store.*'
}
Test-Page 'updates search (read only)' { Invoke-PcSearchUpdates } {
    param($items)
    foreach ($i in $items | Select-Object -First 8) { Write-Host "    $($i.Title) | $($i.Detail) | $($i.Meta)" }
    $kinds = ($items | Group-Object { $_.Data.Kind } | ForEach-Object { '{0} {1}' -f $_.Count, $_.Name }) -join ', '
    Write-Host "    status '$($Ui.StatusText.Text)', $kinds, ticked $(@($items | Where-Object IsSelected).Count), note '$($Ui.PageInfo.Text -replace "`n", ' | ')'"
    # Nothing comes ticked; with winget missing the page says so instead of a list; every card says where it comes from
    @($items | Where-Object IsSelected).Count -eq 0 -and ($items.Count -gt 0 -or $Ui.EmptyText.Visibility -eq 'Visible') -and
        @($items | Where-Object { @('program', 'windows') -notcontains $_.Data.Kind }).Count -eq 0 -and $Ui.PageInfo.Text -notlike '*updates.*'
}
Test-Page 'leaving dashboard' { Show-PcPage 'maintenance' } { param($items) $Ui.DashboardPanel.Visibility -eq 'Collapsed' -and $Ui.AnalysisPanel.Visibility -eq 'Collapsed' }
Test-Page 'cleanup' { Show-PcPage 'cleanup' } {
    param($items)
    # The weekly cleanup card: this copy isn't the installed one, so it can't be turned on here
    Write-Host "    weekly cleanup: on $($Ui.ScheduleBox.IsChecked), can change $($Ui.ScheduleBox.IsEnabled), note '$($Ui.ScheduleNote.Text -replace "`n", ' | ')'"
    $items.Count -eq @($script:PcCleanupTargets).Count -and $Ui.ScheduleCard.Visibility -eq 'Visible' -and -not $Ui.ScheduleBox.IsEnabled -and
        $Ui.ScheduleText.Text -notlike 'schedule.*' -and $Ui.ScheduleNote.Text -notmatch '(^|\n)schedule\.'
}
Test-Page 'apps' { Show-PcPage 'apps' } { param($items) $items.Count -eq @(Get-PcAppCatalog).Count }
Test-Page 'drivers summary' { Show-PcPage 'drivers' } { param($items) [bool]$Ui.PageInfo.Text }
Test-Page 'driver search' { Invoke-PcSearchDrivers } { param($items) $Ui.EmptyText.Visibility -eq 'Visible' -or $items.Count -gt 0 }
Test-Page 'performance' { Show-PcPage 'performance' } { param($items) $items.Count -eq @($script:PcTweaks | Where-Object category -eq 'performance').Count }
Test-Page 'privacy' { Show-PcPage 'privacy' } { param($items) $items.Count -eq @($script:PcTweaks | Where-Object category -eq 'privacy').Count }
Test-Page 'explorer' { Show-PcPage 'explorer' } { param($items) $items.Count -eq @($script:PcTweaks | Where-Object category -eq 'explorer').Count }
Test-Page 'startup' { Show-PcPage 'startup' } {
    param($items)
    $kinds = $items | Group-Object { $_.Data.Kind } | ForEach-Object { '{0} {1}' -f $_.Count, $_.Name }
    Write-Host "    $($kinds -join ', ')"
    # Only programs and tasks can be ticked; every card knows its kind
    $wrong = @($items | Where-Object { -not $_.Data.Kind -or ($_.Selectable -ne (@('program', 'task') -contains $_.Data.Kind)) })
    ($Ui.EmptyText.Visibility -eq 'Visible' -or $items.Count -gt 0) -and $wrong.Count -eq 0 -and $Ui.PageInfo.Text -notlike 'startup.*'
}
Test-Page 'startup kinds filter' { $Ui.StatusFilter.SelectedItem = @($Ui.StatusFilter.Items | Where-Object Tag -eq 'startupServices')[0] } {
    param($items)
    $visible = @($items | Where-Object { Test-PcItemVisible $_ })
    Write-Host "    services shown: $($visible.Count)"
    $ok = @($visible | Where-Object { $_.Data.Kind -ne 'service' }).Count -eq 0
    $Ui.StatusFilter.SelectedIndex = 0
    $ok
}
Test-Page 'monitor' { Show-PcPage 'monitor'; Start-Sleep -Seconds 2; Update-PcMonitor } {
    param($items)
    $cores = @($Ui.MonCores.ItemsSource).Count
    $procs = @($Ui.MonProcs.ItemsSource).Count
    Write-Host "    cpu $($Ui.MonCpuValue.Text), memory $($Ui.MonMemValue.Text), gpu '$($Ui.MonGpuName.Text)', $cores cores, $procs programs, network $(@($Ui.MonNet.ItemsSource).Count), disks $(@($Ui.MonDisks.ItemsSource).Count)"
    $texts = @($Ui.MonCpuValue.Text, $Ui.MonMemText.Text, $Ui.MonGpuName.Text, $Ui.MonSystem.Text, $Ui.MonProcTitle.Text, $Ui.MonNote.Text)
    $Ui.MonitorPanel.Visibility -eq 'Visible' -and $script:PcMonitorOn -and $cores -eq [Environment]::ProcessorCount -and $procs -gt 0 -and
        @($texts | Where-Object { $_ -like 'monitor.*' }).Count -eq 0
}
Test-Page 'leaving monitor' { Show-PcPage 'privacy' } { param($items) $Ui.MonitorPanel.Visibility -eq 'Collapsed' -and -not $script:PcMonitorOn }
Test-Page 'kits' { Show-PcPage 'kits' } {
    param($items)
    # The catalog only: nothing checked online, nothing ticked, every kit tile ticks only its own apps
    $catalog = Get-PcKitCatalog
    $tiles = @($Ui.KitTiles.ItemsSource)
    $unchecked = @($items | Where-Object State -eq 'Unknown').Count
    $kit = $catalog.Kits[0]
    Select-PcKit $kit.Id
    $ticked = @($items | Where-Object IsSelected | ForEach-Object Id | Sort-Object) -join ','
    $expected = @($kit.Apps | Sort-Object) -join ','
    Write-Host "    $($items.Count) apps, $($tiles.Count) kits, '$($kit.Name)' ticked $ticked"
    Select-PcVisibleItems $false
    $Ui.KitsPanel.Visibility -eq 'Visible' -and $items.Count -eq @($catalog.Apps).Count -and $tiles.Count -eq @($catalog.Kits).Count -and
        $unchecked -eq $items.Count -and $ticked -eq $expected -and $Ui.PageInfo.Text -notlike 'kits.*'
}
Test-Page 'kits category filter' { $Ui.StatusFilter.SelectedItem = @($Ui.StatusFilter.Items | Where-Object Tag -eq 'kits.cat.browser')[0] } {
    param($items)
    $visible = @($items | Where-Object { Test-PcItemVisible $_ })
    Write-Host "    '$($Ui.StatusFilter.SelectedItem.Content)' shows $($visible.Count)"
    $ok = $visible.Count -gt 0 -and @($visible | Where-Object { $_.Data.Category -ne 'browser' }).Count -eq 0 -and "$($Ui.StatusFilter.SelectedItem.Content)" -notlike 'kits.*'
    $Ui.StatusFilter.SelectedIndex = 0
    $ok
}
Test-Page 'leaving kits' { Show-PcPage 'privacy' } { param($items) $Ui.KitsPanel.Visibility -eq 'Collapsed' }
Test-Page 'device power' { Show-PcPage 'devices' } {
    param($items)
    foreach ($i in $items) { Write-Host "    $($i.Title) | $($i.Detail) | $($i.Badge)" }
    # Read only: every card has a kind and a state in the current language
    ($Ui.EmptyText.Visibility -eq 'Visible' -or $items.Count -gt 0) -and
        @($items | Where-Object { $_.Detail -like 'devices.*' -or $_.Badge -like 'devices.*' }).Count -eq 0 -and $Ui.PageInfo.Text -notlike 'devices.*'
}
Test-Page 'search filter' { Show-PcPage 'privacy'; Wait-PcJob; $Ui.SearchBox.Text = 'Copilot' } {
    param($items)
    $visible = @($items | Where-Object { Test-PcItemVisible $_ }).Count
    Write-Host "    'Copilot' shows $visible of $($items.Count)"
    $visible -gt 0 -and $visible -lt $items.Count
}
Test-Page 'maintenance' { Show-PcPage 'maintenance' } { param($items) $items.Count -eq @($script:PcMaintenanceTasks).Count }
Test-Page 'restore points' { Show-PcPage 'restore' } { param($items) $Ui.EmptyText.Visibility -eq 'Visible' -or $items.Count -gt 0 }
Test-Page 'history' { Show-PcPage 'history' } { param($items) $Ui.EmptyText.Visibility -eq 'Visible' -or $items.Count -gt 0 }
Test-Page 'about' { Show-PcPage 'about' } {
    param($items)
    $features = @($Ui.AboutFeatures.ItemsSource).Count
    Write-Host "    $features features, $($Ui.LinkRepo.NavigateUri), window icon: $([bool]$Ui.Window.Icon)"
    Write-Host "    Pix card: $($Ui.SupportCard.Visibility), key $($Ui.PixKey.Text), QR loaded: $([bool]$Ui.PixQr.Source)"
    if ($Ui.SupportCard.Visibility -ne 'Visible' -or $Ui.PixKey.Text -ne $script:PcDonation.PixKey -or -not $Ui.PixQr.Source) { return $false }
    # A missing text key would show up as the key itself
    $Ui.AboutPanel.Visibility -eq 'Visible' -and $features -ge 5 -and "$($Ui.LinkRepo.NavigateUri)" -eq $script:PcLinks.Repository -and
        [bool]$Ui.Window.Icon -and [bool]$Ui.LogoImage.Source -and $Ui.AboutWhat.Text -notlike 'about.*' -and $Ui.AboutAuthorBio.Text -notlike 'about.*'
}
Test-Page 'leaving about' { Show-PcPage 'maintenance' } { param($items) $Ui.AboutPanel.Visibility -eq 'Collapsed' }
Test-Page 'memory' { Show-PcPage 'memory' } {
    param($items)
    Write-Host ('    ' + $Ui.PageInfo.Text.Split("`n")[0])
    $Ui.MemoryBar.Visibility -eq 'Visible' -and $Ui.MemoryBar.Value -gt 0 -and $items.Count -gt 0
}
Test-Page 'apps status filter' { Show-PcPage 'apps'; Wait-PcJob; $Ui.StatusFilter.SelectedIndex = 2 } {
    param($items)
    $visible = @($items | Where-Object { Test-PcItemVisible $_ })
    $expected = @($items | Where-Object { $_.State -eq 'NotInstalled' })
    Write-Host "    '$($Ui.StatusFilter.SelectedItem.Content)' shows $($visible.Count) of $($items.Count)"
    $Ui.StatusFilter.SelectedItem.Tag -eq 'notInstalled' -and $visible.Count -eq $expected.Count
}
Test-Page 'tick all shown' { Select-PcVisibleItems $true } {
    param($items)
    $n = @(Get-PcSelectedItems).Count
    Write-Host "    ticked $n, footer '$($Ui.SelectionText.Text)'"
    $n -eq @($items | Where-Object { (Test-PcItemVisible $_) -and $_.Selectable -and $_.IsEnabled }).Count -and ($n -eq 0 -or [bool]$Ui.SelectionText.Text)
}
Test-Page 'untick all' { Select-PcVisibleItems $false } { param($items) @($items | Where-Object IsSelected).Count -eq 0 -and -not $Ui.SelectionText.Text }
Test-Page 'filter resets on page change' { Show-PcPage 'privacy' } { param($items) $script:PcStatusFilter -eq 'all' -and $Ui.StatusFilter.SelectedItem.Tag -eq 'all' }
Test-Page 'theme switch' { Set-PcTheme 'dark' } {
    param($items)
    $dark = $Ui.Window.Resources['Bg'].Color.ToString()
    Set-PcTheme 'light'
    $light = $Ui.Window.Resources['Bg'].Color.ToString()
    Write-Host "    dark $dark, light $light"
    # The ground color of each palette, as Set-PcPalette puts it in the window
    $dark -eq ('#FF' + $script:PcPalettes.dark.Bg.TrimStart('#')) -and $light -eq ('#FF' + $script:PcPalettes.light.Bg.TrimStart('#'))
}
Test-Page 'theme box remembers' { $Ui.ThemeBox.SelectedIndex = 2 } {
    param($items)
    $saved = Get-PcPreference 'Theme'
    $ok = $script:PcTheme -eq 'dark' -and $saved -eq 'dark'
    $Ui.ThemeBox.SelectedIndex = 0
    Write-Host "    saved '$saved', back to '$(Get-PcPreference 'Theme')'"
    $ok -and (Get-PcPreference 'Theme') -eq 'auto'
}
Test-Page 'appearance' { Update-PcAppearanceOptions; ($Ui.AccentOptions.Children | Where-Object Tag -eq 'blue').RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Button]::ClickEvent))); Set-PcAppearance -Scale 1.25 } {
    param($items)
    $accent = $Ui.Window.Resources['Accent'].Color.ToString()
    $scale = $Ui.Window.Content.LayoutTransform.ScaleX
    $saved = '{0}/{1}' -f (Get-PcPreference 'Accent'), (Get-PcPreference 'Scale')
    $ok = $accent -eq ('#FF' + $script:PcAccents.blue[$script:PcTheme].Accent.TrimStart('#')) -and $scale -eq 1.25 -and $Ui.Window.MinWidth -eq [Math]::Min(940 * 1.25, [System.Windows.SystemParameters]::WorkArea.Width) -and $saved -eq 'blue/1.25' -and
        $Ui.ScaleOptions.Children.Count -eq $script:PcScales.Count -and $Ui.AccentOptions.Children.Count -eq $script:PcAccents.Count
    Set-PcAppearance -Scale 1.0 -Accent 'red'
    Write-Host "    accent $accent, scale $scale, saved '$saved', back to $($Ui.Window.Resources['Accent'].Color) at $($Ui.Window.Content.LayoutTransform.Value.M11)"
    $ok -and $Ui.Window.Content.LayoutTransform.Value.IsIdentity -and $Ui.Window.MinWidth -eq [Math]::Min(940, [System.Windows.SystemParameters]::WorkArea.Width) -and (Get-PcPreference 'Accent') -eq 'red'
}
$startLanguage = $Pc.Language
Test-Page 'language box remembers' {
    $other = @($Ui.LanguageBox.Items | Where-Object { $_.Tag -ne $startLanguage })[0]
    $Ui.LanguageBox.SelectedItem = $other
} {
    param($items)
    $saved = Get-PcPreference 'Language'
    Write-Host "    switched to '$($Pc.Language)', saved '$saved', title '$($Ui.PageTitle.Text)'"
    $saved -eq $Pc.Language -and $Pc.Language -ne $startLanguage -and $Ui.PageTitle.Text -notlike 'page.*'
}
# New-version notice, never on the network: the request is replaced by a counter, the question by
# a fixed answer, and a completed check is faked with a canned list
$script:UpdateRequests = 0
function Start-PcUpdateCheck([switch]$Manual) { $script:UpdateRequests++ }
$script:UpdateAnswer = $false
function Confirm-PcAction([string]$Text) { $script:UpdateAsked = $Text; return $script:UpdateAnswer }
Test-Page 'new-version question: No' {
    Remove-ItemProperty -LiteralPath $script:PcPreferencesKey -Name 'UpdateCheck', 'UpdateCheckedOn', 'UpdateLatest' -ErrorAction SilentlyContinue
    Initialize-PcUpdateCheck
    Initialize-PcUpdateCheck
} {
    param($items)
    Write-Host "    asked: '$($script:UpdateAsked.Split("`n")[0])', saved '$(Get-PcPreference 'UpdateCheck')', requests $script:UpdateRequests"
    # Asked once; the second opening neither asks again nor goes online
    $script:UpdateAsked -eq (Get-PcText 'update.ask') -and (Get-PcPreference 'UpdateCheck') -eq 'off' -and $script:UpdateRequests -eq 0
}
Test-Page 'new-version question: Yes' {
    Remove-ItemProperty -LiteralPath $script:PcPreferencesKey -Name 'UpdateCheck' -ErrorAction SilentlyContinue
    $script:UpdateAnswer = $true
    Initialize-PcUpdateCheck
    Initialize-PcUpdateCheck
} {
    param($items)
    Write-Host "    saved '$(Get-PcPreference 'UpdateCheck')', checked on '$(Get-PcPreference 'UpdateCheckedOn')', requests $script:UpdateRequests"
    # One request a day, even if it fails
    (Get-PcPreference 'UpdateCheck') -eq 'on' -and $script:UpdateRequests -eq 1 -and (Get-PcPreference 'UpdateCheckedOn') -eq (Get-Date -Format 'yyyy-MM-dd')
}
Test-Page 'new-version notice' {
    Set-PcPreference 'UpdateCheck' 'on'
    Set-PcPreference 'UpdateCheckedOn' (Get-Date -Format 'yyyy-MM-dd')
    Set-PcPreference 'UpdateLatest' 'v99.0.0'
    Initialize-PcUpdateCheck
} {
    param($items)
    Write-Host "    '$($Ui.UpdateText.Text) $($Ui.UpdateLinkText.Text)' -> $($Ui.UpdateLink.NavigateUri)"
    # Checked today already: the saved answer shows, and no request goes out
    $Ui.UpdateBar.Visibility -eq 'Visible' -and -not $script:PcUpdateCheck -and $Ui.UpdateText.Text -notlike 'update.*' -and
        "$($Ui.UpdateLink.NavigateUri)" -eq "$($script:PcLinks.Repository)/releases/tag/v99.0.0"
}
Test-Page 'new-version check answers' {
    Show-PcPage 'about'
    $ps = [powershell]::Create()
    $ps.Runspace = [runspacefactory]::CreateRunspace()
    $ps.Runspace.Open()
    [void]$ps.AddScript("'[{`"tag_name`":`"v0.0.1`"}]'")
    $script:PcUpdateCheck = @{ PS = $ps; Handle = $ps.BeginInvoke(); Manual = $true }
    while (-not $script:PcUpdateCheck.Handle.IsCompleted) { Start-Sleep -Milliseconds 50 }
    Complete-PcUpdateCheck
} {
    param($items)
    Write-Host "    About: '$($Ui.UpdateStatus.Text)', box ticked: $($Ui.UpdateAuto.IsChecked)"
    $Ui.UpdateBar.Visibility -eq 'Collapsed' -and (Get-PcPreference 'UpdateLatest') -eq '' -and $Ui.UpdateAuto.IsChecked -and
        $Ui.UpdateStatus.Text -eq (Get-PcText 'update.upToDate' -FormatArgs $script:PcVersion) -and $Ui.UpdateTitle.Text -notlike 'update.*'
}
Test-Page 'new-version box unticked' {
    Show-PcUpdateNotice (Select-PcNewerRelease -Tags 'v99.0.0')
    $Ui.UpdateAuto.IsChecked = $false
    $Ui.UpdateAuto.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
} {
    param($items)
    (Get-PcPreference 'UpdateCheck') -eq 'off' -and $Ui.UpdateBar.Visibility -eq 'Collapsed'
}
Test-Page 'disk page lists the drives' { Show-PcPage 'disk' } {
    param($items)
    $drives = @($Ui.DiskDrives.ItemsSource)
    foreach ($d in $drives) { Write-Host "    $($d.Title) $($d.Detail) | $($d.Badge) | $($d.Level)%" }
    # Nothing is read until the click
    $drives.Count -gt 0 -and @($drives | Where-Object IsSelected).Count -eq 1 -and $Ui.DiskResult.Visibility -eq 'Collapsed' -and
        $Ui.EmptyText.Visibility -eq 'Visible' -and $Ui.PrimaryAction.IsEnabled
}
Test-Page 'disk reading (a small folder)' {
    # A whole drive takes minutes; the same page code on a small folder that has subfolders
    $script:PcDiskDrive = Join-Path $env:WINDIR 'System32\drivers'
    Invoke-PcScanDisk
} {
    param($items)
    $rows = @($Ui.DiskFolders.ItemsSource)
    $types = @($Ui.DiskTypes.ItemsSource)
    $files = @($Ui.DiskFiles.ItemsSource)
    Write-Host "    $($Ui.DiskWhere.Text): $($Ui.DiskWhereNote.Text)"
    foreach ($r in $rows | Select-Object -First 4) { Write-Host "    [$($r.Badge)] $($r.Title) | $($r.Detail)" }
    Write-Host "    types: $(($types | ForEach-Object { '{0} {1}' -f $_.Title, $_.Badge }) -join ', ')"
    $drill = @($rows | Where-Object Selectable) | Select-Object -First 1
    $ok = $rows.Count -gt 0 -and $types.Count -gt 0 -and $files.Count -gt 0 -and $Ui.DiskResult.Visibility -eq 'Visible' -and
        @($rows + $types + $files | Where-Object { $_.Title -like 'disk.*' -or $_.Detail -like 'disk.*' }).Count -eq 0
    if ($drill) {
        # Into a folder and back up, without reading the disk again
        Invoke-PcDiskRowClick ([pscustomobject]@{ DataContext = $drill; Tag = 'drill' })
        $inside = $Ui.DiskWhere.Text
        $Ui.DiskUp.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
        Write-Host "    went into $inside and back to $($Ui.DiskWhere.Text)"
        $ok = $ok -and $inside -eq $drill.Data.Path -and $Ui.DiskWhere.Text.TrimEnd([char]'\') -eq $script:PcDiskDrive.TrimEnd([char]'\')
    }
    # Not an administrator here: nothing is saved, and the comparison card says why
    $compare = "$($Ui.DiskCompareNote.Text)"
    Write-Host "    compare: $($Ui.DiskCompareCard.Visibility) '$compare'"
    $ok -and ($script:PcIsAdmin -or ($Ui.DiskCompareCard.Visibility -eq 'Visible' -and $compare -eq (Get-PcText 'disk.compareNeedsAdmin')))
}
Test-Page 'disk duplicates (read only)' { Invoke-PcFindDuplicates } {
    param($items)
    $rows = @($Ui.DiskDups.ItemsSource)
    Write-Host "    $($rows.Count) rows | $($Ui.DiskDupNote.Text.Split("`n")[0])"
    # Only "Show" links: nothing to delete from here
    @($rows | Where-Object { $_.Title -like 'disk.*' -or $_.Detail -like 'disk.*' }).Count -eq 0 -and $Ui.DiskDupNote.Text -notlike 'disk.*' -and
        @($rows | Where-Object { $_.LinkText -and $_.LinkText -ne (Get-PcText 'disk.show') }).Count -eq 0
}
Test-Page 'health page reads only' { Show-PcPage 'health' } {
    param($items)
    $charts = @($Ui.HealthCharts.ItemsSource)
    foreach ($i in $items) { Write-Host "    [$($i.Badge)] $($i.Title): $(($i.Detail -split "`n")[0])" }
    foreach ($c in $charts) { Write-Host "    chart $($c.Title): $(@($c.Data).Count) bars, $($c.Badge) .. $($c.Tag)" }
    $texts = @($items | ForEach-Object { $_.Title; $_.Detail; $_.Badge }) + @($charts | ForEach-Object { $_.Title; $_.Detail })
    $items.Count -gt 0 -and @($texts | Where-Object { $_ -like 'health.*' }).Count -eq 0 -and
        ($charts.Count -eq 0) -eq ($Ui.HealthCharts.Visibility -eq 'Collapsed')
}
function Get-QuarantinePrint { $q = Get-Item -LiteralPath (Join-Path $Pc.DataDir 'quarantine.json') -ErrorAction SilentlyContinue; if ($q) { $q.LastWriteTimeUtc.Ticks } else { 'none' } }
Test-Page 'programs page reads only' { $script:QuarantinePrint = Get-QuarantinePrint; Show-PcPage 'programs' } {
    param($items)
    $here = @($items | Where-Object Selectable)
    $settings = @($items | Where-Object { -not $_.Selectable })
    foreach ($i in @($here | Select-Object -First 3) + @($settings | Select-Object -First 2)) { Write-Host "    $($i.Title) | $($i.Detail) | $($i.Badge) | $($i.Tag) | $($i.Meta)" }
    Write-Host "    $($items.Count) programs: $($here.Count) from here, $($settings.Count) in Settings"
    # Nothing ticked, every card in words, and opening it wrote no quarantine file
    $items.Count -gt 0 -and @($items | Where-Object IsSelected).Count -eq 0 -and
        @($items | Where-Object { $_.Meta -like 'programs.*' -or $_.Tag -like 'programs.*' }).Count -eq 0 -and
        (Get-QuarantinePrint) -eq $script:QuarantinePrint -and $Ui.FilterBar.Visibility -eq 'Visible'
}
Test-Page 'quarantine page reads only' { $script:QuarantinePrint = Get-QuarantinePrint; Show-PcPage 'quarantine' } {
    param($items)
    Write-Host "    $($items.Count) in the quarantine"
    ($items.Count -gt 0 -or $Ui.EmptyText.Visibility -eq 'Visible') -and (Get-QuarantinePrint) -eq $script:QuarantinePrint
}
Test-Page 'game mode page reads only' { Show-PcPage 'gamemode' } {
    param($items)
    $plan = @($items | Where-Object Id -eq 'plan') | Select-Object -First 1
    $indexing = @($items | Where-Object Id -eq 'indexing') | Select-Object -First 1
    Write-Host "    plan: $($plan.Detail)"
    Write-Host "    indexing: $($indexing.Detail) | apps: $(@($items | Where-Object Id -eq 'app').Count)"
    # Only the plan may come ticked; opening the page writes no game mode file
    $plan -and $indexing -and -not $indexing.IsSelected -and @($items | Where-Object { $_.Id -eq 'app' -and $_.IsSelected }).Count -eq 0 -and
        -not (Test-Path -LiteralPath (Join-Path $Pc.DataDir 'gamemode.json')) -and $Ui.PrimaryAction.Content -eq (Get-PcText 'button.gameModeOn') -and
        $Ui.GameChip.Visibility -eq 'Collapsed'
}
Test-Page 'quick search: a page' {
    Open-PcPalette
    $Ui.PaletteBox.Text = Get-PcText 'nav.memory'
    $script:SmokePalette = @($Ui.PaletteList.ItemsSource | ForEach-Object Title)
    Invoke-PcPaletteEntry $Ui.PaletteList.SelectedItem
} {
    param($items)
    Write-Host "    found: $($script:SmokePalette -join ', ')"
    # Done jobs leave the taskbar button plain
    $script:PcPage -eq 'memory' -and $Ui.PaletteLayer.Visibility -eq 'Collapsed' -and $Ui.Window.TaskbarItemInfo.ProgressState -eq 'None'
}
Test-Page 'quick search: a setting' {
    $script:SmokeTweak = Resolve-PcLocalized (@($script:PcTweaks | Where-Object category -eq 'explorer')[0].title)
    Open-PcPalette
    $Ui.PaletteBox.Text = $script:SmokeTweak
    Invoke-PcPaletteEntry $Ui.PaletteList.SelectedItem
} {
    param($items)
    $shown = @($items | Where-Object { Test-PcItemVisible $_ })
    Write-Host "    '$script:SmokeTweak': page $script:PcPage, $($shown.Count) shown"
    $script:PcPage -eq 'explorer' -and $Ui.SearchBox.Text -eq $script:SmokeTweak -and $shown.Count -ge 1 -and $shown.Count -lt $items.Count
}
Remove-Item -LiteralPath $script:PcPreferencesKey -Recurse -Force -ErrorAction SilentlyContinue
Test-Page 'disk health' {
    $script:SmokeDisk = @()
    Start-PcJob -Work { param($Sync) @(Get-PcDiskHealth) } -OnDone { param($r) $script:SmokeDisk = @($r) }
} { param($items) Write-Host ('    ' + ($script:SmokeDisk -join ' | ')); $script:SmokeDisk.Count -gt 0 }

exit $failures
