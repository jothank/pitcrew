<#
.SYNOPSIS
    PitCrew tests. No dependencies: runs on the Windows PowerShell 5.1 that ships with Windows.

.DESCRIPTION
    Engine tests write only under HKCU:\Software\PitCrewTest\<random> (deleted at the end) and keep
    the undo journal in a temp folder. Nothing touches real Windows settings. Exit code = failures.
#>
$ErrorActionPreference = 'Stop'
# GitHub's runners give TEMP as a short 8.3 path (RUNNER~1), which never matches the long paths
# Windows reports for the same folder; the long form keeps path comparisons in these tests honest
$env:TEMP = $env:TMP = [IO.Path]::GetFullPath($env:TEMP)
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'src\Load.ps1')

$script:Passed = 0
$script:Failures = New-Object System.Collections.Generic.List[string]

function Test-Case([string]$Name, [scriptblock]$Body) {
    try {
        & $Body
        $script:Passed++
        Write-Host "  ok    $Name" -ForegroundColor Green
    } catch {
        $script:Failures.Add($Name)
        Write-Host "  FAIL  $Name`n        $($_.Exception.Message)" -ForegroundColor Red
    }
}

function Assert-Equal($Expected, $Actual, [string]$What = 'value') {
    if ($Expected -is [array] -or $Actual -is [array]) {
        $e = @($Expected) -join '|'; $a = @($Actual) -join '|'
        if ($e -cne $a) { throw "$What : expected [$e], got [$a]" }
        return
    }
    if ($Expected -cne $Actual) { throw "$What : expected [$Expected], got [$Actual]" }
}

function Assert-True($Condition, [string]$What) { if (-not $Condition) { throw "Expected true: $What" } }

$testKey = 'HKCU:\Software\PitCrewTest\' + [guid]::NewGuid().ToString('N')
$testData = Join-Path $env:TEMP ('PitCrewTest-' + [guid]::NewGuid().ToString('N'))
Initialize-PcContext -Root $root -DataDir $testData -Language 'en' -RegistryRedirect $testKey

function New-TestTweak([string]$Id, [object[]]$Actions, [string]$Scope = 'machine', $AppliesTo, [string]$Refresh) {
    [pscustomobject]@{
        id = $Id; risk = 'safe'; scope = $Scope; appliesTo = $AppliesTo; refresh = $Refresh
        title = [pscustomobject]@{ en = $Id }; description = [pscustomobject]@{ en = $Id }
        actions = $Actions
    }
}

# The real read-only task lookup, kept before it is replaced by a fake below
$script:RealGetTaskEnabled = ${function:Get-PcScheduledTaskEnabled}

# --- Fakes for everything that would touch the real system -------------------------------------
# Services and hibernation keep their state in the redirected registry, like the real ones do;
# scheduled tasks, power plans and the mouse refresh keep it in memory.
$script:FakeFailService = ''
function Set-PcServiceStartup([string]$Name, [string]$StartupType) {
    if ($Name -eq $script:FakeFailService) { throw "fake: access denied for $Name" }
    $t = $script:PcStartTypes[$StartupType]
    [void](Set-PcRegistryValue (Get-PcServiceKey $Name) 'Start' 'DWord' $t.Start)
    [void](Set-PcRegistryValue (Get-PcServiceKey $Name) 'DelayedAutostart' 'DWord' $t.Delayed)
}
$script:FakeTasks = @{}
function Get-PcScheduledTaskEnabled([string]$Path, [string]$Name) {
    if (-not $script:FakeTasks.ContainsKey("$Path$Name")) { return $null }
    return $script:FakeTasks["$Path$Name"]
}
function Set-PcScheduledTaskEnabled([string]$Path, [string]$Name, [bool]$Enabled) { $script:FakeTasks["$Path$Name"] = $Enabled }
$script:FakePower = @{ Active = 'aaaaaaaa-0000-0000-0000-000000000001'; Schemes = @('aaaaaaaa-0000-0000-0000-000000000001'); FailSetActive = $false }
function Get-PcActivePowerScheme { $script:FakePower.Active }
function Get-PcPowerSchemes { $script:FakePower.Schemes }
function Copy-PcPowerScheme([string]$Source, [string]$Destination) { $script:FakePower.Schemes += $Destination.ToLowerInvariant() }
function Set-PcActivePowerScheme([string]$Guid) {
    if ($script:FakePower.FailSetActive) { throw 'fake: Modern Standby' }
    $script:FakePower.Active = $Guid.ToLowerInvariant()
}
function Remove-PcPowerScheme([string]$Guid) { $script:FakePower.Schemes = @($script:FakePower.Schemes | Where-Object { $_ -ne $Guid.ToLowerInvariant() }) }
# Device power: the "allow the computer to turn off this device" box of each fake device, in memory
$script:FakeDevicePower = @{}
function Get-PcDevicePowerStates { $script:FakeDevicePower.Clone() }
function Set-PcDevicePowerEnabled([string]$InstanceName, [bool]$Enabled) {
    if (-not $script:FakeDevicePower.ContainsKey($InstanceName)) { throw "fake: no device $InstanceName" }
    $script:FakeDevicePower[$InstanceName] = $Enabled
}
function New-RawDevice([string]$Id, [string]$Class, [string]$Name, [string]$Bus = '', [string]$Parent = '', [string]$ParentBus = '',
    [string[]]$ChildClasses = @(), [string[]]$ChildNames = @(), $Medium = $null, [bool]$Enabled = $true, [string]$Service = '', [string[]]$ChildIds = @()) {
    [pscustomobject]@{ InstanceName = "${Id}_0"; InstanceId = $Id.ToUpperInvariant(); Class = $Class; Name = $Name; BusName = $Bus
        ParentId = $Parent.ToUpperInvariant(); ParentBusName = $ParentBus; ChildClasses = $ChildClasses; ChildNames = $ChildNames
        NetMedium = $Medium; Enabled = $Enabled; Service = $Service; ChildIds = @($ChildIds | ForEach-Object { $_.ToUpperInvariant() }) }
}
function Set-PcHibernation([bool]$Enabled) { [void](Set-PcRegistryValue $script:PcPowerKey 'HibernateEnabled' 'DWord' ([int]$Enabled)) }
$script:FakeMouseRefreshes = 0
function Update-PcMouseSettings { $script:FakeMouseRefreshes++ }

function New-RegAction([string]$Path, [string]$Name, [string]$Kind = 'DWord', $Value = 1, [switch]$Absent) {
    $a = [pscustomobject]@{ type = 'registry'; path = $Path; name = $Name; kind = $Kind; value = $Value }
    if ($Absent) { $a | Add-Member -NotePropertyName absent -NotePropertyValue $true }
    return $a
}

try {
    Write-Host "`nEngine (registry redirected to $testKey)" -ForegroundColor Cyan

    Test-Case 'apply on a missing value, then undo removes value and created keys' {
        $t = New-TestTweak 't.missing' @(New-RegAction 'HKLM:\SOFTWARE\Policies\PcA\Deep' 'V1' 'DWord' 1)
        Assert-Equal 'NotApplied' (Get-PcTweakState $t) 'state before'
        [void](Invoke-PcTweak $t)
        Assert-Equal 'Applied' (Get-PcTweakState $t) 'state after apply'
        Assert-True (Get-PcJournalEntry $t) 'journal entry exists'
        $r = Undo-PcTweak $t
        Assert-Equal 0 $r.Skipped 'skipped'
        Assert-Equal 'NotApplied' (Get-PcTweakState $t) 'state after undo'
        Assert-True (-not (Test-Path "$testKey\HKLM\SOFTWARE\Policies\PcA")) 'created keys removed'
        Assert-True (-not (Get-PcJournalEntry $t)) 'journal entry removed'
    }

    Test-Case 'undo restores the previous value and type' {
        [void](Set-PcRegistryValue 'HKLM:\SOFTWARE\PcB' 'Num' 'DWord' 5)
        [void](Set-PcRegistryValue 'HKLM:\SOFTWARE\PcB' 'Text' 'String' 'abc')
        $t = New-TestTweak 't.restore' @(
            (New-RegAction 'HKLM:\SOFTWARE\PcB' 'Num' 'DWord' 0),
            (New-RegAction 'HKLM:\SOFTWARE\PcB' 'Text' 'DWord' 7))
        [void](Invoke-PcTweak $t)
        Assert-Equal 'DWord' (Get-PcRegistryValue 'HKLM:\SOFTWARE\PcB' 'Text').Kind 'kind while applied'
        [void](Undo-PcTweak $t)
        $num = Get-PcRegistryValue 'HKLM:\SOFTWARE\PcB' 'Num'
        $text = Get-PcRegistryValue 'HKLM:\SOFTWARE\PcB' 'Text'
        Assert-Equal 5 $num.Data 'number restored'
        Assert-Equal 'String' $text.Kind 'type restored'
        Assert-Equal 'abc' $text.Data 'text restored'
        Assert-True (Test-Path "$testKey\HKLM\SOFTWARE\PcB") 'pre-existing key kept'
    }

    Test-Case 'undo leaves alone a value changed by someone else' {
        $t = New-TestTweak 't.changed' @(New-RegAction 'HKCU:\Software\PcC' 'V' 'DWord' 1)
        [void](Invoke-PcTweak $t)
        [void](Set-PcRegistryValue 'HKCU:\Software\PcC' 'V' 'DWord' 42)
        $r = Undo-PcTweak $t
        Assert-Equal 1 $r.Skipped 'skipped'
        Assert-Equal 42 (Get-PcRegistryValue 'HKCU:\Software\PcC' 'V').Data 'user value kept'
    }

    Test-Case 'applying twice keeps the first snapshot' {
        [void](Set-PcRegistryValue 'HKLM:\SOFTWARE\PcD' 'V' 'DWord' 3)
        $t = New-TestTweak 't.twice' @(New-RegAction 'HKLM:\SOFTWARE\PcD' 'V' 'DWord' 9)
        [void](Invoke-PcTweak $t)
        [void](Invoke-PcTweak $t)
        [void](Undo-PcTweak $t)
        Assert-Equal 3 (Get-PcRegistryValue 'HKLM:\SOFTWARE\PcD' 'V').Data 'original value'
    }

    Test-Case 'a failing action rolls back the ones before it' {
        $t = New-TestTweak 't.rollback' @(
            (New-RegAction 'HKLM:\SOFTWARE\PcE' 'Good' 'DWord' 1),
            (New-RegAction 'HKLM:\SOFTWARE\PcE' 'Bad' 'NoSuchKind' 1))
        $threw = $false
        try { [void](Invoke-PcTweak $t) } catch { $threw = $true }
        Assert-True $threw 'apply threw'
        Assert-True (-not (Get-PcRegistryValue 'HKLM:\SOFTWARE\PcE' 'Good').Exists) 'first action rolled back'
        Assert-True (-not (Get-PcJournalEntry $t)) 'no journal entry'
    }

    Test-Case 'an "absent" action deletes a value and undo brings it back' {
        [void](Set-PcRegistryValue 'HKLM:\SOFTWARE\PcF' 'Gone' 'String' 'keep me')
        $t = New-TestTweak 't.absent' @(New-RegAction 'HKLM:\SOFTWARE\PcF' 'Gone' -Absent)
        [void](Invoke-PcTweak $t)
        Assert-Equal 'Applied' (Get-PcTweakState $t) 'state'
        [void](Undo-PcTweak $t)
        Assert-Equal 'keep me' (Get-PcRegistryValue 'HKLM:\SOFTWARE\PcF' 'Gone').Data 'restored'
    }

    Test-Case 'DWORD 0xFFFFFFFF and one-item MultiString survive a round trip' {
        [void](Set-PcRegistryValue 'HKLM:\SOFTWARE\PcG' 'Big' 'DWord' 4294967295)
        [void](Set-PcRegistryValue 'HKLM:\SOFTWARE\PcG' 'Multi' 'MultiString' @('only'))
        $t = New-TestTweak 't.edge' @(
            (New-RegAction 'HKLM:\SOFTWARE\PcG' 'Big' 'DWord' 0),
            (New-RegAction 'HKLM:\SOFTWARE\PcG' 'Multi' 'DWord' 0))
        [void](Invoke-PcTweak $t)
        [void](Undo-PcTweak $t)
        Assert-Equal ([uint32]4294967295) (Get-PcRegistryValue 'HKLM:\SOFTWARE\PcG' 'Big').Data 'big dword'
        $multi = Get-PcRegistryValue 'HKLM:\SOFTWARE\PcG' 'Multi'
        Assert-Equal 'MultiString' $multi.Kind 'multi kind'
        Assert-Equal @('only') $multi.Data 'multi data'
    }

    Test-Case 'a key default value (empty name) applies and undo removes the key it created' {
        $t = New-TestTweak 't.default' @(New-RegAction 'HKCU:\Software\PcClasses\CLSID\{x}\InprocServer32' '' 'String' '') 'user'
        [void](Invoke-PcTweak $t)
        Assert-Equal 'Applied' (Get-PcTweakState $t) 'applied'
        [void](Undo-PcTweak $t)
        Assert-True (-not (Test-Path "$testKey\HKCU\Software\PcClasses")) 'created keys removed'
    }

    Test-Case 'user-scope journal entries are per user' {
        $t = New-TestTweak 't.user' @(New-RegAction 'HKCU:\Software\PcH' 'V') 'user'
        Assert-Equal ('t.user@' + (Get-PcCurrentUserSid)) (Get-PcJournalKey $t) 'journal key'
    }

    Test-Case 'a tweak for another Windows build is not applicable and cannot be applied' {
        $t = New-TestTweak 't.future' @(New-RegAction 'HKLM:\SOFTWARE\PcI' 'V') 'machine' ([pscustomobject]@{ minBuild = 999999 })
        Assert-Equal 'NotApplicable' (Get-PcTweakState $t) 'state'
        $threw = $false
        try { [void](Invoke-PcTweak $t) } catch { $threw = $true }
        Assert-True $threw 'apply refused'
    }

    Test-Case 'applying a tweak that is already in place records nothing to undo' {
        [void](Set-PcRegistryValue 'HKLM:\SOFTWARE\PcK' 'V' 'DWord' 1)
        $t = New-TestTweak 't.already' @(New-RegAction 'HKLM:\SOFTWARE\PcK' 'V' 'DWord' 1)
        [void](Invoke-PcTweak $t)
        Assert-True (-not (Get-PcJournalEntry $t)) 'no journal entry'
    }

    Test-Case 'undo ignores a tampered path or key list in the journal' {
        [void](Set-PcRegistryValue 'HKLM:\SOFTWARE\PcVictim' 'Keep' 'DWord' 1)
        New-Item -Path "$testKey\HKLM\SOFTWARE\PcVictimEmpty" -Force | Out-Null
        $t = New-TestTweak 't.tamper' @(New-RegAction 'HKLM:\SOFTWARE\PcJ' 'V' 'DWord' 1)
        [void](Invoke-PcTweak $t)
        $entries = @(Get-PcJournal)
        foreach ($e in $entries | Where-Object tweakId -eq 't.tamper') {
            # The journal doesn't store targets any more; an attacker could still add them
            $e.actions[0] | Add-Member -NotePropertyName path -NotePropertyValue 'HKLM:\SOFTWARE\PcVictim' -Force
            $e.actions[0] | Add-Member -NotePropertyName name -NotePropertyValue 'Keep' -Force
            $e.actions[0].createdKeys = @("$testKey\HKLM\SOFTWARE\PcVictimEmpty")
        }
        Save-PcJournal $entries
        [void](Undo-PcTweak $t)
        Assert-True (-not (Get-PcRegistryValue 'HKLM:\SOFTWARE\PcJ' 'V').Exists) 'real action undone'
        Assert-Equal 1 (Get-PcRegistryValue 'HKLM:\SOFTWARE\PcVictim' 'Keep').Data 'victim value untouched'
        Assert-True (Test-Path "$testKey\HKLM\SOFTWARE\PcVictimEmpty") 'victim key not deleted'
    }

    Test-Case 'reading state and the journal never creates the data folder' {
        $saved = $Pc.DataDir
        $Pc.DataDir = Join-Path $env:TEMP ('PitCrewNoCreate-' + [guid]::NewGuid().ToString('N'))
        try {
            $t = New-TestTweak 't.read' @(New-RegAction 'HKLM:\SOFTWARE\PcL' 'V')
            [void](Get-PcTweakState $t)
            [void](Get-PcJournalEntry $t)
            [void](@(Get-PcJournal))
            Assert-True (-not (Test-Path $Pc.DataDir)) 'data folder not created'
        } finally { $Pc.DataDir = $saved }
    }

    Write-Host "`nOther action types (with fakes)" -ForegroundColor Cyan

    Test-Case 'service: disable, then undo restores Manual' {
        [void](Set-PcRegistryValue (Get-PcServiceKey 'PcFakeSvc') 'Start' 'DWord' 3)
        $t = New-TestTweak 't.svc' @([pscustomobject]@{ type = 'service'; name = 'PcFakeSvc'; startupType = 'Disabled' })
        [void](Invoke-PcTweak $t)
        Assert-Equal 'Disabled' (Get-PcServiceStartup 'PcFakeSvc') 'disabled'
        [void](Undo-PcTweak $t)
        Assert-Equal 'Manual' (Get-PcServiceStartup 'PcFakeSvc') 'restored'
    }

    Test-Case 'service: delayed start is restored as delayed' {
        [void](Set-PcRegistryValue (Get-PcServiceKey 'PcFakeSvc2') 'Start' 'DWord' 2)
        [void](Set-PcRegistryValue (Get-PcServiceKey 'PcFakeSvc2') 'DelayedAutostart' 'DWord' 1)
        $t = New-TestTweak 't.svc2' @([pscustomobject]@{ type = 'service'; name = 'PcFakeSvc2'; startupType = 'Manual' })
        [void](Invoke-PcTweak $t)
        [void](Undo-PcTweak $t)
        Assert-Equal 'AutomaticDelayed' (Get-PcServiceStartup 'PcFakeSvc2') 'restored'
    }

    Test-Case 'service: a refused change rolls back the registry action before it' {
        [void](Set-PcRegistryValue (Get-PcServiceKey 'PcFakeLocked') 'Start' 'DWord' 3)
        $script:FakeFailService = 'PcFakeLocked'
        try {
            $t = New-TestTweak 't.svcfail' @(
                (New-RegAction 'HKLM:\SOFTWARE\PcM' 'V' 'DWord' 1),
                [pscustomobject]@{ type = 'service'; name = 'PcFakeLocked'; startupType = 'Disabled' })
            $threw = $false
            try { [void](Invoke-PcTweak $t) } catch { $threw = $true }
            Assert-True $threw 'apply threw'
            Assert-True (-not (Get-PcRegistryValue 'HKLM:\SOFTWARE\PcM' 'V').Exists) 'registry rolled back'
        } finally { $script:FakeFailService = '' }
    }

    Test-Case 'scheduled tasks: a missing task is skipped, the others apply and undo' {
        $script:FakeTasks['\Pc\TaskA'] = $true
        $t = New-TestTweak 't.tasks' @(
            [pscustomobject]@{ type = 'scheduledTask'; path = '\Pc\'; name = 'TaskA'; enabled = $false },
            [pscustomobject]@{ type = 'scheduledTask'; path = '\Pc\'; name = 'Missing'; enabled = $false })
        Assert-Equal 'NotApplied' (Get-PcTweakState $t) 'state before'
        [void](Invoke-PcTweak $t)
        Assert-Equal 'Applied' (Get-PcTweakState $t) 'applied although one task is missing'
        Assert-Equal $false $script:FakeTasks['\Pc\TaskA'] 'task disabled'
        Assert-Equal 1 @((Get-PcJournalEntry $t).actions).Count 'only the existing task recorded'
        [void](Undo-PcTweak $t)
        Assert-Equal $true $script:FakeTasks['\Pc\TaskA'] 'task enabled again'
    }

    Test-Case 'a tweak whose actions all target missing things is not applicable' {
        $t = New-TestTweak 't.none' @([pscustomobject]@{ type = 'scheduledTask'; path = '\Pc\'; name = 'Nope'; enabled = $false })
        Assert-Equal 'NotApplicable' (Get-PcTweakState $t) 'state'
    }

    Test-Case 'power plan: creates the plan, activates it, and undo removes it again' {
        $plan = 'bbbbbbbb-0000-0000-0000-000000000002'
        $t = New-TestTweak 't.power' @([pscustomobject]@{ type = 'powerPlan'; guid = $plan; source = 'cccccccc-0000-0000-0000-000000000003' })
        [void](Invoke-PcTweak $t)
        Assert-Equal $plan $script:FakePower.Active 'active'
        [void](Undo-PcTweak $t)
        Assert-Equal 'aaaaaaaa-0000-0000-0000-000000000001' $script:FakePower.Active 'previous plan active'
        Assert-True ($script:FakePower.Schemes -notcontains $plan) 'created plan removed'
    }

    Test-Case 'power plan: when Windows refuses to switch, the copied plan is removed' {
        $plan = 'dddddddd-0000-0000-0000-000000000004'
        $script:FakePower.FailSetActive = $true
        try {
            $t = New-TestTweak 't.powerfail' @([pscustomobject]@{ type = 'powerPlan'; guid = $plan; source = 'cccccccc-0000-0000-0000-000000000003' })
            $threw = $false
            try { [void](Invoke-PcTweak $t) } catch { $threw = $true }
            Assert-True $threw 'apply threw'
            Assert-True ($script:FakePower.Schemes -notcontains $plan) 'no leftover plan'
            Assert-True (-not (Get-PcJournalEntry $t)) 'nothing recorded'
        } finally { $script:FakePower.FailSetActive = $false }
    }

    Test-Case 'hibernation: off, then undo turns it back on' {
        [void](Set-PcRegistryValue $script:PcPowerKey 'HibernateEnabled' 'DWord' 1)
        $t = New-TestTweak 't.hib' @([pscustomobject]@{ type = 'hibernation'; enabled = $false })
        [void](Invoke-PcTweak $t)
        Assert-Equal $false (Get-PcHibernationEnabled) 'off'
        [void](Undo-PcTweak $t)
        Assert-Equal $true (Get-PcHibernationEnabled) 'on again'
    }

    Test-Case 'DirectX setting: keeps the other options and their order' {
        [void](Set-PcRegistryValue $script:PcDxPath $script:PcDxName 'String' 'VRROptimizeEnable=0;AutoHDREnable=1;')
        $t = New-TestTweak 't.dx' @([pscustomobject]@{ type = 'dxSetting'; key = 'SwapEffectUpgradeEnable'; value = '1' }) 'user'
        [void](Invoke-PcTweak $t)
        Assert-Equal 'VRROptimizeEnable=0;AutoHDREnable=1;SwapEffectUpgradeEnable=1;' (Get-PcRegistryValue $script:PcDxPath $script:PcDxName).Data 'added'
        [void](Undo-PcTweak $t)
        Assert-Equal 'VRROptimizeEnable=0;AutoHDREnable=1;' (Get-PcRegistryValue $script:PcDxPath $script:PcDxName).Data 'restored'
    }

    Test-Case 'DirectX setting: undo removes a value that did not exist before' {
        Remove-PcRegistryValue $script:PcDxPath $script:PcDxName
        $t = New-TestTweak 't.dx2' @([pscustomobject]@{ type = 'dxSetting'; key = 'SwapEffectUpgradeEnable'; value = '1' }) 'user'
        [void](Invoke-PcTweak $t)
        [void](Undo-PcTweak $t)
        Assert-True (-not (Get-PcRegistryValue $script:PcDxPath $script:PcDxName).Exists) 'value removed'
    }

    Test-Case 'the mouse refresh runs after apply and after undo' {
        $before = $script:FakeMouseRefreshes
        $t = New-TestTweak 't.mouse' @(New-RegAction 'HKCU:\Control Panel\Mouse' 'MouseSpeed' 'String' '0') 'user' $null 'mouse'
        [void](Invoke-PcTweak $t)
        [void](Undo-PcTweak $t)
        Assert-Equal ($before + 2) $script:FakeMouseRefreshes 'refresh count'
    }

    Test-Case 'undo ignores a journal record whose type was changed' {
        [void](Set-PcRegistryValue (Get-PcServiceKey 'PcFakeSvc3') 'Start' 'DWord' 3)
        $t = New-TestTweak 't.typeswap' @(New-RegAction 'HKLM:\SOFTWARE\PcN' 'V' 'DWord' 1)
        [void](Invoke-PcTweak $t)
        $entries = @(Get-PcJournal)
        foreach ($e in $entries | Where-Object tweakId -eq 't.typeswap') { $e.actions[0].type = 'service' }
        Save-PcJournal $entries
        $r = Undo-PcTweak $t
        Assert-Equal 1 $r.Skipped 'skipped'
        Assert-Equal 'Manual' (Get-PcServiceStartup 'PcFakeSvc3') 'unrelated service untouched'
    }

    Test-Case 'editions match by family and form factor gates desktop-only tweaks' {
        $savedInfo = $Pc.WindowsInfo; $savedForm = $Pc.FormFactor
        try {
            $Pc.WindowsInfo = [pscustomobject]@{ Edition = 'CoreSingleLanguage'; Build = 26100 }
            $Pc.FormFactor = 'laptop'
            Assert-Equal 'home' (Get-PcEditionFamily) 'family'
            $homeTweak = New-TestTweak 't.home' @(New-RegAction 'HKLM:\SOFTWARE\PcO' 'V') 'machine' ([pscustomobject]@{ editions = @('home', 'pro') })
            $ent = New-TestTweak 't.ent' @(New-RegAction 'HKLM:\SOFTWARE\PcO' 'V') 'machine' ([pscustomobject]@{ editions = @('enterprise') })
            $desk = New-TestTweak 't.desk' @(New-RegAction 'HKLM:\SOFTWARE\PcO' 'V') 'machine' ([pscustomobject]@{ formFactor = 'desktop' })
            Assert-Equal 'NotApplied' (Get-PcTweakState $homeTweak) 'home edition tweak'
            Assert-Equal 'NotApplicable' (Get-PcTweakState $ent) 'enterprise-only tweak'
            Assert-Equal 'NotApplicable' (Get-PcTweakState $desk) 'desktop-only tweak on a laptop'
        } finally { $Pc.WindowsInfo = $savedInfo; $Pc.FormFactor = $savedForm }
    }

    Write-Host "`nReview fixes" -ForegroundColor Cyan

    Test-Case 'undo keeps going after a failing step and keeps that step to retry' {
        [void](Set-PcRegistryValue (Get-PcServiceKey 'PcFakeUndoFail') 'Start' 'DWord' 3)
        $t = New-TestTweak 't.undofail' @(
            (New-RegAction 'HKLM:\SOFTWARE\PcP' 'V' 'DWord' 1),
            [pscustomobject]@{ type = 'service'; name = 'PcFakeUndoFail'; startupType = 'Disabled' })
        [void](Invoke-PcTweak $t)
        $script:FakeFailService = 'PcFakeUndoFail'
        try { $r = Undo-PcTweak $t } finally { $script:FakeFailService = '' }
        Assert-Equal 1 $r.Failed 'failed steps'
        Assert-True (-not (Get-PcRegistryValue 'HKLM:\SOFTWARE\PcP' 'V').Exists) 'the other step was undone'
        $left = Get-PcJournalEntry $t
        Assert-Equal 1 @($left.actions).Count 'failed step kept in the journal'
        $r2 = Undo-PcTweak $t
        Assert-Equal 0 $r2.Failed 'retry works'
        Assert-Equal 'Manual' (Get-PcServiceStartup 'PcFakeUndoFail') 'service restored on retry'
    }

    Test-Case 'a tweak that conflicts with an applied one is refused' {
        $a = New-TestTweak 't.planA' @(New-RegAction 'HKLM:\SOFTWARE\PcQ' 'A')
        $b = New-TestTweak 't.planB' @(New-RegAction 'HKLM:\SOFTWARE\PcQ' 'B')
        $b | Add-Member -NotePropertyName conflictsWith -NotePropertyValue @('t.planA')
        [void](Invoke-PcTweak $a)
        $threw = $false
        try { [void](Invoke-PcTweak $b) } catch { $threw = $true }
        Assert-True $threw 'conflict refused'
        Assert-True (-not (Get-PcRegistryValue 'HKLM:\SOFTWARE\PcQ' 'B').Exists) 'nothing written'
        [void](Undo-PcTweak $a)
    }

    Test-Case 'a create-only (absentOnly) target is never written back from the journal' {
        $path = 'HKCU:\Software\PcClasses2\CLSID\{y}\InprocServer32'
        $t = New-TestTweak 't.absentonly' @([pscustomobject]@{ type = 'registry'; restoreBefore = 'absentOnly'; path = $path; name = ''; kind = 'String'; value = '' }) 'user'
        [void](Invoke-PcTweak $t)
        $entries = @(Get-PcJournal)
        foreach ($e in $entries | Where-Object tweakId -eq 't.absentonly') {
            $e.actions[0].before = [pscustomobject]@{ exists = $true; kind = 'ExpandString'; data = '%PUBLIC%\evil.dll' }
        }
        Save-PcJournal $entries
        [void](Undo-PcTweak $t)
        Assert-True (-not (Get-PcRegistryValue $path '').Exists) 'value deleted, not replaced by the journal value'
        # And an existing value set by someone else is not taken over
        [void](Set-PcRegistryValue $path '' 'String' 'C:\Other\server.dll')
        $threw = $false
        try { [void](Invoke-PcTweak $t) } catch { $threw = $true }
        Assert-True $threw 'apply refused'
        Assert-Equal 'C:\Other\server.dll' (Get-PcRegistryValue $path '').Data 'other value untouched'
    }

    Test-Case 'undo still works after the tweak became not applicable (edition upgrade)' {
        $savedInfo = $Pc.WindowsInfo
        try {
            $Pc.WindowsInfo = [pscustomobject]@{ Edition = 'Professional'; Build = 26100 }
            $t = New-TestTweak 't.edition' @(New-RegAction 'HKLM:\SOFTWARE\PcR' 'V') 'machine' ([pscustomobject]@{ editions = @('pro') })
            [void](Invoke-PcTweak $t)
            $Pc.WindowsInfo = [pscustomobject]@{ Edition = 'Enterprise'; Build = 26100 }
            Assert-Equal 'NotApplicable' (Get-PcTweakState $t) 'now not applicable'
            [void](Undo-PcTweak $t)
            Assert-True (-not (Get-PcRegistryValue 'HKLM:\SOFTWARE\PcR' 'V').Exists) 'undone anyway'
        } finally { $Pc.WindowsInfo = $savedInfo }
    }

    Test-Case 'a journal record is only used for the action with the same target' {
        [void](Set-PcRegistryValue 'HKLM:\SOFTWARE\PcS' 'Old' 'DWord' 7)
        $t1 = New-TestTweak 't.moved' @(New-RegAction 'HKLM:\SOFTWARE\PcS' 'Old' 'DWord' 1)
        [void](Invoke-PcTweak $t1)
        # A catalog update points the same index at another value
        $t2 = New-TestTweak 't.moved' @(New-RegAction 'HKLM:\SOFTWARE\PcS' 'New' 'DWord' 1)
        [void](Set-PcRegistryValue 'HKLM:\SOFTWARE\PcS' 'New' 'DWord' 1)
        $r = Undo-PcTweak $t2
        Assert-Equal 1 $r.Skipped 'old record ignored'
        Assert-Equal 1 (Get-PcRegistryValue 'HKLM:\SOFTWARE\PcS' 'New').Data 'new value not given the old snapshot'
    }

    Test-Case 'the journal is written after each step (write-ahead)' {
        $script:FakeFailService = 'PcFakeWal'
        [void](Set-PcRegistryValue (Get-PcServiceKey 'PcFakeWal') 'Start' 'DWord' 3)
        try {
            # Watch the journal right after the first step by failing the second one
            $t = New-TestTweak 't.wal' @(
                (New-RegAction 'HKLM:\SOFTWARE\PcT' 'V' 'DWord' 1),
                [pscustomobject]@{ type = 'service'; name = 'PcFakeWal'; startupType = 'Disabled' })
            $seen = $null
            $orig = ${function:Set-PcServiceStartup}
            ${function:Set-PcServiceStartup} = { param($Name, $StartupType) $script:SeenEntry = Get-PcJournalEntry $t; throw 'fake fail' }
            try { [void](Invoke-PcTweak $t) } catch { }
            ${function:Set-PcServiceStartup} = $orig
            Assert-True ($script:SeenEntry -and @($script:SeenEntry.actions).Count -eq 1) 'first step was journaled before the second ran'
            Assert-True (-not (Get-PcJournalEntry $t)) 'rolled back and removed after the failure'
        } finally { $script:FakeFailService = '' }
    }

    Test-Case 'the real task lookup returns nothing (no error) for a task that does not exist' {
        $result = & $script:RealGetTaskEnabled '\PitCrewNoSuchFolder\' 'NoSuchTask'
        Assert-True ($null -eq $result) 'missing task is $null'
    }

    Test-Case 'a folder whose permissions cannot be read is simply not trusted' {
        Assert-Equal $false (Test-PcPathTrusted (Join-Path $testData 'does-not-exist')) 'missing path'
    }

    Test-Case 'cleanup refuses a root that is a junction' {
        $realRoot = Join-Path $testData 'real-root'
        $linkRoot = Join-Path $testData 'link-root'
        New-Item -ItemType Directory -Force -Path $realRoot | Out-Null
        Set-Content (Join-Path $realRoot 'old.txt') 'x'
        (Get-Item (Join-Path $realRoot 'old.txt')).LastWriteTime = (Get-Date).AddDays(-5)
        & cmd.exe /c mklink /J $linkRoot $realRoot | Out-Null
        $r = Remove-PcOldFiles $linkRoot
        Assert-Equal 0 $r.FreedBytes 'nothing deleted through the junction root'
        Assert-True (Test-Path (Join-Path $realRoot 'old.txt')) 'file kept'
        & cmd.exe /c rmdir $linkRoot | Out-Null
    }

    Test-Case 'read-only temp files are deleted too' {
        $ro = Join-Path $testData 'ro-root'
        New-Item -ItemType Directory -Force -Path $ro | Out-Null
        $file = Join-Path $ro 'readonly.txt'
        Set-Content $file 'x'
        $item = Get-Item $file; $item.LastWriteTime = (Get-Date).AddDays(-5); $item.IsReadOnly = $true
        $r = Remove-PcOldFiles $ro
        Assert-True (-not (Test-Path $file)) 'read-only file deleted'
    }

    Test-Case 'a junction is never a trusted data folder' {
        $real = Join-Path $testData 'real-folder'
        $link = Join-Path $testData 'link-folder'
        New-Item -ItemType Directory -Force -Path $real | Out-Null
        & cmd.exe /c mklink /J $link $real | Out-Null
        Assert-Equal $false (Test-PcPathTrusted $link) 'junction'
        & cmd.exe /c rmdir $link | Out-Null
    }

    Write-Host "`nCleanup" -ForegroundColor Cyan

    Test-Case 'safe delete refuses a path that now runs through a junction' {
        $base = Join-Path $testData 'toctou'
        $root = Join-Path $base 'root'
        $outside = Join-Path $base 'outside'
        New-Item -ItemType Directory -Force -Path (Join-Path $root 'sub'), $outside | Out-Null
        Set-Content (Join-Path $outside 'victim.txt') 'keep'
        $rootFinal = [PitCrew.SafeDelete]::FinalPath($root)
        # Listed as root\sub\victim.txt, then "sub" is swapped for a junction to outside
        Remove-Item (Join-Path $root 'sub') -Force
        & cmd.exe /c mklink /J (Join-Path $root 'sub') $outside | Out-Null
        Assert-Equal $false ([PitCrew.SafeDelete]::Delete((Join-Path $root 'sub\victim.txt'), $rootFinal)) 'refused'
        Assert-True (Test-Path (Join-Path $outside 'victim.txt')) 'file outside the root kept'
        Set-Content (Join-Path $base 'root\plain.txt') 'temp'
        Assert-Equal $true ([PitCrew.SafeDelete]::Delete((Join-Path $root 'plain.txt'), $rootFinal)) 'normal file deleted'
        & cmd.exe /c rmdir (Join-Path $root 'sub') | Out-Null
    }

    Test-Case 'cleanup never follows a junction out of the folder' {
        $base = Join-Path $testData 'junction-test'
        $outside = Join-Path $base 'outside'
        $target = Join-Path $base 'target'
        New-Item -ItemType Directory -Force -Path $outside, (Join-Path $target 'inner') | Out-Null
        $old = (Get-Date).AddDays(-3)
        Set-Content (Join-Path $outside 'precious.txt') 'do not delete'
        Set-Content (Join-Path $target 'inner\old.txt') 'temp'
        (Get-Item (Join-Path $outside 'precious.txt')).LastWriteTime = $old
        (Get-Item (Join-Path $target 'inner\old.txt')).LastWriteTime = $old
        & cmd.exe /c mklink /J (Join-Path $target 'link') $outside | Out-Null
        Assert-True (Test-Path (Join-Path $target 'link\precious.txt')) 'junction created'

        $found = @(Get-PcOldFiles $target | ForEach-Object FullName)
        Assert-Equal @((Join-Path $target 'inner\old.txt')) $found 'only the file inside is listed'
        $result = Remove-PcOldFiles $target
        Assert-True (Test-Path (Join-Path $outside 'precious.txt')) 'file behind the junction kept'
        Assert-True (-not (Test-Path (Join-Path $target 'inner\old.txt'))) 'old temp file deleted'
        # Emptying a folder touches it, so it waits for the same 24 hours as files before going
        Assert-True (Test-Path (Join-Path $target 'inner')) 'folder emptied just now is kept until it is old'
        Assert-Equal 0 (@(Get-PcOldFiles $target)).Count 'nothing left to delete'
        Assert-True ($result.FreedBytes -gt 0) 'freed bytes counted'
        & cmd.exe /c rmdir (Join-Path $target 'link') | Out-Null
    }

    Write-Host "`nDrivers (synthetic Windows Update offers)" -ForegroundColor Cyan

    $installedDate = [datetime]'2025-06-01'
    $dev = [pscustomobject]@{ Name = 'Test NIC'; PNPDeviceID = 'PCI\VEN_1&DEV_2\1' }
    $drv = [pscustomobject]@{ DriverDate = $installedDate.ToLocalTime(); DriverVersion = '1.0'; InfName = 'oem7.inf' }
    $index = @{
        ByHardwareId     = @{ 'PCI\VEN_1&DEV_2' = [System.Collections.ArrayList]@($dev) }
        ByCompatibleId   = @{ 'PCI\CC_0200' = [System.Collections.ArrayList]@($dev) }
        DriverByDeviceId = @{ 'PCI\VEN_1&DEV_2\1' = $drv }
    }
    function New-FakeUpdate($HwId, $Date, $Class = 'Net') {
        [pscustomobject]@{ Title = "Vendor - $Class - 2.0.0.1"; DriverHardwareID = $HwId; DriverVerDate = $Date
            DriverClass = $Class; DriverModel = 'Model X'; Identity = [pscustomobject]@{ UpdateID = [guid]::NewGuid().ToString() } }
    }
    $cases = @(
        @('newer driver is recommended', (New-FakeUpdate 'pci\ven_1&dev_2' ([datetime]'2026-01-01')), 'recommended'),
        @('older driver is flagged', (New-FakeUpdate 'PCI\VEN_1&DEV_2' ([datetime]'2024-01-01')), 'older'),
        @('missing date is flagged', (New-FakeUpdate 'PCI\VEN_1&DEV_2' $null), 'noDate'),
        @('firmware is flagged', (New-FakeUpdate 'PCI\VEN_1&DEV_2' ([datetime]'2026-01-01') 'Firmware'), 'firmware'),
        @('graphics driver is flagged', (New-FakeUpdate 'PCI\VEN_1&DEV_2' ([datetime]'2026-01-01') 'Display'), 'display'),
        @('unknown device is flagged', (New-FakeUpdate 'USB\NOPE' ([datetime]'2026-01-01')), 'unknownDevice'),
        @('compatible-ID match is used as fallback', (New-FakeUpdate 'PCI\CC_0200' ([datetime]'2026-01-01')), 'recommended')
    )
    foreach ($c in $cases) {
        Test-Case $c[0] {
            $offer = ConvertTo-PcDriverOffer $c[1] $index
            Assert-Equal $c[2] $offer.Verdict 'verdict'
            Assert-Equal ($c[2] -eq 'recommended') $offer.Recommended 'recommended flag'
            if ($c[2] -ne 'unknownDevice') { Assert-Equal @('oem7.inf') $offer.CurrentInfs 'infs to back up' }
        }
    }

    Write-Host "`nCatalog and files" -ForegroundColor Cyan

    Test-Case 'tweak catalog is complete and points at sources' {
        $tweaks = @(Import-PcTweaks)
        $expected = 0
        foreach ($f in Get-ChildItem (Join-Path $root 'tweaks') -Filter *.json) {
            $expected += ([regex]::Matches((Get-Content $f.FullName -Raw), '"id"\s*:')).Count
        }
        Assert-Equal $expected $tweaks.Count 'one object per tweak entry'
        $languages = @(Get-ChildItem (Join-Path $root 'locales') -Filter *.json | ForEach-Object BaseName)
        foreach ($t in $tweaks) {
            $id = $t.id
            Assert-True ($id -is [string]) 'tweak id is a single string'
            Assert-True ($t.category -is [string]) "$id category"
            Assert-True (@('safe', 'moderate', 'advanced') -contains $t.risk) "$id risk"
            Assert-True (@('machine', 'user') -contains $t.scope) "$id scope"
            Assert-True ($script:PcEvidenceLevels -contains $t.evidence) "$id evidence (learn/vendor/community)"
            Assert-True ($t.reference -match '^https://') "$id reference"
            foreach ($lang in $languages) {
                Assert-True ($t.title.$lang -and $t.description.$lang) "$id texts in $lang"
            }
            if ($t.appliesTo.editions) {
                foreach ($e in @($t.appliesTo.editions)) { Assert-True ($script:PcEditionFamilies -contains $e) "$id edition family '$e'" }
            }
            if ($t.appliesTo.formFactor) { Assert-True ($script:PcFormFactors -contains $t.appliesTo.formFactor) "$id formFactor" }
            if ($t.refresh) { Assert-True (@('mouse') -contains $t.refresh) "$id refresh" }
            foreach ($other in @($t.conflictsWith)) { if ($other) { Assert-True ($tweaks.id -contains $other) "$id conflictsWith $other" } }
            foreach ($a in @($t.actions)) {
                Assert-True ($script:PcActionTypes.ContainsKey($a.type)) "$id action type '$($a.type)'"
                if ($script:PcActionTypes[$a.type].MachineOnly) { Assert-Equal 'machine' $t.scope "$id $($a.type) needs machine scope" }
                switch ($a.type) {
                    'registry' {
                        Assert-True ($a.path -match '^HK(LM|CU):\\') "$id path"
                        if ($a.restoreBefore) { Assert-Equal 'absentOnly' $a.restoreBefore "$id restoreBefore" }
                        if ($a.path -like 'HKCU:*') { Assert-Equal 'user' $t.scope "$id HKCU action needs user scope" }
                        else { Assert-Equal 'machine' $t.scope "$id HKLM action needs machine scope" }
                        if (-not $a.absent) { Assert-True ($script:PcRegistryKinds -contains $a.kind) "$id kind" }
                    }
                    'dxSetting' { Assert-Equal 'user' $t.scope "$id dxSetting needs user scope"; Assert-True ($a.key -and $a.key -notmatch '[;=]') "$id dx key" }
                    'service' { Assert-True ($script:PcStartTypes.ContainsKey($a.startupType)) "$id startupType" }
                    'scheduledTask' { Assert-True ($a.path -like '\*\') "$id task path must start and end with \"; Assert-True ($a.enabled -is [bool]) "$id enabled" }
                    'powerPlan' { Assert-True ((Test-PcGuid $a.guid) -and (Test-PcGuid $a.source)) "$id plan GUIDs" }
                    'hibernation' { Assert-True ($a.enabled -is [bool]) "$id enabled" }
                }
            }
        }
    }

    Test-Case 'every locale has the same keys as English' {
        $en = @((Read-PcJson (Join-Path $root 'locales\en.json')).PSObject.Properties.Name)
        foreach ($f in Get-ChildItem (Join-Path $root 'locales') -Filter *.json) {
            $keys = @((Read-PcJson $f.FullName).PSObject.Properties.Name)
            $missing = @($en | Where-Object { $keys -notcontains $_ })
            $extra = @($keys | Where-Object { $en -notcontains $_ })
            Assert-True ($missing.Count -eq 0 -and $extra.Count -eq 0) "$($f.Name): missing [$($missing -join ', ')] extra [$($extra -join ', ')]"
        }
    }

    Test-Case 'a data folder that standard users can write to is not trusted' {
        $dir = Join-Path $testData 'acl-test'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $acl = Get-Acl -LiteralPath $dir
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            (New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'Write', 'Allow')))
        Set-Acl -LiteralPath $dir -AclObject $acl
        Assert-Equal $false (Test-PcDataDirTrusted $dir) 'Users can write'
    }

    Test-Case 'every text key used in the code exists in English' {
        # The window's page table lives in Window.ps1, which the engine tests don't load
        . (Join-Path $root 'src\UI\Window.ps1')
        $en = @((Read-PcJson (Join-Path $root 'locales\en.json')).PSObject.Properties.Name)
        $code = (Get-ChildItem (Join-Path $root 'src'), (Join-Path $root 'PitCrew.ps1') -Recurse -Filter *.ps1 | Get-Content -Raw) -join "`n"
        $used = [regex]::Matches($code, "Get-PcText '([^']+)'") | ForEach-Object { $_.Groups[1].Value }
        $used += [regex]::Matches($code, "'(drivers\.(problem|tip)\.[a-zA-Z]+)'") | ForEach-Object { $_.Groups[1].Value }
        $used += [regex]::Matches($code, "TextKey = '([^']+)'") | ForEach-Object { $_.Groups[1].Value }
        # Keys built at run time
        foreach ($s in $script:PcTweakStates) { $used += "state.$s" }
        foreach ($r in 'safe', 'moderate', 'advanced') { $used += "risk.$r" }
        foreach ($v in 'recommended', 'older', 'noDate', 'firmware', 'display', 'unknownDevice') { $used += "drivers.verdict.$v" }
        foreach ($v in 'installed', 'installedWithErrors', 'failed', 'aborted', 'downloadFailed') { $used += "drivers.result.$v" }
        foreach ($p in 'dashboard', 'analysis', 'performance', 'privacy', 'explorer', 'startup', 'cleanup', 'memory', 'maintenance', 'apps', 'drivers', 'devices', 'restore', 'history', 'about') { $used += "page.$p.title", "page.$p.intro", "nav.$p" }
        foreach ($r in 'windows', 'computer', 'cpu', 'memory', 'gpu', 'storage', 'disks', 'boot') { $used += "dashboard.row.$r" }
        foreach ($f in 'desktop', 'laptop') { $used += "dashboard.$f" }
        foreach ($s in $script:PcStartTypes.Keys) { $used += "dashboard.start.$s" }
        foreach ($u in 'history', 'none', 'reinstall', 'startup') { $used += "analysis.undo.$u" }
        foreach ($p in 'updates', 'security', 'disk', 'gamemode', 'health', 'programs', 'quarantine', 'kits', 'monitor') { $used += "page.$p.title", "page.$p.intro", "nav.$p" }
        foreach ($c in $script:PcKitCategories) { $used += "kits.cat.$c" }
        foreach ($r in $script:PcKitResultNames) { $used += "kits.result.$r" }
        foreach ($w in 'user', 'untrusted', 'unparsed') { $used += "programs.launch.$w" }
        foreach ($x in 'removed', 'restartToFinish', 'stillListed', 'cancelled', 'notAllowed', 'failed') { $used += "programs.result.$x" }
        foreach ($c in 'high', 'medium') { $used += "programs.leftover.$c" }
        foreach ($x in 'restored', 'exists', 'missing', 'failed', 'removed', 'notFound', 'otherUser') { $used += "quarantine.result.$x" }
        foreach ($x in 'installLocation', 'uninstallerFolder', 'iconFolder', 'publisherAndName', 'sameName', 'startMenuFolder', 'shortcutTarget', 'shortcutBroken') { $used += "programs.reason.$x" }
        foreach ($x in 'otherDrive', 'inUse', 'weakKey') { $used += "programs.why.$x" }
        foreach ($x in 'folder', 'file', 'shortcut', 'registry') { $used += "programs.kind.$x" }
        foreach ($r in 'path', 'size', 'files', 'folders', 'time', 'cloud', 'denied') { $used += "disk.row.$r" }
        foreach ($s in 'disk', 'health', 'gamemode', 'updates') { $used += "dashboard.short.$s" }
        foreach ($res in @($script:PcWingetResults.Values) + 'updated', 'failed' | Sort-Object -Unique) { $used += "updates.result.$res" }
        foreach ($fw in 'Domain', 'Private', 'Public') { $used += "security.fw.$fw" }
        foreach ($cap in $script:PcCapabilities) { $used += "security.cap.$cap" }
        # Category options on the kits page are their own text keys (kits.cat.<category>)
        foreach ($o in @($script:PcFilterOptions.Values | ForEach-Object { $_ }) | Sort-Object -Unique) { $used += $(if ($o -like 'kits.cat.*') { $o } else { "filter.$o" }) }
        foreach ($t in 'auto', 'light', 'dark') { $used += "theme.$t" }
        foreach ($a in $script:PcAccents.Keys) { $used += "accent.$a" }
        foreach ($k in 'program', 'task', 'service', 'extension') { $used += "startup.part.$k" }
        foreach ($k in 'grew', 'shrank', 'new', 'gone') { $used += "disk.change.$k" }
        foreach ($k in 'Ok', 'Errors', 'Skipped', 'Running', 'Failed') { $used += "schedule.last$k" }
        foreach ($k in 'notInstalled', 'untrustedFolder', 'needsAdmin', 'otherUser', 'untrustedData', 'unknownUser', 'taskFolder') { $used += "schedule.blocked.$k" }
        foreach ($k in 'installed', 'installedWithErrors', 'failed', 'aborted', 'notOffered', 'downloadFailed', 'skipped', 'busy', 'restartFirst') { $used += "wu.result.$k" }
        foreach ($g in 'start', 'optimize', 'system', 'pitcrew') { $used += "nav.group.$g" }
        foreach ($k in 'page', 'tweak') { $used += "search.$k" }
        foreach ($p in 'restored', 'changed', 'missing', 'failed') { $used += "gamemode.off.plan.$p" }
        foreach ($s in 'restored', 'already', 'changed', 'missing', 'failed') { $used += "gamemode.off.indexing.$s" }
        foreach ($r in 'safe', 'caution') { $used += "apps.risk.$r" }
        $used += 'link.vendor', 'link.community'
        foreach ($c in $script:PcCleanupTargets) { $used += "cleanup.$($c.Id).detail" }
        foreach ($m in $script:PcMaintenanceTasks) { $used += "$($m.TextKey).detail" }
        foreach ($h in 'Healthy', 'Warning', 'Unhealthy', 'Unknown') { $used += "disk.$h" }
        foreach ($rt in '0', '1', '10', '12', '13', 'other') { $used += "restore.type.$rt" }
        foreach ($pg in $script:PcPages.Values) { foreach ($b in $pg.Primary, $pg.Secondary) { if ($b) { $used += $b[0] } } }
        $missing = @($used | Sort-Object -Unique | Where-Object { $en -notcontains $_ })
        Assert-True ($missing.Count -eq 0) "missing in en.json: $($missing -join ', ')"
    }

    Test-Case 'app catalog has valid Store IDs and no protected package' {
        $apps = @(Read-PcJson (Join-Path $root 'data\apps.json'))
        Assert-True ($apps.Count -gt 1) 'apps are read as separate items'
        Assert-Equal $apps.Count @(Get-PcAppCatalog).Count 'catalog keeps every app'
        $languages = @(Get-ChildItem (Join-Path $root 'locales') -Filter *.json | ForEach-Object BaseName)
        $packages = @{}
        foreach ($app in $apps) {
            Assert-True ($app.package -is [string]) 'package is a single string'
            Assert-True (-not $packages.ContainsKey($app.package)) "$($app.package) listed twice"
            $packages[$app.package] = $true
            Assert-True ($app.package -notmatch '[*?]') "$($app.package) must be an exact name, no wildcards"
            if ($app.risk) { Assert-True (@('safe', 'caution') -contains $app.risk) "$($app.package) risk" }
            if ($app.risk -eq 'caution') { Assert-True ($app.note.en -and $app.note.'pt-BR') "$($app.package) caution needs a note" }
            foreach ($lang in $languages) { Assert-True ($app.name.$lang) "$($app.package) name in $lang" }
            Assert-True ($app.storeId -match '^([0-9A-Z]{12}|XP[0-9A-Z]{12})$') "$($app.package) store id"
            Assert-True (-not (Test-PcProtectedPackage $app.package)) "$($app.package) is protected"
            Assert-True ($app.name.en -and $app.name.'pt-BR') "$($app.package) names"
        }
        Assert-True (Test-PcProtectedPackage 'Microsoft.DesktopAppInstaller') 'winget is protected'
        Assert-True (Test-PcProtectedPackage 'Microsoft.VCLibs.140.00') 'frameworks are protected'
    }

    Test-Case 'startup apps module tests pass (tests\Startup-Tests.ps1)' {
        $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'tests\Startup-Tests.ps1') 2>&1
        Assert-Equal 0 $LASTEXITCODE ("startup tests failed:`n" + (($out | Select-String 'FAIL') -join "`n"))
    }

    Test-Case 'presets only name existing tweaks and have names in every language' {
        $ids = @(Import-PcTweaks | ForEach-Object id)
        $languages = @(Get-ChildItem (Join-Path $root 'locales') -Filter *.json | ForEach-Object BaseName)
        foreach ($p in @(Read-PcJson (Join-Path $root 'data\presets.json'))) {
            foreach ($lang in $languages) {
                Assert-True ($p.name.$lang) "preset $($p.id) name in $lang"
                # Shown on the automatic analysis page under the profile's name
                Assert-True ($p.description.$lang) "preset $($p.id) description in $lang"
            }
            $unknown = @(@($p.tweaks) | Where-Object { $ids -notcontains $_ })
            Assert-True ($unknown.Count -eq 0) "preset $($p.id) unknown tweaks: $($unknown -join ', ')"
        }
    }

    Test-Case 'the version is one semantic version and every About link is https' {
        Assert-True ($script:PcVersion -match '^\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?$') "version '$script:PcVersion'"
        foreach ($k in 'Repository', 'Issues', 'AuthorGitHub', 'AuthorLinkedIn') {
            Assert-True ($script:PcLinks[$k] -match '^https://[^\s"]+$') "$k link"
        }
    }

    Test-Case 'new-version check: versions are ordered like Semantic Versioning' {
        $order = '0.1.0-beta', '0.1.1-alpha', '0.1.1-beta', '0.1.1-beta.2', '0.1.1-beta.10', '0.1.1', '0.1.2-beta', '0.2.0', '1.0.0'
        for ($i = 0; $i -lt $order.Count; $i++) {
            for ($j = 0; $j -lt $order.Count; $j++) {
                $c = Compare-PcVersion (ConvertTo-PcVersion $order[$i]) (ConvertTo-PcVersion $order[$j])
                Assert-Equal ([Math]::Sign($i - $j)) $c "$($order[$i]) vs $($order[$j])"
            }
        }
        Assert-Equal 0 (Compare-PcVersion (ConvertTo-PcVersion 'v0.1.1-beta') (ConvertTo-PcVersion '0.1.1-beta')) 'a leading v'
        Assert-True (ConvertTo-PcVersion $script:PcVersion) 'the running version parses'
        # A tag ends up in a link, so anything but a plain version is refused
        foreach ($bad in 'v0.1', '0.1.1.1', 'v0.1.1-', 'v0.1.1-beta/../x', "v0.1.1`n", 'v0.1.1 ', ' v0.1.1', 'V0.1.1', 'vv0.1.1',
            'v0.1.1+build', 'v0.1.1-bet a', ('v0.1.' + [char]0x0663), '') {
            Assert-True (-not (ConvertTo-PcVersion $bad)) "'$bad' refused"
        }
    }

    Test-Case 'new-version check: picks the newest release above this one from the GitHub list' {
        $list = ConvertTo-Json -Depth 3 @(
            @{ tag_name = 'v0.3.0-beta'; draft = $true; prerelease = $true }     # a draft is not out yet
            @{ tag_name = 'v0.2.1-beta'; draft = $false; prerelease = $true }
            @{ tag_name = 'v0.2.0'; draft = $false; prerelease = $false }
            @{ tag_name = 'v9.9.9/../../evil'; draft = $false; prerelease = $false }
            @{ tag_name = 'nightly'; draft = $false; prerelease = $true }
            @{ tag_name = 5; draft = $false; prerelease = $false }
            @{ tag_name = 'v0.1.1-beta'; draft = $false; prerelease = $true }
        )
        $found = Find-PcNewerRelease -Json $list -Current '0.1.1-beta'
        Assert-Equal '0.2.1-beta' $found.Version 'a beta hears about the newest beta'
        Assert-Equal "$($script:PcLinks.Repository)/releases/tag/v0.2.1-beta" $found.Url 'the link is built from the repository address'
        Assert-Equal '0.2.0' (Find-PcNewerRelease -Json $list -Current '0.1.1').Version 'a release only hears about releases'
        Assert-True (-not (Find-PcNewerRelease -Json $list -Current '0.2.1-beta')) 'already the newest'
        Assert-True (-not (Find-PcNewerRelease -Json $list -Current '0.3.0-dev')) 'a build ahead of every release'
        Assert-True (-not (Find-PcNewerRelease -Json $list -Current 'dev')) 'a running version that does not parse'
        Assert-True (-not (Find-PcNewerRelease -Json '[]' -Current '0.1.1-beta')) 'no releases'
        Assert-Equal '0.2.0' (Find-PcNewerRelease -Json '[{"tag_name":"v0.2.0"}]' -Current '0.1.1-beta').Version 'a list of one'
        # Anything but the list (a proxy's empty page, an error object) is an error, never "up to date"
        foreach ($odd in '<html>rate limited</html>', '', 'null', '{"message":"Not Found"}', '{"tag_name":"v0.2.0"}', '[{"name":"x"}]') {
            $threw = $false
            try { [void](Find-PcNewerRelease -Json $odd -Current '0.1.1-beta') } catch { $threw = $true }
            Assert-True $threw "'$odd' is an error"
        }
        # The window sends only this function's body to the background runspace
        $body = [scriptblock]::Create(${function:Get-PcReleaseList}.ToString())
        Assert-True (@($body.Ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) -contains 'Url') 'the URL parameter survives in the body'
        # Between checks the window keeps a tag in the preferences; it goes through the same filter
        Assert-Equal '0.2.0' (Select-PcNewerRelease -Tags 'v0.2.0' -Current '0.1.1-beta').Version 'saved tag'
        Assert-True (-not (Select-PcNewerRelease -Tags 'javascript:alert(1)' -Current '0.1.1-beta')) 'a tampered saved tag'
    }

    Test-Case 'device power: one card per physical device, named and sorted, system devices left out' {
        # Shaped like a real desktop: Ethernet, Wi-Fi, Bluetooth, a keyboard with two HID interfaces,
        # a mouse, a vendor HID gadget, a USB hub, plus GPIO and PSP entries that must not show
        # Hub and controller carry French names: the kind must come from the ID and driver
        $inventory = @(
            New-RawDevice 'USB\ROOT_HUB30\5&1' 'USB' 'Concentrateur USB racine (USB 3.0)' -ChildNames @('USB Mouse', 'HCT USB Entry Keyboard') -Enabled $false -Service 'USBHUB3'
            New-RawDevice 'PCI\VEN_1022&DEV_43EC\4&8' 'USB' 'Contrôleur hôte eXtensible USB' -ChildNames @('Concentrateur USB racine (USB 3.0)') -ChildIds @('USB\ROOT_HUB30\5&1') -Enabled $false -Service 'USBXHCI'
            New-RawDevice 'USB\VID_046D&PID_C08B&MI_00\8&1' 'HIDClass' 'USB Input Device' -Parent 'USB\VID_046D&PID_C08B\7&9' -ParentBus 'G502 HERO' -ChildClasses @('Mouse')
            New-RawDevice 'USB\VID_046D&PID_C08B&MI_01\8&1' 'HIDClass' 'USB Input Device' -Parent 'USB\VID_046D&PID_C08B\7&9' -ParentBus 'G502 HERO' -ChildClasses @('Keyboard')
            New-RawDevice 'USB\VID_1A40&PID_0101\7&10' 'HIDClass' 'USB Input Device' -Bus 'HID Device' -Parent 'USB\VID_1A40&PID_0201\6&11' -ParentBus 'USB 2.0 Hub [MTT]' -ChildClasses @('HIDClass')
            New-RawDevice 'USB\VID_C0F4&PID_0201&MI_00\7&1' 'HIDClass' 'USB Input Device' -Bus 'HCT USB Entry Keyboard' -Parent 'USB\VID_C0F4&PID_0201\6&1' -ParentBus ' HCT USB Entry Keyboard' -ChildClasses @('Keyboard')
            New-RawDevice 'USB\VID_C0F4&PID_0201&MI_01\7&1' 'HIDClass' 'USB Input Device' -Bus 'HCT USB Entry Keyboard' -Parent 'USB\VID_C0F4&PID_0201\6&1' -ParentBus 'HCT USB Entry Keyboard' -ChildClasses @('HIDClass', 'Keyboard') -Enabled $false
            New-RawDevice 'USB\VID_1C4F&PID_0048\6&2' 'HIDClass' 'USB Input Device' -Bus 'USB Mouse' -Parent 'USB\ROOT_HUB30\5&1' -ChildClasses @('Mouse')
            New-RawDevice 'USB\VID_0BDA&PID_1100\7&3' 'HIDClass' 'USB Input Device' -Bus 'HID Device' -Parent 'USB\VID_0BDA&PID_5409\6&4' -ParentBus 'USB2.1 Hub' -ChildClasses @('HIDClass')
            New-RawDevice 'PCI\VEN_10EC&DEV_8168\4&5' 'Net' 'Realtek PCIe GbE Family Controller' -Medium 14
            New-RawDevice 'PCI\VEN_8086&DEV_2725\4&6' 'Net' 'Intel(R) Wi-Fi 6E AX210 160MHz' -Medium 9
            New-RawDevice 'USB\VID_2357&PID_0604\F0' 'Bluetooth' 'TP-Link Bluetooth 5.4 USB Adapter'
            New-RawDevice 'ACPI\AMDI0030\0' 'System' 'AMD GPIO Controller'
            New-RawDevice 'PCI\VEN_1022&DEV_15DF\4&7' 'SecurityDevices' 'AMD PSP 10.0 Device'
        )
        $devices = @(ConvertTo-PcPowerDevices $inventory)
        Assert-Equal 'wifi,ethernet,bluetooth,keyboard,mouse,input,input,input,usbHub,usbController' (($devices | ForEach-Object Kind) -join ',') 'kinds, in display order, without system devices'
        Assert-Equal 'USB Mouse, HCT USB Entry Keyboard' (@(($devices | Where-Object Kind -eq 'usbController').Connected) -join ', ') 'a controller shows what is plugged into its root hub'
        $gaming = $devices | Where-Object Name -eq 'G502 HERO'
        Assert-Equal 'input' $gaming.Kind 'a mouse with a keyboard interface is just an input device'
        Assert-Equal 2 @($gaming.Instances).Count 'both of its interfaces in one card'
        Assert-Equal 2 @($devices | Where-Object Name -eq 'USB Input Device').Count 'single devices never take their hub''s name, even "USB 2.0 Hub [MTT]"'
        $hubTweak = Get-PcDeviceTweak ($devices | Where-Object Kind -eq 'usbHub') $false
        Assert-Equal 'Concentrateur USB racine (USB 3.0) · USB Mouse, HCT USB Entry Keyboard' $hubTweak.label 'History tells identical hubs apart'
        $keyboard = $devices | Where-Object Kind -eq 'keyboard'
        Assert-Equal 'HCT USB Entry Keyboard' $keyboard.Name 'the name the keyboard reports, trimmed'
        Assert-Equal 2 @($keyboard.Instances).Count 'both keyboard interfaces in one card'
        Assert-Equal 'Mixed' $keyboard.State 'one interface on, one off'
        Assert-Equal 'USB Mouse' ($devices | Where-Object Kind -eq 'mouse').Name 'mouse named by itself, not grouped under its hub'
        Assert-Equal 'USB Input Device' ($devices | Where-Object Key -eq 'USB\VID_0BDA&PID_1100\7&3').Name 'a generic name is kept rather than its hub''s'
        Assert-Equal 'AlwaysOn' ($devices | Where-Object Kind -eq 'usbHub').State 'hub state'
        Assert-Equal 'USB Mouse, HCT USB Entry Keyboard' (@(($devices | Where-Object Kind -eq 'usbHub').Connected) -join ', ') 'what is plugged into the hub'
        $ids = @($devices | ForEach-Object { Get-PcDeviceTweakId $_.Key })
        Assert-Equal $ids.Count @($ids | Select-Object -Unique).Count 'one tweak id per device'
        Assert-True (@($ids | Where-Object { $_ -notmatch '^device\.power\.[0-9a-f]{16}$' }).Count -eq 0) 'ids are short and plain'
        Assert-Equal (Get-PcDeviceTweakId 'usb\root_hub30\5&1') (Get-PcDeviceTweakId 'USB\ROOT_HUB30\5&1') 'same id whatever the case'
        foreach ($k in $script:PcDeviceKinds) { Assert-True ((Get-PcText "devices.kind.$k") -ne "devices.kind.$k") "text for $k" }
        foreach ($s in 'CanTurnOff', 'AlwaysOn', 'Mixed') { Assert-True ((Get-PcText "devices.state.$s") -ne "devices.state.$s") "text for $s" }
    }

    Test-Case 'device power: changes go through the journal and History can undo them' {
        $script:FakeDevicePower = @{ 'USB\KBD&MI_00\1_0' = $true; 'USB\KBD&MI_01\1_0' = $true; 'USB\MOUSE\2_0' = $false }
        $keyboard = [pscustomobject]@{ Key = 'USB\KBD\1'; Name = 'Test Keyboard'; Instances = @('USB\KBD&MI_00\1_0', 'USB\KBD&MI_01\1_0') }
        $mouse = [pscustomobject]@{ Key = 'USB\MOUSE\2'; Name = 'Test Mouse'; Instances = @('USB\MOUSE\2_0') }
        $kbId = Get-PcDeviceTweakId $keyboard.Key

        # Keep the keyboard on: both interfaces change, one journal entry with the device's name
        Assert-True (Set-PcDevicePower $keyboard $false) 'changed'
        Assert-Equal $false $script:FakeDevicePower['USB\KBD&MI_00\1_0'] 'interface 0 kept on'
        Assert-Equal $false $script:FakeDevicePower['USB\KBD&MI_01\1_0'] 'interface 1 kept on'
        $entry = @(Get-PcMyJournalEntries) | Where-Object tweakId -eq $kbId
        Assert-Equal 'Test Keyboard' $entry.label 'History names it'
        Assert-Equal 2 @($entry.actions).Count 'one record per interface'
        Assert-True (-not (Set-PcDevicePower $keyboard $false)) 'asking again changes nothing'

        # History's Undo: rebuilt from the journal alone
        $undo = Get-PcDeviceUndoTweak $entry
        Assert-Equal 'Applied' (Get-PcTweakState $undo) 'History shows it as in place'
        $u = Undo-PcTweak $undo
        Assert-Equal 0 $u.Skipped 'nothing skipped'
        Assert-Equal $true $script:FakeDevicePower['USB\KBD&MI_00\1_0'] 'back as it was'
        Assert-True (-not (@(Get-PcMyJournalEntries) | Where-Object tweakId -eq $kbId)) 'entry gone'

        # The mouse was already kept on by hand: letting Windows turn it off is a change of its own,
        # and asking to keep it on again undoes that instead of stacking a second one
        Assert-True (Set-PcDevicePower $mouse $true) 'let off'
        Assert-Equal $true $script:FakeDevicePower['USB\MOUSE\2_0'] 'Windows may turn it off'
        $mouseEntry = @(Get-PcMyJournalEntries) | Where-Object tweakId -eq (Get-PcDeviceTweakId $mouse.Key)
        Assert-Equal $false (@($mouseEntry.actions)[0].before) 'before: kept on'
        Assert-True (Set-PcDevicePower $mouse $false) 'kept on again'
        Assert-Equal $false $script:FakeDevicePower['USB\MOUSE\2_0'] 'kept on'
        Assert-True (-not (@(Get-PcMyJournalEntries) | Where-Object tweakId -eq (Get-PcDeviceTweakId $mouse.Key))) 'undone, not stacked'

        # Unplugged at undo time: skipped and kept for later; plugged back, it undoes
        [void](Set-PcDevicePower $keyboard $false)
        $entry = @(Get-PcMyJournalEntries) | Where-Object tweakId -eq $kbId
        $script:FakeDevicePower.Remove('USB\KBD&MI_00\1_0'); $script:FakeDevicePower.Remove('USB\KBD&MI_01\1_0')
        $u = Undo-PcTweak (Get-PcDeviceUndoTweak $entry)
        Assert-Equal 2 $u.Skipped 'both skipped'
        Assert-True (@(Get-PcMyJournalEntries) | Where-Object tweakId -eq $kbId) 'kept to retry'
        $script:FakeDevicePower['USB\KBD&MI_00\1_0'] = $false; $script:FakeDevicePower['USB\KBD&MI_01\1_0'] = $false
        [void](Undo-PcTweak (Get-PcDeviceUndoTweak (@(Get-PcMyJournalEntries) | Where-Object tweakId -eq $kbId)))
        Assert-Equal $true $script:FakeDevicePower['USB\KBD&MI_01\1_0'] 'undone once plugged back'

        # Starting half and half: the interface that already had the value is recorded with it, so
        # the user ticking that box again afterwards is left alone by Undo
        $script:FakeDevicePower['USB\KBD&MI_00\1_0'] = $true; $script:FakeDevicePower['USB\KBD&MI_01\1_0'] = $false
        Assert-True (Set-PcDevicePower $keyboard $false) 'mixed device kept on'
        $entry = @(Get-PcMyJournalEntries) | Where-Object tweakId -eq $kbId
        Assert-Equal 'False,False' ((@($entry.actions) | Sort-Object target | ForEach-Object { $_.enabled }) -join ',') 'both records hold what PitCrew set'
        Assert-Equal 'Applied' (Get-PcTweakState (Get-PcDeviceUndoTweak $entry)) 'History shows it in place, not partial'
        $script:FakeDevicePower['USB\KBD&MI_01\1_0'] = $true    # the user ticks it again in Device Manager
        $u = Undo-PcTweak (Get-PcDeviceUndoTweak $entry)
        Assert-Equal 1 $u.Skipped 'the user''s change is skipped'
        Assert-Equal $true $script:FakeDevicePower['USB\KBD&MI_00\1_0'] 'the one PitCrew changed is put back'
        Assert-Equal $true $script:FakeDevicePower['USB\KBD&MI_01\1_0'] 'the user''s choice stays'

        # A record naming a device that isn't there, or a "before" that isn't true/false, touches nothing
        $odd = [pscustomobject]@{ tweakId = 'device.power.0000000000000000'; label = 'x'; actions = @(
                [pscustomobject]@{ type = 'devicePower'; target = 'USB\NOT\THERE_0'; before = $true; enabled = $false }
                [pscustomobject]@{ type = 'devicePower'; target = 'USB\MOUSE\2_0'; before = 'yes'; enabled = $false }) }
        $t = Get-PcDeviceUndoTweak $odd
        Assert-Equal 1 @($t.actions).Count 'the record with a bad "before" is dropped'
        Assert-True (-not (Test-PcActionAvailable $t.actions[0])) 'a device that is not plugged in is not available'
    }

    Write-Host "`nDashboard" -ForegroundColor Cyan

    Test-Case 'dashboard totals: only real changes count, from the first one on' {
        $statsFile = Get-PcStatsPath
        if (Test-Path -LiteralPath $statsFile) { Remove-Item -LiteralPath $statsFile }
        Assert-Equal $null (Get-PcStats) 'nothing counted yet'
        Assert-Equal '0 B|0|0|0' ((@(ConvertTo-PcTotalsTiles $null) | ForEach-Object Value) -join '|') 'tiles start at zero'
        $t = New-TestTweak 't.stats' @(New-RegAction 'HKLM:\SOFTWARE\PcStats' 'V' 'DWord' 1)
        Assert-True (Invoke-PcTweak $t) 'applied'
        Assert-True (-not (Invoke-PcTweak $t)) 'asked again: nothing changed'
        $s = Get-PcStats
        Assert-Equal 1 $s.tweaksApplied 'the no-op apply is not counted'
        Assert-True ($s.Since -is [datetime]) 'the count has a start date'
        [void](Undo-PcTweak $t)
        Add-PcStats @{ cleanups = 1; cleanupBytes = 1500 }
        Add-PcStats @{ cleanupBytes = 500; appsRemoved = 2; driversInstalled = 1 }
        $s2 = Get-PcStats
        Assert-Equal '1|1|2000|2|1' (($script:PcStatNames | ForEach-Object { $s2.$_ }) -join '|') 'added up'
        Assert-Equal $s.Since $s2.Since 'the start date stays'
        Assert-True (-not (Test-Path -LiteralPath "$statsFile.tmp")) 'no temp file left'

        # A file that isn't JSON starts over instead of failing the action; odd values read as 0
        [IO.File]::WriteAllText($statsFile, 'not json')
        Add-PcStats @{ appsRemoved = 1 }
        Assert-Equal 1 (Get-PcStats).appsRemoved 'started over'
        Assert-Equal 'not json' ([IO.File]::ReadAllText("$statsFile.bad")) 'the bad file is kept aside'
        # A swap cut short leaves only the new copy: it is picked up, not lost
        Move-Item -LiteralPath $statsFile -Destination "$statsFile.tmp"
        Add-PcStats @{ appsRemoved = 1 }
        Assert-Equal 2 (Get-PcStats).appsRemoved 'the leftover copy was used'
        Assert-True (-not (Test-Path -LiteralPath "$statsFile.tmp")) 'and is gone'
        $odd = ConvertTo-PcStats ([pscustomobject]@{ since = 'yesterday-ish'; cleanups = -5; appsRemoved = 'many'; tweaksApplied = 3 })
        Assert-Equal '3|0|0|0|0' (($script:PcStatNames | ForEach-Object { $odd.$_ }) -join '|') 'negative and text counters are 0'
        Assert-Equal $null $odd.Since 'a date that does not parse is left out'
    }

    Test-Case 'dashboard totals: cleanup and app removal count what really went away' {
        $statsFile = Get-PcStatsPath
        if (Test-Path -LiteralPath $statsFile) { Remove-Item -LiteralPath $statsFile }
        $script:DashTempFolder = Join-Path $testData 'stats-temp'
        New-Item -ItemType Directory -Force -Path $script:DashTempFolder | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $script:DashTempFolder 'old.tmp'), (New-Object byte[] 4096))
        (Get-Item (Join-Path $script:DashTempFolder 'old.tmp')).LastWriteTime = (Get-Date).AddDays(-3)
        $script:DashApps = @(Get-PcAppCatalog | ForEach-Object package)
        $script:DashRemoved = @()
        # Replaced in the script's own scope, where the real ones live, and put back in finally.
        # Remove-PcAppxPackage refuses to run under the test redirect anyway.
        $realFolders = ${function:Get-PcCleanupFolders}
        $realRemove = ${function:Remove-PcAppxPackage}
        try {
            function script:Get-PcCleanupFolders([string]$Id) { if ($Id -eq 'user-temp') { $script:DashTempFolder } }
            function script:Get-AppxPackage { [CmdletBinding()] param([string]$Name) if ($script:DashApps[0, 2] -contains $Name) { [pscustomobject]@{ PackageFullName = "$($Name)_1.0_x64" } } }
            function script:Remove-PcAppxPackage([string]$FullName) {
                if ($FullName -like "$($script:DashApps[2])_*") { throw 'fake: removal refused' }
                $script:DashRemoved += $FullName
            }
            Assert-Equal $script:DashTempFolder (Get-PcCleanupFolders 'user-temp') 'cleanup points at the test folder'
            # All targets failing writes nothing
            $none = @(Invoke-PcCleanup -Ids 'nope')
            Assert-True $none[0].Error 'unknown target failed'
            Assert-Equal $null (Get-PcStats) 'a cleanup where nothing worked is not counted'
            # User temp points at a test folder; an unknown target fails and adds nothing
            $r = @(Invoke-PcCleanup -Ids 'user-temp', 'nope')
            Assert-Equal 4096 ($r | Where-Object Id -eq 'user-temp').FreedBytes 'freed'
            # Removed: counted. Not installed, or removal refused: not counted.
            $apps = @(Remove-PcApps -Packages $script:DashApps[0], $script:DashApps[1], $script:DashApps[2])
            Assert-Equal 'True|True|False' (($apps | ForEach-Object Removed) -join '|') 'reported per app'
            Assert-Equal 1 $script:DashRemoved.Count 'one package really removed'
        } finally {
            Set-Item -LiteralPath 'function:script:Get-PcCleanupFolders' -Value $realFolders
            Set-Item -LiteralPath 'function:script:Remove-PcAppxPackage' -Value $realRemove
            Remove-Item -LiteralPath 'function:script:Get-AppxPackage' -ErrorAction SilentlyContinue
        }
        $s = Get-PcStats
        Assert-Equal '1|4096|1' ('{0}|{1}|{2}' -f $s.cleanups, $s.cleanupBytes, $s.appsRemoved) 'cleanups, bytes, apps'
        Assert-True ((${function:Remove-PcAppxPackage}).ToString() -match 'Assert-PcRealSystem') 'the real removal is back'
        # Device power changes have their own tile, not "tweaks applied"
        $script:FakeDevicePower = @{ 'USB\STATSDEV\1_0' = $true }
        Assert-True (Set-PcDevicePower ([pscustomobject]@{ Key = 'USB\STATSDEV\1'; Name = 'Stats device'; Instances = @('USB\STATSDEV\1_0') }) $false) 'device kept on'
        Assert-Equal 0 (Get-PcStats).tweaksApplied 'not counted as a tweak'
        [void](Set-PcDevicePower ([pscustomobject]@{ Key = 'USB\STATSDEV\1'; Name = 'Stats device'; Instances = @('USB\STATSDEV\1_0') }) $true)
    }

    Test-Case 'dashboard before and now: each kind of change, read live, and only PitCrew''s changes count' {
        $journal = Get-PcJournalPath
        $saved = if (Test-Path -LiteralPath $journal) { [IO.File]::ReadAllText($journal) } else { $null }
        $realNames = ${function:Get-PcPowerSchemeNames}
        try {
            Save-PcJournal @()
            function script:Get-PcPowerSchemeNames { @{ 'aaaaaaaa-0000-0000-0000-000000000001' = 'Balanced'; 'bbbbbbbb-0000-0000-0000-000000000009' = 'Top speed' } }
            [void](Set-PcRegistryValue (Get-PcServiceKey 'PcDashSvc') 'Start' 'DWord' 2)
            $script:FakeTasks['\Pc\DashTask'] = $true
            [void](Set-PcRegistryValue 'HKLM:\SOFTWARE\PcDash' 'Old' 'DWord' 5)
            $script:FakePower.Active = 'aaaaaaaa-0000-0000-0000-000000000001'
            $perf = New-TestTweak 't.dash.perf' @(
                (New-RegAction 'HKLM:\SOFTWARE\PcDash' 'New' 'DWord' 1),
                (New-RegAction 'HKLM:\SOFTWARE\PcDash' 'Old' 'DWord' 0),
                [pscustomobject]@{ type = 'service'; name = 'PcDashSvc'; startupType = 'Disabled' },
                [pscustomobject]@{ type = 'scheduledTask'; path = '\Pc\'; name = 'DashTask'; enabled = $false },
                [pscustomobject]@{ type = 'powerPlan'; guid = 'bbbbbbbb-0000-0000-0000-000000000009'; source = 'cccccccc-0000-0000-0000-000000000003' })
            $perf | Add-Member -NotePropertyName category -NotePropertyValue 'performance'
            # Partly in place: the value that already had the target is recorded but isn't PitCrew's change
            [void](Set-PcRegistryValue 'HKCU:\Software\PcDash' 'Already' 'DWord' 0)
            $privacy = New-TestTweak 't.dash.privacy' @((New-RegAction 'HKCU:\Software\PcDash' 'Already' 'DWord' 0), (New-RegAction 'HKCU:\Software\PcDash' 'Text' 'String' 'off'))
            $privacy | Add-Member -NotePropertyName category -NotePropertyValue 'privacy'
            # Already in place before PitCrew: not PitCrew's, so neither listed nor counted
            [void](Set-PcRegistryValue 'HKLM:\SOFTWARE\PcDashOther' 'V' 'DWord' 1)
            $other = New-TestTweak 't.dash.other' @(New-RegAction 'HKLM:\SOFTWARE\PcDashOther' 'V' 'DWord' 1)
            $other | Add-Member -NotePropertyName category -NotePropertyValue 'privacy'
            [void](Invoke-PcTweak $perf); [void](Invoke-PcTweak $privacy); [void](Invoke-PcTweak $other)
            # Changed by someone else afterwards: shows as it is now
            [void](Set-PcRegistryValue 'HKCU:\Software\PcDash' 'Text' 'String' 'back on')
            $script:FakeDevicePower = @{ 'USB\DASHKBD&MI_00\1_0' = $true; 'USB\DASHKBD&MI_01\1_0' = $true }
            [void](Set-PcDevicePower ([pscustomobject]@{ Key = 'USB\DASHKBD\1'; Name = 'Dash Keyboard'; Instances = @('USB\DASHKBD&MI_00\1_0', 'USB\DASHKBD&MI_01\1_0') }) $false)

            $report = @(Get-PcChangeReport -Catalog @($perf, $privacy, $other))
            Assert-Equal 3 $report.Count 'one line per PitCrew change, the tweak already in place left out'
            $p = $report | Where-Object TweakId -eq 't.dash.perf'
            $a = [string][char]0x2192
            Assert-Equal 'Applied' $p.State 'perf in place'
            Assert-Equal (@(
                    "Registry New: not set $a 1"
                    "Registry Old: 5 $a 0"
                    "Service PcDashSvc: Automatic $a Disabled"
                    "Task DashTask: on $a off"
                    "Power plan: Balanced $a Top speed") -join '|') (@($p.Lines) -join '|') 'perf lines'
            $q = $report | Where-Object TweakId -eq 't.dash.privacy'
            Assert-Equal 'Partial' $q.State 'changed by someone else'
            Assert-Equal 2 @((Get-PcJournalEntry $privacy).actions).Count 'both values are in the journal'
            Assert-Equal "Registry Text: not set $a `"back on`"" (@($q.Lines) -join '|') 'now is read live, and the value that was already set is not listed'
            $d = $report | Where-Object Category -eq 'devices'
            Assert-Equal 'Dash Keyboard' $d.Title 'device named'
            Assert-Equal "Windows may turn it off to save power: yes $a no" (@($d.Lines) -join '|') 'one line per device'

            $tiles = @(ConvertTo-PcOptimizedTiles $report ([pscustomobject]@{ Total = 9; Off = 4 }) ([pscustomobject]@{ Total = 30; NotInstalled = 12 }))
            Assert-Equal '1|1|4|12' (($tiles | ForEach-Object Value) -join '|') 'kept tweaks, devices, startup off, apps gone'
            Assert-Equal 'Performance: 1 · changed later: 1' $tiles[0].Note 'per page, and what changed later'
            # Not applicable (unplugged, another edition) or unreadable is not "changed later"
            $odd = @(ConvertTo-PcOptimizedTiles @(
                    [pscustomobject]@{ Category = 'performance'; State = 'Applied' }
                    [pscustomobject]@{ Category = 'performance'; State = 'NotApplicable' }
                    [pscustomobject]@{ Category = 'privacy'; State = 'Error' }
                    [pscustomobject]@{ Category = 'devices'; State = 'NotApplicable' }) $null $null)
            Assert-Equal 'Performance: 1' $odd[0].Note 'no "changed later" for not applicable or unreadable'
            Assert-Equal '' $odd[1].Note 'an unplugged device did not change'
            Assert-Equal 2 $odd.Count 'startup and apps left out when they could not be read'
            $cards = @(ConvertTo-PcChangeCards $report)
            Assert-True (@($cards | Where-Object { $_.Selectable }).Count -eq 0) 'read only: Undo stays in History'
            Assert-Equal 'warn' ($cards | Where-Object Id -eq 't.dash.privacy').BadgeKind 'changed later is flagged'

            # Unplugged now: the device line says so; a tweak no longer in the catalog has no lines
            $script:FakeDevicePower = @{}
            $script:PcDevicePowerCache = $null
            $gone = @(Get-PcChangeReport -Catalog @($perf, $other))
            Assert-Equal "Windows may turn it off to save power: yes $a unplugged" (@(($gone | Where-Object Category -eq 'devices').Lines) -join '|') 'unplugged'
            $removed = $gone | Where-Object TweakId -eq 't.dash.privacy'
            Assert-Equal '' $removed.Category 'removed from the catalog'
            Assert-Equal (Get-PcText 'history.removedTweak') (ConvertTo-PcChangeCards @($removed)).Detail 'says why there is nothing to compare'
        } finally {
            Set-Item -LiteralPath 'function:script:Get-PcPowerSchemeNames' -Value $realNames
            $script:FakePower.Active = 'aaaaaaaa-0000-0000-0000-000000000001'
            if ($null -ne $saved) { [IO.File]::WriteAllText($journal, $saved) } else { Remove-Item -LiteralPath $journal -ErrorAction SilentlyContinue }
        }
    }

    Test-Case 'dashboard PC summary: rows from what was read, nothing invented' {
        $s = [pscustomobject]@{ Windows = 'Windows 11 Pro'; DisplayVersion = '25H2'; Build = '26300.100'; Maker = 'Gigabyte'; Model = 'A520M K V2'
            FormFactor = 'desktop'; Cpu = 'AMD Ryzen 5 5600G'; CpuCount = 1; Cores = 6; Threads = 12; MemoryBytes = 32GB
            Gpus = @('NVIDIA GeForce RTX 3060'); Volumes = @([pscustomobject]@{ Letter = 'C:'; FreeBytes = 62GB; SizeBytes = 465GB })
            Disks = @([pscustomobject]@{ Name = 'KINGSTON SNVS500G'; Media = 'SSD'; Nvme = $true; Usb = $false; SizeBytes = 500GB; Health = 'Healthy' })
            LastBoot = [datetime]'2026-11-04T08:14:00' }
        $rows = @(ConvertTo-PcSummaryRows $s ([datetime]'2026-11-05T12:30:00'))
        Assert-Equal 'Windows|Computer|Processor|Memory|Graphics card|Disk space|Drives|Last full start' (($rows | ForEach-Object Label) -join '|') 'labels'
        Assert-Equal 'Windows 11 Pro, version 25H2 (build 26300.100)' $rows[0].Value 'Windows'
        Assert-Equal 'Gigabyte A520M K V2 · desktop' $rows[1].Value 'computer'
        Assert-Equal '32 GB' $rows[3].Value 'installed memory in whole gigabytes (what is in use has its own card)'
        Assert-True ($rows[6].Value -like 'KINGSTON SNVS500G · SSD NVMe · * · healthy') "drive: $($rows[6].Value)"
        Assert-True ($rows[7].Value -like '*, 1 d 4 h ago') "uptime: $($rows[7].Value)"
        # Missing facts are left out rather than shown empty
        $bare = @(ConvertTo-PcSummaryRows ([pscustomobject]@{ Windows = 'Windows 10 Home'; Maker = ''; Model = ''; Gpus = @(); Volumes = @(); Disks = @() }))
        Assert-Equal 'Windows' (($bare | ForEach-Object Label) -join '|') 'only what was read'
        Assert-Equal 'Gigabyte' (Get-PcCompanyName 'Gigabyte Technology Co., Ltd.') 'maker suffixes'
        Assert-Equal 'Dell|ASUSTeK|Micro-Star International|LENOVO' (@('Dell Inc.', 'ASUSTeK COMPUTER INC.', 'Micro-Star International Co., Ltd.', 'LENOVO') | ForEach-Object { Get-PcCompanyName $_ }) 'other makers'
    }

    Test-Case 'dashboard right now: processor, memory, drive and battery from two samples, and the three header numbers' {
        # Processor: kernel time includes idle; 40 of 100 ticks busy
        Assert-Equal 40 (ConvertTo-PcCpuPercent ([pscustomobject]@{ Idle = 0; Kernel = 0; User = 0 }) ([pscustomobject]@{ Idle = 60; Kernel = 80; User = 20 })) 'busy share'
        Assert-Equal $null (ConvertTo-PcCpuPercent $null ([pscustomobject]@{ Idle = 1; Kernel = 1; User = 1 })) 'one sample is not enough'
        Assert-Equal $null (ConvertTo-PcCpuPercent ([pscustomobject]@{ Idle = 5; Kernel = 5; User = 5 }) ([pscustomobject]@{ Idle = 5; Kernel = 5; User = 5 })) 'no time passed'
        $before = [pscustomobject]@{ Cpu = [pscustomobject]@{ Idle = 0; Kernel = 0; User = 0 } }
        $sample = [pscustomobject]@{ Cpu = [pscustomobject]@{ Idle = 75; Kernel = 90; User = 10 }
            Memory = [pscustomobject]@{ TotalBytes = 16GB; UsedBytes = 4GB }
            Disk = [pscustomobject]@{ Letter = 'C:'; TotalBytes = 500GB; FreeBytes = 100GB }
            Battery = [pscustomobject]@{ Percent = 63; Charging = $true } }
        $m = ConvertTo-PcLiveMeters $before $sample
        Assert-Equal '25%|25|Processor' ('{0}|{1}|{2}' -f $m.Cpu.Value, $m.Cpu.Percent, $m.Cpu.Label) 'processor'
        Assert-Equal 25 $m.Memory.Percent 'memory share'
        Assert-True ($m.Memory.Value -like '4*GB of 16*GB') "memory text: $($m.Memory.Value)"
        Assert-Equal 80 $m.Disk.Percent 'drive used share'
        Assert-Equal 'Drive C:' $m.Disk.Label 'drive label'
        Assert-Equal '63% · charging' $m.Battery.Value 'battery charging'
        # A desktop: no battery card; a memory that couldn't be read: no memory meter
        $m = ConvertTo-PcLiveMeters $null ([pscustomobject]@{ Cpu = $null; Memory = $null; Disk = $null; Battery = $null })
        Assert-True ($null -eq $m.Battery -and $null -eq $m.Memory -and $m.Cpu.Value -eq '...') 'nothing invented'
        $live = Get-PcLiveSample
        Assert-True ($live.Memory.TotalBytes -gt 0 -and $live.Disk.TotalBytes -gt 0 -and $live.Cpu.Kernel -gt 0) 'this PC answers the live reads'

        $data = [pscustomobject]@{
            Summary = [pscustomobject]@{ Volumes = @([pscustomobject]@{ Letter = $env:SystemDrive; FreeBytes = 28GB; SizeBytes = 465GB }, [pscustomobject]@{ Letter = 'Z:'; FreeBytes = 1GB; SizeBytes = 2GB }) }
            Changes = @([pscustomobject]@{ Category = 'privacy'; State = 'Applied' }, [pscustomobject]@{ Category = 'devices'; State = 'Applied' },
                [pscustomobject]@{ Category = 'performance'; State = 'NotApplied' }, [pscustomobject]@{ Category = $null; State = 'Applied' })
            Startup = [pscustomobject]@{ Total = 16; Off = 5 }
        }
        $hero = @(ConvertTo-PcHeroStats $data)
        Assert-Equal "$(Format-PcBytes 28GB)|free on $($env:SystemDrive)" ('{0}|{1}' -f $hero[0].Value, $hero[0].Label) 'free space of the Windows drive'
        Assert-Equal '2' $hero[1].Value 'changes in place, devices included, a record without a page left out'
        Assert-Equal '11' $hero[2].Value 'programs that start with Windows'
        Assert-Equal 1 @(ConvertTo-PcHeroStats ([pscustomobject]@{ Summary = $null; Changes = @(); Startup = $null })).Count 'numbers that could not be read are left out'
    }

    Test-Case 'quick search finds pages and settings, accents and case aside, and only opens pages' {
        . (Join-Path $root 'src\UI\Window.ps1')
        $pages = @(
            [pscustomobject]@{ Id = 'memory'; Title = 'Memória'; Intro = 'Quanto está em uso'; Icon = 'm' }
            [pscustomobject]@{ Id = 'privacy'; Title = 'Privacidade'; Intro = 'Telemetria e anúncios'; Icon = 'p' }
            [pscustomobject]@{ Id = 'cleanup'; Title = 'Limpeza'; Intro = 'Libera espaço da memória do disco'; Icon = 'c' })
        $tweaks = @(
            [pscustomobject]@{ Id = 'privacy.ads'; Title = 'Desligar o ID de anúncios'; Description = 'Apps param de usar'; Category = 'privacy' }
            [pscustomobject]@{ Id = 'x.orphan'; Title = 'Memoria órfã'; Description = ''; Category = 'nowhere' })
        Assert-Equal 'memory|cleanup' ((Find-PcPaletteEntries 'MEMORIA' $pages $tweaks).Id -join '|') 'page name first, then a page that mentions it; a setting of an unknown page is left out'
        $hits = @(Find-PcPaletteEntries 'anuncios' $pages $tweaks)
        Assert-Equal 'privacy.ads|privacy' ($hits.Id -join '|') 'a setting by name comes before a page that only mentions it'
        Assert-Equal 'tweak|privacy|Privacidade|p' ('{0}|{1}|{2}|{3}' -f $hits[0].Kind, $hits[0].Page, $hits[0].Detail, $hits[0].Icon) 'a setting opens its page'
        Assert-Equal 'memory|privacy|cleanup' ((Find-PcPaletteEntries '  ' $pages $tweaks).Id -join '|') 'nothing typed: every page, in order'
        Assert-Equal 0 @(Find-PcPaletteEntries 'zzz' $pages $tweaks).Count 'no match'
        Assert-Equal 1 @(Find-PcPaletteEntries 'a' $pages $tweaks -Max 1).Count 'at most Max'
        # The palette only selects a navigation item: no action function is called from it
        $code = [IO.File]::ReadAllText((Join-Path $root 'src\UI\Window.ps1'))
        $body = [regex]::Match($code, '(?s)function Invoke-PcPaletteEntry.*?\n}').Value
        Assert-True ($body -and $body -notmatch 'Invoke-Pc(Primary|Secondary|Apply|Run|Remove|Install|Update|Set)') 'opening an entry runs nothing'
    }

    Write-Host "`nAutomatic analysis" -ForegroundColor Cyan

    Test-Case 'analysis: recommends only what is missing, ticks only what is safe and can be undone' {
        $tw = {
            param($Id, $Risk = 'safe', $Conflicts = $null, $Category = 'privacy', $Requires = $null)
            [pscustomobject]@{ id = $Id; risk = $Risk; category = $Category; conflictsWith = $Conflicts; requires = $Requires; reference = 'https://learn.microsoft.com/x'
                evidence = 'learn'; title = [pscustomobject]@{ en = "T $Id" }; description = [pscustomobject]@{ en = "D $Id" } }
        }
        $catalog = @(
            (& $tw 'a.safe'), (& $tw 'a.mod' 'moderate'), (& $tw 'a.adv' 'advanced'), (& $tw 'a.done'), (& $tw 'a.na'), (& $tw 'a.err'), (& $tw 'a.part'),
            (& $tw 'p.high' 'moderate' @('p.ult') 'performance' ([pscustomobject]@{ restart = $true })), (& $tw 'p.ult' 'moderate' @('p.high') 'performance'),
            (& $tw 'q.one' 'safe' @('q.two')), (& $tw 'q.two' 'safe' @('q.one')),
            (& $tw 'r.one' 'safe' @('r.two')), (& $tw 'r.two' 'safe' @('r.one')))
        $states = @{ 'a.safe' = 'NotApplied'; 'a.mod' = 'NotApplied'; 'a.adv' = 'NotApplied'; 'a.done' = 'Applied'; 'a.na' = 'NotApplicable'; 'a.err' = 'Error'
            'a.part' = 'Partial'; 'p.high' = 'NotApplied'; 'p.ult' = 'NotApplied'; 'q.one' = 'NotApplied'; 'q.two' = 'Applied'; 'r.one' = 'NotApplied'; 'r.two' = 'NotApplied' }
        $presets = @(
            [pscustomobject]@{ id = 'one'; name = [pscustomobject]@{ en = 'One' }; tweaks = @('a.safe', 'a.mod', 'a.adv', 'a.done', 'a.na', 'a.err', 'p.high', 'missing.id') }
            [pscustomobject]@{ id = 'two'; name = [pscustomobject]@{ en = 'Two' }; tweaks = @('a.safe', 'a.part', 'p.ult', 'q.one', 'r.one') })
        $cleanup = @(
            [pscustomobject]@{ Id = 'user-temp'; Name = 'Temp'; Bytes = [int64]100; Files = 3; Available = $true; BlockedKey = $null }
            [pscustomobject]@{ Id = 'recycle-bin'; Name = 'Bin'; Bytes = [int64]50; Files = 1; Available = $true; BlockedKey = $null }
            [pscustomobject]@{ Id = 'windows-temp'; Name = 'Win temp'; Bytes = [int64]0; Files = 0; Available = $true; BlockedKey = $null }
            [pscustomobject]@{ Id = 'wu-cache'; Name = 'WU'; Bytes = [int64]0; Files = 0; Available = $false; BlockedKey = 'cleanup.rebootPending' })
        $apps = @(
            [pscustomobject]@{ Package = 'App.Safe'; Name = 'Safe app'; Note = ''; Risk = 'safe'; Installed = $true }
            [pscustomobject]@{ Package = 'App.Caution'; Name = 'Caution app'; Note = 'x'; Risk = 'caution'; Installed = $true }
            [pscustomobject]@{ Package = 'App.Gone'; Name = 'Gone app'; Note = ''; Risk = 'safe'; Installed = $false })
        $startup = @(
            [pscustomobject]@{ Id = 'HKCU|Run|On'; Name = 'On'; Command = 'on.exe'; Source = 'Run'; Publisher = 'Pub'; Enabled = $true }
            [pscustomobject]@{ Id = 'HKCU|Run|Off'; Name = 'Off'; Command = 'off.exe'; Source = 'Run'; Publisher = ''; Enabled = $false })

        # r.two isn't in place any more but is still in the journal: the engine would refuse r.one
        $r = @(ConvertTo-PcRecommendations -Catalog $catalog -Presets $presets -States $states -Recorded @('r.two') -Cleanup $cleanup -Apps $apps -Startup $startup)
        Assert-Equal 'tweak|a.safe|True tweak|a.mod|False tweak|p.high|False tweak|a.part|True cleanup|user-temp|True cleanup|recycle-bin|False cleanup|wu-cache|False app|App.Safe|False startup|HKCU|Run|On|False' (
            ($r | ForEach-Object { '{0}|{1}|{2}' -f $_.Area, $_.Id, $_.Ticked }) -join ' ') 'what is listed and what comes ticked'
        Assert-Equal 'One, Two' (@(($r | Where-Object Id -eq 'a.safe').Profiles) -join ', ') 'both profiles named, listed once'
        Assert-Equal $false ($r | Where-Object Id -eq 'wu-cache').Enabled 'a cleanup that cannot run now has no tick box'

        $cards = @($r | ForEach-Object { ConvertTo-PcRecommendationCard $_ })
        $high = $cards | Where-Object Id -eq 'tweak|p.high'
        Assert-True ($high.Meta -like '*Has side effects*' -and $high.Meta -like '*Needs a restart*') "moderate and restart said: $($high.Meta)"
        Assert-Equal 'Performance' $high.Tag 'the page it belongs to'
        Assert-Equal "Can be undone|Can't be undone|Can be reinstalled (needs internet)|Can be turned back on" ((@('tweak|a.safe', 'cleanup|user-temp', 'app|App.Safe', 'startup|HKCU|Run|On') | ForEach-Object { $id = $_; ($cards | Where-Object Id -eq $id).Badge }) -join '|') 'how each one comes back'
        $wu = $cards | Where-Object Id -eq 'cleanup|wu-cache'
        Assert-True (-not $wu.IsEnabled -and -not $wu.IsSelected) 'blocked cleanup neither enabled nor ticked'
        Assert-Equal (Get-PcText 'cleanup.rebootPending') $wu.Meta 'says why'
        Assert-Equal 3 @($cards | Where-Object { $_.IsSelected }).Count 'ticked: the two safe tweaks and the temp files'
        $n = Get-PcRecommendationCounts @($r | Where-Object { $_.Ticked })
        Assert-Equal '2|1|100|0|0' ('{0}|{1}|{2}|{3}|{4}' -f $n.Tweaks, $n.Cleanup, $n.CleanupBytes, $n.Apps, $n.Startup) 'counts of what will run'

        # Nothing chosen: nothing listed but what is always there to review
        $none = @(ConvertTo-PcRecommendations -Catalog $catalog -Presets @() -States $states -Cleanup @() -Apps @() -Startup @())
        Assert-Equal 0 $none.Count 'no profile, no tweak recommendations'
        # A tweak the catalog marks as not reversible is never ticked and says so
        $oneWay = & $tw 'w.once'
        $oneWay | Add-Member -NotePropertyName reversible -NotePropertyValue $false
        $w = @(ConvertTo-PcRecommendations -Catalog @($oneWay) -Presets @([pscustomobject]@{ id = 'w'; name = 'W'; tweaks = @('w.once') }) -States @{ 'w.once' = 'NotApplied' })
        Assert-Equal 'False|none' ('{0}|{1}' -f $w[0].Ticked, $w[0].Undo) 'not reversible: not ticked, cannot be undone'
    }

    Test-Case 'analysis: the confirmation cannot be accepted without ticking that the choice is yours' {
        . (Join-Path $root 'src\UI\Window.ps1')
        $dialog = New-PcAnalysisDialog ([pscustomobject]@{ Tweaks = 2; Cleanup = 1; CleanupBytes = 100MB; Apps = 1; Startup = 0 })
        $d = $script:PcDialog
        Assert-True (-not $d.Agree.IsChecked -and -not $d.Confirm.IsEnabled) 'Apply starts off, the box unticked'
        Assert-True ($d.Cancel.IsDefault -and $d.Cancel.IsCancel -and -not $d.Confirm.IsDefault) 'Enter and Esc cancel'
        Assert-Equal 3 @($d.Changes.ItemsSource).Count 'one line per area that runs'
        Assert-True (@($d.Changes.ItemsSource)[2] -like '*internet*') 'the apps line says reinstalling needs internet'
        $d.Agree.IsChecked = $true
        Assert-True $d.Confirm.IsEnabled 'ticking it turns Apply on'
        $d.Agree.IsChecked = $false
        Assert-True (-not $d.Confirm.IsEnabled) 'unticking turns it off again'
        $dialog.Close()
    }

    Test-Case 'analysis: applying runs only the ids given, area by area, and one failing area does not stop the rest' {
        [void](Set-PcRegistryValue 'HKLM:\SOFTWARE\PcRec' 'Already' 'DWord' 1)
        $recA = New-TestTweak 't.rec.a' @(New-RegAction 'HKLM:\SOFTWARE\PcRec' 'A' 'DWord' 1)
        $recA | Add-Member -NotePropertyName requires -NotePropertyValue ([pscustomobject]@{ restart = $true })
        $recB = New-TestTweak 't.rec.b' @(New-RegAction 'HKLM:\SOFTWARE\PcRec' 'Already' 'DWord' 1)
        $recC = New-TestTweak 't.rec.c' @(New-RegAction 'HKLM:\SOFTWARE\PcRec' 'C' 'DWord' 1)
        $script:RecCatalog = @($recA, $recB, $recC)
        $script:RecTempFolder = Join-Path $testData 'rec-temp'
        New-Item -ItemType Directory -Force -Path $script:RecTempFolder | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $script:RecTempFolder 'old.tmp'), (New-Object byte[] 2048))
        (Get-Item (Join-Path $script:RecTempFolder 'old.tmp')).LastWriteTime = (Get-Date).AddDays(-3)
        $script:RecApps = @(Get-PcAppCatalog | ForEach-Object package)
        $script:RecStartupOff = @()
        $saved = @{}
        foreach ($fn in 'Import-PcTweaks', 'Get-PcCleanupFolders', 'Remove-PcAppxPackage', 'Set-PcStartupItemEnabled') { $saved[$fn] = (Get-Item "function:$fn").ScriptBlock }
        try {
            function script:Import-PcTweaks { $script:RecCatalog }
            function script:Get-PcCleanupFolders([string]$Id) { if ($Id -eq 'user-temp') { $script:RecTempFolder } }
            function script:Get-AppxPackage { [CmdletBinding()] param([string]$Name) if ($Name -eq $script:RecApps[0]) { [pscustomobject]@{ PackageFullName = "$($Name)_1.0_x64" } } }
            function script:Remove-PcAppxPackage([string]$FullName) { }
            function script:Set-PcStartupItemEnabled([string]$Id, [bool]$Enabled) {
                if ($Id -like '*Locked') { throw 'fake: access denied' }
                $script:RecStartupOff += "$Id=$Enabled"
            }
            Assert-Equal $script:RecTempFolder (Get-PcCleanupFolders 'user-temp') 'cleanup points at the test folder'

            $res = Invoke-PcRecommendations -TweakIds 't.rec.a', 't.rec.b', 't.rec.missing' -CleanupIds 'user-temp', 'nope' -AppPackages $script:RecApps[0] `
                -StartupIds 'HKCU|Run|One', 'HKCU|Run|Locked' -Names @{ 'tweak|t.rec.missing' = 'Missing tweak'; 'startup|HKCU|Run|Locked' = 'Locked app' }
            Assert-Equal '1|1|1|2048|1|1' ('{0}|{1}|{2}|{3}|{4}|{5}' -f $res.Changed, $res.AlreadySet, $res.Cleaned, $res.Freed, $res.AppsRemoved, $res.StartupOff) 'what happened'
            Assert-Equal ('tweak|t.rec.a tweak|t.rec.b cleanup|user-temp app|{0} startup|HKCU|Run|One' -f $script:RecApps[0]) (@($res.Done) -join ' ') 'done, to mark the cards'
            Assert-Equal 3 @($res.Failed).Count 'the missing tweak, the unknown cleanup and the locked startup entry'
            Assert-True (@($res.Failed) -like 'Missing tweak:*') 'failures are named'
            Assert-True $res.Restart 'a tweak that needs a restart says so'
            Assert-Equal 'NotApplied' (Get-PcTweakState $recC) 'a tweak that was not chosen is left alone'
            Assert-Equal 'HKCU|Run|One=False' ($script:RecStartupOff -join ',') 'startup turned off, not deleted'
        } finally {
            foreach ($fn in $saved.Keys) { Set-Item -LiteralPath "function:script:$fn" -Value $saved[$fn] }
            Remove-Item -LiteralPath 'function:script:Get-AppxPackage' -ErrorAction SilentlyContinue
            foreach ($t in $recA, $recB) { if (Get-PcJournalEntry $t) { [void](Undo-PcTweak $t) } }
        }
        Assert-True ((${function:Set-PcStartupItemEnabled}).ToString() -match 'Invalid startup item id') 'the real startup switch is back'
    }

    Write-Host "`nProgram updates (winget)" -ForegroundColor Cyan

    # Saved from a real "winget upgrade" with several sources (five columns), shortened
    $script:WingetSample = @(
        'Name                                                         Id                           Version       Available     Source'
        '----------------------------------------------------------------------------------------------------------------------------'
        '@BIOS                                                        GIGABYTE.BIOS                4.24.0130.1   4.26.0930.1   winget'
        'App Installer                                                Microsoft.AppInstaller       1.29.379.0    1.29.380      winget'
        'Git                                                          Git.Git                      2.54.0        2.56.1        winget'
        'Microsoft Visual C++ v14 Redistributable (x86) - 14.51.36247 Microsoft.VCRedist.2015+.x86 14.51.36247.0 14.52.37029.0 winget'
        '4 upgrades available.') -join "`r`n"
    # The form PitCrew really gets: "--source winget" leaves the Source column out
    $script:WingetSampleOneSource = @(
        'Name                                                         Id                           Version       Available'
        '----------------------------------------------------------------------------------------------------------------------'
        '@BIOS                                                        GIGABYTE.BIOS                4.24.0130.1   4.26.0930.1'
        'Microsoft Visual C++ v14 Redistributable (x86) - 14.51.36247 Microsoft.VCRedist.2015+.x86 14.51.36247.0 14.52.37029.0'
        '2 upgrades available.') -join "`r`n"

    Test-Case 'updates: the winget table is read by column position, in any language' {
        $whole = ConvertFrom-PcWingetTable $script:WingetSample
        $t = @($whole.Rows)
        Assert-Equal 4 $t.Count 'four programs, the footer left out'
        Assert-True $whole.Complete 'the footer count matches'
        $one = ConvertFrom-PcWingetTable $script:WingetSampleOneSource
        Assert-Equal 'GIGABYTE.BIOS|4.26.0930.1|;Microsoft.VCRedist.2015+.x86|14.52.37029.0|' ((@($one.Rows) | ForEach-Object { '{0}|{1}|{2}' -f $_.Id, $_.Available, $_.Source }) -join ';') 'four columns, no Source'
        Assert-True $one.Complete 'complete'
        $vc = $t | Where-Object Id -like '*VCRedist*'
        Assert-Equal 'Microsoft Visual C++ v14 Redistributable (x86) - 14.51.36247|Microsoft.VCRedist.2015+.x86|14.51.36247.0|14.52.37029.0|winget' (
            '{0}|{1}|{2}|{3}|{4}' -f $vc.Name, $vc.Id, $vc.Version, $vc.Available, $vc.Source) 'the widest row, columns touching'
        # A title of two words, a Chinese name (two cells a character), an id winget cut short,
        # a footer and a second table that needs explicit targeting
        $pt = @(
            'Nome                 Id                    Versão   Versão disponível Origem'
            '------------------------------------------------------------------------------'
            'Git                  Git.Git               2.54.0   2.56.1            winget'
            ('{0}             Vendor.Chinese        1.0      1.1               winget' -f ([string][char]0x4E2D + [char]0x6587 + [char]0x8F6F + [char]0x4EF6))
            ('Programa Comprido    Vendor.VeryLongIdent{0} 3.0      3.1               winget' -f [char]0x2026)
            '3 atualizações disponíveis.'
            ''
            'Os pacotes a seguir exigem direcionamento explícito:'
            'Nome   Id         Versão Disponível Origem'
            '---------------------------------------------'
            'Pinned Pin.App    1.0    2.0        winget') -join "`n"
        $p = @((ConvertFrom-PcWingetTable $pt).Rows)
        Assert-Equal 'Git.Git|Vendor.Chinese|Vendor.VeryLongIdent' ((($p | ForEach-Object Id) -join '|') -replace [char]0x2026, '') 'first table only'
        Assert-Equal '1.1|winget' ('{0}|{1}' -f $p[1].Available, $p[1].Source) 'wide characters keep the columns aligned'
        Assert-Equal 'False|False|True' (($p | ForEach-Object Truncated) -join '|') 'a cut id is marked, never sent to winget'
        Assert-Equal $null (ConvertFrom-PcWingetTable 'No installed package found matching input criteria.') 'no table'
        # Spinner lines rewritten with carriage returns keep what was written last
        $spin = ConvertFrom-PcWingetTable ("  -`r  \`r" + $script:WingetSample)
        Assert-Equal 4 @($spin.Rows).Count 'progress spinner ignored'
        # Only the explicit-targeting table (pinned packages): nothing to offer, the pin is respected
        $explicit = @(
            'No available upgrade found.'
            ''
            'The following packages have an upgrade available, but require explicit targeting for upgrade:'
            'Name    Id               Version Available Source'
            '--------------------------------------------------'
            'Node.js OpenJS.NodeJS.22 22.1    24.2      winget') -join "`n"
        $pinned = ConvertFrom-PcWingetTable $explicit
        Assert-Equal '0|True' ('{0}|{1}' -f @($pinned.Rows).Count, $pinned.PinnedOnly) 'a pinned package is never offered, and the page says why'
        # A row this reader can't measure (an emoji winget counts as two cells) is not lost quietly
        $emoji = @(
            'Name        Id          Version Available'
            '------------------------------------------'
            ('Party {0}   Fun.Party   1.0     2.0' -f [string][char]0x2705)
            'Git         Git.Git     2.54.0  2.56.1'
            '2 upgrades available.') -join "`n"
        $e = ConvertFrom-PcWingetTable $emoji
        Assert-Equal 'Git.Git|False' ('{0}|{1}' -f ((@($e.Rows) | ForEach-Object Id) -join ','), $e.Complete) 'incomplete, not "the rest is up to date"'
        # The same in the middle of the table: the rows after it are still read
        $middle = @(
            'Name        Id          Version Available'
            '------------------------------------------'
            'Alpha       Alpha.App   1.0     1.1'
            ('Party {0}   Fun.Party   1.0     2.0' -f [string][char]0x2705)
            'Git         Git.Git     2.54.0  2.56.1'
            'Zed         Zed.Zed     0.1     0.2'
            '4 upgrades available.') -join "`n"
        $m = ConvertFrom-PcWingetTable $middle
        Assert-Equal 'Alpha.App,Git.Git,Zed.Zed|False' ('{0}|{1}' -f ((@($m.Rows) | ForEach-Object Id) -join ','), $m.Complete) 'rows after an unreadable one are kept, and the list is marked incomplete'
    }

    Test-Case 'updates: only valid ids reach winget, winget itself goes last, and every code is explained' {
        Assert-Equal 'True|True|False|False|False|False' ((@('Microsoft.VCRedist.2015+.x86', 'Git.Git', 'a b', 'x"y', '--source=evil', "Git.Git`n") | ForEach-Object { Test-PcWingetId $_ }) -join '|') 'ids'
        Assert-Equal 'updated|notApplicable|upToDate|inUse|restartToFinish|adminContext|failed' (
            (@(0, -1978335189, 0x8A15004F, 0x8A150101, 2316632329, 0x8A150056, 12345) | ForEach-Object { Get-PcWingetResult $_ }) -join '|') 'signed, hex and unsigned codes alike; "no applicable update" is not "up to date"'
        # The real winget refuses to run under the test redirect, so a replacement that didn't take
        # can't upgrade or search for real; and nothing needing quotes reaches its command line
        $refused = $false
        try { [void](Invoke-PcWinget -Arguments @('--version')) } catch { $refused = $_.Exception.Message -like '*Refusing to change the real system*' }
        Assert-True $refused 'the real winget is blocked in tests'
        $script:WingetCalls = New-Object System.Collections.Generic.List[string]
        $script:WingetOutput = $script:WingetSample
        $script:WingetExit = 0
        $realInvoke = ${function:Invoke-PcWinget}
        try {
            function script:Invoke-PcWinget([string[]]$Arguments, [int]$TimeoutSec) {
                $script:WingetCalls.Add(($Arguments -join ' '))
                if ($Arguments[0] -eq 'upgrade' -and $Arguments -contains '--id') {
                    $id = $Arguments[[array]::IndexOf($Arguments, '--id') + 1]
                    $code = switch ($id) { 'PitCrewTest.Busy' { -1978334975 } 'PitCrewTest.Reboot' { -1978334965 } default { 0 } }
                    return [pscustomobject]@{ ExitCode = $code; Output = '' }
                }
                [pscustomobject]@{ ExitCode = $script:WingetExit; Output = $script:WingetOutput }
            }
            $list = Get-PcProgramUpdates
            Assert-Equal '@BIOS|App Installer|Git|Microsoft Visual C++ v14 Redistributable (x86) - 14.51.36247' ((@($list.Updates) | ForEach-Object Name) -join '|') 'sorted by name'
            Assert-True $list.Complete 'whole list read'
            Assert-Equal 'upgrade --source winget --disable-interactivity' $script:WingetCalls[0] 'listing: community catalog only, no agreements accepted'
            $script:WingetOutput = 'No installed package found matching input criteria.'; $script:WingetExit = -1978335212
            Assert-Equal 0 @((Get-PcProgramUpdates).Updates).Count 'nothing to update is an empty list'
            $script:WingetOutput = 'Failed when searching source: winget'; $script:WingetExit = -1978335217
            $threw = $false
            try { [void](Get-PcProgramUpdates) } catch { $threw = $_.Exception.Message -like '*searching source*' }
            Assert-True $threw 'a winget error is shown, not taken for "up to date"'

            # Made-up ids only: even a call that reached the real winget would find nothing
            $script:WingetCalls.Clear()
            $r = @(Update-PcPrograms -Ids 'Microsoft.AppInstaller', 'PitCrewTest.One', 'bad id', 'PitCrewTest.Busy', 'PitCrewTest.One' -Names @{ 'PitCrewTest.One' = 'One' })
            Assert-Equal 'PitCrewTest.One|PitCrewTest.Busy|Microsoft.AppInstaller' (($script:WingetCalls | ForEach-Object { ($_ -split ' ')[2] }) -join '|') 'the bad id never ran; each id once; winget itself last'
            Assert-Equal 'upgrade --id PitCrewTest.One --exact --source winget --silent --accept-package-agreements --disable-interactivity' $script:WingetCalls[0] 'exact id, community catalog, silent'
            Assert-Equal 'One:updated|bad id:failed|PitCrewTest.Busy:inUse|Microsoft.AppInstaller:updated' (($r | ForEach-Object { '{0}:{1}' -f $_.Name, $_.Result }) -join '|') 'one result each'
            # An installer that restarts the PC: the rest waits instead of being cut off
            $script:WingetCalls.Clear()
            $r = @(Update-PcPrograms -Ids 'PitCrewTest.Reboot', 'PitCrewTest.One')
            Assert-Equal 'restarting|skipped' (($r | ForEach-Object Result) -join '|') 'the rest of the batch is skipped'
            Assert-Equal 1 $script:WingetCalls.Count 'nothing ran after the restart started'
        } finally { Set-Item -LiteralPath 'function:script:Invoke-PcWinget' -Value $realInvoke }
        Assert-True ((${function:Invoke-PcWinget}).ToString() -match 'Assert-PcRealSystem') 'the guarded winget is back'
    }

    Write-Host "`nSecurity and privacy" -ForegroundColor Cyan

    Test-Case 'security: camera, microphone and location show who used them and when, newest first' {
        $base = "HKCU:\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\webcam"
        $real = Resolve-PcRegistryPath $base
        New-Item -Path "$real\Microsoft.WindowsCamera_8wekyb3d8bbwe" -Force | Out-Null
        New-Item -Path "$real\NonPackaged\C:#Tools#meet.exe" -Force | Out-Null
        New-Item -Path "$real\NonPackaged\C:#Tools#never.exe" -Force | Out-Null
        Set-ItemProperty -LiteralPath $real -Name 'Value' -Value 'Allow'
        $old = ([datetime]'2026-11-01T10:00:00').ToFileTime(); $older = ([datetime]'2026-10-01T10:00:00').ToFileTime()
        New-ItemProperty -LiteralPath "$real\Microsoft.WindowsCamera_8wekyb3d8bbwe" -Name 'LastUsedTimeStart' -PropertyType QWord -Value $older | Out-Null
        New-ItemProperty -LiteralPath "$real\Microsoft.WindowsCamera_8wekyb3d8bbwe" -Name 'LastUsedTimeStop' -PropertyType QWord -Value ($older + 600000000) | Out-Null
        # Started and never stopped: in use now
        New-ItemProperty -LiteralPath "$real\NonPackaged\C:#Tools#meet.exe" -Name 'LastUsedTimeStart' -PropertyType QWord -Value $old | Out-Null
        New-ItemProperty -LiteralPath "$real\NonPackaged\C:#Tools#meet.exe" -Name 'LastUsedTimeStop' -PropertyType QWord -Value 0 | Out-Null
        $u = Get-PcCapabilityUsage 'webcam' ([datetime]'2026-10-15')
        Assert-Equal $true $u.Allowed 'apps allowed'
        Assert-Equal 'meet.exe|Microsoft.WindowsCamera' (($u.Apps | ForEach-Object App) -join '|') 'never-used entry left out; newest first; names readable'
        Assert-Equal 'True|False' (($u.Apps | ForEach-Object InUse) -join '|') 'in use now'
        # A record left open by a crash before the PC last booted is not "in use now"
        $later = Get-PcCapabilityUsage 'webcam' ([datetime]'2026-11-20')
        Assert-Equal 'False|False' (($later.Apps | ForEach-Object InUse) -join '|') 'stale record'
        Assert-Equal 0 @((Get-PcCapabilityUsage 'microphone').Apps).Count 'nothing recorded, nothing listed'
        # A network path is never opened to read a description
        Assert-Equal 'app.exe' (Get-PcCapabilityAppName '##server#share#app.exe' $false) 'UNC path: name only'
    }

    Test-Case 'security: facts become cards that say what is on, off or unknown, never a score' {
        $now = [datetime]'2026-11-29T12:00:00'
        $facts = [pscustomobject]@{
            IsAdmin = $false; OtherUser = $false
            Antivirus = [pscustomobject]@{ Products = @('Windows Defender', 'Other AV'); ProductsRead = $true; Defender = [pscustomobject]@{ RealTime = $false; Mode = 'Passive Mode'; SignatureAge = 1 } }
            Firewall = @([pscustomobject]@{ Profile = 'Domain'; Enabled = $true }, [pscustomobject]@{ Profile = 'Public'; Enabled = $false })
            SecureBoot = 0; Tpm = $null; Encryption = $null; Uac = 1; UacAdminPrompt = 0; MemoryIntegrity = $null; SmartAppControl = 2
            LastUpdate = [datetime]'2026-09-01'
            Capabilities = @(
                [pscustomobject]@{ Capability = 'microphone'; Allowed = $false; Apps = @() }
                [pscustomobject]@{ Capability = 'location'; Allowed = $null; Apps = @(); Failed = $true })
            Listening = @(
                [pscustomobject]@{ Process = 'svchost'; ProcessId = 1; Services = @('RpcSs'); Network = @(135); Local = @() }
                [pscustomobject]@{ Process = 'helper'; ProcessId = 2; Services = @(); Network = @(); Local = @(5000) })
        }
        $cards = @(ConvertTo-PcSecurityCards $facts $now)
        $by = @{}; foreach ($c in $cards) { $by[$c.Title] = $c }
        Assert-Equal 'Registered with Windows|neutral' ('{0}|{1}' -f $by['Antivirus'].Badge, $by['Antivirus'].BadgeKind) 'another antivirus: registered, not judged'
        Assert-True ($by['Antivirus'].Detail -like '*passive*') 'Defender in passive mode is said'
        Assert-Equal 'Off|warn' ('{0}|{1}' -f $by['Firewall'].Badge, $by['Firewall'].BadgeKind) 'one network without firewall'
        Assert-Equal 'Needs administrator' $by['TPM'].Badge 'TPM needs admin'
        Assert-Equal 'Needs administrator' $by['Drive encryption (BitLocker)'].Badge 'encryption needs admin'
        Assert-Equal 'Off|warn' ('{0}|{1}' -f $by['Secure Boot'].Badge, $by['Secure Boot'].BadgeKind) 'Secure Boot off'
        Assert-Equal 'Evaluating' $by['Smart App Control'].Badge 'Smart App Control in evaluation'
        Assert-Equal '89 days ago|warn' ('{0}|{1}' -f $by['Windows updates'].Badge, $by['Windows updates'].BadgeKind) 'an old last update is flagged'
        Assert-Equal 'Blocked' $by['Microphone'].Badge 'microphone blocked for apps'
        Assert-Equal "Couldn't read" $by['Location'].Badge 'a capability that could not be read keeps its card'
        Assert-Equal 'On, never asks|warn' ('{0}|{1}' -f $by['User Account Control (UAC)'].Badge, $by['User Account Control (UAC)'].BadgeKind) 'UAC that never asks is not "asks before"'
        Assert-Equal "Couldn't read" $by['Memory integrity'].Badge 'memory integrity unknown, not "off"'
        Assert-True ($by['Programs waiting for network connections'].Detail -like 'svchost (RpcSs): 135*Only accept connections from this PC: 1*TCP*') "ports: $($by['Programs waiting for network connections'].Detail)"
        Assert-True (@($cards | Where-Object { $_.Badge -match '\d+\s*/\s*\d+|score' }).Count -eq 0) 'no score anywhere'
        Assert-Equal 'yesterday' (Format-PcAgo ([datetime]'2026-11-28T09:00') $now) 'one day has its own word'
        # Nothing answered about antivirus: unknown, not "off". Nor when only Defender answered,
        # switched off: that is how it looks when another antivirus protects the PC.
        foreach ($defender in @($null, [pscustomobject]@{ RealTime = $false; Mode = 'Normal'; SignatureAge = 3 })) {
            $facts.Antivirus = [pscustomobject]@{ Products = @(); ProductsRead = $false; Defender = $defender }
            $by2 = @{}; foreach ($c in @(ConvertTo-PcSecurityCards $facts $now)) { $by2[$c.Title] = $c }
            Assert-Equal "Couldn't read" $by2['Antivirus'].Badge 'unreadable antivirus'
        }
        # Windows Security answered with no product and Defender is off: that really is off
        $facts.Antivirus = [pscustomobject]@{ Products = @(); ProductsRead = $true; Defender = [pscustomobject]@{ RealTime = $false; Mode = 'Normal'; SignatureAge = 3 } }
        $by3 = @{}; foreach ($c in @(ConvertTo-PcSecurityCards $facts $now)) { $by3[$c.Title] = $c }
        Assert-Equal 'Off|warn' ('{0}|{1}' -f $by3['Antivirus'].Badge, $by3['Antivirus'].BadgeKind) 'known to be off'
    }

    Test-Case 'the Pix code follows the Banco Central format and the QR picture is up to date' {
        # The example from the Pix manual (BR Code, static QR), CRC included
        $example = '00020126580014br.gov.bcb.pix0136123e4567-e12b-12d1-a456-4266554400005204000053039865802BR5913Fulano de Tal6008BRASILIA62070503***63041D3D'
        Assert-Equal $example (Get-PcPixPayload -Key '123e4567-e12b-12d1-a456-426655440000' -Name 'Fulano de Tal' -City 'BRASILIA') 'manual example'
        $d = $script:PcDonation
        Assert-True ($d.PixName -match '^[A-Za-z ]{1,25}$' -and $d.PixCity -match '^[A-Za-z ]{1,15}$') 'name and city fit the Pix limits'
        $payload = Get-PcPixPayload
        Assert-True ($payload.Contains($d.PixKey)) 'the key is in the code'
        # Build-PixQr.ps1 writes the text it drew next to the picture
        Assert-Equal $payload ([IO.File]::ReadAllText((Join-Path $root 'assets\pix-qr.txt')).Trim()) 'assets\pix-qr.png was drawn from the current Pix data (run tools\Build-PixQr.ps1)'
        Assert-True (Test-Path (Join-Path $root 'assets\pix-qr.png')) 'QR picture'
        if (-not ('PitCrew.QrCode' -as [type])) { Add-Type -TypeDefinition ([IO.File]::ReadAllText((Join-Path $root 'tools\QrCode.cs'))) }
        # Error correction of the textbook "HELLO WORLD" 1-M example
        $hello = [byte[]](32, 91, 11, 120, 209, 114, 220, 77, 67, 64, 236, 17, 236, 17, 236, 17)
        Assert-Equal '196 35 39 119 235 215 231 226 93 23' (([PitCrew.QrCode]::ReedSolomon($hello, 10)) -join ' ') 'Reed-Solomon'
        Assert-Equal '5412 5125 5E7C 5B4B 45F9 40CE 4F97 4AA0' ((0..7 | ForEach-Object { '{0:X4}' -f [PitCrew.QrCode]::FormatBits($_) }) -join ' ') 'format bits, level M'
    }

    Test-Case 'every theme color is swappable: palettes match and nothing is hard-coded' {
        . (Join-Path $root 'src\UI\Window.ps1')
        $themeXaml = [IO.File]::ReadAllText((Join-Path $root 'src\UI\Theme.xaml'))
        $defaults = @{}
        # #RRGGBB, or #AARRGGBB for the see-through ones
        foreach ($m in [regex]::Matches($themeXaml, '<SolidColorBrush x:Key="(\w+)" Color="(#(?:[0-9A-Fa-f]{2})?[0-9A-Fa-f]{6})"/>')) { $defaults[$m.Groups[1].Value] = $m.Groups[2].Value }
        $light = $script:PcPalettes.light
        $dark = $script:PcPalettes.dark
        Assert-Equal (@($defaults.Keys | Sort-Object) -join ',') (@($light.Keys | Sort-Object) -join ',') 'Theme.xaml and the light palette name the same colors'
        Assert-Equal (@($light.Keys | Sort-Object) -join ',') (@($dark.Keys | Sort-Object) -join ',') 'light and dark name the same colors'
        foreach ($k in $light.Keys) { Assert-Equal $defaults[$k].ToUpperInvariant() $light[$k].ToUpperInvariant() "light $k matches Theme.xaml" }
        # Outside the palette, colors must be DynamicResource: a StaticResource or a literal never follows the theme
        $windowCode = [IO.File]::ReadAllText((Join-Path $root 'src\UI\Window.ps1'))
        $xamlParts = @([IO.File]::ReadAllText((Join-Path $root 'src\UI\Window.xaml'))) + @([regex]::Matches($windowCode, "(?s)@'\s*(<Window.*?)'@") | ForEach-Object { $_.Groups[1].Value })
        $themeStyles = $themeXaml -replace '<SolidColorBrush x:Key="\w+" Color="#(?:[0-9A-Fa-f]{2})?[0-9A-Fa-f]{6}"/>', ''
        foreach ($x in $xamlParts + $themeStyles) {
            $literal = [regex]::Match($x, '"#[0-9A-Fa-f]{6,8}"')
            Assert-True (-not $literal.Success) "hard-coded color $($literal.Value)"
            # Named colors too ("White"), except the two meant to stay the same in both themes: the
            # white hover shine over buttons and the white frame that keeps the Pix QR code readable
            $named = [regex]::Matches($x, '<[^<>]*\b(?:Background|Foreground|Fill|Stroke|BorderBrush)="(?!Transparent")[A-Za-z]+"[^<>]*>') |
                Where-Object { $_.Value -notmatch 'x:Name="(Shine|PixQrFrame)"' } | Select-Object -First 1
            Assert-True (-not $named) "named color: $($named.Value)"
            foreach ($k in $light.Keys) { Assert-True ($x -notmatch "StaticResource $k\}") "StaticResource $k" }
        }
    }

    Test-Case 'every accent color keeps text readable in both themes and only replaces accent keys' {
        . (Join-Path $root 'src\UI\Window.ps1')
        Assert-True ($script:PcAccents.Contains('red')) 'the default accent is offered'
        Assert-Equal $script:PcPalettes.light.Accent $script:PcAccents.red.light.Accent 'red is the palette''s own accent'
        foreach ($name in $script:PcAccents.Keys) {
            foreach ($theme in 'light', 'dark') {
                $a = $script:PcAccents[$name][$theme]
                Assert-Equal 'Accent,AccentInk,AccentSoft,Glow' (@($a.Keys | Sort-Object) -join ',') "$name $theme keys"
                # White labels on accent buttons, and accent-colored text on cards
                $onAccent = Get-PcContrast $script:PcPalettes[$theme].AccentText $a.Accent
                Assert-True ($onAccent -ge 4.5) ("{0} {1}: text on the accent is {2:N2}:1" -f $name, $theme, $onAccent)
                $ink = Get-PcContrast $a.AccentInk $script:PcPalettes[$theme].Surface
                Assert-True ($ink -ge 4.5) ("{0} {1}: accent text on a card is {2:N2}:1" -f $name, $theme, $ink)
            }
        }
        Assert-True ($script:PcScales -contains 1.0) 'the normal size is offered'
    }

    Test-Case 'memory page groups processes per program and never offers to close Windows or PitCrew' {
        $samples = @(
            [pscustomobject]@{ Name = 'chrome'; IDProcess = 100; WorkingSetPrivate = 300MB }
            [pscustomobject]@{ Name = 'chrome#1'; IDProcess = 101; WorkingSetPrivate = 200MB }
            [pscustomobject]@{ Name = 'svchost'; IDProcess = 200; WorkingSetPrivate = 900MB }
            [pscustomobject]@{ Name = 'notepad'; IDProcess = 300; WorkingSetPrivate = 10MB }
            [pscustomobject]@{ Name = 'helper'; IDProcess = 400; WorkingSetPrivate = 50MB }
            [pscustomobject]@{ Name = 'powershell'; IDProcess = 500; WorkingSetPrivate = 80MB }
            [pscustomobject]@{ Name = '_Total'; IDProcess = 0; WorkingSetPrivate = 9GB }
        )
        $groups = @(ConvertTo-PcMemoryGroups -Samples $samples -WindowIds @(101, 200, 300, 500) -Descriptions @{ 100 = 'Google Chrome' } -Keys @{ 101 = '101|638000000000000000' } -SelfId 300)
        Assert-Equal 'svchost,chrome,powershell,helper,notepad' (($groups | ForEach-Object Name) -join ',') 'one line per program, largest first, no _Total'
        $chrome = $groups | Where-Object Name -eq 'chrome'
        Assert-Equal 'Google Chrome' $chrome.DisplayName 'friendly name'
        Assert-Equal 2 $chrome.Count 'two processes'
        Assert-Equal ([int64]500MB) $chrome.Bytes 'memory summed'
        Assert-Equal '101' (@($chrome.WindowIds) -join ',') 'only the process with a window is asked to close'
        Assert-Equal '101|638000000000000000' (@($chrome.WindowKeys) -join ',') 'closing is keyed by PID and start time'
        Assert-Equal 0 (Close-PcProcessWindows -Keys @("$PID|1", 'not-a-key')) 'a stale or malformed key closes nothing'
        Assert-True ((Get-PcText 'memory.closeDone' -FormatArgs 0) -notlike '*{0}*') 'a count of 0 is still filled in'
        Assert-True $chrome.Closable 'a program with a window can be closed'
        Assert-True (-not ($groups | Where-Object Name -eq 'svchost').Closable) 'Windows services never'
        Assert-True (-not ($groups | Where-Object Name -eq 'powershell').Closable) 'consoles never'
        Assert-True (-not ($groups | Where-Object Name -eq 'helper').Closable) 'nothing without a window'
        Assert-True (-not ($groups | Where-Object Name -eq 'notepad').Closable) 'never PitCrew itself'
        Assert-Equal 2 @(ConvertTo-PcMemoryGroups -Samples $samples -WindowIds @() -Top 2).Count 'top N'
    }

    Test-Case 'the icon has every size Windows asks for and each frame is well formed' {
        $b = [IO.File]::ReadAllBytes((Join-Path $root 'assets\pitcrew.ico'))
        Assert-Equal 1 ([BitConverter]::ToUInt16($b, 2)) 'ICO type'
        $sizes = @()
        for ($i = 0; $i -lt [BitConverter]::ToUInt16($b, 4); $i++) {
            $e = 6 + 16 * $i
            $size = if ($b[$e] -eq 0) { 256 } else { [int]$b[$e] }
            $length = [BitConverter]::ToInt32($b, $e + 8)
            $offset = [BitConverter]::ToInt32($b, $e + 12)
            Assert-True ($offset + $length -le $b.Length) "$size px frame inside the file"
            if ($b[$offset] -eq 0x89 -and $b[$offset + 1] -eq 0x50) { Assert-Equal 256 $size 'only the 256 px frame is PNG' }
            else {
                # Bitmap frames: the height counts the color image and the AND mask together
                Assert-Equal $size ([BitConverter]::ToInt32($b, $offset + 4)) "$size px width"
                Assert-Equal (2 * $size) ([BitConverter]::ToInt32($b, $offset + 8)) "$size px height"
                Assert-Equal 32 ([int][BitConverter]::ToUInt16($b, $offset + 14)) "$size px bits"
                $maskRow = [int][Math]::Ceiling($size / 32) * 4
                Assert-Equal (40 + $size * $size * 4 + $maskRow * $size) $length "$size px frame length"
            }
            $sizes += $size
        }
        foreach ($s in 16, 20, 24, 32, 40, 48, 64, 256) { Assert-True ($sizes -contains $s) "$s px frame" }
    }

    Test-Case 'launcher tests pass (tests\Launcher-Tests.ps1)' {
        $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'tests\Launcher-Tests.ps1') 2>&1
        Assert-Equal 0 $LASTEXITCODE ("launcher tests failed:`n" + (($out | Select-String 'FAIL' -CaseSensitive -Context 0, 1) -join "`n"))
        $skipped = @($out | Select-String '^\s+skip\s')
        if ($skipped) {
            Write-Host "        $($skipped.Count) launcher checks skipped: Windows blocked the newly built exe here (Smart App Control). Run them in Windows Sandbox." -ForegroundColor Yellow
        }
    }

    Test-Case 'installer tests pass (tests\Setup-Tests.ps1)' {
        $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'tests\Setup-Tests.ps1') 2>&1
        Assert-Equal 0 $LASTEXITCODE ("installer tests failed:`n" + (($out | Select-String 'FAIL' -CaseSensitive -Context 0, 1) -join "`n"))
        # Whether the real install (GitHub-hosted runners only) ran or was skipped, so a build log shows it
        foreach ($line in @($out | Select-String '^\s+(ok|skip)\s+a real install')) {
            Write-Host "        installer: $($line.Line.Trim())" -ForegroundColor DarkGray
        }
    }

    Test-Case 'the real device switch works (tests\Devices-Real.ps1, GitHub-hosted runners only)' {
        $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'tests\Devices-Real.ps1') 2>&1
        Assert-Equal 0 $LASTEXITCODE ("device switch failed:`n" + (($out | Select-String 'FAIL' -CaseSensitive) -join "`n"))
        foreach ($line in @($out | Select-String '^\s+(ok|skip|info)\s')) { Write-Host "        devices: $($line.Line.Trim())" -ForegroundColor DarkGray }
    }

    # Tests of newer modules, one file each, run in this same scope (Test-Case, Assert-*, fakes, $root)
    foreach ($cases in @(Get-ChildItem (Join-Path $PSScriptRoot 'Cases') -Filter *.Tests.ps1 -ErrorAction SilentlyContinue | Sort-Object Name)) {
        Write-Host "`n$($cases.BaseName -replace '\.Tests$', '')" -ForegroundColor Cyan
        . $cases.FullName
    }

    Test-Case 'every .ps1 file is saved as UTF-8 with BOM (needed by Windows PowerShell 5.1)' {
        $bad = @(Get-ChildItem $root -Recurse -Filter *.ps1 | Where-Object {
            $b = [IO.File]::ReadAllBytes($_.FullName)
            -not ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
        } | ForEach-Object Name)
        Assert-True ($bad.Count -eq 0) "without BOM: $($bad -join ', ')"
    }
} finally {
    Remove-Item -LiteralPath $testKey -Recurse -Force -ErrorAction SilentlyContinue
    if (-not (Get-ChildItem 'HKCU:\Software\PitCrewTest' -ErrorAction SilentlyContinue)) {
        Remove-Item 'HKCU:\Software\PitCrewTest' -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $testData -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ("`n{0} passed, {1} failed" -f $script:Passed, $script:Failures.Count) -ForegroundColor $(if ($script:Failures.Count) { 'Red' } else { 'Green' })
exit $script:Failures.Count
