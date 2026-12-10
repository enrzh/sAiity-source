import SwiftUI

/// The trailing control for a downloadable model, everywhere one appears.
///
/// Progress + Cancel → Download again (damaged) → Resume (partial) →
/// Delete… (installed) → Download. One visible action each; removing a
/// damaged or partial download sits in the small menu beside it. Deleting
/// asks first in the window's dialog: it is a multi-hundred-megabyte
/// download to undo.
struct AssetControl: View {
    @Bindable var state: AppState
    let status: AssetStatus
    /// Setup names the size on its Download button.
    var prominent: Bool = false

    @Environment(\.modalCenter) private var modals
    @Environment(\.kitTheme) private var theme

    var body: some View {
        let asset = status.asset
        if state.activeDownload == asset.id {
            HStack(spacing: KitSpace.s) {
                let fraction = state.downloadProgress?.fraction ?? 0
                let percent = "\(Int((fraction * 100).rounded())) %"
                KitProgress(fraction: fraction, label: String(localized: "\(asset.title) download"),
                            display: percent)
                    .frame(width: 96)
                Text(verbatim: percent)
                    .kitType(TypeRole.description.tabularFigures)
                    .foregroundStyle(theme.textMuted)
                    .frame(width: 36, alignment: .trailing)
                    .accessibilityHidden(true)
                KitButton(String(localized: "Cancel"), size: .row) { state.cancelDownload() }
            }
        } else if status.isInstalled, asset.install != nil, state.loadFailures[asset.id] != nil {
            // Present on disk but refused to load. Without this the failure
            // loops forever: every Start repeats the error while the page
            // keeps saying "installed".
            HStack(spacing: KitSpace.xs) {
                KitButton(String(localized: "Download again"), size: .row) {
                    Task { await state.redownload(asset) }
                }
                .disabled(state.activeDownload != nil)
                KitMenuButton("ellipsis", label: String(localized: "More for \(asset.title)")) {
                    [KitMenuItem(String(localized: "Delete…"), destructive: true) { confirmDelete() }]
                }
            }
        } else if status.isPartial, asset.install != nil {
            // A cancelled transfer keeps its bytes: continue, don't restart.
            HStack(spacing: KitSpace.xs) {
                KitButton(String(localized: "Resume"), size: .row) {
                    Task { await state.download(asset) }
                }
                .disabled(state.activeDownload != nil)
                KitMenuButton("ellipsis", label: String(localized: "More for \(asset.title)")) {
                    [KitMenuItem(String(localized: "Remove…"), destructive: true) { confirmDelete() }]
                }
            }
        } else if status.isInstalled {
            KitButton(String(localized: "Delete…"), kind: .danger, size: .row) { confirmDelete() }
        } else if asset.install != nil {
            KitButton(prominent
                      ? String(localized: "Download \(ModelRegistry.format(asset.advertisedBytes ?? 0))")
                      : String(localized: "Download"),
                      size: prominent ? .regular : .row) {
                Task { await state.download(asset) }
            }
            .disabled(state.activeDownload != nil)
        }
    }

    private func confirmDelete() {
        let asset = status.asset
        let size = status.bytesOnDisk
        modals?.confirm(Confirmation(
            title: String(localized: "Delete \(asset.title)?"),
            line: size > 0
                ? String(localized: "This frees \(ModelRegistry.format(size)). You can download it again later.")
                : String(localized: "You can download it again later."),
            action: String(localized: "Delete"),
            perform: { Task { await state.delete(asset) } }))
    }
}
