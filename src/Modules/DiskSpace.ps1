# Disk space: what each folder takes, so people can find what fills a drive. Read only: nothing
# here deletes, moves or changes a file. The page shows sizes and, on request, opens Explorer.
#
# The walk is done in C# with FindFirstFileEx: a full C: drive holds about a million files, which
# the PowerShell cmdlets take many minutes to list, and Get-ChildItem -Recurse in Windows
# PowerShell 5.1 follows junctions. Sizes are logical sizes (what Explorer shows as "Size"); a
# file with several hard links (common in C:\Windows\WinSxS) is counted once per link.
#
# Also here: the treemap of a folder of a reading, duplicate files (found by content, read only;
# the page only offers to show them in Explorer), and a snapshot of a reading the person started,
# to compare the next one with. Those snapshots, in PitCrew's own data folder, are the only thing
# this file ever writes.

if (-not ('PitCrew.DiskNode' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Win32.SafeHandles;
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

    // One block of the treemap. Folders carry their node, so a click can open it in the page the
    // same way a row does; the files lying directly in a folder and the "other" block carry the
    // folder that holds them (ParentNode) and its path.
    public class TreemapRect {
        public double X { get; set; }
        public double Y { get; set; }
        public double W { get; set; }
        public double H { get; set; }
        public string Path { get; set; }
        public string Name { get; set; }
        public long Bytes { get; set; }
        // 0 for what lies directly in the folder the map is drawn for, 1 one level down...
        public int Depth { get; set; }
        public bool IsFile { get; set; }
        public bool IsOther { get; set; }
        // How many folders and file blocks an "other" block holds (1 for the rest)
        public int Count { get; set; }
        public DiskNode Node { get; set; }
        public DiskNode ParentNode { get; set; }
    }

    // A squarified treemap (Bruls, Huizing and van Wijk), made of leaves only: a folder that gets
    // opened up is replaced by its own pieces, so no two blocks overlap, together they cover the
    // whole box, and each block's area is its share of the bytes. Nothing here reads the disk.
    public static class Treemap {
        class Item {
            public long Bytes;
            public DiskNode Node;
            public bool IsFile, IsOther;
            public int Count;
            public string Name;
        }

        static int Kind(Item i) { return i.IsOther ? 2 : i.IsFile ? 1 : 0; }

        static int ByBytes(Item a, Item b) {
            int c = b.Bytes.CompareTo(a.Bytes);
            if (c != 0) return c;
            c = Kind(a).CompareTo(Kind(b));
            return c != 0 ? c : String.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase);
        }

        // Largest first; then the outer levels, then by name and place, so the order never depends on chance
        static int ByOrder(TreemapRect a, TreemapRect b) {
            int c = b.Bytes.CompareTo(a.Bytes);
            if (c == 0) c = a.Depth.CompareTo(b.Depth);
            if (c == 0) c = String.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase);
            if (c == 0) c = a.Y.CompareTo(b.Y);
            if (c == 0) c = a.X.CompareTo(b.X);
            return c;
        }

        // The pieces of one folder for a box of the given area: its subfolders and the files lying
        // in it, largest first. Pieces smaller than minArea are merged into one "other" block (a
        // single small one stays itself), and so are the smallest ones past the budget.
        static List<Item> Pieces(DiskNode node, double area, double minArea, int budget, string filesLabel) {
            var all = new List<Item>();
            long total = 0;
            if (node.OwnFilesBytes > 0) {
                all.Add(new Item { Bytes = node.OwnFilesBytes, IsFile = true, Count = 1, Name = filesLabel ?? "" });
                total += node.OwnFilesBytes;
            }
            foreach (DiskNode c in node.Children) {
                if (c.Bytes <= 0) continue;
                all.Add(new Item { Bytes = c.Bytes, Node = c, Count = 1, Name = c.Name ?? "" });
                total += c.Bytes;
            }
            var pieces = new List<Item>();
            if (total <= 0) return pieces;
            all.Sort(ByBytes);
            int keep = all.Count;
            for (int i = 0; i < all.Count; i++) {
                if (all[i].Bytes * (area / total) < minArea) { keep = i; break; }
            }
            if (all.Count - keep < 2) keep = all.Count;
            if (budget < 1) budget = 1;
            if (keep + (keep < all.Count ? 1 : 0) > budget) keep = budget - 1;
            for (int i = 0; i < keep; i++) pieces.Add(all[i]);
            if (keep < all.Count) {
                var other = new Item { IsOther = true, Count = all.Count - keep, Name = "" };
                for (int i = keep; i < all.Count; i++) other.Bytes += all[i].Bytes;
                pieces.Add(other);
                pieces.Sort(ByBytes);
            }
            return pieces;
        }

        static double Worst(double largest, double smallest, double sum, double side) {
            double sum2 = sum * sum, side2 = side * side;
            return Math.Max(side2 * largest / sum2, sum2 / (side2 * smallest));
        }

        // Places areas (largest first, adding up to w x h) in rows along the shorter side, each
        // row as long as it makes its blocks squarer. The last block of a row and the last row
        // take exactly what is left, so rounding never leaves a gap or crosses the edge.
        // Returns x, y, w, h for each area, in the same order.
        public static double[] Squarify(double[] areas, double x, double y, double w, double h) {
            int n = areas.Length;
            var r = new double[n * 4];
            double left = 0;
            foreach (double a in areas) left += a;
            int i = 0;
            while (i < n) {
                bool column = w >= h;
                double side = column ? h : w, across = column ? w : h;
                int j = i;
                double sum = 0, worst = double.MaxValue;
                while (j < n) {
                    double next = sum + areas[j];
                    double candidate = Worst(areas[i], areas[j], next, side);
                    if (j > i && candidate > worst) break;
                    worst = candidate;
                    sum = next;
                    j++;
                }
                double thick = j >= n || left <= 0 ? across : Math.Min(across, across * sum / left);
                double pos = column ? y : x, end = column ? y + h : x + w;
                for (int k = i; k < j; k++) {
                    double length = k == j - 1 ? end - pos : (sum > 0 ? side * areas[k] / sum : 0);
                    int at = k * 4;
                    if (column) { r[at] = x; r[at + 1] = pos; r[at + 2] = thick; r[at + 3] = length; }
                    else { r[at] = pos; r[at + 1] = y; r[at + 2] = length; r[at + 3] = thick; }
                    pos += length;
                }
                if (column) { x += thick; w = Math.Max(0, w - thick); } else { y += thick; h = Math.Max(0, h - thick); }
                left -= sum;
                i = j;
            }
            return r;
        }

        static void Place(DiskNode parent, List<Item> pieces, double x, double y, double w, double h, int depth,
                          List<TreemapRect> leaves, string otherFormat) {
            double total = 0;
            foreach (Item p in pieces) total += p.Bytes;
            if (total <= 0) return;
            var areas = new double[pieces.Count];
            for (int i = 0; i < areas.Length; i++) areas[i] = pieces[i].Bytes * (w * h / total);
            double[] r = Squarify(areas, x, y, w, h);
            for (int i = 0; i < pieces.Count; i++) {
                Item p = pieces[i];
                string name = p.Name;
                if (p.IsOther) {
                    // A broken translation must not stop the map
                    try { name = String.Format(CultureInfo.CurrentCulture, otherFormat ?? "{0}", p.Count); }
                    catch (FormatException) { name = otherFormat; }
                }
                leaves.Add(new TreemapRect {
                    X = r[i * 4], Y = r[i * 4 + 1], W = r[i * 4 + 2], H = r[i * 4 + 3],
                    Path = p.Node != null ? p.Node.Path : parent.Path, Name = name, Bytes = p.Bytes, Depth = depth,
                    IsFile = p.IsFile, IsOther = p.IsOther, Count = p.Count, Node = p.Node, ParentNode = parent
                });
            }
        }

        static bool Bigger(TreemapRect a, TreemapRect b) {
            if (a.Bytes != b.Bytes) return a.Bytes > b.Bytes;
            if (a.Depth != b.Depth) return a.Depth < b.Depth;
            int c = String.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase);
            if (c != 0) return c < 0;
            return a.Y < b.Y || (a.Y == b.Y && a.X < b.X);
        }

        // The children of node in a width x height box, then, largest first, each folder block with
        // room for two pieces of minArea opened up into its own pieces, while there are fewer than
        // maxRects blocks. Leaves only, largest first.
        public static List<TreemapRect> Layout(DiskNode node, double width, double height, int maxRects, double minArea,
                                               string filesLabel, string otherFormat) {
            var leaves = new List<TreemapRect>();
            if (node == null || !(width > 0) || !(height > 0) || Double.IsInfinity(width) || Double.IsInfinity(height)) return leaves;
            if (maxRects < 1) maxRects = 1;
            if (!(minArea > 0) || Double.IsInfinity(minArea)) minArea = 0;
            Place(node, Pieces(node, width * height, minArea, maxRects, filesLabel), 0, 0, width, height, 0, leaves, otherFormat);
            double minSide = Math.Max(1.0, Math.Sqrt(minArea)), minRoom = 2 * Math.Max(1.0, minArea);
            var tried = new HashSet<TreemapRect>();
            while (true) {
                int best = -1;
                for (int i = 0; i < leaves.Count; i++) {
                    TreemapRect r = leaves[i];
                    if (r.Node == null || tried.Contains(r) || r.W * r.H < minRoom || Math.Min(r.W, r.H) < minSide) continue;
                    if (best < 0 || Bigger(r, leaves[best])) best = i;
                }
                if (best < 0) break;
                TreemapRect leaf = leaves[best];
                tried.Add(leaf);
                List<Item> pieces = Pieces(leaf.Node, leaf.W * leaf.H, minArea, maxRects - leaves.Count + 1, filesLabel);
                // Only when it shows more than the folder already does: a subfolder, or two pieces or more
                if (pieces.Count == 0 || (pieces.Count == 1 && pieces[0].Node == null)) continue;
                leaves.RemoveAt(best);
                Place(leaf.Node, pieces, leaf.X, leaf.Y, leaf.W, leaf.H, leaf.Depth + 1, leaves, otherFormat);
            }
            leaves.Sort(ByOrder);
            return leaves;
        }
    }

    // The folders of the first two levels under a scanned root, kept by a disk snapshot
    public class DiskLevel {
        public string Path { get; set; }
        public int Depth { get; set; }
        public long Bytes { get; set; }
        public long Files { get; set; }
    }

    public static class DiskLevels {
        // Largest first, at most max of them. cut: the size of the largest folder left out, -1 when
        // none was. Paths are built only for the folders kept (a WinSxS has 25,000 subfolders).
        public static List<DiskLevel> Read(DiskNode root, int max, out long cut) {
            var found = new List<KeyValuePair<DiskNode, int>>();
            foreach (DiskNode c in root.Children) {
                found.Add(new KeyValuePair<DiskNode, int>(c, 1));
                foreach (DiskNode g in c.Children) found.Add(new KeyValuePair<DiskNode, int>(g, 2));
            }
            found.Sort(delegate (KeyValuePair<DiskNode, int> a, KeyValuePair<DiskNode, int> b) {
                int c = b.Key.Bytes.CompareTo(a.Key.Bytes);
                if (c == 0) c = a.Value.CompareTo(b.Value);
                return c != 0 ? c : String.Compare(a.Key.Name, b.Key.Name, StringComparison.OrdinalIgnoreCase);
            });
            if (max < 0) max = 0;
            cut = found.Count > max ? found[max].Key.Bytes : -1;
            var levels = new List<DiskLevel>(Math.Min(max, found.Count));
            for (int i = 0; i < found.Count && i < max; i++) {
                DiskNode n = found[i].Key;
                levels.Add(new DiskLevel { Path = n.Path, Depth = found[i].Value, Bytes = n.Bytes, Files = n.Files });
            }
            return levels;
        }
    }

    public class DuplicateGroup {
        public long Bytes { get; set; }
        // SHA-256 of the content, upper-case hex (as Get-FileHash prints it)
        public string Hash { get; set; }
        public List<string> Files { get; set; }
        // What all copies but one take: Bytes x (copies - 1)
        public long WastedBytes { get; set; }
    }

    public class DuplicateResult {
        public List<DuplicateGroup> Groups { get; set; }
        // Every file the walk listed, and of those the ones of minBytes or more kept on this PC
        public long Listed { get; set; }
        public long Files { get; set; }
        // Read at least in part (start and end), and read whole
        public long FilesHashed { get; set; }
        public long FullHashed { get; set; }
        // Could not be opened or read, or changed while being compared
        public long Skipped { get; set; }
        // Only in the cloud (OneDrive files on demand): never opened, reading would download them
        public long Cloud { get; set; }
        // Further names (hard links) of a file already counted: the same bytes, not a copy
        public long HardLinks { get; set; }
        public long Denied { get; set; }
        public long BytesRead { get; set; }
        // Stopped at maxFiles: groups past that point were not looked for
        public bool Capped { get; set; }
        public bool Cancelled { get; set; }
        public double Seconds { get; set; }
    }

    // Finds files with the same content, read only: files are opened for reading with every share
    // mode (nobody is locked out), nothing is written, moved or deleted. The walk follows the
    // scanner's rules: no junction, symlink or mount point is followed, a cloud-only folder is not
    // entered. Then: same size, then the same first and last 64 KB, then the same SHA-256.
    public static class DuplicateFinder {
        public static int ProgressEveryFiles = 2000;
        public static int ProgressMinMs = 250;
        // How much of a file is read between two looks at Cancel. Public so the tests can make it small.
        public static int CheckEveryBytes = 4 << 20;
        public const int PartBytes = 64 * 1024;
        const int ChunkBytes = 1 << 20;

        const uint ATTR_DIRECTORY = 0x10, ATTR_REPARSE = 0x400, ATTR_OFFLINE = 0x1000;
        const uint ATTR_RECALL_ON_OPEN = 0x40000, ATTR_RECALL_ON_DATA = 0x400000;
        const uint CLOUD_ONLY = ATTR_OFFLINE | ATTR_RECALL_ON_OPEN | ATTR_RECALL_ON_DATA;
        const uint TAG_NAME_SURROGATE = 0x20000000;
        const int FIND_EX_INFO_BASIC = 1, FIND_FIRST_EX_LARGE_FETCH = 2;
        const int ERROR_ACCESS_DENIED = 5;
        const uint GENERIC_READ = 0x80000000, FILE_READ_ATTRIBUTES = 0x80;
        // FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE
        const uint SHARE_ALL = 7;
        const uint OPEN_EXISTING = 3;
        const uint FLAG_SEQUENTIAL_SCAN = 0x08000000, FLAG_OPEN_REPARSE_POINT = 0x00200000;
        const int FILE_ATTRIBUTE_TAG_INFO = 9, FILE_ID_INFO = 18;
        static readonly IntPtr INVALID_HANDLE = new IntPtr(-1);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct FindData {
            public uint Attributes;
            public uint CreatedLow, CreatedHigh, AccessedLow, AccessedHigh, WrittenLow, WrittenHigh;
            public uint SizeHigh, SizeLow;
            public uint ReparseTag, Reserved1;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string ShortName;
        }
        // BY_HANDLE_FILE_INFORMATION
        [StructLayout(LayoutKind.Sequential)]
        struct HandleInfo {
            public uint Attributes;
            public uint CreatedLow, CreatedHigh, AccessedLow, AccessedHigh, WrittenLow, WrittenHigh;
            public uint VolumeSerial, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct AttributeTagInfo { public uint Attributes, ReparseTag; }
        // FILE_ID_INFO: 128-bit ids, which ReFS needs (its 64-bit index is not unique)
        [StructLayout(LayoutKind.Sequential)]
        struct IdInfo { public ulong VolumeSerial, IdLow, IdHigh; }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr FindFirstFileExW(string name, int infoLevel, out FindData data, int searchOp, IntPtr filter, int flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool FindNextFileW(IntPtr handle, out FindData data);
        [DllImport("kernel32.dll")]
        static extern bool FindClose(IntPtr handle);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle handle, out HandleInfo info);
        [DllImport("kernel32.dll", SetLastError = true, EntryPoint = "GetFileInformationByHandleEx")]
        static extern bool GetAttributeTagInfo(SafeFileHandle handle, int infoClass, out AttributeTagInfo info, uint size);
        [DllImport("kernel32.dll", SetLastError = true, EntryPoint = "GetFileInformationByHandleEx")]
        static extern bool GetIdInfo(SafeFileHandle handle, int infoClass, out IdInfo info, uint size);

        class Candidate { public string Path; public string Id; }

        class Progress {
            public IDictionary Sync;
            public string Format;
            public long Total, Done;
            public Stopwatch Watch;
            public long LastMs = long.MinValue / 2;
            public void Add(long bytes) {
                Done += bytes;
                if (Sync == null || Total <= 0) return;
                long ms = Watch.ElapsedMilliseconds;
                if (ms - LastMs < ProgressMinMs) return;
                LastMs = ms;
                // Never 100 before the end, like the scanner
                Sync["Percent"] = (int)Math.Min(99.0, Math.Floor(Done * 100.0 / Total));
                if (!String.IsNullOrEmpty(Format)) {
                    try { Sync["Status"] = String.Format(CultureInfo.CurrentCulture, Format, DiskScanner.FormatBytes(Done), DiskScanner.FormatBytes(Total)); }
                    catch (FormatException) { }
                }
            }
        }

        static bool IsCancelled(IDictionary sync) {
            if (sync == null) return false;
            object value = sync["Cancel"];
            if (value == null) return false;
            if (value is bool) return (bool)value;
            bool parsed;
            return bool.TryParse(value.ToString(), out parsed) && parsed;
        }

        static string Hex(byte[] hash) { return BitConverter.ToString(hash).Replace("-", ""); }

        static string IdOf(SafeFileHandle handle, HandleInfo info) {
            IdInfo id;
            if (GetIdInfo(handle, FILE_ID_INFO, out id, (uint)Marshal.SizeOf(typeof(IdInfo))))
                return id.VolumeSerial.ToString("X16") + id.IdHigh.ToString("X16") + id.IdLow.ToString("X16");
            return info.VolumeSerial.ToString("X8") + info.IndexHigh.ToString("X8") + info.IndexLow.ToString("X8");
        }

        // Which file a name stands for, opened for its attributes only (no data is read and no
        // link is followed). 0: a local file of the expected size, 1: only in the cloud, 2: can't be used.
        static int Identify(string path, long size, out string id) {
            id = null;
            using (SafeFileHandle h = CreateFileW(@"\\?\" + path, FILE_READ_ATTRIBUTES, SHARE_ALL, IntPtr.Zero, OPEN_EXISTING, FLAG_OPEN_REPARSE_POINT, IntPtr.Zero)) {
                if (h.IsInvalid) return 2;
                HandleInfo info;
                if (!GetFileInformationByHandle(h, out info)) return 2;
                if ((info.Attributes & CLOUD_ONLY) != 0) return 1;
                if ((info.Attributes & ATTR_DIRECTORY) != 0) return 2;
                if ((info.Attributes & ATTR_REPARSE) != 0) {
                    // Turned into a symlink since it was listed
                    AttributeTagInfo tag;
                    if (!GetAttributeTagInfo(h, FILE_ATTRIBUTE_TAG_INFO, out tag, 8) || (tag.ReparseTag & TAG_NAME_SURROGATE) != 0) return 2;
                }
                if ((((long)info.SizeHigh << 32) | info.SizeLow) != size) return 2;
                id = IdOf(h, info);
                return 0;
            }
        }

        // Opened for reading, only if it is still the file Identify saw (same id, same size, still local)
        static FileStream OpenData(Candidate f, long size) {
            SafeFileHandle h = CreateFileW(@"\\?\" + f.Path, GENERIC_READ, SHARE_ALL, IntPtr.Zero, OPEN_EXISTING, FLAG_SEQUENTIAL_SCAN, IntPtr.Zero);
            if (h.IsInvalid) { h.Dispose(); return null; }
            HandleInfo info;
            if (!GetFileInformationByHandle(h, out info) || (info.Attributes & CLOUD_ONLY) != 0 ||
                (((long)info.SizeHigh << 32) | info.SizeLow) != size || IdOf(h, info) != f.Id) {
                h.Dispose();
                return null;
            }
            return new FileStream(h, FileAccess.Read, 4096, false);
        }

        static bool ReadFully(FileStream fs, byte[] buffer, int offset, int count) {
            while (count > 0) {
                int n = fs.Read(buffer, offset, count);
                if (n <= 0) return false;
                offset += n;
                count -= n;
            }
            return true;
        }

        // The first and the last 64 KB (the whole file when it is no bigger than that), or null
        static string PartialHash(Candidate f, long size, byte[] buffer, DuplicateResult result) {
            try {
                using (FileStream fs = OpenData(f, size)) {
                    if (fs == null) return null;
                    int length;
                    if (size <= 2L * PartBytes) {
                        length = (int)size;
                        if (!ReadFully(fs, buffer, 0, length)) return null;
                    } else {
                        length = 2 * PartBytes;
                        if (!ReadFully(fs, buffer, 0, PartBytes)) return null;
                        fs.Seek(size - PartBytes, SeekOrigin.Begin);
                        if (!ReadFully(fs, buffer, PartBytes, PartBytes)) return null;
                    }
                    result.BytesRead += length;
                    using (var sha = new SHA256Cng()) return Hex(sha.ComputeHash(buffer, 0, length));
                }
            } catch (IOException) { return null; }
            catch (UnauthorizedAccessException) { return null; }
        }

        // SHA-256 of the whole file, or null; cancelled when Cancel was set partway
        static string FullHash(Candidate f, long size, byte[] buffer, DuplicateResult result, Progress progress, out bool cancelled) {
            cancelled = false;
            long remaining = size;
            try {
                using (FileStream fs = OpenData(f, size)) {
                    if (fs == null) return null;
                    using (var sha = new SHA256Cng()) {
                        int step = Math.Max(4096, Math.Min(buffer.Length, CheckEveryBytes));
                        long sinceCheck = 0;
                        while (remaining > 0) {
                            if (sinceCheck >= CheckEveryBytes) {
                                sinceCheck = 0;
                                if (IsCancelled(progress.Sync)) { cancelled = true; return null; }
                            }
                            int n = fs.Read(buffer, 0, (int)Math.Min(step, remaining));
                            if (n <= 0) return null;
                            sha.TransformBlock(buffer, 0, n, null, 0);
                            remaining -= n;
                            sinceCheck += n;
                            result.BytesRead += n;
                            progress.Add(n);
                        }
                        sha.TransformFinalBlock(buffer, 0, 0);
                        return Hex(sha.Hash);
                    }
                }
            } catch (IOException) { return null; }
            catch (UnauthorizedAccessException) { return null; }
            finally {
                // What was not read still counts as looked at, so the percentage ends where it should
                if (!cancelled && remaining > 0) progress.Add(remaining);
            }
        }

        static void AddGroup(DuplicateResult result, long size, string hash, List<Candidate> same) {
            var files = new List<string>(same.Count);
            foreach (Candidate c in same) files.Add(c.Path);
            files.Sort(StringComparer.OrdinalIgnoreCase);
            result.Groups.Add(new DuplicateGroup { Bytes = size, Hash = hash, Files = files, WastedBytes = size * (files.Count - 1) });
        }

        // One size: who is who (hard links count once), the start and end of each, then the whole
        // content where those match. False when Cancel stopped it; groups found before stay.
        static bool CompareSize(long size, List<string> paths, DuplicateResult result, Progress progress, byte[] part, byte[] chunk) {
            paths.Sort(StringComparer.OrdinalIgnoreCase);
            var files = new List<Candidate>();
            var ids = new HashSet<string>(StringComparer.Ordinal);
            foreach (string path in paths) {
                if (IsCancelled(progress.Sync)) return false;
                string id;
                int state = Identify(path, size, out id);
                if (state == 1) { result.Cloud++; progress.Add(size); continue; }
                if (state == 2) { result.Skipped++; progress.Add(size); continue; }
                if (!ids.Add(id)) { result.HardLinks++; progress.Add(size); continue; }
                files.Add(new Candidate { Path = path, Id = id });
            }
            if (files.Count < 2) { progress.Add(size * files.Count); return true; }

            bool whole = size <= 2L * PartBytes;
            var byPart = new Dictionary<string, List<Candidate>>(StringComparer.Ordinal);
            var order = new List<string>();
            foreach (Candidate f in files) {
                if (IsCancelled(progress.Sync)) return false;
                string hash = PartialHash(f, size, part, result);
                if (hash == null) { result.Skipped++; progress.Add(size); continue; }
                result.FilesHashed++;
                if (whole) progress.Add(size);
                List<Candidate> list;
                if (!byPart.TryGetValue(hash, out list)) { list = new List<Candidate>(); byPart[hash] = list; order.Add(hash); }
                list.Add(f);
            }
            foreach (string key in order) {
                List<Candidate> same = byPart[key];
                if (same.Count < 2) { if (!whole) progress.Add(size); continue; }
                // A small file was read whole: its first look is already its full hash
                if (whole) { AddGroup(result, size, key, same); continue; }
                var byFull = new Dictionary<string, List<Candidate>>(StringComparer.Ordinal);
                var fullOrder = new List<string>();
                foreach (Candidate f in same) {
                    if (IsCancelled(progress.Sync)) return false;
                    bool cancelled;
                    string hash = FullHash(f, size, chunk, result, progress, out cancelled);
                    if (cancelled) return false;
                    if (hash == null) { result.Skipped++; continue; }
                    result.FullHashed++;
                    List<Candidate> list;
                    if (!byFull.TryGetValue(hash, out list)) { list = new List<Candidate>(); byFull[hash] = list; fullOrder.Add(hash); }
                    list.Add(f);
                }
                foreach (string hash in fullOrder) if (byFull[hash].Count > 1) AddGroup(result, size, hash, byFull[hash]);
            }
            return true;
        }

        public static DuplicateResult Find(string root, long minBytes, int maxFiles, IDictionary sync, string listingFormat, string comparingFormat) {
            if (String.IsNullOrEmpty(root)) throw new ArgumentException("No folder to read");
            string full = System.IO.Path.GetFullPath(root);
            if (full.Length < 3 || full[1] != ':' || full[2] != '\\') throw new ArgumentException("Not a local folder path: " + root);
            if (!System.IO.Directory.Exists(full)) throw new DirectoryNotFoundException("Folder not found: " + full);
            full = full.Length > 3 ? full.TrimEnd('\\') : full;
            // An empty file is the same as every other empty file, and frees nothing
            if (minBytes < 1) minBytes = 1;
            if (maxFiles < 1) maxFiles = 1;

            var watch = Stopwatch.StartNew();
            var result = new DuplicateResult { Groups = new List<DuplicateGroup>() };
            var bySize = new Dictionary<long, List<string>>();
            var pending = new Stack<string>();
            pending.Push(full);
            long nextReport = ProgressEveryFiles, lastReportMs = long.MinValue / 2;
            bool stop = false;

            while (pending.Count > 0 && !stop) {
                if (IsCancelled(sync)) { result.Cancelled = true; break; }
                string dir = pending.Pop();
                string prefix = dir.EndsWith("\\") ? dir : dir + "\\";
                FindData fd;
                IntPtr h = FindFirstFileExW(@"\\?\" + prefix + "*", FIND_EX_INFO_BASIC, out fd, 0, IntPtr.Zero, FIND_FIRST_EX_LARGE_FETCH);
                if (h == INVALID_HANDLE) {
                    if (Marshal.GetLastWin32Error() == ERROR_ACCESS_DENIED) result.Denied++;
                    continue;
                }
                try {
                    do {
                        uint attributes = fd.Attributes;
                        bool link = (attributes & ATTR_REPARSE) != 0 && (fd.ReparseTag & TAG_NAME_SURROGATE) != 0;
                        string name = fd.Name;
                        if ((attributes & ATTR_DIRECTORY) != 0) {
                            if (name == "." || name == ".." || link) continue;
                            if ((attributes & ATTR_RECALL_ON_OPEN) != 0) continue;
                            pending.Push(prefix + name);
                            continue;
                        }
                        result.Listed++;
                        if (sync != null && result.Listed >= nextReport) {
                            nextReport = result.Listed + Math.Max(1, ProgressEveryFiles);
                            long ms = watch.ElapsedMilliseconds;
                            if (ms - lastReportMs >= ProgressMinMs) {
                                lastReportMs = ms;
                                if (IsCancelled(sync)) { result.Cancelled = true; stop = true; break; }
                                if (!String.IsNullOrEmpty(listingFormat)) {
                                    try { sync["Status"] = String.Format(CultureInfo.CurrentCulture, listingFormat, result.Listed); }
                                    catch (FormatException) { }
                                }
                            }
                        }
                        // A symlink to a file: the file is counted where it really is
                        if (link) continue;
                        long size = ((long)fd.SizeHigh << 32) | fd.SizeLow;
                        if (size < minBytes) continue;
                        if ((attributes & CLOUD_ONLY) != 0) { result.Cloud++; continue; }
                        if (result.Files >= maxFiles) { result.Capped = true; stop = true; break; }
                        result.Files++;
                        List<string> list;
                        if (!bySize.TryGetValue(size, out list)) { list = new List<string>(1); bySize[size] = list; }
                        list.Add(prefix + name);
                    } while (FindNextFileW(h, out fd));
                    if (!stop && Marshal.GetLastWin32Error() == ERROR_ACCESS_DENIED) result.Denied++;
                } finally {
                    FindClose(h);
                }
            }

            if (!result.Cancelled) {
                var sizes = new List<long>();
                long total = 0;
                foreach (KeyValuePair<long, List<string>> pair in bySize) {
                    if (pair.Value.Count < 2) continue;
                    sizes.Add(pair.Key);
                    total += pair.Key * pair.Value.Count;
                }
                // Largest first: a cancel keeps the groups that free the most
                sizes.Sort();
                sizes.Reverse();
                var progress = new Progress { Sync = sync, Format = comparingFormat, Total = total, Watch = watch };
                byte[] part = new byte[2 * PartBytes], chunk = new byte[ChunkBytes];
                foreach (long size in sizes) {
                    if (IsCancelled(sync) || !CompareSize(size, bySize[size], result, progress, part, chunk)) { result.Cancelled = true; break; }
                }
            }
            result.Groups.Sort(delegate (DuplicateGroup a, DuplicateGroup b) {
                int c = b.WastedBytes.CompareTo(a.WastedBytes);
                if (c == 0) c = b.Bytes.CompareTo(a.Bytes);
                return c != 0 ? c : String.Compare(a.Files[0], b.Files[0], StringComparison.OrdinalIgnoreCase);
            });
            watch.Stop();
            result.Seconds = watch.Elapsed.TotalSeconds;
            return result;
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

# --- Treemap ---------------------------------------------------------------------------------------

function ConvertTo-PcTreemap {
    # The blocks of a squarified treemap of one folder of a reading, for a Width x Height box (the
    # page's pixels): its subfolders and the files lying in it, and, largest first while there is
    # room, the pieces inside those folders. Leaves only: blocks never overlap, together cover the
    # box, and each one's area is its share of the bytes. Per folder, pieces smaller than MinArea
    # are merged into one "other" block; at most MaxRects blocks, largest first. Reads no disk.
    # Each block: X, Y, W, H, Path, Name, Bytes, Depth (0 = directly in -Node), IsFile (the files
    # lying in ParentNode), IsOther (Count pieces merged), Node (the folder, to open in the page
    # like a row's Node; $null for files and other) and ParentNode (the folder holding the block).
    param([Parameter(Mandatory)][PitCrew.DiskNode]$Node, [Parameter(Mandatory)][double]$Width, [Parameter(Mandatory)][double]$Height,
        [int]$MaxRects = 300, [double]$MinArea = 36)
    [PitCrew.Treemap]::Layout($Node, $Width, $Height, $MaxRects, $MinArea, (Get-PcText 'disk.filesHere'), (Get-PcText 'disk.map.other'))
}

# --- Duplicate files -------------------------------------------------------------------------------

function Find-PcDuplicateFiles {
    # Files with the same content under -Root, read only (PitCrew.DuplicateFinder): nothing is
    # deleted, moved or locked, junctions and symlinks are not followed, OneDrive files kept only in
    # the cloud are never opened (Summary.Cloud), and two names of one file (hard links) are not
    # copies (Summary.HardLinks). Files smaller than MinBytes are left out, empty ones always.
    # MaxFiles caps the files of MinBytes or more listed: past it the walk stops and Complete is
    # false. With -Sync, writes Status (and Percent while comparing) and stops when Cancel is set,
    # keeping the groups already confirmed. One object: Root, Groups (Bytes, Hash, Files,
    # WastedBytes; most space taken by copies first) and Summary.
    param([Parameter(Mandatory)][string]$Root, [int64]$MinBytes = 1MB, [Collections.IDictionary]$Sync, [int]$MaxFiles = 200000)
    $full = Resolve-PcScanPath $Root
    $r = [PitCrew.DuplicateFinder]::Find($full, $MinBytes, $MaxFiles, $Sync, (Get-PcText 'disk.dup.listing'), (Get-PcText 'disk.dup.comparing'))
    $wasted = [int64]0
    $groups = @(foreach ($g in $r.Groups) {
            $wasted += $g.WastedBytes
            [pscustomobject]@{ Bytes = [int64]$g.Bytes; Hash = $g.Hash; Files = @($g.Files); WastedBytes = [int64]$g.WastedBytes }
        })
    Write-PcLog ('Duplicates: read {0}: {1} files listed, {2} of {3} bytes or more, {4} groups, {5} bytes in copies, {6} read in part, {7} whole, {8} skipped, {9} cloud only, {10} hard links, {11:N1} s{12}' -f $full,
        $r.Listed, $r.Files, $MinBytes, $groups.Count, $wasted, $r.FilesHashed, $r.FullHashed, $r.Skipped, $r.Cloud, $r.HardLinks, $r.Seconds,
        $(if ($r.Cancelled) { ', cancelled' } elseif ($r.Capped) { ", stopped at $MaxFiles files" } else { '' }))
    [pscustomobject]@{
        Root    = $full
        Groups  = $groups
        Summary = [pscustomobject]@{
            Groups      = $groups.Count
            WastedBytes = $wasted
            FilesHashed = $r.FilesHashed
            Skipped     = $r.Skipped
            Complete    = -not $r.Capped -and -not $r.Cancelled
            Cancelled   = $r.Cancelled
            Files       = $r.Files
            Listed      = $r.Listed
            FullHashed  = $r.FullHashed
            Cloud       = $r.Cloud
            HardLinks   = $r.HardLinks
            Denied      = $r.Denied
            BytesRead   = $r.BytesRead
            Seconds     = $r.Seconds
        }
    }
}

# --- Comparing with the last reading ---------------------------------------------------------------
# A reading the person started is kept as disk\snapshot-<key>.json in the data folder: root, time,
# totals, and the folders of the first two levels (path, level, bytes, files), the 5,000 largest at
# most. <key> is the drive letter for a whole drive ("C"), else the first 16 hex digits of the
# SHA-256 of the folder path in capitals. At most two files per root: saving turns the one there
# into snapshot-<key>.previous.json (the older previous one goes), so "this reading against the
# last one" is always at hand, also in a later session, and nothing piles up. Only an administrator
# saves (the data folder is administrators only), and only a reading that ran to the end: a
# cancelled one would show the folders it never reached as gone.

$script:PcDiskSnapshotMaxItems = 5000
# Damaged or untrusted snapshot files already logged in this session
$script:PcDiskSnapshotLogged = @{}

function Get-PcDiskSnapshotName([string]$Root, [switch]$Previous) {
    # The root as the scanner names it (a drive keeps its backslash, a folder doesn't) and its file
    if ($Root -notmatch '^[A-Za-z]:\\' -or $Root.IndexOf(':', 2) -ge 0) { throw "Not a local folder path: $Root" }
    $full = [IO.Path]::GetFullPath($Root)
    if ($full.Length -gt 3) { $full = $full.TrimEnd('\') }
    if ($full.Length -eq 3) {
        $key = $full.Substring(0, 1).ToUpperInvariant()
    } else {
        $sha = New-Object Security.Cryptography.SHA256Cng
        try { $hash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($full.ToUpperInvariant())) } finally { $sha.Dispose() }
        $key = -join @($hash[0..7] | ForEach-Object { $_.ToString('x2') })
    }
    [pscustomobject]@{ Root = $full; Name = 'snapshot-{0}{1}.json' -f $key, $(if ($Previous) { '.previous' } else { '' }) }
}

function Write-PcDiskSnapshotProblem([string]$Path, [string]$Why) {
    if ($script:PcDiskSnapshotLogged.ContainsKey($Path)) { return }
    $script:PcDiskSnapshotLogged[$Path] = $true
    Write-PcLog "Disk snapshot ignored, $Path : $Why" 'Warn'
}

function ConvertTo-PcDiskSnapshot($Raw) {
    # A snapshot file as read back; throws on anything that isn't one
    if (-not $Raw -or [int]$Raw.version -ne 1 -or -not ($Raw.root -is [string]) -or $null -eq $Raw.items) { throw 'not a disk snapshot' }
    $time = if ($Raw.time -is [datetime]) { $Raw.time } else {
        [datetime]::Parse([string]$Raw.time, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
    }
    $items = @(foreach ($i in @($Raw.items)) {
            $depth = [int]$i.depth
            if (-not ($i.path -is [string]) -or ($depth -ne 1 -and $depth -ne 2) -or [int64]$i.bytes -lt 0) { throw 'not a disk snapshot folder' }
            [pscustomobject]@{ Path = $i.path; Depth = $depth; Bytes = [int64]$i.bytes; Files = [int64]$i.files }
        })
    [pscustomobject]@{
        Root = $Raw.root; Time = $time.ToLocalTime(); Bytes = [int64]$Raw.bytes; Files = [int64]$Raw.files; Folders = [int64]$Raw.folders
        CloudBytes = [int64]$Raw.cloudBytes; Denied = [int64]$Raw.denied
        # The size of the largest folder left out, -1 when every one was kept
        CutBytes = $(if ($null -eq $Raw.cutBytes) { [int64]0 } else { [int64]$Raw.cutBytes })
        Items = $items
    }
}

function Save-PcDiskSnapshot {
    # Keeps -Result (from Invoke-PcDiskScan) for the next comparison. $true when saved; $false,
    # writing nothing, when not running as administrator, the data folder is not administrators
    # only, the reading was cancelled, or the write failed (logged). Call it after a reading the
    # person started, never on opening the page.
    param([Parameter(Mandatory)]$Result)
    if (-not ($Result.Root -is [PitCrew.DiskNode])) { throw 'Not a disk reading' }
    if ($Result.Cancelled) { return $false }
    if (-not (Test-PcAdmin)) { return $false }
    try {
        $name = Get-PcDiskSnapshotName $Result.Root.Path
        $previous = Get-PcDiskSnapshotName $Result.Root.Path -Previous
        $cut = [int64]0
        $levels = [PitCrew.DiskLevels]::Read($Result.Root, $script:PcDiskSnapshotMaxItems, [ref]$cut)
        $data = [ordered]@{
            version = 1; root = $name.Root; time = (Get-Date).ToString('o')
            bytes = [int64]$Result.Root.Bytes; files = [int64]$Result.Files; folders = [int64]$Result.Folders
            cloudBytes = [int64]$Result.CloudBytes; denied = [int64]$Result.Denied; cutBytes = $cut
            items = @(foreach ($l in $levels) { [ordered]@{ path = $l.Path; depth = $l.Depth; bytes = $l.Bytes; files = $l.Files } })
        }
        $json = ConvertTo-Json -InputObject ([pscustomobject]$data) -Depth 4 -Compress
        # Checks that the data folder is administrators only before anything is created in it
        $dir = Get-PcDataPath 'disk'
        Use-PcJournalLock {
            $path = Join-Path $dir $name.Name
            $temp = "$path.tmp"
            [IO.File]::WriteAllText($temp, $json, (New-Object Text.UTF8Encoding $false))
            # Swapped in whole, and the one it replaces becomes the previous one, in one step
            if (Test-Path -LiteralPath $path) { [IO.File]::Replace($temp, $path, (Join-Path $dir $previous.Name)) } else { [IO.File]::Move($temp, $path) }
            foreach ($p in $path, (Join-Path $dir $previous.Name)) { $script:PcDiskSnapshotLogged.Remove($p) }
        }
        return $true
    } catch {
        Write-PcLog "Disk snapshot not saved: $($_.Exception.Message)" 'Warn'
        return $false
    }
}

function Get-PcDiskSnapshot {
    # The reading saved last for -Root (with -Previous, the one before it), or $null: none saved,
    # a data folder others could have written to, or a damaged file (logged once). Creates nothing.
    param([Parameter(Mandatory)][string]$Root, [switch]$Previous)
    $name = Get-PcDiskSnapshotName $Root -Previous:$Previous
    $dir = Join-Path $Pc.DataDir 'disk'
    $path = Join-Path $dir $name.Name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    if (-not $Pc.RegistryRedirect) {
        foreach ($p in $Pc.DataDir, $dir, $path) {
            if (-not (Test-PcPathTrusted $p)) { Write-PcDiskSnapshotProblem $path "$p is not administrators only"; return $null }
        }
    }
    try {
        # -ErrorAction Stop: invalid JSON must land in the catch whatever the caller's preference
        $text = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
        $snapshot = ConvertTo-PcDiskSnapshot (ConvertFrom-Json -InputObject $text -ErrorAction Stop)
        if ($snapshot.Root -ne $name.Root) { throw "it was saved for $($snapshot.Root)" }
        return $snapshot
    } catch {
        Write-PcDiskSnapshotProblem $path $_.Exception.Message
        return $null
    }
}

function Get-PcDiskLevelSet($Reading, [datetime]$Now) {
    # A snapshot, or a reading as one: root, time, total, the folders, path -> folder, and whether
    # some folders were left out (then one missing on that side may just be small, not gone)
    if ($Reading.Root -is [PitCrew.DiskNode]) {
        $cut = [int64]0
        $items = @([PitCrew.DiskLevels]::Read($Reading.Root, $script:PcDiskSnapshotMaxItems, [ref]$cut))
        $root = $Reading.Root.Path; $time = $Now; $bytes = [int64]$Reading.Root.Bytes
    } else {
        $items = @($Reading.Items); $cut = [int64]$Reading.CutBytes; $root = [string]$Reading.Root; $time = [datetime]$Reading.Time; $bytes = [int64]$Reading.Bytes
    }
    $map = @{}
    foreach ($i in $items) { $map[$i.Path] = $i }
    [pscustomobject]@{ Root = $root; Time = $time; Bytes = $bytes; Partial = $cut -ge 0; Items = $items; Map = $map }
}

function Compare-PcDiskSnapshot {
    # What changed between two readings of the same root, folder by folder over the first two
    # levels: rows Path, Depth, BeforeBytes, AfterBytes, DeltaBytes and Kind (grew, shrank, new,
    # gone), the biggest change first; folders that didn't change are left out. -After is a
    # snapshot or a reading just made (its time is -Now). $null when the roots differ. Pure.
    param([Parameter(Mandatory)]$Before, [Parameter(Mandatory)]$After, [datetime]$Now = (Get-Date))
    $b = Get-PcDiskLevelSet $Before $Now
    $a = Get-PcDiskLevelSet $After $Now
    if ($b.Root -ne $a.Root) { return $null }
    $rows = New-Object System.Collections.Generic.List[object]
    $row = { param($Item, [int64]$Old, [int64]$New, [string]$Kind)
        $rows.Add([pscustomobject]@{ Path = $Item.Path; Depth = [int]$Item.Depth; BeforeBytes = $Old; AfterBytes = $New; DeltaBytes = $New - $Old; Kind = $Kind }) }
    foreach ($i in $b.Items) {
        $later = $a.Map[$i.Path]
        if ($later) {
            if ($later.Bytes -gt $i.Bytes) { & $row $i $i.Bytes $later.Bytes 'grew' }
            elseif ($later.Bytes -lt $i.Bytes) { & $row $i $i.Bytes $later.Bytes 'shrank' }
        } elseif (-not $a.Partial -and $i.Bytes -gt 0) { & $row $i $i.Bytes 0 'gone' }
    }
    foreach ($i in $a.Items) {
        if (-not $b.Map.ContainsKey($i.Path) -and -not $b.Partial -and $i.Bytes -gt 0) { & $row $i 0 $i.Bytes 'new' }
    }
    [pscustomobject]@{
        Root        = $a.Root
        BeforeTime  = $b.Time
        AfterTime   = $a.Time
        Span        = $a.Time - $b.Time
        BeforeBytes = $b.Bytes
        AfterBytes  = $a.Bytes
        DeltaBytes  = $a.Bytes - $b.Bytes
        Rows        = @($rows | Sort-Object @{ Expression = { [Math]::Abs($_.DeltaBytes) }; Descending = $true }, @{ Expression = 'Path'; Descending = $false })
    }
}
