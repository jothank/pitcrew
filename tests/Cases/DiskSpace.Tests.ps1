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

# --- Treemap ---------------------------------------------------------------------------------------

function New-DiskMapNode([string]$Name, [int64]$Own = 0, [object[]]$Children = @(), [string]$Parent = 'C:\Map') {
    # A folder as a reading builds it: its bytes are its own files plus its subfolders
    $n = New-Object PitCrew.DiskNode
    $n.Name = $Name; $n.Path = "$Parent\$Name"; $n.OwnFilesBytes = $Own; $n.Bytes = $Own
    foreach ($c in $Children) { $n.Children.Add($c); $n.Bytes += $c.Bytes }
    return $n
}

function Assert-DiskMap($Rects, [double]$Width, [double]$Height, [string]$What) {
    # Inside the box, no two blocks overlapping, and together covering it
    $eps = 1e-6
    $area = 0.0
    foreach ($r in $Rects) {
        Assert-True ($r.W -ge 0 -and $r.H -ge 0 -and $r.X -ge -$eps -and $r.Y -ge -$eps -and $r.X + $r.W -le $Width + $eps -and $r.Y + $r.H -le $Height + $eps) "$What : $($r.Name) inside the box"
        $area += $r.W * $r.H
    }
    for ($i = 0; $i -lt $Rects.Count; $i++) {
        for ($j = $i + 1; $j -lt $Rects.Count; $j++) {
            $a = $Rects[$i]; $b = $Rects[$j]
            $w = [Math]::Min($a.X + $a.W, $b.X + $b.W) - [Math]::Max($a.X, $b.X)
            $h = [Math]::Min($a.Y + $a.H, $b.Y + $b.H) - [Math]::Max($a.Y, $b.Y)
            Assert-True ($w -le $eps -or $h -le $eps) "$What : $($a.Name) and $($b.Name) don't overlap"
        }
    }
    Assert-True ([Math]::Abs($area - $Width * $Height) -lt 1e-6 * $Width * $Height) "$What : the blocks cover the box ($area)"
}

Test-Case 'disk: treemap blocks cover the box without overlapping, in proportion to their bytes, largest folders opened up' {
    $a1 = New-DiskMapNode 'A1' 300 -Parent 'C:\Map\A'
    $a2 = New-DiskMapNode 'A2' 150 -Parent 'C:\Map\A'
    $a = New-DiskMapNode 'A' 100 @($a1, $a2)
    $map = New-DiskMapNode 'Map' 50 @($a, (New-DiskMapNode 'B' 250), (New-DiskMapNode 'C' 100), (New-DiskMapNode 'D' 30), (New-DiskMapNode 'E' 0)) -Parent 'C:'
    Assert-Equal 980 $map.Bytes 'test tree'
    $rects = @(ConvertTo-PcTreemap -Node $map -Width 500 -Height 400)
    Assert-DiskMap $rects 500 400 'map'
    Assert-Equal 'A1|B|A2|C|Files in this folder|Files in this folder|D' (($rects | ForEach-Object Name) -join '|') 'leaves only, largest first, the outer level first on a tie; A opened up, the empty E left out'
    Assert-Equal '1|0|1|0|1|0|0' (($rects | ForEach-Object Depth) -join '|') 'depth'
    foreach ($r in $rects) {
        Assert-True ([Math]::Abs($r.W * $r.H / 200000 - $r.Bytes / 980) -lt 1e-9) "$($r.Name) area in proportion to its bytes"
    }
    $first = $rects[0]
    Assert-True ([object]::ReferenceEquals($a1, $first.Node) -and [object]::ReferenceEquals($a, $first.ParentNode)) 'a folder carries its node and the folder holding it'
    Assert-Equal 'C:\Map\A\A1|False|False' ('{0}|{1}|{2}' -f $first.Path, $first.IsFile, $first.IsOther) 'folder block'
    $files = $rects | Where-Object { $_.IsFile -and $_.Depth -eq 0 }
    Assert-Equal 'C:\Map|50|True' ('{0}|{1}|{2}' -f $files.Path, $files.Bytes, ($null -eq $files.Node)) 'the files lying in the folder: its own path, no node to open'
    Assert-True ([object]::ReferenceEquals($map, $files.ParentNode)) 'held by the folder the map is drawn for'
    $again = @(ConvertTo-PcTreemap -Node $map -Width 500 -Height 400)
    Assert-Equal (($rects | ForEach-Object { '{0},{1},{2},{3},{4}' -f $_.X, $_.Y, $_.W, $_.H, $_.Path }) -join ';') (($again | ForEach-Object { '{0},{1},{2},{3},{4}' -f $_.X, $_.Y, $_.W, $_.H, $_.Path }) -join ';') 'same input, same map'
    # A tall box works the same way
    Assert-DiskMap @(ConvertTo-PcTreemap -Node $map -Width 90 -Height 700) 90 700 'tall box'
}

Test-Case 'disk: treemap merges small pieces into one block per folder and keeps to MaxRects' {
    $kids = @((New-DiskMapNode 'big1' 100000), (New-DiskMapNode 'big2' 100000))
    for ($i = 0; $i -lt 40; $i++) { $kids += New-DiskMapNode ('small{0:D2}' -f $i) 1000 }
    $map = New-DiskMapNode 'Map' 0 $kids -Parent 'C:'
    # Each small one would get 41.7 of the 10,000 square units: under 100, so merged
    $rects = @(ConvertTo-PcTreemap -Node $map -Width 100 -Height 100 -MinArea 100)
    Assert-DiskMap $rects 100 100 'merged'
    Assert-Equal 'big1|big2|Smaller items (40)' (($rects | ForEach-Object Name) -join '|') 'two big folders and one block for the rest'
    $other = $rects[2]
    Assert-Equal 'True|False|40|40000|C:\Map' ('{0}|{1}|{2}|{3}|{4}' -f $other.IsOther, $other.IsFile, $other.Count, $other.Bytes, $other.Path) 'the other block: how many, their bytes, the folder holding them'
    Assert-True ($null -eq $other.Node -and [object]::ReferenceEquals($map, $other.ParentNode)) 'other: nothing to open, held by the folder'

    $capped = @(ConvertTo-PcTreemap -Node $map -Width 100 -Height 100 -MinArea 0 -MaxRects 10)
    Assert-DiskMap $capped 100 100 'capped'
    Assert-Equal 10 $capped.Count 'at most MaxRects'
    $other = @($capped | Where-Object IsOther)
    Assert-Equal '1|33|33000' ('{0}|{1}|{2}' -f $other.Count, $other[0].Count, $other[0].Bytes) 'the nine largest kept, the 33 others merged'

    $one = @(ConvertTo-PcTreemap -Node $map -Width 100 -Height 100 -MaxRects 1)
    Assert-Equal '1|True|42|0|0|100|100' ('{0}|{1}|{2}|{3}|{4}|{5}|{6}' -f $one.Count, $one[0].IsOther, $one[0].Count, $one[0].X, $one[0].Y, $one[0].W, $one[0].H) 'MaxRects 1: one block for everything'

    $lone = New-DiskMapNode 'Lone' 0 @((New-DiskMapNode 'huge' 10000), (New-DiskMapNode 'speck' 1)) -Parent 'C:'
    Assert-Equal 'huge|speck' ((@(ConvertTo-PcTreemap -Node $lone -Width 100 -Height 100) | ForEach-Object Name) -join '|') 'a single small piece stays itself'

    # Many subfolders inside the subfolders: opening them up still stops at MaxRects
    $deep = New-DiskMapNode 'Deep' 0 @(for ($i = 0; $i -lt 6; $i++) {
            New-DiskMapNode "f$i" 0 @(for ($k = 0; $k -lt 10; $k++) { New-DiskMapNode "g$k" (1000 + 100 * $k) -Parent "C:\Deep\f$i" }) -Parent 'C:\Deep'
        }) -Parent 'C:'
    $rects = @(ConvertTo-PcTreemap -Node $deep -Width 800 -Height 600 -MaxRects 20)
    Assert-DiskMap $rects 800 600 'deep'
    Assert-True ($rects.Count -le 20 -and $rects.Count -gt 6) "opened up within MaxRects: $($rects.Count)"
    Assert-True (@($rects | Where-Object Depth -eq 1).Count -gt 0) 'some folders opened up'
}

Test-Case 'disk: treemap of an empty folder, a single child, a chain of single folders and a box with no room' {
    Assert-Equal 0 @(ConvertTo-PcTreemap -Node (New-DiskMapNode 'Empty') -Width 100 -Height 100).Count 'nothing in it'
    Assert-Equal 0 @(ConvertTo-PcTreemap -Node (New-DiskMapNode 'Zeros' 0 @((New-DiskMapNode 'z1'), (New-DiskMapNode 'z2'))) -Width 100 -Height 100).Count 'only empty folders'
    $single = New-DiskMapNode 'Single' 0 @((New-DiskMapNode 'only' 500 -Parent 'C:\Map\Single'))
    $r = @(ConvertTo-PcTreemap -Node $single -Width 120 -Height 80)
    Assert-Equal '1|only|0|0|120|80|0' ('{0}|{1}|{2}|{3}|{4}|{5}|{6}' -f $r.Count, $r[0].Name, $r[0].X, $r[0].Y, $r[0].W, $r[0].H, $r[0].Depth) 'one child takes the whole box'
    $chain = New-DiskMapNode 'Chain' 0 @((New-DiskMapNode 'x' 0 @((New-DiskMapNode 'y' 700 -Parent 'C:\Map\Chain\x')) -Parent 'C:\Map\Chain'))
    $r = @(ConvertTo-PcTreemap -Node $chain -Width 50 -Height 50)
    Assert-Equal '1|y|1|C:\Map\Chain\x\y' ('{0}|{1}|{2}|{3}' -f $r.Count, $r[0].Name, $r[0].Depth, $r[0].Path) 'a folder holding only one folder opens up to it'
    $own = @(ConvertTo-PcTreemap -Node (New-DiskMapNode 'Own' 300) -Width 50 -Height 50)
    Assert-Equal '1|True|C:\Map\Own' ('{0}|{1}|{2}' -f $own.Count, $own[0].IsFile, $own[0].Path) 'only files: one block'
    foreach ($box in @(@(0, 100), @(100, 0), @(-5, 10), @([double]::NaN, 10))) {
        Assert-Equal 0 @(ConvertTo-PcTreemap -Node $single -Width $box[0] -Height $box[1]).Count "no room: $($box -join ' x ')"
    }
}

Test-Case 'disk: treemap blocks of a reading open their folder like a row does' {
    $t = New-DiskTestTree (Join-Path $testData 'disk-map')
    try {
        $r = Invoke-PcDiskScan -Path $t.Root
        $rects = @(ConvertTo-PcTreemap -Node $r.Root -Width 300 -Height 200)
        Assert-DiskMap $rects 300 200 'reading'
        $sum = [int64]0
        foreach ($b in $rects) { $sum += $b.Bytes }
        Assert-Equal $r.Root.Bytes $sum 'every byte read is in one block'
        foreach ($b in @($rects | Where-Object Node)) {
            Assert-Equal $b.Path $b.Node.Path "$($b.Name): path of its node"
            Assert-True ([object]::ReferenceEquals($b.ParentNode, $b.Node.Parent)) "$($b.Name): held by its parent"
            # The page puts the folders in between on its trail, so Up one level goes one level up
            $n = $b.Node
            for ($i = 0; $i -le $b.Depth; $i++) { $n = $n.Parent }
            Assert-True ([object]::ReferenceEquals($r.Root, $n)) "$($b.Name): Depth+1 parents up is the folder shown"
        }
        Assert-True (@($rects | Where-Object { $_.Path -like '*\loop*' -or $_.Path -like '*\cloud*' }).Count -eq 0) 'nothing through the junction, nothing for the cloud-only folder'
    } finally { Remove-DiskTestTree $t }
}

# --- Duplicate files -------------------------------------------------------------------------------

function New-DupBytes([int]$Length, [int]$Seed) {
    $bytes = New-Object byte[] $Length
    (New-Object Random $Seed).NextBytes($bytes)
    return , $bytes
}

function New-DupFile([string]$Path, [byte[]]$Bytes) {
    [void](New-Item -ItemType Directory -Force -Path (Split-Path $Path -Parent))
    [IO.File]::WriteAllBytes($Path, $Bytes)
}

Test-Case 'disk: duplicates are found by content; links, cloud-only and unreadable files are never counted as copies' {
    $base = Join-Path $testData 'dup'
    $tree = Join-Path $base 'tree'
    $outside = Join-Path $base 'outside'
    $junction = Join-Path $tree 'j'
    $locks = @()
    try {
        $r1 = New-DupBytes 300KB 1
        $other = New-DupBytes 300KB 1
        $other[0] = [byte](($other[0] + 1) % 256)
        $r3 = New-DupBytes 200KB 3
        New-DupFile (Join-Path $tree 'a\one.bin') $r1
        New-DupFile (Join-Path $tree 'b\copy of one.bin') $r1
        # Same size, another content from the first byte
        New-DupFile (Join-Path $tree 'c\same-size.bin') $other
        # Same first and last 64 KB, a different middle: only the full hash tells them apart
        $left = New-DupBytes 400KB 4
        $right = [byte[]]$left.Clone()
        $right[200KB] = [byte](($right[200KB] + 1) % 256)
        New-DupFile (Join-Path $tree 'p\left.bin') $left
        New-DupFile (Join-Path $tree 'p\right.bin') $right
        # 120 KB: read whole by the first look
        $small = New-DupBytes 120KB 5
        New-DupFile (Join-Path $tree 's\small-1.bin') $small
        New-DupFile (Join-Path $tree 's\small-2.bin') $small
        # Under MinBytes
        $tiny = New-DupBytes 50KB 6
        New-DupFile (Join-Path $tree 'tiny\t1.bin') $tiny
        New-DupFile (Join-Path $tree 'tiny\t2.bin') $tiny
        # Two names of one file, and a real copy of it
        New-DupFile (Join-Path $tree 'h\orig.bin') $r3
        $null = & cmd.exe /c mklink /H (Join-Path $tree 'h\link.bin') (Join-Path $tree 'h\orig.bin')
        Assert-True (Test-Path -LiteralPath (Join-Path $tree 'h\link.bin')) 'hard link created'
        New-DupFile (Join-Path $tree 'k\copy.bin') $r3
        # A junction to a folder outside the root that holds another copy: following it would show it
        New-DupFile (Join-Path $outside 'outside.bin') $r1
        $null = & cmd.exe /c mklink /J $junction $outside
        Assert-True (Test-Path -LiteralPath $junction) 'junction created'
        # Only in the cloud (offline), and held so that any open for reading would fail and count as skipped
        $cloud = Join-Path $tree 'o\cloud.bin'
        New-DupFile $cloud $small
        [IO.File]::SetAttributes($cloud, [IO.FileAttributes]::Offline)
        # A file just written can be held for a moment by the antivirus or the indexer: a few tries
        $holdOpen = {
            param($Path)
            for ($try = 1; ; $try++) {
                try { return [IO.File]::Open($Path, 'Open', 'Read', 'None') }
                catch { if ($try -ge 20) { throw }; Start-Sleep -Milliseconds 250 }
            }
        }
        $locks += & $holdOpen $cloud
        # In use by another program: can't be read, counted as skipped
        New-DupFile (Join-Path $tree 'l\locked.bin') $r1
        $locks += & $holdOpen (Join-Path $tree 'l\locked.bin')

        $d = Find-PcDuplicateFiles -Root $tree -MinBytes 100KB
        Assert-Equal 3 @($d.Groups).Count 'three groups'
        $g = $d.Groups
        Assert-Equal "$tree\a\one.bin|$tree\b\copy of one.bin" ($g[0].Files -join '|') 'equal content in two folders; not the junction''s, the offline or the locked copy'
        Assert-Equal ([int64]300KB) $g[0].Bytes 'size'
        Assert-Equal (Get-FileHash -LiteralPath (Join-Path $tree 'a\one.bin') -Algorithm SHA256).Hash $g[0].Hash 'SHA-256 of the content'
        Assert-Equal ([int64]300KB) $g[0].WastedBytes 'wasted: one copy'
        Assert-Equal 2 @($g[1].Files).Count 'the hard-linked file and its copy'
        Assert-True ($g[1].Files[0] -like "$tree\h\*" -and $g[1].Files[1] -eq "$tree\k\copy.bin") "one name of the linked file, and the copy: $($g[1].Files -join ', ')"
        Assert-Equal "$tree\s\small-1.bin|$tree\s\small-2.bin" ($g[2].Files -join '|') 'small files read whole'
        Assert-Equal (Get-FileHash -LiteralPath (Join-Path $tree 's\small-1.bin') -Algorithm SHA256).Hash $g[2].Hash 'their hash is the full one'
        $s = $d.Summary
        Assert-Equal '3|634880|True|False' ('{0}|{1}|{2}|{3}' -f $s.Groups, $s.WastedBytes, $s.Complete, $s.Cancelled) 'summary: groups, wasted (300 + 200 + 120 KB), complete'
        Assert-Equal '11|9|6|1|1|1' ('{0}|{1}|{2}|{3}|{4}|{5}' -f $s.Files, $s.FilesHashed, $s.FullHashed, $s.Skipped, $s.Cloud, $s.HardLinks) 'files, read in part, read whole, skipped (locked), cloud only, hard links'
        Assert-Equal $d.Root $tree 'root'
        # Nothing changed on disk: the offline file kept its attribute, every file is still there
        Assert-True ([IO.File]::GetAttributes($cloud) -band [IO.FileAttributes]::Offline) 'the cloud-only file is untouched'
        Assert-Equal 2 @(Get-ChildItem -LiteralPath (Join-Path $tree 'h') -File).Count 'both names of the linked file still there'
        # MaxFiles: the walk stops, and says so
        $capped = Find-PcDuplicateFiles -Root $tree -MinBytes 100KB -MaxFiles 3
        Assert-Equal '3|False|False' ('{0}|{1}|{2}' -f $capped.Summary.Files, $capped.Summary.Complete, $capped.Summary.Cancelled) 'capped: not complete, not cancelled'
        $threw = $false
        try { [void](Find-PcDuplicateFiles -Root '\\server\share') } catch { $threw = $true }
        Assert-True $threw 'only local folders'
    } finally {
        foreach ($l in $locks) { $l.Dispose() }
        if ([IO.Directory]::Exists($junction)) { $null = & cmd.exe /c rmdir $junction }
        if ([IO.Directory]::Exists($junction)) { throw "junction still there: $junction" }
        Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
    }
    Assert-True (-not (Test-Path -LiteralPath $base)) 'test tree removed'
}

if (-not ('PitCrewTest.CancelAtPercent' -as [type])) {
    Add-Type -TypeDefinition @'
namespace PitCrewTest {
    // A Sync that sets Cancel itself once the job reports a given percentage, as a click on the
    // page's Cancel link would at that moment
    public class CancelAtPercent : System.Collections.Hashtable {
        public int At;
        public CancelAtPercent(int at) { At = at; }
        public override object this[object key] {
            get { return base[key]; }
            set {
                base[key] = value;
                if ("Percent".Equals(key) && value is int && (int)value >= At) base["Cancel"] = true;
            }
        }
    }
}
'@
}

Test-Case 'disk: duplicates: cancel between files and inside a long file keeps what was confirmed' {
    $tree = Join-Path $testData 'dup-cancel'
    $every = [PitCrew.DuplicateFinder]::CheckEveryBytes
    $minMs = [PitCrew.DuplicateFinder]::ProgressMinMs
    try {
        $big = New-DupBytes 4MB 7
        $small = New-DupBytes 1MB 8
        New-DupFile (Join-Path $tree 'big-1.bin') $big
        New-DupFile (Join-Path $tree 'x\big-2.bin') $big
        New-DupFile (Join-Path $tree 'small-1.bin') $small
        New-DupFile (Join-Path $tree 'x\small-2.bin') $small
        [PitCrew.DuplicateFinder]::CheckEveryBytes = 64KB
        [PitCrew.DuplicateFinder]::ProgressMinMs = 0
        $full = Find-PcDuplicateFiles -Root $tree -MinBytes 100KB -Sync ([hashtable]::Synchronized(@{}))
        Assert-Equal '2|True' ('{0}|{1}' -f $full.Summary.Groups, $full.Summary.Complete) 'both pairs without a cancel'

        # The big pair is compared first and fills 80% (8 of 10 MB); Cancel comes right then
        $sync = New-Object PitCrewTest.CancelAtPercent 80
        $d = Find-PcDuplicateFiles -Root $tree -MinBytes 100KB -Sync $sync
        Assert-Equal 'True|False|1' ('{0}|{1}|{2}' -f $d.Summary.Cancelled, $d.Summary.Complete, $d.Summary.Groups) 'cancelled between sizes: the big pair stays'
        Assert-Equal ([int64]4MB) $d.Groups[0].Bytes 'the group confirmed before the cancel'
        Assert-Equal ((Get-PcText 'disk.dup.comparing') -f (Format-PcBytes 8MB), (Format-PcBytes 10MB)) $sync.Status 'status text while comparing'
        Assert-True ($sync.Percent -is [int] -and $sync.Percent -le 99) 'percent is an int, never 100 before the end'

        # Cancel at 20% lands in the middle of the first big file
        $sync = New-Object PitCrewTest.CancelAtPercent 20
        $d = Find-PcDuplicateFiles -Root $tree -MinBytes 100KB -Sync $sync
        Assert-Equal 'True|0|0' ('{0}|{1}|{2}' -f $d.Summary.Cancelled, $d.Summary.Groups, $d.Summary.FullHashed) 'cancelled inside a file: nothing confirmed'
        Assert-True ($d.Summary.BytesRead -lt 3MB) "stopped reading partway: $($d.Summary.BytesRead) bytes"

        $stopped = Find-PcDuplicateFiles -Root $tree -MinBytes 100KB -Sync @{ Cancel = $true }
        Assert-Equal 'True|0|0' ('{0}|{1}|{2}' -f $stopped.Summary.Cancelled, $stopped.Summary.Files, $stopped.Summary.Groups) 'cancel before the first folder'
    } finally {
        [PitCrew.DuplicateFinder]::CheckEveryBytes = $every
        [PitCrew.DuplicateFinder]::ProgressMinMs = $minMs
        Remove-Item -LiteralPath $tree -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# --- Comparing with the last reading ---------------------------------------------------------------

function Get-DiskSnapshotTestFile([string]$Root, [switch]$Previous) {
    # Worked out here rather than asked of the module: the SHA-256 of the path in capitals
    $sha = New-Object Security.Cryptography.SHA256Cng
    try { $hash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Root.ToUpperInvariant())) } finally { $sha.Dispose() }
    $key = ($hash[0..7] | ForEach-Object { $_.ToString('x2') }) -join ''
    Join-Path $testData ('disk\snapshot-{0}{1}.json' -f $key, $(if ($Previous) { '.previous' } else { '' }))
}

function New-DiskSnapshotTree([string]$Root) {
    foreach ($f in @(@('a\x\f.bin', 1000), @('a\y\f.bin', 2000), @('a\own.bin', 500), @('b\f.bin', 3000), @('c\f.bin', 400), @('root.dat', 10))) {
        [void](New-Item -ItemType Directory -Force -Path (Split-Path (Join-Path $Root $f[0]) -Parent))
        New-DiskTestFile (Join-Path $Root $f[0]) $f[1]
    }
}

$script:DiskSavedFunctions = @{}
foreach ($name in 'Test-PcAdmin', 'Test-PcPathTrusted', 'Write-PcLog') { $script:DiskSavedFunctions[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock }

Test-Case 'disk: a reading is kept for the next one, the one before is kept too, and they compare folder by folder' {
    $tree = Join-Path $testData 'snap-tree'
    try {
        function script:Test-PcAdmin { $true }
        New-DiskSnapshotTree $tree
        $first = Invoke-PcDiskScan -Path $tree
        Assert-Equal $null (Get-PcDiskSnapshot -Root $tree) 'nothing saved yet'
        Assert-Equal $true (Save-PcDiskSnapshot -Result $first) 'saved'
        $file = Get-DiskSnapshotTestFile $tree
        Assert-True (Test-Path -LiteralPath $file) "written as $file"
        $text = [IO.File]::ReadAllBytes($file)
        Assert-True ($text[0] -eq [byte][char]'{') 'UTF-8 without BOM'
        $snap = Get-PcDiskSnapshot -Root ($tree + '\')
        Assert-Equal "$tree|$($first.Root.Bytes)|6|-1" ('{0}|{1}|{2}|{3}' -f $snap.Root, $snap.Bytes, $snap.Files, $snap.CutBytes) 'root, total, files, nothing left out'
        Assert-Equal "a:1:3500|b:1:3000|a\y:2:2000|a\x:2:1000|c:1:400" (($snap.Items | ForEach-Object { '{0}:{1}:{2}' -f $_.Path.Substring($tree.Length + 1), $_.Depth, $_.Bytes }) -join '|') 'two levels, largest first'
        Assert-True ($snap.Time -is [datetime] -and [Math]::Abs(((Get-Date) - $snap.Time).TotalMinutes) -lt 5) "time: $($snap.Time)"
        Assert-Equal $null (Get-PcDiskSnapshot -Root $tree -Previous) 'no previous one yet'

        # Grows, goes, shrinks, appears; a\y stays the same
        New-DiskTestFile (Join-Path $tree 'a\x\g.bin') 5000
        Remove-Item -LiteralPath (Join-Path $tree 'b') -Recurse -Force
        New-DiskTestFile (Join-Path $tree 'c\f.bin') 100
        [void](New-Item -ItemType Directory -Force -Path (Join-Path $tree 'd'))
        New-DiskTestFile (Join-Path $tree 'd\new.bin') 700
        $second = Invoke-PcDiskScan -Path $tree
        $before = Get-PcDiskSnapshot -Root $tree
        $cmp = Compare-PcDiskSnapshot -Before $before -After $second -Now $before.Time.AddHours(2)
        $rows = @($cmp.Rows)
        Assert-Equal 'a|a\x|b|d|c' (($rows | ForEach-Object { $_.Path.Substring($tree.Length + 1) }) -join '|') 'biggest change first; a\y unchanged and left out'
        Assert-Equal 'grew|grew|gone|new|shrank' (($rows | ForEach-Object Kind) -join '|') 'kinds'
        Assert-Equal '5000|5000|-3000|700|-300' (($rows | ForEach-Object DeltaBytes) -join '|') 'deltas'
        Assert-Equal '3500:8500|1000:6000|3000:0|0:700|400:100' (($rows | ForEach-Object { '{0}:{1}' -f $_.BeforeBytes, $_.AfterBytes }) -join '|') 'before and after'
        Assert-Equal '1|2|1|1|1' (($rows | ForEach-Object Depth) -join '|') 'levels'
        Assert-Equal "2|$($second.Root.Bytes - $first.Root.Bytes)|$tree" ('{0}|{1}|{2}' -f $cmp.Span.TotalHours, $cmp.DeltaBytes, $cmp.Root) 'time between, total change, root'

        Assert-Equal $true (Save-PcDiskSnapshot -Result $second) 'saved again'
        $now = Get-PcDiskSnapshot -Root $tree
        $last = Get-PcDiskSnapshot -Root $tree -Previous
        Assert-Equal "$($second.Root.Bytes)|$($first.Root.Bytes)" ('{0}|{1}' -f $now.Bytes, $last.Bytes) 'the new one, and the one before it'
        $again = Compare-PcDiskSnapshot -Before $last -After $now
        Assert-Equal 'grew|grew|gone|new|shrank' ((@($again.Rows) | ForEach-Object Kind) -join '|') 'two snapshots compare the same way'
        Assert-True ($again.Span -ge [TimeSpan]::Zero) 'time between two snapshots'
        Assert-Equal $true (Save-PcDiskSnapshot -Result $second) 'and again'
        $kept = @(Get-ChildItem -LiteralPath (Join-Path $testData 'disk') -Filter ('{0}*' -f [IO.Path]::GetFileNameWithoutExtension($file)) | ForEach-Object Name)
        Assert-Equal 2 $kept.Count "only the last two are kept: $($kept -join ', ')"
    } finally {
        Set-Item -LiteralPath function:script:Test-PcAdmin $script:DiskSavedFunctions['Test-PcAdmin']
        Remove-Item -LiteralPath $tree -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath (Get-DiskSnapshotTestFile $tree), (Get-DiskSnapshotTestFile $tree -Previous) -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'disk: snapshots: only an administrator saves, never a cancelled reading, nothing from an untrusted folder, a damaged file is ignored' {
    $tree = Join-Path $testData 'snap-refused'
    $file = Get-DiskSnapshotTestFile $tree
    $script:DiskLog = @()
    try {
        New-DiskSnapshotTree $tree
        $reading = Invoke-PcDiskScan -Path $tree
        function script:Test-PcAdmin { $false }
        Assert-Equal $false (Save-PcDiskSnapshot -Result $reading) 'not administrator'
        Assert-True (-not (Test-Path -LiteralPath $file)) 'nothing written'
        function script:Test-PcAdmin { $true }
        $cancelled = Invoke-PcDiskScan -Path $tree -Sync @{ Cancel = $true }
        Assert-Equal $false (Save-PcDiskSnapshot -Result $cancelled) 'a cancelled reading'
        Assert-True (-not (Test-Path -LiteralPath $file)) 'nothing written for it'
        $threw = $false
        try { [void](Save-PcDiskSnapshot -Result ([pscustomobject]@{ Root = 'C:\' })) } catch { $threw = $true }
        Assert-True $threw 'only a reading'

        # A data folder others could write to: nothing saved, nothing read (the tests' own folder is
        # trusted through the redirect, so the check is made to say no and the redirect set aside)
        function script:Test-PcPathTrusted([string]$Path) { $false }
        $redirect = $Pc.RegistryRedirect
        try {
            $Pc.RegistryRedirect = $null
            Assert-Equal $false (Save-PcDiskSnapshot -Result $reading) 'untrusted data folder: not saved'
        } finally { $Pc.RegistryRedirect = $redirect }
        Assert-True (-not (Test-Path -LiteralPath $file)) 'nothing written there'
        Set-Item -LiteralPath function:script:Test-PcPathTrusted $script:DiskSavedFunctions['Test-PcPathTrusted']
        Assert-Equal $true (Save-PcDiskSnapshot -Result $reading) 'saved once trusted'
        function script:Test-PcPathTrusted([string]$Path) { $false }
        try {
            $Pc.RegistryRedirect = $null
            Assert-Equal $null (Get-PcDiskSnapshot -Root $tree) 'untrusted data folder: not read'
        } finally { $Pc.RegistryRedirect = $redirect }
        Set-Item -LiteralPath function:script:Test-PcPathTrusted $script:DiskSavedFunctions['Test-PcPathTrusted']

        function script:Write-PcLog([string]$Message, [string]$Level = 'Info') { $script:DiskLog += $Message }
        # The untrusted read above was logged for this file already: start the count afresh
        $script:PcDiskSnapshotLogged.Clear()
        foreach ($bad in 'not json {', '{"version":2,"root":"C:\\","time":"2026-01-01T00:00:00Z","items":[]}', '') {
            [IO.File]::WriteAllText($file, $bad)
            Assert-Equal $null (Get-PcDiskSnapshot -Root $tree) "damaged: [$bad]"
        }
        # Saved for another folder (a file copied over): not this root's
        $other = @{ version = 1; root = 'C:\Elsewhere'; time = '2026-01-01T00:00:00Z'; bytes = 1; files = 1; folders = 0; cloudBytes = 0; denied = 0; cutBytes = -1; items = @() }
        [IO.File]::WriteAllText($file, (ConvertTo-Json $other -Compress))
        Assert-Equal $null (Get-PcDiskSnapshot -Root $tree) 'saved for another root'
        Assert-Equal 1 @($script:DiskLog | Where-Object { $_ -like 'Disk snapshot ignored*' }).Count "logged once: $($script:DiskLog -join ' / ')"
        # The next save replaces it; the damaged one becomes the previous one and is still ignored
        Assert-Equal $true (Save-PcDiskSnapshot -Result $reading) 'saved over a damaged file'
        Assert-Equal $reading.Root.Bytes (Get-PcDiskSnapshot -Root $tree).Bytes 'read back'
        Assert-Equal $null (Get-PcDiskSnapshot -Root $tree -Previous) 'the damaged one is not used'
    } finally {
        foreach ($name in $script:DiskSavedFunctions.Keys) { Set-Item -LiteralPath "function:script:$name" $script:DiskSavedFunctions[$name] }
        Remove-Item -LiteralPath $tree -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $file, (Get-DiskSnapshotTestFile $tree -Previous) -Force -ErrorAction SilentlyContinue
    }
    foreach ($name in $script:DiskSavedFunctions.Keys) {
        Assert-Equal $script:DiskSavedFunctions[$name].ToString() (Get-Item -LiteralPath "function:$name").ScriptBlock.ToString() "$name put back"
    }
}

Test-Case 'disk: comparing snapshots: case of paths, unchanged and empty folders, folders left out, another root' {
    $t0 = Get-Date -Year 2026 -Month 11 -Day 1 -Hour 10 -Minute 0 -Second 0
    $item = { param($Path, $Depth, $Bytes) [pscustomobject]@{ Path = $Path; Depth = $Depth; Bytes = [int64]$Bytes; Files = [int64]1 } }
    $before = [pscustomobject]@{ Root = 'C:\'; Time = $t0; Bytes = [int64]1000; CutBytes = [int64]-1; Items = @(
            (& $item 'C:\A' 1 600), (& $item 'C:\A\x' 2 200), (& $item 'C:\B' 1 300), (& $item 'C:\Z' 1 0), (& $item 'C:\S' 1 70)) }
    $after = [pscustomobject]@{ Root = 'c:\'; Time = $t0.AddDays(3); Bytes = [int64]1200; CutBytes = [int64]-1; Items = @(
            (& $item 'c:\a' 1 900), (& $item 'C:\A\x' 2 100), (& $item 'C:\C' 1 50), (& $item 'C:\Y' 1 0), (& $item 'C:\S' 1 70)) }
    $cmp = Compare-PcDiskSnapshot -Before $before -After $after
    Assert-Equal 'C:\A:grew:300|C:\B:gone:-300|C:\A\x:shrank:-100|C:\C:new:50' ((@($cmp.Rows) | ForEach-Object { '{0}:{1}:{2}' -f $_.Path, $_.Kind, $_.DeltaBytes }) -join '|') 'paths match in any case; empty and unchanged folders left out; ties by path'
    Assert-Equal '3|200' ('{0}|{1}' -f $cmp.Span.TotalDays, $cmp.DeltaBytes) 'days between, total change'
    # A side that left small folders out can't say one is gone or new
    $after.CutBytes = [int64]10
    Assert-Equal 'grew|shrank|new' ((@((Compare-PcDiskSnapshot -Before $before -After $after).Rows) | ForEach-Object Kind) -join '|') 'after left some out: B may just be small'
    $after.CutBytes = [int64]-1
    $before.CutBytes = [int64]10
    Assert-Equal 'grew|gone|shrank' ((@((Compare-PcDiskSnapshot -Before $before -After $after).Rows) | ForEach-Object Kind) -join '|') 'before left some out: C may have been there'
    $after.Root = 'D:\'
    Assert-Equal $null (Compare-PcDiskSnapshot -Before $before -After $after) 'another root'
    $empty = [pscustomobject]@{ Root = 'C:\'; Time = $t0; Bytes = [int64]0; CutBytes = [int64]-1; Items = @() }
    Assert-Equal 0 @((Compare-PcDiskSnapshot -Before $empty -After $empty).Rows).Count 'nothing to compare'
}

Test-Case 'disk: the treemap, duplicate and comparison texts are in every language, with the same placeholders' {
    $en = Read-PcJson (Join-Path $root 'locales\en.json')
    # The kinds are looked up by a built name, which the code-wide key check can't see
    $keys = @('disk.map.other', 'disk.dup.listing', 'disk.dup.comparing') + @(foreach ($k in 'grew', 'shrank', 'new', 'gone') { "disk.change.$k" })
    foreach ($f in Get-ChildItem (Join-Path $root 'locales') -Filter *.json) {
        $texts = Read-PcJson $f.FullName
        foreach ($k in $keys) {
            Assert-True ($texts.$k) "$k in $($f.Name)"
            $want = ([regex]::Matches($en.$k, '\{\d+(:[^}]*)?\}') | ForEach-Object Value | Sort-Object) -join ' '
            $got = ([regex]::Matches($texts.$k, '\{\d+(:[^}]*)?\}') | ForEach-Object Value | Sort-Object) -join ' '
            Assert-Equal $want $got "placeholders of $k in $($f.Name)"
        }
    }
}
