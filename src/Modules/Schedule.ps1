# Weekly cleanup that the person turns on: only temp files older than a day (the same rule and
# code as the Cleanup page), run by a task Windows starts. Off until turned on, and only the
# installed copy, in a folder only administrators can change, can be scheduled: the task runs
# PitCrew as administrator every week, so it must never point at a copy someone else can edit.

$script:PcScheduleTaskPath = '\PitCrew\'
$script:PcScheduleTaskName = 'Weekly cleanup'
# What the weekly run cleans: the two temp folders, nothing else
$script:PcScheduleTargets = @('user-temp', 'windows-temp')
# Sunday at noon; a PC that was off then runs it the next time it is on
$script:PcScheduleDay = 'Sunday'
$script:PcScheduleTime = '12:00'

function Get-PcInstalledRoot {
    # Where Install.bat puts PitCrew (src\Setup.ps1), from the known folder, not %ProgramFiles%
    Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PitCrew'
}

function Test-PcScheduleCodeTrusted([string]$Root) {
    # The task runs this code as administrator every week: the folder, PitCrew.ps1 and every
    # script and folder under src must be changeable by administrators only, and none a link
    # (a link's own permissions say nothing about where it leads)
    if (-not (Test-PcPathTrusted $Root)) { return $false }
    if (-not (Test-PcPathTrusted (Join-Path $Root 'PitCrew.ps1'))) { return $false }
    $src = Join-Path $Root 'src'
    if (-not (Test-PcPathTrusted $src)) { return $false }
    $pending = New-Object System.Collections.Generic.Stack[string]
    $pending.Push($src)
    while ($pending.Count -gt 0) {
        foreach ($item in @(Get-ChildItem -LiteralPath $pending.Pop() -Force -ErrorAction Stop)) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
            if ($item.PSIsContainer) {
                if (-not (Test-PcPathTrusted $item.FullName)) { return $false }
                $pending.Push($item.FullName)
            } elseif ($item.Extension -ieq '.ps1' -and -not (Test-PcPathTrusted $item.FullName)) { return $false }
        }
    }
    return $true
}

function Get-PcScheduleBlocker([string]$Root = $Pc.Root) {
    # Why this copy can't schedule the weekly run ($null when it can). Each reason has its text
    # as schedule.blocked.<reason>.
    $installed = (Get-PcInstalledRoot).TrimEnd('\')
    if (-not $Root -or $Root.TrimEnd('\') -ine $installed) { return 'notInstalled' }
    $codeTrusted = try { Test-PcScheduleCodeTrusted $installed } catch { $false }
    if (-not $codeTrusted) { return 'untrustedFolder' }
    if (-not (Test-PcAdmin)) { return 'needsAdmin' }
    if (Test-PcUserMismatch) { return 'otherUser' }
    if (-not (Test-PcPathTrusted $Pc.DataDir)) { return 'untrustedData' }
    return $null
}

function New-PcScheduleDefinition([string]$Root) {
    # Fixed arguments: the task never carries anything typed or read from elsewhere
    $powershell = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
    $script = Join-Path $Root 'PitCrew.ps1'
    [pscustomobject]@{
        Execute   = $powershell
        Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -ScheduledCleanup' -f $script
        Day       = $script:PcScheduleDay
        Time      = $script:PcScheduleTime
    }
}

function Get-PcScheduleTask {
    # The registered task, or $null. Read only; any error other than "not there" is raised
    try {
        return Get-ScheduledTask -TaskPath $script:PcScheduleTaskPath -TaskName $script:PcScheduleTaskName -ErrorAction Stop
    } catch {
        if ($_.CategoryInfo.Category -eq 'ObjectNotFound' -or $_.FullyQualifiedErrorId -like 'CmdletizationQuery_NotFound*') { return $null }
        throw
    }
}

function Get-PcScheduleState {
    # For the Cleanup page: on or off, when it last ran and how that went, and whether it can be changed
    $task = Get-PcScheduleTask
    $info = $null
    if ($task) { try { $info = $task | Get-ScheduledTaskInfo -ErrorAction Stop } catch { } }
    $last = if ($info -and $info.LastRunTime -and $info.LastRunTime.Year -gt 2000) { $info.LastRunTime } else { $null }
    [pscustomobject]@{
        On         = [bool]($task -and [string]$task.State -ne 'Disabled')
        Registered = [bool]$task
        LastRun    = $last
        LastResult = $(if ($last) { [int64]$info.LastTaskResult } else { $null })
        NextRun    = $(if ($info -and $info.NextRunTime -and $info.NextRunTime.Year -gt 2000) { $info.NextRunTime } else { $null })
        Blocker    = Get-PcScheduleBlocker
    }
}

function Register-PcScheduleTask($Definition) {
    Assert-PcRealSystem 'register the weekly cleanup task'
    $action = New-ScheduledTaskAction -Execute $Definition.Execute -Argument $Definition.Arguments
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $Definition.Day -At $Definition.Time
    # As the person signed in, with administrator rights (Windows' temp folder needs them), only
    # while signed in: no password is stored
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
    $null = Register-ScheduledTask -TaskPath $script:PcScheduleTaskPath -TaskName $script:PcScheduleTaskName -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Description 'PitCrew: deletes temp files older than a day, once a week. Turn it off in PitCrew > Cleanup.' -Force -ErrorAction Stop
}

function Unregister-PcScheduleTask {
    Assert-PcRealSystem 'remove the weekly cleanup task'
    if (Get-PcScheduleTask) { Unregister-ScheduledTask -TaskPath $script:PcScheduleTaskPath -TaskName $script:PcScheduleTaskName -Confirm:$false -ErrorAction Stop }
}

function Enable-PcScheduledCleanup {
    # Only from the window, after the person confirmed; every check again here
    $blocker = Get-PcScheduleBlocker
    if ($blocker) { throw (Get-PcText "schedule.blocked.$blocker") }
    Register-PcScheduleTask (New-PcScheduleDefinition (Get-PcInstalledRoot))
    Write-PcLog 'Weekly cleanup turned on'
}

function Disable-PcScheduledCleanup {
    if (-not (Test-PcAdmin)) { throw (Get-PcText 'error.needsAdmin') }
    Unregister-PcScheduleTask
    Write-PcLog 'Weekly cleanup turned off'
}

function Invoke-PcScheduledCleanup([string]$Root) {
    # What the task runs (PitCrew.ps1 -ScheduledCleanup). It checks again where it runs from and
    # that the data folder is ours before deleting anything; any doubt and it does nothing.
    $blocker = Get-PcScheduleBlocker $Root
    if ($blocker) {
        Write-PcLog "Weekly cleanup skipped: $blocker" 'Warn'
        return [pscustomobject]@{ Ran = $false; Reason = $blocker; Results = @() }
    }
    Assert-PcDataTrusted
    $results = @(Invoke-PcCleanup -Ids $script:PcScheduleTargets)
    $freed = [int64](($results | Measure-Object FreedBytes -Sum).Sum)
    Write-PcLog "Weekly cleanup freed $freed bytes"
    [pscustomobject]@{ Ran = $true; Reason = $null; Results = $results }
}
