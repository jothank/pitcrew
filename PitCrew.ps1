<#
.SYNOPSIS
    PitCrew: tune-up for Windows 10/11 where every change can be undone.

.DESCRIPTION
    Without parameters, opens the window (asks for administrator; if refused, opens read-only).
    The parameters below run without a window, for scripts and for checking a PC quickly.

.PARAMETER List
    Lists every tweak with its current state on this PC. Changes nothing.

.PARAMETER Apply
    Tweak ids to apply. Creates a restore point first and stops if that fails.

.PARAMETER Undo
    Tweak ids to undo (only ones PitCrew applied).

.PARAMETER Language
    Interface language, e.g. en, pt-BR, es. Defaults to the Windows language.

.PARAMETER ScheduledCleanup
    What the weekly cleanup tasks run, once the person turns it on in the Cleanup page: deletes temp
    files older than a day, from Windows' Temp folder when run as SYSTEM and from the person's own
    when run as them without administrator rights. Does nothing unless this is the installed copy in
    a folder only administrators can change, and never when run elevated as a person.

.PARAMETER NoRestorePoint
    Test mode for Windows Sandbox and VMs, which can't create restore points. Changes are still
    recorded in the undo journal. Don't use it on a real PC.

.EXAMPLE
    .\PitCrew.ps1 -List
.EXAMPLE
    .\PitCrew.ps1 -Apply privacy.advertising-id, privacy.activity-history
#>
[CmdletBinding(DefaultParameterSetName = 'Window')]
param(
    [Parameter(ParameterSetName = 'List')][switch]$List,
    [Parameter(ParameterSetName = 'Apply')][string[]]$Apply,
    [Parameter(ParameterSetName = 'Undo')][string[]]$Undo,
    [Parameter(ParameterSetName = 'Scheduled')][switch]$ScheduledCleanup,
    [string]$Language,
    [switch]$NoRestorePoint,
    # Set by the relaunch below so a refused UAC prompt doesn't loop
    [Parameter(ParameterSetName = 'Window')][switch]$NoElevate
)

$ErrorActionPreference = 'Stop'

# Windows' own modules only, before anything else runs. PSModulePath starts with
# Documents\WindowsPowerShell\Modules, which any program running as the user can write to: as
# administrator, a module planted there under the name of one PowerShell loads by itself on first
# use (Microsoft.PowerShell.Management for Join-Path or Test-Path, ScheduledTasks, Storage...)
# would run elevated. So only .NET calls here: the first cmdlet would already load its module
# from the old path. Both folders below only administrators can change. Background jobs share this.
$env:PSModulePath = [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell\v1.0\Modules') + ';' +
    [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'WindowsPowerShell\Modules')

# A 32-bit PowerShell on 64-bit Windows (started by a 32-bit program) would write machine settings
# into WOW6432Node, where they do nothing: hand over to the 64-bit one with the same arguments.
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    $native = Join-Path ([Environment]::GetFolderPath('Windows')) 'Sysnative\WindowsPowerShell\v1.0\powershell.exe'
    $forward = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    foreach ($p in $PSBoundParameters.GetEnumerator()) {
        if ($p.Value -is [switch]) { if ($p.Value.IsPresent) { $forward += "-$($p.Key)" } }
        else { $forward += "-$($p.Key)"; $forward += "`"$(@($p.Value) -join ',')`"" }
    }
    # Not -Wait: in Windows PowerShell 5.1 it also waits for everything the child starts (a browser
    # opened from a link), which would keep this console open
    $child = Start-Process -FilePath $native -ArgumentList $forward -NoNewWindow -PassThru
    $null = $child.Handle   # keeps the exit code readable after the process ends
    $child.WaitForExit()
    exit $child.ExitCode
}

if ($ScheduledCleanup) {
    # Started by a weekly task (src\Modules\Schedule.ps1), as SYSTEM or as the person without
    # administrator rights. Nothing else of PitCrew loads before this copy is shown to be the
    # installed one, in a folder only administrators can change. src\Core\Context.ps1, which holds
    # that check, is the one file read first: like this script, it is only as safe as the program
    # folder's permissions, which the check then confirms for everything else.
    . ([IO.Path]::Combine($PSScriptRoot, 'src\Core\Context.ps1'))
    if (Get-PcScheduleCodeBlocker $PSScriptRoot) { exit 3 }
}

. (Join-Path $PSScriptRoot 'src\Load.ps1')
# Language: -Language, then the one last picked in the window, then Windows' own, then English
if (-not $Language) {
    $saved = Get-PcPreference 'Language'
    if ($saved -match '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})?$' -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot "locales\$saved.json"))) { $Language = $saved }
}
Initialize-PcContext -Root $PSScriptRoot -Language $Language -SkipRestorePoint:$NoRestorePoint
if (Test-PcAdmin) {
    # Fails closed: if the folder can't be secured, every change is refused (Assert-PcDataTrusted)
    try { Protect-PcDataDir } catch { Write-PcLog "Could not secure $($Pc.DataDir): $($_.Exception.Message)" 'Error' }
}

if ($List) {
    Import-PcTweaks | ForEach-Object {
        [pscustomobject]@{
            Id    = $_.id
            State = Get-PcTweakState $_
            Risk  = $_.risk
            Title = Resolve-PcLocalized $_.title
        }
    } | Format-Table -AutoSize
    return
}

if ($ScheduledCleanup) {
    # It checks again where it runs from, and as whom, before deleting anything. Exit codes, which
    # Task Scheduler keeps as the last result (Get-PcScheduleOutcome): 0 cleaned, 1 a folder
    # failed, 3 skipped without deleting anything.
    $run = Invoke-PcScheduledCleanup -Root $PSScriptRoot
    if (-not $run.Ran) { exit 3 }
    exit $(if (@($run.Results | Where-Object Error).Count -gt 0) { 1 } else { 0 })
}

if ($Apply -or $Undo) {
    if (-not (Test-PcAdmin)) { throw (Get-PcText 'error.needsAdmin') }
    $tweaks = @(Import-PcTweaks)
    # "-File" passes "a,b" as one string, so split it here too
    $ids = @((@($Apply) + @($Undo)) -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $unknown = @($ids | Where-Object { $tweaks.id -notcontains $_ })
    if ($unknown) { throw "Unknown tweak id: $($unknown -join ', ')" }
    if ($Apply) {
        if (-not (New-PcRestorePoint -Description ('PitCrew {0:yyyy-MM-dd HH:mm}' -f (Get-Date)))) {
            throw (Get-PcText 'msg.noRestorePointAbort')
        }
        foreach ($id in $ids) {
            $changed = Invoke-PcTweak ($tweaks | Where-Object id -eq $id)
            if ($changed) { Write-Host "Applied $id" } else { Write-Host "Already in place: $id" }
        }
    } else {
        foreach ($id in $ids) { $r = Undo-PcTweak ($tweaks | Where-Object id -eq $id); Write-Host "Undid $id (skipped $($r.Skipped))" }
    }
    return
}

# --- Window ---------------------------------------------------------------------------------------

$needsSta = [Threading.Thread]::CurrentThread.ApartmentState -ne 'STA'
if (-not $NoElevate -and ($needsSta -or -not (Test-PcAdmin))) {
    $relaunch = "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -NoElevate"
    if ($Language) { $relaunch += " -Language $Language" }
    if ($NoRestorePoint) { $relaunch += ' -NoRestorePoint' }
    try {
        if (Test-PcAdmin) { Start-Process powershell.exe -ArgumentList $relaunch }
        else { Start-Process powershell.exe -Verb RunAs -ArgumentList $relaunch }
        return
    } catch {
        # UAC refused: open read-only in this process instead
        Write-PcLog 'Administrator refused; opening read-only'
    }
}

try {
    . (Join-Path $PSScriptRoot 'src\UI\Window.ps1')
    Show-PcWindow
} catch {
    Write-PcLog "Fatal: $($_.Exception.Message)`n$($_.ScriptStackTrace)" 'Error'
    Add-Type -AssemblyName PresentationFramework
    [void][System.Windows.MessageBox]::Show("PitCrew: $($_.Exception.Message)", 'PitCrew', 'OK', 'Error')
    # 2 tells PitCrew.exe the error was already shown; 1 (an error before this point) makes it say so
    exit 2
}
exit 0
