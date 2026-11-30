# Weekly cleanup (src\Modules\Schedule.ps1). Dot-sourced by tests\Run-Tests.ps1. No task is ever
# registered: the real register and unregister calls refuse under the test redirect, and the
# checks run against folders made under the test data.

$script:ScSaved = @{}
foreach ($name in 'Get-PcInstalledRoot', 'Test-PcAdmin', 'Test-PcUserMismatch', 'Test-PcPathTrusted', 'Register-PcScheduleTask', 'Invoke-PcCleanup') {
    $script:ScSaved[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock
}
$script:ScRoot = Join-Path $testData 'schedule\Program Files\PitCrew'
$script:ScUntrusted = @()
$script:ScRegistered = @()
$script:ScCleaned = @()

try {
    New-Item -ItemType Directory -Force -Path (Join-Path $script:ScRoot 'src\Modules') | Out-Null
    foreach ($f in 'PitCrew.ps1', 'src\Load.ps1', 'src\Modules\Cleanup.ps1') { Set-Content -LiteralPath (Join-Path $script:ScRoot $f) -Value '#' }
    function script:Get-PcInstalledRoot { $script:ScRoot }
    function script:Test-PcAdmin { $true }
    function script:Test-PcUserMismatch { $false }
    # Trusted unless the test names it; the real check is covered by its own tests
    function script:Test-PcPathTrusted([string]$Path) { -not ($script:ScUntrusted | Where-Object { $Path -like $_ }) }
    function script:Register-PcScheduleTask($Definition) { $script:ScRegistered += $Definition }
    function script:Invoke-PcCleanup([string[]]$Ids) { $script:ScCleaned += , $Ids; foreach ($i in $Ids) { [pscustomobject]@{ Id = $i; FreedBytes = [int64]100; InUse = 0; Error = $null } } }

    Test-Case 'weekly cleanup: only the installed copy, in a folder only administrators change, can be scheduled' {
        $script:ScUntrusted = @()
        Assert-Equal $null (Get-PcScheduleBlocker $script:ScRoot) 'the installed copy can'
        Assert-Equal 'notInstalled' (Get-PcScheduleBlocker (Join-Path $testData 'elsewhere')) 'a copy elsewhere (Downloads, Documents) cannot'
        Assert-Equal 'notInstalled' (Get-PcScheduleBlocker '') 'no root'
        $script:ScUntrusted = @('*\src\Modules\Cleanup.ps1')
        Assert-Equal 'untrustedFolder' (Get-PcScheduleBlocker $script:ScRoot) 'one module someone else can change is enough'
        $script:ScUntrusted = @('*\src\Modules')
        Assert-Equal 'untrustedFolder' (Get-PcScheduleBlocker $script:ScRoot) 'a folder too'
        $script:ScUntrusted = @($Pc.DataDir)
        Assert-Equal 'untrustedData' (Get-PcScheduleBlocker $script:ScRoot) 'the data folder'
        $script:ScUntrusted = @()
        function script:Test-PcAdmin { $false }
        Assert-Equal 'needsAdmin' (Get-PcScheduleBlocker $script:ScRoot) 'administrator'
        function script:Test-PcAdmin { $true }
        function script:Test-PcUserMismatch { $true }
        Assert-Equal 'otherUser' (Get-PcScheduleBlocker $script:ScRoot) 'the signed-in account'
        function script:Test-PcUserMismatch { $false }
    }

    Test-Case 'weekly cleanup: the task runs the installed PitCrew.ps1 with fixed arguments and Windows PowerShell from System32' {
        $d = New-PcScheduleDefinition $script:ScRoot
        Assert-Equal (Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe') $d.Execute 'program'
        Assert-Equal ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -ScheduledCleanup' -f (Join-Path $script:ScRoot 'PitCrew.ps1')) $d.Arguments 'arguments'
        $script:ScRegistered = @()
        $script:PcTestRoot = $Pc.Root
        $Pc.Root = $script:ScRoot
        try { Enable-PcScheduledCleanup } finally { $Pc.Root = $script:PcTestRoot }
        Assert-Equal 1 $script:ScRegistered.Count 'registered once'
        $threw = $false
        try { Enable-PcScheduledCleanup } catch { $threw = $_.Exception.Message -eq (Get-PcText 'schedule.blocked.notInstalled') }
        Assert-True $threw 'this test copy is not the installed one, so it is refused with the reason'
    }

    Test-Case 'weekly cleanup: the run cleans only the two temp folders, and nothing when it runs from anywhere else' {
        $script:ScCleaned = @()
        $run = Invoke-PcScheduledCleanup -Root $script:ScRoot
        Assert-True $run.Ran 'ran'
        Assert-Equal 'user-temp,windows-temp' ($script:ScCleaned[0] -join ',') 'temp folders only'
        $script:ScCleaned = @()
        $run = Invoke-PcScheduledCleanup -Root (Join-Path $testData 'elsewhere')
        Assert-True (-not $run.Ran -and $run.Reason -eq 'notInstalled' -and $script:ScCleaned.Count -eq 0) 'a copy elsewhere deletes nothing'
        $script:ScUntrusted = @('*\PitCrew.ps1')
        $run = Invoke-PcScheduledCleanup -Root $script:ScRoot
        $script:ScUntrusted = @()
        Assert-True (-not $run.Ran -and $script:ScCleaned.Count -eq 0) 'a PitCrew.ps1 someone else can change deletes nothing'
    }

    Test-Case 'weekly cleanup: the real register and unregister calls refuse to run in tests' {
        foreach ($call in { & $script:ScSaved['Register-PcScheduleTask'] (New-PcScheduleDefinition $script:ScRoot) }, { Unregister-PcScheduleTask }) {
            $threw = $false
            try { & $call } catch { $threw = $_.Exception.Message -like 'Refusing*' }
            Assert-True $threw "refused: $call"
        }
    }
} finally {
    foreach ($name in $script:ScSaved.Keys) { Set-Item -LiteralPath "function:script:$name" $script:ScSaved[$name] }
    Remove-Item -LiteralPath (Join-Path $testData 'schedule') -Recurse -Force -ErrorAction SilentlyContinue
}
