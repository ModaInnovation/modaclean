<h1 align="center">
  <img src="Resources/modaClean.png" width="80" alt=""><br>
  modaClean
</h1>

<p align="center">
  <strong>Clean up what AI agents leave on your Mac</strong><br>
  Find scratch copies, worktrees, dependencies and caches, and know what’s safe to remove<br>
  Apple silicon · macOS 15 or later · Free and open source
</p>

<p align="center">
  <a href="https://modainnovation.com/modaclean/download"><strong>Download for Mac</strong></a> ·
  <a href="https://modainnovation.com/modaclean">Website</a> ·
  <a href="README.zh-CN.md" lang="zh-CN">简体中文</a>
</p>

Looking for a free, open-source **CleanMyMac alternative** for development work? modaClean focuses on what AI coding agents and build tools leave behind. It doesn’t scan for malware. It’s part of Moda, a free and open-source [Setapp alternative](https://github.com/ModaInnovation).

It scans as soon as you open it, with no folders to pick. Every item comes with a reason, and you decide what goes.

## Features

- **Overview** maps how much space each item frees. Click a block to see what it is.
- **Four verdicts**: safe to clean, needs a look, has unsaved work, and in use.
- **Save the work, then clean** packs uncommitted or unpushed work, verifies the backup, and only then moves the original away.
- **History** puts back anything that went to the Trash or was saved.
- **Folder Sizes** shows which folders take up the most space across your home folder and Applications, largest first. It’s view only.
- **Apps** adds up what each app really takes: the app, its caches, and its data. Clean an app’s caches, or uninstall it.
- **Uninstall** moves an app and its related files to the Trash together. You pick what goes, and History puts it all back.
- **Real sizes** count data shared between copies only when every copy goes, so the number you see is the space you get.

Desktop, Documents and Downloads are skipped until you turn them on. Scanning doesn’t read file contents or the text of your conversations. The app goes online only to check for updates, which you can turn off in **Updates**.

## What happens when you clean

- Every item is checked again right before it goes. Anything that changed since the scan is skipped, with the reason shown.
- Items that can be rebuilt are deleted. Everything else goes to the Trash.
- Unsaved work is packed first, then unpacked and compared byte for byte before the original moves. Backups are in `~/Library/Application Support/modaClean/Rescued` and open with a double-click.

## Installation

1. [Download the latest DMG](https://modainnovation.com/modaclean/download), open it and drag **modaClean** to **Applications**.
2. Open modaClean from **Applications**. If macOS blocks the first launch, open **System Settings → Privacy & Security** and choose **Open Anyway**.

## Known limits

- Finding unsaved work needs Git. Without it, every repository is left alone.
- When one repository borrows data from another, it’s only noticed if both are in the scanned folders.
- Saving a worktree leaves a locked record in its main repository. Putting it back unlocks it.

## Build from source

Requires Xcode 26.3 or later.

    bash Tests/run.sh
    ./setup-signing.sh
    ./build.sh

To scan without opening the app:

    swift run -c release modaClean scan [--json] [--all]

To export screenshots of every page for review:

    MODACLEAN_RENDER=/tmp/shots swift test --filter testRenderPages

In debug builds, `MODACLEAN_SANDBOX=<folder>` limits scanning and cleaning to `home` and `tmp` inside that folder.

## License

Apache License 2.0

Other product names are trademarks of their owners. Moda Innovation isn’t affiliated with them.
