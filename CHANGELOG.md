# Changelog

## Unreleased

- **New look:** glass-style panels on a deep blue ground in the dark theme (and a cleaner light
  theme), a floating sidebar with an icon on every page and the pages grouped (Start, Optimize,
  System, PitCrew), rounded cards with a colored stripe when something needs a look, and pages that
  slide in (off when Windows animations are off). The dashboard puts the PC's name on top with
  three numbers beside it, a "Right now" card with processor, memory, drive and battery measured
  every two seconds, the automatic analysis and shortcuts to the new pages. The About page fills
  the window, in two columns when it is wide, and lists every page.
- **Appearance:** the gear at the top changes the interface size (90 to 125%, dialogs included) and
  the accent color (red, blue, green, purple, orange or pink); both are remembered.
- **Weekly cleanup (optional):** a box on the Cleanup page has Windows delete temp files older than
  a day every Sunday at noon (or at the next start), nothing else. Off until you turn it on, and only
  the installed copy can schedule it. Windows' Temp is cleaned by a task under Windows' own SYSTEM
  account and your Temp by a task in your account without administrator rights, so nothing runs
  elevated in an environment a normal program could change. Each task is read back and checked after
  it is created; turning it off or uninstalling removes them.
- **Live monitor:** a new page with the processor (each core too), memory, graphics card (each
  engine, video memory, and the temperature on NVIDIA cards through a signed nvidia-smi), network,
  disks and the busiest programs, read every 2 seconds only while the page is on screen and the
  window isn't minimized. It only reads.
- **Install apps:** a new page with 57 well-known apps in 8 categories (each winget id checked
  against the official winget repository) and 5 kits that tick a ready-made set. Nothing comes
  ticked; the ticked apps are installed one by one with winget, can be cancelled between apps, and
  each result is explained. "Check installed" asks winget only on a click.
- **Startup page:** also lists the scheduled tasks that start a program at sign-in or boot (outside
  Windows' own `\Microsoft\` folder), which can be turned off and on like the other entries; and,
  read only, the automatic services that don't come from Microsoft and this account's browser
  extensions in Chrome, Edge, Brave and Firefox. A filter shows one kind at a time.
- **Maintenance:** two more repairs. "Reset the network settings" puts Winsock and TCP/IP back to
  Windows' defaults and clears the DNS cache (a restart finishes it). "Reset Windows Update" stops its
  services for a moment, renames the download folder (never deletes it) and starts them again;
  catroot2 is renamed too only when no running service, such as AppLocker or Smart App Control,
  needs the cryptographic service, which PitCrew never stops.
- **Quick search (Ctrl+K):** finds a page or a setting by name, accents and case aside, and opens
  it (a setting opens its page with the list narrowed to it). It only opens pages: nothing is
  applied from it.
- **Taskbar progress:** PitCrew's taskbar button shows that a job is running, its percentage when
  the job knows it, and turns red when it fails.
- **Game mode:** for a gaming session, switches to the High performance power plan, can pause
  search indexing and close the apps you tick. One click, or closing PitCrew, puts the plan and the
  indexing back; only what is still as game mode left it is put back, so a change you made in the
  meantime stays. What it changed is written before anything changes, so a crash or a restart is
  put back the next time PitCrew opens. It never uses the undo journal, and closed apps are not
  opened again.
- **Remove programs:** a new page with the installed programs (not the built-in Store apps, which
  stay on Built-in apps). Each ticked program is removed by its own uninstaller, one at a time,
  and PitCrew waits until it is really gone. What it left behind (its folder, folders with its
  exact name in Program Files, ProgramData and AppData, broken shortcuts, its registry keys) is
  listed with the reason and how sure it is, never anything another installed program uses, and
  goes to the quarantine instead of being deleted. A program installed for one account only, or
  whose uninstaller sits in a folder a standard user can change, is never run as administrator:
  it is removed in Settings > Apps. Nothing comes ticked.
- **Quarantine:** what was moved there can be restored to where it was (never over something new
  in its place) or deleted for good, with a confirmation.
- **Disk space, more:** a map of the folder shown, in blocks sized by space (a click opens that
  folder); duplicate files of 1 MB or more in the folder shown, compared by content, read only, with
  "Show" selecting a copy in Explorer (hard links and OneDrive files kept online are never counted or
  opened); and, as administrator, what grew or shrank since the previous reading of the same drive.
- **Disk space:** a new page that reads a drive and shows what fills it, folder by folder (click a
  folder to go in, Up to go back), by kind of file, and its largest files, each with "Open" in
  Explorer. Read only: it deletes nothing. It never follows junctions, symlinks or mount points,
  counts OneDrive files kept only in the cloud apart (they take no space), says how many folders it
  couldn't open, and can be cancelled. A full drive takes a minute or two.
- **Health:** a new page with how the PC has been doing over the last weeks, from what Windows
  already records: battery wear (capacity today against new, cycles, and its history when run as
  administrator), each drive's health, SSD wear, temperature and errors (counters as
  administrator), Windows' own stability index for 30 days as a chart with the days of a Windows
  failure marked, the problems of those 30 days (apps that stopped, Windows failures, updates that
  failed) and startup times (as administrator). No score; nothing is recorded by PitCrew.
- **Update programs, Windows Update and Store:** the search also asks Windows Update (following the
  PC's own update source, as Settings does) for its software updates, listed with the programs and
  filtered by source; drivers, new Windows versions and optional previews stay out. Installing them
  has its own confirmation and tries a restore point first. Store apps are left to the Store: a
  button opens its update page, so no Store terms are accepted on anyone's behalf.
- **Update programs:** a new page that asks winget, Microsoft's package manager, which installed
  programs have a newer version, and updates the ones you tick in one go, winget itself last.
  PitCrew downloads nothing: winget fetches each installer from the publisher and checks the file.
  Searching goes online, so it only happens when you click; nothing comes ticked. Each program's
  result is explained (updated, restart to finish, close the program first, blocked by policy...).
- **Security & privacy:** a new page with facts read from Windows: antivirus (and Microsoft
  Defender's own state), firewall per network, Secure Boot, TPM, BitLocker, UAC, memory integrity,
  Smart App Control, days since the last Windows update, which apps used the camera, microphone and
  location and when, and which programs wait for network connections. No score, nothing changed.

## 0.1.4-beta (2026-11-06)

- **Automatic analysis:** a new page, also opened from the dashboard. Pick one or more profiles
  (Essentials, Gaming, More privacy) and PitCrew checks the tweak, cleanup, built-in apps and
  startup pages: tweaks from those profiles that aren't in place yet, cleanup with something to
  free, installed built-in apps marked safe to remove, and what starts with Windows. Each card says
  how it comes back (Undo in History, reinstall with internet, turn back on, or not at all for
  cleanup). Only safe tweaks and cleanup other than the Recycle Bin come ticked; apps and startup
  programs are listed for you to decide. Applying asks you to confirm that the analysis is
  automatic and the choice is yours, offers a restore point, and then runs everything ticked in one
  go. Nothing is analyzed or changed until you click.
- **Dashboard:** a memory card with what is in use and a button to the Memory page, and a button
  to the automatic analysis. Still no "RAM cleaner" (see docs/NOT-INCLUDED.md).
- Each preset now has a short description in every language.

## 0.1.3-beta (2026-11-05)

- **Dashboard, the new first page:** a summary of the PC (Windows version, computer, processor,
  memory, graphics card, free space, drives and their health, last full start); what PitCrew
  changed and is still in place, plus how many startup apps are off and built-in apps are gone;
  each change before and now, read on the spot, so a change made later by someone else shows up;
  and totals from this version on: space freed by cleanup, apps removed, drivers installed and
  tweaks applied. Only facts: no score and no promise about speed. Opening it changes nothing.
- **Device power page:** every device Windows may turn off to save power (Wi-Fi and network
  adapters, Bluetooth, keyboard, mouse, USB hubs and controllers), in one list with friendly names
  (the keyboard's two entries are one card, a hub shows what is plugged into it). "Keep always on"
  and "Let Windows turn off" change the same box as Device Manager's Power Management tab, and
  every change can be undone here or in History. On a laptop the page says it costs battery.
- **Fix:** the Drivers page named the motherboard maker "Gigabyte Co.,."; it now says "Gigabyte".

## 0.1.2-beta (2026-11-05)

- **New-version notice:** the first time it opens, PitCrew asks whether it may check for new
  versions (the answer is No unless you click Yes). With yes, it reads the public list of releases
  on GitHub when it opens, at most once a day, and a bar at the top of the window links to the new
  release's page. Nothing about you or the PC is sent, and nothing is downloaded or installed. The
  About page has the switch and a "Check now" button. Versions up to 0.1.1-beta don't have this, so
  update those by hand once.
- **README:** the 7-minute video tour on YouTube (in Portuguese), and how to update.

## 0.1.1-beta (2026-11-04)

- **Installer:** `Install.bat` installs PitCrew into Program Files, with a shortcut on the desktop
  and in the Start menu, and lists it in Settings > Apps, where it can be removed (the undo journal
  stays). Run it as administrator (right-click): with Smart App Control on, Windows blocks a
  downloaded script opened with a double click, but not this way, and the installed copy opens
  normally from its shortcut. It won't update or remove PitCrew while it is open.
- **Builds on GitHub Actions:** every push and pull request is tested and built on a GitHub-hosted
  Windows runner.
- **Code signing, prepared (once SignPath Foundation approves the project):** for a version tag,
  `PitCrew.exe` is signed, checked and put in a draft release. Only the exe is signed; the scripts
  stay as they are. See the code signing policy in the README and [docs/SIGNING.md](docs/SIGNING.md).
  This version's `PitCrew.exe` is not signed yet.
- **About page:** no longer calls this the first public version.

## 0.1.0-beta (2026-11-04)

First public version.

- **Settings:** 68 in three areas (performance, privacy, Explorer and taskbar), each with its
  source and evidence level. Every one can be undone, and Undo leaves alone anything changed by
  someone else since.
- **Restore points:** offered before applying (ticked by default); a page to see them, create one
  and open System Restore.
- **Other pages:** startup apps (the same switch Task Manager uses), cleanup, maintenance
  (SFC/DISM, disk health, driver backup), 30 built-in apps to remove or reinstall, drivers from
  Windows Update, and a history of everything PitCrew changed.
- **Presets and profiles:** "Essentials", "Gaming" and "More privacy" only tick boxes; profiles
  can be exported and imported.
- **Languages:** English, Portuguese (Brazil), Spanish, French, German, Russian, Turkish and
  Simplified Chinese.
- **Memory page:** RAM in use and the programs using the most, a polite way to close them, and
  Windows' own memory test. No "RAM cleaner" (it makes things slower).
- **More maintenance:** optimize drives (TRIM/defragmentation), read-only disk check, DNS cache.
- **Easier lists:** filter by state (applied, not applied, installed, on/off, ticked), tick all
  shown, untick all, and a count of what is ticked.
- **Light and dark themes** following Windows, PitCrew's own dialogs instead of Windows message
  boxes, and the window no longer turns white while a job runs.
- **Language and theme remembered** when picked in the window.
- **Download:** `PitCrew.exe` launcher (asks for administrator, opens read-only if refused) and a
  release zip built from git; new icon; About page with the project's goal and its author.
- **Donations by Pix** on the About page and in the README: QR code, key and "copia e cola",
  generated by the project itself (no QR library downloaded).
- **Safety:** two independent security reviews before release; their fixes are covered by tests.
