import AppKit
import SwiftUI

/// Every model this app can put on disk, by what it is for, with one control
/// each: download, progress, or delete.
struct ModelsView: View {
    @Bindable var state: AppState

    /// Recommended first, otherwise registry order.
    private func assets(_ family: ModelAsset.Family) -> [AssetStatus] {
        state.assets.filter { $0.asset.family == family }
            .enumerated()
            .sorted { a, b in
                a.element.asset.recommended == b.element.asset.recommended
                    ? a.offset < b.offset
                    : a.element.asset.recommended
            }
            .map(\.element)
    }

    private var interruptedBytes: Int64 { state.interruptedBytes }

    private var orphanBytes: Int64 {
        state.orphans.reduce(0) { $0 + $1.bytes }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    if state.isModelsLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(verbatim: state.ownedTotal)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                } label: {
                    Text("Downloaded models")
                    Text("Models run on this Mac. Download what you use and delete what you don't.")
                }
                if let error = state.modelError {
                    Text(verbatim: error)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }

            familySection("Speech recognition", family: .recognition)
            familySection("Translation", family: .translation)

            Section {
                if interruptedBytes > 0 {
                    LabeledContent {
                        Button("Clear…", action: confirmClearInterrupted)
                            .disabled(state.isModelsLoading || state.hasActiveDownloads)
                    } label: {
                        Text("Unfinished downloads")
                        Text(verbatim: ModelRegistry.format(interruptedBytes))
                    }
                }
                if !state.orphans.isEmpty {
                    LabeledContent {
                        Button("Delete…", action: confirmDeleteOrphans)
                            .disabled(state.isModelsLoading || state.hasActiveDownloads)
                    } label: {
                        Text("Files from older versions")
                        Text(verbatim: ModelRegistry.format(orphanBytes))
                    }
                    .help(state.orphans.map(\.name).joined(separator: "\n"))
                }
                if state.ownedBytes > 0 {
                    LabeledContent("All models") {
                        Button("Remove All…", role: .destructive, action: confirmRemoveAll)
                    }
                }
                LabeledContent("Check again") {
                    Button("Refresh") {
                        Task { await state.refreshModelsAsync(force: true) }
                    }
                    .disabled(state.isModelsLoading)
                }
            }
            // The same button size as each model's own action above.
            .controlSize(.small)
        }
        .formStyle(.grouped)
        .task { await state.refreshModelsAsync() }
    }

    @ViewBuilder
    private func familySection(_ title: LocalizedStringKey, family: ModelAsset.Family) -> some View {
        Section(title) {
            if state.assets.isEmpty && state.isModelsLoading {
                Text("Checking downloaded models…")
                    .foregroundStyle(.secondary)
            }
            ForEach(assets(family)) { status in
                row(status)
            }
        }
    }

    private func row(_ status: AssetStatus) -> some View {
        LabeledContent {
            AssetControl(state: state, status: status)
        } label: {
            Text(verbatim: status.asset.title)
            Text(verbatim: subtitle(status))
        }
        .help(help(status))
    }

    private func subtitle(_ status: AssetStatus) -> String {
        Self.subtitle(status, inUse: status.asset.isInUse(),
                      damaged: state.loadFailures[status.asset.id] != nil)
    }

    /// Always a state word, then a size when one is known: "In use · 634 MB",
    /// "Downloaded · 634 MB", "Not downloaded · 634 MB". Never a bare dash.
    /// The long model notes live in the tooltip.
    static func subtitle(_ status: AssetStatus, inUse: Bool, damaged: Bool) -> String {
        var parts: [String] = []
        let size: String? = status.bytesOnDisk > 0
            ? ModelRegistry.format(status.bytesOnDisk)
            : status.asset.advertisedBytes.map(ModelRegistry.format)
        if damaged {
            parts.append(String(localized: "Needs downloading again"))
        } else if status.isPartial {
            parts.append(String(localized: "Download interrupted"))
        } else if status.isInstalled {
            parts.append(inUse ? String(localized: "In use") : String(localized: "Downloaded"))
        } else {
            parts.append(inUse ? String(localized: "Selected, not downloaded") : String(localized: "Not downloaded"))
        }
        if status.isPartial {
            parts.append(String(localized: "\(ModelRegistry.format(status.bytesOnDisk)) of a download, can resume"))
        } else if let size {
            parts.append(size)
        }
        if !status.isInstalled, !status.isPartial, status.asset.recommended {
            parts.append(String(localized: "Recommended"))
        }
        return parts.joined(separator: " · ")
    }

    private func help(_ status: AssetStatus) -> String {
        [status.asset.detail, status.asset.licence].compactMap { $0 }.joined(separator: "\n\n")
    }

    private func confirmClearInterrupted() {
        let total = ModelRegistry.format(interruptedBytes)
        let a = NSAlert()
        a.messageText = String(localized: "Clear interrupted downloads?")
        a.informativeText = String(localized: "This frees \(total). Completed models stay installed.")
        a.alertStyle = .warning
        a.addButton(withTitle: String(localized: "Clear Interrupted"))
        a.addButton(withTitle: String(localized: "Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        Task { _ = await state.clearInterruptedDownloads() }
    }

    private func confirmDeleteOrphans() {
        let total = ModelRegistry.format(orphanBytes)
        let a = NSAlert()
        a.messageText = String(localized: "Delete old model files?")
        a.informativeText = String(localized: "These belong to engines this version no longer uses. This frees \(total). Current models stay installed.")
        a.alertStyle = .warning
        a.addButton(withTitle: String(localized: "Delete"))
        a.addButton(withTitle: String(localized: "Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        Task { _ = await state.deleteOrphans() }
    }

    private func confirmRemoveAll() {
        let total = ModelRegistry.format(state.ownedBytes)
        let a = NSAlert()
        a.messageText = String(localized: "Remove all downloaded models?")
        a.informativeText = String(localized: "This frees \(total).\n\nAnything you use again will be downloaded once more.")
        a.alertStyle = .warning
        a.addButton(withTitle: String(localized: "Remove All"))
        a.addButton(withTitle: String(localized: "Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        Task { _ = await state.removeAllDownloads() }
    }
}
