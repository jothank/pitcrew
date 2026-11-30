# Programs page (src\Modules\Programs.ps1). Dot-sourced by tests\Run-Tests.ps1. Everything runs on
# keys under $testKey and folders under $testData: the uninstall list, the leftovers and the
# quarantine. Faked here, because anything the test creates belongs to the test user and the real
# checks rightly say "a user can change this": the uninstaller trust check (it trusts every path
# except those under the "untrusted" fixture folder), the permission checks of uninstall keys and
# registry trees (trusted unless the key name says "Weak"). Also faked: the launcher, the clock,
# the process list, the volume check, the running programs, the user check and the claims read
# from Windows Installer and the services. The real checks are tested on their own below, and the
# real launcher and Settings must refuse.

$script:PgSaved = @{}
foreach ($name in 'Test-PcUninstallerTrusted', 'Start-PcUninstaller', 'Get-PcUninstallRoots', 'Get-PcNow', 'Start-PcPause',
    'Get-PcUninstallerProcesses', 'Test-PcUserMismatch', 'Get-PcPathVolume', 'Get-PcRunningPaths', 'Test-PcRegistryKeyTrusted',
    'Test-PcRegistryTreeTrusted', 'Get-PcSystemClaims', 'Remove-PcRegistryTree', 'Restore-PcRegistryTree', 'Test-PcParentTrusted',
    'Get-PcMsiInstallLocation') {
    $script:PgSaved[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock
}

$script:PgBase = Join-Path $testData 'programs'
$script:PgTrusted = Join-Path $script:PgBase 'trusted'
$script:PgUntrusted = Join-Path $script:PgBase 'untrusted'
$script:PgLo = Join-Path $testData 'leftovers'
$script:PgUninstallKey = "$testKey\Uninstall"

function New-PgFile([string]$Path, [int64]$Length = 0) {
    [void][IO.Directory]::CreateDirectory((Split-Path $Path -Parent))
    $fs = [IO.File]::Create($Path)
    try { $fs.SetLength($Length) } finally { $fs.Dispose() }
}

function New-PgKey([string]$Path, [hashtable]$Values = @{}) {
    New-Item -Path $Path -Force | Out-Null
    foreach ($v in $Values.GetEnumerator()) {
        $type = if ($v.Value -is [int]) { 'DWord' } else { 'String' }
        New-ItemProperty -LiteralPath $Path -Name $v.Key -Value $v.Value -PropertyType $type -Force | Out-Null
    }
}

function New-PgJunction([string]$Link, [string]$Target) {
    [void][IO.Directory]::CreateDirectory((Split-Path $Link -Parent))
    $null = & cmd.exe /c mklink /J $Link $Target
    Assert-True ([IO.Directory]::Exists($Link)) "junction $Link created"
}

function New-PgShortcut([string]$Path, [string]$Target) {
    [void][IO.Directory]::CreateDirectory((Split-Path $Path -Parent))
    $shell = New-Object -ComObject WScript.Shell
    try { $s = $shell.CreateShortcut($Path); $s.TargetPath = $Target; $s.Save() } finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell) }
}

function Remove-PgLinks([string]$Folder) {
    # Junctions first, with rmdir: a recursive delete in Windows PowerShell 5.1 can walk through
    # them into their target
    if (-not [IO.Directory]::Exists($Folder)) { return }
    $pending = New-Object System.Collections.Generic.Stack[string]
    $pending.Push($Folder)
    while ($pending.Count -gt 0) {
        foreach ($item in @(Get-ChildItem -LiteralPath $pending.Pop() -Force -Directory -ErrorAction SilentlyContinue)) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { $null = & cmd.exe /c rmdir $item.FullName }
            else { $pending.Push($item.FullName) }
        }
    }
}

if (-not ('PitCrewTest.ProgramsFixtures' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
namespace PitCrewTest {
    // Fixtures PowerShell 5.1 can't make: a registry symbolic link (what an attacker would plant)
    // and a folder tree deeper than 260 characters
    public static class ProgramsFixtures {
        static readonly IntPtr HKCU = new IntPtr(unchecked((int)0x80000001));
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int RegCreateKeyExW(IntPtr key, string sub, int reserved, string cls, uint options, uint sam, IntPtr sa, out IntPtr result, out uint disposition);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int RegSetValueExW(IntPtr key, string name, int reserved, uint type, byte[] data, uint size);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        static extern int RegOpenKeyExW(IntPtr key, string sub, uint options, uint sam, out IntPtr result);
        [DllImport("advapi32.dll")]
        static extern int RegCloseKey(IntPtr key);
        [DllImport("ntdll.dll")]
        static extern int NtDeleteKey(IntPtr key);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool CreateDirectoryW(string path, IntPtr sa);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
        [DllImport("advapi32.dll", SetLastError = true)]
        static extern bool GetKernelObjectSecurity(SafeFileHandle handle, uint information, byte[] descriptor, uint length, out uint needed);

        // The security descriptor as stored (owner, group, DACL), read on the handle. Get-Acl shows
        // a view instead: for a DACL without the auto-inherited mark (whatever sits under a parent
        // without it, like the GitHub runner's profile) it decides "inherited or explicit" by
        // comparing with the parent's current DACL, so the same stored DACL reads differently once
        // the parent changes.
        public static string RawSddl(string path) {
            using (var h = CreateFileW(path, 0x20000, 7, IntPtr.Zero, 3, 0x02000000 | 0x00200000, IntPtr.Zero)) {   // READ_CONTROL, no link followed
                if (h.IsInvalid) throw new IOException("cannot open " + path + ": " + Marshal.GetLastWin32Error());
                uint needed;
                GetKernelObjectSecurity(h, 0x1 | 0x2 | 0x4, null, 0, out needed);
                var descriptor = new byte[needed];
                if (!GetKernelObjectSecurity(h, 0x1 | 0x2 | 0x4, descriptor, needed, out needed)) throw new IOException("cannot read " + path + ": " + Marshal.GetLastWin32Error());
                return new System.Security.AccessControl.RawSecurityDescriptor(descriptor, 0).GetSddlForm(System.Security.AccessControl.AccessControlSections.All);
            }
        }

        // HKCU\sub as a link to an NT registry path (\REGISTRY\USER\<sid>\...)
        public static int CreateLink(string sub, string ntTarget) {
            IntPtr h; uint d;
            int rc = RegCreateKeyExW(HKCU, sub, 0, null, 0x2, 0x20006 | 0x20, IntPtr.Zero, out h, out d);
            if (rc != 0) return rc;
            byte[] data = Encoding.Unicode.GetBytes(ntTarget);
            rc = RegSetValueExW(h, "SymbolicLinkValue", 0, 6, data, (uint)data.Length);
            RegCloseKey(h);
            return rc;
        }
        public static int DeleteLink(string sub) {
            IntPtr h;
            int rc = RegOpenKeyExW(HKCU, sub, 0x8, 0x10000 | 0x20019, out h);
            if (rc != 0) return rc;
            rc = NtDeleteKey(h);
            RegCloseKey(h);
            return rc;
        }
        // root\name\name\...\f.bin, depth folders deep, the file holding the given number of bytes
        public static string MakeDeep(string root, int depth, string name, int bytes) {
            string p = root;
            CreateDirectoryW(@"\\?\" + p, IntPtr.Zero);
            for (int i = 0; i < depth; i++) {
                p = p + "\\" + name;
                if (!CreateDirectoryW(@"\\?\" + p, IntPtr.Zero)) throw new IOException("mkdir failed: " + Marshal.GetLastWin32Error());
            }
            string f = p + "\\f.bin";
            using (var h = CreateFileW(@"\\?\" + f, 0x40000000, 0, IntPtr.Zero, 1, 0, IntPtr.Zero)) {
                if (h.IsInvalid) throw new IOException("create failed: " + Marshal.GetLastWin32Error());
                using (var fs = new FileStream(h, FileAccess.Write)) fs.Write(new byte[bytes], 0, bytes);
            }
            return f;
        }
    }
}
'@
}

function Remove-PgDeep([string]$Folder) {
    # Windows PowerShell 5.1 can't delete past 260 characters; rmdir can with \\?\
    if ([IO.Directory]::Exists($Folder)) { $null = & cmd.exe /c rmdir /s /q "\\?\$Folder" }
}

function Get-PgRoots {
    # Every leftover location inside the test folder and the test key
    $r = [ordered]@{}
    foreach ($n in 'ProgramFiles', 'ProgramFilesX86', 'ProgramData', 'RoamingAppData', 'LocalAppData', 'LocalLow', 'StartMenuCommon', 'StartMenuUser') {
        $r[$n] = Join-Path $script:PgLo $n
        [void][IO.Directory]::CreateDirectory($r[$n])
    }
    foreach ($n in 'RegistryMachine', 'RegistryMachine32', 'RegistryUser') {
        $r[$n] = "$testKey\leftovers\$n"
        New-Item -Path $r[$n] -Force | Out-Null
    }
    return $r
}

# Fakes for the uninstall flow: a clock that moves only when the code pauses, and a script of what
# happens at which pause (the uninstaller exits, its key goes away, the user presses Cancel)
$script:PgPlan = @{}
$script:PgClock = [datetime]'2026-01-01T00:00:00'
$script:PgTicks = 0
$script:PgLaunches = 0
$script:PgProcess = $null
function Reset-PgPlan([string]$Key, [int]$ExitAt = 1, [int]$ExitCode = 0, [int]$RemoveKeyAt = -1, [int]$ChildUntil = -1, [int]$CancelAt = -1, $Sync = $null, [switch]$Throw) {
    $script:PgPlan = @{ Key = $Key; ExitAt = $ExitAt; ExitCode = $ExitCode; RemoveKeyAt = $RemoveKeyAt; ChildUntil = $ChildUntil; CancelAt = $CancelAt; Sync = $Sync; Throw = [bool]$Throw }
    $script:PgClock = [datetime]'2026-01-01T00:00:00'
    $script:PgTicks = 0
    $script:PgLaunches = 0
    $script:PgProcess = $null
}

function script:Test-PcUninstallerTrusted([string]$Path, [hashtable]$Cache, [switch]$WithSiblings) { -not ((Test-PcPathSame $Path $script:PgUntrusted) -or (Test-PcPathUnder $Path $script:PgUntrusted)) }
function script:Test-PcRegistryKeyTrusted($Key) { $Key.PSChildName -notlike '*Weak*' }
function script:Test-PcRegistryTreeTrusted([string]$Key) { $Key -notlike '*Weak*' }
$script:PgSystemClaims = @()
function script:Get-PcSystemClaims { $script:PgSystemClaims }
# Like the real ProgramData, whose vendor folders let users create subfolders
function script:Test-PcParentTrusted([string]$Path) { $Path -notlike '*\ProgramData*' }
$script:PgMsiLocations = @{}
function script:Get-PcMsiInstallLocation([string]$ProductCode) { [string]$script:PgMsiLocations[$ProductCode.ToUpperInvariant()] }
function script:Get-PcUninstallRoots {
    @(
        @{ Path = "$script:PgUninstallKey\64"; Scope = 'machine'; View = '64' }
        @{ Path = "$script:PgUninstallKey\32"; Scope = 'machine'; View = '32' }
        @{ Path = "$script:PgUninstallKey\User"; Scope = 'user'; View = '64' }
    )
}
function script:Get-PcNow { $script:PgClock }
function script:Start-PcPause([int]$Milliseconds) {
    $script:PgClock = $script:PgClock.AddMilliseconds($Milliseconds)
    $script:PgTicks++
    if ($script:PgTicks -eq $script:PgPlan.ExitAt) { $script:PgProcess.HasExited = $true }
    if ($script:PgTicks -eq $script:PgPlan.RemoveKeyAt) { Remove-Item -LiteralPath $script:PgPlan.Key -Recurse -Force }
    if ($script:PgTicks -eq $script:PgPlan.CancelAt) { $script:PgPlan.Sync.Cancel = $true }
}
function script:Start-PcUninstaller($Command, [string]$TempDir) {
    $script:PgLaunches++
    if ($script:PgPlan.Throw) { throw 'fake: the program could not start' }
    # What NSIS does: a copy of itself in the Temp folder it was given
    New-PgFile (Join-Path $TempDir 'nsu.tmp\Un_A.exe') 10
    $script:PgProcess = [pscustomobject]@{ Id = 424242; HasExited = ($script:PgPlan.ExitAt -eq 0); ExitCode = $script:PgPlan.ExitCode; Command = $Command; TempDir = $TempDir }
    return $script:PgProcess
}
function script:Get-PcUninstallerProcesses([int[]]$Known, [datetime]$Since) {
    # A copy the uninstaller started, alive until a given pause
    $alive = if ($script:PgTicks -lt $script:PgPlan.ChildUntil) { @(424243) } else { @() }
    [pscustomobject]@{ Known = @(@($Known) + 424243 | Select-Object -Unique); Alive = $alive }
}
$script:PgMismatch = $false
$script:PgOtherVolume = ''
$script:PgRunning = @()
function script:Test-PcUserMismatch { $script:PgMismatch }
function script:Get-PcPathVolume([string]$Path) { if ($script:PgOtherVolume -and (Test-PcPathUnder $Path $script:PgOtherVolume)) { 'Z:\' } else { 'C:\' } }
function script:Get-PcRunningPaths { $script:PgRunning }

try {
    Test-Case 'programs: uninstall strings are read without a shell, and anything unclear is refused' {
        $app = Join-Path $script:PgTrusted 'My App\unins000.exe'
        New-PgFile $app
        $bat = Join-Path $script:PgTrusted 'My App\uninstall.bat'
        $cmdFile = Join-Path $script:PgTrusted 'My App\uninstall.cmd'
        New-PgFile $bat; New-PgFile $cmdFile
        $c = ConvertFrom-PcUninstallString "`"$app`" /SILENT /x"
        Assert-Equal "$app|/SILENT /x" "$($c.FilePath)|$($c.Arguments)" 'quoted'
        $c = ConvertFrom-PcUninstallString "$app --remove now"
        Assert-Equal "$app|--remove now" "$($c.FilePath)|$($c.Arguments)" 'unquoted with spaces: the one reading that names an existing .exe'
        $c = ConvertFrom-PcUninstallString "  $app  "
        Assert-Equal "$app|" "$($c.FilePath)|$($c.Arguments)" 'unquoted, no arguments'

        $g = '1A2B3C4D-1111-2222-3333-444455556666'
        $msiexec = Join-Path ([Environment]::GetFolderPath('System')) 'msiexec.exe'
        foreach ($s in "MsiExec.exe /I{$g}", "MsiExec.exe /X{$g}", "msiexec /x {$g}", "MSIEXEC.EXE /i $($g.ToLowerInvariant())",
            "`"$msiexec`" /X{$g} /qn REBOOT=Force", "msiexec.exe -x{$g}") {
            $c = ConvertFrom-PcUninstallString $s
            Assert-Equal "$msiexec|/x {$g}" "$($c.FilePath)|$($c.Arguments)" "MSI: $s"
        }
        Assert-Equal "/x {$g}" (ConvertFrom-PcUninstallString 'MsiExec.exe /I' -KeyName "{$g}").Arguments 'product code from a key named {GUID}'
        Assert-Equal $null (ConvertFrom-PcUninstallString 'MsiExec.exe /I' -KeyName "{$g}_is1") 'a {GUID}_is1 key is not a product code'

        $system = [Environment]::GetFolderPath('System')
        $refused = @(
            'MsiExec.exe /I{not-a-guid}', "C:\Evil\msiexec.exe /x{$g}", 'msiexec /package foo.msi',
            'rundll32.exe shell32.dll,Control_RunDLL', "`"$(Join-Path $system 'rundll32.exe')`" `"C:\x\y.dll`",Uninstall",
            "`"$(Join-Path $system 'cmd.exe')`" /c del C:\x", "`"$(Join-Path $system 'WindowsPowerShell\v1.0\powershell.exe')`" -File C:\x.ps1",
            'uninstall.exe /S', '.\uninstall.exe', 'winget uninstall --id Foo',
            '\\server\share\uninstall.exe', '\\?\C:\Windows\System32\cmd.exe', '\\.\C:\x\uninstall.exe',
            '%TEMP%\uninstall.exe', '%USERPROFILE%\x.exe', '%ProgramFiles%\PitCrewNoSuchFolder\x.exe',
            "`"$bat`"", "`"$cmdFile`" /x", $bat,
            "`"$app`"more", ('C:' + $app.Substring(3)), ($app -replace '\\My App\\', '\My App\..\My App\'), $app.Replace('\', '/'),
            "`"$app`" `n /x", '', '   ')
        foreach ($s in $refused) { Assert-Equal $null (ConvertFrom-PcUninstallString $s) "refused: $s" }

        # Two readings that both name a real program: refused rather than guessed
        $short = Join-Path $script:PgTrusted 'Two.exe'
        $long = Join-Path $script:PgTrusted 'Two.exe x\real.exe'
        New-PgFile $short; New-PgFile $long
        Assert-Equal $null (ConvertFrom-PcUninstallString "$long /S") 'ambiguous unquoted path'

        # A junction on the way: the program that would really start is named
        $link = Join-Path $script:PgBase 'link'
        New-PgJunction $link $script:PgTrusted
        try {
            Assert-Equal $app (ConvertFrom-PcUninstallString "`"$link\My App\unins000.exe`"").FilePath 'resolved through the junction'
        } finally { $null = & cmd.exe /c rmdir $link }

        Assert-Equal (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'Foo') (Expand-PcKnownFolders '%ProgramFiles%\Foo') 'known folder expanded by the API'
        Assert-Equal $null (Expand-PcKnownFolders '%LOCALAPPDATA%\Foo') 'a per-user variable is refused'
    }

    Test-Case 'programs: the real trust check never trusts a folder the test user made' {
        $app = Join-Path $script:PgTrusted 'My App\unins000.exe'
        New-PgFile $app
        Assert-Equal $false (& $script:PgSaved['Test-PcUninstallerTrusted'] $app @{}) 'owned by the user who runs the tests'
    }

    Test-Case 'programs: the list leaves out hidden parts, updates, incomplete and own entries, and says who may run what' {
        $env:PCTESTPROGRAMS = $script:PgTrusted
        try {
            Remove-Item -LiteralPath $script:PgUninstallKey -Recurse -Force -ErrorAction SilentlyContinue
            $good = Join-Path $script:PgTrusted 'Good App\unins000.exe'
            $bad = Join-Path $script:PgUntrusted 'Bad App\Uninstall Bad App.exe'
            $envApp = Join-Path $script:PgTrusted 'Env App\unins000.exe'
            New-PgFile $good; New-PgFile $bad; New-PgFile $envApp
            $k64 = "$script:PgUninstallKey\64"; $k32 = "$script:PgUninstallKey\32"; $kUser = "$script:PgUninstallKey\User"
            $g = '{1A2B3C4D-1111-2222-3333-444455556666}'
            New-PgKey "$k64\GoodApp" @{ DisplayName = 'Good App'; Publisher = 'Acme'; DisplayVersion = '1.2.3'; InstallDate = '20240115'; EstimatedSize = 2048
                UninstallString = "`"$good`" /x"; InstallLocation = (Split-Path $good -Parent); DisplayIcon = "`"$good`",0" }
            New-PgKey "$k64\Hidden" @{ DisplayName = 'Hidden Part'; UninstallString = "`"$good`""; SystemComponent = 1 }
            New-PgKey "$k64\Child" @{ DisplayName = 'Child Part'; UninstallString = "`"$good`""; ParentKeyName = 'GoodApp' }
            New-PgKey "$k64\KB1" @{ DisplayName = 'Update for Good App'; UninstallString = "`"$good`""; ReleaseType = 'Security Update' }
            New-PgKey "$k64\NoName" @{ UninstallString = "`"$good`"" }
            New-PgKey "$k64\NoCommand" @{ DisplayName = 'No Command' }
            New-PgKey "$k64\PitCrew" @{ DisplayName = 'PitCrew'; UninstallString = "`"$good`"" }
            New-PgKey "$k64\Dup" @{ DisplayName = 'Dup App'; DisplayVersion = '1.0'; UninstallString = "`"$good`"" }
            New-PgKey "$k32\Dup" @{ DisplayName = 'Dup App'; DisplayVersion = '1.0'; UninstallString = "`"$good`"" }
            New-PgKey "$k32\VC" @{ DisplayName = 'Microsoft Visual C++ 2015-2022 Redistributable (x64) - 14.40.33810'; Publisher = 'Microsoft Corporation'; UninstallString = "`"$good`" /uninstall" }
            New-PgKey "$k32\Driver" @{ DisplayName = 'Realtek Audio Driver'; Publisher = 'Realtek'; UninstallString = "`"$good`"" }
            New-PgKey "$kUser\UserApp" @{ DisplayName = 'User App'; UninstallString = "`"$good`"" }
            New-PgKey "$k64\BadApp" @{ DisplayName = 'Bad App'; UninstallString = "`"$bad`"" }
            New-PgKey "$k64\Winget" @{ DisplayName = 'Winget Thing'; UninstallString = 'winget uninstall --id Foo' }
            New-PgKey "$k64\$g" @{ DisplayName = 'Msi App'; UninstallString = "MsiExec.exe /I$g"; WindowsInstaller = 1; InstallDate = '2024-01-15'; EstimatedSize = 0 }
            # An entry users can edit, though in HKLM: its trusted program could get hostile arguments
            New-PgKey "$k64\WeakKeyApp" @{ DisplayName = 'Weak Key App'; UninstallString = "`"$good`" /x" }
            # msiexec is trusted, but the program lives where users can write: its helpers would run from there
            New-PgKey "$k64\LooseFolder" @{ DisplayName = 'Loose Folder'; UninstallString = 'MsiExec.exe /X{2A2B3C4D-1111-2222-3333-444455556666}'
                InstallLocation = (Join-Path $script:PgUntrusted 'Loose') }
            New-PgKey "$k64\OddLocation" @{ DisplayName = 'Odd Location'; UninstallString = "`"$good`""; InstallLocation = '\\server\share\Odd' }
            # No InstallLocation (common for MSI): Windows Installer's own record of where it lives counts
            $loose = '{3A2B3C4D-1111-2222-3333-444455556666}'
            New-PgKey "$k64\$loose" @{ DisplayName = 'Msi Loose'; UninstallString = "MsiExec.exe /X$loose"; WindowsInstaller = 1 }
            $script:PgMsiLocations[$loose] = Join-Path $script:PgUntrusted 'MsiLoose'
            # REG_EXPAND_SZ naming a variable this process has set: never expanded from the environment
            New-Item -Path "$k64\EnvApp" -Force | Out-Null
            New-ItemProperty -LiteralPath "$k64\EnvApp" -Name DisplayName -Value 'Env App' | Out-Null
            New-ItemProperty -LiteralPath "$k64\EnvApp" -Name UninstallString -Value '%PCTESTPROGRAMS%\Env App\unins000.exe' -PropertyType ExpandString | Out-Null

            $list = @(Get-PcInstalledPrograms -Roots (Get-PcUninstallRoots))
            Assert-Equal 'Bad App|Dup App|Env App|Good App|Loose Folder|Microsoft Visual C++ 2015-2022 Redistributable (x64) - 14.40.33810|Msi App|Msi Loose|Odd Location|Realtek Audio Driver|User App|Weak Key App|Winget Thing' (($list | ForEach-Object Name) -join '|') 'listed, sorted by name, one Dup App'
            $byName = @{}; foreach ($p in $list) { $byName[$p.Name] = $p }
            $a = $byName['Good App']
            Assert-Equal "machine|64|GoodApp|$k64\GoodApp|1.2.3|Acme" ('{0}|{1}|{2}|{3}' -f $a.Id, $a.Key, $a.Version, $a.Publisher) 'identity'
            Assert-Equal ([datetime]'2024-01-15') $a.InstallDate 'install date'
            Assert-Equal ([int64](2048 * 1KB)) $a.SizeBytes 'size'
            Assert-Equal "elevated||$good|/x" ('{0}|{1}|{2}|{3}' -f $a.Launch, $a.LaunchWhy, $a.Command.FilePath, $a.Command.Arguments) 'an administrator entry with a trusted program runs elevated'
            Assert-True (-not $a.Shared -and -not $a.IsMsi -and $null -eq $a.ProductCode) 'not shared, not MSI'
            Assert-Equal 'machine|64' ('{0}|{1}' -f $byName['Dup App'].Scope, $byName['Dup App'].View) 'the 64-bit copy is kept'
            Assert-True ($byName['Microsoft Visual C++ 2015-2022 Redistributable (x64) - 14.40.33810'].Shared -and $byName['Realtek Audio Driver'].Shared) 'runtime and driver are shared'
            Assert-Equal 'settings|user' ('{0}|{1}' -f $byName['User App'].Launch, $byName['User App'].LaunchWhy) 'an HKCU entry never runs elevated'
            Assert-Equal 'settings|untrusted' ('{0}|{1}' -f $byName['Bad App'].Launch, $byName['Bad App'].LaunchWhy) 'a program in a folder users can change'
            Assert-Equal 'settings|unparsed' ('{0}|{1}' -f $byName['Winget Thing'].Launch, $byName['Winget Thing'].LaunchWhy) 'a command that is not a program path'
            Assert-Equal 'settings|unparsed' ('{0}|{1}' -f $byName['Env App'].Launch, $byName['Env App'].LaunchWhy) 'an environment variable is not expanded'
            $m = $byName['Msi App']
            Assert-Equal "elevated|True|$g|/x $g" ('{0}|{1}|{2}|{3}' -f $m.Launch, $m.IsMsi, $m.ProductCode, $m.Command.Arguments) 'MSI'
            Assert-True ($null -eq $m.InstallDate -and $null -eq $m.SizeBytes) 'a date not in yyyyMMdd and a zero size are unknown'
            foreach ($n in 'Weak Key App', 'Loose Folder', 'Odd Location', 'Msi Loose') {
                Assert-Equal 'settings|untrusted' ('{0}|{1}' -f $byName[$n].Launch, $byName[$n].LaunchWhy) "never elevated: $n"
            }
            Assert-Equal '9FB2B143C0AA06044B5850BFC765C1A1' (ConvertTo-PcPackedGuid '{341B2BF9-AA0C-4060-B485-05FB7C561C1A}') 'Windows Installer packed product code'
        } finally { Remove-Item Env:\PCTESTPROGRAMS -ErrorAction SilentlyContinue; $script:PgMsiLocations = @{} }
    }

    Test-Case 'programs: an uninstall waits for its key to go, past an uninstaller that exits at once' {
        $good = Join-Path $script:PgTrusted 'Good App\unins000.exe'
        New-PgFile $good
        $key = "$script:PgUninstallKey\64\RemoveMe"
        New-PgKey $key @{ DisplayName = 'Remove Me'; Publisher = 'Acme'; UninstallString = "`"$good`" /x"; InstallLocation = (Split-Path $good -Parent) }
        $p = @(Get-PcInstalledPrograms) | Where-Object KeyName -eq 'RemoveMe'
        $sync = [hashtable]::Synchronized(@{ Cancel = $false; Status = '' })
        # The program exits at the first check and keeps a copy running for two more; the key goes at the fourth
        Reset-PgPlan -Key $key -ExitAt 1 -ChildUntil 3 -RemoveKeyAt 4
        $r = Invoke-PcUninstall -Program $p -Sync $sync
        Assert-Equal 'removed|0|1|True' ('{0}|{1}|{2}|{3}' -f $r.Result, $r.ExitCode, $script:PgLaunches, $r.KeyGone) 'removed, launched once'
        Assert-Equal "$good|/x" ('{0}|{1}' -f $script:PgProcess.Command.FilePath, $script:PgProcess.Command.Arguments) 'the command read from the registry'
        Assert-Equal (Get-PcText 'programs.waiting' -FormatArgs 'Remove Me') $sync.Status 'status while waiting'
        Assert-Equal "Remove Me|Acme|$(Split-Path $good -Parent)|$(Split-Path $good -Parent)|machine|64|RemoveMe" ('{0}|{1}|{2}|{3}|{4}|{5}|{6}' -f
            $r.Snapshot.Name, $r.Snapshot.Publisher, $r.Snapshot.InstallLocation, $r.Snapshot.UninstallerFolder, $r.Snapshot.Scope, $r.Snapshot.View, $r.Snapshot.KeyName) 'snapshot taken before'
        # Its own Temp folder, only administrators can write there, gone afterwards with what the copy left
        Assert-True (Test-PcPathUnder $script:PgProcess.TempDir (Join-Path $testData 'uninstall-temp')) "temp folder in the data folder: $($script:PgProcess.TempDir)"
        Assert-True (-not (Test-PcPathPresent $script:PgProcess.TempDir)) 'temp folder removed'

        # The key goes while the copy in Temp is still deleting files: no answer before it ends
        New-PgKey $key @{ DisplayName = 'Remove Me'; UninstallString = "`"$good`"" }
        Reset-PgPlan -Key $key -ExitAt 1 -RemoveKeyAt 2 -ChildUntil 5
        $r = Invoke-PcUninstall -Program $p
        Assert-Equal 'removed|True|5' ('{0}|{1}|{2}' -f $r.Result, $r.KeyGone, $script:PgTicks) 'waits for the copy to finish'
        # ...two minutes at most (a browser the uninstaller opened can stay open for hours)
        New-PgKey $key @{ DisplayName = 'Remove Me'; UninstallString = "`"$good`"" }
        Reset-PgPlan -Key $key -ExitAt 1 -RemoveKeyAt 2 -ChildUntil 100000
        $r = Invoke-PcUninstall -Program $p
        Assert-True ($r.Result -eq 'removed' -and $r.KeyGone -and $script:PgTicks -ge 61 -and $script:PgTicks -le 63) "two minutes after the key went ($script:PgTicks pauses)"

        # Exit code 3010 and the key gone: done after a restart
        New-PgKey $key @{ DisplayName = 'Remove Me'; UninstallString = "`"$good`"" }
        Reset-PgPlan -Key $key -ExitAt 1 -ExitCode 3010 -RemoveKeyAt 2
        $r = Invoke-PcUninstall -Program $p
        Assert-Equal 'restartToFinish|True' ('{0}|{1}' -f $r.Result, $r.KeyGone) 'restart to finish'
    }

    Test-Case 'programs: the uninstaller gets an environment built only from known folders, with an admin-only Temp' {
        $saved = @{}
        foreach ($n in 'COR_ENABLE_PROFILING', 'COMPlus_ETWEnabled', 'DOTNET_STARTUP_HOOKS', 'CORECLR_PROFILER', 'JAVA_TOOL_OPTIONS', 'OPENSSL_CONF', 'QT_PLUGIN_PATH', 'ComSpec') {
            $saved[$n] = [Environment]::GetEnvironmentVariable($n)
        }
        foreach ($n in 'COR_ENABLE_PROFILING', 'COMPlus_ETWEnabled', 'DOTNET_STARTUP_HOOKS', 'CORECLR_PROFILER', 'JAVA_TOOL_OPTIONS', 'OPENSSL_CONF', 'QT_PLUGIN_PATH') { [Environment]::SetEnvironmentVariable($n, 'x') }
        # What a same-user program could set for an elevated child (SystemRoot itself can't be
        # changed here: this very process would stop finding its own .NET assemblies)
        [Environment]::SetEnvironmentVariable('ComSpec', (Join-Path $testData 'evil.exe'))
        try {
            $exe = Join-Path $script:PgTrusted 'Good App\unins000.exe'
            $temp = Join-Path $testData 'uninstall-temp\abc'
            $info = New-PcUninstallerStartInfo ([pscustomobject]@{ FilePath = $exe; Arguments = '/x "a b"' }) $temp
            $vars = $info.EnvironmentVariables
            $system = [Environment]::GetFolderPath('System')
            $windows = [Environment]::GetFolderPath('Windows')
            Assert-Equal "$exe|/x `"a b`"|False|$(Split-Path $exe -Parent)" ('{0}|{1}|{2}|{3}' -f $info.FileName, $info.Arguments, $info.UseShellExecute, $info.WorkingDirectory) 'no shell'
            Assert-Equal "$temp|$temp" ('{0}|{1}' -f $vars['TEMP'], $vars['TMP']) 'Temp'
            Assert-Equal "$system;$windows;$system\Wbem;$system\WindowsPowerShell\v1.0" $vars['PATH'] 'PATH'
            Assert-Equal "$windows|$windows|$system\cmd.exe" ('{0}|{1}|{2}' -f $vars['SystemRoot'], $vars['windir'], $vars['ComSpec']) 'from the known folders, not the variables'
            Assert-Equal ([Environment]::GetFolderPath('LocalApplicationData')) $vars['LOCALAPPDATA'] 'the account''s own folders'
            $allowed = @('SystemRoot', 'windir', 'SystemDrive', 'ComSpec', 'OS', 'PATH', 'PATHEXT', 'TEMP', 'TMP', 'ProgramFiles', 'ProgramFiles(x86)', 'ProgramW6432',
                'CommonProgramFiles', 'CommonProgramFiles(x86)', 'CommonProgramW6432', 'ProgramData', 'ALLUSERSPROFILE', 'PUBLIC', 'USERPROFILE', 'APPDATA',
                'LOCALAPPDATA', 'COMPUTERNAME', 'USERNAME', 'USERDOMAIN', 'NUMBER_OF_PROCESSORS', 'PROCESSOR_ARCHITECTURE', 'PROCESSOR_IDENTIFIER',
                'PROCESSOR_LEVEL', 'PROCESSOR_REVISION')
            $extra = @($vars.Keys | Where-Object { $allowed -notcontains $_ })
            Assert-Equal 0 $extra.Count "only the allowed names: $($extra -join ', ')"
        } finally { foreach ($n in $saved.Keys) { [Environment]::SetEnvironmentVariable($n, $saved[$n]) } }
    }

    Test-Case 'programs: an uninstall reports a program still listed, a timeout, a cancel and a launch failure' {
        $good = Join-Path $script:PgTrusted 'Good App\unins000.exe'
        New-PgFile $good
        $key = "$script:PgUninstallKey\64\StayMe"
        New-PgKey $key @{ DisplayName = 'Stay Me'; UninstallString = "`"$good`"" }
        $p = @(Get-PcInstalledPrograms) | Where-Object KeyName -eq 'StayMe'

        # The user cancelled the uninstaller's own dialog: nothing it started is left after three checks
        Reset-PgPlan -Key $key -ExitAt 1
        $r = Invoke-PcUninstall -Program $p
        Assert-Equal 'stillListed|False' ('{0}|{1}' -f $r.Result, $r.KeyGone) 'still listed'
        Assert-True ($script:PgTicks -le 5) "decided without waiting for the timeout ($script:PgTicks pauses)"

        # A copy that never ends: the timeout decides
        Reset-PgPlan -Key $key -ExitAt 1 -ChildUntil 100000
        $r = Invoke-PcUninstall -Program $p -TimeoutMinutes 1
        Assert-Equal 'stillListed' $r.Result 'timeout'
        Assert-True ($script:PgTicks -ge 29 -and $script:PgTicks -le 31) "about a minute of 2-second pauses ($script:PgTicks)"

        # Cancel while the uninstaller is still open
        $sync = [hashtable]::Synchronized(@{ Cancel = $false; Status = '' })
        Reset-PgPlan -Key $key -ExitAt 100000 -CancelAt 2 -Sync $sync
        Assert-Equal 'cancelled' (Invoke-PcUninstall -Program $p -Sync $sync).Result 'cancelled'
        Assert-True (Test-Path -LiteralPath $key) 'the key is untouched'

        Reset-PgPlan -Key $key -Throw
        $r = Invoke-PcUninstall -Program $p
        Assert-Equal 'failed|1' ('{0}|{1}' -f $r.Result, $script:PgLaunches) 'could not start'

        # Gone before the launch (removed from Settings meanwhile): nothing runs
        Remove-Item -LiteralPath $key -Recurse -Force
        Reset-PgPlan -Key $key
        $r = Invoke-PcUninstall -Program $p
        Assert-Equal 'removed|0|True' ('{0}|{1}|{2}' -f $r.Result, $script:PgLaunches, $r.KeyGone) 'already gone'
    }

    Test-Case 'programs: MSI exit codes decide at once, and 3010 asks for a restart' {
        $g = '{9A2B3C4D-1111-2222-3333-444455556666}'
        $key = "$script:PgUninstallKey\64\$g"
        New-PgKey $key @{ DisplayName = 'Msi Thing'; UninstallString = "MsiExec.exe /X$g"; WindowsInstaller = 1 }
        $p = @(Get-PcInstalledPrograms) | Where-Object KeyName -eq $g
        Reset-PgPlan -Key $key -ExitAt 1 -ExitCode 3010
        $r = Invoke-PcUninstall -Program $p
        # The key is still there: no leftover search until after the restart
        Assert-Equal 'restartToFinish|3010|False' ('{0}|{1}|{2}' -f $r.Result, $r.ExitCode, $r.KeyGone) 'MSI 3010, key still listed'
        Assert-Equal "/x $g" $script:PgProcess.Command.Arguments 'msiexec /x with the product code'
        Reset-PgPlan -Key $key -ExitAt 1 -ExitCode 1602
        $r = Invoke-PcUninstall -Program $p
        Assert-Equal 'stillListed|1602|1|False' ('{0}|{1}|{2}|{3}' -f $r.Result, $r.ExitCode, $script:PgTicks, $r.KeyGone) 'MSI cancelled by the user: decided at its exit'
        Reset-PgPlan -Key $key -ExitAt 1 -RemoveKeyAt 1
        $r = Invoke-PcUninstall -Program $p
        Assert-Equal 'removed|True' ('{0}|{1}' -f $r.Result, $r.KeyGone) 'MSI removed'
    }

    Test-Case 'programs: nothing runs that the rule does not allow, even when the page or the registry says otherwise' {
        $good = Join-Path $script:PgTrusted 'Good App\unins000.exe'
        $bad = Join-Path $script:PgUntrusted 'Bad App\Uninstall Bad App.exe'
        New-PgFile $good; New-PgFile $bad
        New-PgKey "$script:PgUninstallKey\User\UserOnly" @{ DisplayName = 'User Only'; UninstallString = "`"$good`"" }
        $user = @(Get-PcInstalledPrograms) | Where-Object KeyName -eq 'UserOnly'
        Reset-PgPlan -Key ''
        Assert-Equal 'notAllowed|0' ('{0}|{1}' -f (Invoke-PcUninstall -Program $user).Result, $script:PgLaunches) 'an HKCU entry'
        # A page bug that marks it elevated: the registry is read again
        $forged = $user.PSObject.Copy(); $forged.Launch = 'elevated'
        Assert-Equal 'notAllowed|0' ('{0}|{1}' -f (Invoke-PcUninstall -Program $forged).Result, $script:PgLaunches) 'a forged object'
        # Changed after the list was read: now points at a program users can change
        $key = "$script:PgUninstallKey\64\Changes"
        New-PgKey $key @{ DisplayName = 'Changes'; UninstallString = "`"$good`"" }
        $p = @(Get-PcInstalledPrograms) | Where-Object KeyName -eq 'Changes'
        Assert-Equal 'elevated' $p.Launch 'allowed when listed'
        Set-ItemProperty -LiteralPath $key -Name UninstallString -Value "`"$bad`""
        Assert-Equal 'notAllowed|0' ('{0}|{1}' -f (Invoke-PcUninstall -Program $p).Result, $script:PgLaunches) 'changed since'
        # A key name that would leave the uninstall list
        $evil = $p.PSObject.Copy(); $evil.KeyName = '..\..\Run'
        Assert-Equal 'failed|0' ('{0}|{1}' -f (Invoke-PcUninstall -Program $evil).Result, $script:PgLaunches) 'a key name with a backslash'
    }

    Test-Case 'programs: the real launcher and Settings refuse to run in tests' {
        foreach ($call in @(
            { & $script:PgSaved['Start-PcUninstaller'] ([pscustomobject]@{ FilePath = 'C:\x\unins000.exe'; Arguments = '' }) },
            { Open-PcAppsSettings })) {
            $threw = $false
            try { & $call } catch { $threw = $_.Exception.Message -like 'Refusing*' }
            Assert-True $threw "refuses: $call"
        }
    }

    # --- Leftovers ---------------------------------------------------------------------------

    $script:PgR = $null
    function New-PgLeftoverTree {
        # The removed program "Foo Editor 2.1.0" by "Acme Inc." left things in every root
        Remove-PgLinks $script:PgLo
        Remove-Item -LiteralPath $script:PgLo -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath "$testKey\leftovers" -Recurse -Force -ErrorAction SilentlyContinue
        $r = Get-PgRoots
        $script:PgR = $r
        New-PgFile "$($r.ProgramFiles)\Acme\Foo Editor\foo.exe" 1000
        New-PgFile "$($r.ProgramFiles)\Acme\Foo Editor\data\a.bin" 500
        New-PgFile "$($r.RoamingAppData)\Acme\Foo Editor\settings.json" 100
        New-PgFile "$($r.LocalAppData)\Foo Editor\cache.bin" 200
        # A junction inside a candidate, to a folder with a big file that is never counted or moved
        New-PgFile "$script:PgLo\target\sentinel.bin" 5000
        New-PgJunction "$($r.LocalAppData)\Foo Editor\link" "$script:PgLo\target"
        # A junction AS a candidate
        New-PgFile "$script:PgLo\target2\other.bin" 10
        New-PgJunction "$($r.LocalLow)\Foo Editor" "$script:PgLo\target2"
        New-PgFile "$($r.ProgramData)\Foo Editor\x.dat" 300
        New-PgShortcut "$($r.StartMenuCommon)\Foo Editor.lnk" "$($r.ProgramFiles)\Acme\Foo Editor\foo.exe"
        New-PgShortcut "$($r.StartMenuUser)\Foo Editor\Foo Editor Help.lnk" "$script:PgLo\gone\help.chm"
        New-PgShortcut "$($r.StartMenuUser)\Foo Editor.lnk" "$script:PgLo\gone\foo.exe"
        New-PgShortcut "$($r.StartMenuUser)\Other.lnk" "$script:PgLo\gone\other.exe"
        New-PgKey "$($r.RegistryMachine)\Acme\Foo Editor" @{ Path = 'C:\x'; Count = 3 }
        New-PgKey "$($r.RegistryMachine)\Acme\Foo Editor\Sub" @{ Inner = 'yes' }
        New-PgKey "$($r.RegistryMachine32)\Foo Editor" @{ A = 'b' }
        New-PgKey "$($r.RegistryUser)\Foo Editor" @{ A = 'b' }
        # Another Acme product, still installed somewhere else
        New-PgFile "$($r.ProgramFilesX86)\AcmeTools\tools.exe" 10
        return $r
    }
    function New-PgSnapshot([string]$Name = 'Foo Editor 2.1.0', [string]$Publisher = 'Acme Inc.', [string]$Location, [string]$Scope = 'machine') {
        [pscustomobject]@{ Id = "$Scope|64|Foo"; Key = ''; KeyName = 'Foo'; Scope = $Scope; View = '64'; Name = $Name; Publisher = $Publisher
            InstallLocation = $Location; IconFolder = $Location; UninstallerFolder = $Location }
    }
    function New-PgInstalled([string]$Name, [string]$Publisher, [string]$Location) {
        [pscustomobject]@{ Name = $Name; Publisher = $Publisher; InstallLocation = $Location; DisplayIcon = ''; Command = $null; Scope = 'machine'; Id = "machine|64|$Name"; Key = ''; KeyName = $Name; View = '64' }
    }
    function Get-PgRel($Items) {
        # kind:path below the leftover folder or key, for short assertions
        @($Items | ForEach-Object {
            $p = $_.Path.Replace("$script:PgLo\", '').Replace("$testKey\leftovers\", '')
            '{0}:{1}:{2}' -f $_.Kind, $p, $_.Confidence
        })
    }

    Test-Case 'programs: leftovers are found by exact name in the known places, the program folder first, links never offered' {
        $r = New-PgLeftoverTree
        $script:PgMismatch = $false; $script:PgOtherVolume = $r.ProgramData; $script:PgRunning = @("$($r.RoamingAppData)\Acme\Foo Editor\helper.exe")
        $snap = New-PgSnapshot -Location "$($r.ProgramFiles)\Acme\Foo Editor"
        $installed = @(New-PgInstalled 'Zed' 'Zed Corp' "$($r.ProgramFiles)\Zed")
        $found = @(Find-PcLeftovers -Snapshot $snap -Installed $installed -Roots $r)
        $rel = Get-PgRel $found
        # Per-user places (Roaming, Local, LocalLow, the user's Start menu, HKCU) are never 'high':
        # the page ticks only 'high', and they can hold the user's own data
        $expected = @('folder:ProgramFiles\Acme\Foo Editor:high', 'folder:RoamingAppData\Acme\Foo Editor:medium', 'folder:LocalAppData\Foo Editor:medium',
            'folder:ProgramData\Foo Editor:medium', 'folder:StartMenuUser\Foo Editor:medium', 'shortcut:StartMenuCommon\Foo Editor.lnk:medium',
            'shortcut:StartMenuUser\Foo Editor.lnk:medium',
            'registry:RegistryMachine\Acme\Foo Editor:medium', 'registry:RegistryMachine32\Foo Editor:medium', 'registry:RegistryUser\Foo Editor:medium')
        Assert-Equal (($expected | Sort-Object) -join ' ; ') (($rel | Sort-Object) -join ' ; ') 'what is offered'
        Assert-Equal 'high|medium' (($found[0..1] | ForEach-Object Confidence) -join '|') 'high confidence first'
        $byRel = @{}; foreach ($i in 0..($found.Count - 1)) { $byRel[$rel[$i]] = $found[$i] }
        $own = $byRel['folder:ProgramFiles\Acme\Foo Editor:high']
        Assert-Equal 'programs.reason.installLocation|1500|True|' ('{0}|{1}|{2}|{3}' -f $own.ReasonKey, $own.Bytes, $own.Quarantinable, $own.WhyNotKey) 'the install folder'
        Assert-Equal "folder|$($r.ProgramFiles)\Acme\Foo Editor" $own.Id 'id'
        $local = $byRel['folder:LocalAppData\Foo Editor:medium']
        Assert-Equal 'programs.reason.sameName|Foo Editor|200' ('{0}|{1}|{2}' -f $local.ReasonKey, ($local.ReasonArgs -join ','), $local.Bytes) 'the junction inside is not counted'
        Assert-Equal 'programs.reason.publisherAndName|Acme\Foo Editor' ('{0}|{1}' -f $byRel['folder:RoamingAppData\Acme\Foo Editor:medium'].ReasonKey, ($byRel['folder:RoamingAppData\Acme\Foo Editor:medium'].ReasonArgs -join ',')) 'publisher and name'
        Assert-Equal 'False|programs.why.otherDrive' ('{0}|{1}' -f $byRel['folder:ProgramData\Foo Editor:medium'].Quarantinable, $byRel['folder:ProgramData\Foo Editor:medium'].WhyNotKey) 'another volume'
        Assert-Equal 'False|programs.why.inUse' ('{0}|{1}' -f $byRel['folder:RoamingAppData\Acme\Foo Editor:medium'].Quarantinable, $byRel['folder:RoamingAppData\Acme\Foo Editor:medium'].WhyNotKey) 'in use'
        Assert-Equal 'programs.reason.shortcutTarget' $byRel['shortcut:StartMenuCommon\Foo Editor.lnk:medium'].ReasonKey 'shortcut into the removed folder'
        Assert-Equal "programs.reason.shortcutBroken|$script:PgLo\gone\foo.exe" ('{0}|{1}' -f $byRel['shortcut:StartMenuUser\Foo Editor.lnk:medium'].ReasonKey, ($byRel['shortcut:StartMenuUser\Foo Editor.lnk:medium'].ReasonArgs -join ',')) 'shortcut named like the program, target gone'
        Assert-Equal 'programs.reason.startMenuFolder' $byRel['folder:StartMenuUser\Foo Editor:medium'].ReasonKey 'Start menu folder (the broken shortcut inside it is not listed twice)'
        Assert-True ($null -eq $byRel['registry:RegistryUser\Foo Editor:medium'].Bytes) 'no size for a key'
        Assert-True ([IO.File]::Exists("$script:PgLo\target\sentinel.bin")) 'the junction target is untouched'
    }

    Test-Case 'programs: leftovers still claimed by an installed program, a shared publisher or the same name are never offered' {
        $r = New-PgLeftoverTree
        $script:PgMismatch = $false; $script:PgOtherVolume = ''; $script:PgRunning = @()
        $snap = New-PgSnapshot -Location "$($r.ProgramFiles)\Acme\Foo Editor"
        # A plugin of another product lives inside the LocalAppData folder
        $installed = @(New-PgInstalled 'Acme Plugin' 'Other' "$($r.LocalAppData)\Foo Editor\plugins")
        $rel = Get-PgRel @(Find-PcLeftovers -Snapshot $snap -Installed $installed -Roots $r)
        Assert-True (@($rel | Where-Object { $_ -like 'folder:LocalAppData\*' }).Count -eq 0) "a folder holding an installed program is dropped: $($rel -join ', ')"

        # Another version of the same program is still listed: nothing found by name
        $installed = @(New-PgInstalled 'Foo Editor 3.0.0' 'Acme Inc.' "$($r.ProgramFilesX86)\AcmeTools")
        $rel = Get-PgRel @(Find-PcLeftovers -Snapshot $snap -Installed $installed -Roots $r)
        Assert-Equal 'folder:ProgramFiles\Acme\Foo Editor:high ; shortcut:StartMenuCommon\Foo Editor.lnk:medium' (($rel | Sort-Object) -join ' ; ') 'only its own folder and shortcut'

        # A program installed straight into the bare publisher folder, while Acme Tools is still there
        $bare = New-PgSnapshot -Name 'Bar' -Publisher 'Acme' -Location "$($r.ProgramFiles)\Acme"
        $tools = @(New-PgInstalled 'Acme Tools' 'Acme Inc.' "$($r.ProgramFilesX86)\AcmeTools")
        Assert-Equal 0 @(Find-PcLeftovers -Snapshot $bare -Installed $tools -Roots $r).Count 'a bare publisher folder is never offered while the publisher has another product'
        Assert-Equal 'folder:ProgramFiles\Acme:high ; shortcut:StartMenuCommon\Foo Editor.lnk:medium' (((Get-PgRel @(Find-PcLeftovers -Snapshot $bare -Installed @() -Roots $r)) | Sort-Object) -join ' ; ') 'offered when it was the last one, with the shortcut into it'
    }

    Test-Case 'programs: folders any uninstall entry, Windows Installer product or service still names are claimed, and a shared launcher is not sure' {
        $r = New-PgLeftoverTree
        $script:PgMismatch = $false; $script:PgOtherVolume = ''; $script:PgRunning = @()
        $launcher = "$($r.ProgramFilesX86)\Vendor\Launcher"
        New-PgFile "$launcher\launcher.exe" 10
        $k64 = "$script:PgUninstallKey\64"
        try {
            # A game whose uninstaller is a shared launcher: that folder may be offered, never as sure
            $game = [pscustomobject]@{ Id = 'machine|64|G'; Key = ''; KeyName = 'G'; Scope = 'machine'; View = '64'; Name = 'Game 123'; Publisher = 'Vendor'
                InstallLocation = ''; IconFolder = ''; UninstallerFolder = $launcher }
            Assert-Equal 'folder:ProgramFilesX86\Vendor\Launcher:medium' ((Get-PgRel @(Find-PcLeftovers -Snapshot $game -Roots $r)) -join ' ; ') 'not in its install folder, not its name: medium'
            # Another game still uses it, through an entry the list hides (a system component)
            New-PgKey "$k64\Game456" @{ DisplayName = 'Game 456'; SystemComponent = 1; UninstallString = "`"$launcher\launcher.exe`" uninstall game456" }
            Assert-Equal 0 @(Find-PcLeftovers -Snapshot $game -Roots $r).Count 'claimed by a hidden entry'
            Remove-Item -LiteralPath "$k64\Game456" -Recurse -Force
            # A DLL named inside an entry's command line (rundll32 style) claims its folder too
            New-PgKey "$k64\Driverish" @{ DisplayName = 'Driverish'; UninstallString = "`"$([Environment]::GetFolderPath('SystemX86'))\RunDll32.EXE`" `"$launcher\core.dll`",Uninstall" }
            Assert-Equal 0 @(Find-PcLeftovers -Snapshot $game -Roots $r).Count 'claimed by a path inside a command line'
            Remove-Item -LiteralPath "$k64\Driverish" -Recurse -Force

            # Windows Installer products and services
            $snap = New-PgSnapshot -Location "$($r.ProgramFiles)\Acme\Foo Editor"
            $script:PgSystemClaims = @("$($r.ProgramData)\Foo Editor", "$($r.ProgramFiles)\Acme\Foo Editor\service")
            $rel = Get-PgRel @(Find-PcLeftovers -Snapshot $snap -Roots $r)
            Assert-True (-not ($rel -match '^folder:(ProgramData\\Foo Editor|ProgramFiles\\Acme\\Foo Editor):')) "claimed by a product or a service: $($rel -join ', ')"
            # An icon folder that carries the program's name is sure
            $script:PgSystemClaims = @()
            New-PgFile "$($r.ProgramFilesX86)\Foo Editor\foo.ico" 10
            $named = New-PgSnapshot -Location ''
            $named.IconFolder = "$($r.ProgramFilesX86)\Foo Editor"
            $item = @(Find-PcLeftovers -Snapshot $named -Roots $r) | Where-Object { $_.Path -eq "$($r.ProgramFilesX86)\Foo Editor" }
            Assert-Equal 'high|programs.reason.iconFolder' ('{0}|{1}' -f $item.Confidence, $item.ReasonKey) 'named like the program'
        } finally {
            $script:PgSystemClaims = @()
            foreach ($k in 'Game456', 'Driverish') { Remove-Item -LiteralPath "$k64\$k" -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    Test-Case 'programs: a machine key tree standard users can change is shown but never quarantined' {
        $r = New-PgLeftoverTree
        $script:PgMismatch = $false; $script:PgOtherVolume = ''; $script:PgRunning = @()
        New-PgKey "$($r.RegistryMachine)\Weak Tool" @{ A = 'b' }
        New-PgKey "$($r.RegistryUser)\Weak Tool" @{ A = 'b' }
        $found = @(Find-PcLeftovers -Snapshot (New-PgSnapshot -Name 'Weak Tool' -Publisher 'Nobody') -Roots $r)
        $machine = $found | Where-Object { $_.Path -eq "$($r.RegistryMachine)\Weak Tool" }
        $user = $found | Where-Object { $_.Path -eq "$($r.RegistryUser)\Weak Tool" }
        Assert-Equal 'False|programs.why.weakKey' ('{0}|{1}' -f $machine.Quarantinable, $machine.WhyNotKey) 'machine tree users can write'
        Assert-Equal 'True|' ('{0}|{1}' -f $user.Quarantinable, $user.WhyNotKey) 'the user''s own key'
        $res = @(Move-PcToQuarantine -Items @($machine) -Program 'Weak Tool' -Roots $r)
        Assert-Equal "failed|$(Get-PcText 'programs.why.weakKey')" ('{0}|{1}' -f $res[0].Result, $res[0].Error) 'refused again right before moving'
        Assert-Equal 'b' (Get-ItemProperty -LiteralPath "$($r.RegistryMachine)\Weak Tool").A 'untouched'

        # The real checks: a key the test user owns is never "administrators only"
        Assert-Equal $false (& $script:PgSaved['Test-PcRegistryTreeTrusted'] "$($r.RegistryMachine)\Weak Tool") 'real tree check'
        Assert-Equal $false (& $script:PgSaved['Test-PcRegistryKeyTrusted'] (Get-Item -LiteralPath "$($r.RegistryMachine)\Weak Tool")) 'real key check'
    }

    Test-Case 'programs: the registry permission rule counts owners and write rights, not the two entries Windows puts everywhere' {
        $ti = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
        $cases = [ordered]@{
            'O:BAD:(A;;KA;;;SY)(A;;KA;;;BA)(A;;KR;;;BU)' = $true
            "O:${ti}D:(A;;KA;;;SY)(A;;KR;;;BU)" = $true
            'O:BAD:(A;;0x20039;;;WD)' = $true                  # Everyone: read and create link
            'O:BAD:(A;CIIO;KA;;;BU)' = $true                   # only for keys created later
            'O:BAD:(D;;KA;;;BU)' = $true                       # a deny entry grants nothing
            'O:BAD:(A;CI;KA;;;CO)(A;;KA;;;OW)' = $true         # CREATOR OWNER (as on HKLM\SOFTWARE), OWNER RIGHTS
            'O:BUD:(A;;KA;;;SY)' = $false                      # owned by Users
            'O:BAD:(A;;KA;;;BU)' = $false
            'O:BAD:(A;;KW;;;AU)' = $false
            'O:BAD:(A;;0x2;;;WD)' = $false                     # Everyone may set values
            'O:BAD:(A;;0x20;;;AU)' = $false                    # create link for anyone else counts
            'O:BA' = $false                                    # no DACL: everyone has full control
        }
        foreach ($sddl in $cases.Keys) {
            $sd = [Security.AccessControl.RawSecurityDescriptor]::new($sddl)
            $bytes = New-Object byte[] $sd.BinaryLength
            $sd.GetBinaryForm($bytes, 0)
            Assert-Equal $cases[$sddl] ([PitCrew.SafeRegistry]::IsAdminOnly($bytes)) $sddl
        }
        Assert-Equal $false ([PitCrew.SafeRegistry]::IsAdminOnly($null)) 'nothing to read'
        # With the relaxed Terminal Server mode on (TSUserEnabled = 1), that group writes for real
        $sd = [Security.AccessControl.RawSecurityDescriptor]::new('O:BAD:(A;;0x3001F;;;S-1-5-13)')
        $bytes = New-Object byte[] $sd.BinaryLength
        $sd.GetBinaryForm($bytes, 0)
        Assert-Equal 'True|False' ('{0}|{1}' -f [PitCrew.SafeRegistry]::IsAdminOnly($bytes, $false), [PitCrew.SafeRegistry]::IsAdminOnly($bytes, $true)) 'TERMINAL SERVER USER counted only in that mode'
    }

    Test-Case 'programs: roots, denied names, per-user places and another account are respected' {
        $r = New-PgLeftoverTree
        $script:PgOtherVolume = ''; $script:PgRunning = @()
        New-PgFile "$($r.LocalAppData)\Temp\t.tmp" 1
        New-PgFile "$($r.ProgramFiles)\Common Files\Shared\s.dll" 1
        New-PgFile "$($r.ProgramFiles)\Microsoft\Temp\m.dll" 1
        New-PgKey "$($r.RegistryMachine)\Microsoft\Temp" @{ A = 'b' }
        New-PgKey "$($r.RegistryMachine)\Classes" @{ A = 'b' }
        # Install location is a root itself, the icon sits in Common Files, the uninstaller in Windows
        $snap = [pscustomobject]@{ Id = 'machine|64|T'; Key = ''; KeyName = 'T'; Scope = 'machine'; View = '64'; Name = 'Temp'; Publisher = 'Microsoft Corporation'
            InstallLocation = $r.ProgramFiles; IconFolder = "$($r.ProgramFiles)\Common Files\Shared"; UninstallerFolder = [Environment]::GetFolderPath('Windows') }
        Assert-Equal 0 @(Find-PcLeftovers -Snapshot $snap -Roots $r).Count 'nothing from a root, Common Files, Microsoft, Temp or Windows'
        $classes = New-PgSnapshot -Name 'Classes' -Publisher ''
        Assert-Equal 0 @(Find-PcLeftovers -Snapshot $classes -Roots $r).Count 'a protected registry name'
        $dots = New-PgSnapshot -Name '..' -Publisher '..'
        Assert-Equal 0 @(Find-PcLeftovers -Snapshot $dots -Roots $r).Count 'a name that would leave the folder'

        # An HKCU entry (written by the user) can only point the search at per-user places
        $user = New-PgSnapshot -Location "$($r.ProgramFiles)\Acme\Foo Editor" -Scope 'user'
        $rel = Get-PgRel @(Find-PcLeftovers -Snapshot $user -Roots $r)
        Assert-True (@($rel | Where-Object { $_ -match '^\w+:(ProgramFiles|ProgramData|StartMenuCommon|RegistryMachine)' }).Count -eq 0) "per-user only: $($rel -join ', ')"
        Assert-True ($rel -contains 'folder:RoamingAppData\Acme\Foo Editor:medium') 'per-user places still searched'
        # Per-user apps live in LocalAppData\Programs\<App>: the app folder is offered, the
        # Programs folder itself and its shared Common folder never
        New-PgFile "$($r.LocalAppData)\Programs\Foo Editor\Foo Editor.exe" 10
        New-PgFile "$($r.LocalAppData)\Programs\Common\Shared\s.dll" 10
        $perUser = New-PgSnapshot -Location "$($r.LocalAppData)\Programs\Foo Editor" -Scope 'user'
        Assert-True ((Get-PgRel @(Find-PcLeftovers -Snapshot $perUser -Roots $r)) -contains 'folder:LocalAppData\Programs\Foo Editor:medium') 'a per-user app folder, never ticked'
        foreach ($loc in "$($r.LocalAppData)\Programs", "$($r.LocalAppData)\Programs\Common\Shared") {
            $rel = Get-PgRel @(Find-PcLeftovers -Snapshot (New-PgSnapshot -Name 'Zz' -Publisher 'Zz' -Location $loc -Scope 'user') -Roots $r)
            Assert-Equal 0 $rel.Count "never offered: $loc ($($rel -join ', '))"
        }

        # PitCrew elevated as another account: no per-user place at all
        $script:PgMismatch = $true
        try {
            $rel = Get-PgRel @(Find-PcLeftovers -Snapshot (New-PgSnapshot -Location "$($r.ProgramFiles)\Acme\Foo Editor") -Roots $r)
            Assert-True (@($rel | Where-Object { $_ -match '^\w+:(RoamingAppData|LocalAppData|LocalLow|StartMenuUser|RegistryUser)' }).Count -eq 0) "no per-user item: $($rel -join ', ')"
            Assert-True ($rel -contains 'folder:ProgramFiles\Acme\Foo Editor:high') 'machine places still searched'
        } finally { $script:PgMismatch = $false }
    }

    # --- Quarantine --------------------------------------------------------------------------

    Test-Case 'programs: quarantine moves a folder with a junction, a shortcut and a key, and puts them back' {
        $r = New-PgLeftoverTree
        $script:PgMismatch = $false; $script:PgOtherVolume = ''; $script:PgRunning = @()
        $found = @(Find-PcLeftovers -Snapshot (New-PgSnapshot -Location "$($r.ProgramFiles)\Acme\Foo Editor") -Roots $r)
        $pick = @($found | Where-Object { @("$($r.LocalAppData)\Foo Editor", "$($r.StartMenuCommon)\Foo Editor.lnk", "$($r.RegistryMachine)\Acme\Foo Editor") -contains $_.Path })
        Assert-Equal 3 $pick.Count 'three items picked'
        $moved = @(Move-PcToQuarantine -Items $pick -Program 'Foo Editor' -Roots $r)
        Assert-Equal 'moved|moved|moved' (($moved | ForEach-Object Result) -join '|') ("moved: " + (($moved | ForEach-Object Error) -join ' / '))
        Assert-True (-not (Test-PcPathPresent "$($r.LocalAppData)\Foo Editor") -and -not (Test-PcPathPresent "$($r.StartMenuCommon)\Foo Editor.lnk")) 'originals gone'
        Assert-True (-not (Test-Path -LiteralPath "$($r.RegistryMachine)\Acme\Foo Editor")) 'key gone'
        Assert-True ([IO.File]::Exists("$script:PgLo\target\sentinel.bin")) 'junction target untouched after the move'
        $q = @(Get-PcQuarantine)
        Assert-Equal 3 $q.Count 'three entries'
        Assert-True (@($q | Where-Object { $_.Missing -or $_.Program -ne 'Foo Editor' }).Count -eq 0) 'stored, named after the program'
        $folderEntry = $q | Where-Object Kind -eq 'folder'
        Assert-Equal ([int64]200) $folderEntry.Bytes 'bytes recorded'
        Assert-True ([IO.File]::GetAttributes((Join-Path $folderEntry.StoredPath 'link')) -band [IO.FileAttributes]::ReparsePoint) 'the junction moved as a junction'
        Assert-True (Test-PcPathUnder $folderEntry.StoredPath (Join-Path $testData 'quarantine')) 'inside the quarantine folder'

        $back = @(Restore-PcQuarantine -Ids @($q | ForEach-Object Id))
        Assert-Equal 'restored|restored|restored' (($back | ForEach-Object Result) -join '|') ("restored: " + (($back | ForEach-Object Error) -join ' / '))
        Assert-True ([IO.File]::Exists("$($r.LocalAppData)\Foo Editor\cache.bin") -and [IO.File]::Exists("$($r.StartMenuCommon)\Foo Editor.lnk")) 'files back'
        Assert-True ([IO.File]::GetAttributes("$($r.LocalAppData)\Foo Editor\link") -band [IO.FileAttributes]::ReparsePoint) 'still a junction'
        Assert-True ([IO.File]::Exists("$script:PgLo\target\sentinel.bin")) 'junction target untouched after restore'
        Assert-Equal 'yes|3' ('{0}|{1}' -f (Get-ItemProperty -LiteralPath "$($r.RegistryMachine)\Acme\Foo Editor\Sub").Inner, (Get-ItemProperty -LiteralPath "$($r.RegistryMachine)\Acme\Foo Editor").Count) 'key, subkey and values back'
        Assert-Equal 0 @(Get-PcQuarantine).Count 'entries cleared'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $testData 'quarantine') -Force).Count 'quarantine folder empty'
    }

    Test-Case 'programs: deleting from quarantine removes a junction as a link, never its target' {
        $r = New-PgLeftoverTree
        $item = [pscustomobject]@{ Id = 'x'; Kind = 'folder'; Path = "$($r.LocalAppData)\Foo Editor" }
        $moved = @(Move-PcToQuarantine -Items @($item) -Program 'Foo Editor' -Roots $r)
        Assert-Equal 'moved' $moved[0].Result "moved: $($moved[0].Error)"
        $entry = @(Get-PcQuarantine)[0]
        $gone = @(Remove-PcQuarantine -Ids @($entry.Id))
        Assert-Equal 'removed' $gone[0].Result "removed: $($gone[0].Error)"
        Assert-True (-not (Test-PcPathPresent (Split-Path $entry.StoredPath -Parent))) 'stored copy deleted'
        Assert-True ([IO.File]::Exists("$script:PgLo\target\sentinel.bin")) 'junction target untouched after delete'
        Assert-Equal 0 @(Get-PcQuarantine).Count 'entry gone'
        Assert-Equal 'notFound' @(Remove-PcQuarantine -Ids @($entry.Id))[0].Result 'twice'
    }

    Test-Case 'programs: restore never overwrites, and a missing stored copy is reported' {
        $r = New-PgLeftoverTree
        $items = @(
            [pscustomobject]@{ Id = 'a'; Kind = 'folder'; Path = "$($r.RoamingAppData)\Acme\Foo Editor" }
            [pscustomobject]@{ Id = 'b'; Kind = 'shortcut'; Path = "$($r.StartMenuCommon)\Foo Editor.lnk" }
            [pscustomobject]@{ Id = 'c'; Kind = 'registry'; Path = "$($r.RegistryUser)\Foo Editor" })
        $moved = @(Move-PcToQuarantine -Items $items -Program 'Foo Editor' -Roots $r)
        Assert-Equal 'moved|moved|moved' (($moved | ForEach-Object Result) -join '|') ("moved: " + (($moved | ForEach-Object Error) -join ' / '))
        $q = @(Get-PcQuarantine)
        $folder = $q | Where-Object Kind -eq 'folder'
        $lnk = $q | Where-Object Kind -eq 'shortcut'
        $key = $q | Where-Object Kind -eq 'registry'
        # Something new with the same names
        New-PgFile "$($r.RoamingAppData)\Acme\Foo Editor\new.json" 1
        New-PgKey "$($r.RegistryUser)\Foo Editor" @{ New = 'yes' }
        Remove-Item -LiteralPath $lnk.StoredPath -Force
        Assert-True (@(Get-PcQuarantine) | Where-Object { $_.Id -eq $lnk.Id }).Missing 'the missing copy is flagged'
        $back = @(Restore-PcQuarantine -Ids @($folder.Id, $lnk.Id, $key.Id, '00000000-0000-0000-0000-000000000000'))
        Assert-Equal 'exists|missing|exists|failed' (($back | ForEach-Object Result) -join '|') 'results'
        Assert-True ([IO.File]::Exists("$($r.RoamingAppData)\Acme\Foo Editor\new.json") -and -not [IO.File]::Exists("$($r.RoamingAppData)\Acme\Foo Editor\settings.json")) 'the new folder is untouched'
        Assert-Equal 'yes' (Get-ItemProperty -LiteralPath "$($r.RegistryUser)\Foo Editor").New 'the new key is untouched'
        Assert-True (Test-PcPathPresent $folder.StoredPath) 'the stored copy stays'
        $gone = @(Remove-PcQuarantine -Ids @($folder.Id, $lnk.Id, $key.Id))
        Assert-Equal 'removed|removed|removed' (($gone | ForEach-Object Result) -join '|') 'cleared'
    }

    Test-Case 'programs: a key deleted only in part keeps its full copy, nothing is written back by itself, and a restore completes it' {
        $r = New-PgLeftoverTree
        $script:PgPartialKey = "$($r.RegistryMachine)\Acme\Foo Editor"
        # Deleting stops after one subkey (in use, or a key appeared meanwhile)
        function script:Remove-PcRegistryTree($Parts) { Remove-Item -LiteralPath "$script:PgPartialKey\Sub" -Recurse -Force; $false }
        try {
            $res = @(Move-PcToQuarantine -Items @([pscustomobject]@{ Id = 'k'; Kind = 'registry'; Path = $script:PgPartialKey }) -Program 'Foo Editor' -Roots $r)
            Assert-True ($res[0].Result -eq 'partial' -and $res[0].EntryId) "partial: $($res[0].Result) $($res[0].Error)"
        } finally { Set-Item -LiteralPath 'function:script:Remove-PcRegistryTree' $script:PgSaved['Remove-PcRegistryTree'] }
        Assert-True ((Test-Path -LiteralPath $script:PgPartialKey) -and -not (Test-Path -LiteralPath "$script:PgPartialKey\Sub")) 'what was deleted stays deleted: nothing written back by itself'
        $entry = @(Get-PcQuarantine) | Where-Object Id -eq $res[0].EntryId
        Assert-True ($entry.Partial -and $entry.StoredPath -like '*\key.pcreg') 'recorded as partial, with its saved copy'
        $back = @(Restore-PcQuarantine -Ids @($entry.Id))
        Assert-Equal 'restored' $back[0].Result "restored: $($back[0].Error)"
        Assert-Equal 'yes|3' ('{0}|{1}' -f (Get-ItemProperty -LiteralPath "$script:PgPartialKey\Sub").Inner, (Get-ItemProperty -LiteralPath $script:PgPartialKey).Count) 'completed'
        Assert-Equal 0 @(Get-PcQuarantine).Count 'entry cleared'
    }

    Test-Case 'programs: a machine key that would come back writable by users is deleted again, its copy kept' {
        $r = New-PgLeftoverTree
        $key = "$($r.RegistryMachine)\Acme\Foo Editor"
        $moved = @(Move-PcToQuarantine -Items @([pscustomobject]@{ Id = 'k'; Kind = 'registry'; Path = $key }) -Program 'Foo Editor' -Roots $r)
        Assert-Equal 'moved' $moved[0].Result "moved: $($moved[0].Error)"
        # Written back, it takes its parent's permissions; here those let users write
        function script:Test-PcRegistryTreeTrusted([string]$Key) { $false }
        try {
            $back = @(Restore-PcQuarantine -Ids @($moved[0].EntryId))
            Assert-Equal "failed|$(Get-PcText 'programs.why.weakKey')" ('{0}|{1}' -f $back[0].Result, $back[0].Error) 'refused after writing'
        } finally { Set-Item -LiteralPath 'function:script:Test-PcRegistryTreeTrusted' { param([string]$Key) $Key -notlike '*Weak*' } }
        Assert-True (-not (Test-Path -LiteralPath $key)) 'deleted again'
        $entry = @(Get-PcQuarantine) | Where-Object Id -eq $moved[0].EntryId
        Assert-True ($entry -and -not $entry.Missing) 'the saved copy stays in quarantine'
        Assert-Equal 'restored' @(Restore-PcQuarantine -Ids @($entry.Id))[0].Result 'restored where the permissions are right'
    }

    Test-Case 'programs: a registry link planted on the way before a restore is refused, and nothing is written through it' {
        $r = New-PgLeftoverTree
        $moved = @(Move-PcToQuarantine -Items @([pscustomobject]@{ Id = 'k'; Kind = 'registry'; Path = "$($r.RegistryUser)\Foo Editor" }) -Program 'Foo Editor' -Roots $r)
        Assert-Equal 'moved' $moved[0].Result "moved: $($moved[0].Error)"
        # The user swaps the parent key for a link to another key (in a real attack, one in HKLM)
        $target = "$testKey\linktarget"
        New-Item -Path $target -Force | Out-Null
        Remove-Item -LiteralPath $r.RegistryUser -Recurse -Force
        $linkSub = $r.RegistryUser.Substring('HKCU:\'.Length)
        $rc = [PitCrewTest.ProgramsFixtures]::CreateLink($linkSub, "\REGISTRY\USER\$(Get-PcCurrentUserSid)\$($target.Substring('HKCU:\'.Length))")
        try {
            Assert-Equal 0 $rc 'link planted'
            $back = @(Restore-PcQuarantine -Ids @($moved[0].EntryId))
            Assert-True ($back[0].Result -eq 'failed' -and $back[0].Error -like '*link*') "refused: $($back[0].Result) $($back[0].Error)"
            Assert-True (-not (Test-Path -LiteralPath "$target\Foo Editor")) 'nothing written through the link'
        } finally { [void][PitCrewTest.ProgramsFixtures]::DeleteLink($linkSub) }
        New-Item -Path $r.RegistryUser -Force | Out-Null
        Assert-Equal 'restored' @(Restore-PcQuarantine -Ids @($moved[0].EntryId))[0].Result 'restored once the link is gone'
        Assert-Equal 'b' (Get-ItemProperty -LiteralPath "$($r.RegistryUser)\Foo Editor").A 'value back'

        # Under HKLM, the key it goes back into must be one only administrators can change: a key
        # the test user owns is refused, before anything is written
        $file = Join-Path $testData 'ancestor.pcreg'
        $parts = ConvertTo-PcRegistryParts "$($r.RegistryUser)\Foo Editor"
        Assert-Equal '' ([PitCrew.SafeRegistry]::Save($parts.Hive, $parts.Sub, $file)) 'saved'
        $target = ConvertTo-PcRegistryParts "$($r.RegistryUser)\Elsewhere"
        $why = [PitCrew.SafeRegistry]::Restore($target.Hive, $target.Sub, $file, $true)
        Assert-True ($why -like '*changed by users*' -and -not (Test-Path -LiteralPath "$($r.RegistryUser)\Elsewhere")) "refused: $why"
        Remove-Item -LiteralPath $file -Force
    }

    Test-Case 'programs: per-user items go back only to their own account' {
        $r = New-PgLeftoverTree
        $items = @(
            [pscustomobject]@{ Id = 'u'; Kind = 'folder'; Path = "$($r.LocalAppData)\Foo Editor" }
            [pscustomobject]@{ Id = 'm'; Kind = 'folder'; Path = "$($r.ProgramFiles)\Acme\Foo Editor" })
        $moved = @(Move-PcToQuarantine -Items $items -Program 'Foo Editor' -Roots $r)
        Assert-Equal 'moved|moved' (($moved | ForEach-Object Result) -join '|') 'moved'
        $q = @(Get-PcQuarantine)
        $user = $q | Where-Object { $_.OriginalPath -like '*LocalAppData*' }
        $machine = $q | Where-Object { $_.OriginalPath -like '*ProgramFiles*' }
        Assert-Equal "$(Get-PcCurrentUserSid)|" ('{0}|{1}' -f $user.Sid, $machine.Sid) 'the account is recorded for per-user items only'
        $script:PgMismatch = $true
        try {
            Assert-Equal 'otherUser|restored' ((@(Restore-PcQuarantine -Ids @($user.Id, $machine.Id)) | ForEach-Object Result) -join '|') 'PitCrew running as another account'
        } finally { $script:PgMismatch = $false }
        # A record of another account
        $file = Get-PcQuarantineFile
        $raw = Read-PcJson $file
        foreach ($e in @($raw.entries)) { $e.sid = 'S-1-5-21-1-2-3-1001' }
        Write-PcJson $file $raw
        Assert-Equal 'otherUser' @(Restore-PcQuarantine -Ids @($user.Id))[0].Result 'another account''s item'
        foreach ($e in @($raw.entries)) { $e.sid = Get-PcCurrentUserSid }
        Write-PcJson $file $raw
        Assert-Equal 'restored' @(Restore-PcQuarantine -Ids @($user.Id))[0].Result 'its own account'
    }

    Test-Case 'programs: deleting an entry for good never reaches another entry through a link' {
        $r = New-PgLeftoverTree
        $items = @(
            [pscustomobject]@{ Id = 'a'; Kind = 'folder'; Path = "$($r.LocalAppData)\Foo Editor" }
            [pscustomobject]@{ Id = 'b'; Kind = 'folder'; Path = "$($r.RoamingAppData)\Acme\Foo Editor" })
        $moved = @(Move-PcToQuarantine -Items $items -Program 'Foo Editor' -Roots $r)
        $a = @(Get-PcQuarantine) | Where-Object Id -eq $moved[0].EntryId
        $b = @(Get-PcQuarantine) | Where-Object Id -eq $moved[1].EntryId
        # A per-user folder keeps its user's permissions in quarantine: its user swaps a folder in it
        # for a junction into the other entry
        New-PgJunction (Join-Path $a.StoredPath 'swapped') $b.StoredPath
        $aRoot = [PitCrew.SafeDelete]::FinalPath((Split-Path $a.StoredPath -Parent))
        Assert-Equal $false ([PitCrew.SafeMove]::Delete((Join-Path $a.StoredPath 'swapped\settings.json'), $aRoot)) 'a file reached through it is outside the entry'
        Assert-Equal 'removed' @(Remove-PcQuarantine -Ids @($a.Id))[0].Result 'deleted'
        Assert-True ([IO.File]::Exists((Join-Path $b.StoredPath 'settings.json'))) 'the other entry is untouched'
        Assert-Equal 'removed' @(Remove-PcQuarantine -Ids @($b.Id))[0].Result 'the other one deleted too'
    }

    Test-Case 'programs: a restore recreates missing parent folders one level at a time, never through a junction' {
        $r = New-PgLeftoverTree
        New-PgFile "$($r.ProgramFiles)\Acme\Tools\Foo\f.txt" 5
        $moved = @(Move-PcToQuarantine -Items @([pscustomobject]@{ Id = 'f'; Kind = 'folder'; Path = "$($r.ProgramFiles)\Acme\Tools\Foo" }) -Program 'Foo' -Roots $r)
        Assert-Equal 'moved' $moved[0].Result "moved: $($moved[0].Error)"
        Remove-Item -LiteralPath "$($r.ProgramFiles)\Acme" -Recurse -Force
        New-PgFile "$script:PgLo\target3\keep.txt" 1
        New-PgJunction "$($r.ProgramFiles)\Acme" "$script:PgLo\target3"
        try {
            $back = @(Restore-PcQuarantine -Ids @($moved[0].EntryId))
            Assert-Equal 'failed' $back[0].Result "refused: $($back[0].Error)"
            Assert-True (-not (Test-PcPathPresent "$script:PgLo\target3\Tools")) 'nothing created through the junction'
        } finally { $null = & cmd.exe /c rmdir "$($r.ProgramFiles)\Acme" }
        Assert-Equal 'restored' @(Restore-PcQuarantine -Ids @($moved[0].EntryId))[0].Result 'restored once the junction is gone'
        Assert-True ([IO.File]::Exists("$($r.ProgramFiles)\Acme\Tools\Foo\f.txt")) 'two levels recreated'
    }

    Test-Case 'programs: folders deeper than 260 (and 1024) characters are measured, moved and deleted' {
        $r = New-PgLeftoverTree
        $deep = "$($r.LocalAppData)\Deep Editor"
        try {
            $file = [PitCrewTest.ProgramsFixtures]::MakeDeep($deep, 32, ('d' * 30), 777)
            Assert-True ($file.Length -gt 1024) "deeper than 1024 characters ($($file.Length))"
            $found = @(Find-PcLeftovers -Snapshot (New-PgSnapshot -Name 'Deep Editor' -Publisher 'Nobody') -Roots $r) | Where-Object Path -eq $deep
            Assert-Equal ([int64]777) $found.Bytes 'measured at any depth'
            $moved = @(Move-PcToQuarantine -Items @($found) -Program 'Deep Editor' -Roots $r)
            Assert-Equal 'moved' $moved[0].Result "moved: $($moved[0].Error)"
            $entry = @(Get-PcQuarantine) | Where-Object Id -eq $moved[0].EntryId
            Assert-Equal 'removed' @(Remove-PcQuarantine -Ids @($entry.Id))[0].Result 'deleted, not "in use"'
            Assert-True (-not (Test-PcPathPresent (Split-Path $entry.StoredPath -Parent))) 'nothing left'
        } finally {
            Remove-PgDeep $deep
            foreach ($d in @(Get-ChildItem -LiteralPath (Join-Path $testData 'quarantine') -Directory -ErrorAction SilentlyContinue)) { Remove-PgDeep $d.FullName }
        }
    }

    Test-Case 'programs: command lines, scheduled task files and COM servers name the folders that stay claimed' {
        $pf = [Environment]::GetFolderPath('ProgramFiles')
        $pd = [Environment]::GetFolderPath('CommonApplicationData')
        $win = [Environment]::GetFolderPath('Windows')
        $got = @(Get-PcCommandFolders @(
            "$pf\Acme Tools\upd.exe /run"
            '"%ProgramData%\Acme\Acme Updater\upd.exe" -s'
            "$win\System32\WindowsPowerShell\v1.0\powershell.exe -File C:\Tools\Job\run.ps1"
            '\??\C:\Drivers\Acme\acme.sys'
            'system32\drivers\acme2.sys'
            '%LOCALAPPDATA%\Nothing\x.exe'))
        foreach ($want in "$pf\Acme Tools", "$pd\Acme\Acme Updater", 'C:\Tools\Job', 'C:\Drivers\Acme', "$win\system32\drivers") {
            Assert-True (@($got | Where-Object { Test-PcPathSame $_ $want }).Count -eq 1) "claimed once: $want (got $($got -join '; '))"
        }
        Assert-True (-not ($got -like '*Nothing*')) 'a per-user variable is not guessed'

        # A scheduled task file: its command (one path, spaces and all) and the paths in its arguments
        $tasks = Join-Path $testData 'tasks\Acme'
        [void][IO.Directory]::CreateDirectory($tasks)
        $xml = '<?xml version="1.0" encoding="UTF-16"?><Task><Actions><Exec><Command>C:\ProgramData\Acme\Acme Updater\upd.exe</Command>' +
            '<Arguments>--config &quot;C:\ProgramData\Acme\cfg\a.ini&quot;</Arguments></Exec></Actions></Task>'
        [IO.File]::WriteAllText((Join-Path $tasks 'Update'), $xml, [Text.Encoding]::Unicode)
        $fields = @([PitCrew.ProgramClaims]::TaskCommands((Join-Path $testData 'tasks')))
        Assert-Equal '"C:\ProgramData\Acme\Acme Updater\upd.exe"|--config "C:\ProgramData\Acme\cfg\a.ini"' ($fields -join '|') 'task fields'
        $folders = @(Get-PcCommandFolders $fields)
        Assert-Equal 'C:\ProgramData\Acme\Acme Updater|C:\ProgramData\Acme\cfg' ($folders -join '|') 'task folders'

        # COM servers, both kinds
        $clsid = "$testKey\com\CLSID"
        New-PgKey "$clsid\{11111111-2222-3333-4444-555555555555}\LocalServer32" @{ '(default)' = "`"$pf\Acme\srv.exe`" /automation" }
        New-PgKey "$clsid\{66666666-2222-3333-4444-555555555555}\InprocServer32" @{ '(default)' = "$pf\Acme Shell\ext.dll" }
        $servers = @([PitCrew.ProgramClaims]::ComServers('HKCU', $clsid.Substring('HKCU:\'.Length)))
        Assert-Equal "`"$pf\Acme\srv.exe`" /automation|$pf\Acme Shell\ext.dll" (($servers | Sort-Object) -join '|') 'COM servers'
    }

    Test-Case 'programs: right before moving, what a service, task or running program uses is refused again' {
        $r = New-PgLeftoverTree
        $script:PgOtherVolume = ''
        $item = [pscustomobject]@{ Id = 'p'; Kind = 'folder'; Path = "$($r.ProgramFiles)\Acme\Foo Editor" }
        try {
            # A task created after the search
            $script:PgSystemClaims = @("$($r.ProgramFiles)\Acme\Foo Editor")
            $res = @(Move-PcToQuarantine -Items @($item) -Program 'Foo Editor' -Roots $r)
            Assert-True ($res[0].Result -eq 'failed' -and $res[0].Error -like 'Still used*') "claimed: $($res[0].Error)"
            $script:PgSystemClaims = @()
            # Started after the search
            $script:PgRunning = @("$($r.ProgramFiles)\Acme\Foo Editor\foo.exe")
            $res = @(Move-PcToQuarantine -Items @($item) -Program 'Foo Editor' -Roots $r)
            Assert-Equal "failed|$(Get-PcText 'programs.why.inUse')" ('{0}|{1}' -f $res[0].Result, $res[0].Error) 'running'
            Assert-True ([IO.File]::Exists("$($r.ProgramFiles)\Acme\Foo Editor\foo.exe")) 'still there'
        } finally { $script:PgSystemClaims = @(); $script:PgRunning = @() }
        $res = @(Move-PcToQuarantine -Items @($item) -Program 'Foo Editor' -Roots $r)
        Assert-Equal 'moved' $res[0].Result 'moved once nothing uses it'
        Assert-Equal 'removed' @(Remove-PcQuarantine -Ids @($res[0].EntryId))[0].Result 'cleared'
    }

    Test-Case 'programs: a machine folder moved out of a folder users can write to leaves an admin-only tombstone, removed again on restore' {
        $r = New-PgLeftoverTree
        $script:PgOtherVolume = ''; $script:PgRunning = @()
        $pdItem = [pscustomobject]@{ Id = 'd'; Kind = 'folder'; Path = "$($r.ProgramData)\Foo Editor" }
        $pfItem = [pscustomobject]@{ Id = 'f'; Kind = 'folder'; Path = "$($r.ProgramFiles)\Acme\Foo Editor" }
        $moved = @(Move-PcToQuarantine -Items @($pdItem, $pfItem) -Program 'Foo Editor' -Roots $r)
        Assert-Equal 'moved|moved' (($moved | ForEach-Object Result) -join '|') ("moved: " + (($moved | ForEach-Object Error) -join ' / '))
        $q = @(Get-PcQuarantine)
        $pd = $q | Where-Object Id -eq $moved[0].EntryId
        $pf = $q | Where-Object Id -eq $moved[1].EntryId
        Assert-Equal 'True|False' ('{0}|{1}' -f $pd.Tombstone, $pf.Tombstone) 'only where users can write the parent'
        Assert-True ([IO.Directory]::Exists($pdItem.Path) -and @(Get-ChildItem -LiteralPath $pdItem.Path -Force).Count -eq 0) 'an empty folder holds the path'
        Assert-True (-not (Test-PcPathPresent $pfItem.Path)) 'nothing left in Program Files'
        $acl = Get-Acl -LiteralPath $pdItem.Path
        $users = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq 'S-1-5-32-545' })
        Assert-True ($acl.AreAccessRulesProtected -and $users.Count -eq 1 -and -not ([int]$users[0].FileSystemRights -band (2 + 4 + 64 + 65536 + 262144 + 524288))) "admin only, Users may read: $($acl.Sddl)"
        $again = Get-PgRel @(Find-PcLeftovers -Snapshot (New-PgSnapshot -Location '') -Roots $r)
        Assert-True (-not ($again -like 'folder:ProgramData\Foo Editor:*')) "the tombstone is not offered as a leftover: $($again -join ', ')"
        # The real rule: only administrators can create anything in Program Files and Windows;
        # ProgramData and a folder the test user made are open
        $realParent = $script:PgSaved['Test-PcParentTrusted']
        Assert-Equal 'True|True|True|False|False' (@('ProgramFiles', 'ProgramFilesX86', 'Windows', 'CommonApplicationData' | ForEach-Object { & $realParent ([Environment]::GetFolderPath($_)) }) + (& $realParent $script:PgLo) -join '|') 'real parent rule'
        $back = @(Restore-PcQuarantine -Ids @($pd.Id, $pf.Id))
        Assert-Equal 'restored|restored' (($back | ForEach-Object Result) -join '|') ("restored: " + (($back | ForEach-Object Error) -join ' / '))
        Assert-True ([IO.File]::Exists("$($pdItem.Path)\x.dat")) 'the folder is back in place of the tombstone'

        # A tombstone that is no longer just PitCrew's (something was put in it) is never removed
        $moved = @(Move-PcToQuarantine -Items @($pdItem) -Program 'Foo Editor' -Roots $r)
        New-PgFile "$($pdItem.Path)\planted.exe" 1
        Assert-Equal 'exists' @(Restore-PcQuarantine -Ids @($moved[0].EntryId))[0].Result 'not over something else'
        Assert-True ([IO.File]::Exists("$($pdItem.Path)\planted.exe")) 'left alone'
        Remove-Item -LiteralPath "$($pdItem.Path)\planted.exe" -Force
        Assert-Equal 'restored' @(Restore-PcQuarantine -Ids @($moved[0].EntryId))[0].Result 'restored once it is empty again'

        # The real tombstone is created by handle with its own permissions
        $tomb = "$($r.ProgramData)\Real Tomb"
        Assert-Equal '' (New-PcTombstone $tomb) 'created'
        Assert-True ((Get-Acl -LiteralPath $tomb).AreAccessRulesProtected) 'protected'
        Assert-True (Remove-PcTombstone $tomb) 'removed while still ours'
    }

    Test-Case 'programs: quarantine entries are closed to other accounts, older ones are closed when read, and keys keep their permissions' {
        $r = New-PgLeftoverTree
        $script:PgOtherVolume = ''; $script:PgRunning = @()
        $key = "$($r.RegistryUser)\Foo Editor"
        # A key only its owner and SYSTEM can read
        $handle = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($key.Substring('HKCU:\'.Length),
            [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, [Security.AccessControl.RegistryRights]'ChangePermissions, ReadKey')
        try {
            # Only the DACL section: a fresh RegistrySecurity would also try to write owner and group
            $rs = $handle.GetAccessControl('Access')
            $rs.SetSecurityDescriptorSddlForm("D:P(A;CI;KA;;;$(Get-PcCurrentUserSid))(A;CI;KA;;;SY)", 'Access')
            $handle.SetAccessControl($rs)
        } finally { $handle.Close() }
        $before = (Get-Item -LiteralPath $key).GetAccessControl().Sddl
        Assert-True ($before -match 'D:P') "set up: $before"
        # The real data folder lets Users read what is inside; the test folder gets the same
        $quarantine = Get-PcDataPath 'quarantine'
        $qacl = Get-Acl -LiteralPath $quarantine
        $qacl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'),
            'ReadAndExecute', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
        Set-Acl -LiteralPath $quarantine -AclObject $qacl
        # The folder sits under a parent whose DACL has no auto-inherited mark, as everything under
        # the GitHub runner's profile does: Get-Acl's view of it then depends on its parent
        $noMark = New-Object Security.AccessControl.RawSecurityDescriptor "D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FA;;;$(Get-PcCurrentUserSid))"
        $noMarkBytes = New-Object byte[] $noMark.BinaryLength
        $noMark.GetBinaryForm($noMarkBytes, 0)
        Assert-Equal '' ([PitCrew.SafeMove]::CreateChildFolder($r.LocalAppData, 'Legacy', $noMarkBytes)) 'parent without the mark'
        New-PgFile "$($r.LocalAppData)\Legacy\Foo Editor\cache.bin" 10
        $items = @(
            [pscustomobject]@{ Id = 'k'; Kind = 'registry'; Path = $key }
            [pscustomobject]@{ Id = 'f'; Kind = 'folder'; Path = "$($r.LocalAppData)\Legacy\Foo Editor" })
        $moved = @(Move-PcToQuarantine -Items $items -Program 'Foo Editor' -Roots $r)
        Assert-Equal 'moved|moved' (($moved | ForEach-Object Result) -join '|') ("moved: " + (($moved | ForEach-Object Error) -join ' / '))
        $q = @(Get-PcQuarantine)
        $broad = @('S-1-5-32-545', 'S-1-1-0', 'S-1-5-11', 'S-1-5-4')
        foreach ($e in $q) {
            foreach ($p in @((Split-Path $e.StoredPath -Parent)) + @($q | Where-Object Kind -eq 'registry' | ForEach-Object StoredPath)) {
                $acl = Get-Acl -LiteralPath $p
                $open = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { $broad -contains $_.IdentityReference.Value })
                Assert-True ($open.Count -eq 0) "closed to other accounts: $p"
            }
        }
        $keyEntry = $q | Where-Object Id -eq $moved[0].EntryId
        $folderEntry = $q | Where-Object Id -eq $moved[1].EntryId
        Assert-Equal 'restored' @(Restore-PcQuarantine -Ids @($keyEntry.Id))[0].Result 'key restored'
        # Same owner, group, protection and entries; only the auto-inherited mark (AI), which grants nothing, isn't kept
        Assert-Equal ($before -replace '(D:P?)AI', '$1') ((Get-Item -LiteralPath $key).GetAccessControl().Sddl -replace '(D:P?)AI', '$1') 'the key came back with its own owner and permissions'

        # An entry folder from before entries were closed: closed when the quarantine is read, and
        # what is inside keeps its own permissions. Compared as stored, not through Get-Acl, whose
        # view of a folder without the auto-inherited mark changes with its parent (RawSddl).
        $dir = Split-Path $folderEntry.StoredPath -Parent
        $inside = [PitCrewTest.ProgramsFixtures]::RawSddl($folderEntry.StoredPath)
        $open = New-Object Security.AccessControl.RawSecurityDescriptor "D:(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)(A;OICI;FA;;;$(Get-PcCurrentUserSid))"
        $bytes = New-Object byte[] $open.BinaryLength
        $open.GetBinaryForm($bytes, 0)
        Assert-Equal '' ([PitCrew.SafeMove]::SetFolderSecurity($dir, $bytes)) 'opened, as older versions left it'
        Assert-Equal $inside ([PitCrewTest.ProgramsFixtures]::RawSddl($folderEntry.StoredPath)) 'opening the entry folder leaves the moved folder alone'
        [void](Get-PcQuarantine)
        $acl = Get-Acl -LiteralPath $dir
        Assert-True ($acl.AreAccessRulesProtected -and -not ($acl.Sddl -match ';BU\)')) "closed again: $($acl.Sddl)"
        Assert-Equal $inside ([PitCrewTest.ProgramsFixtures]::RawSddl($folderEntry.StoredPath)) 'the moved folder keeps its permissions'
        Assert-Equal 'restored' @(Restore-PcQuarantine -Ids @($folderEntry.Id))[0].Result 'folder restored'
    }

    Test-Case 'programs: older saved keys still restore, and a key whose name a file can''t keep is not moved' {
        $r = New-PgLeftoverTree
        # A version 1 file: no permissions kept
        $id = [guid]::NewGuid().ToString()
        $qdir = Join-Path $testData 'quarantine'
        $entryDir = New-PcEntryFolder (Get-PcDataPath 'quarantine') $id
        $file = Join-Path $entryDir 'key.pcreg'
        $stream = [IO.File]::Create($file)
        $w = New-Object IO.BinaryWriter($stream, [Text.Encoding]::UTF8)
        try {
            $w.Write('PitCrew registry 1')
            $w.Write([int]1); $w.Write('A'); $w.Write([uint32]1)
            $data = [Text.Encoding]::Unicode.GetBytes("b`0"); $w.Write([int]$data.Length); $w.Write($data)
            $w.Write([int]0)
        } finally { $w.Dispose() }
        $original = "$($r.RegistryUser)\Old Tool"
        Write-PcJson (Get-PcQuarantineFile) ([pscustomobject]@{ version = 1; entries = @([ordered]@{ id = $id; program = 'Old Tool'; kind = 'registry'
            originalPath = $original; storedPath = $file; bytes = $null; date = (Get-Date).ToString('o'); sid = (Get-PcCurrentUserSid) }) })
        Assert-Equal 'restored' @(Restore-PcQuarantine -Ids @($id))[0].Result 'version 1 restored'
        Assert-Equal 'b' (Get-ItemProperty -LiteralPath $original).A 'its value'

        # Half of a surrogate pair in a key name would come back as another name
        $odd = "$($r.RegistryUser)\Odd Tool"
        New-PgKey $odd @{ A = 'b' }
        [void][Microsoft.Win32.Registry]::CurrentUser.CreateSubKey(($odd.Substring('HKCU:\'.Length) + "\bad$([char]0xD800)x"))
        $res = @(Move-PcToQuarantine -Items @([pscustomobject]@{ Id = 'o'; Kind = 'registry'; Path = $odd }) -Program 'Odd Tool' -Roots $r)
        Assert-True ($res[0].Result -eq 'failed' -and $res[0].Error -like '*exactly*') "refused: $($res[0].Error)"
        Assert-Equal 'b' (Get-ItemProperty -LiteralPath $odd).A 'untouched'
        Assert-Equal 0 @(Get-PcQuarantine).Count 'nothing recorded'
    }

    Test-Case 'programs: a machine key that stops halfway on restore is checked too, and a missing machine parent is never recreated under a folder users can write to' {
        $r = New-PgLeftoverTree
        $script:PgOtherVolume = ''; $script:PgRunning = @()
        $key = "$($r.RegistryMachine)\Acme\Foo Editor"
        $moved = @(Move-PcToQuarantine -Items @([pscustomobject]@{ Id = 'k'; Kind = 'registry'; Path = $key }) -Program 'Foo Editor' -Roots $r)
        $script:PgHalfKey = $key
        function script:Restore-PcRegistryTree($Parts, [string]$File) { New-Item -Path $script:PgHalfKey -Force | Out-Null; throw 'fake: stopped halfway' }
        function script:Test-PcRegistryTreeTrusted([string]$Key) { $false }
        try {
            $back = @(Restore-PcQuarantine -Ids @($moved[0].EntryId))
            Assert-True ($back[0].Result -eq 'failed' -and $back[0].Error -like '*stopped halfway*') "failed: $($back[0].Error)"
            Assert-True (-not (Test-Path -LiteralPath $key)) 'the half-written key users could change is deleted again'
        } finally {
            Set-Item -LiteralPath 'function:script:Restore-PcRegistryTree' $script:PgSaved['Restore-PcRegistryTree']
            Set-Item -LiteralPath 'function:script:Test-PcRegistryTreeTrusted' { param([string]$Key) $Key -notlike '*Weak*' }
        }
        Assert-True (@(Get-PcQuarantine) | Where-Object Id -eq $moved[0].EntryId).Partial 'marked so the next try completes it'
        Assert-Equal 'restored' @(Restore-PcQuarantine -Ids @($moved[0].EntryId))[0].Result 'restored on the next try'

        # A machine folder whose parent chain is gone, under a folder users can write to
        New-PgFile "$($r.ProgramData)\Acme2\Tool\Foo\f.txt" 1
        $moved = @(Move-PcToQuarantine -Items @([pscustomobject]@{ Id = 'f'; Kind = 'folder'; Path = "$($r.ProgramData)\Acme2\Tool\Foo" }) -Program 'Foo' -Roots $r)
        Assert-Equal 'moved' $moved[0].Result "moved: $($moved[0].Error)"
        Remove-Item -LiteralPath "$($r.ProgramData)\Acme2" -Recurse -Force
        $back = @(Restore-PcQuarantine -Ids @($moved[0].EntryId))
        Assert-True ($back[0].Result -eq 'failed' -and $back[0].Error -like '*other users*') "refused: $($back[0].Error)"
        Assert-True (-not (Test-PcPathPresent "$($r.ProgramData)\Acme2")) 'nothing created'
    }

    Test-Case 'programs: the sandbox guard refuses anything outside the test folder and key, and a gone item is skipped' {
        $r = New-PgLeftoverTree
        $script:PgOtherVolume = ''
        $outside = @(
            [pscustomobject]@{ Id = '1'; Kind = 'folder'; Path = (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PitCrewNoSuchFolder') }
            [pscustomobject]@{ Id = '2'; Kind = 'folder'; Path = (Join-Path $env:TEMP 'PitCrewNoSuchFolder') }
            [pscustomobject]@{ Id = '3'; Kind = 'registry'; Path = 'HKCU:\Software\PitCrewNoSuchKey' }
            [pscustomobject]@{ Id = '4'; Kind = 'folder'; Path = "$($r.LocalAppData)\..\..\..\PitCrewNoSuchFolder" }
            [pscustomobject]@{ Id = '5'; Kind = 'folder'; Path = $r.LocalAppData }
            [pscustomobject]@{ Id = '6'; Kind = 'folder'; Path = "$($r.LocalLow)\Foo Editor" })
        $res = @(Move-PcToQuarantine -Items $outside -Program 'X' -Roots $r)
        Assert-Equal 'failed|failed|failed|failed|failed|failed' (($res | ForEach-Object Result) -join '|') 'all refused'
        Assert-True (@($res[0..2] | Where-Object { $_.Error -notlike 'Refusing*' }).Count -eq 0) "refused by the guard: $(($res | ForEach-Object Error) -join ' / ')"
        Assert-True ([IO.Directory]::Exists($r.LocalAppData) -and [IO.Directory]::Exists("$($r.LocalLow)\Foo Editor")) 'a root and a junction stay'
        Assert-True ([IO.File]::Exists("$script:PgLo\target2\other.bin")) 'the junction target stays'
        $gone = [pscustomobject]@{ Id = '7'; Kind = 'folder'; Path = "$($r.LocalAppData)\Nothing Here" }
        Assert-Equal 'skipped' @(Move-PcToQuarantine -Items @($gone) -Program 'X' -Roots $r)[0].Result 'already gone'
        # Another volume: refused before anything moves
        $script:PgOtherVolume = $r.ProgramData
        try {
            $res = @(Move-PcToQuarantine -Items @([pscustomobject]@{ Id = '8'; Kind = 'folder'; Path = "$($r.ProgramData)\Foo Editor" }) -Program 'X' -Roots $r)
            Assert-Equal "failed|$(Get-PcText 'programs.why.otherDrive')" ('{0}|{1}' -f $res[0].Result, $res[0].Error) 'other volume'
            Assert-True ([IO.Directory]::Exists("$($r.ProgramData)\Foo Editor")) 'still there'
        } finally { $script:PgOtherVolume = '' }

        # A tampered record pointing outside: restore refuses and touches nothing
        $id = [guid]::NewGuid().ToString()
        $qdir = Join-Path $testData 'quarantine'
        New-PgFile (Join-Path $qdir "$id\Thing\t.txt") 1
        $file = Get-PcQuarantineFile
        Write-PcJson $file ([pscustomobject]@{ version = 1; entries = @([ordered]@{ id = $id; program = 'X'; kind = 'folder'
            originalPath = (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'Thing'); storedPath = (Join-Path $qdir "$id\Thing"); bytes = 1; date = (Get-Date).ToString('o') }) })
        $back = @(Restore-PcQuarantine -Ids @($id))
        Assert-True ($back[0].Result -eq 'failed' -and $back[0].Error -like 'Refusing*') "restore refused: $($back[0].Error)"
        Assert-True ([IO.File]::Exists((Join-Path $qdir "$id\Thing\t.txt"))) 'the stored copy stays'
        # A record whose stored path is not where PitCrew puts it is ignored altogether
        Write-PcJson $file ([pscustomobject]@{ version = 1; entries = @([ordered]@{ id = $id; program = 'X'; kind = 'folder'
            originalPath = "$($r.LocalAppData)\Thing"; storedPath = "$($r.LocalAppData)\Elsewhere"; bytes = 1; date = (Get-Date).ToString('o') }) })
        Assert-Equal 0 @(Get-PcQuarantine).Count 'a stored path outside the quarantine folder is ignored'
        Remove-Item -LiteralPath (Join-Path $qdir $id) -Recurse -Force
        Remove-Item -LiteralPath $file -Force
    }

    Test-Case 'programs: outside tests, the guards allow only the leftover places and SOFTWARE subkeys' {
        # The checks behind both guards, given the places used outside tests; text only, nothing is
        # read or changed (the guards themselves stay locked to the test folder and key here)
        $refused = @()
        $pf = [Environment]::GetFolderPath('ProgramFiles')
        $paths = [ordered]@{
            "$pf\Acme\Foo" = $true; "$([Environment]::GetFolderPath('LocalApplicationData'))\Foo" = $true; "$(Get-PcQuarantineFolder)\x" = $true
            $pf = $false; "$([Environment]::GetFolderPath('Windows'))\System32\x" = $false; "$([Environment]::GetFolderPath('UserProfile'))\Documents" = $false
            'D:\Games\Foo' = $false; "$pf\Acme\..\..\Windows" = $false
        }
        $keys = [ordered]@{
            'HKLM:\SOFTWARE\Acme\Foo' = $true; 'HKLM:\SOFTWARE\WOW6432Node\Acme\Foo' = $true; 'HKCU:\Software\Acme' = $true
            'HKLM:\SOFTWARE' = $false; 'HKLM:\SOFTWARE\WOW6432Node' = $false; 'HKLM:\SOFTWARE\Microsoft\Windows' = $false; 'HKLM:\SYSTEM\CurrentControlSet' = $false
            'HKCU:\Software\Classes\x' = $false; 'HKCU:\Software\PitCrew' = $false; 'HKLM:\SOFTWARE\WOW6432Node\Policies\x' = $false; 'HKCU:\Software\A\\B' = $false
        }
        $places = @(Get-PcProgramsPlaces)
        foreach ($p in $paths.Keys) { $ok = Test-PcProgramsPlace $p $places; if ($ok -ne $paths[$p]) { $refused += "path $p -> $ok" } }
        foreach ($k in $keys.Keys) { $ok = Test-PcProgramsKeyPlace $k $script:PcProgramsKeyRoots -CheckNames; if ($ok -ne $keys[$k]) { $refused += "key $k -> $ok" } }
        Assert-True ($refused.Count -eq 0) "unexpected: $($refused -join '; ')"
        # And while tests run, the guards reach nothing of that
        foreach ($call in @({ Assert-PcProgramsPathAllowed "$pf\Acme\Foo" }, { Assert-PcProgramsKeyAllowed 'HKLM:\SOFTWARE\Acme\Foo' })) {
            $threw = $false
            try { & $call } catch { $threw = $_.Exception.Message -like 'Refusing*' }
            Assert-True $threw "refused in tests: $call"
        }
    }

    Test-Case 'programs: an unreadable quarantine.json is treated as empty and set aside before the next write' {
        $r = New-PgLeftoverTree
        $file = Get-PcQuarantineFile
        Set-Content -LiteralPath $file -Value 'not json' -Encoding UTF8
        Assert-Equal 0 @(Get-PcQuarantine).Count 'read as empty'
        $moved = @(Move-PcToQuarantine -Items @([pscustomobject]@{ Id = 'a'; Kind = 'shortcut'; Path = "$($r.StartMenuCommon)\Foo Editor.lnk" }) -Program 'Foo Editor' -Roots $r)
        Assert-Equal 'moved' $moved[0].Result "moved: $($moved[0].Error)"
        $aside = @(Get-ChildItem -LiteralPath (Split-Path $file -Parent) -Filter 'quarantine.json.unreadable-*')
        Assert-Equal 1 $aside.Count 'the old file kept aside'
        Assert-Equal 1 @(Get-PcQuarantine).Count 'the new file holds the new entry'
        [void](Remove-PcQuarantine -Ids @(@(Get-PcQuarantine)[0].Id))
        $aside | Remove-Item -Force
    }
} finally {
    foreach ($name in $script:PgSaved.Keys) { Set-Item -LiteralPath "function:script:$name" $script:PgSaved[$name] }
    Remove-Item Env:\PCTESTPROGRAMS -ErrorAction SilentlyContinue
    foreach ($folder in $script:PgLo, $script:PgBase, (Join-Path $testData 'quarantine'), (Join-Path $testData 'uninstall-temp'), (Join-Path $testData 'tasks')) {
        Remove-PgLinks $folder
        Remove-PgDeep $folder
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath (Get-PcQuarantineFile) -Force -ErrorAction SilentlyContinue
}
