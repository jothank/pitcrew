# Changelog

## Unreleased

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
