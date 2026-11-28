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

    public var id: URL { url }
    public var name: String { url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent }
    public var isDirectory: Bool { kind == .directory }

    /// The child nodes leading to a descendant, including the descendant itself.
    public func path(to descendant: DiskNode) -> [DiskNode]? {
        let prefix = url.pathComponents
        let target = descendant.url.pathComponents
        guard target.count > prefix.count, target.starts(with: prefix) else { return nil }
        var path: [DiskNode] = []
        var folder = self
        for component in target.dropFirst(prefix.count) {
            guard let child = folder.children.first(where: { $0.name == component }) else { return nil }
            path.append(child)
            folder = child
        }
        return folder.id == descendant.id ? path : nil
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
                        fileCount: files, directoryCount: directories, children: remaining)
    }
}

public struct DiskScanner: Sendable {
    public init() {}

    public func scan(
        _ url: URL,
        progress: @escaping @Sendable (ScanProgress) -> Void = { _ in }
    ) throws -> ScanResult {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let root = url.standardizedFileURL.resolvingSymlinksInPath()
        let metadata = try readMetadata(root)
        guard metadata.st_mode & S_IFMT == S_IFDIR else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "Choose a folder to scan."])
        }
        var scan = ScanTraversal(device: metadata.st_dev, progress: progress)
        let tree = try scan.visit(root, metadata: metadata, isRoot: true)
        try Task.checkCancellation()
        return ScanResult(root: tree, issueCount: scan.issueCount, issues: scan.issues)
    }
}

private struct FileIdentity: Hashable {
    let device: dev_t
    let inode: ino_t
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

private struct ScanTraversal {
    let device: dev_t
    let progress: @Sendable (ScanProgress) -> Void
    var hardLinks: Set<FileIdentity> = []
    var issueCount = 0
    var issues: [ScanIssue] = []
    var itemCount = 0
    var lastReport = ContinuousClock.now

    mutating func visit(_ url: URL, metadata: stat, isRoot: Bool = false) throws -> DiskNode {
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
        var allocated = max(0, metadata.st_blocks) * 512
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
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: url.path)
            } catch {
                if isRoot { throw error }
                recordIssue(url, error.localizedDescription)
                return DiskNode(url: url, kind: kind, allocated: allocated, logical: logical,
                                fileCount: files, directoryCount: directories, children: children)
            }
            children.reserveCapacity(names.count)
            for name in names.sorted() {
                try Task.checkCancellation()
                var childURL = url.appendingPathComponent(name, isDirectory: false)
                let childMetadata: stat
                do {
                    childMetadata = try readMetadata(childURL)
                } catch {
                    recordIssue(childURL, error.localizedDescription)
                    continue
                }
                if childMetadata.st_dev != device { continue }
                if childMetadata.st_mode & S_IFMT == S_IFDIR {
                    childURL = url.appendingPathComponent(name, isDirectory: true)
                }
                let child = try visit(childURL, metadata: childMetadata)
                children.append(child)
                allocated += child.allocated
                logical += child.logical
                files += child.fileCount
                directories += child.directoryCount
            }
        }
        return DiskNode(url: url, kind: kind, allocated: allocated, logical: logical,
                        fileCount: files, directoryCount: directories, children: children)
    }

    private mutating func recordIssue(_ url: URL, _ message: String) {
        issueCount += 1
        if issues.count < 50 {
            issues.append(ScanIssue(url: url, message: message))
        }
    }
}
