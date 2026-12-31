import AppKit
import DiskAtlasCore
import SwiftUI
import UniformTypeIdentifiers

enum ResultsMode: String, CaseIterable, Identifiable {
    case tree = "Folder Tree"
    case types = "File Types"
    case largest = "Largest Files"

    var id: Self { self }
}

struct FileAnalysisView: View {
    private struct Snapshot {
        let inventory: FileInventory
        let trashedPaths: Set<String>
    }

    let folder: DiskNode
    let metric: SizeMetric
    @ObservedObject var model: AppModel
    @Binding var mode: ResultsMode
    let requestTrash: ([URL]) -> Void
    @ViewState private var snapshot: Snapshot?
    @ViewState private var selectedType: String?

    var body: some View {
        Group {
            if let snapshot {
                let ready = snapshot.trashedPaths == model.trashedPaths
                let inventory = snapshot.inventory
                if ready && inventory.files.isEmpty {
                    ContentUnavailableView("No Files", systemImage: "doc",
                                           description: Text("This folder has no regular files in the scan."))
                } else if mode == .largest {
                    RankedFilesView(inventory: inventory, metric: metric,
                                    inventoryVersion: snapshot.trashedPaths, updating: !ready,
                                    selectedType: $selectedType, model: model, requestTrash: requestTrash)
                } else if ready {
                    fileTypes(inventory)
                } else {
                    ProgressView("Updating file details…")
                }
            } else {
                ProgressView("Preparing file details…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: model.trashedPaths) {
            let trashedPaths = model.trashedPaths
            let root = folder
            let inventory = try? await withThrowingTaskGroup(of: FileInventory.self) { group in
                group.addTask { try FileInventory(root: root) }
                return try await group.next()
            }
            if !Task.isCancelled, let inventory {
                snapshot = Snapshot(inventory: inventory, trashedPaths: trashedPaths)
            }
        }
    }

    private func fileTypes(_ inventory: FileInventory) -> some View {
        let types = inventory.types.sorted {
            let left = $0.size(metric)
            let right = $1.size(metric)
            return left == right ? $0.extensionKey < $1.extensionKey : left > right
        }
        let total = inventory.size(metric)
        return VStack(spacing: 0) {
            HStack {
                Text("File Types").font(.headline)
                Spacer()
                Text("\(fileCountLabel(inventory.files.count)) · \(StorageFormat.bytes(total))")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .frame(height: 42)
            Divider()
            HStack {
                Text("Type")
                Spacer()
                Text("Files").frame(width: 86, alignment: .trailing)
                Text("Total Size").frame(width: 100, alignment: .trailing)
                Text("Share").frame(width: 70, alignment: .trailing)
                Spacer().frame(width: 14)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .frame(height: 28)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(types) { type in
                        Button {
                            selectedType = type.extensionKey
                            mode = .largest
                        } label: {
                            let bytes = type.size(metric)
                            let share = total > 0 ? Double(bytes) / Double(total) : 0
                            HStack {
                                Text(typeTitle(type.extensionKey)).fontWeight(.medium).lineLimit(1)
                                if let description = typeDescription(type.extensionKey) {
                                    Text(description).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text(type.count.formatted()).frame(width: 86, alignment: .trailing)
                                Text(StorageFormat.bytes(bytes)).frame(width: 100, alignment: .trailing)
                                Text(StorageFormat.percent(share)).foregroundStyle(.secondary)
                                    .frame(width: 70, alignment: .trailing)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 14)
                            }
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .padding(.horizontal, 14)
                            .frame(height: 33)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Browse files of this type")
                        rowDivider
                    }
                }
            }
        }
    }
}

private struct RankedFilesView: View {
    private struct Request: Equatable {
        let metric: SizeMetric
        let type: String?
        let query: String
        let inventoryVersion: Set<String>
    }

    private struct Ranking {
        let request: Request
        let indices: [Int]
    }

    private enum Order: String, CaseIterable, Identifiable {
        case largest = "Largest First"
        case smallest = "Smallest First"
        var id: Self { self }
    }

    let inventory: FileInventory
    let metric: SizeMetric
    let inventoryVersion: Set<String>
    let updating: Bool
    @Binding var selectedType: String?
    @ObservedObject var model: AppModel
    let requestTrash: ([URL]) -> Void
    @Environment(\.atlasStyle) private var style
    @AppStorage(TrashIconPreference.largestFiles) private var showTrashIcons = true

    @ViewState private var query = ""
    @ViewState private var order = Order.largest
    @ViewState private var ranking: Ranking?
    @ViewState private var page = 0
    @ViewState private var selectedURLs: Set<URL> = []
    @ViewState private var selectionAnchor: URL?

    private let pageSize = 200
    private var request: Request {
        Request(metric: metric, type: selectedType, query: query.trimmingCharacters(in: .whitespacesAndNewlines),
                inventoryVersion: inventoryVersion)
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if updating {
                ProgressView("Updating file details…").frame(maxHeight: .infinity)
            } else if let ranking, ranking.request == request {
                if ranking.indices.isEmpty {
                    ContentUnavailableView("No Matching Files", systemImage: "magnifyingglass")
                } else {
                    list(ranking.indices)
                }
            } else {
                ProgressView("Ranking files…").frame(maxHeight: .infinity)
            }
            if !selectedURLs.isEmpty {
                Divider()
                selectionBar
            }
        }
        .task(id: request) {
            ranking = nil
            page = 0
            let request = request
            do {
                let snapshot = try await withThrowingTaskGroup(of: [Int].self) { group in
                    group.addTask {
                        try inventory.rankedFiles(by: request.metric, extensionKey: request.type,
                                                  matching: request.query)
                    }
                    return try await group.next()
                }
                if !Task.isCancelled, let snapshot {
                    ranking = Ranking(request: request, indices: snapshot)
                }
            } catch {
                // SwiftUI cancels this work when the inputs change or the view closes.
            }
        }
        .onChange(of: order) { _, _ in page = 0 }
        .onChange(of: model.trashedPaths) { _, _ in
            selectedURLs = selectedURLs.filter { !model.wasTrashed($0) }
            if let selectionAnchor, model.wasTrashed(selectionAnchor) {
                self.selectionAnchor = nil
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Filter files by name", text: $query)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .accessibilityLabel("Filter files by name")
            if let selectedType {
                Button {
                    self.selectedType = nil
                } label: {
                    Label(typeTitle(selectedType), systemImage: "xmark.circle")
                }
                .help("Clear file type filter")
                .accessibilityLabel("Clear \(typeTitle(selectedType)) filter")
            }
            Picker("File Order", selection: $order) {
                ForEach(Order.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .frame(height: 42)
    }

    private var selectionBar: some View {
        HStack(spacing: 10) {
            Text("\(selectedURLs.count.formatted()) selected")
                .font(.system(size: 12, weight: .medium))
                .accessibilityAddTraits(.updatesFrequently)
            Button("Clear Selection") {
                selectedURLs.removeAll()
                selectionAnchor = nil
            }
                .buttonStyle(.borderless)
                .disabled(model.trashing)
            Spacer()
            Button("Move Selected to Trash…", role: .destructive) {
                let urls = selectedURLs.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                requestTrash(urls)
            }
            .keyboardShortcut(.delete, modifiers: .command)
            .help("Move selected files to Trash (⌘Delete)")
            .disabled(model.trashing)
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    private func list(_ ranking: [Int]) -> some View {
        let start = min(page * pageSize, ranking.count - 1)
        let end = min(start + pageSize, ranking.count)
        return VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(start..<end, id: \.self) { position in
                        let index = order == .largest ? position : ranking.count - position - 1
                        let file = inventory.files[ranking[index]]
                        row(file) { select(file.url, rank: index, in: ranking) }
                        rowDivider
                    }
                }
            }
            .id("\(order.rawValue)-\(page)")
            Divider()
            HStack(spacing: 10) {
                Text(start == 0 && end == ranking.count
                     ? fileCountLabel(ranking.count)
                     : "\((start + 1).formatted())–\(end.formatted()) of \(fileCountLabel(ranking.count))")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button {
                    page -= 1
                } label: {
                    Label("Previous Page", systemImage: "chevron.left").labelStyle(.iconOnly)
                }
                .disabled(start == 0)
                .help("Previous Page")
                Button {
                    page += 1
                } label: {
                    Label("Next Page", systemImage: "chevron.right").labelStyle(.iconOnly)
                }
                .disabled(end == ranking.count)
                .help("Next Page")
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
        }
    }

    private func select(_ url: URL, rank: Int, in ranking: [Int]) {
        guard model.canTrash(url) else { return }
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        if flags.contains(.shift),
           let selectionAnchor,
           let anchor = ranking.firstIndex(where: { inventory.files[$0].url == selectionAnchor }) {
            let range = min(anchor, rank)...max(anchor, rank)
            let files = ranking[range].lazy.map { inventory.files[$0].url }
                .filter { !model.wasTrashed($0) }
            if flags.contains(.command) {
                selectedURLs.formUnion(files)
            } else {
                selectedURLs = Set(files)
            }
            return
        }

        selectionAnchor = url
        if flags.contains(.command) {
            if !selectedURLs.insert(url).inserted { selectedURLs.remove(url) }
        } else {
            selectedURLs = [url]
        }
    }

    private func row(_ file: FileInventory.File, select: @escaping () -> Void) -> some View {
        let isSelected = selectedURLs.contains(file.url)
        let canTrash = model.canTrash(file.url)
        return HStack(spacing: 10) {
            Toggle("Select \(file.name.safeDisplay)", isOn: Binding(
                get: { selectedURLs.contains(file.url) },
                set: { selected in
                    selectionAnchor = file.url
                    if selected {
                        selectedURLs.insert(file.url)
                    } else {
                        selectedURLs.remove(file.url)
                    }
                }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(!canTrash)
            Button(action: select) {
                HStack(spacing: 10) {
                    Image(systemName: "doc").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.name.safeDisplay).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(file.url.deletingLastPathComponent().path.safeDisplay)
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Text(StorageFormat.bytes(file.size(metric))).monospacedDigit()
                        .frame(width: 100, alignment: .trailing)
                }
                .frame(height: 43)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .disabled(!canTrash)
            Button {
                model.reveal(file.url)
            } label: {
                Label("Reveal \(file.name.safeDisplay) in Finder", systemImage: "folder")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help("Reveal in Finder")
            if showTrashIcons {
                Button {
                    requestTrash([file.url])
                } label: {
                    Label("Move \(file.name.safeDisplay) to Trash", systemImage: "trash").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Move to Trash…")
                .disabled(!canTrash)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 14)
        .frame(height: 43)
        .background(isSelected ? style.sidebarSelection : .clear)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Reveal in Finder") { model.reveal(file.url) }
            Button(file.url.path.containsHiddenControls ? "Copy Path (Shell-Quoted)" : "Copy Path") {
                NSPasteboard.general.clearContents()
                let path = file.url.path
                NSPasteboard.general.setString(path.containsHiddenControls ? path.shellQuotedPath : path, forType: .string)
            }
            Button("Copy Shell-Quoted Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.url.path.shellQuotedPath, forType: .string)
            }
            Divider()
            Button("Move to Trash…", role: .destructive) { requestTrash([file.url]) }
                .disabled(!canTrash)
        }
        .help(file.url.path.safeDisplay)
    }
}

private var rowDivider: some View {
    Rectangle().fill(AtlasStyle.border.opacity(0.58)).frame(height: 1)
}

private func fileCountLabel(_ count: Int) -> String {
    "\(count.formatted()) \(count == 1 ? "file" : "files")"
}

private func typeTitle(_ extensionKey: String) -> String {
    extensionKey.isEmpty ? "No Extension" : ".\(extensionKey.safeDisplay)"
}

private func typeDescription(_ extensionKey: String) -> String? {
    if extensionKey == "bin" { return "Binary file" }
    guard !extensionKey.isEmpty, let type = UTType(filenameExtension: extensionKey),
          !type.isDynamic else { return nil }
    return type.localizedDescription
}
