import SwiftUI

enum TrashIconPreference {
    static let folderTree = "showTrashIconsInFolderTree"
    static let largestFiles = "showTrashIconsInLargestFiles"
}

struct AtlasSettingsView: View {
    @AppStorage(TrashIconPreference.folderTree) private var showInFolderTree = false
    @AppStorage(TrashIconPreference.largestFiles) private var showInLargestFiles = true

    var body: some View {
        Form {
            Section("Show Trash Icons") {
                Toggle("Folder Tree", isOn: $showInFolderTree)
                Toggle("Largest Files", isOn: $showInLargestFiles)
            }
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .fixedSize(horizontal: false, vertical: true)
    }
}
