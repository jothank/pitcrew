# One-off maintenance jobs: system file repair, component store cleanup, drive optimization, a
# read-only disk check, disk health, DNS cache and a full driver backup. Each returns plain result
# lines for the window to show.

$script:PcMaintenanceTasks = @(
    [pscustomobject]@{ Id = 'repair'; TextKey = 'maintenance.repair'; Long = $true }
    [pscustomobject]@{ Id = 'component-cleanup'; TextKey = 'maintenance.componentCleanup'; Long = $true }
    [pscustomobject]@{ Id = 'optimize-drives'; TextKey = 'maintenance.optimizeDrives'; Long = $true }
    [pscustomobject]@{ Id = 'check-disk'; TextKey = 'maintenance.checkDisk'; Long = $true }
    [pscustomobject]@{ Id = 'disk-health'; TextKey = 'maintenance.diskHealth'; Long = $false }
    [pscustomobject]@{ Id = 'flush-dns'; TextKey = 'maintenance.flushDns'; Long = $false }
    [pscustomobject]@{ Id = 'driver-backup'; TextKey = 'maintenance.driverBackup'; Long = $false }
    [pscustomobject]@{ Id = 'network-reset'; TextKey = 'maintenance.networkReset'; Long = $false }
    [pscustomobject]@{ Id = 'update-reset'; TextKey = 'maintenance.updateReset'; Long = $false }
)

# Stopped while Windows Update's download folder is moved aside, and started again afterwards if
# they were running. The cryptographic service (catroot2) is handled on its own: see Reset-PcWindowsUpdate.
$script:PcUpdateResetServices = @('wuauserv', 'bits', 'dosvc')

function Get-PcFixedVolumes {
    # Local fixed NTFS drives with a letter: the ones both Optimize-Volume and Repair-Volume -Scan handle
    @(Get-Volume | Where-Object { $_.DriveType -eq 'Fixed' -and [string]$_.DriveLetter -match '^[A-Z]$' -and $_.FileSystem -eq 'NTFS' } |
        Sort-Object DriveLetter)
}

function Invoke-PcOptimizeDrives($Sync) {
    $volumes = Get-PcFixedVolumes
    if ($volumes.Count -eq 0) { return Get-PcText 'maintenance.noVolumes' }
    foreach ($v in $volumes) {
        $drive = "$($v.DriveLetter):"
        if ($Sync) { $Sync.Status = Get-PcText 'status.running' -FormatArgs "Optimize-Volume $drive" }
        try {
            # No operation flag: Windows picks TRIM for SSDs and defragmentation for hard disks,
            # the same as its weekly "Optimize drives" task
            Optimize-Volume -DriveLetter $v.DriveLetter -ErrorAction Stop
            Write-PcLog "Optimize-Volume $drive done"
            Get-PcText 'maintenance.optimizeDone' -FormatArgs $drive
        } catch {
            Write-PcLog "Optimize-Volume $drive failed: $($_.Exception.Message)" 'Warn'
            Get-PcText 'maintenance.optimizeFailed' -FormatArgs $drive, $_.Exception.Message
        }
    }
}

function Invoke-PcCheckDisks($Sync) {
    $volumes = Get-PcFixedVolumes
    if ($volumes.Count -eq 0) { return Get-PcText 'maintenance.noVolumes' }
    foreach ($v in $volumes) {
        $drive = "$($v.DriveLetter):"
        if ($Sync) { $Sync.Status = Get-PcText 'status.running' -FormatArgs "Repair-Volume -Scan $drive" }
        try {
            # -Scan only reads and reports, online; any repair is left to Windows' own tools
            $result = [string](Repair-Volume -DriveLetter $v.DriveLetter -Scan -ErrorAction Stop)
            Write-PcLog "Repair-Volume -Scan $drive : $result"
            if ($result -eq 'NoErrorsFound') { Get-PcText 'maintenance.checkOk' -FormatArgs $drive }
            else { Get-PcText 'maintenance.checkProblems' -FormatArgs $drive }
        } catch {
            Write-PcLog "Repair-Volume -Scan $drive failed: $($_.Exception.Message)" 'Warn'
            Get-PcText 'maintenance.checkFailed' -FormatArgs $drive, $_.Exception.Message
        }
    }
}

function Invoke-PcFlushDns {
    try {
        Clear-PcDnsCache
        return Get-PcText 'maintenance.flushDnsDone'
    } catch { return Get-PcText 'msg.error' -FormatArgs $_.Exception.Message }
}

function Get-PcCbsLogTail([int64]$FromLength) {
    # CBS.log lines are English on every Windows language, unlike SFC's own (UTF-16) output
    $log = Join-Path ([Environment]::GetFolderPath('Windows')) 'Logs\CBS\CBS.log'
    if (-not (Test-Path -LiteralPath $log)) { return '' }
    $stream = [IO.File]::Open($log, 'Open', 'Read', 'ReadWrite')
    try {
        if ($stream.Length -ge $FromLength) { [void]$stream.Seek($FromLength, 'Begin') }
        return (New-Object IO.StreamReader($stream)).ReadToEnd()
    } finally { $stream.Dispose() }
}

function Invoke-PcSystemRepair($Sync) {
    $lines = @()
    if ($Sync) { $Sync.Status = Get-PcText 'status.running' -FormatArgs 'DISM /RestoreHealth' }
    $null = & (Get-PcSystemExe 'dism.exe') /Online /Cleanup-Image /RestoreHealth /NoRestart
    $dismCode = $LASTEXITCODE
    Write-PcLog "DISM RestoreHealth exit $dismCode"

    $log = Join-Path ([Environment]::GetFolderPath('Windows')) 'Logs\CBS\CBS.log'
    $startLength = if (Test-Path -LiteralPath $log) { (Get-Item -LiteralPath $log).Length } else { 0 }
    if ($Sync) { $Sync.Status = Get-PcText 'status.running' -FormatArgs 'SFC /scannow' }
    $null = & (Get-PcSystemExe 'sfc.exe') /scannow
    $sfcCode = $LASTEXITCODE
    $tail = Get-PcCbsLogTail $startLength
    Write-PcLog "SFC exit $sfcCode"

    if ($dismCode -ne 0 -or $tail -match 'Cannot repair member file') { $lines += Get-PcText 'maintenance.repairFailed' }
    elseif ($tail -match 'Repair(ing|ed) (corrupted )?(member )?file|Repairing \d+ components') { $lines += Get-PcText 'maintenance.repairFixed' }
    else { $lines += Get-PcText 'maintenance.repairOk' }
    return $lines
}

function Invoke-PcComponentCleanup($Sync) {
    if ($Sync) { $Sync.Status = Get-PcText 'status.running' -FormatArgs 'DISM /StartComponentCleanup' }
    # Never /ResetBase: it makes the installed updates impossible to uninstall
    $null = & (Get-PcSystemExe 'dism.exe') /Online /Cleanup-Image /StartComponentCleanup /NoRestart
    $code = $LASTEXITCODE
    Write-PcLog "DISM StartComponentCleanup exit $code"
    if ($code -eq 0) { return Get-PcText 'maintenance.componentDone' }
    return Get-PcText 'maintenance.componentFailed' -FormatArgs $code
}

function Get-PcDiskHealth {
    foreach ($disk in Get-PhysicalDisk) {
        $health = [string]$disk.HealthStatus
        if (@('Healthy', 'Warning', 'Unhealthy') -notcontains $health) { $health = 'Unknown' }
        $line = Get-PcText 'maintenance.diskLine' -FormatArgs $disk.FriendlyName, $disk.MediaType, (Get-PcText "disk.$health")
        try {
            # Reliability counters need administrator rights
            $c = $disk | Get-StorageReliabilityCounter -ErrorAction Stop
            $line += ' - ' + (Get-PcText 'maintenance.diskDetails' -FormatArgs ([int]$c.Wear), ([int]$c.Temperature), ([int]$c.ReadErrorsTotal))
        } catch { }
        $line
    }
}

function Get-PcDriverBackupFolder {
    Join-Path ([Environment]::GetFolderPath('MyDocuments')) ('PitCrew\drivers-{0:yyyy-MM-dd_HHmm}' -f (Get-Date))
}

function Invoke-PcDriverBackup([string]$Destination) {
    New-Item -ItemType Directory -Force -Path $Destination | Out-Null
    $null = & (Get-PcSystemExe 'pnputil.exe') /export-driver * $Destination
    $code = $LASTEXITCODE
    Write-PcLog "Driver backup to $Destination exit $code"
    if ($code -eq 0) { return Get-PcText 'maintenance.driverBackupDone' -FormatArgs $Destination }
    return Get-PcText 'maintenance.driverBackupFailed' -FormatArgs $code
}

function Get-PcSystemExe([string]$Name) {
    # From the System folder Windows reports, not from PATH
    Join-Path ([Environment]::GetFolderPath('System')) $Name
}

function Clear-PcDnsCache {
    Assert-PcRealSystem 'clear the DNS cache'
    Clear-DnsClientCache -ErrorAction Stop
}

function Invoke-PcNetsh([string[]]$Arguments) {
    Assert-PcRealSystem "netsh $($Arguments -join ' ')"
    # Error lines from netsh are read as text: with "Stop" the first one would end the job here
    $ErrorActionPreference = 'Continue'
    # A netsh that never starts must not report the code of the program before it
    $global:LASTEXITCODE = -1
    $output = & (Get-PcSystemExe 'netsh.exe') @Arguments 2>&1 | ForEach-Object { "$_" }
    $code = $LASTEXITCODE
    Write-PcLog "netsh $($Arguments -join ' ') exit $code`: $(@($output) -join ' ')"
    return $code
}

function Save-PcNetworkSnapshot {
    # Before the network reset: today's settings as text, in the data folder only administrators
    # change, so whatever was set by hand can be looked up and set again ("netsh -f
    # interface-dump.txt" puts the interface settings back). No copy, no reset.
    Assert-PcRealSystem 'save the network settings'
    $folder = Join-Path (Get-PcDataPath 'network') ('before-reset-{0:yyyyMMdd-HHmmss}' -f (Get-Date))
    New-Item -ItemType Directory -Force -Path $folder | Out-Null
    $ErrorActionPreference = 'Continue'
    $netsh = Get-PcSystemExe 'netsh.exe'
    $global:LASTEXITCODE = -1
    $dump = @(& $netsh -c interface dump 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0 -or $dump.Count -eq 0) { throw "netsh interface dump ($LASTEXITCODE)" }
    Set-Content -LiteralPath (Join-Path $folder 'interface-dump.txt') -Value $dump -Encoding UTF8 -ErrorAction Stop
    Set-Content -LiteralPath (Join-Path $folder 'winsock-catalog.txt') -Value @(& $netsh winsock show catalog 2>&1 | ForEach-Object { "$_" }) -Encoding UTF8 -ErrorAction Stop
    $config = try {
        (Get-NetIPConfiguration -Detailed -ErrorAction Stop | Out-String -Width 300) +
        (Get-NetRoute -PolicyStore PersistentStore -ErrorAction SilentlyContinue | Format-Table -AutoSize | Out-String -Width 300) +
        (Get-NetIPInterface -ErrorAction SilentlyContinue | Format-Table ifIndex, InterfaceAlias, AddressFamily, NlMtu, InterfaceMetric, Dhcp -AutoSize | Out-String -Width 300)
    } catch { "Not read: $($_.Exception.Message)" }
    Set-Content -LiteralPath (Join-Path $folder 'ip-config.txt') -Value $config -Encoding UTF8 -ErrorAction Stop
    Write-PcLog "Network settings saved to $folder"
    return $folder
}

function Invoke-PcNetworkReset($Sync) {
    # The usual cure for "connected but nothing opens": the Winsock catalog and the TCP/IP settings
    # back to Windows' defaults, then the DNS cache. Addresses are not released or renewed: that would
    # cut the connection while PitCrew is still running. Both resets finish with a restart.
    if ($Sync) { $Sync.Status = Get-PcText 'status.running' -FormatArgs 'netsh interface dump' }
    try { $copy = Save-PcNetworkSnapshot } catch {
        Write-PcLog "Network reset not run, no copy saved: $($_.Exception.Message)" 'Warn'
        return Get-PcText 'maintenance.networkNoCopy' -FormatArgs $_.Exception.Message
    }
    if ($Sync) { $Sync.Status = Get-PcText 'status.running' -FormatArgs 'netsh winsock reset' }
    $winsock = Invoke-PcNetsh @('winsock', 'reset')
    if ($Sync) { $Sync.Status = Get-PcText 'status.running' -FormatArgs 'netsh int ip reset' }
    # netsh's own list of what it reset goes next to the copy
    $ip = Invoke-PcNetsh @('int', 'ip', 'reset', (Join-Path $copy 'int-ip-reset.log'))
    try { Clear-PcDnsCache } catch { Write-PcLog "DNS cache not cleared: $($_.Exception.Message)" 'Warn' }
    $lines = @()
    if ($winsock -ne 0) { $lines += Get-PcText 'maintenance.networkFailed' -FormatArgs 'netsh winsock reset', $winsock }
    # netsh int ip reset stops at a few keys Windows protects and says so, after resetting the rest:
    # the same cautions and the restart apply
    if ($ip -ne 0) { $lines += Get-PcText 'maintenance.networkFailed' -FormatArgs 'netsh int ip reset', $ip }
    $lines += Get-PcText $(if ($winsock -eq 0 -and $ip -eq 0) { 'maintenance.networkDone' } else { 'maintenance.networkRestart' })
    $lines += Get-PcText 'maintenance.networkCopy' -FormatArgs $copy
    return $lines -join "`n"
}

function Get-PcUpdateCacheFolders {
    Assert-PcRealSystem 'Windows Update folders'
    # Known folders, not %windir%: an environment variable can point anywhere
    [pscustomobject]@{
        Downloads = Join-Path ([Environment]::GetFolderPath('Windows')) 'SoftwareDistribution'
        Catalogs  = Join-Path ([Environment]::GetFolderPath('System')) 'catroot2'
    }
}

function Test-PcUpdateBusy {
    # A restart Windows is waiting for, or an update being installed now: the folder may still be
    # needed, so the reset waits for a restart. Reads only.
    (Test-PcRebootPending) -or [bool](Get-PcServiceRunning 'TrustedInstaller')
}

function Get-PcRunningDependents([string]$Name) {
    # Services (and drivers) running now that need this one: stopping it would take them down too
    $s = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $s) { return @() }
    @($s.DependentServices | Where-Object { $_.Status -ne 'Stopped' } | ForEach-Object Name)
}

function Stop-PcServiceWithin([string]$Name, [int]$Seconds = 60) {
    Assert-PcRealSystem "stop service $Name"
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = -1
    # sc.exe asks the service manager directly: Windows itself refuses (1051) while a service that
    # depends on this one runs, so nothing else is ever stopped along with it. 1061: already
    # stopping; 1062: not running.
    $out = @(& (Get-PcSystemExe 'sc.exe') stop $Name 2>&1 | ForEach-Object { "$_" })
    $code = $LASTEXITCODE
    if (@(0, 1061, 1062) -notcontains $code) { throw "sc stop $Name ($code): $(($out | Where-Object { $_.Trim() }) -join ' ')" }
    # A service stuck while stopping would otherwise keep the job (and the window) waiting forever
    try { (Get-Service -Name $Name -ErrorAction Stop).WaitForStatus('Stopped', [TimeSpan]::FromSeconds($Seconds)) }
    catch { throw "$Name did not stop within $Seconds s" }
}

function Start-PcServiceWithin([string]$Name, [int]$Seconds = 60) {
    Assert-PcRealSystem "start service $Name"
    $s = Get-Service -Name $Name -ErrorAction Stop
    if ($s.Status -eq 'Running') { return }
    if ($s.Status -eq 'Stopped') { $s.Start() }
    $s.WaitForStatus('Running', [TimeSpan]::FromSeconds($Seconds))
}

function Move-PcFolderAside([string]$Path) {
    # Renamed in place with the time in its name, never deleted: Windows makes a new, empty one
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (-not $item.PSIsContainer) { throw "not a folder: $Path" }
    # A folder moved to another drive with a link: renaming the link would quietly undo that move
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "is a link, left as it is: $Path" }
    $target = '{0}.bak-{1:yyyyMMdd-HHmmss}' -f $item.FullName.TrimEnd('\'), (Get-Date)
    if (Test-Path -LiteralPath $target) { throw "already exists: $target" }
    [IO.Directory]::Move($item.FullName, $target)
    Write-PcLog "Moved $($item.FullName) to $target"
    return $target
}

function Reset-PcWindowsUpdate($Sync) {
    # Windows Update stuck on an error: its services stop for a moment, its download folder
    # (SoftwareDistribution) is renamed and they start again; Windows downloads what it needs anew.
    # catroot2 (Windows' signature catalog database) is renamed too, but only when the cryptographic
    # service can stop without taking running services with it (AppLocker and Smart App Control
    # depend on it): those are never stopped, and Windows itself refuses if one starts meanwhile.
    if ($Sync) { $Sync.Status = Get-PcText 'status.running' -FormatArgs (Get-PcText 'maintenance.updateReset') }
    $folders = Get-PcUpdateCacheFolders
    if (Test-PcUpdateBusy) { return Get-PcText 'maintenance.updateResetRestartFirst' }
    $lines = @()
    $stopped = New-Object System.Collections.Generic.List[string]
    $notStarted = @()
    $stopUpdateServices = {
        foreach ($name in $script:PcUpdateResetServices) {
            # Written down before stopping: whatever happens next, it is started again
            if (Get-PcServiceRunning $name) { if (-not $stopped.Contains($name)) { $stopped.Add($name) }; Stop-PcServiceWithin $name }
        }
    }
    try {
        $failed = $false
        try {
            & $stopUpdateServices
            if (-not (Test-Path -LiteralPath $folders.Downloads)) { $lines += Get-PcText 'maintenance.folderMissing' -FormatArgs $folders.Downloads }
            else {
                $moved = try { Move-PcFolderAside $folders.Downloads } catch {
                    # Windows Update's own scheduler can start a service again in between: once more
                    Write-PcLog "SoftwareDistribution not moved, trying again: $($_.Exception.Message)" 'Warn'
                    & $stopUpdateServices
                    Start-Sleep -Seconds 2
                    Move-PcFolderAside $folders.Downloads
                }
                $lines += Get-PcText 'maintenance.updateResetDone' -FormatArgs $moved
            }
        } catch {
            # A service that won't stop, or a file still in use: a rename is all or nothing, so nothing moved
            Write-PcLog "Windows Update reset stopped: $($_.Exception.Message)" 'Warn'
            $lines += Get-PcText 'maintenance.updateResetFailed' -FormatArgs $_.Exception.Message
            $failed = $true
        }
        if (-not $failed) {
            try {
                if (-not (Test-Path -LiteralPath $folders.Catalogs)) { $lines += Get-PcText 'maintenance.folderMissing' -FormatArgs $folders.Catalogs }
                elseif (@(Get-PcRunningDependents 'cryptsvc').Count -gt 0) { $lines += Get-PcText 'maintenance.catrootSkipped' }
                else {
                    if (Get-PcServiceRunning 'cryptsvc') { $stopped.Add('cryptsvc'); Stop-PcServiceWithin 'cryptsvc' }
                    $lines += Get-PcText 'maintenance.catrootDone' -FormatArgs (Move-PcFolderAside $folders.Catalogs)
                }
            } catch {
                Write-PcLog "catroot2 not moved: $($_.Exception.Message)" 'Warn'
                $lines += Get-PcText 'maintenance.catrootFailed' -FormatArgs $_.Exception.Message
            }
        }
    } finally {
        # Whatever was running runs again, most needed first; the texts come after, so nothing
        # (a text that fails to format, say) can stop a service from being started
        for ($i = $stopped.Count - 1; $i -ge 0; $i--) {
            try { Start-PcServiceWithin $stopped[$i] } catch {
                Write-PcLog "$($stopped[$i]) not started again: $($_.Exception.Message)" 'Warn'
                $notStarted += $stopped[$i]
            }
        }
    }
    foreach ($n in $notStarted) { $lines += Get-PcText 'maintenance.serviceNotRestarted' -FormatArgs $n }
    return $lines -join "`n"
}

function Invoke-PcMaintenance {
    param([Parameter(Mandatory)][string[]]$Ids, $Sync, [string]$DriverBackupFolder)
    foreach ($id in $Ids) {
        switch ($id) {
            'repair'            { Invoke-PcSystemRepair $Sync }
            'component-cleanup' { Invoke-PcComponentCleanup $Sync }
            'optimize-drives'   { Invoke-PcOptimizeDrives $Sync }
            'check-disk'        { Invoke-PcCheckDisks $Sync }
            'disk-health'       { Get-PcDiskHealth }
            'flush-dns'         { Invoke-PcFlushDns }
            'network-reset'     { Invoke-PcNetworkReset $Sync }
            'update-reset'      { Reset-PcWindowsUpdate $Sync }
            'driver-backup'     {
                if (-not $DriverBackupFolder) { $DriverBackupFolder = Get-PcDriverBackupFolder }
                if ($Sync) { $Sync.Status = Get-PcText 'status.running' -FormatArgs (Get-PcText 'maintenance.driverBackup') }
                Invoke-PcDriverBackup $DriverBackupFolder
            }
            default { throw "Unknown maintenance task: $id" }
        }
    }
}
