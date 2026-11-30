# Live monitor: per-core processor use, memory, graphics card engines and memory, network and disk
# throughput and the busiest programs, read every 2 seconds while the page is on screen. Read only:
# it changes nothing, writes nothing but a log line, never goes online and needs no administrator
# rights; nothing here reads more as administrator (every source below answers a standard user).
#
# How the window uses it (all on the UI thread unless said otherwise):
#   Initialize-PcMonitor               optional, in a background job: compiles the C# helper below and
#                                      has Windows load its counter names, about a second once per
#                                      app run, which would otherwise fall on the first Start.
#   Start-PcMonitor                    when the page comes on screen. Opens the counter query, finds
#                                      the graphics cards and checks nvidia-smi: about 15 ms, 0.2 s
#                                      the first time after Initialize-PcMonitor, 1 s without it.
#                                      Harmless when already started.
#   $s = Get-PcMonitorSample           every 2 s. Cumulative counters plus a timestamp, 10-20 ms.
#   $v = ConvertTo-PcMonitorView $previousSample $s
#                                      pure (no system calls): what the page shows, 3-6 ms.
#                                      $previousSample may be $null (first tick): rates are then $null.
#   Stop-PcMonitor                     when the page leaves or the window closes or is minimized.
#                                      Frees the query, stops a running nvidia-smi. Harmless twice.
# The first two ticks take 0.1-0.25 s more while PowerShell compiles this file's functions.
# None of these throws: a part that can't be read is $null and is logged once per Start. Without
# Start, a sample still has everything but Gpu and Disks.
#
# The view (ConvertTo-PcMonitorView). Percentages are whole numbers clamped to 0-100, rates are
# bytes per second (double, never negative), sizes are bytes (int64). A rate needs two readings,
# so it is $null on the first tick and for an adapter or disk that appeared since the last one.
#   Seconds     [double] time between the samples, or $null
#   Cpu         $null until there are two samples, or
#               { Percent [int] whole processor; Cores [int[]] one per logical processor, in
#                 Windows' order; Count [int] }
#   System      $null or { Processes; Threads; Handles [int]; UptimeSeconds [int64] }
#   Memory      $null or { TotalBytes; UsedBytes; AvailableBytes; CommittedBytes; CommitLimitBytes;
#                 Percent [int] used of total }
#   Gpu         $null (no GPU counters: old driver, VM, not started) or a list, one per graphics card
#               DXGI names (software adapters left out; every adapter PDH lists if DXGI failed):
#               { Id [string, the LUID]; Name [string or $null]; Percent [int or $null] busiest engine;
#                 Engines: list of { Type; Percent [int or $null] } in the order 3d, copy, videoDecode,
#                   videoEncode, compute, only the types this card has (label: Get-PcMonitorEngineLabel);
#                 DedicatedUsedBytes; SharedUsedBytes; DedicatedTotalBytes, SharedTotalBytes [or $null];
#                 TemperatureC [int or $null] (NVIDIA only, see below) }
#   Network     $null or a list (possibly empty), one per hardware adapter that is up:
#               { Id; Name (Windows' own name: "Wi-Fi", "Ethernet"); Description (the hardware);
#                 Kind ('ethernet', 'wifi', 'cellular', 'other'); ReceivedBytesPerSec; SentBytesPerSec;
#                 LinkBitsPerSec [int64 or $null] }
#   Disks       $null or a list, one per physical disk:
#               { Id ('0 C: D:'); Number [int or $null]; Letters ('C: D:'); ReadBytesPerSec;
#                 WriteBytesPerSec; ActivePercent [int or $null] (100 - idle time) }
#   Processes   $null until there are two samples, or up to 8, busiest first:
#               { Name ('chrome.exe'); Pid [int]; CpuPercent [double, one decimal] share of the whole
#                 processor between the two samples; MemoryBytes private working set (Task
#                 Manager's Memory column);
#                 PrivateBytes commit charge }. The Idle process (PID 0) and System (PID 4) are left out.
#
# Sources: per-core times from NtQuerySystemInformation (one call per processor group, so PCs with
# more than 64 logical processors read every group, or the whole part is $null, never a partial
# list); memory from GlobalMemoryStatusEx; processes from NtQuerySystemInformation (all processes,
# no handles opened); network from GetIfTable2, hardware adapters that are up only (no loopback,
# tunnels, filter layers, VPNs, Hyper-V switches or WAN miniports, whose traffic also crosses a
# real adapter); graphics cards from DXGI (names, memory sizes; software adapters left out) and PDH
# "\GPU Engine(*)\Utilization Percentage" and "\GPU Adapter Memory(*)\..."; disks from PDH
# "\PhysicalDisk(*)\..." raw counters, without _Total. PDH counters are added by their English
# names, which work on every Windows language. A GPU engine's use is the sum over the programs using
# it; a type's use is its busiest engine (NVIDIA cards have several Copy engines), so it stays the
# share of time that engine was busy, as Task Manager shows it.
#
# GPU temperature is NVIDIA only, read with nvidia-smi, and only when the exe passes every check:
# it is <System32>\nvidia-smi.exe or <Program Files>\NVIDIA Corporation\NVSMI\nvidia-smi.exe (known
# folders, never PATH or environment variables); Get-AuthenticodeSignature says Valid; and either
# the signer it reports has exactly O=NVIDIA Corporation, or the signature it reports is a catalog
# (current drivers ship nvidia-smi signed by Microsoft's driver catalog) and the exe's own embedded
# signature verifies by itself (WinVerifyTrust, no revocation check, nothing fetched) with exactly
# O=NVIDIA Corporation. The check runs at Start, is kept per path, size and write time, and a file
# that changed after it is not run. nvidia-smi runs hidden with fixed arguments, at most every 10 s,
# is killed after 3 s, and its answer is read on a later tick, so the UI thread never waits for it.

$script:PcMonitorNvidiaFolders = @(
    [Environment]::GetFolderPath('System')
    (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'NVIDIA Corporation\NVSMI')
)
$script:PcMonitorNvidiaArguments = '--query-gpu=name,temperature.gpu --format=csv,noheader,nounits'
# Seconds: between nvidia-smi runs, before one is killed, and before its last answer is too old to show
$script:PcMonitorTempEvery = 10
$script:PcMonitorTempTimeout = 3
$script:PcMonitorTempMaxAge = 30
$script:PcMonitorTopCount = 8
$script:PcMonitorEngineOrder = @('3d', 'copy', 'videoDecode', 'videoEncode', 'compute')
# Trust verdicts for nvidia-smi, by "path|size|write time", kept for the whole app run
$script:PcMonitorNvidiaVerdicts = @{}
$script:PcMonitorLogged = @{}

function New-PcMonitorState {
    @{
        Started  = $false
        Query    = $null
        HasGpu   = $false
        HasDisks = $false
        Adapters = $null
        Temp     = @{ Path = $null; Stamp = $null; Run = $null; StartedAt = $null; LastStart = $null; Readings = @() }
    }
}
$script:PcMonitor = New-PcMonitorState

# --- Native helper -----------------------------------------------------------------------------
# Compiled on first use, not when PitCrew loads: compiling takes about a second, and only people
# who open this page need it. A background runspace that compiles it shares it with the window.

$script:PcMonitorNativeSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace PitCrew {
    // Times in 100 ns since boot; Kernel includes Idle, as in GetSystemTimes
    public class MonitorCore {
        public long Idle { get; set; }
        public long Kernel { get; set; }
        public long User { get; set; }
    }

    public class MonitorProcess {
        public int Pid { get; set; }
        // With the PID, tells a process from a later one that got the same PID
        public long CreateTime { get; set; }
        // User plus kernel time, 100 ns
        public long CpuTime { get; set; }
        public string Name { get; set; }
        public long MemoryBytes { get; set; }
        public long PrivateBytes { get; set; }
    }

    public class MonitorProcessSnapshot {
        public MonitorProcess[] Processes { get; set; }
        public int Threads { get; set; }
        public long Handles { get; set; }
    }

    public class MonitorNetAdapter {
        public string Id { get; set; }
        public string Name { get; set; }
        public string Description { get; set; }
        public string Kind { get; set; }
        public long ReceivedBytes { get; set; }
        public long SentBytes { get; set; }
        // 0 when the adapter doesn't say
        public long LinkBitsPerSec { get; set; }
    }

    public class MonitorGpuAdapter {
        public string Id { get; set; }
        public string Name { get; set; }
        public int VendorId { get; set; }
        public long DedicatedBytes { get; set; }
        public long SharedBytes { get; set; }
        public bool Software { get; set; }
    }

    // One program on one engine: its running time on that engine since it started using it
    public class MonitorGpuEngine {
        public int Pid { get; set; }
        public string Adapter { get; set; }
        public string Engine { get; set; }
        public string Type { get; set; }
        public long RunningTime { get; set; }
    }

    public class MonitorGpuEngineType {
        public string Adapter { get; set; }
        public string Type { get; set; }
    }

    public class MonitorGpuMemory {
        public string Adapter { get; set; }
        public long DedicatedBytes { get; set; }
        public long SharedBytes { get; set; }
    }

    public class MonitorGpuReading {
        public List<MonitorGpuEngine> Engines { get; set; }
        public List<MonitorGpuEngineType> Types { get; set; }
    }

    public class MonitorDisk {
        public string Id { get; set; }
        public long ReadBytes { get; set; }
        public long WriteBytes { get; set; }
        // 100 ns
        public long IdleTime { get; set; }
    }

    public class MonitorCpuLoad {
        public int Percent { get; set; }
        public int[] Cores { get; set; }
        // Processor time of every core together over the interval, 100 ns: the whole that a
        // program's share is taken of
        public double TotalTime { get; set; }
    }

    // The busiest engine of one type on one card; Type "*" is the busiest of all
    public class MonitorEngineLoad {
        public string Adapter { get; set; }
        public string Type { get; set; }
        public int Percent { get; set; }
    }

    public class MonitorTopProcess {
        public string Name { get; set; }
        public int Pid { get; set; }
        public double CpuPercent { get; set; }
        public long MemoryBytes { get; set; }
        public long PrivateBytes { get; set; }
    }

    // The view's arithmetic over many items (hundreds of processes and GPU engine users), which
    // PowerShell takes tens of milliseconds to loop through. Pure: no system calls.
    public static class MonitorMath {
        public static int Percent(double value) {
            if (double.IsNaN(value)) return 0;
            return (int)Math.Round(Math.Min(100.0, Math.Max(0.0, value)));
        }

        // A counter that went backwards (reset, or an instance replaced by another) counts as nothing
        static double Delta(long before, long after) { return after >= before ? (double)after - before : 0.0; }

        public static MonitorCpuLoad CpuLoad(MonitorCore[] before, MonitorCore[] after) {
            // A different number of processors can't be matched one to one
            if (before == null || after == null || after.Length == 0 || before.Length != after.Length) return null;
            var cores = new int[after.Length];
            double allTotal = 0, allBusy = 0;
            for (int i = 0; i < after.Length; i++) {
                MonitorCore a = before[i], b = after[i];
                if (a == null || b == null) continue;
                double idle = (double)b.Idle - a.Idle;
                double total = ((double)b.Kernel - a.Kernel) + ((double)b.User - a.User);
                // A core whose times went backwards or didn't move shows 0 and stays out of the total
                if (idle < 0 || total <= 0) continue;
                double busy = Math.Min(total, Math.Max(0.0, total - idle));
                cores[i] = Percent(100.0 * busy / total);
                allTotal += total; allBusy += busy;
            }
            if (allTotal <= 0) return null;
            return new MonitorCpuLoad { Percent = Percent(100.0 * allBusy / allTotal), Cores = cores, TotalTime = allTotal };
        }

        // Vendors name engines their own way ("VideoDecode", "Video Decode", "Compute_0", "Cuda")
        public static string EngineTypeId(string type) {
            string t = (type ?? "").Replace(" ", "").Replace("_", "").ToLowerInvariant();
            if (t == "3d") return "3d";
            if (t.StartsWith("copy")) return "copy";
            if (t.StartsWith("videodecode")) return "videoDecode";
            if (t.StartsWith("videoencode")) return "videoEncode";
            if (t.StartsWith("compute") || t.StartsWith("cuda")) return "compute";
            return "other";
        }

        // An engine's use is the sum over the programs using it; a program not there before
        // started using the engine in between, so all of its running time counts
        public static MonitorEngineLoad[] EngineLoads(MonitorGpuEngine[] before, MonitorGpuEngine[] after, double seconds) {
            var result = new Dictionary<string, MonitorEngineLoad>();
            if (after == null || seconds <= 0) return new MonitorEngineLoad[0];
            var old = new Dictionary<string, long>();
            if (before != null) foreach (var e in before) if (e != null) old[e.Pid + "|" + e.Adapter + "|" + e.Engine] = e.RunningTime;
            var busy = new Dictionary<string, double>();
            var sample = new Dictionary<string, MonitorGpuEngine>();
            foreach (var e in after) {
                if (e == null) continue;
                long prev;
                double d = old.TryGetValue(e.Pid + "|" + e.Adapter + "|" + e.Engine, out prev) ? Delta(prev, e.RunningTime) : Math.Max(0.0, (double)e.RunningTime);
                string engine = e.Adapter + "|" + e.Engine;
                double sum;
                busy.TryGetValue(engine, out sum);
                busy[engine] = sum + d;
                sample[engine] = e;
            }
            foreach (var pair in busy) {
                var e = sample[pair.Key];
                int percent = Percent(100.0 * pair.Value / (seconds * 1e7));
                foreach (string type in new[] { EngineTypeId(e.Type), "*" }) {
                    MonitorEngineLoad load;
                    string key = e.Adapter + "|" + type;
                    if (!result.TryGetValue(key, out load)) { load = new MonitorEngineLoad { Adapter = e.Adapter, Type = type }; result[key] = load; }
                    if (percent > load.Percent) load.Percent = percent;
                }
            }
            return new List<MonitorEngineLoad>(result.Values).ToArray();
        }

        // The Idle process (PID 0) and System (4) are left out. A process not there before started
        // in between, so all of its processor time is from this interval.
        public static MonitorTopProcess[] TopProcesses(MonitorProcess[] before, MonitorProcess[] after, double totalTime, int count) {
            if (before == null || after == null || totalTime <= 0 || count <= 0) return new MonitorTopProcess[0];
            var old = new Dictionary<string, long>();
            foreach (var p in before) if (p != null) old[p.Pid + "|" + p.CreateTime] = p.CpuTime;
            var rows = new List<KeyValuePair<double, MonitorProcess>>();
            foreach (var p in after) {
                if (p == null || p.Pid == 0 || p.Pid == 4) continue;
                long prev;
                double d = old.TryGetValue(p.Pid + "|" + p.CreateTime, out prev) ? Delta(prev, p.CpuTime) : Math.Max(0.0, (double)p.CpuTime);
                rows.Add(new KeyValuePair<double, MonitorProcess>(Math.Min(100.0, 100.0 * d / totalTime), p));
            }
            // Busiest first; then the most memory, then the lowest PID, so the order holds still
            rows.Sort(delegate (KeyValuePair<double, MonitorProcess> x, KeyValuePair<double, MonitorProcess> y) {
                int c = y.Key.CompareTo(x.Key);
                if (c == 0) c = y.Value.MemoryBytes.CompareTo(x.Value.MemoryBytes);
                if (c == 0) c = x.Value.Pid.CompareTo(y.Value.Pid);
                return c;
            });
            var top = new List<MonitorTopProcess>();
            for (int i = 0; i < rows.Count && i < count; i++) {
                var p = rows[i].Value;
                top.Add(new MonitorTopProcess {
                    Name = p.Name, Pid = p.Pid, CpuPercent = Math.Round(rows[i].Key, 1, MidpointRounding.AwayFromZero),
                    MemoryBytes = p.MemoryBytes, PrivateBytes = p.PrivateBytes
                });
            }
            return top.ToArray();
        }
    }

    public static class MonitorNative {
        [DllImport("ntdll.dll")]
        static extern int NtQuerySystemInformation(int infoClass, IntPtr buffer, int length, out int returned);
        [DllImport("ntdll.dll")]
        static extern int NtQuerySystemInformationEx(int infoClass, ref ushort group, int groupLength, IntPtr buffer, int length, out int returned);
        [DllImport("kernel32.dll")]
        static extern ushort GetActiveProcessorGroupCount();
        [DllImport("kernel32.dll")]
        static extern uint GetActiveProcessorCount(ushort group);
        [DllImport("kernel32.dll")]
        static extern ulong GetTickCount64();
        [DllImport("iphlpapi.dll")]
        static extern int GetIfTable2(out IntPtr table);
        [DllImport("iphlpapi.dll")]
        static extern void FreeMibTable(IntPtr memory);

        [StructLayout(LayoutKind.Sequential)]
        public struct MemoryStatus {
            public uint Length; public uint MemoryLoad; public ulong TotalPhys; public ulong AvailPhys; public ulong TotalPageFile;
            public ulong AvailPageFile; public ulong TotalVirtual; public ulong AvailVirtual; public ulong AvailExtendedVirtual;
        }
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GlobalMemoryStatusEx(ref MemoryStatus status);

        const int SystemProcessInformation = 5, SystemProcessorPerformanceInformation = 8;
        const int StatusInfoLengthMismatch = unchecked((int)0xC0000004);
        // SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION: Idle, Kernel, User, Dpc, Interrupt (8 bytes each), a count, padding
        const int CoreEntrySize = 48;

        public static double Now() { return (double)Stopwatch.GetTimestamp() / Stopwatch.Frequency; }

        public static long UptimeSeconds() { return (long)(GetTickCount64() / 1000); }

        public static int ProcessorCount() { return (int)GetActiveProcessorCount(0xFFFF); }

        public static MonitorCore[] ReadCores() {
            int groups = GetActiveProcessorGroupCount();
            if (groups < 1) groups = 1;
            var cores = new List<MonitorCore>();
            for (int g = 0; g < groups; g++) {
                int expected = (int)GetActiveProcessorCount((ushort)g);
                if (expected < 1) throw new InvalidOperationException("No processors in group " + g);
                int size = expected * CoreEntrySize;
                IntPtr buffer = Marshal.AllocHGlobal(size);
                try {
                    int returned, status;
                    // With one group the plain call covers every processor; with more it only sees
                    // the calling thread's group, so each group is asked for by number
                    if (groups == 1) status = NtQuerySystemInformation(SystemProcessorPerformanceInformation, buffer, size, out returned);
                    else {
                        ushort group = (ushort)g;
                        status = NtQuerySystemInformationEx(SystemProcessorPerformanceInformation, ref group, 2, buffer, size, out returned);
                    }
                    if (status != 0) throw new InvalidOperationException("NtQuerySystemInformation 0x" + status.ToString("X8"));
                    int count = returned / CoreEntrySize;
                    if (count != expected) throw new InvalidOperationException("Group " + g + ": " + count + " of " + expected + " processors");
                    for (int i = 0; i < count; i++) {
                        int at = i * CoreEntrySize;
                        cores.Add(new MonitorCore {
                            Idle = Marshal.ReadInt64(buffer, at), Kernel = Marshal.ReadInt64(buffer, at + 8), User = Marshal.ReadInt64(buffer, at + 16)
                        });
                    }
                } finally { Marshal.FreeHGlobal(buffer); }
            }
            return cores.ToArray();
        }

        public static MemoryStatus ReadMemory() {
            var status = new MemoryStatus();
            status.Length = (uint)Marshal.SizeOf(typeof(MemoryStatus));
            if (!GlobalMemoryStatusEx(ref status)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            return status;
        }

        // SYSTEM_PROCESS_INFORMATION as winternl.h and the Windows SDK describe it; IntPtr-sized
        // fields keep the layout right in 32-bit PowerShell too. Only the offsets are used.
        [StructLayout(LayoutKind.Sequential)]
        struct ProcessEntry {
            public uint NextEntryOffset; public uint NumberOfThreads; public long WorkingSetPrivateSize;
            public uint HardFaultCount; public uint NumberOfThreadsHighWatermark; public ulong CycleTime;
            public long CreateTime; public long UserTime; public long KernelTime;
            public ushort NameLength; public ushort NameMaximumLength; public IntPtr NameBuffer;
            public int BasePriority; public IntPtr UniqueProcessId; public IntPtr InheritedFromUniqueProcessId;
            public uint HandleCount; public uint SessionId; public UIntPtr UniqueProcessKey;
            public UIntPtr PeakVirtualSize; public UIntPtr VirtualSize; public uint PageFaultCount;
            public UIntPtr PeakWorkingSetSize; public UIntPtr WorkingSetSize; public UIntPtr QuotaPeakPagedPoolUsage;
            public UIntPtr QuotaPagedPoolUsage; public UIntPtr QuotaPeakNonPagedPoolUsage; public UIntPtr QuotaNonPagedPoolUsage;
            public UIntPtr PagefileUsage; public UIntPtr PeakPagefileUsage; public UIntPtr PrivatePageCount;
        }
        static readonly int OffThreads = Offset("NumberOfThreads"), OffPrivateWs = Offset("WorkingSetPrivateSize"),
            OffCreate = Offset("CreateTime"), OffUser = Offset("UserTime"), OffKernel = Offset("KernelTime"),
            OffNameLength = Offset("NameLength"), OffNameBuffer = Offset("NameBuffer"), OffPid = Offset("UniqueProcessId"),
            OffHandles = Offset("HandleCount"), OffPagefile = Offset("PagefileUsage");
        static int Offset(string field) { return Marshal.OffsetOf(typeof(ProcessEntry), field).ToInt32(); }

        // Reused between ticks: the list of every process and thread is a few hundred KB
        static IntPtr processBuffer = IntPtr.Zero;
        static int processBufferSize = 0;
        static readonly object processGate = new object();

        public static MonitorProcessSnapshot ReadProcesses() {
            lock (processGate) {
                if (processBuffer == IntPtr.Zero) { processBufferSize = 1024 * 1024; processBuffer = Marshal.AllocHGlobal(processBufferSize); }
                int status = 0;
                for (int attempt = 0; attempt < 6; attempt++) {
                    int needed;
                    status = NtQuerySystemInformation(SystemProcessInformation, processBuffer, processBufferSize, out needed);
                    if (status != StatusInfoLengthMismatch) break;
                    Marshal.FreeHGlobal(processBuffer);
                    processBuffer = IntPtr.Zero;
                    processBufferSize = Math.Max(needed, processBufferSize) + 256 * 1024;
                    processBuffer = Marshal.AllocHGlobal(processBufferSize);
                }
                if (status != 0) throw new InvalidOperationException("NtQuerySystemInformation 0x" + status.ToString("X8"));
                var list = new List<MonitorProcess>(400);
                int threads = 0; long handles = 0;
                long at = 0;
                while (true) {
                    IntPtr entry = new IntPtr(processBuffer.ToInt64() + at);
                    int nameLength = Marshal.ReadInt16(entry, OffNameLength) & 0xFFFF;
                    IntPtr nameBuffer = Marshal.ReadIntPtr(entry, OffNameBuffer);
                    int count = Marshal.ReadInt32(entry, OffThreads);
                    long handleCount = (uint)Marshal.ReadInt32(entry, OffHandles);
                    threads += count; handles += handleCount;
                    list.Add(new MonitorProcess {
                        Pid = (int)Marshal.ReadIntPtr(entry, OffPid).ToInt64(),
                        CreateTime = Marshal.ReadInt64(entry, OffCreate),
                        CpuTime = Marshal.ReadInt64(entry, OffUser) + Marshal.ReadInt64(entry, OffKernel),
                        Name = nameBuffer == IntPtr.Zero ? "" : Marshal.PtrToStringUni(nameBuffer, nameLength / 2),
                        MemoryBytes = Marshal.ReadInt64(entry, OffPrivateWs),
                        PrivateBytes = (long)(ulong)Marshal.ReadIntPtr(entry, OffPagefile).ToInt64()
                    });
                    int next = Marshal.ReadInt32(entry, 0);
                    if (next == 0) break;
                    at += next;
                    if (at >= processBufferSize) throw new InvalidOperationException("Process list runs past its buffer");
                }
                return new MonitorProcessSnapshot { Processes = list.ToArray(), Threads = threads, Handles = handles };
            }
        }

        public static void ReleaseBuffers() {
            lock (processGate) {
                if (processBuffer != IntPtr.Zero) Marshal.FreeHGlobal(processBuffer);
                processBuffer = IntPtr.Zero; processBufferSize = 0;
            }
        }

        // MIB_IF_ROW2 (netioapi.h): fixed size, no pointers, the same in 32 and 64 bits
        const int IfRowSize = 1352, IfAlias = 28, IfDescription = 542, IfType = 1128, IfFlags = 1152, IfOperStatus = 1156,
            IfReceiveLinkSpeed = 1200, IfInOctets = 1208, IfOutOctets = 1280;

        public static List<MonitorNetAdapter> ReadNetAdapters() {
            IntPtr table;
            int status = GetIfTable2(out table);
            if (status != 0) throw new System.ComponentModel.Win32Exception(status);
            try {
                int count = Marshal.ReadInt32(table);
                var list = new List<MonitorNetAdapter>();
                for (int i = 0; i < count; i++) {
                    IntPtr row = new IntPtr(table.ToInt64() + 8 + (long)i * IfRowSize);
                    int type = Marshal.ReadInt32(row, IfType);
                    int flags = Marshal.ReadByte(row, IfFlags);
                    // Hardware adapters that are up (1): Ethernet, Wi-Fi, mobile broadband, a phone
                    // shared over USB. Left out: loopback (24), tunnels (131), filter layers (flag
                    // 2, QoS and WFP repeat the adapter under them) and software ones (flag 1 off:
                    // WAN miniports, Hyper-V switches, VPNs), whose traffic also crosses a real adapter.
                    if (type == 24 || type == 131 || (flags & 2) != 0 || (flags & 1) == 0 || Marshal.ReadInt32(row, IfOperStatus) != 1) continue;
                    ulong link = (ulong)Marshal.ReadInt64(row, IfReceiveLinkSpeed);
                    list.Add(new MonitorNetAdapter {
                        Id = ((ulong)Marshal.ReadInt64(row, 0)).ToString("X16"),
                        Name = Marshal.PtrToStringUni(new IntPtr(row.ToInt64() + IfAlias)),
                        Description = Marshal.PtrToStringUni(new IntPtr(row.ToInt64() + IfDescription)),
                        Kind = type == 6 ? "ethernet" : type == 71 ? "wifi" : (type == 243 || type == 244) ? "cellular" : "other",
                        ReceivedBytes = Marshal.ReadInt64(row, IfInOctets),
                        SentBytes = Marshal.ReadInt64(row, IfOutOctets),
                        LinkBitsPerSec = (link == ulong.MaxValue || link > long.MaxValue) ? 0 : (long)link
                    });
                }
                return list;
            } finally { FreeMibTable(table); }
        }

        // --- Graphics cards through DXGI: names, memory sizes, LUIDs to match the PDH instances ---
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct AdapterDesc1 {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Description;
            public uint VendorId, DeviceId, SubSysId, Revision;
            public UIntPtr DedicatedVideoMemory, DedicatedSystemMemory, SharedSystemMemory;
            public uint LuidLow; public int LuidHigh;
            public uint Flags;
        }
        // Only the slots in use are typed; the others keep the vtable order and are never called
        [ComImport, Guid("770aae78-f26f-4dba-a829-253c83d1b387"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IDXGIFactory1 {
            void SetPrivateData(); void SetPrivateDataInterface(); void GetPrivateData(); void GetParent();
            void EnumAdapters(); void MakeWindowAssociation(); void GetWindowAssociation(); void CreateSwapChain(); void CreateSoftwareAdapter();
            [PreserveSig] int EnumAdapters1(uint index, out IDXGIAdapter1 adapter);
        }
        [ComImport, Guid("29038f61-3839-4626-91fd-086879011a05"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IDXGIAdapter1 {
            void SetPrivateData(); void SetPrivateDataInterface(); void GetPrivateData(); void GetParent();
            void EnumOutputs(); void GetDesc(); void CheckInterfaceSupport();
            [PreserveSig] int GetDesc1(out AdapterDesc1 desc);
        }
        [DllImport("dxgi.dll")]
        static extern int CreateDXGIFactory1(ref Guid riid, [MarshalAs(UnmanagedType.Interface)] out IDXGIFactory1 factory);

        public static string LuidKey(uint high, uint low) { return high.ToString("X8") + "_" + low.ToString("X8"); }

        public static List<MonitorGpuAdapter> ReadGpuAdapters() {
            var list = new List<MonitorGpuAdapter>();
            Guid iid = typeof(IDXGIFactory1).GUID;
            IDXGIFactory1 factory;
            int hr = CreateDXGIFactory1(ref iid, out factory);
            if (hr != 0) throw new InvalidOperationException("CreateDXGIFactory1 0x" + hr.ToString("X8"));
            try {
                for (uint i = 0; i < 64; i++) {
                    IDXGIAdapter1 adapter;
                    // DXGI_ERROR_NOT_FOUND ends the list
                    if (factory.EnumAdapters1(i, out adapter) != 0) break;
                    try {
                        AdapterDesc1 d;
                        if (adapter.GetDesc1(out d) != 0) continue;
                        string id = LuidKey((uint)d.LuidHigh, d.LuidLow);
                        bool seen = false;
                        foreach (var a in list) if (a.Id == id) seen = true;
                        if (seen) continue;
                        list.Add(new MonitorGpuAdapter {
                            Id = id, Name = (d.Description ?? "").Trim(), VendorId = (int)d.VendorId,
                            DedicatedBytes = (long)d.DedicatedVideoMemory.ToUInt64(), SharedBytes = (long)d.SharedSystemMemory.ToUInt64(),
                            // DXGI_ADAPTER_FLAG_SOFTWARE: Microsoft Basic Render Driver and the like
                            Software = (d.Flags & 2) != 0
                        });
                    } finally { Marshal.ReleaseComObject(adapter); }
                }
            } finally { Marshal.ReleaseComObject(factory); }
            return list;
        }

        // --- The exe's own (embedded) Authenticode signature, no catalog, nothing fetched ---
        [StructLayout(LayoutKind.Sequential)]
        struct TrustFileInfo {
            public uint Size; [MarshalAs(UnmanagedType.LPWStr)] public string Path; public IntPtr File; public IntPtr KnownSubject;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct TrustData {
            public uint Size; public IntPtr PolicyCallbackData; public IntPtr SipClientData; public uint UiChoice; public uint RevocationChecks;
            public uint UnionChoice; public IntPtr File; public uint StateAction; public IntPtr StateData; public IntPtr UrlReference;
            public uint ProvFlags; public uint UiContext; public IntPtr SignatureSettings;
        }
        [DllImport("wintrust.dll", CharSet = CharSet.Unicode)]
        static extern int WinVerifyTrust(IntPtr window, ref Guid action, ref TrustData data);

        // 0 when the embedded signature is valid; TRUST_E_NOSIGNATURE (0x800B0100) when there is none
        public static int VerifyEmbeddedSignature(string path) {
            var file = new TrustFileInfo { Size = (uint)Marshal.SizeOf(typeof(TrustFileInfo)), Path = path };
            IntPtr filePtr = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(TrustFileInfo)));
            Marshal.StructureToPtr(file, filePtr, false);
            Guid action = new Guid("00AAC56B-CD44-11d0-8CC2-00C04FC295EE");   // WINTRUST_ACTION_GENERIC_VERIFY_V2
            var data = new TrustData {
                Size = (uint)Marshal.SizeOf(typeof(TrustData)),
                UiChoice = 2,            // WTD_UI_NONE
                RevocationChecks = 0,    // WTD_REVOKE_NONE
                UnionChoice = 1,         // WTD_CHOICE_FILE: the file's own signature only
                File = filePtr,
                StateAction = 1,         // WTD_STATEACTION_VERIFY
                ProvFlags = 0x10 | 0x1000   // WTD_REVOCATION_CHECK_NONE | WTD_CACHE_ONLY_URL_RETRIEVAL
            };
            IntPtr noWindow = new IntPtr(-1);
            try {
                int result = WinVerifyTrust(noWindow, ref action, ref data);
                data.StateAction = 2;    // WTD_STATEACTION_CLOSE
                WinVerifyTrust(noWindow, ref action, ref data);
                return result;
            } finally {
                Marshal.DestroyStructure(filePtr, typeof(TrustFileInfo));
                Marshal.FreeHGlobal(filePtr);
            }
        }
    }

    // One PDH query kept open while the page is on screen. Raw values only: the page's own code
    // works out the rates from two samples.
    public sealed class MonitorPdhQuery : IDisposable {
        [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
        static extern int PdhOpenQueryW(string dataSource, IntPtr userData, out IntPtr query);
        [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
        static extern int PdhAddEnglishCounterW(IntPtr query, string path, IntPtr userData, out IntPtr counter);
        [DllImport("pdh.dll")]
        static extern int PdhCollectQueryData(IntPtr query);
        [DllImport("pdh.dll")]
        static extern int PdhCloseQuery(IntPtr query);
        [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
        static extern int PdhGetRawCounterArrayW(IntPtr counter, ref uint bufferSize, out uint itemCount, IntPtr buffer);

        // PDH_RAW_COUNTER_ITEM_W: the instance name, then PDH_RAW_COUNTER
        [StructLayout(LayoutKind.Sequential)]
        struct RawValue { public uint Status; public uint StampLow; public uint StampHigh; public long First; public long Second; public uint MultiCount; }
        [StructLayout(LayoutKind.Sequential)]
        struct RawItem { public IntPtr Name; public RawValue Value; }
        static readonly int ItemSize = Marshal.SizeOf(typeof(RawItem));
        static readonly int OffStatus = Marshal.OffsetOf(typeof(RawItem), "Value").ToInt32();
        static readonly int OffFirst = OffStatus + Marshal.OffsetOf(typeof(RawValue), "First").ToInt32();

        const int PdhMoreData = unchecked((int)0x800007D2), PdhNoInstance = unchecked((int)0x800007D1), PdhNoData = unchecked((int)0x800007D5);

        static readonly Regex EngineName = new Regex(@"^pid_(\d+)_luid_0x([0-9A-Fa-f]{8})_0x([0-9A-Fa-f]{8})_phys_(\d+)_eng_(\d+)_engtype_(.*)$", RegexOptions.CultureInvariant);
        static readonly Regex MemoryName = new Regex(@"^luid_0x([0-9A-Fa-f]{8})_0x([0-9A-Fa-f]{8})_phys_\d+$", RegexOptions.CultureInvariant);

        IntPtr query;
        readonly Dictionary<string, IntPtr> counters = new Dictionary<string, IntPtr>();

        public MonitorPdhQuery() {
            int status = PdhOpenQueryW(null, IntPtr.Zero, out query);
            if (status != 0) throw new InvalidOperationException("PdhOpenQuery 0x" + status.ToString("X8"));
        }

        // 0 when added; a PDH error (no such counter set, say) otherwise
        public int Add(string key, string englishPath) {
            if (query == IntPtr.Zero) throw new ObjectDisposedException("MonitorPdhQuery");
            IntPtr counter;
            int status = PdhAddEnglishCounterW(query, englishPath, IntPtr.Zero, out counter);
            if (status == 0) counters[key] = counter;
            return status;
        }

        public bool Has(string key) { return counters.ContainsKey(key); }

        public void Collect() {
            if (query == IntPtr.Zero) throw new ObjectDisposedException("MonitorPdhQuery");
            int status = PdhCollectQueryData(query);
            if (status != 0) throw new InvalidOperationException("PdhCollectQueryData 0x" + status.ToString("X8"));
        }

        // Instance name and first raw value of each instance with valid data
        List<KeyValuePair<string, long>> Read(string key) {
            var list = new List<KeyValuePair<string, long>>();
            IntPtr counter;
            if (!counters.TryGetValue(key, out counter)) throw new InvalidOperationException("No counter " + key);
            for (int attempt = 0; attempt < 4; attempt++) {
                uint size = 0, count;
                int status = PdhGetRawCounterArrayW(counter, ref size, out count, IntPtr.Zero);
                if (status == PdhNoInstance || status == PdhNoData || (status == 0 && count == 0)) return list;
                if (status != PdhMoreData) throw new InvalidOperationException("PdhGetRawCounterArray 0x" + status.ToString("X8"));
                IntPtr buffer = Marshal.AllocHGlobal((int)size);
                try {
                    status = PdhGetRawCounterArrayW(counter, ref size, out count, buffer);
                    // Instances can come and go between the two calls
                    if (status == PdhMoreData) continue;
                    if (status != 0) throw new InvalidOperationException("PdhGetRawCounterArray 0x" + status.ToString("X8"));
                    for (int i = 0; i < count; i++) {
                        IntPtr item = new IntPtr(buffer.ToInt64() + (long)i * ItemSize);
                        uint itemStatus = (uint)Marshal.ReadInt32(item, OffStatus);
                        // PDH_CSTATUS_VALID_DATA, PDH_CSTATUS_NEW_DATA
                        if (itemStatus > 1) continue;
                        list.Add(new KeyValuePair<string, long>(Marshal.PtrToStringUni(Marshal.ReadIntPtr(item)), Marshal.ReadInt64(item, OffFirst)));
                    }
                    return list;
                } finally { Marshal.FreeHGlobal(buffer); }
            }
            throw new InvalidOperationException("PdhGetRawCounterArray kept growing");
        }

        // Engines that never ran are left out: their running time is 0 before and after, and
        // there can be hundreds of them (every program times every engine)
        public MonitorGpuReading ReadGpuEngines(string key) {
            var engines = new List<MonitorGpuEngine>();
            var types = new List<MonitorGpuEngineType>();
            var seen = new HashSet<string>();
            foreach (var pair in Read(key)) {
                Match m = EngineName.Match(pair.Key);
                if (!m.Success) continue;
                string adapter = LuidKey(m.Groups[2].Value, m.Groups[3].Value);
                string type = m.Groups[6].Value;
                if (seen.Add(adapter + "|" + type)) types.Add(new MonitorGpuEngineType { Adapter = adapter, Type = type });
                if (pair.Value == 0) continue;
                engines.Add(new MonitorGpuEngine {
                    Pid = int.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture), Adapter = adapter,
                    Engine = "phys_" + m.Groups[4].Value + "_eng_" + m.Groups[5].Value, Type = type, RunningTime = pair.Value
                });
            }
            return new MonitorGpuReading { Engines = engines, Types = types };
        }

        public List<MonitorGpuMemory> ReadGpuMemory(string dedicatedKey, string sharedKey) {
            var byAdapter = new Dictionary<string, MonitorGpuMemory>();
            foreach (var pass in new[] { dedicatedKey, sharedKey }) {
                foreach (var pair in Read(pass)) {
                    Match m = MemoryName.Match(pair.Key);
                    if (!m.Success) continue;
                    string adapter = LuidKey(m.Groups[1].Value, m.Groups[2].Value);
                    MonitorGpuMemory entry;
                    if (!byAdapter.TryGetValue(adapter, out entry)) { entry = new MonitorGpuMemory { Adapter = adapter }; byAdapter[adapter] = entry; }
                    // One instance per physical part of a linked adapter; their sum is the adapter's
                    if (pass == dedicatedKey) entry.DedicatedBytes += pair.Value; else entry.SharedBytes += pair.Value;
                }
            }
            return new List<MonitorGpuMemory>(byAdapter.Values);
        }

        public List<MonitorDisk> ReadDisks(string readKey, string writeKey, string idleKey) {
            var byName = new Dictionary<string, MonitorDisk>();
            var order = new List<MonitorDisk>();
            foreach (var pair in Read(readKey)) {
                if (pair.Key == "_Total" || byName.ContainsKey(pair.Key)) continue;
                var disk = new MonitorDisk { Id = pair.Key, ReadBytes = pair.Value };
                byName[pair.Key] = disk; order.Add(disk);
            }
            foreach (var pair in Read(writeKey)) { MonitorDisk d; if (byName.TryGetValue(pair.Key, out d)) d.WriteBytes = pair.Value; }
            foreach (var pair in Read(idleKey)) { MonitorDisk d; if (byName.TryGetValue(pair.Key, out d)) d.IdleTime = pair.Value; }
            return order;
        }

        static string LuidKey(string high, string low) { return high.ToUpperInvariant() + "_" + low.ToUpperInvariant(); }

        public void Dispose() {
            if (query != IntPtr.Zero) { PdhCloseQuery(query); query = IntPtr.Zero; }
            counters.Clear();
        }
    }

    // nvidia-smi run in the background: started from a pool thread, read on a later tick, killed
    // by its own timer if it hangs. No PowerShell code runs on these threads.
    public sealed class MonitorProcessRun : IDisposable {
        Process process;
        Task<string> output, errors;
        Task starting;
        Timer killer;
        volatile bool timedOut;
        bool closed;
        readonly object gate = new object();

        public static MonitorProcessRun Start(string path, string arguments, int timeoutMs) {
            var info = new ProcessStartInfo(path, arguments);
            info.UseShellExecute = false;
            info.CreateNoWindow = true;
            info.WindowStyle = ProcessWindowStyle.Hidden;
            info.RedirectStandardOutput = true;
            info.RedirectStandardError = true;
            // Not the window's current folder: nothing is loaded from there
            info.WorkingDirectory = Path.GetDirectoryName(path);
            var run = new MonitorProcessRun();
            run.killer = new Timer(OnTimeout, run, timeoutMs, Timeout.Infinite);
            // Creating a process takes tens of milliseconds; the UI thread doesn't wait for it
            run.starting = Task.Factory.StartNew(() => run.Launch(info));
            return run;
        }

        void Launch(ProcessStartInfo info) {
            try {
                var p = Process.Start(info);
                lock (gate) {
                    if (closed) { try { p.Kill(); } catch { } p.Dispose(); return; }
                    process = p;
                    output = p.StandardOutput.ReadToEndAsync();
                    errors = p.StandardError.ReadToEndAsync();
                    if (timedOut) { try { p.Kill(); } catch { } }
                }
            } catch (Exception e) { Error = e.Message; }
        }

        static void OnTimeout(object state) {
            try { var run = (MonitorProcessRun)state; run.timedOut = true; run.Kill(); } catch { }
        }

        // Why it didn't start, or null
        public string Error { get; private set; }

        public bool TimedOut { get { return timedOut; } }

        public bool IsDone {
            get {
                lock (gate) {
                    if (closed) return true;
                    if (!starting.IsCompleted) return false;
                    if (process == null) return true;
                    try { return process.HasExited && output.IsCompleted; } catch { return true; }
                }
            }
        }

        public int ExitCode {
            get { lock (gate) { try { return process != null && process.HasExited ? process.ExitCode : -1; } catch { return -1; } } }
        }

        public string Output {
            get { lock (gate) { return output != null && output.Status == TaskStatus.RanToCompletion ? output.Result : null; } }
        }

        public void Kill() {
            lock (gate) {
                try { if (process != null && !process.HasExited) process.Kill(); } catch { }
            }
        }

        public void Dispose() {
            Task<string>[] reads;
            lock (gate) {
                closed = true;
                if (killer != null) { killer.Dispose(); killer = null; }
                try { if (process != null && !process.HasExited) process.Kill(); } catch { }
                if (process != null) { process.Dispose(); process = null; }
                reads = new[] { output, errors };
            }
            // A read still waiting ends with the closed pipe; its error is not wanted
            foreach (var t in reads) if (t != null) t.ContinueWith(x => { var ignored = x.Exception; }, TaskContinuationOptions.OnlyOnFaulted);
        }
    }
}
'@

function Initialize-PcMonitorNative {
    if ('PitCrew.MonitorNative' -as [type]) { return $true }
    try {
        Add-Type -TypeDefinition $script:PcMonitorNativeSource -ErrorAction Stop
        return $true
    } catch {
        Write-PcMonitorWarning 'native' $_.Exception.Message
        return $false
    }
}

# --- Logging, once per part ----------------------------------------------------------------------

function Write-PcMonitorWarning([string]$Part, [string]$Message) {
    # Every 2 seconds the same failure would fill the log
    if ($script:PcMonitorLogged.ContainsKey($Part)) { return }
    $script:PcMonitorLogged[$Part] = $true
    Write-PcLog "Monitor: $Part not read: $Message" 'Warn'
}

function Invoke-PcMonitorPart([string]$Part, [scriptblock]$Read) {
    # A part that returns a list returns it wrapped (,$list), so an empty list stays a list
    try { & $Read } catch { Write-PcMonitorWarning $Part $_.Exception.Message; $null }
}

# --- Start and stop --------------------------------------------------------------------------------

function Initialize-PcMonitor {
    # Optional, best run in a background job before the page is first opened: compiles the helper
    # and has Windows load the English counter names (together about a second, once per app run),
    # so Start-PcMonitor and the first ticks on the UI thread stay short. The compiled types and
    # Windows' caches are shared by every runspace of the process. Reads only and keeps nothing open.
    if (-not (Initialize-PcMonitorNative)) { return $false }
    try {
        $q = New-Object PitCrew.MonitorPdhQuery
        try {
            foreach ($path in '\GPU Engine(*)\Utilization Percentage', '\PhysicalDisk(*)\Disk Read Bytes/sec') { [void]$q.Add($path, $path) }
            $q.Collect()
        } finally { $q.Dispose() }
        [void][PitCrew.MonitorNative]::ReadGpuAdapters()
        $p = [PitCrew.MonitorNative]::ReadProcesses().Processes
        [void][PitCrew.MonitorMath]::TopProcesses($p, $p, 1, 1)
        [void][PitCrew.MonitorMath]::EngineLoads(@(), @(), 1)
        $c = [PitCrew.MonitorNative]::ReadCores()
        [void][PitCrew.MonitorMath]::CpuLoad($c, $c)
        [void][PitCrew.MonitorNative]::ReadNetAdapters()
        return $true
    } catch {
        Write-PcMonitorWarning 'warm-up' $_.Exception.Message
        return $false
    }
}

function Start-PcMonitor {
    if ($script:PcMonitor.Started) { return }
    $script:PcMonitorLogged = @{}
    $state = New-PcMonitorState
    $state.Started = $true
    $script:PcMonitor = $state
    if (-not (Initialize-PcMonitorNative)) { return }
    $state.Query = Invoke-PcMonitorPart 'counters' {
        $q = New-Object PitCrew.MonitorPdhQuery
        try {
            # Old drivers and many virtual machines have no GPU counters: that part is then $null
            $gpu = @($q.Add('engine', '\GPU Engine(*)\Utilization Percentage'), $q.Add('dedicated', '\GPU Adapter Memory(*)\Dedicated Usage'),
                $q.Add('shared', '\GPU Adapter Memory(*)\Shared Usage'))
            $disk = @($q.Add('read', '\PhysicalDisk(*)\Disk Read Bytes/sec'), $q.Add('write', '\PhysicalDisk(*)\Disk Write Bytes/sec'),
                $q.Add('idle', '\PhysicalDisk(*)\% Idle Time'))
            $state.HasGpu = @($gpu | Where-Object { $_ -ne 0 }).Count -eq 0
            $state.HasDisks = @($disk | Where-Object { $_ -ne 0 }).Count -eq 0
            if (-not $state.HasGpu) { Write-PcMonitorWarning 'gpu' ('no GPU counters (0x{0:X8})' -f @($gpu | Where-Object { $_ -ne 0 })[0]) }
            if (-not $state.HasDisks) { Write-PcMonitorWarning 'disks' ('no disk counters (0x{0:X8})' -f @($disk | Where-Object { $_ -ne 0 })[0]) }
            # Wildcard instances are listed at the first collect
            $q.Collect()
        } catch {
            $q.Dispose()
            throw
        }
        $q
    }
    if (-not $state.Query) { $state.HasGpu = $false; $state.HasDisks = $false }
    if ($state.HasGpu) {
        $state.Adapters = Invoke-PcMonitorPart 'gpu names' { , @([PitCrew.MonitorNative]::ReadGpuAdapters()) }
        # Only with an NVIDIA card (PCI vendor 10DE) that DXGI named, so its reading can be matched
        if (@($state.Adapters | Where-Object { $_.VendorId -eq 0x10DE -and -not $_.Software }).Count) {
            $path = Find-PcNvidiaSmi
            if ($path) {
                $state.Temp.Path = $path
                $state.Temp.Stamp = Get-PcFileStamp $path
            }
        }
    }
}

function Stop-PcMonitor {
    $state = $script:PcMonitor
    if ($state.Temp.Run) {
        try { $state.Temp.Run.Dispose() } catch { Write-PcMonitorWarning 'temperature stop' $_.Exception.Message }
    }
    if ($state.Query) {
        try { $state.Query.Dispose() } catch { Write-PcMonitorWarning 'counters stop' $_.Exception.Message }
    }
    if ('PitCrew.MonitorNative' -as [type]) { [PitCrew.MonitorNative]::ReleaseBuffers() }
    $script:PcMonitor = New-PcMonitorState
}

# --- nvidia-smi ------------------------------------------------------------------------------------

function Get-PcFileStamp([string]$Path) {
    # What tells a file from its replacement without reading it: size and last write
    $f = New-Object IO.FileInfo $Path
    if (-not $f.Exists) { return $null }
    '{0}|{1}|{2}' -f $f.FullName.ToLowerInvariant(), $f.Length, $f.LastWriteTimeUtc.Ticks
}

function Test-PcNvidiaSmiPlace([string]$Path) {
    # Only the exact file in one of the two folders; a link there could point anywhere
    try {
        $full = [IO.Path]::GetFullPath($Path)
        $allowed = @($script:PcMonitorNvidiaFolders | ForEach-Object { [IO.Path]::GetFullPath((Join-Path $_ 'nvidia-smi.exe')) })
        if (-not ($allowed | Where-Object { [string]::Equals($_, $full, [StringComparison]::OrdinalIgnoreCase) })) { return $false }
        $item = New-Object IO.FileInfo $full
        return $item.Exists -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
    } catch { return $false }
}

function Test-PcNvidiaSubject([string]$Subject) {
    # The organization field exactly, one name per line, so "O=NVIDIA Corporation Fake" or
    # "OU=NVIDIA Corporation" are not taken for it
    if (-not $Subject) { return $false }
    try {
        $name = New-Object Security.Cryptography.X509Certificates.X500DistinguishedName ($Subject)
        $fields = $name.Decode([Security.Cryptography.X509Certificates.X500DistinguishedNameFlags]::UseNewLines) -split '\r?\n'
        return [bool]($fields -ccontains 'O=NVIDIA Corporation')
    } catch { return $false }
}

function Get-PcSignatureFacts([string]$Path) {
    # What the signature check decides on. Reads the file only; never runs it.
    $sig = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    $facts = [pscustomobject]@{
        Status          = [string]$sig.Status
        SignatureType   = [string]$sig.SignatureType
        SignerSubject   = $(if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject })
        EmbeddedValid   = $false
        EmbeddedSubject = $null
    }
    if ($facts.Status -eq 'Valid' -and $facts.SignatureType -eq 'Catalog' -and (Initialize-PcMonitorNative)) {
        $facts.EmbeddedValid = [PitCrew.MonitorNative]::VerifyEmbeddedSignature($Path) -eq 0
        if ($facts.EmbeddedValid) {
            # Throws when the file has no embedded signature; EmbeddedValid already says so
            try { $facts.EmbeddedSubject = [Security.Cryptography.X509Certificates.X509Certificate]::CreateFromSignedFile($Path).Subject } catch { }
        }
    }
    return $facts
}

function Test-PcNvidiaSignatureFacts($Facts) {
    if (-not $Facts -or $Facts.Status -ne 'Valid') { return $false }
    if (Test-PcNvidiaSubject $Facts.SignerSubject) { return $true }
    # Current drivers put nvidia-smi in System32 signed by Microsoft's driver catalog, which
    # Get-AuthenticodeSignature reports first; the exe still carries NVIDIA's own signature, and
    # that one must verify by itself and name NVIDIA. Delete this branch to require NVIDIA as the
    # reported signer.
    if ($Facts.SignatureType -eq 'Catalog' -and $Facts.EmbeddedValid -and (Test-PcNvidiaSubject $Facts.EmbeddedSubject)) { return $true }
    return $false
}

function Test-PcNvidiaSmiTrusted([string]$Path) {
    # The place first: a file anywhere else isn't even opened for its signature
    if (-not (Test-PcNvidiaSmiPlace $Path)) { return $false }
    $stamp = Get-PcFileStamp $Path
    if ($stamp -and $script:PcMonitorNvidiaVerdicts.ContainsKey($stamp)) { return $script:PcMonitorNvidiaVerdicts[$stamp] }
    $trusted = try { Test-PcNvidiaSignatureFacts (Get-PcSignatureFacts $Path) } catch { $false }
    if ($stamp) { $script:PcMonitorNvidiaVerdicts[$stamp] = $trusted }
    if (-not $trusted) { Write-PcMonitorWarning 'temperature' "nvidia-smi not trusted: $Path" }
    return $trusted
}

function Find-PcNvidiaSmi([string[]]$Candidates) {
    if (-not $PSBoundParameters.ContainsKey('Candidates')) {
        $Candidates = @($script:PcMonitorNvidiaFolders | ForEach-Object { Join-Path $_ 'nvidia-smi.exe' })
    }
    foreach ($c in $Candidates) {
        if ([IO.File]::Exists($c) -and (Test-PcNvidiaSmiTrusted $c)) { return $c }
    }
    return $null
}

function Start-PcNvidiaSmiRun([string]$Path) {
    # The one place nvidia-smi is started, with fixed arguments
    [PitCrew.MonitorProcessRun]::Start($Path, $script:PcMonitorNvidiaArguments, $script:PcMonitorTempTimeout * 1000)
}

function ConvertFrom-PcNvidiaSmiOutput([string]$Text) {
    # "NVIDIA GeForce RTX 3060, 45" per card; "[N/A]" when a card has no sensor
    foreach ($line in @($Text -split '\r?\n')) {
        $cut = $line.LastIndexOf(',')
        if ($cut -lt 1) { continue }
        $name = $line.Substring(0, $cut).Trim()
        $celsius = 0
        if ([int]::TryParse($line.Substring($cut + 1).Trim(), [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$celsius) -and
            $celsius -gt -50 -and $celsius -lt 150) {
            [pscustomobject]@{ Name = $name; Celsius = $celsius }
        }
    }
}

function Step-PcGpuTemperature([double]$Now) {
    # Called every tick: reads a finished run, drops a stuck one, starts the next when due
    $t = $script:PcMonitor.Temp
    if (-not $t.Path) { return }
    if ($t.Run) {
        $run = $t.Run
        if ($run.IsDone) {
            $t.Run = $null
            $text = $run.Output
            $code = $run.ExitCode
            $timedOut = $run.TimedOut
            $failed = $run.Error
            $run.Dispose()
            $readings = @(if (-not $timedOut -and -not $failed -and $code -eq 0) { ConvertFrom-PcNvidiaSmiOutput $text })
            if ($readings.Count) { $t.Readings = @(foreach ($r in $readings) { [pscustomobject]@{ Name = $r.Name; Celsius = $r.Celsius; ReadAt = $Now } }) }
            else {
                Write-PcMonitorWarning 'temperature' $(if ($failed) { "nvidia-smi didn't start: $failed" } elseif ($timedOut) { 'nvidia-smi took too long' } else { "nvidia-smi answered $code" })
            }
        } elseif ($Now - $t.StartedAt -ge $script:PcMonitorTempTimeout + 1) {
            # Its own timer should have ended it already
            $t.Run = $null
            try { $run.Dispose() } catch { }
            Write-PcMonitorWarning 'temperature' 'nvidia-smi did not end'
        }
        return
    }
    if ($null -ne $t.LastStart -and $Now - $t.LastStart -lt $script:PcMonitorTempEvery) { return }
    # Trusted at Start; a file replaced since then is not run
    if ((Get-PcFileStamp $t.Path) -ne $t.Stamp) {
        Write-PcMonitorWarning 'temperature' "nvidia-smi changed since it was checked: $($t.Path)"
        $t.Path = $null
        $t.Readings = @()
        return
    }
    $t.LastStart = $Now
    $t.StartedAt = $Now
    try { $t.Run = Start-PcNvidiaSmiRun $t.Path } catch {
        Write-PcMonitorWarning 'temperature' $_.Exception.Message
        $t.Path = $null
    }
}

# --- Sample (impure, cheap) ----------------------------------------------------------------------
# Time [double, seconds on a monotonic clock]; Processors [int]; and each part, $null when unread:
#   Cpu { Cores: MonitorCore[] }  System { Processes; Threads; Handles; UptimeSeconds }
#   Memory { TotalBytes; AvailableBytes; CommittedBytes; CommitLimitBytes }
#   Gpu { Adapters: { Id; Name; DedicatedTotalBytes; SharedTotalBytes; DedicatedUsedBytes;
#         SharedUsedBytes; EngineTypes [string[]] }; Engines: MonitorGpuEngine[] (programs' running
#         time per engine, never-used ones left out); Temperatures: { Name; Celsius; ReadAt [Time] } }
#   Network: MonitorNetAdapter[]   Disks: MonitorDisk[]   Processes: MonitorProcess[]

function Get-PcMonitorSample {
    $time = [Diagnostics.Stopwatch]::GetTimestamp() / [double][Diagnostics.Stopwatch]::Frequency
    $sample = [pscustomobject]@{ Time = $time; Processors = $null; Cpu = $null; System = $null; Memory = $null; Gpu = $null; Network = $null; Disks = $null; Processes = $null }
    try {
        if (-not (Initialize-PcMonitorNative)) { return $sample }
        $state = $script:PcMonitor
        $sample.Processors = Invoke-PcMonitorPart 'processors' { [PitCrew.MonitorNative]::ProcessorCount() }
        $sample.Cpu = Invoke-PcMonitorPart 'cpu' { [pscustomobject]@{ Cores = [PitCrew.MonitorNative]::ReadCores() } }
        $sample.Memory = Invoke-PcMonitorPart 'memory' {
            $m = [PitCrew.MonitorNative]::ReadMemory()
            [pscustomobject]@{
                TotalBytes = [int64]$m.TotalPhys; AvailableBytes = [int64]$m.AvailPhys
                # The page file counts here, as in Task Manager's "Committed"
                CommitLimitBytes = [int64]$m.TotalPageFile; CommittedBytes = [int64]($m.TotalPageFile - $m.AvailPageFile)
            }
        }
        $snapshot = Invoke-PcMonitorPart 'processes' { [PitCrew.MonitorNative]::ReadProcesses() }
        if ($snapshot) {
            $sample.Processes = $snapshot.Processes
            $sample.System = Invoke-PcMonitorPart 'system' {
                [pscustomobject]@{ Processes = $snapshot.Processes.Count; Threads = $snapshot.Threads; Handles = $snapshot.Handles; UptimeSeconds = [PitCrew.MonitorNative]::UptimeSeconds() }
            }
        }
        $sample.Network = Invoke-PcMonitorPart 'network' { , ([PitCrew.MonitorNative]::ReadNetAdapters().ToArray()) }
        if ($state.Query -and ($state.HasGpu -or $state.HasDisks)) {
            $collected = Invoke-PcMonitorPart 'counters' { $state.Query.Collect(); $true }
            if ($collected -and $state.HasDisks) {
                $sample.Disks = Invoke-PcMonitorPart 'disks' { , ($state.Query.ReadDisks('read', 'write', 'idle').ToArray()) }
            }
            if ($collected -and $state.HasGpu) {
                Step-PcGpuTemperature -Now $time
                $sample.Gpu = Invoke-PcMonitorPart 'gpu' { Get-PcGpuSample $state }
            }
        }
    } catch {
        Write-PcMonitorWarning 'sample' $_.Exception.Message
    }
    return $sample
}

function Get-PcGpuSample($State) {
    $reading = $State.Query.ReadGpuEngines('engine')
    $memory = @{}
    foreach ($m in $State.Query.ReadGpuMemory('dedicated', 'shared')) { $memory[$m.Adapter] = $m }
    $types = @{}
    foreach ($t in $reading.Types) {
        if (-not $types.ContainsKey($t.Adapter)) { $types[$t.Adapter] = New-Object System.Collections.Generic.List[string] }
        $types[$t.Adapter].Add($t.Type)
    }
    # DXGI names the cards and leaves out software ones; without it every adapter PDH lists is kept.
    # Plain loops rather than cmdlets: this runs every tick.
    $known = @{}
    $ids = New-Object System.Collections.Generic.List[string]
    if ($State.Adapters) {
        foreach ($a in $State.Adapters) { if (-not $a.Software -and -not $known.ContainsKey($a.Id)) { $known[$a.Id] = $a; $ids.Add($a.Id) } }
    } else {
        foreach ($id in @($types.Keys) + @($memory.Keys)) { if (-not $ids.Contains($id)) { $ids.Add($id) } }
    }
    $adapters = foreach ($id in $ids) {
        $info = $known[$id]
        $mem = $memory[$id]
        [pscustomobject]@{
            Id                  = $id
            Name                = $(if ($info) { $info.Name })
            DedicatedTotalBytes = $(if ($info -and $info.DedicatedBytes -gt 0) { [int64]$info.DedicatedBytes })
            SharedTotalBytes    = $(if ($info -and $info.SharedBytes -gt 0) { [int64]$info.SharedBytes })
            DedicatedUsedBytes  = $(if ($mem) { [int64]$mem.DedicatedBytes } else { [int64]0 })
            SharedUsedBytes     = $(if ($mem) { [int64]$mem.SharedBytes } else { [int64]0 })
            EngineTypes         = $(if ($types.ContainsKey($id)) { $types[$id].ToArray() } else { [string[]]@() })
        }
    }
    [pscustomobject]@{
        Adapters     = @($adapters)
        Engines      = $reading.Engines.ToArray()
        Temperatures = @($script:PcMonitor.Temp.Readings)
    }
}

# --- View (pure) -----------------------------------------------------------------------------------
# Loops over many items (processes, GPU engine users, cores) are in MonitorMath; what is left
# here walks a few adapters and disks. The items in Cpu.Cores, Gpu.Engines and Processes are the
# C# types above ([PitCrew.MonitorCore]@{ Idle = 1; Kernel = 2; User = 0 } in a test).

function Get-PcCounterDelta($Before, $After) {
    # A counter that went backwards (reset, or an instance replaced by another) counts as nothing
    if ($null -eq $Before -or $null -eq $After) { return $null }
    $d = [double]$After - [double]$Before
    if ($d -lt 0) { return 0.0 }
    return $d
}

function ConvertTo-PcMonitorView($Before, $After) {
    $view = [pscustomobject]@{ Seconds = $null; Cpu = $null; System = $null; Memory = $null; Gpu = $null; Network = $null; Disks = $null; Processes = $null }
    if (-not $After) { return $view }
    $seconds = $null
    if ($Before -and $null -ne $Before.Time -and $null -ne $After.Time -and ([double]$After.Time - [double]$Before.Time) -gt 0) {
        $seconds = [double]$After.Time - [double]$Before.Time
    }
    $view.Seconds = $seconds
    # Without a usable earlier sample every rate is $null; what is read as it stands still shows
    $prior = if ($null -ne $seconds) { $Before } else { $null }
    $native = Initialize-PcMonitorNative

    $load = $null
    if ($native -and $prior -and $prior.Cpu -and $After.Cpu) {
        $load = Invoke-PcMonitorPart 'cpu view' { [PitCrew.MonitorMath]::CpuLoad(@($prior.Cpu.Cores), @($After.Cpu.Cores)) }
        if ($load) { $view.Cpu = [pscustomobject]@{ Percent = $load.Percent; Cores = $load.Cores; Count = $load.Cores.Count } }
    }
    $view.System = Invoke-PcMonitorPart 'system view' {
        $s = $After.System
        if ($s) { [pscustomobject]@{ Processes = [int]$s.Processes; Threads = [int]$s.Threads; Handles = [int]$s.Handles; UptimeSeconds = [int64]$s.UptimeSeconds } }
    }
    $view.Memory = Invoke-PcMonitorPart 'memory view' {
        $m = $After.Memory
        if ($m -and $m.TotalBytes -gt 0) {
            $used = [Math]::Max([int64]0, [int64]$m.TotalBytes - [int64]$m.AvailableBytes)
            [pscustomobject]@{
                TotalBytes = [int64]$m.TotalBytes; UsedBytes = $used; AvailableBytes = [int64]$m.AvailableBytes
                CommittedBytes = [int64]$m.CommittedBytes; CommitLimitBytes = [int64]$m.CommitLimitBytes
                Percent = [PitCrew.MonitorMath]::Percent(100.0 * $used / $m.TotalBytes)
            }
        }
    }
    if ($native) { $view.Gpu = Invoke-PcMonitorPart 'gpu view' { ConvertTo-PcGpuView $prior.Gpu $After.Gpu $seconds $After.Time } }
    $view.Network = Invoke-PcMonitorPart 'network view' {
        if ($null -eq $After.Network) { return }
        $old = @{}
        foreach ($a in @($prior.Network)) { if ($a) { $old[[string]$a.Id] = $a } }
        $list = foreach ($a in @($After.Network)) {
            if (-not $a) { continue }
            $p = $old[[string]$a.Id]
            $in = if ($p) { Get-PcCounterDelta $p.ReceivedBytes $a.ReceivedBytes }
            $out = if ($p) { Get-PcCounterDelta $p.SentBytes $a.SentBytes }
            [pscustomobject]@{
                Id = [string]$a.Id; Name = [string]$a.Name; Description = [string]$a.Description; Kind = [string]$a.Kind
                ReceivedBytesPerSec = $(if ($null -ne $in) { $in / $seconds })
                SentBytesPerSec     = $(if ($null -ne $out) { $out / $seconds })
                LinkBitsPerSec      = $(if ($a.LinkBitsPerSec -gt 0) { [int64]$a.LinkBitsPerSec })
            }
        }
        , @($list)
    }
    $view.Disks = Invoke-PcMonitorPart 'disks view' {
        if ($null -eq $After.Disks) { return }
        $old = @{}
        foreach ($d in @($prior.Disks)) { if ($d) { $old[[string]$d.Id] = $d } }
        $list = foreach ($d in @($After.Disks)) {
            if (-not $d) { continue }
            $p = $old[[string]$d.Id]
            $readBytes = if ($p) { Get-PcCounterDelta $p.ReadBytes $d.ReadBytes }
            $writeBytes = if ($p) { Get-PcCounterDelta $p.WriteBytes $d.WriteBytes }
            $idle = if ($p) { Get-PcCounterDelta $p.IdleTime $d.IdleTime }
            $number = $null
            $letters = ''
            if ([string]$d.Id -match '^(\d+)\s*(.*)$') { $number = [int]$Matches[1]; $letters = $Matches[2].Trim() }
            [pscustomobject]@{
                Id = [string]$d.Id; Number = $number; Letters = $letters
                ReadBytesPerSec  = $(if ($null -ne $readBytes) { $readBytes / $seconds })
                WriteBytesPerSec = $(if ($null -ne $writeBytes) { $writeBytes / $seconds })
                # Idle time is in 100 ns
                ActivePercent    = $(if ($null -ne $idle) { [int][Math]::Round([Math]::Min(100.0, [Math]::Max(0.0, 100.0 - 100.0 * $idle / ($seconds * 1e7)))) })
            }
        }
        , @($list)
    }
    if ($native -and $prior -and $null -ne $prior.Processes -and $null -ne $After.Processes) {
        $view.Processes = Invoke-PcMonitorPart 'processes view' {
            # Shares of all processors together: their time over the interval from the per-core
            # times, or wall time times the number of processors when those are missing
            $total = if ($load) { $load.TotalTime } else {
                $count = if ($After.Processors -gt 0) { [int]$After.Processors } elseif ($After.Cpu) { @($After.Cpu.Cores).Count } else { 0 }
                $seconds * 1e7 * $count
            }
            , @([PitCrew.MonitorMath]::TopProcesses(@($prior.Processes), @($After.Processes), $total, $script:PcMonitorTopCount))
        }
    }
    return $view
}

function ConvertTo-PcGpuView($Before, $After, $Seconds, $Now) {
    # No card left (a virtual machine with only Microsoft's software adapter, say) is "no GPU"
    if (-not $After -or @($After.Adapters | Where-Object { $_ }).Count -eq 0) { return }
    $loads = @{}
    if ($Before -and $null -ne $Seconds) {
        foreach ($l in [PitCrew.MonitorMath]::EngineLoads(@($Before.Engines), @($After.Engines), $Seconds)) { $loads["$($l.Adapter)|$($l.Type)"] = $l.Percent }
    }
    $readings = @(foreach ($r in @($After.Temperatures)) { if ($r -and $null -ne $r.ReadAt -and ($Now - $r.ReadAt) -le $script:PcMonitorTempMaxAge) { $r } })
    $list = foreach ($a in @($After.Adapters)) {
        if (-not $a) { continue }
        $has = @{}
        foreach ($type in @($a.EngineTypes)) { $has[[PitCrew.MonitorMath]::EngineTypeId($type)] = $true }
        $engines = foreach ($type in $script:PcMonitorEngineOrder) {
            if (-not $has.ContainsKey($type)) { continue }
            $percent = if ($null -ne $Seconds) { if ($loads.ContainsKey("$($a.Id)|$type")) { $loads["$($a.Id)|$type"] } else { 0 } }
            [pscustomobject]@{ Type = $type; Percent = $percent }
        }
        $busiest = if ($null -ne $Seconds) { if ($loads.ContainsKey("$($a.Id)|*")) { $loads["$($a.Id)|*"] } else { 0 } }
        # A reading is matched by name, and only when that name is one card's alone
        $temperature = $null
        if ($a.Name) {
            $sameName = @(foreach ($o in @($After.Adapters)) { if ($o -and $o.Name -eq $a.Name) { $o } })
            $mine = @(foreach ($r in $readings) { if ($r.Name -eq $a.Name) { $r } })
            if ($sameName.Count -eq 1 -and $mine.Count -eq 1) { $temperature = [int]$mine[0].Celsius }
        }
        [pscustomobject]@{
            Id = [string]$a.Id; Name = $(if ($a.Name) { [string]$a.Name }); Percent = $busiest; Engines = @($engines)
            DedicatedUsedBytes = [int64]$a.DedicatedUsedBytes; SharedUsedBytes = [int64]$a.SharedUsedBytes
            DedicatedTotalBytes = $(if ($a.DedicatedTotalBytes -gt 0) { [int64]$a.DedicatedTotalBytes })
            SharedTotalBytes = $(if ($a.SharedTotalBytes -gt 0) { [int64]$a.SharedTotalBytes })
            TemperatureC = $temperature
        }
    }
    , @($list)
}

# --- Texts for the page --------------------------------------------------------------------------

function Get-PcMonitorEngineLabel([string]$Type) {
    switch -CaseSensitive ($Type) {
        '3d' { return Get-PcText 'monitor.engine.3d' }
        'copy' { return Get-PcText 'monitor.engine.copy' }
        'videoDecode' { return Get-PcText 'monitor.engine.videoDecode' }
        'videoEncode' { return Get-PcText 'monitor.engine.videoEncode' }
        'compute' { return Get-PcText 'monitor.engine.compute' }
    }
    return $Type
}

function Format-PcMonitorRate($BytesPerSecond) {
    if ($null -eq $BytesPerSecond) { return Get-PcText 'monitor.waiting' }
    Get-PcText 'monitor.rate' -FormatArgs (Format-PcBytes ([int64][Math]::Round($BytesPerSecond)))
}

function Format-PcMonitorUptime([int64]$Seconds) {
    $t = [TimeSpan]::FromSeconds([Math]::Max(0, $Seconds))
    Get-PcText 'monitor.uptime' -FormatArgs $t.Days, $t.Hours, $t.Minutes
}
