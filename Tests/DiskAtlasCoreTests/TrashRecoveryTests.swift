import Darwin
@testable import DiskAtlasCore
import Foundation
import Testing

@Suite struct TrashRecoveryTests {
    private func fixture(_ test: (URL, URL, TrashRecoveryStore) throws -> Void) throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Scan")
        let trash = base.appendingPathComponent("Trash")
        let journal = base.appendingPathComponent("Journal")
        for url in [root, trash, journal] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        try test(root, trash, TrashRecoveryStore(directory: journal))
    }

    @Test func persistsAllFiveFailuresAndDismissesOnlyRecords() throws {
        try fixture { root, trash, store throws in
            for i in 0..<5 { try Data([1]).write(to: root.appendingPathComponent("item-" + String(i))) }
            let scan = try DiskScanner().scan(root)
            var failures: [TrashFailure] = []
            for node in scan.root.children {
                do {
                    try node.moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterStaging: {
                        try Data([9]).write(to: node.url)
                        throw CocoaError(.fileWriteUnknown)
                    })
                    Issue.record("Expected failed rollback")
                } catch { failures.append(TrashFailure(original: node.url, error: error)) }
            }
            #expect(failures.count == 5)
            #expect(failures.allSatisfy { $0.recoveryURL != nil && $0.recoveryRecordID != nil })
            let restarted = try TrashRecoveryStore(directory: store.directory)
            let recovered = try restarted.load()
            #expect(recovered.entries.count == 5)
            #expect(recovered.warnings.isEmpty)
            for entry in recovered.entries {
                let url = try #require(entry.verifiedURL)
                #expect(try Data(contentsOf: url) == Data([1]))
                #expect(restarted.dismiss(entry.id))
                #expect(try Data(contentsOf: url) == Data([1]))
            }
            #expect(try restarted.load().entries.isEmpty)
        }
    }

    @Test func rejectsEditsDuringJournalFlushBeforeMovingSource() throws {
        try fixture { root, trash, store throws in
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            var info = stat()
            try #require(lstat(file.path, &info) == 0)
            #expect(throws: CocoaError.self) {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterJournal: {
                    usleep(10_000)
                    let handle = try FileHandle(forWritingTo: file)
                    try handle.write(contentsOf: Data([2]))
                    try handle.close()
                    let times = [info.st_atimespec, info.st_mtimespec]
                    try #require(utimensat(AT_FDCWD, file.path, times, 0) == 0)
                })
            }
            #expect(try Data(contentsOf: file) == Data([2]))
            #expect(try store.load().entries.isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: trash.path).isEmpty)
        }
    }

    @Test func successfulRollbackRemovesRecord() throws {
        try fixture { root, trash, store throws in
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            #expect(throws: CocoaError.self) {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterStaging: {
                    throw CocoaError(.fileWriteUnknown)
                })
            }
            #expect(try store.load().entries.isEmpty)
            #expect(try Data(contentsOf: file) == Data([1]))
        }
    }

    @Test func rejectsSymlinkJournalRoot() throws {
        try fixture { root, _, store throws in
            let link = root.appendingPathComponent("Link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: store.directory)
            #expect(throws: CocoaError.self) { try TrashRecoveryStore(directory: link) }
            #expect(throws: CocoaError.self) {
                try TrashRecoveryStore(directory: #require(URL(string: "file://untrusted.example/tmp")))
            }
        }
    }

    @Test(arguments: [false, true])
    func renamedRecoveryLocationSurvivesFreshStore(renameTrash: Bool) throws {
        try fixture { root, trash, store throws in
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            var current: URL?
            do {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterStaging: {
                    let stage = try #require(FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil).first)
                    let renamed = root.appendingPathComponent("Renamed")
                    if renameTrash {
                        try FileManager.default.moveItem(at: trash, to: renamed)
                        current = renamed.appendingPathComponent(stage.lastPathComponent).appendingPathComponent("item")
                    } else {
                        try FileManager.default.moveItem(at: stage, to: renamed)
                        current = renamed.appendingPathComponent("item")
                    }
                    try Data([9]).write(to: file)
                    throw CocoaError(.fileWriteUnknown)
                })
            } catch {}
            let restarted = try TrashRecoveryStore(directory: store.directory)
            let entry = try #require(restarted.load().entries.first)
            let recovered = try #require(entry.verifiedURL)
            #expect(try Data(contentsOf: recovered) == Data([1]))
            #expect(try Data(contentsOf: #require(current)) == Data([1]))
            #expect(entry.record.lastVerified != nil)
            #expect(try Data(contentsOf: file) == Data([9]))
            // An inode replacement at the saved location must disable Finder.
            try FileManager.default.moveItem(at: recovered, to: root.appendingPathComponent("saved"))
            try Data([2]).write(to: recovered)
            #expect(restarted.inspect(entry.record).verifiedURL == nil)
        }
    }

    @Test func paginationAdvancesAcrossThousandsOfMalformedEntries() throws {
        try fixture { root, trash, store throws in
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            do {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterStaging: {
                    try Data([9]).write(to: file)
                    throw CocoaError(.fileWriteUnknown)
                })
            } catch {}
            for i in 0..<2100 {
                let name = String(format: "00000000-0000-0000-0000-%012d.json", i)
                let path = store.directory.appendingPathComponent(name).path
                #expect(FileManager.default.createFile(atPath: path, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o600]))
            }
            let pager = try store.makePager()
            var valid: [TrashRecoveryEntry] = []
            var invalid = 0
            var pages = 0
            while true {
                let page = try pager.nextPage(limit: 100)
                #expect(page.entries.count + page.invalidRecords.count <= 100)
                valid += page.entries
                invalid += page.invalidRecords.count
                pages += 1
                if !page.hasMore { break }
                try #require(pages < 30)
            }
            #expect(valid.count == 1)
            #expect(invalid == 2100)
            #expect(pages > 20)
            #expect(try Data(contentsOf: #require(valid.first?.verifiedURL)) == Data([1]))
        }
    }

    @Test func quarantinePreservesSymlinkTargetAndMalformedContents() throws {
        try fixture { root, _, store throws in
            let secret = root.appendingPathComponent("secret")
            try Data([1,2,3]).write(to: secret)
            let path = store.directory.appendingPathComponent(UUID().uuidString + ".json")
            try FileManager.default.createSymbolicLink(at: path, withDestinationURL: secret)
            let invalid = try #require(store.load().invalidRecords.first)
            try store.quarantine(invalid)
            #expect(try Data(contentsOf: secret) == Data([1,2,3]))
            let quarantined = try FileManager.default.contentsOfDirectory(at: store.directory.appendingPathComponent(".Quarantine"), includingPropertiesForKeys: nil)
            #expect(quarantined.count == 1)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: #require(quarantined.first).path) == secret.path)
            #expect(try store.load().invalidRecords.isEmpty)
        }
    }

    @Test func quarantineRejectsReplacedEntryAndDirectoryLink() throws {
        try fixture { root, _, store throws in
            let path = store.directory.appendingPathComponent(UUID().uuidString + ".json")
            #expect(FileManager.default.createFile(atPath: path.path, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o600]))
            let invalid = try #require(store.load().invalidRecords.first)
            try FileManager.default.moveItem(at: path, to: root.appendingPathComponent("old"))
            #expect(FileManager.default.createFile(atPath: path.path, contents: Data([1]), attributes: [.posixPermissions: 0o600]))
            #expect(throws: CocoaError.self) { try store.quarantine(invalid) }
            let newer = try #require(store.load().invalidRecords.first)
            try FileManager.default.createSymbolicLink(at: store.directory.appendingPathComponent(".Quarantine"), withDestinationURL: root)
            #expect(throws: CocoaError.self) { try store.quarantine(newer) }
            #expect(try Data(contentsOf: path) == Data([1]))
        }
    }

    @Test func atomicLocationUpdateDoesNotFollowJournalSymlink() throws {
        try fixture { root, trash, store throws in
            let secret = root.appendingPathComponent("secret")
            let file = root.appendingPathComponent("item")
            try Data([7]).write(to: secret)
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            do {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterStaging: {
                    let journal = try #require(FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil).first)
                    try FileManager.default.removeItem(at: journal)
                    try FileManager.default.createSymbolicLink(at: journal, withDestinationURL: secret)
                    try Data([9]).write(to: file)
                    throw CocoaError(.fileWriteUnknown)
                })
            } catch {}
            #expect(try Data(contentsOf: secret) == Data([7]))
            let recovered = try #require(store.load().entries.first)
            #expect(recovered.record.lastVerified != nil)
            #expect(try Data(contentsOf: #require(recovered.verifiedURL)) == Data([1]))
        }
    }

    @Test func refusesForgedLastVerifiedDirectoryIdentity() throws {
        try fixture { root, trash, store throws in
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            do {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterStaging: {
                    try Data([9]).write(to: file)
                    throw CocoaError(.fileWriteUnknown)
                })
            } catch {}
            let entry = try #require(store.load().entries.first)
            var forged = entry.record
            var info = stat()
            try #require(lstat(root.path, &info) == 0)
            forged.lastVerified = VerifiedRecoveryLocation(directory: root,
                directoryIdentity: RecoveryIdentity(info), itemIdentity: forged.itemIdentity)
            #expect(throws: CocoaError.self) { try forged.validate() }
            #expect(store.inspect(forged).verifiedURL == nil)
            forged.lastVerified = VerifiedRecoveryLocation(directory: root,
                directoryIdentity: forged.stagingIdentity, itemIdentity: forged.itemIdentity)
            try forged.validate()
            #expect(store.inspect(forged).verifiedURL == nil)
        }
    }

    @Test func paginationRefusesReplacedJournalBetweenPages() throws {
        try fixture { root, _, store throws in
            for i in 0..<3 {
                let path = store.directory.appendingPathComponent(String(format: "00000000-0000-0000-0000-%012d.json", i))
                #expect(FileManager.default.createFile(atPath: path.path, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o600]))
            }
            let pager = try store.makePager()
            #expect(try pager.nextPage(limit: 1).hasMore)
            try FileManager.default.moveItem(at: store.directory, to: root.appendingPathComponent("old"))
            try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            #expect(throws: CocoaError.self) { try pager.nextPage(limit: 1) }
        }
    }

    @Test func failedLocationUpdateIsVisibleAndPreservesOriginalRecord() throws {
        try fixture { root, trash, store throws in
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            var description = ""
            do {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterStaging: {
                    try #require(chmod(store.directory.path, 0o755) == 0)
                    try Data([9]).write(to: file)
                    throw CocoaError(.fileWriteUnknown)
                })
            } catch { description = error.localizedDescription }
            try #require(chmod(store.directory.path, 0o700) == 0)
            #expect(description.contains("could not be saved"))
            let preserved = try #require(store.load().entries.first)
            #expect(preserved.record.lastVerified == nil)
            #expect(try Data(contentsOf: #require(preserved.verifiedURL)) == Data([1]))
        }
    }

    @Test(arguments: ["ancestor", "journal", "entry"])
    func refusesToTrashActiveJournalOrRelatedDirectory(selection: String) throws {
        try fixture { root, trash, _ throws in
            let selected = root.appendingPathComponent("Selected")
            let journal = selected.appendingPathComponent("Journal")
            for u in [selected, journal] {
                try FileManager.default.createDirectory(at: u, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            let store = try TrashRecoveryStore(directory: journal)
            let file = journal.appendingPathComponent("control.json")
            #expect(FileManager.default.createFile(atPath: file.path, contents: Data([1]), attributes: [.posixPermissions: 0o600]))
            let scan = try DiskScanner().scan(root)
            let target = selection == "ancestor" ? selected : selection == "journal" ? journal : file
            let node = try #require(scan.root.descendant(at: target))
            #expect(throws: CocoaError.self) {
                try node.moveToTrash(in: scan.root, destination: trash, recoveryStore: store)
            }
            #expect(try Data(contentsOf: file) == Data([1]))
            #expect(try FileManager.default.contentsOfDirectory(atPath: trash.path).isEmpty)
        }
    }

    @Test func permitsTrashingOutsideSymlinkToJournalWithoutTouchingJournal() throws {
        try fixture { root, trash, store throws in
            let link = root.appendingPathComponent("Link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: store.directory)
            let scan = try DiskScanner().scan(root)
            let node = try #require(scan.root.descendant(at: link))
            try node.moveToTrash(in: scan.root, destination: trash, recoveryStore: store)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: trash.appendingPathComponent("Link").path) == store.directory.path)
            #expect(try store.load().entries.isEmpty)
        }
    }

    @Test func quarantineRejectsRecordRepairedSinceInspection() throws {
        try fixture { root, trash, store throws in
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            do {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterStaging: {
                    try Data([9]).write(to: file)
                    throw CocoaError(.fileWriteUnknown)
                })
            } catch {}
            let entry = try #require(store.load().entries.first)
            let url = store.directory.appendingPathComponent(entry.id.uuidString + ".json")
            let valid = try Data(contentsOf: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data("{}".utf8))
            try handle.close()
            let invalid = try #require(store.load().invalidRecords.first)
            let repaired = try FileHandle(forWritingTo: url)
            try repaired.truncate(atOffset: 0)
            try repaired.write(contentsOf: valid)
            try repaired.close()
            #expect(throws: CocoaError.self) { try store.quarantine(invalid) }
            #expect(try store.load().entries.count == 1)
            #expect(try Data(contentsOf: #require(entry.verifiedURL)) == Data([1]))
        }
    }

    @Test func exclusiveRecordPublicationPreservesExistingJournalEntry() throws {
        try fixture { root, trash, store throws in
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            do {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterStaging: {
                    try Data([9]).write(to: file)
                    throw CocoaError(.fileWriteUnknown)
                })
            } catch {}
            let entry = try #require(store.load().entries.first)
            let url = store.directory.appendingPathComponent(entry.id.uuidString + ".json")
            let original = try Data(contentsOf: url)
            #expect(throws: CocoaError.self) { try store.save(entry.record) }
            #expect(try Data(contentsOf: url) == original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).allSatisfy { !$0.hasSuffix(".tmp") })
        }
    }

    @Test func newRecordsRemainReadableWithInheritedFileDenyACL() throws {
        try fixture { root, trash, store throws in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/chmod")
            process.arguments = ["+a", "everyone deny read,file_inherit,only_inherit", store.directory.path]
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            do {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterStaging: {
                    try Data([9]).write(to: file)
                    throw CocoaError(.fileWriteUnknown)
                })
            } catch {}
            let entry = try #require(store.load().entries.first)
            #expect(try Data(contentsOf: #require(entry.verifiedURL)) == Data([1]))
            var metadata = stat()
            let path = store.directory.appendingPathComponent(entry.id.uuidString + ".json").path
            try #require(lstat(path, &metadata) == 0)
            #expect(metadata.st_mode & 0o777 == 0o600)
        }
    }

    private func invalidRepairFixture(_ body: (TrashRecoveryStore, InvalidTrashRecoveryRecord, URL, Data, URL) throws -> Void) throws {
        try fixture { root, trash, store throws in
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            do {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterStaging: {
                    try Data([9]).write(to: file)
                    throw CocoaError(.fileWriteUnknown)
                })
            } catch {}
            let entry = try #require(store.load().entries.first)
            let retained = try #require(entry.verifiedURL)
            let url = store.directory.appendingPathComponent(entry.id.uuidString + ".json")
            let valid = try Data(contentsOf: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data("{}".utf8))
            try handle.close()
            let invalid = try #require(store.load().invalidRecords.first)
            try body(store, invalid, url, valid, retained)
        }
    }

    @Test(arguments: ["atomicBefore", "inPlaceBefore", "afterMove"])
    func restoresRecordRepairedDuringQuarantine(timing: String) throws {
        try invalidRepairFixture { store, invalid, url, valid, retained throws in
            func repair() throws {
                if timing == "inPlaceBefore" {
                    let handle = try FileHandle(forWritingTo: url)
                    try handle.truncate(atOffset: 0)
                    try handle.write(contentsOf: valid)
                    try handle.close()
                } else { try valid.write(to: url, options: .atomic) }
            }
            #expect(throws: CocoaError.self) {
                try store.quarantine(invalid, beforeRename: {
                    if timing != "afterMove" { try repair() }
                }, afterRename: {
                    if timing == "afterMove" {
                        let moved = try #require(FileManager.default.contentsOfDirectory(at: store.directory.appendingPathComponent(".Quarantine"), includingPropertiesForKeys: nil).first)
                        try valid.write(to: moved, options: .atomic)
                    }
                })
            }
            let restored = try #require(store.load().entries.first)
            #expect(restored.verifiedURL != nil)
            #expect(try Data(contentsOf: url) == valid)
            #expect(try Data(contentsOf: retained) == Data([1]))
        }
    }

    @Test func preservesBothEntriesWhenQuarantineRollbackIsBlocked() throws {
        try invalidRepairFixture { store, invalid, url, valid, retained throws in
            var location: URL?
            do {
                try store.quarantine(invalid, beforeRename: {
                    try valid.write(to: url, options: .atomic)
                }, afterRename: {
                    // Rename the quarantine folder too, so diagnostics must use its live descriptor.
                    let q = store.directory.appendingPathComponent(".Quarantine")
                    try FileManager.default.moveItem(at: q, to: store.directory.appendingPathComponent("RenamedQuarantine"))
                    #expect(FileManager.default.createFile(atPath: url.path, contents: Data([5]), attributes: [.posixPermissions: 0o600]))
                })
                Issue.record("Expected blocked rollback")
            } catch {
                location = (error as NSError).userInfo[NSURLErrorKey] as? URL
                #expect(error.localizedDescription.contains("could not restore"))
            }
            #expect(try Data(contentsOf: #require(location)) == valid)
            #expect(try Data(contentsOf: url) == Data([5]))
            #expect(try Data(contentsOf: retained) == Data([1]))
        }
    }

    @Test func missingQuarantineEntryHasNoClaimedLocation() throws {
        try invalidRepairFixture { store, invalid, url, _, retained throws in
            let saved = store.directory.appendingPathComponent("saved.record")
            do {
                try store.quarantine(invalid, beforeRename: {}, afterRename: {
                    let moved = try #require(FileManager.default.contentsOfDirectory(at: store.directory.appendingPathComponent(".Quarantine"), includingPropertiesForKeys: nil).first)
                    try FileManager.default.moveItem(at: moved, to: saved)
                    #expect(FileManager.default.createFile(atPath: url.path, contents: Data([5]), attributes: [.posixPermissions: 0o600]))
                })
                Issue.record("Expected failed recovery")
            } catch {
                #expect((error as NSError).userInfo[NSURLErrorKey] == nil)
                #expect(error.localizedDescription.contains("could not be verified"))
            }
            #expect(try Data(contentsOf: saved) == Data("{}".utf8))
            #expect(try Data(contentsOf: url) == Data([5]))
            #expect(try Data(contentsOf: retained) == Data([1]))
        }
    }

    @Test func cooperatingWritersAndDismissalRespectDirectoryLock() throws {
        try invalidRepairFixture { store, invalid, url, valid, retained throws in
            let fd = open(store.directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            try #require(fd >= 0)
            defer { close(fd) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            defer { _ = flock(fd, LOCK_UN) }
            do {
                try store.quarantine(invalid)
                Issue.record("Expected busy journal")
            } catch { #expect(error.localizedDescription.contains("busy")) }
            let id = try #require(UUID(uuidString: String(invalid.fileName.dropLast(5))))
            #expect(!store.dismiss(id))
            do {
                try store.save(JSONDecoder().decode(TrashRecoveryRecord.self, from: valid))
                Issue.record("Expected busy writer")
            } catch { #expect(error.localizedDescription.contains("busy")) }
            #expect(try Data(contentsOf: url) == Data("{}".utf8))
            #expect(try Data(contentsOf: retained) == Data([1]))
        }
    }

    @Test(arguments: ["file", "directory", "symlink"])
    func restoresChangedMalformedEntryTypes(kind: String) throws {
        try invalidRepairFixture { store, invalid, url, _, retained throws in
            let saved = store.directory.appendingPathComponent("old-malformed.record")
            #expect(throws: CocoaError.self) {
                try store.quarantine(invalid, beforeRename: {
                    try FileManager.default.moveItem(at: url, to: saved)
                    switch kind {
                    case "directory":
                        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                        try Data([2]).write(to: url.appendingPathComponent("payload"))
                    case "symlink":
                        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: retained)
                    default:
                        #expect(FileManager.default.createFile(atPath: url.path, contents: Data([2]), attributes: [.posixPermissions: 0o600]))
                    }
                })
            }
            if kind == "directory" {
                #expect(try Data(contentsOf: url.appendingPathComponent("payload")) == Data([2]))
            } else if kind == "symlink" {
                #expect(try FileManager.default.destinationOfSymbolicLink(atPath: url.path) == retained.path)
            } else {
                #expect(try Data(contentsOf: url) == Data([2]))
            }
            #expect(try Data(contentsOf: saved) == Data("{}".utf8))
            #expect(try Data(contentsOf: retained) == Data([1]))
        }
    }

    @Test func successfulMoveRemovesJournalRecord() throws {
        try fixture { root, trash, store throws in
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store)
            #expect(try store.load().entries.isEmpty)
            #expect(try Data(contentsOf: trash.appendingPathComponent("item")) == Data([1]))
        }
    }

    @Test func journalFailureStopsMoveBeforeSourceChanges() throws {
        try fixture { root, trash, store throws in
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            try #require(chmod(store.directory.path, 0o755) == 0)
            #expect(throws: CocoaError.self) {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store)
            }
            #expect(try Data(contentsOf: file) == Data([1]))
            #expect(try FileManager.default.contentsOfDirectory(atPath: trash.path).isEmpty)
        }
    }

    @Test func rejectsSymlinkOversizedAndNonRegularRecordFiles() throws {
        try fixture { root, _, store throws in
            let secret = root.appendingPathComponent("secret")
            try Data([1,2,3]).write(to: secret)
            let symlink = store.directory.appendingPathComponent(UUID().uuidString + ".json")
            try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: secret)
            let large = store.directory.appendingPathComponent(UUID().uuidString + ".json")
            try Data(repeating: 0, count: 16_385).write(to: large)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: large.path)
            let fifo = store.directory.appendingPathComponent(UUID().uuidString + ".json")
            try #require(mkfifo(fifo.path, 0o600) == 0)
            let hard = store.directory.appendingPathComponent(UUID().uuidString + ".json")
            try #require(link(secret.path, hard.path) == 0)
            let loaded = try store.load()
            #expect(loaded.entries.isEmpty)
            #expect(loaded.warnings.count == 4)
            #expect(try Data(contentsOf: secret) == Data([1,2,3]))
        }
    }

    @Test func rejectsReplacedJournalDirectory() throws {
        try fixture { _, _, store throws in
            let saved = store.directory.appendingPathExtension("saved")
            try FileManager.default.moveItem(at: store.directory, to: saved)
            try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            #expect(throws: CocoaError.self) { try store.load() }
        }
    }

    @Test func changedRetainedIdentityHasNoFinderURL() throws {
        try fixture { root, trash, store throws in
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            do {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterStaging: {
                    try Data([9]).write(to: file)
                    throw CocoaError(.fileWriteUnknown)
                })
            } catch {}
            let entry = try #require(store.load().entries.first)
            let retained = try #require(entry.verifiedURL)
            try FileManager.default.moveItem(at: retained, to: root.appendingPathComponent("saved"))
            try Data([2]).write(to: retained)
            let changed = store.inspect(entry.record)
            #expect(changed.verifiedURL == nil)
            #expect(try Data(contentsOf: file) == Data([9]))
        }
    }

    @Test func rejectsCorruptAndTraversalRecords() throws {
        try fixture { root, trash, store throws in
            let file = root.appendingPathComponent("item")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            do {
                try #require(scan.root.descendant(at: file)).moveToTrash(in: scan.root, destination: trash, recoveryStore: store, afterStaging: {
                    try Data([9]).write(to: file)
                    throw CocoaError(.fileWriteUnknown)
                })
            } catch {}
            let entry = try #require(store.load().entries.first)
            let record = store.directory.appendingPathComponent(entry.id.uuidString + ".json")
            var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
            json["stagingName"] = "../Scan"
            try JSONSerialization.data(withJSONObject: json).write(to: record)
            #expect(try store.load().entries.isEmpty)
            #expect(try store.load().warnings.count == 1)
            #expect(try Data(contentsOf: file) == Data([9]))
        }
    }
}
