# Weekly cleanup (src\Modules\Schedule.ps1). Dot-sourced by tests\Run-Tests.ps1. No task is ever
# registered: the real register and unregister calls refuse under the test redirect, reading the
# real Task Scheduler is replaced by plain data, and the registering logic runs against a Task
# Scheduler kept in memory (New-FakeTs). The checks run against folders made under the test data.

$script:ScSaved = @{}
foreach ($name in 'Get-PcInstalledRoot', 'Test-PcAdmin', 'Get-PcInteractiveUserSid', 'Test-PcUserMismatch', 'Get-PcCurrentUserSid', 'Test-PcPathTrusted',
    'Register-PcScheduleTasks', 'Unregister-PcScheduleTasks', 'Invoke-PcCleanup', 'Get-PcScheduleTasks') {
    $script:ScSaved[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock
}
$script:ScMe = Get-PcCurrentUserSid
$script:ScRoot = Join-Path $testData 'schedule\Program Files\PitCrew'
$script:ScUntrusted = @()
$script:ScRegistered = @()
$script:ScUnregistered = 0
$script:ScCleaned = @()
$script:ScAdmin = $true
$script:ScRunAs = $script:ScMe
$script:ScInteractive = $script:ScMe
$script:ScFolder = $null

# Descriptors as Task Scheduler gives them on a real PC: the top folder (everyone may add to it, and
# what is made inside inherits that), \Microsoft, and folders other programs made there
$script:ScTopSddl = 'O:SYD:PAI(A;CI;FA;;;BA)(A;OI;0x1f019f;;;BA)(A;CI;FA;;;SY)(A;OI;0x1f019f;;;SY)(A;CI;FW;;;AU)(A;CI;FW;;;NS)(A;CI;FW;;;LS)(A;OICIIO;FA;;;CO)'
$script:ScMicrosoftSddl = 'O:SYD:PAI(A;CI;FA;;;BA)(A;OI;0x1f019f;;;BA)(A;CI;FA;;;SY)(A;OI;0x1f019f;;;SY)(A;OICI;FR;;;AU)(A;OICI;FR;;;LS)(A;OICI;FR;;;NS)(A;OICIIO;FA;;;CO)'
$script:ScAdminMadeSddl = 'O:BAD:AI(A;CIID;FA;;;BA)(A;OIIOID;0x1f019f;;;BA)(A;CIID;FA;;;SY)(A;OIIOID;0x1f019f;;;SY)(A;CIID;FW;;;AU)(A;CIID;FW;;;NS)(A;CIID;FW;;;LS)(A;OICIIOID;FA;;;CO)'
$script:ScUserMadeSddl = "O:$($script:ScMe)D:AI(A;CIID;FA;;;BA)(A;CIID;FA;;;SY)(A;CIID;FW;;;AU)(A;ID;FA;;;$($script:ScMe))(A;OICIIOID;FA;;;CO)"

function New-ScTask($Part, [string]$UserId, [bool]$Enabled = $true, $LastRun = $null, [int64]$LastResult = 267011, $NextRun = $null, [string]$Sddl, $Actions) {
    # A registered task as Get-PcScheduleTasks gives it, by default exactly what PitCrew registers
    # for $Part, with the principal's read entry Task Scheduler adds
    if (-not $UserId) { $UserId = $Part.Sid }
    if (-not $Sddl) { $Sddl = $Part.Sddl + "(A;;FR;;;$($Part.Sid))" }
    if ($null -eq $Actions) { $Actions = @([pscustomobject]@{ Type = 0; Path = $Part.Execute; Arguments = $Part.Arguments; WorkingDirectory = $Part.WorkingDirectory }) }
    [pscustomobject]@{
        Name = $Part.Name; Enabled = $Enabled; LastRun = $LastRun; LastResult = $LastResult; NextRun = $NextRun
        Actions = @($Actions); UserId = $UserId; LogonType = $Part.LogonType; RunLevel = $Part.RunLevel; Sddl = $Sddl
    }
}

function New-ScFolder([object[]]$Tasks = @(), [string]$Sddl = $script:PcScheduleFolderSddl, [int]$Folders = 0) {
    [pscustomobject]@{ Exists = $true; Sddl = $Sddl; Folders = $Folders; Tasks = @($Tasks) }
}

# --- A Task Scheduler in memory, with the part of the COM interface Schedule.ps1 uses -------------

function New-FakeTs {
    # Folders by path, each with its descriptor, its tasks (by name) and how many folders it holds.
    # AddAce: an entry the service adds to every task it registers (one that misbehaves).
    # FolderSddl: what CreateFolder really sets ($null: what it was given). KeepSd: SetSecurityDescriptor does nothing.
    $script:Fts = @{ Folders = @{ '\' = @{ Sddl = $script:ScTopSddl; Tasks = [ordered]@{}; Sub = 0 } }; Log = New-Object System.Collections.Generic.List[string]
        AddAce = ''; FolderSddl = $null; KeepSd = $false }
    $service = [pscustomobject]@{}
    $service | Add-Member ScriptMethod GetFolder {
        param($Path)
        if (-not $script:Fts.Folders.Contains($Path)) { throw (New-Object Runtime.InteropServices.COMException 'fake: not found', -2147024894) }
        New-FtsFolder $Path
    }
    $service | Add-Member ScriptMethod NewTask { param($Flags) New-FtsDefinition }
    $service
}

function Add-FtsFolder([string]$Path, [string]$Sddl, [object[]]$Tasks = @(), [int]$Sub = 0) {
    $byName = [ordered]@{}
    foreach ($t in $Tasks) { $byName[$t.Name] = $t }
    $script:Fts.Folders[$Path] = @{ Sddl = $Sddl; Tasks = $byName; Sub = $Sub }
}

function New-FtsTask([string]$Name, $Definition, [string]$Sddl) {
    $t = [pscustomobject]@{ Name = $Name; Enabled = $true; LastRunTime = [datetime]'1999-11-30'; LastTaskResult = 267011; NextRunTime = [datetime]'1899-12-30'; Definition = $Definition; Sddl = $Sddl }
    $t | Add-Member ScriptMethod GetSecurityDescriptor { param($Info) $this.Sddl }
    $t
}

function New-FtsFolder([string]$Path) {
    $f = [pscustomobject]@{ Path = $Path }
    $f | Add-Member ScriptMethod GetSecurityDescriptor { param($Info) $script:Fts.Folders[$this.Path].Sddl }
    $f | Add-Member ScriptMethod SetSecurityDescriptor {
        param($Sddl, $Flags)
        $script:Fts.Log.Add("set sd $($this.Path)")
        if (-not $script:Fts.KeepSd) { $script:Fts.Folders[$this.Path].Sddl = $Sddl }
    }
    $f | Add-Member ScriptMethod GetTasks { param($Flags) , @($script:Fts.Folders[$this.Path].Tasks.Values) }
    $f | Add-Member ScriptMethod GetFolders { param($Flags) , @(for ($i = 0; $i -lt $script:Fts.Folders[$this.Path].Sub; $i++) { $i }) }
    $f | Add-Member ScriptMethod GetTask {
        param($Name)
        $t = $script:Fts.Folders[$this.Path].Tasks[$Name]
        if (-not $t) { throw (New-Object Runtime.InteropServices.COMException 'fake: not found', -2147024894) }
        $t
    }
    $f | Add-Member ScriptMethod DeleteTask {
        param($Name, $Flags)
        $script:Fts.Log.Add("delete task $Name")
        $script:Fts.Folders[$this.Path].Tasks.Remove($Name)
    }
    $f | Add-Member ScriptMethod RegisterTaskDefinition {
        param($Name, $Definition, $Flags, $UserId, $Password, $LogonType, $Sddl)
        $tasks = $script:Fts.Folders[$this.Path].Tasks
        if ($tasks.Contains($Name)) { throw (New-Object Runtime.InteropServices.COMException 'fake: exists', -2147024713) }
        $script:Fts.Log.Add("register $Name flags $Flags as $UserId logon $LogonType")
        $sid = (New-Object Security.Principal.NTAccount $UserId).Translate([Security.Principal.SecurityIdentifier]).Value
        # Kept as Task Scheduler keeps it: the account by name, a read entry for it added
        $kept = [pscustomobject]@{
            Actions   = @($Definition.Actions.List)
            Triggers  = @($Definition.Triggers.List)
            Settings  = $Definition.Settings
            Principal = [pscustomobject]@{ UserId = ($UserId -split '\\')[-1]; LogonType = $LogonType; RunLevel = $Definition.Principal.RunLevel }
            Flags     = $Flags
        }
        $tasks[$Name] = New-FtsTask $Name $kept ($Sddl + "(A;;FR;;;$sid)" + $script:Fts.AddAce)
        $tasks[$Name]
    }
    $f | Add-Member ScriptMethod CreateFolder {
        param($Name, $Sddl)
        $path = $this.Path.TrimEnd('\') + '\' + $Name
        if ($script:Fts.Folders.Contains($path)) { throw (New-Object Runtime.InteropServices.COMException 'fake: exists', -2147024713) }
        $script:Fts.Log.Add("create folder $path")
        Add-FtsFolder $path $(if ($script:Fts.FolderSddl) { $script:Fts.FolderSddl } else { $Sddl })
        New-FtsFolder $path
    }
    $f | Add-Member ScriptMethod DeleteFolder {
        param($Name, $Flags)
        $path = $this.Path.TrimEnd('\') + '\' + $Name
        $target = $script:Fts.Folders[$path]
        if ($target.Tasks.Count -or $target.Sub) { throw (New-Object Runtime.InteropServices.COMException 'fake: not empty', -2147024751) }
        $script:Fts.Log.Add("delete folder $path")
        $script:Fts.Folders.Remove($path)
    }
    $f
}

function New-FtsDefinition {
    $actions = [pscustomobject]@{ List = New-Object System.Collections.ArrayList }
    $actions | Add-Member ScriptMethod Create { param($Type) $a = [pscustomobject]@{ Type = $Type; Path = $null; Arguments = $null; WorkingDirectory = $null }; [void]$this.List.Add($a); $a }
    $triggers = [pscustomobject]@{ List = New-Object System.Collections.ArrayList }
    $triggers | Add-Member ScriptMethod Create { param($Type) $t = [pscustomobject]@{ Type = $Type; StartBoundary = $null; DaysOfWeek = 0; WeeksInterval = 0 }; [void]$this.List.Add($t); $t }
    [pscustomobject]@{
        RegistrationInfo = [pscustomobject]@{ Author = $null; Description = $null }
        Principal        = [pscustomobject]@{ LogonType = 0; RunLevel = 0 }
        Settings         = [pscustomobject]@{ Enabled = $false; StartWhenAvailable = $false; MultipleInstances = 0; ExecutionTimeLimit = $null }
        Triggers         = $triggers
        Actions          = $actions
    }
}

try {
    New-Item -ItemType Directory -Force -Path (Join-Path $script:ScRoot 'src\Modules') | Out-Null
    foreach ($f in 'PitCrew.ps1', 'src\Load.ps1', 'src\Modules\Cleanup.ps1') { Set-Content -LiteralPath (Join-Path $script:ScRoot $f) -Value '#' }
    function script:Get-PcInstalledRoot { $script:ScRoot }
    function script:Test-PcAdmin { $script:ScAdmin }
    function script:Get-PcInteractiveUserSid { $script:ScInteractive }
    function script:Test-PcUserMismatch { $false }
    function script:Get-PcCurrentUserSid { $script:ScRunAs }
    # Trusted unless the test names it; the real check is covered by its own tests
    function script:Test-PcPathTrusted([string]$Path) { -not ($script:ScUntrusted | Where-Object { $Path -like $_ }) }
    function script:Register-PcScheduleTasks($Parts) { $script:ScRegistered += , @($Parts) }
    function script:Unregister-PcScheduleTasks { $script:ScUnregistered++ }
    function script:Invoke-PcCleanup([string[]]$Ids) { $script:ScCleaned += , $Ids; foreach ($i in $Ids) { [pscustomobject]@{ Id = $i; FreedBytes = [int64]100; InUse = 0; Error = $null } } }
    function script:Get-PcScheduleTasks { if ($script:ScFolder) { $script:ScFolder } else { [pscustomobject]@{ Exists = $false; Sddl = $null; Folders = 0; Tasks = @() } } }

    Test-Case 'weekly cleanup: only the installed copy, in a folder only administrators change, can be scheduled' {
        $script:ScUntrusted = @()
        Assert-Equal $null (Get-PcScheduleBlocker $script:ScRoot) 'the installed copy can'
        Assert-Equal 'notInstalled' (Get-PcScheduleBlocker (Join-Path $testData 'elsewhere')) 'a copy elsewhere (Downloads, Documents) cannot'
        Assert-Equal 'notInstalled' (Get-PcScheduleBlocker '') 'no root'
        $script:ScUntrusted = @('*\src\Modules\Cleanup.ps1')
        Assert-Equal 'untrustedFolder' (Get-PcScheduleBlocker $script:ScRoot) 'one module someone else can change is enough'
        $script:ScUntrusted = @('*\src\Modules')
        Assert-Equal 'untrustedFolder' (Get-PcScheduleBlocker $script:ScRoot) 'a folder too'
        $script:ScUntrusted = @($Pc.DataDir)
        Assert-Equal 'untrustedData' (Get-PcScheduleBlocker $script:ScRoot) 'the data folder'
        $script:ScUntrusted = @()
        $script:ScAdmin = $false
        Assert-Equal 'needsAdmin' (Get-PcScheduleBlocker $script:ScRoot) 'administrator'
        $script:ScAdmin = $true
        $script:ScInteractive = 'S-1-5-21-1-2-3-1001'
        Assert-Equal 'otherUser' (Get-PcScheduleBlocker $script:ScRoot) 'another account signed in to the desktop'
        # The person's own task is registered for this account: not knowing who is signed in refuses too
        $script:ScInteractive = $null
        Assert-Equal 'unknownUser' (Get-PcScheduleBlocker $script:ScRoot) 'the signed-in account could not be confirmed'
        $script:ScInteractive = $script:ScMe
    }

    Test-Case 'weekly cleanup: two tasks, Windows'' Temp as SYSTEM and the person''s own without administrator rights, never elevated as a person' {
        $parts = @(Get-PcScheduleParts $script:ScRoot $script:ScMe)
        Assert-Equal 'Windows|User' (($parts | ForEach-Object Part) -join '|') 'parts'
        $windows, $user = $parts
        $powershell = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -ScheduledCleanup' -f (Join-Path $script:ScRoot 'PitCrew.ps1')
        foreach ($p in $parts) {
            Assert-Equal $powershell $p.Execute "$($p.Part): Windows PowerShell from System32"
            Assert-Equal $arguments $p.Arguments "$($p.Part): fixed arguments"
            Assert-Equal ([Environment]::SystemDirectory) $p.WorkingDirectory "$($p.Part): started in System32"
            Assert-True (Test-PcScheduleSecurity $p.Sddl $p.Readers) "$($p.Part): its own permissions let only SYSTEM and Administrators change it"
        }
        Assert-Equal 'Weekly cleanup (Windows)|S-1-5-18|5|1' ('{0}|{1}|{2}|{3}' -f $windows.Name, $windows.Sid, $windows.LogonType, $windows.RunLevel) 'Windows'' Temp: SYSTEM, service logon, highest'
        Assert-Equal "Weekly cleanup ($($script:ScMe))|$($script:ScMe)|3|0" ('{0}|{1}|{2}|{3}' -f $user.Name, $user.Sid, $user.LogonType, $user.RunLevel) 'own Temp: the account, while signed in, without administrator rights'
        Assert-True (-not (Test-PcScheduleSecurity $user.Sddl $windows.Readers)) 'the account''s rights on its own task are not allowed on the SYSTEM one'
        Assert-True (Test-PcScheduleTaskName $windows.Name) 'named as a weekly cleanup task'
        Assert-True (Test-PcScheduleTaskName $user.Name) 'named as a weekly cleanup task'
        Assert-True ((Test-PcScheduleTaskName 'Weekly cleanup') -and -not (Test-PcScheduleTaskName 'Something else') -and -not (Test-PcScheduleTaskName 'Weekly cleanup (x)')) 'other names'

        $script:ScRegistered = @()
        $saved = $Pc.Root
        $Pc.Root = $script:ScRoot
        try { Enable-PcScheduledCleanup } finally { $Pc.Root = $saved }
        Assert-Equal 1 $script:ScRegistered.Count 'registered once'
        Assert-Equal "Weekly cleanup (Windows)|Weekly cleanup ($($script:ScMe))" (($script:ScRegistered[0] | ForEach-Object Name) -join '|') 'both tasks in one call'
        $threw = $false
        try { Enable-PcScheduledCleanup } catch { $threw = $_.Exception.Message -eq (Get-PcText 'schedule.blocked.notInstalled') }
        Assert-True $threw 'this test copy is not the installed one, so it is refused with the reason'
        Assert-Equal 1 $script:ScRegistered.Count 'and nothing registered'
        $script:ScUnregistered = 0
        Disable-PcScheduledCleanup
        Assert-Equal 1 $script:ScUnregistered 'turning it off removes them'
    }

    Test-Case 'weekly cleanup: the run cleans by the account it runs as, never elevated as a person, and nothing from anywhere else' {
        $script:ScCleaned = @()
        $script:ScRunAs = 'S-1-5-18'
        $run = Invoke-PcScheduledCleanup -Root $script:ScRoot
        Assert-True ($run.Ran -and $run.Part -eq 'Windows') 'as SYSTEM'
        Assert-Equal 'windows-temp' ($script:ScCleaned[-1] -join ',') 'Windows'' Temp only'
        $script:ScRunAs = $script:ScMe
        $script:ScAdmin = $false
        $run = Invoke-PcScheduledCleanup -Root $script:ScRoot
        Assert-True ($run.Ran -and $run.Part -eq 'User') 'as the person, without administrator rights'
        Assert-Equal 'user-temp' ($script:ScCleaned[-1] -join ',') 'their own Temp only'
        # Elevated as a person (what the first version's task did): the account's own settings would steer it
        $script:ScAdmin = $true
        $script:ScCleaned = @()
        $run = Invoke-PcScheduledCleanup -Root $script:ScRoot
        Assert-True (-not $run.Ran -and $run.Reason -eq 'elevatedUser' -and $script:ScCleaned.Count -eq 0) 'elevated as a person deletes nothing'
        $script:ScRunAs = 'S-1-5-18'
        $run = Invoke-PcScheduledCleanup -Root (Join-Path $testData 'elsewhere')
        Assert-True (-not $run.Ran -and $run.Reason -eq 'notInstalled' -and $script:ScCleaned.Count -eq 0) 'a copy elsewhere deletes nothing'
        $script:ScUntrusted = @('*\PitCrew.ps1')
        $run = Invoke-PcScheduledCleanup -Root $script:ScRoot
        Assert-True (-not $run.Ran -and $run.Reason -eq 'untrustedFolder' -and $script:ScCleaned.Count -eq 0) 'a PitCrew.ps1 someone else can change deletes nothing'
        $script:ScUntrusted = @($Pc.DataDir)
        $run = Invoke-PcScheduledCleanup -Root $script:ScRoot
        Assert-True (-not $run.Ran -and $run.Reason -eq 'untrustedData' -and $script:ScCleaned.Count -eq 0) 'as SYSTEM, a data folder someone else can change deletes nothing'
        $script:ScUntrusted = @()
        $script:ScRunAs = $script:ScMe
    }

    Test-Case 'weekly cleanup: permissions only SYSTEM and Administrators can change, as Task Scheduler writes them' {
        # Folders
        Assert-True (-not (Test-PcScheduleSecurity $script:ScTopSddl -Folder)) 'the top folder: everyone may add to it'
        Assert-True (-not (Test-PcScheduleSecurity $script:ScAdminMadeSddl -Folder)) 'a folder made with defaults inherits that, even made by an administrator'
        Assert-True (-not (Test-PcScheduleSecurity $script:ScUserMadeSddl -Folder)) 'a folder another account made and owns'
        Assert-True (Test-PcScheduleSecurity $script:ScMicrosoftSddl -Folder) '\Microsoft: only read for everyone else'
        Assert-True (Test-PcScheduleSecurity $script:PcScheduleFolderSddl -Folder) 'PitCrew''s own'
        Assert-True (-not (Test-PcScheduleSecurity "O:$($script:ScMe)D:P(A;;FA;;;SY)(A;;FA;;;BA)" -Folder)) 'owned by a person (they could change the permissions)'
        Assert-True (-not (Test-PcScheduleSecurity 'O:BAD:P(A;;FA;;;SY)(A;OICIIO;FW;;;AU)' -Folder)) 'a right only what is made inside would inherit'
        # Tasks
        $windows, $user = @(Get-PcScheduleParts $script:ScRoot $script:ScMe)
        Assert-True (Test-PcScheduleSecurity ($windows.Sddl + '(A;;FR;;;SY)') $windows.Readers) 'with the read entry Task Scheduler adds for SYSTEM'
        Assert-True (Test-PcScheduleSecurity 'O:BAD:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GR;;;AU)' $windows.Readers) 'generic rights count as the file rights they stand for'
        Assert-True (Test-PcScheduleSecurity 'O:SYD:(A;;FA;;;BA)(A;;FA;;;SY)(A;ID;FR;;;AU)' $windows.Readers) 'inherited read entries are fine'
        Assert-True (-not (Test-PcScheduleSecurity ($windows.Sddl + "(A;;FA;;;$($script:ScMe))") $windows.Readers)) 'the person''s own account may not change the SYSTEM task (UAC would not stand in the way)'
        Assert-True (-not (Test-PcScheduleSecurity ($windows.Sddl + '(A;;GW;;;AU)') $windows.Readers)) 'nor may everyone'
        Assert-True (-not (Test-PcScheduleSecurity ($windows.Sddl + '(A;;0x1200a9;;;AU)') $windows.Readers)) 'nor run it on demand'
        Assert-True (-not (Test-PcScheduleSecurity ($windows.Sddl -replace '^O:BA', "O:$($script:ScMe)") $windows.Readers)) 'nor own it'
        Assert-True (Test-PcScheduleSecurity ($user.Sddl + "(A;;FR;;;$($script:ScMe))") $user.Readers) 'the person''s own task: they may read and run it'
        Assert-True (-not (Test-PcScheduleSecurity ($user.Sddl + "(A;;FW;;;$($script:ScMe))") $user.Readers)) 'but not change it'
        foreach ($bad in 'O:BAD:NO_ACCESS_CONTROL', '', 'not sddl') { Assert-True (-not (Test-PcScheduleSecurity $bad $windows.Readers)) "unreadable: '$bad'" }
    }

    Test-Case 'weekly cleanup: a task counts as PitCrew''s only when it is exactly what PitCrew registers' {
        $windows, $user = @(Get-PcScheduleParts $script:ScRoot $script:ScMe)
        Assert-True (Test-PcScheduleTaskOurs (New-ScTask $windows) $windows) 'as registered'
        # Task Scheduler gives the account back by name, in the language of Windows
        $systemName = (New-Object Security.Principal.SecurityIdentifier 'S-1-5-18').Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]
        $myName = (New-Object Security.Principal.SecurityIdentifier $script:ScMe).Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]
        Assert-True (Test-PcScheduleTaskOurs (New-ScTask $windows -UserId $systemName) $windows) "SYSTEM by name ($systemName)"
        Assert-True (Test-PcScheduleTaskOurs (New-ScTask $user -UserId $myName) $user) "the account by name ($myName)"
        $second = [pscustomobject]@{ Type = 0; Path = 'C:\Users\Public\x.exe'; Arguments = ''; WorkingDirectory = '' }
        $first = [pscustomobject]@{ Type = 0; Path = $windows.Execute; Arguments = $windows.Arguments; WorkingDirectory = $windows.WorkingDirectory }
        Assert-True (-not (Test-PcScheduleTaskOurs (New-ScTask $windows -Actions @($first, $second)) $windows)) 'a second program'
        Assert-True (-not (Test-PcScheduleTaskOurs (New-ScTask $windows -Actions @()) $windows)) 'no program'
        $other = [pscustomobject]@{ Type = 0; Path = $windows.Execute; Arguments = $windows.Arguments + ' -Apply x'; WorkingDirectory = $windows.WorkingDirectory }
        Assert-True (-not (Test-PcScheduleTaskOurs (New-ScTask $windows -Actions @($other)) $windows)) 'other arguments'
        Assert-True (-not (Test-PcScheduleTaskOurs (New-ScTask $windows -UserId $script:ScMe) $windows)) 'another account'
        $elevated = New-ScTask $user
        $elevated.RunLevel = 1
        Assert-True (-not (Test-PcScheduleTaskOurs $elevated $user)) 'the person''s task elevated'
        $logon = New-ScTask $windows
        $logon.LogonType = 3
        Assert-True (-not (Test-PcScheduleTaskOurs $logon $windows)) 'another logon'
        Assert-True (-not (Test-PcScheduleTaskOurs (New-ScTask $windows -Sddl ($windows.Sddl + "(A;;FA;;;$($script:ScMe))")) $windows)) 'permissions the person could use to change it'
        $unread = New-ScTask $windows
        $unread.Sddl = $null
        Assert-True (-not (Test-PcScheduleTaskOurs $unread $windows)) 'permissions that could not be read'
    }

    Test-Case 'weekly cleanup: the state the Cleanup page shows' {
      # As the installed copy, so nothing blocks turning it on unless a test says so
      $savedRoot = $Pc.Root
      $Pc.Root = $script:ScRoot
      try {
        $windows, $user = @(Get-PcScheduleParts $script:ScRoot $script:ScMe)
        $names = @('On', 'Registered', 'LastRun', 'LastResult', 'NextRun', 'Blocker')
        $script:ScFolder = $null
        $s = Get-PcScheduleState
        Assert-Equal ($names -join '|') ((@($s.PSObject.Properties.Name) | Select-Object -First 6) -join '|') 'the card''s fields first, as before'
        Assert-True (-not $s.On -and -not $s.Registered -and $s.Ours -and $null -eq $s.LastRun -and $null -eq $s.NextRun -and $null -eq $s.Blocker) 'nothing there'
        Assert-Equal 2 @($s.Parts | Where-Object { $_.Mine -and -not $_.Registered }).Count 'both of this account''s tasks missing'

        $sunday = [datetime]'2026-11-29 12:00'
        $monday = [datetime]'2026-11-30 09:00'
        $next = [datetime]'2026-12-06 12:00'
        $script:ScFolder = New-ScFolder @((New-ScTask $windows -LastRun $sunday -LastResult 0 -NextRun $next), (New-ScTask $user -LastRun $monday -LastResult 3 -NextRun $next))
        $s = Get-PcScheduleState
        Assert-True ($s.On -and $s.Registered -and $s.Ours) 'both there, PitCrew''s own and enabled'
        Assert-Equal 'Skipped|3' ('{0}|{1}' -f $s.LastOutcome, $s.LastResult) 'the worse of the two last runs'
        Assert-Equal $monday $s.LastRun 'and when it ran'
        Assert-Equal $next $s.NextRun 'next run'
        Assert-Equal $null $s.SkipReason 'nothing explains the skip now'
        # The reason shows while it is on, and explains a skip
        $script:ScUntrusted = @($Pc.DataDir)
        $s = Get-PcScheduleState
        Assert-True ($s.On -and $s.Blocker -eq 'untrustedData' -and $s.SkipReason -eq 'untrustedData') 'blocker shown while on, and as the reason for the skip'
        $script:ScUntrusted = @()

        $script:ScFolder = New-ScFolder @((New-ScTask $windows -LastRun $sunday -LastResult 2147942405), (New-ScTask $user -LastRun $monday -LastResult 0))
        $s = Get-PcScheduleState
        Assert-Equal 'Failed|2147942405' ('{0}|{1}' -f $s.LastOutcome, $s.LastResult) 'a failure (access denied) outranks a success'
        Assert-Equal $sunday $s.LastRun 'with its own date'
        $script:ScFolder = New-ScFolder @((New-ScTask $windows), (New-ScTask $user))
        Assert-Equal $null (Get-PcScheduleState).LastOutcome 'not run yet'
        $script:ScFolder = New-ScFolder @((New-ScTask $windows -LastRun $sunday -LastResult 1), (New-ScTask $user -LastRun $sunday -LastResult 267009))
        Assert-Equal 'Errors' (Get-PcScheduleState).LastOutcome 'errors outrank a run in progress'

        $script:ScFolder = New-ScFolder @((New-ScTask $windows), (New-ScTask $user -Enabled $false))
        $s = Get-PcScheduleState
        Assert-True (-not $s.On -and $s.Registered -and $s.Ours) 'one of them disabled: off'
        $script:ScFolder = New-ScFolder @(New-ScTask $windows)
        Assert-True (-not (Get-PcScheduleState).On) 'only Windows'' task: off for this account'

        $tampered = New-ScTask $user
        $tampered.RunLevel = 1
        $script:ScFolder = New-ScFolder @((New-ScTask $windows), $tampered)
        $s = Get-PcScheduleState
        Assert-True (-not $s.On -and $s.Registered -and -not $s.Ours) 'a task changed to run elevated is not PitCrew''s'
        Assert-True (-not ($s.Parts | Where-Object Part -eq 'User').Ours) 'and the part says which'

        $legacy = [pscustomobject]@{ Name = 'Weekly cleanup'; Enabled = $true; LastRun = $null; LastResult = 267011; NextRun = $next
            Actions = @([pscustomobject]@{ Type = 0; Path = $windows.Execute; Arguments = $windows.Arguments; WorkingDirectory = '' }); UserId = $script:ScMe; LogonType = 3; RunLevel = 1; Sddl = $null }
        $script:ScFolder = New-ScFolder @($legacy)
        $s = Get-PcScheduleState
        Assert-True (-not $s.On -and $s.Registered -and -not $s.Ours) 'the first version''s task: there, not PitCrew''s'
        Assert-Equal 'Legacy' (@($s.Parts | Where-Object Registered)[0].Part) 'shown as the first version''s'
        Assert-Equal $null $s.NextRun 'its runs are not this account''s'

        # The same tasks in a folder everyone may change can't be vouched for
        $script:ScFolder = New-ScFolder @((New-ScTask $windows), (New-ScTask $user)) -Sddl $script:ScAdminMadeSddl
        $s = Get-PcScheduleState
        Assert-True (-not $s.On -and -not $s.Ours -and $null -eq $s.Blocker) 'not PitCrew''s; turning on can make the folder again'
        $foreign = [pscustomobject]@{ Name = 'Updater'; Enabled = $true; LastRun = $null; LastResult = 0; NextRun = $null; Actions = @(); UserId = $script:ScMe; LogonType = 3; RunLevel = 0; Sddl = $null }
        $script:ScFolder = New-ScFolder @((New-ScTask $windows), $foreign) -Sddl $script:ScUserMadeSddl
        Assert-Equal 'taskFolder' (Get-PcScheduleState).Blocker 'a folder someone else made, holding something else: can''t be turned on'
        Assert-True (-not ((Get-PcScheduleState).Parts | Where-Object Name -eq 'Updater')) 'and other tasks are not listed'

        # Another account's own task: listed, checked for that account, not this one's
        $otherSid = 'S-1-5-21-1-2-3-1002'
        $otherPart = @(Get-PcScheduleParts $script:ScRoot $otherSid)[1]
        $script:ScFolder = New-ScFolder @((New-ScTask $windows), (New-ScTask $user), (New-ScTask $otherPart))
        $s = Get-PcScheduleState
        Assert-True ($s.On -and $s.Ours) 'still on and PitCrew''s'
        $theirs = $s.Parts | Where-Object Sid -eq $otherSid
        Assert-True ($theirs -and -not $theirs.Mine -and $theirs.Ours -and $theirs.Registered) 'the other account''s task, PitCrew''s own'
      } finally {
        $Pc.Root = $savedRoot
        $script:ScFolder = $null
        $script:ScUntrusted = @()
      }
    }

    Test-Case 'weekly cleanup: registering makes the folder safe first, checks every task back, and is all or nothing' {
        $parts = @(Get-PcScheduleParts $script:ScRoot $script:ScMe)
        $windows, $user = $parts
        # A clean PC
        $ts = New-FakeTs
        Set-PcScheduleTasks $ts $parts
        Assert-True ($script:Fts.Log -contains 'create folder \PitCrew') 'folder made'
        Assert-Equal $script:PcScheduleFolderSddl $script:Fts.Folders['\PitCrew'].Sddl 'with PitCrew''s permissions'
        $tasks = $script:Fts.Folders['\PitCrew'].Tasks
        Assert-Equal "Weekly cleanup (Windows)|Weekly cleanup ($($script:ScMe))" (@($tasks.Keys) -join '|') 'both tasks'
        $sys = $tasks['Weekly cleanup (Windows)'].Definition
        Assert-Equal 'S-1-5-18|5|1|2' ('{0}|{1}|{2}|{3}' -f (ConvertTo-PcSid $sys.Principal.UserId), $sys.Principal.LogonType, $sys.Principal.RunLevel, $sys.Flags) 'SYSTEM, service logon, highest, created (not updated)'
        $mine = $tasks["Weekly cleanup ($($script:ScMe))"].Definition
        Assert-Equal "$($script:ScMe)|3|0" ('{0}|{1}|{2}' -f (ConvertTo-PcSid $mine.Principal.UserId), $mine.Principal.LogonType, $mine.Principal.RunLevel) 'the account, while signed in, without administrator rights'
        Assert-True ($tasks['Weekly cleanup (Windows)'].Sddl.StartsWith($windows.Sddl) -and $tasks["Weekly cleanup ($($script:ScMe))"].Sddl.StartsWith($user.Sddl)) 'each with its own permissions'
        $trigger = $sys.Triggers[0]
        Assert-True ($trigger.Type -eq 3 -and $trigger.DaysOfWeek -eq 1 -and $trigger.WeeksInterval -eq 1 -and $trigger.StartBoundary -match '^\d{4}-\d\d-\d\dT12:00:00$') "weekly, Sunday at noon ($($trigger.StartBoundary))"
        Assert-True ($sys.Settings.Enabled -and $sys.Settings.StartWhenAvailable -and $sys.Settings.MultipleInstances -eq 2 -and $sys.Settings.ExecutionTimeLimit -eq 'PT30M') 'settings'
        Assert-True (@($sys.Actions).Count -eq 1 -and $sys.Actions[0].Path -eq $windows.Execute -and $sys.Actions[0].Arguments -eq $windows.Arguments) 'one program, fixed arguments'
        # Turning it on again replaces them (delete, then create)
        Set-PcScheduleTasks $ts $parts
        Assert-Equal 2 @($script:Fts.Log | Where-Object { $_ -like 'delete task *' }).Count 'the old ones deleted first'
        Assert-Equal 2 @($script:Fts.Folders['\PitCrew'].Tasks.Keys).Count 'two tasks again'

        # A folder another account made first (it owns it, everyone may add), empty: deleted and made again
        $ts = New-FakeTs
        Add-FtsFolder '\PitCrew' $script:ScUserMadeSddl
        Set-PcScheduleTasks $ts $parts
        Assert-Equal 'delete folder \PitCrew|create folder \PitCrew' (@($script:Fts.Log | Where-Object { $_ -like '* folder *' }) -join '|') 'made again'
        Assert-Equal $script:PcScheduleFolderSddl $script:Fts.Folders['\PitCrew'].Sddl 'with PitCrew''s permissions'
        # The first version's folder (top folder's permissions) with its task: the task goes, then the folder
        $ts = New-FakeTs
        $oldTask = New-FtsTask 'Weekly cleanup' $null $script:ScAdminMadeSddl
        Add-FtsFolder '\PitCrew' $script:ScAdminMadeSddl @($oldTask)
        Set-PcScheduleTasks $ts $parts
        Assert-True ($script:Fts.Log -contains 'delete task Weekly cleanup' -and $script:Fts.Log -contains 'delete folder \PitCrew') 'the first version''s task and folder removed'
        Assert-Equal 2 @($script:Fts.Folders['\PitCrew'].Tasks.Keys).Count 'and both tasks registered'
        # A trusted folder keeps other accounts' tasks; the first version's task goes
        $ts = New-FakeTs
        $theirs = New-FtsTask 'Weekly cleanup (S-1-5-21-1-2-3-1002)' $null $null
        Add-FtsFolder '\PitCrew' $script:PcScheduleFolderSddl @($theirs, (New-FtsTask 'Weekly cleanup' $null $null))
        Set-PcScheduleTasks $ts $parts
        Assert-Equal "Weekly cleanup (S-1-5-21-1-2-3-1002)|Weekly cleanup (Windows)|Weekly cleanup ($($script:ScMe))" (@($script:Fts.Folders['\PitCrew'].Tasks.Keys) -join '|') 'another account''s task kept, the first version''s gone'

        # A folder someone else made, holding something else: refused, nothing touched there
        $ts = New-FakeTs
        Add-FtsFolder '\PitCrew' $script:ScUserMadeSddl @(New-FtsTask 'Updater' $null $null)
        $threw = $false
        try { Set-PcScheduleTasks $ts $parts } catch { $threw = $_.Exception.Message -eq (Get-PcText 'schedule.blocked.taskFolder') }
        Assert-True $threw 'refused with the reason'
        Assert-Equal 'Updater' (@($script:Fts.Folders['\PitCrew'].Tasks.Keys) -join '|') 'nothing registered, the other task left alone'
        # Made again by someone else between the delete and the create
        $ts = New-FakeTs
        Add-FtsFolder '\PitCrew' $script:ScUserMadeSddl
        $ts | Add-Member ScriptMethod GetFolder -Force {
            param($Path)
            if ($Path -eq '\') { $top = New-FtsFolder '\'; $top | Add-Member ScriptMethod DeleteFolder -Force { param($Name, $Flags) $script:Fts.Log.Add('delete folder (raced)') }; return $top }
            if (-not $script:Fts.Folders.Contains($Path)) { throw (New-Object Runtime.InteropServices.COMException 'fake: not found', -2147024894) }
            New-FtsFolder $Path
        }
        $threw = $false
        try { Set-PcScheduleTasks $ts $parts } catch { $threw = $_.Exception.Message -eq (Get-PcText 'schedule.blocked.taskFolder') }
        Assert-True ($threw -and $script:Fts.Folders['\PitCrew'].Tasks.Count -eq 0) 'a folder that comes back in between is refused'

        # Created without the permissions asked for: set once more; if that doesn't take, removed and refused
        $ts = New-FakeTs
        $script:Fts.FolderSddl = $script:ScAdminMadeSddl
        Set-PcScheduleTasks $ts $parts
        Assert-True ($script:Fts.Log -contains 'set sd \PitCrew' -and $script:Fts.Folders['\PitCrew'].Tasks.Count -eq 2) 'permissions set again, then registered'
        $ts = New-FakeTs
        $script:Fts.FolderSddl = $script:ScAdminMadeSddl
        $script:Fts.KeepSd = $true
        $threw = $false
        try { Set-PcScheduleTasks $ts $parts } catch { $threw = $_.Exception.Message -eq (Get-PcText 'schedule.blocked.taskFolder') }
        Assert-True ($threw -and -not $script:Fts.Folders.Contains('\PitCrew')) 'refused, and the folder removed again'

        # Task Scheduler keeps a task with a right for the person's own account: deleted, and so is the other
        $ts = New-FakeTs
        $script:Fts.AddAce = "(A;;FA;;;$($script:ScMe))"
        $threw = $false
        try { Set-PcScheduleTasks $ts $parts } catch { $threw = $_.Exception.Message -eq (Get-PcText 'schedule.notVerified') }
        Assert-True $threw 'refused: not as registered'
        Assert-Equal 0 $script:Fts.Folders['\PitCrew'].Tasks.Count 'nothing left registered'
        # The second one failing takes the first one with it
        $ts = New-FakeTs
        $bad = $user.PSObject.Copy()
        $bad.Sddl = $user.Sddl -replace '0x1200a9', 'FA'
        $threw = $false
        try { Set-PcScheduleTasks $ts @($windows, $bad) } catch { $threw = $_.Exception.Message -eq (Get-PcText 'schedule.notVerified') }
        Assert-True ($threw -and $script:Fts.Folders['\PitCrew'].Tasks.Count -eq 0) 'all or nothing'
    }

    Test-Case 'weekly cleanup: turning off and uninstalling remove every weekly cleanup task, then the folder if empty' {
        $ts = New-FakeTs
        $names = 'Weekly cleanup (Windows)', "Weekly cleanup ($($script:ScMe))", 'Weekly cleanup (S-1-5-21-1-2-3-1002)', 'Weekly cleanup'
        Add-FtsFolder '\PitCrew' $script:PcScheduleFolderSddl @($names | ForEach-Object { New-FtsTask $_ $null $null })
        Remove-PcScheduleTasks $ts
        Assert-True (-not $script:Fts.Folders.Contains('\PitCrew')) 'all four tasks and the folder gone'
        Add-FtsFolder '\PitCrew' $script:PcScheduleFolderSddl @((New-FtsTask 'Weekly cleanup (Windows)' $null $null), (New-FtsTask 'Updater' $null $null))
        Remove-PcScheduleTasks $ts
        Assert-Equal 'Updater' (@($script:Fts.Folders['\PitCrew'].Tasks.Keys) -join '|') 'anything else stays, and so does the folder'
        $ts = New-FakeTs
        Remove-PcScheduleTasks $ts
        Assert-Equal 0 $script:Fts.Log.Count 'nothing there, nothing done'
        # Setup.ps1 removes them through the same function, and says so when it can't
        $setup = [IO.File]::ReadAllText((Join-Path $root 'src\Setup.ps1'))
        Assert-True ($setup -match "Modules\\Schedule\.ps1" -and $setup -match 'try \{ Unregister-PcScheduleTasks \}' -and $setup -match "Get-PcText 'schedule\.notRemoved'") 'Setup.ps1 uses Unregister-PcScheduleTasks and reports a failure'
        Assert-True ($setup -notmatch 'ScheduledTask\b') 'and no ScheduledTasks cmdlet of its own'
        # First, never in tests, and a failure stops the removal before anything else goes, so PitCrew
        # is not left removed with its tasks still there
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($setup, [ref]$tokens, [ref]$errors)
        $uninstall = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Uninstall-PcSetup' }, $true)
        $calls = @($uninstall.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $unregister = @($calls | Where-Object { $_.GetCommandName() -eq 'Unregister-PcScheduleTasks' })[0]
        $move = @($calls | Where-Object { $_.GetCommandName() -eq 'Move-PcSetupFolder' })[0]
        Assert-True ($unregister -and $move -and $unregister.Extent.StartOffset -lt $move.Extent.StartOffset) 'the tasks go before the program folder is moved aside'
        $try = $unregister
        while ($try -and $try -isnot [System.Management.Automation.Language.TryStatementAst]) { $try = $try.Parent }
        $throws = @($try.CatchClauses[0].Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.ThrowStatementAst] }, $true))
        Assert-True ($throws.Count -eq 1 -and $throws[0].Pipeline.Extent.Text -match "schedule\.notRemoved") 'a failure stops the removal with the reason'
        $gate = $try
        while ($gate -and $gate -isnot [System.Management.Automation.Language.IfStatementAst]) { $gate = $gate.Parent }
        Assert-True ($gate -and $gate.Clauses[0].Item1.Extent.Text -eq '-not $testMode') 'never in tests'
    }

    Test-Case 'weekly cleanup: a \PitCrew folder this window may not open or read is the taskFolder blocker, not an error' {
        # An account that made the folder first can shut administrators out of it (E_ACCESSDENIED)
        $denied = @(
            {   # the folder itself can't be opened
                $service = New-FakeTs
                $service | Add-Member ScriptMethod GetFolder -Force {
                    param($Path)
                    if ($Path -eq '\PitCrew') { throw (New-Object Runtime.InteropServices.COMException 'fake: denied', -2147024891) }
                    New-FtsFolder $Path
                }
                $service
            }
            {   # it opens, but what is in it can't be read
                $service = New-FakeTs
                $service | Add-Member ScriptMethod GetFolder -Force {
                    param($Path)
                    $f = New-FtsFolder $Path
                    if ($Path -eq '\PitCrew') { $f | Add-Member ScriptMethod GetTasks -Force { param($Flags) throw (New-Object UnauthorizedAccessException 'fake: denied') } }
                    $f
                }
                $service
            }
        )
        $parts = @(Get-PcScheduleParts $script:ScRoot $script:ScMe)
        $savedRoot = $Pc.Root
        $Pc.Root = $script:ScRoot
        try {
            foreach ($make in $denied) {
                $service = & $make
                Add-FtsFolder '\PitCrew' $script:ScUserMadeSddl @(New-FtsTask 'Weekly cleanup (Windows)' $null $null)
                $read = & $script:ScSaved['Get-PcScheduleTasks'] $service
                Assert-True ($read.Exists -and $read.Denied -and @($read.Tasks).Count -eq 0) 'read for the card: there, but nothing else known'
                $script:ScFolder = $read
                $s = Get-PcScheduleState
                Assert-True ($s.Blocker -eq 'taskFolder' -and -not $s.On -and -not $s.Registered) "the card shows the reason ($($s.Blocker))"
                foreach ($call in { Set-PcScheduleTasks $service $parts }, { Remove-PcScheduleTasks $service }) {
                    $threw = $null
                    try { & $call } catch { $threw = $_.Exception.Message }
                    Assert-Equal (Get-PcText 'schedule.blocked.taskFolder') $threw "turning on or off says what to do ($call)"
                }
                Assert-Equal 0 $script:Fts.Log.Count 'and changes nothing'
            }
        } finally {
            $Pc.Root = $savedRoot
            $script:ScFolder = $null
        }
        # Any other failure is still raised as it is
        $ts = New-FakeTs
        $ts | Add-Member ScriptMethod GetFolder -Force { param($Path) throw (New-Object Runtime.InteropServices.COMException 'fake: broken', -2147467259) }
        $threw = $null
        try { [void](& $script:ScSaved['Get-PcScheduleTasks'] $ts) } catch { $threw = $_.Exception.Message }
        Assert-True ($threw -match 'fake: broken') "another error ($threw)"
    }

    Test-Case 'weekly cleanup: the calls that change Task Scheduler start with the guard, and refuse in tests' {
        # The guard refuses because of the test registry redirect: without it, the real calls below
        # would reach the real Task Scheduler, so none is made
        Assert-True ([bool]$Pc.RegistryRedirect) 'the test redirect is on before any real call'
        foreach ($name in 'Register-PcScheduleTasks', 'Unregister-PcScheduleTasks') {
            # Read from the source first: only a guard proven to come before anything else is then called for real
            $ast = $script:ScSaved[$name].Ast
            $body = if ($ast -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $ast.Body } else { $ast }
            $first = $body.EndBlock.Statements[0]
            $command = if ($first -is [System.Management.Automation.Language.PipelineAst]) { $first.PipelineElements[0] }
            $guarded = $command -is [System.Management.Automation.Language.CommandAst] -and $command.GetCommandName() -eq 'Assert-PcRealSystem'
            Assert-True $guarded "$name starts with the guard (first: $first)"
            if (-not $guarded -or -not $Pc.RegistryRedirect) { continue }
            $threw = $false
            try { & $script:ScSaved[$name] @(Get-PcScheduleParts $script:ScRoot $script:ScMe) } catch { $threw = $_.Exception.Message -like 'Refusing*' }
            Assert-True $threw "$name refuses"
        }
        # The functions doing the work refuse the real Task Scheduler too (never connected here)
        foreach ($name in 'Set-PcScheduleTasks', 'Remove-PcScheduleTasks') {
            $ast = (Get-Item -LiteralPath "function:$name").ScriptBlock.Ast
            $body = if ($ast -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $ast.Body } else { $ast }
            $first = $body.EndBlock.Statements[0]
            $guarded = $first -is [System.Management.Automation.Language.IfStatementAst] -and $first.Clauses[0].Item1.Extent.Text -eq '$Service -is [System.__ComObject]' -and
                @($first.Clauses[0].Item2.Statements)[0].Extent.Text -like 'Assert-PcRealSystem *'
            Assert-True $guarded "$name starts with the guard for a real Task Scheduler (first: $first)"
            if (-not $guarded -or -not $Pc.RegistryRedirect) { continue }
            $threw = $false
            try { & $name (New-Object -ComObject Schedule.Service) @(Get-PcScheduleParts $script:ScRoot $script:ScMe) } catch { $threw = $_.Exception.Message -like 'Refusing*' }
            Assert-True $threw "$name refuses the real one"
        }
    }

    Test-Case 'PitCrew.ps1 and Setup.ps1 reset PSModulePath first, to System32 and Program Files, with .NET calls only' {
        $A = 'System.Management.Automation.Language'
        foreach ($f in 'PitCrew.ps1', 'src\Setup.ps1') {
            $tokens = $null; $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root $f), [ref]$tokens, [ref]$errors)
            Assert-Equal 0 @($errors).Count "$f parses"
            # Any cmdlet before or inside the assignment would load its module from the old path first
            Assert-True ($null -eq $ast.ScriptRequirements) "${f}: no #Requires (it would load modules before anything runs)"
            Assert-True ($null -eq $ast.BeginBlock -and $null -eq $ast.ProcessBlock -and $null -eq $ast.DynamicParamBlock) "${f}: only the end block runs"
            $isCommand = { param($n) $n -is [System.Management.Automation.Language.CommandAst] }
            Assert-Equal 0 @($ast.ParamBlock.FindAll($isCommand, $true)).Count "${f}: no command in the parameters"
            $statements = $ast.EndBlock.Statements
            $eap = $statements[0]
            Assert-True ($eap -is [System.Management.Automation.Language.AssignmentStatementAst] -and $eap.Left.VariablePath.UserPath -eq 'ErrorActionPreference' -and $eap.Right.Extent.Text -eq "'Stop'") "${f}: first `$ErrorActionPreference = 'Stop'"
            $set = $statements[1]
            Assert-True ($set -is [System.Management.Automation.Language.AssignmentStatementAst] -and $set.Left.VariablePath.UserPath -eq 'env:PSModulePath') "${f}: then PSModulePath, before anything else"
            Assert-Equal 0 (@($eap.FindAll($isCommand, $true)).Count + @($set.FindAll($isCommand, $true)).Count) "${f}: no command before or inside the assignment"
            # Only constants, + and the two .NET calls
            $allowed = 'PipelineAst', 'CommandExpressionAst', 'BinaryExpressionAst', 'InvokeMemberExpressionAst', 'TypeExpressionAst', 'StringConstantExpressionAst'
            $odd = @($set.Right.FindAll({ param($n) $true }, $true) | Where-Object { $allowed -notcontains $_.GetType().Name } | ForEach-Object { $_.GetType().Name })
            Assert-Equal '' ($odd -join ',') "${f}: nothing but constants and .NET calls (no variable, no `$env:)"
            $calls = @($set.Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true))
            $other = @($calls | Where-Object { -not ($_.Static -and (
                (@('IO.Path', 'System.IO.Path') -contains $_.Expression.TypeName.FullName -and $_.Member.Value -eq 'Combine') -or
                (@('Environment', 'System.Environment') -contains $_.Expression.TypeName.FullName -and $_.Member.Value -eq 'GetFolderPath'))) })
            Assert-Equal 0 $other.Count "${f}: only [IO.Path]::Combine and [Environment]::GetFolderPath"
            $folders = @($calls | Where-Object { $_.Member.Value -eq 'GetFolderPath' } | ForEach-Object { $_.Arguments[0].Value } | Sort-Object)
            Assert-Equal 'ProgramFiles|System' ($folders -join '|') "${f}: from the System and Program Files known folders"
            # Safe to evaluate: constants and those two calls only
            $value = & ([scriptblock]::Create($set.Right.Extent.Text))
            $expected = (Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\Modules') + ';' + (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'WindowsPowerShell\Modules')
            Assert-Equal $expected $value "${f}: the value"
        }
    }

    Test-Case 'PitCrew.ps1 -ScheduledCleanup checks the copy before loading the rest of PitCrew' {
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'PitCrew.ps1'), [ref]$tokens, [ref]$errors)
        $dots = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.InvocationOperator -eq 'Dot' }, $true) | Sort-Object { $_.Extent.StartOffset })
        Assert-True ($dots[0].Extent.Text -match 'src\\Core\\Context\.ps1') "the first file read is Context.ps1 ($($dots[0].Extent.Text))"
        Assert-True ($dots[0].Extent.Text -notmatch 'Join-Path') 'found with .NET'
        $load = @($dots | Where-Object { $_.Extent.Text -match 'src\\Load\.ps1' })[0]
        $check = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-PcScheduleCodeBlocker' }, $true))[0]
        Assert-True ($check -and $load -and $check.Extent.StartOffset -lt $load.Extent.StartOffset) 'the check comes before Load.ps1'
        # Both inside "if ($ScheduledCleanup)", and a failed check ends the run with 3
        $if = $check
        while ($if -and -not ($if -is [System.Management.Automation.Language.IfStatementAst] -and $if.Clauses[0].Item1.Extent.Text -eq '$ScheduledCleanup')) { $if = $if.Parent }
        Assert-True ($if -and $if.Extent.StartOffset -lt $dots[0].Extent.StartOffset) 'only for the scheduled run'
        $exit = @($if.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true))
        Assert-True ($exit.Count -eq 1 -and $exit[0].Pipeline.Extent.Text -eq '3') 'skipped: exit 3'
    }

    Test-Case 'every weekly cleanup reason and outcome has its text in every language' {
        $keys = @(foreach ($b in 'notInstalled', 'untrustedFolder', 'needsAdmin', 'unknownUser', 'otherUser', 'untrustedData', 'taskFolder') { "schedule.blocked.$b" })
        $keys += foreach ($o in 'Ok', 'Errors', 'Skipped', 'Running', 'Failed') { "schedule.last$o" }
        $keys += 'schedule.notOurs', 'schedule.notVerified', 'schedule.notRemoved', 'schedule.offNote', 'schedule.confirmOn'
        Assert-Equal 'Ok|Errors|Skipped|Running|Failed' ((0, 1, 3, 267009, 2147942405 | ForEach-Object { Get-PcScheduleOutcome $_ }) -join '|') 'outcomes'
        Assert-Equal $null (Get-PcScheduleOutcome 267011) 'not run yet'
        foreach ($file in Get-ChildItem (Join-Path $root 'locales') -Filter *.json) {
            $texts = Read-PcJson $file.FullName
            $missing = @($keys | Where-Object { -not $texts.$_ })
            Assert-Equal '' ($missing -join ', ') "$($file.BaseName)"
        }
    }
} finally {
    foreach ($name in $script:ScSaved.Keys) { Set-Item -LiteralPath "function:script:$name" $script:ScSaved[$name] }
    Remove-Item -LiteralPath (Join-Path $testData 'schedule') -Recurse -Force -ErrorAction SilentlyContinue
}
