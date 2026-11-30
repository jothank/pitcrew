# Cleanup roots (src\Modules\Cleanup.ps1): each one checked once, held while it is cleaned, and the
# account's own folders taken from HKLM when running as administrator. Dot-sourced by
# tests\Run-Tests.ps1; everything happens in folders under the test data.

$script:ClSaved = @{}
foreach ($name in 'Test-PcAdmin', 'Get-PcProfileFolder', 'Get-PcOldFiles') { $script:ClSaved[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock }
$script:ClBase = Join-Path $testData 'cleanup-roots'

try {
    New-Item -ItemType Directory -Force -Path $script:ClBase | Out-Null

    Test-Case 'cleanup root: held open while it is cleaned, so it can''t be renamed or swapped for a junction' {
        $dir = Join-Path $script:ClBase 'held'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $root = Open-PcCleanupRoot $dir
        Assert-True ($root -and $root.Path -ieq $dir) "opened at its real path ($($root.Path))"
        $moved = $true
        try { [IO.Directory]::Move($dir, "$dir-moved") } catch { $moved = $false }
        Assert-True (-not $moved) 'renaming it fails while held'
        $root.Dispose()
        [IO.Directory]::Move($dir, "$dir-moved")
        Assert-True (Test-Path -LiteralPath "$dir-moved") 'and works once let go'
        # Remove-PcOldFiles holds it for the whole walk
        $script:ClHeldDuringWalk = $null
        $script:ClDir = "$dir-moved"
        function script:Get-PcOldFiles([string]$Folder, [int]$MinAgeHours = 24) {
            try { [IO.Directory]::Move($script:ClDir, "$($script:ClDir)-x"); $script:ClHeldDuringWalk = $false } catch { $script:ClHeldDuringWalk = $true }
        }
        try { [void](Remove-PcOldFiles $script:ClDir) } finally { Set-Item -LiteralPath 'function:script:Get-PcOldFiles' $script:ClSaved['Get-PcOldFiles'] }
        Assert-True ($script:ClHeldDuringWalk -eq $true) 'held while the files are listed and deleted'
        Assert-True (Test-Path -LiteralPath $script:ClDir) 'still where it was'
        # Holding the root doesn't get in the way of what is inside it: old files and old empty folders go
        $old = (Get-Date).AddDays(-3)
        New-Item -ItemType Directory -Force -Path (Join-Path $script:ClDir 'empty'), (Join-Path $script:ClDir 'full') | Out-Null
        Set-Content -LiteralPath (Join-Path $script:ClDir 'full\old.txt') -Value 'x'
        (Get-Item -LiteralPath (Join-Path $script:ClDir 'full\old.txt')).LastWriteTime = $old
        foreach ($d in 'empty', 'full') { (Get-Item -LiteralPath (Join-Path $script:ClDir $d)).LastWriteTime = $old }
        $r = Remove-PcOldFiles $script:ClDir
        Assert-True ($r.FreedBytes -gt 0 -and -not (Test-Path -LiteralPath (Join-Path $script:ClDir 'full\old.txt'))) 'old file deleted'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $script:ClDir 'empty'))) 'old empty folder deleted'
        Assert-True (Test-Path -LiteralPath $script:ClDir) 'the root itself stays'
    }

    Test-Case 'cleanup root: a link anywhere on the way, or something that isn''t a folder, is refused' {
        $real = Join-Path $script:ClBase 'real'
        New-Item -ItemType Directory -Force -Path (Join-Path $real 'inner') | Out-Null
        $link = Join-Path $script:ClBase 'link'
        & cmd.exe /c mklink /J $link $real | Out-Null
        try {
            Assert-Equal $null (Open-PcCleanupRoot $link) 'a junction'
            Assert-Equal $null (Open-PcCleanupRoot (Join-Path $link 'inner')) 'a folder reached through a junction'
        } finally { & cmd.exe /c rmdir $link | Out-Null }
        Set-Content -LiteralPath (Join-Path $script:ClBase 'file.txt') -Value 'x'
        Assert-Equal $null (Open-PcCleanupRoot (Join-Path $script:ClBase 'file.txt')) 'a file'
        Assert-Equal $null (Open-PcCleanupRoot (Join-Path $script:ClBase 'missing')) 'nothing there'
    }

    Test-Case 'cleanup root: the path checked is the path cleaned; a folder swapped for a junction afterwards leads nowhere' {
        # The old code looked the root up twice: a swap between the two moved the cleanup to the
        # junction's target (C:\). Here the walk starts from the one path read on the held handle,
        # and every deletion is checked against that same path.
        $temp = Join-Path $script:ClBase 'Temp'
        $outside = Join-Path $script:ClBase 'outside'
        New-Item -ItemType Directory -Force -Path $temp, $outside | Out-Null
        $old = (Get-Date).AddDays(-3)
        Set-Content -LiteralPath (Join-Path $outside 'precious.txt') -Value 'keep'
        (Get-Item -LiteralPath (Join-Path $outside 'precious.txt')).LastWriteTime = $old
        $root = Open-PcCleanupRoot $temp
        $checked = $root.Path
        $root.Dispose()
        # The swap the hold prevents, made after letting go: Temp becomes a junction to outside
        [IO.Directory]::Move($temp, "$temp-real")
        & cmd.exe /c mklink /J $temp $outside | Out-Null
        try {
            $r = Remove-PcOldFilesUnder $checked
            Assert-True (Test-Path -LiteralPath (Join-Path $outside 'precious.txt')) 'the file behind the junction is kept'
            Assert-Equal 0 $r.FreedBytes 'nothing freed'
        } finally { & cmd.exe /c rmdir $temp | Out-Null }
        # Neither function looks the root up again
        foreach ($fn in 'Remove-PcOldFiles', 'Remove-PcOldFilesUnder') {
            Assert-True ((Get-Item -LiteralPath "function:$fn").ScriptBlock.ToString() -notmatch 'FinalPath') "$fn never asks for the real path again"
        }
    }

    Test-Case 'cleanup: a name Windows rewrites (a trailing dot or space) can''t get a newer file deleted under an old one''s age' {
        # Any account can make "victim." and "victim " next to "victim" in Windows\Temp (through \\?\)
        # and date them days back. Opened by that name without \\?\, Windows strips the dot or space
        # and opens "victim": the old file listed got the new one deleted, as SYSTEM. Each one is now
        # opened by its exact name, and the age is read on the handle that deletes.
        $dir = Join-Path $script:ClBase 'rewritten'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        try {
            $old = (Get-Date).AddDays(-5)
            foreach ($name in 'victim', 'victim2') { Set-Content -LiteralPath (Join-Path $dir $name) -Value 'new' }
            New-Item -ItemType Directory -Force -Path (Join-Path $dir 'vdir') | Out-Null
            foreach ($twin in 'victim.', 'victim2 ') {
                [IO.File]::WriteAllText("\\?\$dir\$twin", 'old')
                [IO.File]::SetLastWriteTime("\\?\$dir\$twin", $old)
            }
            [void][IO.Directory]::CreateDirectory("\\?\$dir\vdir.")
            [IO.Directory]::SetLastWriteTime("\\?\$dir\vdir.", $old)
            Set-Content -LiteralPath (Join-Path $dir 'plain.txt') -Value 'x'
            (Get-Item -LiteralPath (Join-Path $dir 'plain.txt')).LastWriteTime = $old
            # Set up as such an account would: the twins listed as old, the new files not
            Assert-Equal (@('plain.txt', 'victim.', 'victim2 ') | Sort-Object) @(Get-PcOldFiles $dir | ForEach-Object Name | Sort-Object) 'listed as old'
            [void](Remove-PcOldFiles $dir 24)
            foreach ($name in 'victim', 'victim2') { Assert-Equal 'new' ([IO.File]::ReadAllText((Join-Path $dir $name)).Trim()) "the new $name kept" }
            Assert-True ([IO.Directory]::Exists((Join-Path $dir 'vdir'))) 'the new empty folder kept'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $dir 'plain.txt'))) 'a plain old file still goes'
            foreach ($twin in 'victim.', 'victim2 ', 'vdir.') { Assert-True (-not [IO.File]::Exists("\\?\$dir\$twin") -and -not [IO.Directory]::Exists("\\?\$dir\$twin")) "'$twin' itself (old) deleted by its own name" }

            # The delete itself: the age on the handle, the exact name, inside the root, a drive path
            $rootFinal = [PitCrew.SafeDelete]::FinalPath($dir)
            $limit = [DateTime]::UtcNow.AddHours(-24)
            $fresh = Join-Path $dir 'fresh.txt'
            Set-Content -LiteralPath $fresh -Value 'x'
            Assert-Equal $false ([PitCrew.SafeDelete]::Delete($fresh, $rootFinal, $limit)) 'a file written since the limit is refused'
            Assert-True (Test-Path -LiteralPath $fresh) 'and kept'
            Assert-Equal $true ([PitCrew.SafeDelete]::Delete($fresh, $rootFinal, [DateTime]::UtcNow.AddMinutes(1))) 'deleted once older than the limit'
            Set-Content -LiteralPath (Join-Path $dir 'victim3') -Value 'new'
            Assert-Equal $false ([PitCrew.SafeDelete]::Delete((Join-Path $dir 'victim3.'), $rootFinal, [DateTime]::UtcNow.AddMinutes(1))) 'a name that only Windows'' rewriting finds is refused'
            Assert-True (Test-Path -LiteralPath (Join-Path $dir 'victim3')) 'and the file it would have reached kept'
            $two = Join-Path $dir 'two-hours.txt'
            Set-Content -LiteralPath $two -Value 'x'
            (Get-Item -LiteralPath $two).LastWriteTime = (Get-Date).AddHours(-2)
            Assert-Equal $false ([PitCrew.SafeDelete]::Delete($two, (Join-Path $script:ClBase 'elsewhere'), [DateTime]::UtcNow)) 'outside the root'
            $unc = '\\localhost\' + $two.Substring(0, 1) + '$' + $two.Substring(2)
            Assert-Equal $false ([PitCrew.SafeDelete]::Delete($unc, $rootFinal, [DateTime]::UtcNow)) 'not a drive path'
            # A limit in local time is taken as local (either way round, whatever the time zone)
            Assert-Equal $false ([PitCrew.SafeDelete]::Delete($two, $rootFinal, (Get-Date).AddHours(-3))) 'local: newer than three hours ago'
            Assert-True (Test-Path -LiteralPath $two) 'nothing refused was deleted'
            Assert-Equal $true ([PitCrew.SafeDelete]::Delete($two, $rootFinal, (Get-Date).AddHours(-1))) 'local: older than an hour ago'
        } finally { & cmd.exe /c rd /s /q "\\?\$dir" }
    }

    Test-Case 'cleanup walk: a folder swapped for a junction after it was queued is not walked' {
        # The walk hands each item out as soon as its folder is listed, before it lists a subfolder:
        # "sub" is swapped for a junction right then, between being queued and being listed
        $tree = Join-Path $script:ClBase 'walk'
        $outside = Join-Path $script:ClBase 'walk-outside'
        $sub = Join-Path $tree 'sub'
        New-Item -ItemType Directory -Force -Path (Join-Path $sub 'deeper'), $outside | Out-Null
        Set-Content -LiteralPath (Join-Path $sub 'deeper\mine.txt') -Value 'x'
        Set-Content -LiteralPath (Join-Path $outside 'precious.txt') -Value 'keep'
        try {
            $seen = @(Get-PcFolderTree $tree | ForEach-Object {
                    if ($_.FullName -eq $sub) {
                        [IO.Directory]::Move($sub, "$sub-real")
                        & cmd.exe /c mklink /J $sub $outside | Out-Null
                    }
                    $_.FullName
                })
            Assert-True (Test-Path -LiteralPath (Join-Path $sub 'precious.txt')) 'swapped while the walk ran'
            Assert-Equal $sub ($seen -join '|') 'nothing behind the junction listed'
            # A folder can't be renamed while it, or anything under it, is being listed
            $moved = $null
            [void]@(Get-PcFolderTree $tree | ForEach-Object {
                    if ($_.FullName -eq (Join-Path "$sub-real" 'deeper')) {
                        try { [IO.Directory]::Move("$sub-real", "$sub-moved"); $moved = $true } catch { $moved = $false }
                    }
                })
            Assert-Equal $false $moved 'a folder being walked stays where it is'
            # Nor is a folder reached through a junction walked when asked for directly
            Assert-Equal 0 @(Get-PcFolderTree $sub).Count 'the junction itself'
            & cmd.exe /c mklink /J (Join-Path $tree 'link') "$sub-real" | Out-Null
            Assert-Equal 0 @(Get-PcFolderTree (Join-Path $tree 'link\deeper')).Count 'a folder through a junction'
            Assert-Equal 2 @(Get-PcFolderTree "$sub-real").Count 'the real folder is walked'
        } finally {
            foreach ($link in $sub, (Join-Path $tree 'link')) {
                $item = Get-Item -LiteralPath $link -Force -ErrorAction SilentlyContinue
                if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { & cmd.exe /c rmdir $link | Out-Null }
            }
        }
    }

    Test-Case 'cleanup as administrator takes the account''s folders from HKLM, not from what the account can redirect' {
        $profileDir = Join-Path $script:ClBase 'profile'
        function script:Test-PcAdmin { $true }
        function script:Get-PcProfileFolder([string]$Sid) { $script:ClProfile }
        try {
            $script:ClProfile = $profileDir
            Assert-Equal (Join-Path $profileDir 'AppData\Local\Temp') (Get-PcCleanupFolders 'user-temp') 'your Temp under the profile folder Windows keeps'
            $wer = @(Get-PcCleanupFolders 'error-reports')
            Assert-Equal 2 @($wer | Where-Object { $_.StartsWith($profileDir) }).Count 'your error reports too'
            Assert-Equal (Join-Path ([Environment]::GetFolderPath('Windows')) 'Temp') (Get-PcCleanupFolders 'windows-temp') 'Windows'' Temp from Windows itself'
            # No profile entry: the account's folders are skipped, never guessed
            $script:ClProfile = $null
            Assert-Equal 0 @(Get-PcCleanupFolders 'user-temp').Count 'no Temp of yours to clean'
            Assert-Equal 2 @(Get-PcCleanupFolders 'error-reports').Count 'only the machine''s error reports'
            function script:Test-PcAdmin { $false }
            Assert-Equal (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Temp') (Get-PcCleanupFolders 'user-temp') 'without administrator rights, the known folder'
        } finally {
            foreach ($n in 'Test-PcAdmin', 'Get-PcProfileFolder') { Set-Item -LiteralPath "function:script:$n" $script:ClSaved[$n] }
        }
    }

    Test-Case 'the profile folder comes from HKLM, read without expanding the account''s environment' {
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        Assert-Equal ([Environment]::GetFolderPath('UserProfile')) (Get-PcProfileFolder $me) 'this account''s profile folder'
        Assert-Equal $null (Get-PcProfileFolder 'S-1-5-21-1-2-3-999999') 'an account without a profile'
        Assert-Equal $null (Get-PcProfileFolder 'S-1-5-21-1\..\..\x') 'not a SID'
        Assert-Equal $null (Get-PcProfileFolder '') 'nothing'
    }
} finally {
    foreach ($name in $script:ClSaved.Keys) { Set-Item -LiteralPath "function:script:$name" $script:ClSaved[$name] }
    Remove-Item -LiteralPath $script:ClBase -Recurse -Force -ErrorAction SilentlyContinue
}
