<img src="assets/pitcrew.png" alt="PitCrew icon" width="96">

# PitCrew

**Tune-up for Windows 10 and 11. Every change can be undone.**

[Português](README.pt-BR.md)

> **Beta (0.1.2).** PitCrew is still a beta. Keep the restore point box ticked when
> applying, and report anything odd in [Issues](https://github.com/jothank/pitcrew/issues).

PitCrew is a free, open-source maintenance tool for Windows: privacy and performance settings,
disk cleanup, removal of preinstalled apps and driver updates from Windows Update, in one window.

![PitCrew](docs/screenshot.png)

**Video tour** (7 minutes, in Portuguese): what PitCrew does and how to use it. Click to watch on YouTube.

<a href="https://www.youtube.com/watch?v=-7_mUV2bkMo"><img src="https://img.youtube.com/vi/-7_mUV2bkMo/maxresdefault.jpg" alt="Video: Deixe o Windows mais rápido e privado SEM RISCO: conheça o PitCrew" width="560"></a>

## Principles

- **Only real effects.** Each setting has a documented effect and links to its source, usually
  Microsoft Learn. Popular "tweaks" with no measurable benefit, or that weaken security, are left
  out on purpose: see [docs/NOT-INCLUDED.md](docs/NOT-INCLUDED.md).
- **Everything can be undone.** Before changing a setting, PitCrew records exactly what was there
  (including "this value didn't exist"). Undo puts it back, and leaves alone anything you changed
  yourself afterwards. Before applying, PitCrew offers to create a restore point (ticked by default).
- **Nothing is preselected.** You see the current state of each item and choose what to change.
  The automatic analysis only ticks its recommendations after you pick a profile and ask for it,
  and you review them before anything runs.
- **Plain language.** Each item says what it does and what you lose.
- **No telemetry, no ads, no downloads of unknown code.**

## What it does

| Area | What it does |
|---|---|
| Dashboard | The first page: the PC at a glance (Windows, processor, memory, drives, last full start), memory in use, what PitCrew changed and is still in place, each change before and now, and totals from then on (space freed, apps removed, drivers installed, tweaks applied). Facts only: no score |
| Live monitor | Processor (each core too), memory, graphics card (each engine, video memory and, on NVIDIA, temperature), network and disks right now, and the programs using the processor most. Read every 2 seconds only while the page is open; it changes nothing |
| Automatic analysis | Pick a profile (Essentials, Gaming, More privacy) and PitCrew lists what it would tweak, clean, remove and take out of startup, each with how it comes back. Only safe tweaks (they can be undone) and cleanup (it can't) come ticked; you untick what you don't want, confirm that the choice is yours, and apply it all in one go |
| Quick search | Ctrl+K (or the box at the top) finds any page or setting by name, accents and case aside, and opens it. It only opens pages: nothing is applied from it |
| Install apps | 57 well-known apps in 8 categories and 5 ready-made kits (essentials, gaming, work, development, creative); a kit only ticks its apps. PitCrew installs the ticked ones one by one with winget, from each publisher's official source. Opening the page doesn't go online |
| Appearance | Light, dark or follow Windows; interface size from 90 to 125%; six accent colors |
| Performance | Power plans (desktops), hibernation and Fast Startup, game recording, mouse acceleration, windowed games, GPU scheduling, background apps and more |
| Privacy | Diagnostic data, telemetry service and tasks, ads and suggestions, Copilot, Recall, Widgets, location, Edge/Firefox/Brave data collection and more |
| Explorer & taskbar | File extensions, classic context menu, taskbar alignment and buttons, End Task, dark mode and more |
| Startup apps | Turn programs that open with Windows on or off, the same way Task Manager does, and the scheduled tasks that start a program at sign-in or boot (which Task Manager doesn't list). Automatic services from other companies and browser extensions (Chrome, Edge, Brave, Firefox) are listed too, read only |
| Presets and profiles | "Essentials", "Gaming" and "More privacy" only tick boxes for you to review; export what's applied on one PC and import it on another |
| Cleanup | Temp files, Windows Update downloads, Delivery Optimization cache, error reports, crash dumps, Recycle Bin, with sizes shown first. Optional weekly cleanup of temp files older than a day, off until you turn it on (installed copy only) |
| Disk space | What fills each drive, folder by folder (click to go in) and as a map of blocks sized by space, by kind of file and its largest files, duplicate files of 1 MB or more (read only, "Show" in Explorer), and what grew since the last reading (as administrator), with "Open" in Explorer. Read only: deletes nothing; never follows junctions, counts OneDrive cloud-only files apart, and can be cancelled |
| Memory | How much RAM is in use and which programs use the most, with a polite way to close them (like clicking X); schedules Windows' own memory test. No "RAM cleaner": see why in [docs/NOT-INCLUDED.md](docs/NOT-INCLUDED.md) |
| Game mode | For a gaming session: High performance power plan, search indexing paused and the apps you tick closed. One click, or closing PitCrew, puts the plan and the indexing back; if PitCrew closes halfway, the next start puts them back. Not in History, and closed apps are not reopened |
| Maintenance | Repair system files (DISM + SFC), remove old update files, optimize drives (TRIM on SSDs, defragmentation on hard disks), check drives for errors (read-only), disk health report, clear the DNS cache, back up all drivers, reset the network settings (Winsock and TCP/IP) and reset Windows Update (its download folder is renamed, never deleted) |
| Built-in apps | Remove or reinstall 30 preinstalled apps, each labelled "safe" or "read before removing" |
| Remove programs | Installed programs removed by their own uninstaller, one at a time; what they leave behind (folders, shortcuts, registry keys) goes to the quarantine, where it can be restored or deleted for good. Programs installed for one account only, or with an uninstaller in a folder anyone can change, are sent to Settings > Apps instead of being run as administrator |
| Update programs | Installed programs with a newer version in winget (Microsoft's package manager) and the software updates Windows Update offers this PC (no drivers, new Windows versions or optional previews), updated in one go when you tick them; a button opens the Microsoft Store's own update page. PitCrew downloads nothing itself: winget fetches each installer from the address in its catalog and checks the file. Searching goes online only when you click. Updates can't be undone from PitCrew |
| Drivers | Windows Update drivers, with a check that each one is really newer, a backup of the ones replaced, and a link to your motherboard maker |
| Device power | Every device Windows may turn off to save power (Wi-Fi, network, Bluetooth, keyboard, mouse, USB), in one list: keep the ones that drop out always on, with Undo. The same box as Device Manager's Power Management tab |
| Security & privacy | Antivirus, firewall, Secure Boot, TPM, BitLocker, UAC, memory integrity and Smart App Control on or off; days since the last Windows update; which apps used the camera, microphone and location, and when; which programs wait for network connections. Facts only, read from Windows: no score, nothing changed |
| Health | How the battery (wear: capacity today against new, charge cycles), the drives (health, SSD wear, temperature, errors), Windows stability and startup time have been doing over the last weeks, in charts, from what Windows already records. Facts only: no score, nothing changed |
| Restore points | See existing points, create one now, open System Restore; before applying, PitCrew offers to create one (checked by default) |
| History | Everything PitCrew changed, with Undo |

Every setting with its source is listed in [docs/CATALOG.md](docs/CATALOG.md) (generated from the
code); what comes next is in [docs/TWEAKS.md](docs/TWEAKS.md).

## Download and run

1. Download the latest `PitCrew-<version>.zip` from [Releases](https://github.com/jothank/pitcrew/releases).
2. Right-click the zip, choose **Extract All...** and then **Extract**.
3. In the folder that opens, open the **PitCrew** folder. Then either:
   - **Install it:** right-click **`Install.bat`** and choose **Run as administrator**. PitCrew
     goes into `C:\Program Files\PitCrew`,
     with a shortcut on the desktop and in the Start menu, and can be removed in Settings > Apps
     like any other program.
   - **Or run it without installing:** double-click **`PitCrew.exe`**. Nothing is installed:
     PitCrew runs from that folder.
4. Windows asks for administrator rights. Answer **Yes** to make changes, or **No** to only look
   around (read-only). Opened from the shortcut, the prompt names Windows PowerShell, which is what
   runs PitCrew's scripts.

To update, do the same with the new zip: `Install.bat` replaces the installed copy and keeps your
undo history. PitCrew can tell you when a new version is out: it asks the first time it opens.

**"Windows protected your PC"?** PitCrew isn't digitally signed yet, so SmartScreen warns about it
like any new program from an unknown publisher. Click **More info**, then **Run anyway**. You can
check the download first: the zip's SHA-256 is published next to it, and `PitCrew.exe` is only a
small launcher whose source is in [`tools/launcher/PitCrew.cs`](tools/launcher/PitCrew.cs).

**Blocked by Smart App Control or your antivirus?** Smart App Control (Windows 11) blocks programs
that aren't signed, with no "run anyway", and also scripts downloaded from the internet when you
double-click them. Right-click **`Install.bat`** and choose **Run as administrator**: it installs
PitCrew, and from then on PitCrew opens normally from its shortcut. Don't turn Smart App Control off
for PitCrew: on many Windows versions it only comes back with a reinstall. A signed release is on the way: see the
[code signing policy](#code-signing-policy).

From PowerShell:

```powershell
.\PitCrew.ps1 -List                              # state of every setting, changes nothing
.\PitCrew.ps1 -Apply privacy.advertising-id      # as administrator
.\PitCrew.ps1 -Undo privacy.advertising-id
```

Logs and the undo journal are kept in `%ProgramData%\PitCrew`.

## Removing PitCrew

First open **History** and undo whatever you want back the way it was: PitCrew can only undo its
changes while its undo journal exists. Then:

- if you installed it, remove **PitCrew** in Settings > Apps > Installed apps (Apps & features on
  Windows 10);
- otherwise, delete the PitCrew folder.

The journal and logs stay in `C:\ProgramData\PitCrew`; delete that folder last, if you want.

## Languages

English, Português (Brasil), Español, Français, Deutsch, Русский, Türkçe and 简体中文. The interface
follows the Windows language (an Argentine Windows gets Spanish, a Portuguese one gets Portuguese)
and falls back to English. A language picked in the window is remembered. The light and dark themes
follow Windows too, or can be picked in the window. Lists can be filtered by state (applied, not
applied, installed...) and every shown item ticked in one click.

Translations other than English and Portuguese were machine-generated. Corrections from native
speakers are very welcome: each language is one file in [`locales/`](locales), and setting texts
live next to each setting in [`tweaks/`](tweaks).

## Testing and building

```powershell
powershell -File tests\Run-Tests.ps1         # no dependencies; touches only a throwaway registry key
powershell -File tools\Start-Sandbox.ps1      # try Apply/Undo for real inside Windows Sandbox
powershell -File tools\Build-Release.ps1      # tests, then dist\PitCrew-<version>.zip from the last commit
powershell -STA -File tools\Build-Icon.ps1    # redraws assets\pitcrew.ico and .png from code
```

The release needs nothing beyond Windows: `PitCrew.exe` is compiled with the C# compiler that
comes with the .NET Framework, and the zip is made by `git archive` from a commit (`-Dev` builds a
test zip from uncommitted changes).

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for how the engine works and how to add a setting.
Changes per version are in [CHANGELOG.md](CHANGELOG.md); to report a security problem, see
[SECURITY.md](SECURITY.md).

## Support the project

PitCrew is free and always will be. If it helped you, you can support it with any amount via Pix
(Brazil's instant payments): scan the code with your bank app, or use the key below. The same
code is on the About page.

<img src="assets/pix-qr.png" alt="Pix QR code" width="180">

Pix key: `7405c643-a1be-43dc-97f3-ee468160668a`

## Code signing policy

Free code signing provided by [SignPath.io](https://about.signpath.io), certificate by
[SignPath Foundation](https://signpath.org). *Not approved yet: until SignPath Foundation approves
the project, `PitCrew.exe` is unsigned.*

- **What gets signed:** only `PitCrew.exe`, and only when it was built from this repository by
  [GitHub Actions](.github/workflows/build.yml) for a version tag. Every signing request is approved
  by hand. Details are in [docs/SIGNING.md](docs/SIGNING.md).
- **Team:**
  - Committers and reviewers: [Jonathan Costa](https://github.com/jothank).
  - Approvers: [Jonathan Costa](https://github.com/jothank).
- **Privacy:** This program will not transfer any information to other networked systems unless
  specifically requested by the user or the person installing or operating it. PitCrew goes online
  only when you ask it to: searching Windows Update for drivers, reinstalling a built-in app from the
  Microsoft Store, opening a link in your browser, or checking for a new version. The first time it
  opens, PitCrew asks whether it may check (the answer can be changed on the About page). With yes,
  it reads the public list of releases on GitHub when it opens, at most once a day, and sends
  nothing about you or the PC (GitHub sees an ordinary request, like a visit to a web page).

## Author

Made by **Jonathan Costa**, data engineer:
[GitHub](https://github.com/jothank) · [LinkedIn](https://www.linkedin.com/in/jothank/).
PitCrew started as a small script to update my PC's drivers and grew from there.

## License and credits

MIT © 2026 Jonathan Costa. Before writing PitCrew we studied other open-source tools for ideas;
what we took from each and why is in [docs/RESEARCH.md](docs/RESEARCH.md). No code was copied from
GPL projects.
