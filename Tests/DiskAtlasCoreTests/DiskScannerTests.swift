import Darwin
import DiskAtlasCore
import Foundation
import Testing

@Suite struct DiskScannerTests {
    @Test func rejectsStaleTrashTargetsAndRedirectedParents() throws {
        try withFolder { root in
            let folder = root.appendingPathComponent("Folder", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("Selected.txt")
            try Data([1]).write(to: file)
            let scan = try DiskScanner().scan(root)
            let node = try #require(scan.root.descendant(at: file))
            #expect(try node.validatedTrashURL(in: scan.root) == file)
            #expect(scan.root.descendant(at: root) == nil)
            #expect(scan.root.descendant(at: root.appendingPathComponent("Unknown")) == nil)
            try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("Original.txt"))
            try Data([2]).write(to: file)
            #expect(throws: CocoaError.self) { try node.validatedTrashURL(in: scan.root) }
            let rescanned = try DiskScanner().scan(root)
            let replacement = try #require(rescanned.root.descendant(at: file))
            let movedFolder = root.appendingPathComponent("Moved", isDirectory: true)
            try FileManager.default.moveItem(at: folder, to: movedFolder)
            try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: movedFolder)
            #expect(throws: CocoaError.self) { try replacement.validatedTrashURL(in: rescanned.root) }
        }
    }

    @Test func refusesDirectorySymlinkSwappedDuringScan() throws {
        try withFolder { root in
            let folder = root.appendingPathComponent("Folder", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1]).write(to: folder.appendingPathComponent("Private.txt"))
            #expect(throws: (any Error).self) {
                try DiskScanner().scan(folder) { _ in
                    let moved = root.appendingPathComponent("Moved", isDirectory: true)
                    try? FileManager.default.moveItem(at: folder, to: moved)
                    try? FileManager.default.createSymbolicLink(at: folder, withDestinationURL: moved)
                }
            }
        }
    }
    @Test func countsFolderContentsAndDistinguishesSparseFileSizes() throws {
        try withFolder { root in
            let nested = root.appendingPathComponent("Nested", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            try Data(repeating: 7, count: 6_144).write(to: nested.appendingPathComponent(".hidden"))
            let sparse = root.appendingPathComponent("Sparse")
            try Data().write(to: sparse)
            let handle = try FileHandle(forWritingTo: sparse)
            try handle.truncate(atOffset: 10_000_000)
            try handle.close()

            let result = try DiskScanner().scan(root)
            let sparseNode = try #require(result.root.children.first { $0.name == "Sparse" })
            let nestedNode = try #require(result.root.children.first { $0.name == "Nested" })

            #expect(result.issueCount == 0)
            #expect(result.root.fileCount == 2)
            #expect(result.root.directoryCount == 2)
            #expect(result.root.size(.logical) == 10_006_144)
            #expect(sparseNode.size(.allocated) < sparseNode.size(.logical))
            #expect(nestedNode.children.first?.name == ".hidden")
            #expect(nestedNode.logical == 6_144)
        }
    }

    @Test func deduplicatesHardLinksAndDoesNotFollowDirectorySymlinks() throws {
        try withFolder { root in
            let original = root.appendingPathComponent("A-original")
            let hard = root.appendingPathComponent("B-hard-link")
            let symbolic = root.appendingPathComponent("C-cycle")
            try Data(repeating: 5, count: 8_192).write(to: original)
            try FileManager.default.linkItem(at: original, to: hard)
            try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: root)

            let result = try DiskScanner().scan(root)
            let shared = result.root.children.filter { $0.kind == .file }
            let link = try #require(result.root.children.first { $0.kind == .symbolicLink })

            #expect(result.root.fileCount == 3)
            #expect(shared.map(\.logical) == [8_192, 0])
            #expect(shared[0].allocated > 0)
            #expect(shared[1].allocated == 0)
            #expect(link.children.isEmpty)
            #expect(result.root.directoryCount == 1)
        }
    }

    @Test func reportsUnreadableChildAndKeepsReadableSiblings() throws {
        try withFolder { root in
            let blocked = root.appendingPathComponent("Blocked", isDirectory: true)
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
            try Data(repeating: 1, count: 32).write(to: root.appendingPathComponent("Readable"))
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }

            guard geteuid() != 0 else { return }
            let result = try DiskScanner().scan(root)
            #expect(result.issueCount == 1)
            #expect(result.issues.first?.url.lastPathComponent == "Blocked")
            #expect(result.root.fileCount == 1)
            #expect(result.root.logical == 32)
        }
    }

    @Test func rejectsFilesAndMissingRoots() throws {
        try withFolder { root in
            let file = root.appendingPathComponent("File")
            try Data().write(to: file)
            #expect(throws: CocoaError.self) { try DiskScanner().scan(file) }
            #expect(throws: NSError.self) { try DiskScanner().scan(root.appendingPathComponent("Missing")) }
        }
    }

    @Test func resolvesNestedPathsAndRejectsSiblingBranches() throws {
        try withFolder { root in
            let first = root.appendingPathComponent("A", isDirectory: true)
            let second = root.appendingPathComponent("AB", isDirectory: true)
            for folder in [first, second] {
                let nested = folder.appendingPathComponent("Child", isDirectory: true)
                try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
                try Data([1]).write(to: nested.appendingPathComponent("café %25.bin"))
            }

            let tree = try DiskScanner().scan(root).root
            let branch = try #require(tree.children.first { $0.name == "A" })
            let sibling = try #require(tree.children.first { $0.name == "AB" })
            let file = try #require(branch.children.first?.children.first)
            let siblingFile = try #require(sibling.children.first?.children.first)

            #expect(tree.path(to: file)?.map(\.name) == ["A", "Child", "café %25.bin"])
            #expect(branch.path(to: file)?.map(\.name) == ["Child", "café %25.bin"])
            #expect(branch.path(to: siblingFile) == nil)
            #expect(branch.path(to: branch) == nil)
            #expect(file.path(to: branch) == nil)
        }
    }

    @Test func scansEmptyFoldersAndWideTrees() throws {
        try withFolder { root in
            let empty = root.appendingPathComponent("Empty", isDirectory: true)
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
            for index in 0..<180 {
                try Data(repeating: 1, count: index).write(to: root.appendingPathComponent("item-\(index)"))
            }
            let result = try DiskScanner().scan(root)
            #expect(result.issueCount == 0)
            #expect(result.root.children.count == 181)
            #expect(result.root.fileCount == 180)
            #expect(result.root.logical == 16_110)
            #expect(result.root.children.first(where: { $0.url.lastPathComponent == "Empty" })?.children.isEmpty == true)
        }
    }

    @Test func removesTrashedItemsFromSnapshotAndUpdatesAncestorTotals() throws {
        try withFolder { root in
            let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
            let removedFolder = downloads.appendingPathComponent("Video", isDirectory: true)
            try FileManager.default.createDirectory(at: removedFolder, withIntermediateDirectories: true)
            let removedFile = downloads.appendingPathComponent("Archive.zip")
            try Data(repeating: 1, count: 4096).write(to: removedFile)
            try Data(repeating: 1, count: 8192).write(to: removedFolder.appendingPathComponent("Movie.mov"))
            try Data(repeating: 1, count: 512).write(to: downloads.appendingPathComponent("Video Notes.txt"))
            try Data(repeating: 1, count: 1024).write(to: root.appendingPathComponent("Guide.pdf"))

            let original = try DiskScanner().scan(root)
            let originalDownloads = try #require(original.root.children.first { $0.name == "Downloads" })
            let removed = originalDownloads.children.filter { ["Video", "Archive.zip"].contains($0.name) }
            let updated = original.removingItems(at: Set(removed.map(\.url)))
            let updatedDownloads = try #require(updated.root.path(to: originalDownloads)?.last)
            let inventory = try FileInventory(root: updated.root)

            #expect(removed.count == 2)
            #expect(updatedDownloads.children.map(\.name) == ["Video Notes.txt"])
            #expect(updatedDownloads.logical == 512)
            #expect(updated.root.logical == 1536)
            #expect(updated.root.allocated == original.root.allocated - removed.reduce(0) { $0 + $1.allocated })
            #expect(updated.root.fileCount == 2)
            #expect(updated.root.directoryCount == 2)
            #expect(Set(inventory.files.map(\.name)) == ["Video Notes.txt", "Guide.pdf"])
            #expect(original.root.fileCount == 4)
            #expect(FileManager.default.fileExists(atPath: removedFile.path))
        }
    }

    @Test func groupsFileTypesAcrossFoldersAndRanksInBothMetrics() throws {
        try withFolder { root in
            let nested = root.appendingPathComponent("Nested", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            try Data(repeating: 1, count: 8_192).write(to: root.appendingPathComponent("Guide.PDF"))
            try Data(repeating: 2, count: 2_048).write(to: nested.appendingPathComponent("Short Guide.pdf"))
            try Data().write(to: nested.appendingPathComponent(".hidden"))
            let sparse = root.appendingPathComponent("sparse.bin")
            try Data().write(to: sparse)
            let handle = try FileHandle(forWritingTo: sparse)
            try handle.truncate(atOffset: 10_000_000)
            try handle.close()
            try FileManager.default.createSymbolicLink(at: nested.appendingPathComponent("Shortcut.pdf"),
                                                       withDestinationURL: root.appendingPathComponent("Guide.PDF"))

            let scan = try DiskScanner().scan(root)
            let inventory = try FileInventory(root: scan.root)
            let pdf = try #require(inventory.types.first { $0.extensionKey == "pdf" })
            let extensionless = try #require(inventory.types.first { $0.extensionKey.isEmpty })

            #expect(inventory.files.count == 4)
            #expect(pdf.count == 2)
            #expect(pdf.size(.logical) == 10_240)
            #expect(pdf.size(.allocated) > 0)
            #expect(extensionless.count == 1)
            #expect(inventory.size(.logical) == 10_010_240)
            #expect(inventory.size(.allocated) == pdf.size(.allocated))

            let logical = try inventory.rankedFiles(by: .logical).map { inventory.files[$0].name }
            #expect(logical == ["sparse.bin", "Guide.PDF", "Short Guide.pdf", ".hidden"])
            #expect(logical.reversed().first == ".hidden")
            let allocated = try inventory.rankedFiles(by: .allocated).map { inventory.files[$0].name }
            #expect(allocated.first == "Guide.PDF")

            let filtered = try inventory.rankedFiles(by: .logical, extensionKey: "pdf", matching: "short")
            #expect(filtered.map { inventory.files[$0].name } == ["Short Guide.pdf"])
            let untyped = try inventory.rankedFiles(by: .logical, extensionKey: "")
            #expect(untyped.map { inventory.files[$0].name } == [".hidden"])
        }
    }

    @Test func inventoryKeepsEveryFileInWideRankings() throws {
        try withFolder { root in
            for index in 0..<230 {
                try Data(repeating: 1, count: index).write(to: root.appendingPathComponent("file-\(index).txt"))
            }

            let inventory = try FileInventory(root: DiskScanner().scan(root).root)
            let ranks = try inventory.rankedFiles(by: .logical)
            #expect(ranks.count == 230)
            #expect(Set(ranks).count == 230)
            #expect(ranks.first.map { inventory.files[$0].size(.logical) } == 229)
            #expect(ranks.last.map { inventory.files[$0].size(.logical) } == 0)
        }
    }

    @Test func stopsWhenCancelled() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let task = Task.detached {
            try DiskScanner().scan(root) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    private func withFolder(_ test: (URL) throws -> Void) throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try test(root)
    }

    private func makeFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }
}
