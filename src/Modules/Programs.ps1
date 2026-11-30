# Installed programs: the list from the Windows uninstall keys, running a program's own uninstaller,
# and finding what it left behind, which goes to a quarantine folder (never deleted outright).
#
# This runs third-party command lines as administrator and moves files, so the rules are strict:
# - A command line is only ever run when an administrator wrote it AND only an administrator could
#   have written the program it starts. Entries in HKCU (any program of the user can write there)
#   and uninstallers in folders a user can change go to Settings > Apps instead, which runs them
#   with the user's own rights. Nothing goes through cmd.exe or a shell.
# - Leftovers are offered only when their name matches the program exactly, they sit inside one of
#   a few known folders, no other installed program claims them, and they are not a link.
# - Moves and deletes act on handles (no link is ever followed) and stay on one volume.

# --- Where programs are listed --------------------------------------------------------------------

function Get-PcUninstallRoots {
    # Replaced in the tests, so a re-read before an uninstall can only reach these keys
    @(
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = 'machine'; View = '64' }
        @{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = 'machine'; View = '32' }
        # HKCU\Software is not split into 32 and 64-bit views
        @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = 'user'; View = '64' }
    )
}

# Runtimes and drivers other programs depend on without saying so: removing one can break programs
# installed later. Matched on the display name (wildcards, any case). The list is short on purpose:
# it only adds a warning, it never hides or blocks anything.
$script:PcSharedNames = @(
    'Microsoft Visual C++*Redistributable*'
    'Microsoft Visual C++*Runtime*'
    'Microsoft .NET*'                       # runtimes, SDKs, hosting bundles, targeting packs
    'Microsoft ASP.NET*'
    'Microsoft Windows Desktop Runtime*'
    'Microsoft Edge WebView2*'
    'Microsoft Windows App Runtime*'
    'Windows App Runtime*'
    'Microsoft DirectX*'
    'DirectX*'
    'Microsoft XNA Framework*'
    'Microsoft GameInput*'
    'Windows Software Development Kit*'
    'Windows SDK*'
    'Windows App Certification Kit*'
    'Universal CRT*'
    'vs_*'                                  # parts Visual Studio installs for itself
    'Windows Driver Package*'
    'NVIDIA PhysX*'
)
# Drivers and chipset packages, in any language ("Realtek Audio Driver", "Driver de gráficos")
$script:PcSharedWords = '\b(drivers?|chipset)\b'
# The same publisher shipping a runtime: "Microsoft Corporation" + "...Runtime/SDK/Redistributable"
$script:PcSharedMicrosoftWords = '\b(runtime|redistributable|sdk|targeting pack|host)\b'

function Test-PcSharedProgram([string]$Name, [string]$Publisher) {
    foreach ($pattern in $script:PcSharedNames) { if ($Name -like $pattern) { return $true } }
    if ($Name -match $script:PcSharedWords) { return $true }
    return [bool]($Publisher -like 'Microsoft*' -and $Name -match $script:PcSharedMicrosoftWords)
}

# --- Native helpers ---------------------------------------------------------------------------------

if (-not ('PitCrew.SafeMove' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Text;
using Microsoft.Win32.SafeHandles;
namespace PitCrew {
    // Moves and link removal done on handles, like SafeDelete: the object is opened without
    // following a link, its real location is checked, and that exact object is renamed or deleted.
    // A folder swapped for a junction between a check and the move can't send an administrator's
    // move into C:\Windows, and a rename never copies (a move to another volume simply fails).
    public static class SafeMove {
        const uint DELETE = 0x00010000, READ_ATTRIBUTES = 0x80, SYNCHRONIZE = 0x00100000;
        const uint LIST_DIRECTORY = 0x1, TRAVERSE = 0x20, SHARE_ALL = 7, OPEN_EXISTING = 3;
        const uint BACKUP_SEMANTICS = 0x02000000, OPEN_REPARSE_POINT = 0x00200000;
        const uint ATTR_DIRECTORY = 0x10, ATTR_REPARSE = 0x400;
        [StructLayout(LayoutKind.Sequential, Pack = 4)]
        struct FileInfo { public uint Attributes; public long Created, Accessed, Written; public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow; }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern uint GetFinalPathNameByHandleW(SafeFileHandle handle, StringBuilder path, uint length, uint flags);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle handle, out FileInfo info);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetFileInformationByHandle(SafeFileHandle handle, int infoClass, byte[] info, uint size);
        // kernel32's rename reads the new name as a path of its own; only the native call takes a
        // name relative to an open folder handle
        [StructLayout(LayoutKind.Sequential)]
        struct IoStatus { public IntPtr Status; public IntPtr Information; }
        [DllImport("ntdll.dll")]
        static extern int NtSetInformationFile(SafeFileHandle handle, out IoStatus status, byte[] info, uint length, int infoClass);
        [DllImport("shell32.dll")]
        static extern int SHGetKnownFolderPath([MarshalAs(UnmanagedType.LPStruct)] Guid id, uint flags, IntPtr token, out IntPtr path);

        static SafeFileHandle Open(string path, uint access) {
            return CreateFileW(path, access, SHARE_ALL, IntPtr.Zero, OPEN_EXISTING, BACKUP_SEMANTICS | OPEN_REPARSE_POINT, IntPtr.Zero);
        }
        static string Final(SafeFileHandle h) {
            // Grown when the path is longer than the buffer (the call then says how long it is)
            uint size = 1024;
            for (int attempt = 0; attempt < 3; attempt++) {
                var sb = new StringBuilder((int)size);
                uint n = GetFinalPathNameByHandleW(h, sb, size, 0);
                if (n == 0) return null;
                if (n >= size) { size = n + 1; continue; }
                string p = sb.ToString();
                if (p.StartsWith(@"\\?\UNC\")) return @"\\" + p.Substring(8);
                if (p.StartsWith(@"\\?\")) return p.Substring(4);
                return p;
            }
            return null;
        }
        static bool Same(string a, string b) {
            return a != null && b != null && string.Equals(a.TrimEnd('\\'), b.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase);
        }
        static string Failed(string what) { return what + " (Windows error " + Marshal.GetLastWin32Error() + ")"; }

        // A file or folder that is not a link and whose real location is exactly this path, so
        // no folder on the way is a link either
        public static bool IsPlain(string path) {
            using (var h = Open(path, READ_ATTRIBUTES)) {
                if (h.IsInvalid) return false;
                FileInfo info;
                if (!GetFileInformationByHandle(h, out info) || (info.Attributes & ATTR_REPARSE) != 0) return false;
                return Same(Final(h), path);
            }
        }

        // Renames source to destParent\leaf. Both are opened first and checked to be plain and
        // exactly where named; the new name is given relative to the open parent handle. Returns
        // "" when moved, otherwise why not.
        public static string MoveInto(string source, string destParent, string leaf) {
            if (string.IsNullOrEmpty(leaf) || leaf == "." || leaf == ".." || leaf.IndexOfAny(new char[] { '\\', '/', ':' }) >= 0) return "invalid name";
            using (var src = Open(source, DELETE | READ_ATTRIBUTES | SYNCHRONIZE)) {
                if (src.IsInvalid) return Failed("cannot open " + source);
                FileInfo info;
                if (!GetFileInformationByHandle(src, out info)) return Failed("cannot read " + source);
                if ((info.Attributes & ATTR_REPARSE) != 0) return "is a link: " + source;
                if (!Same(Final(src), source)) return "not where expected: " + source;
                using (var dir = Open(destParent, LIST_DIRECTORY | TRAVERSE | READ_ATTRIBUTES | SYNCHRONIZE)) {
                    if (dir.IsInvalid) return Failed("cannot open " + destParent);
                    FileInfo dinfo;
                    if (!GetFileInformationByHandle(dir, out dinfo)) return Failed("cannot read " + destParent);
                    if ((dinfo.Attributes & ATTR_REPARSE) != 0 || (dinfo.Attributes & ATTR_DIRECTORY) == 0) return "not a plain folder: " + destParent;
                    if (!Same(Final(dir), destParent)) return "not where expected: " + destParent;
                    // FILE_RENAME_INFORMATION: ReplaceIfExists (0: never replace), root directory
                    // handle, name length in bytes, name
                    byte[] name = Encoding.Unicode.GetBytes(leaf);
                    int ptr = IntPtr.Size;
                    int lengthAt = ptr == 8 ? 16 : 8, nameAt = ptr == 8 ? 20 : 12;
                    byte[] buffer = new byte[nameAt + name.Length + 8];
                    if (ptr == 8) BitConverter.GetBytes(dir.DangerousGetHandle().ToInt64()).CopyTo(buffer, 8);
                    else BitConverter.GetBytes(dir.DangerousGetHandle().ToInt32()).CopyTo(buffer, 4);
                    BitConverter.GetBytes(name.Length).CopyTo(buffer, lengthAt);
                    name.CopyTo(buffer, nameAt);
                    IoStatus io;
                    int status = NtSetInformationFile(src, out io, buffer, (uint)buffer.Length, 10);   // FileRenameInformation
                    if (status != 0) return "cannot move " + source + " (status 0x" + status.ToString("X8") + ")";
                    return "";
                }
            }
        }

        // Deletes a file or an empty folder by handle, never a link, only when it really sits under
        // rootFinal: SafeDelete's rules (src\Modules\Cleanup.ps1) without its 1024-character limit
        // on the real path, so trees of any depth can be deleted
        public static bool Delete(string path, string rootFinal) {
            if (string.IsNullOrEmpty(rootFinal)) return false;
            using (var h = Open(path, DELETE | READ_ATTRIBUTES)) {
                if (h.IsInvalid) return false;
                FileInfo info;
                if (!GetFileInformationByHandle(h, out info) || (info.Attributes & ATTR_REPARSE) != 0) return false;
                string real = Final(h);
                if (real == null || !real.StartsWith(rootFinal.TrimEnd('\\') + "\\", StringComparison.OrdinalIgnoreCase)) return false;
                // FileDispositionInfoEx: DELETE | IGNORE_READONLY_ATTRIBUTE; older builds: FileDispositionInfo
                if (SetFileInformationByHandle(h, 21, BitConverter.GetBytes(0x1 | 0x10), 4)) return true;
                return SetFileInformationByHandle(h, 4, new byte[] { 1 }, 1);
            }
        }

        // Deletes a junction or symbolic link itself (never what it points to), only when the link
        // really sits under rootFinal. SafeDelete refuses links, so this one only takes links.
        public static bool DeleteLink(string path, string rootFinal) {
            if (string.IsNullOrEmpty(rootFinal)) return false;
            using (var h = Open(path, DELETE | READ_ATTRIBUTES)) {
                if (h.IsInvalid) return false;
                FileInfo info;
                if (!GetFileInformationByHandle(h, out info) || (info.Attributes & ATTR_REPARSE) == 0) return false;
                string real = Final(h);
                if (real == null || !real.StartsWith(rootFinal.TrimEnd('\\') + "\\", StringComparison.OrdinalIgnoreCase)) return false;
                return SetFileInformationByHandle(h, 4, new byte[] { 1 }, 1);   // FileDispositionInfo
            }
        }

        [StructLayout(LayoutKind.Sequential)]
        struct UnicodeString { public ushort Length, MaximumLength; public IntPtr Buffer; }
        [StructLayout(LayoutKind.Sequential)]
        struct ObjectAttributes { public int Length; public IntPtr RootDirectory, ObjectName; public uint Attributes; public IntPtr SecurityDescriptor, SecurityQualityOfService; }
        [DllImport("ntdll.dll")]
        static extern int NtCreateFile(out IntPtr handle, uint access, ref ObjectAttributes attributes, out IoStatus status, IntPtr allocationSize,
            uint fileAttributes, uint share, uint disposition, uint options, IntPtr ea, uint eaLength);
        [DllImport("ntdll.dll")]
        static extern int NtClose(IntPtr handle);
        [DllImport("advapi32.dll", SetLastError = true)]
        static extern bool SetKernelObjectSecurity(SafeFileHandle handle, uint information, byte[] descriptor);

        // Creates parent\leaf as a new folder by handle: the parent is opened without following a
        // link and checked to be exactly where named, the new name is relative to that open handle,
        // and nothing may exist there yet. descriptor: the new folder's security, set as it is
        // created (null: inherited from the parent). "" when created.
        public static string CreateChildFolder(string parent, string leaf, byte[] descriptor) {
            if (string.IsNullOrEmpty(leaf) || leaf == "." || leaf == ".." || leaf.IndexOfAny(new char[] { '\\', '/', ':' }) >= 0) return "invalid name";
            using (var dir = Open(parent, LIST_DIRECTORY | TRAVERSE | READ_ATTRIBUTES | SYNCHRONIZE | 0x4)) {   // FILE_ADD_SUBDIRECTORY
                if (dir.IsInvalid) return Failed("cannot open " + parent);
                FileInfo info;
                if (!GetFileInformationByHandle(dir, out info)) return Failed("cannot read " + parent);
                if ((info.Attributes & ATTR_REPARSE) != 0 || (info.Attributes & ATTR_DIRECTORY) == 0) return "not a plain folder: " + parent;
                if (!Same(Final(dir), parent)) return "not where expected: " + parent;
                IntPtr nameBuffer = Marshal.StringToHGlobalUni(leaf);
                IntPtr name = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(UnicodeString)));
                GCHandle pin = new GCHandle();
                try {
                    var us = new UnicodeString { Length = (ushort)(leaf.Length * 2), MaximumLength = (ushort)(leaf.Length * 2 + 2), Buffer = nameBuffer };
                    Marshal.StructureToPtr(us, name, false);
                    var oa = new ObjectAttributes { Length = Marshal.SizeOf(typeof(ObjectAttributes)), RootDirectory = dir.DangerousGetHandle(), ObjectName = name, Attributes = 0x40 };
                    if (descriptor != null) { pin = GCHandle.Alloc(descriptor, GCHandleType.Pinned); oa.SecurityDescriptor = pin.AddrOfPinnedObject(); }
                    IntPtr h;
                    IoStatus io;
                    // FILE_LIST_DIRECTORY | SYNCHRONIZE; FILE_CREATE (fails if it exists);
                    // FILE_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT | FILE_OPEN_REPARSE_POINT
                    int status = NtCreateFile(out h, 0x1 | SYNCHRONIZE, ref oa, out io, IntPtr.Zero, 0, SHARE_ALL, 2, 0x1 | 0x20 | 0x200000, IntPtr.Zero, 0);
                    if (status != 0) return "cannot create " + leaf + " in " + parent + " (status 0x" + status.ToString("X8") + ")";
                    NtClose(h);
                    return "";
                } finally {
                    Marshal.FreeHGlobal(name);
                    Marshal.FreeHGlobal(nameBuffer);
                    if (pin.IsAllocated) pin.Free();
                }
            }
        }

        // Replaces a folder's DACL on its handle. Unlike SetSecurityInfo (and .NET's
        // SetAccessControl), this passes nothing on to what is inside: a folder moved into it keeps
        // its own permissions. "" when done.
        public static string SetFolderSecurity(string path, byte[] descriptor) {
            using (var h = Open(path, 0x20000 | 0x40000 | READ_ATTRIBUTES)) {   // READ_CONTROL, WRITE_DAC
                if (h.IsInvalid) return Failed("cannot open " + path);
                FileInfo info;
                if (!GetFileInformationByHandle(h, out info) || (info.Attributes & ATTR_REPARSE) != 0) return "not a plain folder: " + path;
                if (!Same(Final(h), path)) return "not where expected: " + path;
                // DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION
                if (!SetKernelObjectSecurity(h, 0x4 | 0x80000000, descriptor)) return Failed("cannot set the permissions of " + path);
                return "";
            }
        }

        // A known folder without a .NET name (LocalLow), or null
        public static string KnownFolder(string id) {
            IntPtr p;
            if (SHGetKnownFolderPath(new Guid(id), 0, IntPtr.Zero, out p) != 0) return null;
            try { return Marshal.PtrToStringUni(p); } finally { Marshal.FreeCoTaskMem(p); }
        }

        // The \\?\ form: Windows PowerShell 5.1 and .NET Framework stop at 260 characters, and a deep
        // node_modules tree inside a quarantined folder goes well past that
        public static string Long(string path) {
            return path.StartsWith(@"\\?\") ? path : @"\\?\" + path;
        }

        public sealed class Entry { public string Path; public bool IsDirectory; public bool IsLink; public long Size; }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct FindData {
            public uint Attributes, CreatedLow, CreatedHigh, AccessedLow, AccessedHigh, WrittenLow, WrittenHigh, SizeHigh, SizeLow, Reserved0, Reserved1;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string AltName;
        }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr FindFirstFileExW(string name, int infoLevel, out FindData data, int searchOp, IntPtr filter, int flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool FindNextFileW(IntPtr handle, out FindData data);
        [DllImport("kernel32.dll")]
        static extern bool FindClose(IntPtr handle);

        // Everything below root, any depth, without entering a link (a junction or symbolic link is
        // listed as itself, never walked into). Folders that can't be listed are skipped.
        public static List<Entry> Walk(string root) {
            var list = new List<Entry>();
            var pending = new Stack<string>();
            pending.Push(root.TrimEnd('\\'));
            while (pending.Count > 0) {
                string dir = pending.Pop();
                FindData d;
                IntPtr h = FindFirstFileExW(Long(dir) + @"\*", 1, out d, 0, IntPtr.Zero, 2);   // basic info, large fetch
                if (h == new IntPtr(-1)) continue;
                try {
                    do {
                        if (d.Name == "." || d.Name == "..") continue;
                        var e = new Entry {
                            Path = dir + "\\" + d.Name,
                            IsDirectory = (d.Attributes & ATTR_DIRECTORY) != 0,
                            IsLink = (d.Attributes & ATTR_REPARSE) != 0,
                            Size = ((long)d.SizeHigh << 32) | d.SizeLow
                        };
                        list.Add(e);
                        if (e.IsDirectory && !e.IsLink) pending.Push(e.Path);
                    } while (FindNextFileW(h, out d));
                } finally { FindClose(h); }
            }
            return list;
        }
    }

    // Registry keys opened one part at a time with REG_OPTION_OPEN_LINK: a registry symbolic link
    // planted under a user's key is never followed into HKLM, and deletion works on the handle of
    // the exact key that was checked.
    public static class SafeRegistry {
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int RegOpenKeyExW(IntPtr key, string sub, uint options, uint sam, out IntPtr result);
        [DllImport("advapi32.dll")]
        static extern int RegCloseKey(IntPtr key);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int RegQueryValueExW(IntPtr key, string name, IntPtr reserved, out uint type, IntPtr data, ref uint size);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int RegEnumKeyExW(IntPtr key, uint index, StringBuilder name, ref uint length, IntPtr reserved, IntPtr cls, IntPtr clsLength, IntPtr lastWrite);
        [DllImport("ntdll.dll")]
        static extern int NtDeleteKey(IntPtr key);
        const uint OPEN_LINK = 0x8, KEY_READ = 0x20019, DELETE = 0x10000, VIEW64 = 0x100;
        const int NOT_FOUND = 2, NO_MORE = 259, MAX_DEPTH = 100;

        static IntPtr Hive(string name) {
            if (name == "HKLM") return new IntPtr(unchecked((int)0x80000002));
            if (name == "HKCU") return new IntPtr(unchecked((int)0x80000001));
            return IntPtr.Zero;
        }
        static bool IsLink(IntPtr key) {
            uint type, size = 0;
            return RegQueryValueExW(key, "SymbolicLinkValue", IntPtr.Zero, out type, IntPtr.Zero, ref size) == 0 && type == 6;
        }
        // The key, or Zero; status: 0 opened, NOT_FOUND when a part doesn't exist, -1 for a link,
        // any other Windows error code otherwise
        static IntPtr OpenPlain(string hive, string path, uint access, out int status) {
            status = -1;
            IntPtr current = Hive(hive);
            if (current == IntPtr.Zero || string.IsNullOrEmpty(path)) return IntPtr.Zero;
            string[] parts = path.Split('\\');
            bool owned = false;
            for (int i = 0; i < parts.Length; i++) {
                if (parts[i].Length == 0) { if (owned) RegCloseKey(current); return IntPtr.Zero; }
                IntPtr next;
                uint sam = KEY_READ | VIEW64 | (i == parts.Length - 1 ? access : 0);
                int rc = RegOpenKeyExW(current, parts[i], OPEN_LINK, sam, out next);
                if (owned) RegCloseKey(current);
                if (rc != 0) { status = rc; return IntPtr.Zero; }
                if (IsLink(next)) { RegCloseKey(next); status = -1; return IntPtr.Zero; }
                current = next;
                owned = true;
            }
            status = 0;
            return current;
        }
        static List<string> Children(IntPtr key) {
            var list = new List<string>();
            for (uint i = 0; ; i++) {
                var sb = new StringBuilder(260);
                uint length = 260;
                int rc = RegEnumKeyExW(key, i, sb, ref length, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
                if (rc == NO_MORE) return list;
                if (rc != 0) return null;
                // A name with a NUL inside comes back cut short and would open another key
                if (sb.Length != length) return null;
                list.Add(sb.ToString());
            }
        }
        static bool PlainUnder(IntPtr key, uint access, int depth) {
            if (depth > MAX_DEPTH) return false;
            var children = Children(key);
            if (children == null) return false;
            foreach (string child in children) {
                IntPtr sub;
                if (RegOpenKeyExW(key, child, OPEN_LINK, KEY_READ | VIEW64 | access, out sub) != 0) return false;
                try { if (IsLink(sub) || !PlainUnder(sub, access, depth + 1)) return false; } finally { RegCloseKey(sub); }
            }
            return true;
        }
        static bool DeleteUnder(IntPtr key, int depth) {
            if (depth > MAX_DEPTH) return false;
            var children = Children(key);
            if (children == null) return false;
            foreach (string child in children) {
                IntPtr sub;
                if (RegOpenKeyExW(key, child, OPEN_LINK, KEY_READ | VIEW64 | DELETE, out sub) != 0) return false;
                try {
                    if (IsLink(sub) || !DeleteUnder(sub, depth + 1) || NtDeleteKey(sub) != 0) return false;
                } finally { RegCloseKey(sub); }
            }
            return true;
        }

        // The key exists, nothing on its path or under it is a link, and with forDelete every key
        // in the tree can be opened for deletion (so a delete won't stop halfway)
        public static bool IsPlainTree(string hive, string path, bool forDelete) {
            int status;
            uint access = forDelete ? DELETE : 0;
            IntPtr key = OpenPlain(hive, path, access, out status);
            if (key == IntPtr.Zero) return false;
            try { return PlainUnder(key, access, 0); } finally { RegCloseKey(key); }
        }

        // Deletes the key and everything under it, deepest first, refusing any link
        public static bool DeleteTree(string hive, string path) {
            int status;
            IntPtr key = OpenPlain(hive, path, DELETE, out status);
            if (key == IntPtr.Zero) return false;
            try { return DeleteUnder(key, 0) && NtDeleteKey(key) == 0; } finally { RegCloseKey(key); }
        }

        // --- Who can write a key -----------------------------------------------------------------

        [DllImport("advapi32.dll")]
        static extern int RegGetKeySecurity(IntPtr key, uint information, byte[] descriptor, ref uint size);
        [DllImport("advapi32.dll")]
        static extern int RegSetKeySecurity(IntPtr key, uint information, byte[] descriptor);
        static readonly string[] TrustedWriters = {
            "S-1-5-18", "S-1-5-32-544", "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464" };
        // KEY_SET_VALUE, KEY_CREATE_SUB_KEY, KEY_CREATE_LINK, DELETE, WRITE_DAC, WRITE_OWNER,
        // GENERIC_ALL, GENERIC_WRITE
        const int WRITE_RIGHTS = 0x2 | 0x4 | 0x20 | 0x10000 | 0x40000 | 0x80000 | 0x10000000 | 0x40000000;

        // TERMINAL SERVER USER is only in a token when Remote Desktop Session Host runs in the old
        // relaxed-permission mode (TSUserEnabled = 1, KB 298372; multi-session editions included).
        // Windows grants that group write access to nearly every HKLM\SOFTWARE key, so it is left
        // out only while that mode is off; unreadable counts as on.
        public static readonly bool TerminalServerUsersCount = ReadTerminalServerMode();
        static bool ReadTerminalServerMode() {
            try {
                using (var k = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Terminal Server")) {
                    if (k == null) return false;
                    object v = k.GetValue("TSUserEnabled");
                    return v != null && !(v is int && (int)v == 0);
                }
            } catch { return true; }
        }

        // True when only SYSTEM, Administrators and TrustedInstaller can change the key: they own
        // it, and no other allow entry that applies to the key itself grants a write right.
        // KEY_CREATE_LINK alone for Everyone is not counted (Windows puts it on nearly every key),
        // nor TERMINAL SERVER USER when that mode is off (above). Anything unreadable is not trusted.
        public static bool IsAdminOnly(byte[] descriptor) { return IsAdminOnly(descriptor, TerminalServerUsersCount); }
        public static bool IsAdminOnly(byte[] descriptor, bool countTerminalServerUser) {
            if (descriptor == null || descriptor.Length == 0) return false;
            RawSecurityDescriptor sd;
            try { sd = new RawSecurityDescriptor(descriptor, 0); } catch { return false; }
            if (sd.Owner == null || Array.IndexOf(TrustedWriters, sd.Owner.Value) < 0) return false;
            if (sd.DiscretionaryAcl == null) return false;   // no DACL: everyone has full control
            foreach (GenericAce ace in sd.DiscretionaryAcl) {
                if ((ace.AceFlags & AceFlags.InheritOnly) != 0) continue;   // only for keys created later
                var known = ace as KnownAce;
                if (known == null) return false;
                var qualified = ace as QualifiedAce;
                if (qualified != null && qualified.AceQualifier != AceQualifier.AccessAllowed) continue;
                string sid = known.SecurityIdentifier.Value;
                if (Array.IndexOf(TrustedWriters, sid) >= 0 || (sid == "S-1-5-13" && !countTerminalServerUser)) continue;
                // CREATOR OWNER and CREATOR GROUP are placeholders, in no token: they only mean
                // something once copied onto a new subkey as its creator. OWNER RIGHTS goes to the
                // owner, already checked above. (HKLM\SOFTWARE itself carries a CREATOR OWNER entry.)
                if (sid == "S-1-3-0" || sid == "S-1-3-1" || sid == "S-1-3-4") continue;
                int rights = known.AccessMask & WRITE_RIGHTS;
                if (sid == "S-1-1-0") rights &= ~0x20;
                if (rights != 0) return false;
            }
            return true;
        }
        static byte[] Security(IntPtr key) {
            uint size = 0;
            RegGetKeySecurity(key, 0x1 | 0x4, null, ref size);   // owner and DACL
            if (size == 0) return null;
            var buffer = new byte[size];
            return RegGetKeySecurity(key, 0x1 | 0x4, buffer, ref size) == 0 ? buffer : null;
        }
        static bool AdminOnlyUnder(IntPtr key, int depth) {
            if (depth > MAX_DEPTH || !IsAdminOnly(Security(key))) return false;
            var children = Children(key);
            if (children == null) return false;
            foreach (string child in children) {
                IntPtr sub;
                if (RegOpenKeyExW(key, child, OPEN_LINK, KEY_READ | VIEW64, out sub) != 0) return false;
                try { if (IsLink(sub) || !AdminOnlyUnder(sub, depth + 1)) return false; } finally { RegCloseKey(sub); }
            }
            return true;
        }

        // The key and every key under it pass IsAdminOnly (and none is a link). A tree a standard
        // user can add keys to could get a link planted while it is being moved.
        public static bool IsTreeAdminOnly(string hive, string path) {
            int status;
            IntPtr key = OpenPlain(hive, path, 0, out status);
            if (key == IntPtr.Zero) return false;
            try { return AdminOnlyUnder(key, 0); } finally { RegCloseKey(key); }
        }

        // --- Saving and putting back, without reg.exe ------------------------------------------
        // reg.exe import writes by path and follows any link it meets. Here the tree is read and
        // written only through handles of keys opened or created one part at a time, never a link,
        // and each key gets back its own owner and permissions before anything is written into it.

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int RegQueryInfoKeyW(IntPtr key, IntPtr cls, IntPtr clsLength, IntPtr reserved, out uint subKeys, out uint maxSubKey,
            out uint maxClass, out uint values, out uint maxValueName, out uint maxValue, IntPtr descriptor, IntPtr lastWrite);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int RegEnumValueW(IntPtr key, uint index, StringBuilder name, ref uint nameLength, IntPtr reserved, out uint type, byte[] data, ref uint dataLength);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int RegSetValueExW(IntPtr key, string name, int reserved, uint type, byte[] data, uint size);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int RegCreateKeyExW(IntPtr key, string sub, int reserved, string cls, uint options, uint sam, IntPtr security, out IntPtr result, out uint disposition);
        [DllImport("ntdll.dll")]
        static extern int NtQueryKey(IntPtr key, int infoClass, byte[] info, int length, out int resultLength);
        const uint KEY_WRITE = 0x20006, WRITE_DAC = 0x40000, WRITE_OWNER = 0x80000, CREATED_NEW = 1, REG_LINK = 6;
        const int MAX_VALUE = 64 * 1024 * 1024, INVALID_PARAMETER = 87;
        const string HEADER_V1 = "PitCrew registry 1", HEADER_V2 = "PitCrew registry 2";

        static bool NameUsable(string name) {
            return !string.IsNullOrEmpty(name) && name.Length <= 255 && name.IndexOf('\\') < 0 && Faithful(name);
        }

        // A name the file keeps exactly: no NUL inside and no half of a surrogate pair (UTF-8 would
        // turn those into something else, and the key would come back under another name)
        static bool Faithful(string s) {
            for (int i = 0; i < s.Length; i++) {
                char c = s[i];
                if (c == '\0' || char.IsLowSurrogate(c)) return false;
                if (char.IsHighSurrogate(c)) {
                    if (i + 1 >= s.Length || !char.IsLowSurrogate(s[i + 1])) return false;
                    i++;
                }
            }
            return true;
        }

        // The kernel's name of an open key (\REGISTRY\MACHINE\SOFTWARE\...), or null
        static string KeyName(IntPtr key) {
            var buffer = new byte[1024];
            int length;
            int status = NtQueryKey(key, 3, buffer, buffer.Length, out length);   // KeyNameInformation
            if (status != 0 && length > buffer.Length) {
                buffer = new byte[length];
                status = NtQueryKey(key, 3, buffer, buffer.Length, out length);
            }
            if (status != 0) return null;
            int nameLength = BitConverter.ToInt32(buffer, 0);
            if (nameLength < 0 || nameLength > buffer.Length - 4) return null;
            return Encoding.Unicode.GetString(buffer, 4, nameLength);
        }
        static string HiveName(string hive) {
            if (hive == "HKLM") return @"\REGISTRY\MACHINE";
            if (hive == "HKCU") return @"\REGISTRY\USER\" + System.Security.Principal.WindowsIdentity.GetCurrent().User.Value;
            return null;
        }

        // Opens the child, or creates it when missing, never through a link: REG_OPTION_OPEN_LINK
        // goes to the create call too, and the key that comes back is refused when it is a link or
        // its real name is not exactly parentName\name. A link planted between two calls can't
        // redirect anything written into the key.
        static IntPtr CreatePlain(IntPtr parent, string parentName, string name, uint sam) {
            IntPtr h;
            uint disposition;
            int rc = RegCreateKeyExW(parent, name, 0, null, OPEN_LINK, sam, IntPtr.Zero, out h, out disposition);
            // Without OPEN_LINK where the option is refused: the name check below still holds
            if (rc == INVALID_PARAMETER) rc = RegCreateKeyExW(parent, name, 0, null, 0, sam, IntPtr.Zero, out h, out disposition);
            if (rc != 0) return IntPtr.Zero;
            if (IsLink(h) || !string.Equals(KeyName(h), parentName + "\\" + name, StringComparison.OrdinalIgnoreCase)) { RegCloseKey(h); return IntPtr.Zero; }
            return h;
        }

        static string WriteKey(BinaryWriter w, IntPtr key, int depth) {
            if (depth > MAX_DEPTH) return "too deep";
            byte[] descriptor = Security(key);
            if (descriptor == null) return "cannot read the key's permissions";
            uint subKeys, maxSubKey, maxClass, values, maxName, maxData;
            if (RegQueryInfoKeyW(key, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, out subKeys, out maxSubKey, out maxClass, out values, out maxName, out maxData, IntPtr.Zero, IntPtr.Zero) != 0) return "cannot read the key";
            if (maxData > MAX_VALUE) return "a value is too large to keep";
            var names = new List<string>(); var types = new List<uint>(); var datas = new List<byte[]>();
            var data = new byte[Math.Max(1, maxData)];
            for (uint i = 0; i < values; i++) {
                var sb = new StringBuilder((int)maxName + 2);
                uint nameLength = maxName + 2, dataLength = (uint)data.Length;
                uint type;
                int rc = RegEnumValueW(key, i, sb, ref nameLength, IntPtr.Zero, out type, data, ref dataLength);
                if (rc == NO_MORE) break;
                if (rc != 0) return "the key changed while it was saved";
                string name = sb.ToString();
                if (name.Length != nameLength || !Faithful(name)) return "a value name can't be kept exactly";
                var exact = new byte[dataLength];
                Array.Copy(data, exact, dataLength);
                names.Add(name); types.Add(type); datas.Add(exact);
            }
            var children = Children(key);
            if (children == null) return "cannot list the subkeys";
            w.Write(descriptor.Length);
            w.Write(descriptor);
            w.Write(names.Count);
            for (int i = 0; i < names.Count; i++) { w.Write(names[i]); w.Write(types[i]); w.Write(datas[i].Length); w.Write(datas[i]); }
            w.Write(children.Count);
            foreach (string child in children) {
                if (!NameUsable(child)) return "a key name can't be kept exactly";
                IntPtr sub;
                if (RegOpenKeyExW(key, child, OPEN_LINK, KEY_READ | VIEW64, out sub) != 0) return "cannot open " + child;
                try {
                    if (IsLink(sub)) return "a link appeared: " + child;
                    w.Write(child);
                    string error = WriteKey(w, sub, depth + 1);
                    if (error.Length > 0) return error;
                } finally { RegCloseKey(sub); }
            }
            return "";
        }

        // The saved owner (when Windows lets an administrator set it; TrustedInstaller needs more,
        // and the key then keeps the owner it got) and the saved DACL, then a check that a key only
        // administrators could change is that way again
        static string ApplySecurity(IntPtr key, byte[] saved) {
            RawSecurityDescriptor want;
            try { want = new RawSecurityDescriptor(saved, 0); } catch { return "damaged file"; }
            byte[] now = Security(key);
            RawSecurityDescriptor have = null;
            try { if (now != null) have = new RawSecurityDescriptor(now, 0); } catch { }
            if (want.Owner != null && (have == null || have.Owner == null || have.Owner != want.Owner)) RegSetKeySecurity(key, 0x1, saved);
            // DACL, protected from inheritance or not as it was
            uint protection = (want.ControlFlags & ControlFlags.DiscretionaryAclProtected) != 0 ? 0x80000000u : 0x20000000u;
            if (RegSetKeySecurity(key, 0x4 | protection, saved) != 0) return "cannot put back the key's permissions";
            if (IsAdminOnly(saved) && !IsAdminOnly(Security(key))) return "the key's permissions did not come back";
            return "";
        }

        static string ReadKey(BinaryReader r, IntPtr key, string keyName, int version, int depth) {
            if (depth > MAX_DEPTH) return "too deep";
            if (version >= 2) {
                int length = r.ReadInt32();
                if (length <= 0 || length > 65536) return "damaged file";
                byte[] descriptor = r.ReadBytes(length);
                if (descriptor.Length != length) return "damaged file";
                string error = ApplySecurity(key, descriptor);
                if (error.Length > 0) return error;
            }
            int values = r.ReadInt32();
            if (values < 0 || values > 1000000) return "damaged file";
            for (int i = 0; i < values; i++) {
                string name = r.ReadString();
                uint type = r.ReadUInt32();
                int length = r.ReadInt32();
                if (length < 0 || length > MAX_VALUE || type == REG_LINK) return "damaged file";
                byte[] data = r.ReadBytes(length);
                if (data.Length != length) return "damaged file";
                if (RegSetValueExW(key, name, 0, type, data, (uint)length) != 0) return "cannot write a value";
            }
            int children = r.ReadInt32();
            if (children < 0 || children > 1000000) return "damaged file";
            for (int i = 0; i < children; i++) {
                string name = r.ReadString();
                if (!NameUsable(name)) return "damaged file";
                IntPtr sub = CreatePlain(key, keyName, name, KEY_READ | KEY_WRITE | WRITE_DAC | WRITE_OWNER | VIEW64);
                if (sub == IntPtr.Zero) return "a link or an unusable key: " + name;
                try {
                    string error = ReadKey(r, sub, keyName + "\\" + name, version, depth + 1);
                    if (error.Length > 0) return error;
                } finally { RegCloseKey(sub); }
            }
            return "";
        }

        // Saves the key, its permissions, its values and every key below it to a new file. "" when saved.
        public static string Save(string hive, string path, string file) {
            int status;
            IntPtr key = OpenPlain(hive, path, 0, out status);
            if (key == IntPtr.Zero) return "the key is a link, holds one on its path, or is gone";
            try {
                using (var stream = new FileStream(file, FileMode.CreateNew, FileAccess.Write))
                using (var w = new BinaryWriter(stream, Encoding.UTF8)) {
                    w.Write(HEADER_V2);
                    return WriteKey(w, key, 0);
                }
            } finally { RegCloseKey(key); }
        }

        // For a key put back under HKLM: the nearest key above it that already exists must be one
        // only administrators can change, or a user could have prepared what it lands in
        static string CheckAncestor(string hive, string[] parts) {
            IntPtr current = Hive(hive);
            bool owned = false;
            try {
                for (int i = 0; i < parts.Length - 1; i++) {
                    IntPtr next;
                    int rc = RegOpenKeyExW(current, parts[i], OPEN_LINK, KEY_READ | VIEW64, out next);
                    if (rc == NOT_FOUND) break;
                    if (rc != 0) return "cannot open " + parts[i];
                    if (IsLink(next)) { RegCloseKey(next); return "a key on the way is a link: " + parts[i]; }
                    if (owned) RegCloseKey(current);
                    current = next;
                    owned = true;
                }
                if (!owned) return "";
                return IsAdminOnly(Security(current)) ? "" : "the key it goes back into can be changed by users";
            } finally { if (owned) RegCloseKey(current); }
        }

        // Writes a saved tree back to hive\path: every key on the way and below is opened or created
        // one part at a time and refused if it is a link or not where named; existing keys are
        // reused, values overwritten. Reads files of both versions (1: no permissions kept).
        // requireAdminAncestor: see CheckAncestor. "" when done.
        public static string Restore(string hive, string path, string file, bool requireAdminAncestor) {
            IntPtr root = Hive(hive);
            string rootName = HiveName(hive);
            if (root == IntPtr.Zero || rootName == null || string.IsNullOrEmpty(path)) return "unknown key";
            string[] parts = path.Split('\\');
            foreach (string part in parts) if (!NameUsable(part)) return "unusable key name";
            if (requireAdminAncestor) {
                string error = CheckAncestor(hive, parts);
                if (error.Length > 0) return error;
            }
            using (var stream = new FileStream(file, FileMode.Open, FileAccess.Read))
            using (var r = new BinaryReader(stream, Encoding.UTF8)) {
                int version;
                try {
                    string header = r.ReadString();
                    if (header == HEADER_V2) version = 2; else if (header == HEADER_V1) version = 1; else return "not a PitCrew registry file";
                } catch (Exception) { return "damaged file"; }
                IntPtr current = root;
                string currentName = rootName;
                bool owned = false;
                try {
                    for (int i = 0; i < parts.Length; i++) {
                        uint sam = KEY_READ | KEY_WRITE | VIEW64 | (i == parts.Length - 1 ? WRITE_DAC | WRITE_OWNER : 0);
                        IntPtr next = CreatePlain(current, currentName, parts[i], sam);
                        if (owned) RegCloseKey(current);
                        owned = false;
                        if (next == IntPtr.Zero) return "a key on the way is a link or cannot be opened: " + parts[i];
                        current = next;
                        currentName = currentName + "\\" + parts[i];
                        owned = true;
                    }
                    try { return ReadKey(r, current, currentName, version, 0); } catch (EndOfStreamException) { return "damaged file"; }
                } finally { if (owned) RegCloseKey(current); }
            }
        }
    }

    // Command lines Windows may still run on its own, read in bulk (read only) so that no folder
    // one of them uses is offered as a leftover. Too many keys and files for PowerShell to be quick.
    public static class ProgramClaims {
        static readonly System.Text.RegularExpressions.Regex Field = new System.Text.RegularExpressions.Regex(
            @"<(Command|Arguments|WorkingDirectory)>([^<]*)</\1>", System.Text.RegularExpressions.RegexOptions.IgnoreCase);

        // Command, Arguments and WorkingDirectory of every scheduled task file under folder (the
        // folder walk never enters a link). A command is one path even with spaces, so it comes
        // back quoted.
        public static List<string> TaskCommands(string folder) {
            var list = new List<string>();
            foreach (var e in SafeMove.Walk(folder)) {
                if (e.IsDirectory || e.IsLink || e.Size > 1024 * 1024) continue;
                string text;
                try { text = File.ReadAllText(e.Path); } catch { continue; }
                foreach (System.Text.RegularExpressions.Match m in Field.Matches(text)) {
                    string value = System.Net.WebUtility.HtmlDecode(m.Groups[2].Value).Trim();
                    if (value.Length == 0) continue;
                    bool command = string.Equals(m.Groups[1].Value, "Command", StringComparison.OrdinalIgnoreCase);
                    list.Add(command && value.IndexOf('"') < 0 ? "\"" + value + "\"" : value);
                }
            }
            return list;
        }

        static readonly System.Text.RegularExpressions.Regex Quoted = new System.Text.RegularExpressions.Regex("\"([^\"]+)\"");
        static readonly System.Text.RegularExpressions.Regex Leading = new System.Text.RegularExpressions.Regex(
            @"^([A-Za-z]:\\.*?\.(exe|dll|sys|cmd|bat|ps1))(\s|""|,|$)", System.Text.RegularExpressions.RegexOptions.IgnoreCase);
        static readonly System.Text.RegularExpressions.Regex Token = new System.Text.RegularExpressions.Regex(@"(?:^|[\s=,;])([A-Za-z]:\\[^\s"",;|<>]+)");
        static readonly System.Text.RegularExpressions.Regex Variable = new System.Text.RegularExpressions.Regex("%([^%]*)%");

        // %name% replaced from the known-folder map (lower-case keys); null when any other is left
        static string Expand(string text, System.Collections.IDictionary map) {
            bool bad = false;
            string result = Variable.Replace(text, m => {
                var value = map[m.Groups[1].Value.ToLowerInvariant()] as string;
                if (string.IsNullOrEmpty(value)) { bad = true; return ""; }
                return value;
            });
            return bad || result.IndexOf('%') >= 0 ? null : result;
        }

        // Same rules as ConvertTo-PcLocalPath: a full local path, normalized, or null
        static string LocalPath(string raw, System.Collections.IDictionary map) {
            string text = raw.Trim();
            if (text.Length >= 2 && text[0] == '"' && text[text.Length - 1] == '"') text = text.Substring(1, text.Length - 2).Trim();
            text = Expand(text, map);
            if (text == null || text.Length < 3 || text[1] != ':' || text[2] != '\\') return null;
            char drive = char.ToUpperInvariant(text[0]);
            if (drive < 'A' || drive > 'Z' || text.IndexOf(':', 2) >= 0 || text.IndexOfAny(new char[] { '/', '"', '*', '?', '<', '>', '|' }) >= 0) return null;
            foreach (char c in text) if (c < ' ') return null;
            string full;
            try { full = Path.GetFullPath(text); } catch { return null; }
            return full.Length > 3 ? full.TrimEnd('\\') : full;
        }

        // The folders the command lines name, quoted or not, whether they exist or not, each once:
        // the program at the start (spaces and all, up to its extension) and any other full path
        // in the arguments. A path with an extension counts as a file in its folder. Driver and
        // service paths (\??\C:\..., \SystemRoot\..., system32\...) are read too.
        public static List<string> Folders(IEnumerable<string> texts, System.Collections.IDictionary knownFolders) {
            var result = new List<string>();
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var done = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (string raw in texts) {
                if (string.IsNullOrEmpty(raw) || !done.Add(raw)) continue;
                string text = raw.Trim();
                if (text.StartsWith(@"\??\")) text = text.Substring(4);
                if (text.StartsWith(@"\SystemRoot\", StringComparison.OrdinalIgnoreCase)) text = @"%SystemRoot%\" + text.Substring(12);
                if (text.StartsWith(@"system32\", StringComparison.OrdinalIgnoreCase) || text.StartsWith(@"syswow64\", StringComparison.OrdinalIgnoreCase)) text = @"%SystemRoot%\" + text;
                string expanded = Expand(text, knownFolders);
                if (expanded != null) text = expanded;
                var paths = new List<string>();
                foreach (System.Text.RegularExpressions.Match m in Quoted.Matches(text)) paths.Add(m.Groups[1].Value);
                var lead = Leading.Match(text);
                if (lead.Success) paths.Add(lead.Groups[1].Value);
                foreach (System.Text.RegularExpressions.Match m in Token.Matches(text)) paths.Add(m.Groups[1].Value);
                foreach (string p in paths) {
                    string local = LocalPath(p, knownFolders);
                    if (local == null) continue;
                    string folder = Path.HasExtension(local) ? Path.GetDirectoryName(local) : local;
                    if (!string.IsNullOrEmpty(folder) && seen.Add(folder)) result.Add(folder);
                }
            }
            return result;
        }

        // The default value of LocalServer32 and InprocServer32 under every CLSID in hive\path
        public static List<string> ComServers(string hive, string path) {
            var list = new List<string>();
            var root = hive == "HKLM" ? Microsoft.Win32.RegistryHive.LocalMachine : Microsoft.Win32.RegistryHive.CurrentUser;
            using (var baseKey = Microsoft.Win32.RegistryKey.OpenBaseKey(root, Microsoft.Win32.RegistryView.Registry64))
            using (var clsid = baseKey.OpenSubKey(path)) {
                if (clsid == null) return list;
                foreach (string name in clsid.GetSubKeyNames()) {
                    foreach (string server in new[] { "LocalServer32", "InprocServer32" }) {
                        try {
                            using (var k = clsid.OpenSubKey(name + "\\" + server)) {
                                if (k == null) continue;
                                var v = k.GetValue("", null, Microsoft.Win32.RegistryValueOptions.DoNotExpandEnvironmentNames) as string;
                                if (!string.IsNullOrEmpty(v)) list.Add(v);
                            }
                        } catch { }
                    }
                }
            }
            return list;
        }
    }
}
'@
}

# --- Paths --------------------------------------------------------------------------------------

function Test-PcPathUnder([string]$Path, [string]$Parent) {
    # Strictly inside: C:\A\B is under C:\A, C:\AB is not
    if (-not $Path -or -not $Parent) { return $false }
    return $Path.StartsWith($Parent.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Test-PcPathSame([string]$A, [string]$B) {
    if (-not $A -or -not $B) { return $false }
    return [string]::Equals($A.TrimEnd('\'), $B.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)
}

function Test-PcPathPresent([string]$Path) {
    # Without following a link: a junction whose target is gone still counts as there
    try { [void][IO.File]::GetAttributes($Path); return $true } catch { return $false }
}

function Get-PcKnownFolderMap {
    # The %names% PitCrew expands, from the known-folder API (an elevated PitCrew inherits the
    # user's environment, which any of the user's programs can change); keys in lower case
    $windows = [Environment]::GetFolderPath('Windows')
    @{
        'programfiles'            = [Environment]::GetFolderPath('ProgramFiles')
        'programfiles(x86)'       = [Environment]::GetFolderPath('ProgramFilesX86')
        'commonprogramfiles'      = [Environment]::GetFolderPath('CommonProgramFiles')
        'commonprogramfiles(x86)' = [Environment]::GetFolderPath('CommonProgramFilesX86')
        'programdata'             = [Environment]::GetFolderPath('CommonApplicationData')
        'allusersprofile'         = [Environment]::GetFolderPath('CommonApplicationData')
        'systemroot'              = $windows
        'windir'                  = $windows
        'systemdrive'             = [IO.Path]::GetPathRoot($windows).TrimEnd('\')
    }
}

function Expand-PcKnownFolders([string]$Text) {
    # %ProgramFiles% and the like, from the known-folder API. Any other %name% means the text
    # can't be read safely: $null.
    $map = Get-PcKnownFolderMap
    $state = @{ Bad = $false }
    $out = [regex]::Replace($Text, '%([^%]*)%', {
        param($m)
        $value = $map[$m.Groups[1].Value.ToLowerInvariant()]
        if (-not $value) { $state.Bad = $true; return '' }
        return $value
    })
    if ($state.Bad -or $out.Contains('%')) { return $null }
    return $out
}

function ConvertTo-PcLocalPath([string]$Raw, [switch]$Icon) {
    # A full local path (drive letter, no UNC, no device paths), normalized, or ''
    if (-not $Raw) { return '' }
    $text = $Raw.Trim()
    if ($Icon) {
        # DisplayIcon is "path" or "path,index"
        if ($text -notmatch '^"?(?<p>[^",]+)"?\s*(,\s*-?\d+)?$') { return '' }
        $text = $Matches['p'].Trim()
    } elseif ($text.Length -ge 2 -and $text.StartsWith('"') -and $text.EndsWith('"')) {
        $text = $text.Substring(1, $text.Length - 2).Trim()
    }
    $text = Expand-PcKnownFolders $text
    if (-not $text) { return '' }
    if ($text -notmatch '^[A-Za-z]:\\' -or $text -match '[/"*?<>|\x00-\x1f]' -or $text.IndexOf(':', 2) -ge 0) { return '' }
    try { $full = [IO.Path]::GetFullPath($text) } catch { return '' }
    if ($full.Length -gt 3) { $full = $full.TrimEnd('\') }
    return $full
}

function Resolve-PcExePath([string]$Path) {
    # An existing .exe on a local drive, written as a plain full path: no "..", no short tricks,
    # no alternate data stream. Returns the real (link-resolved) path, or $null.
    if ($Path -notmatch '^[A-Za-z]:\\' -or $Path -match '[/"*?<>|\x00-\x1f]' -or $Path.IndexOf(':', 2) -ge 0) { return $null }
    if ($Path.Contains('\\') -or -not $Path.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { return $null }
    try { $full = [IO.Path]::GetFullPath($Path) } catch { return $null }
    if (-not [string]::Equals($full, $Path, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    try { $drive = (New-Object IO.DriveInfo $full.Substring(0, 1)).DriveType } catch { return $null }
    # A mapped network drive is a drive letter too, and its files can be changed from elsewhere
    if (@('Fixed', 'Removable') -notcontains [string]$drive) { return $null }
    if (-not [IO.File]::Exists($full)) { return $null }
    $final = [PitCrew.SafeDelete]::FinalPath($full)
    if (-not $final -or $final -notmatch '^[A-Za-z]:\\' -or -not $final.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { return $null }
    return $final
}

# Programs that run code named in their arguments (a script, a DLL, a package): their own trust
# says nothing about what they would run, so such command lines are never launched
$script:PcLauncherExes = @(
    'rundll32.exe', 'regsvr32.exe', 'msiexec.exe', 'mshta.exe', 'wscript.exe', 'cscript.exe', 'cmd.exe',
    'powershell.exe', 'powershell_ise.exe', 'pwsh.exe', 'conhost.exe', 'explorer.exe', 'wsl.exe', 'bash.exe',
    'sh.exe', 'python.exe', 'pythonw.exe', 'py.exe', 'pyw.exe', 'java.exe', 'javaw.exe', 'node.exe',
    'dotnet.exe', 'hh.exe', 'forfiles.exe', 'schtasks.exe', 'sc.exe', 'reg.exe', 'regedit.exe',
    'msbuild.exe', 'installutil.exe', 'regasm.exe', 'regsvcs.exe', 'certutil.exe', 'bitsadmin.exe'
)

function Get-PcMsiexecPath { Join-Path ([Environment]::GetFolderPath('System')) 'msiexec.exe' }

function ConvertFrom-PcUninstallString {
    # The program to start and its arguments, or $null when the command line can't be read safely.
    # Nothing here starts anything; the only command lines accepted are a local .exe (quoted, or
    # unquoted with spaces when exactly one reading names an existing .exe) and MsiExec /I or /X
    # with a product code, which becomes "msiexec.exe /x {code}" from System32.
    param([string]$Command, [string]$KeyName)
    if (-not $Command) { return $null }
    $text = $Command.Trim()
    if ($text.Length -eq 0 -or $text.Length -gt 2048 -or $text -match '[\x00-\x1f]') { return $null }
    $text = Expand-PcKnownFolders $text
    if (-not $text) { return $null }

    $msi = [regex]::Match($text, '^"?(?<path>(?:[A-Za-z]:\\[^"\s]*\\)?msiexec(?:\.exe)?)"?\s*[/-](?<op>[ix])\s*(?<arg>[^\s]*)', 'IgnoreCase')
    if ($msi.Success) {
        $path = $msi.Groups['path'].Value
        if ($path.Contains('\')) {
            $folder = Split-Path $path -Parent
            $system = [Environment]::GetFolderPath('System')
            $wow = [Environment]::GetFolderPath('SystemX86')
            if (-not (Test-PcPathSame $folder $system) -and -not (Test-PcPathSame $folder $wow)) { return $null }
        }
        $arg = $msi.Groups['arg'].Value
        $guid = $null
        if ($arg) {
            $bare = $arg.Trim('{', '}')
            if ($arg -notmatch '^\{?[^{}]+\}?$' -or -not (Test-PcGuid $bare)) { return $null }
            $guid = $bare
        } elseif ($KeyName -match '^\{(?<g>[^{}]+)\}$' -and (Test-PcGuid $Matches['g'])) {
            # Only a key named exactly {product code}; {code}_is1 and friends are not MSI products
            $guid = $Matches['g']
        }
        if (-not $guid) { return $null }
        return [pscustomobject]@{ FilePath = Get-PcMsiexecPath; Arguments = '/x {' + $guid.ToUpperInvariant() + '}' }
    }

    if ($text.StartsWith('"')) {
        $end = $text.IndexOf('"', 1)
        if ($end -lt 2) { return $null }
        $file = Resolve-PcExePath $text.Substring(1, $end - 1)
        $rest = $text.Substring($end + 1)
        # "C:\x.exe"more would be read differently by Windows and by us
        if ($rest -and -not [char]::IsWhiteSpace($rest[0])) { return $null }
    } else {
        $tokens = $text.Split(' ')
        $found = @()
        for ($i = 0; $i -lt $tokens.Count; $i++) {
            $prefix = ($tokens[0..$i] -join ' ')
            if (-not $prefix.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { continue }
            $resolved = Resolve-PcExePath $prefix
            if ($resolved) { $found += , @($resolved, $i) }
        }
        # Two readings that both name a real program: which one Windows would start isn't obvious
        if ($found.Count -ne 1) { return $null }
        $file = $found[0][0]
        $index = [int]$found[0][1]
        $rest = if ($index + 1 -lt $tokens.Count) { $tokens[($index + 1)..($tokens.Count - 1)] -join ' ' } else { '' }
    }
    if (-not $file) { return $null }
    if ($script:PcLauncherExes -contains (Split-Path $file -Leaf).ToLowerInvariant()) { return $null }
    return [pscustomobject]@{ FilePath = $file; Arguments = $rest.Trim() }
}

function Test-PcUninstallerTrusted([string]$Path, [hashtable]$Cache, [switch]$WithSiblings) {
    # Only administrators may be able to change the program (or folder) or any folder on its way.
    # The known system folders (Windows, Program Files, ProgramData) are the anchors: they belong to
    # TrustedInstaller or let users create new subfolders, which Test-PcPathTrusted rightly
    # rejects, but no user can rename or replace what is already inside them. Every folder below
    # the anchor and the item itself must pass Test-PcPathTrusted. Off those folders (another
    # drive, C:\Tools) everything below the drive root must. A folder that doesn't exist is judged
    # by the nearest one that does: whoever can write there can create it.
    if (-not $Cache) { $Cache = @{} }
    $anchors = @('Windows', 'ProgramFiles', 'ProgramFilesX86', 'CommonApplicationData') |
        ForEach-Object { [Environment]::GetFolderPath($_) } | Where-Object { $_ } | Sort-Object Length -Descending
    $anchor = $anchors | Where-Object { Test-PcPathUnder $Path $_ } | Select-Object -First 1
    if (-not $anchor) { $anchor = [IO.Path]::GetPathRoot($Path) }
    $probe = $Path
    while ($probe -and (Test-PcPathUnder $probe $anchor) -and -not (Test-PcPathPresent $probe)) { $probe = Split-Path $probe -Parent }
    while ($probe -and (Test-PcPathUnder $probe $anchor)) {
        $key = $probe.ToLowerInvariant()
        if (-not $Cache.ContainsKey($key)) { $Cache[$key] = [bool](Test-PcPathTrusted $probe) }
        if (-not $Cache[$key]) { return $false }
        $probe = Split-Path $probe -Parent
    }
    if ($WithSiblings -and (Test-PcPathPresent $Path)) {
        # Every file beside the uninstaller too: Inno Setup runs the commands in unins000.dat, and
        # DLLs load from the program's own folder
        $folder = Split-Path $Path -Parent
        $key = 'files|' + $folder.ToLowerInvariant()
        if (-not $Cache.ContainsKey($key)) {
            $Cache[$key] = -not @(Get-ChildItem -LiteralPath $folder -Force -File -ErrorAction SilentlyContinue |
                Where-Object { -not (Test-PcPathTrusted $_.FullName) } | Select-Object -First 1).Count
        }
        if (-not $Cache[$key]) { return $false }
    }
    return $true
}

function ConvertTo-PcPackedGuid([string]$Guid) {
    # Windows Installer files products under a "packed" code: each of the first three groups
    # reversed, then each byte of the rest with its two digits swapped
    $hex = ($Guid.Trim().Trim('{', '}') -replace '-', '').ToUpperInvariant()
    if ($hex -notmatch '^[0-9A-F]{32}$') { return $null }
    $out = (-join $hex.Substring(0, 8)[7..0]) + (-join $hex.Substring(8, 4)[3..0]) + (-join $hex.Substring(12, 4)[3..0])
    for ($i = 16; $i -lt 32; $i += 2) { $out += $hex.Substring($i + 1, 1) + $hex.Substring($i, 1) }
    return $out
}

function Get-PcMsiInstallLocation([string]$ProductCode) {
    # Replaced in the tests. Where Windows Installer says a per-machine product lives, for the
    # entries that leave InstallLocation empty (common for MSI)
    $packed = ConvertTo-PcPackedGuid $ProductCode
    if (-not $packed) { return '' }
    $props = Get-Item -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData\S-1-5-18\Products\$packed\InstallProperties" -ErrorAction SilentlyContinue
    if (-not $props) { return '' }
    return ([string](Get-PcKeyValue $props 'InstallLocation')).Trim()
}

# --- Inventory ----------------------------------------------------------------------------------

function Get-PcKeyValue($Key, [string]$Name) {
    # Unexpanded: expanding would use this process's environment (see Expand-PcKnownFolders)
    try { return $Key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } catch { return $null }
}

function Test-PcRegistryKeyTrusted($Key) {
    # Replaced in the tests (their keys belong to the test user). Only administrators may be able
    # to change an uninstall entry PitCrew runs: an entry a user can edit is an HKCU entry in all
    # but name (rewritten arguments for a trusted program, another program's folder as its own).
    try { return [PitCrew.SafeRegistry]::IsAdminOnly($Key.GetAccessControl('Owner, Access').GetSecurityDescriptorBinaryForm()) } catch { return $false }
}

function Get-PcLaunchDecision([string]$Scope, [string]$UninstallString, [string]$KeyName, [hashtable]$Cache, [bool]$KeyTrusted = $true, [string]$InstallLocation) {
    # The escalation rule: never run, as administrator, a command line a non-administrator could
    # have written (an HKCU entry, or an HKLM entry a user can edit) or pointed at (a program in a
    # folder a user can change). The program's own folder counts too: uninstallers (msiexec
    # included) often run helpers from it.
    $command = ConvertFrom-PcUninstallString -Command $UninstallString -KeyName $KeyName
    $launch = 'settings'
    $location = ''
    $locationOk = $true
    if ($InstallLocation) {
        $location = ConvertTo-PcLocalPath $InstallLocation
        $locationOk = [bool]($location -and (Test-PcUninstallerTrusted $location $Cache))
    }
    $why = if ($Scope -ne 'machine') { 'user' }
        elseif (-not $command) { 'unparsed' }
        elseif (-not $KeyTrusted -or -not $locationOk) { 'untrusted' }
        # msiexec comes from System32 by the known-folder API, never from the registry
        elseif ((Test-PcPathSame $command.FilePath (Get-PcMsiexecPath)) -or (Test-PcUninstallerTrusted $command.FilePath $Cache -WithSiblings)) { $launch = 'elevated'; '' }
        else { 'untrusted' }
    [pscustomobject]@{ Launch = $launch; LaunchWhy = $why; Command = $command }
}

function ConvertTo-PcProgram($Key, $Root, [hashtable]$Cache) {
    # One uninstall key as a program, or $null when it isn't one the list shows
    $keyName = [string]$Key.PSChildName
    if (-not $keyName -or $keyName -eq 'PitCrew') { return $null }   # PitCrew's own entry (src\Setup.ps1)
    if ([string](Get-PcKeyValue $Key 'SystemComponent') -eq '1') { return $null }
    if ([string](Get-PcKeyValue $Key 'ParentKeyName')) { return $null }
    if (@('Update', 'Hotfix', 'Security Update') -contains ([string](Get-PcKeyValue $Key 'ReleaseType')).Trim()) { return $null }
    $name = ([string](Get-PcKeyValue $Key 'DisplayName')).Trim()
    $uninstall = ([string](Get-PcKeyValue $Key 'UninstallString')).Trim()
    if (-not $name -or -not $uninstall) { return $null }

    $date = $null
    $parsed = [datetime]::MinValue
    if ([datetime]::TryParseExact(([string](Get-PcKeyValue $Key 'InstallDate')).Trim(), 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$parsed)) { $date = $parsed }
    $size = $null
    $kb = [int64]0
    if ([int64]::TryParse([string](Get-PcKeyValue $Key 'EstimatedSize'), [ref]$kb) -and $kb -gt 0) { $size = $kb * 1KB }

    $location = ([string](Get-PcKeyValue $Key 'InstallLocation')).Trim()
    # The entry's own permissions only matter for one PitCrew might run
    $keyTrusted = if ($Root.Scope -eq 'machine') { [bool](Test-PcRegistryKeyTrusted $Key) } else { $false }
    # No InstallLocation (common for MSI): where Windows Installer says the product is
    $judged = $location
    if (-not $location -and $Root.Scope -eq 'machine') {
        $code = if ($keyName -match '^\{[^{}]+\}$') { $keyName } elseif ($uninstall -match 'msiexec.*?(\{[0-9A-Fa-f-]{36}\})') { $Matches[1] } else { '' }
        if ($code) { $judged = Get-PcMsiInstallLocation $code }
    }
    $decision = Get-PcLaunchDecision $Root.Scope $uninstall $keyName $Cache $keyTrusted $judged
    $isMsi =[string](Get-PcKeyValue $Key 'WindowsInstaller') -eq '1' -or
        ($decision.Command -and (Test-PcPathSame $decision.Command.FilePath (Get-PcMsiexecPath)))
    $productCode = $null
    if ($keyName -match '^\{(?<g>[^{}]+)\}$' -and (Test-PcGuid $Matches['g'])) { $productCode = $keyName.ToUpperInvariant() }
    elseif ($isMsi -and $decision.Command -and $decision.Command.Arguments -match '\{(?<g>[^{}]+)\}') { $productCode = '{' + $Matches['g'] + '}' }
    $publisher = ([string](Get-PcKeyValue $Key 'Publisher')).Trim()

    [pscustomobject]@{
        Id              = '{0}|{1}|{2}' -f $Root.Scope, $Root.View, $keyName
        Key             = $Root.Path.TrimEnd('\') + '\' + $keyName
        KeyName         = $keyName
        Scope           = $Root.Scope
        View            = $Root.View
        Name            = $name
        Publisher       = $publisher
        Version         = ([string](Get-PcKeyValue $Key 'DisplayVersion')).Trim()
        InstallDate     = $date
        SizeBytes       = $size
        InstallLocation = $location
        DisplayIcon     = ([string](Get-PcKeyValue $Key 'DisplayIcon')).Trim()
        UninstallString = $uninstall
        IsMsi           = [bool]$isMsi
        ProductCode     = $productCode
        Shared          = Test-PcSharedProgram $name $publisher
        Launch          = $decision.Launch
        LaunchWhy       = $decision.LaunchWhy
        Command         = $decision.Command
    }
}

function Get-PcInstalledPrograms {
    # Read only: runs every time the page opens and writes nothing (no log either)
    param([object[]]$Roots)
    if (-not $PSBoundParameters.ContainsKey('Roots')) { $Roots = Get-PcUninstallRoots }
    $cache = @{}
    $all = @(foreach ($root in @($Roots)) {
        foreach ($key in @(Get-ChildItem -LiteralPath $root.Path -ErrorAction SilentlyContinue)) {
            $program = ConvertTo-PcProgram $key $root $cache
            if ($program) { $program }
        }
    })
    # Installers that register in both the 64 and the 32-bit view show the same product twice:
    # one is kept, the one PitCrew can run first, then the 64-bit one
    $keep = @($all | Where-Object Scope -ne 'machine')
    foreach ($group in @($all | Where-Object Scope -eq 'machine' | Group-Object { '{0}|{1}' -f $_.Name.ToLowerInvariant(), $_.Version })) {
        $items = @($group.Group)
        if (@($items | ForEach-Object View | Sort-Object -Unique).Count -lt 2) { $keep += $items; continue }
        $keep += @($items | Sort-Object @{ Expression = { $_.Launch -ne 'elevated' } }, @{ Expression = { $_.View -ne '64' } }, Id)[0]
    }
    $keep | Sort-Object Name, Id
}

function Open-PcAppsSettings {
    Assert-PcRealSystem 'open Settings'
    # Started through explorer.exe, which hands the link to the user's own shell: Settings opens
    # with the user's rights, not PitCrew's
    $explorer = Join-Path ([Environment]::GetFolderPath('Windows')) 'explorer.exe'
    Start-Process -FilePath $explorer -ArgumentList 'ms-settings:appsfeatures'
}

# --- Uninstalling -------------------------------------------------------------------------------

function Get-PcProgramSnapshot($Program) {
    # What is known about the program before its uninstaller runs: the leftover search needs it
    # after the uninstall key is gone
    $icon = ConvertTo-PcLocalPath $Program.DisplayIcon -Icon
    $uninstaller = ''
    $command = $Program.Command
    if ($command -and $command.FilePath -and -not (Test-PcPathSame $command.FilePath (Get-PcMsiexecPath))) {
        $uninstaller = Split-Path $command.FilePath -Parent
    }
    [pscustomobject]@{
        Id                = [string]$Program.Id
        Key               = [string]$Program.Key
        KeyName           = [string]$Program.KeyName
        Scope             = [string]$Program.Scope
        View              = [string]$Program.View
        Name              = [string]$Program.Name
        Publisher         = [string]$Program.Publisher
        InstallLocation   = ConvertTo-PcLocalPath $Program.InstallLocation
        IconFolder        = if ($icon) { Split-Path $icon -Parent } else { '' }
        UninstallerFolder = $uninstaller
    }
}

# System reads and the launcher, replaced by fakes in the tests
function Test-PcUninstallKeyPresent([string]$Key) { Test-Path -LiteralPath $Key }
function Get-PcNow { Get-Date }
function Start-PcPause([int]$Milliseconds) { Start-Sleep -Milliseconds $Milliseconds }

function New-PcUninstallerStartInfo($Command, [string]$TempDir) {
    # CreateProcess with the program named on its own: no shell reads the command line. The
    # environment is built from nothing, only from places a user can't change: an elevated
    # uninstaller must not load what a variable points at (a profiler DLL, Java agent options,
    # PowerShell modules, OpenSSL or Qt plugins...). NSIS, Inno and InstallShield copy themselves to
    # %TEMP% and run the copy as administrator, so TEMP is a folder only administrators can write to.
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $Command.FilePath
    $info.Arguments = [string]$Command.Arguments
    $info.UseShellExecute = $false
    $info.WorkingDirectory = Split-Path $Command.FilePath -Parent
    $vars = $info.EnvironmentVariables
    $vars.Clear()
    foreach ($pair in (Get-PcUninstallerEnvironment $TempDir).GetEnumerator()) { if ($pair.Value) { $vars[$pair.Key] = [string]$pair.Value } }
    return $info
}

function Get-PcUninstallerEnvironment([string]$TempDir) {
    # Known folders, the account's own names (not the variables), and the processor facts from the
    # machine environment (HKLM, only administrators can change it)
    $windows = [Environment]::GetFolderPath('Windows')
    $system = [Environment]::GetFolderPath('System')
    $machine = Get-Item -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -ErrorAction SilentlyContinue
    $set = [ordered]@{
        SystemRoot = $windows; windir = $windows; SystemDrive = [IO.Path]::GetPathRoot($windows).TrimEnd('\')
        ComSpec = Join-Path $system 'cmd.exe'; OS = 'Windows_NT'
        PATH = @($system, $windows, (Join-Path $system 'Wbem'), (Join-Path $system 'WindowsPowerShell\v1.0')) -join ';'
        PATHEXT = '.COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC'
        TEMP = $TempDir; TMP = $TempDir
        ProgramFiles = [Environment]::GetFolderPath('ProgramFiles'); 'ProgramFiles(x86)' = [Environment]::GetFolderPath('ProgramFilesX86')
        CommonProgramFiles = [Environment]::GetFolderPath('CommonProgramFiles'); 'CommonProgramFiles(x86)' = [Environment]::GetFolderPath('CommonProgramFilesX86')
        ProgramData = [Environment]::GetFolderPath('CommonApplicationData'); ALLUSERSPROFILE = [Environment]::GetFolderPath('CommonApplicationData')
        PUBLIC = [PitCrew.SafeMove]::KnownFolder('DFDF76A2-C82A-4D63-906A-5644AC457385')
        USERPROFILE = [Environment]::GetFolderPath('UserProfile'); APPDATA = [Environment]::GetFolderPath('ApplicationData')
        LOCALAPPDATA = [Environment]::GetFolderPath('LocalApplicationData')
        COMPUTERNAME = [Environment]::MachineName; USERNAME = [Environment]::UserName; USERDOMAIN = [Environment]::UserDomainName
        NUMBER_OF_PROCESSORS = [string][Environment]::ProcessorCount
    }
    if ([Environment]::Is64BitProcess) { $set['ProgramW6432'] = $set['ProgramFiles']; $set['CommonProgramW6432'] = $set['CommonProgramFiles'] }
    if ($machine) {
        foreach ($name in 'PROCESSOR_ARCHITECTURE', 'PROCESSOR_IDENTIFIER', 'PROCESSOR_LEVEL', 'PROCESSOR_REVISION') { $set[$name] = [string](Get-PcKeyValue $machine $name) }
    }
    return $set
}

function Start-PcUninstaller($Command, [string]$TempDir) {
    Assert-PcRealSystem "run $($Command.FilePath)"
    return [Diagnostics.Process]::Start((New-PcUninstallerStartInfo $Command $TempDir))
}

function Clear-PcUninstallTemp([string]$Root) {
    # Temp folders of earlier uninstalls (a copy still running then kept its files). Only those a
    # day old: another PitCrew window may be running an uninstall right now.
    $rootFinal = [PitCrew.SafeDelete]::FinalPath($Root)
    foreach ($dir in @(Get-ChildItem -LiteralPath $Root -Force -ErrorAction SilentlyContinue)) {
        if ($dir.CreationTime -lt (Get-Date).AddDays(-1)) { try { [void](Remove-PcSafeTree $dir.FullName $rootFinal) } catch { } }
    }
}

function Get-PcUninstallerProcesses([int[]]$Known, [datetime]$Since) {
    # The uninstaller and every process it started since $Since (NSIS and Inno Setup copy
    # themselves to Temp, start the copy and exit at once). Known: every id seen so far, so a child
    # started just before its parent exited is still found; Alive: those still running.
    $all = @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, CreationDate -ErrorAction SilentlyContinue)
    $set = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($id in @($Known)) { [void]$set.Add($id) }
    do {
        $added = $false
        foreach ($p in $all) {
            if (-not $set.Contains([int]$p.ProcessId) -and $set.Contains([int]$p.ParentProcessId) -and $p.CreationDate -ge $Since) {
                [void]$set.Add([int]$p.ProcessId)
                $added = $true
            }
        }
    } while ($added)
    # The start time also keeps out a process that got a finished uninstaller's id
    $alive = @($all | Where-Object { $set.Contains([int]$_.ProcessId) -and $_.CreationDate -ge $Since } | ForEach-Object { [int]$_.ProcessId })
    [pscustomobject]@{ Known = @($set); Alive = $alive }
}

function Read-PcListedProgram([string]$Scope, [string]$View, [string]$KeyName) {
    # The program as the registry lists it now, from the known roots only: what the page passes in
    # names the key, but the command line that runs is always read again here
    if (-not $KeyName -or $KeyName.Contains('\') -or $KeyName.Contains('/')) { throw "Invalid uninstall key name: $KeyName" }
    $root = @(Get-PcUninstallRoots) | Where-Object { $_.Scope -eq $Scope -and $_.View -eq $View } | Select-Object -First 1
    if (-not $root) { throw "Unknown uninstall list: $Scope $View" }
    $path = $root.Path.TrimEnd('\') + '\' + $KeyName
    $key = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
    if (-not $key) { return [pscustomobject]@{ Listed = $false; Program = $null } }
    [pscustomobject]@{ Listed = $true; Program = (ConvertTo-PcProgram $key $root @{}) }
}

function Invoke-PcUninstall {
    # Runs the program's own uninstaller (interactive, as the program made it) and waits until its
    # uninstall key is gone. Meant for a background job; $Sync.Cancel stops the waiting, never the
    # uninstaller itself. KeyGone: the key is really gone and the uninstaller has finished, the
    # only time a leftover search makes sense (not after a restart code with the key still there).
    param([Parameter(Mandatory)]$Program, [System.Collections.IDictionary]$Sync, [int]$TimeoutMinutes = 30)
    $result = [pscustomobject]@{ Id = [string]$Program.Id; Name = [string]$Program.Name; Result = 'failed'; ExitCode = $null; Snapshot = $null; KeyGone = $false }
    if ($Program.Launch -ne 'elevated') { $result.Result = 'notAllowed'; return $result }
    try {
        $now = Read-PcListedProgram $Program.Scope $Program.View $Program.KeyName
    } catch {
        Write-PcLog "Uninstall of $($Program.Name) not started: $($_.Exception.Message)" 'Error'
        return $result
    }
    if (-not $now.Listed) {
        # Removed since the list was read (another window, Settings): nothing to run, and the
        # leftover search can still use what the list knew
        $result.Result = 'removed'
        $result.KeyGone = $true
        $result.Snapshot = Get-PcProgramSnapshot $Program
        return $result
    }
    $fresh = $now.Program
    # The registry may have changed since the list was read: the rule is checked on what is there now
    if (-not $fresh -or $fresh.Launch -ne 'elevated') {
        Write-PcLog "Uninstall of $($Program.Name) refused: the entry changed and is no longer one PitCrew may run" 'Warn'
        $result.Result = 'notAllowed'
        return $result
    }
    $result.Snapshot = Get-PcProgramSnapshot $fresh
    if ($Sync) { $Sync.Status = Get-PcText 'programs.waiting' -FormatArgs $fresh.Name }

    # A second of margin: the clock and the process start times are not read at the same instant
    $started = (Get-PcNow).AddSeconds(-1)
    $tempDir = $null
    $tempRootFinal = $null
    try {
        # A Temp folder only administrators can write to, for this uninstall alone
        $tempRoot = Get-PcDataPath 'uninstall-temp'
        $tempRootFinal = [PitCrew.SafeDelete]::FinalPath($tempRoot)
        Clear-PcUninstallTemp $tempRoot
        $tempDir = Join-Path $tempRoot ([guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($tempDir)
        $process = Start-PcUninstaller $fresh.Command $tempDir
        if (-not $process) { throw 'the process did not start' }
    } catch {
        Write-PcLog "Uninstall of $($fresh.Name) could not start $($fresh.Command.FilePath): $($_.Exception.Message)" 'Error'
        if ($tempDir) { try { [void](Remove-PcSafeTree $tempDir $tempRootFinal) } catch { } }
        return $result
    }
    # The program only: arguments can hold anything, and the log can be read by every user
    Write-PcLog "Uninstall of $($fresh.Name) started: $($fresh.Command.FilePath)"
    $deadline = (Get-PcNow).AddMinutes($TimeoutMinutes)
    # Not the WindowsInstaller flag: a bootstrapper can set it and still hand over to a copy of itself
    $viaMsiexec = Test-PcPathSame $fresh.Command.FilePath (Get-PcMsiexecPath)
    $known = @([int]$process.Id)
    $quiet = 0
    $exited = $false
    $goneSince = $null
    try {
        while ($true) {
            if ($Sync -and $Sync.Cancel) { $result.Result = 'cancelled'; break }
            if (-not $exited -and $process.HasExited) {
                $exited = $true
                $result.ExitCode = try { [int]$process.ExitCode } catch { $null }
            }
            if ($exited) {
                # 3010 and 1641: done, Windows has to restart to finish
                $restart = @(3010, 1641) -contains $result.ExitCode
                $listed = Test-PcUninstallKeyPresent $fresh.Key
                # msiexec waits for the whole uninstall: once it has exited the answer is final
                if ($viaMsiexec) {
                    $result.KeyGone = -not $listed
                    $result.Result = if ($restart) { 'restartToFinish' } elseif ($listed) { 'stillListed' } else { 'removed' }
                    break
                }
                $tree = Get-PcUninstallerProcesses $known $started
                $known = @($tree.Known)
                $busy = @($tree.Alive).Count -gt 0
                if (-not $listed) {
                    # The key often goes while the copy in Temp is still deleting files: wait for it
                    # to finish (two minutes at most, a browser it opened may stay for hours)
                    if (-not $goneSince) { $goneSince = Get-PcNow }
                    if (-not $busy -or ((Get-PcNow) - $goneSince).TotalMinutes -ge 2) {
                        $result.KeyGone = $true
                        $result.Result = if ($restart) { 'restartToFinish' } else { 'removed' }
                        break
                    }
                } else {
                    # Still listed: once nothing it started is left for three checks in a row, the
                    # user cancelled or it failed
                    $goneSince = $null
                    if ($busy) { $quiet = 0 } else { $quiet++ }
                    if ($quiet -ge 3) { $result.Result = 'stillListed'; break }
                }
            }
            if ((Get-PcNow) -ge $deadline) {
                $result.KeyGone = $exited -and -not (Test-PcUninstallKeyPresent $fresh.Key)
                $result.Result = if ($result.KeyGone) { 'removed' } else { 'stillListed' }
                break
            }
            Start-PcPause 2000
        }
    } finally {
        # What the uninstaller left in its Temp folder; files a copy still holds stay until next time
        try { [void](Remove-PcSafeTree $tempDir $tempRootFinal) } catch { }
    }
    Write-PcLog "Uninstall of $($fresh.Name): $($result.Result) (exit code $($result.ExitCode), key gone $($result.KeyGone))"
    return $result
}

# --- Leftovers ----------------------------------------------------------------------------------

function Get-PcLeftoverRoots {
    # The only places leftovers are looked for. Tests pass their own (folders under the test folder,
    # keys under the test key).
    [ordered]@{
        ProgramFiles      = [Environment]::GetFolderPath('ProgramFiles')
        ProgramFilesX86   = [Environment]::GetFolderPath('ProgramFilesX86')
        ProgramData       = [Environment]::GetFolderPath('CommonApplicationData')
        RoamingAppData    = [Environment]::GetFolderPath('ApplicationData')
        LocalAppData      = [Environment]::GetFolderPath('LocalApplicationData')
        # FOLDERID_LocalAppDataLow has no .NET name
        LocalLow          = [PitCrew.SafeMove]::KnownFolder('A520A1A4-1780-4FF6-BD18-167343C5AF16')
        StartMenuCommon   = [Environment]::GetFolderPath('CommonPrograms')
        StartMenuUser     = [Environment]::GetFolderPath('Programs')
        RegistryMachine   = 'HKLM:\SOFTWARE'
        RegistryMachine32 = 'HKLM:\SOFTWARE\WOW6432Node'
        RegistryUser      = 'HKCU:\Software'
    }
}

$script:PcFolderRootNames = @('ProgramFiles', 'ProgramFilesX86', 'ProgramData', 'RoamingAppData', 'LocalAppData', 'LocalLow')
$script:PcStartMenuRootNames = @('StartMenuCommon', 'StartMenuUser')
$script:PcRegistryRootNames = @('RegistryMachine', 'RegistryMachine32', 'RegistryUser')
# Per-user places: skipped when PitCrew runs as another account, and the only ones an HKCU entry
# (written by the user) can point the search at
$script:PcUserRootNames = @('RoamingAppData', 'LocalAppData', 'LocalLow', 'StartMenuUser', 'RegistryUser')
# Names never offered at any depth below a root: shared by many programs or part of Windows
$script:PcDeniedFolderNames = @('Common Files', 'Microsoft*', 'Windows*', 'Package Cache', 'Packages', 'WindowsApps', 'Temp', 'System32', 'SysWOW64', 'PitCrew*')
$script:PcDeniedKeyNames = @('Classes', 'Policies', 'Microsoft*', 'Windows*', 'Wow6432Node', 'Clients', 'RegisteredApplications', 'PitCrew*')

function Test-PcDeniedName([string]$Name, [string[]]$Patterns) {
    foreach ($p in $Patterns) { if ($Name -like $p) { return $true } }
    return $false
}

function Test-PcNameUsable([string]$Name) {
    # A name that can be one folder or key name as it is: HKCU entries are written by the user, and
    # "..\..\Windows" must never become a path
    return [bool]($Name -and $Name.Length -le 120 -and $Name.Trim() -eq $Name -and $Name -ne '.' -and $Name -ne '..' -and
        -not $Name.EndsWith('.') -and $Name -notmatch '[\\/:*?"<>|\x00-\x1f]')
}

function Get-PcNameVariants([string]$Name) {
    # The display name, and the same without a trailing version: " 1.2", " - 1.2.3", " version
    # 0.40.18", " v2.1.0", optionally followed by an architecture tag such as " (x64)". Only a
    # version with at least one dot is removed, so "Office 2016" stays whole.
    $name = ([string]$Name).Trim()
    $out = @($name)
    $m = [regex]::Match($name, '^(?<base>.+?)(\s+-)?\s+(version\s+)?v?\d+(\.\d+){1,3}(\s*\((x64|x86|arm64|64-bit|32-bit)\))?$', 'IgnoreCase')
    if ($m.Success -and $m.Groups['base'].Value.Trim() -match '[A-Za-z]') { $out += $m.Groups['base'].Value.Trim() }
    @($out | Where-Object { Test-PcNameUsable $_ } | Select-Object -Unique)
}

function Get-PcPublisherVariants([string]$Publisher) {
    # The publisher, and the same without a trailing company form ("Google LLC" -> "Google"); only
    # the forms listed here, whole words at the end
    $pub = ([string]$Publisher).Trim()
    $out = @($pub)
    $m = [regex]::Match($pub, '^(?<base>.+?),?\s+(Inc\.?|LLC|L\.L\.C\.|Ltd\.?|Limited|GmbH|Corp\.?|Corporation|Co\.,?\s*Ltd\.?|S\.A\.|AG|B\.V\.|SAS|Pty\.?\s+Ltd\.?)$', 'IgnoreCase')
    if ($m.Success) { $out += $m.Groups['base'].Value.Trim() }
    @($out | Where-Object { Test-PcNameUsable $_ } | Select-Object -Unique)
}

function ConvertTo-PcRegistryParts([string]$Key) {
    if ($Key -notmatch '^(?<hive>HKLM|HKCU):\\(?<sub>[^\\].*)$') { return $null }
    $hive = $Matches['hive'].ToUpperInvariant()
    $sub = $Matches['sub'].TrimEnd('\')
    $long = if ($hive -eq 'HKLM') { 'HKEY_LOCAL_MACHINE' } else { 'HKEY_CURRENT_USER' }
    [pscustomobject]@{ Hive = $hive; Sub = $sub; Native = "$hive\$sub"; Long = "$long\$sub" }
}

function Get-PcCommandFolders([string[]]$Text) {
    # Folders command lines name, quoted or not, whether they exist or not: only to know what
    # something still uses, never to run anything (rules in ProgramClaims.Folders)
    $texts = @($Text | Where-Object { $_ })
    if ($texts.Count -eq 0) { return }
    [PitCrew.ProgramClaims]::Folders([string[]]$texts, (Get-PcKnownFolderMap))
}

function Get-PcUninstallClaims {
    # Folders every uninstall entry names, the hidden parts, updates and 32/64-bit twins the list
    # leaves out included: a shared launcher or runtime folder is still in use while any entry
    # points at it
    foreach ($root in @(Get-PcUninstallRoots)) {
        foreach ($key in @(Get-ChildItem -LiteralPath $root.Path -ErrorAction SilentlyContinue)) {
            ConvertTo-PcLocalPath ([string](Get-PcKeyValue $key 'InstallLocation'))
            $icon = ConvertTo-PcLocalPath ([string](Get-PcKeyValue $key 'DisplayIcon')) -Icon
            if ($icon) { Split-Path $icon -Parent }
            foreach ($name in 'UninstallString', 'QuietUninstallString', 'ModifyPath') { Get-PcCommandFolders ([string](Get-PcKeyValue $key $name)) }
        }
    }
}

$script:PcRunKeys = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce'
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce'
)

function Get-PcSystemCommands {
    # Replaced in the tests. Everything Windows itself may start from a folder (read only): the
    # services and the DLLs shared svchosts load, scheduled tasks (their files under
    # System32\Tasks, only administrators can read them), Run and RunOnce for all users, and COM
    # servers in both registry views. Windows Installer products give their folders as they are.
    foreach ($user in @(Get-ChildItem -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData' -ErrorAction SilentlyContinue)) {
        foreach ($product in @(Get-ChildItem -LiteralPath "$($user.PSPath)\Products" -ErrorAction SilentlyContinue)) {
            $props = Get-Item -LiteralPath "$($product.PSPath)\InstallProperties" -ErrorAction SilentlyContinue
            if ($props) { $location = [string](Get-PcKeyValue $props 'InstallLocation'); if ($location) { '"' + $location.Trim().Trim('"') + '"' } }
        }
    }
    foreach ($service in @(Get-ChildItem -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services' -ErrorAction SilentlyContinue)) {
        [string](Get-PcKeyValue $service 'ImagePath')
        $parameters = $null
        try { $parameters = $service.OpenSubKey('Parameters') } catch { }
        if ($parameters) { try { [string](Get-PcKeyValue $parameters 'ServiceDll') } finally { $parameters.Close() } }
    }
    foreach ($path in $script:PcRunKeys) {
        $key = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
        if ($key) { foreach ($name in @($key.GetValueNames())) { [string](Get-PcKeyValue $key $name) } }
    }
    foreach ($path in 'SOFTWARE\Classes\CLSID', 'SOFTWARE\WOW6432Node\Classes\CLSID') { [PitCrew.ProgramClaims]::ComServers('HKLM', $path) }
    [PitCrew.ProgramClaims]::TaskCommands((Join-Path ([Environment]::GetFolderPath('System')) 'Tasks'))
}

function Get-PcSystemClaims {
    # Replaced in the tests. The folders those command lines use.
    Get-PcCommandFolders ([string[]]@(Get-PcSystemCommands))
}

function Get-PcLeftoverContext {
    # Everything the checks need, worked out once per search: the roots in use, what must never be
    # touched, and what still-installed programs claim. -WithClaims also reads every uninstall
    # entry, Windows Installer product and service (the search; a move doesn't need them).
    param([System.Collections.IDictionary]$Roots, [string]$Scope = 'machine', [object[]]$Installed = @(), [switch]$SkipUser, [switch]$WithClaims)
    $given = if ($Roots) { $Roots } else { Get-PcLeftoverRoots }
    $folder = [ordered]@{}; $start = [ordered]@{}; $reg = [ordered]@{}
    $everyRoot = @()
    foreach ($name in @($given.Keys)) {
        $value = [string]$given[$name]
        if (-not $value) { continue }
        $isUser = $script:PcUserRootNames -contains $name
        if ($script:PcRegistryRootNames -contains $name) {
            $parts = ConvertTo-PcRegistryParts $value
            if (-not $parts) { continue }
            if (($isUser -and $SkipUser) -or (-not $isUser -and $Scope -eq 'user')) { continue }
            $reg[$name] = "$($parts.Hive):\$($parts.Sub)"
            continue
        }
        $path = ConvertTo-PcLocalPath $value
        if (-not $path) { continue }
        $everyRoot += $path
        if (($isUser -and $SkipUser) -or (-not $isUser -and $Scope -eq 'user')) { continue }
        if ($script:PcStartMenuRootNames -contains $name) { $start[$name] = $path }
        elseif ($script:PcFolderRootNames -contains $name) { $folder[$name] = $path }
    }
    $windows = [Environment]::GetFolderPath('Windows')
    $pitcrewInstall = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PitCrew'
    $dataDir = ConvertTo-PcLocalPath $Pc.DataDir
    $defaults = Get-PcLeftoverRoots
    # LocalAppData\Programs holds every per-user app (Electron, Squirrel, Inno): each app folder in
    # it can be a leftover, the folder itself never, nor the shared components in Programs\Common
    $userPrograms = @($given['LocalAppData'], $defaults['LocalAppData']) | Where-Object { $_ } | ForEach-Object { Join-Path ([string]$_) 'Programs' }
    # Never offered when a candidate is one of these or holds one of them
    $protected = @($everyRoot) + @($defaults.Values) + @($userPrograms) + @(
        $windows, [Environment]::GetFolderPath('UserProfile'), $dataDir, $Pc.Root, $pitcrewInstall, [IO.Path]::GetPathRoot($windows)
    ) | ForEach-Object { ConvertTo-PcLocalPath ([string]$_) } | Where-Object { $_ }
    # Never offered when a candidate is inside one of these
    $sealed = @($windows, $Pc.Root, $pitcrewInstall, (Join-Path $Pc.DataDir 'quarantine')) + @($userPrograms | ForEach-Object { Join-Path $_ 'Common' }) |
        ForEach-Object { ConvertTo-PcLocalPath ([string]$_) } | Where-Object { $_ }

    # Folders still-installed programs live in. One that is a root itself (InstallLocation set to
    # "C:\Program Files" by a careless installer) can't claim everything below it, only itself.
    $claims = @()
    $publishers = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $names = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in @($Installed)) {
        if (-not $p) { continue }
        $snap = Get-PcProgramSnapshot $p
        $claims += @($snap.InstallLocation, $snap.IconFolder, $snap.UninstallerFolder)
        foreach ($v in @(Get-PcPublisherVariants $p.Publisher)) { [void]$publishers.Add($v) }
        foreach ($v in @(Get-PcNameVariants $p.Name)) { [void]$names.Add($v) }
    }
    if ($WithClaims) { $claims += @(Get-PcUninstallClaims) + @(Get-PcSystemClaims) }
    $claimed = @(); $claimedTop = @()
    foreach ($f in @($claims | Where-Object { $_ } | Sort-Object -Unique)) {
        if (@($protected | Where-Object { Test-PcPathSame $_ $f }).Count -or (Test-PcPathSame $f ([IO.Path]::GetPathRoot($f)))) { $claimedTop += $f }
        else { $claimed += $f }
    }
    $rootList = @(foreach ($set in $folder, $start, $reg) {
        foreach ($name in @($set.Keys)) { [pscustomobject]@{ Name = $name; Path = $set[$name] } }
    }) | Sort-Object { $_.Path.Length } -Descending
    $pathRoots = @(@($folder.Values) + @($start.Values) | Sort-Object Length -Descending)
    [pscustomobject]@{
        FolderRoots = $folder; StartRoots = $start; RegRoots = $reg
        PathRoots = $pathRoots
        RegRootList = @(@($reg.Values) | Sort-Object Length -Descending)
        RootList = @($rootList)
        Protected = @($protected); Sealed = @($sealed); DataDir = $dataDir
        Claimed = @($claimed); ClaimedTop = @($claimedTop)
        Publishers = $publishers; Names = $names
    }
}

function Get-PcLeftoverRootName([string]$Path, $Context) {
    # The name of the root (ProgramFiles, RegistryUser...) a path or key sits under, or ''
    $hit = $Context.RootList | Where-Object { Test-PcPathUnder $Path $_.Path } | Select-Object -First 1
    if ($hit) { return $hit.Name }
    return ''
}

function Get-PcPathRoot([string]$Path, $Context) {
    # The root this path sits strictly under (the deepest one), or $null
    $Context.PathRoots | Where-Object { Test-PcPathUnder $Path $_ } | Select-Object -First 1
}

function Test-PcLeftoverShape([string]$Path, $Context) {
    # The checks that only need the text of the path: strictly under a root, no denied name below
    # the root, nothing protected inside it, not inside a sealed folder
    $root = Get-PcPathRoot $Path $Context
    if (-not $root) { return $false }
    foreach ($segment in $Path.Substring($root.TrimEnd('\').Length + 1).Split('\')) {
        if (-not (Test-PcNameUsable $segment) -or (Test-PcDeniedName $segment $script:PcDeniedFolderNames)) { return $false }
    }
    foreach ($p in $Context.Protected) { if ((Test-PcPathSame $Path $p) -or (Test-PcPathUnder $p $Path)) { return $false } }
    foreach ($p in $Context.Sealed) { if ((Test-PcPathSame $Path $p) -or (Test-PcPathUnder $Path $p)) { return $false } }
    # PitCrew's data folder sits in ProgramData. Inside it nothing is offered, unless the roots
    # themselves were placed inside it (the tests' sandbox)
    if ((Test-PcPathUnder $Path $Context.DataDir) -and -not ((Test-PcPathSame $root $Context.DataDir) -or (Test-PcPathUnder $root $Context.DataDir))) { return $false }
    return $true
}

function Test-PcLeftoverPathAllowed([string]$Path, $Context) {
    if (-not (Test-PcLeftoverShape $Path $Context)) { return $false }
    # Not a link, and no folder from the root down is one either (its real location is this path)
    $root = Get-PcPathRoot $Path $Context
    $probe = $Path
    while ($probe -and (Test-PcPathUnder $probe $root)) {
        try { if ([IO.File]::GetAttributes($probe) -band [IO.FileAttributes]::ReparsePoint) { return $false } } catch { return $false }
        $probe = Split-Path $probe -Parent
    }
    return [PitCrew.SafeMove]::IsPlain($Path)
}

function Test-PcLeftoverClaimed([string]$Path, $Context) {
    # A still-installed program lives in it, around it or below it
    foreach ($f in $Context.Claimed) {
        if ((Test-PcPathSame $Path $f) -or (Test-PcPathUnder $Path $f) -or (Test-PcPathUnder $f $Path)) { return $true }
    }
    foreach ($f in $Context.ClaimedTop) { if ((Test-PcPathSame $Path $f) -or (Test-PcPathUnder $f $Path)) { return $true } }
    return $false
}

function Test-PcLeftoverKeyShape([string]$Key, $Context) {
    $root = $Context.RegRootList | Where-Object { Test-PcPathUnder $Key $_ } | Select-Object -First 1
    if (-not $root) { return $false }
    foreach ($segment in $Key.Substring($root.TrimEnd('\').Length + 1).Split('\')) {
        if (-not (Test-PcNameUsable $segment) -or (Test-PcDeniedName $segment $script:PcDeniedKeyNames)) { return $false }
    }
    # The tests' own key, and PitCrew's preferences
    foreach ($p in @($Pc.RegistryRedirect, $script:PcPreferencesKey)) { if ($p -and ((Test-PcPathSame $Key $p) -or (Test-PcPathUnder $p $Key))) { return $false } }
    return $true
}

function Test-PcLeftoverKeyAllowed([string]$Key, $Context, [switch]$ForDelete) {
    if (-not (Test-PcLeftoverKeyShape $Key $Context)) { return $false }
    $parts = ConvertTo-PcRegistryParts $Key
    return [bool]($parts -and [PitCrew.SafeRegistry]::IsPlainTree($parts.Hive, $parts.Sub, [bool]$ForDelete))
}

function Test-PcRegistryTreeTrusted([string]$Key) {
    # Replaced in the tests (their keys belong to the test user). A machine key tree a standard
    # user can add keys to is never moved: while PitCrew deletes it they could plant a link, and
    # whatever later writes the tree back would write through it.
    $parts = ConvertTo-PcRegistryParts $Key
    return [bool]($parts -and [PitCrew.SafeRegistry]::IsTreeAdminOnly($parts.Hive, $parts.Sub))
}

# Replaced in the tests: which volume a path is on, and which programs are running
function Get-PcPathVolume([string]$Path) {
    $final = [PitCrew.SafeDelete]::FinalPath($Path)
    if (-not $final) { $final = $Path }
    return ([string][IO.Path]::GetPathRoot($final)).ToUpperInvariant()
}

function Get-PcRunningPaths {
    @(Get-Process -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Path } catch { } } | Where-Object { $_ })
}

function Get-PcShortcutTarget($Shell, [string]$Path) {
    try { return [string]$Shell.CreateShortcut($Path).TargetPath } catch { return '' }
}

function Get-PcFolderBytes([string]$Path) {
    # Links are never followed (a junction to C:\ adds nothing), and any depth is counted
    $sum = [int64]0
    foreach ($e in [PitCrew.SafeMove]::Walk($Path)) { if (-not $e.IsDirectory -and -not $e.IsLink) { $sum += $e.Size } }
    return $sum
}

function Find-PcLeftovers {
    # What the removed program left behind, high confidence first. Only call it once the program's
    # uninstall key is gone. Reads only.
    param([Parameter(Mandatory)]$Snapshot, [object[]]$Installed = @(), [System.Collections.IDictionary]$Roots)
    $skipUser = [bool](Test-PcUserMismatch)
    $ctx = Get-PcLeftoverContext -Roots $Roots -Scope $Snapshot.Scope -Installed $Installed -SkipUser:$skipUser -WithClaims
    $names = @(Get-PcNameVariants $Snapshot.Name)
    $pubs = @(Get-PcPublisherVariants $Snapshot.Publisher)
    # Another listed program with the same name (another version, the other view) may own every
    # folder and key named like it
    $nameTaken = @($names | Where-Object { $ctx.Names.Contains($_) }).Count -gt 0
    $found = New-Object System.Collections.Specialized.OrderedDictionary
    function Add-Found([string]$Kind, [string]$Path, [string]$Confidence, [string]$Reason, [object[]]$ReasonArgs) {
        $id = '{0}|{1}' -f $Kind, $Path.ToLowerInvariant()
        if (-not $found.Contains($id)) { $found[$id] = [pscustomobject]@{ Kind = $Kind; Path = $Path; Confidence = $Confidence; ReasonKey = $Reason; ReasonArgs = @($ReasonArgs) } }
    }

    # The program's own folders, as the registry named them. The uninstaller's and the icon's
    # folder are only sure when they sit in the install folder or carry the program's name: a
    # shared launcher ("Launcher\launcher.exe uninstall game123") is not the game's.
    $own = @(
        @($Snapshot.InstallLocation, 'programs.reason.installLocation'),
        @($Snapshot.UninstallerFolder, 'programs.reason.uninstallerFolder'),
        @($Snapshot.IconFolder, 'programs.reason.iconFolder'))
    $location = ConvertTo-PcLocalPath ([string]$Snapshot.InstallLocation)
    foreach ($pair in $own) {
        $p = ConvertTo-PcLocalPath ([string]$pair[0])
        if (-not $p -or -not [IO.Directory]::Exists($p)) { continue }
        $sure = ($pair[1] -eq 'programs.reason.installLocation') -or ($location -and ((Test-PcPathSame $p $location) -or (Test-PcPathUnder $p $location))) -or
            ($names -contains (Split-Path $p -Leaf))
        Add-Found 'folder' $p $(if ($sure) { 'high' } else { 'medium' }) $pair[1] @()
    }
    if (-not $nameTaken) {
        foreach ($root in $ctx.FolderRoots.Values) {
            foreach ($pub in $pubs) {
                foreach ($name in $names) {
                    $p = Join-Path (Join-Path $root $pub) $name
                    if ([IO.Directory]::Exists($p)) { Add-Found 'folder' $p 'high' 'programs.reason.publisherAndName' @("$pub\$name") }
                }
            }
            foreach ($name in $names) {
                $p = Join-Path $root $name
                if ([IO.Directory]::Exists($p)) { Add-Found 'folder' $p 'medium' 'programs.reason.sameName' @($name) }
            }
        }
        foreach ($root in $ctx.StartRoots.Values) {
            foreach ($name in $names) {
                foreach ($p in @((Join-Path $root $name)) + @($pubs | ForEach-Object { Join-Path (Join-Path $root $_) $name })) {
                    if ([IO.Directory]::Exists($p)) { Add-Found 'folder' $p 'medium' 'programs.reason.startMenuFolder' @($name) }
                }
            }
        }
        foreach ($root in $ctx.RegRoots.Values) {
            foreach ($pub in $pubs) {
                foreach ($name in $names) {
                    $k = "$root\$pub\$name"
                    if (Test-Path -LiteralPath $k) { Add-Found 'registry' $k 'medium' 'programs.reason.publisherAndName' @("$pub\$name") }
                }
            }
            foreach ($name in $names) {
                $k = "$root\$name"
                if (Test-Path -LiteralPath $k) { Add-Found 'registry' $k 'medium' 'programs.reason.sameName' @($name) }
            }
        }
    }

    # A bare publisher folder or key belongs to that publisher's other products too
    $publisherTaken = @($pubs | Where-Object { $ctx.Publishers.Contains($_) }).Count -gt 0
    # Start menu shortcuts into the program's own folders (only those that could be offered
    # themselves), or named like it with a target that is gone
    $removed = @($own | ForEach-Object { ConvertTo-PcLocalPath ([string]$_[0]) } |
        Where-Object { $_ -and (Test-PcLeftoverShape $_ $ctx) -and -not (Test-PcLeftoverClaimed $_ $ctx) -and -not ($publisherTaken -and ($pubs -contains (Split-Path $_ -Leaf))) })
    if ($ctx.StartRoots.Count -gt 0) {
        $shell = New-Object -ComObject WScript.Shell
        try {
            foreach ($root in $ctx.StartRoots.Values) {
                $links = @([PitCrew.SafeMove]::Walk($root) | Where-Object { -not $_.IsDirectory -and -not $_.IsLink -and $_.Path.EndsWith('.lnk', [StringComparison]::OrdinalIgnoreCase) })
                foreach ($lnk in $links) {
                    $target = ConvertTo-PcLocalPath (Get-PcShortcutTarget $shell $lnk.Path)
                    if (-not $target) { continue }
                    $base = [IO.Path]::GetFileNameWithoutExtension($lnk.Path)
                    $folderName = Split-Path (Split-Path $lnk.Path -Parent) -Leaf
                    if (@($removed | Where-Object { (Test-PcPathSame $target $_) -or (Test-PcPathUnder $target $_) }).Count) {
                        Add-Found 'shortcut' $lnk.Path 'medium' 'programs.reason.shortcutTarget' @($target)
                    } elseif (-not $nameTaken -and -not (Test-PcPathPresent $target) -and -not (Test-PcLeftoverClaimed $target $ctx) -and
                        (($names -contains $base) -or ($names -contains $folderName))) {
                        Add-Found 'shortcut' $lnk.Path 'medium' 'programs.reason.shortcutBroken' @($target)
                    }
                }
            }
        } finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell) }
    }

    # The empty folders PitCrew left where it moved something (New-PcTombstone) are not leftovers
    $tombstones = @(try { @(Read-PcQuarantineEntries) | Where-Object Tombstone | ForEach-Object OriginalPath } catch { })
    # The safety checks, on every candidate
    $kept = @(foreach ($c in $found.Values) {
        if (@($tombstones | Where-Object { Test-PcPathSame $_ $c.Path }).Count) { continue }
        if ($publisherTaken -and ($pubs -contains (Split-Path $c.Path -Leaf))) { continue }
        if ($c.Kind -eq 'registry') {
            if (-not (Test-PcLeftoverKeyAllowed $c.Path $ctx)) { continue }
        } else {
            if (-not (Test-PcLeftoverPathAllowed $c.Path $ctx) -or (Test-PcLeftoverClaimed $c.Path $ctx)) { continue }
        }
        $c
    })
    # One entry for a folder and what is inside it: the outer one stays, as sure as the surest inside
    $outer = @(foreach ($c in $kept) {
        $inside = @($kept | Where-Object { $_ -ne $c -and (Test-PcPathUnder $c.Path $_.Path) })
        if ($inside.Count) { continue }
        if ($c.Confidence -ne 'high' -and @($kept | Where-Object { $_.Confidence -eq 'high' -and (Test-PcPathUnder $_.Path $c.Path) }).Count) { $c.Confidence = 'high' }
        # Per-user places hold the user's own data (game saves in LocalLow, settings in Roaming):
        # never sure enough to be ticked
        if ($script:PcUserRootNames -contains (Get-PcLeftoverRootName $c.Path $ctx)) { $c.Confidence = 'medium' }
        $c
    })

    $dataVolume = Get-PcPathVolume $Pc.DataDir
    $running = @(Get-PcRunningPaths)
    $rank = @{ high = 0; medium = 1 }
    $kindRank = @{ folder = 0; file = 1; shortcut = 2; registry = 3 }
    $items = foreach ($c in $outer) {
        $bytes = $null
        $ok = $true
        $why = ''
        if ($c.Kind -eq 'registry') {
            if ($script:PcUserRootNames -notcontains (Get-PcLeftoverRootName $c.Path $ctx) -and -not (Test-PcRegistryTreeTrusted $c.Path)) { $ok = $false; $why = 'programs.why.weakKey' }
        } else {
            $bytes = if ($c.Kind -eq 'folder') { Get-PcFolderBytes $c.Path } else { [int64](New-Object IO.FileInfo $c.Path).Length }
            if ((Get-PcPathVolume $c.Path) -ne $dataVolume) { $ok = $false; $why = 'programs.why.otherDrive' }
            elseif (@($running | Where-Object { (Test-PcPathSame $_ $c.Path) -or (Test-PcPathUnder $_ $c.Path) }).Count) { $ok = $false; $why = 'programs.why.inUse' }
        }
        [pscustomobject]@{
            Id            = '{0}|{1}' -f $c.Kind, $c.Path
            Kind          = $c.Kind
            Path          = $c.Path
            Bytes         = $bytes
            Confidence    = $c.Confidence
            ReasonKey     = $c.ReasonKey
            ReasonArgs    = @($c.ReasonArgs)
            Quarantinable = $ok
            WhyNotKey     = $why
        }
    }
    @($items) | Sort-Object @{ Expression = { $rank[$_.Confidence] } }, @{ Expression = { $kindRank[$_.Kind] } }, Path
}

# --- Quarantine ---------------------------------------------------------------------------------

$script:PcLeftoverKinds = @('folder', 'file', 'shortcut', 'registry')

function Get-PcQuarantineFolder { Join-Path $Pc.DataDir 'quarantine' }
function Get-PcQuarantineFile { Join-Path $Pc.DataDir 'quarantine.json' }

# Outside tests, registry changes stay below these (the 32-bit node first: below it the same names
# are allowed as below SOFTWARE, the node itself never)
$script:PcProgramsKeyRoots = @('HKLM:\SOFTWARE\WOW6432Node', 'HKLM:\SOFTWARE', 'HKCU:\Software')

function Get-PcProgramsPlaces {
    # Outside tests, file system changes stay inside the leftover folders and the quarantine folder
    @(@((Get-PcLeftoverRoots).GetEnumerator() | Where-Object { $script:PcRegistryRootNames -notcontains $_.Key } | ForEach-Object { [string]$_.Value }) +
        (Get-PcQuarantineFolder)) | Where-Object { $_ }
}

function Test-PcProgramsPlace([string]$Path, [string[]]$Places) {
    # A plain full path (no "..", nothing to normalize) strictly inside one of the places
    $p = ConvertTo-PcLocalPath $Path
    if (-not $p -or -not (Test-PcPathSame $p $Path)) { return $false }
    return @($Places | Where-Object { $_ -and (Test-PcPathUnder $p $_) }).Count -gt 0
}

function Test-PcProgramsKeyPlace([string]$Key, [string[]]$Roots, [switch]$CheckNames) {
    # A plain key strictly below one of the roots; with -CheckNames, no denied name below the root
    $parts = ConvertTo-PcRegistryParts $Key
    if (-not $parts -or $parts.Sub -match '\\\\|[*?]' -or $Key.EndsWith('\')) { return $false }
    $root = @($Roots | Where-Object { $_ } | Sort-Object Length -Descending) | Where-Object { Test-PcPathUnder $Key $_ } | Select-Object -First 1
    if (-not $root) { return $false }
    if ($CheckNames) {
        foreach ($segment in $Key.Substring($root.TrimEnd('\').Length + 1).Split('\')) {
            if (-not (Test-PcNameUsable $segment) -or (Test-PcDeniedName $segment $script:PcDeniedKeyNames)) { return $false }
        }
    }
    return $true
}

function Assert-PcProgramsPathAllowed([string]$Path) {
    # The last gate before a file system change. While tests run only the test folder can be
    # reached, whatever else the code was told.
    $places = if ($Pc.RegistryRedirect) { @($Pc.DataDir) } else { Get-PcProgramsPlaces }
    if (-not (Test-PcProgramsPlace $Path $places)) { throw "Refusing to touch $Path : not a place PitCrew cleans$(if ($Pc.RegistryRedirect) { ' (test folder only)' })" }
}

function Assert-PcProgramsKeyAllowed([string]$Key) {
    # The same gate for registry keys: while tests run only the test key
    $ok = if ($Pc.RegistryRedirect) { Test-PcProgramsKeyPlace $Key @($Pc.RegistryRedirect) }
        else { Test-PcProgramsKeyPlace $Key $script:PcProgramsKeyRoots -CheckNames }
    if (-not $ok) { throw "Refusing to touch $Key : not a key PitCrew cleans$(if ($Pc.RegistryRedirect) { ' (test key only)' })" }
}

function ConvertTo-PcQuarantineEntry($Raw, [string]$Folder) {
    # Only entries whose stored copy is exactly where PitCrew puts it; anything else is ignored
    if (-not $Raw) { return $null }
    $id = [string]$Raw.id
    $kind = [string]$Raw.kind
    $original = [string]$Raw.originalPath
    if (-not (Test-PcGuid $id) -or $script:PcLeftoverKinds -notcontains $kind -or -not $original) { return $null }
    if ($kind -eq 'registry') {
        if (-not (ConvertTo-PcRegistryParts $original)) { return $null }
        $stored = Join-Path (Join-Path $Folder $id) $script:PcRegistryFileName
    } else {
        if (-not (Test-PcPathSame (ConvertTo-PcLocalPath $original) $original)) { return $null }
        $stored = Join-Path (Join-Path $Folder $id) (Split-Path $original -Leaf)
    }
    if (-not (Test-PcPathSame ([string]$Raw.storedPath) $stored)) { return $null }
    $sid = [string]$Raw.sid
    if ($sid -and $sid -notmatch '^S-1-[0-9-]+$') { return $null }
    $date = [datetime]::MinValue
    [void][datetime]::TryParse([string]$Raw.date, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$date)
    $bytes = $null
    if ($null -ne $Raw.bytes) { $bytes = [int64]$Raw.bytes }
    [pscustomobject]@{
        Id = $id.ToLowerInvariant(); Program = ([string]$Raw.program); Kind = $kind
        OriginalPath = $original; StoredPath = $stored; Bytes = $bytes; Date = $date
        # The account a per-user item belongs to ('' for machine items)
        Sid = $sid
        # A key only partly deleted: the saved copy is complete, the rest of the key is still there
        Partial = ($Raw.partial -eq $true)
        # An empty admin-only folder was left at the original path (see New-PcTombstone)
        Tombstone = ($Raw.tombstone -eq $true)
    }
}

function Read-PcQuarantineEntries([switch]$SetAsideBad) {
    # Unreadable or not provably PitCrew's own: treated as empty and never acted on. Before a write
    # it is renamed aside instead of overwritten, so nothing it lists is lost.
    $path = Get-PcQuarantineFile
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    Assert-PcDataTrusted
    $raw = $null
    $problem = ''
    if (-not $Pc.RegistryRedirect -and -not (Test-PcPathTrusted $path)) { $problem = 'not trusted' }
    else {
        try { $raw = Read-PcJson $path } catch { $problem = $_.Exception.Message }
        if (-not $problem -and (-not $raw -or $raw.version -ne 1)) { $problem = 'unknown format' }
    }
    if ($problem) {
        Write-PcLog "quarantine.json ignored: $problem" 'Warn'
        if ($SetAsideBad) {
            $aside = '{0}.unreadable-{1:yyyyMMdd-HHmmss}' -f $path, (Get-Date)
            [IO.File]::Move($path, $aside)
            Write-PcLog "quarantine.json moved aside to $aside" 'Warn'
        }
        return @()
    }
    $folder = Get-PcQuarantineFolder
    @(foreach ($e in @($raw.entries)) {
        $entry = ConvertTo-PcQuarantineEntry $e $folder
        if ($entry) { $entry } elseif ($e) { Write-PcLog "quarantine.json: entry $([string]$e.id) ignored" 'Warn' }
    })
}

function Update-PcQuarantineEntries([scriptblock]$Change) {
    # Read, change and write under the same lock as the journal; written beside it and swapped in
    Use-PcJournalLock {
        $path = Join-Path (Get-PcDataPath '') 'quarantine.json'
        $entries = @(Read-PcQuarantineEntries -SetAsideBad)
        $new = @(& $Change $entries)
        $data = [pscustomobject]@{
            version = 1
            entries = @($new | ForEach-Object {
                [ordered]@{ id = $_.Id; program = $_.Program; kind = $_.Kind; originalPath = $_.OriginalPath; storedPath = $_.StoredPath
                    bytes = $_.Bytes; date = ([datetime]$_.Date).ToString('o'); sid = [string]$_.Sid; partial = [bool]$_.Partial
                    tombstone = [bool]$_.Tombstone }
            })
        }
        $temp = "$path.tmp"
        Write-PcJson $temp $data
        if (Test-Path -LiteralPath $path) { [IO.File]::Replace($temp, $path, [NullString]::Value) } else { [IO.File]::Move($temp, $path) }
    }
}

function Get-PcQuarantine {
    # Newest first; Missing when the stored copy is gone (deleted by hand, say). Entry folders made
    # before they were closed to other users are closed here.
    $entries = @(Read-PcQuarantineEntries)
    $list = foreach ($e in $entries) {
        try { Protect-PcEntryFolder (Split-Path $e.StoredPath -Parent) } catch { Write-PcLog "Quarantine entry $($e.Id) not closed: $($_.Exception.Message)" 'Warn' }
        $e | Add-Member -NotePropertyName Missing -NotePropertyValue (-not (Test-PcPathPresent $e.StoredPath)) -PassThru
    }
    @($list) | Sort-Object @{ Expression = { $_.Date }; Descending = $true }, Id
}

function Get-PcAdminOnlyDescriptor([switch]$UsersRead) {
    # A protected DACL: SYSTEM and Administrators full control, passed on to what is created inside;
    # -UsersRead adds read and run for Users. Tests run as a standard user in a temp folder, so
    # there (and only while the registry is redirected, as Assert-PcDataTrusted does) the test
    # account gets full control too, or it couldn't work in or clean up the folder.
    $sddl = 'D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
    if ($UsersRead) { $sddl += '(A;OICI;0x1200a9;;;BU)' }
    if ($Pc.RegistryRedirect) { $sddl += "(A;OICI;FA;;;$(Get-PcCurrentUserSid))" }
    $sd = New-Object Security.AccessControl.RawSecurityDescriptor $sddl
    $bytes = New-Object byte[] $sd.BinaryLength
    $sd.GetBinaryForm($bytes, 0)
    return , $bytes
}

function New-PcEntryFolder([string]$Folder, [string]$Id) {
    # One entry's folder, closed to every other account as it is created: a saved HKCU key (tokens,
    # passwords) or a read-protected HKLM key must not become readable by Users, which the data
    # folder lets read
    $why = [PitCrew.SafeMove]::CreateChildFolder($Folder, $Id, (Get-PcAdminOnlyDescriptor))
    if ($why) { throw "The quarantine folder could not be prepared: $why" }
    $path = Join-Path $Folder $Id
    if (-not $Pc.RegistryRedirect -and -not (Test-PcPathTrusted $path)) { throw 'The quarantine folder could not be prepared: it is not administrators only' }
    return $path
}

function Protect-PcEntryFolder([string]$Path) {
    # Closes an entry folder made before entries were closed. Its DACL is replaced on the handle
    # alone: what was moved into it keeps its own permissions.
    if (-not [IO.Directory]::Exists($Path)) { return }
    $acl = Get-Acl -LiteralPath $Path
    $open = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) |
        Where-Object { $_.AccessControlType -eq 'Allow' -and @('S-1-5-32-545', 'S-1-1-0', 'S-1-5-11', 'S-1-5-4') -contains $_.IdentityReference.Value })
    if ($acl.AreAccessRulesProtected -and $open.Count -eq 0) { return }
    $why = [PitCrew.SafeMove]::SetFolderSecurity($Path, (Get-PcAdminOnlyDescriptor))
    if ($why) { throw $why }
    Write-PcLog "Quarantine folder $Path closed to other accounts"
}

function Test-PcParentTrusted([string]$Path) {
    # Replaced in the tests (their folders belong to the test user). Can only administrators create
    # something here? Program Files (both) and Windows belong to TrustedInstaller, which
    # Test-PcPathTrusted rejects, yet no user can create anything in them. ProgramData and drive
    # roots let users create folders; everything else must pass Test-PcPathTrusted.
    foreach ($name in 'ProgramFiles', 'ProgramFilesX86', 'Windows') {
        if (Test-PcPathSame $Path ([Environment]::GetFolderPath($name))) { return $true }
    }
    return [bool](Test-PcPathTrusted $Path)
}

function New-PcTombstone([string]$Path) {
    # Where a machine folder was moved out of a parent other users can write to (C:\ProgramData\
    # Acme, say), an empty folder only administrators can change takes its place: a scheduled task
    # or service PitCrew doesn't know about may still run something from that path as SYSTEM, and a
    # user must not be able to create it again. Created by handle with its DACL; "" when done.
    $why = [PitCrew.SafeMove]::CreateChildFolder((Split-Path $Path -Parent), (Split-Path $Path -Leaf), (Get-PcAdminOnlyDescriptor -UsersRead))
    if ($why) { return $why }
    if (-not $Pc.RegistryRedirect -and -not (Test-PcPathTrusted $Path)) {
        [void](Remove-PcTombstone $Path)
        return 'it is not administrators only'
    }
    return ''
}

function Remove-PcTombstone([string]$Path) {
    # Only when it is still ours: a plain, empty folder only administrators can change
    if (-not [PitCrew.SafeMove]::IsPlain($Path) -or @([PitCrew.SafeMove]::Walk($Path)).Count -gt 0) { return $false }
    if (-not $Pc.RegistryRedirect -and -not (Test-PcPathTrusted $Path)) { return $false }
    [void][PitCrew.SafeMove]::Delete($Path, [PitCrew.SafeDelete]::FinalPath((Split-Path $Path -Parent)))
    return -not (Test-PcPathPresent $Path)
}

function Remove-PcSafeTree([string]$Path, [string]$ParentFinal) {
    # Deletes a file or folder by handle; links inside are removed as links, never followed, at any
    # depth (\\?\ paths). What is inside a folder is deleted with that folder as the root, so a
    # junction swapped in below it can't reach anything outside (a per-user folder in quarantine
    # keeps its user's permissions); the folder itself with its parent as the root.
    if (-not $Path) { return $true }
    if (-not (Test-PcPathPresent $Path)) { return $true }
    $attributes = [IO.File]::GetAttributes($Path)
    if ($attributes -band [IO.FileAttributes]::ReparsePoint) { return [PitCrew.SafeMove]::DeleteLink($Path, $ParentFinal) }
    if ($attributes -band [IO.FileAttributes]::Directory) {
        $own = [PitCrew.SafeDelete]::FinalPath($Path)
        if (-not $own -or -not (Test-PcPathSame $own $Path)) { return $false }
        $entries = @([PitCrew.SafeMove]::Walk($Path))
        foreach ($e in $entries) { if ($e.IsLink) { [void][PitCrew.SafeMove]::DeleteLink([PitCrew.SafeMove]::Long($e.Path), $own) } }
        foreach ($e in $entries) { if (-not $e.IsLink -and -not $e.IsDirectory) { [void][PitCrew.SafeMove]::Delete([PitCrew.SafeMove]::Long($e.Path), $own) } }
        $dirs = @($entries | Where-Object { $_.IsDirectory -and -not $_.IsLink } | Sort-Object { $_.Path.Length } -Descending)
        foreach ($e in $dirs) { [void][PitCrew.SafeMove]::Delete([PitCrew.SafeMove]::Long($e.Path), $own) }
    }
    [void][PitCrew.SafeMove]::Delete($Path, $ParentFinal)
    return -not (Test-PcPathPresent $Path)
}

# A registry leftover is kept as PitCrew's own file of keys and values, written and read back only
# through handles (SafeRegistry.Save and Restore), never by reg.exe: an import by path follows any
# link a user planted on the way
$script:PcRegistryFileName = 'key.pcreg'

function Save-PcRegistryTree($Parts, [string]$File) {
    $why = [PitCrew.SafeRegistry]::Save($Parts.Hive, $Parts.Sub, $File)
    if ($why) { throw "The key could not be saved: $why" }
}

function Remove-PcRegistryTree($Parts) {
    # Replaced in one test to stop halfway; $false when anything was left
    [PitCrew.SafeRegistry]::DeleteTree($Parts.Hive, $Parts.Sub)
}

function Restore-PcRegistryTree($Parts, [string]$File) {
    # Under HKLM the nearest existing key above must be one only administrators can change
    $why = [PitCrew.SafeRegistry]::Restore($Parts.Hive, $Parts.Sub, $File, ($Parts.Hive -eq 'HKLM'))
    if ($why) { throw "The key could not be written back: $why" }
}

function Move-PcToQuarantine {
    # Moves the ticked leftovers into the quarantine folder (registry keys are saved, then
    # deleted). The search's checks are made again right before the move, the list may be minutes
    # old: the place and name rules, links, the volume, what installed programs, services, tasks,
    # COM servers and Run entries still use, and what is running.
    # Result per item: moved, skipped (no longer there), partial (a key only partly deleted: its
    # complete saved copy is in quarantine, nothing is written back by itself) or failed.
    param([Parameter(Mandatory)][object[]]$Items, [Parameter(Mandatory)][string]$Program, [System.Collections.IDictionary]$Roots)
    $ctx = Get-PcLeftoverContext -Roots $Roots -SkipUser:([bool](Test-PcUserMismatch)) -WithClaims
    $running = @(Get-PcRunningPaths)
    $folder = $null
    $folderFinal = $null
    $dataVolume = Get-PcPathVolume $Pc.DataDir
    foreach ($item in @($Items)) {
        $r = [pscustomobject]@{ Id = [string]$item.Id; Result = 'failed'; Error = $null; EntryId = $null }
        $entryDir = $null
        # Set while the item sits in the quarantine folder unrecorded: then nothing there is deleted
        $holding = $false
        $partial = $false
        $tombstone = $false
        try {
            $kind = [string]$item.Kind
            $path = [string]$item.Path
            if ($script:PcLeftoverKinds -notcontains $kind) { throw "Unknown kind: $kind" }
            if ($kind -eq 'registry') { Assert-PcProgramsKeyAllowed $path } else { Assert-PcProgramsPathAllowed $path }
            if (-not $folder) { $folder = Get-PcDataPath 'quarantine'; $folderFinal = [PitCrew.SafeDelete]::FinalPath($folder) }
            $id = [guid]::NewGuid().ToString()
            $perUser = $script:PcUserRootNames -contains (Get-PcLeftoverRootName $path $ctx)
            if ($kind -eq 'registry') {
                if (-not (Test-Path -LiteralPath $path)) { $r.Result = 'skipped'; $r; continue }
                if (-not (Test-PcLeftoverKeyAllowed $path $ctx -ForDelete)) { throw 'The key is protected, holds a link or cannot be deleted' }
                if (-not $perUser -and -not (Test-PcRegistryTreeTrusted $path)) { throw (Get-PcText 'programs.why.weakKey') }
                $parts = ConvertTo-PcRegistryParts $path
                $entryDir = New-PcEntryFolder $folder $id
                $stored = Join-Path $entryDir $script:PcRegistryFileName
                Save-PcRegistryTree $parts $stored
                $holding = $true
                # Stopped halfway (a key in use, or one that appeared): nothing is written back by
                # itself; the saved copy is complete and stays, marked partial
                if (-not (Remove-PcRegistryTree $parts) -and (Test-Path -LiteralPath $path)) { $partial = $true }
                $bytes = $null
            } else {
                if (-not (Test-PcPathPresent $path)) { $r.Result = 'skipped'; $r; continue }
                if (-not (Test-PcLeftoverPathAllowed $path $ctx)) { throw 'Protected, a link, or not where expected' }
                if (Test-PcLeftoverClaimed $path $ctx) { throw 'Still used by an installed program, a service, a scheduled task or a COM server' }
                if (@($running | Where-Object { (Test-PcPathSame $_ $path) -or (Test-PcPathUnder $_ $path) }).Count) { throw (Get-PcText 'programs.why.inUse') }
                $isFolder = [IO.Directory]::Exists($path)
                if (($kind -eq 'folder') -ne $isFolder) { throw "Not a $kind any more" }
                # A rename can't leave the volume; a copy across volumes could walk into links
                if ((Get-PcPathVolume $path) -ne $dataVolume) { throw (Get-PcText 'programs.why.otherDrive') }
                $bytes = if ($isFolder) { Get-PcFolderBytes $path } else { [int64](New-Object IO.FileInfo $path).Length }
                # A machine folder in a parent other users can write to leaves a tombstone behind
                $tombstone = $isFolder -and -not $perUser -and -not (Test-PcParentTrusted (Split-Path $path -Parent))
                $entryDir = New-PcEntryFolder $folder $id
                $leaf = Split-Path $path -Leaf
                $stored = Join-Path $entryDir $leaf
                $why = [PitCrew.SafeMove]::MoveInto($path, $entryDir, $leaf)
                if ($why) { throw $why }
                $holding = $true
                if ($tombstone) {
                    $why = New-PcTombstone $path
                    if ($why) {
                        # Unprotected, the path would be free for any user to fill: the folder goes back
                        if (-not [PitCrew.SafeMove]::MoveInto($stored, (Split-Path $path -Parent), $leaf)) { $holding = $false }
                        $tombstone = $false
                        throw "The freed folder could not be protected ($why); put back: $(-not $holding)"
                    }
                }
            }
            $sid = if ($perUser) { Get-PcCurrentUserSid } else { '' }
            $entry = [pscustomobject]@{ Id = $id; Program = $Program; Kind = $kind; OriginalPath = $path; StoredPath = $stored; Bytes = $bytes
                Date = Get-Date; Sid = $sid; Partial = $partial; Tombstone = $tombstone }
            try {
                Update-PcQuarantineEntries { param($list) @($list) + $entry }
            } catch {
                # Not recorded means not restorable: put it back (if that fails too, or the key was
                # only partly deleted, it stays in the quarantine folder untouched and the log says where)
                $saveError = $_.Exception.Message
                if ($kind -eq 'registry') {
                    if (-not $partial) { try { Restore-PcRegistryTree $parts $stored; $holding = $false } catch { } }
                } elseif ((-not $tombstone -or (Remove-PcTombstone $path)) -and -not [PitCrew.SafeMove]::MoveInto($stored, (Split-Path $path -Parent), (Split-Path $path -Leaf))) { $holding = $false }
                throw "Not recorded ($saveError); put back: $(-not $holding)"
            }
            $holding = $false
            $entryDir = $null
            $r.EntryId = $id
            if ($partial) {
                $r.Result = 'partial'
                $r.Error = 'Only part of the key could be deleted; its complete saved copy is in quarantine'
                Write-PcLog "Quarantined $kind $path ($Program) as $id, only partly deleted" 'Warn'
            } else {
                $r.Result = 'moved'
                Write-PcLog "Quarantined $kind $path ($Program) as $id"
            }
        } catch {
            $r.Result = 'failed'
            $r.Error = $_.Exception.Message
            if ($holding) { $r.Error += " (kept in $entryDir)" }
            Write-PcLog "Quarantine of $($item.Path) failed: $($r.Error)" 'Error'
            if ($entryDir -and -not $holding) { try { [void](Remove-PcSafeTree $entryDir $folderFinal) } catch { } }
        }
        $r
    }
}

function New-PcParentFolders {
    # Recreates a missing parent one level at a time, each by handle inside a parent that is a
    # plain folder exactly where named (CreateChildFolder). For a machine item, the folder it all
    # goes into must be one only administrators can change: else a user could have prepared it.
    param([string]$Parent, [switch]$Machine)
    $chain = @()
    $probe = $Parent
    while ($probe -and -not [IO.Directory]::Exists($probe)) { $chain = @($probe) + $chain; $probe = Split-Path $probe -Parent }
    if (-not $probe) { throw "Cannot recreate $Parent" }
    if ($Machine -and -not (Test-PcParentTrusted $probe)) { throw "Cannot recreate $Parent : $probe can be changed by other users" }
    foreach ($level in $chain) {
        Assert-PcProgramsPathAllowed $level
        $why = [PitCrew.SafeMove]::CreateChildFolder((Split-Path $level -Parent), (Split-Path $level -Leaf), $null)
        if ($why) { throw "Cannot recreate $Parent : $why" }
    }
}

function Restore-PcQuarantine {
    # Puts entries back where they were, never over something that is there again (except the rest
    # of a partly deleted key, which is completed). Result: restored, exists, missing, otherUser
    # (a per-user item of another account, or PitCrew running as another account) or failed.
    param([Parameter(Mandatory)][string[]]$Ids)
    $entries = @(Read-PcQuarantineEntries)
    $folder = Get-PcQuarantineFolder
    foreach ($id in @($Ids)) {
        $r = [pscustomobject]@{ Id = [string]$id; Result = 'failed'; Error = $null }
        try {
            $e = $entries | Where-Object { $_.Id -eq ([string]$id).ToLowerInvariant() } | Select-Object -First 1
            if (-not $e) { throw 'No such entry' }
            if (-not (Test-PcPathUnder $e.StoredPath $folder)) { throw 'Stored copy outside the quarantine folder' }
            # HKCU and AppData are the account's own: put back from another one, they'd land in
            # the wrong profile
            if ($e.Sid -and (($e.Sid -ne (Get-PcCurrentUserSid)) -or (Test-PcUserMismatch))) { $r.Result = 'otherUser'; $r; continue }
            if ($e.Kind -eq 'registry') {
                Assert-PcProgramsKeyAllowed $e.OriginalPath
                $parts = ConvertTo-PcRegistryParts $e.OriginalPath
                if (-not $e.Partial -and (Test-Path -LiteralPath $e.OriginalPath)) { $r.Result = 'exists'; $r; continue }
                if (-not [IO.File]::Exists($e.StoredPath)) { $r.Result = 'missing'; $r; continue }
                $failure = $null
                try {
                    Restore-PcRegistryTree $parts $e.StoredPath
                } catch {
                    $failure = $_.Exception.Message
                    # Written halfway: the next try completes it instead of stopping at "exists"
                    if (-not $e.Partial -and (Test-Path -LiteralPath $e.OriginalPath)) {
                        $failedId = $e.Id
                        try { Update-PcQuarantineEntries { param($list) foreach ($x in $list) { if ($x.Id -eq $failedId) { $x.Partial = $true }; $x } } } catch { }
                    }
                }
                # Whether it worked or stopped halfway: a machine key that is now writable by
                # standard users is deleted again (the saved copy stays in quarantine)
                if (-not $e.Sid -and (Test-Path -LiteralPath $e.OriginalPath) -and -not (Test-PcRegistryTreeTrusted $e.OriginalPath)) {
                    if (-not (Remove-PcRegistryTree $parts)) { Write-PcLog "Restored key $($e.OriginalPath) is writable by users and could not be deleted again" 'Error' }
                    if (-not $failure) { $failure = Get-PcText 'programs.why.weakKey' }
                }
                if ($failure) { throw $failure }
            } else {
                Assert-PcProgramsPathAllowed $e.OriginalPath
                $storedThere = Test-PcPathPresent $e.StoredPath
                # The tombstone PitCrew left goes first, only while it is still its own, empty one
                $tombRemoved = $e.Tombstone -and $storedThere -and (Test-PcPathPresent $e.OriginalPath) -and (Remove-PcTombstone $e.OriginalPath)
                if (Test-PcPathPresent $e.OriginalPath) { $r.Result = 'exists'; $r; continue }
                if (-not $storedThere) { $r.Result = 'missing'; $r; continue }
                $parent = Split-Path $e.OriginalPath -Parent
                try {
                    if (-not [IO.Directory]::Exists($parent)) { New-PcParentFolders $parent -Machine:(-not $e.Sid) }
                    $why = [PitCrew.SafeMove]::MoveInto($e.StoredPath, $parent, (Split-Path $e.OriginalPath -Leaf))
                    if ($why) { throw $why }
                } catch {
                    # Not back: the path is protected again
                    if ($tombRemoved) { [void](New-PcTombstone $e.OriginalPath) }
                    throw
                }
            }
            $r.Result = 'restored'
            Write-PcLog "Restored $($e.Kind) $($e.OriginalPath) from quarantine"
            $entryDir = Split-Path $e.StoredPath -Parent
            try {
                Update-PcQuarantineEntries { param($list) @($list | Where-Object { $_.Id -ne $e.Id }) }
                [void](Remove-PcSafeTree $entryDir ([PitCrew.SafeDelete]::FinalPath($folder)))
            } catch { Write-PcLog "Quarantine entry $($e.Id) restored but not cleared: $($_.Exception.Message)" 'Warn' }
        } catch {
            $r.Result = 'failed'
            $r.Error = $_.Exception.Message
            Write-PcLog "Restore of quarantine entry $id failed: $($r.Error)" 'Error'
        }
        $r
    }
}

function Remove-PcQuarantine {
    # Deletes entries for good (the page asks first). Result: removed, notFound or failed.
    param([Parameter(Mandatory)][string[]]$Ids)
    $entries = @(Read-PcQuarantineEntries)
    $folder = Get-PcQuarantineFolder
    foreach ($id in @($Ids)) {
        $r = [pscustomobject]@{ Id = [string]$id; Result = 'failed'; Error = $null }
        try {
            $e = $entries | Where-Object { $_.Id -eq ([string]$id).ToLowerInvariant() } | Select-Object -First 1
            if (-not $e) { $r.Result = 'notFound'; $r; continue }
            $entryDir = Split-Path $e.StoredPath -Parent
            if (-not (Test-PcPathUnder $entryDir $folder)) { throw 'Stored copy outside the quarantine folder' }
            Assert-PcProgramsPathAllowed $entryDir
            if (Test-PcPathPresent $entryDir) {
                if (-not [PitCrew.SafeMove]::IsPlain($folder)) { throw 'The quarantine folder is not where expected' }
                if (-not (Remove-PcSafeTree $entryDir ([PitCrew.SafeDelete]::FinalPath($folder)))) { throw 'Some files are in use' }
            }
            Update-PcQuarantineEntries { param($list) @($list | Where-Object { $_.Id -ne $e.Id }) }
            $r.Result = 'removed'
            Write-PcLog "Deleted quarantine entry $($e.Id) ($($e.Kind) $($e.OriginalPath))"
        } catch {
            $r.Result = 'failed'
            $r.Error = $_.Exception.Message
            Write-PcLog "Delete of quarantine entry $id failed: $($r.Error)" 'Error'
        }
        $r
    }
}
