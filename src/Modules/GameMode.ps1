# Game mode: for a gaming session, PitCrew switches to the High performance power plan, can pause
# Windows Search indexing and close the apps the user picks. One click, or closing PitCrew, puts
# the plan and the indexing back. Apps it closed are not opened again (they asked to save, like a
# click on X; reopening them is the user's call).
#
# It is temporary, so it never touches the undo journal: what it changed goes to gamemode.json in
# the data folder, written BEFORE anything changes. A crash or a restart in the middle is then put
# back the next time PitCrew opens (a power plan survives a restart; a stopped service does not,
# Windows starts it again by itself).
#
# Putting back only touches what is still as game mode left it: a plan or a service the user
# changed in the meantime stays the way the user left it.

# High performance, then Ultimate performance (only when it was added to the list of plans)
$script:PcGameModePlans = @('8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c', 'e9a42b02-d5df-448d-aa00-03f14749eb61')
# The only service game mode may pause
$script:PcGameModeServices = @('WSearch')

# --- System reads and changes (replaced by fakes in the tests) ------------------------------------

function Get-PcServiceRunning([string]$Name) {
    # $true running, $false stopped, $null when the service doesn't exist
    $s = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $s) { return $null }
    return $s.Status -eq 'Running'
}

function Stop-PcServiceNow([string]$Name) {
    Assert-PcRealSystem "stop service $Name"
    # No -Force: a service other services depend on stays running rather than taking them down too
    Stop-Service -Name $Name -ErrorAction Stop
}

function Start-PcServiceNow([string]$Name) {
    Assert-PcRealSystem "start service $Name"
    Start-Service -Name $Name -ErrorAction Stop
}

function Get-PcProcessStartTicks([int]$Id) {
    # PID plus start time: a PID freed by a closed PitCrew can be reused by another program
    $p = Get-Process -Id $Id -ErrorAction SilentlyContinue
    if (-not $p) { return $null }
    try { return $p.StartTime.ToUniversalTime().Ticks } catch { return $null }
}

# --- The state file ---------------------------------------------------------------------------

function Get-PcGameModeFile { Join-Path $Pc.DataDir 'gamemode.json' }

function ConvertTo-PcGameModeState($Raw) {
    # Only what this file is allowed to say: plan GUIDs from the list above or any real GUID for
    # the one before, and only the services game mode may pause. Anything else is ignored.
    if (-not $Raw -or $Raw.version -ne 1) { return $null }
    $plan = [string]$Raw.plan
    $previous = [string]$Raw.previousPlan
    if ($plan -and ($script:PcGameModePlans -notcontains $plan.ToLowerInvariant() -or -not (Test-PcGuid $previous))) { $plan = ''; $previous = '' }
    $started = [datetime]::MinValue
    [void][datetime]::TryParse([string]$Raw.started, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$started)
    [pscustomobject]@{
        Started      = $started
        OwnerPid     = [int]$Raw.ownerPid
        OwnerStart   = [int64]$Raw.ownerStart
        Plan         = $plan.ToLowerInvariant()
        PreviousPlan = $previous.ToLowerInvariant()
        Services     = @(@($Raw.services) | Where-Object { $script:PcGameModeServices -contains [string]$_ } | ForEach-Object { [string]$_ })
        ClosedApps   = @(@($Raw.closedApps) | Where-Object { $_ } | ForEach-Object { [string]$_ } | Select-Object -First 50)
    }
}

function Get-PcGameModeState {
    # $null when game mode is off; a state with Invalid when the file can't be used
    $path = Get-PcGameModeFile
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    Assert-PcDataTrusted
    $state = $null
    try { $state = ConvertTo-PcGameModeState (Read-PcJson $path) } catch { Write-PcLog "gamemode.json not read: $($_.Exception.Message)" 'Warn' }
    if (-not $state) { return [pscustomobject]@{ Invalid = $true } }
    return $state
}

function Save-PcGameModeState($State) {
    Use-PcJournalLock {
        $path = Join-Path (Get-PcDataPath '') 'gamemode.json'
        $temp = "$path.tmp"
        $data = [ordered]@{
            version = 1; started = $State.Started.ToString('o'); ownerPid = $State.OwnerPid; ownerStart = $State.OwnerStart
            previousPlan = $State.PreviousPlan; plan = $State.Plan; services = @($State.Services); closedApps = @($State.ClosedApps)
        }
        # Written beside it and swapped in, so a crash mid-write never leaves half a file
        Write-PcJson $temp ([pscustomobject]$data)
        if (Test-Path -LiteralPath $path) { [IO.File]::Replace($temp, $path, [NullString]::Value) } else { [IO.File]::Move($temp, $path) }
    }
}

function Remove-PcGameModeState {
    Use-PcJournalLock { Remove-Item -LiteralPath (Get-PcGameModeFile) -Force -ErrorAction SilentlyContinue }
}

function Test-PcGameModeOwnerAlive($State) {
    # Another PitCrew window that turned it on is still open: that one puts things back
    if (-not $State -or $State.OwnerPid -le 0) { return $false }
    $ticks = Get-PcProcessStartTicks $State.OwnerPid
    return $null -ne $ticks -and $ticks -eq $State.OwnerStart
}

# --- What can be done on this PC ----------------------------------------------------------------

function Get-PcGameModePlan([string[]]$Schemes) {
    foreach ($guid in $script:PcGameModePlans) { if (@($Schemes) -contains $guid) { return $guid } }
    return $null
}

function Get-PcGameModeOptions {
    # The power plan it would switch to (if any), whether indexing runs now, and the apps that
    # could be closed (windows only, the same list and rules as the Memory page)
    $schemes = @(Get-PcPowerSchemes)
    $current = try { Get-PcActivePowerScheme } catch { $null }
    $apps = try { @(Get-PcMemoryGroups -Top 30 | Where-Object Closable) } catch { @() }
    [pscustomobject]@{
        Plan        = Get-PcGameModePlan $schemes
        CurrentPlan = $current
        Indexing    = Get-PcServiceRunning 'WSearch'
        Apps        = $apps
    }
}

# --- On and off ---------------------------------------------------------------------------------

function Start-PcGameMode {
    param([bool]$Power, [bool]$PauseIndexing, [string[]]$CloseKeys = @(), $Sync)
    if (Get-PcGameModeState) { throw (Get-PcText 'gamemode.alreadyOn') }
    $state = [pscustomobject]@{
        Started = Get-Date; OwnerPid = $PID; OwnerStart = [int64](Get-PcProcessStartTicks $PID)
        PreviousPlan = ''; Plan = ''; Services = @(); ClosedApps = @()
    }
    if ($Power) {
        $target = Get-PcGameModePlan @(Get-PcPowerSchemes)
        $current = Get-PcActivePowerScheme
        if ($target -and $current -ne $target) { $state.PreviousPlan = $current; $state.Plan = $target }
    }
    if ($PauseIndexing -and (Get-PcServiceRunning 'WSearch') -eq $true) { $state.Services = @('WSearch') }
    $result = [pscustomobject]@{ Plan = $state.Plan; PreviousPlan = $state.PreviousPlan; Services = @(); Closed = 0; Failed = @(); Changed = $false }

    if ($state.Plan -or $state.Services.Count -gt 0) {
        # Recorded before anything changes: if PitCrew stops halfway, the next start puts it back
        Save-PcGameModeState $state
        if ($state.Plan) {
            try { Set-PcActivePowerScheme $state.Plan }
            catch {
                Write-PcLog "Game mode: power plan not switched: $($_.Exception.Message)" 'Warn'
                $result.Failed += 'plan'; $result.Plan = ''; $state.Plan = ''; $state.PreviousPlan = ''
            }
        }
        $stopped = @()
        foreach ($name in $state.Services) {
            try { Stop-PcServiceNow $name; $stopped += $name }
            catch { Write-PcLog "Game mode: $name not stopped: $($_.Exception.Message)" 'Warn'; $result.Failed += $name }
        }
        $state.Services = $stopped
        $result.Services = $stopped
    }
    if (@($CloseKeys).Count -gt 0) {
        if ($Sync) { $Sync.Status = Get-PcText 'status.closingApps' }
        $result.Closed = [int](Close-PcProcessWindows -Keys $CloseKeys)
    }
    $result.Changed = [bool]($state.Plan -or $state.Services.Count -gt 0)
    # What really changed; nothing to put back means game mode isn't on at all
    if ($result.Changed) { Save-PcGameModeState $state } else { Remove-PcGameModeState }
    Write-PcLog ("Game mode on: plan {0} (was {1}), paused {2}, closed {3}" -f $state.Plan, $state.PreviousPlan, ($state.Services -join ','), $result.Closed)
    return $result
}

function Stop-PcGameMode {
    # Puts back what is still as game mode left it; returns what happened to each part, or $null
    # when it wasn't on
    $state = Get-PcGameModeState
    if (-not $state) { return $null }
    $report = [pscustomobject]@{ Invalid = [bool]$state.Invalid; Started = $state.Started; Plan = $null; PreviousPlan = $state.PreviousPlan; Services = @() }
    if (-not $state.Invalid) {
        if ($state.Plan) {
            $report.Plan = try {
                $current = Get-PcActivePowerScheme
                if ($current -ne $state.Plan) { 'changed' }
                elseif (@(Get-PcPowerSchemes) -notcontains $state.PreviousPlan) { 'missing' }
                else { Set-PcActivePowerScheme $state.PreviousPlan; 'restored' }
            } catch { Write-PcLog "Game mode: power plan not put back: $($_.Exception.Message)" 'Warn'; 'failed' }
        }
        foreach ($name in $state.Services) {
            $outcome = try {
                $running = Get-PcServiceRunning $name
                if ($null -eq $running) { 'missing' }
                elseif ($running) { 'already' }
                # Disabled since: someone chose that, so it stays stopped
                elseif ((Get-PcServiceStartup $name) -eq 'Disabled') { 'changed' }
                else { Start-PcServiceNow $name; 'restored' }
            } catch { Write-PcLog "Game mode: $name not started again: $($_.Exception.Message)" 'Warn'; 'failed' }
            $report.Services += [pscustomobject]@{ Name = $name; Result = $outcome }
        }
    }
    # Gone even when a part failed: trying again wouldn't change why it failed, and a stale file
    # would make the next PitCrew undo things the user set since
    Remove-PcGameModeState
    Write-PcLog ("Game mode off: plan {0}, services {1}" -f $report.Plan, (@($report.Services | ForEach-Object { "$($_.Name)=$($_.Result)" }) -join ','))
    return $report
}

function Get-PcGameModeReportText($Report, [hashtable]$PlanNames = @{}) {
    # One line per part, for the message shown after turning it off
    if (-not $Report) { return '' }
    if ($Report.Invalid) { return Get-PcText 'gamemode.off.invalid' }
    $lines = @()
    if ($Report.Plan) {
        $name = if ($PlanNames[$Report.PreviousPlan]) { $PlanNames[$Report.PreviousPlan] } else { $Report.PreviousPlan }
        $lines += Get-PcText "gamemode.off.plan.$($Report.Plan)" -FormatArgs $name
    }
    foreach ($s in @($Report.Services)) { $lines += Get-PcText "gamemode.off.indexing.$($s.Result)" }
    if ($lines.Count -eq 0) { $lines += Get-PcText 'gamemode.off.nothing' }
    return ($lines -join "`n")
}
