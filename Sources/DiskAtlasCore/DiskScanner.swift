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

    /// Reject stale selections and paths redirected through a replaced parent.
    public func validatedTrashURL(in root: DiskNode) throws -> URL {
        try validatedActionURL(in: root)
    }

    public func validatedActionURL(in root: DiskNode) throws -> URL {
        let target = url.standardizedFileURL
        let rootURL = root.url.standardizedFileURL
        guard isLocalFileURL(url), isLocalFileURL(rootURL), target.path == url.path,
              root.path(to: self) != nil,
              rootURL.resolvingSymlinksInPath().path == rootURL.path,
              target.deletingLastPathComponent().resolvingSymlinksInPath().path == target.deletingLastPathComponent().path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        guard let ancestry = root.path(to: self) else { throw CocoaError(.fileWriteNoPermission) }
        for node in [root] + ancestry {
            let current = try readMetadata(node.url)
            guard FileIdentity(device: current.st_dev, inode: current.st_ino) == node.identity,
                  current.st_birthtimespec.tv_sec == node.creationSeconds,
                  current.st_birthtimespec.tv_nsec == node.creationNanoseconds,
                  (current.st_mode & S_IFMT == S_IFDIR) == node.isDirectory,
                  node.isDirectory || (current.st_size == node.originalSize &&
                    current.st_mtimespec.tv_sec == node.modificationSeconds &&
                    current.st_mtimespec.tv_nsec == node.modificationNanoseconds) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "This path changed since the scan. Rescan before using this item."])
            }
        }
        return target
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

/// Keep traversal anchored to opened directories while other processes rename paths.
private final class ScanDirectory {
    let descriptor: Int32

    init(url: URL, parentDescriptor: Int32, expected: stat) throws {
        let path = parentDescriptor == AT_FDCWD ? url.path : url.lastPathComponent
        let fd = Darwin.openat(parentDescriptor, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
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
            guard let name else { incomplete = true; continue }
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
                        modificationNanoseconds: metadata.st_mtimespec.tv_nsec, originalSize: metadata.st_size)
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
                        modificationNanoseconds: metadata.st_mtimespec.tv_nsec, originalSize: metadata.st_size)
    }

    private mutating func recordIssue(_ url: URL, _ message: String) {
        issueCount += 1
        if issues.count < 50 {
            issues.append(ScanIssue(url: url, message: message))
        }
    }
}
