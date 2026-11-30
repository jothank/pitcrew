# Security and privacy: facts Windows already keeps, in one place. Which protections are on
# (antivirus, firewall, Secure Boot, TPM, encryption, UAC, memory integrity, Smart App Control),
# how long since the last Windows update, which apps used the camera, microphone and location and
# when, and what listens on the network. Read only, nothing online, and no score: each fact says
# what it is, and what couldn't be read says so.
#
# Get-PcSecurityFacts reads (each fact on its own, so one that fails leaves the rest);
# ConvertTo-PcSecurityCards turns the facts into cards without touching the system.

$script:PcCapabilities = @('webcam', 'microphone', 'location')
$script:PcConsentStore = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore'

# --- Camera, microphone, location -----------------------------------------------------------------

function Get-PcCapabilityAppName([string]$KeyName, [bool]$Packaged) {
    if ($Packaged) {
        # Package family names end in _<publisher hash>: "Microsoft.WindowsCamera_8wekyb3d8bbwe"
        return ($KeyName -replace '_[a-z0-9]{13}$', '')
    }
    # Desktop programs are stored as their path with # for \
    $path = $KeyName -replace '#', '\'
    try {
        # Only a local drive path is opened to read its description: a \\server\share path would
        # reach the network just by opening the page
        if ($path -match '^[A-Za-z]:\\' -and (Test-Path -LiteralPath $path -PathType Leaf)) {
            $description = (Get-Item -LiteralPath $path).VersionInfo.FileDescription
            if ($description -and $description.Trim()) { return $description.Trim() }
        }
        return [IO.Path]::GetFileName($path)
    } catch { return $KeyName }
}

function Read-PcCapabilityKey([string]$Path, [bool]$Packaged, $LastBoot) {
    # One app's record: the last time it started and stopped using the capability
    $key = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $key) { return }
    $start = [int64]0; $stop = [int64]0
    try { $start = [int64]$key.GetValue('LastUsedTimeStart', 0) } catch { }
    try { $stop = [int64]$key.GetValue('LastUsedTimeStop', 0) } catch { }
    if ($start -le 0) { return }
    $when = $null
    try { $when = [DateTime]::FromFileTime($start) } catch { return }
    # Started and not stopped since: in use right now. Unless it started before the PC last
    # booted: then the app crashed or the power went out mid-call, and the record was never closed.
    $inUse = ($stop -eq 0 -or $stop -lt $start)
    if ($inUse -and $LastBoot -and $when -lt [datetime]$LastBoot) { $inUse = $false }
    [pscustomobject]@{
        App      = Get-PcCapabilityAppName $key.PSChildName $Packaged
        LastUsed = $when
        InUse    = $inUse
    }
}

function Get-PcCapabilityUsage([string]$Capability, $LastBoot) {
    # What Settings > Privacy > Camera (and the others) shows as recent activity, for the user
    # running PitCrew. Through Resolve-PcRegistryPath, so the tests can supply their own records.
    $base = Resolve-PcRegistryPath "$script:PcConsentStore\$Capability"
    if (-not (Test-Path -LiteralPath $base)) { return [pscustomobject]@{ Capability = $Capability; Allowed = $null; Apps = @() } }
    $allowed = $null
    try {
        $value = [string](Get-ItemProperty -LiteralPath $base -Name 'Value' -ErrorAction Stop).Value
        if ($value -eq 'Allow') { $allowed = $true } elseif ($value -eq 'Deny') { $allowed = $false }
    } catch { }
    $apps = @(
        foreach ($k in @(Get-ChildItem -LiteralPath $base -ErrorAction SilentlyContinue)) {
            if ($k.PSChildName -eq 'NonPackaged') {
                foreach ($n in @(Get-ChildItem -LiteralPath $k.PSPath -ErrorAction SilentlyContinue)) { Read-PcCapabilityKey $n.PSPath $false $LastBoot }
            } else {
                Read-PcCapabilityKey $k.PSPath $true $LastBoot
            }
        })
    [pscustomobject]@{ Capability = $Capability; Allowed = $allowed; Apps = @($apps | Sort-Object LastUsed -Descending) }
}

# --- Protections ----------------------------------------------------------------------------------

function Get-PcRegistryNumber([string]$Path, [string]$Name) {
    # A DWORD read straight from the real registry (security state is never redirected), or $null
    try { return [int64](Get-ItemPropertyValue -LiteralPath $Path -Name $Name -ErrorAction Stop) } catch { return $null }
}

function Get-PcAntivirusFacts {
    # ProductsRead false when Windows Security couldn't be asked: then nothing is said about it
    $products = @()
    $productsRead = $false
    try {
        $products = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction Stop |
                ForEach-Object { [string]$_.displayName } | Where-Object { $_ } | Select-Object -Unique)
        $productsRead = $true
    } catch { }
    $defender = $null
    try {
        $s = Get-MpComputerStatus -ErrorAction Stop
        $defender = [pscustomobject]@{
            RealTime     = [bool]$s.RealTimeProtectionEnabled
            Mode         = [string]$s.AMRunningMode
            SignatureAge = [int]$s.AntivirusSignatureAge
        }
    } catch { }
    [pscustomobject]@{ Products = $products; ProductsRead = $productsRead; Defender = $defender }
}

function Get-PcMemoryIntegrity {
    # What is running (Win32_DeviceGuard: 2 = hypervisor-protected code integrity), not just what was
    # configured; the registry value only when that can't be read. $null: couldn't read either.
    try {
        $dg = Get-CimInstance -Namespace 'root/Microsoft/Windows/DeviceGuard' -ClassName Win32_DeviceGuard -ErrorAction Stop | Select-Object -First 1
        if ($dg) { return [bool](@($dg.SecurityServicesRunning) -contains 2) }
    } catch { }
    $v = Get-PcRegistryNumber 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity' 'Enabled'
    if ($null -eq $v) { return $null }
    return $v -eq 1
}

function Get-PcFirewallFacts {
    # Domain, private and public networks, as in Windows Security
    try {
        @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop | ForEach-Object {
                [pscustomobject]@{ Profile = [string]$_.Name; Enabled = [bool]($_.Enabled -eq $true -or [string]$_.Enabled -eq 'True') }
            })
    } catch {
        $base = 'HKLM:\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy'
        @(foreach ($p in @(@('Domain', 'DomainProfile'), @('Private', 'StandardProfile'), @('Public', 'PublicProfile'))) {
                $v = Get-PcRegistryNumber "$base\$($p[1])" 'EnableFirewall'
                if ($null -ne $v) { [pscustomobject]@{ Profile = $p[0]; Enabled = $v -eq 1 } }
            })
    }
}

function Get-PcTpmFacts {
    # Needs administrator rights
    try {
        $t = Get-CimInstance -Namespace 'root/cimv2/Security/MicrosoftTpm' -ClassName Win32_Tpm -ErrorAction Stop | Select-Object -First 1
        if (-not $t) { return [pscustomobject]@{ Present = $false; Ready = $false; Version = '' } }
        [pscustomobject]@{ Present = $true; Ready = [bool]$t.IsEnabled_InitialValue -and [bool]$t.IsActivated_InitialValue
            Version = (([string]$t.SpecVersion) -split ',')[0].Trim() }
    } catch { $null }
}

function Get-PcEncryptionFacts {
    # BitLocker or device encryption on each fixed drive with a letter; needs administrator rights
    try {
        # The Windows drive and fixed data drives (VolumeType 0 and 1): a USB stick plugged in
        # mustn't turn "on" into "partly". ProtectionStatus 1 = on, 0 = off, 2 = unknown (locked).
        @(Get-CimInstance -Namespace 'root/cimv2/Security/MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -ErrorAction Stop |
                Where-Object { $_.DriveLetter -and (@(0, 1) -contains [int]$_.VolumeType) } | Sort-Object DriveLetter | ForEach-Object {
                    [pscustomobject]@{ Drive = [string]$_.DriveLetter; Protected = [int]$_.ProtectionStatus -eq 1; Unknown = [int]$_.ProtectionStatus -eq 2 }
                })
    } catch { $null }
}

function Get-PcLastUpdateFacts {
    # The newest update Windows lists as installed (Win32_QuickFixEngineering)
    $dates = @(Get-CimInstance Win32_QuickFixEngineering -ErrorAction SilentlyContinue | ForEach-Object {
            $d = $null
            if ($_.InstalledOn -is [datetime]) { $d = $_.InstalledOn }
            elseif ($_.InstalledOn) { try { $d = [datetime]::Parse([string]$_.InstalledOn, [Globalization.CultureInfo]::InvariantCulture) } catch { } }
            if ($d) { $d }
        })
    if ($dates.Count -eq 0) { return $null }
    return ($dates | Sort-Object -Descending | Select-Object -First 1)
}

# --- What listens on the network ------------------------------------------------------------------

function Get-PcListeningFacts {
    # TCP ports waiting for connections, grouped by program. Bound to every address (0.0.0.0, ::)
    # or a network address means other machines can reach it if the firewall lets them.
    $services = @{}
    foreach ($s in @(Get-CimInstance Win32_Service -Filter 'State="Running"' -ErrorAction SilentlyContinue)) {
        $id = [int]$s.ProcessId
        if (-not $services.ContainsKey($id)) { $services[$id] = New-Object System.Collections.Generic.List[string] }
        $services[$id].Add([string]$s.Name)
    }
    $byProcess = @{}
    foreach ($c in @(Get-NetTCPConnection -State Listen -ErrorAction Stop)) {
        $address = [string]$c.LocalAddress
        $local = $address -eq '127.0.0.1' -or $address -eq '::1' -or $address -like '127.*'
        $id = [int]$c.OwningProcess
        if (-not $byProcess.ContainsKey($id)) {
            $name = "PID $id"
            try { $name = (Get-Process -Id $id -ErrorAction Stop).ProcessName } catch { }
            $byProcess[$id] = [pscustomobject]@{ Process = $name; ProcessId = $id; Services = @(); Network = @(); Local = @() }
            if ($services.ContainsKey($id)) { $byProcess[$id].Services = @($services[$id] | Sort-Object) }
        }
        $entry = $byProcess[$id]
        if ($local) { $entry.Local = @($entry.Local) + [int]$c.LocalPort } else { $entry.Network = @($entry.Network) + [int]$c.LocalPort }
    }
    @($byProcess.Values | ForEach-Object {
            $_.Network = @($_.Network | Sort-Object -Unique); $_.Local = @($_.Local | Sort-Object -Unique); $_
        } | Sort-Object Process)
}

# --- Everything at once (background job) ----------------------------------------------------------

function Get-PcSecurityFacts {
    $read = {
        param([string]$Name, [scriptblock]$Body)
        try { & $Body } catch { Write-PcLog "Security: $Name not read: $($_.Exception.Message)" 'Warn'; $null }
    }
    $isAdmin = Test-PcAdmin
    $lastBoot = $null
    try { $lastBoot = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime } catch { }
    $uacKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
    [pscustomobject]@{
        IsAdmin          = $isAdmin
        Antivirus        = & $read 'antivirus' { Get-PcAntivirusFacts }
        Firewall         = @(& $read 'firewall' { Get-PcFirewallFacts })
        SecureBoot       = Get-PcRegistryNumber 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' 'UEFISecureBootEnabled'
        Tpm              = $(if ($isAdmin) { & $read 'tpm' { Get-PcTpmFacts } } else { $null })
        Encryption       = $(if ($isAdmin) { & $read 'encryption' { Get-PcEncryptionFacts } } else { $null })
        Uac              = Get-PcRegistryNumber $uacKey 'EnableLUA'
        # 0 = administrators are elevated without being asked
        UacAdminPrompt   = Get-PcRegistryNumber $uacKey 'ConsentPromptBehaviorAdmin'
        MemoryIntegrity  = Get-PcMemoryIntegrity
        SmartAppControl  = Get-PcRegistryNumber 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy' 'VerifiedAndReputablePolicyState'
        LastUpdate       = & $read 'updates' { Get-PcLastUpdateFacts }
        # One that couldn't be read still gets its card, saying so
        Capabilities     = @(foreach ($cap in $script:PcCapabilities) {
                $u = & $read $cap { Get-PcCapabilityUsage $cap $lastBoot }
                if ($u) { $u } else { [pscustomobject]@{ Capability = $cap; Allowed = $null; Apps = @(); Failed = $true } }
            })
        Listening        = & $read 'ports' { @(Get-PcListeningFacts) }
        OtherUser        = Test-PcUserMismatch
    }
}

# --- Cards ----------------------------------------------------------------------------------------

function New-PcSecurityCard([string]$Section, [string]$Title, [string]$Detail, [string]$Badge, [string]$Kind = 'neutral') {
    @{ Section = $Section; Title = $Title; Detail = $Detail; Badge = $Badge; BadgeKind = $Kind }
}

function Format-PcAgo([datetime]$When, [datetime]$Now) {
    $days = [int][Math]::Floor(($Now - $When).TotalDays)
    if ($days -le 0) { return Get-PcText 'security.today' }
    # One day has its own word, so no language reads "1 days ago"
    if ($days -eq 1) { return Get-PcText 'security.yesterday' }
    return Get-PcText 'security.daysAgo' -FormatArgs $days
}

function ConvertTo-PcSecurityCards($Facts, [datetime]$Now = (Get-Date)) {
    # Plain facts with a short state; "couldn't read" is said as such, never guessed
    $unknown = Get-PcText 'state.Error'
    $needsAdmin = Get-PcText 'security.needsAdmin'
    $on = Get-PcText 'security.on'
    $off = Get-PcText 'security.off'
    $protection = Get-PcText 'security.section.protection'
    $privacy = Get-PcText 'security.section.privacy'
    $network = Get-PcText 'security.section.network'

    # Antivirus: what Windows Security has registered, and Defender's own state. Another product's
    # state isn't read: Windows only reports it in an undocumented form.
    $av = $Facts.Antivirus
    if ($av) {
        $products = @($av.Products)
        $lines = @()
        if ($products.Count -gt 0) { $lines += Get-PcText 'security.av.products' -FormatArgs ($products -join ', ') }
        $defenderOn = $false
        if ($av.Defender) {
            $d = $av.Defender
            if ($d.Mode -match 'Passive') { $lines += Get-PcText 'security.av.defenderPassive' }
            elseif ($d.RealTime) { $lines += Get-PcText 'security.av.defenderOn' -FormatArgs $d.SignatureAge; $defenderOn = $true }
            else { $lines += Get-PcText 'security.av.defenderOff' }
        }
        if ($defenderOn) { $badge = $on; $kind = 'good' }
        elseif ($products.Count -gt 0) { $badge = Get-PcText 'security.av.registered'; $kind = 'neutral' }
        # Windows Security couldn't be asked and Defender isn't on: unknown, not "off". Defender is
        # off on purpose when another antivirus protects the PC, and only Windows Security knows it.
        elseif (-not $av.ProductsRead) { $badge = $unknown; $kind = 'neutral' }
        else { $badge = $off; $kind = 'warn' }
        New-PcSecurityCard $protection (Get-PcText 'security.av.title') ($lines -join "`n") $badge $kind
    } else { New-PcSecurityCard $protection (Get-PcText 'security.av.title') '' $unknown }

    $fw = @($Facts.Firewall | Where-Object { $_ })
    if ($fw.Count -gt 0) {
        $offProfiles = @($fw | Where-Object { -not $_.Enabled })
        $detail = (@($fw | ForEach-Object { '{0}: {1}' -f (Get-PcText "security.fw.$($_.Profile)"), $(if ($_.Enabled) { $on } else { $off }) }) -join "`n")
        New-PcSecurityCard $protection (Get-PcText 'security.fw.title') $detail $(if ($offProfiles.Count -eq 0) { $on } else { $off }) $(if ($offProfiles.Count -eq 0) { 'good' } else { 'warn' })
    } else { New-PcSecurityCard $protection (Get-PcText 'security.fw.title') '' $unknown }

    $sb = $Facts.SecureBoot
    New-PcSecurityCard $protection (Get-PcText 'security.sb.title') (Get-PcText 'security.sb.detail') $(
        if ($null -eq $sb) { Get-PcText 'security.notSupported' } elseif ($sb -eq 1) { $on } else { $off }) $(
        if ($sb -eq 1) { 'good' } elseif ($null -eq $sb) { 'neutral' } else { 'warn' })

    $tpmTitle = Get-PcText 'security.tpm.title'
    $tpmAbout = Get-PcText 'security.tpm.detail'
    if (-not $Facts.IsAdmin) { New-PcSecurityCard $protection $tpmTitle $tpmAbout $needsAdmin }
    elseif ($null -eq $Facts.Tpm) { New-PcSecurityCard $protection $tpmTitle $tpmAbout $unknown }
    elseif (-not $Facts.Tpm.Present) { New-PcSecurityCard $protection $tpmTitle ($tpmAbout + "`n" + (Get-PcText 'security.tpm.missing')) $off 'warn' }
    else {
        New-PcSecurityCard $protection $tpmTitle ($tpmAbout + "`n" + (Get-PcText 'security.tpm.version' -FormatArgs $Facts.Tpm.Version)) $(
            if ($Facts.Tpm.Ready) { $on } else { $off }) $(if ($Facts.Tpm.Ready) { 'good' } else { 'warn' })
    }

    $encTitle = Get-PcText 'security.enc.title'
    $encAbout = Get-PcText 'security.enc.detail'
    if (-not $Facts.IsAdmin) { New-PcSecurityCard $protection $encTitle $encAbout $needsAdmin }
    elseif ($null -eq $Facts.Encryption) { New-PcSecurityCard $protection $encTitle $encAbout $unknown }
    else {
        $drives = @($Facts.Encryption)
        $protected = @($drives | Where-Object Protected)
        $detail = (@($encAbout) + @($drives | ForEach-Object { '{0} {1}' -f $_.Drive, $(if ($_.Protected) { $on } elseif ($_.Unknown) { $unknown } else { $off }) })) -join "`n"
        $badge = if ($drives.Count -gt 0 -and $protected.Count -eq $drives.Count) { $on } elseif ($protected.Count -gt 0) { Get-PcText 'security.partly' }
            elseif (@($drives | Where-Object Unknown).Count -gt 0) { $unknown } else { $off }
        New-PcSecurityCard $protection $encTitle $detail $badge $(if ($badge -eq $on) { 'good' } else { 'neutral' })
    }

    # UAC on but set to elevate administrators without asking is not "asks before"
    $uac = $Facts.Uac
    $uacTitle = Get-PcText 'security.uac.title'
    if ($null -eq $uac) { New-PcSecurityCard $protection $uacTitle (Get-PcText 'security.uac.detail') $unknown }
    elseif ($uac -eq 0) { New-PcSecurityCard $protection $uacTitle (Get-PcText 'security.uac.detail') $off 'warn' }
    elseif ($Facts.UacAdminPrompt -eq 0) { New-PcSecurityCard $protection $uacTitle (Get-PcText 'security.uac.silentDetail') (Get-PcText 'security.uac.silentBadge') 'warn' }
    else { New-PcSecurityCard $protection $uacTitle (Get-PcText 'security.uac.detail') $on 'good' }

    $hvci = $Facts.MemoryIntegrity
    New-PcSecurityCard $protection (Get-PcText 'security.hvci.title') (Get-PcText 'security.hvci.detail') $(
        if ($null -eq $hvci) { $unknown } elseif ($hvci) { $on } else { $off }) $(if ($hvci -eq $true) { 'good' } else { 'neutral' })

    $sac = $Facts.SmartAppControl
    if ($null -ne $sac) {
        $state = switch ($sac) { 1 { $on } 2 { Get-PcText 'security.sac.evaluation' } default { $off } }
        New-PcSecurityCard $protection (Get-PcText 'security.sac.title') (Get-PcText 'security.sac.detail') $state $(if ($sac -eq 1) { 'good' } else { 'neutral' })
    }

    if ($Facts.LastUpdate) {
        $last = [datetime]$Facts.LastUpdate
        $old = ($Now - $last).TotalDays -gt 45
        New-PcSecurityCard $protection (Get-PcText 'security.wu.title') (Get-PcText 'security.wu.detail' -FormatArgs $last.ToString('d'), (Format-PcAgo $last $Now)) $(
            Format-PcAgo $last $Now) $(if ($old) { 'warn' } else { 'good' })
    } else { New-PcSecurityCard $protection (Get-PcText 'security.wu.title') '' $unknown }

    # Camera, microphone, location: the apps that used them, most recent first
    foreach ($cap in @($Facts.Capabilities | Where-Object { $_ })) {
        $title = Get-PcText "security.cap.$($cap.Capability)"
        if ($cap.PSObject.Properties['Failed'] -and $cap.Failed) { New-PcSecurityCard $privacy $title '' $unknown; continue }
        $apps = @($cap.Apps)
        $lines = @()
        if ($cap.Allowed -eq $false) { $lines += Get-PcText 'security.cap.denied' }
        if ($apps.Count -eq 0) { $lines += Get-PcText 'security.cap.none' }
        foreach ($a in $apps | Select-Object -First 8) {
            $lines += $(if ($a.InUse) { Get-PcText 'security.cap.inUse' -FormatArgs $a.App } else { '{0}: {1}' -f $a.App, ([datetime]$a.LastUsed).ToString('g') })
        }
        if ($apps.Count -gt 8) { $lines += Get-PcText 'security.cap.more' -FormatArgs ($apps.Count - 8) }
        $inUse = @($apps | Where-Object InUse).Count -gt 0
        $badge = if ($inUse) { Get-PcText 'security.cap.inUseBadge' } elseif ($cap.Allowed -eq $false) { Get-PcText 'security.cap.deniedBadge' } else { Get-PcText 'security.cap.apps' -FormatArgs $apps.Count }
        New-PcSecurityCard $privacy $title ($lines -join "`n") $badge $(if ($inUse) { 'warn' } else { 'neutral' })
    }

    # What listens on the network
    if ($null -eq $Facts.Listening) { New-PcSecurityCard $network (Get-PcText 'security.ports.title') '' $unknown }
    else {
        $open = @($Facts.Listening | Where-Object { @($_.Network).Count -gt 0 })
        $lines = @(foreach ($p in $open) {
                $who = $p.Process
                if (@($p.Services).Count -gt 0) { $who = '{0} ({1})' -f $p.Process, (@($p.Services | Select-Object -First 3) -join ', ') }
                '{0}: {1}' -f $who, (@($p.Network) -join ', ')
            })
        $localOnly = @($Facts.Listening | Where-Object { @($_.Network).Count -eq 0 }).Count
        if ($localOnly -gt 0) { $lines += Get-PcText 'security.ports.local' -FormatArgs $localOnly }
        $lines += Get-PcText 'security.ports.note'
        New-PcSecurityCard $network (Get-PcText 'security.ports.title') ($lines -join "`n") (Get-PcText 'security.ports.count' -FormatArgs $open.Count)
    }
}
