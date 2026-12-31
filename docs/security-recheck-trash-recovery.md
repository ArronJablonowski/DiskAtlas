# Security recheck after startup Trash recovery

Reviewed the working tree based on 56fe0af after adding durable recovery records, startup checks and complete batch reports.

## Findings

No additional exploitable vulnerability was confirmed in the reviewed changes. No high or critical issue, privilege escalation, arbitrary execution or permanent deletion of test contents was demonstrated.

The known low-severity provenance gap remains. The apps are ad-hoc signed with Hardened Runtime, without Developer ID authentication or notarization. No signing credentials were used.

The batch-report truncation and process-interruption recovery weaknesses were addressed and verified as described below. This is a scoped review, not a guarantee that the code is vulnerability-free.

## Verification

- All 48 automated tests passed.
- Seven forced failed-rollback operations were reported completely through the actual AppModel code compiled into an isolated helper. All seven journal records persisted.
- An optimized helper exited with status 73 immediately after staging. A separate process initialized AppModel with the same private journal, displayed the startup recovery state and verified the retained bytes.
- Dismissing a record left the retained file intact.
- The native SwiftUI recovery view rendered with seven retained operations and complete failure data. This was an offscreen rendering check, not full mouse or keyboard interaction testing.
- A missing or changed retained identity produced no active Finder URL.
- Record paths, UUID names and matching record/file IDs were validated before inspection.
- Symlink and replaced journal roots were rejected.
- Symlink, oversized, FIFO and hard-linked record files were skipped without following their targets or blocking on FIFO reads.
- A traversal staging name was rejected.
- Journal permission failure stopped the operation before its source was moved.
- Completed moves and successful rollback removed their journal records.
- Both ZIPs were rebuilt and their extracted app signatures verified for all included architectures.

Evidence is retained in /tmp/diskatlas-startup-recovery-tests.log. The isolated integration directory is recorded in /tmp/diskatlas-startup-integration-stage. It includes temporary source copies, process fixtures, logs and a recovery-view capture. Fault injection and Trash-directory overrides were confined to those copies. Production UI code, core code and journal handling were otherwise exercised.

## Recheck finding addressed before completion

The recheck identified that journal flushing lengthens the interval between the initial source metadata check and rename. A fresh identity, size and timestamp check now runs after the journal is saved and immediately before the move. A dedicated test changes a source in place during that interval, restores its modification time, and verifies rejection before any source move. Its journal record and empty stage are cleaned up. This mitigates the added window without claiming atomic inode-conditional rename or immutable contents.

## Further hardening included

Journal files use exclusive, no-follow creation with mode 600 in a private directory. File and directory flushes occur before the destructive rename. Reads reject non-regular files, multiple hard links, wrong ownership, permissive mode bits, invalid IDs and records over 16 KiB.

Startup checks and Finder revalidation run in background tasks. Refresh requests arriving during a check are queued. Startup reads are bounded, with an explicit warning when more records remain. Batch failure rows are lazy and retain every session result.

Journal data is not used to automatically restore, overwrite or delete user files. The only dismissal action removes the corresponding UUID-named record from the validated journal. Every Finder action rechecks recorded directory and item identities.

## Remaining limits

A file's path or contents can change after verification, and the same account can modify its own private data. Journal records do not establish isolation from such processes.

Unavailable volumes or blocking filesystem drivers may delay background inspection. Their records remain visible as unverified when inspection returns. Recovery has been tested across process interruption, not catastrophic device failure or every power-loss/filesystem combination.

Startup discovery applies to moves recorded by this version. Older unjournaled recovery folders must be reviewed manually. Session reports last until cleared or the process exits, while retained-operation records persist independently.

No production installations, commits, pushes or releases were performed during this implementation and recheck.
