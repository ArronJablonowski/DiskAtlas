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

public struct TrashRecoveryRecord: Codable, Identifiable, Sendable {
    public let id: UUID
    public let original: URL
    let trash: URL
    let stagingName: String
    let trashIdentity: RecoveryIdentity
    let stagingIdentity: RecoveryIdentity
    let itemIdentity: RecoveryIdentity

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
            if created { try child.clearACL() }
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

    func save(_ record: TrashRecoveryRecord) throws {
        try record.validate()
        let folder = try open()
        defer { withExtendedLifetime(folder) {} }
        let name = record.id.uuidString + ".json"
        let data = try JSONEncoder().encode(record)
        guard data.count <= 16_384 else { throw CocoaError(.fileWriteOutOfSpace) }
        let fd = openat(folder.fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        do {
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
            let syncFD = openat(folder.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard syncFD >= 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { close(syncFD) }
            guard fsync(syncFD) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            _ = unlinkat(folder.fd, name, 0)
            throw error
        }
    }

    /// Deletes only this record, never a staged file or source item.
    @discardableResult public func dismiss(_ id: UUID) -> Bool {
        guard let folder = try? open() else { return false }
        defer { withExtendedLifetime(folder) {} }
        return unlinkat(folder.fd, id.uuidString + ".json", 0) == 0
    }

    public func load() throws -> (entries: [TrashRecoveryEntry], warnings: [String]) {
        let folder = try open()
        let listing = try ScanDirectory(url: directory, parentDescriptor: AT_FDCWD, expected: folder.metadata)
        let names = try listing.names(limit: 1000)
        var warnings = names.incomplete ? ["More recovery records are available. Dismiss reviewed records and refresh to check the remaining records."] : []
        var entries: [TrashRecoveryEntry] = []
        for name in names.names.sorted() {
            guard name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))) else {
                warnings.append("An unexpected recovery record was skipped.")
                continue
            }
            do {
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
                entries.append(inspect(record))
            } catch {
                warnings.append("Recovery record " + id.uuidString + " could not be safely read.")
            }
        }
        return (entries, warnings)
    }

    public func inspect(_ record: TrashRecoveryRecord) -> TrashRecoveryEntry {
        do {
            try record.validate()
            let trash = try ActionDirectory(record.trash.path)
            guard RecoveryIdentity(trash.metadata) == record.trashIdentity else { throw CocoaError(.fileReadUnknown) }
            try Self.requirePrivate(trash)
            let stage = try ActionDirectory(record.stagingName, relativeTo: trash)
            guard RecoveryIdentity(stage.metadata) == record.stagingIdentity else { throw CocoaError(.fileReadUnknown) }
            try Self.requirePrivate(stage)
            guard let item = try? stage.item(record.original.lastPathComponent),
                  RecoveryIdentity(item) == record.itemIdentity,
                  let location = stage.verifiedItemURL(record.original.lastPathComponent) else {
                throw CocoaError(.fileReadUnknown)
            }
            return TrashRecoveryEntry(record: record, verifiedURL: location.url,
                detail: "Retained item verified. Reveal it in Finder and drag it to the desired folder.")
        } catch {
            return TrashRecoveryEntry(record: record, verifiedURL: nil,
                detail: "The retained item could not be verified. The disk may be unavailable, the move may have completed, or the item may have changed. Check Trash and the source folder before dismissing this record.")
        }
    }
}
