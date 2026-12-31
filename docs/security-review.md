# Security review

This review covers the filesystem scanner, scan snapshots, Finder and Trash actions, network share address handling, and the macOS packaging script. The app has no third-party package dependencies.

## Changes

- Finder and Trash actions walk the scanned directory chain using open handles. Each directory must match the recorded device, inode and birth time. The kernel rejects symlinks in directory paths. Files must also match their recorded size, modification time and status change time. A selected folder's status change time is checked before moving it. Staging records a fresh status-change timestamp after the initial rename and compares it immediately before each publication attempt. This detects the reproduced in-place edit with a restored modification time, without claiming immutable file contents.
- Trash ACLs are inspected through open descriptors. Extended allow entries are rejected conservatively, including owner-only allow entries. Deny-only ACLs remain supported. New staging directories have extended ACLs cleared and verified before receiving a file. Missing ACLs are accepted, while unsupported ACL retrieval fails closed. The app does not change the existing Trash ACL.
- Trash moves first enter a uniquely named private staging directory inside Trash. The moved entry is verified before publication. A failed rollback retains the entry in staging and reports its full recovery path. Empty staging directories are removed. All moves use exclusive descriptor-relative renames.
- Trash moves use a same-volume, user-owned Trash directory with private mode bits. The app uses an exclusive rename relative to both open directories. It never overwrites an existing Trash entry or falls back to permanent deletion. Name collisions receive a unique suffix. Filesystems without the required support may reject the operation.
- Disk Atlas only reveals scanned files in Finder. It does not ask LaunchServices to open them. This also covers non-executable profiles and automation documents. Hidden Unicode formatting and control characters are escaped in file labels and confirmation dialogs. Copy Shell-Quoted Path is the first clipboard action and provides a literal argument for POSIX-compatible shells, including embedded quotes and shell syntax. Copy Raw Path is explicitly labeled for non-shell consumers.
- Scans use directory descriptors and no-follow metadata operations. Invalid UTF-8 filenames are skipped and reported instead of being converted to a potentially different filename.
- Storage arithmetic rejects overflow. Scans have limits of 5,000,000 items, 100,000 entries per directory, and 256 path components. Reaching an enumeration limit reports incomplete results. Overflow ends the scan with an error. The core scanner accepts explicit item limits for callers with different resource budgets.
- Server addresses are validated in both the view and model. Embedded credentials, control characters, queries, fragments, unsupported protocols, and invalid ports are rejected. Explicit port syntax is validated separately from Foundation’s optional parsed port, including oversized values and bracketed IPv6 addresses. Authentication uses the macOS mount dialog.
- Scan navigation is blocked during a Trash operation. Selecting a directory together with one of its descendants produces one directory operation.
- Packaging enables Hardened Runtime, rejects symlink destinations, and replaces the generated app bundle instead of merging files into an existing bundle. The resulting bundle is verified after installation in the output directory.

## Verification

The automated suite covers forced parent and leaf swaps during a move, collisions, unsafe Trash destinations, restored modification times, misleading Unicode filenames, ancestor replacement with an unchanged target inode, changed files, symlink swaps, stale selections, invalid root URLs, storage overflow, scan limits, network address validation, hard links, sparse files, cancellation, unreadable folders, inventory ranking, and snapshot removal. The invalid filename test exercises enumeration when the filesystem permits such names and verifies rejection by the filesystem otherwise.

## Remaining limits

A parent swap after validation cannot redirect the descriptor-relative rename. The final filename can still be replaced during the operation. Disk Atlas verifies the item in private staging and attempts an exclusive rollback on mismatch. A concurrent change can prevent recovery. The error then includes the retained item’s exact recovery path. Private mode bits do not isolate other processes running as the same account. Direct moves may lack Finder’s Put Back metadata. Drag the item out of Trash to restore it.

Finder selection still uses a path and can show a replacement. File timestamps are metadata checks, not content hashes. Timestamp precision varies across filesystems. A scan cannot freeze a folder’s descendants or prevent concurrent writes. Trash confirmations explicitly state that folders include all current contents, including additions since scanning.

Network shares and filesystem drivers remain trust boundaries. A blocked filesystem call may not return promptly, and resource limits cannot impose a strict time or memory bound on the OS. HTTP, AFP, SMB, and NFS transport security depends on the selected protocol, server, and system configuration. HTTPS WebDAV remains supported.

The build is ad-hoc signed. Developer ID signing and Apple notarization require the developer's Apple credentials. Full Disk Access expands the files available to the app and should be granted to the installed copy deliberately. This review is not a guarantee that all vulnerabilities have been found.
