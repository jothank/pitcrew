# Health over time: how worn the battery is, how stable Windows has been, what crashed or failed,
# how long start-up takes and how worn the disks are. Only facts Windows already keeps (the
# Reliability Monitor, the battery report, the boot performance log, the disks' own counters):
# no score, and PitCrew records nothing of its own, so opening the page writes nothing to its data
# folder (the one exception, a battery report deleted at once, is explained in Get-PcBatteryHistory).
#
# Get-PcHealthFacts reads (each part on its own, so one that fails leaves the rest). Only the Read-*
# and Invoke-* functions touch the system, so the tests replace them. ConvertTo-PcHealthCards and
# ConvertTo-PcHealthCharts turn the facts into what the page shows without touching the system.

# Problem kinds, in the order the page lists them
$script:PcHealthKinds = @('appCrash', 'appHang', 'windowsFailure', 'updateFailed', 'other')
# How far back stability and problems go: what the Reliability Monitor itself shows
$script:PcHealthDays = 30
# Most bars a chart gets; the battery history is thinned to fit
$script:PcHealthMaxBars = 52

function Get-PcHealthSince([datetime]$Now) {
    # The last 30 calendar days, today included
    $Now.Date.AddDays(1 - $script:PcHealthDays)
}

function Test-PcHealthClassMissing($ErrorRecord) {
    # The class isn't there at all (no battery driver, Reliability Monitor provider removed).
    # Checked by code: the message is in the language of Windows.
    $code = [string]$ErrorRecord.Exception.NativeErrorCode
    $code -eq 'InvalidClass' -or $code -eq 'InvalidNamespace' -or [string]$ErrorRecord.FullyQualifiedErrorId -match '0x80041010|0x8004100E'
}

# --- Batteries ------------------------------------------------------------------------------------

function Read-PcBatteryWmi {
    # Windows' own battery classes, readable without administrator rights. $null when there is no
    # battery: a desktop doesn't even have the class, and that is not an error.
    try { $static = @(Get-CimInstance -Namespace 'root/wmi' -ClassName BatteryStaticData -OperationTimeoutSec 15 -ErrorAction Stop) }
    catch { if (Test-PcHealthClassMissing $_) { return $null }; throw }
    if ($static.Count -eq 0) { return $null }
    # A battery that doesn't count its cycles lacks that class: the rest is still worth showing
    [pscustomobject]@{
        Static = $static
        Full   = @(Get-CimInstance -Namespace 'root/wmi' -ClassName BatteryFullChargedCapacity -OperationTimeoutSec 15 -ErrorAction SilentlyContinue)
        Cycles = @(Get-CimInstance -Namespace 'root/wmi' -ClassName BatteryCycleCount -OperationTimeoutSec 15 -ErrorAction SilentlyContinue)
        Charge = @(Get-CimInstance -ClassName Win32_Battery -OperationTimeoutSec 15 -ErrorAction SilentlyContinue)
    }
}

function Get-PcWearPercent($Full, $Design) {
    # How much of its capacity when new the battery has lost, 0-100; $null when either is unknown
    if ($null -eq $Full -or -not ($Design -gt 0)) { return $null }
    $wear = [Math]::Round(100 * (1 - [double]$Full / [double]$Design), [MidpointRounding]::AwayFromZero)
    [int][Math]::Max(0, [Math]::Min(100, $wear))
}

function ConvertTo-PcBatteries($Raw) {
    # One entry per battery, matched across the classes by InstanceName
    if (-not $Raw) { return }
    $static = @($Raw.Static | Where-Object { $_ })
    $charge = @($Raw.Charge | Where-Object { $_ })
    for ($i = 0; $i -lt $static.Count; $i++) {
        $s = $static[$i]
        $id = [string]$s.InstanceName
        $f = @($Raw.Full | Where-Object { $_ -and [string]$_.InstanceName -eq $id })[0]
        $c = @($Raw.Cycles | Where-Object { $_ -and [string]$_.InstanceName -eq $id })[0]
        $design = $null
        if ([int64]$s.DesignedCapacity -gt 0) { $design = [int64]$s.DesignedCapacity }
        $full = $null
        if ($f -and $null -ne $f.FullChargedCapacity) { $full = [int64]$f.FullChargedCapacity }
        # Many batteries report 0 cycles because they don't count them: 0 is "unknown", not "new"
        $cycles = $null
        if ($c -and [int64]$c.CycleCount -gt 0) { $cycles = [int64]$c.CycleCount }
        # Win32_Battery has no InstanceName; Windows lists the batteries in the same order in both
        $percent = $null
        if ($charge.Count -eq $static.Count -and $null -ne $charge[$i].EstimatedChargeRemaining) { $percent = [int]$charge[$i].EstimatedChargeRemaining }
        $name = ([string]$s.DeviceName).Trim()
        if (-not $name) { $name = ([string]$s.ManufactureName).Trim() }
        [pscustomobject]@{
            Name           = $name
            DesignCapacity = $design
            FullCharge     = $full
            Cycles         = $cycles
            WearPercent    = Get-PcWearPercent $full $design
            ChargePercent  = $percent
        }
    }
}

function Invoke-PcBatteryReport([string]$Path) {
    # Every report holds the whole capacity history Windows keeps (since setup); /duration only
    # shortens the recent-use part, so one day keeps the file small
    $exe = Join-Path ([Environment]::GetFolderPath('System')) 'powercfg.exe'
    $null = & $exe '/batteryreport' '/xml' '/output' $Path '/duration' '1'
    $LASTEXITCODE
}

function ConvertFrom-PcReportDate([string]$Text) {
    if (-not $Text) { return $null }
    try {
        $d = [datetime]::Parse($Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        if ($d.Kind -eq [DateTimeKind]::Utc) { $d = $d.ToLocalTime() }
        $d
    } catch { $null }
}

function ConvertFrom-PcReportNumber([string]$Text) {
    $n = [int64]0
    if ([int64]::TryParse($Text, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { return $n }
    return $null
}

function ConvertFrom-PcBatteryReport([string]$Xml) {
    # The XML of powercfg /batteryreport (namespace http://schemas.microsoft.com/battery/2012):
    # <History><HistoryEntry LocalStartDate="2026-06-14T21:28:00" StartDate="2026-06-15T00:28:00Z"
    # DesignCapacity="57000" FullChargeCapacity="48160" BatteryChanged="0" .../></History>, in mWh,
    # oldest first. Matched by local name, and any attribute may be missing.
    $doc = New-Object Xml.XmlDocument
    # The report names a stylesheet on C:\; nothing outside the file is ever fetched
    $doc.XmlResolver = $null
    $doc.LoadXml($Xml.TrimStart([char]0xFEFF))
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($e in @($doc.SelectNodes("//*[local-name()='History']/*[local-name()='HistoryEntry']"))) {
        # A replaced battery starts over: what came before belongs to the old one
        if ($e.GetAttribute('BatteryChanged') -eq '1') { $entries.Clear() }
        $date = ConvertFrom-PcReportDate $e.GetAttribute('LocalStartDate')
        if (-not $date) { $date = ConvertFrom-PcReportDate $e.GetAttribute('StartDate') }
        $full = ConvertFrom-PcReportNumber $e.GetAttribute('FullChargeCapacity')
        $design = ConvertFrom-PcReportNumber $e.GetAttribute('DesignCapacity')
        # A desktop's report lists its periods with 0 for both: nothing was measured
        if (-not $date -or -not ($full -gt 0)) { continue }
        $entries.Add([pscustomobject]@{ Date = $date; FullCharge = $full; Design = $(if ($design -gt 0) { $design } else { $null }) })
    }
    @($entries | Sort-Object Date)
}

function Get-PcBatteryHistory([bool]$IsAdmin) {
    # powercfg only writes its report to a file. As administrator, %TEMP% is unsafe for that: anyone
    # can plant a link there and turn the write into an overwrite of a file of their choosing. So the
    # report goes only into a new folder inside PitCrew's own data folder, which only Administrators
    # and SYSTEM can write to, and that folder is deleted as soon as it is read. This is the only
    # write opening the page makes; stats.json and journal.json are never touched.
    $needsAdmin = [pscustomobject]@{ Items = $null; NeedsAdmin = $true }
    if (-not $IsAdmin) { return $needsAdmin }
    # An administrator whose data folder isn't safe gets no history (and isn't told to be one)
    try { Assert-PcDataTrusted } catch { Write-PcLog "Battery history not read: $($_.Exception.Message)" 'Warn'; return [pscustomobject]@{ Items = $null; NeedsAdmin = $false } }
    $reports = Get-PcDataPath 'reports'
    $dir = Join-Path $reports ([guid]::NewGuid().ToString('N'))
    try {
        [void][IO.Directory]::CreateDirectory($dir)
        # Checked again after creating it, so nothing slipped in between (tests use a temp folder)
        if (-not $Pc.RegistryRedirect -and -not (Test-PcPathTrusted $dir)) { throw "The report folder $dir is not safe to write to" }
        $file = Join-Path $dir 'battery-report.xml'
        $code = Invoke-PcBatteryReport $file
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "powercfg /batteryreport wrote no report (exit $code)" }
        [pscustomobject]@{ Items = @(ConvertFrom-PcBatteryReport ([IO.File]::ReadAllText($file))); NeedsAdmin = $false }
    } finally {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        # And the reports folder itself once it is empty, so nothing stays behind
        # (Directory.Delete without recursion only removes it when empty: another window's report
        # that just appeared in it stays)
        try { [IO.Directory]::Delete($reports, $false) } catch { }
    }
}

# --- Stability and problems (Reliability Monitor) -------------------------------------------------

function ConvertTo-PcDmtfDate([datetime]$Date) {
    # The date form WQL compares TimeGenerated with
    [Management.ManagementDateTimeConverter]::ToDmtfDateTime($Date)
}

function Read-PcStabilityMetrics([datetime]$Since) {
    # Windows' stability index, one reading an hour. None when the Reliability Monitor's scheduled
    # task is off, and none on a Windows without the class.
    try {
        @(Get-CimInstance -ClassName Win32_ReliabilityStabilityMetrics -Filter "TimeGenerated >= '$(ConvertTo-PcDmtfDate $Since)'" -OperationTimeoutSec 15 -ErrorAction Stop)
    } catch { if (Test-PcHealthClassMissing $_) { return }; throw }
}

function Read-PcReliabilityRecords([datetime]$Since) {
    # Filtered by WQL: the whole table can hold years of records
    try {
        @(Get-CimInstance -ClassName Win32_ReliabilityRecords -Filter "TimeGenerated >= '$(ConvertTo-PcDmtfDate $Since)'" -OperationTimeoutSec 15 -ErrorAction Stop)
    } catch { if (Test-PcHealthClassMissing $_) { return }; throw }
}

function ConvertTo-PcStabilitySeries($Records, [datetime]$Now) {
    # One point per day, the last reading of each of the last 30 days, oldest first. A day without
    # a reading (PC off) has no point.
    $from = Get-PcHealthSince $Now
    @($Records | Where-Object { $_ -and $null -ne $_.SystemStabilityIndex -and $_.TimeGenerated -and
            [datetime]$_.TimeGenerated -ge $from -and [datetime]$_.TimeGenerated -le $Now } |
        Group-Object { ([datetime]$_.TimeGenerated).Date } |
        ForEach-Object { @($_.Group | Sort-Object { [datetime]$_.TimeGenerated })[-1] } |
        Sort-Object { [datetime]$_.TimeGenerated } |
        ForEach-Object { [pscustomobject]@{ Date = [datetime]$_.TimeGenerated; Index = [Math]::Round([double]$_.SystemStabilityIndex, 2) } })
}

function Get-PcReliabilityKind($Record) {
    # By source and event id as the Reliability Monitor records them, never by the text (it is in
    # the language of Windows). $null: not a problem, such as an update or program installed fine.
    $source = [string]$Record.SourceName
    # Older event sources keep severity bits above the id
    $id = [int64]$Record.EventIdentifier -band 0xFFFF
    $strings = @($Record.InsertionStrings)
    switch ($source) {
        'Application Error' { return 'appCrash' }
        'Application Hang' { return 'appHang' }
        # Blue screen ("the computer has rebooted from a bugcheck")
        'Microsoft-Windows-WER-SystemErrorReporting' { return 'windowsFailure' }
        # Restarted without shutting down cleanly: a crash, a freeze or the power cut
        'Microsoft-Windows-Kernel-Power' { if ($id -eq 41) { return 'windowsFailure' } }
        'EventLog' { if ($id -eq 6008) { return 'windowsFailure' } }
        # 20: installation failed, 24: removal failed, 31: download failed (19 is a success)
        'Microsoft-Windows-WindowsUpdateClient' { if (@(20, 24, 31) -contains $id) { return 'updateFailed' } }
        'MsiInstaller' {
            if (@(11708, 11725) -contains $id) { return 'other' }
            # Installed, removed or reconfigured, with the result code as the fourth value (0 = success)
            if (@(1033, 1034, 1035) -contains $id -and $strings.Count -gt 3 -and [string]$strings[3] -match '^\d+$' -and [string]$strings[3] -ne '0') { return 'other' }
        }
        'Windows Error Reporting' {
            # The third value names the report: BlueScreen, LiveKernelEvent, APPCRASH... A live kernel
            # event is a hardware error Windows recovered from (a graphics driver reset, say), not a
            # failure of Windows
            $report = if ($strings.Count -gt 2) { [string]$strings[2] } else { '' }
            if ($report -eq 'BlueScreen') { return 'windowsFailure' }
            if ($report -eq 'LiveKernelEvent') { return 'other' }
            # The report of a crash or hang already counted under Application Error or Application Hang
            if ($report -match '^(APPCRASH|BEX|BEX64|AppHang|MoAppCrash|MoAppHang)') { return $null }
            if ($report) { return 'other' }
        }
    }
    return $null
}

function Get-PcHealthFirstLine([string]$Text, [int]$Max = 200) {
    # Event texts carry invisible direction marks around dates ("?04/?11/?2026" in a console)
    $clean = $Text -replace '[\u200E\u200F\u202A-\u202E]', ''
    $line = @($clean -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ })[0]
    if (-not $line) { return '' }
    if ($line.Length -gt $Max) { $line = $line.Substring(0, $Max - 1).TrimEnd() + [char]0x2026 }
    $line
}

function New-PcProblemCounts {
    $counts = @{}
    foreach ($k in $script:PcHealthKinds) { $counts[$k] = 0 }
    $counts
}

function ConvertTo-PcProblems($Records, [datetime]$Now) {
    # Counts cover the whole 30 days; the list keeps the newest 20. FailureDays: the days with a
    # Windows failure, so the stability chart can mark them even when they fall off the list.
    # One crash leaves several records (Kernel-Power 41, EventLog 6008, the bugcheck, its report): a
    # Windows failure within 10 minutes of the previous one is the same incident and counts once.
    $from = Get-PcHealthSince $Now
    $counts = New-PcProblemCounts
    $all = New-Object System.Collections.Generic.List[object]
    $lastFailure = $null
    foreach ($r in @($Records | Where-Object { $_ -and $_.TimeGenerated } | Sort-Object { [datetime]$_.TimeGenerated })) {
        $date = [datetime]$r.TimeGenerated
        if ($date -lt $from -or $date -gt $Now) { continue }
        $kind = Get-PcReliabilityKind $r
        if (-not $kind) { continue }
        if ($kind -eq 'windowsFailure') {
            # Measured from the first record of the incident, so a PC that fails every few minutes
            # for an hour still counts several failures
            if ($lastFailure -and ($date - $lastFailure).TotalMinutes -le 10) { continue }
            $lastFailure = $date
        }
        $counts[$kind]++
        $all.Add([pscustomobject]@{ Date = $date; Kind = $kind; Product = ([string]$r.ProductName).Trim(); Message = Get-PcHealthFirstLine ([string]$r.Message) })
    }
    [pscustomobject]@{
        Problems    = @($all | Sort-Object Date -Descending | Select-Object -First 20)
        Counts      = $counts
        FailureDays = @($all | Where-Object { $_.Kind -eq 'windowsFailure' } | ForEach-Object { $_.Date.Date } | Sort-Object -Unique)
    }
}

# --- Start-up time --------------------------------------------------------------------------------

function Read-PcBootEvents {
    # Windows' own start-up measurements (event 100), newest first. A standard user is refused this
    # log with UnauthorizedAccessException, which the caller turns into "needs administrator".
    try {
        @(Get-WinEvent -LogName 'Microsoft-Windows-Diagnostics-Performance/Operational' -FilterXPath '*[System[EventID=100]]' -MaxEvents 30 -ErrorAction Stop |
            ForEach-Object { [pscustomobject]@{ TimeCreated = $_.TimeCreated; Xml = $_.ToXml() } })
    } catch {
        # No start-up recorded yet, or no such log: no data. Checked by id, the text is translated.
        if ([string]$_.FullyQualifiedErrorId -like 'NoMatching*') { return }
        throw
    }
}

function ConvertTo-PcBootTimes($Events) {
    # BootTime (milliseconds, power-on to a ready desktop) read by name: its position in the event
    # changes between Windows versions. Oldest first.
    @(foreach ($e in @($Events)) {
            if (-not $e) { continue }
            $ms = $null
            try {
                $item = @(([xml]$e.Xml).Event.EventData.Data | Where-Object { $_.GetAttribute('Name') -eq 'BootTime' })[0]
                if ($item) { $ms = [double]::Parse($item.InnerText, [Globalization.CultureInfo]::InvariantCulture) }
            } catch { }
            if ($ms -gt 0) { [pscustomobject]@{ Date = [datetime]$e.TimeCreated; Seconds = [Math]::Round($ms / 1000, 1) } }
        }) | Sort-Object Date
}

function Get-PcBootFacts {
    # Items $null with NeedsAdmin when the log refuses this user (members of Event Log Readers
    # can read it without administrator rights, so it is always tried)
    try { $events = @(Read-PcBootEvents) }
    catch {
        if ($_.Exception -is [UnauthorizedAccessException] -or $_.Exception.InnerException -is [UnauthorizedAccessException]) {
            return [pscustomobject]@{ Items = $null; NeedsAdmin = $true }
        }
        throw
    }
    [pscustomobject]@{ Items = @(ConvertTo-PcBootTimes $events); NeedsAdmin = $false }
}

# --- Disks ----------------------------------------------------------------------------------------

function Read-PcHealthDisks {
    # The Storage namespace directly, as the dashboard does: Get-PhysicalDisk loads a module
    @(Get-CimInstance -Namespace 'root/Microsoft/Windows/Storage' -ClassName MSFT_PhysicalDisk -OperationTimeoutSec 15 -ErrorAction Stop)
}

function Read-PcHealthDiskCounter($Disk) {
    # Wear, temperature and error counts the disk keeps itself. Without administrator rights
    # Windows returns nothing at all rather than an error.
    Get-CimAssociatedInstance -InputObject $Disk -ResultClassName MSFT_StorageReliabilityCounter -OperationTimeoutSec 15 -ErrorAction Stop |
        Select-Object -First 1
}

function Get-PcHealthCounterValue($Counter, [string]$Name, [bool]$ZeroIsUnknown) {
    if (-not $Counter) { return $null }
    $v = $Counter.$Name
    if ($null -eq $v) { return $null }
    if ($ZeroIsUnknown -and [int64]$v -eq 0) { return $null }
    [int64]$v
}

function ConvertTo-PcDiskWear($Disk, $Counter, [bool]$NeedsAdmin) {
    $media = ''
    if ($null -ne $Disk.MediaType) { $media = switch ([int]$Disk.MediaType) { 3 { 'HDD' } 4 { 'SSD' } 5 { 'SCM' } default { '' } } }
    $health = 'Unknown'
    if ($null -ne $Disk.HealthStatus) { $health = switch ([int]$Disk.HealthStatus) { 0 { 'Healthy' } 1 { 'Warning' } 2 { 'Unhealthy' } default { 'Unknown' } } }
    [pscustomobject]@{
        Name           = ([string]$Disk.FriendlyName).Trim()
        Media          = $media
        Health         = $health
        # Percent of the wear the maker rates the disk for; 100 = that limit reached
        Wear           = Get-PcHealthCounterValue $Counter 'Wear' $false
        # 0 °C is what a disk without a sensor reports
        Temperature    = Get-PcHealthCounterValue $Counter 'Temperature' $true
        # The highest temperature the disk is made to run at, not the highest it reached
        TemperatureMax = Get-PcHealthCounterValue $Counter 'TemperatureMax' $true
        PowerOnHours   = Get-PcHealthCounterValue $Counter 'PowerOnHours' $false
        ReadErrors     = Get-PcHealthCounterValue $Counter 'ReadErrorsTotal' $false
        WriteErrors    = Get-PcHealthCounterValue $Counter 'WriteErrorsTotal' $false
        NeedsAdmin     = $NeedsAdmin
    }
}

function Get-PcDiskWearFacts([bool]$IsAdmin) {
    # Health always; the counters only when Windows hands them over (administrator)
    @(foreach ($d in @(Read-PcHealthDisks)) {
            if (-not $d) { continue }
            $counter = $null
            try { $counter = Read-PcHealthDiskCounter $d }
            catch { Write-PcLog "Health: counters of disk $($d.FriendlyName) not read: $($_.Exception.Message)" 'Warn' }
            ConvertTo-PcDiskWear $d $counter (-not $counter -and -not $IsAdmin)
        })
}

# --- Everything at once (background job) ----------------------------------------------------------

function Get-PcHealthFacts([datetime]$Now = (Get-Date)) {
    # Never throws: a part that fails is named in Failed and the others are still read
    $failed = New-Object System.Collections.Generic.List[string]
    $read = {
        param([string]$Name, [scriptblock]$Body)
        try { & $Body } catch { Write-PcLog "Health: $Name not read: $($_.Exception.Message)" 'Warn'; $failed.Add($Name) }
    }
    $isAdmin = $false
    try { $isAdmin = [bool](Test-PcAdmin) } catch { }
    $since = Get-PcHealthSince $Now

    $batteries = @(& $read 'batteries' { ConvertTo-PcBatteries (Read-PcBatteryWmi) })
    $history = $null
    $historyNeedsAdmin = $false
    # Only a PC with a battery runs powercfg
    if ($batteries.Count -gt 0) {
        $h = & $read 'batteryHistory' { Get-PcBatteryHistory $isAdmin }
        if ($h) { $history = $h.Items; $historyNeedsAdmin = [bool]$h.NeedsAdmin }
    }
    $stability = @(& $read 'stability' { ConvertTo-PcStabilitySeries @(Read-PcStabilityMetrics $since) $Now })
    $problems = & $read 'problems' { ConvertTo-PcProblems @(Read-PcReliabilityRecords $since) $Now }
    $boot = & $read 'boot' { Get-PcBootFacts }
    $disks = @(& $read 'disks' { Get-PcDiskWearFacts $isAdmin })

    # Plain variables, not $(...) in the object: a subexpression would unroll a one-item array
    $problemList = @(); $counts = New-PcProblemCounts; $failureDays = @()
    if ($problems) { $problemList = @($problems.Problems); $counts = $problems.Counts; $failureDays = @($problems.FailureDays) }
    $bootTimes = $null; $bootNeedsAdmin = $false
    if ($boot) { $bootTimes = $boot.Items; $bootNeedsAdmin = [bool]$boot.NeedsAdmin }

    [pscustomobject]@{
        IsAdmin                  = $isAdmin
        Batteries                = $batteries
        BatteryHistory           = $history
        BatteryHistoryNeedsAdmin = $historyNeedsAdmin
        Stability                = $stability
        Problems                 = $problemList
        ProblemCounts            = $counts
        # Days with a Windows failure in the last 30 days, even those past the 20 listed problems
        FailureDays              = $failureDays
        BootTimes                = $bootTimes
        BootNeedsAdmin           = $bootNeedsAdmin
        Disks                    = $disks
        Failed                   = @($failed)
    }
}

# --- Cards ----------------------------------------------------------------------------------------

function New-PcHealthCard([string]$Section, [string]$Title, [string]$Detail, [string]$Badge, [string]$Kind = 'neutral') {
    [pscustomobject]@{ Title = $Title; Detail = $Detail; Badge = $Badge; BadgeKind = $Kind; Section = $Section }
}

function Get-PcWearKind($Wear) {
    # Microsoft's CIM_Battery documentation puts a battery's end of life at 80% of its capacity
    # when new: so 20% wear is that point, and 40% is well past it
    if ($null -eq $Wear) { return 'neutral' }
    if ($Wear -ge 40) { return 'bad' }
    if ($Wear -ge 20) { return 'warn' }
    'good'
}

function Get-PcStabilityKind([double]$Index) {
    # Windows' index runs from 1 to 10, falls with each failure and recovers over days: under 5
    # means repeated failures lately, 8 or more means few or none
    if ($Index -lt 5) { return 'warn' }
    if ($Index -ge 8) { return 'good' }
    'neutral'
}

function Format-PcHealthNumber([double]$Value) {
    # One decimal in the user's own format: "6.1" or "6,1"
    '{0:0.0}' -f $Value
}

function Format-PcHealthWh($MilliwattHours) {
    '{0:N1}' -f ([double]$MilliwattHours / 1000)
}

function Format-PcHealthDay([datetime]$Date) {
    # Day and month in the order of the user's date format, without the year: "30/11", "11/30", "30.11"
    $pattern = [Globalization.CultureInfo]::CurrentCulture.DateTimeFormat.ShortDatePattern
    $pattern = ($pattern -replace '^[^dM]*y+[^dM]*', '') -replace '[^dM]*y+[^dM]*$', ''
    if ($pattern.Length -lt 2) { return $Date.ToString('d') }
    $Date.ToString($pattern)
}

function Get-PcHealthMedian([double[]]$Values) {
    $sorted = @($Values | Sort-Object)
    $n = $sorted.Count
    if ($n -eq 0) { return $null }
    if ($n % 2) { return $sorted[[int](($n - 1) / 2)] }
    return ($sorted[[int]($n / 2) - 1] + $sorted[[int]($n / 2)]) / 2
}

function ConvertTo-PcHealthCards($Facts, [datetime]$Now = (Get-Date)) {
    # Plain facts with a short state, no score; what couldn't be read is said as such, never guessed
    $unknown = Get-PcText 'state.Error'
    $needsAdmin = Get-PcText 'security.needsAdmin'
    $noData = Get-PcText 'health.noData'
    $batterySection = Get-PcText 'health.section.battery'
    $diskSection = Get-PcText 'health.section.disks'
    $windowsSection = Get-PcText 'health.section.windows'
    $failed = @($Facts.Failed)

    # Batteries: none on a desktop, so no card at all
    if ($failed -contains 'batteries') { New-PcHealthCard $batterySection (Get-PcText 'health.battery.title') '' $unknown }
    foreach ($b in @($Facts.Batteries | Where-Object { $_ })) {
        $title = if ($b.Name) { Get-PcText 'health.battery.titleNamed' -FormatArgs $b.Name } else { Get-PcText 'health.battery.title' }
        $lines = @()
        if ($null -ne $b.WearPercent) { $lines += Get-PcText 'health.battery.capacity' -FormatArgs (Format-PcHealthWh $b.FullCharge), (Format-PcHealthWh $b.DesignCapacity) }
        else {
            $lines += Get-PcText 'health.battery.noDesign'
            if ($b.FullCharge -gt 0) { $lines += Get-PcText 'health.battery.full' -FormatArgs (Format-PcHealthWh $b.FullCharge) }
        }
        if ($null -ne $b.Cycles) { $lines += Get-PcText 'health.battery.cycles' -FormatArgs $b.Cycles }
        if ($null -ne $b.ChargePercent) { $lines += Get-PcText 'health.battery.charge' -FormatArgs $b.ChargePercent }
        if ($Facts.BatteryHistoryNeedsAdmin) { $lines += Get-PcText 'health.battery.historyNeedsAdmin' }
        if ($null -ne $b.WearPercent) {
            $lines += Get-PcText 'health.battery.note'
            New-PcHealthCard $batterySection $title ($lines -join "`n") (Get-PcText 'health.battery.wear' -FormatArgs $b.WearPercent) (Get-PcWearKind $b.WearPercent)
        } else { New-PcHealthCard $batterySection $title ($lines -join "`n") $unknown }
    }

    # Disks: the health Windows reports is the badge; the counters, when there are any, the detail
    if ($failed -contains 'disks') { New-PcHealthCard $diskSection (Get-PcText 'health.disks.title') '' $unknown }
    foreach ($d in @($Facts.Disks | Where-Object { $_ })) {
        $lines = @()
        if ($d.Media -eq 'SSD') { $lines += Get-PcText 'health.disk.ssd' } elseif ($d.Media -eq 'HDD') { $lines += Get-PcText 'health.disk.hdd' }
        switch ($d.Health) {
            'Healthy' { $badge = Get-PcText 'health.disk.Healthy'; $kind = 'good' }
            'Warning' { $badge = Get-PcText 'health.disk.Warning'; $kind = 'warn'; $lines += Get-PcText 'health.disk.warningDetail' }
            'Unhealthy' { $badge = Get-PcText 'health.disk.Unhealthy'; $kind = 'bad'; $lines += Get-PcText 'health.disk.failingDetail' }
            default { $badge = Get-PcText 'health.disk.Unknown'; $kind = 'neutral' }
        }
        if ($d.NeedsAdmin) { $lines += Get-PcText 'health.disk.needsAdmin' }
        else {
            $hasCounters = $false
            # A hard disk doesn't wear out by writing: its 0 is no news
            if ($null -ne $d.Wear -and -not ($d.Media -eq 'HDD' -and $d.Wear -eq 0)) {
                $lines += Get-PcText 'health.disk.wear' -FormatArgs $d.Wear; $hasCounters = $true
            }
            if ($null -ne $d.Temperature) {
                $max = $null
                if ($d.PSObject.Properties['TemperatureMax']) { $max = $d.TemperatureMax }
                $lines += $(if ($null -ne $max) { Get-PcText 'health.disk.temperatureMax' -FormatArgs $d.Temperature, $max } else { Get-PcText 'health.disk.temperature' -FormatArgs $d.Temperature })
                $hasCounters = $true
            }
            if ($null -ne $d.PowerOnHours) { $lines += Get-PcText 'health.disk.hours' -FormatArgs ('{0:N0}' -f $d.PowerOnHours); $hasCounters = $true }
            if ($null -ne $d.ReadErrors -and $null -ne $d.WriteErrors) { $lines += Get-PcText 'health.disk.errors' -FormatArgs $d.ReadErrors, $d.WriteErrors; $hasCounters = $true }
            if (-not $hasCounters) { $lines += Get-PcText 'health.disk.noCounters' }
            # Wear counts toward the limit its maker rates it for (100 = reached): from 90 it is close
            if ($d.Wear -ge 90) { $lines += Get-PcText 'health.disk.worn'; if ($kind -eq 'good' -or $kind -eq 'neutral') { $kind = 'warn' } }
            if ($null -ne $d.Temperature -and $d.PSObject.Properties['TemperatureMax'] -and $null -ne $d.TemperatureMax -and $d.Temperature -ge $d.TemperatureMax) {
                $lines += Get-PcText 'health.disk.hot'; if ($kind -eq 'good' -or $kind -eq 'neutral') { $kind = 'warn' }
            }
        }
        $title = if ($d.Name) { $d.Name } else { Get-PcText 'health.disks.title' }
        New-PcHealthCard $diskSection $title ($lines -join "`n") $badge $kind
    }

    # Stability: Windows' own index, the latest and the lowest of the last 30 days
    $stabilityTitle = Get-PcText 'health.stability.title'
    $stability = @($Facts.Stability | Where-Object { $_ } | Sort-Object Date)
    if ($failed -contains 'stability') { New-PcHealthCard $windowsSection $stabilityTitle '' $unknown }
    elseif ($stability.Count -eq 0) { New-PcHealthCard $windowsSection $stabilityTitle (Get-PcText 'health.stability.noDataDetail') $noData }
    else {
        $latest = $stability[-1]
        $lowest = @($stability | Sort-Object Index, Date)[0]
        $lines = @(
            Get-PcText 'health.stability.about'
            Get-PcText 'health.stability.latest' -FormatArgs (Format-PcHealthNumber $latest.Index), (Format-PcAgo ([datetime]$latest.Date) $Now)
            Get-PcText 'health.stability.lowest' -FormatArgs (Format-PcHealthNumber $lowest.Index), ([datetime]$lowest.Date).ToString('d'))
        New-PcHealthCard $windowsSection $stabilityTitle ($lines -join "`n") (Get-PcText 'health.stability.badge' -FormatArgs (Format-PcHealthNumber $latest.Index)) (Get-PcStabilityKind $latest.Index)
    }

    # Problems: counted per kind, the newest listed
    $problemsTitle = Get-PcText 'health.problems.title'
    $kindText = @{
        appCrash       = Get-PcText 'health.kind.appCrash'
        appHang        = Get-PcText 'health.kind.appHang'
        windowsFailure = Get-PcText 'health.kind.windowsFailure'
        updateFailed   = Get-PcText 'health.kind.updateFailed'
        other          = Get-PcText 'health.kind.other'
    }
    $counts = $Facts.ProblemCounts
    $total = 0
    foreach ($k in $script:PcHealthKinds) { if ($counts -and $counts[$k]) { $total += [int]$counts[$k] } }
    if ($failed -contains 'problems') { New-PcHealthCard $windowsSection $problemsTitle '' $unknown }
    elseif ($total -eq 0) {
        # "None" only when the Reliability Monitor is recording at all: with no stability data
        # either, nothing was recorded, which is not the same as nothing went wrong
        if ($stability.Count -eq 0) { New-PcHealthCard $windowsSection $problemsTitle (Get-PcText 'health.stability.noDataDetail') $noData }
        else { New-PcHealthCard $windowsSection $problemsTitle (Get-PcText 'health.problems.noneDetail') (Get-PcText 'health.problems.none') 'good' }
    } else {
        $lines = @(foreach ($k in $script:PcHealthKinds) { if ($counts[$k]) { '{0}: {1}' -f $kindText[$k], $counts[$k] } })
        $recent = @($Facts.Problems | Where-Object { $_ } | Sort-Object Date -Descending | Select-Object -First 5)
        if ($recent.Count -gt 0) {
            $lines += Get-PcText 'health.problems.recent'
            foreach ($p in $recent) {
                # What failed: the program, or for Windows itself what Windows said
                $what = if ($p.Kind -ne 'windowsFailure' -and $p.Product) { $p.Product } elseif ($p.Message) { $p.Message } else { $p.Product }
                $lines += '{0}  {1}: {2}' -f ([datetime]$p.Date).ToString('g'), $kindText[[string]$p.Kind], $what
            }
        }
        New-PcHealthCard $windowsSection $problemsTitle ($lines -join "`n") (Get-PcText 'health.problems.count' -FormatArgs $total) $(if ($counts['windowsFailure']) { 'warn' } else { 'neutral' })
    }

    # Start-up time: the last one and the middle value of the last 10
    $bootTitle = Get-PcText 'health.boot.title'
    $bootAbout = Get-PcText 'health.boot.about'
    $boot = @($Facts.BootTimes | Where-Object { $_ } | Sort-Object Date)
    if ($failed -contains 'boot') { New-PcHealthCard $windowsSection $bootTitle $bootAbout $unknown }
    elseif ($Facts.BootNeedsAdmin) { New-PcHealthCard $windowsSection $bootTitle $bootAbout $needsAdmin }
    elseif ($boot.Count -eq 0) { New-PcHealthCard $windowsSection $bootTitle (Get-PcText 'health.boot.noDataDetail') $noData }
    else {
        $last = $boot[-1]
        $recent = @($boot | Select-Object -Last 10)
        $median = Get-PcHealthMedian @($recent | ForEach-Object { [double]$_.Seconds })
        $lines = @(
            $bootAbout
            Get-PcText 'health.boot.last' -FormatArgs (Format-PcHealthNumber $last.Seconds), (Format-PcAgo ([datetime]$last.Date) $Now)
            Get-PcText 'health.boot.median' -FormatArgs (Format-PcHealthNumber $median))
        New-PcHealthCard $windowsSection $bootTitle ($lines -join "`n") (Get-PcText 'health.boot.badge' -FormatArgs (Format-PcHealthNumber $last.Seconds))
    }
}

# --- Charts ---------------------------------------------------------------------------------------

function Select-PcHealthEvenly($Entries, [int]$Max = $script:PcHealthMaxBars) {
    # Walks back from the newest entry and keeps one each time it is at least a step older than the
    # last one kept: a week, or more when the history would give more than $Max bars. So the bars
    # are evenly spaced, never two in one week, and the newest reading is always shown. Oldest first.
    $list = @($Entries | Where-Object { $_ } | Sort-Object Date)
    if ($list.Count -eq 0) { return }
    $span = ([datetime]$list[-1].Date - [datetime]$list[0].Date).TotalDays
    $step = [Math]::Max(7.0, $span / [Math]::Max(1, $Max - 1))
    $kept = New-Object System.Collections.Generic.List[object]
    $next = [datetime]::MaxValue
    for ($i = $list.Count - 1; $i -ge 0; $i--) {
        $date = [datetime]$list[$i].Date
        if ($date -le $next) { $kept.Insert(0, $list[$i]); $next = $date.AddDays(-$step) }
    }
    $kept
}

function New-PcHealthChartPoint([string]$Label, [double]$Value, [string]$Tip, [string]$Kind = 'neutral') {
    [pscustomobject]@{ Label = $Label; Value = $Value; Tip = $Tip; Kind = $Kind }
}

function ConvertTo-PcHealthCharts($Facts, [datetime]$Now = (Get-Date)) {
    # Bars for the page to draw; a chart with nothing to show is left out

    # Battery capacity over time: the top of the scale is its capacity when new
    $history = @(Select-PcHealthEvenly @($Facts.BatteryHistory | Where-Object { $_ -and $_.FullCharge -gt 0 }))
    if ($history.Count -gt 0) {
        $design = ($history | Where-Object { $_.Design -gt 0 } | ForEach-Object { [double]$_.Design } | Measure-Object -Maximum).Maximum
        if (-not $design) { $design = (@($Facts.Batteries | Where-Object { $_ -and $_.DesignCapacity -gt 0 } | ForEach-Object { [double]$_.DesignCapacity }) | Measure-Object -Sum).Sum }
        $largest = ($history | ForEach-Object { [double]$_.FullCharge } | Measure-Object -Maximum).Maximum
        $points = @(foreach ($e in $history) {
                $date = ([datetime]$e.Date).ToString('d')
                $wear = Get-PcWearPercent $e.FullCharge $e.Design
                $tip = if ($null -ne $wear) { Get-PcText 'health.chart.battery.tip' -FormatArgs $date, (Format-PcHealthWh $e.FullCharge), (Format-PcHealthWh $e.Design), $wear }
                else { Get-PcText 'health.chart.battery.tipPlain' -FormatArgs $date, (Format-PcHealthWh $e.FullCharge) }
                New-PcHealthChartPoint (Format-PcHealthDay $e.Date) ([Math]::Round([double]$e.FullCharge / 1000, 1)) $tip (Get-PcWearKind $wear)
            })
        # A new battery can hold a little more than its rating: the scale then grows to fit it
        [pscustomobject]@{
            Id = 'battery'; Title = Get-PcText 'health.chart.battery.title'; Note = Get-PcText 'health.chart.battery.note'; Unit = Get-PcText 'health.unit.wh'
            Max = [Math]::Round([Math]::Max([double]$design, [double]$largest) / 1000, 1); Points = $points
        }
    }

    # Stability, one bar a day; a day with a Windows failure is marked whatever the index says
    $from = Get-PcHealthSince $Now
    $failureDays = @($Facts.FailureDays | Where-Object { $_ } | ForEach-Object { ([datetime]$_).Date })
    $stability = @($Facts.Stability | Where-Object { $_ -and [datetime]$_.Date -ge $from } | Sort-Object Date)
    if ($stability.Count -gt 0) {
        $points = @(foreach ($s in $stability) {
                $day = ([datetime]$s.Date).Date
                $failure = $failureDays -contains $day
                $tip = if ($failure) { Get-PcText 'health.chart.stability.tipFailure' -FormatArgs $day.ToString('d'), (Format-PcHealthNumber $s.Index) }
                else { Get-PcText 'health.chart.stability.tip' -FormatArgs $day.ToString('d'), (Format-PcHealthNumber $s.Index) }
                New-PcHealthChartPoint (Format-PcHealthDay $day) ([double]$s.Index) $tip $(if ($failure) { 'bad' } else { Get-PcStabilityKind $s.Index })
            })
        [pscustomobject]@{
            Id = 'stability'; Title = Get-PcText 'health.chart.stability.title'; Note = Get-PcText 'health.chart.stability.note'; Unit = ''
            Max = [double]10; Points = $points
        }
    }

    # Start-up time, one bar per start-up; the scale ends at the next 10 seconds above the longest
    $boot = @($Facts.BootTimes | Where-Object { $_ } | Sort-Object Date)
    if ($boot.Count -gt 0) {
        $longest = ($boot | ForEach-Object { [double]$_.Seconds } | Measure-Object -Maximum).Maximum
        $points = @(foreach ($b in $boot) {
                New-PcHealthChartPoint (Format-PcHealthDay $b.Date) ([double]$b.Seconds) (Get-PcText 'health.chart.boot.tip' -FormatArgs ([datetime]$b.Date).ToString('g'), (Format-PcHealthNumber $b.Seconds))
            })
        [pscustomobject]@{
            Id = 'boot'; Title = Get-PcText 'health.boot.title'; Note = Get-PcText 'health.chart.boot.note'; Unit = Get-PcText 'health.unit.seconds'
            Max = [double][Math]::Max(10, [Math]::Ceiling($longest / 10) * 10); Points = $points
        }
    }
}
