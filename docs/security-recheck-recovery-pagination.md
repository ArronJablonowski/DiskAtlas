# Recheck after recovery-location and pagination hardening

Reviewed the working tree based on ca1004d after addressing its two low-severity recovery findings.

## Results

The renamed-location and malformed-record pagination findings are fixed in the tested sequences. No additional unresolved exploitable vulnerability was confirmed after remediation. No high or critical vulnerability, arbitrary code execution, cross-user access-control bypass or permanent deletion of test contents was demonstrated.

The known low-severity signing/provenance limitation remains. Both distributions use ad-hoc signing with Hardened Runtime and lack Developer ID authentication and notarization.

## Recovery locations

Failed rollback records the current verified location, directory identity and observed item identity. Updates are written to a new private file and published by atomic rename. The prior complete record survives pre-publication failures. If a current location cannot be saved, the error explicitly warns the user to retain the failure report.

Startup verifies the saved directory identity against the operation's original staging identity, checks ownership and ACLs, and checks the observed item before offering Finder. It does not trust a pathname alone. A retained entry differing from the original selection is labeled accordingly.

Tests covered renamed staging folders and renamed Trash parents, fresh-store loading, separate-process restart, forged directory identities, replaced retained items, update failure and symlink substitution at the journal destination.

## Pagination and quarantine

A locked pager retains one directory stream across bounded reads. Malformed entries count toward the per-page budget but do not prevent continuation. The UI provides Load More at the top and in the list. Pages are deduplicated by record ID or invalid filename.

Malformed UUID-named records can be explicitly quarantined. The operation rechecks directory identity, observed file identity, ownership and current invalidity. A repaired record cannot be quarantined using a stale observation. Quarantine uses exclusive descriptor-relative rename into a private directory. It preserves the entry, does not follow links, and does not delete retained user data.

Tests read through 2,100 malformed entries to a valid record. An AppModel integration test advanced through 1,100 malformed entries, found the valid recovery, quarantined one malformed record and continued with retained bytes intact.

Additional tests covered changed journal directories between pages, replaced malformed entries, a symlink in place of the quarantine folder, symlink-target preservation and repaired records.

## Additional findings addressed during recheck

### Low — moving the journal with its own selected ancestor

Source inspection identified that selecting a folder containing the active journal could move the control records into the staged tree. A controlled counterpart with only the containment guard disabled exited after staging and left the only record inside the moved folder, outside its original startup location. Test contents remained intact.

The implementation checks descriptor-relative ancestry in both directions before saving and before moving. It refuses the active journal, its contents and containing folders. Outside symlinks remain movable without following their targets. The fixed counterpart rejected the move and preserved the original payload.

### Low — unreadable recovery records under restrictive inherited permissions

New private journal files receive explicit mode 600 and cleared inherited ACLs. Newly created private directories receive mode 700. Failure to establish these permissions stops the operation before moving its source.

Tests covered a file-inheritable deny-read ACL and a separate process using umask 0400. The interrupted operation's record remained readable and its bytes were verified after restart.

### Further safeguards

Initial records are published only after complete writes. Readers do not treat a partially written JSON record as a completed operation. Exclusive initial publication cannot overwrite an existing journal entry. Atomic updates do not follow substituted symlinks. Repaired-record quarantine is rejected after rereading the observed entry.

## Verification

- All 61 automated tests passed.
- Separate optimized processes verified ordinary interruption and renamed-location persistence across restart.
- The restrictive-umask interruption/restart check passed.
- All seven failures and recovery records survived the complete batch integration test.
- Native recovery UI rendered successfully.
- AppModel pagination and quarantine integration passed.
- Both macOS ZIPs were rebuilt and extracted signatures verified for every included architecture.
- README and manifest SHA-256 values identify the rebuilt archives.

Evidence is retained in /tmp/diskatlas-renamed-pagination-tests.log. The integration directory is recorded in /tmp/diskatlas-location-paging-integration-stage. The containment comparison is recorded in /tmp/diskatlas-journal-containment-check-stage. Fault injection and temporary Trash overrides were confined to copied test sources and private fixtures.

This was local Apple Silicon execution and Universal cross-compilation/signature verification. It was not a new Intel GUI test, full mouse/keyboard automation, exhaustive fuzzing campaign or audit of Apple's frameworks.

## Remaining boundaries

Paths and contents can change after verification. Processes running under the same account can modify private files. Records are recovery hints and do not authorize automatic restoration or overwriting.

Unavailable filesystems can delay background checks. Process interruption was tested, not every device failure or power-loss scenario. A failed journal update can leave the prior location on disk, with a visible warning in the session report. Later external renames remain subject to revalidation and may require manual review.

Old unjournaled staging folders and unexpected temporary journal entries require manual review. Quarantined entries are retained privately for inspection. Session failure reports last until cleared or the process exits, while retained-operation records persist independently until dismissed or resolved.

No commits, pushes, installations or releases were performed as part of this implementation and recheck.
