import Foundation

/// A file-only view of an existing scan. Sizes retain the scanner’s allocation and hard-link accounting.
public struct FileInventory: Sendable {
    public struct File: Identifiable, Sendable {
        public let url: URL
        public let extensionKey: String
        private let allocated: Int64
        private let logical: Int64

        public var id: URL { url }
        public var name: String { url.lastPathComponent }

        fileprivate init(_ node: DiskNode) {
            url = node.url
            extensionKey = node.url.pathExtension.lowercased()
            allocated = node.allocated
            logical = node.logical
        }

        public func size(_ metric: SizeMetric) -> Int64 {
            metric == .allocated ? allocated : logical
        }
    }

    public struct TypeTotal: Identifiable, Sendable {
        public let extensionKey: String
        public fileprivate(set) var count = 0
        private var allocated: Int64 = 0
        private var logical: Int64 = 0

        public var id: String { extensionKey }

        fileprivate init(extensionKey: String) {
            self.extensionKey = extensionKey
        }

        fileprivate mutating func add(_ file: File) {
            count += 1
            allocated += file.size(.allocated)
            logical += file.size(.logical)
        }

        public func size(_ metric: SizeMetric) -> Int64 {
            metric == .allocated ? allocated : logical
        }
    }

    public let files: [File]
    public let types: [TypeTotal]
    private let totals: TypeTotal

    public init(root: DiskNode) throws {
        var files: [File] = []
        files.reserveCapacity(root.fileCount)
        var groups: [String: TypeTotal] = [:]
        var totals = TypeTotal(extensionKey: "")

        func collect(_ node: DiskNode) throws {
            try Task.checkCancellation()
            if node.kind == .file {
                let file = File(node)
                files.append(file)
                groups[file.extensionKey, default: TypeTotal(extensionKey: file.extensionKey)].add(file)
                totals.add(file)
            } else if node.isDirectory {
                for child in node.children { try collect(child) }
            }
        }

        try collect(root)
        self.files = files
        self.types = Array(groups.values)
        self.totals = totals
    }

    public func size(_ metric: SizeMetric) -> Int64 {
        totals.size(metric)
    }

    /// Indices into `files`, ordered largest first. Reverse the indices to browse smallest first.
    public func rankedFiles(by metric: SizeMetric, extensionKey: String? = nil, matching query: String = "") throws -> [Int] {
        var indices: [Int]
        if extensionKey == nil && query.isEmpty {
            indices = Array(files.indices)
        } else {
            indices = []
            for index in files.indices {
                try Task.checkCancellation()
                let file = files[index]
                if (extensionKey == nil || file.extensionKey == extensionKey)
                    && (query.isEmpty || file.name.localizedStandardContains(query)) {
                    indices.append(index)
                }
            }
        }

        var comparisons = 0
        try indices.sort { left, right in
            comparisons += 1
            if comparisons.isMultiple(of: 4096) { try Task.checkCancellation() }
            return files[left].size(metric) > files[right].size(metric)
        }
        try Task.checkCancellation()
        return indices
    }
}
