import Darwin
import Foundation

struct RecoveryIdentity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int
    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }
}

struct VerifiedRecoveryLocation: Codable, Sendable {
    let directory: URL
    let directoryIdentity: RecoveryIdentity
    let itemIdentity: RecoveryIdentity
}

/// Cooperative serialization across store instances and processes. The directory
/// itself is the lock object, so no editable lock-file pathname is trusted.
private final class RecoveryDirectoryLock {
    private let descriptor: Int32

    init(_ folder: ActionDirectory) throws {
        let fd = openat(folder.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let failure = errno
            close(fd)
            let description = failure == EWOULDBLOCK || failure == EAGAIN
                ? "Recovery records are busy in another operation. Try again."
                : "The recovery journal could not be locked safely. Use Finder to manage this item."
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure),
                          userInfo: [NSLocalizedDescriptionKey: description])
        }
        descriptor = fd
    }

    deinit {
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

public struct TrashRecoveryRecord: Codable, Identifiable, Sendable {
    public let id: UUID
    public let original: URL
    let trash: URL
    let stagingName: String
    let trashIdentity: RecoveryIdentity
    let stagingIdentity: RecoveryIdentity
    let itemIdentity: RecoveryIdentity
    var lastVerified: VerifiedRecoveryLocation?

    init(original: URL, trash: URL, stagingName: String, trashInfo: stat, stagingInfo: stat, itemInfo: stat) {
        id = UUID()
        self.original = original
        self.trash = trash
        self.stagingName = stagingName
        trashIdentity = RecoveryIdentity(trashInfo)
        stagingIdentity = RecoveryIdentity(stagingInfo)
        itemIdentity = RecoveryIdentity(itemInfo)
    }

    func validate() throws {
        func local(_ url: URL) -> Bool {
            url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost")
                && url.path.hasPrefix("/") && !url.path.utf8.contains(0)
                && url.path == url.standardizedFileURL.path
        }
        if let location = lastVerified {
            guard local(location.directory), location.directoryIdentity == stagingIdentity else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        let prefix = ".DiskAtlas-Recovery-"
        guard local(original), local(trash), !original.lastPathComponent.isEmpty,
              original.lastPathComponent != ".", original.lastPathComponent != "..",
              stagingName.hasPrefix(prefix),
              UUID(uuidString: String(stagingName.dropFirst(prefix.count))) != nil,
              !stagingName.contains("/"), !stagingName.utf8.contains(0) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }
}

public struct TrashRecoveryEntry: Identifiable, Sendable {
    public var id: UUID { record.id }
    public let record: TrashRecoveryRecord
    public let verifiedURL: URL?
    public let detail: String
}

public struct TrashFailure: Identifiable, Sendable {
    public let id = UUID()
    public let original: URL
    public let detail: String
    public let recoveryURL: URL?
    public let recoveryRecordID: UUID?

    public init(original: URL, error: Error) {
        self.original = original
        detail = error.localizedDescription
        recoveryURL = (error as NSError).userInfo[NSURLErrorKey] as? URL
        recoveryRecordID = ((error as NSError).userInfo["DiskAtlasRecoveryRecordID"] as? String).flatMap(UUID.init(uuidString:))
    }
}

/// A private record is flushed before the first move. Records describe recovery;
/// they never authorize restoring, overwriting, or deleting a user's file.
public struct TrashRecoveryStore: Sendable {
    public let directory: URL
    private let identity: RecoveryIdentity

    public init(directory: URL) throws {
        guard directory.isFileURL,
              directory.host == nil || directory.host == "" || directory.host == "localhost",
              directory.path == directory.standardizedFileURL.path,
              !directory.path.utf8.contains(0) else { throw CocoaError(.fileReadUnsupportedScheme) }
        let opened = try ActionDirectory(directory.path)
        try Self.requirePrivate(opened)
        self.directory = directory
        identity = RecoveryIdentity(opened.metadata)
    }

    public static func defaultStore() throws -> TrashRecoveryStore {
        var url = FileManager.default.homeDirectoryForCurrentUser
        var parent = try ActionDirectory(url.path)
        for name in ["Library", "Application Support", "Disk Atlas", "Trash Recovery"] {
            let created = mkdirat(parent.fd, name, 0o700) == 0
            guard created || errno == EEXIST else { throw CocoaError(.fileWriteNoPermission) }
            let child = try ActionDirectory(name, relativeTo: parent)
            if created {
                guard fchmod(child.fd, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
                try child.clearACL()
            }
            if name == "Disk Atlas" || name == "Trash Recovery" { try requirePrivate(child) }
            parent = child
            url.appendPathComponent(name, isDirectory: true)
        }
        return try TrashRecoveryStore(directory: url)
    }

    private static func requirePrivate(_ folder: ActionDirectory) throws {
        guard folder.metadata.st_uid == geteuid(), folder.metadata.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try folder.requirePrivateACL()
    }

    private func open() throws -> ActionDirectory {
        let folder = try ActionDirectory(directory.path)
        try Self.requirePrivate(folder)
        guard RecoveryIdentity(folder.metadata) == identity else { throw CocoaError(.fileReadUnknown) }
        return folder
    }

    /// The control journal must remain outside the data being moved.
    func requireUnrelatedSource(parent: ActionDirectory, source: stat) throws {
        let journal = try open()
        func contains(_ start: ActionDirectory, _ wanted: RecoveryIdentity) throws -> Bool {
            var folder = start
            for _ in 0..<1024 {
                let here = RecoveryIdentity(folder.metadata)
                if here == wanted { return true }
                let next = try ActionDirectory("..", relativeTo: folder)
                if RecoveryIdentity(next.metadata) == here { return false }
                folder = next
            }
            throw CocoaError(.fileReadUnknown)
        }
        let insideJournal = try contains(parent, RecoveryIdentity(journal.metadata))
        let containsJournal = source.st_mode & S_IFMT == S_IFDIR
            ? try contains(journal, RecoveryIdentity(source)) : false
        guard !insideJournal, !containsJournal else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSLocalizedDescriptionKey:
                "This item contains or belongs to Disk Atlas recovery records. Quit Disk Atlas and manage it in Finder."])
        }
    }

    func save(_ record: TrashRecoveryRecord) throws {
        try write(record, replacing: false)
    }

    /// Called only with a location verified by the live move operation.
    func remember(_ record: TrashRecoveryRecord, location: URL, device: dev_t, inode: ino_t) throws {
        let stage = try ActionDirectory(location.deletingLastPathComponent().path)
        try Self.requirePrivate(stage)
        guard RecoveryIdentity(stage.metadata) == record.stagingIdentity,
              location.lastPathComponent == record.original.lastPathComponent else {
            throw CocoaError(.fileReadUnknown)
        }
        let item = try stage.item(location.lastPathComponent)
        guard item.st_dev == device, item.st_ino == inode else { throw CocoaError(.fileReadUnknown) }
        var updated = record
        updated.lastVerified = VerifiedRecoveryLocation(directory: location.deletingLastPathComponent().standardizedFileURL,
            directoryIdentity: RecoveryIdentity(stage.metadata), itemIdentity: RecoveryIdentity(item))
        try write(updated, replacing: true)
    }

    private func write(_ record: TrashRecoveryRecord, replacing: Bool) throws {
        try record.validate()
        let folder = try open()
        defer { withExtendedLifetime(folder) {} }
        let directoryLock = try RecoveryDirectoryLock(folder)
        defer { withExtendedLifetime(directoryLock) {} }
        let destination = record.id.uuidString + ".json"
        let name = "." + UUID().uuidString + ".tmp"
        let data = try JSONEncoder().encode(record)
        guard data.count <= 16_384 else { throw CocoaError(.fileWriteOutOfSpace) }
        let fd = openat(folder.fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        do {
            guard fchmod(fd, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            try ActionDirectory.clearACL(fd)
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw CocoaError(.fileWriteUnknown) }
                    offset += count
                }
            }
            guard fsync(fd) == 0 else { throw CocoaError(.fileWriteUnknown) }
            // Publish only complete records. The destination is not followed.
            let flags = replacing ? UInt32(0) : UInt32(RENAME_EXCL)
            guard renameatx_np(folder.fd, name, folder.fd, destination, flags) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
            let syncFD = openat(folder.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard syncFD >= 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { close(syncFD) }
            guard fsync(syncFD) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            // On update failure, retain whichever complete record is at destination.
            _ = unlinkat(folder.fd, name, 0)
            throw error
        }
    }

    /// Deletes only this record, never a staged file or source item.
    @discardableResult public func dismiss(_ id: UUID) -> Bool {
        guard let folder = try? open() else { return false }
        defer { withExtendedLifetime(folder) {} }
        guard let directoryLock = try? RecoveryDirectoryLock(folder) else { return false }
        defer { withExtendedLifetime(directoryLock) {} }
        return unlinkat(folder.fd, id.uuidString + ".json", 0) == 0
    }

    public func makePager() throws -> TrashRecoveryPager {
        try TrashRecoveryPager(store: self, folder: open())
    }

    /// Convenience for callers that only need the first bounded page.
    public func load() throws -> TrashRecoveryPage {
        try makePager().nextPage()
    }

    fileprivate func checkCurrentDirectory() throws {
        _ = try open()
    }

    fileprivate func read(_ name: String, in folder: ActionDirectory, recordID: UUID? = nil) throws -> TrashRecoveryRecord {
        let id: UUID
        if let recordID {
            id = recordID
        } else {
            guard name.hasSuffix(".json"), let parsed = UUID(uuidString: String(name.dropLast(5))),
                  name == parsed.uuidString + ".json" else {
                throw CocoaError(.fileReadCorruptFile)
            }
            id = parsed
        }
        let fd = openat(folder.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              info.st_nlink == 1, info.st_size > 0, info.st_size <= 16_384 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: 16_385) ?? Data()
        guard data.count <= 16_384 else { throw CocoaError(.fileReadTooLarge) }
        let record = try JSONDecoder().decode(TrashRecoveryRecord.self, from: data)
        try record.validate()
        guard record.id == id else { throw CocoaError(.fileReadCorruptFile) }
        return record
    }

    /// Moves only an observed malformed journal entry into a private quarantine.
    /// It never follows a link or removes the retained data described by a record.
    public func quarantine(_ invalid: InvalidTrashRecoveryRecord) throws {
        try quarantine(invalid, beforeRename: {})
    }

    func quarantine(_ invalid: InvalidTrashRecoveryRecord,
                    beforeRename: () throws -> Void, afterRename: () throws -> Void = {}) throws {
        guard invalid.canQuarantine, let expected = invalid.identity,
              invalid.fileName.hasSuffix(".json"),
              let sourceID = UUID(uuidString: String(invalid.fileName.dropLast(5))) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let folder = try open()
        let directoryLock = try RecoveryDirectoryLock(folder)
        defer { withExtendedLifetime(directoryLock) {} }
        let current = try folder.item(invalid.fileName)
        guard RecoveryIdentity(current) == expected, current.st_uid == geteuid(),
              current.st_mode & S_IFMT != S_IFDIR else { throw CocoaError(.fileWriteNoPermission) }
        guard (try? read(invalid.fileName, in: folder)) == nil else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let created = mkdirat(folder.fd, ".Quarantine", 0o700) == 0
        guard created || errno == EEXIST else { throw CocoaError(.fileWriteNoPermission) }
        let quarantine = try ActionDirectory(".Quarantine", relativeTo: folder)
        if created {
            guard fchmod(quarantine.fd, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            try quarantine.clearACL()
        }
        try Self.requirePrivate(quarantine)
        defer { withExtendedLifetime((folder, quarantine)) {} }
        let name = UUID().uuidString + ".record"
        try beforeRename()
        guard renameatx_np(folder.fd, invalid.fileName, quarantine.fd, name, UInt32(RENAME_EXCL)) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        func restore(_ cause: Error) throws -> Never {
            if renameatx_np(quarantine.fd, name, folder.fd, invalid.fileName, UInt32(RENAME_EXCL)) != 0 {
                var details: [String: Any] = [NSUnderlyingErrorKey: cause,
                    "DiskAtlasRecoveryRecordID": sourceID.uuidString]
                let prefix = "Quarantine detected a changed or repaired record but could not restore its original name."
                if let retained = quarantine.verifiedItemURL(name) {
                    details[NSURLErrorKey] = retained.url
                    details[NSLocalizedDescriptionKey] = prefix + " The entry was located at “" +
                        retained.url.path.safeDisplay + "” (device " + String(retained.device) +
                        ", file ID " + String(retained.inode) + "). Keep this report and review the entry."
                } else {
                    details[NSLocalizedDescriptionKey] = prefix +
                        " Its current location could not be verified. Check the journal and its quarantine folder."
                }
                throw CocoaError(.fileWriteUnknown, userInfo: details)
            }
            throw cause
        }
        let baseline = try? quarantine.item(name)
        do { try afterRename() } catch { try restore(error) }
        let repaired = try? read(name, in: quarantine, recordID: sourceID)
        let final = try? quarantine.item(name)
        guard let baseline, let final, RecoveryIdentity(final) == expected,
              final.st_uid == geteuid(), final.st_mode & S_IFMT != S_IFDIR,
              repaired == nil,
              RecoveryIdentity(final) == RecoveryIdentity(baseline),
              final.st_size == baseline.st_size,
              final.st_mode == baseline.st_mode,
              final.st_mtimespec.tv_sec == baseline.st_mtimespec.tv_sec,
              final.st_mtimespec.tv_nsec == baseline.st_mtimespec.tv_nsec,
              final.st_ctimespec.tv_sec == baseline.st_ctimespec.tv_sec,
              final.st_ctimespec.tv_nsec == baseline.st_ctimespec.tv_nsec else {
            try restore(CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey:
                "The recovery entry changed or became valid during quarantine. It was restored to the journal. Refresh the recovery list."]))
        }
    }

    public func inspect(_ record: TrashRecoveryRecord) -> TrashRecoveryEntry {
        do {
            try record.validate()
            let stage: ActionDirectory
            let expectedItem: RecoveryIdentity
            if let saved = record.lastVerified {
                stage = try ActionDirectory(saved.directory.path)
                guard RecoveryIdentity(stage.metadata) == saved.directoryIdentity else { throw CocoaError(.fileReadUnknown) }
                expectedItem = saved.itemIdentity
            } else {
                let trash = try ActionDirectory(record.trash.path)
                guard RecoveryIdentity(trash.metadata) == record.trashIdentity else { throw CocoaError(.fileReadUnknown) }
                try Self.requirePrivate(trash)
                stage = try ActionDirectory(record.stagingName, relativeTo: trash)
                guard RecoveryIdentity(stage.metadata) == record.stagingIdentity else { throw CocoaError(.fileReadUnknown) }
                expectedItem = record.itemIdentity
            }
            try Self.requirePrivate(stage)
            guard let item = try? stage.item(record.original.lastPathComponent),
                  RecoveryIdentity(item) == expectedItem,
                  let location = stage.verifiedItemURL(record.original.lastPathComponent) else {
                throw CocoaError(.fileReadUnknown)
            }
            let detail = expectedItem == record.itemIdentity
                ? "Retained item verified. Reveal it in Finder and drag it to the desired folder."
                : "The retained entry differs from the original selection. Its recorded identity is verified. Review it in Finder before choosing where to move it."
            return TrashRecoveryEntry(record: record, verifiedURL: location.url, detail: detail)
        } catch {
            return TrashRecoveryEntry(record: record, verifiedURL: nil,
                detail: "The retained item could not be verified. The disk may be unavailable, the move may have completed, or the item may have changed. Check Trash and the source folder before dismissing this record.")
        }
    }
}

public struct InvalidTrashRecoveryRecord: Identifiable, Sendable {
    public var id: String { fileName }
    public let fileName: String
    public let canQuarantine: Bool
    fileprivate let identity: RecoveryIdentity?
}

public struct TrashRecoveryPage: Sendable {
    public var entries: [TrashRecoveryEntry] = []
    public var warnings: [String] = []
    public var invalidRecords: [InvalidTrashRecoveryRecord] = []
    public var hasMore = false

    public init(entries: [TrashRecoveryEntry] = [], warnings: [String] = [],
                invalidRecords: [InvalidTrashRecoveryRecord] = [], hasMore: Bool = false) {
        self.entries = entries
        self.warnings = warnings
        self.invalidRecords = invalidRecords
        self.hasMore = hasMore
    }
}

/// The lock serializes all access to the retained directory stream. Continuation
/// uses that same stream, never an untrusted or reopened seekdir cookie.
public final class TrashRecoveryPager: @unchecked Sendable {
    private let lock = NSLock()
    private let store: TrashRecoveryStore
    private let folder: ActionDirectory
    private var stream: UnsafeMutablePointer<DIR>?

    fileprivate init(store: TrashRecoveryStore, folder: ActionDirectory) throws {
        self.store = store
        self.folder = folder
        let fd = openat(folder.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        guard let stream = fdopendir(fd) else {
            close(fd)
            throw CocoaError(.fileReadUnknown)
        }
        self.stream = stream
    }

    deinit { if let stream { closedir(stream) } }

    public func nextPage(limit: Int = 1000) throws -> TrashRecoveryPage {
        lock.lock()
        defer { lock.unlock() }
        try store.checkCurrentDirectory()
        guard let stream else { return TrashRecoveryPage() }
        var result = TrashRecoveryPage()
        var examined = 0
        while examined < min(1000, max(1, limit)) {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                let failure = errno
                closedir(stream)
                self.stream = nil
                guard failure == 0 else { throw CocoaError(.fileReadUnknown) }
                return result
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(validatingCString: $0) }
            }
            if name == "." || name == ".." { continue }
            examined += 1
            guard let name, !name.contains("/"), !name.utf8.contains(0) else {
                result.warnings.append("An entry with invalid filename encoding was skipped.")
                continue
            }
            if name == ".Quarantine" { continue }
            do {
                let record = try store.read(name, in: folder)
                result.entries.append(store.inspect(record))
            } catch {
                let info = try? folder.item(name)
                let uuidName = name.hasSuffix(".json") && UUID(uuidString: String(name.dropLast(5))) != nil
                let safe = uuidName && info.map { $0.st_uid == geteuid() && $0.st_mode & S_IFMT != S_IFDIR } == true
                result.invalidRecords.append(InvalidTrashRecoveryRecord(fileName: name,
                    canQuarantine: safe, identity: info.map(RecoveryIdentity.init)))
                result.warnings.append("Recovery entry " + name.safeDisplay + " could not be safely read.")
            }
        }
        result.hasMore = true
        return result
    }
}
