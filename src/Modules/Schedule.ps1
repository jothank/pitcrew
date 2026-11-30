# Weekly cleanup that the person turns on: only temp files older than a day (the same rule and
# code as the Cleanup page), run by tasks Windows starts. Off until turned on, and only the
# installed copy, in a folder only administrators can change, can be scheduled
# (Get-PcScheduleCodeBlocker, in src\Core\Context.ps1).
#
# Nothing here ever runs elevated as the person. A process like that takes its environment, HKCU
# and known folders from that account, and any program of the account can change those without
# administrator rights: a module folder PowerShell loads from, the TEMP folder Add-Type compiles
# into, a CLR profiler. A weekly task elevated as the person would be a silent way to
# administrator. So the weekly cleanup is two kinds of task in Task Scheduler's \PitCrew folder:
#   'Weekly cleanup (Windows)'  as SYSTEM, whose environment and profile only administrators can
#                               change: Windows' Temp folder, which needs administrator rights
#   'Weekly cleanup (<SID>)'    as the person, without administrator rights, only while signed in:
#                               their own Temp folder, which they can empty themselves anyway. One
#                               per account that turned it on, named by the account's SID.
# Both run PitCrew.ps1 -ScheduledCleanup with the same fixed arguments; the run picks what to clean
# from the account it runs as, and refuses to run elevated as a person (Get-PcScheduledRunPart).
# The folder and every task get their own protected permissions, read back after registering.
#
# Only Register-PcScheduleTasks and Unregister-PcScheduleTasks change Task Scheduler, and both
# refuse under the test registry redirect. The work is in Set-PcScheduleTasks and
# Remove-PcScheduleTasks, which act only on the Task Scheduler object they are handed (tests hand
# them a fake). Reading (Get-PcScheduleTasks) changes nothing.

$script:PcScheduleFolder = '\PitCrew'
$script:PcScheduleSystemName = 'Weekly cleanup (Windows)'
$script:PcScheduleUserName = 'Weekly cleanup ({0})'     # {0}: the account's SID
$script:PcScheduleUserPattern = '^Weekly cleanup \((S-1-[0-9]+(-[0-9]+)+)\)$'
# The one task of the first version, which ran PitCrew elevated as the person. Never registered
# again; removed whenever the weekly cleanup is turned on or off, and on uninstall.
$script:PcScheduleLegacyName = 'Weekly cleanup'
# What each run cleans, by the account it runs as: the two temp folders, nothing else
$script:PcScheduleTargets = @{ Windows = @('windows-temp'); User = @('user-temp') }
# Sunday at noon; a PC that was off then runs it the next time it is on
$script:PcScheduleDays = 1          # DaysOfWeek: Sunday
$script:PcScheduleTime = '12:00:00'
# Permissions of the folder and the tasks: only SYSTEM and Administrators can change them, owned by
# Administrators, nothing inherited. Everyone signed in may read them, so a window opened without
# administrator rights can still show the state. The person's own task also lets them run it on
# demand: it gives them nothing they don't have.
$script:PcScheduleFolderSddl = 'O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FR;;;AU)'
$script:PcScheduleSystemSddl = 'O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FR;;;AU)'
$script:PcScheduleUserSddl = 'O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FR;;;AU)(A;;0x1200a9;;;{0})'
# File rights as Task Scheduler uses them on tasks: read; read and run
$script:PcRightsRead = [int64]0x120089
$script:PcRightsReadRun = [int64]0x1200A9

function Get-PcScheduleBlocker([string]$Root = $Pc.Root) {
    # Why this window can't turn the weekly cleanup on ($null when it can), as
    # schedule.blocked.<reason>. Shown on the card even while it is on.
    $code = Get-PcScheduleCodeBlocker $Root
    if ($code) { return $code }
    if (-not (Test-PcAdmin)) { return 'needsAdmin' }
    # The person's own task is registered for the account PitCrew runs as, so that must be the
    # account signed in to this desktop, and confirmed: not being able to tell refuses too
    $interactive = Get-PcInteractiveUserSid
    if (-not $interactive) { return 'unknownUser' }
    if ($interactive -ne (Get-PcCurrentUserSid)) { return 'otherUser' }
    if (-not (Test-PcPathTrusted $Pc.DataDir)) { return 'untrustedData' }
    return $null
}

function Get-PcScheduleParts([string]$Root, [string]$UserSid) {
    # The tasks PitCrew registers: Windows' Temp as SYSTEM and, with $UserSid, that account's own
    # Temp without administrator rights. Fixed arguments: a task never carries anything typed or
    # read from elsewhere. Readers: who besides SYSTEM and Administrators may hold rights on the
    # task, and at most which (Test-PcScheduleSecurity).
    $powershell = [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell\v1.0\powershell.exe')
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -ScheduledCleanup' -f [IO.Path]::Combine($Root, 'PitCrew.ps1')
    [pscustomobject]@{
        Part = 'Windows'; Name = $script:PcScheduleSystemName; Sid = 'S-1-5-18'
        Execute = $powershell; Arguments = $arguments; WorkingDirectory = [Environment]::SystemDirectory
        LogonType = 5; RunLevel = 1       # service account (no password stored); highest
        Sddl = $script:PcScheduleSystemSddl; Readers = @{ 'S-1-5-11' = $script:PcRightsRead }
    }
    if ($UserSid) {
        [pscustomobject]@{
            Part = 'User'; Name = $script:PcScheduleUserName -f $UserSid; Sid = $UserSid
            Execute = $powershell; Arguments = $arguments; WorkingDirectory = [Environment]::SystemDirectory
            LogonType = 3; RunLevel = 0   # only while signed in (no password stored); without administrator rights
            Sddl = $script:PcScheduleUserSddl -f $UserSid; Readers = @{ 'S-1-5-11' = $script:PcRightsRead; $UserSid = $script:PcRightsReadRun }
        }
    }
}

function Test-PcScheduleTaskName([string]$Name) {
    # Whether a task in \PitCrew is one of the weekly cleanup's: Windows', any account's, or the
    # first version's
    $Name -ceq $script:PcScheduleSystemName -or $Name -ceq $script:PcScheduleLegacyName -or $Name -cmatch $script:PcScheduleUserPattern
}

# --- Checking what is registered ----------------------------------------------------------------

function ConvertTo-PcSid([string]$Account) {
    # Task Scheduler gives accounts back by name, in the language of Windows (SISTEMA, SYSTEME...),
    # so they are compared as SIDs. $null when it can't be resolved.
    if (-not $Account) { return $null }
    try {
        if ($Account -match '^S-1-[0-9]+(-[0-9]+)+$') { return (New-Object Security.Principal.SecurityIdentifier $Account).Value }
        return (New-Object Security.Principal.NTAccount $Account).Translate([Security.Principal.SecurityIdentifier]).Value
    } catch { return $null }
}

function ConvertTo-PcFileRights([int64]$Mask) {
    # Generic rights as the file rights they stand for, so a descriptor written either way compares
    # the same
    $m = $Mask -band [int64]4294967295
    $rights = $m -band [int64]0x0FFFFFFF
    if ($m -band [int64]0x10000000) { $rights = $rights -bor [int64]0x1F01FF }      # GENERIC_ALL
    if ($m -band [int64]0x20000000) { $rights = $rights -bor [int64]0x1200A0 }      # GENERIC_EXECUTE
    if ($m -band [int64]0x40000000) { $rights = $rights -bor [int64]0x120116 }      # GENERIC_WRITE
    if ($m -band [int64]2147483648) { $rights = $rights -bor [int64]0x120089 }      # GENERIC_READ
    $rights
}

function Test-PcScheduleSecurity([string]$Sddl, [hashtable]$Readers = @{}, [switch]$Folder) {
    # Whether only SYSTEM and Administrators can change what this descriptor (owner and
    # permissions, as SDDL) protects: owned by one of them, and no allow entry gives anyone else
    # more than it may hold. On a task, $Readers says that (SID = rights; nothing for anyone else);
    # on the folder (-Folder), anything but a right to change it. A descriptor that is missing or
    # can't be read is not trusted.
    if (-not $Sddl) { return $false }
    try { $sd = New-Object Security.AccessControl.RawSecurityDescriptor $Sddl } catch { return $false }
    if (-not $sd.Owner -or @('S-1-5-32-544', 'S-1-5-18') -notcontains $sd.Owner.Value) { return $false }
    # No list at all means everyone may do everything
    if (-not $sd.DiscretionaryAcl) { return $false }
    foreach ($ace in $sd.DiscretionaryAcl) {
        if ($ace -isnot [Security.AccessControl.QualifiedAce]) { return $false }
        if ($ace.AceQualifier -ne [Security.AccessControl.AceQualifier]::AccessAllowed) { continue }   # deny entries only take away
        $sid = $ace.SecurityIdentifier.Value
        if ($script:PcTrustedWriters -contains $sid) { continue }
        $rights = ConvertTo-PcFileRights $ace.AccessMask
        if ($Folder) {
            # CREATOR OWNER only reaches what is created inside, and only trusted accounts can create there
            # (AceFlags is a byte enum: -band on it fails in Windows PowerShell 5.1 unless cast)
            if ($sid -eq 'S-1-3-0' -and ([int]$ace.AceFlags -band [int][Security.AccessControl.AceFlags]::InheritOnly)) { continue }
            if ($rights -band $script:PcWriteRightsMask) { return $false }
        } else {
            $allowed = if ($Readers.ContainsKey($sid)) { [int64]$Readers[$sid] } else { [int64]0 }
            if ($rights -band -bnot $allowed) { return $false }
        }
    }
    return $true
}

function Test-PcScheduleTaskOurs($Task, $Part) {
    # Whether a registered task (ConvertFrom-PcComTask) is exactly what PitCrew registers for this
    # part (Get-PcScheduleParts): Windows PowerShell from System32 as its one program, with the
    # fixed arguments, the same account, logon and rights, and permissions only SYSTEM and
    # Administrators can change. A second program added to it would run as that account too.
    $actions = @($Task.Actions)
    if ($actions.Count -ne 1) { return $false }
    $a = $actions[0]
    if ($a.Type -ne 0 -or $a.Path -ine $Part.Execute -or $a.Arguments -cne $Part.Arguments -or $a.WorkingDirectory -ine $Part.WorkingDirectory) { return $false }
    if ((ConvertTo-PcSid $Task.UserId) -ne $Part.Sid) { return $false }
    if ($Task.LogonType -ne $Part.LogonType -or $Task.RunLevel -ne $Part.RunLevel) { return $false }
    return (Test-PcScheduleSecurity $Task.Sddl $Part.Readers)
}

function Test-PcScheduleFolderBlocked($Folder) {
    # The folder (Get-PcScheduleTasks) is there and either this window may not read it (Denied), or
    # someone other than an administrator may have made or changed it and it holds something
    # besides weekly cleanup tasks: turning on can't clear it and make it again (Use-PcScheduleFolder)
    [bool]($Folder.Exists -and ($Folder.Denied -or (-not (Test-PcScheduleSecurity $Folder.Sddl -Folder) -and
        ($Folder.Folders -gt 0 -or @($Folder.Tasks | Where-Object { -not (Test-PcScheduleTaskName $_.Name) }).Count -gt 0))))
}

function Get-PcScheduleOutcome($Result) {
    # How a run ended, from its exit code as Task Scheduler keeps it, as text schedule.last<outcome>:
    # Ok; Errors (PitCrew.ps1 exits 1 when a folder failed, and so does PowerShell when the script
    # stops on an error); Skipped (3: PitCrew checked and deleted nothing); Running; Failed. $null
    # when it hasn't run yet.
    if ($null -eq $Result) { return $null }
    switch ([int64]$Result) {
        0 { 'Ok' }
        1 { 'Errors' }
        3 { 'Skipped' }
        267009 { 'Running' }      # SCHED_S_TASK_RUNNING
        267011 { }                # SCHED_S_TASK_HAS_NOT_RUN
        default { 'Failed' }
    }
}

# --- Task Scheduler (COM) -----------------------------------------------------------------------

function Connect-PcTaskScheduler {
    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    $service
}

function Test-PcComError($ErrorRecord, [int[]]$HResult) {
    # Whether a COM call failed with one of these codes (the error comes wrapped)
    for ($e = $ErrorRecord.Exception; $e; $e = $e.InnerException) { if ($HResult -contains $e.HResult) { return $true } }
    return $false
}

function Assert-PcScheduleFolderAccess($ErrorRecord) {
    # For a call on Task Scheduler's \PitCrew folder that failed: E_ACCESSDENIED is raised as
    # schedule.blocked.taskFolder, which says what to do, with the COM error inside. An account
    # that made the folder first can shut administrators out of it, and then only an administrator
    # deleting it in Task Scheduler helps. Anything else is left to the caller to raise.
    if (Test-PcComError $ErrorRecord -HResult @(-2147024891)) {
        throw [UnauthorizedAccessException]::new((Get-PcText 'schedule.blocked.taskFolder'), $ErrorRecord.Exception)
    }
}

function Get-PcScheduleComFolder($Service) {
    # Task Scheduler's \PitCrew folder, or $null when it isn't there (file or path not found). One
    # this window may not open raises schedule.blocked.taskFolder (Assert-PcScheduleFolderAccess);
    # any other error is raised as it is.
    try { return $Service.GetFolder($script:PcScheduleFolder) }
    catch {
        if (Test-PcComError $_ -HResult @(-2147024894, -2147024893)) { return $null }
        Assert-PcScheduleFolderAccess $_
        throw
    }
}

function Get-PcScheduleDate($Value) {
    # Task Scheduler's "never" is a date around 1900 or 1999
    if ($Value -is [datetime] -and $Value.Year -gt 2000) { return $Value }
    return $null
}

function ConvertFrom-PcComTask($Task) {
    # A registered task as plain data: what the state shows and what is compared with PitCrew's own
    $definition = $Task.Definition
    [pscustomobject]@{
        Name       = [string]$Task.Name
        Enabled    = [bool]$Task.Enabled
        LastRun    = Get-PcScheduleDate $Task.LastRunTime
        # As the unsigned code Windows shows (0x80070005, not a negative number)
        LastResult = [int64]$Task.LastTaskResult -band [int64]4294967295
        NextRun    = Get-PcScheduleDate $Task.NextRunTime
        Actions    = @(foreach ($a in $definition.Actions) {
                $exec = [int]$a.Type -eq 0     # TASK_ACTION_EXEC; the other kinds have no program
                [pscustomobject]@{
                    Type             = [int]$a.Type
                    Path             = $(if ($exec) { [string]$a.Path })
                    Arguments        = $(if ($exec) { [string]$a.Arguments })
                    WorkingDirectory = $(if ($exec) { [string]$a.WorkingDirectory })
                }
            })
        UserId     = [string]$definition.Principal.UserId
        LogonType  = [int]$definition.Principal.LogonType
        RunLevel   = [int]$definition.Principal.RunLevel
        # Owner and permissions (OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION)
        Sddl       = $(try { [string]$Task.GetSecurityDescriptor(5) } catch { $null })
    }
}

function Get-PcScheduleTasks($Service = $(Connect-PcTaskScheduler)) {
    # Read only. Task Scheduler's \PitCrew folder as plain data: whether it is there, its owner and
    # permissions, how many folders it holds, and every task in it, hidden ones too. Denied: it is
    # there but this window may not read it (E_ACCESSDENIED), so nothing else is known and the
    # card shows the taskFolder blocker. Tests hand in the Task Scheduler kept in memory.
    try {
        $folder = Get-PcScheduleComFolder $Service
        if (-not $folder) { return [pscustomobject]@{ Exists = $false; Sddl = $null; Folders = 0; Tasks = @(); Denied = $false } }
        [pscustomobject]@{
            Exists  = $true
            Sddl    = $(try { [string]$folder.GetSecurityDescriptor(5) } catch { $null })
            Folders = [int]$folder.GetFolders(0).Count
            Tasks   = @(foreach ($t in $folder.GetTasks(1)) { ConvertFrom-PcComTask $t })
            Denied  = $false
        }
    } catch {
        if (-not (Test-PcComError $_ -HResult @(-2147024891))) { throw }
        Write-PcLog "Task Scheduler folder $script:PcScheduleFolder could not be read: access denied" 'Warn'
        [pscustomobject]@{ Exists = $true; Sddl = $null; Folders = 0; Tasks = @(); Denied = $true }
    }
}

function Get-PcScheduleTaskNames($Folder) {
    # The weekly cleanup tasks in a Task Scheduler folder (COM), by name
    @(foreach ($t in $Folder.GetTasks(1)) { if (Test-PcScheduleTaskName $t.Name) { [string]$t.Name } })
}

function Use-PcScheduleFolder($Service) {
    # Task Scheduler's \PitCrew folder, made sure only SYSTEM and Administrators can change it before
    # anything goes in. Any account may create folders at the top of Task Scheduler, so one may have
    # made \PitCrew first, to own it or to leave itself a right that a task put there would inherit;
    # the first version also left it with the top folder's permissions, which let everyone add to
    # it. Such a folder is cleared of weekly cleanup tasks and, once empty, deleted and made again
    # with PitCrew's permissions. One holding anything else is refused, and so is one this window
    # may not read or clear (Assert-PcScheduleFolderAccess).
    $name = $script:PcScheduleFolder.TrimStart('\')
    $folder = Get-PcScheduleComFolder $Service
    try {
        if ($folder -and (Test-PcScheduleSecurity ([string]$folder.GetSecurityDescriptor(5)) -Folder)) { return $folder }
        $top = $Service.GetFolder('\')
        if ($folder) {
            foreach ($task in Get-PcScheduleTaskNames $folder) { $folder.DeleteTask($task, 0) }
            if ($folder.GetTasks(1).Count -gt 0 -or $folder.GetFolders(0).Count -gt 0) { throw (Get-PcText 'schedule.blocked.taskFolder') }
            $top.DeleteFolder($name, 0)
            Write-PcLog "Task Scheduler folder $script:PcScheduleFolder could be changed by others; deleted to be made again" 'Warn'
        }
    } catch { Assert-PcScheduleFolderAccess $_; throw }
    try { $folder = $top.CreateFolder($name, $script:PcScheduleFolderSddl) }
    catch {
        # Made again by someone else in between (ERROR_ALREADY_EXISTS)
        if (Test-PcComError $_ -HResult @(-2147024713)) { throw (Get-PcText 'schedule.blocked.taskFolder') }
        throw
    }
    if (-not (Test-PcScheduleSecurity ([string]$folder.GetSecurityDescriptor(5)) -Folder)) {
        # Created, but not with these permissions: set them once more, then give up
        try { $folder.SetSecurityDescriptor($script:PcScheduleFolderSddl, 0) } catch { }
        if (-not (Test-PcScheduleSecurity ([string]$folder.GetSecurityDescriptor(5)) -Folder)) {
            try { $top.DeleteFolder($name, 0) } catch { Write-PcLog "Task Scheduler folder $script:PcScheduleFolder not deleted: $($_.Exception.Message)" 'Error' }
            throw (Get-PcText 'schedule.blocked.taskFolder')
        }
    }
    $folder
}

function New-PcScheduleComDefinition($Service, $Part) {
    # One part (Get-PcScheduleParts) as a Task Scheduler definition: weekly on Sunday at noon, or as
    # soon as possible after a missed start, one run at a time, at most 30 minutes
    $definition = $Service.NewTask(0)
    $definition.RegistrationInfo.Author = 'PitCrew'
    $definition.RegistrationInfo.Description = 'PitCrew: deletes temp files older than a day, once a week. Turn it off in PitCrew > Cleanup.'
    $definition.Principal.LogonType = $Part.LogonType
    $definition.Principal.RunLevel = $Part.RunLevel
    $definition.Settings.Enabled = $true
    $definition.Settings.StartWhenAvailable = $true
    $definition.Settings.MultipleInstances = 2              # TASK_INSTANCES_IGNORE_NEW
    $definition.Settings.ExecutionTimeLimit = 'PT30M'
    $trigger = $definition.Triggers.Create(3)               # TASK_TRIGGER_WEEKLY
    $trigger.StartBoundary = [datetime]::Today.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) + 'T' + $script:PcScheduleTime
    $trigger.DaysOfWeek = $script:PcScheduleDays
    $trigger.WeeksInterval = 1
    $action = $definition.Actions.Create(0)                 # TASK_ACTION_EXEC
    $action.Path = $Part.Execute
    $action.Arguments = $Part.Arguments
    $action.WorkingDirectory = $Part.WorkingDirectory
    $definition
}

function Set-PcScheduleTasks($Service, $Parts) {
    # Registers these parts through $Service, all or none. In the folder Use-PcScheduleFolder
    # vouches for, the first version's task and any task already at these names are deleted, and
    # each part is created anew with its own permissions, then read back. A task that doesn't come
    # back exactly as registered (account, rights, program, owner, permissions) fails the whole
    # call, and every task this call made is deleted again. The real Task Scheduler is refused under
    # the test redirect; the in-memory one tests hand in isn't a COM object.
    if ($Service -is [System.__ComObject]) { Assert-PcRealSystem 'register the weekly cleanup tasks' }
    $folder = Use-PcScheduleFolder $Service
    $names = @(@($Parts | ForEach-Object Name) + $script:PcScheduleLegacyName)
    foreach ($task in Get-PcScheduleTaskNames $folder) { if ($names -ccontains $task) { $folder.DeleteTask($task, 0) } }
    $made = New-Object System.Collections.Generic.List[string]
    try {
        foreach ($part in $Parts) {
            $definition = New-PcScheduleComDefinition $Service $part
            # The account by name, in the language of Windows, as Task Scheduler expects it
            $account = (New-Object Security.Principal.SecurityIdentifier $part.Sid).Translate([Security.Principal.NTAccount]).Value
            [void]$folder.RegisterTaskDefinition($part.Name, $definition, 2, $account, $null, $part.LogonType, $part.Sddl)   # 2: TASK_CREATE
            $made.Add($part.Name)
            $back = ConvertFrom-PcComTask $folder.GetTask($part.Name)
            if (-not (Test-PcScheduleTaskOurs $back $part)) {
                Write-PcLog "Weekly cleanup task '$($part.Name)' did not come back as registered: user $($back.UserId), logon $($back.LogonType), run level $($back.RunLevel), $($back.Sddl)" 'Error'
                throw (Get-PcText 'schedule.notVerified')
            }
        }
    } catch {
        foreach ($name in $made) {
            try { $folder.DeleteTask($name, 0) } catch { Write-PcLog "Weekly cleanup task '$name' not deleted after a failed registration: $($_.Exception.Message)" 'Error' }
        }
        throw
    }
}

function Remove-PcScheduleTasks($Service) {
    # Through $Service: deletes every weekly cleanup task (Windows', every account's, the first
    # version's), then the \PitCrew folder if nothing else is in it. Errors are raised, a folder this
    # window may not read or clear as schedule.blocked.taskFolder. The real Task Scheduler is
    # refused under the test redirect, as in Set-PcScheduleTasks.
    if ($Service -is [System.__ComObject]) { Assert-PcRealSystem 'remove the weekly cleanup tasks' }
    $folder = Get-PcScheduleComFolder $Service
    if (-not $folder) { return }
    try {
        foreach ($task in Get-PcScheduleTaskNames $folder) { $folder.DeleteTask($task, 0) }
        if ($folder.GetTasks(1).Count -eq 0 -and $folder.GetFolders(0).Count -eq 0) {
            $Service.GetFolder('\').DeleteFolder($script:PcScheduleFolder.TrimStart('\'), 0)
        }
    } catch { Assert-PcScheduleFolderAccess $_; throw }
}

function Register-PcScheduleTasks($Parts) {
    Assert-PcRealSystem 'register the weekly cleanup tasks'
    Set-PcScheduleTasks (Connect-PcTaskScheduler) $Parts
}

function Unregister-PcScheduleTasks {
    Assert-PcRealSystem 'remove the weekly cleanup tasks'
    Remove-PcScheduleTasks (Connect-PcTaskScheduler)
}

# --- The window -----------------------------------------------------------------------------------

function Get-PcScheduleState {
    # For the Cleanup page; read only. The first six fields are the ones the card always had:
    #   On          [bool] both tasks this account needs are there, PitCrew's own (Ours) and enabled
    #   Registered  [bool] any weekly cleanup task is there: PitCrew's own or not, any account's, the
    #               first version's
    #   LastRun     [datetime] when the run LastOutcome describes started; $null when none ran yet
    #   LastResult  [int64] that run's exit code, unsigned (Failed shows it); $null when none ran yet
    #   NextRun     [datetime] the next run of this account's tasks; $null when none is due
    #   Blocker     [string] why it can't be turned on now, also while it is on; $null when it can.
    #               Text schedule.blocked.<Blocker>
    #   Ours        [bool] every weekly cleanup task there is exactly what PitCrew registers, in a
    #               folder only administrators can change ($true when there is none). When not,
    #               turning it off removes them and turning it on replaces them; text schedule.notOurs
    #   LastOutcome [string] Ok, Errors, Skipped, Running or Failed: the worst last run of this
    #               account's tasks, text schedule.last<LastOutcome>; $null when none ran yet
    #   SkipReason  [string] when LastOutcome is Skipped, the Blocker that explains it if there is
    #               one now; else $null
    #   Parts       every weekly cleanup task this account needs or that is there:
    #               { Part ('Windows', 'User', 'Legacy'); Name; Sid; Mine (one of this account's
    #               two); Registered; Enabled; Ours; LastRun; LastResult; LastOutcome; NextRun }
    $folder = Get-PcScheduleTasks
    $folderTrusted = (-not $folder.Exists) -or (Test-PcScheduleSecurity $folder.Sddl -Folder)
    $root = Get-PcInstalledRoot
    $mySid = Get-PcCurrentUserSid
    $found = @($folder.Tasks | Where-Object { Test-PcScheduleTaskName $_.Name })
    $wanted = @(Get-PcScheduleParts $root $mySid)
    # Other accounts' own tasks, each checked against what PitCrew registers for that account
    foreach ($t in $found) {
        if ($t.Name -cmatch $script:PcScheduleUserPattern -and $Matches[1] -ne $mySid) { $wanted += @(Get-PcScheduleParts $root $Matches[1])[1] }
    }
    $parts = New-Object System.Collections.Generic.List[object]
    foreach ($w in $wanted) {
        $task = $found | Where-Object { $_.Name -ceq $w.Name } | Select-Object -First 1
        $ours = if ($task -and $folderTrusted) { Test-PcScheduleTaskOurs $task $w } else { $false }
        $parts.Add((New-PcSchedulePartState $w.Part $w.Name $w.Sid ($w.Part -eq 'Windows' -or $w.Sid -eq $mySid) $task $ours))
    }
    foreach ($task in @($found | Where-Object { $_.Name -ceq $script:PcScheduleLegacyName })) {
        $parts.Add((New-PcSchedulePartState 'Legacy' $task.Name $null $false $task $false))
    }

    $mine = @($parts | Where-Object Mine)
    $present = @($parts | Where-Object Registered)
    # The worst way one of this account's tasks last ended, the latest among equals
    $rank = @{ Ok = 0; Running = 1; Skipped = 2; Errors = 3; Failed = 4 }
    $last = @($mine | Where-Object LastOutcome | Sort-Object @{ Expression = { $rank[$_.LastOutcome] }; Descending = $true }, @{ Expression = 'LastRun'; Descending = $true }) | Select-Object -First 1
    $next = @($mine | Where-Object NextRun | Sort-Object NextRun) | Select-Object -First 1
    $blocker = Get-PcScheduleBlocker
    if (-not $blocker -and (Test-PcScheduleFolderBlocked $folder)) { $blocker = 'taskFolder' }
    [pscustomobject]@{
        On          = [bool](@($mine | Where-Object { -not ($_.Registered -and $_.Enabled -and $_.Ours) }).Count -eq 0)
        Registered  = [bool]($present.Count -gt 0)
        LastRun     = $(if ($last) { $last.LastRun })
        LastResult  = $(if ($last) { $last.LastResult })
        NextRun     = $(if ($next) { $next.NextRun })
        Blocker     = $blocker
        Ours        = [bool](@($present | Where-Object { -not $_.Ours }).Count -eq 0)
        LastOutcome = $(if ($last) { $last.LastOutcome })
        SkipReason  = $(if ($last -and $last.LastOutcome -eq 'Skipped') { $blocker })
        Parts       = $parts.ToArray()
    }
}

function New-PcSchedulePartState([string]$Part, [string]$Name, [string]$Sid, [bool]$Mine, $Task, [bool]$Ours) {
    # One entry of Get-PcScheduleState's Parts
    $outcome = if ($Task -and $Task.LastRun) { Get-PcScheduleOutcome $Task.LastResult } else { $null }
    [pscustomobject]@{
        Part        = $Part
        Name        = $Name
        Sid         = $(if ($Sid) { $Sid } else { $null })
        Mine        = $Mine
        Registered  = [bool]$Task
        Enabled     = [bool]($Task -and $Task.Enabled)
        Ours        = [bool]($Task -and $Ours)
        LastRun     = $(if ($outcome) { $Task.LastRun })
        LastResult  = $(if ($outcome) { [int64]$Task.LastResult })
        LastOutcome = $outcome
        NextRun     = $(if ($Task -and $Task.Enabled) { $Task.NextRun })
    }
}

function Enable-PcScheduledCleanup {
    # Only from the window, after the person confirmed; every check again here. Registers Windows'
    # task as SYSTEM and this account's own (Register-PcScheduleTasks).
    $blocker = Get-PcScheduleBlocker
    if ($blocker) { throw (Get-PcText "schedule.blocked.$blocker") }
    Register-PcScheduleTasks @(Get-PcScheduleParts (Get-PcInstalledRoot) (Get-PcCurrentUserSid))
    Write-PcLog 'Weekly cleanup turned on'
}

function Disable-PcScheduledCleanup {
    # Turns it off for the whole PC: every weekly cleanup task, any account's, and the first
    # version's (Unregister-PcScheduleTasks)
    if (-not (Test-PcAdmin)) { throw (Get-PcText 'error.needsAdmin') }
    Unregister-PcScheduleTasks
    Write-PcLog 'Weekly cleanup turned off'
}

# --- The run --------------------------------------------------------------------------------------

function Get-PcScheduledRunPart {
    # What this run may clean, from the account it runs as: 'Windows' as SYSTEM, 'User' as a person
    # without administrator rights. $null as a person with administrator rights: such a process
    # takes its environment and folders from that person's own settings, which is exactly what the
    # two tasks avoid (the first version's task ran like that).
    if ((Get-PcCurrentUserSid) -eq 'S-1-5-18') { return 'Windows' }
    if (-not (Test-PcAdmin)) { return 'User' }
    return $null
}

function Invoke-PcScheduledCleanup([string]$Root) {
    # What the tasks run (PitCrew.ps1 -ScheduledCleanup). It checks again where it runs from, as
    # whom, and (as SYSTEM) that the data folder is PitCrew's before deleting anything; any doubt and
    # it does nothing. Reasons: those of Get-PcScheduleCodeBlocker, 'elevatedUser', 'untrustedData',
    # 'otherUser'.
    $part = Get-PcScheduledRunPart
    $reason = Get-PcScheduleCodeBlocker $Root
    if (-not $reason -and -not $part) { $reason = 'elevatedUser' }
    if (-not $reason -and $part -eq 'Windows' -and -not (Test-PcPathTrusted $Pc.DataDir)) { $reason = 'untrustedData' }
    if (-not $reason -and $part -eq 'User' -and (Test-PcUserMismatch)) { $reason = 'otherUser' }
    if ($reason) {
        Write-PcLog "Weekly cleanup skipped: $reason" 'Warn'
        return [pscustomobject]@{ Ran = $false; Part = $part; Reason = $reason; Results = @() }
    }
    if ($part -eq 'Windows') { Assert-PcDataTrusted }
    $results = @(Invoke-PcCleanup -Ids $script:PcScheduleTargets[$part])
    $freed = [int64](($results | Measure-Object FreedBytes -Sum).Sum)
    Write-PcLog "Weekly cleanup ($part) freed $freed bytes"
    [pscustomobject]@{ Ran = $true; Part = $part; Reason = $null; Results = $results }
}
