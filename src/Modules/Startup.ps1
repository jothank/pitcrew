# Startup programs: list them and turn them on or off the way Task Manager's Startup tab does.
# Nothing is ever deleted: the Run value or the shortcut stays, only the StartupApproved flag changes.

$script:PcRunKey = 'Software\Microsoft\Windows\CurrentVersion\Run'
$script:PcApprovedKey = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
# Tests point these at temp folders; $null means the real Startup folders
$script:PcStartupFolders = @{ User = $null; Common = $null }

function Get-PcStartupSources {
    $user = $script:PcStartupFolders.User
    if (-not $user) { $user = [Environment]::GetFolderPath('Startup') }
    $common = $script:PcStartupFolders.Common
    if (-not $common) { $common = [Environment]::GetFolderPath('CommonStartup') }
    # Hive, Kind (also the StartupApproved subkey), label, run key or folder
    @(
        @{ Hive = 'HKCU'; Kind = 'Run';           Source = 'HKCU Run';      Key = "HKCU:\$script:PcRunKey" }
        @{ Hive = 'HKLM'; Kind = 'Run';           Source = 'HKLM Run';      Key = "HKLM:\$script:PcRunKey" }
        @{ Hive = 'HKLM'; Kind = 'Run32';         Source = 'HKLM Run32';    Key = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run' }
        @{ Hive = 'HKCU'; Kind = 'StartupFolder'; Source = 'User folder';   Folder = $user }
        @{ Hive = 'HKLM'; Kind = 'StartupFolder'; Source = 'Common folder'; Folder = $common }
    )
}

function Get-PcStartupApprovedPath([string]$Hive, [string]$Kind) {
    return "${Hive}:\$script:PcApprovedKey\$Kind"
}

function Get-PcStartupApproved([string]$Hive, [string]$Kind, [string]$Name) {
    # No value means enabled. Even first byte = enabled (2, 6), odd = disabled (3, 7).
    $v = Get-PcRegistryValue (Get-PcStartupApprovedPath $Hive $Kind) $Name
    if (-not $v.Exists -or $v.Kind -ne 'Binary') { return $true }
    $bytes = [Convert]::FromBase64String($v.Data)
    if ($bytes.Length -eq 0) { return $true }
    return (($bytes[0] -band 1) -eq 0)
}

function Test-PcLocalPath([string]$Path) {
    # Only a path on a local drive is ever looked at. \\server, \\?\UNC, \\.\ and WebDAV names, or a
    # mapped network drive, would make PitCrew connect to another machine and sign in there with its
    # own account (an administrator's, often) just by listing a task someone else created.
    if ($Path -notmatch '^[A-Za-z]:\\') { return $false }
    try { return ((New-Object IO.DriveInfo ($Path.Substring(0, 1))).DriveType -ne 'Network') } catch { return $false }
}

function Test-PcLocalFile([string]$Path) {
    # $true or $false for a local file; $null when it wasn't looked at (not a local, full path),
    # so nothing is called "not found" without having been checked
    if (-not (Test-PcLocalPath $Path)) { return $null }
    return [bool](Test-Path -LiteralPath $Path -PathType Leaf -ErrorAction SilentlyContinue)
}

function Get-PcCommandExePath([string]$Command) {
    # Path of the program in a Run command: quoted, or unquoted with spaces ("C:\Program Files\x\a.exe -min")
    if (-not $Command) { return '' }
    $text = [Environment]::ExpandEnvironmentVariables($Command.Trim())
    if ($text -match '^"([^"]+)"') { return $Matches[1] }
    $parts = $text -split ' '
    # Never probed beyond a local drive, and only so far (a long command of spaces is not a path)
    if (-not (Test-PcLocalPath $parts[0])) { return $parts[0] }
    for ($i = 0; $i -lt [Math]::Min($parts.Count, 16); $i++) {
        $candidate = ($parts[0..$i] -join ' ')
        if (Test-Path -LiteralPath $candidate -PathType Leaf -ErrorAction SilentlyContinue) { return $candidate }
    }
    return $parts[0]
}

function Get-PcShortcutTarget([string]$Path) {
    try {
        $shell = New-Object -ComObject WScript.Shell
        try { return [string]$shell.CreateShortcut($Path).TargetPath } finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell) }
    } catch { return '' }
}

function Get-PcExePublisher([string]$Exe) {
    try {
        if ($Exe -and (Test-PcLocalFile $Exe)) {
            $company = (Get-Item -LiteralPath $Exe).VersionInfo.CompanyName
            if ($company) { return $company.Trim() }
        }
    } catch { }
    return ''
}

function New-PcStartupItem($Src, [string]$Name, [string]$ApprovedName, [string]$Command, [string]$Exe) {
    [pscustomobject]@{
        Id           = '{0}|{1}|{2}' -f $Src.Hive, $Src.Kind, $ApprovedName
        Name         = $Name
        Command      = $Command
        Source       = $Src.Source
        Scope        = if ($Src.Hive -eq 'HKLM') { 'machine' } else { 'user' }
        Enabled      = (Get-PcStartupApproved $Src.Hive $Src.Kind $ApprovedName)
        Publisher    = (Get-PcExePublisher $Exe)
        # Folder entries keep the old meaning (a shortcut whose target is gone); an unchecked
        # (network or bare-name) program is not called missing
        TargetExists = [bool]($Exe -and $(if (Test-PcLocalPath $Exe) { Test-Path -LiteralPath $Exe -ErrorAction SilentlyContinue } else { $true }))
    }
}

function Get-PcStartupItems {
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($src in Get-PcStartupSources) {
        try {
            if ($src.Key) {
                $key = Get-Item -LiteralPath (Resolve-PcRegistryPath $src.Key) -ErrorAction SilentlyContinue
                if (-not $key) { continue }
                foreach ($name in $key.GetValueNames()) {
                    if ($name -eq '') { continue }
                    $command = [string](Get-PcRegistryValue $src.Key $name).Data
                    $items.Add((New-PcStartupItem $src $name $name $command (Get-PcCommandExePath $command)))
                }
            } elseif ($src.Folder -and (Test-Path -LiteralPath $src.Folder -PathType Container)) {
                foreach ($file in Get-ChildItem -LiteralPath $src.Folder -File -Force -ErrorAction SilentlyContinue) {
                    if ($file.Name -ieq 'desktop.ini') { continue }
                    $target = if ($file.Extension -ieq '.lnk') { Get-PcShortcutTarget $file.FullName } else { $file.FullName }
                    $command = if ($target) { $target } else { $file.FullName }
                    $items.Add((New-PcStartupItem $src $file.BaseName $file.Name $command $target))
                }
            }
        } catch {
            Write-PcLog "Startup: could not read $($src.Source): $($_.Exception.Message)" 'Warn'
        }
    }
    return @($items | Sort-Object { $_.Name.ToLowerInvariant() })
}

function Get-PcScheduledTasks {
    # Every task this account can read; a wrapper so tests can hand in their own
    @(Get-ScheduledTask -ErrorAction Stop)
}

function Test-PcStartupTaskPath([string]$Path) {
    # Windows' own tasks live under \Microsoft\: never listed, never changed from here. Compared
    # ordinally (-like follows the culture: in Turkish "\MICROSOFT\" is not like "\Microsoft\*"), and
    # no wildcard characters, which Task Scheduler's cmdlets would expand
    return [bool]($Path -and $Path.StartsWith('\') -and $Path.EndsWith('\') -and $Path.IndexOf('\\') -lt 0 -and
        $Path.IndexOfAny([char[]]'*?[]`/') -lt 0 -and -not $Path.StartsWith('\Microsoft\', [StringComparison]::OrdinalIgnoreCase))
}

function Test-PcStartupTaskName([string]$Name) {
    # A plain name: a "\" would reach a task in another folder, wildcards several at once
    return [bool]($Name -and $Name.IndexOfAny([char[]]'\/*?[]`') -lt 0)
}

function Set-PcStartupTaskEnabled($Task, [bool]$Enabled) {
    Assert-PcRealSystem "task $($Task.TaskPath)$($Task.TaskName)"
    # The task object itself, as listed: nothing is looked up again by a name that could match more
    if ($Enabled) { $null = $Task | Enable-ScheduledTask -ErrorAction Stop } else { $null = $Task | Disable-ScheduledTask -ErrorAction Stop }
}

function Get-PcStartupTasks {
    # Programs started by a scheduled task at sign-in or at boot: they never show in the Run keys or
    # the Startup folders, so Task Manager's list misses them. Only tasks that run a program are listed.
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($t in Get-PcScheduledTasks) {
        if (-not (Test-PcStartupTaskPath $t.TaskPath)) { continue }
        $starts = @($t.Triggers | Where-Object { $_ -and @('MSFT_TaskLogonTrigger', 'MSFT_TaskBootTrigger') -contains $_.CimClass.CimClassName })
        if ($starts.Count -eq 0) { continue }
        $exec = @($t.Actions | Where-Object { $_ -and $_.CimClass.CimClassName -eq 'MSFT_TaskExecAction' }) | Select-Object -First 1
        if (-not $exec -or -not $exec.Execute) { continue }
        if (-not (Test-PcStartupTaskName $t.TaskName)) { continue }
        $exe = Get-PcCommandExePath ([string]$exec.Execute)
        $user = if ($t.Principal) { [string]$t.Principal.UserId } else { '' }
        $list.Add([pscustomobject]@{
                Id           = ('Task|{0}|{1}' -f $t.TaskPath, $t.TaskName)
                Kind         = 'task'
                Name         = [string]$t.TaskName
                Command      = ('{0} {1}' -f $exec.Execute, $exec.Arguments).Trim()
                Source       = [string]$t.TaskPath
                # As an administrator, every account's tasks are listed: whose it is shows on the card
                User         = $user
                Enabled      = [string]$t.State -ne 'Disabled'
                Publisher    = Get-PcExePublisher $exe
                TargetExists = (Test-PcLocalFile $exe) -ne $false
            })
    }
    return @($list | Sort-Object { $_.Name.ToLowerInvariant() })
}

function Get-PcAutoServices {
    # A wrapper so tests can hand in their own
    @(Get-CimInstance -ClassName Win32_Service -Filter "StartMode='Auto'" -ErrorAction Stop)
}

function Get-PcStartupServices {
    # Services that start with Windows and don't come from Microsoft (drivers' helpers, updaters,
    # antivirus). Shown so the list is complete; changing a service is left to services.msc.
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($s in Get-PcAutoServices) {
        $exe = Get-PcCommandExePath ([string]$s.PathName)
        $publisher = Get-PcExePublisher $exe
        if ($publisher -like 'Microsoft*') { continue }
        $list.Add([pscustomobject]@{
                Id = 'Service|' + $s.Name; Kind = 'service'; Name = $(if ($s.DisplayName) { [string]$s.DisplayName } else { [string]$s.Name })
                Command = [string]$s.PathName; Source = [string]$s.Name; Enabled = $true; Running = [string]$s.State -eq 'Running'
                Publisher = $publisher; TargetExists = (Test-PcLocalFile $exe) -ne $false
            })
    }
    return @($list | Sort-Object { $_.Name.ToLowerInvariant() })
}

# Browsers whose extensions are listed: Chromium ones keep a "User Data" folder per account
$script:PcChromiumBrowsers = @(
    @{ Name = 'Chrome'; Folder = 'Google\Chrome\User Data' }
    @{ Name = 'Edge'; Folder = 'Microsoft\Edge\User Data' }
    @{ Name = 'Brave'; Folder = 'BraveSoftware\Brave-Browser\User Data' }
)
# Tests point these at temp folders; $null means this account's own
$script:PcBrowserRoots = @{ Local = $null; Roaming = $null }

# Browser files are written by the browser and its extensions, not by Windows: limits on what is
# read keep a huge or odd profile from freezing the page (sizes, counts and a time budget)
$script:PcBrowserLimits = @{ Profiles = 20; Extensions = 300; AddOns = 300; Seconds = 15 }

function Test-PcPlainItem($Item) { -not ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) }

function Read-PcJsonShared([string]$Path, [int64]$MaxBytes = 4MB) {
    # A browser keeps its files open while it runs: read with sharing, and give up on anything odd
    # (a link, a file bigger than the limit as it is opened, JSON that doesn't parse)
    try {
        $info = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($info.PSIsContainer -or -not (Test-PcPlainItem $info)) { return $null }
        $stream = [IO.File]::Open($info.FullName, 'Open', 'Read', 'ReadWrite, Delete')
        try {
            if ($stream.Length -gt $MaxBytes) { return $null }
            $text = (New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)).ReadToEnd()
        } finally { $stream.Dispose() }
        return $text | ConvertFrom-Json
    } catch { return $null }
}

function Get-PcExtensionName($Manifest, [string]$Folder) {
    # "__MSG_appName__" names are looked up in the extension's default language
    $name = [string]$Manifest.name
    if ($name -match '^__MSG_(.+)__$') {
        $key = $Matches[1]
        # A language code only: anything else would read a file outside the extension
        $lang = [string]$Manifest.default_locale
        if ($lang -notmatch '^[A-Za-z]{2,3}([_-][A-Za-z0-9]{2,8})*$') { return '' }
        $messages = Read-PcJsonShared (Join-Path $Folder ('_locales\{0}\messages.json' -f $lang)) 1MB
        $entry = if ($messages) { @($messages.PSObject.Properties | Where-Object { $_.Name -ieq $key }) | Select-Object -First 1 }
        $name = if ($entry -and $entry.Value.message) { [string]$entry.Value.message } else { '' }
    }
    return $name
}

function Get-PcBrowserExtensions {
    # This account's extensions in Chrome, Edge, Brave and Firefox, read from the profile folders.
    # Shown only: an extension is turned off or removed in the browser itself.
    $local = $script:PcBrowserRoots.Local
    if (-not $local) { $local = [Environment]::GetFolderPath('LocalApplicationData') }
    $roaming = $script:PcBrowserRoots.Roaming
    if (-not $roaming) { $roaming = [Environment]::GetFolderPath('ApplicationData') }
    $list = New-Object System.Collections.Generic.List[object]
    $limits = $script:PcBrowserLimits
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $inTime = { if ($clock.Elapsed.TotalSeconds -gt $limits.Seconds) { throw "browser profiles took longer than $($limits.Seconds) s" } }
    # Local folders only: a profile folder redirected to a server is not read
    foreach ($b in $script:PcChromiumBrowsers) {
        if (-not (Test-PcLocalPath $local)) { break }
        $data = Join-Path $local $b.Folder
        if (-not (Test-Path -LiteralPath $data -PathType Container)) { continue }
        $profiles = @(Get-ChildItem -LiteralPath $data -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { (Test-PcPlainItem $_) -and ($_.Name -eq 'Default' -or $_.Name -like 'Profile *') } | Select-Object -First $limits.Profiles)
        foreach ($p in $profiles) {
            & $inTime
            $root = Join-Path $p.FullName 'Extensions'
            if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
            # Turned off and built-in ones are in the profile's preferences (either file, depending on version)
            $settings = @{}
            foreach ($f in 'Secure Preferences', 'Preferences') {
                $prefs = Read-PcJsonShared (Join-Path $p.FullName $f) 8MB
                if ($prefs -and $prefs.extensions -and $prefs.extensions.settings) {
                    foreach ($e in $prefs.extensions.settings.PSObject.Properties) { if (-not $settings.ContainsKey($e.Name)) { $settings[$e.Name] = $e.Value } }
                }
            }
            $folders = @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue |
                    Where-Object { (Test-PcPlainItem $_) -and $_.Name -match '^[a-p]{32}$' } | Select-Object -First $limits.Extensions)
            foreach ($ext in $folders) {
                & $inTime
                $s = $settings[$ext.Name]
                # Component extensions (5, 10) are part of the browser, not something someone installed
                if ($s -and @(5, 10) -contains ($s.location -as [int])) { continue }
                # Version folders are "1.2.3_0": compared as versions, or "9.0_0" would beat "10.0_0"
                $version = @(Get-ChildItem -LiteralPath $ext.FullName -Directory -Force -ErrorAction SilentlyContinue | Where-Object { Test-PcPlainItem $_ } |
                        Sort-Object { $n = ($_.Name -split '_')[0]; if ($n -notmatch '\.') { $n += '.0' }; $v = $null
                            if ([version]::TryParse($n, [ref]$v)) { $v } else { [version]'0.0' } } -Descending) | Select-Object -First 1
                if (-not $version) { continue }
                $manifest = Read-PcJsonShared (Join-Path $version.FullName 'manifest.json') 4MB
                if (-not $manifest -or $manifest.theme) { continue }
                $name = Get-PcExtensionName $manifest $version.FullName
                if (-not $name) { $name = $ext.Name }
                $off = $s -and (($s.state -as [int]) -eq 0 -and $null -ne $s.state -or @($s.disable_reasons | Where-Object { $_ }).Count -gt 0)
                $list.Add([pscustomobject]@{
                        Id = ('Extension|{0}|{1}|{2}' -f $b.Name, $p.Name, $ext.Name); Kind = 'extension'; Name = $name; Browser = $b.Name
                        Command = ('{0} {1}' -f $ext.Name, $manifest.version); Source = $p.Name; Enabled = -not $off; Publisher = ''; TargetExists = $true
                    })
            }
        }
    }
    $firefox = Join-Path $roaming 'Mozilla\Firefox\Profiles'
    if ((Test-PcLocalPath $roaming) -and (Test-Path -LiteralPath $firefox -PathType Container)) {
        foreach ($p in @(Get-ChildItem -LiteralPath $firefox -Directory -Force -ErrorAction SilentlyContinue | Where-Object { Test-PcPlainItem $_ } | Select-Object -First $limits.Profiles)) {
            & $inTime
            $json = Read-PcJsonShared (Join-Path $p.FullName 'extensions.json') 4MB
            if (-not $json) { continue }
            # Only what the person installed in that profile; Firefox's own add-ons are "app-builtin"/"app-system"
            foreach ($a in @($json.addons | Where-Object { $_ -and $_.type -eq 'extension' -and $_.location -eq 'app-profile' } | Select-Object -First $limits.AddOns)) {
                $name = if ($a.defaultLocale -and $a.defaultLocale.name) { [string]$a.defaultLocale.name } else { [string]$a.id }
                $list.Add([pscustomobject]@{
                        Id = ('Extension|Firefox|{0}|{1}' -f $p.Name, $a.id); Kind = 'extension'; Name = $name; Browser = 'Firefox'
                        Command = ('{0} {1}' -f $a.id, $a.version); Source = $p.Name; Enabled = [bool]$a.active; Publisher = ''; TargetExists = $true
                    })
            }
        }
    }
    return @($list | Sort-Object Browser, { $_.Name.ToLowerInvariant() })
}

function Get-PcStartupEntries {
    # The Startup page: programs and tasks (can be turned off here), then services and browser
    # extensions (shown only). Each part is read on its own; one that fails leaves the rest.
    $entries = @()
    $failed = @()
    try { $entries += @(Get-PcStartupItems | ForEach-Object { $_ | Add-Member -NotePropertyName Kind -NotePropertyValue 'program' -PassThru }) } catch { $failed += 'program'; Write-PcLog "Startup programs not read: $($_.Exception.Message)" 'Warn' }
    try { $entries += @(Get-PcStartupTasks) } catch { $failed += 'task'; Write-PcLog "Startup tasks not read: $($_.Exception.Message)" 'Warn' }
    try { $entries += @(Get-PcStartupServices) } catch { $failed += 'service'; Write-PcLog "Startup services not read: $($_.Exception.Message)" 'Warn' }
    # Extensions live in the signed-in person's profile: an administrator account running PitCrew
    # for someone else would read its own, so they are skipped then
    $otherUser = try { [bool](Test-PcUserMismatch) } catch { $true }
    if (-not $otherUser) {
        try { $entries += @(Get-PcBrowserExtensions) } catch { $failed += 'extension'; Write-PcLog "Browser extensions not read: $($_.Exception.Message)" 'Warn' }
    }
    [pscustomobject]@{ Entries = @($entries); Failed = @($failed); ExtensionsSkipped = [bool]$otherUser }
}

function Set-PcStartupItemEnabled {
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][bool]$Enabled)
    if ($Id.StartsWith('Task|', [StringComparison]::Ordinal)) {
        # Scheduled task: turned on or off as Task Scheduler does, never deleted. Only a task found
        # again in the list, by exact path and name, and checked again there
        $parts = $Id -split '\|', 3
        if ($parts.Count -ne 3 -or -not (Test-PcStartupTaskPath $parts[1]) -or -not (Test-PcStartupTaskName $parts[2])) { throw "Invalid startup item id: $Id" }
        $match = @(Get-PcScheduledTasks | Where-Object {
                [string]::Equals([string]$_.TaskPath, $parts[1], [StringComparison]::OrdinalIgnoreCase) -and
                [string]::Equals([string]$_.TaskName, $parts[2], [StringComparison]::OrdinalIgnoreCase) })
        if ($match.Count -ne 1 -or -not (Test-PcStartupTaskPath $match[0].TaskPath)) { throw (Get-PcText 'startup.taskGone') }
        Set-PcStartupTaskEnabled $match[0] $Enabled
        Write-PcLog ("Startup task {0}{1}: {2}" -f $match[0].TaskPath, $match[0].TaskName, $(if ($Enabled) { 'enabled' } else { 'disabled' }))
        return
    }
    $parts = $Id -split '\|', 3
    if ($parts.Count -ne 3 -or $parts[0] -notin 'HKCU', 'HKLM' -or $parts[1] -notin 'Run', 'Run32', 'StartupFolder' -or -not $parts[2]) {
        throw "Invalid startup item id: $Id"
    }
    $hive, $kind, $name = $parts
    if ($kind -eq 'Run32' -and $hive -ne 'HKLM') { throw "Invalid startup item id: $Id" }
    # Same rule as the tweak engine: a redirected registry (tests) skips the admin and account checks
    if (-not $Pc.RegistryRedirect) {
        if ($hive -eq 'HKLM' -and -not (Test-PcAdmin)) { throw (Get-PcText 'error.needsAdmin') }
        if ($hive -eq 'HKCU' -and (Test-PcUserMismatch)) { throw (Get-PcText 'error.otherUser') }
    }
    $data = New-Object byte[] 12
    $data[0] = if ($Enabled) { 2 } else { 3 }
    if (-not $Enabled) { [BitConverter]::GetBytes([DateTime]::UtcNow.ToFileTimeUtc()).CopyTo($data, 4) }
    [void](Set-PcRegistryValue (Get-PcStartupApprovedPath $hive $kind) $name 'Binary' $data)
    Write-PcLog ("Startup item {0}: {1}" -f $Id, $(if ($Enabled) { 'enabled' } else { 'disabled' }))
}
