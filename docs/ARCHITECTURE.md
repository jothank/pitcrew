# Architecture

PitCrew is plain PowerShell 5.1 (ships with every Windows 10/11) plus a WPF window. No build step,
no binaries, nothing downloaded at run time.

```
PitCrew.bat / PitCrew.ps1   entry point: window by default, -List / -Apply / -Undo for scripts
PitCrew.exe                 (release zip only) double-click launcher built from tools/launcher/PitCrew.cs
Install.bat / src/Setup.ps1 installer: Program Files, desktop and Start menu shortcuts, removal from Settings > Apps
src/Load.ps1                dot-sources every file below, in order (a future single-file build = concat)
src/Core/Context.ps1        version and links, shared state ($Pc), admin and user checks, logging, JSON helpers
src/Core/I18n.ps1           locales/<lang>.json, English fallback, per-tweak localized texts
src/Core/Registry.ps1       registry reads/writes, type-exact comparison, test redirect
src/Core/Tweaks.ps1         declarative tweak engine and the undo journal
src/Core/RestorePoint.ps1   verified restore point creation
src/Modules/*.ps1           drivers, cleanup, maintenance, memory, apps, startup, devices: task-style features that aren't simple settings
src/UI/Window.xaml|.ps1     the window and PitCrew's own dialogs; slow work runs in a background runspace
src/UI/Theme.xaml           shared styles and the light palette, put into every window and dialog
tweaks/<category>.json      the settings catalog (one file per category)
data/apps.json              removable apps with verified Microsoft Store IDs and safe/caution labels
data/presets.json           presets: lists of tweak ids that are only pre-ticked, never applied directly
locales/<lang>.json         interface texts
assets/pitcrew.ico|.png     the icon (window, taskbar, PitCrew.exe, README), drawn by tools/Build-Icon.ps1
tests/Run-Tests.ps1         dependency-free tests (also runs Startup-Tests, Launcher-Tests, Setup-Tests and Devices-Real)
tests/Launcher-Tests.ps1    builds PitCrew.exe and checks, with --dry-run, what it would start
tests/Setup-Tests.ps1       installs and removes PitCrew in temp folders (for real only on GitHub's runners)
tests/Devices-Real.ps1      flips one device's power box and puts it back (only on GitHub's runners)
tests/Smoke-Window.ps1      drives every page's read-only jobs without showing the window
tests/Check-Catalog.ps1     read-only: which catalog targets exist on this PC and their state
tests/Render-Window.ps1     renders a page or the apply dialog to PNG
tools/Start-Sandbox.ps1     run PitCrew inside Windows Sandbox
tools/Build-CatalogDoc.ps1  regenerates docs/CATALOG.md from the catalog
tools/Build-Icon.ps1        draws the icon from code (WPF geometry) at every size
tools/Build-Release.ps1     tests, PitCrew.exe and dist/PitCrew-<version>.zip with its SHA-256
tools/launcher/             source and manifest of PitCrew.exe
tools/Build-PixQr.ps1       draws assets/pix-qr.png (donations) from the Pix data, with tools/QrCode.cs
src/Core/Pix.ps1            the Pix "copia e cola" code (Banco Central BR Code with its CRC16)
src/Core/Update.ps1         the new-version check: GitHub's list of releases, version order, the link
src/Core/Stats.ps1          the dashboard's running totals (stats.json next to the journal)
src/Modules/Dashboard.ps1   the dashboard: PC summary, before and now from the journal, tiles
src/Modules/Analysis.ps1    the automatic analysis: recommendations from the presets, and applying them in one go
src/Modules/Updates.ps1     program updates through winget: reading its table, running the upgrades
src/Modules/Security.ps1    security and privacy facts (protections, camera/mic/location use, listening ports)
src/Modules/DiskSpace.ps1   disk space: a C# scanner of a drive or folder, the folder tree, kinds of files, largest files
src/Modules/Health.ps1      health over time from what Windows records: battery wear, drives, stability, boot times
src/Modules/GameMode.ps1    game mode: power plan and search indexing for a session, put back on the way out
tests/Cases/*.Tests.ps1     tests of the newer modules, one file each, run by tests/Run-Tests.ps1
.github/workflows/build.yml tests and builds on GitHub Actions; signs PitCrew.exe for version tags (docs/SIGNING.md)
.github/signpath/           copy of the SignPath artifact configuration (what gets signed, and its checks)
```

## A tweak

```jsonc
{
  "id": "privacy.advertising-id",
  "risk": "safe",                  // safe | moderate (has side effects) | advanced
  "scope": "machine",              // machine (HKLM, needs admin) | user (HKCU of the signed-in user)
  "evidence": "learn",             // learn (Microsoft Learn) | vendor (vendor docs) | community (observed, undocumented)
  "reversible": true,
  "reference": "https://learn.microsoft.com/...",   // where the setting is documented (always required)
  "appliesTo": {                                    // optional
    "minBuild": 22000, "maxBuild": 26100,
    "editions": ["home", "pro"],                    // families: home | pro | enterprise | education
    "formFactor": "desktop"                         // desktop | laptop (chassis type, not just "has a battery")
  },
  "requires": { "restart": true, "signOut": false, "restartExplorer": false },   // optional badges
  "refresh": "mouse",                               // optional; applies HKCU\Control Panel\Mouse immediately
  "title":       { "en": "...", "pt-BR": "...", "es": "...", "fr": "...", "de": "...", "ru": "...", "tr": "...", "zh-CN": "..." },
  "description": { "en": "What it does. What you lose.", "...": "every locale in locales/" },
  "actions": [ ... ]
}
```

One tweak has one scope, because the undo journal is keyed by it: split a setting that has both a
machine and a per-user part into two tweaks.

Two more optional fields:

- `"conflictsWith": ["other.id"]` for tweaks that own the same thing (the two power plans, the
  two diagnostic-data levels). Applying one is refused while the other is recorded, so undoing
  them can't restore each other's snapshot.
- `"restoreBefore": "absentOnly"` on a registry action whose location loads code (a COM server
  path, for example). PitCrew only creates the value and later deletes it; it refuses to take over
  a value another program already set, and Undo never writes a value read from the journal there.

### Action types

| type | fields | scope | notes |
|---|---|---|---|
| `registry` | `path` (`HKLM:\...` or `HKCU:\...`), `name` (`""` = the key's default value), `kind` (`DWord`, `QWord`, `String`, `ExpandString`, `MultiString`, `Binary`), `value` — or `absent: true` to delete | HKLM → machine, HKCU → user | Keys PitCrew had to create are removed again on undo when empty |
| `dxSetting` | `key`, `value` | user | One `key=value;` pair inside `HKCU\Software\Microsoft\DirectX\UserGpuPreferences\DirectXUserGlobalSettings`; other pairs are kept |
| `service` | `name`, `startupType` (`Automatic`, `AutomaticDelayed`, `Manual`, `Disabled`) | machine | Changed with `sc.exe config`; takes effect at next start, so set `requires.restart`. Skipped if the service doesn't exist |
| `scheduledTask` | `path` (starts and ends with `\`), `name`, `enabled` (bool) | machine | Skipped if the task doesn't exist. Prefer small groups per tweak: one access-denied task fails the whole tweak |
| `powerPlan` | `guid` (plan to activate), `source` (template to copy it from if missing) | machine | Undo re-activates the previous plan and deletes the copy if PitCrew made it. Use `appliesTo.formFactor: "desktop"` |
| `hibernation` | `enabled` (bool) | machine | `powercfg /hibernate`; turning it off also turns off Fast Startup |

State is computed from the actions whose target exists on this PC: **Applied** (all match),
**Not applied**, **Partially applied**, or **Not available** when `appliesTo` excludes this
Windows or none of the targets exist. `tests\Check-Catalog.ps1` shows, read-only, which targets
exist on the current PC.

## Undo

Before each action runs, the engine records the previous state in the journal
(`%ProgramData%\PitCrew\journal.json`):

- whether the value existed, its exact type and data;
- which registry keys it had to create.

The journal stores only previous *values*; where to act (paths, service and task names, plan
GUIDs) always comes from the catalog, every record carries a fingerprint of its target and is
only used for the catalog action with the same one, and every value read back is validated.

The journal is written after **each** step (write-ahead), so a crash or Ctrl+C still leaves an
Undo for what was already changed; a named mutex keeps two PitCrew processes from rewriting it at
the same time, and a step whose rollback fails keeps its record. Undo keeps going when one step fails and keeps that step in
the journal to retry. Undo stays possible after an edition upgrade made a tweak "not available".

`%ProgramData%\PitCrew` is reused only when it is provably PitCrew's: owned by Administrators or
SYSTEM, not a junction, and writable by no one else. Otherwise it is moved aside (never read) and
a new one is created with its permissions set in the same call. If that fails, PitCrew changes
nothing (fail closed), and every apply, undo and write into the folder checks this again.

Cleanup deletes by handle (`SafeDelete.Delete`): each file or folder listed is opened by its exact
name, with the `\\?\` prefix so Windows doesn't rewrite it (without it a trailing dot or space is
stripped, and an old `victim.` would open a newer `victim`), and without following a final link. The
real path read from that handle must be the listed path itself, inside the folder being cleaned,
and the age rule is checked again on that handle's last write time: what is deleted is the object
that was found old, never another one the name now leads to. A folder on the way swapped for a
junction between listing and deleting makes the real path differ, so the deletion is refused. The
same holds for empty folders; removing anything from a folder touches it, so a folder emptied in
one run (or the parent of one deleted) waits for a later one.

Each folder being cleaned (the root) is opened once (`SafeDelete.OpenRoot`): it must be a real
folder whose real path, read from that handle, is the path asked for, so a link anywhere on the way
is refused. That one path is the one walked and the one every deletion is checked against; nothing
looks it up again, so swapping the root for a junction after the check leads nowhere. The handle is
held, without `FILE_SHARE_DELETE`, until the cleanup ends, so the root can't even be renamed
meanwhile. The walk (`Get-PcFolderTree`) never enters a link it lists, and pins every folder the
same way before listing it, holding it until everything under it is listed: a folder swapped for a
link after it was queued fails its pin and is skipped, and a folder already listed can't be swapped
while its subfolders are still to be opened through it (a symlink there to `\\server\share` would
otherwise make SYSTEM sign in to that server just by opening the path).

The folders come from Windows, never from environment variables: Windows' own from the Windows
directory, ProgramData from HKLM. The account's own (its Temp, its error reports) depend on rights:
as administrator they come from the profile folder in HKLM's `ProfileList` (read raw, expanding
only `%SystemDrive%`/`%SystemRoot%`), because the known-folder path follows
`HKCU\...\User Shell Folders`, which the account can point at `C:\` or ProgramData without
administrator rights. Without administrator rights it is the known folder: cleanup then deletes
only what the account could delete itself.

Undo restores that state and deletes created keys that are empty again, **but only where the
current value is still the one PitCrew wrote**. If something else changed it since, that action is
skipped and reported. Applying the same tweak twice keeps the first snapshot. If one action in a
tweak fails, the ones before it are rolled back, so a tweak is never left half applied. Entries
for user-scope tweaks are keyed by the user's SID.

Before applying, the window lists what will change and offers a restore point, ticked by default.
With it ticked, and always from the command line (`-Apply`), nothing is changed if the restore point
can't be created (the user can choose to turn on System Protection and retry). Driver installs
always require one.

## Safety checks

- **Wrong account:** if UAC was approved with a different admin account, HKCU belongs to that
  account. PitCrew compares its own SID with the owner of `explorer.exe` and blocks user-scope
  tweaks, user cleanup and app removal in that case.
- **Read-only mode:** without admin rights, everything can be viewed, nothing can be changed.
- **Drivers:** offers older than the installed driver, without a date, for an unidentified
  device, firmware, or graphics drivers are never marked recommended. Third-party drivers being
  replaced are exported with `pnputil` first.
- **Apps:** only apps in `data/apps.json`; the Store, winget, Windows Security and runtime
  frameworks are blocked even if someone adds them there.

## Adding a setting

1. Find the setting on Microsoft Learn (Policy CSP, ADMX reference or the privacy endpoints page)
   and put the URL in `reference`. If Microsoft doesn't document it, say so in the pull request and
   explain where the behaviour was verified.
2. Add the entry to `tweaks/<category>.json` with `en` and `pt-BR` texts at least. The description
   must say what the user loses, if anything.
3. Run `tests\Run-Tests.ps1`, then try Apply and Undo in Windows Sandbox (`tools\Start-Sandbox.ps1`).

Settings that only exist as folklore go to [NOT-INCLUDED.md](NOT-INCLUDED.md) instead.

## Window and background work

Event handlers can't see function locals, so live controls are kept in `$script:Ui`. Anything
slow (restore point, Windows Update, cleanup, winget) runs through `Start-PcJob`, which starts a
runspace, loads `src/Load.ps1` again with the same context, and runs the work there. A dispatcher
timer polls the job and calls its `OnDone` handler on the UI thread. One job runs at a time and the
window can't be closed while it runs.

A job started with `-Cancellable` shows a Cancel link; it sets `$Sync.Cancel`, which the work
checks and then returns what it has (the disk reading does). A job can set `$Sync.Percent`
(0-100); the window's taskbar button shows it (`TaskbarItemInfo`), a moving bar when the job doesn't
know, and red for a moment when the job fails.

Quick search (Ctrl+K, or the box at the top) is a layer over the window that searches the pages in
the navigation (name, then description) and the settings of the tweak pages, accents and case
aside (`Find-PcPaletteEntries`). Picking an entry only selects its page in the navigation, and for
a setting types its name in the page's search box; it never calls an action, so confirmations and
the administrator check stay where they are. It doesn't open while a job runs.

## Themes, dialogs and preferences

`src/UI/Theme.xaml` holds the shared styles (buttons, check boxes, combo boxes, scroll bars) and the
light palette. `ConvertFrom-PcXaml` puts it into the resources of every window and dialog before
parsing, and `Set-PcTheme` swaps the palette for the dark one at run time, so every color in the
XAML must be a `DynamicResource` (a test fails on any hard-coded color or `StaticResource` color).
"Automatic" follows the Windows app mode (`AppsUseLightTheme`); the title bar follows through the
DWM dark-mode attribute.

Palette colors may be `#AARRGGBB` for see-through ones (the selected page, the glows). Glows and
gradients never hard-code a color: a plain palette color is shaped by an opacity mask (a radial one
for the soft light behind the window and in a card's corner, a linear one that fades the accent in
over `Accent2` in the `Meter` progress bars). Icons come from Segoe Fluent Icons on Windows 11 and
Segoe MDL2 Assets on Windows 10 (same code points), named in `IconFont`. Page changes fade and slide
in (`Start-PcFadeIn`), skipped when Windows' own animations are off and in `tests/Render-Window.ps1`.

Messages and confirmations are PitCrew's own dialogs, themed like the window, with selectable text
(errors can be copied into an issue). A confirmation answers No to Enter and Esc.

The gear at the top opens the appearance panel: an interface size (90, 100, 110 or 125%) and an
accent color. The size is a `LayoutTransform` on the window's content and on every dialog's content
(a dialog with a set width grows by the same factor), so text is laid out at the new size rather than
stretched; the smallest window grows with it so the layout keeps the room it was made for. An accent
(`$script:PcAccents`) replaces only the four accent keys of the palette (`Accent`, `AccentInk`,
`AccentSoft`, `Glow`), per theme; a test checks that white text on each accent and accent text on a
card stay at 4.5:1 or more. Red, the logo's color, is the default.

The language, theme, accent and size picked in the window are saved in `HKCU\Software\PitCrew`; a
saved accent or size that is not offered falls back to the default. Language order:
`-Language`, the saved choice, the Windows display language (`es-AR` gets `es`, `pt-PT` gets
`pt-BR`), English.

The list cards carry an untranslated `State` (Applied, NotApplied, Installed, On...) that the status
filter uses, so filters work the same in every language. Hidden cards are never acted on, and "tick
all shown" only ticks visible cards that can be acted on.

## Device power

`src/Modules/Devices.ps1` lists the devices whose driver offers Device Manager's "Allow the
computer to turn off this device to save power" box. Device Manager reads and sets that box
through the `MSPower_DeviceEnable` WMI class (`root\wmi`, one boolean per device; see
[WMI and the Power Management tab](https://learn.microsoft.com/windows-hardware/drivers/kernel/wmi-and-the-power-management-tab)),
and PitCrew does the same. Reading works without administrator rights. Only network, Bluetooth,
USB, keyboard, mouse and HID devices are shown: GPIO, security processors and the like also offer
the box, but nothing documents a reason to touch them.

The page shows one card per physical device. The interfaces of a composite USB device (a
keyboard's two "USB Input Device" entries, IDs with `&MI_xx`) are one card. Names come from what
the device reports on the bus ("USB Mouse", the keyboard's product name) rather than Windows'
generic "USB Input Device". A hub shows what is plugged into it, and a controller shows what is
plugged into its root hub, so identical "USB Root Hub" cards can be told apart (History adds the
same to the name). Hubs and controllers are recognized by ID and driver (`USB\ROOT_HUB*`,
`PCI\*`, `USBHUB3`, `USBXHCI`...), never by the name, which Windows translates. PnP properties
are read one device per call, because `Get-PnpDeviceProperty` given several IDs at once sometimes
labels a row with the wrong device.

Each card becomes a tweak built on the fly (`device.power.<hash of the device ID>`), with one
`devicePower` action per WMI instance, so changes use the same engine as everything else. The
journal records the previous value and the value set (an interface that already had it keeps
`before` equal to `enabled`, so one can't be worked out from the other), History lists the change
under the device's name (kept in the entry as `label`), and Undo puts it back. A device that is
unplugged when undone is skipped and kept to retry. The journal only says which device; the
action only runs on a device that is plugged in and has the box right now. "Let Windows turn off" on a device PitCrew kept on undoes
that change instead of stacking a second one. The fakes in `tests/Run-Tests.ps1` cover the
engine side; `tests/Devices-Real.ps1` flips a real device and puts it back on GitHub's runners,
when the VM has one.

## Dashboard

The first page. It only reads, in one background job (`Get-PcDashboard`, about 3 seconds), and
each part is read on its own, so one that fails is left out and the rest still shows:

- **PC summary:** CIM classes (`Win32_OperatingSystem`, `Win32_ComputerSystem`, `Win32_Processor`,
  `Win32_PhysicalMemory`, `Win32_VideoController`, `Win32_LogicalDisk`) and `MSFT_PhysicalDisk`
  queried directly, which is seconds faster than `Get-PhysicalDisk`. A board that reports
  "System Product Name" is named by its motherboard. "Last full start" is `LastBootUpTime`; with
  Fast Startup on, shutting down doesn't reset it, so it's labelled as a full start.
- **What has been optimized:** only journal entries count as PitCrew's work, never a setting that
  was already in place (on a typical PC most "Applied" states were set by Windows or another tool).
  Startup apps and built-in apps show how things are now, whoever changed them. Counting every
  catalog state would take about ten seconds, so the dashboard doesn't.
- **Before and now:** one card per journal entry. "Before" is the journal's snapshot; "now" is
  read live by type (registry value, service start type, task on/off, power plan name from
  `powercfg /list`, hibernation, device power box), so a change someone made later shows up.
  Applying a tweak that was partly in place records every action, also the ones that already had
  the value; those lines are left out (`Test-PcRecordChanged`), since PitCrew didn't change them.
  "Changed later" on the tiles means the entry now reads Not applied or Partial; Not applicable
  (an unplugged device, another edition) and unreadable aren't counted as changes. Undo stays in
  History.
- **Totals:** `src/Core/Stats.ps1` keeps `stats.json` in the data folder. The actions add to it
  themselves, only for what really happened: an apply that changed something (`Invoke-PcTweak`
  returned true; device power changes have their own tile and aren't counted as tweaks), a
  cleanup with at least one target done (the Recycle Bin and the Delivery Optimization cache are
  measured before and after), an app that was installed and is gone, a driver that installed. The
  number counts applies, not distinct tweaks: apply, undo and apply again count 2. Only
  administrators write there, and everything counted needs administrator rights anyway; the
  totals aren't shown from a data folder that isn't provably ours. The start date is the first
  counted action, never the first visit: opening the dashboard writes nothing. A write goes to a
  temp file swapped in with `File.Replace`; a file that isn't valid JSON is kept as
  `stats.json.bad` and the count starts over, one that can't be opened right now is left alone,
  and nothing about counting can fail the action it counts.

No score and no claim about speed or boot time: the dashboard shows what was read, and leaves out
what couldn't be. The memory card shows what is in use and leads to the Memory page; there is no
"clean memory" button (docs/NOT-INCLUDED.md).

## Automatic analysis

For people who don't know which pages to visit, `src/Modules/Analysis.ps1` gathers the
recommendations of the tweak, cleanup, built-in apps and startup pages in one list. Drivers,
device power, maintenance and memory stay out: installing drivers carries risk, device power only
fixes a problem someone has, and repairs take long. It never runs on its own: the profiles (the
presets in `data/presets.json`) start unticked, and Analyze stays off until one is ticked.

`Get-PcAnalysis` only reads: the state of the tweaks the chosen presets name (and of their
`conflictsWith` alternatives), the cleanup sizes, the built-in apps and the startup programs.
`ConvertTo-PcRecommendations` turns that into the list, without touching the system:

| Area | Listed | Ticked |
|---|---|---|
| Tweaks | in a chosen preset, Not applied or Partial | `safe` only; `moderate` listed unticked; `advanced` never listed |
| Cleanup | something to free, or blocked with the reason | yes, except the Recycle Bin |
| Built-in apps | installed and labelled `safe` | no: whether you use an app is not something an analysis knows |
| Startup | starts with Windows now | no: it could be the antivirus or a driver's helper |

A tweak is left out when its alternative is applied (High Performance while Ultimate is on) or is
still in the journal (the engine refuses the pair until that entry is undone), and of two presets
asking for both sides of a pair the first wins, so a batch never hits `error.conflict`. A tweak
the catalog marks `reversible: false` is never ticked. Each card says how it comes back: Undo in
History, reinstall from the Apps page (needs internet and the Store; a restore point doesn't bring
apps back), turn back on in the Startup page, or not at all (cleanup). "Tick all shown" is hidden
on this page, so startup programs and apps are only ever ticked one by one.

Apply counts exactly the ticked, visible cards, and its dialog lists them per area, offers the
restore point under the same rules as the tweak pages, and keeps Apply off until the user ticks
that they understand the analysis is automatic and the decision is theirs (Enter and Esc cancel).
`Invoke-PcRecommendations` then runs only those ids, area by area: restore point (failing stops
everything, with the same offer to turn System Protection on), tweaks through the engine, cleanup,
app removal (through `Remove-PcAppxPackage`, which refuses to run under the test redirect), and
startup entries turned off the way Task Manager does. One area failing doesn't stop the others;
the cards that went through are marked Done in place.

## Install apps

`data/kits.json` lists the apps (catalog id, winget id, name, category, description in every
language) and the kits (lists of catalog ids). `src/Modules/Kits.ps1` loads it strictly: a bad or
repeated id, an unknown category or a kit naming an app that isn't there is dropped with a log line.
Opening the page reads only that file. "Check installed" runs `winget list` (which may refresh
winget's catalog online) and marks what winget reports; that mark is information only, it never
unticks or blocks an app. A kit tile only ticks its apps.

Installing takes catalog ids, never winget ids from the page: each is looked up again in the
catalog and only its winget id is passed, with fixed switches (`install --id <id> --exact --source
winget --silent --accept-package-agreements --accept-source-agreements`), one app at a time, through
the same protected winget as Update programs. The confirmation says the licenses are accepted on
the person's behalf, that an installed app gets updated instead, and that some apps install only
for the signed-in account; that is also why installing refuses when PitCrew runs as another account.
"Already installed" is winget's reading of the uninstall list, so it is counted apart from what was
installed now.

## Startup page

`Get-PcStartupEntries` (`src/Modules/Startup.ps1`) reads four kinds, each on its own so one that
fails is named on the page and the rest still shows. Every card carries its kind in `Data.Kind`,
which the kind filters and the Disable/Enable buttons use.

- **Programs:** the Run keys and Startup folders, switched through `StartupApproved` exactly as
  Task Manager does (nothing deleted, so the switch is its own undo).
- **Scheduled tasks:** tasks with a sign-in or boot trigger that run a program, outside
  `\Microsoft\` (Windows' own are never listed or changed). As an administrator every account's
  tasks are listed, so the card names whose it is. The id carries path and name; before switching,
  both are checked again (ordinal comparison, since `-like` follows the culture and Turkish would
  not see `\MICROSOFT\` as `\Microsoft\*`; no wildcard characters, no `\` in the name), the task is
  found again in the list by exact path and name, and that listed object is piped to
  `Disable/Enable-ScheduledTask` through a wrapper that refuses to run under the test redirect, so
  nothing is resolved again by a name that could match another task.
- **Services:** automatic services whose program isn't Microsoft's, read only. Changing a service
  can stop a driver or antivirus from working, so that stays in services.msc.
- **Browser extensions:** this account's extensions in Chrome, Edge and Brave (profile folders
  `Default` and `Profile *`, the newest version folder's `manifest.json`, `__MSG_` names looked up
  in the default language) and Firefox (`extensions.json`, `app-profile` only). Themes and
  component extensions (`location` 5 or 10 in the profile's preferences) are left out; an
  extension turned off in the browser shows as off when the preferences say so. Files are read with
  sharing, since the browser keeps them open, and anything unreadable is skipped. These files are
  written by browsers and extensions, so the reading has limits: no links followed, a size cap
  checked on the opened file (8 MB for preferences, 4 MB otherwise), at most 20 profiles, 300
  extension folders and 300 Firefox add-ons, a language code that must look like one, a profile
  folder redirected to a server not read, and 15 seconds in all (past that, extensions are reported
  as not read). Read only, and skipped when PitCrew runs under another account than the signed-in
  one (it would read that account's browsers).

Only paths on a local drive are ever looked at (`Test-PcLocalPath`): a task or service pointing at
`\\server\...`, a WebDAV name or a mapped network drive would make PitCrew connect there, signing in
with its own (often administrator) account, and hang the page while the server doesn't answer. Such
a program is shown as it is, without a publisher, and never called missing; neither is a bare name
like `cmd.exe`, which wasn't looked up.

## Network and Windows Update resets

Two of the Maintenance tasks (`src/Modules/Maintenance.ps1`) change how Windows works rather than
cleaning or checking, so each has its own confirmation saying what it costs.

The network reset first saves today's settings as text in the data folder (`network\before-reset-
<date-time>`: `netsh -c interface dump`, which `netsh -f` can replay, the Winsock catalog, the IP
configuration, persistent routes and interface MTU and metrics); if that copy can't be written,
nothing is reset. Then `netsh winsock reset` and `netsh int ip reset` (from the System folder
Windows reports, not from `PATH`; netsh's own log goes next to the copy) and a DNS cache flush.
Addresses are never released or renewed: that would cut the connection mid-run. `int ip reset`
often stops at a few keys Windows protects after resetting the rest, so every outcome says to
restart, with the same cautions (an address set by hand, a VPN that hooks into the network).

`Reset-PcWindowsUpdate` waits instead when Windows is waiting for a restart or TrustedInstaller is
running. Otherwise it stops the update services that are running (`wuauserv`, `bits`, `dosvc`),
renames `SoftwareDistribution` (found through the Windows folder, not `%windir%`) to
`SoftwareDistribution.bak-<date-time>` and starts again exactly what it stopped, in reverse order,
even when something failed. A service is written down before it is stopped, so one that fails
halfway is started again too, and the result texts are built only after every start was tried.
Stopping goes through `sc.exe stop` (the service manager itself refuses while a dependent service
runs, with no gap between check and stop) and waits at most a minute, as does starting, so a stuck
service can't hang the job. Nothing is ever deleted: a service that won't stop or a file in use
moves nothing (the rename is tried once more after stopping again whatever restarted), and a
folder that is a link is left alone. `catroot2`, Windows' signature catalog database, is renamed
the same way only when no running service depends on the Cryptographic Services: on Windows 11,
AppLocker's identity service and filter (used by Smart App Control) usually do, and PitCrew never
stops a service another one needs, so the folder stays and the result says why. Every call that
touches the system goes through a wrapper whose first line is the test-redirect guard; a test reads
each wrapper's source to check that before calling it, and the rest of the tests use fakes over a
folder in the test data.

## Program updates

`src/Modules/Updates.ps1` lists and updates installed programs through winget, Microsoft's package
manager. PitCrew downloads nothing itself: winget fetches each installer from the address in its
catalog and checks the file's hash before running it. Asking winget what can be updated goes
online, so the page never does it on its own: only the Search button does, and nothing comes
ticked. Only the community catalog (`--source winget`) is used: the Store keeps its own apps up to
date, and its source asks for an agreement PitCrew would otherwise accept for the user.

winget 1.29 has no structured output for `upgrade`, and its column titles follow the Windows
language, so `ConvertFrom-PcWingetTable` reads the table by position. It finds the dashed line under
the titles, takes the start of each title word as a candidate column, and keeps only the
candidates where every row has a value starting right after a blank: a two-word title
("Versão disponível") gives a candidate some row doesn't line up with, and it is dropped. Rows are
measured in terminal cells, not characters (a CJK character takes two, as winget pads them), so a
Chinese program name doesn't shift the columns after it. The table ends at the first blank line;
the footer ("19 upgrades available.") doesn't line up under four titles and is left out, and so is
the second table of packages that need explicit targeting; when that table is the only one (pinned
packages, introduced by a sentence ending in a colon), nothing is offered, so a pin is never
overridden, and the page says pinned programs are left as they are. A line among the rows that
doesn't line up (a name with an emoji this reader measures differently from winget) is counted and
the rows after it are still read; a footer count that doesn't match is counted too. Either way the
page says part of the list couldn't be read, never "nothing to update". winget's output is
read as UTF-8 whatever the console code page. An id winget cut short with an ellipsis, or with
characters an id can't have, is shown but can't be ticked, and never reaches a command line; the
command line itself only accepts words, ids and options, so nothing needing quotes gets there.

PitCrew runs as administrator, so winget is never taken from PATH: that alias lives in the user's
own folder, where any program the user runs could plant one. `Get-PcWingetPath` takes `winget.exe`
from the installed App Installer package under `Program Files\WindowsApps` (only Windows writes
there) and checks its Authenticode signature is Microsoft's; the Apps page's reinstall uses the
same path. `Invoke-PcWinget` refuses to run under the test redirect, like every other wrapper that
changes the system, so a test replacement that didn't take can't upgrade or search for real.

Each ticked program is updated with `winget upgrade --id <id> --exact --source winget --silent
--accept-package-agreements --disable-interactivity`; the confirmation says the license terms of
the new versions are accepted. winget itself (`Microsoft.AppInstaller`) goes last, since updating it
ends the winget process running the batch. Exit codes come from winget's documented list
(`returnCodes.md` in microsoft/winget-cli) and are grouped into what the user should be told:
updated, restart to finish, already up to date, close the program first, restart first, another
install running, no internet, disk full, blocked by policy, cancelled, pinned, different installer
technology, file didn't match its hash, not found, or failed with the code (and winget's last lines
in the log). "No applicable update found" (`0x8A15002B`) is not "up to date": the list showed an
update none of whose installers fits this PC, and the card stays as it was. Installers that refuse
an administrator context (`0x8A150056`, `0x8A15007D`) say to update from the program itself. When
an installer starts a restart (`0x8A15010B`), the rest of the batch is skipped rather than cut off.
Windows PowerShell reads a literal such as `0x8A15002B` as a negative number, so codes are compared
in their unsigned form. Updates can't be undone from PitCrew, and the confirmation says so.

## Security and privacy

`src/Modules/Security.ps1` reads facts Windows already keeps, without going online or changing
anything, and shows them without a score:

- **Protections:** antivirus products registered with Windows Security (`root/SecurityCenter2`;
  another product's on/off state is only reported in an undocumented form, so it isn't decoded)
  and Microsoft Defender's own state (`Get-MpComputerStatus`, including passive mode); when neither
  answers, the card says it couldn't read, not "off". Firewall per network
  (`Get-NetFirewallProfile`); Secure Boot and Smart App Control from their registry values; UAC from
  `EnableLUA` and `ConsentPromptBehaviorAdmin` (0 means administrators are elevated without being
  asked, shown as such rather than "asks before"); memory integrity from what is running
  (`Win32_DeviceGuard`, service 2), the registry only as a fallback; TPM (`Win32_Tpm`) and BitLocker
  (`Win32_EncryptableVolume`, the Windows and fixed data drives only), which need administrator
  rights and say so otherwise; and the newest installed update (`Win32_QuickFixEngineering`),
  flagged after 45 days.
- **Camera, microphone, location:** the records Settings > Privacy shows as recent activity
  (`CapabilityAccessManager\ConsentStore` in the user's registry): each app's last start and stop,
  "in use now" when it started and hasn't stopped since the PC last booted (a record a crash left
  open before that is just "last used"). Desktop programs are named by their file description, read
  only from local drive paths: a `\\server\share` record is never opened, so the page can't reach
  the network. Read through `Resolve-PcRegistryPath`, so the tests supply their own records. They
  belong to the account running PitCrew, and the page says so when that isn't the signed-in user.
- **Network:** TCP ports waiting for connections (`Get-NetTCPConnection -State Listen`), grouped by
  program with the services in it; bound to every address or to a network address means other
  machines can reach it if the firewall lets them, and the page says that waiting on a port isn't
  being open to the internet.

## Disk space

`src/Modules/DiskSpace.ps1`. The scanner is C# (`PitCrew.DiskScanner`, compiled once with
`Add-Type`): an explicit stack instead of recursion, one node per folder (never per file), the N
largest files and a total per kind of file. A folder whose reparse tag is a name surrogate
(junctions, symlinks, mount points) is never entered and a file symlink counts 0, so there are no
loops and nothing outside the root is counted; OneDrive placeholders carry a reparse point too but
are not name surrogates, so they are read, and a file that is only in the cloud (recall on data
access / recall on open / offline) adds to `CloudBytes`, not to the size. A folder that can't be
listed is marked and counted. The job passes its `Sync`: the scanner writes the status and, for a
drive root, the percentage of the used space read, and stops when `Cancel` is set, keeping what it
has. The page keeps the tree in memory and walks it without reading the disk again; "Open" goes
through `Open-PcInExplorer`, which takes only an existing local path (no UNC, device path,
alternate stream or wildcard) and hands `explorer.exe` from the Windows folder one quoted argument.
Sizes are logical sizes: hard links (WinSxS) can make the total pass the used space.

## Health

`src/Modules/Health.ps1`, the same split as Security: `Get-PcHealthFacts` reads each part on its
own, `ConvertTo-PcHealthCards` and `ConvertTo-PcHealthCharts` turn facts into cards and bars without
touching the system. Everything comes from histories Windows keeps, so opening the page records
nothing: battery capacity (root\wmi BatteryStaticData / BatteryFullChargedCapacity /
BatteryCycleCount) and its history (`powercfg /batteryreport /xml`, only as administrator, written
into a new folder under the trusted data folder and deleted right after, never `%TEMP%`), the
Reliability Monitor (`Win32_ReliabilityStabilityMetrics` per day, `Win32_ReliabilityRecords` of the
last 30 days filtered in WQL and sorted by source and event id), boot times (event 100 of
Diagnostics-Performance, administrator only) and each drive's reliability counters
(`MSFT_StorageReliabilityCounter`, administrator only). Thresholds are stated in the code: battery
wear from 20% warns and from 40% is bad (end of life is 80% of the design capacity), a stability
index under 5 warns, a drive at 90% wear or at its rated temperature warns. Windows' own stability
index is shown as such ("6.1 of 10"); PitCrew adds no score.

## Remove programs and quarantine

`src/Modules/Programs.ps1`. The list comes from the uninstall keys (HKLM 64 and 32 bit, HKCU),
leaving out system components, updates, entries without a name or command and PitCrew itself;
shared runtimes (Visual C++, .NET, drivers' packages) are marked. Opening the page writes nothing.

**Who runs what.** A command line a standard user could have written never runs as administrator:
HKCU entries; HKLM entries whose key a non-administrator can write (its security descriptor is
read: only SYSTEM, Administrators and TrustedInstaller may own it or hold write rights); entries
whose uninstaller, a folder on its way below Program Files, Windows or ProgramData, or the
program's own InstallLocation fails the trust check. Those are sent to Settings > Apps instead.
The command is parsed without a shell: a quoted or unambiguous `.exe` path on a local drive, or
`msiexec /x {GUID}` from System32; launchers that run code from their arguments (rundll32, cmd,
powershell, script hosts) are refused. Before launching, the key is read again and the rule
checked again. The uninstaller gets an environment PitCrew sets: its own TEMP and TMP in a fresh
folder under the data folder (only administrators write there, so nothing can be planted next to
the copy NSIS or Inno uninstallers run from Temp), PATH and the Windows variables from the known
folders, and no .NET profiler variables.

**Waiting.** The program's own uninstaller runs interactively, one program at a time, in a
cancellable job. Many uninstallers relaunch a copy from Temp and exit, so the end is the uninstall
key disappearing (or msiexec's exit code), then the uninstaller's processes finishing (two minutes
at most); a key still there after they are gone means it was cancelled or failed. Leftovers are
searched only when the key is really gone (`KeyGone`).

**Leftovers**, from a snapshot taken before launching: the program's own folders if they survived,
folders named exactly `<Publisher>\<Name>` or `<Name>` under Program Files, ProgramData and the
user's AppData, Start-menu shortcuts into those folders, and its `SOFTWARE\<Publisher>\<Name>`
keys. Matching is exact. Anything that contains or sits under a folder another program still
claims is dropped; claims come from every uninstall key (hidden ones included: install folder,
icon folder, every path in the uninstall and modify commands), Windows Installer's install
locations, services' image paths and service DLLs, scheduled tasks' commands, HKLM Run and RunOnce,
and COM servers, read again right before each move together with what is running. A bare publisher folder or key is never offered while that
publisher has another program; every path segment is checked against a denylist and for links; a
per-user program only looks in per-user places, and nothing in a per-user place is ever "almost
sure" (it may hold the person's own files). The uninstaller's or icon's folder is "almost sure"
only when it is inside the install folder or carries the program's name. Items on another drive
than the data folder are shown but not moved, and so is a machine registry tree a standard user
could write to.

**Quarantine.** Nothing is deleted: folders, files and shortcuts are renamed by handle into the
data folder's `quarantine` (same volume only, so a move never copies through links), each entry in
a folder only SYSTEM and Administrators can read. A folder moved out of a machine location whose
parent a standard user can write (ProgramData) leaves an empty admin-only folder in its place, so
nobody can recreate a path something privileged may still run; it is removed on restore if still
empty, and stays after Delete for good. Registry keys
are saved to a file through handles (with each key's owner and permissions), each key opened or
created one part at a time without following registry links and checked by its kernel name, and
then deleted by handle; a key that could only be partly deleted is recorded as partial
and never written back on its own. Restore creates each key part by part relative to its checked
parent, refuses links, and re-checks the tree; it never overwrites a file or folder that is back in
its place, creates missing parent folders one level at a time, and refuses per-user items for
another account. `quarantine.json` (temp file + `File.Replace`, under the journal lock; an
unreadable or untrusted one is set aside, never acted on) lists each item. Delete for good uses the
same delete-by-handle as Cleanup, with each entry's own folder as the root. While tests run, every
move is limited to the test data folder and the test registry key.

## Game mode

`src/Modules/GameMode.ps1`. Turning it on can switch to High performance (or Ultimate performance
when only that one is listed), stop the Windows Search service (`WSearch`, the only service it may
touch) and politely close the apps the user ticks (`Close-PcProcessWindows`, the Memory page's
rules). Nothing comes ticked except the plan, the part that is always put back.

It is temporary, so it never touches the undo journal. `gamemode.json` in the data folder records
the plan it replaced, the plan it set and the service it stopped, plus the PID and start time of
the PitCrew that did it. The file is written (temp file + `File.Replace`, under the journal lock)
**before** anything changes, then again with what really changed; when nothing changed it is
removed and game mode stays off. Reading it keeps only known plan GUIDs and services, and a file
that can't be read is discarded without acting on it.

Turning it off (the button, closing the window, the end of the Windows session, or the next start
after a crash, when the PitCrew that turned it on is gone) puts back only what is still as game
mode left it. Shutting down or signing out never raises the window's `Closing`, so the window hooks
`WM_ENDSESSION`; with Fast Startup a stopped service would otherwise outlive the shutdown. Only the
window whose PID and start time are in the file puts it back, read from the file each time. While
the file holds a plan, a tweak with a power plan action refuses to apply
(`Assert-PcGameModeKeepsPlan`, checked before its state, since the High performance tweak reads as
applied while game mode holds that plan): it would record game mode's plan as "before" or nothing
at all. Undoing one stays possible: it puts back the plan from before the tweak, which game mode
then leaves alone. At the end of the Windows session a part that fails to go back keeps the file,
so the next start finishes the job. A plan already made for performance (High,
Ultimate, or PitCrew's own Ultimate copy) is left as it is. Putting back restores: the old
plan if the plan in use is still the one it set and the old one still exists, and Search if it is
still stopped and not disabled since. A change the user made meanwhile stays. The file is removed
even when a part fails, so a later start never undoes something the user set since. Apps it closed
are not opened again. The power plan calls are the ones the tweaks use (faked in the tests); the
service calls refuse to run while the registry is redirected.

## New-version notice

PitCrew never goes online on its own, so the first time the window opens (once it is up and the
first page has loaded) it asks whether it may check for new versions. No is the default answer, and
the About page changes it later. The answer is kept in `HKCU\Software\PitCrew` as `UpdateCheck`
(`on` or `off`).

With `on`, at most once a calendar day, `Get-PcReleaseList` asks GitHub for the public list of
releases. The day is saved (`UpdateCheckedOn`) before the request goes out, so a failed one also
waits for the next day. The request goes to `api.github.com/repos/jothank/pitcrew/releases`, with
no sign-in and the user agent `PitCrew`. It runs in its own runspace, apart from `Start-PcJob`, so it never holds up a page or the closing of
the window; the dispatcher timer collects it. `/releases/latest` isn't used because it leaves out
prereleases, and every PitCrew release so far is one.

`Find-PcNewerRelease` only accepts a JSON list of releases; anything else (an empty page from a
proxy, an error object) is an error, never "up to date". It skips drafts and keeps tags that are
plain versions (`v1.2.3` or `v1.2.3-beta.4`, ASCII only), compares them in Semantic Versioning order
and returns the newest one above the running version. Someone on a release only hears about
releases; someone on a beta hears about betas too. That tag is saved as `UpdateLatest` (empty when
there is none), so the notice stays up between checks. The notice is a bar at the top of the
window, linking to the release page. `Select-PcNewerRelease` builds that link from
`$PcLinks.Repository` and the checked tag; no address from GitHub's answer is ever opened. Nothing
is downloaded or installed: updating is the same as installing (download the zip, run
`Install.bat` as administrator).

Failures (offline, a proxy, GitHub's limit of 60 anonymous requests an hour) are only logged. "Check
now" on the About page runs the same check whenever it is clicked and shows its result there.

## Launcher and release

`PitCrew.exe` exists so people who never opened PowerShell can start PitCrew with a double click.
It holds no PitCrew logic and no embedded script (tools that pack a script into an exe are often
flagged by antivirus). It:

1. checks that `PitCrew.ps1` and `src\` are next to it, and otherwise says to extract the zip
   first (double-clicking an exe inside a zip runs it alone from a temp folder);
2. relaunches itself through UAC with `--elevated`, so the prompt names PitCrew and shows its icon;
   if the answer is No (error 1223), it opens PitCrew read-only; any other failure is shown first;
3. starts `PitCrew.ps1 -NoElevate` with the full path of the 64-bit Windows PowerShell (through
   `Sysnative` if the launcher itself runs 32-bit), with no console window and System32 as the
   working folder. Only `-Language <tag>` and `-NoRestorePoint` are passed on;
4. waits up to 15 seconds: if PowerShell exits with code 1 (an error before PitCrew could show
   one, such as a Group Policy that blocks scripts), it says so. `PitCrew.ps1` exits with 2 when it
   already showed its own error. The compiler stamps the build time, so two builds of the same
   source never match byte for byte.

`PitCrew.ps1` itself hands over to the 64-bit PowerShell when it was started by a 32-bit one (a
32-bit program opening `PitCrew.bat`), since a 32-bit PowerShell writes machine settings into
`WOW6432Node`, where they do nothing.

`--dry-run` walks through the same steps but prints each program it would start instead of
starting it; with it, `--simulate-refusal` answers No to the UAC prompt and `--simulate-not-admin`
covers the prompt when the tests run as administrator. Where Smart App Control (or another App
Control policy) refuses to run the freshly compiled, unsigned exe, those tests are reported as
skipped; run them in Windows Sandbox. `PitCrew.bat` is the fallback for users in that situation:
Windows PowerShell scripts still run there.

`tools\Build-Release.ps1` runs the tests, compiles the launcher with the .NET Framework's own
`csc.exe` (icon, manifest and version from `$script:PcVersion`), and builds the zip with
`git archive` from the last commit; it refuses to run with uncommitted changes. `-Dev` builds
`PitCrew-<version>-dev.zip` from them instead, through a throwaway index, for testing only.
Everything sits in a `PitCrew\` folder inside the zip, so "Extract here" never drops `PitCrew.exe`
straight into Downloads, where a planted DLL or `PitCrew.exe.config` could be waiting. Every entry
is checked against a list of what may ship (no stray binaries, keys or archives, nothing twice),
and the SHA-256 is written next to the zip.

Official releases are built by `.github/workflows/build.yml` on a GitHub-hosted runner (0.1.0-beta
was still built locally; 0.1.1-beta to 0.1.4-beta were built there but are unsigned, since SignPath
had not approved the project yet). Signing needs that too, since
SignPath Foundation only signs what a CI built from the public source. For a version tag, the
workflow builds `PitCrew.exe` (`-ExeOnly`), sends only that file to SignPath, and builds the zip
around the copy that comes back (`-ExeFile <signed exe> -RequireSignature`). Signing touches no other
file, so the scripts stay readable and unchanged. Before zipping, the script checks that the exe has
a valid, timestamped signature, the product name PitCrew and this version. The signed zip ends up in
a draft release, to be checked and published by hand. Setup and the release steps are in
[SIGNING.md](SIGNING.md).

The window sets its own AppUserModelID before it is created, so the taskbar shows it as PitCrew
with its icon instead of grouping it with other PowerShell windows. Links in the window open only
`http`/`https` addresses; as administrator they go through `explorer.exe`, which hands them to the
desktop's shell, so the browser doesn't start as administrator too.

## Live monitor

`src/Modules/Monitor.ps1` reads, the window shows. The page calls `Start-PcMonitor` when it comes on
screen, `Get-PcMonitorSample` every 2 seconds from the window's timer (10-20 ms: native calls and one
PDH query kept open between samples), `ConvertTo-PcMonitorView` (pure) on the previous and current
samples, and `Stop-PcMonitor` when the page is left, the window is minimized or closed. Nothing is
read while the page isn't on screen. Per-core times come from `NtQuerySystemInformation` (one call
per processor group), processes from the same call (no handles opened), network from `GetIfTable2`
(hardware adapters that are up), graphics cards from DXGI and the PDH counters "GPU Engine" and "GPU
Adapter Memory", disks from "PhysicalDisk" raw counters; counters are added by their English names,
which work on every Windows language. A part that can't be read is `$null` and logged once.

The GPU temperature comes only from an NVIDIA card, through `nvidia-smi.exe`, and only when the exe is
in System32 or `Program Files\NVIDIA Corporation\NVSMI` (known folders, no reparse point), validly
signed, and signed by NVIDIA (exact `O=NVIDIA Corporation`): either the signer Windows reports, or,
when that is the driver catalog, the exe's own embedded signature verified by itself. The verdict is
kept per path, size and write time; nvidia-smi runs hidden with fixed arguments on a pool thread, at
most every 10 seconds, killed after 3, and its answer is read on a later tick.

## Disk space: map, duplicates, comparison

The map (`ConvertTo-PcTreemap`, pure) is a squarified treemap of the folder on screen: leaves only,
so blocks never overlap and each one's area is its share of the bytes; small pieces of a folder merge
into one "other" block, at most 300 blocks. A click on a block pushes the chain of folders down to it
onto the trail, as a row click does.

Duplicates (`Find-PcDuplicateFiles`, C#, read only) look in the folder on screen at files of 1 MB or
more: same size, then a hash of the first and last 64 KB, then SHA-256 of the whole file only where
the partial hashes match. Junctions and symlinks are not followed; OneDrive files kept only online
(offline or recall attributes) are counted apart and never opened, since reading them would download
them; two names of one file (hard links, by volume and file id) are not copies. Files are opened with
full sharing and checked again (id, size, attributes) before reading. Cancel is honored between files
and inside a long hash. The page only offers "Show", which selects a copy in Explorer.

Comparison: after a reading the person clicked, the job reads the snapshot saved last time for that
root, saves the new one (top two levels, at most 5,000 folders, administrator only and only in a
trusted data folder, never a cancelled reading; the one before is kept as `.previous`) and compares
the two folder by folder. Opening the page writes nothing.

## Windows Update on Update programs

The search (on the Search click only) also asks Windows Update through the Windows Update Agent,
with the PC's own server selection (Windows Update or the organization's WSUS), for software updates
that aren't installed, hidden or optional previews (`BrowseOnly=0` in the criteria and checked again).
Feature upgrades (the Upgrades category), drivers (their own page) and updates that may ask a question
while installing are left out; nothing is searched while updates are paused in Settings. The cards
list with winget's and are filtered by source (`Data.Kind`). Installing searches again (COM objects
can't cross runspaces) and installs only the ticked UpdateIDs that still pass the same filter; a
batch Windows refuses (busy, a restart pending) is reported per update instead of failing the job,
an update that needs exclusive handling goes in a batch of its own, and if a winget installer started
a restart, Windows updates wait. A restore point is attempted right before installing, only when
something is about to be installed. The confirmation says license terms are accepted and that it can
take long with PitCrew busy. Store apps are left to the Store: a button opens
`ms-windows-store://downloadsandupdates` through `explorer.exe` (not when PitCrew runs under another
account), so no Store terms are accepted on anyone's behalf.

## Weekly cleanup

The one thing PitCrew does without a click at the time, so it is narrow and off until the person
turns it on (a box on the Cleanup page, with its own confirmation). It deletes temp files older
than a day through the same `Invoke-PcCleanup` as the page, and nothing else.

**Never elevated as the person.** A process elevated as the signed-in account takes its
environment, HKCU and known folders from that account, and any program of the account can change
those without administrator rights: the module folder PowerShell loads from (Documents comes first
in `PSModulePath`), the `TEMP` folder `Add-Type` compiles into, a `COR_PROFILER` DLL the CLR loads.
A weekly task like that would be a silent way to administrator. So `src/Modules/Schedule.ps1`
registers two kinds of task in Task Scheduler's `\PitCrew` folder, every Sunday at noon or at the
next start when the PC was off (`StartWhenAvailable`), one run at a time, at most 30 minutes:

| Task | Runs as | Cleans |
|---|---|---|
| `Weekly cleanup (Windows)` | SYSTEM (`S-1-5-18`, service-account logon, highest), whose environment and profile only administrators can change | Windows' Temp folder |
| `Weekly cleanup (<SID>)`, one per account that turned it on | that account, interactive token (only while signed in, no password stored), **limited** | its own Temp folder, which it can empty itself anyway |

Both run Windows PowerShell from System32, started in System32, with the same fixed arguments:
`PitCrew.ps1 -ScheduledCleanup`. The run decides what to clean from the account it runs as
(`Get-PcScheduledRunPart`): SYSTEM cleans Windows' Temp, a person without administrator rights
their own, and a person with administrator rights (what the first version's single task did) is
refused. It exits 0 when it cleaned, 1 when a folder failed and 3 when it skipped; Task Scheduler
keeps that as the last result, which the card shows (`LastOutcome`, with the current blocker as the
likely reason for a skip).

**Code and data.** It can be turned on only from the installed copy (`Program Files\PitCrew`, from
the known folder), only when that folder, `PitCrew.ps1` and every folder and script under `src`
pass `Test-PcPathTrusted` with no links (`Get-PcScheduleCodeBlocker`), the data folder is trusted,
PitCrew runs as administrator, and the account it runs as is confirmed to be the one signed in to
the desktop (not being able to tell refuses too). `-ScheduledCleanup` makes the code check before
it loads anything else of PitCrew: it resets `PSModulePath`, reads `src\Core\Context.ps1` (where
the check lives), checks, and only then loads the rest. `PitCrew.ps1` and `Context.ps1` themselves
run before the check, so they are only as safe as the program folder's permissions, which the check
then confirms for everything else; Program Files lets only administrators change them. As SYSTEM
the run also checks the data folder again before deleting anything.

**Task Scheduler's folder and permissions.** Any signed-in account may create folders at the top
of Task Scheduler (its descriptor gives Authenticated Users write, inherited by what is made
inside), so one may make `\PitCrew` first, own it, and leave itself a right that a task put there
would inherit. Before registering, `Use-PcScheduleFolder` reads the folder's owner and permissions:
if it isn't owned by Administrators or SYSTEM, or gives anyone else a right to change it, its weekly
cleanup tasks are deleted and the folder, once empty, is deleted and made again with
`O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FR;;;AU)`; a folder holding anything else is
refused. So is one this window may not open or read at all (`E_ACCESSDENIED`: the account that made
it can shut administrators out): the card shows the same `taskFolder` reason instead of an error,
telling an administrator to delete the folder in Task Scheduler and turn the weekly cleanup on
again. PitCrew never deletes such a folder itself, since it can't see what is in it. Each task is created (never updated) through COM `RegisterTaskDefinition` with its own
protected descriptor: `O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FR;;;AU)` for SYSTEM's, the same plus read
and run (`0x1200a9`) for the account on its own task. Everything is then read back and compared
(`Test-PcScheduleTaskOurs`): one program, path, arguments, account (as a SID: Task Scheduler gives
names back in the language of Windows), logon, run level, owner, and no allow entry giving anyone
else more than that. A task that doesn't come back that way is deleted, with every task of the same
call, and turning it on fails. The card uses the same comparison: `On` only when this account's
two tasks are there, PitCrew's own and enabled; `Ours` false when a weekly cleanup task there isn't
exactly PitCrew's.

Turning it off removes every weekly cleanup task (Windows', every account's, the first version's)
and then the folder if nothing else is in it. Uninstalling does the same through the same function,
before anything else is removed: if that fails it stops there, PitCrew stays installed, and the
message says to delete the tasks in Task Scheduler's PitCrew folder by hand, rather than leave
them behind pointing at a program folder that is gone. A `\PitCrew` folder administrators can't open
doesn't stop it: PitCrew never registers into a folder it can't read, so nothing of its own can be
there, and otherwise any user could block the removal by creating one first. Only
`Register-PcScheduleTasks` and `Unregister-PcScheduleTasks` change
Task Scheduler, and both refuse under the test registry redirect. The logic they run takes the Task
Scheduler object as a parameter, so the tests run it against one kept in memory; the rules are
checked over a fake installed folder in the test data.

What remains: `PitCrew.ps1` and `Context.ps1` run before the check, as said above. Inside the
SYSTEM task, `Add-Type` compiles in SYSTEM's temp folder (its profile's, `C:\Windows\Temp` or
`C:\Windows\SystemTemp`, depending on Windows); other accounts can't change SYSTEM's files in any of
them, and in `C:\Windows\Temp`, by default, they can create files but not list the folder to learn
the random names. The window itself still runs elevated as the person after a UAC prompt, with that
account's environment (`TEMP`, `COR_PROFILER`), as any program elevated through UAC does; the
`PSModulePath` reset covers the module folder only.

## Installer

`Install.bat` runs `src\Setup.ps1 -Install` with the 64-bit Windows PowerShell (through `Sysnative`
when a 32-bit program opened it, or it would install into Program Files (x86)). Setup.ps1:

1. asks first (showing the installed version when it replaces one), then starts itself again
   through UAC with `-Confirmed`. Program Files is used because PitCrew runs as administrator: its
   scripts, in a folder any program can write to, could be changed to run something else elevated;
2. refuses while a PitCrew window is open: the window holds the mutex `Global\PitCrew.Window`
   (`$script:PcWindowMutexName`), and replacing the files under it would leave it loading a mix of
   versions into its background jobs. It also refuses while another setup holds
   `Global\PitCrew.Setup`, since each one clears the other's work folders. It works from System32,
   whatever folder it was started in, so it never holds the program folder itself;
3. checks the zip folder is complete (every item but `PitCrew.exe`, plus key files), then copies
   the program files (not `tests\`, `tools\` or `Install.bat`) byte by byte into
   `<Program Files>\PitCrew.new`, so the zip's "downloaded from the internet" mark doesn't come
   along. A junction or symlink met on the way stops the copy (OneDrive's synced files are reparse
   points too, but not links, so they are copied). A failed copy changes nothing;
4. renames the old copy to `PitCrew.old` and the new one into place. A folder can't be renamed
   while anything holds a file in it, so a copy in use stops the update with nothing changed; if
   the second rename fails, the old copy is put back;
5. puts a `PitCrew.lnk` on the public desktop and in the all-users Start menu. It opens
   `PitCrew.bat` minimized, from System32 (a process started in the program folder would hold it),
   so there is no unsigned exe for Smart App Control to block, and the installed files carry no
   download mark. (With Smart App Control on, a `.bat` that still has the mark is blocked when File
   Explorer opens it with a double click; started with Run as administrator it is not, which is
   why the README says to start `Install.bat` that way.) It carries the window's
   AppUserModelID (`$script:PcAppId`), so the taskbar can treat the shortcut and the window as one
   app;
6. registers `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\PitCrew`, whose command runs
   the installed `src\Setup.ps1 -Uninstall`.

Removal also refuses while a window is open. It first renames the program folder to `PitCrew.old`:
if something holds a file in it, that fails and nothing has changed. Then it deletes the shortcuts
that open this copy, the renamed folder (a link inside it is removed as a link, never followed) and
the Settings entry. A leftover `PitCrew.old` is taken by the next install or removal.
`%ProgramData%\PitCrew`, with the undo journal and logs, stays. Setup.ps1 loads only `Context.ps1`
and `I18n.ps1` and doesn't log: as administrator, logs go to that data folder, which only PitCrew
itself sets up. When the UAC prompt is answered No, it says nothing was changed; a failure of the
elevated copy before it can show anything (exit code other than 0 or 2 within 15 seconds) is
reported by the first one.

Tests pass `-InstallDir`, `-DesktopDir` and `-StartMenuDir` (inside the temp folder) and
`-UninstallKey` (under `HKCU:\Software\PitCrewTest\`) together, and `-WindowMutex` to stand in for
an open window; anything else and nothing runs. On a GitHub-hosted runner, which is administrator
without UAC, `tests\Setup-Tests.ps1` also installs with `Install.bat` and removes with the saved
command, for real. Once `PitCrew.exe` is signed, the shortcuts could open it instead of
`PitCrew.bat`, so the UAC prompt would name PitCrew rather than Windows PowerShell.

## Encoding

Windows PowerShell 5.1 reads `.ps1` files without a BOM as ANSI, so every `.ps1` is saved as
UTF-8 **with** BOM (a test enforces it). JSON files are UTF-8 without BOM and are always read with
`-Encoding UTF8`.
