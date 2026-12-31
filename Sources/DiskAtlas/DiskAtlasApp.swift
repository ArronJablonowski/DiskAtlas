import SwiftUI
import DiskAtlasCore

// Select the property wrapper on SDKs that also expose a State macro.
typealias ViewState<Value> = SwiftUI.State<Value>

@main
struct DiskAtlasApp: App {
    @StateObject private var model = AppModel()
    @AppStorage("appearance") private var appearance = AppAppearance.system

    var body: some Scene {
        Window("Disk Atlas", id: "main") {
            WorkspaceView(model: model, appearance: $appearance)
                .frame(minWidth: 900, minHeight: 580)
                .background { WindowAppearance(scheme: appearance.colorScheme) }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1160, height: 748)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Scan Folder…", action: model.chooseFolder)
                    .keyboardShortcut("o", modifiers: .command)
                Button("Rescan") {
                    if let location = model.location { model.scan(location) }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.location == nil || model.running || model.trashing)
                Button("Trash Recovery…") {
                    model.refreshRecovery()
                    model.showsRecovery = true
                }
                Button("Stop Scan", action: model.cancel)
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(!model.running)
            }
        }

        Settings {
            AtlasSettingsView()
                .background { WindowAppearance(scheme: appearance.colorScheme) }
        }
    }
}

struct WorkspaceView: View {
    @ObservedObject var model: AppModel
    @Binding var appearance: AppAppearance
    @Environment(\.colorScheme) private var scheme
    @ViewState private var showsConnection = false
    @ViewState private var showsDiskAccess = false
    @ViewState private var resultsMode = ResultsMode.tree

    private var style: AtlasStyle { appearance.palette(for: scheme) }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 218)
            Rectangle().fill(AtlasStyle.border).frame(width: 1)
            VStack(spacing: 0) {
                toolbar
                if let result = model.result, let location = model.location {
                    ResultsView(result: result, location: location, model: model, resultsMode: $resultsMode)
                        .id(result.root.id)
                } else if let location = model.location {
                    scanState(location)
                } else {
                    overview
                }
            }
            .padding(.top, 28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(style.background)
        }
        .tint(style.accent)
        .environment(\.atlasStyle, style)
        .onChange(of: model.location?.id) { _, _ in resultsMode = .tree }
        .sheet(isPresented: $showsConnection) {
            ServerConnectionView(connect: model.connectToServer)
        }
        .sheet(isPresented: $showsDiskAccess) {
            DiskAccessView(model: model)
        }
        .sheet(isPresented: $model.showsRecovery) {
            TrashRecoveryView(model: model)
        }
        .alert("Disk Atlas", isPresented: Binding(
            get: { model.message != nil },
            set: { if !$0 { model.message = nil } }
        )) {
            Button("OK", role: .cancel) { model.message = nil }
        } message: {
            Text(model.message ?? "")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                DiskUsageMark().accessibilityHidden(true)
                Text("Disk Atlas").font(.system(size: 17, weight: .bold))
            }
            .padding(.horizontal, 8)
            .padding(.top, 44)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    sidebarLabel("Workspace")
                    sidebarButton("Overview", icon: "square.grid.2x2", selected: model.location == nil,
                                  action: model.showOverview)

                    sidebarLabel("Locations").padding(.top, 14)
                    locationButton(model.startup)
                    locationButton(model.home)

                    if !model.mounted.isEmpty {
                        sidebarLabel("Mounted Volumes").padding(.top, 14)
                        ForEach(model.mounted, content: locationButton)
                    }
                    if !model.recent.isEmpty {
                        sidebarLabel("Recent Folders").padding(.top, 14)
                        ForEach(model.recent, content: locationButton)
                    }
                }
            }
            .scrollIndicators(.hidden)

            Divider()
            VStack(spacing: 4) {
                sidebarButton("Disk Access", icon: "gearshape", selected: false) {
                    showsDiskAccess = true
                }
                sidebarButton(model.connecting ? "Connecting…" : "Connect to Server", icon: "network", selected: false) {
                    showsConnection = true
                }
                .disabled(model.connecting)
                Link(destination: URL(string: "https://github.com/ArronJablonowski")!) {
                    sidebarRowLabel("by: Arron Jablonowski", icon: "link", minimumTextScale: 0.8)
                }
                .buttonStyle(.plain)
                .help("Open Arron Jablonowski’s GitHub profile")
            }
            .padding(.bottom, 14)
        }
        .padding(.horizontal, 14)
        .background(style.sidebar)
    }

    private func sidebarLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .padding(.bottom, 3)
            .accessibilityAddTraits(.isHeader)
    }

    private func sidebarButton(_ title: String, icon: String, selected: Bool,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            sidebarRowLabel(title, icon: icon, selected: selected)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func sidebarRowLabel(_ title: String, icon: String, selected: Bool = false,
                                 minimumTextScale: CGFloat = 1) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon).frame(width: 17)
            Text(title)
                .lineLimit(1)
                .minimumScaleFactor(minimumTextScale)
            Spacer(minLength: 0)
        }
        .font(.system(size: 13, weight: selected ? .semibold : .medium))
        .foregroundStyle(selected ? style.accent : Color.primary)
        .padding(.horizontal, 9)
        .frame(height: 34)
        .background(selected ? style.sidebarSelection : .clear,
                    in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
    }

    private func locationButton(_ location: ScanLocation) -> some View {
        sidebarButton(location.title.safeDisplay, icon: location.icon, selected: model.location?.id == location.id) {
            if model.location?.id != location.id { model.scan(location) }
        }
        .help(location.url.path.safeDisplay)
    }

    private var toolbar: some View {
        HStack {
            if model.location != nil {
                Button(action: model.showOverview) {
                    Label("Overview", systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Picker("Theme", selection: $appearance) {
                    ForEach(AppAppearance.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Theme", systemImage: "paintpalette")
            }
            .controlSize(.large)
            .fixedSize()
            .help("Choose the app’s appearance")
            if model.running {
                Button("Stop Scan", action: model.cancel).controlSize(.large)
            } else if let location = model.location {
                Button { model.scan(location) } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .controlSize(.large)
                .disabled(model.trashing)
            }
            Button(action: model.chooseFolder) {
                Label("Scan Folder…", systemImage: "folder.badge.plus")
            }
            .buttonStyle(.borderedProminent)
            .tint(style.action)
            .foregroundStyle(.white)
            .controlSize(.large)
        }
        .padding(.horizontal, 28)
        .frame(height: 50)
    }

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Storage overview").font(.system(size: 34, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Scan a disk or folder to see what’s taking up space.")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                capacityCard

                VStack(alignment: .leading, spacing: 9) {
                    Text("Locations").font(.system(size: 18, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    VStack(spacing: 0) {
                        overviewRow(model.home, detail: model.home.url.path.safeDisplay)
                        ForEach(model.mounted) { location in
                            Divider().padding(.leading, 62)
                            overviewRow(location, detail: location.url.path.safeDisplay)
                        }
                        Divider().padding(.leading, 62)
                        Button(action: model.chooseFolder) {
                            locationRow(title: "Choose a Folder", detail: "Browse for a location to scan",
                                        icon: "folder.badge.plus")
                        }
                        .buttonStyle(.plain)
                    }
                    .background(style.panel, in: RoundedRectangle(cornerRadius: 13))
                    .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(AtlasStyle.border) }
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 14)
            .padding(.bottom, 28)
        }
    }

    private var capacityCard: some View {
        HStack(spacing: 26) {
            VStack(alignment: .leading, spacing: 12) {
                Label(model.startup.title.safeDisplay, systemImage: "internaldrive")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(style.cardAccent)
                if let capacity = model.capacity {
                    VStack(alignment: .leading, spacing: 4) {
                        let total = StorageFormat.gigabytes(capacity.total)
                        Text(total)
                            .font(.system(size: 38, weight: .semibold))
                            .accessibilityLabel("\(total) total capacity")
                        Text("\(StorageFormat.gigabytes(capacity.free)) free")
                            .font(.system(size: 13)).foregroundStyle(.white.opacity(0.72))
                    }
                    .accessibilityElement(children: .combine)
                } else {
                    Text("Startup disk capacity unavailable").font(.title2)
                }
                Button {
                    model.scan(model.startup)
                } label: {
                    Label("Scan Startup Disk", systemImage: "arrow.right")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            if let capacity = model.capacity {
                VStack(spacing: 12) {
                    ZStack {
                        Circle().strokeBorder(.white.opacity(0.13), lineWidth: 11)
                        Circle().inset(by: 5.5).trim(from: 0, to: capacity.fraction)
                            .stroke(style.cardAccent, style: StrokeStyle(lineWidth: 11, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        VStack(spacing: 1) {
                            Text(StorageFormat.percent(capacity.fraction))
                                .font(.system(size: 24, weight: .semibold, design: .monospaced))
                            Text("used").font(.system(size: 11)).foregroundStyle(.white.opacity(0.72))
                        }
                    }
                    .frame(width: 111, height: 111)
                    Text("\(StorageFormat.bytes(capacity.used)) used")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.78))
                }
                .frame(width: 164)
                .accessibilityElement(children: .combine)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 26)
        .padding(.vertical, 23)
        .frame(minHeight: 182)
        .background(
            LinearGradient(colors: style.cardGradient,
                           startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 15)
        )
    }

    private func overviewRow(_ location: ScanLocation, detail: String) -> some View {
        Button {
            model.scan(location)
        } label: {
            locationRow(title: location.title.safeDisplay, detail: detail, icon: location.icon)
        }
        .buttonStyle(.plain)
    }

    private func locationRow(title: String, detail: String, icon: String) -> some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(style.accent)
                .frame(width: 36, height: 36)
                .background(style.action.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private func scanState(_ location: ScanLocation) -> some View {
        VStack(spacing: 14) {
            if model.running {
                ProgressView().controlSize(.large)
                Text("Scanning \(location.title.safeDisplay)").font(.title2.bold())
                if let progress = model.progress {
                    Text("\(progress.itemCount.formatted()) items checked").monospacedDigit()
                    Text(progress.folder.path.safeDisplay).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
            } else if let failure = model.failure {
                ContentUnavailableView("Couldn’t Scan \(location.title.safeDisplay)", systemImage: "exclamationmark.triangle",
                                       description: Text(failure.safeDisplay))
            } else {
                ContentUnavailableView("Scan Stopped", systemImage: "pause.circle",
                                       description: Text("Rescan \(location.title.safeDisplay) to start again."))
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DiskUsageMark: View {
    var body: some View {
        Canvas { graphics, size in
            graphics.withCGContext { context in
                context.translateBy(x: 0, y: size.height)
                context.scaleBy(x: 1, y: -1)
                DiskUsageArtwork.draw(in: context, bounds: CGRect(origin: .zero, size: size))
            }
        }
        .frame(width: 48, height: 48)
    }
}

private struct DiskAccessView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Full Disk Access", systemImage: "lock.shield")
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Text("Give Disk Atlas access to macOS privacy-protected folders in a single step.")
            Text("In System Settings, turn on Disk Atlas under Full Disk Access. If it’s missing, use the + button to add this copy of the app. Then restart Disk Atlas before scanning again.")
                .foregroundStyle(.secondary)
            HStack {
                Button("Show App in Finder", action: model.revealApplication)
                Spacer()
                Button("Open Full Disk Access", action: model.openFullDiskAccess)
                    .keyboardShortcut(.defaultAction)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(model.restarting ? "Restarting…" : "Restart Disk Atlas") {
                    dismiss()
                    model.restart()
                }
                .disabled(model.restarting || model.trashing)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(22)
        .frame(width: 465)
    }
}

private struct ServerConnectionView: View {
    let connect: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var address = ""

    private var server: URL? {
        ServerAddress.parse(address)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect to Server").font(.headline)
            Text("Enter an SMB, AFP, NFS, or WebDAV address. Sign in through the macOS dialog. Disk Atlas scans the mounted share.")
                .foregroundStyle(.secondary)
            TextField("smb://server/share", text: $address)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Server Address")
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect") {
                    if let server {
                        dismiss()
                        connect(server)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(server == nil)
            }
        }
        .padding(22)
        .frame(width: 423)
    }
}
