# Health page (src\Modules\Health.ps1): battery wear, stability, problems, start-up time and disk
# wear. Every system read is replaced by a fixture; only the last case reads this PC for real.

# The functions that touch the system, kept so every case can put them back
$script:HealthReaders = @{}
foreach ($n in 'Read-PcBatteryWmi', 'Invoke-PcBatteryReport', 'Read-PcStabilityMetrics', 'Read-PcReliabilityRecords', 'Read-PcBootEvents', 'Read-PcHealthDisks', 'Read-PcHealthDiskCounter') {
    $script:HealthReaders[$n] = (Get-Item -LiteralPath "function:$n").ScriptBlock
}
function Restore-HealthReaders {
    foreach ($n in @($script:HealthReaders.Keys)) { Set-Item -LiteralPath "function:script:$n" -Value $script:HealthReaders[$n] }
}

function New-HealthTestEntry([string]$Local, [string]$Utc, $Full, $Design, [int]$Changed = 0) {
    # One <HistoryEntry> as powercfg writes it; any attribute can be left out
    $a = @()
    if ($Utc) { $a += 'StartDate="{0}"' -f $Utc }
    if ($Local) { $a += 'LocalStartDate="{0}"' -f $Local }
    if ($null -ne $Design) { $a += 'DesignCapacity="{0}"' -f $Design }
    if ($null -ne $Full) { $a += 'FullChargeCapacity="{0}"' -f $Full }
    $a += 'CycleCount="0"', 'ActiveAcTime="P2DT4H26M18S"', 'ActiveDcTime="PT0S"', ('BatteryChanged="{0}"' -f $Changed)
    "    <HistoryEntry`r`n      " + ($a -join "`r`n      ") + "`r`n      />"
}

function New-HealthTestReport([string[]]$Entries) {
    # The shape of powercfg /batteryreport /xml, taken from a real report
    @"
<?xml version="1.0" encoding="utf-8"?>
<?xml-stylesheet type='text/xsl' href='C:\battery-stylesheet.xsl'?>
<BatteryReport xmlns="http://schemas.microsoft.com/battery/2012">
  <ReportInformation>
    <ReportVersion>1.1</ReportVersion>
    <ScanTime>2026-11-30T11:12:31Z</ScanTime>
    <LocalScanTime>2026-11-30T08:12:31</LocalScanTime>
  </ReportInformation>
  <Batteries>
    <Battery>
      <Id>DELL 7FHHV91</Id>
      <DesignCapacity>57000</DesignCapacity>
      <FullChargeCapacity>48160</FullChargeCapacity>
      <CycleCount>245</CycleCount>
    </Battery>
  </Batteries>
  <History>
$($Entries -join "`r`n")
  </History>
</BatteryReport>
"@
}

function New-HealthTestRecord([string]$Source, [int64]$Id, [datetime]$When, [string]$Product = '', [string]$Message = '', [string[]]$Strings = @()) {
    # A Win32_ReliabilityRecords row
    [pscustomobject]@{ SourceName = $Source; EventIdentifier = $Id; TimeGenerated = $When; ProductName = $Product; Message = $Message; InsertionStrings = $Strings }
}

function New-HealthTestBootEvent([datetime]$When, $Milliseconds) {
    # Event 100 of Diagnostics-Performance as ToXml() gives it, BootTime among the other values
    $data = "<Data Name='BootTsVersion'>2</Data><Data Name='BootStartTime'>2026-11-01T10:00:00.0000000Z</Data>"
    if ($null -ne $Milliseconds) { $data += "<Data Name='BootTime'>$Milliseconds</Data>" }
    $data += "<Data Name='MainPathBootTime'>9000</Data><Data Name='BootPostBootTime'>5000</Data>"
    [pscustomobject]@{
        TimeCreated = $When
        Xml         = "<Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'><System><Provider Name='Microsoft-Windows-Diagnostics-Performance'/><EventID>100</EventID></System><EventData>$data</EventData></Event>"
    }
}

function Get-HealthDataPrint {
    # Opening the page must leave the journal and the totals as they were
    (@('stats.json', 'journal.json') | ForEach-Object {
            $f = Get-Item -LiteralPath (Join-Path $Pc.DataDir $_) -ErrorAction SilentlyContinue
            if ($f) { '{0}={1}' -f $_, $f.LastWriteTimeUtc.Ticks } else { "$_=none" }
        }) -join '|'
}

Test-Case 'health: batteries are read per battery, and wear is worked out only from what Windows reports' {
    $raw = [pscustomobject]@{
        Static = @(
            [pscustomobject]@{ InstanceName = 'ACPI\PNP0C0A\1_0'; DesignedCapacity = 50000; DeviceName = ' DELL 7FHHV91 '; ManufactureName = 'SMP' }
            [pscustomobject]@{ InstanceName = 'ACPI\PNP0C0A\2_0'; DesignedCapacity = 60000; DeviceName = ''; ManufactureName = 'LGC' }
            [pscustomobject]@{ InstanceName = 'ACPI\PNP0C0A\3_0'; DesignedCapacity = 0; DeviceName = 'Odd'; ManufactureName = '' })
        # Listed in another order: matched by InstanceName
        Full   = @(
            [pscustomobject]@{ InstanceName = 'ACPI\PNP0C0A\3_0'; FullChargedCapacity = 40000 }
            [pscustomobject]@{ InstanceName = 'ACPI\PNP0C0A\2_0'; FullChargedCapacity = 33000 }
            [pscustomobject]@{ InstanceName = 'ACPI\PNP0C0A\1_0'; FullChargedCapacity = 48250 })
        Cycles = @(
            [pscustomobject]@{ InstanceName = 'ACPI\PNP0C0A\1_0'; CycleCount = 312 }
            [pscustomobject]@{ InstanceName = 'ACPI\PNP0C0A\2_0'; CycleCount = 0 })
        Charge = @([pscustomobject]@{ EstimatedChargeRemaining = 80 }, [pscustomobject]@{ EstimatedChargeRemaining = 55 }, [pscustomobject]@{ EstimatedChargeRemaining = 100 })
    }
    $b = @(ConvertTo-PcBatteries $raw)
    Assert-Equal 3 $b.Count 'three batteries'
    Assert-Equal 'DELL 7FHHV91|LGC|Odd' (($b | ForEach-Object { $_.Name }) -join '|') 'the device name, or the maker when it has none'
    # 48.25 of 50 Wh is 3.5% lost, rounded up; 33 of 60 is 45%; no design capacity, no wear
    Assert-Equal '4|45|' (($b | ForEach-Object { "$($_.WearPercent)" }) -join '|') 'wear'
    Assert-Equal '312||' (($b | ForEach-Object { "$($_.Cycles)" }) -join '|') 'a battery reporting 0 cycles does not count them: unknown'
    Assert-Equal '80|55|100' (($b | ForEach-Object { "$($_.ChargePercent)" }) -join '|') 'charge, in the order Windows lists the batteries'
    Assert-Equal '50000|60000|' (($b | ForEach-Object { "$($_.DesignCapacity)" }) -join '|') 'a design capacity of 0 is unknown'
    Assert-Equal ([int64]40000) $b[2].FullCharge 'full charge kept even without a design capacity'
    Assert-Equal '0|100|' ('{0}|{1}|{2}' -f (Get-PcWearPercent 51000 50000), (Get-PcWearPercent 0 50000), (Get-PcWearPercent 100 $null)) 'more than new is 0% worn; clamped to 100; unknown design'
    Assert-Equal 0 @(ConvertTo-PcBatteries $null).Count 'no battery'
    # A desktop has no battery class at all: told apart from a real error by its code, not its text
    $missing = $false
    try { [void](Get-CimInstance -Namespace 'root/wmi' -ClassName 'PitCrewTestNoSuchClass' -OperationTimeoutSec 15 -ErrorAction Stop) } catch { $missing = Test-PcHealthClassMissing $_ }
    Assert-True $missing 'a missing class is "not there", not an error'
    $other = $true
    try { [void](Get-CimInstance -Query 'SELECT FROM WHERE' -OperationTimeoutSec 15 -ErrorAction Stop) } catch { $other = Test-PcHealthClassMissing $_ }
    Assert-True (-not $other) 'a bad query is a real error'
}

Test-Case 'health: the battery report is read by its real schema, oldest first, and a replaced battery starts over' {
    $xml = New-HealthTestReport @(
        New-HealthTestEntry '2025-01-06T10:00:00' '2025-01-06T13:00:00Z' 51000 57000
        New-HealthTestEntry '2025-02-03T10:00:00' '2025-02-03T13:00:00Z' 50000 57000
        # The new battery
        New-HealthTestEntry '2025-03-03T00:00:00' '2025-03-03T03:00:00Z' 56500 57000 1
        # A period nothing was measured in, as on a desktop
        New-HealthTestEntry '2025-03-10T00:00:00' '' 0 0
        # Only the UTC date
        New-HealthTestEntry '' '2025-03-17T03:00:00Z' 56000 57000
        # No design capacity
        New-HealthTestEntry '2025-03-24T00:00:00' '' 55500 $null
        # No full charge, or no readable date: left out
        New-HealthTestEntry '2025-03-31T00:00:00' '' $null 57000
        New-HealthTestEntry 'not a date' '' 55000 57000)
    # Written and read back the way the real report is: UTF-8 with a BOM
    New-Item -ItemType Directory -Force -Path $testData | Out-Null
    $file = Join-Path $testData 'battery-report-fixture.xml'
    [IO.File]::WriteAllText($file, $xml, (New-Object Text.UTF8Encoding $true))
    $h = @(ConvertFrom-PcBatteryReport ([IO.File]::ReadAllText($file)))
    Assert-Equal 3 $h.Count 'the old battery, empty periods and unreadable entries left out'
    Assert-Equal ([datetime]'2025-03-03T00:00:00') $h[0].Date 'the local date'
    Assert-Equal ([DateTimeOffset]::Parse('2025-03-17T03:00:00Z', [Globalization.CultureInfo]::InvariantCulture).LocalDateTime) $h[1].Date 'the UTC date, in local time'
    Assert-Equal '56500|56000|55500' (($h | ForEach-Object { $_.FullCharge }) -join '|') 'full charge, oldest first'
    Assert-Equal '57000|57000|' (($h | ForEach-Object { "$($_.Design)" }) -join '|') 'design capacity, or nothing'
    # A desktop's real report: periods with 0 for both
    Assert-Equal 0 @(ConvertFrom-PcBatteryReport (New-HealthTestReport @(New-HealthTestEntry '2026-06-14T21:28:00' '2026-06-15T00:28:00Z' 0 0))).Count 'no battery measured, no history'
    Assert-Equal 0 @(ConvertFrom-PcBatteryReport '<BatteryReport xmlns="http://schemas.microsoft.com/battery/2012"/>').Count 'no History section'
}

Test-Case 'health: the battery report is written only as administrator, into a new folder of PitCrew''s own deleted at once' {
    $script:HealthReportCalls = New-Object System.Collections.Generic.List[string]
    $script:HealthReportXml = New-HealthTestReport @(
        New-HealthTestEntry '2026-10-05T00:00:00' '' 50000 57000
        New-HealthTestEntry '2026-11-02T00:00:00' '' 49000 57000)
    $before = Get-HealthDataPrint
    try {
        function script:Invoke-PcBatteryReport([string]$Path) {
            $script:HealthReportCalls.Add($Path)
            [IO.File]::WriteAllText($Path, $script:HealthReportXml, (New-Object Text.UTF8Encoding $true))
            0
        }
        $standard = Get-PcBatteryHistory $false
        Assert-Equal 'True|True|0' ('{0}|{1}|{2}' -f ($null -eq $standard.Items), $standard.NeedsAdmin, $script:HealthReportCalls.Count) 'a standard user: no report, "needs administrator"'

        $admin = Get-PcBatteryHistory $true
        Assert-Equal 1 $script:HealthReportCalls.Count 'one report'
        $folder = Split-Path $script:HealthReportCalls[0] -Parent
        Assert-Equal (Join-Path $testData 'reports') (Split-Path $folder -Parent) 'inside the data folder, never %TEMP%'
        Assert-True ((Split-Path $folder -Leaf) -match '^[0-9a-f]{32}$') 'a new folder with a name no one can guess'
        Assert-True (-not (Test-Path -LiteralPath $folder)) 'deleted as soon as it is read'
        Assert-Equal '49000|False' ('{0}|{1}' -f @($admin.Items)[-1].FullCharge, $admin.NeedsAdmin) 'history read'
        Assert-Equal $before (Get-HealthDataPrint) 'stats.json and journal.json untouched'

        # powercfg that wrote nothing: the part fails, and no folder is left behind
        function script:Invoke-PcBatteryReport([string]$Path) { $script:HealthReportCalls.Add($Path); 1 }
        $threw = $false
        try { [void](Get-PcBatteryHistory $true) } catch { $threw = $_.Exception.Message -like '*exit 1*' }
        Assert-True $threw 'no report is an error, not an empty history'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $testData 'reports'))) 'nothing left behind, the reports folder included'

        # A data folder that isn't provably PitCrew's (the test folder belongs to the user running
        # the tests) is never written to, even as administrator
        $redirect = $Pc.RegistryRedirect
        $Pc.RegistryRedirect = $null
        try { $untrusted = Get-PcBatteryHistory $true } finally { $Pc.RegistryRedirect = $redirect }
        Assert-Equal 'True|False|2' ('{0}|{1}|{2}' -f ($null -eq $untrusted.Items), $untrusted.NeedsAdmin, $script:HealthReportCalls.Count) 'untrusted data folder: no report, and not blamed on rights'
    } finally { Restore-HealthReaders }
}

Test-Case 'health: stability keeps the last reading of each of the last 30 days, oldest first, with gaps left as gaps' {
    $now = [datetime]'2026-11-30T12:00:00'
    $days = @('2026-10-20', '2026-10-31', '2026-11-01', '2026-11-02', '2026-11-08', '2026-11-30') | ForEach-Object { [datetime]$_ }
    $records = @(foreach ($d in $days) {
            foreach ($h in 23, 1, 13) { [pscustomobject]@{ TimeGenerated = $d.AddHours($h); SystemStabilityIndex = $d.Day + $h / 100 } }
        })
    $records += [pscustomobject]@{ TimeGenerated = [datetime]'2026-11-08T23:30:00'; SystemStabilityIndex = $null }
    $s = @(ConvertTo-PcStabilitySeries $records $now)
    Assert-Equal '2026-11-01|2026-11-02|2026-11-08|2026-11-30' (($s | ForEach-Object { $_.Date.ToString('yyyy-MM-dd') }) -join '|') 'the last 30 days only, one point a day, oldest first, days without readings left out'
    # The day's last reading (23:00); today only up to now (01:00), a reading with no index skipped
    Assert-Equal '1.23|2.23|8.23|30.01' (($s | ForEach-Object { $_.Index.ToString([Globalization.CultureInfo]::InvariantCulture) }) -join '|') 'last reading of each day'
    Assert-Equal 0 @(ConvertTo-PcStabilitySeries @() $now).Count 'Reliability Monitor off: no data, no error'
}

Test-Case 'health: reliability records are sorted into kinds by source and id, never by their text' {
    $now = [datetime]'2026-11-30T12:00:00'
    $lrm = [string][char]0x200E
    $records = @(
        New-HealthTestRecord 'Application Error' 1000 '2026-11-26T13:51:00' 'diskpart.exe' "Faulting application name: diskpart.exe, version: 10.0.26100.1150`r`nFaulting module name: diskpart.exe"
        New-HealthTestRecord 'Application Hang' 1002 '2026-11-25T09:00:00' 'explorer.exe' 'The program explorer.exe stopped interacting with Windows.'
        # The id with the severity bits older sources keep, and direction marks around the date
        New-HealthTestRecord 'EventLog' 2147489656 '2026-11-04T08:20:00' 'Windows' "The previous system shutdown at 08:13:48 on ${lrm}04/${lrm}11/${lrm}2026 was unexpected."
        New-HealthTestRecord 'Microsoft-Windows-Kernel-Power' 41 '2026-11-10T07:00:00' 'Windows' 'The system has rebooted without cleanly shutting down first.'
        New-HealthTestRecord 'Microsoft-Windows-WER-SystemErrorReporting' 1001 '2026-11-10T07:01:00' 'Windows' 'The computer has rebooted from a bugcheck.'
        New-HealthTestRecord 'Microsoft-Windows-WindowsUpdateClient' 20 '2026-11-20T03:00:00' '9MSSGKG348SP-MicrosoftWindows.Client.WebExperience' 'Installation Failure: Windows failed to install the following update with error 0x80073D02.'
        New-HealthTestRecord 'Microsoft-Windows-WindowsUpdateClient' 19 '2026-11-20T03:05:00' 'KB2267602' 'Installation Successful'
        New-HealthTestRecord 'MsiInstaller' 1033 '2026-11-21T10:00:00' 'Fine Tool' 'Windows Installer installed the product.' @('Fine Tool', '1.0', '1033', '0', 'Maker', '(NULL)', '')
        New-HealthTestRecord 'MsiInstaller' 1033 '2026-11-22T10:00:00' 'Broken Tool' 'Windows Installer installed the product.' @('Broken Tool', '1.0', '1033', '1603', 'Maker', '(NULL)', '')
        New-HealthTestRecord 'Windows Error Reporting' 1001 '2026-11-26T13:51:05' 'diskpart.exe' 'Fault bucket, type 0' @('123', '0', 'APPCRASH')
        New-HealthTestRecord 'Windows Error Reporting' 1001 '2026-11-23T18:00:00' 'Windows' 'Fault bucket, type 0' @('LKD_0x141', '0', 'LiveKernelEvent')
        New-HealthTestRecord 'Microsoft-Windows-UserPnp' 20003 '2026-11-24T10:00:00' 'Driver' 'Driver Management has concluded the process to add Service.'
        New-HealthTestRecord 'Application Error' 1000 '2026-10-15T10:00:00' 'old.exe' 'Before the last 30 days')
    $p = ConvertTo-PcProblems $records $now
    Assert-Equal 'appCrash=1 appHang=1 windowsFailure=2 updateFailed=1 other=2' (($script:PcHealthKinds | ForEach-Object { '{0}={1}' -f $_, $p.Counts[$_] }) -join ' ') 'successes, duplicates, one crash recorded twice and older records left out; a recovered hardware error is not a Windows failure'
    Assert-Equal 'appCrash|appHang|other|other|updateFailed' ((@($p.Problems) | Select-Object -First 5 | ForEach-Object Kind) -join '|') 'newest first'
    $shutdown = @($p.Problems) | Where-Object { $_.Date -eq [datetime]'2026-11-04T08:20:00' }
    Assert-Equal 'The previous system shutdown at 08:13:48 on 04/11/2026 was unexpected.' $shutdown.Message 'direction marks removed'
    Assert-Equal 'Faulting application name: diskpart.exe, version: 10.0.26100.1150' (@($p.Problems)[0].Message) 'first line only'
    Assert-Equal '2026-11-04|2026-11-10' ((@($p.FailureDays) | ForEach-Object { $_.ToString('yyyy-MM-dd') }) -join '|') 'days with a Windows failure, once each'
    $long = Get-PcHealthFirstLine (('x' * 300) + "`r`nsecond line")
    Assert-Equal 200 $long.Length 'a long message is cut to 200 characters'
    Assert-Equal ([string][char]0x2026) $long.Substring(199) 'and says so'

    # Many crashes: the list keeps the newest 20, the counts cover them all
    $many = $records + @(1..25 | ForEach-Object { New-HealthTestRecord 'Application Error' 1000 (([datetime]'2026-11-28T10:00:00').AddMinutes($_)) 'loop.exe' 'crash' })
    $m = ConvertTo-PcProblems $many $now
    Assert-Equal 20 @($m.Problems).Count 'at most 20 listed'
    Assert-Equal 26 $m.Counts['appCrash'] 'all counted'
    Assert-Equal ([datetime]'2026-11-28T10:25:00') @($m.Problems)[0].Date 'newest first'
    Assert-Equal 2 @($m.FailureDays).Count 'failure days kept though those problems fell off the list'
}

Test-Case 'health: start-up times are read by name from the event, oldest first; a standard user gets "needs administrator"' {
    $events = @(
        New-HealthTestBootEvent '2026-11-29T08:00:00' 31234
        New-HealthTestBootEvent '2026-11-28T08:00:00' $null
        New-HealthTestBootEvent '2026-11-27T08:00:00' 45678
        New-HealthTestBootEvent '2026-11-26T08:00:00' 0)
    $t = @(ConvertTo-PcBootTimes $events)
    Assert-Equal '2026-11-27|2026-11-29' (($t | ForEach-Object { $_.Date.ToString('yyyy-MM-dd') }) -join '|') 'oldest first; events without a boot time left out'
    Assert-Equal 45.7 $t[0].Seconds 'seconds, one decimal'
    Assert-Equal 31.2 $t[1].Seconds 'seconds, one decimal'
    try {
        function script:Read-PcBootEvents { throw (New-Object UnauthorizedAccessException 'Attempted to perform an unauthorized operation.') }
        $denied = Get-PcBootFacts
        Assert-Equal 'True|True' ('{0}|{1}' -f ($null -eq $denied.Items), $denied.NeedsAdmin) 'refused: needs administrator, not an error'
        function script:Read-PcBootEvents { }
        $none = Get-PcBootFacts
        Assert-Equal 'False|0|False' ('{0}|{1}|{2}' -f ($null -eq $none.Items), @($none.Items).Count, $none.NeedsAdmin) 'no start-up recorded: an empty list'
        function script:Read-PcBootEvents { throw 'fake: the event log service is not running' }
        $threw = $false
        try { [void](Get-PcBootFacts) } catch { $threw = $true }
        Assert-True $threw 'any other error is an error'
    } finally { Restore-HealthReaders }
}

Test-Case 'health: disks keep their health without administrator rights, and their counters with them' {
    $script:HealthDisks = @(
        [pscustomobject]@{ FriendlyName = ' NVMe Fast '; MediaType = 4; HealthStatus = 0; DeviceId = '0' }
        [pscustomobject]@{ FriendlyName = 'Old Spinner'; MediaType = 3; HealthStatus = 1; DeviceId = '1' }
        [pscustomobject]@{ FriendlyName = 'Mystery'; MediaType = $null; HealthStatus = $null; DeviceId = '2' })
    $script:HealthCounters = @{
        '0' = [pscustomobject]@{ Wear = 3; Temperature = 41; TemperatureMax = 70; PowerOnHours = 5321; ReadErrorsTotal = 0; WriteErrorsTotal = 0 }
        '1' = [pscustomobject]@{ Wear = 0; Temperature = 0; TemperatureMax = 0; PowerOnHours = 40000; ReadErrorsTotal = 12; WriteErrorsTotal = $null }
    }
    $script:HealthStandardUser = $true
    try {
        function script:Read-PcHealthDisks { $script:HealthDisks }
        # As Windows does: nothing at all for a standard user, no error
        function script:Read-PcHealthDiskCounter($Disk) {
            if ($Disk.DeviceId -eq '2') { throw 'fake: the disk did not answer' }
            if ($script:HealthStandardUser) { return }
            $script:HealthCounters[[string]$Disk.DeviceId]
        }
        $standard = @(Get-PcDiskWearFacts $false)
        Assert-Equal 'NVMe Fast:SSD:Healthy|Old Spinner:HDD:Warning|Mystery::Unknown' (($standard | ForEach-Object { '{0}:{1}:{2}' -f $_.Name, $_.Media, $_.Health }) -join '|') 'health and type without administrator; nothing reported is unknown, not healthy'
        Assert-Equal 'True|True|True' (($standard | ForEach-Object NeedsAdmin) -join '|') 'counters need administrator'
        Assert-Equal 0 @($standard | Where-Object { $null -ne $_.Wear -or $null -ne $_.Temperature -or $null -ne $_.PowerOnHours }).Count 'no counter invented'

        $script:HealthStandardUser = $false
        $admin = @(Get-PcDiskWearFacts $true)
        Assert-Equal '3|41|70|5321|0|0|False' ('{0}|{1}|{2}|{3}|{4}|{5}|{6}' -f $admin[0].Wear, $admin[0].Temperature, $admin[0].TemperatureMax, $admin[0].PowerOnHours, $admin[0].ReadErrors, $admin[0].WriteErrors, $admin[0].NeedsAdmin) 'counters as administrator'
        Assert-Equal '0|True|40000|12|True' ('{0}|{1}|{2}|{3}|{4}' -f $admin[1].Wear, ($null -eq $admin[1].Temperature), $admin[1].PowerOnHours, $admin[1].ReadErrors, ($null -eq $admin[1].WriteErrors)) '0 degrees is no sensor; a counter not reported stays unknown'
        Assert-Equal 'False|True' ('{0}|{1}' -f $admin[2].NeedsAdmin, ($null -eq $admin[2].Wear)) 'counters that failed as administrator: unknown, health kept'
    } finally { Restore-HealthReaders }
}

Test-Case 'health: each part is read on its own, one that fails leaves the rest, and nothing throws' {
    $now = [datetime]'2026-11-30T12:00:00'
    $script:HealthReportCalls = New-Object System.Collections.Generic.List[string]
    $script:HealthReportXml = New-HealthTestReport @(New-HealthTestEntry '2026-11-02T00:00:00' '' 49000 57000)
    $before = Get-HealthDataPrint
    try {
        function script:Read-PcBatteryWmi {
            [pscustomobject]@{ Static = @([pscustomobject]@{ InstanceName = 'B1'; DesignedCapacity = 57000; DeviceName = 'Pack'; ManufactureName = '' })
                Full = @([pscustomobject]@{ InstanceName = 'B1'; FullChargedCapacity = 49000 }); Cycles = @(); Charge = @()
            }
        }
        function script:Invoke-PcBatteryReport([string]$Path) {
            $script:HealthReportCalls.Add($Path)
            [IO.File]::WriteAllText($Path, $script:HealthReportXml, (New-Object Text.UTF8Encoding $true))
            0
        }
        function script:Read-PcStabilityMetrics([datetime]$Since) {
            $script:HealthSince = $Since
            [pscustomobject]@{ TimeGenerated = [datetime]'2026-11-29T23:00:00'; SystemStabilityIndex = 6.5 }
        }
        function script:Read-PcReliabilityRecords([datetime]$Since) { throw 'fake: provider failure' }
        function script:Read-PcBootEvents { throw (New-Object UnauthorizedAccessException 'denied') }
        function script:Read-PcHealthDisks { throw 'fake: storage provider hung' }
        $f = Get-PcHealthFacts $now
        Assert-Equal 'problems|disks' (@($f.Failed) -join '|') 'the parts that failed, by name'
        Assert-Equal ([datetime]'2026-11-01') $script:HealthSince 'asked for the last 30 days only'
        Assert-Equal 'Pack|14' ('{0}|{1}' -f @($f.Batteries)[0].Name, @($f.Batteries)[0].WearPercent) 'batteries read'
        if ($f.IsAdmin) { Assert-Equal '1|False' ('{0}|{1}' -f @($f.BatteryHistory).Count, $f.BatteryHistoryNeedsAdmin) 'history as administrator' }
        else { Assert-Equal 'True|True|0' ('{0}|{1}|{2}' -f ($null -eq $f.BatteryHistory), $f.BatteryHistoryNeedsAdmin, $script:HealthReportCalls.Count) 'history needs administrator, powercfg not run' }
        Assert-Equal 1 @($f.Stability).Count 'stability read'
        Assert-Equal '0|0' ('{0}|{1}' -f @($f.Problems).Count, @($f.ProblemCounts.Values | Where-Object { $_ }).Count) 'problems that failed: none listed, and the cards say why'
        Assert-Equal 'True|True' ('{0}|{1}' -f ($null -eq $f.BootTimes), $f.BootNeedsAdmin) 'start-up times need administrator'
        Assert-Equal 0 @($f.Disks).Count 'disks failed'

        # Every part failing still gives the whole shape
        foreach ($n in 'Read-PcBatteryWmi', 'Read-PcStabilityMetrics', 'Read-PcBootEvents') { Set-Item -LiteralPath "function:script:$n" -Value { throw 'fake: broken' } }
        $all = Get-PcHealthFacts $now
        Assert-Equal 'batteries|stability|problems|boot|disks' (@($all.Failed) -join '|') 'all failed, none thrown'
        $cards = @(ConvertTo-PcHealthCards $all $now)
        Assert-Equal 5 @($cards | Where-Object { $_.Badge -eq (Get-PcText 'state.Error') }).Count 'one "couldn''t read" card per part'
        Assert-Equal 0 @(ConvertTo-PcHealthCharts $all $now).Count 'no chart without facts'

        # A desktop: no battery, so no battery card and powercfg never runs
        function script:Read-PcBatteryWmi { $null }
        $script:HealthReportCalls.Clear()
        $desktop = Get-PcHealthFacts $now
        Assert-Equal '0|True|False|0' ('{0}|{1}|{2}|{3}' -f @($desktop.Batteries).Count, ($null -eq $desktop.BatteryHistory), $desktop.BatteryHistoryNeedsAdmin, $script:HealthReportCalls.Count) 'no battery'
        Assert-Equal 0 @(ConvertTo-PcHealthCards $desktop $now | Where-Object { $_.Section -eq (Get-PcText 'health.section.battery') }).Count 'no battery card on a desktop'
        Assert-Equal $before (Get-HealthDataPrint) 'stats.json and journal.json untouched'
    } finally { Restore-HealthReaders }
}

Test-Case 'health: facts become cards with plain facts, thresholds stated, nothing invented and no score' {
    $now = [datetime]'2026-11-30T12:00:00'
    $facts = [pscustomobject]@{
        IsAdmin = $false
        Batteries = @(
            [pscustomobject]@{ Name = 'Healthy One'; DesignCapacity = 50000; FullCharge = 48200; Cycles = 120; WearPercent = 4; ChargePercent = 80 }
            [pscustomobject]@{ Name = 'Worn One'; DesignCapacity = 60000; FullCharge = 33000; Cycles = $null; WearPercent = 45; ChargePercent = $null }
            [pscustomobject]@{ Name = ''; DesignCapacity = $null; FullCharge = 40000; Cycles = $null; WearPercent = $null; ChargePercent = $null })
        BatteryHistory = $null; BatteryHistoryNeedsAdmin = $true
        Stability = @(
            [pscustomobject]@{ Date = [datetime]'2026-11-01T23:00:00'; Index = 7.2 }
            [pscustomobject]@{ Date = [datetime]'2026-11-10T23:00:00'; Index = 3.1 }
            [pscustomobject]@{ Date = [datetime]'2026-11-30T11:00:00'; Index = 6.06 })
        Problems = @(
            [pscustomobject]@{ Date = [datetime]'2026-11-26T13:51:00'; Kind = 'appCrash'; Product = 'diskpart.exe'; Message = 'Faulting application name: diskpart.exe' }
            [pscustomobject]@{ Date = [datetime]'2026-11-04T08:20:00'; Kind = 'windowsFailure'; Product = 'Windows'; Message = 'The previous system shutdown was unexpected.' })
        ProblemCounts = @{ appCrash = 7; appHang = 0; windowsFailure = 1; updateFailed = 8; other = 0 }
        FailureDays = @([datetime]'2026-11-04')
        BootTimes = $null; BootNeedsAdmin = $true
        Disks = @(
            [pscustomobject]@{ Name = 'Plain SSD'; Media = 'SSD'; Health = 'Healthy'; Wear = $null; Temperature = $null; PowerOnHours = $null; ReadErrors = $null; WriteErrors = $null; NeedsAdmin = $true }
            [pscustomobject]@{ Name = 'Tired SSD'; Media = 'SSD'; Health = 'Healthy'; Wear = 93; Temperature = 75; TemperatureMax = 70; PowerOnHours = 30000; ReadErrors = 0; WriteErrors = 2; NeedsAdmin = $false }
            [pscustomobject]@{ Name = 'Dying HDD'; Media = 'HDD'; Health = 'Unhealthy'; Wear = 0; Temperature = 38; TemperatureMax = $null; PowerOnHours = 51000; ReadErrors = 900; WriteErrors = 4; NeedsAdmin = $false }
            [pscustomobject]@{ Name = 'Quiet USB'; Media = ''; Health = 'Unknown'; Wear = $null; Temperature = $null; PowerOnHours = $null; ReadErrors = $null; WriteErrors = $null; NeedsAdmin = $false })
        Failed = @()
    }
    $cards = @(ConvertTo-PcHealthCards $facts $now)
    $by = @{}; foreach ($c in $cards) { $by[$c.Title] = $c }
    $h = $by['Battery: Healthy One']
    Assert-Equal '4% worn|good' ('{0}|{1}' -f $h.Badge, $h.BadgeKind) 'a healthy battery'
    Assert-True ($h.Detail -like ('*Holds {0} Wh when full; rated for {1} Wh.*' -f (48.2).ToString('N1'), (50.0).ToString('N1'))) "capacity in Wh: $($h.Detail)"
    Assert-True ($h.Detail -like '*Charge cycles: 120*Charge now: 80%*80%*') 'cycles, charge and the 80% rule'
    Assert-True ($h.Detail -like '*open PitCrew as administrator*') 'the history needs administrator'
    $w = $by['Battery: Worn One']
    Assert-Equal '45% worn|bad' ('{0}|{1}' -f $w.Badge, $w.BadgeKind) 'a worn battery'
    Assert-True ($w.Detail -notlike '*cycles*' -and $w.Detail -notlike '*Charge now*') 'unknown cycles and charge are not shown'
    $u = $by['Battery']
    Assert-Equal "Couldn't read|neutral" ('{0}|{1}' -f $u.Badge, $u.BadgeKind) 'no design capacity: wear unknown'
    Assert-True ($u.Detail -like ("*doesn't report its capacity when new*Holds {0} Wh when full.*" -f (40.0).ToString('N1'))) "what is known still shown: $($u.Detail)"
    # Microsoft's 80% end of life: 20% wear warns, 40% is bad
    Assert-Equal 'good|warn|warn|bad|neutral' ((19, 20, 39, 40, $null | ForEach-Object { Get-PcWearKind $_ }) -join '|') 'battery thresholds'

    Assert-Equal 'Healthy|good' ('{0}|{1}' -f $by['Plain SSD'].Badge, $by['Plain SSD'].BadgeKind) 'health without administrator'
    Assert-True ($by['Plain SSD'].Detail -like '*Solid-state drive*Wear, temperature and error counts: open PitCrew as administrator*') 'counters need administrator'
    $t = $by['Tired SSD']
    Assert-Equal 'Healthy|warn' ('{0}|{1}' -f $t.Badge, $t.BadgeKind) 'healthy, but close to its wear limit and hot'
    Assert-True ($t.Detail -like '*Wear: 93%*Temperature: 75 °C (made to run at up to 70 °C)*Read errors: 0; write errors: 2*Close to the wear limit*hotter than it is made for*') "worn and hot: $($t.Detail)"
    $d = $by['Dying HDD']
    Assert-Equal 'Failing|bad' ('{0}|{1}' -f $d.Badge, $d.BadgeKind) 'failing disk'
    Assert-True ($d.Detail -like '*Hard disk*back up your files now*Temperature: 38 °C*' -and $d.Detail -notlike '*Wear:*') "a hard disk's 0 wear is no news: $($d.Detail)"
    Assert-Equal 'Unknown|neutral' ('{0}|{1}' -f $by['Quiet USB'].Badge, $by['Quiet USB'].BadgeKind) 'unknown health'
    Assert-True ($by['Quiet USB'].Detail -like "*doesn't report wear, temperature or error counts*") 'no counters said as such'

    $s = $by['Stability']
    Assert-Equal ('{0} of 10|neutral' -f (6.06).ToString('0.0')) ('{0}|{1}' -f $s.Badge, $s.BadgeKind) "Windows' own index, the latest"
    Assert-True ($s.Detail -like ('*Lowest in the last 30 days: {0} on {1}*' -f (3.1).ToString('0.0'), ([datetime]'2026-11-10').ToString('d'))) "lowest of 30 days: $($s.Detail)"
    Assert-Equal 'warn|neutral|neutral|good' ((4.9, 5, 7.9, 8 | ForEach-Object { Get-PcStabilityKind $_ }) -join '|') 'stability thresholds'

    $p = $by['Problems in the last 30 days']
    Assert-Equal 'Problems: 16|warn' ('{0}|{1}' -f $p.Badge, $p.BadgeKind) 'counted; a Windows failure warns'
    Assert-True ($p.Detail -like "Apps that crashed: 7`nWindows failures: 1`nUpdates that failed: 8`nMost recent:*diskpart.exe*The previous system shutdown was unexpected.*") "kinds with problems only, newest listed: $($p.Detail)"
    Assert-Equal 'Needs administrator' $by['Start-up time'].Badge 'start-up time needs administrator'

    Assert-Equal 0 @($cards | Where-Object { $_.Badge -match '\d+\s*/\s*\d+|score' }).Count 'no score anywhere'
    Assert-Equal 0 @($cards | Where-Object { "$($_.Title) $($_.Badge) $($_.Detail) $($_.Section)" -match '(^|\s)health\.' }).Count 'every text translated'
    Assert-Equal 0 @($cards | Where-Object { @('good', 'warn', 'bad', 'neutral') -notcontains $_.BadgeKind }).Count 'known badge kinds'
    Assert-Equal 'Battery|Disks|Windows' ((@($cards | ForEach-Object Section) | Select-Object -Unique) -join '|') 'battery, then disks, then Windows'

    # Start-up times known; the Reliability Monitor recording and nothing gone wrong
    $facts.BootNeedsAdmin = $false
    $facts.BootTimes = @(12, 30, 31, 40, 31.2 | ForEach-Object -Begin { $i = 0 } -Process { $i++; [pscustomobject]@{ Date = $now.AddDays($i - 6); Seconds = [double]$_ } })
    $facts.ProblemCounts = New-PcProblemCounts
    $facts.Problems = @()
    $by2 = @{}; foreach ($c in @(ConvertTo-PcHealthCards $facts $now)) { $by2[$c.Title] = $c }
    Assert-Equal ('{0} s' -f (31.2).ToString('0.0')) $by2['Start-up time'].Badge 'the last start-up'
    Assert-True ($by2['Start-up time'].Detail -like ('*Typical lately (median): {0} s*' -f (31.0).ToString('0.0'))) "median of the last ones: $($by2['Start-up time'].Detail)"
    Assert-Equal 'None|good' ('{0}|{1}' -f $by2['Problems in the last 30 days'].Badge, $by2['Problems in the last 30 days'].BadgeKind) 'nothing went wrong'
    # Nothing recorded at all is not "nothing went wrong"
    $facts.Stability = @()
    $facts.BootTimes = @()
    $by3 = @{}; foreach ($c in @(ConvertTo-PcHealthCards $facts $now)) { $by3[$c.Title] = $c }
    Assert-Equal 'No data|No data|No data' ('{0}|{1}|{2}' -f $by3['Stability'].Badge, $by3['Problems in the last 30 days'].Badge, $by3['Start-up time'].Badge) 'no data said as such'
    Assert-Equal 2.5 (Get-PcHealthMedian @(1, 4, 2, 3)) 'median of an even count'
}

Test-Case 'health: charts are thinned to a bar a week at most, scaled, oldest first, and empty ones left out' {
    $now = [datetime]'2026-11-30T12:00:00'
    # Two years of daily readings, slowly wearing
    $start = [datetime]'2024-12-01'
    $history = @(0..729 | ForEach-Object { [pscustomobject]@{ Date = $start.AddDays($_); FullCharge = [int64](56000 - $_ * 10); Design = [int64]57000 } })
    $kept = @(Select-PcHealthEvenly $history)
    Assert-True ($kept.Count -le $script:PcHealthMaxBars -and $kept.Count -ge 40) "at most $script:PcHealthMaxBars bars over two years: $($kept.Count)"
    $gaps = @(for ($i = 1; $i -lt $kept.Count; $i++) { ($kept[$i].Date - $kept[$i - 1].Date).TotalDays })
    Assert-True (@($gaps | Where-Object { $_ -lt 7 }).Count -eq 0) 'never two bars in the same week'
    Assert-Equal $history[-1].Date $kept[-1].Date 'the newest reading is kept'
    $three = @(Select-PcHealthEvenly @($history | Select-Object -First 21))
    Assert-Equal 3 $three.Count 'three weeks of daily readings: three bars'

    $facts = [pscustomobject]@{
        Batteries = @(); BatteryHistory = $history
        Stability = @(
            [pscustomobject]@{ Date = [datetime]'2026-10-25T23:00:00'; Index = 9.9 }
            [pscustomobject]@{ Date = [datetime]'2026-11-04T23:00:00'; Index = 8.1 }
            [pscustomobject]@{ Date = [datetime]'2026-11-02T23:00:00'; Index = 4.2 }
            [pscustomobject]@{ Date = [datetime]'2026-11-03T23:00:00'; Index = 6 }
            [pscustomobject]@{ Date = [datetime]'2026-11-05T23:00:00'; Index = 8.5 })
        FailureDays = @([datetime]'2026-11-04')
        BootTimes = @(
            [pscustomobject]@{ Date = [datetime]'2026-11-29T08:00:00'; Seconds = 31.2 }
            [pscustomobject]@{ Date = [datetime]'2026-11-20T08:00:00'; Seconds = 45.7 }
            [pscustomobject]@{ Date = [datetime]'2026-11-25T08:00:00'; Seconds = 12.0 })
    }
    $charts = @(ConvertTo-PcHealthCharts $facts $now)
    Assert-Equal 'battery|stability|boot' (($charts | ForEach-Object Id) -join '|') 'three charts'
    $battery = $charts[0]
    Assert-Equal 57.0 $battery.Max 'battery: the top of the scale is the capacity when new'
    Assert-Equal $kept.Count @($battery.Points).Count 'battery: thinned'
    $values = @($battery.Points | ForEach-Object Value)
    Assert-Equal ([Math]::Round(($history[-1].FullCharge) / 1000, 1)) $values[-1] 'battery: in Wh, oldest first'
    Assert-True ($values[0] -gt $values[-1]) 'battery: oldest first'
    Assert-Equal 'good' $battery.Points[0].Kind 'battery: 2% worn'
    Assert-True ($battery.Points[-1].Tip -like ('*{0}*' -f $history[-1].Date.ToString('d'))) 'battery: the tip has the full date'
    Assert-Equal 'Wh' $battery.Unit 'battery: unit'
    $label = $battery.Points[-1].Label
    Assert-True ($label -match '30' -and $label -match '11' -and $label -notmatch '2026') "battery: day and month, no year ($label for 2026-11-30)"

    $stability = $charts[1]
    Assert-Equal '10|4' ('{0}|{1}' -f $stability.Max, @($stability.Points).Count) 'stability: scale of 10, only the last 30 days'
    Assert-Equal 'warn|neutral|bad|good' (($stability.Points | ForEach-Object Kind) -join '|') 'stability: under 5 warns, a day with a Windows failure is bad'
    Assert-Equal ([datetime]'2026-11-02').ToString('d') ($stability.Points[0].Tip -split ': ')[0] 'stability: oldest first, full date in the tip'
    Assert-True ($stability.Points[2].Tip -like '*Windows failed on this day*') 'stability: the failure in the tip'

    $boot = $charts[2]
    Assert-Equal '50|s|45.7,12,31.2' ('{0}|{1}|{2}' -f $boot.Max, $boot.Unit, (($boot.Points | ForEach-Object { $_.Value.ToString([Globalization.CultureInfo]::InvariantCulture) }) -join ',')) 'boot: the longest rounded up to the next 10 s, oldest first'

    # A full charge above the rating: the scale grows to fit it
    $facts.BatteryHistory = @([pscustomobject]@{ Date = [datetime]'2026-11-01'; FullCharge = [int64]58200; Design = [int64]57000 })
    Assert-Equal 58.2 (@(ConvertTo-PcHealthCharts $facts $now)[0].Max) 'battery above its rating'
    $empty = [pscustomobject]@{ Batteries = @(); BatteryHistory = $null; Stability = @(); FailureDays = @(); BootTimes = $null }
    Assert-Equal 0 @(ConvertTo-PcHealthCharts $empty $now).Count 'no points, no chart'
}

Test-Case 'health: on this PC the real reads do not throw, give the documented shape and write nothing' {
    $before = Get-HealthDataPrint
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $f = Get-PcHealthFacts
    $sw.Stop()
    foreach ($p in 'IsAdmin', 'Batteries', 'BatteryHistory', 'BatteryHistoryNeedsAdmin', 'Stability', 'Problems', 'ProblemCounts', 'FailureDays', 'BootTimes', 'BootNeedsAdmin', 'Disks', 'Failed') {
        Assert-True ($null -ne $f.PSObject.Properties[$p]) "property $p"
    }
    Assert-Equal 0 @($f.Failed | Where-Object { @('batteries', 'batteryHistory', 'stability', 'problems', 'boot', 'disks') -notcontains $_ }).Count 'only known part names in Failed'
    # A desktop lists no battery anywhere; a laptop the same batteries Windows lists
    Assert-Equal @(Get-CimInstance Win32_Battery -OperationTimeoutSec 15 -ErrorAction SilentlyContinue).Count @($f.Batteries).Count 'batteries as Windows lists them'
    if (@($f.Batteries).Count -eq 0) { Assert-True ($null -eq $f.BatteryHistory -and -not $f.BatteryHistoryNeedsAdmin) 'no battery, no report' }
    Assert-True (@($f.Stability).Count -le 30) 'at most one stability point a day'
    Assert-True (@($f.Problems).Count -le 20) 'at most 20 problems listed'
    Assert-Equal 'appCrash,appHang,other,updateFailed,windowsFailure' ((@($f.ProblemCounts.Keys) | Sort-Object) -join ',') 'a count for every kind'
    # Members of Event Log Readers may read the start-up log without being administrators
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    $logReader = $principal.IsInRole([Security.Principal.SecurityIdentifier]'S-1-5-32-573')
    if (-not $f.IsAdmin -and -not $logReader) { Assert-True ($f.BootNeedsAdmin -and $null -eq $f.BootTimes) 'start-up times need administrator' }
    if (-not $f.IsAdmin) { Assert-Equal 0 @($f.Disks | Where-Object { -not $_.NeedsAdmin }).Count 'disk counters need administrator' }
    Assert-Equal 0 @($f.Disks | Where-Object { @('Healthy', 'Warning', 'Unhealthy', 'Unknown') -notcontains $_.Health }).Count 'disk health in known terms'
    $cards = @(ConvertTo-PcHealthCards $f)
    $charts = @(ConvertTo-PcHealthCharts $f)
    Assert-True ($cards.Count -ge 3) 'stability, problems and start-up cards at least'
    Assert-Equal 0 @($cards | Where-Object { "$($_.Title) $($_.Badge) $($_.Detail)" -match '(^|\s)health\.' }).Count 'every text translated'
    Assert-Equal $before (Get-HealthDataPrint) 'opening the page wrote nothing to the data folder'
    # Every fake from the cases above is gone
    Assert-True ((${function:Read-PcBootEvents}).ToString() -match 'Get-WinEvent' -and (${function:Read-PcHealthDisks}).ToString() -match 'MSFT_PhysicalDisk') 'the real readers are back'
    Write-Host ('        health on this PC: admin {0}, batteries {1}, stability days {2}, problems {3} ({4}), boot {5}, disks {6}, failed [{7}], cards {8}, charts {9}, {10:N1}s' -f $f.IsAdmin,
        @($f.Batteries).Count, @($f.Stability).Count, @($f.Problems).Count, (($script:PcHealthKinds | ForEach-Object { '{0} {1}' -f $_, $f.ProblemCounts[$_] }) -join ', '),
        $(if ($f.BootNeedsAdmin) { 'needs admin' } else { @($f.BootTimes).Count }), @($f.Disks).Count, (@($f.Failed) -join ','), $cards.Count, $charts.Count, $sw.Elapsed.TotalSeconds) -ForegroundColor DarkGray
}
