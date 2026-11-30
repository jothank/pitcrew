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
