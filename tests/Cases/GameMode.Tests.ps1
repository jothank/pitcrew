# Game mode (src\Modules\GameMode.ps1). Dot-sourced by tests\Run-Tests.ps1: the power plan fakes
# from there keep the plan in memory; services and processes get their own fakes here.

$script:GmSaved = @{}
foreach ($name in 'Get-PcServiceRunning', 'Stop-PcServiceNow', 'Start-PcServiceNow', 'Close-PcProcessWindows') {
    $script:GmSaved[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock
}
$script:GmPowerBefore = @{ Active = $script:FakePower.Active; Schemes = @($script:FakePower.Schemes) }
$script:GmServices = @{}
$script:GmClosed = @()
function script:Get-PcServiceRunning([string]$Name) { if ($script:GmServices.ContainsKey($Name)) { return $script:GmServices[$Name] } return $null }
function script:Stop-PcServiceNow([string]$Name) { if ($Name -eq 'FailStop') { throw 'fake: cannot stop' }; $script:GmServices[$Name] = $false }
function script:Start-PcServiceNow([string]$Name, [switch]$NoWait) { $script:GmServices[$Name] = $true }
function script:Close-PcProcessWindows([string[]]$Keys) { $script:GmClosed += $Keys; @($Keys).Count }

$balanced = '381b4222-f694-41f0-9685-ff5bb260df2e'
$high = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
$ultimate = 'e9a42b02-d5df-448d-aa00-03f14749eb61'

try {
    Test-Case 'game mode: switches to High performance and pauses indexing, writing what it changed first, then puts both back' {
        $script:FakePower.Schemes = @($balanced, $high)
        $script:FakePower.Active = $balanced
        $script:GmServices = @{ WSearch = $true }
        $script:GmClosed = @()
        Assert-Equal $null (Get-PcGameModeState) 'off at the start'
        $script:GmJournal = @(Get-PcJournal).Count
        $r = Start-PcGameMode -Power $true -PauseIndexing $true -CloseKeys @('100|5')
        Assert-Equal $high $script:FakePower.Active 'plan switched'
        Assert-Equal $false $script:GmServices['WSearch'] 'indexing paused'
        Assert-Equal '100|5' ($script:GmClosed -join ',') 'the ticked app asked to close'
        Assert-True ($r.Changed -and $r.Closed -eq 1 -and $r.Failed.Count -eq 0) 'result'
        $state = Get-PcGameModeState
        Assert-Equal "$high|$balanced|WSearch|$PID" ('{0}|{1}|{2}|{3}' -f $state.Plan, $state.PreviousPlan, ($state.Services -join ','), $state.OwnerPid) 'state file'
        Assert-True (Test-PcGameModeOwnerAlive $state) 'this process owns it'
        Assert-Equal $script:GmJournal @(Get-PcJournal).Count 'the undo journal is not used'
        $off = Stop-PcGameMode
        Assert-Equal $balanced $script:FakePower.Active 'plan back'
        Assert-Equal $true $script:GmServices['WSearch'] 'indexing back'
        Assert-Equal 'restored|restored' ('{0}|{1}' -f $off.Plan, $off.Services[0].Result) 'report'
        Assert-Equal $null (Get-PcGameModeState) 'state file gone'
        Assert-Equal $null (Stop-PcGameMode) 'turning it off twice does nothing'
    }

    Test-Case 'game mode: only puts back what is still as it left it, and a plan already on High is left alone' {
        $script:FakePower.Schemes = @($balanced, $high, $ultimate)
        $script:FakePower.Active = $balanced
        $script:GmServices = @{ WSearch = $true }
        [void](Start-PcGameMode -Power $true -PauseIndexing $true)
        # Meanwhile the user picks Ultimate and disables Search
        $script:FakePower.Active = $ultimate
        Set-PcServiceStartup 'WSearch' 'Disabled'
        $off = Stop-PcGameMode
        Assert-Equal $ultimate $script:FakePower.Active 'the plan the user picked stays'
        Assert-Equal $false $script:GmServices['WSearch'] 'a service disabled since stays stopped'
        Assert-Equal 'changed|changed' ('{0}|{1}' -f $off.Plan, $off.Services[0].Result) 'both reported as changed by someone else'
        Set-PcServiceStartup 'WSearch' 'AutomaticDelayed'

        # Already on High performance and indexing already off: nothing to do, game mode stays off
        $script:FakePower.Active = $high
        $script:GmServices = @{ WSearch = $false }
        $r = Start-PcGameMode -Power $true -PauseIndexing $true
        Assert-True (-not $r.Changed -and -not $r.Plan) 'nothing changed'
        Assert-Equal $null (Get-PcGameModeState) 'no state file when nothing changed'

        # No High or Ultimate plan on this PC (some laptops only keep Balanced)
        $script:FakePower.Schemes = @($balanced)
        $script:FakePower.Active = $balanced
        Assert-Equal $null (Get-PcGameModePlan $script:FakePower.Schemes) 'no plan to switch to'
        Assert-Equal $ultimate (Get-PcGameModePlan @($balanced, $ultimate)) 'Ultimate when High is missing'
    }

    Test-Case 'game mode: a plan Windows refuses or a service that will not stop is reported, and the rest still happens' {
        $script:FakePower.Schemes = @($balanced, $high)
        $script:FakePower.Active = $balanced
        $script:FakePower.FailSetActive = $true
        $script:GmServices = @{ WSearch = $true }
        $r = Start-PcGameMode -Power $true -PauseIndexing $true
        $script:FakePower.FailSetActive = $false
        Assert-Equal 'plan' ($r.Failed -join ',') 'the plan failure is reported'
        Assert-Equal $false $script:GmServices['WSearch'] 'indexing still paused'
        $state = Get-PcGameModeState
        Assert-True (-not $state.Plan -and -not $state.PreviousPlan) 'the plan that never switched is not put back later'
        $off = Stop-PcGameMode
        Assert-True ($null -eq $off.Plan -and $off.Services[0].Result -eq 'restored') 'only indexing is put back'
    }

    Test-Case 'game mode: after a crash the next start finds it, a tampered file is not trusted, and the owner check needs the same process' {
        $script:FakePower.Schemes = @($balanced, $high)
        $script:FakePower.Active = $balanced
        $script:GmServices = @{ WSearch = $true }
        [void](Start-PcGameMode -Power $true -PauseIndexing $false)
        # A file left by a PitCrew that is gone: same PID, other start time
        $path = Get-PcGameModeFile
        $raw = Read-PcJson $path
        $raw.ownerStart = 1
        Write-PcJson $path $raw
        $state = Get-PcGameModeState
        Assert-True (-not (Test-PcGameModeOwnerAlive $state)) 'a reused PID is not the owner'
        Assert-Equal 'restored' (Stop-PcGameMode).Plan 'put back on the next start'

        # Only known plans and services are read from the file
        $bad = [pscustomobject]@{ version = 1; started = (Get-Date).ToString('o'); ownerPid = 1; ownerStart = 1
            plan = 'deadbeef-0000-0000-0000-000000000000'; previousPlan = $balanced; services = @('WSearch', 'WinDefend', 'EventLog'); closedApps = @() }
        Write-PcJson $path $bad
        $state = Get-PcGameModeState
        Assert-True (-not $state.Plan -and ($state.Services -join ',') -eq 'WSearch') 'an unknown plan and other services are ignored'
        Set-Content -LiteralPath $path -Value 'not json' -Encoding UTF8
        Assert-True (Get-PcGameModeState).Invalid 'an unreadable file says so'
        $off = Stop-PcGameMode
        Assert-True ($off.Invalid -and -not (Test-Path -LiteralPath $path)) 'and is removed without acting on it'
        Assert-Equal (Get-PcText 'gamemode.off.invalid') (Get-PcGameModeReportText $off) 'its message'
    }

    Test-Case 'game mode: the message after turning it off says what happened to each part' {
        $names = @{ $balanced = 'Balanced' }
        $report = [pscustomobject]@{ Invalid = $false; Plan = 'restored'; PreviousPlan = $balanced; Services = @([pscustomobject]@{ Name = 'WSearch'; Result = 'restored' }) }
        $text = Get-PcGameModeReportText $report $names
        Assert-True ($text -like '*Balanced*' -and $text.Split("`n").Count -eq 2) "two lines: $text"
        foreach ($p in 'restored', 'changed', 'missing', 'failed') { Assert-True ((Get-PcText "gamemode.off.plan.$p") -notlike 'gamemode.*') "plan $p" }
        foreach ($s in 'restored', 'already', 'changed', 'missing', 'failed') { Assert-True ((Get-PcText "gamemode.off.indexing.$s") -notlike 'gamemode.*') "indexing $s" }
        Assert-Equal (Get-PcText 'gamemode.off.nothing') (Get-PcGameModeReportText ([pscustomobject]@{ Invalid = $false; Plan = $null; Services = @() })) 'nothing to put back'
    }

    Test-Case 'game mode: a performance plan already in use stays, power plan tweaks wait for it to end, and only the owner puts it back' {
        # PitCrew's own Ultimate copy counts as a performance plan: never switched down to High
        $pitcrewUltimate = '6b1f3c0e-7a52-4c1d-9e0f-2d4b8a6c5e10'
        $script:FakePower.Schemes = @($balanced, $high, $pitcrewUltimate)
        $script:FakePower.Active = $pitcrewUltimate
        $script:GmServices = @{ WSearch = $true }
        $r = Start-PcGameMode -Power $true -PauseIndexing $true
        Assert-Equal $pitcrewUltimate $script:FakePower.Active 'Ultimate stays'
        Assert-True (-not $r.Plan -and $r.Changed) 'only indexing paused'
        [void](Stop-PcGameMode)

        # While game mode holds the plan, a power plan tweak is refused (it would record game mode's
        # plan as "before" and be undone when game mode ends)
        $script:FakePower.Active = $balanced
        [void](Start-PcGameMode -Power $true -PauseIndexing $false)
        $tweak = New-TestTweak 'test.gm-plan' @([pscustomobject]@{ type = 'powerPlan'; guid = $high; source = $high })
        $refused = $false
        try { Invoke-PcPowerPlanAction $tweak.actions[0] | Out-Null } catch { $refused = $_.Exception.Message -eq (Get-PcText 'gamemode.planBusy') }
        Assert-True $refused 'apply refused'
        # The High performance tweak itself reads as already applied (game mode set that plan): it
        # is refused too, not "already in place" and then gone when game mode ends
        $journalBefore = @(Get-PcJournal).Count
        $refused = $false
        try { [void](Invoke-PcTweak $tweak) } catch { $refused = $_.Exception.Message -eq (Get-PcText 'gamemode.planBusy') }
        Assert-True $refused 'a tweak that reads as already applied is refused too'
        Assert-Equal $journalBefore @(Get-PcJournal).Count 'nothing recorded'
        Assert-Equal $high $script:FakePower.Active 'the plan game mode set is untouched'

        # A second window can't turn it on over the first one's file
        $threw = $false
        try { Save-PcGameModeState (Get-PcGameModeState) -New } catch { $threw = $_.Exception.Message -eq (Get-PcText 'gamemode.alreadyOn') }
        Assert-True $threw 'checked and written under one lock'
        # Ownership is read from the file: another process's record is not this window's to undo
        $state = Get-PcGameModeState
        Assert-True (Test-PcGameModeOwnedHere $state) 'this process owns it'
        $raw = Read-PcJson (Get-PcGameModeFile); $raw.ownerPid = $PID + 1; Write-PcJson (Get-PcGameModeFile) $raw
        Assert-True (-not (Test-PcGameModeOwnedHere (Get-PcGameModeState))) 'another PID does not'
        [void](Stop-PcGameMode)
        Assert-Equal $balanced $script:FakePower.Active 'put back'

        # A file that can't be used doesn't block turning it on again
        Set-Content -LiteralPath (Get-PcGameModeFile) -Value 'not json' -Encoding UTF8
        $r = Start-PcGameMode -Power $true -PauseIndexing $false
        Assert-True ($r.Changed -and $script:FakePower.Active -eq $high) 'started over'
        [void](Stop-PcGameMode)
        # Already off (another window turned it off): the message says nothing to put back
        Assert-Equal (Get-PcText 'gamemode.off.nothing') (Get-PcGameModeReportText (Stop-PcGameMode)) 'no empty message'
    }

    Test-Case 'game mode: at the end of the Windows session a part that fails keeps the file for the next start' {
        $script:FakePower.Schemes = @($balanced, $high)
        $script:FakePower.Active = $balanced
        $script:GmServices = @{ WSearch = $true }
        [void](Start-PcGameMode -Power $true -PauseIndexing $true)
        # Signing out: the plan can't be switched back right now
        $script:FakePower.FailSetActive = $true
        $off = Stop-PcGameMode -KeepOnFailure -NoWait
        $script:FakePower.FailSetActive = $false
        Assert-Equal 'failed|restored' ('{0}|{1}' -f $off.Plan, $off.Services[0].Result) 'plan failed, Search started'
        $left = Get-PcGameModeState
        Assert-True ($left -and $left.Plan -eq $high) 'the file stays for the next start'
        $off = Stop-PcGameMode
        Assert-True ($off.Plan -eq 'restored' -and $script:FakePower.Active -eq $balanced -and -not (Get-PcGameModeState)) 'the next start puts the plan back'
        # The button keeps the old rule: gone even when a part fails
        [void](Start-PcGameMode -Power $true -PauseIndexing $false)
        $script:FakePower.FailSetActive = $true
        [void](Stop-PcGameMode)
        $script:FakePower.FailSetActive = $false
        Assert-Equal $null (Get-PcGameModeState) 'turned off by hand: the file goes'
        $script:FakePower.Active = $balanced
    }

    Test-Case 'game mode: the real service calls refuse to run in tests' {
        foreach ($name in 'Stop-PcServiceNow', 'Start-PcServiceNow') {
            $threw = $false
            try { & $script:GmSaved[$name] 'WSearch' } catch { $threw = $_.Exception.Message -like 'Refusing*' }
            Assert-True $threw "$name refuses"
        }
    }
} finally {
    foreach ($name in $script:GmSaved.Keys) { Set-Item -LiteralPath "function:script:$name" $script:GmSaved[$name] }
    $script:FakePower.Active = $script:GmPowerBefore.Active
    $script:FakePower.Schemes = $script:GmPowerBefore.Schemes
    $script:FakePower.FailSetActive = $false
    Remove-Item -LiteralPath (Get-PcGameModeFile) -Force -ErrorAction SilentlyContinue
}
