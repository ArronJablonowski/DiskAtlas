import DiskAtlasCore
import SwiftUI

struct TrashRecoveryView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var dismissID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Trash Recovery").font(.title2.bold())
                Spacer()
                Button("Refresh") { model.refreshRecovery() }
                    .disabled(model.checkingRecovery || model.trashing)
            }
            Text("Review retained items and complete Trash failure details. Reveal verified items in Finder, then drag them to a folder to restore them.")
                .foregroundStyle(.secondary)
            if model.checkingRecovery { ProgressView("Checking recovery records…") }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(Array(model.recoveryWarnings.enumerated()), id: \.offset) { _, warning in
                        Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    if !model.recoveryEntries.isEmpty {
                        Text("Retained operations").font(.headline)
                    }
                    ForEach(model.recoveryEntries) { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(entry.record.original.path.safeDisplay).fontWeight(.medium)
                            Text(entry.detail).foregroundStyle(.secondary)
                            Text("Record " + entry.id.uuidString).font(.caption).foregroundStyle(.secondary)
                            if let url = entry.verifiedURL {
                                Text(url.path.safeDisplay).font(.system(.caption, design: .monospaced))
                                Button("Reveal in Finder") { model.revealRecovery(entry.record) }
                                    .disabled(model.trashing || model.revealingRecovery)
                            }
                            Button("Dismiss Record…") { dismissID = entry.id }
                                .disabled(model.trashing)
                        }
                        .textSelection(.enabled)
                        Divider()
                    }
                    if !model.trashFailures.isEmpty {
                        Text("Complete failure report").font(.headline)
                        ForEach(model.trashFailures) { failure in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(failure.original.path.safeDisplay).fontWeight(.medium)
                                Text(failure.detail.safeDisplay).font(.system(.body, design: .monospaced))
                                if let url = failure.recoveryURL {
                                    Text("Location at failure: " + url.path.safeDisplay).font(.caption)
                                }
                                if let id = failure.recoveryRecordID {
                                    Text("Recovery record: " + id.uuidString).font(.caption)
                                }
                            }
                            .textSelection(.enabled)
                            Divider()
                        }
                    }
                    if model.recoveryEntries.isEmpty && model.trashFailures.isEmpty && model.recoveryWarnings.isEmpty && !model.checkingRecovery {
                        Text("No retained operations or Trash failures were found.").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Export Failure Report…", action: model.exportTrashReport)
                    .disabled(model.trashFailures.isEmpty)
                Button("Clear Failure Report", action: model.clearTrashReport)
                    .disabled(model.trashFailures.isEmpty)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(minWidth: 680, minHeight: 480)
        .confirmationDialog("Dismiss this recovery record?", isPresented: Binding(
            get: { dismissID != nil }, set: { if !$0 { dismissID = nil } }
        ), titleVisibility: .visible) {
            Button("Dismiss Record", role: .destructive) {
                if let id = dismissID { model.dismissRecovery(id) }
                dismissID = nil
            }
            Button("Cancel", role: .cancel) { dismissID = nil }
        } message: {
            Text("Only the recovery record will be removed. Retained files stay where they are.")
        }
    }
}
