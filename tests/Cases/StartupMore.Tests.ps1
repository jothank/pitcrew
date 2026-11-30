# Startup page: scheduled tasks, services and browser extensions (src\Modules\Startup.ps1).
# Dot-sourced by tests\Run-Tests.ps1. Tasks and services are fakes; browser profiles are folders
# made under the test data. Nothing on the PC is read for these lists or changed.

$script:SmSaved = @{}
foreach ($name in 'Get-PcScheduledTasks', 'Get-PcAutoServices', 'Test-PcUserMismatch') { $script:SmSaved[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock }
$script:SmRootsBefore = $script:PcBrowserRoots.Clone()
$script:SmRoot = Join-Path $testData 'startup-more'

function New-SmTask([string]$Path, [string]$Name, [string[]]$Triggers, [string]$Exe = 'C:\Nowhere\app.exe', [string]$State = 'Ready', [string]$ActionClass = 'MSFT_TaskExecAction') {
    $cim = { param($c) [pscustomobject]@{ CimClass = [pscustomobject]@{ CimClassName = $c } } }
    $action = & $cim $ActionClass
    $action | Add-Member -NotePropertyName Execute -NotePropertyValue $Exe
    $action | Add-Member -NotePropertyName Arguments -NotePropertyValue '--tray'
    [pscustomobject]@{ TaskPath = $Path; TaskName = $Name; State = $State; Triggers = @($Triggers | ForEach-Object { & $cim $_ }); Actions = @($action) }
}

function Set-SmJson([string]$Path, $Object) {
    New-Item -ItemType Directory -Force -Path (Split-Path $Path) | Out-Null
    [IO.File]::WriteAllText($Path, ($Object | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding $false))
}

try {
    Test-Case 'startup: lists tasks that start a program at sign-in or boot, never Windows'' own' {
        function script:Get-PcScheduledTasks {
            New-SmTask '\' 'Vendor Tray' @('MSFT_TaskLogonTrigger')
            New-SmTask '\Vendor\' 'Boot helper' @('MSFT_TaskBootTrigger', 'MSFT_TaskDailyTrigger') -State 'Disabled'
            New-SmTask '\' 'Daily updater' @('MSFT_TaskDailyTrigger')
            New-SmTask '\Microsoft\Windows\Foo\' 'Windows thing' @('MSFT_TaskLogonTrigger')
            New-SmTask '\' 'COM task' @('MSFT_TaskLogonTrigger') -ActionClass 'MSFT_TaskComHandlerAction'
        }
        $tasks = @(Get-PcStartupTasks)
        Assert-Equal 'Boot helper,Vendor Tray' (($tasks | ForEach-Object Name) -join ',') 'only logon and boot tasks that run a program, outside \Microsoft\'
        Assert-Equal 'Task|\Vendor\|Boot helper' $tasks[0].Id 'id keeps path and name'
        Assert-Equal $false $tasks[0].Enabled 'disabled task'
        Assert-Equal 'C:\Nowhere\app.exe --tray' $tasks[1].Command 'command with arguments'
        Assert-Equal $false $tasks[1].TargetExists 'missing program noticed'
    }

    Test-Case 'startup: lists automatic services that are not Microsoft''s, read only' {
        $ms = Join-Path $PSHOME 'powershell.exe'
        function script:Get-PcAutoServices {
            [pscustomobject]@{ Name = 'MsThing'; DisplayName = 'Windows thing'; PathName = "`"$ms`" -k x"; State = 'Running' }
            [pscustomobject]@{ Name = 'VendorSvc'; DisplayName = 'Vendor Service'; PathName = 'C:\Program Files\Vendor\svc.exe -service'; State = 'Stopped' }
        }
        $services = @(Get-PcStartupServices)
        Assert-Equal 'Vendor Service' (($services | ForEach-Object Name) -join ',') 'Microsoft services left out'
        Assert-Equal 'Service|VendorSvc' $services[0].Id 'id'
        Assert-Equal $false $services[0].Running 'state'
    }

    Test-Case 'startup: reads browser extensions from profile folders, without themes or built-in ones' {
        Remove-Item -LiteralPath $script:SmRoot -Recurse -Force -ErrorAction SilentlyContinue
        $local = Join-Path $script:SmRoot 'Local'
        $roaming = Join-Path $script:SmRoot 'Roaming'
        $script:PcBrowserRoots.Local = $local
        $script:PcBrowserRoots.Roaming = $roaming
        $chrome = Join-Path $local 'Google\Chrome\User Data'
        $a = 'a' * 32; $b = 'b' * 32; $c = 'c' * 32; $d = 'd' * 32
        Set-SmJson (Join-Path $chrome "Default\Extensions\$a\1.2_0\manifest.json") @{ name = '__MSG_appName__'; default_locale = 'en'; version = '1.2' }
        Set-SmJson (Join-Path $chrome "Default\Extensions\$a\1.2_0\_locales\en\messages.json") @{ AppName = @{ message = 'Tab Saver' } }
        Set-SmJson (Join-Path $chrome "Default\Extensions\$b\1_0\manifest.json") @{ name = 'Dark Theme'; version = '1'; theme = @{ colors = @{} } }
        Set-SmJson (Join-Path $chrome "Default\Extensions\$c\3_0\manifest.json") @{ name = 'Coupons'; version = '3' }
        Set-SmJson (Join-Path $chrome "Default\Extensions\$d\9_0\manifest.json") @{ name = 'Built in'; version = '9' }
        # Two versions side by side during an update: the newer one, compared as a version
        $e = 'e' * 32
        Set-SmJson (Join-Path $chrome "Default\Extensions\$e\9.0_0\manifest.json") @{ name = 'Old name'; version = '9.0' }
        Set-SmJson (Join-Path $chrome "Default\Extensions\$e\10.0_0\manifest.json") @{ name = 'New name'; version = '10.0' }
        Set-SmJson (Join-Path $chrome 'Default\Preferences') @{ extensions = @{ settings = @{ $c = @{ state = 0 }; $d = @{ location = 5 } } } }
        Set-SmJson (Join-Path $chrome "System Profile\Extensions\$a\1_0\manifest.json") @{ name = 'Not a person''s profile'; version = '1' }
        Set-SmJson (Join-Path $roaming 'Mozilla\Firefox\Profiles\x.default\extensions.json') @{ addons = @(
                @{ id = 'blocker@example'; type = 'extension'; location = 'app-profile'; active = $true; version = '5'; defaultLocale = @{ name = 'Blocker' } }
                @{ id = 'screenshots@mozilla.org'; type = 'extension'; location = 'app-system'; active = $true; version = '1' }
                @{ id = 'pt-BR@dictionaries'; type = 'dictionary'; location = 'app-profile'; active = $true; version = '1' }) }
        $ext = @(Get-PcBrowserExtensions)
        Assert-Equal 'Chrome:Coupons:False,Chrome:New name:True,Chrome:Tab Saver:True,Firefox:Blocker:True' (($ext | ForEach-Object { '{0}:{1}:{2}' -f $_.Browser, $_.Name, $_.Enabled }) -join ',') 'names, turned-off state, newest version, no theme, built-in or other profiles'
        Assert-Equal "Extension|Chrome|Default|$a" ($ext | Where-Object Name -eq 'Tab Saver').Id 'id'
        # A preferences file that is not JSON: nothing known about them, so all listed and on
        Set-Content -LiteralPath (Join-Path $chrome 'Default\Preferences') -Value '{ not json'
        Assert-Equal 'True,True,True,True' ((@(Get-PcBrowserExtensions) | Where-Object Browser -eq 'Chrome' | ForEach-Object Enabled) -join ',') 'unreadable preferences'
    }

    Test-Case 'startup: one part that cannot be read leaves the others' {
        function script:Get-PcScheduledTasks { New-SmTask '\' 'Vendor Tray' @('MSFT_TaskLogonTrigger') }
        function script:Get-PcAutoServices { throw 'fake: WMI broken' }
        function script:Test-PcUserMismatch { $false }
        $r = Get-PcStartupEntries
        Assert-Equal 'service' ($r.Failed -join ',') 'the failing part is named'
        Assert-True (@($r.Entries | Where-Object Kind -eq 'task').Count -eq 1) 'tasks still listed'
        Assert-True (@($r.Entries | Where-Object Kind -eq 'extension').Count -ge 1) 'extensions still listed'
        Assert-True (@($r.Entries | Where-Object { -not $_.Kind }).Count -eq 0) 'every entry says its kind'
        # PitCrew running as another account: that account's browsers are not the person's
        function script:Test-PcUserMismatch { $true }
        $r = Get-PcStartupEntries
        Assert-True ($r.ExtensionsSkipped -and @($r.Entries | Where-Object Kind -eq 'extension').Count -eq 0) 'extensions skipped for another account'
    }

    Test-Case 'startup: a task id outside the listed kind is refused before anything runs, in any culture' {
        function script:Get-PcScheduledTasks {
            New-SmTask '\' 'Vendor Tray' @('MSFT_TaskLogonTrigger')
            New-SmTask '\Microsoft\Windows\Defrag\' 'ScheduledDefrag' @('MSFT_TaskBootTrigger')
        }
        $ids = 'Task|\Microsoft\Windows\Defrag\|ScheduledDefrag', 'Task|\MICROSOFT\Windows\Defrag\|ScheduledDefrag', 'Task|\[M]icrosoft\Windows\Defrag\|ScheduledDefrag',
            'Task|\*\|ScheduledDefrag', 'Task|\|Microsoft\Windows\Defrag\ScheduledDefrag', 'Task|\\Microsoft\|x', 'Task|NoSlash|x', 'Task|\Vendor\|', 'Task|\|Vendor*',
            'task|\|Vendor Tray', 'Service|VendorSvc', 'Extension|Chrome|Default|abc'
        $culture = [Threading.Thread]::CurrentThread.CurrentCulture
        try {
            # Turkish: -like would see "\MICROSOFT\" as not "\Microsoft\*"
            foreach ($c in 'tr-TR', 'pt-BR') {
                [Threading.Thread]::CurrentThread.CurrentCulture = $c
                foreach ($id in $ids) {
                    $threw = $false
                    try { Set-PcStartupItemEnabled -Id $id -Enabled $false } catch { $threw = $_.Exception.Message -like 'Invalid startup item id*' }
                    Assert-True $threw "refused under ${c}: $id"
                }
            }
        } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $culture }
        $gone = $false
        try { Set-PcStartupItemEnabled -Id 'Task|\PitCrewTestNoSuchFolder\|Nothing' -Enabled $false } catch { $gone = $_.Exception.Message -eq (Get-PcText 'startup.taskGone') }
        Assert-True $gone 'a task that is not in the list is said to be gone'
        # The one listed task reaches the real switch, which refuses under the test redirect
        $refused = $false
        try { Set-PcStartupItemEnabled -Id 'Task|\|vendor tray' -Enabled $false } catch { $refused = $_.Exception.Message -like 'Refusing*' }
        Assert-True $refused 'a listed task goes to the guarded switch'
    }

    Test-Case 'startup: only local paths are looked at, never a server or a mapped network drive' {
        foreach ($p in '\\attacker\share\x.exe', '\\?\UNC\attacker\s\x.exe', '\\.\pipe\x', '\\host@80\x.exe', 'cmd.exe', 'relative\x.exe', '') {
            Assert-True (-not (Test-PcLocalPath $p)) "not local: $p"
            Assert-Equal $null (Test-PcLocalFile $p) "not looked at: $p"
        }
        Assert-True (Test-PcLocalPath (Join-Path $env:SystemRoot 'notepad.exe')) 'a local drive'
        Assert-Equal '\\attacker\s\x.exe' (Get-PcCommandExePath '\\attacker\s\x.exe -a -b') 'a server path is returned as it is, unprobed'
        function script:Get-PcScheduledTasks { New-SmTask '\' 'Remote' @('MSFT_TaskLogonTrigger') -Exe '\\attacker\s\x.exe' }
        $t = @(Get-PcStartupTasks)[0]
        Assert-True ($t.TargetExists -and -not $t.Publisher) 'not called missing, no publisher read from the server'
    }

    Test-Case 'startup: browser files are read with limits on size, count and links' {
        $big = Join-Path $script:SmRoot 'big.json'
        New-Item -ItemType Directory -Force -Path $script:SmRoot | Out-Null
        [IO.File]::WriteAllText($big, ('{"a":"' + ('x' * 2KB) + '"}'))
        Assert-True ($null -ne (Read-PcJsonShared $big 4KB)) 'under the limit'
        Assert-Equal $null (Read-PcJsonShared $big 1KB) 'over the limit'
        $local = Join-Path $script:SmRoot 'Limits\Local'
        $script:PcBrowserRoots.Local = $local
        $script:PcBrowserRoots.Roaming = Join-Path $script:SmRoot 'Limits\Roaming'
        $ext = Join-Path $local 'Google\Chrome\User Data\Default\Extensions'
        foreach ($l in 'f', 'g', 'h') { Set-SmJson (Join-Path $ext ("$($l * 32)\1_0\manifest.json")) @{ name = "Ext $l"; version = '1' } }
        # A language that is a path, not a language: the name is not looked up there
        Set-SmJson (Join-Path $ext ("$('i' * 32)\1_0\manifest.json")) @{ name = '__MSG_n__'; default_locale = '..\..\..'; version = '1' }
        $limitsBefore = $script:PcBrowserLimits.Clone()
        try {
            $script:PcBrowserLimits.Extensions = 2
            Assert-Equal 2 @(Get-PcBrowserExtensions).Count 'at most the limit of extension folders'
            $script:PcBrowserLimits.Extensions = 300
            $named = @(Get-PcBrowserExtensions | Where-Object { $_.Id -like "*$('i' * 32)" })[0]
            Assert-Equal ('i' * 32) $named.Name 'a default_locale that is a path falls back to the id'
            $script:PcBrowserLimits.Seconds = -1
            $threw = $false
            try { [void](Get-PcBrowserExtensions) } catch { $threw = $_.Exception.Message -like '*longer than*' }
            Assert-True $threw 'the time budget stops the reading'
        } finally { $script:PcBrowserLimits = $limitsBefore }
    }
} finally {
    foreach ($name in $script:SmSaved.Keys) { Set-Item -LiteralPath "function:script:$name" $script:SmSaved[$name] }
    $script:PcBrowserRoots = $script:SmRootsBefore
    Remove-Item -LiteralPath $script:SmRoot -Recurse -Force -ErrorAction SilentlyContinue
}
