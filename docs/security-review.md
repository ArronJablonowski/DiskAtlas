# Security review

This review covers the filesystem scanner, scan snapshots, Finder and Trash actions, network share address handling, and the macOS packaging script. The app has no third-party package dependencies.

## Changes

- Finder and Trash actions check scan membership, exact filesystem filename spelling, canonical parent paths, every ancestor's device and inode, creation timestamps, and file modification timestamps and sizes. Changed paths require another scan. Directories, application bundles, executable files, symbolic links, and special files are revealed in Finder when opened from the results. This prevents an application bundle from launching through the folder action labeled Open in Finder.
- Scans use directory descriptors and no-follow metadata operations. Invalid UTF-8 filenames are skipped and reported instead of being converted to a potentially different filename.
- Storage arithmetic rejects overflow. Scans have limits of 5,000,000 items, 100,000 entries per directory, and 256 path components. Reaching an enumeration limit reports incomplete results. Overflow ends the scan with an error. The core scanner accepts explicit item limits for callers with different resource budgets.
- Server addresses are validated in both the view and model. Embedded credentials, control characters, queries, fragments, unsupported protocols, and invalid ports are rejected. Authentication uses the macOS mount dialog.
- Scan navigation is blocked during a Trash operation. Selecting a directory together with one of its descendants produces one directory operation.
- Packaging enables Hardened Runtime, rejects symlink destinations, and replaces the generated app bundle instead of merging files into an existing bundle. The resulting bundle is verified after installation in the output directory.

## Verification

The automated suite covers ancestor replacement with an unchanged target inode, changed files, symlink swaps, stale selections, invalid root URLs, storage overflow, scan limits, network address validation, hard links, sparse files, cancellation, unreadable folders, inventory ranking, and snapshot removal. The invalid filename test exercises enumeration when the filesystem permits such names and verifies rejection by the filesystem otherwise.

## Remaining limits

FileManager's Trash operation and LaunchServices opening use paths. Another process with permission to modify a parent directory can still race the interval between validation and the system operation. These checks reduce risk and do not make those operations atomic. File contents and directory trees can also change during a scan.

Network shares and filesystem drivers remain trust boundaries. A blocked filesystem call may not return promptly, and resource limits cannot impose a strict time or memory bound on the OS. HTTP, AFP, SMB, and NFS transport security depends on the selected protocol, server, and system configuration. HTTPS WebDAV remains supported.

The build is ad-hoc signed. Developer ID signing and Apple notarization require the developer's Apple credentials. Full Disk Access expands the files available to the app and should be granted to the installed copy deliberately. This review is not a guarantee that all vulnerabilities have been found.
