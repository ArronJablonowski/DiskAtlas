import Darwin
import Foundation

public enum SizeMetric: String, CaseIterable, Identifiable, Sendable {
    case allocated = "On Disk"
    case logical = "File Size"

    public var id: Self { self }
}

public struct DiskNode: Identifiable, Sendable {
    public enum Kind: Sendable { case directory, file, symbolicLink, other }

    public let url: URL
    public let kind: Kind
    public let allocated: Int64
    public let logical: Int64
    public let fileCount: Int
    public let directoryCount: Int
    public let children: [DiskNode]
    fileprivate let identity: FileIdentity
    fileprivate let creationSeconds: Int
    fileprivate let creationNanoseconds: Int
    fileprivate let modificationSeconds: Int
    fileprivate let modificationNanoseconds: Int
    fileprivate let changeSeconds: Int
    fileprivate let changeNanoseconds: Int
    fileprivate let originalSize: Int64

    public var id: URL { url }
    public var name: String { url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent }
    public var isDirectory: Bool { kind == .directory }

    public func descendant(at url: URL) -> DiskNode? {
        let prefix = self.url.pathComponents
        let components = url.pathComponents
        guard isLocalFileURL(url), url.standardizedFileURL.path == url.path,
              components.count > prefix.count, components.starts(with: prefix) else { return nil }
        var node = self
        for name in components.dropFirst(prefix.count) {
            guard let child = node.children.first(where: { $0.name.utf8.elementsEqual(name.utf8) }) else { return nil }
            node = child
        }
        return node.url.path.utf8.elementsEqual(url.path.utf8) ? node : nil
    }

    private var stale: CocoaError {
        CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey:
            "This path changed since the scan. Rescan before using this item."])
    }

    private func matches(_ metadata: stat, afterRename: Bool = false) -> Bool {
        guard FileIdentity(device: metadata.st_dev, inode: metadata.st_ino) == identity,
              metadata.st_birthtimespec.tv_sec == creationSeconds,
              metadata.st_birthtimespec.tv_nsec == creationNanoseconds,
              (metadata.st_mode & S_IFMT == S_IFDIR) == isDirectory else { return false }
        // Sibling moves change ancestor timestamps. A rename also changes the target's ctime.
        return isDirectory || (metadata.st_size == originalSize &&
            metadata.st_mtimespec.tv_sec == modificationSeconds &&
            metadata.st_mtimespec.tv_nsec == modificationNanoseconds &&
            (afterRename || (metadata.st_ctimespec.tv_sec == changeSeconds &&
                             metadata.st_ctimespec.tv_nsec == changeNanoseconds)))
    }

    private func pinnedParent(in root: DiskNode) throws -> ActionDirectory {
        guard isLocalFileURL(url), isLocalFileURL(root.url),
              let ancestry = root.path(to: self) else { throw CocoaError(.fileWriteNoPermission) }
        var parent = try ActionDirectory(root.url.path)
        guard root.matches(parent.metadata) else { throw stale }
        for folder in ancestry.dropLast() {
            parent = try ActionDirectory(folder.name, relativeTo: parent)
            guard folder.matches(parent.metadata) else { throw stale }
        }
        return parent
    }

    public func validatedActionURL(in root: DiskNode) throws -> URL {
        let parent = try pinnedParent(in: root)
        guard matches(try parent.item(name)) else { throw stale }
        return url
    }

    public func moveToTrash(in root: DiskNode, recoveryStore: TrashRecoveryStore? = nil) throws {
        let trash = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
            appropriateFor: url.deletingLastPathComponent(), create: false)
        try moveToTrash(in: root, destination: trash, recoveryStore: recoveryStore ?? TrashRecoveryStore.defaultStore())
    }

    // Verify in a private staging directory before publishing an entry in Trash.
    func moveToTrash(in root: DiskNode, destination: URL,
                     recoveryStore: TrashRecoveryStore? = nil,
                     afterJournal: () throws -> Void = {},
                     beforeRename: () throws -> Void = {},
                     afterStaging: () throws -> Void = {}) throws {
        let parent = try pinnedParent(in: root)
        let trash = try ActionDirectory(destination.path)
        defer { withExtendedLifetime((parent, trash)) {} }
        guard trash.metadata.st_uid == geteuid(), trash.metadata.st_mode & 0o077 == 0,
              trash.metadata.st_dev == identity.device,
              parent.metadata.st_dev == identity.device,
              parent.metadata.st_ino != trash.metadata.st_ino,
              !url.path.hasPrefix(destination.path + "/") else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try trash.requirePrivateACL()
        let stagingName = ".DiskAtlas-Recovery-" + UUID().uuidString
        guard mkdirat(trash.fd, stagingName, 0o700) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let staging = try ActionDirectory(stagingName, relativeTo: trash)
        defer {
            // Never remove a replacement directory that now occupies this name.
            if let current = try? trash.item(stagingName),
               current.st_dev == staging.metadata.st_dev, current.st_ino == staging.metadata.st_ino {
                _ = unlinkat(trash.fd, stagingName, AT_REMOVEDIR)
            }
            withExtendedLifetime(staging) {}
        }
        guard staging.metadata.st_uid == geteuid(), staging.metadata.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        guard fchmod(staging.fd, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        try staging.clearACL()
        try staging.requirePrivateACL()
        let source = try parent.item(name)
        guard matches(source), source.st_ctimespec.tv_sec == changeSeconds,
              source.st_ctimespec.tv_nsec == changeNanoseconds else { throw stale }
        let record = TrashRecoveryRecord(original: url, trash: destination, stagingName: stagingName,
            trashInfo: trash.metadata, stagingInfo: staging.metadata, itemInfo: source)
        try recoveryStore?.requireUnrelatedSource(parent: parent, source: source)
        try recoveryStore?.save(record)
        do {
            try afterJournal()
            // Journal flushing can take time. Recheck the source just before moving it.
            let current = try parent.item(name)
            try recoveryStore?.requireUnrelatedSource(parent: parent, source: current)
            guard matches(current),
                  current.st_ctimespec.tv_sec == changeSeconds,
                  current.st_ctimespec.tv_nsec == changeNanoseconds else { throw stale }
            try beforeRename()
        } catch {
            recoveryStore?.dismiss(record.id)
            throw error
        }
        guard renameatx_np(parent.fd, name, staging.fd, name, UInt32(RENAME_EXCL)) == 0 else {
            let failure = errno
            recoveryStore?.dismiss(record.id)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure))
        }

        func restore(_ error: Error) throws -> Never {
            if renameatx_np(staging.fd, name, parent.fd, name, UInt32(RENAME_EXCL)) != 0 {
                var details: [String: Any] = [NSUnderlyingErrorKey: error]
                if recoveryStore != nil { details["DiskAtlasRecoveryRecordID"] = record.id.uuidString }
                if let recovery = staging.verifiedItemURL(name) {
                    details[NSURLErrorKey] = recovery.url
                    do {
                        try recoveryStore?.remember(record, location: recovery.url,
                            device: recovery.device, inode: recovery.inode)
                    } catch {
                        details["DiskAtlasRecoveryUpdateWarning"] =
                            "The current recovery location could not be saved. Keep this failure report."
                    }
                    details[NSLocalizedDescriptionKey] =
                        "The move could not be completed or restored. The item was located at “\(recovery.url.path.safeDisplay)” (device \(recovery.device), file ID \(recovery.inode)). Use Finder’s Go to Folder to recover it, then rescan."
                } else {
                    details[NSLocalizedDescriptionKey] =
                        "The move could not be completed or restored, and the item’s current location could not be verified. Check Trash and the source folder before trying again."
                }
                if let warning = details["DiskAtlasRecoveryUpdateWarning"] as? String,
                   let description = details[NSLocalizedDescriptionKey] as? String {
                    details[NSLocalizedDescriptionKey] = description + " " + warning
                }
                throw CocoaError(.fileWriteUnknown, userInfo: details)
            }
            recoveryStore?.dismiss(record.id)
            throw error
        }

        guard let stagedVersion = try? staging.item(name), matches(stagedVersion, afterRename: true) else {
            try restore(stale)
        }
        do { try afterStaging() } catch { try restore(error) }
        var target = name
        for attempt in 0..<3 {
            guard let moved = try? staging.item(name), matches(moved, afterRename: true),
                  moved.st_ctimespec.tv_sec == stagedVersion.st_ctimespec.tv_sec,
                  moved.st_ctimespec.tv_nsec == stagedVersion.st_ctimespec.tv_nsec else {
                try restore(stale)
            }
            if renameatx_np(staging.fd, name, trash.fd, target, UInt32(RENAME_EXCL)) == 0 {
                recoveryStore?.dismiss(record.id)
                return
            }
            let error = errno
            guard error == EEXIST, attempt < 2 else {
                try restore(NSError(domain: NSPOSIXErrorDomain, code: Int(error)))
            }
            let suffix = url.pathExtension
            let token = UUID().uuidString
            let stem = url.deletingPathExtension().lastPathComponent
            target = (stem.utf8.count <= 140 ? stem : "Disk Atlas") + " " + token
            if !suffix.isEmpty && suffix.utf8.count < 64 { target += "." + suffix }
        }
    }

    /// The child nodes leading to a descendant, including the descendant itself.
    public func path(to descendant: DiskNode) -> [DiskNode]? {
        let prefix = url.pathComponents
        let target = descendant.url.pathComponents
        guard target.count > prefix.count, target.starts(with: prefix) else { return nil }
        var path: [DiskNode] = []
        var folder = self
        for component in target.dropFirst(prefix.count) {
            guard let child = folder.children.first(where: { $0.name.utf8.elementsEqual(component.utf8) }) else { return nil }
            path.append(child)
            folder = child
        }
        return folder.url.path.utf8.elementsEqual(descendant.url.path.utf8) ? path : nil
    }

    public func size(_ metric: SizeMetric) -> Int64 {
        switch metric {
        case .allocated: allocated
        case .logical: logical
        }
    }
}

public struct ScanIssue: Sendable {
    public let url: URL
    public let message: String
}

public struct ScanProgress: Sendable {
    public let itemCount: Int
    public let folder: URL
}

public struct ScanResult: Sendable {
    public let root: DiskNode
    public let issueCount: Int
    public let issues: [ScanIssue]

    /// Updates the existing snapshot after items are moved to Trash.
    public func removingItems(at urls: Set<URL>) -> ScanResult {
        let rootPath = root.url.path
        let prefix = rootPath == "/" ? rootPath : rootPath + "/"
        var removed: Set<String> = []
        var affectedFolders: Set<String> = []
        for url in urls where url.path != rootPath && url.path.hasPrefix(prefix) {
            removed.insert(url.path)
            var parent = url.deletingLastPathComponent()
            while affectedFolders.insert(parent.path).inserted && parent.path != rootPath {
                parent.deleteLastPathComponent()
            }
        }
        return ScanResult(root: root.removingItems(removed, in: affectedFolders),
                          issueCount: issueCount, issues: issues)
    }
}

private extension DiskNode {
    func removingItems(_ removed: Set<String>, in affectedFolders: Set<String>) -> DiskNode {
        guard affectedFolders.contains(url.path) else { return self }
        var allocated = self.allocated
        var logical = self.logical
        var files = fileCount
        var directories = directoryCount
        var remaining: [DiskNode] = []
        remaining.reserveCapacity(children.count)

        // Retain each folder's own allocation and reuse untouched subtrees.
        for child in children {
            let path = child.url.path
            if removed.contains(path) {
                allocated -= child.allocated
                logical -= child.logical
                files -= child.fileCount
                directories -= child.directoryCount
            } else if affectedFolders.contains(path) {
                let updated = child.removingItems(removed, in: affectedFolders)
                allocated -= child.allocated - updated.allocated
                logical -= child.logical - updated.logical
                files -= child.fileCount - updated.fileCount
                directories -= child.directoryCount - updated.directoryCount
                remaining.append(updated)
            } else {
                remaining.append(child)
            }
        }
        return DiskNode(url: url, kind: kind, allocated: allocated, logical: logical,
                        fileCount: files, directoryCount: directories, children: remaining, identity: identity,
                        creationSeconds: creationSeconds, creationNanoseconds: creationNanoseconds,
                        modificationSeconds: modificationSeconds, modificationNanoseconds: modificationNanoseconds,
                        changeSeconds: changeSeconds, changeNanoseconds: changeNanoseconds,
                        originalSize: originalSize)
    }
}

public struct DiskScanner: Sendable {
    public let maximumItems: Int
    public let maximumDirectoryEntries: Int

    public init(maximumItems: Int = 5_000_000, maximumDirectoryEntries: Int = 100_000) {
        self.maximumItems = max(1, maximumItems)
        self.maximumDirectoryEntries = max(1, maximumDirectoryEntries)
    }

    public func scan(
        _ url: URL,
        progress: @escaping @Sendable (ScanProgress) -> Void = { _ in }
    ) throws -> ScanResult {
        guard isLocalFileURL(url) else { throw CocoaError(.fileReadUnsupportedScheme) }
        let root = url.standardizedFileURL.resolvingSymlinksInPath()
        let metadata = try readMetadata(root)
        guard metadata.st_mode & S_IFMT == S_IFDIR else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "Choose a folder to scan."])
        }
        var scan = ScanTraversal(device: metadata.st_dev, maximumItems: maximumItems, maximumDirectoryEntries: maximumDirectoryEntries, progress: progress)
        let tree = try scan.visit(root, metadata: metadata, isRoot: true)
        try Task.checkCancellation()
        return ScanResult(root: tree, issueCount: scan.issueCount, issues: scan.issues)
    }
}

fileprivate struct FileIdentity: Hashable, Sendable {
    let device: dev_t
    let inode: ino_t
}

private func isLocalFileURL(_ url: URL) -> Bool {
    url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost")
        && !url.path.utf8.contains(0)
}

enum StorageArithmetic {
    static func adding(_ left: Int64, _ right: Int64) throws -> Int64 {
        let (sum, overflow) = left.addingReportingOverflow(right)
        guard left >= 0, right >= 0, !overflow else { throw CocoaError(.fileReadTooLarge) }
        return sum
    }

    static func allocatedBytes(blocks: Int64) throws -> Int64 {
        let blocks = max(0, blocks)
        guard blocks <= Int64.max / 512 else { throw CocoaError(.fileReadTooLarge) }
        return blocks * 512
    }
}

private func readMetadata(_ url: URL) throws -> stat {
    var metadata = stat()
    let result = url.withUnsafeFileSystemRepresentation { path in
        guard let path else { return EINVAL }
        return lstat(path, &metadata) == 0 ? 0 : errno
    }
    if result != 0 {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(result), userInfo: [NSURLErrorKey: url])
    }
    return metadata
}

// Foundation can preserve /var in resolved URLs. Expand macOS system aliases
// explicitly so the kernel can still reject symlinks anywhere in the path.
private func directoryPath(_ path: String) -> String {
    for alias in ["/var", "/tmp", "/etc"] where path == alias || path.hasPrefix(alias + "/") {
        return "/private" + path
    }
    return path
}

final class ActionDirectory {
    let fd: Int32
    let metadata: stat

    init(_ path: String, relativeTo parent: ActionDirectory? = nil) throws {
        let descriptor = withExtendedLifetime(parent) {
            Darwin.openat(parent?.fd ?? AT_FDCWD, parent == nil ? directoryPath(path) : path,
                          O_SEARCH | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoPermission) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            close(descriptor)
            throw CocoaError(.fileReadUnknown)
        }
        fd = descriptor
        metadata = info
    }

    deinit { close(fd) }

    /// Resolve the directory's current path and reopen it without symlinks.
    /// Return a location only when both directory and leaf still match the handles.
    func verifiedItemURL(_ name: String) -> (url: URL, device: dev_t, inode: ino_t)? {
        guard let expected = try? item(name) else { return nil }
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let status = bytes.withUnsafeMutableBufferPointer {
            fcntl(fd, F_GETPATH, $0.baseAddress!)
        }
        guard status == 0,
              let path = bytes.withUnsafeBufferPointer({ String(validatingCString: $0.baseAddress!) }),
              path.hasPrefix("/"),
              let reopened = try? ActionDirectory(path),
              reopened.metadata.st_dev == metadata.st_dev,
              reopened.metadata.st_ino == metadata.st_ino,
              reopened.metadata.st_birthtimespec.tv_sec == metadata.st_birthtimespec.tv_sec,
              reopened.metadata.st_birthtimespec.tv_nsec == metadata.st_birthtimespec.tv_nsec,
              let actual = try? reopened.item(name),
              actual.st_dev == expected.st_dev, actual.st_ino == expected.st_ino,
              actual.st_birthtimespec.tv_sec == expected.st_birthtimespec.tv_sec,
              actual.st_birthtimespec.tv_nsec == expected.st_birthtimespec.tv_nsec else { return nil }
        return (URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(name),
                actual.st_dev, actual.st_ino)
    }

    func requirePrivateACL() throws {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            // Darwin uses ENOENT when this open descriptor has no extended ACL.
            if errno == ENOENT { return }
            throw CocoaError(.fileReadNoPermission)
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        var selector = Int32(ACL_FIRST_ENTRY.rawValue)
        while acl_get_entry(acl, selector, &entry) == 0 {
            var tag = ACL_UNDEFINED_TAG
            guard let entry, acl_get_tag_type(entry, &tag) == 0,
                  tag == ACL_EXTENDED_DENY else {
                throw CocoaError(.fileWriteNoPermission, userInfo: [NSLocalizedDescriptionKey:
                    "Trash has access permissions that Disk Atlas cannot safely use. Move this item using Finder."])
            }
            selector = Int32(ACL_NEXT_ENTRY.rawValue)
        }
        // Darwin reports EINVAL at the end of ACL enumeration.
        guard errno == EINVAL else { throw CocoaError(.fileReadNoPermission) }
    }

    func clearACL() throws { try Self.clearACL(fd) }

    static func clearACL(_ descriptor: Int32) throws {
        guard let acl = acl_init(0) else { throw CocoaError(.fileWriteNoPermission) }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard acl_set_fd_np(descriptor, acl, ACL_TYPE_EXTENDED) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    func item(_ name: String) throws -> stat {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return info
    }
}

/// Keep traversal anchored to opened directories while other processes rename paths.
final class ScanDirectory {
    let descriptor: Int32

    init(url: URL, parentDescriptor: Int32, expected: stat) throws {
        let path = parentDescriptor == AT_FDCWD ? directoryPath(url.path) : url.lastPathComponent
        let fd = Darwin.openat(parentDescriptor, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var actual = stat()
        guard fstat(fd, &actual) == 0, actual.st_dev == expected.st_dev, actual.st_ino == expected.st_ino else {
            close(fd)
            throw CocoaError(.fileReadUnknown)
        }
        descriptor = fd
    }

    deinit { close(descriptor) }

    func metadata(_ name: String) throws -> stat {
        var value = stat()
        guard fstatat(descriptor, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return value
    }

    func names(limit: Int) throws -> (names: [String], incomplete: Bool) {
        let duplicate = dup(descriptor)
        guard duplicate >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard let stream = fdopendir(duplicate) else {
            let error = errno
            close(duplicate)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
        }
        defer { closedir(stream) }
        var names: [String] = []
        var incomplete = false
        var examined = 0
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(validatingCString: $0) }
            }
            if name == "." || name == ".." { continue }
            guard examined < limit else { incomplete = true; break }
            examined += 1
            guard let name, !name.isEmpty, !name.contains("/") else {
                incomplete = true
                continue
            }
            names.append(name)
        }
        return (names, incomplete)
    }
}

private struct ScanTraversal {
    let device: dev_t
    let maximumItems: Int
    let maximumDirectoryEntries: Int
    let progress: @Sendable (ScanProgress) -> Void
    var hardLinks: Set<FileIdentity> = []
    var issueCount = 0
    var issues: [ScanIssue] = []
    var itemCount = 0
    var lastReport = ContinuousClock.now

    mutating func visit(_ url: URL, metadata: stat, parentDescriptor: Int32 = AT_FDCWD, isRoot: Bool = false) throws -> DiskNode {
        try Task.checkCancellation()
        itemCount += 1
        let now = ContinuousClock.now
        if isRoot || now - lastReport >= .milliseconds(160) {
            lastReport = now
            progress(ScanProgress(
                itemCount: itemCount,
                folder: metadata.st_mode & S_IFMT == S_IFDIR ? url : url.deletingLastPathComponent()
            ))
        }

        let kind: DiskNode.Kind
        switch metadata.st_mode & S_IFMT {
        case S_IFDIR: kind = .directory
        case S_IFREG: kind = .file
        case S_IFLNK: kind = .symbolicLink
        default: kind = .other
        }
        var allocated = try StorageArithmetic.allocatedBytes(blocks: metadata.st_blocks)
        var logical = kind == .directory ? 0 : max(0, metadata.st_size)

        if kind != .directory && metadata.st_nlink > 1 {
            let identity = FileIdentity(device: metadata.st_dev, inode: metadata.st_ino)
            if !hardLinks.insert(identity).inserted {
                allocated = 0
                logical = 0
            }
        }

        var children: [DiskNode] = []
        var files = kind == .directory ? 0 : 1
        var directories = kind == .directory ? 1 : 0
        if kind == .directory {
            let directory: ScanDirectory
            let names: [String]
            do {
                directory = try ScanDirectory(url: url, parentDescriptor: parentDescriptor, expected: metadata)
                let entries = try directory.names(limit: min(maximumDirectoryEntries, max(1, maximumItems - itemCount)))
                names = entries.names
                if entries.incomplete { recordIssue(url, "Some entries were skipped because of scan limits or invalid filename encoding.") }
            } catch {
                if isRoot { throw error }
                recordIssue(url, error.localizedDescription)
                return DiskNode(url: url, kind: kind, allocated: allocated, logical: logical,
                                fileCount: files, directoryCount: directories, children: children,
                        identity: FileIdentity(device: metadata.st_dev, inode: metadata.st_ino),
                        creationSeconds: metadata.st_birthtimespec.tv_sec,
                        creationNanoseconds: metadata.st_birthtimespec.tv_nsec,
                        modificationSeconds: metadata.st_mtimespec.tv_sec,
                        modificationNanoseconds: metadata.st_mtimespec.tv_nsec,
                        changeSeconds: metadata.st_ctimespec.tv_sec,
                        changeNanoseconds: metadata.st_ctimespec.tv_nsec, originalSize: metadata.st_size)
            }
            children.reserveCapacity(names.count)
            for name in names.sorted() {
                try Task.checkCancellation()
                guard itemCount < maximumItems else {
                    recordIssue(url, "The scan item limit was reached. Results are incomplete.")
                    break
                }
                var childURL = url.appendingPathComponent(name, isDirectory: false)
                let childMetadata: stat
                do {
                    childMetadata = try directory.metadata(name)
                } catch {
                    recordIssue(childURL, error.localizedDescription)
                    continue
                }
                if childMetadata.st_dev != device { continue }
                if childMetadata.st_mode & S_IFMT == S_IFDIR && childURL.pathComponents.count > 256 {
                    recordIssue(childURL, "Directory nesting exceeds the safe scan limit.")
                    continue
                }
                if childMetadata.st_mode & S_IFMT == S_IFDIR {
                    childURL = url.appendingPathComponent(name, isDirectory: true)
                }
                let child = try visit(childURL, metadata: childMetadata, parentDescriptor: directory.descriptor)
                children.append(child)
                allocated = try StorageArithmetic.adding(allocated, child.allocated)
                logical = try StorageArithmetic.adding(logical, child.logical)
                files += child.fileCount
                directories += child.directoryCount
            }
        }
        return DiskNode(url: url, kind: kind, allocated: allocated, logical: logical,
                        fileCount: files, directoryCount: directories, children: children,
                        identity: FileIdentity(device: metadata.st_dev, inode: metadata.st_ino),
                        creationSeconds: metadata.st_birthtimespec.tv_sec,
                        creationNanoseconds: metadata.st_birthtimespec.tv_nsec,
                        modificationSeconds: metadata.st_mtimespec.tv_sec,
                        modificationNanoseconds: metadata.st_mtimespec.tv_nsec,
                        changeSeconds: metadata.st_ctimespec.tv_sec,
                        changeNanoseconds: metadata.st_ctimespec.tv_nsec, originalSize: metadata.st_size)
    }

    private mutating func recordIssue(_ url: URL, _ message: String) {
        issueCount += 1
        if issues.count < 50 {
            issues.append(ScanIssue(url: url, message: message))
        }
    }
}
