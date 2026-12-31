import AppKit
import DiskAtlasCore
import SwiftUI

struct ResultsView: View {
    private struct Entry: Identifiable {
        let node: DiskNode
        let depth: Int
        var id: URL { node.id }
    }

    private enum SortOrder { case largest, smallest, name, reverseName }
    private let trashColumnWidth: CGFloat = 26

    let result: ScanResult
    let location: ScanLocation
    @ObservedObject var model: AppModel
    @Environment(\.atlasStyle) private var style

    @AppStorage("sizeMetric") private var metric = SizeMetric.allocated
    @AppStorage("chartMode") private var mode = ChartMode.rings
    @AppStorage(TrashIconPreference.folderTree) private var showTrashIcons = false
    @Binding var resultsMode: ResultsMode
    @ViewState private var ancestry: [DiskNode] = []
    @ViewState private var expanded: Set<URL> = []
    @ViewState private var selected: DiskNode?
    @ViewState private var chartScrollTarget: URL?
    @ViewState private var filter = ""
    @ViewState private var sort = SortOrder.largest
    @ViewState private var pendingTrash: [URL]?
    @ViewState private var showingIssues = false

    private var current: DiskNode { ancestry.last ?? result.root }
    private var filterQuery: String { filter.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            header
            if result.issueCount > 0 {
                issueBanner
            }
            HStack {
                if !ancestry.isEmpty { breadcrumbs }
                Spacer()
                Picker("Results View", selection: $resultsMode) {
                    ForEach(ResultsMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Results View")
            }
            resultsContent
            .background(style.panel, in: RoundedRectangle(cornerRadius: 12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12).strokeBorder(AtlasStyle.border)
                    .allowsHitTesting(false)
            }
            status
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .onChange(of: model.trashedPaths) { _, _ in refreshNavigationAfterTrash() }
        .confirmationDialog(trashTitle, isPresented: Binding(
            get: { pendingTrash != nil },
            set: { if !$0 { pendingTrash = nil } }
        ), titleVisibility: .visible, presenting: pendingTrash) { urls in
            Button("Move to Trash", role: .destructive) { model.trash(urls) }
            Button("Cancel", role: .cancel) {}
        } message: { urls in
            Text(trashDetails(urls))
        }
    }

    private var trashTitle: String {
        let urls = pendingTrash ?? []
        if urls.count == 1, let url = urls.first {
            return "Move “\(url.lastPathComponent.safeDisplay)” to Trash?"
        }
        return "Move \(urls.count.formatted()) files to Trash?"
    }

    private func trashDetails(_ urls: [URL]) -> String {
        if urls.count == 1 { return "\(urls[0].path.safeDisplay)\n\nFolders include all current contents, including files added since scanning. Drag items out of Trash to restore them." }
        var names = urls.prefix(5).map { $0.path.safeDisplay }
        if urls.count > 5 { names.append("And \((urls.count - 5).formatted()) more.") }
        return names.joined(separator: "\n") + "\n\nFolders include all current contents, including files added since scanning. Drag items out of Trash to restore them."
    }

    @ViewBuilder private var resultsContent: some View {
        if resultsMode == .tree {
            ResultsSplit(tree: table, chart: chartPanel)
        } else {
            let folder = ancestry.reversed().lazy.compactMap { result.root.path(to: $0)?.last }.first ?? result.root
            FileAnalysisView(folder: folder, metric: metric, model: model, mode: $resultsMode) {
                pendingTrash = $0
            }
            .id(folder.id)
        }
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                Text(location.title.safeDisplay).font(.system(size: 30, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text(location.url.path.safeDisplay).lineLimit(1).truncationMode(.middle)
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                Picker("Size Metric", selection: $metric) {
                    ForEach(SizeMetric.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .help("On Disk shows allocated blocks. File Size shows logical bytes.")
                if let capacity = model.scannedVolumeCapacity {
                    Label("\(StorageFormat.gigabytes(capacity.free)) free on volume", systemImage: "internaldrive")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var breadcrumbs: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 7) {
                Button {
                    navigate(upTo: ancestry.count - 1)
                } label: {
                    Image(systemName: "arrow.up").font(.system(size: 11, weight: .semibold))
                }
                .help("Parent Folder")
                .accessibilityLabel("Parent Folder")
                crumb(location.title.safeDisplay, depth: 0)
                ForEach(Array(ancestry.enumerated()), id: \.element.id) { index, folder in
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                    crumb(folder.name.safeDisplay, depth: index + 1)
                }
            }
        }
        .scrollIndicators(.hidden)
        .frame(height: 23)
    }

    private func crumb(_ title: String, depth: Int) -> some View {
        Button {
            navigate(upTo: depth)
        } label: {
            Text(title)
                .font(.system(size: 12, weight: depth == ancestry.count ? .semibold : .regular))
                .foregroundStyle(depth == ancestry.count ? .primary : .secondary)
        }
        .buttonStyle(.plain)
        .disabled(depth == ancestry.count)
    }

    private var issueBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            let items = result.issueCount == 1 ? "item" : "items"
            Text("\(result.issueCount.formatted()) \(items) couldn’t be read. Totals may be incomplete.")
                .font(.system(size: 12))
            Spacer()
            Button("Details") { showingIssues.toggle() }
                .popover(isPresented: $showingIssues, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Unreadable Items").font(.headline)
                        if result.issueCount > result.issues.count {
                            Text("Showing the first \(result.issues.count) issues.").foregroundStyle(.secondary)
                        }
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(Array(result.issues.enumerated()), id: \.offset) { _, issue in
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(issue.url.path.safeDisplay).font(.system(size: 11, design: .monospaced))
                                            .textSelection(.enabled)
                                        Text(issue.message.safeDisplay).font(.system(size: 11)).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 260)
                    }
                    .padding(16)
                    .frame(width: 400)
                }
        }
        .padding(8)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
    }

    private var table: some View {
        let entries = visibleEntries()
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter this folder", text: $filter)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Filter this folder")
                if !filter.isEmpty {
                    Button { filter = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear Filter")
                }
            }
            .padding(.horizontal, 13)
            .frame(height: 43)
            Divider()
            HStack(spacing: 8) {
                sortButton("Name", active: sort == .name || sort == .reverseName, ascending: sort == .name) {
                    sort = sort == .name ? .reverseName : .name
                }
                Spacer()
                sortButton("Size", active: sort == .largest || sort == .smallest, ascending: sort == .smallest) {
                    sort = sort == .largest ? .smallest : .largest
                }
                .frame(width: 77, alignment: .trailing)
                Text("Share").frame(width: 57, alignment: .trailing)
                if showTrashIcons {
                    Spacer().frame(width: trashColumnWidth - 5)
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 13)
            .frame(height: 28)
            .background(Color.primary.opacity(0.035))
            Divider()
            if entries.isEmpty {
                ContentUnavailableView(filterQuery.isEmpty ? "Empty Folder" : "No Matching Items",
                                       systemImage: filterQuery.isEmpty ? "folder" : "magnifyingglass")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(entries) { entry in
                                row(entry).id(entry.id)
                            }
                        }
                    }
                    .onChange(of: chartScrollTarget) { _, target in
                        if let target {
                            proxy.scrollTo(target)
                            chartScrollTarget = nil
                        }
                    }
                }
                .id(current.id)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: filterQuery) { _, query in
            if !query.isEmpty, let selected,
               current.path(to: selected)?.first?.name.localizedStandardContains(query) != true {
                self.selected = nil
            }
        }
    }

    private func sortButton(_ title: String, active: Bool, ascending: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                if active {
                    Image(systemName: ascending ? "chevron.up" : "chevron.down").font(.system(size: 7))
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sort by \(title)")
        .accessibilityValue(active ? (ascending ? "Ascending" : "Descending") : "")
    }

    private func row(_ entry: Entry) -> some View {
        let node = entry.node
        let displayedFolder = current
        let total = displayedFolder.size(metric)
        let fraction = total > 0 ? Double(node.size(metric)) / Double(total) : 0
        let isExpanded = expanded.contains(node.id)
        let rowHeight: CGFloat = 32
        let disclosureWidth: CGFloat = 28
        return HStack(spacing: 3) {
            if node.isDirectory && !node.children.isEmpty {
                Button {
                    toggleExpansion(of: node)
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: disclosureWidth, height: rowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel((isExpanded ? "Collapse " : "Expand ") + node.name.safeDisplay)
            } else {
                Color.clear.frame(width: disclosureWidth, height: 1).accessibilityHidden(true)
            }
            Button {
                // A double-click can navigate before the row button performs its action.
                if current.id == displayedFolder.id { selected = node }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: icon(node))
                        .foregroundStyle(node.isDirectory ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .frame(width: 15)
                    Text(node.name.safeDisplay).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 1)
                    Text(StorageFormat.bytes(node.size(metric)))
                        .monospacedDigit().frame(width: 77, alignment: .trailing)
                    Text(StorageFormat.percent(fraction))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .monospacedDigit().frame(width: 57, alignment: .trailing)
                }
                .frame(height: rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected?.id == node.id ? .isSelected : [])
            .simultaneousGesture(TapGesture(count: 2).onEnded { activate(node) })
            if showTrashIcons {
                Button {
                    pendingTrash = [node.url]
                } label: {
                    Label("Move \(node.name.safeDisplay) to Trash", systemImage: "trash")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                        .frame(width: trashColumnWidth, height: rowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Move to Trash…")
                .disabled(!model.canTrash(node.url))
            }
        }
        .font(.system(size: 12))
        .padding(.leading, 10 + CGFloat(min(entry.depth, 7)) * 9)
        .padding(.trailing, 13)
        .background(selected?.id == node.id ? style.action.opacity(0.15) : .clear)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AtlasStyle.border.opacity(0.58)).frame(height: 1)
                .allowsHitTesting(false)
        }
        .contextMenu {
            if node.isDirectory { Button("Show in Chart") { activate(node) } }
            Button("Reveal in Finder") { model.reveal(node) }
            Button(node.url.path.containsHiddenControls ? "Copy Path (Shell-Quoted)" : "Copy Path") {
                NSPasteboard.general.clearContents()
                let path = node.url.path
                NSPasteboard.general.setString(path.containsHiddenControls ? path.shellQuotedPath : path, forType: .string)
            }
            Button("Copy Shell-Quoted Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.url.path.shellQuotedPath, forType: .string)
            }
            Divider()
            Button("Move to Trash…", role: .destructive) { pendingTrash = [node.url] }
                .disabled(!model.canTrash(node.url))
        }
    }

    private var chartPanel: some View {
        let sorted = current.children.sorted(by: largestFirst)
        return VStack(spacing: 0) {
            HStack {
                Text(ancestry.isEmpty ? "Disk Usage" : current.name.safeDisplay)
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 5)
                Picker("Chart Type", selection: $mode) {
                    ForEach(ChartMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .padding(.horizontal, 13)
            .frame(height: 43)
            Divider()
            UsageChart(node: current, children: sorted, metric: metric, mode: mode, select: chartSelection)
                .id(current.id)
                .padding(10)
            if let selected {
                HStack(spacing: 7) {
                    Image(systemName: icon(selected)).foregroundStyle(.tint)
                    Text(selected.name.safeDisplay).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Button(selected.isDirectory ? "Drill Down" : "Reveal") {
                        if selected.isDirectory { activate(selected) } else { model.reveal(selected) }
                    }
                    .controlSize(.small)
                }
                .font(.system(size: 12))
                .padding(.horizontal, 13)
                .frame(height: 36)
                .background(Color.primary.opacity(0.045))
            }
        }
    }

    private var status: some View {
        let files = current.fileCount
        let folders = max(0, current.directoryCount - 1)
        return HStack {
            if resultsMode == .tree {
                Text(StorageFormat.bytes(current.size(metric))).fontWeight(.semibold)
                Text("•")
                Text("\(files.formatted()) \(files == 1 ? "file" : "files")")
                Text("•")
                Text("\(folders.formatted()) \(folders == 1 ? "folder" : "folders")")
            } else {
                Text("Regular files in this folder and its subfolders")
            }
            Spacer()
            if model.trashing {
                ProgressView().controlSize(.small)
                Text("Moving to Trash…")
            } else if model.needsRescan {
                Text("Items moved to Trash. Rescan to check for other changes.")
            }
        }
        .foregroundStyle(.secondary).font(.system(size: 11))
    }

    private func visibleEntries() -> [Entry] {
        var entries: [Entry] = []
        let query = filterQuery
        func collect(_ folder: DiskNode, depth: Int) {
            let items = query.isEmpty || depth > 0
                ? folder.children
                : folder.children.filter { $0.name.localizedStandardContains(query) }
            for node in items.sorted(by: ordered) {
                entries.append(Entry(node: node, depth: depth))
                if expanded.contains(node.id) { collect(node, depth: depth + 1) }
            }
        }
        collect(current, depth: 0)
        return entries
    }

    private func ordered(_ left: DiskNode, _ right: DiskNode) -> Bool {
        switch sort {
        case .largest: largestFirst(left, right)
        case .smallest:
            left.size(metric) == right.size(metric) ? byName(left, right) : left.size(metric) < right.size(metric)
        case .name: byName(left, right)
        case .reverseName: byName(right, left)
        }
    }

    private func largestFirst(_ left: DiskNode, _ right: DiskNode) -> Bool {
        left.size(metric) == right.size(metric) ? byName(left, right) : left.size(metric) > right.size(metric)
    }

    private func byName(_ left: DiskNode, _ right: DiskNode) -> Bool {
        left.name.localizedStandardCompare(right.name) == .orderedAscending
    }

    private func icon(_ node: DiskNode) -> String {
        switch node.kind {
        case .directory: "folder.fill"
        case .symbolicLink: "arrow.turn.up.right"
        case .file, .other: "doc"
        }
    }

    private func chartSelection(_ node: DiskNode) {
        if node.isDirectory {
            activate(node)
        } else if let path = current.path(to: node) {
            let query = filterQuery
            if !query.isEmpty, path.first?.name.localizedStandardContains(query) != true {
                filter = ""
            }
            if path.count > 1 {
                for ancestor in path.dropLast() { expanded.insert(ancestor.id) }
            }
            selected = node
            chartScrollTarget = node.id
        }
    }

    private func activate(_ node: DiskNode) {
        guard node.isDirectory else { model.reveal(node); return }
        guard let path = current.path(to: node) else { return }
        ancestry.append(contentsOf: path)
        resetNavigation()
    }

    private func toggleExpansion(of node: DiskNode) {
        if expanded.remove(node.id) == nil {
            expanded.insert(node.id)
        } else if let selected, node.path(to: selected) != nil {
            self.selected = node
        }
    }

    private func navigate(upTo depth: Int) {
        ancestry = Array(ancestry.prefix(depth))
        resetNavigation()
    }

    private func refreshNavigationAfterTrash() {
        let survivingFolder = ancestry.last { !model.wasTrashed($0.url) }
        let updatedAncestry = survivingFolder.flatMap { result.root.path(to: $0) } ?? []
        if ancestry.last?.id != updatedAncestry.last?.id {
            resetNavigation()
        } else {
            expanded = expanded.filter { !model.wasTrashed($0) }
            if let selected { self.selected = (updatedAncestry.last ?? result.root).path(to: selected)?.last }
            if let chartScrollTarget, model.wasTrashed(chartScrollTarget) { self.chartScrollTarget = nil }
        }
        ancestry = updatedAncestry
    }

    private func resetNavigation() {
        filter = ""
        selected = nil
        chartScrollTarget = nil
        expanded = []
    }
}


private struct ResultsSplit<Tree: View, Chart: View>: View {
    let tree: Tree
    let chart: Chart
    @ViewState private var treeFraction: CGFloat = 0.5
    @ViewState private var dividerHovered = false
    @GestureState private var dragOffset: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let dividerWidth: CGFloat = 9
            let available = max(1, geometry.size.width - dividerWidth)
            let maximum = max(0, available - 260)
            let minimum = min(325, maximum)
            let limits = minimum...maximum
            let initialWidth = clamped(available * treeFraction, to: limits)
            let width = clamped(initialWidth + dragOffset, to: limits)

            HStack(spacing: 0) {
                tree.frame(width: width)
                Rectangle()
                    .fill(dividerHovered || dragOffset != 0 ? Color.secondary : AtlasStyle.border)
                    .frame(width: 1)
                    .frame(width: dividerWidth)
                    .contentShape(Rectangle())
                    .onHover { dividerHovered = $0 }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("resultsSplit"))
                        .updating($dragOffset) { value, offset, _ in
                            offset = value.translation.width
                        }
                        .onEnded { value in
                            treeFraction = clamped(initialWidth + value.translation.width, to: limits) / available
                        })
                    .accessibilityLabel("Resize folder tree")
                    .accessibilityValue(StorageFormat.percent(width / available))
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: treeFraction = clamped(initialWidth + 30, to: limits) / available
                        case .decrement: treeFraction = clamped(initialWidth - 30, to: limits) / available
                        @unknown default: break
                        }
                    }
                chart.frame(maxWidth: .infinity)
            }
            .coordinateSpace(name: "resultsSplit")
        }
    }

    private func clamped(_ width: CGFloat, to limits: ClosedRange<CGFloat>) -> CGFloat {
        min(max(width, limits.lowerBound), limits.upperBound)
    }
}
