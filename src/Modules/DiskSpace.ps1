# Disk space: what each folder takes, so people can find what fills a drive. Read only: nothing
# here deletes, moves or changes a file. The page shows sizes and, on request, opens Explorer.
#
# The walk is done in C# with FindFirstFileEx: a full C: drive holds about a million files, which
# the PowerShell cmdlets take many minutes to list, and Get-ChildItem -Recurse in Windows
# PowerShell 5.1 follows junctions. Sizes are logical sizes (what Explorer shows as "Size"); a
# file with several hard links (common in C:\Windows\WinSxS) is counted once per link.

if (-not ('PitCrew.DiskNode' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
namespace PitCrew {
    public class DiskNode {
        string path;
        public DiskNode() { Children = new List<DiskNode>(0); }
        internal DiskNode(string name, DiskNode parent) : this() { Name = name; Parent = parent; }
        public string Name { get; set; }
        // Built from the parents when asked: a C: drive has hundreds of thousands of folders, and
        // keeping every full path would about double the memory the tree takes
        public string Path {
            get {
                if (path != null) return path;
                var names = new List<string>();
                DiskNode n = this;
                while (n != null && n.path == null) { names.Add(n.Name); n = n.Parent; }
                var sb = new StringBuilder(n == null ? "" : n.path);
                for (int i = names.Count - 1; i >= 0; i--) {
                    if (sb.Length > 0 && sb[sb.Length - 1] != '\\') sb.Append('\\');
                    sb.Append(names[i]);
                }
                return sb.ToString();
            }
            set { path = value; }
        }
        public DiskNode Parent { get; private set; }
        // Logical size of everything inside, cloud-only files left out
        public long Bytes { get; set; }
        // Files directly in this folder
        public long OwnFilesBytes { get; set; }
        public long OwnFiles { get; set; }
        // Everything inside, at any depth
        public long Files { get; set; }
        public long Folders { get; set; }
        public long CloudBytes { get; set; }
        // This folder could not be listed (access denied or a read error)
        public bool Denied { get; set; }
        // Subfolders only, largest first once the scan ends
        public List<DiskNode> Children { get; private set; }
        public override string ToString() { return Path; }
    }

    public class DiskFile {
        public string Path { get; set; }
        public string Name { get; set; }
        public long Bytes { get; set; }
        public DateTime ModifiedUtc { get; set; }
    }

    public class DiskCategory {
        public string Id { get; set; }
        public long Bytes { get; set; }
        public long Files { get; set; }
    }

    public class DiskScanResult {
        public DiskNode Root { get; set; }
        public List<DiskFile> TopFiles { get; set; }
        public List<DiskCategory> Categories { get; set; }
        public long Files { get; set; }
        public long Folders { get; set; }
        public long Denied { get; set; }
        public long CloudBytes { get; set; }
        public bool Cancelled { get; set; }
        public double Seconds { get; set; }
    }

    public static class DiskScanner {
        // How often the page hears about progress. Public so the tests can make a small tree report.
        public static int ProgressEveryFiles = 2000;
        public static int ProgressMinMs = 250;

        public static readonly string[] CategoryIds = { "video", "image", "audio", "document", "archive", "program", "diskimage", "other" };
        static readonly Dictionary<string, int> Extensions = BuildExtensions();

        const uint ATTR_DIRECTORY = 0x10, ATTR_REPARSE = 0x400, ATTR_OFFLINE = 0x1000;
        const uint ATTR_RECALL_ON_OPEN = 0x40000, ATTR_RECALL_ON_DATA = 0x400000;
        // Reparse tags with this bit (junctions, mount points, symlinks) name another place
        const uint TAG_NAME_SURROGATE = 0x20000000;
        const int FIND_EX_INFO_BASIC = 1, FIND_FIRST_EX_LARGE_FETCH = 2;
        const int ERROR_FILE_NOT_FOUND = 2, ERROR_ACCESS_DENIED = 5, ERROR_NO_MORE_FILES = 18;
        static readonly IntPtr INVALID_HANDLE = new IntPtr(-1);

        // WIN32_FIND_DATAW; the FILETIMEs are split in two so nothing gets 8-byte padding
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct FindData {
            public uint Attributes;
            public uint CreatedLow, CreatedHigh, AccessedLow, AccessedHigh, WrittenLow, WrittenHigh;
            public uint SizeHigh, SizeLow;
            public uint ReparseTag, Reserved1;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string ShortName;
        }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr FindFirstFileExW(string name, int infoLevel, out FindData data, int searchOp, IntPtr filter, int flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool FindNextFileW(IntPtr handle, out FindData data);
        [DllImport("kernel32.dll")]
        static extern bool FindClose(IntPtr handle);

        static Dictionary<string, int> BuildExtensions() {
            string[] lists = {
                "mp4 mkv avi mov wmv webm m4v mpg mpeg flv m2ts 3gp vob",
                "jpg jpeg png gif bmp tif tiff webp heic heif raw cr2 cr3 nef arw dng psd",
                "mp3 wav flac aac m4a ogg opus wma aif aiff",
                "pdf doc docx xls xlsx ppt pptx odt ods odp rtf txt csv epub",
                "zip rar 7z tar gz tgz bz2 xz zst cab",
                // Not .sys: pagefile.sys and hiberfil.sys alone can be tens of GB, and they are not programs
                "exe dll msi msp msix msixbundle appx appxbundle ocx cpl drv",
                "iso img vhd vhdx avhdx wim esd vmdk vdi qcow2"
            };
            var map = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            for (int i = 0; i < lists.Length; i++) foreach (string e in lists[i].Split(' ')) map[e] = i;
            return map;
        }

        static int CategoryOf(string name) {
            int dot = name.LastIndexOf('.');
            int found;
            if (dot >= 0 && dot < name.Length - 1 && Extensions.TryGetValue(name.Substring(dot + 1), out found)) return found;
            return CategoryIds.Length - 1;
        }

        // The same text as Format-PcBytes in Cleanup.ps1, in the current culture
        public static string FormatBytes(long bytes) {
            if (bytes >= 1073741824L) return String.Format(CultureInfo.CurrentCulture, "{0:N1} GB", bytes / 1073741824.0);
            if (bytes >= 1048576L) return String.Format(CultureInfo.CurrentCulture, "{0:N0} MB", bytes / 1048576.0);
            if (bytes >= 1024L) return String.Format(CultureInfo.CurrentCulture, "{0:N0} KB", bytes / 1024.0);
            return bytes.ToString(CultureInfo.InvariantCulture) + " B";
        }

        static bool IsTrue(object value) {
            if (value == null) return false;
            if (value is bool) return (bool)value;
            // A value PowerShell left wrapped still prints as True
            bool parsed;
            return bool.TryParse(value.ToString(), out parsed) && parsed;
        }

        static void Report(IDictionary sync, string statusFormat, long files, long bytes, long expectedBytes) {
            if (!String.IsNullOrEmpty(statusFormat)) {
                // A broken translation must not stop the scan
                try { sync["Status"] = String.Format(CultureInfo.CurrentCulture, statusFormat, files, FormatBytes(bytes)); }
                catch (FormatException) { }
            }
            // Never 100 before the end: logical sizes rarely add up to the used space exactly
            if (expectedBytes > 0) sync["Percent"] = (int)Math.Min(99.0, Math.Floor(bytes * 100.0 / expectedBytes));
        }

        static int BySize(DiskNode a, DiskNode b) {
            int c = b.Bytes.CompareTo(a.Bytes);
            return c != 0 ? c : String.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase);
        }

        // A sorted copy, largest first. Sort-Object takes about half a second on the 25,000
        // folders of WinSxS, too slow for the page to call on every click.
        public static List<DiskNode> SortedBySize(IEnumerable<DiskNode> nodes) {
            var copy = new List<DiskNode>(nodes);
            copy.Sort(BySize);
            return copy;
        }

        public static DiskScanResult Scan(string root, IDictionary sync, string statusFormat, long expectedBytes, int topFiles) {
            if (String.IsNullOrEmpty(root)) throw new ArgumentException("No folder to scan");
            string full = System.IO.Path.GetFullPath(root);
            if (full.Length < 3 || full[1] != ':' || full[2] != '\\') throw new ArgumentException("Not a local folder path: " + root);
            if (!System.IO.Directory.Exists(full)) throw new System.IO.DirectoryNotFoundException("Folder not found: " + full);
            full = full.Length > 3 ? full.TrimEnd('\\') : full;

            var watch = Stopwatch.StartNew();
            var rootNode = new DiskNode(full.Length == 3 ? full : System.IO.Path.GetFileName(full), null);
            rootNode.Path = full;
            var top = new List<DiskFile>();
            long[] catBytes = new long[CategoryIds.Length], catFiles = new long[CategoryIds.Length];
            // Folders in the order they were read: walked backwards, every child comes before its parent
            var visited = new List<DiskNode>();
            // An explicit stack, not recursion: a deep tree can't overflow it
            var pending = new Stack<KeyValuePair<DiskNode, string>>();
            pending.Push(new KeyValuePair<DiskNode, string>(rootNode, full));
            long files = 0, localBytes = 0, denied = 0, nextReport = ProgressEveryFiles, lastReportMs = long.MinValue / 2;
            bool cancelled = false;

            while (pending.Count > 0 && !cancelled) {
                if (sync != null && IsTrue(sync["Cancel"])) { cancelled = true; break; }
                var item = pending.Pop();
                DiskNode node = item.Key;
                string dir = item.Value;
                string prefix = dir.EndsWith("\\") ? dir : dir + "\\";
                visited.Add(node);
                FindData fd;
                // \\?\ lifts the 260-character limit (deep node_modules folders) and keeps names
                // that end in a dot or a space exactly as they are
                IntPtr h = FindFirstFileExW(@"\\?\" + prefix + "*", FIND_EX_INFO_BASIC, out fd, 0, IntPtr.Zero, FIND_FIRST_EX_LARGE_FETCH);
                if (h == INVALID_HANDLE) {
                    int error = Marshal.GetLastWin32Error();
                    // Only "access denied" is what administrator rights would open; other errors (a cloud
                    // provider that is not running, say) leave the folder unread without blaming rights
                    if (error == ERROR_ACCESS_DENIED) { node.Denied = true; denied++; }
                    continue;
                }
                try {
                    do {
                        uint attributes = fd.Attributes;
                        // Only junctions, mount points and symlinks count as links. OneDrive folders
                        // and files are reparse points too (cloud tags), but they are real local items.
                        bool link = (attributes & ATTR_REPARSE) != 0 && (fd.ReparseTag & TAG_NAME_SURROGATE) != 0;
                        string name = fd.Name;
                        if ((attributes & ATTR_DIRECTORY) != 0) {
                            if (name == "." || name == "..") continue;
                            // Following a link would loop (Application Data points at its own
                            // parent) or count the same files twice
                            if (link) continue;
                            var child = new DiskNode(name, node);
                            node.Children.Add(child);
                            node.Folders++;
                            // A OneDrive folder whose contents are only in the cloud: opening it would make
                            // OneDrive fetch its listing from the internet, so it is counted, not entered
                            if ((attributes & ATTR_RECALL_ON_OPEN) != 0) continue;
                            pending.Push(new KeyValuePair<DiskNode, string>(child, prefix + name));
                            continue;
                        }
                        files++;
                        node.OwnFiles++;
                        node.Files++;
                        long size = ((long)fd.SizeHigh << 32) | fd.SizeLow;
                        if ((attributes & (ATTR_OFFLINE | ATTR_RECALL_ON_OPEN | ATTR_RECALL_ON_DATA)) != 0) {
                            // Cloud-only (OneDrive "files on demand"): a size, but no local space
                            node.CloudBytes += size;
                        } else {
                            // A symlink to a file is counted where the file really is
                            if (link) size = 0;
                            node.Bytes += size;
                            node.OwnFilesBytes += size;
                            localBytes += size;
                            int category = CategoryOf(name);
                            catBytes[category] += size;
                            catFiles[category]++;
                            if (topFiles > 0 && size > 0 && (top.Count < topFiles || size > top[top.Count - 1].Bytes)) {
                                long written = ((long)fd.WrittenHigh << 32) | fd.WrittenLow;
                                var file = new DiskFile {
                                    Path = prefix + name, Name = name, Bytes = size,
                                    ModifiedUtc = written >= 0 && written <= DateTime.MaxValue.ToFileTimeUtc() ? DateTime.FromFileTimeUtc(written) : DateTime.MinValue
                                };
                                int at = 0;
                                while (at < top.Count && top[at].Bytes >= size) at++;
                                top.Insert(at, file);
                                if (top.Count > topFiles) top.RemoveAt(top.Count - 1);
                            }
                        }
                        if (sync != null && files >= nextReport) {
                            nextReport = files + Math.Max(1, ProgressEveryFiles);
                            long ms = watch.ElapsedMilliseconds;
                            if (ms - lastReportMs >= ProgressMinMs) {
                                lastReportMs = ms;
                                if (IsTrue(sync["Cancel"])) { cancelled = true; break; }
                                Report(sync, statusFormat, files, localBytes, expectedBytes);
                            }
                        }
                    } while (FindNextFileW(h, out fd));
                    if (!cancelled) {
                        int error = Marshal.GetLastWin32Error();
                        // Listing stopped halfway: what was read stays; marked only when rights stopped it
                        if (error == ERROR_ACCESS_DENIED) { node.Denied = true; denied++; }
                    }
                } finally {
                    FindClose(h);
                }
            }

            // Totals bubble up from the deepest folders; also after a cancel, so the part that
            // was read is consistent
            for (int i = visited.Count - 1; i >= 0; i--) {
                DiskNode n = visited[i];
                n.Children.Sort(BySize);
                DiskNode p = n.Parent;
                if (p == null) continue;
                p.Bytes += n.Bytes;
                p.Files += n.Files;
                p.Folders += n.Folders;
                p.CloudBytes += n.CloudBytes;
            }

            var categories = new List<DiskCategory>();
            for (int i = 0; i < CategoryIds.Length; i++) {
                if (catFiles[i] > 0) categories.Add(new DiskCategory { Id = CategoryIds[i], Bytes = catBytes[i], Files = catFiles[i] });
            }
            categories.Sort(delegate (DiskCategory a, DiskCategory b) {
                int c = b.Bytes.CompareTo(a.Bytes);
                return c != 0 ? c : b.Files.CompareTo(a.Files);
            });
            watch.Stop();
            return new DiskScanResult {
                Root = rootNode, TopFiles = top, Categories = categories,
                Files = rootNode.Files, Folders = rootNode.Folders, Denied = denied, CloudBytes = rootNode.CloudBytes,
                Cancelled = cancelled, Seconds = watch.Elapsed.TotalSeconds
            };
        }
    }
}
'@
}

function Get-PcDrives {
    # Fixed local drives only: USB sticks, card readers and network drives are left to Explorer.
    # DriveInfo answers at once, where WMI can take seconds.
    $system = ([string]$env:SystemDrive).ToUpperInvariant()
    $drives = foreach ($d in [IO.DriveInfo]::GetDrives()) {
        try {
            if ($d.DriveType -ne [IO.DriveType]::Fixed -or -not $d.IsReady) { continue }
            $total = [int64]$d.TotalSize
            $free = [int64]$d.AvailableFreeSpace
            $used = [Math]::Max([int64]0, $total - $free)
            $letter = $d.Name.Substring(0, 2).ToUpperInvariant()
            [pscustomobject]@{
                Letter     = $letter
                Root       = $d.Name
                Label      = [string]$d.VolumeLabel
                FileSystem = [string]$d.DriveFormat
                TotalBytes = $total
                FreeBytes  = $free
                UsedBytes  = $used
                Percent    = if ($total -gt 0) { [int][Math]::Min(100, [Math]::Round(100.0 * $used / $total)) } else { 0 }
                IsSystem   = $letter -eq $system
            }
        } catch {
            # A volume that stops answering (locked, being removed) is left out, not an error
            Write-PcLog "Disk space: skipped drive $($d.Name): $($_.Exception.Message)" 'Warn'
        }
    }
    @($drives) | Sort-Object @{ Expression = { -not $_.IsSystem } }, Letter
}

function Resolve-PcScanPath([string]$Path, [switch]$AllowFile) {
    # Local drive-letter paths only. A network share is not this PC's disk and is slow to read;
    # device paths (\\?\, \\.\) skip the checks Windows makes on ordinary names. A second colon
    # would name an alternate data stream, a quote would break Explorer's argument.
    if ($Path -notmatch '^[A-Za-z]:\\' -or $Path.IndexOf(':', 2) -ge 0 -or $Path -match '["*?<>|]') {
        throw "Not a local folder path: $Path"
    }
    $full = [IO.Path]::GetFullPath($Path)
    if ($full.Length -gt 3) { $full = $full.TrimEnd('\') }
    if ((New-Object IO.DriveInfo ($full.Substring(0, 2))).DriveType -eq [IO.DriveType]::Network) {
        throw "Not a local folder path: $Path"
    }
    $found = (Test-Path -LiteralPath $full -PathType Container) -or ($AllowFile -and (Test-Path -LiteralPath $full -PathType Leaf))
    if (-not $found) { throw (Get-PcText 'disk.notFound' -FormatArgs $full) }
    return $full
}

function Invoke-PcDiskScan {
    # Reads the folder tree under -Path. With -Sync (a synchronized hashtable shared with the
    # page), writes Status and Percent while it runs and stops early when Cancel is set to true.
    param([Parameter(Mandatory)][string]$Path, [Collections.IDictionary]$Sync, [int]$TopFiles = 30)
    $full = Resolve-PcScanPath $Path
    # Progress as a share of the used space, which only means something for a whole drive
    $expected = [int64]0
    if ($full.Length -eq 3) {
        try {
            $d = New-Object IO.DriveInfo ($full)
            $expected = [int64]$d.TotalSize - [int64]$d.TotalFreeSpace
        } catch { $expected = [int64]0 }
    }
    $r = [PitCrew.DiskScanner]::Scan($full, $Sync, (Get-PcText 'disk.scanning'), $expected, $TopFiles)
    Write-PcLog ('Disk space: read {0}: {1} files, {2} folders, {3} not readable, {4:N1} s{5}' -f $full, $r.Files, $r.Folders, $r.Denied, $r.Seconds, $(if ($r.Cancelled) { ', cancelled' } else { '' }))
    [pscustomobject]@{
        Root       = $r.Root
        TopFiles   = @($r.TopFiles | ForEach-Object {
                [pscustomobject]@{ Path = $_.Path; Name = $_.Name; Bytes = $_.Bytes; Modified = $_.ModifiedUtc.ToLocalTime() }
            })
        Categories = @($r.Categories | ForEach-Object { [pscustomobject]@{ Id = $_.Id; Bytes = $_.Bytes; Files = $_.Files } })
        Files      = $r.Files
        Folders    = $r.Folders
        Denied     = $r.Denied
        CloudBytes = $r.CloudBytes
        Cancelled  = $r.Cancelled
        Seconds    = $r.Seconds
    }
}

function Get-PcShare([int64]$Part, [int64]$Whole) {
    if ($Whole -le 0) { return [double]0 }
    return [double](100.0 * $Part / $Whole)
}

function ConvertTo-PcFolderRows {
    # The rows the page lists for one folder, largest first: its biggest subfolders, one row for
    # the files lying directly in it, and the remaining subfolders summed into a last row
    param([Parameter(Mandatory)]$Node, [int]$Max = 30)
    $children = [PitCrew.DiskScanner]::SortedBySize($Node.Children)
    $shown = [Math]::Min([Math]::Max(0, $Max), $children.Count)
    $rows = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $shown; $i++) {
        $c = $children[$i]
        $rows.Add([pscustomobject]@{
                Name = $c.Name; Path = $c.Path; Bytes = [int64]$c.Bytes; Percent = Get-PcShare $c.Bytes $Node.Bytes
                Files = [int64]$c.Files; Folders = [int64]$c.Folders; Denied = [bool]$c.Denied; Kind = 'folder'
                # The folder itself, so the page can open it without searching thousands of siblings
                Node = $c
            })
    }
    if ($Node.OwnFilesBytes -gt 0) {
        $own = [pscustomobject]@{
            Name = Get-PcText 'disk.filesHere'; Path = $Node.Path; Bytes = [int64]$Node.OwnFilesBytes
            Percent = Get-PcShare $Node.OwnFilesBytes $Node.Bytes; Files = [int64]$Node.OwnFiles; Folders = [int64]0; Denied = $false; Kind = 'files'
        }
        $at = 0
        while ($at -lt $rows.Count -and $rows[$at].Bytes -ge $own.Bytes) { $at++ }
        $rows.Insert($at, $own)
    }
    $rest = $children.Count - $shown
    if ($rest -gt 0) {
        $bytes = [int64]0; $files = [int64]0; $folders = [int64]$rest; $denied = $false
        for ($i = $shown; $i -lt $children.Count; $i++) {
            $c = $children[$i]
            $bytes += $c.Bytes; $files += $c.Files; $folders += $c.Folders
            if ($c.Denied) { $denied = $true }
        }
        $rows.Add([pscustomobject]@{
                Name = Get-PcText 'disk.others' -FormatArgs $rest; Path = $Node.Path; Bytes = $bytes; Percent = Get-PcShare $bytes $Node.Bytes
                Files = $files; Folders = $folders; Denied = $denied; Kind = 'others'
            })
    }
    $rows
}

function ConvertTo-PcCategoryRows {
    # What kinds of files take the space, as a share of everything the scan read
    param([Parameter(Mandatory)]$Result)
    $categories = @($Result.Categories | Sort-Object @{ Expression = 'Bytes'; Descending = $true }, @{ Expression = 'Files'; Descending = $true })
    $total = [int64]0
    foreach ($c in $categories) { $total += $c.Bytes }
    foreach ($c in $categories) {
        [pscustomobject]@{
            Id = $c.Id; Label = Get-PcText "disk.cat.$($c.Id)"; Bytes = [int64]$c.Bytes; Files = [int64]$c.Files
            Percent = Get-PcShare $c.Bytes $total
        }
    }
}

function Open-PcInExplorer {
    # Shows a folder, or a file selected in its folder. Explorer only displays it: the target is
    # never run or opened. Run elevated, explorer.exe hands the request to the user's own shell.
    param([Parameter(Mandatory)][string]$Path, [switch]$Select)
    Assert-PcRealSystem 'open Explorer'
    $full = Resolve-PcScanPath $Path -AllowFile
    # A drive root stays unquoted: "C:\" would end in an escaped quote
    $quoted = if ($full.Length -eq 3) { $full } else { '"' + $full + '"' }
    $argument = if ($Select -or -not (Test-Path -LiteralPath $full -PathType Container)) { "/select,$quoted" } else { $quoted }
    # The known-folder API, not $env:windir: PitCrew runs as administrator, and environment
    # variables can be redirected per user
    $explorer = Join-Path ([Environment]::GetFolderPath('Windows')) 'explorer.exe'
    $process = [Diagnostics.Process]::Start($explorer, $argument)
    if ($process) { $process.Dispose() }
}
