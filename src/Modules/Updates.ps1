# Program updates through winget, Microsoft's package manager. PitCrew downloads nothing itself:
# winget fetches each installer from the address in its catalog and checks the file's hash before
# running it. Asking winget what can be updated goes online (its catalog), so it only happens when
# the user clicks Search, never when the page opens.
#
# winget has no structured output for "upgrade" yet, so the table it prints is read by column
# position (the column titles change with the Windows language). ConvertFrom-PcWingetTable does
# that without running anything, so the tests can feed it saved output.

# Only the community catalog: the Store keeps its own apps up to date, and its source asks for an
# agreement PitCrew would otherwise accept on the user's behalf
$script:PcWingetSource = 'winget'
# winget updating itself ends the winget process that is running the batch, so it goes last
$script:PcWingetSelfId = 'Microsoft.AppInstaller'

# winget's documented return codes (doc/windows/package-manager/winget/returnCodes.md in
# microsoft/winget-cli), grouped by what the user should be told
$script:PcWingetResults = @{
    0x8A150109 = 'restartToFinish'
    # "Your PC will restart to finish installation": the rest of the batch waits for next time
    0x8A15010B = 'restarting'
    # "No applicable update found": the list showed one, but none fits this PC (scope,
    # architecture, installer type). Not the same as being up to date.
    0x8A15002B = 'notApplicable'
    0x8A15004F = 'upToDate'; 0x8A15010E = 'upToDate'
    # The Update button needs administrator rights, so winget always runs elevated; some installers
    # and per-user packages refuse that
    0x8A150056 = 'adminContext'; 0x8A15007D = 'adminContext'
    0x8A150101 = 'inUse'; 0x8A150103 = 'inUse'; 0x8A150111 = 'inUse'
    0x8A15010A = 'restartFirst'
    0x8A150102 = 'busy'
    0x8A150107 = 'noNetwork'
    0x8A150105 = 'diskFull'
    0x8A15010F = 'blocked'; 0x8A15003A = 'blocked'
    0x8A15010C = 'cancelled'
    0x8A150068 = 'pinned'
    0x8A15008E = 'otherTechnology'; 0x8A150114 = 'otherTechnology'
    0x8A150011 = 'hashMismatch'
    0x8A150014 = 'notFound'
}

function ConvertTo-PcUInt32($Value) {
    # Exit codes arrive as signed 32-bit numbers, and Windows PowerShell reads a literal such as
    # 0x8A15002B as a negative one too: both sides are compared in their unsigned form
    $v = [int64]$Value
    if ($v -lt 0) { $v += 4294967296 }
    return [uint32]$v
}

function Get-PcWingetResult([int64]$ExitCode) {
    if ($ExitCode -eq 0) { return 'updated' }
    $code = ConvertTo-PcUInt32 $ExitCode
    foreach ($k in $script:PcWingetResults.Keys) { if ((ConvertTo-PcUInt32 $k) -eq $code) { return $script:PcWingetResults[$k] } }
    return 'failed'
}

function Test-PcWingetId([string]$Id) {
    # Ids look like Publisher.Name, with digits, dots, dashes, underscores and plus signs
    # (Microsoft.VCRedist.2015+.x86). Anything else never reaches a command line.
    # \z, not $: "$" would also accept a trailing newline
    return $Id -match '^[\p{L}\p{N}][\p{L}\p{N}._+-]*\z' -and $Id.Length -le 128
}

function Get-PcWingetPath {
    # winget from the installed App Installer package, under Program Files\WindowsApps where only
    # Windows can write, signed by Microsoft. Never the winget.exe found on PATH: that alias lives in
    # the user's own folder, and PitCrew runs it as administrator. Only Microsoft's own package
    # (its publisher id) as the Store or Windows installed it: a sideloaded package of the same
    # name, signed by someone else, is never picked, whatever its version.
    $pkg = @(Get-AppxPackage -Name 'Microsoft.DesktopAppInstaller' -ErrorAction SilentlyContinue | Where-Object {
            $_.PublisherId -eq '8wekyb3d8bbwe' -and @('Store', 'System') -contains [string]$_.SignatureKind
        }) | Sort-Object { try { [version]$_.Version } catch { [version]'0.0' } } -Descending | Select-Object -First 1
    if (-not $pkg -or -not $pkg.InstallLocation) { throw (Get-PcText 'updates.noWinget') }
    # The 64-bit Program Files even if a 32-bit host started PitCrew
    $programFiles = if ($env:ProgramW6432) { $env:ProgramW6432 } else { [Environment]::GetFolderPath('ProgramFiles') }
    $root = [IO.Path]::GetFullPath((Join-Path $programFiles 'WindowsApps'))
    # Normalized first, so "WindowsApps\..\elsewhere" can't pass for a path inside it
    $exe = [IO.Path]::GetFullPath((Join-Path $pkg.InstallLocation 'winget.exe'))
    if (-not $exe.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path -LiteralPath $exe -PathType Leaf)) {
        throw (Get-PcText 'updates.noWinget')
    }
    $sig = Get-AuthenticodeSignature -LiteralPath $exe
    if ($sig.Status -ne 'Valid' -or [string]$sig.SignerCertificate.Subject -notmatch '^CN=Microsoft Corporation,') { throw (Get-PcText 'updates.noWinget') }
    return $exe
}

function Invoke-PcWinget {
    # Runs winget hidden and reads what it prints as UTF-8, its own encoding, whatever code page the
    # console uses. Tests replace this function; under the test redirect the real one refuses, so a
    # replacement that didn't take can never upgrade or search for real.
    # -TimeoutSec: read-only calls, ended when they take longer. -WaitSec: installs, never cut short;
    # PitCrew only stops waiting (TimedOut). { ExitCode; Output; TimedOut }
    param([Parameter(Mandatory)][string[]]$Arguments, [int]$TimeoutSec = 0, [int]$WaitSec = 0)
    Assert-PcRealSystem 'winget'
    # Only words, ids and --options: nothing that would need quoting can reach the command line
    foreach ($a in $Arguments) { if ($a -notmatch '^[\p{L}\p{N}._+-]+\z') { throw "Refusing winget argument: $a" } }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = Get-PcWingetPath
    $psi.Arguments = $Arguments -join ' '
    Invoke-PcCapturedProcess $psi -TimeoutSec $TimeoutSec -WaitSec $WaitSec
}

function Invoke-PcCapturedProcess {
    # Runs a program hidden and reads what it prints as UTF-8: { ExitCode; Output; TimedOut }. Only
    # Invoke-PcWinget calls it; on its own so the waiting can be tested with harmless programs.
    # -TimeoutSec ends a program that takes longer and throws (read-only calls only). -WaitSec stops
    # waiting without ending it: TimedOut, and its output keeps being drained in the background so
    # it never blocks on a full pipe. Once the program has ended, its output is awaited for at most
    # -OutputWaitSec: a program it started (an app an installer opens) can inherit the output pipe
    # and hold it open for hours.
    param([Parameter(Mandatory)][Diagnostics.ProcessStartInfo]$Info, [int]$TimeoutSec = 0, [int]$WaitSec = 0, [int]$OutputWaitSec = 30)
    $Info.UseShellExecute = $false
    $Info.RedirectStandardOutput = $true
    $Info.CreateNoWindow = $true
    $Info.StandardOutputEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($Info)
    # Left open while the read is still pending: closing it would cut the pipe under the program
    $release = $true
    try {
        $read = $p.StandardOutput.ReadToEndAsync()
        if ($TimeoutSec -gt 0) {
            if (-not $p.WaitForExit($TimeoutSec * 1000)) {
                # Only for read-only calls: nothing is being installed
                try { $p.Kill() } catch { }
                throw (Get-PcText 'updates.timeout')
            }
        } elseif ($WaitSec -gt 0) {
            if (-not $p.WaitForExit($WaitSec * 1000)) {
                $release = $false
                return [pscustomobject]@{ ExitCode = $null; Output = ''; TimedOut = $true }
            }
        } else { $p.WaitForExit() }
        $output = ''
        try { if ($read.Wait($OutputWaitSec * 1000)) { $output = $read.Result } else { $release = $false } } catch { }
        [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $output; TimedOut = $false }
    } finally { if ($release) { $p.Dispose() } }
}

# --- Reading the table ----------------------------------------------------------------------------

function Get-PcCellWidth([string]$Text, [int]$Index) {
    # How many terminal cells the character at $Index takes: CJK and full-width forms take two,
    # combining marks none. winget pads its columns by cells, not by characters.
    $c = [int]$Text[$Index]
    if ([char]::IsHighSurrogate($Text[$Index])) { return 2 }
    if ([char]::IsLowSurrogate($Text[$Index])) { return 0 }
    if ($c -ge 0x0300 -and $c -le 0x036F) { return 0 }
    if (($c -ge 0x1100 -and $c -le 0x115F) -or ($c -ge 0x2E80 -and $c -le 0x303E) -or ($c -ge 0x3041 -and $c -le 0x33FF) -or
        ($c -ge 0x3400 -and $c -le 0x4DBF) -or ($c -ge 0x4E00 -and $c -le 0x9FFF) -or ($c -ge 0xA000 -and $c -le 0xA4CF) -or
        ($c -ge 0xAC00 -and $c -le 0xD7A3) -or ($c -ge 0xF900 -and $c -le 0xFAFF) -or ($c -ge 0xFE30 -and $c -le 0xFE4F) -or
        ($c -ge 0xFF00 -and $c -le 0xFF60) -or ($c -ge 0xFFE0 -and $c -le 0xFFE6)) { return 2 }
    return 1
}

function ConvertTo-PcCells([string]$Line) {
    # The line as one entry per cell: the character that starts there, or "`0" for the second half
    # of a wide one (not blank, so a column can't seem to start in the middle of a CJK word).
    # Index = cell.
    $cells = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $Line.Length; $i++) {
        $w = Get-PcCellWidth $Line $i
        if ($w -eq 0) {
            if ($cells.Count -gt 0) { $cells[$cells.Count - 1] += $Line[$i] }
            continue
        }
        $ch = [string]$Line[$i]
        if ([char]::IsHighSurrogate($Line[$i]) -and $i + 1 -lt $Line.Length) { $ch += $Line[$i + 1]; $i++ }
        $cells.Add($ch)
        for ($k = 1; $k -lt $w; $k++) { $cells.Add("`0") }
    }
    return , $cells
}

function Get-PcCellText($Cells, [int]$From, [int]$To) {
    if ($From -ge $Cells.Count) { return '' }
    $end = [Math]::Min($To, $Cells.Count)
    return (-join $Cells[$From..($end - 1)]).Replace("`0", '').Trim()
}

function Test-PcCellBlank($Cells, [int]$At) { $At -ge $Cells.Count -or [string]::IsNullOrWhiteSpace($Cells[$At]) }

function ConvertFrom-PcWingetTable([string]$Text) {
    # The packages in the first table winget prints: Name, Id, Version, Available and, with more
    # than one source, Source. Returns $null when there is no table to update from, otherwise
    # { Rows; Complete }: Complete is false when some line of the table couldn't be read, so the page
    # never says "nothing to update" about a list it only partly understood.
    $lines = @($Text -split "`n" | ForEach-Object {
            # A progress spinner rewrites the line with carriage returns: keep what was written last
            $l = $_.TrimEnd("`r")
            $cut = $l.LastIndexOf("`r")
            if ($cut -ge 0) { $l = $l.Substring($cut + 1) }
            $l
        })
    $sep = -1
    for ($i = 1; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*-{3,}\s*$') { $sep = $i; break } }
    if ($sep -lt 0) { return $null }
    # A table introduced by a sentence ("The following packages ... require explicit targeting:")
    # is the one winget leaves out of upgrades on purpose (pinned, or marked to need an explicit
    # request). When it is the only table, there is nothing to offer, and the page says why.
    if ($sep -ge 2 -and $lines[$sep - 2].Trim() -match '[:：]$') { return [pscustomobject]@{ Rows = @(); Complete = $true; PinnedOnly = $true } }

    $header = ConvertTo-PcCells $lines[$sep - 1]
    # Column candidates: where a word of the header starts
    $starts = @(for ($c = 0; $c -lt $header.Count; $c++) {
            if (-not (Test-PcCellBlank $header $c) -and ($c -eq 0 -or (Test-PcCellBlank $header ($c - 1)))) { $c }
        })
    if ($starts.Count -lt 4) { throw "winget: unexpected table header" }

    # Where a value starts in a line: a header candidate with a blank cell before it and text on it
    $startsIn = {
        param($Cells)
        @($starts | Where-Object { $_ -eq 0 -or ((Test-PcCellBlank $Cells ($_ - 1)) -and -not (Test-PcCellBlank $Cells $_)) })
    }
    # The block under the titles, up to the first blank line, each line marked by whether it lines
    # up: values starting under at least four column titles. Lines that line up are the rows. A line
    # that doesn't, before the last row, is a row this reader couldn't measure (an emoji in a name,
    # say): counted, so the list is reported as incomplete, and the rows after it are still read.
    # The first one after the last row is the footer ("19 upgrades available.").
    $block = New-Object System.Collections.Generic.List[object]
    for ($i = $sep + 1; $i -lt $lines.Count; $i++) {
        if (-not $lines[$i].Trim()) { break }
        $cells = ConvertTo-PcCells $lines[$i]
        $found = @(& $startsIn $cells)
        $block.Add([pscustomobject]@{ Line = $lines[$i]; Cells = $cells; Found = $found; Aligned = $found.Count -ge 4 })
    }
    $last = -1
    for ($k = 0; $k -lt $block.Count; $k++) { if ($block[$k].Aligned) { $last = $k } }
    $rows = New-Object System.Collections.Generic.List[object]
    $hits = New-Object System.Collections.Generic.List[object]
    $skipped = 0
    $footer = ''
    for ($k = 0; $k -lt $block.Count; $k++) {
        if ($block[$k].Aligned) { $rows.Add($block[$k].Cells); $hits.Add($block[$k].Found) }
        elseif ($k -lt $last) { $skipped++ }
        elseif (-not $footer) { $footer = $block[$k].Line }
    }
    # The footer gives the count in every language ("19 upgrades available.", "19 atualizações...")
    $expected = $null
    $m = [regex]::Match($footer, '\d+')
    if ($m.Success) { $expected = [int]$m.Value }
    # No row lines up at all, but the block had lines: none of them could be read
    if ($rows.Count -eq 0) { return [pscustomobject]@{ Rows = @(); Complete = ($block.Count -eq 0); PinnedOnly = $false } }

    # A real column starts under a title in every row. A title of two words ("Versão disponível")
    # gives a candidate that some row doesn't line up with, and it is dropped.
    $columns = @($starts | Where-Object { $c = $_; @($hits | Where-Object { $_ -notcontains $c }).Count -eq 0 })
    if (@(4, 5) -notcontains $columns.Count) { throw "winget: could not tell the table's columns apart ($($columns.Count))" }

    $parsed = @(foreach ($cells in $rows) {
            $values = @(for ($k = 0; $k -lt $columns.Count; $k++) {
                    $to = if ($k + 1 -lt $columns.Count) { $columns[$k + 1] } else { [int]::MaxValue }
                    Get-PcCellText $cells $columns[$k] $to
                })
            $id = $values[1]
            [pscustomobject]@{
                Name      = $values[0]
                Id        = $id
                Version   = $values[2]
                Available = $values[3]
                Source    = $(if ($columns.Count -eq 5) { $values[4] } else { '' })
                # An id cut short with an ellipsis, or with characters an id can't have, is never
                # told to winget
                Truncated = ($id.EndsWith([string][char]0x2026) -or -not (Test-PcWingetId $id))
            }
        })
    [pscustomobject]@{ Rows = $parsed; Complete = ($skipped -eq 0 -and ($null -eq $expected -or $expected -eq $parsed.Count)); PinnedOnly = $false }
}

# --- What can be updated, and updating it ---------------------------------------------------------

function Get-PcWingetTail([string]$Output, [int]$Count = 3) {
    # The last lines winget printed, without the progress spinner, for a message or the log
    (@($Output -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^[-\\|/ ]+$' }) | Select-Object -Last $Count) -join ' '
}

function Get-PcProgramUpdates {
    # Goes online through winget: only on the user's click. { Updates; Complete }
    Assert-PcAppsAllowed
    $r = Invoke-PcWinget -Arguments @('upgrade', '--source', $script:PcWingetSource, '--disable-interactivity') -TimeoutSec 300
    $table = ConvertFrom-PcWingetTable $r.Output
    if ($null -eq $table) {
        # No table: nothing to update, or winget stopped with a message worth showing
        if (@('updated', 'upToDate', 'notFound', 'notApplicable') -contains (Get-PcWingetResult $r.ExitCode)) {
            return [pscustomobject]@{ Updates = @(); Complete = $true; PinnedOnly = $false }
        }
        throw ('winget (0x{0:X8}): {1}' -f $r.ExitCode, (Get-PcWingetTail $r.Output))
    }
    # The same package installed for the user and for the machine shows twice: one card is enough
    $seen = @{}
    $updates = @(@($table.Rows) | Where-Object { $_.Id } | Sort-Object { $_.Name.ToLowerInvariant() } | Where-Object {
            if ($seen.ContainsKey($_.Id)) { $false } else { $seen[$_.Id] = $true; $true }
        })
    [pscustomobject]@{ Updates = $updates; Complete = [bool]$table.Complete; PinnedOnly = [bool]$table.PinnedOnly }
}

function Update-PcPrograms {
    # Updates the given winget ids one by one; winget itself goes last. Returns one result each.
    param([Parameter(Mandatory)][string[]]$Ids, $Sync, [hashtable]$Names = @{})
    Assert-PcAppsAllowed
    $unique = @($Ids | Select-Object -Unique)
    $ordered = @($unique | Where-Object { $_ -ne $script:PcWingetSelfId }) + @($unique | Where-Object { $_ -eq $script:PcWingetSelfId })
    $i = 0
    $restarting = $false
    foreach ($id in $ordered) {
        $i++
        $name = if ($Names.ContainsKey($id)) { $Names[$id] } else { $id }
        # An installer started a restart: what is left waits for next time instead of being cut off
        if ($restarting) { [pscustomobject]@{ Id = $id; Name = $name; Result = 'skipped'; ExitCode = $null }; continue }
        if (-not (Test-PcWingetId $id)) { [pscustomobject]@{ Id = $id; Name = $name; Result = 'failed'; ExitCode = $null }; continue }
        if ($Sync) { $Sync.Status = Get-PcText 'updates.progress' -FormatArgs $i, $ordered.Count, $name }
        try {
            # The user agreed in PitCrew's confirmation, which says the licenses are accepted here
            $r = Invoke-PcWinget -Arguments @('upgrade', '--id', $id, '--exact', '--source', $script:PcWingetSource, '--silent',
                '--accept-package-agreements', '--disable-interactivity')
            $result = Get-PcWingetResult $r.ExitCode
            $line = 'Update {0}: {1} (0x{2:X8})' -f $id, $result, $r.ExitCode
            if ($result -eq 'failed') { $line += ': ' + (Get-PcWingetTail $r.Output 5) }
            Write-PcLog $line $(if ($result -eq 'failed') { 'Warn' } else { 'Info' })
            if ($result -eq 'restarting') { $restarting = $true }
            [pscustomobject]@{ Id = $id; Name = $name; Result = $result; ExitCode = $r.ExitCode }
        } catch {
            Write-PcLog "Update $id failed: $($_.Exception.Message)" 'Error'
            [pscustomobject]@{ Id = $id; Name = $name; Result = 'failed'; ExitCode = $null; Error = $_.Exception.Message }
        }
    }
}
