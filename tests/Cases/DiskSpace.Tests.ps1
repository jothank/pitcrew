# Disk space page: the scanner runs on real folders made under $testData (known sizes, a junction
# loop, a folder the user can't list, an offline file), never on the user's own files.

function New-DiskTestFile([string]$Path, [int64]$Length) {
    # SetLength gives an exact size at once, without writing the bytes
    $fs = [IO.File]::Create($Path)
    try { $fs.SetLength($Length) } finally { $fs.Dispose() }
}

function New-DiskTestTree([string]$Root) {
    $t = [pscustomobject]@{
        Root     = $Root
        Junction = Join-Path $Root 'b\loop'
        Locked   = Join-Path $Root 'locked'
        Deny     = New-Object System.Security.AccessControl.FileSystemAccessRule(
            [Security.Principal.WindowsIdentity]::GetCurrent().User, 'ListDirectory', 'Deny')
    }
    try {
        foreach ($d in 'a\deep\deeper', 'b', 'cloud', 'locked', 'empty') { [void](New-Item -ItemType Directory -Force -Path (Join-Path $Root $d)) }
        New-DiskTestFile (Join-Path $Root 'a\big.mp4') 3MB
        New-DiskTestFile (Join-Path $Root 'a\notes.txt') 1000
        New-DiskTestFile (Join-Path $Root 'a\deep\deeper\photo.JPG') 200KB
        New-DiskTestFile (Join-Path $Root 'b\setup.exe') 500KB
        New-DiskTestFile (Join-Path $Root 'b\archive.zip') 100KB
        New-DiskTestFile (Join-Path $Root 'root.dat') 10
        # Offline: what OneDrive sets on a file kept only in the cloud
        $cloud = Join-Path $Root 'cloud\offline.iso'
        New-DiskTestFile $cloud 5MB
        [IO.File]::SetAttributes($cloud, [IO.FileAttributes]::Offline)
        # Never counted: the folder holding it can't be listed
        New-DiskTestFile (Join-Path $Root 'locked\secret.bin') 2MB
        # A junction back to the top, like "Application Data" inside a profile
        $null = & cmd.exe /c mklink /J $t.Junction $Root
        Assert-True (Test-Path -LiteralPath $t.Junction) 'junction created'
        $acl = Get-Acl -LiteralPath $t.Locked
        $acl.AddAccessRule($t.Deny)
        Set-Acl -LiteralPath $t.Locked -AclObject $acl
    } catch {
        Remove-DiskTestTree $t
        throw
    }
    return $t
}

function Remove-DiskTestTree($Tree) {
    # The junction first, with rmdir: a recursive delete in Windows PowerShell 5.1 can walk
    # through it into its target
    if ([IO.Directory]::Exists($Tree.Junction)) { $null = & cmd.exe /c rmdir $Tree.Junction }
    if (Test-Path -LiteralPath $Tree.Locked) {
        $acl = Get-Acl -LiteralPath $Tree.Locked
        [void]$acl.RemoveAccessRule($Tree.Deny)
        Set-Acl -LiteralPath $Tree.Locked -AclObject $acl
    }
    if ([IO.Directory]::Exists($Tree.Junction)) { throw "junction still there: $($Tree.Junction)" }
    Remove-Item -LiteralPath $Tree.Root -Recurse -Force -ErrorAction SilentlyContinue
}

# Sizes in the tree above, cloud and locked files left out
$script:DiskTestBytes = [int64](3MB + 1000 + 200KB + 500KB + 100KB + 10)

Test-Case 'disk: a folder tree is summed once, junctions are not followed, unreadable folders are counted' {
    $t = New-DiskTestTree (Join-Path $testData 'disk-tree')
    try {
        $r = Invoke-PcDiskScan -Path $t.Root
        Assert-Equal $false $r.Cancelled 'not cancelled'
        Assert-Equal $script:DiskTestBytes $r.Root.Bytes 'bytes: everything once, nothing through the junction, nothing from the locked folder'
        Assert-Equal 7 $r.Files 'files, the offline one included'
        Assert-Equal 7 $r.Folders 'folders: a, deep, deeper, b, cloud, locked, empty (the junction is not one)'
        Assert-Equal 1 $r.Denied 'one folder could not be listed'
        Assert-Equal ([int64]5MB) $r.CloudBytes 'cloud bytes kept apart'
        $root = $r.Root
        Assert-Equal $t.Root $root.Path 'root path'
        Assert-Equal 'disk-tree' $root.Name 'root name'
        Assert-Equal 'a|b|cloud|empty|locked' (($root.Children | ForEach-Object Name) -join '|') 'children largest first, ties by name'
        Assert-Equal '10|1' ('{0}|{1}' -f $root.OwnFilesBytes, $root.OwnFiles) 'files directly in the root'
        $a = $root.Children[0]
        Assert-Equal ([int64](3MB + 1000 + 200KB)) $a.Bytes 'a: own files and the deep ones'
        Assert-Equal '3|2' ('{0}|{1}' -f $a.Files, $a.Folders) 'a: files and folders inside'
        $deeper = $a.Children[0].Children[0]
        Assert-Equal (Join-Path $t.Root 'a\deep\deeper') $deeper.Path 'a path built from the parents'
        $b = $root.Children[1]
        Assert-Equal '614400|0|0' ('{0}|{1}|{2}' -f $b.Bytes, $b.Folders, @($b.Children).Count) 'b: the junction inside is left out'
        $cloud = $root.Children | Where-Object Name -eq 'cloud'
        Assert-Equal '0|5242880|1' ('{0}|{1}|{2}' -f $cloud.Bytes, $cloud.CloudBytes, $cloud.Files) 'an offline file takes no local space'
        $locked = $root.Children | Where-Object Name -eq 'locked'
        Assert-Equal 'True|0|0' ('{0}|{1}|{2}' -f $locked.Denied, $locked.Bytes, $locked.Files) 'the locked folder is marked and adds nothing'
        Assert-Equal 'big.mp4|setup.exe|photo.JPG|archive.zip|notes.txt|root.dat' (($r.TopFiles | ForEach-Object Name) -join '|') 'largest files first, the offline one left out'
        Assert-Equal (Join-Path $t.Root 'a\big.mp4') $r.TopFiles[0].Path 'top file path'
        $modified = $r.TopFiles[0].Modified
        Assert-True ($modified -is [datetime] -and $modified.Kind -eq 'Local' -and [Math]::Abs(((Get-Date) - $modified).TotalMinutes) -lt 10) "modified in local time: $modified"
        Assert-Equal 'video:3145728:1|program:512000:1|image:204800:1|archive:102400:1|document:1000:1|other:10:1' (
            ($r.Categories | ForEach-Object { '{0}:{1}:{2}' -f $_.Id, $_.Bytes, $_.Files }) -join '|') 'categories by extension, any case, empty ones left out'
        Assert-Equal 'big.mp4|setup.exe|photo.JPG' ((@((Invoke-PcDiskScan -Path ($t.Root + '\') -TopFiles 3).TopFiles) | ForEach-Object Name) -join '|') 'top N, trailing backslash accepted'
    } finally { Remove-DiskTestTree $t }
    Assert-True (-not (Test-Path -LiteralPath $t.Root)) 'test tree removed'
}

Test-Case 'disk: progress reaches the page, and cancel stops the scan' {
    $t = New-DiskTestTree (Join-Path $testData 'disk-progress')
    $every = [PitCrew.DiskScanner]::ProgressEveryFiles
    $minMs = [PitCrew.DiskScanner]::ProgressMinMs
    try {
        # Every file reports, so a small tree shows what a full drive would
        [PitCrew.DiskScanner]::ProgressEveryFiles = 1
        [PitCrew.DiskScanner]::ProgressMinMs = 0
        $sync = [hashtable]::Synchronized(@{})
        $r = Invoke-PcDiskScan -Path $t.Root -Sync $sync
        Assert-Equal ((Get-PcText 'disk.scanning') -f 7, (Format-PcBytes $script:DiskTestBytes)) $sync.Status 'status text after the last file'
        Assert-True (-not $sync.ContainsKey('Percent')) 'no percent for a folder (no total to compare with)'
        $sync = @{}
        [void][PitCrew.DiskScanner]::Scan($t.Root, $sync, '{0}|{1}', 2 * $script:DiskTestBytes, 5)
        Assert-Equal 50 $sync.Percent 'percent of the expected bytes'
        Assert-True ($sync.Percent -is [int]) 'percent is an int'
        [void][PitCrew.DiskScanner]::Scan($t.Root, $sync, 'broken {5}', 1, 5)
        Assert-Equal 99 $sync.Percent 'never 100 before the end'
        Assert-Equal '7|4 MB' $sync.Status 'a broken status format leaves the last text and does not stop the scan'
        foreach ($v in 0, 1023, 1024, 1536000, 1GB, 5GB + 300MB) {
            Assert-Equal (Format-PcBytes $v) ([PitCrew.DiskScanner]::FormatBytes($v)) "size text for $v"
        }
        $stopped = Invoke-PcDiskScan -Path $t.Root -Sync @{ Cancel = $true }
        Assert-Equal 'True|0|0' ('{0}|{1}|{2}' -f $stopped.Cancelled, $stopped.Files, $stopped.Root.Bytes) 'cancel before the first folder'
        Assert-True ((Invoke-PcDiskScan -Path $t.Root -Sync @{ Cancel = [psobject]$true }).Cancelled) 'a wrapped true also cancels'
        Assert-Equal $false (Invoke-PcDiskScan -Path $t.Root -Sync @{ Cancel = $false }).Cancelled 'false does not'
    } finally {
        [PitCrew.DiskScanner]::ProgressEveryFiles = $every
        [PitCrew.DiskScanner]::ProgressMinMs = $minMs
        Remove-DiskTestTree $t
    }
}

if (-not ('PitCrewTest.LongPath' -as [type])) {
    # Raw Win32 calls with \\?\, which work whether or not long paths are enabled on the PC
    Add-Type -Namespace PitCrewTest -Name LongPath -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool CreateDirectoryW(string path, IntPtr security);
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool RemoveDirectoryW(string path);
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool MoveFileW(string from, string to);
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool DeleteFileW(string path);
'@
}

Test-Case 'disk: folders past 260 characters are read, not marked unreadable' {
    $base = Join-Path $testData 'disk-long'
    $dirs = New-Object System.Collections.Generic.List[string]
    $p = $base
    for ($i = 0; $i -lt 12; $i++) { $p = Join-Path $p ('level-{0:D2}-{1}' -f $i, ('z' * 24)); $dirs.Add($p) }
    $file = Join-Path $p 'deep.bin'
    try {
        [void](New-Item -ItemType Directory -Force -Path $base)
        foreach ($d in $dirs) { Assert-True ([PitCrewTest.LongPath]::CreateDirectoryW('\\?\' + $d, [IntPtr]::Zero)) "create $($d.Length) characters" }
        New-DiskTestFile (Join-Path $base 'deep.bin') 4096
        Assert-True ([PitCrewTest.LongPath]::MoveFileW('\\?\' + (Join-Path $base 'deep.bin'), '\\?\' + $file)) 'file moved down'
        Assert-True ($file.Length -gt 300) "path length $($file.Length)"
        $r = Invoke-PcDiskScan -Path $base
        Assert-Equal '1|4096|12|0' ('{0}|{1}|{2}|{3}' -f $r.Files, $r.Root.Bytes, $r.Folders, $r.Denied) 'the deep file is counted'
        Assert-Equal $file $r.TopFiles[0].Path 'full long path, no \\?\ prefix'
    } finally {
        [void][PitCrewTest.LongPath]::DeleteFileW('\\?\' + $file)
        for ($i = $dirs.Count - 1; $i -ge 0; $i--) { [void][PitCrewTest.LongPath]::RemoveDirectoryW('\\?\' + $dirs[$i]) }
        Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
    }
    Assert-True (-not (Test-Path -LiteralPath $base)) 'long tree removed'
}

function New-DiskTestNode([string]$Name, [int64]$Bytes, [int64]$Files = 0, [int64]$Folders = 0, [bool]$Denied = $false) {
    $n = New-Object PitCrew.DiskNode
    $n.Name = $Name; $n.Path = "C:\Data\$Name"; $n.Bytes = $Bytes; $n.Files = $Files; $n.Folders = $Folders; $n.Denied = $Denied
    return $n
}

Test-Case 'disk: folder rows: largest first, a row for the folder''s own files, the rest summed in one row' {
    $parent = New-DiskTestNode 'Data' 1000 20 9
    $parent.OwnFilesBytes = 150; $parent.OwnFiles = 3
    # Added out of order: the rows sort them
    foreach ($c in @((New-DiskTestNode 'small' 100 2 1), (New-DiskTestNode 'big' 500 5 2), (New-DiskTestNode 'tiny' 30 1 0),
            (New-DiskTestNode 'mid' 200 4 1), (New-DiskTestNode 'zero' 0 0 0 $true), (New-DiskTestNode 'x' 20 5 0))) { $parent.Children.Add($c) }
    $rows = @(ConvertTo-PcFolderRows -Node $parent -Max 3)
    Assert-Equal 'big|mid|Files in this folder|small|Other folders (3)' (($rows | ForEach-Object Name) -join '|') 'rows'
    Assert-Equal 'folder|folder|files|folder|others' (($rows | ForEach-Object Kind) -join '|') 'kinds'
    Assert-Equal '50|20|15|10|5' (($rows | ForEach-Object Percent) -join '|') 'share of the folder'
    Assert-True ($rows[0].Percent -is [double]) 'percent is a double'
    Assert-Equal 'C:\Data\big|C:\Data\Data|C:\Data\Data' (($rows[0], $rows[2], $rows[4] | ForEach-Object Path) -join '|') 'pseudo-rows open the folder itself'
    Assert-Equal '3|0|False' ('{0}|{1}|{2}' -f $rows[2].Files, $rows[2].Folders, $rows[2].Denied) 'own files row'
    Assert-Equal '50|6|3|True' ('{0}|{1}|{2}|{3}' -f $rows[4].Bytes, $rows[4].Files, $rows[4].Folders, $rows[4].Denied) 'others: summed, its 3 folders counted, one unreadable'
    $all = @(ConvertTo-PcFolderRows -Node $parent)
    Assert-Equal 7 $all.Count 'six folders and the own files, no others row'
    $empty = New-DiskTestNode 'Empty' 0
    $empty.Children.Add((New-DiskTestNode 'nothing' 0))
    $one = @(ConvertTo-PcFolderRows -Node $empty)
    Assert-Equal 'nothing|0|folder' ('{0}|{1}|{2}' -f $one[0].Name, $one[0].Percent, $one[0].Kind) 'an empty folder: 0%, no division by zero, no own files row'
}

Test-Case 'disk: category rows have a label in every language and a share of the total' {
    $result = [pscustomobject]@{ Categories = @(
            [pscustomobject]@{ Id = 'image'; Bytes = 100; Files = 2 }
            [pscustomobject]@{ Id = 'video'; Bytes = 300; Files = 1 }) }
    $rows = @(ConvertTo-PcCategoryRows -Result $result)
    Assert-Equal 'video:Videos:75|image:Pictures:25' (($rows | ForEach-Object { '{0}:{1}:{2}' -f $_.Id, $_.Label, $_.Percent }) -join '|') 'largest first, labelled'
    Assert-Equal 0 @(ConvertTo-PcCategoryRows -Result ([pscustomobject]@{ Categories = @() })).Count 'nothing read, no rows'
    # The labels are looked up by a built name, which the code-wide key check can't see
    foreach ($f in Get-ChildItem (Join-Path $root 'locales') -Filter *.json) {
        $texts = Read-PcJson $f.FullName
        foreach ($id in [PitCrew.DiskScanner]::CategoryIds) { Assert-True ($texts."disk.cat.$id") "disk.cat.$id in $($f.Name)" }
    }
}

Test-Case 'disk: only local drive-letter paths are read, and Explorer is never opened in tests' {
    $file = Join-Path $testData 'disk-file.txt'
    New-DiskTestFile $file 10
    try {
        foreach ($bad in '\\server\share', '\\?\C:\Windows', '\\.\C:\Windows', 'Windows', 'C:Windows', 'C:/Windows', 'C:\Windows:stream', 'C:\Win"dows',
            (Join-Path $testData 'no-such-folder'), $file) {
            $threw = $false
            try { [void](Invoke-PcDiskScan -Path $bad) } catch { $threw = $true }
            Assert-True $threw "refused: $bad"
        }
        Assert-Equal $file (Resolve-PcScanPath $file -AllowFile) 'a file is accepted for Explorer'
        Assert-Equal $testData (Resolve-PcScanPath ($testData + '\')) 'trailing backslash dropped'
        $missing = Join-Path $testData 'gone.txt'
        $message = ''
        try { [void](Resolve-PcScanPath $missing -AllowFile) } catch { $message = $_.Exception.Message }
        Assert-Equal (Get-PcText 'disk.notFound' -FormatArgs $missing) $message 'a vanished file is said in words'
        $refused = $false
        try { Open-PcInExplorer -Path $file -Select } catch { $refused = $_.Exception.Message -like '*Refusing to change the real system*' }
        Assert-True $refused 'Explorer is blocked in tests'
        $body = (${function:Open-PcInExplorer}).ToString()
        $guard = $body.IndexOf('Assert-PcRealSystem')
        Assert-True ($guard -ge 0 -and $guard -lt $body.IndexOf('Resolve-PcScanPath') -and $guard -lt $body.IndexOf('Process]::Start')) 'the guard comes before anything else'
    } finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
}

Test-Case 'disk: drives list the fixed ones, the Windows drive first' {
    $drives = @(Get-PcDrives)
    Assert-True ($drives.Count -ge 1) 'at least one drive'
    Assert-Equal $env:SystemDrive.ToUpperInvariant() $drives[0].Letter 'Windows drive first'
    Assert-True $drives[0].IsSystem 'marked as the system drive'
    foreach ($d in $drives) {
        Assert-True ($d.Letter -match '^[A-Z]:$' -and $d.Root -eq "$($d.Letter)\") "letter and root of $($d.Letter)"
        Assert-Equal $d.TotalBytes ($d.UsedBytes + $d.FreeBytes) "used and free add up on $($d.Letter)"
        Assert-True ($d.Percent -is [int] -and $d.Percent -ge 0 -and $d.Percent -le 100) "percent of $($d.Letter)"
    }
}
