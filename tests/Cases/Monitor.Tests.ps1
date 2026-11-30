# Live monitor (src\Modules\Monitor.ps1). Dot-sourced by tests\Run-Tests.ps1. Faked here: the log
# and the nvidia-smi runner, so no test starts an exe it checks; the trust checks only read copies
# of Windows exes put in $testData. The real sample at the end opens a counter query, reads it and
# closes it, which changes nothing; on a PC with a trusted nvidia-smi it also runs its read-only query.

if (-not (Get-Command Get-PcMonitorSample -ErrorAction SilentlyContinue)) { . (Join-Path $root 'src\Modules\Monitor.ps1') }

$script:MnSaved = @{}
foreach ($name in 'Write-PcLog', 'Start-PcNvidiaSmiRun') {
    $script:MnSaved[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock
}
$script:MnSavedFolders = $script:PcMonitorNvidiaFolders
$script:MnSavedVerdicts = $script:PcMonitorNvidiaVerdicts.Clone()
$script:MnDir = Join-Path $testData 'monitor'
[void][IO.Directory]::CreateDirectory($script:MnDir)

$script:MnLog = New-Object System.Collections.Generic.List[string]
$script:MnRuns = New-Object System.Collections.Generic.List[string]
$script:MnNextRun = $null
function script:Write-PcLog { param([string]$Message, [string]$Level = 'Info') $script:MnLog.Add("$Level $Message") }
function script:Start-PcNvidiaSmiRun([string]$Path) {
    $script:MnRuns.Add($Path)
    if ($script:MnNextRun -eq 'throw') { throw 'fake: could not start' }
    $script:MnNextRun
}
$script:MnFakeRunner = ${function:Start-PcNvidiaSmiRun}

# A stand-in for [PitCrew.MonitorProcessRun]: what the step reads, and counts of what it calls
function New-MnRun([bool]$Done, [string]$Output = '', [int]$ExitCode = 0, [bool]$TimedOut = $false, [string]$Failure = $null) {
    $run = [pscustomobject]@{ IsDone = $Done; Output = $Output; ExitCode = $ExitCode; TimedOut = $TimedOut; Error = $Failure; Disposed = 0; Killed = 0 }
    $run | Add-Member -MemberType ScriptMethod -Name Dispose -Value { $this.Disposed++ }
    $run | Add-Member -MemberType ScriptMethod -Name Kill -Value { $this.Killed++ }
    return $run
}

function New-MnCore([int64]$Idle, [int64]$Kernel, [int64]$User) { [PitCrew.MonitorCore]@{ Idle = $Idle; Kernel = $Kernel; User = $User } }
function New-MnProcess([int]$ProcessId, [int64]$Cpu, [string]$Name = "p$ProcessId.exe", [int64]$Memory = 0, [int64]$Created = 1000) {
    [PitCrew.MonitorProcess]@{ Pid = $ProcessId; CreateTime = $Created; CpuTime = $Cpu; Name = $Name; MemoryBytes = $Memory; PrivateBytes = 2 * $Memory }
}
function New-MnEngine([int]$ProcessId, [string]$Adapter, [string]$Engine, [string]$Type, [int64]$Time) {
    [PitCrew.MonitorGpuEngine]@{ Pid = $ProcessId; Adapter = $Adapter; Engine = $Engine; Type = $Type; RunningTime = $Time }
}
function New-MnSample([double]$Time, $Cores, $Processes, $Network, $Disks, $Gpu, $Memory, [int]$Processors = 2) {
    [pscustomobject]@{
        Time = $Time; Processors = $Processors
        Cpu = $(if ($null -ne $Cores) { [pscustomobject]@{ Cores = [PitCrew.MonitorCore[]]@($Cores) } })
        System = [pscustomobject]@{ Processes = 3; Threads = 30; Handles = 300; UptimeSeconds = 90061 }
        Memory = $Memory; Gpu = $Gpu; Network = $Network; Disks = $Disks
        Processes = $(if ($null -ne $Processes) { [PitCrew.MonitorProcess[]]@($Processes) })
    }
}
function New-MnAdapter([string]$Id, [int64]$In, [int64]$Out, [int64]$Link = 0) {
    [pscustomobject]@{ Id = $Id; Name = "Net $Id"; Description = "Card $Id"; Kind = 'ethernet'; ReceivedBytes = $In; SentBytes = $Out; LinkBitsPerSec = $Link }
}
function New-MnDisk([string]$Id, [int64]$Read, [int64]$Write, [int64]$Idle) { [pscustomobject]@{ Id = $Id; ReadBytes = $Read; WriteBytes = $Write; IdleTime = $Idle } }
function New-MnGpu($Adapters, $Engines, $Temperatures = @()) {
    [pscustomobject]@{ Adapters = @($Adapters); Engines = [PitCrew.MonitorGpuEngine[]]@($Engines); Temperatures = @($Temperatures) }
}
function New-MnCard([string]$Id, [string]$Name, [string[]]$Types, [int64]$Dedicated = 0, [int64]$Total = 0) {
    [pscustomobject]@{ Id = $Id; Name = $Name; DedicatedTotalBytes = $Total; SharedTotalBytes = 0; DedicatedUsedBytes = $Dedicated; SharedUsedBytes = 5; EngineTypes = $Types }
}
function Get-MnNames($Items) { (@($Items) | ForEach-Object { $_.Name }) -join '|' }

try {
    # The C# types the hand-made samples are built from
    [void](Initialize-PcMonitorNative)

    Test-Case 'monitor: two samples give per-core and total processor use, memory, network and disk rates' {
        $memory = [pscustomobject]@{ TotalBytes = 16GB; AvailableBytes = 4GB; CommittedBytes = 10GB; CommitLimitBytes = 20GB }
        $before = New-MnSample 100 @((New-MnCore 1000 1500 500), (New-MnCore 2000 2500 0)) -Network @(New-MnAdapter 'A' 1000 500 1000000000) `
            -Disks @(New-MnDisk '0 C: D:' 0 1000000 100) -Memory $memory
        # Core 1: 2000 of time, 500 idle (75%); core 2: 1000 of time, all idle (0%); together 1500 of 3000
        $after = New-MnSample 102 @((New-MnCore 1500 2500 1500), (New-MnCore 3000 3500 0)) -Network @(New-MnAdapter 'A' 21000 4500 1000000000) `
            -Disks @(New-MnDisk '0 C: D:' 2000000 1000000 (100 + 1e7)) -Memory $memory
        $v = ConvertTo-PcMonitorView $before $after
        Assert-Equal 'Seconds|Cpu|System|Memory|Gpu|Network|Disks|Processes' ($v.PSObject.Properties.Name -join '|') 'view shape'
        Assert-Equal 2.0 $v.Seconds 'seconds'
        Assert-Equal '50|75,0|2' ('{0}|{1}|{2}' -f $v.Cpu.Percent, ($v.Cpu.Cores -join ','), $v.Cpu.Count) 'cpu'
        Assert-Equal ('{0}|{1}|75' -f 16GB, 12GB) ('{0}|{1}|{2}' -f $v.Memory.TotalBytes, $v.Memory.UsedBytes, $v.Memory.Percent) 'memory'
        Assert-Equal ('{0}|{1}' -f 10GB, 20GB) ('{0}|{1}' -f $v.Memory.CommittedBytes, $v.Memory.CommitLimitBytes) 'committed'
        Assert-Equal '3|30|300|90061' ('{0}|{1}|{2}|{3}' -f $v.System.Processes, $v.System.Threads, $v.System.Handles, $v.System.UptimeSeconds) 'system'
        $n = @($v.Network)[0]
        Assert-Equal 'A|Net A|ethernet|10000|2000|1000000000' ('{0}|{1}|{2}|{3}|{4}|{5}' -f $n.Id, $n.Name, $n.Kind, $n.ReceivedBytesPerSec, $n.SentBytesPerSec, $n.LinkBitsPerSec) 'network'
        $d = @($v.Disks)[0]
        Assert-Equal '0|C: D:|1000000|0|50' ('{0}|{1}|{2}|{3}|{4}' -f $d.Number, $d.Letters, $d.ReadBytesPerSec, $d.WriteBytesPerSec, $d.ActivePercent) 'disk'
        Assert-Equal $null $v.Gpu 'no GPU part, no GPU view'
    }

    Test-Case 'monitor: percentages stay within 0-100 and counters that go backwards count as nothing' {
        $before = New-MnSample 10 @((New-MnCore 500 1000 0), (New-MnCore 0 0 0)) -Network @(New-MnAdapter 'A' 9000 9000) `
            -Disks @((New-MnDisk 'busy' 0 0 0), (New-MnDisk 'idle' 0 0 0), (New-MnDisk 'back' 500 500 500)) `
            -Processes @(New-MnProcess 20 0) -Gpu (New-MnGpu @(New-MnCard 'G' 'Card' @('3D')) @(New-MnEngine 20 'G' 'phys_0_eng_0' '3D' 0))
        # Core 1's idle time went backwards, so it shows 0 and core 2 alone makes the total
        $after = New-MnSample 11 @((New-MnCore 100 2000 0), (New-MnCore 250 1000 0)) -Network @(New-MnAdapter 'A' 4000 9500) `
            -Disks @((New-MnDisk 'busy' 0 0 0), (New-MnDisk 'idle' 0 0 3e7), (New-MnDisk 'back' 100 100 100)) `
            -Processes @(New-MnProcess 20 5e7) -Gpu (New-MnGpu @(New-MnCard 'G' 'Card' @('3D')) @(New-MnEngine 20 'G' 'phys_0_eng_0' '3D' 4e7))
        $v = ConvertTo-PcMonitorView $before $after
        Assert-Equal '75|0,75' ('{0}|{1}' -f $v.Cpu.Percent, ($v.Cpu.Cores -join ',')) 'a core going backwards is left out'
        $n = @($v.Network)[0]
        Assert-Equal '0|500' ('{0}|{1}' -f $n.ReceivedBytesPerSec, $n.SentBytesPerSec) 'received bytes went backwards: 0'
        Assert-Equal 'busy:100|idle:0|back:0:0:100' ((@($v.Disks) | ForEach-Object {
                    if ($_.Id -eq 'back') { 'back:{0}:{1}:{2}' -f $_.ReadBytesPerSec, $_.WriteBytesPerSec, $_.ActivePercent } else { '{0}:{1}' -f $_.Id, $_.ActivePercent } }) -join '|') 'disk active time clamped'
        Assert-Equal '100|100' ('{0}|{1}' -f @($v.Gpu)[0].Percent, @(@($v.Gpu)[0].Engines)[0].Percent) 'a GPU engine over 100% is shown as 100'
        Assert-Equal 100.0 @($v.Processes)[0].CpuPercent 'a process over the whole processor is shown as 100'
        Assert-Equal 0 ([PitCrew.MonitorMath]::Percent([double]::NaN)) 'NaN'
        Assert-Equal 100 ([PitCrew.MonitorMath]::Percent(1e9)) 'huge'
        Assert-Equal 0 ([PitCrew.MonitorMath]::Percent(-5)) 'negative'
    }

    Test-Case 'monitor: no earlier sample, or no time between the two, gives no rates; what is read as it stands still shows' {
        $gpu = New-MnGpu @(New-MnCard 'G' 'Card' @('3D', 'Copy') 100 1000) @(New-MnEngine 7 'G' 'phys_0_eng_0' '3D' 5e6)
        $memory = [pscustomobject]@{ TotalBytes = 100; AvailableBytes = 40; CommittedBytes = 1; CommitLimitBytes = 2 }
        $after = New-MnSample 50 @(New-MnCore 1 2 3) @(New-MnProcess 7 10) @(New-MnAdapter 'A' 10 10) @(New-MnDisk '1 E:' 10 10 10) $gpu $memory
        $same = New-MnSample 50 @(New-MnCore 0 0 0) @(New-MnProcess 7 0) @(New-MnAdapter 'A' 0 0) @(New-MnDisk '1 E:' 0 0 0) $gpu $memory
        $later = New-MnSample 60 @(New-MnCore 0 0 0) @(New-MnProcess 7 0) @(New-MnAdapter 'A' 0 0) @(New-MnDisk '1 E:' 0 0 0) $gpu $memory
        foreach ($case in @(@('first tick', $null), @('zero time', $same), @('time going backwards', $later))) {
            $v = ConvertTo-PcMonitorView $case[1] $after
            $what = $case[0]
            Assert-Equal $null $v.Seconds "$what seconds"
            Assert-Equal $null $v.Cpu "$what cpu"
            Assert-Equal $null $v.Processes "$what processes"
            Assert-Equal 60 $v.Memory.Percent "$what memory still shown"
            $n = @($v.Network)[0]
            Assert-True ($n.Name -eq 'Net A' -and $null -eq $n.ReceivedBytesPerSec -and $null -eq $n.SentBytesPerSec) "$what adapter listed without rates"
            $d = @($v.Disks)[0]
            Assert-True ($d.Number -eq 1 -and $d.Letters -eq 'E:' -and $null -eq $d.ReadBytesPerSec -and $null -eq $d.ActivePercent) "$what disk listed without rates"
            $g = @($v.Gpu)[0]
            Assert-Equal 'Card||3d:|copy:|100|1000' ('{0}|{1}|{2}|{3}|{4}' -f $g.Name, $g.Percent, ((@($g.Engines) | ForEach-Object { '{0}:{1}' -f $_.Type, $_.Percent }) -join '|'), $g.DedicatedUsedBytes, $g.DedicatedTotalBytes) "$what GPU memory shown, use not"
        }
        $empty = ConvertTo-PcMonitorView $null $null
        Assert-True (@($empty.PSObject.Properties | Where-Object { $null -ne $_.Value }).Count -eq 0) 'no sample at all: every part $null'
    }

    Test-Case 'monitor: adapters, disks and processes that appear or disappear between samples' {
        $before = New-MnSample 0 @(New-MnCore 0 0 0) -Processors 1 -Network @((New-MnAdapter 'A' 0 0), (New-MnAdapter 'Gone' 0 0)) `
            -Disks @((New-MnDisk '0 C:' 0 0 0), (New-MnDisk '9 Z:' 0 0 0)) `
            -Processes @((New-MnProcess 10 1e6), (New-MnProcess 11 0), (New-MnProcess 12 9e6 'old.exe' 0 1000))
        $after = New-MnSample 1 @(New-MnCore 0 1e7 0) -Processors 1 -Network @((New-MnAdapter 'A' 100 100), (New-MnAdapter 'New' 5000 5000)) `
            -Disks @((New-MnDisk '0 C:' 100 0 0), (New-MnDisk '1 D:' 9 9 9)) `
            -Processes @((New-MnProcess 10 2e6), (New-MnProcess 13 3e6 'started.exe'), (New-MnProcess 12 1e6 'reused.exe' 0 2000))
        $v = ConvertTo-PcMonitorView $before $after
        Assert-Equal 'Net A|Net New' (Get-MnNames $v.Network) 'only adapters there now'
        Assert-True ($null -eq @($v.Network)[1].ReceivedBytesPerSec) 'a new adapter has no rate yet'
        Assert-Equal '0 C:|1 D:' ((@($v.Disks) | ForEach-Object Id) -join '|') 'only disks there now'
        Assert-True ($null -eq @($v.Disks)[1].ReadBytesPerSec -and 100 -eq @($v.Disks)[0].ReadBytesPerSec) 'a new disk has no rate yet'
        # A process that started in between counts all its time; a PID taken by a new process too
        Assert-Equal 'started.exe:30|p10.exe:10|reused.exe:10' ((@($v.Processes) | ForEach-Object { '{0}:{1}' -f $_.Name, $_.CpuPercent }) -join '|') 'processes'
        Assert-True (-not (@($v.Processes) | Where-Object Pid -eq 11)) 'an ended process is not listed'
    }

    Test-Case 'monitor: a part that could not be read stays $null and the rest still shows; logged once' {
        $before = New-MnSample 0 @(New-MnCore 0 0 0) @(New-MnProcess 9 0) -Network @(New-MnAdapter 'A' 0 0)
        $after = New-MnSample 2 @(New-MnCore 0 1e7 0) @(New-MnProcess 9 1e6) -Network @(New-MnAdapter 'A' 10 10)
        $after.Cpu = $null; $after.Memory = $null; $after.Disks = $null; $after.Gpu = $null; $after.System = $null
        $v = ConvertTo-PcMonitorView $before $after
        Assert-True ($null -eq $v.Cpu -and $null -eq $v.Memory -and $null -eq $v.Disks -and $null -eq $v.Gpu -and $null -eq $v.System) 'missing parts are $null'
        Assert-Equal 'Net A' (Get-MnNames $v.Network) 'network still shown'
        # Without processor times, a program's share is of wall time times the processors (2)
        Assert-Equal 2.5 @($v.Processes)[0].CpuPercent 'processes still shown'
        # Different numbers of processors can't be compared one to one
        $after.Cpu = [pscustomobject]@{ Cores = [PitCrew.MonitorCore[]]@((New-MnCore 0 1 0), (New-MnCore 0 1 0)) }
        Assert-Equal $null (ConvertTo-PcMonitorView $before $after).Cpu 'core count changed'
        # Data of the wrong kind fails that part alone, and the log says so once
        $script:MnLog.Clear(); $script:PcMonitorLogged = @{}
        $after.Cpu = [pscustomobject]@{ Cores = 'not cores' }
        $after.Processes = 'not processes'
        $v = ConvertTo-PcMonitorView $before $after
        $v = ConvertTo-PcMonitorView $before $after
        Assert-True ($null -eq $v.Cpu -and $null -eq $v.Processes) 'bad parts are $null'
        Assert-Equal 'Net A' (Get-MnNames $v.Network) 'the rest still shows'
        Assert-Equal 2 $script:MnLog.Count "one line per failing part, not one per tick: $($script:MnLog -join '; ')"
        Assert-True (($script:MnLog -join "`n") -match 'Warn Monitor: cpu view not read') 'the part is named'
    }

    Test-Case 'monitor: the busiest programs come first, eight at most, without Idle and System' {
        $cores = { param($t) @((New-MnCore 0 $t 0), (New-MnCore 0 $t 0)) }
        $old = @(New-MnProcess 0 0 'Idle'; New-MnProcess 4 0 'System') + @(foreach ($i in 1..11) { New-MnProcess (100 + $i) 0 "app$i.exe" (10 * $i) })
        # Two processors for 1 s: 2e7 of processor time. Idle and System are busiest and left out;
        # app1..app3 tie at 5% and go by memory, app9..app11 tie at 0% with app4..8 and go by memory too.
        $new = @(New-MnProcess 0 9e6 'Idle'; New-MnProcess 4 9e6 'System') + @(foreach ($i in 1..11) {
                $cpu = if ($i -le 3) { 1e6 } elseif ($i -eq 4) { 3e6 } elseif ($i -eq 5) { 1234567 } else { 0 }
                New-MnProcess (100 + $i) $cpu "app$i.exe" (10 * $i)
            })
        $v = ConvertTo-PcMonitorView (New-MnSample 0 (& $cores 0) $old) (New-MnSample 1 (& $cores 1e7) $new)
        Assert-Equal 'app4.exe:15|app5.exe:6.2|app3.exe:5|app2.exe:5|app1.exe:5|app11.exe:0|app10.exe:0|app9.exe:0' (
            (@($v.Processes) | ForEach-Object { '{0}:{1}' -f $_.Name, $_.CpuPercent.ToString([Globalization.CultureInfo]::InvariantCulture) }) -join '|') 'order, one decimal, eight'
        Assert-Equal 'Name|Pid|CpuPercent|MemoryBytes|PrivateBytes' (@($v.Processes)[0].PSObject.Properties.Name -join '|') 'process shape'
        Assert-Equal '104|40|80' ('{0}|{1}|{2}' -f @($v.Processes)[0].Pid, @($v.Processes)[0].MemoryBytes, @($v.Processes)[0].PrivateBytes) 'pid and memory'
        $ties = [PitCrew.MonitorMath]::TopProcesses(@(New-MnProcess 7 0; New-MnProcess 5 0), @(New-MnProcess 7 0; New-MnProcess 5 0), 1, 8)
        Assert-Equal '5|7' ((@($ties) | ForEach-Object Pid) -join '|') 'a full tie goes by PID'
    }

    Test-Case 'monitor: GPU use is per card: programs summed per engine, then the busiest engine of each type' {
        $types = @('3D', 'Copy', 'Copy', 'VideoDecode', 'Video Encode', 'Security', 'Compute_0')
        $before = New-MnGpu @((New-MnCard 'A' 'Card A' $types 300 3000), (New-MnCard 'B' 'Card B' @('3D'))) @(
            New-MnEngine 10 'A' 'phys_0_eng_0' '3D' 1000
            New-MnEngine 11 'A' 'phys_0_eng_0' '3D' 0
            New-MnEngine 10 'A' 'phys_0_eng_1' 'Copy' 0
            New-MnEngine 12 'A' 'phys_0_eng_2' 'Copy' 0
            New-MnEngine 14 'A' 'phys_0_eng_5' 'Security' 0
            New-MnEngine 15 'A' 'phys_0_eng_6' 'Compute_0' 5e6
            New-MnEngine 10 'B' 'phys_0_eng_0' '3D' 0)
        # 2 s = 2e7 of time per engine
        $after = New-MnGpu @((New-MnCard 'A' 'Card A' $types 300 3000), (New-MnCard 'B' 'Card B' @('3D'))) @(
            New-MnEngine 10 'A' 'phys_0_eng_0' '3D' (1000 + 2e6)
            New-MnEngine 11 'A' 'phys_0_eng_0' '3D' 4e6
            New-MnEngine 10 'A' 'phys_0_eng_1' 'Copy' 2e6
            New-MnEngine 12 'A' 'phys_0_eng_2' 'Copy' 8e6
            New-MnEngine 13 'A' 'phys_0_eng_3' 'VideoDecode' 1e6
            New-MnEngine 14 'A' 'phys_0_eng_5' 'Security' 9e6
            New-MnEngine 15 'A' 'phys_0_eng_6' 'Compute_0' 1e6
            New-MnEngine 10 'B' 'phys_0_eng_0' '3D' 3e7)
        $v = ConvertTo-PcMonitorView (New-MnSample 0 -Gpu $before) (New-MnSample 2 -Gpu $after)
        $a = @($v.Gpu)[0]; $b = @($v.Gpu)[1]
        # 3D: 2e6 + 4e6 from two programs = 30%; Copy: the busier of two engines, 40% (not 50);
        # decode: a new program's whole time, 5%; encode: idle; compute: went backwards, 0;
        # Security isn't listed but is the busiest engine (45%)
        Assert-Equal '3d:30|copy:40|videoDecode:5|videoEncode:0|compute:0' ((@($a.Engines) | ForEach-Object { '{0}:{1}' -f $_.Type, $_.Percent }) -join '|') 'engines of card A'
        Assert-Equal 'A|Card A|45|300|3000|5' ('{0}|{1}|{2}|{3}|{4}|{5}' -f $a.Id, $a.Name, $a.Percent, $a.DedicatedUsedBytes, $a.DedicatedTotalBytes, $a.SharedUsedBytes) 'card A'
        Assert-Equal 'Card B|100|3d:100|' ('{0}|{1}|{2}|{3}' -f $b.Name, $b.Percent, ((@($b.Engines) | ForEach-Object { '{0}:{1}' -f $_.Type, $_.Percent }) -join '|'), $b.DedicatedTotalBytes) 'two cards are never added together; no total when unknown'
        Assert-Equal 'Id|Name|Percent|Engines|DedicatedUsedBytes|SharedUsedBytes|DedicatedTotalBytes|SharedTotalBytes|TemperatureC' ($a.PSObject.Properties.Name -join '|') 'GPU shape'
    }

    Test-Case 'monitor: cards are the ones DXGI names; software adapters alone (a virtual machine) are no GPU' {
        $engines = New-Object 'System.Collections.Generic.List[PitCrew.MonitorGpuEngine]'
        $engines.Add((New-MnEngine 5 'S' 'phys_0_eng_0' '3D' 100))
        $types = New-Object 'System.Collections.Generic.List[PitCrew.MonitorGpuEngineType]'
        $types.Add([PitCrew.MonitorGpuEngineType]@{ Adapter = 'S'; Type = '3D' })
        $reading = [PitCrew.MonitorGpuReading]@{ Engines = $engines; Types = $types }
        $memory = New-Object 'System.Collections.Generic.List[PitCrew.MonitorGpuMemory]'
        $memory.Add([PitCrew.MonitorGpuMemory]@{ Adapter = 'S'; DedicatedBytes = 0; SharedBytes = 10 })
        # Stands in for the counter query: the same two reads, from the lists above
        $query = New-Object psobject
        $query | Add-Member -MemberType ScriptMethod -Name ReadGpuEngines -Value { $reading }.GetNewClosure()
        $query | Add-Member -MemberType ScriptMethod -Name ReadGpuMemory -Value { $memory }.GetNewClosure()
        $software = [PitCrew.MonitorGpuAdapter]@{ Id = 'S'; Name = 'Microsoft Basic Render Driver'; Software = $true; SharedBytes = 100 }
        $hardware = [PitCrew.MonitorGpuAdapter]@{ Id = 'H'; Name = 'Card'; VendorId = 0x10DE; DedicatedBytes = 1000 }
        $script:PcMonitor = New-PcMonitorState
        $gpu = Get-PcGpuSample @{ Query = $query; Adapters = @($software) }
        Assert-Equal 0 @($gpu.Adapters).Count 'the software adapter is left out'
        Assert-Equal $null (ConvertTo-PcMonitorView $null (New-MnSample 1 -Gpu $gpu)).Gpu 'no card: Gpu is $null, not an empty list'
        $gpu = Get-PcGpuSample @{ Query = $query; Adapters = @($software, $hardware) }
        Assert-Equal 'H|Card|1000|0|' ('{0}|{1}|{2}|{3}|{4}' -f $gpu.Adapters[0].Id, $gpu.Adapters[0].Name, $gpu.Adapters[0].DedicatedTotalBytes, $gpu.Adapters[0].DedicatedUsedBytes, ($gpu.Adapters[0].EngineTypes -join ',')) 'only the hardware card, even without counters of its own yet'
        $gpu = Get-PcGpuSample @{ Query = $query; Adapters = $null }
        Assert-Equal 'S||3D|10' ('{0}|{1}|{2}|{3}' -f $gpu.Adapters[0].Id, $gpu.Adapters[0].Name, ($gpu.Adapters[0].EngineTypes -join ','), $gpu.Adapters[0].SharedUsedBytes) 'without DXGI, every adapter the counters list, unnamed'
        Assert-Equal 1 @($gpu.Engines).Count 'programs using the engines'
    }

    Test-Case 'monitor: engine names of any vendor map to a few kinds, each with a text' {
        $names = [ordered]@{ '3D' = '3d'; 'Copy' = 'copy'; 'VideoDecode' = 'videoDecode'; 'Video Decode' = 'videoDecode'; 'VideoEncode' = 'videoEncode'
            'Video_Encode' = 'videoEncode'; 'Compute_0' = 'compute'; 'Compute 1' = 'compute'; 'Cuda' = 'compute'; 'Security' = 'other'; 'VR' = 'other'
            'OFA_0' = 'other'; 'LegacyOverlay' = 'other'; 'High Priority 3D' = 'other'; '' = 'other' }
        foreach ($k in $names.Keys) { Assert-Equal $names[$k] ([PitCrew.MonitorMath]::EngineTypeId($k)) "engine '$k'" }
        foreach ($t in $script:PcMonitorEngineOrder) {
            $label = Get-PcMonitorEngineLabel $t
            Assert-True ($label -and $label -ne "monitor.engine.$t") "text for $t"
        }
        Assert-Equal 'other' (Get-PcMonitorEngineLabel 'other') 'an unknown kind is shown as it is'
    }

    Test-Case 'monitor: a temperature goes to the card of the same name, while it is fresh' {
        $cards = @((New-MnCard 'A' 'NVIDIA GeForce RTX 3060' @('3D')), (New-MnCard 'B' 'Other' @('3D')))
        $fresh = [pscustomobject]@{ Name = 'NVIDIA GeForce RTX 3060'; Celsius = 55; ReadAt = 95 }
        $v = ConvertTo-PcMonitorView $null (New-MnSample 100 -Gpu (New-MnGpu $cards @() @($fresh)))
        Assert-Equal '55|' ('{0}|{1}' -f @($v.Gpu)[0].TemperatureC, @($v.Gpu)[1].TemperatureC) 'matched by name'
        $old = [pscustomobject]@{ Name = 'NVIDIA GeForce RTX 3060'; Celsius = 55; ReadAt = 100 - $script:PcMonitorTempMaxAge - 1 }
        Assert-Equal $null @((ConvertTo-PcMonitorView $null (New-MnSample 100 -Gpu (New-MnGpu $cards @() @($old)))).Gpu)[0].TemperatureC 'too old'
        $twins = @((New-MnCard 'A' 'Same' @('3D')), (New-MnCard 'B' 'Same' @('3D')))
        $v = ConvertTo-PcMonitorView $null (New-MnSample 100 -Gpu (New-MnGpu $twins @() @([pscustomobject]@{ Name = 'Same'; Celsius = 40; ReadAt = 100 })))
        Assert-True ($null -eq @($v.Gpu)[0].TemperatureC -and $null -eq @($v.Gpu)[1].TemperatureC) 'two cards of one name: neither'
    }

    Test-Case "monitor: nvidia-smi's answer is read the same in any language" {
        $saved = [Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('pt-BR')
            $r = @(ConvertFrom-PcNvidiaSmiOutput "NVIDIA GeForce RTX 3060, 45`r`nTesla T4, [N/A]`r`nOdd, name, 61`r`n`r`nnot a line`r`nHot, 900")
            Assert-Equal 'NVIDIA GeForce RTX 3060:45|Odd, name:61' (($r | ForEach-Object { '{0}:{1}' -f $_.Name, $_.Celsius }) -join '|') 'readings'
            Assert-True ($r[0].Celsius -is [int]) 'a number'
        } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $saved }
        Assert-Equal 0 @(ConvertFrom-PcNvidiaSmiOutput '').Count 'nothing'
    }

    Test-Case 'monitor: nvidia-smi is only looked for in System32 and in NVIDIA Corporation\NVSMI' {
        Assert-Equal 2 @($script:PcMonitorNvidiaFolders).Count 'two folders'
        Assert-Equal ([Environment]::GetFolderPath('System')) $script:PcMonitorNvidiaFolders[0] 'System32, from the known folder'
        Assert-Equal ([Environment]::GetFolderPath('ProgramFiles') + '\NVIDIA Corporation\NVSMI') $script:PcMonitorNvidiaFolders[1] 'NVSMI under Program Files, from the known folder'
        $copy = Join-Path $script:MnDir 'nvidia-smi.exe'
        [IO.File]::WriteAllBytes($copy, [byte[]](1..64))
        Assert-Equal $false (Test-PcNvidiaSmiPlace $copy) 'a copy in another folder'
        Assert-Equal $false (Test-PcNvidiaSmiTrusted $copy) 'refused before its signature is read'
        Assert-Equal $null (Find-PcNvidiaSmi -Candidates $copy) 'not found there'
        Assert-Equal $false (Test-PcNvidiaSmiPlace (Join-Path ([Environment]::GetFolderPath('System')) 'cmd.exe')) 'another exe in System32'
        Assert-Equal $false (Test-PcNvidiaSmiPlace (Join-Path ([Environment]::GetFolderPath('System')) '..\nvidia-smi.exe')) 'a path that leaves the folder'
        $script:PcMonitorNvidiaFolders = @($script:MnDir)
        try {
            Assert-Equal $true (Test-PcNvidiaSmiPlace ($copy.ToUpperInvariant())) 'the exact file, in any case'
            Assert-Equal $true (Test-PcNvidiaSmiPlace (Join-Path $script:MnDir 'sub\..\nvidia-smi.exe')) 'the same file by another spelling'
            Assert-Equal $false (Test-PcNvidiaSmiPlace (Join-Path $script:MnDir 'sub\nvidia-smi.exe')) 'a subfolder'
            Assert-Equal $false (Test-PcNvidiaSmiPlace (Join-Path $script:MnDir 'other.exe')) 'another name'
            Remove-Item -LiteralPath $copy
            Assert-Equal $false (Test-PcNvidiaSmiPlace $copy) 'the right place, but no file there'
        } finally { $script:PcMonitorNvidiaFolders = $script:MnSavedFolders }
        $code = [IO.File]::ReadAllText((Join-Path $root 'src\Modules\Monitor.ps1'))
        Assert-True ($code -notmatch '\$env:' -and $code -notmatch 'Get-Command') 'never from environment variables or PATH'
    }

    Test-Case 'monitor: the signature rule: valid, and NVIDIA the signer, or the exe''s own signature behind a catalog' {
        $nvidia = 'CN=NVIDIA Corporation, OU=1004yx4, O=NVIDIA Corporation, L=Santa Clara, S=California, C=US'
        $whql = 'CN=Microsoft Windows Hardware Compatibility Publisher, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'
        $microsoft = 'CN=Microsoft Windows, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'
        $f = { param($Status, $Type, $Signer, $EmbeddedValid, $Embedded) [pscustomobject]@{ Status = $Status; SignatureType = $Type; SignerSubject = $Signer; EmbeddedValid = $EmbeddedValid; EmbeddedSubject = $Embedded } }
        $cases = @(
            ,@($true, 'NVIDIA signer', (& $f 'Valid' 'Authenticode' $nvidia $false $null))
            ,@($true, 'driver catalog, NVIDIA inside', (& $f 'Valid' 'Catalog' $whql $true $nvidia))
            ,@($false, 'driver catalog, Microsoft inside', (& $f 'Valid' 'Catalog' $whql $true $microsoft))
            ,@($false, 'driver catalog, nothing inside', (& $f 'Valid' 'Catalog' $whql $false $null))
            ,@($false, "driver catalog, NVIDIA inside that doesn't verify", (& $f 'Valid' 'Catalog' $whql $false $nvidia))
            ,@($false, 'not a catalog, NVIDIA inside', (& $f 'Valid' 'Authenticode' $microsoft $true $nvidia))
            ,@($false, 'NVIDIA but changed', (& $f 'HashMismatch' 'Authenticode' $nvidia $false $null))
            ,@($false, 'NVIDIA catalog but changed', (& $f 'HashMismatch' 'Catalog' $whql $true $nvidia))
            ,@($false, 'not signed', (& $f 'NotSigned' 'None' $null $false $null))
            ,@($false, 'no facts', $null)
        )
        foreach ($c in $cases) { Assert-Equal $c[0] (Test-PcNvidiaSignatureFacts $c[2]) $c[1] }
        foreach ($s in 'CN=X, O=NVIDIA Corporation Fake, C=US', 'CN=NVIDIA Corporation, OU=NVIDIA Corporation, O=Evil, C=US', 'CN=NVIDIA Corporation, C=US',
            'O="NVIDIA Corporation, Inc", C=US', 'O=nvidia corporation', 'O=NVIDIA Corporation2', 'O=XNVIDIA Corporation', '', 'not a name') {
            Assert-Equal $false (Test-PcNvidiaSubject $s) "subject '$s'"
            Assert-Equal $false (Test-PcNvidiaSignatureFacts (& $f 'Valid' 'Catalog' $whql $true $s)) "embedded subject '$s'"
            Assert-Equal $false (Test-PcNvidiaSignatureFacts (& $f 'Valid' 'Authenticode' $s $false $null)) "signer '$s'"
        }
        Assert-Equal $true (Test-PcNvidiaSubject 'C=US, O=NVIDIA Corporation, CN=Anything') 'the field anywhere in the name'
    }

    Test-Case "monitor: Windows' own signed exes and an unsigned file, named nvidia-smi, are refused and never run" {
        $script:MnRuns.Clear()
        $system = [Environment]::GetFolderPath('System')
        # notepad: Windows catalog, no signature of its own; curl: Windows catalog and its own Microsoft signature
        $sources = @(@('notepad', (Join-Path $system 'notepad.exe')), @('curl', (Join-Path $system 'curl.exe')), @('unsigned', $null))
        foreach ($s in $sources) {
            if ($s[1] -and -not (Test-Path -LiteralPath $s[1])) { Write-Host "        skip: no $($s[1])" -ForegroundColor DarkGray; continue }
            $dir = Join-Path $script:MnDir $s[0]
            [void][IO.Directory]::CreateDirectory($dir)
            $exe = Join-Path $dir 'nvidia-smi.exe'
            if ($s[1]) { Copy-Item -LiteralPath $s[1] -Destination $exe } else { [IO.File]::WriteAllBytes($exe, [byte[]](77, 90) + [byte[]](1..200)) }
            $facts = Get-PcSignatureFacts $exe
            if ($s[0] -eq 'unsigned') { Assert-True ($facts.Status -ne 'Valid') 'the unsigned file is not Valid' }
            else {
                Assert-Equal 'Valid|Catalog' ('{0}|{1}' -f $facts.Status, $facts.SignatureType) "$($s[0]) copy is still valid through the catalog"
                Assert-True ($facts.SignerSubject -match 'O=Microsoft Corporation') "$($s[0]) signer is Microsoft"
            }
            # How Windows signs these differs between versions; the rule itself is covered by the
            # table of hand-made facts above, so this is only shown
            if ($s[0] -ne 'unsigned') { Write-Host "        info: $($s[0]) copy: $($facts.Status) $($facts.SignatureType), own signature valid: $($facts.EmbeddedValid) $($facts.EmbeddedSubject)" -ForegroundColor DarkGray }
            # Even in an allowed folder the signature refuses it
            $script:PcMonitorNvidiaFolders = @($dir)
            try {
                Assert-Equal $true (Test-PcNvidiaSmiPlace $exe) "$($s[0]) passes the folder rule here"
                Assert-Equal $false (Test-PcNvidiaSmiTrusted $exe) "$($s[0]) refused"
                Assert-Equal $null (Find-PcNvidiaSmi) "$($s[0]) not found"
            } finally { $script:PcMonitorNvidiaFolders = $script:MnSavedFolders }
        }
        Assert-Equal 0 $script:MnRuns.Count 'nothing was run'
        # Without a trusted path the step never starts anything
        $script:PcMonitor = New-PcMonitorState
        Step-PcGpuTemperature -Now 1000
        Assert-Equal 0 $script:MnRuns.Count 'no path, no run'
        $real = Join-Path $system 'nvidia-smi.exe'
        if (Test-Path -LiteralPath $real) { Write-Host "        info: this PC's $real is trusted: $(Test-PcNvidiaSmiTrusted $real)" -ForegroundColor DarkGray }
    }

    Test-Case 'monitor: nvidia-smi runs at most every 10 s, is read on a later tick, and a stuck or changed one is dropped' {
        $exe = Join-Path $script:MnDir 'stand-in.exe'
        [IO.File]::WriteAllBytes($exe, [byte[]](1..16))
        $script:PcMonitor = New-PcMonitorState
        $t = $script:PcMonitor.Temp
        $t.Path = $exe; $t.Stamp = Get-PcFileStamp $exe
        $script:MnRuns.Clear(); $script:MnLog.Clear(); $script:PcMonitorLogged = @{}
        $run = New-MnRun $false
        $script:MnNextRun = $run
        Step-PcGpuTemperature -Now 100
        Assert-Equal 1 $script:MnRuns.Count 'started on the first tick'
        Assert-Equal $exe $script:MnRuns[0] 'the checked path'
        Step-PcGpuTemperature -Now 102
        Assert-Equal 1 $script:MnRuns.Count 'still running: not started again'
        $run.IsDone = $true; $run.Output = "NVIDIA GeForce RTX 3060, 47`r`n"
        Step-PcGpuTemperature -Now 104
        Assert-Equal 'NVIDIA GeForce RTX 3060|47|104' ('{0}|{1}|{2}' -f $t.Readings[0].Name, $t.Readings[0].Celsius, $t.Readings[0].ReadAt) 'read on a later tick, with its time'
        Assert-True ($null -eq $t.Run -and $run.Disposed -eq 1) 'the finished run is let go'
        foreach ($now in 106, 108, 109.9) { Step-PcGpuTemperature -Now $now }
        Assert-Equal 1 $script:MnRuns.Count 'not again within 10 s of the last start'
        # Stuck: its own timer kills it after 3 s; if that failed, the tick drops it a second later
        $stuck = New-MnRun $false
        $script:MnNextRun = $stuck
        Step-PcGpuTemperature -Now 110
        Assert-Equal 2 $script:MnRuns.Count 'again after 10 s'
        Step-PcGpuTemperature -Now 113
        Assert-Equal 0 $stuck.Disposed 'not dropped before the timeout'
        Step-PcGpuTemperature -Now 114.5
        Assert-True ($null -eq $t.Run -and $stuck.Disposed -eq 1) 'a stuck run is dropped'
        Assert-Equal 47 $t.Readings[0].Celsius 'the last reading is kept, and ages out in the view'
        # Timed out or failed: no new reading, one log line for both
        $script:MnNextRun = New-MnRun $true '' -1 $true
        Step-PcGpuTemperature -Now 120
        Step-PcGpuTemperature -Now 122
        $script:MnNextRun = New-MnRun $true 'garbage' 0
        Step-PcGpuTemperature -Now 130
        Step-PcGpuTemperature -Now 132
        Assert-Equal 104 $t.Readings[0].ReadAt 'no reading from a run that failed'
        Assert-Equal 1 @($script:MnLog | Where-Object { $_ -like '*temperature*' }).Count "logged once: $($script:MnLog -join '; ')"
        # Replaced since it was checked: never run again
        [IO.File]::WriteAllBytes($exe, [byte[]](1..32))
        $count = $script:MnRuns.Count
        Step-PcGpuTemperature -Now 200
        Assert-True ($script:MnRuns.Count -eq $count -and $null -eq $t.Path -and @($t.Readings).Count -eq 0) 'a changed file is not run'
        # A runner that can't start ends the temperature until the next Start
        $t.Path = $exe; $t.Stamp = Get-PcFileStamp $exe; $t.LastStart = $null
        $script:MnNextRun = 'throw'
        Step-PcGpuTemperature -Now 300
        Assert-Equal $null $t.Path 'dropped after a failed start'
    }

    Test-Case 'monitor: Start and Stop can be called twice, in any order, and Stop frees everything' {
        $script:MnNextRun = $null
        Stop-PcMonitor
        Assert-Equal $false $script:PcMonitor.Started 'Stop without Start'
        Start-PcMonitor
        $first = $script:PcMonitor.Query
        Start-PcMonitor
        Assert-True ($script:PcMonitor.Started -and [object]::ReferenceEquals($first, $script:PcMonitor.Query)) 'a second Start keeps the same query'
        $run = New-MnRun $false
        $script:PcMonitor.Temp.Run = $run
        Stop-PcMonitor
        Assert-True (-not $script:PcMonitor.Started -and $null -eq $script:PcMonitor.Query -and $null -eq $script:PcMonitor.Temp.Run) 'stopped'
        Assert-Equal 1 $run.Disposed 'a running nvidia-smi is stopped'
        if ($first) {
            $threw = $false
            try { $first.Collect() } catch { $threw = $true }
            Assert-True $threw 'the counter query is closed'
        }
        Stop-PcMonitor
        Assert-Equal $false $script:PcMonitor.Started 'Stop twice'
        # Sampling without Start still reads what needs no counter query
        $s = Get-PcMonitorSample
        Assert-True ($s.Cpu -and $s.Memory -and $null -eq $s.Gpu -and $null -eq $s.Disks) 'without Start: no GPU or disks, the rest read'
    }

    Test-Case 'monitor: a real sample on this PC, in the documented shape, quickly' {
        $script:MnLog.Clear()
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Start-PcMonitor
        $start = $sw.Elapsed.TotalMilliseconds
        $real = $script:PcMonitor.Temp.Path
        if ($real) { Set-Item -LiteralPath 'function:script:Start-PcNvidiaSmiRun' $script:MnSaved['Start-PcNvidiaSmiRun'] }
        try {
            $times = New-Object System.Collections.Generic.List[string]
            $prev = $null; $v = $null
            for ($i = 0; $i -lt 5; $i++) {
                $sw.Restart(); $s = Get-PcMonitorSample; $ts = $sw.Elapsed.TotalMilliseconds
                $sw.Restart(); $v = ConvertTo-PcMonitorView $prev $s; $tv = $sw.Elapsed.TotalMilliseconds
                $times.Add(('{0:N0}+{1:N0}' -f $ts, $tv))
                $prev = $s
                if ($i -lt 4) { Start-Sleep -Milliseconds 400 }
            }
            $cpus = [PitCrew.MonitorNative]::ProcessorCount()
            Assert-True ($v.Seconds -gt 0.3 -and $v.Seconds -lt 3) "seconds $($v.Seconds)"
            Assert-Equal $cpus $v.Cpu.Count 'one value per logical processor'
            Assert-True ($v.Cpu.Percent -ge 0 -and $v.Cpu.Percent -le 100 -and @($v.Cpu.Cores | Where-Object { $_ -lt 0 -or $_ -gt 100 }).Count -eq 0) 'cpu within 0-100'
            Assert-True ($v.Memory.TotalBytes -gt 512MB -and $v.Memory.Percent -ge 0 -and $v.Memory.Percent -le 100 -and $v.Memory.CommitLimitBytes -ge $v.Memory.TotalBytes / 2) 'memory'
            Assert-True ($v.System.Processes -gt 10 -and $v.System.Threads -gt $v.System.Processes -and $v.System.UptimeSeconds -gt 0) 'system'
            $p = @($v.Processes)
            Assert-True ($p.Count -ge 1 -and $p.Count -le 8) "top processes ($($p.Count))"
            Assert-True (-not ($p | Where-Object { $_.Pid -eq 0 -or $_.Pid -eq 4 -or -not $_.Name })) 'named, without Idle and System'
            for ($i = 1; $i -lt $p.Count; $i++) { Assert-True ($p[$i - 1].CpuPercent -ge $p[$i].CpuPercent) 'busiest first' }
            Assert-True ($v.Network -is [array]) 'network is a list, even empty'
            foreach ($n in @($v.Network)) { Assert-True ($n.Name -and $n.ReceivedBytesPerSec -ge 0 -and $n.SentBytesPerSec -ge 0 -and @('ethernet', 'wifi', 'cellular', 'other') -contains $n.Kind) "adapter $($n.Name)" }
            foreach ($d in @($v.Disks)) { Assert-True ($d.Id -ne '_Total' -and $d.ActivePercent -ge 0 -and $d.ActivePercent -le 100 -and $d.ReadBytesPerSec -ge 0) "disk $($d.Id)" }
            foreach ($g in @($v.Gpu)) {
                Assert-True ($g.Percent -ge 0 -and $g.Percent -le 100 -and $g.DedicatedUsedBytes -ge 0) "card $($g.Name)"
                foreach ($e in @($g.Engines)) { Assert-True ($script:PcMonitorEngineOrder -contains $e.Type -and $e.Percent -ge 0 -and $e.Percent -le 100) "engine $($e.Type)" }
            }
            # The per-core times add up to what the dashboard reads for the whole processor
            $c0 = [PitCrew.MonitorNative]::ReadCores(); $t0 = Get-PcCpuTimes
            Start-Sleep -Milliseconds 300
            $c1 = [PitCrew.MonitorNative]::ReadCores(); $t1 = Get-PcCpuTimes
            $sum = 0.0
            for ($i = 0; $i -lt $c1.Count; $i++) { $sum += ($c1[$i].Kernel - $c0[$i].Kernel) + ($c1[$i].User - $c0[$i].User) }
            $whole = ($t1.Kernel - $t0.Kernel) + ($t1.User - $t0.User)
            Assert-True ([Math]::Abs($sum - $whole) -le 0.05 * $whole + 2e5) "per-core total $sum vs GetSystemTimes $whole"
            # nvidia-smi answers on a later tick
            $temperature = $null
            if ($real) {
                for ($i = 0; $i -lt 10 -and $null -eq $temperature; $i++) {
                    Start-Sleep -Milliseconds 300
                    $s = Get-PcMonitorSample
                    $temperature = @(@((ConvertTo-PcMonitorView $prev $s).Gpu) | Where-Object { $null -ne $_.TemperatureC } | ForEach-Object TemperatureC)[0]
                }
            }
            $gpuText = if ($v.Gpu) { (@($v.Gpu) | ForEach-Object { '{0} {1}%' -f $_.Name, $_.Percent }) -join ', ' } else { 'none' }
            Write-Host ("        info: start {0:N0} ms; sample+view ms per tick {1}; {2} logical processors; GPU {3}; temperature {4}; adapters {5}; disks {6}" -f $start, ($times -join ' '),
                $v.Cpu.Count, $gpuText, $(if ($null -ne $temperature) { "$temperature C" } else { 'none' }), ((@($v.Network) | ForEach-Object Name) -join ', '), ((@($v.Disks) | ForEach-Object Id) -join ', ')) -ForegroundColor DarkGray
            Assert-Equal 0 @($script:MnLog | Where-Object { $_ -notmatch 'temperature|gpu|disks' }).Count "nothing else failed: $($script:MnLog -join '; ')"
        } finally {
            Stop-PcMonitor
            Set-Item -LiteralPath 'function:script:Start-PcNvidiaSmiRun' $script:MnFakeRunner
        }
    }

    Test-Case 'monitor: the module only reads, and nvidia-smi starts in one place with fixed arguments' {
        $code = [IO.File]::ReadAllText((Join-Path $root 'src\Modules\Monitor.ps1'))
        foreach ($w in 'Set-ItemProperty', 'New-ItemProperty', 'Remove-Item', 'New-Item', 'Set-Content', 'Out-File', 'WriteAll', 'Invoke-WebRequest', 'WebClient', 'HttpClient', 'Start-Process', 'Invoke-Expression') {
            Assert-True ($code -notmatch [regex]::Escape($w)) "no $w"
        }
        Assert-Equal 1 ([regex]::Matches($code, 'MonitorProcessRun\]::Start\(')).Count 'one place starts a process'
        Assert-Equal '--query-gpu=name,temperature.gpu --format=csv,noheader,nounits' $script:PcMonitorNvidiaArguments 'fixed arguments'
        Assert-Equal 10 $script:PcMonitorTempEvery 'every 10 s at most'
        Assert-Equal 3 $script:PcMonitorTempTimeout 'killed after 3 s'
    }
} finally {
    if (Get-Command Stop-PcMonitor -ErrorAction SilentlyContinue) { Stop-PcMonitor }
    foreach ($name in $script:MnSaved.Keys) { Set-Item -LiteralPath "function:script:$name" $script:MnSaved[$name] }
    $script:PcMonitorNvidiaFolders = $script:MnSavedFolders
    $script:PcMonitorNvidiaVerdicts = $script:MnSavedVerdicts
    $script:PcMonitorLogged = @{}
    $script:MnNextRun = $null
    Remove-Item -LiteralPath $script:MnDir -Recurse -Force -ErrorAction SilentlyContinue
}

Test-Case 'monitor: the real log and nvidia-smi runner are back after the tests' {
    Assert-True ((${function:Write-PcLog}).ToString() -match 'AppendAllText') 'real log'
    Assert-True ((${function:Start-PcNvidiaSmiRun}).ToString() -match 'MonitorProcessRun\]::Start') 'real runner'
}
