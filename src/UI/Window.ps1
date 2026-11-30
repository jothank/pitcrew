# WPF front end. Everything slow (restore points, Windows Update, cleanup, winget) runs in a
# background runspace through Start-PcJob, so the window never freezes. Event handlers can't see
# function locals, so live UI objects are kept in $script:Ui.

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

if (-not ('PitCrew.ListItem' -as [type])) {
    Add-Type -TypeDefinition @'
using System.ComponentModel;
namespace PitCrew {
    // One card in the list. Every page (tweaks, cleanup, apps, drivers) maps its data onto this.
    public class ListItem : INotifyPropertyChanged {
        public event PropertyChangedEventHandler PropertyChanged;
        void Notify(string name) { var h = PropertyChanged; if (h != null) h(this, new PropertyChangedEventArgs(name)); }

        string title = "", detail = "", badge = "", badgeKind = "neutral", tag = "", tagKind = "neutral", meta = "", link, linkText = "", icon = "";
        bool isSelected, isEnabled = true, selectable = true;
        double level;
        // A number for templates that draw it: a meter's 0-100, a chart bar's height in pixels
        public double Level { get { return level; } set { level = value; Notify("Level"); } }
        // A Segoe Fluent Icons / MDL2 character
        public string Icon { get { return icon; } set { icon = value; Notify("Icon"); } }

        public string Id { get; set; }
        public object Data { get; set; }
        // Untranslated state the status filter works on (Applied, NotApplied, Installed, On...)
        public string State { get; set; }
        public string Title { get { return title; } set { title = value; Notify("Title"); } }
        public string Detail { get { return detail; } set { detail = value; Notify("Detail"); } }
        public string Badge { get { return badge; } set { badge = value; Notify("Badge"); } }
        public string BadgeKind { get { return badgeKind; } set { badgeKind = value; Notify("BadgeKind"); } }
        public string Tag { get { return tag; } set { tag = value; Notify("Tag"); } }
        public string TagKind { get { return tagKind; } set { tagKind = value; Notify("TagKind"); } }
        public string Meta { get { return meta; } set { meta = value; Notify("Meta"); } }
        public string Link { get { return link; } set { link = value; Notify("Link"); } }
        public string LinkText { get { return linkText; } set { linkText = value; Notify("LinkText"); } }
        public bool IsSelected { get { return isSelected; } set { isSelected = value; Notify("IsSelected"); } }
        public bool IsEnabled { get { return isEnabled; } set { isEnabled = value; Notify("IsEnabled"); } }
        // False for read-only lists (restore points): the card shows no checkbox
        public bool Selectable { get { return selectable; } set { selectable = value; Notify("Selectable"); } }
    }
}
'@
}

if (-not ('PitCrew.NativeShell' -as [type])) {
    # Gives the window its own taskbar button and icon instead of grouping it with PowerShell
    Add-Type -Namespace PitCrew -Name NativeShell -MemberDefinition @'
[DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
public static extern void SetCurrentProcessExplicitAppUserModelID(string appId);
[DllImport("dwmapi.dll")]
public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);
'@
}

# --- Themes ---------------------------------------------------------------------------------------

# Light must match the defaults in Theme.xaml (switching back from dark restores these)
$script:PcPalettes = @{
    light = @{
        Bg = '#F2F3F7'; Surface = '#FFFFFF'; SurfaceAlt = '#EBEDF2'; SurfaceHover = '#F6F7FA'; Line = '#E1E4EA'; LineStrong = '#C9CED8'
        Ink = '#111722'; Body = '#384050'; Muted = '#5A6374'; Faint = '#79828F'; Link = '#0B62D6'
        Accent = '#E10600'; AccentText = '#FFFFFF'; AccentInk = '#C40500'; AccentSoft = '#17E10600'; Accent2 = '#1287D9'
        Glow = '#1CE10600'; Glow2 = '#1C1287D9'; PillBg = '#EEF0F4'; PillText = '#485062'
        Good = '#1E9E5A'; GoodBg = '#E6F6EC'; GoodText = '#17703F'; Warn = '#D48806'; WarnBg = '#FFF4DF'; WarnText = '#8A5200'; WarnLine = '#F0D199'
        Bad = '#D92D20'; BadBg = '#FDECEB'; BadText = '#B42318'; InfoBg = '#E8F0FD'; InfoText = '#0B62D6'
        InputBg = '#FFFFFF'; Thumb = '#C5CAD3'; Track = '#E6E9EF'; Hero = '#111722'; HeroText = '#C9CED6'; Scrim = '#66111722'
    }
    # Deep blue-black ground with glass panels, the red of the logo and a cold blue as second color
    dark = @{
        Bg = '#070B14'; Surface = '#0E1524'; SurfaceAlt = '#182133'; SurfaceHover = '#131B2C'; Line = '#1C2537'; LineStrong = '#2B3750'
        Ink = '#E9EEF7'; Body = '#C2CADA'; Muted = '#97A3BA'; Faint = '#7683A0'; Link = '#8EC9FF'
        Accent = '#E10600'; AccentText = '#FFFFFF'; AccentInk = '#FF6A5F'; AccentSoft = '#29E10600'; Accent2 = '#9ED6FF'
        Glow = '#38E10600'; Glow2 = '#2E5AA9FF'; PillBg = '#1B2436'; PillText = '#B9C3D6'
        Good = '#7FE0B4'; GoodBg = '#12302A'; GoodText = '#8FE6BF'; Warn = '#F4C26B'; WarnBg = '#2E2412'; WarnText = '#F6CC80'; WarnLine = '#4F3E1C'
        Bad = '#FF6B7A'; BadBg = '#3A1620'; BadText = '#FF8C98'; InfoBg = '#12223D'; InfoText = '#9ACBFF'
        InputBg = '#0A101C'; Thumb = '#2A3549'; Track = '#1A2335'; Hero = '#0B1220'; HeroText = '#C2CADA'; Scrim = '#B3030509'
    }
}
$script:PcThemeChoice = 'auto'
$script:PcTheme = 'light'

function ConvertFrom-PcXaml([string]$Xaml) {
    # Every window and dialog gets the shared theme dictionary (styles and palette) in its resources
    $theme = [IO.File]::ReadAllText((Join-Path $Pc.Root 'src\UI\Theme.xaml')) -replace '^\s*<\?xml[^>]*\?>', ''
    [Windows.Markup.XamlReader]::Parse($Xaml.Replace('<!--THEME-->', $theme))
}

function Get-PcEffectiveTheme([string]$Choice) {
    if (@('light', 'dark') -contains $Choice) { return $Choice }
    # Automatic: the app mode chosen in Windows Settings > Personalization > Colors
    try {
        $light = Get-ItemPropertyValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'AppsUseLightTheme' -ErrorAction Stop
        if ($light -eq 0) { return 'dark' }
    } catch { }
    return 'light'
}

# Accent colors the person can pick (the gear at the top). Each one replaces the four accent keys
# of the palette, per theme; white text on Accent stays at 4.5:1 or more (a test checks it).
$script:PcAccents = [ordered]@{
    red    = @{ light = @{ Accent = '#E10600'; AccentInk = '#C40500'; AccentSoft = '#17E10600'; Glow = '#1CE10600' }
                dark  = @{ Accent = '#E10600'; AccentInk = '#FF6A5F'; AccentSoft = '#29E10600'; Glow = '#38E10600' } }
    blue   = @{ light = @{ Accent = '#0B62D6'; AccentInk = '#0A55BA'; AccentSoft = '#170B62D6'; Glow = '#1C0B62D6' }
                dark  = @{ Accent = '#0B62D6'; AccentInk = '#7DB8FF'; AccentSoft = '#330B62D6'; Glow = '#400B62D6' } }
    green  = @{ light = @{ Accent = '#15803D'; AccentInk = '#126B33'; AccentSoft = '#1715803D'; Glow = '#1C15803D' }
                dark  = @{ Accent = '#15803D'; AccentInk = '#6EDB98'; AccentSoft = '#3315803D'; Glow = '#4015803D' } }
    purple = @{ light = @{ Accent = '#7C3AED'; AccentInk = '#6D28D9'; AccentSoft = '#177C3AED'; Glow = '#1C7C3AED' }
                dark  = @{ Accent = '#7C3AED'; AccentInk = '#B79BFF'; AccentSoft = '#337C3AED'; Glow = '#407C3AED' } }
    orange = @{ light = @{ Accent = '#C2410C'; AccentInk = '#A8380A'; AccentSoft = '#17C2410C'; Glow = '#1CC2410C' }
                dark  = @{ Accent = '#C2410C'; AccentInk = '#FF9A66'; AccentSoft = '#33C2410C'; Glow = '#40C2410C' } }
    pink   = @{ light = @{ Accent = '#BE185D'; AccentInk = '#A3154F'; AccentSoft = '#17BE185D'; Glow = '#1CBE185D' }
                dark  = @{ Accent = '#BE185D'; AccentInk = '#FF7EB3'; AccentSoft = '#33BE185D'; Glow = '#40BE185D' } }
}
$script:PcAccent = 'red'
# Interface sizes (a LayoutTransform on the window's content and on every dialog)
$script:PcScales = @(0.9, 1.0, 1.1, 1.25)
$script:PcScale = 1.0

function Set-PcPalette($Resources, [string]$Theme) {
    $colors = @{} + $script:PcPalettes[$Theme]
    # The accent picked at the top replaces the palette's own (red) accent
    $accent = $script:PcAccents[$script:PcAccent]
    if ($accent) { foreach ($k in $accent[$Theme].Keys) { $colors[$k] = $accent[$Theme][$k] } }
    foreach ($entry in $colors.GetEnumerator()) {
        $brush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($entry.Value))
        $brush.Freeze()
        # The cast unwraps PowerShell's PSObject; WPF only accepts the brush itself
        $Resources[$entry.Key] = [Windows.Media.SolidColorBrush]$brush
    }
}

function Get-PcContrast([string]$Foreground, [string]$Background) {
    # WCAG contrast ratio between two #RRGGBB colors (alpha ignored)
    $lum = {
        param($hex)
        $c = [Windows.Media.ColorConverter]::ConvertFromString($hex)
        $parts = foreach ($v in $c.R, $c.G, $c.B) { $s = $v / 255.0; if ($s -le 0.03928) { $s / 12.92 } else { [Math]::Pow(($s + 0.055) / 1.055, 2.4) } }
        0.2126 * $parts[0] + 0.7152 * $parts[1] + 0.0722 * $parts[2]
    }
    $a = & $lum $Foreground; $b = & $lum $Background
    return ([Math]::Max($a, $b) + 0.05) / ([Math]::Min($a, $b) + 0.05)
}

$script:PcSwatchTemplate = $null

function Update-PcAppearanceOptions {
    # The gear's panel: four sizes (the current one filled) and one round swatch per accent (a ring
    # around the current one). Built here because the swatches show the colors themselves.
    $Ui.AppearanceTitle.Text = Get-PcText 'appearance.title'
    $Ui.AppearanceSizeLabel.Text = Get-PcText 'appearance.size'
    $Ui.AppearanceAccentLabel.Text = Get-PcText 'appearance.accent'
    $Ui.AppearanceButton.ToolTip = Get-PcText 'appearance.title'
    $Ui.ScaleOptions.Children.Clear()
    foreach ($s in $script:PcScales) {
        $b = New-Object System.Windows.Controls.Button
        $b.SetResourceReference([System.Windows.FrameworkElement]::StyleProperty, $(if ($s -eq $script:PcScale) { 'PrimaryButton' } else { 'SecondaryButton' }))
        $b.Content = '{0}%' -f [int][Math]::Round($s * 100)
        $b.Tag = [double]$s
        $b.Margin = '0,0,6,0'
        $b.Padding = '0,7'
        $b.Add_Click({ Set-PcAppearance -Scale ([double]$this.Tag) })
        [void]$Ui.ScaleOptions.Children.Add($b)
    }
    if (-not $script:PcSwatchTemplate) {
        $script:PcSwatchTemplate = [Windows.Markup.XamlReader]::Parse(
            '<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" TargetType="Button">' +
            '<Grid Width="34" Height="34" Background="Transparent"><Ellipse Stroke="{TemplateBinding BorderBrush}" StrokeThickness="2"/>' +
            '<Ellipse Margin="5" Fill="{TemplateBinding Background}"/></Grid></ControlTemplate>')
    }
    $Ui.AccentOptions.Children.Clear()
    foreach ($name in $script:PcAccents.Keys) {
        $b = New-Object System.Windows.Controls.Button
        $b.Template = $script:PcSwatchTemplate
        $b.Background = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($script:PcAccents[$name][$script:PcTheme].Accent))
        if ($name -eq $script:PcAccent) { $b.SetResourceReference([System.Windows.Controls.Control]::BorderBrushProperty, 'Ink') } else { $b.BorderBrush = [Windows.Media.Brushes]::Transparent }
        $b.Tag = $name
        $b.ToolTip = Get-PcText "accent.$name"
        $b.Cursor = 'Hand'
        $b.Margin = '0,0,8,6'
        $b.Add_Click({ Set-PcAppearance -Accent ([string]$this.Tag) })
        [void]$Ui.AccentOptions.Children.Add($b)
    }
}

function Set-PcAppearance([double]$Scale = 0, [string]$Accent = '') {
    # Applied at once and remembered for next time
    if ($Scale -gt 0 -and $script:PcScales -contains $Scale) {
        $script:PcScale = $Scale
        Set-PcPreference 'Scale' ([string]$Scale).Replace(',', '.')
        Set-PcScale $Ui.Window.Content
        Set-PcWindowMinimum $Ui.Window
    }
    if ($Accent -and $script:PcAccents.Contains($Accent)) {
        $script:PcAccent = $Accent
        Set-PcPreference 'Accent' $Accent
        Set-PcTheme $script:PcThemeChoice
    }
    Update-PcAppearanceOptions
}

function Set-PcWindowMinimum($Window) {
    # The smallest window keeps the same room for the content at any size, but never more than the
    # screen has (a 1366x768 laptop at 125% has about 1093x575 to give)
    $area = [System.Windows.SystemParameters]::WorkArea
    $Window.MinWidth = [Math]::Min(940 * $script:PcScale, $area.Width)
    $Window.MinHeight = [Math]::Min(600 * [Math]::Min($script:PcScale, 1.1), $area.Height)
    if ($Window.Width -gt $area.Width) { $Window.Width = $area.Width }
    if ($Window.Height -gt $area.Height) { $Window.Height = $area.Height }
}

function Set-PcScale($Element) {
    # The whole content grows or shrinks; text stays sharp because it is laid out at that size
    if (-not $Element) { return }
    $Element.LayoutTransform = if ($script:PcScale -eq 1.0) { [System.Windows.Media.Transform]::Identity } else { New-Object System.Windows.Media.ScaleTransform ($script:PcScale, $script:PcScale) }
}

function Set-PcTitleBarTheme($Window, [string]$Theme) {
    # Dark title bar: attribute 20 on current Windows, 19 on early Windows 10; ignored elsewhere
    try {
        $hwnd = (New-Object Windows.Interop.WindowInteropHelper($Window)).Handle
        if ($hwnd -eq [IntPtr]::Zero) { return }
        $on = [int]($Theme -eq 'dark')
        if ([PitCrew.NativeShell]::DwmSetWindowAttribute($hwnd, 20, [ref]$on, 4) -ne 0) {
            [void][PitCrew.NativeShell]::DwmSetWindowAttribute($hwnd, 19, [ref]$on, 4)
        }
    } catch { }
}

function Set-PcTheme([string]$Choice) {
    $script:PcThemeChoice = $Choice
    $script:PcTheme = Get-PcEffectiveTheme $Choice
    Set-PcPalette $Ui.Window.Resources $script:PcTheme
    Set-PcTitleBarTheme $Ui.Window $script:PcTheme
}

function Initialize-PcDialogWindow($Dialog) {
    # Same colors and title bar as the main window; owned by it only once it is on screen
    Set-PcPalette $Dialog.Resources $script:PcTheme
    Set-PcScale $Dialog.Content
    # A dialog with a set width grows with its content, or the bigger text would be cut; never past the screen
    $area = [System.Windows.SystemParameters]::WorkArea
    if (-not [double]::IsNaN($Dialog.Width) -and $Dialog.Width -gt 0) { $Dialog.Width = [Math]::Min($Dialog.Width * $script:PcScale, $area.Width) }
    $Dialog.MaxHeight = $area.Height
    $Dialog.Add_SourceInitialized({ Set-PcTitleBarTheme $this $script:PcTheme })
    if ($Ui.Window -and $Ui.Window.IsVisible) { $Dialog.Owner = $Ui.Window } else { $Dialog.WindowStartupLocation = 'CenterScreen' }
}

$script:Ui = @{}
$script:PcJob = $null
$script:PcPage = $null
$script:PcIsAdmin = $false
$script:PcOtherUser = $false

$script:PcJobBootstrap = {
    param($Loader, $Context, $WorkText, $Arguments)
    $ErrorActionPreference = 'Stop'
    . $Loader
    Initialize-PcContext @Context
    $work = [scriptblock]::Create($WorkText)
    & $work @Arguments
}

# --- Infrastructure -----------------------------------------------------------------------------

function Start-PcJob {
    # -Cancellable: the job reads $Sync.Cancel and stops early; a Cancel link shows while it runs
    param([Parameter(Mandatory)][scriptblock]$Work, [hashtable]$Arguments = @{}, [Parameter(Mandatory)][scriptblock]$OnDone, [string]$Status, [switch]$Cancellable)
    # One job at a time: a second one would orphan the first and its OnDone would never run
    if ($script:PcJob) { Write-PcLog 'Start-PcJob ignored: another job is running' 'Warn'; return }
    $sync = [hashtable]::Synchronized(@{ Status = $Status })
    $jobArgs = $Arguments.Clone()
    $jobArgs.Sync = $sync
    $ps = [powershell]::Create()
    $ps.Runspace = [runspacefactory]::CreateRunspace()
    $ps.Runspace.ApartmentState = 'STA'
    $ps.Runspace.Open()
    [void]$ps.AddScript($script:PcJobBootstrap.ToString()).
        AddArgument((Join-Path $Pc.Root 'src\Load.ps1')).
        AddArgument((Get-PcContextArgs)).
        AddArgument($Work.ToString()).
        AddArgument($jobArgs)
    $script:PcJob = @{ PS = $ps; Handle = $ps.BeginInvoke(); OnDone = $OnDone; Sync = $sync; Cancellable = [bool]$Cancellable }
    Set-PcBusy $true $Status
    if ($Cancellable) { $Ui.CancelJob.IsEnabled = $true; $Ui.CancelJob.Visibility = 'Visible' }
}

function Complete-PcJob {
    # Called by the dispatcher timer; runs OnDone on the UI thread
    $job = $script:PcJob
    if (-not $job) { return }
    if ($job.Sync.Status) { $Ui.StatusText.Text = $job.Sync.Status }
    # A job that knows how far along it is sets Sync.Percent (0-100)
    $percent = $job.Sync.Percent
    if ($null -ne $percent -and -not $job.Handle.IsCompleted) { Set-PcTaskbarProgress 'Normal' ([double]$percent / 100) }
    if (-not $job.Handle.IsCompleted) { return }
    $script:PcJob = $null
    $Ui.CancelJob.Visibility = 'Collapsed'
    $result = @()
    $failure = $null
    try {
        $result = @($job.PS.EndInvoke($job.Handle))
    } catch {
        $failure = $_.Exception
        while ($failure.InnerException) { $failure = $failure.InnerException }
    }
    foreach ($e in $job.PS.Streams.Error) { Write-PcLog "Job: $e" 'Warn' }
    $job.PS.Runspace.Dispose()
    $job.PS.Dispose()
    Set-PcBusy $false
    # OnDone may replace this with a result line (e.g. how much cleanup can free)
    $Ui.StatusText.Text = Get-PcText 'status.ready'
    if ($failure) {
        Write-PcLog "Job failed: $($failure.Message)" 'Error'
        Set-PcTaskbarProgress 'Error' 1
        Show-PcMessage (Get-PcText 'msg.error' -FormatArgs $failure.Message) 'Error'
        Set-PcTaskbarProgress 'None'
        return
    }
    try { & $job.OnDone $result } catch { Show-PcMessage (Get-PcText 'msg.error' -FormatArgs $_.Exception.Message) 'Error' }
}

function Set-PcTaskbarProgress([string]$State, [double]$Value = 0) {
    # The window's taskbar button: a moving bar while a job runs, filled to the job's own percentage
    # when it reports one, red for a moment when it fails
    $info = $Ui.Window.TaskbarItemInfo
    if (-not $info) { return }
    $info.ProgressState = $State
    $info.ProgressValue = [Math]::Min(1, [Math]::Max(0, $Value))
}

function Set-PcBusy([bool]$IsBusy, [string]$Status) {
    $Ui.Busy.Visibility = if ($IsBusy) { 'Visible' } else { 'Collapsed' }
    Set-PcTaskbarProgress $(if ($IsBusy) { 'Indeterminate' } else { 'None' })
    # Anything that would start another job or switch pages waits until this one ends
    foreach ($control in $Ui.Nav, $Ui.LanguageBox, $Ui.Items, $Ui.RefreshButton, $Ui.ExportProfile, $Ui.PresetBox,
        $Ui.DashAnalysisButton, $Ui.DashMemoryButton, $Ui.AnalysisProfiles, $Ui.QuickSearch, $Ui.DiskDrives, $Ui.DiskUp, $Ui.GameChip, $Ui.DashShortcuts) {
        if ($control) { $control.IsEnabled = -not $IsBusy }
    }
    # Analyze also needs a profile ticked
    if ($Ui.AnalysisRun) { if ($IsBusy) { $Ui.AnalysisRun.IsEnabled = $false } else { Update-PcAnalysisRunButton } }
    if ($IsBusy) {
        $Ui.PrimaryAction.IsEnabled = $false
        $Ui.SecondaryAction.IsEnabled = $false
        if ($Status) { $Ui.StatusText.Text = $Status }
    } else {
        Update-PcActionButtons
    }
}

function Show-PcDialog([string]$Text, [string]$Icon = 'Information', [switch]$Confirm) {
    $dialog = New-PcMessageDialog $Text $Icon -Confirm:$Confirm
    if ($script:PcDialogSound) { $script:PcDialogSound.Play() }
    return [bool]$dialog.ShowDialog()
}

function New-PcMessageDialog([string]$Text, [string]$Icon = 'Information', [switch]$Confirm) {
    # PitCrew's own message box: follows the theme, and the text can be selected and copied
    # (to paste an error into an issue). A confirmation defaults to No, like the Windows one did.
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="PitCrew" Width="480" SizeToContent="Height" WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        ShowInTaskbar="False" FontFamily="Segoe UI" FontSize="13" Background="{DynamicResource Surface}">
  <Window.Resources>
    <ResourceDictionary>
      <ResourceDictionary.MergedDictionaries><!--THEME--></ResourceDictionary.MergedDictionaries>
    </ResourceDictionary>
  </Window.Resources>
  <DockPanel Margin="24,22,24,20">
    <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,20,0,0">
      <Button x:Name="No" Style="{StaticResource SecondaryButton}" MinWidth="88" Visibility="Collapsed"/>
      <Button x:Name="Yes" Style="{StaticResource PrimaryButton}" MinWidth="88"/>
    </StackPanel>
    <Border x:Name="Badge" DockPanel.Dock="Left" Width="34" Height="34" CornerRadius="17" VerticalAlignment="Top" Margin="0,0,14,0">
      <TextBlock x:Name="Glyph" FontSize="17" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center"/>
    </Border>
    <ScrollViewer MaxHeight="440" VerticalScrollBarVisibility="Auto">
      <TextBox x:Name="Message" IsReadOnly="True" TextWrapping="Wrap" BorderThickness="0" Background="Transparent" Padding="0" Margin="0,7,0,0"/>
    </ScrollViewer>
  </DockPanel>
</Window>
'@
    $dialog = ConvertFrom-PcXaml $xaml
    $parts = @{}
    foreach ($n in 'No', 'Yes', 'Badge', 'Glyph', 'Message') { $parts[$n] = $dialog.FindName($n) }
    $look = switch ($Icon) {
        'Warning' { @('!', 'WarnBg', 'WarnText', [System.Media.SystemSounds]::Exclamation) }
        'Error'   { @([string][char]0x00D7, 'BadBg', 'BadText', [System.Media.SystemSounds]::Hand) }
        'Question' { @('?', 'InfoBg', 'InfoText', $null) }
        default   { @('i', 'InfoBg', 'InfoText', [System.Media.SystemSounds]::Asterisk) }
    }
    if ($Confirm -and $Icon -eq 'Information') { $look = @('?', 'InfoBg', 'InfoText', $null) }
    $parts.Glyph.Text = $look[0]
    $parts.Badge.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, $look[1])
    $parts.Glyph.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, $look[2])
    $parts.Message.Text = $Text
    if ($Confirm) {
        $parts.No.Visibility = 'Visible'
        $parts.No.Content = Get-PcText 'dialog.no'
        $parts.Yes.Content = Get-PcText 'dialog.yes'
        # Enter and Esc both answer No; only a deliberate click says Yes
        $parts.No.IsDefault = $true
        $parts.No.IsCancel = $true
    } else {
        $parts.Yes.Content = Get-PcText 'dialog.ok'
        $parts.Yes.IsDefault = $true
        $parts.Yes.IsCancel = $true
    }
    $parts.Yes.Add_Click({ [System.Windows.Window]::GetWindow($this).DialogResult = $true })
    Initialize-PcDialogWindow $dialog
    $dialog.Add_ContentRendered({ [void]$this.FindName($(if ($this.FindName('No').IsVisible) { 'No' } else { 'Yes' })).Focus() })
    $script:PcDialogSound = $look[3]
    return $dialog
}

function Show-PcMessage([string]$Text, [string]$Icon = 'Information') {
    [void](Show-PcDialog $Text $Icon)
}

function Confirm-PcAction([string]$Text) {
    return (Show-PcDialog $Text 'Question' -Confirm)
}

# Items hidden by the search or filter are never acted on, even if they were ticked before
function Get-PcSelectedItems { @($Ui.Items.ItemsSource | Where-Object { $_.IsSelected -and (Test-PcItemVisible $_) }) }

function New-PcItem([hashtable]$Values) {
    $item = New-Object PitCrew.ListItem
    foreach ($k in $Values.Keys) { $item.$k = $Values[$k] }
    return $item
}

function Set-PcItems($Items, [string]$EmptyKey = 'empty.list') {
    $list = New-Object System.Collections.ObjectModel.ObservableCollection[PitCrew.ListItem]
    foreach ($i in @($Items)) { if ($i) { $list.Add($i) } }
    $Ui.Items.ItemsSource = $list
    if ($list.Count -gt 0) { Start-PcFadeIn $Ui.Items -Milliseconds 200 }
    Update-PcFilter
    Update-PcSelectionCount
    $Ui.EmptyText.Text = Get-PcText $EmptyKey
    $Ui.EmptyText.Visibility = if ($list.Count -eq 0) { 'Visible' } else { 'Collapsed' }
    Update-PcActionButtons
}

# --- Search, filter, presets and profiles ---------------------------------------------------------

$script:PcPreselected = @()

# Status filter options per kind of page; the texts are filter.<option>
$script:PcFilterOptions = @{
    tweaks  = @('all', 'available', 'notApplied', 'applied', 'partial', 'selected')
    apps    = @('all', 'installed', 'notInstalled', 'selected')
    startup = @('all', 'on', 'off', 'startupPrograms', 'startupTasks', 'startupServices', 'startupExtensions', 'selected')
    devices = @('all', 'canTurnOff', 'alwaysOn', 'selected')
    analysis = @('all', 'selected', 'areaTweak', 'areaCleanup', 'areaApp', 'areaStartup')
    updates = @('all', 'updatesPrograms', 'updatesWindows', 'selected')
    programs = @('all', 'programsHere', 'programsSettings', 'selected')
    # Plus one option per category (kits.cat.<category>, filtered by Data.Category)
    kits    = @(@('all', 'notInstalled', 'installed') + @($script:PcKitCategories | ForEach-Object { "kits.cat.$_" }) + 'selected')
}
# Options that keep only one State (set on each card, never translated)
$script:PcFilterStates = @{
    notApplied = 'NotApplied'; applied = 'Applied'; partial = 'Partial'
    installed = 'Installed'; notInstalled = 'NotInstalled'; on = 'On'; off = 'Off'
    canTurnOff = 'CanTurnOff'; alwaysOn = 'AlwaysOn'
    areaTweak = 'AreaTweak'; areaCleanup = 'AreaCleanup'; areaApp = 'AreaApp'; areaStartup = 'AreaStartup'
    programsHere = 'elevated'; programsSettings = 'settings'
}
# Options that keep one kind of startup entry (Data.Kind on the Startup page's cards)
$script:PcFilterKinds = @{ updatesPrograms = 'program'; updatesWindows = 'windows'; startupPrograms = 'program'; startupTasks = 'task'; startupServices = 'service'; startupExtensions = 'extension' }
$script:PcStatusFilter = 'all'

function Get-PcFilterKind([string]$Page) {
    if ($script:PcTweakCategories -contains $Page) { return 'tweaks' }
    if ($script:PcFilterOptions.ContainsKey($Page)) { return $Page }
    return $null
}

function Update-PcStatusFilter([string]$Page) {
    # Refilled on every page change and language change; starts at "All"
    $script:PcFilterUpdating = $true
    $Ui.StatusFilter.Items.Clear()
    $kind = Get-PcFilterKind $Page
    if ($kind) {
        foreach ($option in $script:PcFilterOptions[$kind]) {
            $entry = New-Object System.Windows.Controls.ComboBoxItem
            # Category options are named by the category itself
            $entry.Content = if ($option -like 'kits.cat.*') { Get-PcText $option } else { Get-PcText "filter.$option" }
            $entry.Tag = $option
            [void]$Ui.StatusFilter.Items.Add($entry)
        }
        $Ui.StatusFilter.SelectedIndex = 0
    }
    $script:PcStatusFilter = 'all'
    $script:PcFilterUpdating = $false
}

function Test-PcItemVisible($Item) {
    if (-not $Ui.FilterBar -or $Ui.FilterBar.Visibility -ne 'Visible') { return $true }
    switch ($script:PcStatusFilter) {
        'all'       { }
        'available' { if ($Item.State -eq 'NotApplicable') { return $false } }
        'selected'  { if (-not $Item.IsSelected) { return $false } }
        default {
            if ($script:PcStatusFilter -like 'kits.cat.*') {
                if (-not $Item.Data -or ('kits.cat.' + $Item.Data.Category) -ne $script:PcStatusFilter) { return $false }
            } elseif ($script:PcFilterKinds.ContainsKey($script:PcStatusFilter)) {
                if (-not $Item.Data -or $Item.Data.Kind -ne $script:PcFilterKinds[$script:PcStatusFilter]) { return $false }
            } elseif ($Item.State -ne $script:PcFilterStates[$script:PcStatusFilter]) { return $false }
        }
    }
    $q = $Ui.SearchBox.Text.Trim()
    if (-not $q) { return $true }
    return ($Item.Title.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0) -or
        ($Item.Detail.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0)
}

function Update-PcFilter {
    $Ui.SearchHint.Visibility = if ($Ui.SearchBox.Text) { 'Collapsed' } else { 'Visible' }
    if ($Ui.Items.ItemsSource) {
        $view = [System.Windows.Data.CollectionViewSource]::GetDefaultView($Ui.Items.ItemsSource)
        $view.Filter = [Predicate[object]] { param($item) Test-PcItemVisible $item }
        $view.Refresh()
    }
    Update-PcSelectionCount
}

function Update-PcSelectionCount {
    # Counts what an action would really touch: ticked and visible
    $n = @(Get-PcSelectedItems).Count
    $Ui.SelectionText.Text = if ($n -gt 0) { Get-PcText 'footer.selected' -FormatArgs $n } else { '' }
}

function Select-PcVisibleItems([bool]$Selected) {
    foreach ($item in @($Ui.Items.ItemsSource)) {
        if (-not $Selected) { $item.IsSelected = $false; continue }
        # Only what is on screen and can be acted on
        if ($item.Selectable -and $item.IsEnabled -and (Test-PcItemVisible $item)) { $item.IsSelected = $true }
    }
    Update-PcSelectionCount
}

function Update-PcPresetBox {
    # First entry is a "Preset..." placeholder; the last one imports a profile file
    $script:PcPresetUpdating = $true
    $Ui.PresetBox.Items.Clear()
    $placeholder = New-Object System.Windows.Controls.ComboBoxItem
    $placeholder.Content = Get-PcText 'preset.placeholder'
    $placeholder.Tag = ''
    [void]$Ui.PresetBox.Items.Add($placeholder)
    foreach ($p in @(Read-PcJson (Join-Path $Pc.Root 'data\presets.json'))) {
        $option = New-Object System.Windows.Controls.ComboBoxItem
        $option.Content = Resolve-PcLocalized $p.name
        $option.Tag = $p.id
        [void]$Ui.PresetBox.Items.Add($option)
    }
    $import = New-Object System.Windows.Controls.ComboBoxItem
    $import.Content = Get-PcText 'preset.import'
    $import.Tag = '__import'
    [void]$Ui.PresetBox.Items.Add($import)
    $Ui.PresetBox.SelectedIndex = 0
    $script:PcPresetUpdating = $false
}

function Set-PcPreselection([string[]]$Ids) {
    # Presets and profiles only tick boxes; nothing changes until Apply is clicked
    $known = @($script:PcTweaks | ForEach-Object id)
    $script:PcPreselected = @($Ids | Where-Object { $known -contains $_ })
    $counts = foreach ($c in $script:PcTweakCategories) {
        $n = @($script:PcTweaks | Where-Object { $_.category -eq $c -and $script:PcPreselected -contains $_.id }).Count
        if ($n -gt 0) { '{0} ({1})' -f (Get-PcText "nav.$c"), $n }
    }
    Update-PcCurrentPage
    Show-PcMessage (Get-PcText 'preset.marked' -FormatArgs $script:PcPreselected.Count, (@($counts) -join ', '))
}

function Invoke-PcPresetChosen {
    if ($script:PcPresetUpdating) { return }
    $tag = [string]$Ui.PresetBox.SelectedItem.Tag
    if (-not $tag) { return }
    if ($tag -eq '__import') {
        $dialog = New-Object Microsoft.Win32.OpenFileDialog
        $dialog.Filter = Get-PcText 'profile.dialogFilter'
        if ($dialog.ShowDialog($Ui.Window)) {
            try {
                $data = Read-PcJson $dialog.FileName
                if ($data.pitcrewProfile -ne 1) { throw 'not a profile' }
                Set-PcPreselection @($data.tweaks)
            } catch { Show-PcMessage (Get-PcText 'profile.invalid') 'Warning' }
        }
        $script:PcPresetUpdating = $true
        $Ui.PresetBox.SelectedIndex = 0
        $script:PcPresetUpdating = $false
        return
    }
    $preset = @(Read-PcJson (Join-Path $Pc.Root 'data\presets.json')) | Where-Object id -eq $tag | Select-Object -First 1
    if ($preset) { Set-PcPreselection @($preset.tweaks) }
}

function Invoke-PcExportProfile {
    # A profile is the list of settings currently in place, to reproduce them on another PC
    $work = {
        param($Sync)
        @(Import-PcTweaks | Where-Object { (Get-PcTweakState $_) -eq 'Applied' } | ForEach-Object { $_.id })
    }
    Start-PcJob -Work $work -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        $dialog = New-Object Microsoft.Win32.SaveFileDialog
        $dialog.Filter = Get-PcText 'profile.dialogFilter'
        $dialog.FileName = 'PitCrew-{0}-{1:yyyy-MM-dd}.json' -f $env:COMPUTERNAME, (Get-Date)
        if (-not $dialog.ShowDialog($Ui.Window)) { return }
        Write-PcJson $dialog.FileName ([pscustomobject]@{ pitcrewProfile = 1; created = (Get-Date).ToString('o'); tweaks = @($r) })
        Show-PcMessage (Get-PcText 'profile.saved' -FormatArgs @($r).Count, $dialog.FileName)
    }
}

function Set-PcPageInfo([string]$Text) {
    $Ui.PageInfo.Text = $Text
    $Ui.PageInfo.Visibility = if ($Text) { 'Visible' } else { 'Collapsed' }
}

# --- Pages ----------------------------------------------------------------------------------------

# Pages that list tweaks from tweaks/<category>.json
$script:PcTweakCategories = @('performance', 'privacy', 'explorer')

# For each button: its text, whether it needs administrator rights and whether it needs items
$script:PcPages = @{
    dashboard   = @{}
    analysis    = @{ Primary = @('button.applyRecommended', $true, $true) }
    performance = @{ Primary = @('button.apply', $true, $true); Secondary = @('button.undo', $true, $true) }
    privacy     = @{ Primary = @('button.apply', $true, $true); Secondary = @('button.undo', $true, $true) }
    explorer    = @{ Primary = @('button.apply', $true, $true); Secondary = @('button.undo', $true, $true) }
    startup     = @{ Primary = @('button.disable', $false, $true); Secondary = @('button.enable', $false, $true) }
    cleanup     = @{ Primary = @('button.clean', $true, $true); Secondary = @('button.analyze', $false, $false) }
    memory      = @{ Primary = @('button.closeApps', $false, $true); Secondary = @('button.memoryDiagnostic', $true, $false) }
    maintenance = @{ Primary = @('button.run', $true, $true) }
    apps        = @{ Primary = @('button.remove', $true, $true); Secondary = @('button.reinstall', $true, $true) }
    updates     = @{ Primary = @('button.updatePrograms', $true, $true); Secondary = @('button.searchUpdates', $false, $false) }
    drivers     = @{ Primary = @('button.install', $true, $true); Secondary = @('button.search', $false, $false) }
    devices     = @{ Primary = @('button.keepOn', $true, $true); Secondary = @('button.allowOff', $true, $true) }
    security    = @{}
    # Reading a drive needs no administrator: folders it can't open are counted and said so
    disk        = @{ Primary = @('button.scanDisk', $false, $false) }
    gamemode    = @{ Primary = @('button.gameModeOn', $true, $false) }
    health      = @{}
    kits        = @{ Primary = @('button.installTicked', $true, $true); Secondary = @('button.checkInstalled', $false, $false) }
    programs    = @{ Primary = @('button.uninstall', $true, $true); Secondary = @('button.openSettingsApps', $false, $false) }
    quarantine  = @{ Primary = @('button.restoreTicked', $true, $true); Secondary = @('button.deleteForever', $true, $true) }
    restore     = @{ Primary = @('button.createRestorePoint', $true, $false); Secondary = @('button.openSystemRestore', $false, $false) }
    history     = @{ Primary = @('button.undo', $true, $true) }
    about       = @{}
}

function Set-PcButton($Button, $Spec, [bool]$HasItems) {
    if (-not $Spec) { $Button.Visibility = 'Collapsed'; return }
    $Button.Visibility = 'Visible'
    $Button.Content = Get-PcText $Spec[0]
    $Button.IsEnabled = ($script:PcIsAdmin -or -not $Spec[1]) -and ($HasItems -or -not $Spec[2])
}

function Update-PcActionButtons {
    $page = $script:PcPages[$script:PcPage]
    # While game mode is on, its page's button turns it off
    if ($script:PcPage -eq 'gamemode' -and $script:PcGameModeState) { $page = @{ Primary = @('button.gameModeOff', $true, $false) } }
    # After an uninstall, the programs page lists the leftovers: to the quarantine, or skip them
    if ($script:PcPage -eq 'programs' -and $script:PcLeftoverMode) { $page = @{ Primary = @('button.quarantine', $true, $true); Secondary = @('button.skipLeftovers', $false, $false) } }
    $hasItems = @($Ui.Items.ItemsSource | Where-Object { $_.Selectable }).Count -gt 0
    Set-PcButton $Ui.PrimaryAction $page.Primary $hasItems
    Set-PcButton $Ui.SecondaryAction $page.Secondary $hasItems
}

function Find-PcVisualChild($Root, [type]$Type) {
    # The first element of that type inside (an items panel made from a template, say)
    if (-not $Root) { return $null }
    for ($i = 0; $i -lt [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($Root); $i++) {
        $child = [System.Windows.Media.VisualTreeHelper]::GetChild($Root, $i)
        if ($child -is $Type) { return $child }
        $found = Find-PcVisualChild $child $Type
        if ($found) { return $found }
    }
    return $null
}

# Off in the tests that draw the window to a picture: the first frame of a fade is blank
$script:PcAnimate = $true

function Start-PcFadeIn($Element, [double]$From = 0, [double]$Shift = 0, [int]$Milliseconds = 240) {
    # A short fade (and slide up, for whole pages); skipped when Windows' animations are turned off
    if (-not $script:PcAnimate -or -not $Element -or -not [System.Windows.SystemParameters]::ClientAreaAnimation) { return }
    $duration = New-Object System.Windows.Duration ([TimeSpan]::FromMilliseconds($Milliseconds))
    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = 'EaseOut'
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation ($From, 1.0, $duration)
    $fade.EasingFunction = $ease
    $Element.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
    if ($Shift -ne 0 -and $Element.RenderTransform -is [System.Windows.Media.TranslateTransform]) {
        $slide = New-Object System.Windows.Media.Animation.DoubleAnimation ($Shift, 0.0, $duration)
        $slide.EasingFunction = $ease
        $Element.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $slide)
    }
}

function Show-PcPage([string]$Page) {
    $script:PcPage = $Page
    $Ui.PageTitle.Text = Get-PcText "page.$Page.title"
    $Ui.PageIntro.Text = Get-PcText "page.$Page.intro"
    $Ui.DashHeroStats.Visibility = 'Collapsed'
    $script:PcLeftoverMode = $false
    Start-PcFadeIn $Ui.PageHost -Shift 14
    Set-PcPageInfo ''
    # Search, status filter and quick selection on long lists; presets and profiles only for tweaks
    $isTweakPage = $script:PcTweakCategories -contains $Page
    $Ui.FilterBar.Visibility = if (Get-PcFilterKind $Page) { 'Visible' } else { 'Collapsed' }
    $Ui.PresetBox.Visibility = if ($isTweakPage) { 'Visible' } else { 'Collapsed' }
    $Ui.ExportProfile.Visibility = if ($isTweakPage) { 'Visible' } else { 'Collapsed' }
    # On the analysis page one click would also tick every startup program (the antivirus among
    # them) and every app; there each one is ticked by hand
    $Ui.SelectVisible.Visibility = if ($Page -eq 'analysis') { 'Collapsed' } else { 'Visible' }
    Update-PcStatusFilter $Page
    $Ui.SearchBox.Text = ''
    Set-PcItems @()
    $Ui.EmptyText.Visibility = 'Collapsed'
    $Ui.AboutPanel.Visibility = 'Collapsed'
    $Ui.DashboardPanel.Visibility = 'Collapsed'
    $Ui.AnalysisPanel.Visibility = 'Collapsed'
    $Ui.DiskPanel.Visibility = 'Collapsed'
    $Ui.HealthCharts.Visibility = 'Collapsed'
    $Ui.KitsPanel.Visibility = 'Collapsed'
    $Ui.StoreCard.Visibility = 'Collapsed'
    $Ui.ScheduleCard.Visibility = 'Collapsed'
    $Ui.MonitorPanel.Visibility = 'Collapsed'
    # The monitor reads only while its page is on screen
    if ($Page -ne 'monitor') { Stop-PcMonitorHere }
    $Ui.GameHero.Visibility = 'Collapsed'
    $Ui.MemoryBar.Visibility = 'Collapsed'
    $Ui.RefreshButton.Visibility = if (@('memory', 'dashboard', 'security', 'health') -contains $Page) { 'Visible' } else { 'Collapsed' }
    $Ui.StatusText.Text = Get-PcText 'status.ready'
    switch ($Page) {
        'dashboard' { Invoke-PcLoadDashboard }
        'monitor' { Show-PcMonitorPage }
        # Never analyzes on its own: that takes a while and waits for a profile and a click
        'analysis' { Show-PcAnalysisPage }
        # Searching goes online (winget's catalog): only on a click
        'updates' { Show-PcUpdatesPage }
        'startup' { Invoke-PcLoadStartup }
        'cleanup' { Invoke-PcAnalyzeCleanup }
        'memory'  { Invoke-PcLoadMemory }
        'apps'    { Invoke-PcLoadApps }
        'drivers' { Invoke-PcLoadDriverSummary }
        'devices' { Invoke-PcLoadDevices }
        'security' { Invoke-PcLoadSecurity }
        'health'  { Invoke-PcLoadHealth }
        # Reading a whole drive takes a while: only on a click
        'disk'    { Show-PcDiskPage }
        'gamemode' { Invoke-PcLoadGameMode }
        # Only the catalog file: checking what is installed goes online, so it waits for a click
        'kits'    { Invoke-PcLoadKits }
        'programs' { Invoke-PcLoadPrograms }
        'quarantine' { Invoke-PcLoadQuarantine }
        'restore' { Invoke-PcLoadRestorePoints }
        'about'   { Show-PcAbout }
        default   { Update-PcCurrentPage }
    }
}

function Open-PcWebPage([Uri]$Uri) {
    # Web pages only: a link (some come from the catalog files) must never start a program or open a file
    if (-not ($Uri -and $Uri.IsAbsoluteUri -and @('http', 'https') -contains $Uri.Scheme)) { return }
    if (Test-PcAdmin) {
        # Started from here the browser would run as administrator too. Explorer hands the link to
        # the desktop's own shell, which opens it as the signed-in user.
        $explorer = Join-Path ([Environment]::GetFolderPath('Windows')) 'explorer.exe'
        Start-Process -FilePath $explorer -ArgumentList "`"$($Uri.AbsoluteUri)`""
    } else {
        Start-Process $Uri.AbsoluteUri
    }
}

function Set-PcLink($Hyperlink, $TextRun, [string]$Url) {
    $Hyperlink.NavigateUri = [Uri]$Url
    $TextRun.Text = $Url -replace '^https://(www\.)?', '' -replace '/$', ''
}

function Show-PcAbout {
    $Ui.AboutVersion.Text = Get-PcText 'about.version' -FormatArgs $script:PcVersion
    $Ui.AboutTagline.Text = Get-PcText 'app.tagline'
    $Ui.AboutBeta.Text = Get-PcText 'about.beta'
    $Ui.AboutWhatTitle.Text = Get-PcText 'about.whatTitle'
    $Ui.AboutWhat.Text = Get-PcText 'about.what'
    $Ui.AboutFeaturesTitle.Text = Get-PcText 'about.featuresTitle'
    $Ui.AboutFeatures.ItemsSource = @((Get-PcText 'about.features' -FormatArgs $script:PcTweaks.Count) -split "`n" | Where-Object { $_ })
    $Ui.AboutGoalTitle.Text = Get-PcText 'about.goalTitle'
    $Ui.AboutGoal.Text = Get-PcText 'about.goal'
    $Ui.AboutAuthorTitle.Text = Get-PcText 'about.authorTitle'
    $Ui.AboutAuthorBio.Text = Get-PcText 'about.authorBio'
    Set-PcLink $Ui.LinkGitHub $Ui.LinkGitHubText $script:PcLinks.AuthorGitHub
    Set-PcLink $Ui.LinkLinkedIn $Ui.LinkLinkedInText $script:PcLinks.AuthorLinkedIn
    $Ui.AboutProjectTitle.Text = Get-PcText 'about.projectTitle'
    $Ui.AboutRepoText.Text = Get-PcText 'about.repo'
    Set-PcLink $Ui.LinkRepo $Ui.LinkRepoText $script:PcLinks.Repository
    $Ui.LinkIssues.NavigateUri = [Uri]$script:PcLinks.Issues
    $Ui.LinkIssuesText.Text = Get-PcText 'about.issues'
    $Ui.AboutCredits.Text = Get-PcText 'about.credits'
    $Ui.AboutTranslations.Text = Get-PcText 'about.translations'
    $Ui.AboutDataDir.Text = Get-PcText 'about.dataDir' -FormatArgs $Pc.DataDir
    $Ui.UpdateTitle.Text = Get-PcText 'update.title'
    $Ui.UpdateAutoText.Text = Get-PcText 'update.auto'
    $Ui.UpdateAuto.IsChecked = (Get-PcPreference 'UpdateCheck') -eq 'on'
    $Ui.UpdateCheckNow.Content = Get-PcText 'update.checkNow'
    $status = $script:PcUpdateStatus
    if ($status) { Set-PcUpdateStatus $status[0] $status[1] } else { Set-PcUpdateStatus '' }
    Show-PcSupport
    $Ui.AboutPanel.Visibility = 'Visible'
}

# --- New-version notice (the check itself is in src\Core\Update.ps1) ---------------------------------

$script:PcUpdateCheck = $null    # the request in flight, finished by the window's timer
$script:PcUpdateFound = $null    # the newer release shown at the top of the window, or $null
$script:PcUpdateStatus = $null   # the About page's line after "Check now": text key and value
$script:PcUpdateStartPending = $false   # set by Show-PcWindow; the timer then runs Initialize-PcUpdateCheck

function Initialize-PcUpdateCheck {
    # Once the window is on screen. The first time, ask: No, Esc or closing the question mean off.
    $choice = Get-PcPreference 'UpdateCheck'
    if (@('on', 'off') -notcontains $choice) {
        $choice = if (Confirm-PcAction (Get-PcText 'update.ask')) { 'on' } else { 'off' }
        Set-PcPreference 'UpdateCheck' $choice
    }
    if ($choice -ne 'on') { return }
    # What the last check found stays up until the next one answers
    $last = Get-PcPreference 'UpdateLatest'
    if ($last) { Show-PcUpdateNotice (Select-PcNewerRelease -Tags $last) }
    # Noted before asking, so a failed check (offline, a proxy) also waits for tomorrow
    $today = Get-Date -Format 'yyyy-MM-dd'
    if ((Get-PcPreference 'UpdateCheckedOn') -ne $today) {
        Set-PcPreference 'UpdateCheckedOn' $today
        Start-PcUpdateCheck
    }
}

function Start-PcUpdateCheck([switch]$Manual) {
    # Not a Start-PcJob job: it runs beside page loads and never holds up the window or its closing
    if ($script:PcUpdateCheck) {
        if ($Manual) { $script:PcUpdateCheck.Manual = $true }
        return
    }
    $ps = [powershell]::Create()
    $ps.Runspace = [runspacefactory]::CreateRunspace()
    $ps.Runspace.Open()
    [void]$ps.AddScript(${function:Get-PcReleaseList}.ToString()).AddArgument($script:PcReleasesApi)
    $script:PcUpdateCheck = @{ PS = $ps; Handle = $ps.BeginInvoke(); Manual = [bool]$Manual }
}

function Complete-PcUpdateCheck {
    # Called by the dispatcher timer, like Complete-PcJob
    $check = $script:PcUpdateCheck
    if (-not $check -or -not $check.Handle.IsCompleted) { return }
    $script:PcUpdateCheck = $null
    try {
        $found = Find-PcNewerRelease -Json (-join @($check.PS.EndInvoke($check.Handle)))
        Set-PcPreference 'UpdateLatest' $(if ($found) { $found.Tag } else { '' })
        # Turned off while the request was out: only an explicit "Check now" still shows it
        if ($check.Manual -or (Get-PcPreference 'UpdateCheck') -eq 'on') { Show-PcUpdateNotice $found }
        $status = if ($found) { @('update.found', $found.Version) } else { @('update.upToDate', $script:PcVersion) }
    } catch {
        # Offline, a proxy, GitHub's hourly limit: logged, and tried again the next time
        $e = $_.Exception
        while ($e.InnerException) { $e = $e.InnerException }
        # A parse error quotes the whole answer; one short line is enough here
        $reason = ($e.Message -replace '\s+', ' ').Trim()
        if ($reason.Length -gt 200) { $reason = $reason.Substring(0, 200) + '...' }
        Write-PcLog "New-version check failed: $reason" 'Warn'
        $status = @('update.failed', $reason)
    } finally {
        $check.PS.Runspace.Dispose()
        $check.PS.Dispose()
    }
    if ($check.Manual) { Set-PcUpdateStatus $status[0] $status[1] }
}

function Show-PcUpdateNotice($Found) {
    $script:PcUpdateFound = $Found
    $Ui.UpdateBar.Visibility = if ($Found) { 'Visible' } else { 'Collapsed' }
    if (-not $Found) { return }
    $Ui.UpdateText.Text = Get-PcText 'update.available' -FormatArgs $Found.Version, $script:PcVersion
    $Ui.UpdateLinkText.Text = Get-PcText 'update.open'
    $Ui.UpdateLink.NavigateUri = [Uri]$Found.Url
}

function Set-PcUpdateStatus([string]$Key, [string]$Value) {
    $script:PcUpdateStatus = if ($Key) { @($Key, $Value) } else { $null }
    $Ui.UpdateStatus.Text = if ($Key) { Get-PcText $Key -FormatArgs $Value } else { '' }
}

function Show-PcSupport {
    # Donations by Pix: the key, the "copia e cola" code and the QR code (assets\pix-qr.png)
    $key = $script:PcDonation.PixKey
    $Ui.SupportCard.Visibility = if ($key) { 'Visible' } else { 'Collapsed' }
    if (-not $key) { return }
    $Ui.SupportTitle.Text = Get-PcText 'about.support'
    $Ui.SupportText.Text = Get-PcText 'about.supportText'
    $Ui.PixKeyLabel.Text = Get-PcText 'about.pixKey'
    $Ui.PixKey.Text = $key
    $Ui.CopyPixKey.Content = Get-PcText 'about.copyPixKey'
    $Ui.CopyPixCode.Content = Get-PcText 'about.copyPixCode'
    $qr = Get-PcAssetImage 'pix-qr.png'
    $Ui.PixQr.Source = $qr
    $Ui.PixQrFrame.Visibility = if ($qr) { 'Visible' } else { 'Collapsed' }
}

function Copy-PcText([string]$Text) {
    try {
        [System.Windows.Clipboard]::SetText($Text)
        $Ui.StatusText.Text = Get-PcText 'about.copied'
    } catch { Show-PcMessage (Get-PcText 'msg.error' -FormatArgs $_.Exception.Message) 'Error' }
}

function Get-PcLogoImage { Get-PcAssetImage 'pitcrew.png' }

function Get-PcAssetImage([string]$Name) {
    # A missing picture only hides it; it never stops the window from opening
    $file = Join-Path $Pc.Root "assets\$Name"
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    $image = New-Object Windows.Media.Imaging.BitmapImage
    $image.BeginInit()
    $image.UriSource = New-Object Uri $file
    $image.CacheOption = [Windows.Media.Imaging.BitmapCacheOption]::OnLoad
    $image.EndInit()
    $image.Freeze()
    $image
}

function Update-PcCurrentPage {
    # Pages whose list is quick to rebuild on the UI thread
    switch ($script:PcPage) {
        { $script:PcTweakCategories -contains $_ } { Invoke-PcLoadTweakPage $script:PcPage }
        'maintenance' { Set-PcItems (Get-PcMaintenanceItems) }
        'history' {
            Set-PcItems (Get-PcHistoryItems) 'history.empty'
            $untrusted = @(Get-PcUntrustedJournals)
            if ($untrusted.Count -gt 0) { Set-PcPageInfo (Get-PcText 'history.untrusted' -FormatArgs ($untrusted -join ', ')) }
        }
    }
}

function Invoke-PcPrimaryAction {
    switch ($script:PcPage) {
        { $script:PcTweakCategories -contains $_ } { Invoke-PcApplyTweaks }
        'analysis'    { Invoke-PcApplyRecommendations }
        'startup'     { Invoke-PcSetStartup $false }
        'cleanup'     { Invoke-PcRunCleanup }
        'memory'      { Invoke-PcCloseApps }
        'maintenance' { Invoke-PcRunMaintenance }
        'apps'        { Invoke-PcRemoveApps }
        'updates'     { Invoke-PcUpdatePrograms }
        'kits'        { Invoke-PcInstallKits }
        'drivers'     { Invoke-PcInstallDrivers }
        'devices'     { Invoke-PcSetDevicePower $false }
        'restore'     { Invoke-PcCreateRestorePoint }
        'disk'        { Invoke-PcScanDisk }
        'programs'    { if ($script:PcLeftoverMode) { Invoke-PcQuarantineLeftovers } else { Invoke-PcUninstallPrograms } }
        'quarantine'  { Invoke-PcQuarantineAction 'restore' }
        'gamemode'    { if ($script:PcGameModeState) { Invoke-PcStopGameMode } else { Invoke-PcStartGameMode } }
        'history'     { Invoke-PcUndoTweaks }
    }
}

function Invoke-PcSecondaryAction {
    switch ($script:PcPage) {
        { $script:PcTweakCategories -contains $_ } { Invoke-PcUndoTweaks }
        'startup' { Invoke-PcSetStartup $true }
        'cleanup' { Invoke-PcAnalyzeCleanup }
        'memory'  { Invoke-PcMemoryDiagnostic }
        'apps'    { Invoke-PcReinstallApps }
        'updates' { Invoke-PcSearchUpdates }
        'kits'    { Invoke-PcCheckKits }
        'drivers' { Invoke-PcSearchDrivers }
        'devices' { Invoke-PcSetDevicePower $true }
        'programs' { if ($script:PcLeftoverMode) { Invoke-PcLoadPrograms } else { Invoke-PcOpenAppsSettings } }
        'quarantine' { Invoke-PcQuarantineAction 'delete' }
        'restore' { Start-Process rstrui.exe }
    }
}

# --- Quick search (Ctrl+K) -------------------------------------------------------------------------
# Finds a page or a setting and opens it. It never runs anything: changes still go through the
# page's own button, its confirmation and the administrator check.

function Test-PcTextMatch([string]$Text, [string]$Query) {
    # Case and accents don't matter: "memoria" finds "Memória"
    if (-not $Text -or -not $Query) { return $false }
    $options = [Globalization.CompareOptions]::IgnoreCase -bor [Globalization.CompareOptions]::IgnoreNonSpace
    return [Globalization.CultureInfo]::InvariantCulture.CompareInfo.IndexOf($Text, $Query, $options) -ge 0
}

function Find-PcPaletteEntries([string]$Query, [object[]]$Pages, [object[]]$Tweaks, [int]$Max = 12) {
    # Pages: Id, Title, Intro, Icon. Tweaks: Id, Title, Description, Category. Best matches first:
    # a page's name, a setting's name, then what the page or the setting says. No query: every page.
    $q = "$Query".Trim()
    $hits = New-Object System.Collections.Generic.List[object]
    $byId = @{}
    foreach ($p in $Pages) { $byId[$p.Id] = $p }
    foreach ($p in $Pages) {
        $rank = if (-not $q -or (Test-PcTextMatch $p.Title $q)) { 0 } elseif (Test-PcTextMatch $p.Intro $q) { 2 } else { -1 }
        if ($rank -ge 0) { $hits.Add([pscustomobject]@{ Kind = 'page'; Id = $p.Id; Title = $p.Title; Detail = $p.Intro; Page = $p.Id; Icon = $p.Icon; Rank = $rank; Order = $hits.Count }) }
    }
    if ($q) {
        foreach ($t in $Tweaks) {
            $page = $byId[[string]$t.Category]
            if (-not $page) { continue }
            $rank = if (Test-PcTextMatch $t.Title $q) { 1 } elseif (Test-PcTextMatch $t.Description $q) { 3 } else { -1 }
            if ($rank -ge 0) { $hits.Add([pscustomobject]@{ Kind = 'tweak'; Id = $t.Id; Title = $t.Title; Detail = $page.Title; Page = $page.Id; Icon = $page.Icon; Rank = $rank; Order = $hits.Count }) }
        }
    }
    # Order keeps the list's own order inside a rank (Sort-Object alone may shuffle equal ones)
    $sorted = @($hits | Sort-Object Rank, Order)
    if (-not $q) { return $sorted }
    return @($sorted | Select-Object -First $Max)
}

function Get-PcPaletteSources {
    # The pages in the navigation's order, each with its own icon, and every setting of the tweak pages
    $pages = foreach ($item in $Ui.Nav.Items) {
        if (-not $item.Tag) { continue }
        $id = [string]$item.Tag
        [pscustomobject]@{ Id = $id; Title = Get-PcText "nav.$id"; Intro = Get-PcText "page.$id.intro"; Icon = [string]$item.Content.Children[0].Text }
    }
    $tweaks = foreach ($t in $script:PcTweaks) {
        if ($script:PcTweakCategories -notcontains $t.category) { continue }
        [pscustomobject]@{ Id = $t.id; Title = Resolve-PcLocalized $t.title; Description = Resolve-PcLocalized $t.description; Category = $t.category }
    }
    [pscustomobject]@{ Pages = @($pages); Tweaks = @($tweaks) }
}

function Update-PcPalette {
    $q = $Ui.PaletteBox.Text
    $Ui.PaletteHint.Visibility = if ($q) { 'Collapsed' } else { 'Visible' }
    $entries = @(Find-PcPaletteEntries $q $script:PcPaletteSources.Pages $script:PcPaletteSources.Tweaks)
    $Ui.PaletteList.ItemsSource = @(foreach ($e in $entries) {
            New-PcItem @{ Id = $e.Id; Title = $e.Title; Detail = $e.Detail; Badge = $e.Icon; Tag = Get-PcText "search.$($e.Kind)"; Data = $e }
        })
    if ($entries.Count -gt 0) { $Ui.PaletteList.SelectedIndex = 0; $Ui.PaletteList.ScrollIntoView($Ui.PaletteList.SelectedItem) }
    $Ui.PaletteEmpty.Text = Get-PcText 'search.none' -FormatArgs "$q".Trim()
    $Ui.PaletteEmpty.Visibility = if ($entries.Count -eq 0) { 'Visible' } else { 'Collapsed' }
}

function Open-PcPalette {
    # Not while a job runs: the navigation is locked then too
    if ($script:PcJob -or $Ui.PaletteLayer.Visibility -eq 'Visible') { return }
    $script:PcPaletteSources = Get-PcPaletteSources
    $Ui.PaletteBox.Text = ''
    Update-PcPalette
    $Ui.PaletteLayer.Visibility = 'Visible'
    Start-PcFadeIn $Ui.PaletteLayer -Milliseconds 140
    # Focus once it is laid out
    [void]$Ui.Window.Dispatcher.BeginInvoke([Action] { [void]$Ui.PaletteBox.Focus() }, [System.Windows.Threading.DispatcherPriority]::Input)
}

function Close-PcPalette { $Ui.PaletteLayer.Visibility = 'Collapsed' }

function Move-PcPaletteSelection([int]$Step) {
    $count = @($Ui.PaletteList.ItemsSource).Count
    if ($count -eq 0) { return }
    $Ui.PaletteList.SelectedIndex = [Math]::Min($count - 1, [Math]::Max(0, $Ui.PaletteList.SelectedIndex + $Step))
    $Ui.PaletteList.ScrollIntoView($Ui.PaletteList.SelectedItem)
}

function Invoke-PcPaletteEntry($Item) {
    if (-not $Item) { return }
    # Nothing opens while a job runs: the navigation is locked then
    if ($script:PcJob) { Close-PcPalette; return }
    $entry = $Item.Data
    Close-PcPalette
    $nav = @($Ui.Nav.Items | Where-Object { [string]$_.Tag -eq $entry.Page }) | Select-Object -First 1
    if (-not $nav) { return }
    if ($Ui.Nav.SelectedItem -ne $nav) { $Ui.Nav.SelectedItem = $nav }
    # A setting: its page, with the search box narrowed to it (the list fills in the background)
    if ($entry.Kind -eq 'tweak' -and $Ui.FilterBar.Visibility -eq 'Visible') { $Ui.SearchBox.Text = $entry.Title }
}

# --- Dashboard ------------------------------------------------------------------------------------

function Invoke-PcLoadDashboard {
    # Reads only: the PC, the journal and the totals file (src\Modules\Dashboard.ps1)
    Start-PcJob -Work { param($Sync) Get-PcDashboard } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        if ($script:PcPage -ne 'dashboard') { return }
        Show-PcDashboard $r[-1]
    }
}

$script:PcLiveLast = $null    # the previous sample: CPU use is the difference between two
$script:PcLiveTick = 0

function Update-PcLiveMeters {
    # The "Right now" card, every two seconds while the dashboard is on screen (the window's timer)
    $sample = try { Get-PcLiveSample } catch { $null }
    if (-not $sample) { return }
    # A sample from long ago (the dashboard was left) would average the whole time away
    if ($script:PcLiveAt -and ((Get-Date) - $script:PcLiveAt).TotalSeconds -gt 5) { $script:PcLiveLast = $null }
    $meters = ConvertTo-PcLiveMeters $script:PcLiveLast $sample
    $script:PcLiveLast = $sample
    $script:PcLiveAt = Get-Date
    $show = {
        param($Meter, $Label, $Value, $Bar)
        if (-not $Meter) { $Value.Text = Get-PcText 'state.Error'; $Bar.Value = 0; return }
        $Label.Text = $Meter.Label
        $Value.Text = $Meter.Value
        $Bar.Value = $Meter.Percent
    }
    & $show $meters.Cpu $Ui.DashCpuLabel $Ui.DashCpuValue $Ui.DashCpuBar
    & $show $meters.Memory $Ui.DashMemoryTitle $Ui.DashMemoryText $Ui.DashMemoryBar
    & $show $meters.Disk $Ui.DashDiskLabel $Ui.DashDiskValue $Ui.DashDiskBar
    $Ui.DashBatteryRow.Visibility = if ($meters.Battery) { 'Visible' } else { 'Collapsed' }
    if ($meters.Battery) { & $show $meters.Battery $Ui.DashBatteryLabel $Ui.DashBatteryValue $Ui.DashBatteryBar }
}

function Show-PcDashboard($Data) {
    # The PC's own name is the page title, with the three numbers that matter most beside it
    $s = $Data.Summary
    if ($s -and $s.Model) {
        $Ui.PageTitle.Text = ('{0} {1}' -f $s.Maker, $s.Model).Trim()
        $sub = @($(if ($s.FormFactor) { Get-PcText "dashboard.$($s.FormFactor)" }), $(if ($s.DisplayVersion) { '{0} {1}' -f $s.Windows, $s.DisplayVersion } else { $s.Windows }))
        $Ui.PageIntro.Text = (@($sub | Where-Object { $_ }) -join '  ·  ')
    }
    $Ui.DashHeroStats.ItemsSource = @(foreach ($t in @(ConvertTo-PcHeroStats $Data)) { New-PcItem @{ Badge = $t.Value; Title = $t.Label } })
    $Ui.DashHeroStats.Visibility = 'Visible'
    $Ui.DashAnalysisTitle.Text = Get-PcText 'dashboard.analysisTitle'
    $Ui.DashAnalysisText.Text = Get-PcText 'dashboard.analysisText'
    $Ui.DashAnalysisButton.Content = Get-PcText 'dashboard.analysisButton'
    $Ui.DashNowTitle.Text = Get-PcText 'dashboard.now.title'
    $Ui.DashNowNote.Text = Get-PcText 'dashboard.now.note'
    $Ui.DashMemoryButton.Content = Get-PcText 'dashboard.memoryButton'
    # Shortcuts to the pages people look for first, each with the navigation's own icon
    $Ui.DashShortcuts.ItemsSource = @(foreach ($page in 'disk', 'health', 'gamemode', 'updates') {
            $nav = @($Ui.Nav.Items | Where-Object { [string]$_.Tag -eq $page }) | Select-Object -First 1
            New-PcItem @{ Id = $page; Title = Get-PcText "nav.$page"; Detail = Get-PcText "dashboard.short.$page"; Icon = [string]$nav.Content.Children[0].Text }
        })
    Update-PcLiveMeters
    $Ui.DashSystemTitle.Text = Get-PcText 'dashboard.systemTitle'
    $Ui.DashSystem.ItemsSource = @(foreach ($row in @(ConvertTo-PcSummaryRows $Data.Summary)) { New-PcItem @{ Title = $row.Label; Detail = $row.Value } })
    $tile = { param($t) New-PcItem @{ Badge = $t.Value; Title = $t.Label; Detail = $t.Note } }
    $Ui.DashOptimizedTitle.Text = Get-PcText 'dashboard.optimizedTitle'
    $Ui.DashOptimized.ItemsSource = @(foreach ($t in @(ConvertTo-PcOptimizedTiles @($Data.Changes) $Data.Startup $Data.Apps)) { & $tile $t })
    $Ui.DashOptimizedNote.Text = Get-PcText 'dashboard.optimizedNote'
    $stats = $Data.Stats
    $Ui.DashTotalsTitle.Text = if ($stats -and $stats.Since) { Get-PcText 'dashboard.totalsSince' -FormatArgs $stats.Since.ToString('d') } else { Get-PcText 'dashboard.totalsTitle' }
    $Ui.DashTotals.ItemsSource = @(foreach ($t in @(ConvertTo-PcTotalsTiles $stats)) { & $tile $t })
    $Ui.DashTotalsNote.Text = Get-PcText $(if ($stats) { 'dashboard.totalsNote' } else { 'dashboard.totalsEmpty' })
    $Ui.DashChangesTitle.Text = Get-PcText 'dashboard.changesTitle'
    $Ui.DashChangesIntro.Text = Get-PcText 'dashboard.changesIntro'
    $Ui.DashboardPanel.Visibility = 'Visible'
    Start-PcFadeIn $Ui.DashboardPanel
    Set-PcItems @(foreach ($c in @(ConvertTo-PcChangeCards @($Data.Changes))) { New-PcItem $c }) 'history.empty'
}

# --- Automatic analysis (src\Modules\Analysis.ps1) ------------------------------------------------

function Show-PcAnalysisPage {
    # Profiles start unticked ("nothing is preselected"); analyzing waits for one and a click
    $Ui.AnalysisProfilesTitle.Text = Get-PcText 'analysis.profilesTitle'
    $Ui.AnalysisProfiles.ItemsSource = @(foreach ($p in Get-PcPresets) {
            $detail = Resolve-PcLocalized $p.description
            $count = Get-PcText 'analysis.profileCount' -FormatArgs @($p.tweaks).Count
            New-PcItem @{ Id = [string]$p.id; Title = Resolve-PcLocalized $p.name; Detail = $(if ($detail) { "$detail  ·  $count" } else { $count }) }
        })
    $Ui.AnalysisRun.Content = Get-PcText 'analysis.run'
    $Ui.AnalysisNotice.Text = Get-PcText 'analysis.notice'
    $Ui.AnalysisSummary.Visibility = 'Collapsed'
    # The search and filters only make sense once there is a list
    $Ui.FilterBar.Visibility = 'Collapsed'
    $Ui.AnalysisPanel.Visibility = 'Visible'
    Update-PcAnalysisRunButton
    Set-PcItems @() 'analysis.start'
}

function Get-PcChosenProfiles { @($Ui.AnalysisProfiles.ItemsSource | Where-Object { $_.IsSelected } | ForEach-Object { $_.Id }) }

function Update-PcAnalysisRunButton {
    $any = @(Get-PcChosenProfiles).Count -gt 0
    $Ui.AnalysisRun.IsEnabled = $any -and -not $script:PcJob
    $Ui.AnalysisHint.Text = if ($any) { '' } else { Get-PcText 'analysis.pickProfile' }
}

function Invoke-PcRunAnalysis {
    $profiles = @(Get-PcChosenProfiles)
    if ($profiles.Count -eq 0) { return }
    # Reads only: tweak states, sizes to clean, apps and startup programs
    Start-PcJob -Work { param($Sync, $Profiles) Get-PcAnalysis -ProfileIds $Profiles -Sync $Sync } -Arguments @{ Profiles = $profiles } -Status (Get-PcText 'status.analyzing') -OnDone {
        param($r)
        if ($script:PcPage -ne 'analysis') { return }
        Show-PcRecommendations $r[-1]
    }
}

function Show-PcRecommendations($Analysis) {
    $items = @($Analysis.Items)
    # A new list starts unfiltered, and the filter bar is shown before the cards so a filter left
    # from an earlier analysis can't hide ticked cards from Apply
    Update-PcStatusFilter $script:PcPage
    $Ui.SearchBox.Text = ''
    $Ui.FilterBar.Visibility = if ($items.Count -gt 0) { 'Visible' } else { 'Collapsed' }
    # Nothing listed because something couldn't be read is not "nothing to recommend"
    $emptyKey = if (@($Analysis.Failed).Count -gt 0) { 'state.Error' } else { 'analysis.empty' }
    Set-PcItems @(foreach ($i in $items) { New-PcItem (ConvertTo-PcRecommendationCard $i) }) $emptyKey
    $c = Get-PcRecommendationCounts $items
    $text = Get-PcText 'analysis.summary' -FormatArgs $items.Count, $c.Tweaks, $c.Cleanup, (Format-PcBytes $c.CleanupBytes), $c.Apps, $c.Startup
    if (@($Analysis.Failed).Count -gt 0) {
        $areas = @($Analysis.Failed | ForEach-Object { Get-PcText $(switch ($_) { 'tweak' { 'filter.areaTweak' } 'cleanup' { 'filter.areaCleanup' } 'app' { 'filter.areaApp' } default { 'filter.areaStartup' } }) })
        $text += "`n" + (Get-PcText 'analysis.notRead' -FormatArgs ($areas -join ', '))
    }
    $Ui.AnalysisSummary.Text = $text
    $Ui.AnalysisSummary.Visibility = 'Visible'
}

function New-PcAnalysisDialog($Counts) {
    # What will run, the notice that the choice is the user's, the restore point, and a box the user
    # must tick before Apply is possible. Esc and Enter cancel.
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="560" SizeToContent="Height" WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        ShowInTaskbar="False" FontFamily="Segoe UI" FontSize="13" Background="{DynamicResource Surface}">
  <Window.Resources>
    <ResourceDictionary>
      <ResourceDictionary.MergedDictionaries><!--THEME--></ResourceDictionary.MergedDictionaries>
    </ResourceDictionary>
  </Window.Resources>
  <StackPanel Margin="26,22">
    <TextBlock x:Name="Heading" FontSize="18" FontWeight="SemiBold" Foreground="{DynamicResource Ink}"/>
    <TextBlock x:Name="Intro" Foreground="{DynamicResource Muted}" Margin="0,8,0,6" TextWrapping="Wrap"/>
    <ItemsControl x:Name="Changes" Margin="0,0,0,14">
      <ItemsControl.ItemTemplate>
        <DataTemplate><TextBlock Text="{Binding}" TextWrapping="Wrap" Margin="0,2" Foreground="{DynamicResource Ink}"/></DataTemplate>
      </ItemsControl.ItemTemplate>
    </ItemsControl>
    <Border Background="{DynamicResource WarnBg}" BorderBrush="{DynamicResource WarnLine}" BorderThickness="1" CornerRadius="6" Padding="12,8" Margin="0,0,0,14">
      <TextBlock x:Name="Notice" Foreground="{DynamicResource WarnText}" TextWrapping="Wrap" LineHeight="19"/>
    </Border>
    <CheckBox x:Name="RestorePoint" IsChecked="True">
      <TextBlock x:Name="RestorePointText" TextWrapping="Wrap" FontWeight="SemiBold"/>
    </CheckBox>
    <TextBlock x:Name="LastPoint" Foreground="{DynamicResource Muted}" TextWrapping="Wrap" Margin="24,4,0,0" FontSize="12" Visibility="Collapsed"/>
    <TextBlock x:Name="Note" Foreground="{DynamicResource WarnText}" TextWrapping="Wrap" Margin="24,6,0,0" Visibility="Collapsed"/>
    <CheckBox x:Name="Agree" Margin="0,14,0,0">
      <TextBlock x:Name="AgreeText" TextWrapping="Wrap"/>
    </CheckBox>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,20,0,0">
      <Button x:Name="Cancel" Style="{StaticResource SecondaryButton}" IsCancel="True" IsDefault="True"/>
      <Button x:Name="Confirm" Style="{StaticResource PrimaryButton}" IsEnabled="False"/>
    </StackPanel>
  </StackPanel>
</Window>
'@
    $dialog = ConvertFrom-PcXaml $xaml
    Initialize-PcDialogWindow $dialog
    $script:PcDialog = @{ Window = $dialog }
    foreach ($n in 'Heading', 'Intro', 'Changes', 'Notice', 'RestorePoint', 'RestorePointText', 'LastPoint', 'Note', 'Agree', 'AgreeText', 'Cancel', 'Confirm') { $script:PcDialog[$n] = $dialog.FindName($n) }
    $d = $script:PcDialog
    $dialog.Title = 'PitCrew'
    $d.Heading.Text = Get-PcText 'analysis.dialog.title'
    $d.Intro.Text = Get-PcText 'analysis.dialog.intro'
    $d.Changes.ItemsSource = @(
        if ($Counts.Tweaks -gt 0) { '•  ' + (Get-PcText 'analysis.dialog.tweaks' -FormatArgs $Counts.Tweaks) }
        if ($Counts.Cleanup -gt 0) { '•  ' + (Get-PcText 'analysis.dialog.cleanup' -FormatArgs $Counts.Cleanup, (Format-PcBytes $Counts.CleanupBytes)) }
        if ($Counts.Apps -gt 0) { '•  ' + (Get-PcText 'analysis.dialog.apps' -FormatArgs $Counts.Apps) }
        if ($Counts.Startup -gt 0) { '•  ' + (Get-PcText 'analysis.dialog.startup' -FormatArgs $Counts.Startup) }
    )
    $d.Notice.Text = Get-PcText 'analysis.dialog.notice'
    $d.RestorePointText.Text = Get-PcText 'dialog.apply.restorePoint'
    $d.AgreeText.Text = Get-PcText 'analysis.dialog.agree'
    $d.Cancel.Content = Get-PcText 'dialog.cancel'
    $d.Confirm.Content = Get-PcText 'analysis.dialog.confirm'
    $d.Note.Text = Get-PcText 'dialog.apply.noRestorePointNote'
    # Same restore point rules as the apply dialog
    $blockedKey = $null
    if ($Pc.SkipRestorePoint) { $blockedKey = 'dialog.apply.testMode' }
    elseif (Test-PcRestorePolicyBlocked) { $blockedKey = 'dialog.apply.policyBlocked' }
    if ($blockedKey) {
        $d.RestorePoint.IsChecked = $false
        $d.RestorePoint.IsEnabled = $false
        $d.Note.Text = Get-PcText $blockedKey
        $d.Note.Visibility = 'Visible'
    } elseif ($script:PcIsAdmin) {
        $last = Get-PcLastRestorePoint
        if ($last) {
            $d.LastPoint.Text = Get-PcText 'dialog.apply.lastPoint' -FormatArgs $last.Created.ToString('g'), $last.Description
            $d.LastPoint.Visibility = 'Visible'
        }
    }
    $toggle = { $script:PcDialog.Note.Visibility = if ($script:PcDialog.RestorePoint.IsChecked) { 'Collapsed' } else { 'Visible' } }
    $d.RestorePoint.Add_Checked($toggle)
    $d.RestorePoint.Add_Unchecked($toggle)
    $agree = { $script:PcDialog.Confirm.IsEnabled = [bool]$script:PcDialog.Agree.IsChecked }
    $d.Agree.Add_Checked($agree)
    $d.Agree.Add_Unchecked($agree)
    $d.Confirm.Add_Click({ if ($script:PcDialog.Agree.IsChecked) { $script:PcDialog.Window.DialogResult = $true } })
    return $dialog
}

function Show-PcAnalysisDialog($Counts) {
    # $null when cancelled, otherwise whether to create a restore point first
    $dialog = New-PcAnalysisDialog $Counts
    if (-not $dialog.ShowDialog()) { return $null }
    return @{ RestorePoint = [bool]$script:PcDialog.RestorePoint.IsChecked }
}

$script:PcAnalysisWork = {
    param($Sync, $TweakIds, $CleanupIds, $AppPackages, $StartupIds, $Names, $CreateRestorePoint)
    Invoke-PcRecommendations -Sync $Sync -TweakIds $TweakIds -CleanupIds $CleanupIds -AppPackages $AppPackages -StartupIds $StartupIds -Names $Names -CreateRestorePoint $CreateRestorePoint
}

function Invoke-PcApplyRecommendations {
    # Exactly what is ticked and on screen: the dialog counts the same items that run
    $selected = @(Get-PcSelectedItems)
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    $items = @($selected | ForEach-Object { $_.Data })
    $choice = Show-PcAnalysisDialog (Get-PcRecommendationCounts $items)
    if (-not $choice) { return }
    $names = @{}
    foreach ($s in $selected) { $names[$s.Id] = $s.Title }
    $pick = { param($Area) @($items | Where-Object { $_.Area -eq $Area } | ForEach-Object { [string]$_.Id }) }
    $script:PcPendingAnalysis = @{
        TweakIds = @(& $pick 'tweak'); CleanupIds = @(& $pick 'cleanup'); AppPackages = @(& $pick 'app'); StartupIds = @(& $pick 'startup')
        Names = $names; CreateRestorePoint = [bool]$choice.RestorePoint
    }
    $status = if ($choice.RestorePoint) { Get-PcText 'status.creatingRestorePoint' } else { Get-PcText 'status.applying' }
    Start-PcJob -Work $script:PcAnalysisWork -Arguments $script:PcPendingAnalysis -Status $status -OnDone {
        param($r)
        if ($r[-1].NoRestorePoint) {
            # Same path as Apply on the tweak pages: offer to turn System Protection on and try again
            if (-not (Test-PcRestoreConfigLocked) -and (Confirm-PcAction (Get-PcText 'msg.noRestorePoint'))) {
                Start-PcJob -Work { param($Sync) Enable-PcSystemProtection } -Status (Get-PcText 'status.enablingProtection') -OnDone {
                    param($r)
                    Start-PcJob -Work $script:PcAnalysisWork -Arguments $script:PcPendingAnalysis -Status (Get-PcText 'status.creatingRestorePoint') -OnDone ${function:Complete-PcAnalysisApply}
                }
            } else {
                Show-PcMessage (Get-PcText 'msg.noRestorePointAbort') 'Warning'
            }
            return
        }
        Complete-PcAnalysisApply $r
    }
}

function Complete-PcAnalysisApply($r) {
    $res = $r[-1]
    if ($res.NoRestorePoint) { Show-PcMessage (Get-PcText 'msg.noRestorePointAbort') 'Warning'; return }
    $p = $script:PcPendingAnalysis
    $lines = @()
    if (@($p.TweakIds).Count -gt 0) { $lines += Get-PcText 'analysis.result.tweaks' -FormatArgs $res.Changed, $res.AlreadySet }
    if (@($p.CleanupIds).Count -gt 0) { $lines += Get-PcText 'analysis.result.cleanup' -FormatArgs $res.Cleaned, (Format-PcBytes $res.Freed) }
    if (@($p.AppPackages).Count -gt 0) { $lines += Get-PcText 'analysis.result.apps' -FormatArgs $res.AppsRemoved }
    if (@($p.StartupIds).Count -gt 0) { $lines += Get-PcText 'analysis.result.startup' -FormatArgs $res.StartupOff }
    if ($res.Restart) { $lines += Get-PcText 'analysis.result.restart' }
    elseif ($res.SignOut -or $res.RestartExplorer) { $lines += Get-PcText 'analysis.result.signOut' }
    if (@($res.Failed).Count -gt 0) { $lines += (Get-PcText 'analysis.result.failed') + "`n" + ((@($res.Failed) | ForEach-Object { "  • $_" }) -join "`n") }
    # The cards that went through are marked in place; analyzing again is one click away
    if ($script:PcPage -eq 'analysis') {
        foreach ($item in @($Ui.Items.ItemsSource)) {
            if (@($res.Done) -contains $item.Id) {
                $item.IsSelected = $false
                $item.IsEnabled = $false
                $item.Badge = Get-PcText 'analysis.done'
                $item.BadgeKind = 'good'
            }
        }
        Update-PcSelectionCount
    }
    Show-PcMessage ($lines -join "`n`n")
}

# --- Tweaks ---------------------------------------------------------------------------------------

function Invoke-PcLoadTweakPage([string]$Category) {
    # Reading states can take seconds (scheduled tasks, powercfg), so it runs in the background
    $work = {
        param($Sync, $Category)
        foreach ($t in @(Import-PcTweaks) | Where-Object category -eq $Category) {
            [pscustomobject]@{ Id = $t.id; State = Get-PcTweakState $t }
        }
    }
    Start-PcJob -Work $work -Arguments @{ Category = $Category } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        $states = @{}
        foreach ($s in $r) { $states[$s.Id] = $s.State }
        # Ignore a result for a page the user already left
        if ($script:PcTweakCategories -contains $script:PcPage) { Set-PcItems (Get-PcTweakItems $script:PcPage $states) }
    }
}

function Get-PcTweakItems([string]$Category, [hashtable]$States) {
    $journalKeys = @(Get-PcJournal | ForEach-Object { $_.key })
    foreach ($t in $script:PcTweaks | Where-Object category -eq $Category) {
        $state = if ($States -and $States.ContainsKey($t.id)) { $States[$t.id] } else { Get-PcTweakState $t }
        $meta = @()
        if ($t.scope -eq 'user') { $meta += Get-PcText 'tweak.userScope' }
        if ($t.requires -and $t.requires.restart) { $meta += Get-PcText 'tweak.restart' }
        if ($t.requires -and $t.requires.signOut) { $meta += Get-PcText 'tweak.signOut' }
        if ($t.requires -and $t.requires.restartExplorer) { $meta += Get-PcText 'tweak.restartExplorer' }
        if ($t.evidence -eq 'community') { $meta += Get-PcText 'tweak.community' }
        if ($journalKeys -contains (Get-PcJournalKey $t)) { $meta += Get-PcText 'tweak.canUndo' }
        $badgeKind = switch ($state) { 'Applied' { 'good' } 'Partial' { 'warn' } 'Error' { 'bad' } default { 'neutral' } }
        $tagKind = switch ($t.risk) { 'moderate' { 'warn' } 'advanced' { 'bad' } default { 'neutral' } }
        New-PcItem @{
            Id        = $t.id
            State     = [string]$state
            Title     = Resolve-PcLocalized $t.title
            Detail    = Resolve-PcLocalized $t.description
            Badge     = Get-PcText "state.$state"
            BadgeKind = $badgeKind
            Tag       = Get-PcText "risk.$($t.risk)"
            TagKind   = $tagKind
            Meta      = $meta -join '  ·  '
            Link      = $t.reference
            # The link says honestly where it goes: Microsoft, the vendor, or a community source
            LinkText  = Get-PcText $(switch ($t.evidence) { 'vendor' { 'link.vendor' } 'community' { 'link.community' } default { 'link.learnMore' } })
            IsEnabled = $state -ne 'NotApplicable'
            IsSelected = ($script:PcPreselected -contains $t.id) -and @('NotApplicable', 'Applied') -notcontains $state
        }
    }
}

$script:PcApplyWork = {
    param($Sync, $Ids, $CreateRestorePoint)
    if ($CreateRestorePoint) {
        $Sync.Status = Get-PcText 'status.creatingRestorePoint'
        if (-not (New-PcRestorePoint -Description ('PitCrew {0:yyyy-MM-dd HH:mm}' -f (Get-Date)))) {
            return [pscustomobject]@{ NoRestorePoint = $true }
        }
    }
    $tweaks = @(Import-PcTweaks)
    $ok = 0
    $failed = @()
    foreach ($id in $Ids) {
        $t = $tweaks | Where-Object id -eq $id
        $Sync.Status = '{0} {1}' -f (Get-PcText 'status.applying'), (Resolve-PcLocalized $t.title)
        try { [void](Invoke-PcTweak $t); $ok++ } catch { $failed += '{0}: {1}' -f (Resolve-PcLocalized $t.title), $_.Exception.Message }
    }
    [pscustomobject]@{ NoRestorePoint = $false; Ok = $ok; Failed = $failed }
}

function Show-PcApplyDialog($Tweaks) {
    # Returns $null when cancelled, otherwise whether to create a restore point first
    $dialog = New-PcApplyDialog $Tweaks
    if (-not $dialog.ShowDialog()) { return $null }
    return @{ RestorePoint = [bool]$script:PcDialog.RestorePoint.IsChecked }
}

function New-PcApplyDialog($Tweaks) {
    # Lists what is about to change and offers a restore point (checked by default).
    # Handlers can't see locals, so the dialog's controls live in $script:PcDialog.
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="540" SizeToContent="Height" WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        ShowInTaskbar="False" FontFamily="Segoe UI" FontSize="13" Background="{DynamicResource Surface}">
  <Window.Resources>
    <ResourceDictionary>
      <ResourceDictionary.MergedDictionaries><!--THEME--></ResourceDictionary.MergedDictionaries>
    </ResourceDictionary>
  </Window.Resources>
  <StackPanel Margin="26,22">
    <TextBlock x:Name="Heading" FontSize="18" FontWeight="SemiBold" Foreground="{DynamicResource Ink}"/>
    <TextBlock x:Name="Intro" Foreground="{DynamicResource Muted}" Margin="0,8,0,6"/>
    <ItemsControl x:Name="Changes" Margin="0,0,0,14">
      <ItemsControl.ItemTemplate>
        <DataTemplate><TextBlock Text="{Binding}" TextWrapping="Wrap" Margin="0,2" Foreground="{DynamicResource Ink}"/></DataTemplate>
      </ItemsControl.ItemTemplate>
    </ItemsControl>
    <CheckBox x:Name="RestorePoint" IsChecked="True">
      <TextBlock x:Name="RestorePointText" TextWrapping="Wrap" FontWeight="SemiBold"/>
    </CheckBox>
    <TextBlock x:Name="LastPoint" Foreground="{DynamicResource Muted}" TextWrapping="Wrap" Margin="24,4,0,0" FontSize="12" Visibility="Collapsed"/>
    <TextBlock x:Name="Note" Foreground="{DynamicResource WarnText}" TextWrapping="Wrap" Margin="24,6,0,0" Visibility="Collapsed"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,20,0,0">
      <Button x:Name="Cancel" Style="{StaticResource SecondaryButton}" IsCancel="True"/>
      <Button x:Name="Confirm" Style="{StaticResource PrimaryButton}"/>
    </StackPanel>
  </StackPanel>
</Window>
'@
    $dialog = ConvertFrom-PcXaml $xaml
    Initialize-PcDialogWindow $dialog
    $script:PcDialog = @{ Window = $dialog }
    foreach ($n in 'Heading', 'Intro', 'Changes', 'RestorePoint', 'RestorePointText', 'LastPoint', 'Note', 'Cancel', 'Confirm') { $script:PcDialog[$n] = $dialog.FindName($n) }
    $d = $script:PcDialog
    $dialog.Title = 'PitCrew'
    $d.Heading.Text = Get-PcText 'dialog.apply.title'
    $d.Intro.Text = Get-PcText 'dialog.apply.intro'
    $d.Changes.ItemsSource = @(foreach ($t in $Tweaks) {
        $line = '•  ' + (Resolve-PcLocalized $t.title)
        if ($t.requires -and $t.requires.restart) { $line += '  (' + (Get-PcText 'dialog.apply.restart') + ')' }
        $line
    })
    $d.RestorePointText.Text = Get-PcText 'dialog.apply.restorePoint'
    $d.Cancel.Content = Get-PcText 'dialog.cancel'
    $d.Confirm.Content = Get-PcText 'dialog.apply.confirm'
    $d.Note.Text = Get-PcText 'dialog.apply.noRestorePointNote'
    $blockedKey = $null
    if ($Pc.SkipRestorePoint) { $blockedKey = 'dialog.apply.testMode' }
    elseif (Test-PcRestorePolicyBlocked) { $blockedKey = 'dialog.apply.policyBlocked' }
    if ($blockedKey) {
        $d.RestorePoint.IsChecked = $false
        $d.RestorePoint.IsEnabled = $false
        $d.Note.Text = Get-PcText $blockedKey
        $d.Note.Visibility = 'Visible'
    } elseif ($script:PcIsAdmin) {
        # Knowing a recent point exists helps decide; listing needs admin and takes a moment
        $last = Get-PcLastRestorePoint
        if ($last) {
            $d.LastPoint.Text = Get-PcText 'dialog.apply.lastPoint' -FormatArgs $last.Created.ToString('g'), $last.Description
            $d.LastPoint.Visibility = 'Visible'
        }
    }
    $toggle = { $script:PcDialog.Note.Visibility = if ($script:PcDialog.RestorePoint.IsChecked) { 'Collapsed' } else { 'Visible' } }
    $d.RestorePoint.Add_Checked($toggle)
    $d.RestorePoint.Add_Unchecked($toggle)
    $d.Confirm.Add_Click({ $script:PcDialog.Window.DialogResult = $true })
    return $dialog
}

function Invoke-PcApplyTweaks {
    $selected = Get-PcSelectedItems
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    $ids = @($selected | ForEach-Object Id)
    $choice = Show-PcApplyDialog @($script:PcTweaks | Where-Object { $ids -contains $_.id })
    if (-not $choice) { return }
    $script:PcPendingApply = @{ Ids = $ids; CreateRestorePoint = $choice.RestorePoint }
    $status = if ($choice.RestorePoint) { Get-PcText 'status.creatingRestorePoint' } else { Get-PcText 'status.applying' }
    Start-PcJob -Work $script:PcApplyWork -Arguments $script:PcPendingApply -Status $status -OnDone {
        param($r)
        $res = $r[-1]
        if ($res.NoRestorePoint) {
            # A policy that locks System Restore settings means PitCrew must not offer to change them
            if (-not (Test-PcRestoreConfigLocked) -and (Confirm-PcAction (Get-PcText 'msg.noRestorePoint'))) {
                Start-PcJob -Work { param($Sync) Enable-PcSystemProtection } -Status (Get-PcText 'status.enablingProtection') -OnDone {
                    param($r)
                    Start-PcJob -Work $script:PcApplyWork -Arguments $script:PcPendingApply -Status (Get-PcText 'status.creatingRestorePoint') -OnDone ${function:Complete-PcApply}
                }
            } else {
                Show-PcMessage (Get-PcText 'msg.noRestorePointAbort') 'Warning'
            }
            return
        }
        Complete-PcApply $r
    }
}

function Complete-PcApply($r) {
    $res = $r[-1]
    if ($res.NoRestorePoint) { Show-PcMessage (Get-PcText 'msg.noRestorePointAbort') 'Warning'; return }
    $text = Get-PcText 'msg.applyDone' -FormatArgs $res.Ok, @($res.Failed).Count
    if (@($res.Failed).Count -gt 0) { $text += "`n`n" + (@($res.Failed) -join "`n") }
    $script:PcPreselected = @($script:PcPreselected | Where-Object { $script:PcPendingApply.Ids -notcontains $_ })
    Update-PcCurrentPage
    Show-PcMessage $text
}

function Invoke-PcUndoTweaks {
    $selected = Get-PcSelectedItems
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    $work = {
        param($Sync, $Ids)
        $tweaks = @(Import-PcTweaks)
        $done = 0; $skipped = 0; $notApplied = 0; $failed = @()
        foreach ($id in $Ids) {
            $t = $tweaks | Where-Object id -eq $id
            if (-not $t -and $id -like 'device.power.*') {
                $entry = @(Get-PcMyJournalEntries) | Where-Object { $_.tweakId -eq $id } | Select-Object -First 1
                if ($entry) { $t = Get-PcDeviceUndoTweak $entry }
            }
            if (-not $t -or -not (Get-PcJournalEntry $t)) { $notApplied++; continue }
            $Sync.Status = '{0} {1}' -f (Get-PcText 'status.undoing'), (Resolve-PcLocalized $t.title)
            try {
                $u = Undo-PcTweak $t
                $skipped += $u.Skipped
                $done++
                if ($u.Failed -gt 0) { $failed += Get-PcText 'msg.undoPartial' -FormatArgs (Resolve-PcLocalized $t.title), $u.Failed }
            }
            catch { $failed += '{0}: {1}' -f (Resolve-PcLocalized $t.title), $_.Exception.Message }
        }
        [pscustomobject]@{ Done = $done; Skipped = $skipped; NotApplied = $notApplied; Failed = $failed }
    }
    Start-PcJob -Work $work -Arguments @{ Ids = @($selected | ForEach-Object Id) } -Status (Get-PcText 'status.undoing') -OnDone {
        param($r)
        $res = $r[-1]
        $lines = @(Get-PcText 'msg.undoDone' -FormatArgs $res.Done)
        if ($res.Skipped -gt 0) { $lines += Get-PcText 'msg.undoSkipped' -FormatArgs $res.Skipped }
        if ($res.NotApplied -gt 0) { $lines += Get-PcText 'msg.undoNotApplied' -FormatArgs $res.NotApplied }
        $lines += @($res.Failed)
        Update-PcCurrentPage
        Show-PcMessage ($lines -join "`n`n")
    }
}

# --- History --------------------------------------------------------------------------------------

function Get-PcHistoryItems {
    # Device states read fresh: an Undo that just ran in a background job didn't clear this
    # runspace's copy
    $script:PcDevicePowerCache = $null
    foreach ($e in @(Get-PcMyJournalEntries) | Sort-Object appliedAt -Descending) {
        $t = $script:PcTweaks | Where-Object id -eq $e.tweakId | Select-Object -First 1
        $when = Get-PcText 'history.appliedAt' -FormatArgs ([datetime]::Parse($e.appliedAt).ToString('g'))
        if ($t) {
            $state = Get-PcTweakState $t
            New-PcItem @{ Id = $t.id; Title = Resolve-PcLocalized $t.title; Detail = Resolve-PcLocalized $t.description
                Badge = Get-PcText "state.$state"; BadgeKind = $(if ($state -eq 'Applied') { 'good' } else { 'warn' }); Meta = $when }
        } elseif ($e.tweakId -like 'device.power.*') {
            # Device power changes have no catalog entry; the journal entry describes them
            $t = Get-PcDeviceUndoTweak $e
            $state = Get-PcTweakState $t
            $keptOn = @($t.actions | Where-Object { -not $_.enabled }).Count -gt 0
            New-PcItem @{ Id = $e.tweakId; Title = Resolve-PcLocalized $t.title
                Detail = Get-PcText $(if ($keptOn) { 'devices.historyKeptOn' } else { 'devices.historyAllowedOff' })
                Badge = Get-PcText "state.$state"; BadgeKind = $(if ($state -eq 'Applied') { 'good' } else { 'warn' }); Meta = $when }
        } else {
            # Undo needs the catalog entry to know what to touch
            New-PcItem @{ Id = $e.tweakId; Title = $e.tweakId; Detail = Get-PcText 'history.removedTweak'; Meta = $when; Selectable = $false }
        }
    }
}

# --- Restore points -------------------------------------------------------------------------------

function Invoke-PcLoadRestorePoints {
    # Listing restore points needs administrator rights
    if (-not $script:PcIsAdmin) { Set-PcItems @() 'restore.needsAdmin'; return }
    $work = {
        param($Sync)
        foreach ($p in Get-PcRestorePointList) {
            [pscustomobject]@{
                Description = $p.Description
                Type        = [int]$p.RestorePointType
                Created     = [Management.ManagementDateTimeConverter]::ToDateTime($p.CreationTime)
            }
        }
    }
    Start-PcJob -Work $work -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        if ($script:PcPage -ne 'restore') { return }
        Set-PcItems @(foreach ($p in @($r) | Sort-Object Created -Descending) {
            $typeKey = "restore.type.$($p.Type)"
            if (@(0, 1, 10, 12, 13) -notcontains $p.Type) { $typeKey = 'restore.type.other' }
            New-PcItem @{ Id = [string]$p.Created.Ticks; Title = $p.Description; Meta = $p.Created.ToString('g'); Badge = Get-PcText $typeKey; Selectable = $false }
        }) 'restore.empty'
    }
}

function Invoke-PcCreateRestorePoint {
    if (Test-PcRestorePolicyBlocked) { Show-PcMessage (Get-PcText 'msg.restorePolicyBlocked') 'Warning'; return }
    if ($Pc.SkipRestorePoint) { Show-PcMessage (Get-PcText 'dialog.apply.testMode'); return }
    $work = {
        param($Sync, $EnableFirst)
        if ($EnableFirst) { Enable-PcSystemProtection }
        $name = 'PitCrew {0:yyyy-MM-dd HH:mm}' -f (Get-Date)
        [pscustomobject]@{ Created = (New-PcRestorePoint -Description $name); Name = $name }
    }
    $script:PcRestoreWork = $work
    Start-PcJob -Work $work -Arguments @{ EnableFirst = $false } -Status (Get-PcText 'status.creatingRestorePoint') -OnDone {
        param($r)
        if ($r[-1].Created) { Show-PcMessage (Get-PcText 'msg.restorePointCreated' -FormatArgs $r[-1].Name); Invoke-PcLoadRestorePoints; return }
        if ((Test-PcRestoreConfigLocked) -or -not (Confirm-PcAction (Get-PcText 'msg.noRestorePoint'))) { Show-PcMessage (Get-PcText 'msg.noRestorePointAbort') 'Warning'; return }
        Start-PcJob -Work $script:PcRestoreWork -Arguments @{ EnableFirst = $true } -Status (Get-PcText 'status.enablingProtection') -OnDone {
            param($r)
            if ($r[-1].Created) { Show-PcMessage (Get-PcText 'msg.restorePointCreated' -FormatArgs $r[-1].Name) }
            else { Show-PcMessage (Get-PcText 'msg.noRestorePointAbort') 'Warning' }
            Invoke-PcLoadRestorePoints
        }
    }
}

# --- Maintenance ----------------------------------------------------------------------------------

function Get-PcMaintenanceItems {
    foreach ($m in $script:PcMaintenanceTasks) {
        New-PcItem @{ Id = $m.Id; Title = Get-PcText $m.TextKey; Detail = Get-PcText "$($m.TextKey).detail"; Data = $m.Long }
    }
}

function Invoke-PcRunMaintenance {
    $selected = Get-PcSelectedItems
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    foreach ($long in @($selected | Where-Object { $_.Data })) {
        if (-not (Confirm-PcAction (Get-PcText 'maintenance.confirmLong' -FormatArgs $long.Title))) { return }
    }
    $folder = $null
    if (@($selected | Where-Object Id -eq 'driver-backup').Count -gt 0) {
        $folder = Get-PcDriverBackupFolder
        if (-not (Confirm-PcAction (Get-PcText 'maintenance.confirmDriverBackup' -FormatArgs $folder))) { return }
    }
    # The two resets change how Windows connects and updates: each says what it does before it runs
    foreach ($reset in 'network-reset', 'update-reset') {
        if (@($selected | Where-Object Id -eq $reset).Count -eq 0) { continue }
        $key = if ($reset -eq 'network-reset') { 'maintenance.confirmNetworkReset' } else { 'maintenance.confirmUpdateReset' }
        if (-not (Confirm-PcAction (Get-PcText $key))) { return }
    }
    $work = { param($Sync, $Ids, $Folder) @(Invoke-PcMaintenance -Ids $Ids -Sync $Sync -DriverBackupFolder $Folder) }
    Start-PcJob -Work $work -Arguments @{ Ids = @($selected | ForEach-Object Id); Folder = $folder } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        Show-PcMessage (@($r) -join "`n`n")
    }
}

# --- Memory ---------------------------------------------------------------------------------------

function Invoke-PcLoadMemory {
    Start-PcJob -Work { param($Sync) [pscustomobject]@{ Status = Get-PcMemoryStatus; Groups = @(Get-PcMemoryGroups) } } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        if ($script:PcPage -ne 'memory') { return }
        $m = $r[-1]
        $s = $m.Status
        $Ui.MemoryBar.Value = $s.Percent
        $Ui.MemoryBar.Visibility = 'Visible'
        $lines = @(Get-PcText 'memory.summary' -FormatArgs (Format-PcBytes $s.UsedBytes), (Format-PcBytes $s.TotalBytes), $s.Percent, (Format-PcBytes $s.AvailableBytes))
        if ($s.PageFileSizeBytes -gt 0) { $lines[0] += '  ·  ' + (Get-PcText 'memory.pageFile' -FormatArgs (Format-PcBytes $s.PageFileUsedBytes), (Format-PcBytes $s.PageFileSizeBytes)) }
        $lines += Get-PcText 'memory.note'
        Set-PcPageInfo ($lines -join "`n`n")
        Set-PcItems @(foreach ($g in @($m.Groups)) {
            New-PcItem @{
                Id         = $g.Name
                Title      = $g.DisplayName
                Detail     = $(if ($g.Count -gt 1) { Get-PcText 'memory.processes' -FormatArgs $g.Count } else { $g.Name })
                Badge      = Format-PcBytes $g.Bytes
                BadgeKind  = $(if ($g.Bytes -ge 1.5GB) { 'warn' } else { 'neutral' })
                Meta       = $(if ($g.Closable) { '' } else { Get-PcText 'memory.notClosable' })
                Selectable = [bool]$g.Closable
                Data       = @($g.WindowKeys)
            }
        }) 'memory.empty'
    }
}

function Invoke-PcCloseApps {
    $selected = Get-PcSelectedItems
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    if (-not (Confirm-PcAction (Get-PcText 'memory.confirmClose' -FormatArgs $selected.Count))) { return }
    $keys = @(foreach ($s in $selected) { @($s.Data) | ForEach-Object { [string]$_ } })
    $work = {
        param($Sync, $Keys)
        $asked = Close-PcProcessWindows -Keys $Keys
        # Give the programs a moment to close (or to ask about saving) before measuring again
        Start-Sleep -Seconds 2
        $asked
    }
    Start-PcJob -Work $work -Arguments @{ Keys = $keys } -Status (Get-PcText 'status.closingApps') -OnDone {
        param($r)
        Show-PcMessage (Get-PcText 'memory.closeDone' -FormatArgs ([int]$r[-1]))
        Invoke-PcLoadMemory
    }
}

function Invoke-PcMemoryDiagnostic {
    # Windows' own memory test runs at the next restart; MdSched asks when to restart
    try { Start-Process -FilePath (Join-Path ([Environment]::SystemDirectory) 'MdSched.exe') }
    catch { Show-PcMessage (Get-PcText 'msg.error' -FormatArgs $_.Exception.Message) 'Error' }
}

# --- Startup apps ---------------------------------------------------------------------------------

function ConvertTo-PcStartupCard($Entry) {
    # Programs and tasks can be turned off here; services and extensions are shown only
    $changeable = @('program', 'task') -contains $Entry.Kind
    $kindText = switch ($Entry.Kind) {
        'task'      { Get-PcText 'startup.kind.task' }
        'service'   { Get-PcText 'startup.kind.service' }
        'extension' { Get-PcText 'startup.kind.extension' -FormatArgs $Entry.Browser }
        default     { [string]$Entry.Source }
    }
    # A task's folder, a browser's profile; the root folder of tasks says nothing
    $where = if (@('task', 'extension') -contains $Entry.Kind -and $Entry.Source -ne '\') { [string]$Entry.Source } else { '' }
    # Whose task it is: an administrator sees every account's
    if ($Entry.Kind -eq 'task' -and $Entry.User) { $where = (@($where, $Entry.User) | Where-Object { $_ }) -join '  ·  ' }
    $on = [bool]$Entry.Enabled
    if ($Entry.Kind -eq 'service') {
        $on = [bool]$Entry.Running
        $badge = Get-PcText $(if ($Entry.Running) { 'startup.serviceRunning' } else { 'startup.serviceStopped' })
        $badgeKind = if ($Entry.Running) { 'good' } else { 'neutral' }
    } elseif ($Entry.Kind -eq 'extension') {
        # An extension starts with the browser, not with Windows
        $badge = Get-PcText $(if ($Entry.Enabled) { 'startup.extensionOn' } else { 'startup.extensionOff' })
        $badgeKind = if ($Entry.Enabled) { 'good' } else { 'neutral' }
    } else {
        $badge = Get-PcText $(if ($Entry.Enabled) { 'startup.enabled' } else { 'startup.disabled' })
        $badgeKind = if ($Entry.Enabled) { 'good' } else { 'neutral' }
    }
    @{
        Id         = [string]$Entry.Id
        State      = $(if ($on) { 'On' } else { 'Off' })
        Title      = [string]$Entry.Name
        Detail     = [string]$Entry.Command
        Meta       = (@($kindText, $where, $Entry.Publisher) | Where-Object { $_ }) -join '  ·  '
        Badge      = $badge
        BadgeKind  = $badgeKind
        Tag        = $(if (-not $changeable) { Get-PcText 'startup.shownOnly' } elseif (-not $Entry.TargetExists) { Get-PcText 'startup.missing' } else { '' })
        TagKind    = $(if ($changeable) { 'warn' } else { 'neutral' })
        Selectable = $changeable
        Data       = [pscustomobject]@{ Enabled = [bool]$Entry.Enabled; Kind = [string]$Entry.Kind }
    }
}

function Invoke-PcLoadStartup {
    Start-PcJob -Work { param($Sync) Get-PcStartupEntries } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        # A result for a page the user already left is dropped
        if ($script:PcPage -ne 'startup') { return }
        $res = $r[-1]
        $info = @(Get-PcText 'startup.info')
        if (@($res.Failed).Count -gt 0) { $info += Get-PcText 'startup.partFailed' -FormatArgs ((@($res.Failed) | ForEach-Object { Get-PcText "startup.part.$_" }) -join ', ') }
        if ($res.ExtensionsSkipped) { $info += Get-PcText 'startup.extensionsSkipped' }
        Set-PcPageInfo ($info -join "`n`n")
        Set-PcItems @(foreach ($e in @($res.Entries)) { if ($e) { New-PcItem (ConvertTo-PcStartupCard $e) } }) 'startup.empty'
    }
}

function Invoke-PcSetStartup([bool]$Enabled) {
    # Same switch as Task Manager: nothing is deleted, so this is its own undo. Services and
    # browser extensions can't be ticked; checked again here all the same.
    $selected = @(Get-PcSelectedItems | Where-Object { $_.Data -and @('program', 'task') -contains $_.Data.Kind -and [bool]$_.Data.Enabled -ne $Enabled })
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    $work = {
        param($Sync, $Ids, $Enabled)
        $ok = 0; $failed = @()
        foreach ($id in $Ids) {
            try { Set-PcStartupItemEnabled -Id $id -Enabled $Enabled; $ok++ }
            catch { $failed += '{0}: {1}' -f ($id -split '\|')[-1], $_.Exception.Message }
        }
        [pscustomobject]@{ Ok = $ok; Failed = $failed }
    }
    Start-PcJob -Work $work -Arguments @{ Ids = @($selected | ForEach-Object Id); Enabled = $Enabled } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        $res = $r[-1]
        $text = Get-PcText 'msg.startupDone' -FormatArgs $res.Ok, @($res.Failed).Count
        if (@($res.Failed).Count -gt 0) { $text += "`n`n" + (@($res.Failed) -join "`n") }
        Show-PcMessage $text
        Invoke-PcLoadStartup
    }
}

# --- Device power ---------------------------------------------------------------------------------

$script:PcDevicesLaptop = $false

function Invoke-PcLoadDevices {
    $work = {
        param($Sync)
        $changed = @(Get-PcMyJournalEntries | ForEach-Object tweakId)
        [pscustomobject]@{
            Laptop  = (Get-PcFormFactor) -eq 'laptop'
            Devices = @(foreach ($d in @(Get-PcPowerDevices)) {
                    $d | Add-Member -NotePropertyName Changed -NotePropertyValue ($changed -contains (Get-PcDeviceTweakId $d.Key)) -PassThru
                })
        }
    }
    Start-PcJob -Work $work -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        if ($script:PcPage -ne 'devices') { return }
        $res = $r[-1]
        $script:PcDevicesLaptop = [bool]$res.Laptop
        Set-PcPageInfo (Get-PcText $(if ($res.Laptop) { 'devices.infoLaptop' } else { 'devices.infoDesktop' }))
        Set-PcItems @(foreach ($d in @($res.Devices)) {
                $detail = Get-PcText "devices.kind.$($d.Kind)"
                if (@($d.Connected).Count -gt 0) { $detail += '  ·  ' + (Get-PcText 'devices.connected' -FormatArgs (@($d.Connected) -join ', ')) }
                New-PcItem @{
                    Id        = $d.Key
                    State     = $d.State
                    Title     = $d.Name
                    Detail    = $detail
                    Badge     = Get-PcText "devices.state.$($d.State)"
                    BadgeKind = $(if ($d.State -eq 'Mixed') { 'warn' } elseif ($d.State -eq 'AlwaysOn' -and -not $res.Laptop) { 'good' } else { 'neutral' })
                    Tag       = $(if ($d.Changed) { Get-PcText 'devices.changed' } else { '' })
                    Data      = $d.Kind
                }
            }) 'devices.empty'
    }
}

function Invoke-PcSetDevicePower([bool]$Enabled) {
    # $true lets Windows turn the devices off again, $false keeps them always on
    $target = if ($Enabled) { 'CanTurnOff' } else { 'AlwaysOn' }
    $ticked = @(Get-PcSelectedItems)
    if ($ticked.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    $selected = @($ticked | Where-Object { $_.State -ne $target })
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'devices.alreadySet'); return }
    $text = Get-PcText $(if ($Enabled) { 'devices.confirmAllowOff' } else { 'devices.confirmKeepOn' }) -FormatArgs $selected.Count
    if (@($selected | Where-Object { @('wifi', 'ethernet', 'network') -contains $_.Data }).Count -gt 0) { $text += "`n`n" + (Get-PcText 'devices.networkDrop') }
    if (-not $Enabled -and $script:PcDevicesLaptop) { $text += "`n`n" + (Get-PcText 'devices.laptopBattery') }
    if (-not (Confirm-PcAction $text)) { return }
    $work = {
        param($Sync, $Targets, $Enabled)
        $devices = @(Get-PcPowerDevices)
        $ok = 0; $failed = @()
        foreach ($t in $Targets) {
            $d = $devices | Where-Object { $_.Key -eq $t.Key } | Select-Object -First 1
            if (-not $d) { $failed += '{0}: {1}' -f $t.Name, (Get-PcText 'devices.gone'); continue }
            $Sync.Status = $d.Name
            try { [void](Set-PcDevicePower $d $Enabled); $ok++ }
            catch { $failed += '{0}: {1}' -f $d.Name, $_.Exception.Message }
        }
        [pscustomobject]@{ Ok = $ok; Failed = $failed }
    }
    $targets = @($selected | ForEach-Object { @{ Key = $_.Id; Name = $_.Title } })
    Start-PcJob -Work $work -Arguments @{ Targets = $targets; Enabled = $Enabled } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        $res = $r[-1]
        $text = Get-PcText 'devices.done' -FormatArgs $res.Ok, @($res.Failed).Count
        if (@($res.Failed).Count -gt 0) { $text += "`n`n" + (@($res.Failed) -join "`n") }
        Show-PcMessage $text
        if ($script:PcPage -eq 'devices') { Invoke-PcLoadDevices }
    }
}

# --- Cleanup --------------------------------------------------------------------------------------

function Invoke-PcAnalyzeCleanup {
    # The weekly cleanup's state comes with it: one job, and the card shows with the list
    $work = { param($Sync) [pscustomobject]@{ Targets = @(Get-PcCleanupTargets); Schedule = $(try { Get-PcScheduleState } catch { $null }) } }
    Start-PcJob -Work $work -Status (Get-PcText 'status.analyzing') -OnDone {
        param($res)
        if ($script:PcPage -ne 'cleanup') { return }
        $r = @($res[-1].Targets)
        Show-PcScheduleCard $res[-1].Schedule
        Set-PcItems @(foreach ($t in $r) {
            $meta = Get-PcText 'cleanup.meta' -FormatArgs (Format-PcBytes $t.Bytes), $t.Files
            if ($t.Id -eq 'delivery-optimization') { $meta = Format-PcBytes $t.Bytes }
            if (-not $t.Available) { $meta = Get-PcText $t.BlockedKey }
            New-PcItem @{ Id = $t.Id; Title = $t.Name; Detail = Get-PcText "cleanup.$($t.Id).detail"; Meta = $meta; IsEnabled = $t.Available; Data = $t.Bytes }
        })
        $total = [int64](@($r | Where-Object Available) | Measure-Object Bytes -Sum).Sum
        $Ui.StatusText.Text = Get-PcText 'cleanup.total' -FormatArgs (Format-PcBytes $total)
    }
}

function Invoke-PcRunCleanup {
    $selected = Get-PcSelectedItems
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    $bytes = [int64](@($selected | ForEach-Object { [int64]$_.Data }) | Measure-Object -Sum).Sum
    if (-not (Confirm-PcAction (Get-PcText 'msg.confirmClean' -FormatArgs (Format-PcBytes $bytes)))) { return }
    Start-PcJob -Work { param($Sync, $Ids) Invoke-PcCleanup -Ids $Ids } -Arguments @{ Ids = @($selected | ForEach-Object Id) } -Status (Get-PcText 'status.cleaning') -OnDone {
        param($r)
        $freed = [int64](@($r) | Measure-Object FreedBytes -Sum).Sum
        $inUse = [int](@($r) | Measure-Object InUse -Sum).Sum
        $text = Get-PcText 'msg.cleanDone' -FormatArgs (Format-PcBytes $freed)
        if ($inUse -gt 0) { $text += "`n" + (Get-PcText 'msg.cleanInUse' -FormatArgs $inUse) }
        foreach ($bad in @($r | Where-Object Error)) { $text += "`n" + ('{0}: {1}' -f ((Get-PcText "cleanup.$($bad.Id).detail") -split '[.。]')[0], $bad.Error) }
        Show-PcMessage $text
        Invoke-PcAnalyzeCleanup
    }
}

# --- Weekly cleanup (src\Modules\Schedule.ps1) -----------------------------------------------------

$script:PcScheduleUpdating = $false

function Show-PcScheduleCard($State) {
    # The card on the Cleanup page: off until the person turns it on, with why when it can't be
    $script:PcScheduleUpdating = $true
    try {
        $Ui.ScheduleCard.Visibility = 'Visible'
        $Ui.ScheduleText.Text = Get-PcText 'schedule.title'
        $notes = @()
        if (-not $State) {
            $Ui.ScheduleBox.IsChecked = $false
            $Ui.ScheduleBox.IsEnabled = $false
            $notes += Get-PcText 'schedule.notRead'
        } else {
            # A task at PitCrew's place that isn't as PitCrew made it shows as on, so unticking removes it
            $foreign = $State.Registered -and -not $State.Ours
            $Ui.ScheduleBox.IsChecked = [bool]($State.On -or $foreign)
            if ($foreign) { $notes += Get-PcText 'schedule.notOurs' }
            if ($State.On) {
                if ($State.LastRun -and $State.LastOutcome) {
                    $how = if ($State.LastOutcome -eq 'Failed') { Get-PcText 'schedule.lastFailed' -FormatArgs ('0x{0:X8}' -f [int64]$State.LastResult) }
                           else { Get-PcText "schedule.last$($State.LastOutcome)" }
                    $notes += Get-PcText 'schedule.lastRun' -FormatArgs ([datetime]$State.LastRun).ToString('g'), $how
                }
                if ($State.NextRun) { $notes += Get-PcText 'schedule.nextRun' -FormatArgs ([datetime]$State.NextRun).ToString('g') }
            } elseif (-not $foreign) { $notes += Get-PcText 'schedule.offNote' }
            # Why it can't be turned on (or why the weekly run would skip), on or off
            if ($State.Blocker) { $notes += Get-PcText "schedule.blocked.$($State.Blocker)" }
            # Turning it off only needs an administrator; turning it on needs every check to pass
            $Ui.ScheduleBox.IsEnabled = $script:PcIsAdmin -and -not $script:PcJob -and ($State.Registered -or -not $State.Blocker)
        }
        $Ui.ScheduleNote.Text = $notes -join "`n"
    } finally { $script:PcScheduleUpdating = $false }
}

function Invoke-PcToggleSchedule {
    if ($script:PcScheduleUpdating) { return }
    $want = [bool]$Ui.ScheduleBox.IsChecked
    # Another job running: the click would be dropped, so the box goes back to how it was
    if ($script:PcJob -or ($want -and -not (Confirm-PcAction (Get-PcText 'schedule.confirmOn')))) {
        $script:PcScheduleUpdating = $true
        $Ui.ScheduleBox.IsChecked = -not $want
        $script:PcScheduleUpdating = $false
        return
    }
    $work = {
        param($Sync, $On)
        $err = $null
        try { if ($On) { Enable-PcScheduledCleanup } else { Disable-PcScheduledCleanup } } catch { $err = $_.Exception.Message }
        $state = try { Get-PcScheduleState } catch { $null }
        [pscustomobject]@{ Error = $err; State = $state }
    }
    Start-PcJob -Work $work -Arguments @{ On = $want } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        $res = $r[-1]
        if ($script:PcPage -eq 'cleanup') { Show-PcScheduleCard $res.State }
        if ($res.Error) { Show-PcMessage (Get-PcText 'msg.error' -FormatArgs $res.Error) 'Error' }
        # Done, but its state couldn't be read back: said so, never guessed
        elseif (-not $res.State) { $Ui.StatusText.Text = Get-PcText 'schedule.notRead' }
        elseif ($res.State.On) { $Ui.StatusText.Text = Get-PcText 'schedule.turnedOn' }
        else { $Ui.StatusText.Text = Get-PcText 'schedule.turnedOff' }
    }
}

# --- Apps -----------------------------------------------------------------------------------------

function Invoke-PcLoadApps {
    Start-PcJob -Work { param($Sync) Get-PcRemovableApps } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        if ($script:PcPage -ne 'apps') { return }
        Set-PcItems @(foreach ($a in $r) {
            $badge = if ($a.Installed) { Get-PcText 'apps.installed' } else { Get-PcText 'apps.notInstalled' }
            $kind = if ($a.Installed) { 'neutral' } else { 'good' }
            $detail = if ($a.Note) { $a.Note } else { $a.Package }
            $tagKind = if ($a.Risk -eq 'caution') { 'warn' } else { 'neutral' }
            New-PcItem @{ Id = $a.Package; State = $(if ($a.Installed) { 'Installed' } else { 'NotInstalled' })
                Title = $a.Name; Detail = $detail; Meta = $a.Package; Badge = $badge; BadgeKind = $kind
                Tag = Get-PcText "apps.risk.$($a.Risk)"; TagKind = $tagKind; Data = $a.Installed }
        })
    }
}

function Invoke-PcRemoveApps {
    $selected = @(Get-PcSelectedItems | Where-Object { $_.Data })
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectInstalled'); return }
    if (-not (Confirm-PcAction (Get-PcText 'msg.confirmRemove' -FormatArgs $selected.Count))) { return }
    Start-PcJob -Work { param($Sync, $Packages) Remove-PcApps -Packages $Packages } -Arguments @{ Packages = @($selected | ForEach-Object Id) } -Status (Get-PcText 'status.removing') -OnDone {
        param($r)
        $ok = @($r | Where-Object Removed).Count
        Show-PcMessage (Get-PcText 'msg.removeDone' -FormatArgs $ok, (@($r).Count - $ok))
        Invoke-PcLoadApps
    }
}

function Invoke-PcReinstallApps {
    $selected = @(Get-PcSelectedItems | Where-Object { -not $_.Data })
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectRemoved'); return }
    if (-not (Confirm-PcAction (Get-PcText 'msg.confirmReinstall' -FormatArgs $selected.Count))) { return }
    Start-PcJob -Work { param($Sync, $Packages) Install-PcApps -Packages $Packages } -Arguments @{ Packages = @($selected | ForEach-Object Id) } -Status (Get-PcText 'status.reinstalling') -OnDone {
        param($r)
        $ok = @($r | Where-Object Installed).Count
        Show-PcMessage (Get-PcText 'msg.reinstallDone' -FormatArgs $ok, (@($r).Count - $ok))
        Invoke-PcLoadApps
    }
}

# --- Security and privacy (src\Modules\Security.ps1) ----------------------------------------------

function Invoke-PcLoadSecurity {
    # Reads only, nothing online
    Start-PcJob -Work { param($Sync) Get-PcSecurityFacts } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        if ($script:PcPage -ne 'security') { return }
        $facts = $r[-1]
        Set-PcPageInfo $(if ($facts.OtherUser) { Get-PcText 'security.otherUser' } else { '' })
        Set-PcItems @(foreach ($c in @(ConvertTo-PcSecurityCards $facts)) {
                New-PcItem @{ Id = $c.Title; Title = $c.Title; Detail = $c.Detail; Badge = $c.Badge; BadgeKind = $c.BadgeKind; Tag = $c.Section; Selectable = $false }
            })
    }
}

# --- Disk space (src\Modules\DiskSpace.ps1) ------------------------------------------------------

$script:PcDiskDrive = $null    # root of the drive picked on the page
$script:PcDiskScan = $null     # the last reading
$script:PcDiskTrail = @()      # the folders from the drive's root down to the one on screen

# Icons (Segoe Fluent Icons / MDL2): folder, files, the rest, and each kind of file
$script:PcDiskIcons = @{
    folder = [string][char]0xE8B7; files = [string][char]0xE8A5; others = [string][char]0xE712; file = [string][char]0xE8A5
    video = [string][char]0xE714; image = [string][char]0xEB9F; audio = [string][char]0xE8D6; document = [string][char]0xE8A5
    archive = [string][char]0xF012; program = [string][char]0xE7AC; diskimage = [string][char]0xE958; other = [string][char]0xE7C3
}

function Update-PcDiskDrives {
    $drives = @(try { Get-PcDrives } catch { Write-PcLog "Drives not read: $($_.Exception.Message)" 'Warn' })
    if (-not $script:PcDiskDrive -or -not @($drives | Where-Object { $_.Root -eq $script:PcDiskDrive })) {
        $script:PcDiskDrive = @($drives | ForEach-Object Root) | Select-Object -First 1
    }
    $Ui.DiskDrives.ItemsSource = @(foreach ($d in $drives) {
            New-PcItem @{
                Id = $d.Root; Data = $d; Title = $d.Letter; Level = $d.Percent
                Detail = (@($d.Label, $d.FileSystem) | Where-Object { $_ }) -join ' · '
                Badge = Get-PcText 'dashboard.now.free' -FormatArgs (Format-PcBytes $d.FreeBytes), (Format-PcBytes $d.TotalBytes)
                Meta = $(if ($d.IsSystem) { 'Windows' } else { '' })
                IsSelected = $d.Root -eq $script:PcDiskDrive
            }
        })
}

$script:PcDiskCompare = $null   # what changed since the reading before (or the reason there is none)
# Block colors on the map, from the palette, one per top-level piece (their insides are lighter)
$script:PcDiskMapBrushes = @('Accent2', 'Accent', 'Good', 'Warn', 'Link', 'Bad')

function Format-PcSignedBytes([int64]$Bytes) {
    $text = Format-PcBytes ([Math]::Abs($Bytes))
    if ($Bytes -gt 0) { "+$text" } elseif ($Bytes -lt 0) { "-$text" } else { $text }
}

function Show-PcDiskMap {
    # The folder on screen as blocks sized by bytes; a click on a block opens that folder here
    $Ui.DiskMap.Children.Clear()
    if (-not $script:PcDiskScan -or $script:PcDiskTrail.Count -eq 0) { return }
    $w = $Ui.DiskMapBox.ActualWidth; $h = $Ui.DiskMapBox.ActualHeight
    if ($w -lt 40 -or $h -lt 40) { return }
    $current = $script:PcDiskTrail[-1]
    $rects = @(try { ConvertTo-PcTreemap -Node $current -Width $w -Height $h } catch { Write-PcLog "Disk map: $($_.Exception.Message)" 'Warn' })
    # Each top-level piece keeps its color for everything drawn inside it
    $colorOf = @{}
    $next = 0
    foreach ($r in $rects) {
        $top = if ($r.Depth -eq 0) { $r } else { $null }
        $key = if ($r.Depth -eq 0) { [string]$r.Path + '|' + $r.Name } else {
            $n = $r.ParentNode
            while ($n -and $n.Parent -and $n.Parent -ne $current) { $n = $n.Parent }
            if ($n) { [string]$n.Path + '|' + $n.Name } else { '' }
        }
        if (-not $colorOf.ContainsKey($key)) { $colorOf[$key] = $script:PcDiskMapBrushes[$next % $script:PcDiskMapBrushes.Count]; $next++ }
        $b = New-Object System.Windows.Controls.Border
        $b.Width = [Math]::Max(0, $r.W - 2); $b.Height = [Math]::Max(0, $r.H - 2)
        [System.Windows.Controls.Canvas]::SetLeft($b, $r.X + 1); [System.Windows.Controls.Canvas]::SetTop($b, $r.Y + 1)
        $b.CornerRadius = '4'
        $b.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, $(if ($r.IsOther -or $r.IsFile) { 'LineStrong' } else { $colorOf[$key] }))
        $b.Opacity = if ($r.IsOther -or $r.IsFile) { 0.8 } elseif ($r.Depth -eq 0) { 0.85 } else { 0.55 }
        $b.ToolTip = '{0}  ·  {1}' -f $r.Name, (Format-PcBytes $r.Bytes)
        $b.Tag = $r
        if ($r.Node -or ($r.ParentNode -and $r.ParentNode -ne $current)) { $b.Cursor = 'Hand' }
        if ($r.W -ge 70 -and $r.H -ge 34) {
            $t = New-Object System.Windows.Controls.TextBlock
            $t.Text = '{0}{1}{2}' -f $r.Name, [Environment]::NewLine, (Format-PcBytes $r.Bytes)
            $t.Margin = '6,4'
            $t.FontSize = 11.5
            $t.TextTrimming = 'CharacterEllipsis'
            $t.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, 'AccentText')
            $b.Child = $t
        }
        [void]$Ui.DiskMap.Children.Add($b)
    }
}

function Invoke-PcDiskMapClick($Source) {
    # The block clicked, or the folder holding a file or "other" block, opened here like a row
    $el = $Source
    while ($el -and -not ($el -is [System.Windows.Controls.Border] -and $el.Tag -is [PitCrew.TreemapRect])) { $el = [System.Windows.Media.VisualTreeHelper]::GetParent($el) }
    if (-not $el) { return }
    $r = $el.Tag
    $current = $script:PcDiskTrail[-1]
    $target = if ($r.Node) { $r.Node } else { $r.ParentNode }
    if (-not $target -or $target -eq $current) { return }
    $chain = @()
    $n = $target
    while ($n -and $n -ne $current) { $chain = @($n) + $chain; $n = $n.Parent }
    if (-not $n) { return }
    $script:PcDiskTrail += $chain
    Show-PcDiskFolder
}

function Show-PcDiskCompare {
    $c = $script:PcDiskCompare
    if (-not $c) { $Ui.DiskCompareCard.Visibility = 'Collapsed'; return }
    $Ui.DiskCompareCard.Visibility = 'Visible'
    if ($c.Note) {
        $Ui.DiskCompareTitle.Text = Get-PcText 'disk.compareHeading'
        $Ui.DiskCompareNote.Text = $c.Note
        $Ui.DiskChanges.ItemsSource = $null
        return
    }
    $x = $c.Result
    $Ui.DiskCompareTitle.Text = Get-PcText 'disk.compareTitle' -FormatArgs ([datetime]$x.BeforeTime).ToString('g')
    $Ui.DiskCompareNote.Text = Get-PcText 'disk.compareTotal' -FormatArgs (Format-PcBytes $x.BeforeBytes), (Format-PcBytes $x.AfterBytes), (Format-PcSignedBytes $x.DeltaBytes)
    $rows = @($x.Rows | Select-Object -First 12)
    if ($rows.Count -eq 0) { $Ui.DiskCompareNote.Text += "`n" + (Get-PcText 'disk.compareNone') }
    $Ui.DiskChanges.ItemsSource = @(foreach ($row in $rows) {
            $detail = '{0}  ·  {1} → {2}' -f (Get-PcText "disk.change.$($row.Kind)"), (Format-PcBytes $row.BeforeBytes), (Format-PcBytes $row.AfterBytes)
            New-PcItem @{ Icon = $script:PcDiskIcons.folder; Title = [string]$row.Path; Detail = $detail; Badge = Format-PcSignedBytes $row.DeltaBytes; Level = -1
                LinkText = $(if ($row.Kind -ne 'gone') { Get-PcText 'disk.open' } else { '' }); Selectable = $false; Data = [pscustomobject]@{ Path = [string]$row.Path } }
        })
}

function Invoke-PcFindDuplicates {
    # Read only, in the folder on screen: same size, then the first and last bytes, then everything
    if (-not $script:PcDiskScan) { return }
    $root = $script:PcDiskTrail[-1].Path
    $Ui.DiskDups.ItemsSource = $null
    $work = { param($Sync, $Root) Find-PcDuplicateFiles -Root $Root -Sync $Sync }
    Start-PcJob -Cancellable -Work $work -Arguments @{ Root = $root } -Status (Get-PcText 'disk.dupLooking') -OnDone {
        param($r)
        if ($script:PcPage -ne 'disk') { return }
        Show-PcDuplicates $r[-1]
    }
}

function Show-PcDuplicates($Found) {
    $s = $Found.Summary
    $notes = @()
    if (@($Found.Groups).Count -eq 0) { $notes += Get-PcText 'disk.dupNone' -FormatArgs $Found.Root }
    else { $notes += Get-PcText 'disk.dupSummary' -FormatArgs @($Found.Groups).Count, (Format-PcBytes $s.WastedBytes), $Found.Root }
    if ($s.Cancelled) { $notes += Get-PcText 'disk.dupCancelled' }
    elseif (-not $s.Complete) { $notes += Get-PcText 'disk.dupCapped' }
    if ($s.Cloud -gt 0) { $notes += Get-PcText 'disk.dupCloud' -FormatArgs $s.Cloud }
    if ($s.Skipped -gt 0) { $notes += Get-PcText 'disk.dupSkipped' -FormatArgs $s.Skipped }
    $notes += Get-PcText 'disk.dupNote'
    $Ui.DiskDupNote.Text = $notes -join "`n"
    # The groups that would free the most, each with its copies; "Show" selects a copy in Explorer
    $Ui.DiskDups.ItemsSource = @(foreach ($g in @($Found.Groups) | Select-Object -First 25) {
            $files = @($g.Files)
            New-PcItem @{ Icon = $script:PcDiskIcons.files; Title = Get-PcText 'disk.dupGroup' -FormatArgs $files.Count, (Format-PcBytes $g.Bytes), [IO.Path]::GetFileName($files[0])
                Detail = Get-PcText 'disk.dupWasted' -FormatArgs (Format-PcBytes $g.WastedBytes); Badge = Format-PcBytes $g.WastedBytes; Level = -1; Selectable = $false }
            foreach ($f in $files) {
                New-PcItem @{ Icon = $script:PcDiskIcons.file; Title = [IO.Path]::GetFileName($f); Detail = [IO.Path]::GetDirectoryName($f); Badge = ''; Level = -1
                    LinkText = Get-PcText 'disk.show'; Selectable = $false; Data = [pscustomobject]@{ Path = $f } }
            }
        })
}

function Show-PcDiskPage {
    $Ui.DiskPanel.Visibility = 'Visible'
    Update-PcDiskDrives
    if ($script:PcDiskScan) { Show-PcDiskResult } else { $Ui.DiskResult.Visibility = 'Collapsed'; Set-PcItems @() 'disk.start' }
}

function Invoke-PcScanDisk {
    $root = $script:PcDiskDrive
    if (-not $root) { return }
    $Ui.DiskResult.Visibility = 'Collapsed'
    Set-PcItems @() 'disk.reading'
    # The reading, then the one saved last time (read before this one replaces it), this one saved
    # (administrator only) and what changed between the two
    $work = {
        param($Sync, $Path)
        $scan = @(Invoke-PcDiskScan -Path $Path -Sync $Sync)[-1]
        $before = try { Get-PcDiskSnapshot -Root $Path } catch { $null }
        $saved = $false
        if (-not $scan.Cancelled) { $saved = try { [bool](Save-PcDiskSnapshot -Result $scan) } catch { $false } }
        $compare = if ($before -and -not $scan.Cancelled) { try { Compare-PcDiskSnapshot -Before $before -After $scan } catch { $null } }
        [pscustomobject]@{ Scan = $scan; Compare = $compare; Saved = $saved }
    }
    Start-PcJob -Cancellable -Work $work -Arguments @{ Path = $root } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        $res = $r[-1]
        $script:PcDiskScan = $res.Scan
        $script:PcDiskCompare = if ($res.Compare) { @{ Result = $res.Compare } }
            elseif ($res.Saved) { @{ Note = Get-PcText 'disk.compareFirst' } }
            elseif (-not $script:PcIsAdmin -and -not $res.Scan.Cancelled) { @{ Note = Get-PcText 'disk.compareNeedsAdmin' } }
            else { $null }
        $script:PcDiskTrail = @($script:PcDiskScan.Root)
        if ($script:PcPage -eq 'disk') { Show-PcDiskResult }
    }
}

function New-PcDiskRow([string]$Icon, [string]$Title, [string]$Detail, [int64]$Bytes, [double]$Level, [string]$LinkText, [bool]$Drill, $Data) {
    New-PcItem @{ Icon = $Icon; Title = $Title; Detail = $Detail; Badge = Format-PcBytes $Bytes; Level = $Level; LinkText = $LinkText; Selectable = $Drill; Data = $Data }
}

function Show-PcDiskResult {
    $scan = $script:PcDiskScan
    Set-PcItems @() 'disk.start'
    $Ui.EmptyText.Visibility = 'Collapsed'
    $Ui.DiskResult.Visibility = 'Visible'
    $Ui.DiskTypesTitle.Text = Get-PcText 'disk.typesTitle'
    $Ui.DiskTypes.ItemsSource = @(foreach ($c in @(ConvertTo-PcCategoryRows -Result $scan)) {
            New-PcDiskRow $script:PcDiskIcons[$c.Id] $c.Label (Get-PcText 'disk.filesShare' -FormatArgs $c.Files, ([Math]::Round($c.Percent))) $c.Bytes $c.Percent '' $false $c
        })
    $Ui.DiskFilesTitle.Text = Get-PcText 'disk.filesTitle'
    $Ui.DiskFiles.ItemsSource = @(foreach ($f in @($scan.TopFiles) | Select-Object -First 15) {
            New-PcDiskRow $script:PcDiskIcons.file $f.Name ([IO.Path]::GetDirectoryName($f.Path)) $f.Bytes -1 (Get-PcText 'disk.show') $false $f
        })
    $Ui.DiskSummaryTitle.Text = Get-PcText 'disk.summaryTitle'
    $fact = { param($Key, $Value) New-PcItem @{ Title = Get-PcText "disk.row.$Key"; Detail = [string]$Value } }
    $Ui.DiskSummary.ItemsSource = @(
        & $fact 'path' $scan.Root.Path
        & $fact 'size' (Format-PcBytes $scan.Root.Bytes)
        & $fact 'files' ('{0:N0}' -f $scan.Files)
        & $fact 'folders' ('{0:N0}' -f $scan.Folders)
        & $fact 'time' (Get-PcText 'disk.seconds' -FormatArgs ([Math]::Round($scan.Seconds, 1)))
        # Files that live in OneDrive and only show here: they take no space on this drive
        if ($scan.CloudBytes -gt 0) { & $fact 'cloud' (Format-PcBytes $scan.CloudBytes) }
        if ($scan.Denied -gt 0) { & $fact 'denied' ('{0:N0}' -f $scan.Denied) }
    )
    $notes = @()
    if ($scan.Cancelled) { $notes += Get-PcText 'disk.cancelled' }
    if ($scan.Denied -gt 0 -and -not $script:PcIsAdmin) { $notes += Get-PcText 'disk.deniedNote' }
    $notes += Get-PcText 'disk.note'
    $Ui.DiskSummaryNote.Text = $notes -join "`n"
    $Ui.DiskOpenHere.Content = Get-PcText 'disk.openHere'
    Show-PcDiskCompare
    $Ui.DiskDupTitle.Text = Get-PcText 'disk.dupTitle'
    $Ui.DiskFindDups.Content = Get-PcText 'disk.dupButton'
    $Ui.DiskDupNote.Text = Get-PcText 'disk.dupNote'
    $Ui.DiskDups.ItemsSource = $null
    Show-PcDiskFolder
}

function Show-PcDiskFolder {
    $node = $script:PcDiskTrail[-1]
    $Ui.DiskWhere.Text = $node.Path
    $Ui.DiskWhereNote.Text = Get-PcText 'disk.whereNote' -FormatArgs (Format-PcBytes $node.Bytes), ('{0:N0}' -f $node.Files), ('{0:N0}' -f $node.Folders)
    $Ui.DiskUp.IsEnabled = $script:PcDiskTrail.Count -gt 1
    $Ui.DiskUp.Visibility = if ($script:PcDiskTrail.Count -gt 1) { 'Visible' } else { 'Collapsed' }
    $Ui.DiskFolders.ItemsSource = @(foreach ($row in @(ConvertTo-PcFolderRows -Node $node)) {
            $detail = Get-PcText 'disk.rowNote' -FormatArgs ([Math]::Round($row.Percent)), ('{0:N0}' -f $row.Files)
            if ($row.Denied) { $detail = Get-PcText 'disk.denied' }
            $drill = $row.Kind -eq 'folder' -and -not $row.Denied -and $row.Folders + $row.Files -gt 0
            $link = if ($row.Kind -eq 'others') { '' } else { Get-PcText 'disk.open' }
            New-PcDiskRow $script:PcDiskIcons[$row.Kind] $row.Name $detail $row.Bytes $row.Percent $link $drill $row
        })
    Start-PcFadeIn $Ui.DiskFolders -Milliseconds 180
    Show-PcDiskMap
}

function Open-PcDiskPath([string]$Path, [switch]$Select) {
    try { Open-PcInExplorer -Path $Path -Select:$Select } catch { Show-PcMessage (Get-PcText 'msg.error' -FormatArgs $_.Exception.Message) 'Error' }
}

function Invoke-PcDiskRowClick($Source) {
    # A row of the folder list: the row itself opens the folder in the page, "Open" in Explorer
    $item = $Source.DataContext
    if (-not $item -or -not $item.Data) { return }
    $row = $item.Data
    if ($Source.Tag -eq 'open') {
        $path = if ($row.Kind -eq 'files') { $script:PcDiskTrail[-1].Path } else { $row.Path }
        Open-PcDiskPath $path
        return
    }
    if (-not $item.Selectable) { return }
    if ($row.Node) { $script:PcDiskTrail += $row.Node; Show-PcDiskFolder }
}

# --- Health (src\Modules\Health.ps1) -------------------------------------------------------------

function Invoke-PcLoadHealth {
    # Reads only: what Windows already keeps (battery, drives, stability, boot times)
    Start-PcJob -Work { param($Sync) Get-PcHealthFacts } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        if ($script:PcPage -ne 'health') { return }
        $facts = $r[-1]
        $now = Get-Date
        $charts = @(ConvertTo-PcHealthCharts -Facts $facts -Now $now)
        $Ui.HealthCharts.ItemsSource = @(foreach ($c in $charts) {
                $points = @($c.Points)
                $max = if ($c.Max -gt 0) { [double]$c.Max } else { 1 }
                $bars = @(foreach ($p in $points) {
                        # 104 of the chart's 110 pixels; a tiny value still shows as a sliver
                        New-PcItem @{ Level = [Math]::Max(3, [Math]::Min(104, 104 * [double]$p.Value / $max)); Detail = [string]$p.Tip; BadgeKind = [string]$p.Kind }
                    })
                New-PcItem @{ Title = $c.Title; Detail = $c.Note; Meta = $c.Unit; Data = $bars
                    Badge = $(if ($points) { [string]$points[0].Label } else { '' }); Tag = $(if ($points.Count -gt 1) { [string]$points[-1].Label } else { '' }) }
            })
        $Ui.HealthCharts.Visibility = if ($charts.Count -gt 0) { 'Visible' } else { 'Collapsed' }
        if ($charts.Count -gt 0) { Start-PcFadeIn $Ui.HealthCharts }
        # Two drives of the same model have the same title: the position keeps the ids apart
        $cards = @(ConvertTo-PcHealthCards -Facts $facts -Now $now)
        Set-PcItems @(for ($i = 0; $i -lt $cards.Count; $i++) {
                $c = $cards[$i]
                New-PcItem @{ Id = '{0}|{1}' -f $i, $c.Title; Title = $c.Title; Detail = $c.Detail; Badge = $c.Badge; BadgeKind = $c.BadgeKind; Tag = $c.Section; Selectable = $false }
            })
    }
}

# --- Game mode (src\Modules\GameMode.ps1) ---------------------------------------------------------

$script:PcGameModeState = $null    # what the last read found (on, in this window or another)
$script:PcGameModeNames = @{}      # power plan names, for the messages

function Update-PcGameChip {
    $Ui.GameChip.Visibility = if ($script:PcGameModeState) { 'Visible' } else { 'Collapsed' }
}

function Invoke-PcLoadGameMode {
    $work = { param($Sync) [pscustomobject]@{ State = Get-PcGameModeState; Options = Get-PcGameModeOptions; Names = Get-PcPowerSchemeNames } }
    Start-PcJob -Work $work -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        $d = $r[-1]
        $script:PcGameModeNames = $d.Names
        $state = $d.State
        $script:PcGameModeState = if ($state -and -not $state.Invalid) { $state } else { $null }
        Update-PcGameChip
        if ($script:PcPage -ne 'gamemode') { return }
        $on = [bool]$script:PcGameModeState
        $o = $d.Options
        $planName = { param($g) if ($g) { Format-PcPowerPlan $g $script:PcGameModeNames } else { '' } }
        # Its state in big, and what is on now line by line
        $Ui.GameHero.Visibility = 'Visible'
        $Ui.GameHeroTitle.Text = Get-PcText $(if ($on) { 'gamemode.hero.on' } else { 'gamemode.hero.off' })
        $Ui.GameHeroDot.SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, $(if ($on) { 'Good' } else { 'Faint' }))
        $Ui.GameHeroGlow.Opacity = if ($on) { 1 } else { 0.4 }
        if ($on) {
            $lines = @(Get-PcText 'gamemode.state.on' -FormatArgs $state.Started.ToString('t'))
            if ($state.Plan) { $lines += Get-PcText 'gamemode.state.plan' -FormatArgs (& $planName $state.Plan), (& $planName $state.PreviousPlan) }
            if (@($state.Services).Count -gt 0) { $lines += Get-PcText 'gamemode.state.indexing' }
            if (-not (Test-PcGameModeOwnedHere $state) -and (Test-PcGameModeOwnerAlive $state)) { $lines += Get-PcText 'gamemode.state.otherWindow' }
            $Ui.GameHeroText.Text = $lines -join "`n"
        } else {
            $Ui.GameHeroText.Text = Get-PcText 'gamemode.hero.offText'
        }
        Start-PcFadeIn $Ui.GameHero
        $section = Get-PcText 'gamemode.section.system'
        # Nothing to switch when the plan in use is already one made for performance
        $planOk = $o.Plan -and -not $o.PlanIsFast
        $planDetail = if ($planOk) { Get-PcText 'gamemode.opt.plan.detail' -FormatArgs (& $planName $o.CurrentPlan) }
            elseif ($o.Plan) { Get-PcText 'gamemode.opt.plan.already' -FormatArgs (& $planName $o.CurrentPlan) }
            else { Get-PcText 'gamemode.opt.plan.none' }
        $items = @(
            # The plan comes ticked: it is the heart of game mode and always put back
            New-PcItem @{ Id = 'plan'; Title = Get-PcText 'gamemode.opt.plan.title'; Detail = $planDetail; Tag = $section
                Selectable = $planOk; IsSelected = $planOk -and -not $on; IsEnabled = -not $on; Data = $o.Plan }
            New-PcItem @{ Id = 'indexing'; Title = Get-PcText 'gamemode.opt.indexing.title'; Tag = $section
                Detail = $(if ($o.Indexing -eq $true) { Get-PcText 'gamemode.opt.indexing.detail' } else { Get-PcText 'gamemode.opt.indexing.off' })
                Selectable = $o.Indexing -eq $true; IsEnabled = -not $on }
        )
        if (-not $on) {
            # Apps come unticked: closing one is the user's call
            $items += @(foreach ($g in @($o.Apps)) {
                    New-PcItem @{ Id = 'app'; Title = $g.DisplayName; Detail = Get-PcText 'gamemode.opt.app.detail'; Badge = Format-PcBytes $g.Bytes
                        Tag = Get-PcText 'gamemode.section.apps'; Data = @($g.WindowKeys) }
                })
        }
        Set-PcItems $items
    }
}

function Invoke-PcStartGameMode {
    $items = @($Ui.Items.ItemsSource)
    $plan = @($items | Where-Object { $_.Id -eq 'plan' -and $_.IsSelected -and $_.Selectable }) | Select-Object -First 1
    $index = [bool]@($items | Where-Object { $_.Id -eq 'indexing' -and $_.IsSelected -and $_.Selectable }).Count
    $apps = @($items | Where-Object { $_.Id -eq 'app' -and $_.IsSelected })
    if (-not $plan -and -not $index -and $apps.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    $todo = @()
    if ($plan) { $todo += Get-PcText 'gamemode.do.plan' -FormatArgs (Format-PcPowerPlan $plan.Data $script:PcGameModeNames) }
    if ($index) { $todo += Get-PcText 'gamemode.do.indexing' }
    if ($apps.Count -gt 0) { $todo += Get-PcText 'gamemode.do.apps' -FormatArgs $apps.Count }
    if (-not (Confirm-PcAction (Get-PcText 'gamemode.confirm' -FormatArgs ($todo -join "`n")))) { return }
    $keys = @(foreach ($a in $apps) { @($a.Data) | ForEach-Object { [string]$_ } })
    $work = { param($Sync, $Power, $Pause, $Keys) Start-PcGameMode -Power $Power -PauseIndexing $Pause -CloseKeys $Keys -Sync $Sync }
    Start-PcJob -Work $work -Arguments @{ Power = [bool]$plan; Pause = $index; Keys = $keys } -Status (Get-PcText 'status.gameModeOn') -OnDone {
        param($r)
        $res = $r[-1]
        # The first line says what really happened: on, or truly nothing; apps closed and failures
        # follow on their own lines
        $lines = @()
        if ($res.Changed) { $lines += Get-PcText 'gamemode.started' }
        elseif ($res.AppsAsked -eq 0 -and @($res.Failed).Count -eq 0) { $lines += Get-PcText 'gamemode.nothing' }
        if (@($res.Failed) -contains 'plan') { $lines += Get-PcText 'gamemode.failed.plan' }
        if (@($res.Failed | Where-Object { $_ -ne 'plan' -and $_ -ne 'apps' }).Count -gt 0) { $lines += Get-PcText 'gamemode.failed.service' }
        if ($res.Closed -gt 0) { $lines += Get-PcText 'gamemode.closed' -FormatArgs $res.Closed }
        # Apps ticked but none asked to close: they closed meanwhile, or could not be reached
        elseif ($res.AppsAsked -gt 0) { $lines += Get-PcText 'gamemode.noAppsClosed' }
        Show-PcMessage ($lines -join "`n`n")
        Invoke-PcLoadGameMode
    }
}

function Invoke-PcStopGameMode {
    Start-PcJob -Work { param($Sync) Stop-PcGameMode } -Status (Get-PcText 'status.gameModeOff') -OnDone {
        param($r)
        $script:PcGameModeState = $null
        Update-PcGameChip
        Show-PcMessage (Get-PcGameModeReportText $r[-1] $script:PcGameModeNames)
        if ($script:PcPage -eq 'gamemode') { Invoke-PcLoadGameMode }
    }
}

function Invoke-PcGameModeRecovery {
    # At start: game mode left on by a PitCrew that is gone (a crash, a restart) is put back now
    $state = $null
    try { $state = Get-PcGameModeState }
    catch { Show-PcMessage (Get-PcText 'msg.error' -FormatArgs $_.Exception.Message) 'Warning'; return }
    if (-not $state) { return }
    if (-not $state.Invalid -and (Test-PcGameModeOwnerAlive $state)) { $script:PcGameModeState = $state; Update-PcGameChip; return }
    if (-not $script:PcIsAdmin) { Show-PcMessage (Get-PcText 'gamemode.recoverNeedsAdmin') 'Warning'; return }
    Start-PcJob -Work { param($Sync) [pscustomobject]@{ Report = Stop-PcGameMode; Names = Get-PcPowerSchemeNames } } -Status (Get-PcText 'status.gameModeOff') -OnDone {
        param($r)
        $d = $r[-1]
        Show-PcMessage (Get-PcText 'gamemode.recovered' -FormatArgs (Get-PcGameModeReportText $d.Report $d.Names))
    }
}

function Stop-PcGameModeHere([switch]$Quiet) {
    # Puts back what this window turned on, read from the file (never from memory). -Quiet at the
    # end of the Windows session: there is no time or screen left for a message.
    $state = $null
    try { $state = Get-PcGameModeState } catch { Write-PcLog "Game mode state not read on close: $($_.Exception.Message)" 'Error' }
    if (-not (Test-PcGameModeOwnedHere $state)) { return }
    try {
        # At the end of the session a part that fails keeps the file, for the next start to finish
        $report = Stop-PcGameMode -KeepOnFailure:$Quiet -NoWait:$Quiet
        $script:PcGameModeState = $null
        Update-PcGameChip
        if (-not $Quiet) { Show-PcMessage (Get-PcGameModeReportText $report (Get-PcPowerSchemeNames)) }
    } catch {
        Write-PcLog "Game mode not put back: $($_.Exception.Message)" 'Error'
        if (-not $Quiet) { Show-PcMessage (Get-PcText 'msg.error' -FormatArgs $_.Exception.Message) 'Warning' }
    }
}

function Register-PcSessionEndHook($Window) {
    # Shutting down or signing out never raises the window's Closing: Windows sends WM_ENDSESSION
    # (0x16) instead. With Fast Startup a stopped service would even outlive the "shut down", so
    # game mode is put back there too.
    $handle = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
    $source = [System.Windows.Interop.HwndSource]::FromHwnd($handle)
    if (-not $source) { return }
    $script:PcSessionHook = [System.Windows.Interop.HwndSourceHook] {
        param($hwnd, $msg, $wParam, $lParam, [ref]$handled)
        if ($msg -eq 0x16 -and $wParam -ne [IntPtr]::Zero) { Stop-PcGameModeHere -Quiet }
        return [IntPtr]::Zero
    }
    $source.AddHook($script:PcSessionHook)
}

# --- Remove programs and quarantine (src\Modules\Programs.ps1) -----------------------------------

$script:PcLeftoverMode = $false    # the programs page lists what removed programs left behind

function Get-PcResultText([string]$Prefix, [string]$Result) {
    # A known result in words; anything else as it came (never a raw key on screen)
    $text = Get-PcText "$Prefix.$Result"
    if ($text -eq "$Prefix.$Result") { return $Result }
    return $text
}

function ConvertTo-PcProgramCard($Program) {
    $parts = @($Program.Publisher,
        $(if ($Program.Version) { Get-PcText 'programs.version' -FormatArgs $Program.Version }),
        $(if ($Program.InstallDate) { Get-PcText 'programs.installedOn' -FormatArgs ([datetime]$Program.InstallDate).ToString('d') }))
    $here = $Program.Launch -eq 'elevated'
    @{
        Id = [string]$Program.Id; Title = [string]$Program.Name; Data = $Program; State = [string]$Program.Launch
        Detail = (@($parts | Where-Object { $_ }) -join '  ·  ')
        Badge = $(if ($Program.SizeBytes) { Format-PcBytes $Program.SizeBytes } else { '' })
        # Runtimes other programs need: removable, but worth a second look
        Tag = $(if ($Program.Shared) { Get-PcText 'programs.sharedTag' } else { '' }); TagKind = $(if ($Program.Shared) { 'warn' } else { 'neutral' })
        # A command line a standard user could have written never runs as administrator: those go
        # through Settings > Apps instead (src\Modules\Programs.ps1)
        Meta = $(if ($here) { '' } else { Get-PcResultText 'programs.launch' $Program.LaunchWhy })
        Selectable = $here
    }
}

function Invoke-PcLoadPrograms {
    # Reads only: the uninstall entries in the registry
    $script:PcLeftoverMode = $false
    Start-PcJob -Work { param($Sync) @(Get-PcInstalledPrograms) } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        if ($script:PcPage -ne 'programs') { return }
        Update-PcStatusFilter 'programs'
        $Ui.FilterBar.Visibility = 'Visible'
        Set-PcPageInfo ''
        Set-PcItems @(foreach ($p in @($r | Where-Object { $_ })) { New-PcItem (ConvertTo-PcProgramCard $p) }) 'programs.empty'
    }
}

function Invoke-PcUninstallPrograms {
    $selected = @(Get-PcSelectedItems)
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    $names = (@($selected | ForEach-Object { [string][char]0x2022 + ' ' + $_.Title }) -join "`n")
    if (-not (Confirm-PcAction (Get-PcText 'programs.confirm' -FormatArgs $selected.Count, $names))) { return }
    # One program at a time, each with its own uninstaller on screen; the list is read again before
    # each one, so a program removed meanwhile (or changed) is never launched from an old entry
    $work = {
        param($Sync, $Ids)
        $results = @()
        $leftovers = @()
        foreach ($id in $Ids) {
            if ($Sync.Cancel) { break }
            $program = @(Get-PcInstalledPrograms) | Where-Object { $_.Id -eq $id } | Select-Object -First 1
            if (-not $program) { continue }
            $r = Invoke-PcUninstall -Program $program -Sync $Sync
            $results += $r
            # Only once the program's entry is really gone (a restart may still be pending for it)
            if ($r.KeyGone -and $r.Snapshot) {
                foreach ($l in @(Find-PcLeftovers -Snapshot $r.Snapshot -Installed @(Get-PcInstalledPrograms))) {
                    if ($l) { $leftovers += ($l | Add-Member -NotePropertyName Program -NotePropertyValue $program.Name -PassThru -Force) }
                }
            }
        }
        [pscustomobject]@{ Results = $results; Leftovers = $leftovers }
    }
    Start-PcJob -Cancellable -Work $work -Arguments @{ Ids = @($selected | ForEach-Object { [string]$_.Id }) } -Status (Get-PcText 'status.uninstalling') -OnDone {
        param($r)
        $d = $r[-1]
        $results = @($d.Results | Where-Object { $_ })
        $left = @($d.Leftovers | Where-Object { $_ })
        $ok = @($results | Where-Object { @('removed', 'restartToFinish') -contains $_.Result }).Count
        $lines = @(Get-PcText 'programs.done' -FormatArgs $ok, $results.Count)
        $lines += @($results | ForEach-Object { '{0}: {1}' -f $_.Name, (Get-PcResultText 'programs.result' $_.Result) })
        $lines += ''
        $lines += $(if ($left.Count -gt 0) { Get-PcText 'programs.leftoversFound' -FormatArgs $left.Count } else { Get-PcText 'programs.noLeftovers' })
        Show-PcMessage ($lines -join "`n")
        if ($script:PcPage -ne 'programs') { return }
        if ($left.Count -gt 0) { Show-PcLeftovers $left } else { Invoke-PcLoadPrograms }
    }
}

function Show-PcLeftovers([object[]]$Leftovers) {
    # What the removed programs left behind. Only what is almost surely theirs comes ticked; it
    # all goes to the quarantine, where it can be restored.
    $script:PcLeftoverMode = $true
    $Ui.FilterBar.Visibility = 'Collapsed'
    Set-PcPageInfo (Get-PcText 'programs.leftoversFound' -FormatArgs $Leftovers.Count)
    Set-PcItems @(foreach ($l in $Leftovers) {
            # A reason whose values are missing still shows, unformatted, rather than stopping the page
            $reason = if ($l.ReasonKey) { try { Get-PcText $l.ReasonKey -FormatArgs @($l.ReasonArgs) } catch { Get-PcText $l.ReasonKey } } else { '' }
            $meta = @((Get-PcResultText 'programs.kind' $l.Kind), $(if ($l.WhyNotKey) { Get-PcText $l.WhyNotKey })) | Where-Object { $_ }
            New-PcItem @{
                Id = [string]$l.Id; Title = [string]$l.Path; Data = $l
                Detail = (@($l.Program, $reason) | Where-Object { $_ }) -join '  ·  '
                Badge = $(if ($null -ne $l.Bytes) { Format-PcBytes ([int64]$l.Bytes) } else { '' })
                Tag = Get-PcResultText 'programs.leftover' $l.Confidence; TagKind = $(if ($l.Confidence -eq 'high') { 'neutral' } else { 'warn' })
                Meta = $meta -join '  ·  '
                Selectable = [bool]$l.Quarantinable; IsSelected = [bool]$l.Quarantinable -and $l.Confidence -eq 'high'
            }
        }) 'programs.noLeftovers'
}

function Invoke-PcQuarantineLeftovers {
    $selected = @(Get-PcSelectedItems)
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    if (-not (Confirm-PcAction (Get-PcText 'programs.confirmQuarantine' -FormatArgs $selected.Count))) { return }
    $work = {
        param($Sync, $Items)
        @(foreach ($group in @($Items | Group-Object Program)) { Move-PcToQuarantine -Items @($group.Group) -Program $group.Name })
    }
    Start-PcJob -Work $work -Arguments @{ Items = @($selected | ForEach-Object { $_.Data }) } -Status (Get-PcText 'status.quarantining') -OnDone {
        param($r)
        $results = @($r | Where-Object { $_ })
        # "partial": a registry key that could only be partly removed; its full copy is kept
        $partial = @($results | Where-Object { $_.Result -eq 'partial' }).Count
        $moved = @($results | Where-Object { $_.Result -eq 'moved' }).Count + $partial
        $lines = @(Get-PcText 'programs.quarantined' -FormatArgs $moved, ($results.Count - $moved))
        if ($partial -gt 0) { $lines += Get-PcText 'programs.quarantinedPartial' -FormatArgs $partial }
        Show-PcMessage ($lines -join "`n`n")
        if ($script:PcPage -eq 'programs') { Invoke-PcLoadPrograms }
    }
}

function Invoke-PcOpenAppsSettings {
    try { Open-PcAppsSettings } catch { Show-PcMessage (Get-PcText 'msg.error' -FormatArgs $_.Exception.Message) 'Error' }
}

function Invoke-PcLoadQuarantine {
    # Reads only the list of what is kept
    Start-PcJob -Work { param($Sync) @(Get-PcQuarantine) } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        if ($script:PcPage -ne 'quarantine') { return }
        $entries = @($r | Where-Object { $_ })
        $total = [int64](@($entries | ForEach-Object { [int64]$_.Bytes }) | Measure-Object -Sum).Sum
        Set-PcPageInfo $(if ($entries.Count -gt 0) { Get-PcText 'quarantine.summary' -FormatArgs $entries.Count, (Format-PcBytes $total) } else { '' })
        Set-PcItems @(foreach ($e in $entries) {
                New-PcItem @{
                    Id = [string]$e.Id; Title = [string]$e.OriginalPath; Data = $e
                    Detail = (@($e.Program, (Get-PcResultText 'programs.kind' $e.Kind), $(if ($e.Date) { ([datetime]$e.Date).ToString('g') })) | Where-Object { $_ }) -join '  ·  '
                    Badge = $(if ($e.Bytes) { Format-PcBytes ([int64]$e.Bytes) } else { '' })
                    Tag = $(if ($e.Missing) { Get-PcText 'quarantine.missing' } elseif ($e.Partial) { Get-PcText 'quarantine.partial' } else { '' })
                    TagKind = $(if ($e.Missing) { 'bad' } else { 'warn' })
                }
            }) 'quarantine.empty'
    }
}

function Invoke-PcQuarantineAction([string]$What) {
    # Restore (back where it was) or delete for good; the results are shown item by item
    $selected = @(Get-PcSelectedItems)
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    $restore = $What -eq 'restore'
    $question = Get-PcText $(if ($restore) { 'quarantine.confirmRestore' } else { 'quarantine.confirmDelete' }) -FormatArgs $selected.Count
    if (-not (Confirm-PcAction $question)) { return }
    $work = {
        param($Sync, $Ids, $Restore)
        if ($Restore) { @(Restore-PcQuarantine -Ids $Ids) } else { @(Remove-PcQuarantine -Ids $Ids) }
    }
    Start-PcJob -Work $work -Arguments @{ Ids = @($selected | ForEach-Object { [string]$_.Id }); Restore = $restore } -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        $lines = @(foreach ($x in @($r | Where-Object { $_ })) {
                $name = @($Ui.Items.ItemsSource | Where-Object { $_.Id -eq $x.Id } | ForEach-Object Title) | Select-Object -First 1
                '{0}: {1}' -f $(if ($name) { $name } else { $x.Id }), (Get-PcResultText 'quarantine.result' $x.Result)
            })
        Show-PcMessage ($lines -join "`n")
        if ($script:PcPage -eq 'quarantine') { Invoke-PcLoadQuarantine }
    }
}

# --- Live monitor (src\Modules\Monitor.ps1) --------------------------------------------------------

$script:PcMonitorLast = $null    # the previous sample: rates are the difference between two
$script:PcMonitorOn = $false

function Start-PcMonitorHere {
    if ($script:PcMonitorOn) { return }
    try { Start-PcMonitor } catch { Write-PcLog "Monitor not started: $($_.Exception.Message)" 'Warn' }
    $script:PcMonitorOn = $true
    $script:PcMonitorLast = $null
}

function Stop-PcMonitorHere {
    # Leaving the page, minimizing or closing: nothing keeps reading in the background
    if (-not $script:PcMonitorOn) { return }
    try { Stop-PcMonitor } catch { Write-PcLog "Monitor not stopped: $($_.Exception.Message)" 'Warn' }
    $script:PcMonitorOn = $false
    $script:PcMonitorLast = $null
}

function Set-PcMonitorColumns($Grid, [object[]]$Cards, [bool]$Wide) {
    for ($i = 0; $i -lt $Cards.Count; $i++) {
        [System.Windows.Controls.Grid]::SetColumn($Cards[$i], $(if ($Wide) { $i } else { 0 }))
        [System.Windows.Controls.Grid]::SetRow($Cards[$i], $(if ($Wide) { 0 } else { $i }))
        $Grid.ColumnDefinitions[$i].Width = New-Object System.Windows.GridLength ($(if ($Wide -or $i -eq 0) { 1 } else { 0 })), ([System.Windows.GridUnitType]::Star)
    }
}

function Show-PcMonitorPage {
    $Ui.MonitorPanel.Visibility = 'Visible'
    $Ui.MonCpuTitle.Text = Get-PcText 'monitor.cpu'
    $Ui.MonMemTitle.Text = Get-PcText 'monitor.memory'
    $Ui.MonGpuTitle.Text = Get-PcText 'monitor.gpu'
    $Ui.MonNetTitle.Text = Get-PcText 'monitor.network'
    $Ui.MonDiskTitle.Text = Get-PcText 'monitor.disks'
    $Ui.MonProcTitle.Text = Get-PcText 'monitor.processes'
    $Ui.MonProcNote.Text = Get-PcText 'monitor.processesNote'
    $Ui.MonProcHeadName.Text = Get-PcText 'monitor.process'
    $Ui.MonProcHeadPid.Text = Get-PcText 'monitor.pid'
    $Ui.MonProcHeadCpu.Text = Get-PcText 'monitor.processCpu'
    $Ui.MonProcHeadMem.Text = Get-PcText 'monitor.processMemory'
    $Ui.MonNote.Text = Get-PcText 'monitor.note'
    foreach ($v in $Ui.MonCpuValue, $Ui.MonMemValue, $Ui.MonGpuValue) { $v.Text = '' }
    $Ui.MonCores.ItemsSource = $null
    Start-PcMonitorHere
    Update-PcMonitor
}

function Set-PcMonitorRows($Control, [object[]]$Rows) {
    # Rows are kept between ticks when the list is the same, so bars move instead of blinking
    $current = @($Control.ItemsSource)
    if ($current.Count -eq $Rows.Count -and $current.Count -gt 0 -and $current[0] -is [PitCrew.ListItem] -and
        (@($current | ForEach-Object Id) -join '|') -eq (@($Rows | ForEach-Object { $_.Id }) -join '|')) {
        for ($i = 0; $i -lt $Rows.Count; $i++) { foreach ($k in $Rows[$i].Keys) { if ($k -ne 'Id') { $current[$i].$k = $Rows[$i][$k] } } }
        return
    }
    $Control.ItemsSource = @(foreach ($r in $Rows) { New-PcItem $r })
}

function Get-PcMonitorPercentText($Percent) {
    if ($null -eq $Percent) { return Get-PcText 'monitor.waiting' }
    Get-PcText 'monitor.percent' -FormatArgs $Percent
}

function Update-PcMonitor {
    # One tick: a sample, the view against the previous one, and every card filled from it
    $sample = try { Get-PcMonitorSample } catch { $null }
    if (-not $sample) { return }
    $view = try { ConvertTo-PcMonitorView $script:PcMonitorLast $sample } catch { Write-PcLog "Monitor view: $($_.Exception.Message)" 'Warn'; $null }
    $script:PcMonitorLast = $sample
    if (-not $view) { return }
    $unavailable = Get-PcText 'monitor.unavailable'

    # Processor, and each logical processor
    $cpu = $view.Cpu
    $Ui.MonCpuValue.Text = if ($cpu) { Get-PcMonitorPercentText $cpu.Percent } else { Get-PcText 'monitor.waiting' }
    $Ui.MonCpuBar.Value = if ($cpu) { $cpu.Percent } else { 0 }
    if ($cpu) {
        $Ui.MonCoresTitle.Text = Get-PcText 'monitor.cores' -FormatArgs $cpu.Count
        $i = 0
        Set-PcMonitorRows $Ui.MonCores @(foreach ($c in @($cpu.Cores)) { $i++; @{ Id = "$i"; Badge = "$i"; Level = [double]$c; Detail = Get-PcMonitorPercentText $c } })
    }
    $sys = $view.System
    $Ui.MonSystem.Text = if ($sys) { (Get-PcText 'monitor.counts' -FormatArgs $sys.Processes, $sys.Threads, $sys.Handles) + "`n" + (Format-PcMonitorUptime $sys.UptimeSeconds) } else { '' }

    # Memory
    $m = $view.Memory
    if ($m) {
        $Ui.MonMemValue.Text = Get-PcMonitorPercentText $m.Percent
        $Ui.MonMemBar.Value = $m.Percent
        $Ui.MonMemText.Text = Get-PcText 'monitor.memoryUsed' -FormatArgs (Format-PcBytes $m.UsedBytes), (Format-PcBytes $m.TotalBytes)
        $Ui.MonMemCommit.Text = Get-PcText 'monitor.committed' -FormatArgs (Format-PcBytes $m.CommittedBytes), (Format-PcBytes $m.CommitLimitBytes)
    } else { $Ui.MonMemValue.Text = ''; $Ui.MonMemText.Text = $unavailable; $Ui.MonMemCommit.Text = '' }

    # Graphics card: the first one with a name (a PC with two shows the busiest)
    $gpus = @($view.Gpu | Where-Object { $_ })
    if ($gpus.Count -eq 0) {
        $Ui.MonGpuValue.Text = ''
        $Ui.MonGpuBar.Value = 0
        $Ui.MonGpuName.Text = Get-PcText 'monitor.gpuNone'
        $Ui.MonEngines.ItemsSource = $null
        $Ui.MonGpuMem.Text = ''
    } else {
        $g = @($gpus | Sort-Object { if ($null -ne $_.Percent) { $_.Percent } else { -1 } } -Descending)[0]
        $Ui.MonGpuValue.Text = Get-PcMonitorPercentText $g.Percent
        $Ui.MonGpuBar.Value = if ($null -ne $g.Percent) { $g.Percent } else { 0 }
        $Ui.MonGpuName.Text = (@($g.Name, $(if ($null -ne $g.TemperatureC) { Get-PcText 'monitor.gpuTemperature' -FormatArgs $g.TemperatureC })) | Where-Object { $_ }) -join '  ·  '
        Set-PcMonitorRows $Ui.MonEngines @(foreach ($e in @($g.Engines)) {
                @{ Id = [string]$e.Type; Title = Get-PcMonitorEngineLabel $e.Type; Badge = Get-PcMonitorPercentText $e.Percent; Level = $(if ($null -ne $e.Percent) { [double]$e.Percent } else { 0.0 }) }
            })
        $mem = if ($g.DedicatedTotalBytes) { Get-PcText 'monitor.gpuMemory' -FormatArgs (Format-PcBytes $g.DedicatedUsedBytes), (Format-PcBytes $g.DedicatedTotalBytes) }
               else { Get-PcText 'monitor.gpuMemoryUsed' -FormatArgs (Format-PcBytes $g.DedicatedUsedBytes) }
        if ($g.SharedUsedBytes) { $mem += "`n" + (Get-PcText 'monitor.gpuShared' -FormatArgs (Format-PcBytes $g.SharedUsedBytes)) }
        $Ui.MonGpuMem.Text = $mem
    }

    # Network: received and sent, per adapter
    $net = @($view.Network | Where-Object { $_ })
    Set-PcMonitorRows $Ui.MonNet @(foreach ($n in $net) {
            @{ Id = [string]$n.Id; Title = [string]$n.Name; Meta = [string]$n.Description
               Detail = '{0} {1}   ·   {2} {3}' -f (Get-PcText 'monitor.received'), (Format-PcMonitorRate $n.ReceivedBytesPerSec), (Get-PcText 'monitor.sent'), (Format-PcMonitorRate $n.SentBytesPerSec) }
        })
    $Ui.MonNetEmpty.Text = if ($null -eq $view.Network) { $unavailable } elseif ($net.Count -eq 0) { Get-PcText 'monitor.networkNone' } else { '' }

    # Disks: read, write and how busy
    Set-PcMonitorRows $Ui.MonDisks @(foreach ($d in @($view.Disks | Where-Object { $_ })) {
            $name = if ($d.Letters) { [string]$d.Letters } else { [string]$d.Number }
            @{ Id = [string]$d.Id; Title = Get-PcText 'monitor.disk' -FormatArgs $name
               Badge = '{0} {1}' -f (Get-PcText 'monitor.active'), (Get-PcMonitorPercentText $d.ActivePercent)
               Level = $(if ($null -ne $d.ActivePercent) { [double]$d.ActivePercent } else { 0.0 })
               Detail = '{0} {1}   ·   {2} {3}' -f (Get-PcText 'monitor.read'), (Format-PcMonitorRate $d.ReadBytesPerSec), (Get-PcText 'monitor.write'), (Format-PcMonitorRate $d.WriteBytesPerSec) }
        })

    # The busiest programs
    $procs = @($view.Processes | Where-Object { $_ })
    $Ui.MonProcs.ItemsSource = @(foreach ($p in $procs) {
            New-PcItem @{ Id = [string]$p.Pid; Title = [string]$p.Name; Meta = [string]$p.Pid; Badge = '{0:N1}%' -f [double]$p.CpuPercent; Detail = Format-PcBytes ([int64]$p.MemoryBytes) }
        })
}

# --- Install apps (src\Modules\Kits.ps1) -----------------------------------------------------------

# One icon per kit (Segoe Fluent Icons / MDL2); a kit not listed here gets the download arrow
$script:PcKitIcons = @{ essentials = [string][char]0xE734; gaming = [string][char]0xE7FC; work = [string][char]0xE821; dev = [string][char]0xE943; creative = [string][char]0xE790 }
$script:PcKitCatalog = $null

function ConvertTo-PcKitCard($App) {
    @{
        Id    = [string]$App.Id
        State = 'Unknown'
        Title = [string]$App.Name
        Detail = [string]$App.Description
        Meta  = '{0}  ·  {1}' -f (Get-PcText "kits.cat.$($App.Category)"), $App.Winget
        # No badge until "Check installed": nothing is known before that
        Badge = ''
        Data  = [pscustomobject]@{ Category = [string]$App.Category; Winget = [string]$App.Winget }
    }
}

function Invoke-PcLoadKits {
    # Only the catalog file is read: nothing goes online until "Check installed" or Install
    try { $script:PcKitCatalog = Get-PcKitCatalog } catch {
        $script:PcKitCatalog = $null
        Set-PcPageInfo (Get-PcText 'msg.error' -FormatArgs $_.Exception.Message)
        return
    }
    $Ui.KitsTitle.Text = Get-PcText 'kits.kitsTitle'
    $Ui.KitTiles.ItemsSource = @(foreach ($k in $script:PcKitCatalog.Kits) {
            $icon = if ($script:PcKitIcons.ContainsKey($k.Id)) { $script:PcKitIcons[$k.Id] } else { [string][char]0xE896 }
            New-PcItem @{ Id = $k.Id; Icon = $icon; Title = $k.Name; Detail = '{0}  ·  {1}' -f $k.Description, (Get-PcText 'kits.kitApps' -FormatArgs @($k.Apps).Count) }
        })
    $Ui.KitsPanel.Visibility = 'Visible'
    Set-PcPageInfo (Get-PcText 'kits.info')
    Set-PcItems @(foreach ($a in $script:PcKitCatalog.Apps) { New-PcItem (ConvertTo-PcKitCard $a) })
}

function Select-PcKit([string]$KitId) {
    # A kit only ticks its apps (added to what is already ticked); installing is still a click away
    $kit = @($script:PcKitCatalog.Kits | Where-Object { $_.Id -eq $KitId }) | Select-Object -First 1
    if (-not $kit) { return }
    $n = 0
    foreach ($item in @($Ui.Items.ItemsSource)) {
        if (@($kit.Apps) -contains $item.Id -and $item.IsEnabled) { $item.IsSelected = $true; $n++ }
    }
    # Ticked apps hidden by a filter would not be counted or installed: show everything
    if ($Ui.StatusFilter.SelectedIndex -ne 0) { $Ui.StatusFilter.SelectedIndex = 0 }
    $Ui.SearchBox.Text = ''
    Update-PcFilter
    $Ui.StatusText.Text = Get-PcText 'kits.kitTicked' -FormatArgs $kit.Name, $n
}

function Set-PcKitCardState($Item, [object]$Installed) {
    $Item.State = if ($Installed) { 'Installed' } else { 'NotInstalled' }
    $Item.Badge = Get-PcText $(if ($Installed) { 'kits.installedBadge' } else { 'kits.notInstalledBadge' })
    $Item.BadgeKind = if ($Installed) { 'good' } else { 'neutral' }
}

function Invoke-PcCheckKits {
    # winget list: may refresh winget's catalog first, so only on this click
    Start-PcJob -Work { param($Sync) Get-PcInstalledWingetIds -Sync $Sync } -Status (Get-PcText 'kits.checking') -OnDone {
        param($r)
        if ($script:PcPage -ne 'kits') { return }
        $res = $r[-1]
        $installed = @{}
        foreach ($id in @($res.Ids)) { if ($id) { $installed[$id.ToLowerInvariant()] = $true } }
        # What winget says is installed: shown, never used to untick or block anything
        foreach ($item in @($Ui.Items.ItemsSource)) { Set-PcKitCardState $item ($installed.ContainsKey($item.Data.Winget.ToLowerInvariant())) }
        $info = @(Get-PcText 'kits.info')
        if (-not $res.Complete) { $info += Get-PcText 'kits.checkIncomplete' }
        Set-PcPageInfo ($info -join "`n`n")
        Update-PcFilter
    }
}

function Get-PcKitResultText($Result) {
    if ($Result.Result -eq 'failed') {
        $code = if ($null -ne $Result.ExitCode) { '0x{0:X8}' -f [int]$Result.ExitCode } elseif ($Result.Error) { $Result.Error } else { '?' }
        return Get-PcText 'kits.result.failed' -FormatArgs $code
    }
    return Get-PcText "kits.result.$($Result.Result)"
}

function Invoke-PcInstallKits {
    $selected = @(Get-PcSelectedItems)
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    if (-not (Confirm-PcAction (Get-PcText 'kits.confirm' -FormatArgs $selected.Count))) { return }
    # Catalog ids only: the module looks each one up again and never passes anything else to winget
    $work = { param($Sync, $Ids) @(Install-PcKitApps -Ids $Ids -Sync $Sync) }
    Start-PcJob -Work $work -Arguments @{ Ids = @($selected | ForEach-Object { [string]$_.Id }) } -Status (Get-PcText 'status.installingApps') -Cancellable -OnDone {
        param($r)
        $results = @($r | Where-Object { $_ })
        # "Already installed" is winget's reading of the uninstall list, so it is counted apart
        $ok = @($results | Where-Object { @('installed', 'restartToFinish', 'restarting') -contains $_.Result }).Count
        $already = @($results | Where-Object Result -eq 'alreadyInstalled').Count
        $lines = @(Get-PcText 'kits.done' -FormatArgs $ok, ($results.Count - $ok - $already))
        if ($already -gt 0) { $lines += Get-PcText 'kits.doneAlready' -FormatArgs $already }
        $lines += @($results | ForEach-Object { '{0}: {1}' -f $_.Name, (Get-PcKitResultText $_) })
        # An installer that opened its app with administrator rights: PitCrew closed it
        foreach ($c in @($results | Where-Object ClosedElevated)) { $lines += Get-PcText 'kits.closedElevated' -FormatArgs $c.Name }
        if ($script:PcPage -eq 'kits') {
            foreach ($item in @($Ui.Items.ItemsSource)) {
                $res = $results | Where-Object { $_.Id -eq $item.Id } | Select-Object -First 1
                if (-not $res) { continue }
                $done = @('installed', 'alreadyInstalled', 'restartToFinish', 'restarting') -contains $res.Result
                if ($done) { Set-PcKitCardState $item $true; $item.IsSelected = $false }
                $item.Tag = if ($done) { '' } else { Get-PcKitResultText $res }
                $item.TagKind = 'warn'
            }
            Update-PcSelectionCount
        }
        Show-PcMessage ($lines -join "`n")
    }
}

# --- Program updates (src\Modules\Updates.ps1) and Windows Update (src\Modules\WindowsUpdate.ps1) ---

function Show-PcUpdatesPage {
    $Ui.FilterBar.Visibility = 'Collapsed'
    # Store apps: the Store updates them itself; this only opens its update page
    $Ui.StoreCard.Visibility = 'Visible'
    $Ui.StoreTitle.Text = Get-PcText 'store.title'
    $Ui.StoreText.Text = Get-PcText 'store.text'
    $Ui.StoreOpen.Content = Get-PcText 'store.button'
    Set-PcItems @() 'updates.searchHint'
}

function Open-PcStoreUpdates {
    # As another account, the Store would open for that account
    if ($script:PcOtherUser) { Show-PcMessage (Get-PcText 'store.otherUser'); return }
    # A fixed address of the Store app, handed to the desktop's shell (as the signed-in user)
    try { Start-Process -FilePath (Join-Path ([Environment]::GetFolderPath('Windows')) 'explorer.exe') -ArgumentList 'ms-windows-store://downloadsandupdates' }
    catch { Show-PcMessage (Get-PcText 'msg.error' -FormatArgs $_.Exception.Message) 'Error' }
}

function ConvertTo-PcUpdateCard($Update) {
    $self = $Update.Id -eq $script:PcWingetSelfId
    @{
        Id        = [string]$Update.Id
        Title     = [string]$Update.Name
        Detail    = Get-PcText 'updates.versions' -FormatArgs $Update.Version, $Update.Available
        Meta      = $(if ($Update.Truncated) { Get-PcText 'updates.truncated' } else { [string]$Update.Id })
        Tag       = $(if ($self) { Get-PcText 'updates.selfLast' } else { '' })
        IsEnabled = -not $Update.Truncated
        Data      = [pscustomobject]@{ Kind = 'program'; Update = $Update }
    }
}

function ConvertTo-PcWuCard($Offer) {
    @{
        Id      = 'wu|' + $Offer.Id
        Title   = [string]$Offer.Title
        # No size: Windows Update reports the largest download, often far more than what it fetches
        Detail  = (@($Offer.Kb, $Offer.Category) | Where-Object { $_ }) -join '  ·  '
        Meta    = Get-PcText 'updates.windowsSource'
        Tag     = $(if ($Offer.Restart) { Get-PcText 'updates.restartNeeded' } else { '' })
        TagKind = 'warn'
        Data    = [pscustomobject]@{ Kind = 'windows'; Offer = $Offer }
    }
}

function Invoke-PcSearchUpdates {
    # Both go online, so only on this click; each is searched on its own, and one that fails
    # leaves the other's list
    $work = {
        param($Sync)
        $programs = $null; $programsError = $null; $windows = @(); $windowsError = $null
        try { $programs = Get-PcProgramUpdates } catch { $programsError = $_.Exception.Message }
        if ($Sync) { $Sync.Status = Get-PcText 'updates.searchingWindows' }
        # Paused in Settings: left as the person set it, not even searched
        $paused = Get-PcWuPausedUntil
        if (-not $paused) { try { $windows = @(Find-PcWindowsUpdates) } catch { $windowsError = $_.Exception.Message } }
        [pscustomobject]@{ Programs = $programs; ProgramsError = $programsError; Windows = $windows; WindowsError = $windowsError; Paused = $paused }
    }
    Start-PcJob -Work $work -Status (Get-PcText 'status.searching') -OnDone {
        param($r)
        if ($script:PcPage -ne 'updates') { return }
        $res = $r[-1]
        $updates = @($res.Programs.Updates | Where-Object { $_ })
        $windows = @($res.Windows | Where-Object { $_ })
        Update-PcStatusFilter 'updates'
        $Ui.SearchBox.Text = ''
        $Ui.FilterBar.Visibility = if ($updates.Count + $windows.Count -gt 0) { 'Visible' } else { 'Collapsed' }
        # Part of winget's list couldn't be read: said so, never taken for "nothing to update"
        $info = @()
        if ($res.ProgramsError) { $info += Get-PcText 'updates.programsFailed' -FormatArgs $res.ProgramsError }
        elseif (-not $res.Programs.Complete) { $info += Get-PcText 'updates.incomplete' }
        if ($res.Paused) { $info += Get-PcText 'updates.windowsPaused' -FormatArgs ([datetime]$res.Paused).ToString('d') }
        elseif ($res.WindowsError) { $info += Get-PcText 'updates.windowsFailed' -FormatArgs $res.WindowsError }
        elseif ($windows.Count -eq 0) { $info += Get-PcText 'updates.windowsNone' }
        Set-PcPageInfo ($info -join "`n")
        # Nothing comes ticked: each update is the person's choice
        $emptyKey = if ($res.ProgramsError) { 'updates.nothingFound' } elseif ($res.Programs -and -not $res.Programs.Complete) { 'updates.incomplete' } elseif ($res.Programs.PinnedOnly) { 'updates.nonePinned' } else { 'updates.none' }
        Set-PcItems @(
            foreach ($w in $windows) { New-PcItem (ConvertTo-PcWuCard $w) }
            foreach ($u in $updates) { New-PcItem (ConvertTo-PcUpdateCard $u) }
        ) $emptyKey
        if ($updates.Count + $windows.Count -gt 0) { $Ui.StatusText.Text = Get-PcText 'updates.foundBoth' -FormatArgs $updates.Count, $windows.Count }
    }
}

function Get-PcUpdateResultText($Result) {
    if ($Result.Result -eq 'failed') {
        $code = if ($null -ne $Result.ExitCode) { '0x{0:X8}' -f [int]$Result.ExitCode } elseif ($Result.Error) { $Result.Error } else { '?' }
        return Get-PcText 'updates.result.failed' -FormatArgs $code
    }
    return Get-PcText "updates.result.$($Result.Result)"
}

function Get-PcWuResultText($Result) {
    if ($Result.Result -eq 'failed') { return Get-PcText 'wu.result.failed' -FormatArgs $(if ($null -ne $Result.HResult) { '0x{0:X8}' -f [int]$Result.HResult } else { '?' }) }
    return Get-PcText "wu.result.$($Result.Result)"
}

function Invoke-PcUpdatePrograms {
    $selected = @(Get-PcSelectedItems)
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    $programs = @($selected | Where-Object { $_.Data -and $_.Data.Kind -eq 'program' })
    $windows = @($selected | Where-Object { $_.Data -and $_.Data.Kind -eq 'windows' })
    # Each kind says what it does before anything runs
    if ($programs.Count -gt 0 -and -not (Confirm-PcAction (Get-PcText 'updates.confirm' -FormatArgs $programs.Count))) { return }
    if ($windows.Count -gt 0 -and -not (Confirm-PcAction (Get-PcText 'updates.confirmWindows' -FormatArgs $windows.Count))) { return }
    $names = @{}
    foreach ($s in $programs) { $names[[string]$s.Id] = $s.Title }
    $work = {
        param($Sync, $Ids, $Names, $WuIds)
        $out = [pscustomobject]@{ Programs = @(); Windows = @(); WindowsError = $null }
        if (@($Ids).Count -gt 0) { $out.Programs = @(Update-PcPrograms -Ids $Ids -Names $Names -Sync $Sync) }
        if (@($WuIds).Count -gt 0) {
            if (@($out.Programs | Where-Object Result -eq 'restarting').Count -gt 0) {
                # An installer is restarting the PC: Windows updates wait for next time
                $out.Windows = @(foreach ($id in $WuIds) { [pscustomobject]@{ Id = $id; Title = $id; Result = 'skipped'; HResult = $null; Restart = $false; RestorePoint = $null } })
            } else {
                try {
                    Assert-PcDataTrusted
                    # A point to go back to, only when something is about to be installed and Windows allows it
                    $point = { if ($Sync) { $Sync.Status = Get-PcText 'status.creatingRestorePoint' }; New-PcRestorePoint -Description ('PitCrew {0:yyyy-MM-dd HH:mm} Windows Update' -f (Get-Date)) }
                    $out.Windows = @(Install-PcWindowsUpdates -Ids $WuIds -Sync $Sync -BeforeInstall $point)
                } catch { $out.WindowsError = $_.Exception.Message }
            }
        }
        $out
    }
    $arguments = @{ Ids = @($programs | ForEach-Object { [string]$_.Id }); Names = $names; WuIds = @($windows | ForEach-Object { [string]$_.Data.Offer.Id }) }
    Start-PcJob -Work $work -Arguments $arguments -Status (Get-PcText 'status.updating') -OnDone {
        param($r)
        $res = $r[-1]
        $lines = @()
        $results = @($res.Programs | Where-Object { $_ })
        if ($results.Count -gt 0) {
            # "Worked" only for what is really on the new version now
            $ok = @($results | Where-Object { @('updated', 'restartToFinish', 'restarting', 'upToDate') -contains $_.Result }).Count
            $lines += Get-PcText 'updates.done' -FormatArgs $ok, ($results.Count - $ok)
            $lines += @($results | ForEach-Object { '{0}: {1}' -f $_.Name, (Get-PcUpdateResultText $_) })
        }
        $wu = @($res.Windows | Where-Object { $_ })
        if ($res.WindowsError) {
            if ($lines) { $lines += '' }
            $lines += Get-PcText 'updates.windowsInstallFailed' -FormatArgs $res.WindowsError
        }
        if ($wu.Count -gt 0) {
            if ($lines) { $lines += '' }
            $wuOk = @($wu | Where-Object { @('installed', 'installedWithErrors') -contains $_.Result }).Count
            $lines += Get-PcText 'wu.done' -FormatArgs $wuOk, ($wu.Count - $wuOk)
            $lines += @($wu | ForEach-Object { '{0}: {1}' -f $_.Title, (Get-PcWuResultText $_) })
            # Only when an install was really attempted
            $attempt = @($wu | Where-Object { $null -ne $_.RestorePoint } | Select-Object -First 1)
            if ($attempt) { $lines += Get-PcText $(if ($attempt[0].RestorePoint) { 'updates.restorePointOk' } else { 'updates.restorePointNo' }) }
            if (@($wu | Where-Object Restart).Count -gt 0) { $lines += Get-PcText 'msg.reboot' }
        }
        # The cards that went through are marked in place; searching again goes online, so it waits for a click
        if ($script:PcPage -eq 'updates') {
            foreach ($item in @($Ui.Items.ItemsSource)) {
                if ($item.Data -and $item.Data.Kind -eq 'windows') {
                    $x = $wu | Where-Object { $_.Id -eq $item.Data.Offer.Id } | Select-Object -First 1
                    if (-not $x) { continue }
                    $done = @('installed', 'installedWithErrors') -contains $x.Result
                    $item.Badge = Get-PcWuResultText $x
                    $item.BadgeKind = $(if ($x.Result -eq 'installed') { 'good' } else { 'warn' })
                } else {
                    $x = $results | Where-Object { $_.Id -eq $item.Id } | Select-Object -First 1
                    if (-not $x) { continue }
                    $done = @('updated', 'restartToFinish', 'restarting', 'upToDate') -contains $x.Result
                    $item.Badge = Get-PcUpdateResultText $x
                    $item.BadgeKind = $(if ($x.Result -eq 'updated' -or $x.Result -eq 'upToDate') { 'good' } else { 'warn' })
                }
                if ($done) { $item.IsSelected = $false; $item.IsEnabled = $false }
            }
            Update-PcSelectionCount
        }
        Show-PcMessage ($lines -join "`n")
    }
}

# --- Drivers --------------------------------------------------------------------------------------

function Invoke-PcLoadDriverSummary {
    $work = {
        param($Sync)
        $inventory = @(Get-PcDriverInventory)
        [pscustomobject]@{
            Total      = $inventory.Count
            ThirdParty = @($inventory | Where-Object ThirdParty).Count
            Problems   = @(Get-PcProblemDevices)
            Tips       = @(Get-PcDriverVendorTips $inventory)
            PolicyOff  = Test-PcDriverPolicyBlocksUpdates
            Board      = Get-PcBoardInfo
        }
    }
    Start-PcJob -Work $work -Status (Get-PcText 'status.loading') -OnDone {
        param($r)
        if ($script:PcPage -ne 'drivers') { return }
        $s = $r[-1]
        $lines = @(Get-PcText 'drivers.summary' -FormatArgs $s.Total, ($s.Total - $s.ThirdParty), $s.ThirdParty)
        if (@($s.Problems).Count -gt 0) {
            $lines += (Get-PcText 'drivers.problemsTitle') + "`n" + ((@($s.Problems) | ForEach-Object { '  • {0}: {1}' -f $_.Device, $_.Problem }) -join "`n")
        } else {
            $lines += Get-PcText 'drivers.noProblems'
        }
        if (@($s.Tips).Count -gt 0) {
            $lines += (Get-PcText 'drivers.tipsTitle') + "`n" + ((@($s.Tips) | ForEach-Object { "  • $_" }) -join "`n")
        }
        if ($s.PolicyOff) { $lines += Get-PcText 'drivers.policyBlocks' }
        if ($s.Board -and $s.Board.SupportUrl) {
            $lines += Get-PcText 'drivers.board' -FormatArgs $s.Board.Maker, $s.Board.Model, $s.Board.SupportUrl
        }
        Set-PcPageInfo ($lines -join "`n`n")
        Set-PcItems @() 'drivers.searchHint'
    }
}

function Invoke-PcSearchDrivers {
    Start-PcJob -Work { param($Sync) Find-PcDriverUpdates } -Status (Get-PcText 'status.searching') -OnDone {
        param($r)
        if ($script:PcPage -ne 'drivers') { return }
        Set-PcItems @(foreach ($o in $r) {
            $kind = if ($o.Recommended) { 'good' } else { 'warn' }
            New-PcItem @{
                Id        = $o.UpdateId
                Title     = $o.Device
                Detail    = Get-PcText 'drivers.meta' -FormatArgs $(if ($o.Installed) { $o.Installed } else { '?' }), $o.Offered
                Badge     = Get-PcText "drivers.verdict.$($o.Verdict)"
                BadgeKind = $kind
                Tag       = $o.Class
            }
        }) 'drivers.noUpdates'
    }
}

function Invoke-PcInstallDrivers {
    $selected = Get-PcSelectedItems
    if ($selected.Count -eq 0) { Show-PcMessage (Get-PcText 'msg.selectFirst'); return }
    # Drivers always get a restore point; a policy that forbids them also stops this
    if (Test-PcRestorePolicyBlocked) { Show-PcMessage (Get-PcText 'msg.restorePolicyBlocked') 'Warning'; return }
    if (-not (Confirm-PcAction (Get-PcText 'msg.confirmDrivers' -FormatArgs $selected.Count))) { return }
    $work = {
        param($Sync, $Ids)
        $Sync.Status = Get-PcText 'status.creatingRestorePoint'
        if (-not (New-PcRestorePoint -Description ('PitCrew drivers {0:yyyy-MM-dd HH:mm}' -f (Get-Date)) -Type 'DEVICE_DRIVER_INSTALL')) {
            return [pscustomobject]@{ NoRestorePoint = $true }
        }
        $Sync.Status = Get-PcText 'status.installing'
        [pscustomobject]@{ NoRestorePoint = $false; Results = @(Install-PcDriverUpdates -UpdateIds $Ids) }
    }
    Start-PcJob -Work $work -Arguments @{ Ids = @($selected | ForEach-Object Id) } -Status (Get-PcText 'status.creatingRestorePoint') -OnDone {
        param($r)
        $res = $r[-1]
        if ($res.NoRestorePoint) { Show-PcMessage (Get-PcText 'msg.noRestorePointAbort') 'Warning'; return }
        $lines = @($res.Results | ForEach-Object { '{0}: {1}' -f $_.Device, (Get-PcText "drivers.result.$($_.Result)") })
        if (@($res.Results | Where-Object RebootRequired).Count -gt 0) { $lines += ''; $lines += Get-PcText 'msg.reboot' }
        Show-PcMessage ($lines -join "`n")
        Invoke-PcSearchDrivers
    }
}

# --- Window ---------------------------------------------------------------------------------------

function Set-PcStaticTexts {
    $Ui.Tagline.Text = Get-PcText 'app.tagline'
    $Ui.SearchHint.Text = Get-PcText 'filter.search'
    $Ui.SelectVisible.Content = Get-PcText 'filter.selectVisible'
    $Ui.ClearSelection.Content = Get-PcText 'filter.clearSelection'
    $Ui.RefreshButton.Content = Get-PcText 'button.refresh'
    $Ui.ExportProfile.Content = Get-PcText 'button.exportProfile'
    Update-PcPresetBox
    Update-PcThemeBox
    foreach ($page in $script:PcNavPages) {
        $Ui["Nav${page}Text"].Text = Get-PcText "nav.$($page.ToLowerInvariant())"
    }
    foreach ($group in 'Start', 'Optimize', 'System', 'PitCrew') {
        $Ui["NavGroup$group"].Text = (Get-PcText "nav.group.$($group.ToLowerInvariant())").ToUpper()
    }
    $Ui.QuickSearchText.Text = Get-PcText 'search.hint'
    $Ui.PaletteHint.Text = Get-PcText 'search.hint'
    $Ui.PaletteFooter.Text = Get-PcText 'search.footer'
    $Ui.CancelJob.Content = Get-PcText 'button.cancel'
    $Ui.GameChipText.Text = Get-PcText 'gamemode.chip'
    $Ui.DiskUp.ToolTip = Get-PcText 'disk.up'
    Update-PcAppearanceOptions
    $Ui.ModeText.Text = if ($script:PcIsAdmin) { Get-PcText 'mode.admin' } else { Get-PcText 'mode.readOnly' }
    $Ui.ModeDot.SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, $(if ($script:PcIsAdmin) { 'Good' } else { 'Warn' }))
    $banner = @()
    if (-not $script:PcIsAdmin) { $banner += Get-PcText 'banner.readOnly' }
    if ($script:PcOtherUser) { $banner += Get-PcText 'banner.otherUser' }
    if ($Pc.SkipRestorePoint) { $banner += Get-PcText 'banner.testMode' }
    # Fail closed: an unsafe data folder means nothing can be changed this session
    if ($script:PcIsAdmin -and -not $Pc.RegistryRedirect -and -not (Test-PcPathTrusted $Pc.DataDir)) { $banner += Get-PcText 'error.dataUntrusted' }
    $Ui.BannerText.Text = $banner -join "`n"
    $Ui.Banner.Visibility = if ($banner) { 'Visible' } else { 'Collapsed' }
    # In the language just picked
    Show-PcUpdateNotice $script:PcUpdateFound
}

function Update-PcThemeBox {
    $script:PcThemeUpdating = $true
    $Ui.ThemeBox.Items.Clear()
    foreach ($choice in 'auto', 'light', 'dark') {
        $option = New-Object System.Windows.Controls.ComboBoxItem
        $option.Content = Get-PcText "theme.$choice"
        $option.Tag = $choice
        [void]$Ui.ThemeBox.Items.Add($option)
        if ($choice -eq $script:PcThemeChoice) { $Ui.ThemeBox.SelectedItem = $option }
    }
    $script:PcThemeUpdating = $false
}

# Every page in the navigation (Nav<Name> and its text Nav<Name>Text in Window.xaml)
$script:PcNavPages = @('Dashboard', 'Monitor', 'Analysis', 'Performance', 'Privacy', 'Explorer', 'Startup', 'Cleanup', 'Disk', 'Memory', 'Gamemode', 'Kits', 'Programs', 'Quarantine',
    'Maintenance', 'Apps', 'Updates', 'Drivers', 'Devices', 'Security', 'Health', 'Restore', 'History', 'About')

function New-PcWindow {
    $xaml = [IO.File]::ReadAllText((Join-Path $Pc.Root 'src\UI\Window.xaml'))
    $window = ConvertFrom-PcXaml $xaml
    $script:Ui = @{ Window = $window }
    foreach ($page in $script:PcNavPages) { foreach ($name in "Nav$page", "Nav${page}Text") { $Ui[$name] = $window.FindName($name) } }
    foreach ($name in 'NavGroupStart', 'NavGroupOptimize', 'NavGroupSystem', 'NavGroupPitCrew', 'ModeDot', 'QuickSearch', 'QuickSearchText', 'PageHost', 'PageInfoBox', 'EmptyBox',
        'DashHeroStats', 'DashNowTitle', 'DashNowNote', 'DashCpuLabel', 'DashCpuValue', 'DashCpuBar', 'DashDiskLabel', 'DashDiskValue', 'DashDiskBar',
        'DashBatteryRow', 'DashBatteryLabel', 'DashBatteryValue', 'DashBatteryBar',
        'PaletteLayer', 'PaletteScrim', 'PaletteBox', 'PaletteHint', 'PaletteList', 'PaletteEmpty', 'PaletteFooter', 'CancelJob', 'GameChip', 'GameChipText',
        'DiskPanel', 'DiskDrives', 'DiskResult', 'DiskOpenHere', 'DiskUp', 'DiskWhere', 'DiskWhereNote', 'DiskFolders', 'DiskTypesTitle', 'DiskTypes',
        'DiskMapBox', 'DiskMap', 'DiskCompareCard', 'DiskCompareTitle', 'DiskCompareNote', 'DiskChanges', 'DiskFindDups', 'DiskDupTitle', 'DiskDupNote', 'DiskDups', 'DiskSummaryTitle', 'DiskSummary', 'DiskSummaryNote', 'DiskFilesTitle', 'DiskFiles', 'HealthCharts', 'DashShortcuts', 'GameHero', 'GameHeroGlow', 'GameHeroDot', 'GameHeroTitle', 'GameHeroText', 'AboutColumns', 'AboutRight',
        'KitsPanel', 'KitsTitle', 'KitTiles', 'StoreCard', 'StoreTitle', 'StoreText', 'StoreOpen', 'ScheduleCard', 'ScheduleBox', 'ScheduleText', 'ScheduleNote', 'MonitorPanel', 'MonitorTop', 'MonitorMid', 'MonCpuCard', 'MonMemCard', 'MonGpuCard', 'MonNetCard', 'MonDiskCard', 'MonCpuValue', 'MonCpuTitle', 'MonCpuBar', 'MonCoresTitle', 'MonCores', 'MonSystem', 'MonMemValue', 'MonMemTitle', 'MonMemBar', 'MonMemText', 'MonMemCommit',
        'MonGpuValue', 'MonGpuTitle', 'MonGpuBar', 'MonGpuName', 'MonEngines', 'MonGpuMem', 'MonNetTitle', 'MonNet', 'MonNetEmpty', 'MonDiskTitle', 'MonDisks', 'MonProcTitle', 'MonProcNote',
        'MonProcHeadName', 'MonProcHeadPid', 'MonProcHeadCpu', 'MonProcHeadMem', 'MonProcs', 'MonNote',  'AppearanceButton', 'AppearancePopup', 'AppearanceTitle', 'AppearanceSizeLabel', 'ScaleOptions', 'AppearanceAccentLabel', 'AccentOptions') {
        $Ui[$name] = $window.FindName($name)
    }
    foreach ($name in 'Tagline', 'ModeText', 'LanguageBox', 'ThemeBox', 'Nav',
        'PageTitle', 'PageIntro', 'RefreshButton', 'Banner', 'BannerText', 'MemoryBar', 'PageInfo', 'Items', 'EmptyText',
        'PrimaryAction', 'SecondaryAction', 'SelectionText', 'Busy', 'StatusText', 'FilterBar', 'SearchBox', 'SearchHint', 'StatusFilter',
        'SelectVisible', 'ClearSelection', 'ExportProfile', 'PresetBox', 'LogoImage', 'AboutPanel', 'AboutIcon', 'AboutVersion', 'AboutTagline', 'AboutBeta',
        'AboutWhatTitle', 'AboutWhat', 'AboutFeaturesTitle', 'AboutFeatures', 'AboutGoalTitle', 'AboutGoal', 'AboutAuthorTitle',
        'AboutAuthorBio', 'LinkGitHub', 'LinkGitHubText', 'LinkLinkedIn', 'LinkLinkedInText',
        'SupportCard', 'PixQrFrame', 'PixQr', 'SupportTitle', 'SupportText', 'PixKeyLabel', 'PixKey', 'CopyPixKey', 'CopyPixCode',
        'AboutProjectTitle', 'AboutRepoText', 'LinkRepo', 'LinkRepoText', 'LinkIssues', 'LinkIssuesText', 'AboutCredits',
        'AboutTranslations', 'AboutDataDir', 'UpdateBar', 'UpdateText', 'UpdateLink', 'UpdateLinkText', 'UpdateTitle', 'UpdateAuto',
        'UpdateAutoText', 'UpdateCheckNow', 'UpdateStatus', 'DashboardPanel', 'DashSystemTitle', 'DashSystem', 'DashOptimizedTitle',
        'DashOptimized', 'DashOptimizedNote', 'DashTotalsTitle', 'DashTotals', 'DashTotalsNote', 'DashChangesTitle', 'DashChangesIntro',
        'DashAnalysisTitle', 'DashAnalysisText', 'DashAnalysisButton', 'DashMemoryTitle', 'DashMemoryBar', 'DashMemoryText', 'DashMemoryButton',
        'AnalysisPanel', 'AnalysisProfilesTitle', 'AnalysisProfiles', 'AnalysisRun', 'AnalysisHint', 'AnalysisNotice', 'AnalysisSummary') {
        $Ui[$name] = $window.FindName($name)
    }

    # The page note and the "nothing here" text sit in cards that show and hide with them
    $visibility = [System.ComponentModel.DependencyPropertyDescriptor]::FromProperty([System.Windows.UIElement]::VisibilityProperty, [System.Windows.Controls.TextBlock])
    $visibility.AddValueChanged($Ui.PageInfo, { $Ui.PageInfoBox.Visibility = $Ui.PageInfo.Visibility })
    $visibility.AddValueChanged($Ui.EmptyText, { $Ui.EmptyBox.Visibility = $Ui.EmptyText.Visibility })

    # Theme: the one picked last time, otherwise follow Windows
    $savedTheme = Get-PcPreference 'Theme'
    $script:PcThemeChoice = if (@('auto', 'light', 'dark') -contains $savedTheme) { $savedTheme } else { 'auto' }
    # Accent color and interface size picked last time; anything not offered falls back to the default
    $savedAccent = [string](Get-PcPreference 'Accent')
    $script:PcAccent = if ($savedAccent -and $script:PcAccents.Contains($savedAccent)) { $savedAccent } else { 'red' }
    $savedScale = 0.0
    $script:PcScale = if ([double]::TryParse([string](Get-PcPreference 'Scale'), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$savedScale) -and
        $script:PcScales -contains $savedScale) { $savedScale } else { 1.0 }
    Set-PcTheme $script:PcThemeChoice
    if ($script:PcScale -ne 1.0) { Set-PcScale $window.Content }
    Set-PcWindowMinimum $window
    $window.Add_SourceInitialized({
        Set-PcTitleBarTheme $Ui.Window $script:PcTheme
        Register-PcSessionEndHook $Ui.Window
    })

    $iconFile = Join-Path $Pc.Root 'assets\pitcrew.ico'
    if (Test-Path -LiteralPath $iconFile) {
        try {
            $window.Icon = [Windows.Media.Imaging.BitmapFrame]::Create((New-Object Uri $iconFile),
                [Windows.Media.Imaging.BitmapCreateOptions]::None, [Windows.Media.Imaging.BitmapCacheOption]::OnLoad)
        } catch { Write-PcLog "Window icon not loaded: $($_.Exception.Message)" 'Warn' }
    }
    $logo = Get-PcLogoImage
    if ($logo) { $Ui.LogoImage.Source = $logo; $Ui.AboutIcon.Source = $logo }

    $script:PcIsAdmin = Test-PcAdmin
    $script:PcOtherUser = Test-PcUserMismatch
    $script:PcTweaks = @(Import-PcTweaks)

    foreach ($lang in Get-PcAvailableLanguages) {
        $option = New-Object System.Windows.Controls.ComboBoxItem
        $option.Content = $lang.Name
        $option.Tag = $lang.Code
        [void]$Ui.LanguageBox.Items.Add($option)
        if ($lang.Code -eq $Pc.Language) { $Ui.LanguageBox.SelectedItem = $option }
    }
    $Ui.LanguageBox.Add_SelectionChanged({
        $code = $Ui.LanguageBox.SelectedItem.Tag
        if (-not $code -or $code -eq $Pc.Language) { return }
        Import-PcLocale $code
        # Remembered for next time; without a saved choice PitCrew follows the Windows language
        Set-PcPreference 'Language' $code
        Set-PcStaticTexts
        Show-PcPage $script:PcPage
    })
    $Ui.ThemeBox.Add_SelectionChanged({
        if ($script:PcThemeUpdating) { return }
        $choice = [string]$Ui.ThemeBox.SelectedItem.Tag
        if (-not $choice -or $choice -eq $script:PcThemeChoice) { return }
        Set-PcTheme $choice
        Set-PcPreference 'Theme' $choice
    })
    $Ui.Nav.Add_SelectionChanged({
        $item = $Ui.Nav.SelectedItem
        if (-not $item -or -not $item.Tag) { return }
        $Ui.Nav.ScrollIntoView($item)
        Show-PcPage $item.Tag
    })
    $Ui.SearchBox.Add_TextChanged({ Update-PcFilter })
    # Quick search: Ctrl+K anywhere, or a click on the box at the top
    $window.TaskbarItemInfo = New-Object System.Windows.Shell.TaskbarItemInfo
    $Ui.QuickSearch.Add_Click({ Open-PcPalette })
    $Ui.PaletteBox.Add_TextChanged({ Update-PcPalette })
    $Ui.PaletteScrim.Add_MouseLeftButtonDown({ Close-PcPalette })
    # Only a release over an entry opens it: dragging the scroll bar of a long list must not
    $Ui.PaletteList.Add_PreviewMouseLeftButtonUp({
        param($s, $e)
        if ([System.Windows.Controls.ItemsControl]::ContainerFromElement($Ui.PaletteList, $e.OriginalSource)) { Invoke-PcPaletteEntry $Ui.PaletteList.SelectedItem }
    })
    $window.Add_PreviewKeyDown({
        param($s, $e)
        if ($e.Key -eq 'K' -and [System.Windows.Input.Keyboard]::Modifiers -eq 'Control') { $e.Handled = $true; Open-PcPalette; return }
        if ($Ui.PaletteLayer.Visibility -ne 'Visible') { return }
        switch ($e.Key) {
            'Escape' { $e.Handled = $true; Close-PcPalette }
            'Down'   { $e.Handled = $true; Move-PcPaletteSelection 1 }
            'Up'     { $e.Handled = $true; Move-PcPaletteSelection -1 }
            'Return' { $e.Handled = $true; Invoke-PcPaletteEntry $Ui.PaletteList.SelectedItem }
        }
    })
    $Ui.StatusFilter.Add_SelectionChanged({
        if ($script:PcFilterUpdating -or -not $Ui.StatusFilter.SelectedItem) { return }
        $script:PcStatusFilter = [string]$Ui.StatusFilter.SelectedItem.Tag
        Update-PcFilter
    })
    $Ui.SelectVisible.Add_Click({ Select-PcVisibleItems $true })
    $Ui.ClearSelection.Add_Click({ Select-PcVisibleItems $false })
    $Ui.RefreshButton.Add_Click({
        switch ($script:PcPage) {
            'memory'    { Invoke-PcLoadMemory }
            'dashboard' { Invoke-PcLoadDashboard }
        'monitor' { Show-PcMonitorPage }
            'security'  { Invoke-PcLoadSecurity }
            'health'    { Invoke-PcLoadHealth }
        }
    })
    # A job that can stop halfway: it finishes with what it has
    $Ui.CancelJob.Add_Click({
        if (-not $script:PcJob) { return }
        $script:PcJob.Sync.Cancel = $true
        $Ui.CancelJob.IsEnabled = $false
        $Ui.StatusText.Text = Get-PcText 'status.cancelling'
    })
    $Ui.GameChip.Add_Click({ $Ui.Nav.SelectedItem = $Ui.NavGamemode })
    # The gear at the top: interface size and accent color
    $Ui.AppearancePopup.PlacementTarget = $Ui.AppearanceButton
    # A click on the gear while the panel is open closes it first (outside click); don't reopen it then
    $script:PcAppearanceClosedAt = [datetime]::MinValue
    $Ui.AppearancePopup.Add_Closed({ $script:PcAppearanceClosedAt = Get-Date })
    $Ui.AppearanceButton.Add_Click({
        if (((Get-Date) - $script:PcAppearanceClosedAt).TotalMilliseconds -lt 300) { return }
        Update-PcAppearanceOptions
        $Ui.AppearancePopup.IsOpen = $true
    })
    # About: two columns side by side when wide, one under the other when narrow
    $Ui.AboutColumns.Add_SizeChanged({
        param($s, $e)
        $wide = $e.NewSize.Width -ge 980
        $Ui.AboutColumns.ColumnDefinitions[1].Width = New-Object System.Windows.GridLength ($(if ($wide) { 14 } else { 0 }))
        $Ui.AboutColumns.ColumnDefinitions[2].Width = New-Object System.Windows.GridLength ($(if ($wide) { 1 } else { 0 })), ([System.Windows.GridUnitType]::Star)
        [System.Windows.Controls.Grid]::SetColumn($Ui.AboutRight, $(if ($wide) { 2 } else { 0 }))
        [System.Windows.Controls.Grid]::SetRow($Ui.AboutRight, $(if ($wide) { 0 } else { 1 }))
    })
    # Four shortcuts in a row when there is room, two otherwise
    $Ui.DashShortcuts.Add_SizeChanged({
        param($s, $e)
        $grid = Find-PcVisualChild $Ui.DashShortcuts ([System.Windows.Controls.Primitives.UniformGrid])
        if ($grid) { $grid.Columns = if ($e.NewSize.Width -ge 820) { 4 } else { 2 } }
    })
    $Ui.DashShortcuts.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler] {
            param($s, $e)
            $page = [string]$e.OriginalSource.DataContext.Id
            $nav = @($Ui.Nav.Items | Where-Object { [string]$_.Tag -eq $page }) | Select-Object -First 1
            if ($nav) { $Ui.Nav.SelectedItem = $nav }
        })
    # Cards side by side when they fit, one under the other when not
    $Ui.MonitorPanel.Add_SizeChanged({
        param($s, $e)
        Set-PcMonitorColumns $Ui.MonitorTop @($Ui.MonCpuCard, $Ui.MonMemCard, $Ui.MonGpuCard) ($e.NewSize.Width -ge 760)
        Set-PcMonitorColumns $Ui.MonitorMid @($Ui.MonNetCard, $Ui.MonDiskCard) ($e.NewSize.Width -ge 560)
    })
    # Minimized, the monitor stops reading; back on screen it starts again
    $window.Add_StateChanged({
        if ($Ui.Window.WindowState -eq 'Minimized') { Stop-PcMonitorHere }
        elseif ($script:PcPage -eq 'monitor') { Start-PcMonitorHere }
    })
    $Ui.KitTiles.Add_SizeChanged({
        param($s, $e)
        $grid = Find-PcVisualChild $Ui.KitTiles ([System.Windows.Controls.Primitives.UniformGrid])
        if ($grid) { $grid.Columns = if ($e.NewSize.Width -ge 1100) { 5 } elseif ($e.NewSize.Width -ge 700) { 3 } else { 2 } }
    })
    $Ui.KitTiles.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler] {
            param($s, $e)
            $kit = $e.OriginalSource.DataContext
            if ($kit -and $kit.Id) { Select-PcKit ([string]$kit.Id) }
        })
    $Ui.DiskDrives.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler] {
            param($s, $e)
            $item = $e.OriginalSource.DataContext
            if (-not $item -or -not $item.Data) { return }
            $script:PcDiskDrive = $item.Data.Root
            foreach ($d in @($Ui.DiskDrives.ItemsSource)) { $d.IsSelected = $d.Id -eq $script:PcDiskDrive }
        })
    $Ui.DiskFolders.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler] {
            param($s, $e)
            Invoke-PcDiskRowClick $e.OriginalSource
        })
    $Ui.DiskMapBox.Add_SizeChanged({ Show-PcDiskMap })
    $Ui.DiskMap.Add_MouseLeftButtonUp({ param($s, $e) Invoke-PcDiskMapClick $e.OriginalSource })
    $Ui.DiskFindDups.Add_Click({ Invoke-PcFindDuplicates })
    $Ui.StoreOpen.Add_Click({ Open-PcStoreUpdates })
    $Ui.ScheduleBox.Add_Click({ Invoke-PcToggleSchedule })
    # A copy shown selected in Explorer; a changed folder opened
    $Ui.DiskDups.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler] {
            param($s, $e)
            if ($e.OriginalSource.Tag -eq 'open' -and $e.OriginalSource.DataContext.Data) { Open-PcDiskPath $e.OriginalSource.DataContext.Data.Path -Select }
        })
    $Ui.DiskChanges.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler] {
            param($s, $e)
            if ($e.OriginalSource.Tag -eq 'open' -and $e.OriginalSource.DataContext.Data) { Open-PcDiskPath $e.OriginalSource.DataContext.Data.Path }
        })
    $Ui.DiskFiles.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler] {
            param($s, $e)
            if ($e.OriginalSource.Tag -eq 'open' -and $e.OriginalSource.DataContext) { Open-PcDiskPath $e.OriginalSource.DataContext.Data.Path -Select }
        })
    $Ui.DiskUp.Add_Click({
        if ($script:PcDiskTrail.Count -le 1) { return }
        $script:PcDiskTrail = @($script:PcDiskTrail[0..($script:PcDiskTrail.Count - 2)])
        Show-PcDiskFolder
    })
    $Ui.DiskOpenHere.Add_Click({ if ($script:PcDiskTrail) { Open-PcDiskPath $script:PcDiskTrail[-1].Path } })
    $Ui.DashAnalysisButton.Add_Click({ $Ui.Nav.SelectedItem = $Ui.NavAnalysis })
    $Ui.DashMemoryButton.Add_Click({ $Ui.Nav.SelectedItem = $Ui.NavMemory })
    $Ui.AnalysisRun.Add_Click({ Invoke-PcRunAnalysis })
    $Ui.CopyPixKey.Add_Click({ Copy-PcText $script:PcDonation.PixKey })
    $Ui.CopyPixCode.Add_Click({ Copy-PcText (Get-PcPixPayload) })
    $Ui.UpdateAuto.Add_Click({
        $on = [bool]$Ui.UpdateAuto.IsChecked
        Set-PcPreference 'UpdateCheck' $(if ($on) { 'on' } else { 'off' })
        # Off also takes down what an earlier check found
        if (-not $on) { Show-PcUpdateNotice $null }
    })
    $Ui.UpdateCheckNow.Add_Click({
        Set-PcUpdateStatus 'update.checking'
        Start-PcUpdateCheck -Manual
    })
    $Ui.PresetBox.Add_SelectionChanged({ Invoke-PcPresetChosen })
    $Ui.ExportProfile.Add_Click({ Invoke-PcExportProfile })
    $Ui.PrimaryAction.Add_Click({ Invoke-PcPrimaryAction })
    $Ui.SecondaryAction.Add_Click({ Invoke-PcSecondaryAction })
    $window.AddHandler([System.Windows.Documents.Hyperlink]::RequestNavigateEvent,
        [System.Windows.Navigation.RequestNavigateEventHandler] {
            param($s, $e)
            $e.Handled = $true
            Open-PcWebPage $e.Uri
        })
    # A card ticked or unticked updates the "N ticked" count in the footer
    $window.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent,
        [System.Windows.RoutedEventHandler] {
            param($s, $e)
            if ($e.OriginalSource -is [System.Windows.Controls.CheckBox]) {
                Update-PcSelectionCount
                # A profile ticked or unticked on the analysis page
                if ($script:PcPage -eq 'analysis') { Update-PcAnalysisRunButton }
            }
        })

    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(200)
    $timer.Add_Tick({
        Complete-PcJob
        Complete-PcUpdateCheck
        # The dashboard's live measures, every tenth tick (two seconds)
        $script:PcLiveTick = ($script:PcLiveTick + 1) % 10
        if ($script:PcLiveTick -eq 0 -and $script:PcPage -eq 'dashboard' -and $Ui.DashboardPanel.IsVisible) { Update-PcLiveMeters }
        # The live monitor, at the same pace, only while its page shows and the window isn't minimized
        if ($script:PcLiveTick -eq 0 -and $script:PcPage -eq 'monitor' -and $Ui.MonitorPanel.IsVisible -and $Ui.Window.WindowState -ne 'Minimized') { Update-PcMonitor }
        # The first-time question waits until the window is up and the first page has loaded
        if ($script:PcUpdateStartPending -and -not $script:PcJob -and $Ui.Window.IsVisible -and $Ui.PaletteLayer.Visibility -ne 'Visible') {
            $script:PcUpdateStartPending = $false
            try { Initialize-PcUpdateCheck } catch { Write-PcLog "New-version check not started: $($_.Exception.Message)" 'Warn' }
        }
        # Game mode left on by a PitCrew that closed without turning it off (set by Show-PcWindow only)
        if ($script:PcGameModeCheckPending -and -not $script:PcJob -and $Ui.Window.IsVisible -and $Ui.PaletteLayer.Visibility -ne 'Visible') {
            $script:PcGameModeCheckPending = $false
            Invoke-PcGameModeRecovery
        }
    })
    $timer.Start()
    $Ui.Timer = $timer
    $window.Add_Closing({
        param($s, $e)
        # Closing mid-job would cut a restore point or an install in half. A job that can stop
        # halfway (reading a drive) is asked to stop, and the window closes once it has.
        if ($script:PcJob) {
            $e.Cancel = $true
            if ($script:PcJob.Cancellable) {
                $script:PcJob.Sync.Cancel = $true
                $Ui.StatusText.Text = Get-PcText 'status.cancelling'
                Show-PcMessage (Get-PcText 'msg.cancelBeforeClose')
            } else {
                Show-PcMessage (Get-PcText 'msg.waitForJob')
            }
            return
        }
        Stop-PcMonitorHere
        Stop-PcGameModeHere
    })

    Set-PcStaticTexts
    # The first sample, so the processor's use is known by the time the dashboard shows
    $script:PcLiveLast = try { Get-PcLiveSample } catch { $null }
    $script:PcLiveAt = Get-Date
    $Ui.Nav.SelectedItem = $Ui.NavDashboard
    return $window
}

function Show-PcWindow {
    # Must happen before the first window exists, or the taskbar groups it under PowerShell
    try { [PitCrew.NativeShell]::SetCurrentProcessExplicitAppUserModelID($script:PcAppId) }
    catch { Write-PcLog "AppUserModelID not set: $($_.Exception.Message)" 'Warn' }
    # Only its existence matters: it tells src\Setup.ps1 a window is open, and goes away with this
    # process. Opening one an elevated PitCrew made can fail here; that window already counts.
    try { $script:PcWindowMarker = New-Object System.Threading.Mutex($false, $script:PcWindowMutexName) }
    catch { Write-PcLog "Window mutex not created: $($_.Exception.Message)" 'Warn' }
    $window = New-PcWindow
    # The timer runs Initialize-PcUpdateCheck once the window is up (tests build the window
    # without this, so they never ask or go online)
    $script:PcUpdateStartPending = $true
    $script:PcGameModeCheckPending = $true
    [void]$window.ShowDialog()
    $Ui.Timer.Stop()
}
