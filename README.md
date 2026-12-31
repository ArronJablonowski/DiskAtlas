# Disk Atlas

Disk Atlas is a native macOS disk usage analyzer inspired by [GNOME Disk Usage Analyzer](https://apps.gnome.org/Baobab/). It runs locally and requires macOS 14 or later.

[![Download for macOS](https://img.shields.io/badge/Download%20for%20macOS-0F7D61?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/ArronJablonowski/DiskAtlas/releases/latest/download/DiskAtlas-macOS-universal.zip)

**Supports Apple Silicon and Intel Macs running macOS 14 or later.**

The Universal build has been tested on both Apple Silicon and Intel Macs, covering folder scanning, Rings and Treemap charts, File Types and Largest Files lists, and Trash controls. Testing includes Trash icon settings, selection shortcuts, and single-file and batch Trash confirmation dialogs, using temporary files for deletion tests.

![Disk Atlas in its default theme on macOS in dark mode, showing a sample folder tree and rings chart](docs/images/default-theme.png)

## Run it

Download [DiskAtlas-macOS-universal.zip](https://github.com/ArronJablonowski/DiskAtlas/releases/latest/download/DiskAtlas-macOS-universal.zip), extract it, and open **Disk Atlas.app** in Finder. This archive supports Apple Silicon and Intel Macs running macOS 14 or later. The build is ad-hoc signed and lacks Apple notarization.

### If macOS says Apple could not verify Disk Atlas

If you trust the copy you downloaded from this repository, you can approve it in System Settings.

1. After trying to open **Disk Atlas.app**, dismiss the warning.
2. Open **System Settings → Privacy & Security** and scroll to **Security**.
3. Next to the message about Disk Atlas, click **Open Anyway**. Confirm in the next dialog and authenticate if prompted.

If **Open Anyway** is missing, try opening the app again and return to **Privacy & Security**. macOS shows the button for about an hour after the launch attempt. [Apple’s instructions for opening apps safely](https://support.apple.com/en-us/102445)

### Build from source

To build from source, use an Xcode or Command Line Tools installation with Swift 6.

```sh
./scripts/build-app.sh
open 'dist/Disk Atlas.app'
```

By default, the script builds for the current Mac and ad-hoc signs the app. To refresh the tracked Apple Silicon archive after a default build on an Apple Silicon Mac, run the following.

```sh
ditto -c -k --sequesterRsrc --keepParent 'dist/Disk Atlas.app' dist/DiskAtlas-macOS-arm64.zip
```

Build the Universal ZIP for Apple Silicon and 64-bit Intel Macs running macOS 14 or later with these commands.

```sh
./scripts/build-app.sh release --universal
ditto -c -k --sequesterRsrc --keepParent 'dist/Disk Atlas.app' dist/DiskAtlas-macOS-universal.zip
```

## Use it

- **Choose an appearance.** Open **Theme** to switch between Disk Atlas (Default), Light, Dark, Arctic, Midnight Indigo, and Ember. Dark uses graphite and steel blue. The default uses the original palette and follows macOS’s appearance.
- **Choose a scan location.** Use the startup disk, Home, a mounted volume, or **Scan Folder…** (⌘O). **Connect to Server** uses macOS’s network share authentication and scans the mounted share. The overview and scan results report free volume space in GB.
- **Explore the results.** Sort or filter the tree, expand folders in place, or double-click a folder to focus on it. Choose **Rings** or **Treemap**. Hover for names and sizes, or click a folder in the chart to drill down. Use the breadcrumbs or up arrow to go back.
- **Analyze files.** **File Types** groups regular files by extension and shows their counts and total sizes. Select a type to see its files in **Largest Files**, or browse all files from largest to smallest or in reverse. Both views cover the current folder and all its subfolders.
- **Compare size metrics.** **On Disk** reads the allocated blocks reported by the filesystem. **File Size** adds up logical byte counts. Sparse files, compression, and shared storage can make these figures differ.
- **Manage items in Finder.** Right-click an item to open it, reveal it, copy its path, or move it to Trash. In **Largest Files**, Command-click to toggle individual files or Shift-click to select a range, then press **⌘Delete** or choose **Move Selected to Trash…**. After you confirm, successfully trashed items disappear from the results. Click **Rescan** to pick up other changes on disk.
- **Show or hide Trash icons.** Open **Disk Atlas → Settings** (⌘,) to change row icon visibility for **Folder Tree** and **Largest Files** independently. Trash icons start hidden in **Folder Tree** and visible in **Largest Files**.

Startup scans on modern macOS target the writable Data volume. Each scan stays on one filesystem, includes hidden entries subject to permissions, skips symlink targets, and counts hard-linked storage once. Protected paths can produce partial results with details in the scan view. Per-file block counts do not reconcile with volume capacity when APFS snapshots, clone extents, or other shared storage are involved.

Scans report incomplete results when they reach the safety limits of 5,000,000 items, 100,000 entries per directory, or 256 path components. Changed files or parent directories require another scan before Finder or Trash actions proceed. Server addresses use the macOS sign-in dialog for credentials. See the [security review](docs/security-review.md) for protections and remaining limits.

## Scan privacy-protected folders

Open **Disk Access → Open Full Disk Access**. Enable Disk Atlas in System Settings, or use **+** to add this copy of the app. Choose **Restart Disk Atlas** after changing the setting, or use **Quit & Reopen** if macOS offers it. Full Disk Access handles privacy prompts. The scan still uses your account’s filesystem permissions.

## Implementation plan

1. Separate the filesystem scanner from the UI. Collect logical and allocated sizes, propagate partial-read errors, and report progress from a cancellable background task.
2. Build the location picker and storage overview with macOS volume discovery, a system folder picker, and network mounts through NetFS.
3. Tie the expandable results tree to interactive charts, breadcrumb navigation, and Finder actions.
4. Package a local app bundle and verify scanner behavior with filesystem fixtures and the main workflows in the app.

```sh
swift test --disable-xctest
```
