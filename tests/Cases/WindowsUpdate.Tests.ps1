# Windows Update software updates (src\Modules\WindowsUpdate.ps1). Dot-sourced by tests\Run-Tests.ps1.
# The search is a fake here: nothing goes online and nothing is installed.

if (-not (Get-Command Find-PcWindowsUpdates -ErrorAction SilentlyContinue)) { . (Join-Path $root 'src\Modules\WindowsUpdate.ps1') }
$script:WuSaved = (Get-Item -LiteralPath 'function:Search-PcWuSoftware').ScriptBlock

function New-WuFake([string]$Id, [string]$Title, [string[]]$Categories = @('Security Updates'), [switch]$Upgrade, [switch]$BrowseOnly, [string[]]$Kb = @('5040000')) {
    $cats = @(foreach ($c in $Categories) { [pscustomobject]@{ Name = $c; Type = 'UpdateClassification'; CategoryID = [guid]::NewGuid().ToString() } })
    if ($Upgrade) { $cats += [pscustomobject]@{ Name = 'Upgrades'; Type = 'UpdateClassification'; CategoryID = '3689bdc8-b205-4af4-8d4a-a63924c5e9d5' } }
    $cats += [pscustomobject]@{ Name = 'Windows 11'; Type = 'Product'; CategoryID = [guid]::NewGuid().ToString() }
    [pscustomobject]@{
        Identity = [pscustomobject]@{ UpdateID = $Id }; Title = $Title; KBArticleIDs = $Kb; MaxDownloadSize = 52428800; Categories = $cats
        MsrcSeverity = 'Important'; IsMandatory = $false; BrowseOnly = [bool]$BrowseOnly; Type = 1; IsDownloaded = $false
        InstallationBehavior = [pscustomobject]@{ RebootBehavior = 1 }
    }
}

try {
    Test-Case 'Windows Update: lists software updates, never feature upgrades or optional previews' {
        function script:Search-PcWuSoftware {
            @{ Session = $null; Updates = @(
                    (New-WuFake 'a1' '2026-11 Cumulative Update for Windows 11')
                    (New-WuFake 'b2' 'Windows 11, version 26H2' -Upgrade)
                    (New-WuFake 'c3' '2026-11 Cumulative Update Preview' -BrowseOnly)
                    (New-WuFake 'd4' 'Security Intelligence Update for Microsoft Defender' @('Definition Updates') -Kb @()))
            }
        }
        $offers = @(Find-PcWindowsUpdates)
        Assert-Equal 'a1,d4' (($offers | ForEach-Object Id) -join ',') 'upgrade and preview left out'
        Assert-Equal 'KB5040000' $offers[0].Kb 'KB'
        Assert-Equal 'Security Updates' $offers[0].Category 'classification, not the product'
        Assert-True ($offers[0].Restart -and $offers[0].Bytes -eq 50MB) 'restart and size'
        Assert-Equal '' $offers[1].Kb 'no KB'
    }

    Test-Case 'Windows Update: installing an update that is no longer offered does nothing but say so' {
        function script:Search-PcWuSoftware { @{ Session = $null; Updates = @((New-WuFake 'b2' 'Windows 11, version 26H2' -Upgrade)) } }
        # An upgrade id handed in anyway is not offered, so nothing is downloaded or installed
        $r = @(Install-PcWindowsUpdates -Ids @('b2', 'zz'))
        Assert-Equal 'notOffered,notOffered' (($r | ForEach-Object Result) -join ',') 'both refused'
        Assert-Equal 0 @(Install-PcWindowsUpdates -Ids @()).Count 'nothing asked, nothing done'
    }

    Test-Case 'Windows Update: an update that may ask a question is left out, and installing checks again before downloading' {
        $asks = New-WuFake 'q1' 'Update that asks'
        $asks.InstallationBehavior = [pscustomobject]@{ RebootBehavior = 0; CanRequestUserInput = $true }
        function script:Search-PcWuSoftware { @{ Session = $null; Updates = @($asks, (New-WuFake 'a1' '2026-11 Cumulative Update for Windows 11')) } }
        Assert-Equal 'a1' ((@(Find-PcWindowsUpdates) | ForEach-Object Id) -join ',') 'the one that asks is not offered'
        # Something offered: the second guard stops it before any download in tests
        $threw = $false
        try { [void](@(Install-PcWindowsUpdates -Ids @('a1'))) } catch { $threw = $_.Exception.Message -like 'Refusing*' }
        Assert-True $threw 'refused before downloading'
        $paused = Get-PcWuPausedUntil
        Assert-True ($null -eq $paused -or $paused -is [datetime]) 'the pause is read as a date or nothing'
    }

    Test-Case 'Windows Update: the real search refuses to run in tests' {
        Assert-True ([bool]$Pc.RegistryRedirect) 'the test redirect is on before the real search is called'
        $first = @($script:WuSaved.ToString() -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^#' }) | Select-Object -First 1
        Assert-True ($first -like 'Assert-PcRealSystem *') "the guard comes first (first line: $first)"
        if ($first -like 'Assert-PcRealSystem *' -and $Pc.RegistryRedirect) {
            $threw = $false
            try { [void](& $script:WuSaved) } catch { $threw = $_.Exception.Message -like 'Refusing*' }
            Assert-True $threw 'refused'
        }
        Assert-Equal 'installed,installedWithErrors,failed,aborted,failed' ((2, 3, 4, 5, 9 | ForEach-Object { Get-PcWuResultName $_ }) -join ',') 'result names'
    }
} finally {
    Set-Item -LiteralPath 'function:script:Search-PcWuSoftware' $script:WuSaved
}
