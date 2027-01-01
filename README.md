<div align="center">

# SD Redirect

Move an Android app's `Android/data` and `Android/obb` folders to your SD card, without the app even noticing.

[![Release](https://img.shields.io/github/v/release/FadedAtlas/sd-redirect?style=for-the-badge)](https://github.com/FadedAtlas/sd-redirect/releases/latest)
[![Build](https://img.shields.io/github/actions/workflow/status/FadedAtlas/sd-redirect/build.yml?style=for-the-badge)](https://github.com/FadedAtlas/sd-redirect/actions)
[![License](https://img.shields.io/badge/license-GPL--3.0-blue?style=for-the-badge)](LICENSE)
[![Android](https://img.shields.io/badge/Android-11%2B-3DDC84?style=for-the-badge&logo=android&logoColor=white)](#install)
[![Root](https://img.shields.io/badge/APatch%20%7C%20KernelSU-module-555555?style=for-the-badge)](#install)

</div>

<p align="center"><img src="docs/screenshots/apps.png" alt="SD Redirect WebUI, Apps tab" width="720"></p>

## What is this?

An APatch / KernelSU module for Android 11+ that moves an app's `Android/data` and `Android/obb` folders to your
SD card. The app keeps working as if its files were still on internal storage. Handy for big games that don't let
you pick where their data goes.

Works with SD cards set up as portable storage (not adopted): exFAT, FAT32, and Unix/Linux filesystems if your
phone supports them. Of those, ext4 and f2fs are tested best; others, like ext2, ext3, btrfs or ZFS, should work too.

## Features

- Moves app data and OBB files to the SD card and back, and checks every copy before deleting the original
- Keeps an app closed if its SD card is missing, so it never starts with empty data
- Notices new OBB files from the Play Store and offers to move them
- [Tests the SD card](#sd-card-test) for slowdowns that quick benchmarks miss
- [Fixes file permissions](#fix-permissions) on cards with a Unix/Linux filesystem, such as ext4 or f2fs
- Works from the WebUI or the [command line](#command-line)

## Install

1. Download the zip from [Releases](https://github.com/FadedAtlas/sd-redirect/releases), or
   [build it yourself](#building).
2. Install it in your root manager and reboot.

To update, install the new zip over the old version and reboot. Your redirected apps and settings are kept.

## Using it

Open the WebUI from the module card in APatch or KernelSU.

To move an app, pick it from the list and choose:

<p align="center"><img src="docs/screenshots/redirect-dialog.png" alt="Dialog with Redirect only and Redirect &amp; move data" width="720"></p>

- **Redirect & move data** copies the app's data to the SD card, checks the copy, deletes the internal copy and
  turns on the redirect. If anything goes wrong, the app stays on internal storage.
- **Redirect only** turns on the redirect without copying. Use this when the data is already on the card, for
  example after reinstalling the module.

<p align="center"><img src="docs/screenshots/moving.png" alt="An app being moved, with progress and a Cancel button" width="720"></p>

A redirected app shows a toast when you launch it: `SD Redirect: <app name> runs from SD card`.

<p align="center"><img src="docs/screenshots/redirected.png" alt="Redirected apps with their state and size on the SD card" width="720"></p>

To undo it, use **Stop redirect**. You can then move the data back to internal storage, or leave it on the card
so you can redirect the app again later without copying.

Apps whose data this module put on the card get a small SD card icon in the list, even after you stop the
redirect.

## What it protects you from

- **Missing SD card.** Each app is tied to the card it was moved to via the card's UUID. If that card isn't
  inserted, the app is closed on launch and you get a message. It will never start on an empty internal folder or
  with a different SD card inserted.
- **File names the card can't store.** exFAT and FAT don't allow some characters (`" * : < > ? | \`), names
  ending in a dot, or two names that differ only in case. FAT32 also can't hold files of 4 GB or more. The
  module checks for all of this before moving anything.
- **Bad copies.** After copying, it compares both sides file by file before deleting anything. If they don't
  match, the copy on the card is removed and the app stays on internal storage.
- **Interruptions.** You can cancel a move at any time before the internal copy starts being deleted. If the
  phone reboots mid-move, the module cleans up on the next boot.
- **The app running during a move.** It is kept closed until the move finishes. If you launch it anyway, a toast
  message tells you why it cannot run.
- **Overwriting data on the card.** If the app already has data on the SD card, you are asked before it's
  replaced.

## New OBB files from the Play Store

In Per-app mode, when the Play Store downloads or updates a game's OBB files, they land on internal storage,
where the game can't see them. The module notices, sends a notification, and shows a **Move new OBB to SD**
button on the app's card. It moves just the new files and deletes the old versions they replace.

## SD card test

Some faulty cards read fast at first and then drop to a few MB/s, so a quick benchmark misses the problem. The
**Tools** tab of the WebUI has a test for that:

- It reads about 20 GB of the large files that have been on your card the longest and shows the speed over time.
  Your files are not changed. It takes about 5 minutes on a fast card, up to 10 on a slow one.
- **Also test writing** writes 10 GB of temporary data, reads it back and deletes it. It needs 11 GB of free
  space. Writing stops after 30 minutes if the card is too slow to finish.
  The files are named `sd-redirect-test.tmp.1`, `.2` and so on, in the main folder of the card. If a test was cut
  off and they are still there, you can safely delete them. The module also removes them at the next boot.
- Results are kept, so you can compare them over the weeks. **Save report to Download** writes a text file without
  your file names, for example for a warranty claim.

<p align="center"><img src="docs/screenshots/test-result.png" alt="Test result with a speed chart: no slowdown seen" width="720"></p>

<details>
<summary><b>Understanding the results</b></summary>

<p align="center"><img src="docs/screenshots/test-slow.png" alt="Example of a card that slows down during the test" width="720"></p>

- A test without a slowdown doesn't prove that the card is healthy, because the fault can come and go. Test again
  after a week, or when apps load slowly.
- Reads below 15 MB/s count as slow. **Time below 15 MB/s** in the results adds up all of them, even short ones.
- **Slowdown detected** means that the card can read faster, but stayed below 15 MB/s for about 6 seconds or longer.
- **Very slow card** means that it never reached even 15 MB/s. It's probably faulty or has a bad connection.
- **Slow card** means that the speed didn't drop, but stayed below a quarter of what the slot allows. That can be normal
  for a basic or older card, or a sign of a fault if yours is rated much faster.
- The limit is experimental: it is based on one faulty card.
- exFAT and FAT32 don't reliably store when a file was put on the card, so there the test picks the biggest files.
</details>

Apps can't be moved while the test runs, and the other way round.

## Fix permissions

On exFAT and FAT32, every app can access every file. Cards with a Unix/Linux filesystem (ext4, f2fs and others) store
an owner and permissions for each file, which can lock apps out, for example after copying files with a root file
manager or from a PC. **Fix permissions** in the **Tools** tab makes such a card behave like exFAT:

- It checks the card first and shows what needs fixing. Nothing is changed until you confirm.
- Only files and folders that need it are changed: those owned by `root` go to `media_rw` (Android's storage user), and
  those not open to everyone get mode `777`. Everything else is left alone.
- **Undo** puts back the owners and permissions from before the last fix.
- Files with a line break in the name are skipped.

Any app with access to the card can then read and change all files on it, as on exFAT. Android gives new files limited
permissions, so finding some again later is normal. Data the module moves to the card gets the right permissions
by itself.

## Modes

| Mode | How it works | Trade-off |
|------|--------------|-----------|
| **Per-app** (`ns`, default) | Sets up the redirect each time the app starts. | Touches nothing else on the system, but there's a tiny chance the app reads its folder a few milliseconds too early. |
| **Global** | Sets it up once at boot for all apps. | No timing issue, but it's still in development and can't be turned on from the WebUI yet. |

## Command line

You can do everything from a root shell too. The command isn't on `PATH`, so set up an alias first:

```sh
alias sd-redirect='sh /data/adb/modules/sd-redirect/bin/sd-redirect'
sd-redirect add com.example.game                   # redirect the app (pins it to the current SD card)
sd-redirect check com.example.game                 # list files the SD card can't store
sd-redirect migrate com.example.game --delete      # move the data to the SD card
sd-redirect migrate-back com.example.game          # move it back and stop the redirect
sd-redirect migrate-obb com.example.game           # move new Play Store OBB files to the SD card
sd-redirect cancel com.example.game                # cancel a running move
sd-redirect remove com.example.game                # stop redirecting (data stays on the card)
sd-redirect status                                 # what's running and what's redirected
sd-redirect set-mode global                        # switch between ns and global
sd-redirect reset                                  # undo everything and start fresh (app data stays)
sd-redirect log                                    # show the log
sd-redirect diag                                   # info for bug reports
sd-redirect bench start --write                    # test the SD card (without --write: only read)
sd-redirect bench progress                         # follow the test (cancel, history, show <id>)
sd-redirect fix-perms --dry-run                    # list files with wrong permissions (without --dry-run: fix them)
sd-redirect fix-perms --undo                       # undo the last fix
```

Add `--replace` to `migrate` or `migrate-back` to overwrite a folder that isn't empty, and `--bg` to run it in
the background (check on it with `sd-redirect progress <pkg>`).

The config lives in `/data/adb/sd-redirect/config`. It's created from `module/config.default` on first install
and kept across updates.

## Good to know

- Only the app itself sees its files on the SD card. If another app (a file manager, say) copies files into the
  app's folder, they end up on internal storage. For OBB files the module offers to move them, as described
  above.
- Files the app creates after the move still have to follow the exFAT naming rules. If an app uses odd file
  names, those writes can fail.
- Uninstalling the app or clearing its data also wipes its folder on the SD card.
- **Stop redirect → Keep on SD card**, `remove` and `reset` leave the data on the card. Until you redirect the
  app again, it starts with an empty internal folder.
- Only the main Android user is supported.

If something breaks, run `sd-redirect diag` (or use **Save to Download** under Diagnostics in Settings) and
open an [issue](https://github.com/FadedAtlas/sd-redirect/issues) with the output. It lists app names and your SD card's
ID, so check it before posting.

<details>
<summary><b>More screenshots</b></summary>

<p align="center"><img src="docs/screenshots/app-list.png" alt="App list" width="720"></p>

<p align="center"><img src="docs/screenshots/search.png" alt="Searching for an app" width="720"></p>

<p align="center"><img src="docs/screenshots/tools.png" alt="Tools tab" width="720"></p>

<p align="center"><img src="docs/screenshots/test-running.png" alt="SD card test running" width="720"></p>

<p align="center"><img src="docs/screenshots/settings.png" alt="Settings" width="720"></p>

<p align="center"><img src="docs/screenshots/settings-more.png" alt="Settings, scrolled down" width="720"></p>

</details>

## Building

```powershell
./build.ps1      # Windows
```
```sh
bash build.sh    # Linux / macOS (needs zip or python3, and curl or wget)
```

The zip ends up in `dist/`. If a JDK is installed, the build also compiles the small helper that shows toasts.
Without one, the module falls back to notifications.

CI builds the zip on every push and pull request. Pushing a `v*` tag that matches `version=` in
`module/module.prop` publishes a GitHub release with the zip attached.

<details>
<summary><b>Project structure</b></summary>

```
sd-redirect/
├── .github/
│   └── workflows/
│       └── build.yml            # builds the zip, publishes releases on v* tags
├── docs/
│   └── screenshots/             # images for this README
├── module/                      # zipped together with LICENSE and README.md
│   ├── bin/
│   │   ├── sd-redirect          # the CLI that does all the work
│   │   ├── sd-bench.sh          # SD card test, used by the CLI
│   │   └── sd-perms.sh          # permission fix, used by the CLI
│   ├── webroot/
│   │   └── index.html           # WebUI
│   ├── action.sh                # module action button (prints status)
│   ├── config.default           # default config, copied on first install
│   ├── customize.sh             # install script
│   ├── module.prop              # module id and version
│   └── service.sh               # starts the redirects at boot
├── toast/
│   └── SdRedirectToast.java     # launch toast helper, compiled to dex if a JDK is present
├── build.ps1
├── build.sh
├── LICENSE
└── README.md
```

</details>

## License

Copyright (C) 2026 FadedAtlas

SD Redirect is free software: you can redistribute it and/or modify it under the terms of the
[GNU General Public License v3.0](LICENSE) as published by the Free Software Foundation.

### Additional terms (GPL-3.0 section 7(b))

Modified versions, and works that include SD Redirect or parts of it, must keep the attribution
"SD Redirect by FadedAtlas". It can be shown anywhere, for example in the app, its description, the README or
the legal notices, as long as it stays with the work.
