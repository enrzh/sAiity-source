import AppKit
import SwiftUI

/// Every model this app can put on disk, by what it is for, with one control
/// each, and the disk it takes.
struct ModelsPane: View {
    @Bindable var state: AppState
    @Environment(\.modalCenter) private var modals
    @Environment(\.kitTheme) private var theme
    /// Nil until asked, and while captions run (Hex allows one stream).
    @State private var hex: HexAvailability?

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

    private var orphanBytes: Int64 { state.orphans.reduce(0) { $0 + $1.bytes } }
    private var busy: Bool { state.isModelsLoading || state.hasActiveDownloads }

    var body: some View {
        SettingsPage(String(localized: "Models")) {
            KitIconButton("arrow.clockwise", label: String(localized: "Check again")) {
                Task {
                    await checkHex()
                    await state.refreshModelsAsync(force: true)
                }
            }
            .disabled(state.isModelsLoading)
        } content: {
            family(String(localized: "Speech recognition"), .recognition)
            family(String(localized: "Translation"), .translation)
            storage
        }
        .task { await state.refreshModelsAsync() }
        .task { await checkHex() }
    }

    private func checkHex() async {
        guard HexLocalAPI.isAppInstalled(), state.preferences.useHexRecognition, !state.isCaptioning else {
            hex = nil
            return
        }
        hex = await HexAvailability.probe()
    }

    /// Which recognizer captions use, when Hex is in the picture: without
    /// this the built-in model below looks required even when Hex serves.
    @ViewBuilder
    private var hexRow: some View {
        if HexLocalAPI.isAppInstalled() {
            if !state.preferences.useHexRecognition {
                SettingRow(symbol: "waveform.badge.minus", title: String(localized: "Hex"),
                           description: String(localized: "Turned off in Captions settings. Captions use the built-in model below.")) {
                    EmptyView()
                }
            } else if let hex {
                SettingRow(symbol: Self.hexSymbol(hex), title: String(localized: "Hex"),
                           description: Self.hexDescription(hex, engine: state.preferences.recognitionEngine,
                                                            language: state.preferences.spokenLanguage),
                           descriptionTone: Self.hexUsed(hex, engine: state.preferences.recognitionEngine) ? .neutral : .warning) {
                    StatusDot(color: Self.hexUsed(hex, engine: state.preferences.recognitionEngine) ? theme.success.fg : theme.iconFaint, pulsing: false)
                }
            }
        }
    }

    static func hexUsed(_ hex: HexAvailability, engine: RecognitionEngine = .auto) -> Bool {
        switch hex {
        case .ready: return true
        case .noLiveText: return engine == .hex
        default: return false
        }
    }

    static func hexSymbol(_ hex: HexAvailability) -> String {
        hexUsed(hex) ? "waveform.badge.checkmark" : "waveform.badge.exclamationmark"
    }

    static func hexDescription(_ hex: HexAvailability, engine: RecognitionEngine = .auto,
                               language: String? = nil) -> String {
        let live = HexModel.suggestions(for: language).first(where: \.live)?.name
        let fallback = engine == .hex
            ? String(localized: "Captions wait for Hex.")
            : String(localized: "Captions use the built-in model below.")
        switch hex {
        case .ready(let id):
            let model = HexModel.displayName(for: id)
            return String(localized: "Captions use Hex with \(model). The built-in model below is only needed when Hex isn't running.")
        case .noLiveText(let id):
            let model = HexModel.displayName(for: id)
            if engine == .hex {
                return String(localized: "Captions use Hex with \(model). It writes after each pause, so captions come later.")
            }
            guard let live else {
                return String(localized: "Hex is running, but \(model) only writes after a pause, too late for live captions. Captions use the built-in model below. To use it anyway, set Speech recognition to Hex.")
            }
            return String(localized: "Hex is running, but \(model) only writes after a pause, too late for live captions. Captions use the built-in model below. Choose \(live) in Hex to use Hex instead.")
        case .notRunning:
            return engine == .hex
                ? String(localized: "Hex isn't running. Open Hex to see captions.")
                : String(localized: "Hex isn't running. Captions use the built-in model below until you open Hex.")
        case .notInstalled:
            return String(localized: "Captions use the built-in model below.")
        case .unavailable(let reason):
            return String(localized: "Hex can't be used right now: \(reason)") + " " + fallback
        }
    }

    private func family(_ title: String, _ family: ModelAsset.Family) -> some View {
        KitSection(title) {
            if family == .recognition { hexRow }
            if state.assets.isEmpty && state.isModelsLoading {
                KitNote(String(localized: "Checking downloaded models…"))
            }
            ForEach(assets(family)) { status in
                SettingRow(symbol: family == .recognition ? "waveform" : "character.bubble",
                           title: status.asset.title,
                           description: subtitle(status),
                           descriptionTone: state.loadFailures[status.asset.id] != nil ? .danger : .neutral) {
                    AssetControl(state: state, status: status)
                }
                .help([status.asset.detail, status.asset.licence].compactMap { $0 }.joined(separator: "\n\n"))
            }
        }
    }

    private var storage: some View {
        KitSection(String(localized: "Storage")) {
            SettingRow(symbol: "internaldrive", title: String(localized: "Downloaded models"),
                       description: String(localized: "Models run on this Mac. Delete what you don't use.")) {
                Text(verbatim: state.isModelsLoading ? "…" : state.ownedTotal)
                    .kitType(TypeRole.label.tabularFigures)
                    .foregroundStyle(theme.textBase)
            }
            if let error = state.modelError {
                KitNote(error, tone: .danger)
            }
            if state.interruptedBytes > 0 {
                SettingRow(symbol: "arrow.down.circle.dotted", title: String(localized: "Unfinished downloads"),
                           description: ModelRegistry.format(state.interruptedBytes)) {
                    KitButton(String(localized: "Clear…"), kind: .danger, size: .row, action: confirmClearInterrupted)
                        .disabled(busy)
                }
            }
            if !state.orphans.isEmpty {
                SettingRow(symbol: "clock.arrow.circlepath", title: String(localized: "Files from older versions"),
                           description: ModelRegistry.format(orphanBytes)) {
                    KitButton(String(localized: "Delete…"), kind: .danger, size: .row, action: confirmDeleteOrphans)
                        .disabled(busy)
                }
                .help(state.orphans.map(\.name).joined(separator: "\n"))
            }
            if state.ownedBytes > 0 {
                SettingRow(symbol: "trash", title: String(localized: "All models"),
                           description: String(localized: "Anything you use again downloads once more")) {
                    KitButton(String(localized: "Remove all…"), kind: .danger, size: .row, action: confirmRemoveAll)
                }
            }
        }
    }

    private func subtitle(_ status: AssetStatus) -> String {
        Self.subtitle(status, inUse: status.asset.isInUse(), damaged: state.loadFailures[status.asset.id] != nil)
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

    private func confirmClearInterrupted() {
        modals?.confirm(Confirmation(
            title: String(localized: "Clear unfinished downloads?"),
            line: String(localized: "This frees \(ModelRegistry.format(state.interruptedBytes)). Completed models stay."),
            action: String(localized: "Clear"),
            perform: { Task { _ = await state.clearInterruptedDownloads() } }))
    }

    private func confirmDeleteOrphans() {
        modals?.confirm(Confirmation(
            title: String(localized: "Delete old model files?"),
            line: String(localized: "They belong to engines this version no longer uses. This frees \(ModelRegistry.format(orphanBytes))."),
            action: String(localized: "Delete"),
            perform: { Task { _ = await state.deleteOrphans() } }))
    }

    private func confirmRemoveAll() {
        modals?.confirm(Confirmation(
            title: String(localized: "Remove all downloaded models?"),
            line: String(localized: "This frees \(ModelRegistry.format(state.ownedBytes)). Anything you use again downloads once more."),
            action: String(localized: "Remove all"),
            perform: { Task { _ = await state.removeAllDownloads() } }))
    }
}
