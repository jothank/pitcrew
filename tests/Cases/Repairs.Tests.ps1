# Network and Windows Update resets (src\Modules\Maintenance.ps1). Dot-sourced by tests\Run-Tests.ps1:
# services, netsh, the DNS cache, the settings copy and the Windows folders are fakes here; nothing
# on the PC is touched, and the real wrappers are only called after their source shows the guard
# comes first.

$script:RpSaved = @{}
$script:RpFakes = 'Get-PcServiceRunning', 'Stop-PcServiceWithin', 'Start-PcServiceWithin', 'Get-PcUpdateCacheFolders', 'Get-PcRunningDependents',
    'Test-PcUpdateBusy', 'Invoke-PcNetsh', 'Clear-PcDnsCache', 'Save-PcNetworkSnapshot'
foreach ($name in $script:RpFakes) { $script:RpSaved[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock }
$script:RpServices = @{}
$script:RpCalls = @()
$script:RpDependents = @()
$script:RpBusy = $false
$script:RpNetsh = @{}
$script:RpRoot = Join-Path $testData 'repairs'
function script:Get-PcServiceRunning([string]$Name) { if ($script:RpServices.ContainsKey($Name)) { return $script:RpServices[$Name] } return $null }
function script:Stop-PcServiceWithin([string]$Name) {
    if ($script:RpServices["$Name-stopFails"]) { throw "fake: $Name will not stop" }
    $script:RpCalls += "stop $Name"; $script:RpServices[$Name] = $false
}
function script:Start-PcServiceWithin([string]$Name) {
    $script:RpCalls += "start $Name"
    if ($script:RpServices["$Name-startFails"]) { throw "fake: $Name will not start" }
    $script:RpServices[$Name] = $true
}
function script:Get-PcUpdateCacheFolders { [pscustomobject]@{ Downloads = Join-Path $script:RpRoot 'SoftwareDistribution'; Catalogs = Join-Path $script:RpRoot 'catroot2' } }
function script:Get-PcRunningDependents([string]$Name) { @($script:RpDependents) }
function script:Test-PcUpdateBusy { $script:RpBusy }
function script:Invoke-PcNetsh([string[]]$Arguments) { $script:RpCalls += "netsh $($Arguments[0..2] -join ' ')"; [int]$script:RpNetsh[$Arguments[0]] }
function script:Clear-PcDnsCache { $script:RpCalls += 'dns' }
function script:Save-PcNetworkSnapshot { $script:RpCalls += 'copy'; if ($script:RpNetsh.copyFails) { throw 'fake: disk full' }; Join-Path $script:RpRoot 'network-copy' }

function New-RpFolders {
    Remove-Item -LiteralPath $script:RpRoot -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($f in 'SoftwareDistribution\Download', 'catroot2') { New-Item -ItemType Directory -Force -Path (Join-Path $script:RpRoot $f) | Out-Null }
    Set-Content -LiteralPath (Join-Path $script:RpRoot 'SoftwareDistribution\Download\update.cab') -Value 'x'
    $script:RpCalls = @()
    $script:RpBusy = $false
}

try {
    Test-Case 'Windows Update reset: stops the running services, renames the download folder and starts them again' {
        New-RpFolders
        $script:RpServices = @{ wuauserv = $true; bits = $true; dosvc = $false; cryptsvc = $true }
        # AppLocker running: the cryptographic service is never stopped, catroot2 stays
        $script:RpDependents = @('AppIDSvc')
        $text = Reset-PcWindowsUpdate
        Assert-Equal 'stop wuauserv,stop bits,start bits,start wuauserv' ($script:RpCalls -join ',') 'only running services, put back in reverse order'
        $moved = @(Get-ChildItem -LiteralPath $script:RpRoot -Directory -Filter 'SoftwareDistribution.bak-*')
        Assert-Equal 1 $moved.Count 'download folder renamed'
        Assert-True (Test-Path -LiteralPath (Join-Path $moved[0].FullName 'Download\update.cab')) 'renamed, not deleted'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $script:RpRoot 'SoftwareDistribution'))) 'Windows makes a new one'
        Assert-True (Test-Path -LiteralPath (Join-Path $script:RpRoot 'catroot2')) 'catroot2 left alone'
        Assert-True ($text -like "*$($moved[0].Name)*") 'the new name is shown'
        Assert-True ($text -like ('*' + (Get-PcText 'maintenance.catrootSkipped') + '*')) 'says why catroot2 stayed'
        Assert-Equal $false $script:RpServices['dosvc'] 'a service that was stopped stays stopped'
    }

    Test-Case 'Windows Update reset: catroot2 too when nothing running needs the cryptographic service' {
        New-RpFolders
        $script:RpServices = @{ wuauserv = $false; bits = $true; cryptsvc = $true }
        $script:RpDependents = @()
        $text = Reset-PcWindowsUpdate
        Assert-Equal 'stop bits,stop cryptsvc,start cryptsvc,start bits' ($script:RpCalls -join ',') 'cryptsvc stopped last and started first'
        Assert-Equal 1 @(Get-ChildItem -LiteralPath $script:RpRoot -Directory -Filter 'catroot2.bak-*').Count 'catroot2 renamed'
        Assert-True ($text -like '*catroot2.bak-*') 'reported'
    }

    Test-Case 'Windows Update reset: a service that will not stop moves nothing and starts back what stopped, itself included' {
        New-RpFolders
        $script:RpServices = @{ wuauserv = $true; bits = $true; 'bits-stopFails' = $true; cryptsvc = $true }
        $script:RpDependents = @()
        $text = Reset-PcWindowsUpdate
        # bits is written down before the stop that failed: it may have gone down halfway
        Assert-Equal 'stop wuauserv,start bits,start wuauserv' ($script:RpCalls -join ',') 'both started again, cryptsvc never touched'
        Assert-True (Test-Path -LiteralPath (Join-Path $script:RpRoot 'SoftwareDistribution\Download\update.cab')) 'download folder where it was'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $script:RpRoot -Directory -Filter '*.bak-*').Count 'nothing renamed'
        Assert-True ($text -like '*fake: bits will not stop*') 'the reason is shown'
    }

    Test-Case 'Windows Update reset: a file held open moves nothing, after one more try, and the services run again' {
        New-RpFolders
        $script:RpServices = @{ wuauserv = $true; bits = $false; cryptsvc = $true }
        $script:RpDependents = @()
        $held = [IO.File]::Open((Join-Path $script:RpRoot 'SoftwareDistribution\Download\update.cab'), 'Open', 'Read', 'None')
        try { $text = Reset-PcWindowsUpdate } finally { $held.Dispose() }
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $script:RpRoot -Directory -Filter '*.bak-*').Count 'nothing renamed'
        Assert-Equal 'stop wuauserv,start wuauserv' ($script:RpCalls -join ',') 'started again'
        Assert-True ($text -like ('*' + ((Get-PcText 'maintenance.updateResetFailed' -FormatArgs 'X') -replace 'X$', '') + '*')) 'says nothing was moved'
    }

    Test-Case 'Windows Update reset: catroot2 failing still starts the cryptographic service, and a service that will not start is named' {
        New-RpFolders
        Remove-Item -LiteralPath (Join-Path $script:RpRoot 'catroot2') -Recurse -Force
        Set-Content -LiteralPath (Join-Path $script:RpRoot 'catroot2') -Value 'not a folder'
        $script:RpServices = @{ wuauserv = $true; 'wuauserv-startFails' = $true; bits = $true; cryptsvc = $true }
        $script:RpDependents = @()
        $text = Reset-PcWindowsUpdate
        Assert-Equal 'stop wuauserv,stop bits,stop cryptsvc,start cryptsvc,start bits,start wuauserv' ($script:RpCalls -join ',') 'every one tried, the failing one too'
        Assert-True ($text -like ('*' + (Get-PcText 'maintenance.catrootFailed' -FormatArgs 'not a folder*'))) 'catroot2 failure shown'
        Assert-True ($text -like ('*' + (Get-PcText 'maintenance.serviceNotRestarted' -FormatArgs 'wuauserv') + '*')) 'the service that did not start is named'
    }

    Test-Case 'Windows Update reset: waits for a pending restart without stopping anything' {
        New-RpFolders
        $script:RpServices = @{ wuauserv = $true; bits = $true }
        $script:RpBusy = $true
        $text = Reset-PcWindowsUpdate
        Assert-Equal '' ($script:RpCalls -join ',') 'nothing stopped'
        Assert-Equal (Get-PcText 'maintenance.updateResetRestartFirst') $text 'says to restart first'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $script:RpRoot -Directory -Filter '*.bak-*').Count 'nothing renamed'
    }

    Test-Case 'network reset: copies the settings first, and every outcome says to restart with the same cautions' {
        $copy = Join-Path $script:RpRoot 'network-copy'
        foreach ($case in @(@(0, 0, 'maintenance.networkDone', 0), @(0, 1, 'maintenance.networkRestart', 1), @(1, 1, 'maintenance.networkRestart', 2))) {
            $script:RpCalls = @()
            $script:RpNetsh = @{ winsock = $case[0]; int = $case[1] }
            $text = Invoke-PcNetworkReset
            Assert-Equal 'copy,netsh winsock reset,netsh int ip reset,dns' ($script:RpCalls -join ',') "order for $($case[0])/$($case[1])"
            Assert-True ($text -like ('*' + (Get-PcText $case[2]) + '*')) "message for $($case[0])/$($case[1])"
            Assert-True ($text -like ('*' + (Get-PcText 'maintenance.networkCopy' -FormatArgs $copy) + '*')) 'where the copy is'
            # Only the failure lines name a netsh command
            Assert-Equal $case[3] ([regex]::Matches($text, 'netsh (winsock|int ip) reset').Count) 'failures named'
        }
        $script:RpCalls = @()
        $script:RpNetsh = @{ copyFails = $true }
        $text = Invoke-PcNetworkReset
        Assert-Equal 'copy' ($script:RpCalls -join ',') 'no copy, no reset'
        Assert-Equal (Get-PcText 'maintenance.networkNoCopy' -FormatArgs 'fake: disk full') $text 'said so'
    }

    Test-Case 'a folder is set aside by renaming, never replaced, deleted or followed through a link' {
        New-RpFolders
        $file = Join-Path $script:RpRoot 'file.txt'
        Set-Content -LiteralPath $file -Value 'x'
        $threw = $false
        try { [void](Move-PcFolderAside $file) } catch { $threw = $true }
        Assert-True ($threw -and (Test-Path -LiteralPath $file)) 'a file is refused'
        $link = Join-Path $script:RpRoot 'linked'
        $null = & cmd.exe /c mklink /J "$link" (Join-Path $script:RpRoot 'catroot2')
        if (Test-Path -LiteralPath $link) {
            $threw = $false
            try { [void](Move-PcFolderAside $link) } catch { $threw = $_.Exception.Message -like 'is a link*' }
            Assert-True ($threw -and (Test-Path -LiteralPath $link)) 'a link is left as it is'
            [IO.Directory]::Delete($link)
        }
        $target = Move-PcFolderAside (Join-Path $script:RpRoot 'catroot2')
        Assert-True ((Split-Path $target -Leaf) -match '^catroot2\.bak-\d{8}-\d{6}$') "dated name: $target"
    }

    Test-Case 'every wrapper that touches the real system checks first, and refuses in tests' {
        # Read from the source first: only a guard proven to come before anything else is then
        # called for real, so a guard moved later can't make this test reset the network
        foreach ($name in 'Invoke-PcNetsh', 'Clear-PcDnsCache', 'Save-PcNetworkSnapshot', 'Stop-PcServiceWithin', 'Start-PcServiceWithin', 'Get-PcUpdateCacheFolders') {
            $body = $script:RpSaved[$name].ToString()
            $first = @($body -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^(#|param\()' }) | Select-Object -First 1
            Assert-True ($first -like 'Assert-PcRealSystem *') "$name starts with the guard (first line: $first)"
            if ($first -notlike 'Assert-PcRealSystem *') { continue }
            $threw = $false
            try { [void](& $script:RpSaved[$name] 'PitCrewTestNoSuchService') } catch { $threw = $_.Exception.Message -like 'Refusing*' }
            Assert-True $threw "$name refuses"
        }
        Assert-True (@($script:PcMaintenanceTasks | Where-Object { $_.Id -eq 'network-reset' -or $_.Id -eq 'update-reset' }).Count -eq 2) 'both listed on the Maintenance page'
    }
} finally {
    foreach ($name in $script:RpSaved.Keys) { Set-Item -LiteralPath "function:script:$name" $script:RpSaved[$name] }
    Remove-Item -LiteralPath $script:RpRoot -Recurse -Force -ErrorAction SilentlyContinue
}
