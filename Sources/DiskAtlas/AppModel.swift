import AppKit
import DiskAtlasCore
import NetFS
import SwiftUI

struct ScanLocation: Identifiable, Hashable {
    let title: String
    let url: URL
    let icon: String
    var id: URL { url }
}

struct VolumeCapacity: Equatable, Sendable {
    let total: Int64
    let free: Int64
    var used: Int64 { total - free }
    var fraction: Double { Double(used) / Double(total) }

    init?(_ url: URL) {
        guard let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
              let total = values.volumeTotalCapacity, total > 0,
              let free = values.volumeAvailableCapacity else { return nil }
        self.total = Int64(total)
        self.free = Int64(max(0, min(total, free)))
    }
}

@MainActor
final class AppModel: NSObject, ObservableObject {
    @Published private(set) var location: ScanLocation?
    @Published private(set) var result: ScanResult?
    @Published private(set) var progress: ScanProgress?
    @Published private(set) var running = false
    @Published private(set) var failure: String?
    @Published private(set) var mounted: [ScanLocation] = []
    @Published private(set) var capacity: VolumeCapacity?
    @Published private(set) var scannedVolumeCapacity: VolumeCapacity?
    @Published private(set) var recent: [ScanLocation] = []
    @Published private(set) var connecting = false
    @Published private(set) var trashing = false
    @Published private(set) var trashedPaths: Set<String> = []
    @Published private(set) var restarting = false
    @Published var showsRecovery = false
    @Published private(set) var trashFailures: [TrashFailure] = []
    @Published private(set) var recoveryEntries: [TrashRecoveryEntry] = []
    @Published private(set) var recoveryWarnings: [String] = []
    @Published private(set) var invalidRecoveryRecords: [InvalidTrashRecoveryRecord] = []
    @Published private(set) var recoveryHasMore = false
    @Published private(set) var checkingRecovery = false
    @Published private(set) var revealingRecovery = false
    @Published var message: String?

    var needsRescan: Bool { !trashedPaths.isEmpty }

    let startup: ScanLocation
    let home: ScanLocation
    private var worker: Task<(result: ScanResult, capacity: VolumeCapacity?), Error>?
    private var generation = UUID()
    private let recoveryStore: TrashRecoveryStore?
    private var recoveryRefreshPending = false
    private var recoveryPager: TrashRecoveryPager?
    private static let recentKey = "recentFolderPaths"

    init(recoveryStore: TrashRecoveryStore? = nil) {
        self.recoveryStore = recoveryStore
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        let data = URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true)
        startup = ScanLocation(
            title: (try? root.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? "Startup Disk",
            url: FileManager.default.fileExists(atPath: data.path) ? data : root,
            icon: "internaldrive"
        )
        home = ScanLocation(title: "Home Folder", url: FileManager.default.homeDirectoryForCurrentUser, icon: "house")
        super.init()
        recent = (UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []).map {
            Self.folderLocation(URL(fileURLWithPath: $0, isDirectory: true))
        }
        refreshLocations()
        refreshRecovery(notify: true)
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(mountedVolumesChanged(_:)), name: name, object: nil
            )
        }
    }

    deinit {
        worker?.cancel()
    }

    @objc private nonisolated func mountedVolumesChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.refreshLocations() }
    }

    func refreshLocations() {
        capacity = VolumeCapacity(startup.url)
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsLocalKey, .volumeIsInternalKey]
        let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []
        mounted = volumes.compactMap { url in
            guard url.path.hasPrefix("/Volumes/") else { return nil }
            let values = try? url.resourceValues(forKeys: Set(keys))
            let icon = values?.volumeIsLocal == false ? "externaldrive.connected.to.line.below" : "externaldrive"
            return ScanLocation(title: values?.volumeName ?? url.lastPathComponent, url: url, icon: icon)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Folder to Scan"
        panel.prompt = "Scan"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.scanFolder(url)
        }
    }

    func connectToServer(_ url: URL) {
        guard !connecting else { return }
        guard let url = ServerAddress.parse(url.absoluteString) else {
            message = "Enter a server address without embedded credentials, a query, or a fragment. macOS will ask you to sign in."
            return
        }
        connecting = true
        let token = generation
        var request: AsyncRequestID?
        let status = NetFSMountURLAsync(url as CFURL, nil, nil, nil, nil, nil, &request, .main) {
            [weak self] status, _, mountPoints in
            let paths = mountPoints as? [String] ?? []
            Task { @MainActor [weak self] in
                guard let self else { return }
                connecting = false
                if status == 0 {
                    refreshLocations()
                    if generation == token, let first = paths.first {
                        scanFolder(URL(fileURLWithPath: first, isDirectory: true))
                    }
                } else {
                    reportConnectionError(status)
                }
            }
        }
        if status != 0 {
            connecting = false
            reportConnectionError(status)
        }
    }

    private func reportConnectionError(_ status: Int32) {
        guard status != -128 else { return }
        let domain = status > 0 ? NSPOSIXErrorDomain : NSOSStatusErrorDomain
        let error = NSError(domain: domain, code: Int(status))
        message = "Couldn’t connect to the server. \(error.localizedDescription)"
    }

    func scanFolder(_ url: URL) {
        let folder = url.standardizedFileURL
        if folder.path == "/" {
            scan(startup)
            return
        }
        if let known = ([startup, home] + mounted).first(where: { $0.url.path == folder.path }) {
            scan(known)
            return
        }
        scan(Self.folderLocation(folder))
    }

    func scan(_ target: ScanLocation) {
        guard !trashing else { return }
        if target.icon == "folder" {
            recent.removeAll { $0.url.path == target.url.path }
            recent.insert(target, at: 0)
            recent = Array(recent.prefix(5))
            UserDefaults.standard.set(recent.map { $0.url.path }, forKey: Self.recentKey)
        }
        cancel()
        location = target
        result = nil
        scannedVolumeCapacity = nil
        trashedPaths = []
        failure = nil
        progress = nil
        running = true
        let token = generation
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let result = try DiskScanner().scan(target.url) { [weak self] update in
                Task { @MainActor [weak self] in
                    guard let self, generation == token, running else { return }
                    progress = update
                }
            }
            try Task.checkCancellation()
            return (result: result, capacity: VolumeCapacity(result.root.url))
        }
        worker = task
        Task { [weak self] in
            let outcome = await task.result
            guard let self, generation == token else { return }
            running = false
            progress = nil
            worker = nil
            switch outcome {
            case let .success(scan):
                scannedVolumeCapacity = scan.capacity
                result = scan.result
            case let .failure(error):
                failure = error.localizedDescription
            }
        }
    }

    func cancel() {
        generation = UUID()
        worker?.cancel()
        worker = nil
        running = false
        progress = nil
    }

    func showOverview() {
        guard !trashing else { return }
        cancel()
        location = nil
        result = nil
        scannedVolumeCapacity = nil
        trashedPaths = []
        failure = nil
        refreshLocations()
    }

    func reveal(_ node: DiskNode) {
        reveal(node.url)
    }

    func reveal(_ url: URL) {
        do {
            let validated = try validatedActionURL(url)
            NSWorkspace.shared.activateFileViewerSelecting([validated])
        } catch {
            message = error.localizedDescription
        }
    }

    private func validatedActionURL(_ url: URL) throws -> URL {
        guard let root = result?.root, let node = root.descendant(at: url), !wasTrashed(url) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return try node.validatedActionURL(in: root)
    }

    func openFullDiskAccess() {
        let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
        if let settings, NSWorkspace.shared.open(settings) { return }
        message = "Open System Settings, then go to Privacy & Security → Full Disk Access."
    }

    func revealApplication() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    func restart() {
        guard !restarting, !trashing else { return }
        restarting = true
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        Task {
            do {
                _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
                cancel()
                NSApplication.shared.terminate(nil)
            } catch {
                restarting = false
                message = "Couldn’t restart Disk Atlas. Quit the app and open it again in Finder."
            }
        }
    }

    func wasTrashed(_ url: URL) -> Bool {
        let path = url.path
        return trashedPaths.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    func canTrash(_ url: URL) -> Bool {
        guard !trashing, let root = result?.root, root.descendant(at: url) != nil else { return false }
        return !wasTrashed(url)
    }

    func trash(_ urls: [URL]) {
        guard let result else { return }
        let selected = Set(urls).filter(canTrash)
        let selectedPaths = Set(selected.map(\.path))
        // A selected directory already includes its descendants in the operation.
        let targets = selected.filter { url in
            var parent = url.deletingLastPathComponent()
            while parent.path != "/" {
                if selectedPaths.contains(parent.path) { return false }
                parent.deleteLastPathComponent()
            }
            return true
        }.sorted { $0.path < $1.path }
        guard !targets.isEmpty else { return }

        trashing = true
        let token = generation
        let configuredStore = recoveryStore
        let move = Task.detached(priority: .userInitiated) {
            var moved: Set<URL> = []
            var failures: [TrashFailure] = []
            for url in targets {
                do {
                    guard let node = result.root.descendant(at: url) else { throw CocoaError(.fileWriteNoPermission) }
                    try node.moveToTrash(in: result.root, recoveryStore: configuredStore)
                    moved.insert(url)
                } catch {
                    failures.append(TrashFailure(original: url, error: error))
                }
            }
            let updated = moved.isEmpty ? nil : result.removingItems(at: moved)
            return (moved, failures, updated)
        }

        Task { [weak self] in
            let (moved, failures, updated) = await move.value
            guard let self else { return }
            if generation == token, let updated {
                self.result = updated
                trashedPaths.formUnion(moved.map(\.path))
            }
            trashing = false
            if !failures.isEmpty {
                trashFailures.append(contentsOf: failures)
                showsRecovery = true
            }
            refreshRecovery()
        }
    }

    func refreshRecovery(notify: Bool = false) {
        if checkingRecovery || trashing {
            recoveryRefreshPending = true
            return
        }
        recoveryRefreshPending = false
        checkingRecovery = true
        let configuredStore = recoveryStore
        Task {
            let loaded = await Task.detached { () -> (TrashRecoveryPager?, TrashRecoveryPage) in
                do {
                    let pager = try (configuredStore ?? TrashRecoveryStore.defaultStore()).makePager()
                    return (pager, try pager.nextPage())
                } catch {
                    return (nil, TrashRecoveryPage(warnings: [
                        "Trash recovery records could not be checked. Trash moves require a private, writable recovery store."]))
                }
            }.value
            recoveryPager = loaded.0
            let page = loaded.1
            recoveryEntries = page.entries
            recoveryWarnings = page.warnings
            invalidRecoveryRecords = page.invalidRecords
            recoveryHasMore = page.hasMore
            checkingRecovery = false
            if notify, !page.entries.isEmpty || !page.warnings.isEmpty || page.hasMore { showsRecovery = true }
            if recoveryRefreshPending { refreshRecovery() }
        }
    }

    func loadMoreRecovery() {
        guard !checkingRecovery, !trashing, recoveryHasMore, let pager = recoveryPager else { return }
        checkingRecovery = true
        Task {
            let page = await Task.detached {
                do { return try pager.nextPage() }
                catch { return TrashRecoveryPage(warnings: ["The recovery list changed or could not be read. Refresh to start a new check."]) }
            }.value
            let existing = Set(recoveryEntries.map(\.id))
            recoveryEntries.append(contentsOf: page.entries.filter { !existing.contains($0.id) })
            let invalidNames = Set(invalidRecoveryRecords.map(\.id))
            invalidRecoveryRecords.append(contentsOf: page.invalidRecords.filter { !invalidNames.contains($0.id) })
            recoveryWarnings = Array(Set(recoveryWarnings + page.warnings)).sorted()
            recoveryHasMore = page.hasMore
            checkingRecovery = false
            if recoveryRefreshPending { refreshRecovery() }
        }
    }

    func quarantineRecovery(_ invalid: InvalidTrashRecoveryRecord) {
        guard !trashing, !checkingRecovery else { return }
        checkingRecovery = true
        let configuredStore = recoveryStore
        let journalURL = configuredStore?.directory ??
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Disk Atlas/Trash Recovery", isDirectory: true)
        Task {
            let failure = await Task.detached { () -> TrashFailure? in
                do {
                    try (configuredStore ?? TrashRecoveryStore.defaultStore()).quarantine(invalid)
                    return nil
                } catch {
                    return TrashFailure(original: journalURL.appendingPathComponent(invalid.fileName), error: error)
                }
            }.value
            checkingRecovery = false
            if let failure {
                trashFailures.append(failure)
                showsRecovery = true
            }
            refreshRecovery()
        }
    }

    func revealRecovery(_ record: TrashRecoveryRecord) {
        guard !trashing, !revealingRecovery else { return }
        revealingRecovery = true
        let configuredStore = recoveryStore
        Task {
            let entry = await Task.detached {
                try? (configuredStore ?? TrashRecoveryStore.defaultStore()).inspect(record)
            }.value
            revealingRecovery = false
            guard let url = entry?.verifiedURL else {
                recoveryWarnings.append("This recovery location changed or could not be verified. Refresh the recovery list.")
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func dismissRecovery(_ id: UUID) {
        guard !trashing else { return }
        guard (try? (recoveryStore ?? TrashRecoveryStore.defaultStore()).dismiss(id)) == true else {
            recoveryWarnings.append("The recovery record could not be dismissed.")
            return
        }
        refreshRecovery()
    }

    func clearTrashReport() { trashFailures = [] }

    var trashReport: String {
        trashFailures.map { failure in
            var text = failure.original.path.safeDisplay + "\n" + failure.detail.safeDisplay
            if let url = failure.recoveryURL { text += "\nRecovery location at failure: " + url.path.safeDisplay }
            if let id = failure.recoveryRecordID { text += "\nRecovery record: " + id.uuidString }
            return text
        }.joined(separator: "\n\n")
    }

    func exportTrashReport() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Disk Atlas Trash Report.txt"
        panel.begin { [weak self] response in
            guard response == .OK, let self, let url = panel.url else { return }
            do { try Data(trashReport.utf8).write(to: url, options: .atomic) }
            catch { message = "The Trash report could not be saved." }
        }
    }

    private static func folderLocation(_ url: URL) -> ScanLocation {
        ScanLocation(title: url.path == "/" ? "File System" : url.lastPathComponent, url: url, icon: "folder")
    }
}

enum StorageFormat {
    static func bytes(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file, spellsOutZero: false))
    }

    static func gigabytes(_ bytes: Int64) -> String {
        let value = Double(bytes) / 1_000_000_000
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
        if value > 0, value < 0.01 {
            return "<\(0.01.formatted(format)) GB"
        }
        return "\(value.formatted(format)) GB"
    }

    static func percent(_ fraction: Double) -> String {
        fraction.formatted(.percent.precision(.fractionLength(0...1)))
    }
}
