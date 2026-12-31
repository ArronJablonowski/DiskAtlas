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
