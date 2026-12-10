import AppKit
import SwiftUI
import Testing

@testable import Syllivra

/// Renders the app's real windows and views offscreen to PNG, so the UI can be
/// inspected without Screen Recording. Disabled unless `SYLLIVRA_SNAPSHOT_DIR`
/// is set, so the normal suite is unaffected:
///
///     SYLLIVRA_SNAPSHOT_DIR=/some/dir swift test --filter Snapshot
///
/// Everything runs against in-memory preferences and a temporary transcript
/// library; no model is loaded, nothing is downloaded, no permission is asked.
/// See `Snapshot` for what offscreen rendering cannot capture.
@MainActor
@Suite("Snapshot renders", .serialized, .enabled(if: Snapshot.directory != nil))
struct SnapshotRenderTests {
    // MARK: Fixtures

    /// A transcript library that exists only for this run.
    private func withTemporaryLibrary<R>(_ body: (URL) throws -> R) throws -> R {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("syllivra-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: library) }
        return try TranscriptStore.$scopedSessionsDir.withValue(library) { try body(library) }
    }

    /// The registry's real descriptors with invented disk state. Nothing here
    /// touches the models folder.
    private func fakeAssets(speechInstalled: Bool = true) -> [AssetStatus] {
        ModelRegistry.assets().enumerated().map { index, asset in
            let installed = index == 0 ? speechInstalled : index == 2
            return AssetStatus(asset: asset, isInstalled: installed, isPartial: false,
                               bytesOnDisk: installed ? (asset.advertisedBytes ?? 0) : 0)
        }
    }

    private func fakeState(_ preferences: Preferences, speechInstalled: Bool = true) -> AppState {
        let state = AppState(preferences: preferences)
        state.assets = fakeAssets(speechInstalled: speechInstalled)
        state.ownedBytes = state.assets.reduce(0) { $0 + $1.bytesOnDisk }
        state.ownedTotal = state.ownedBytes > 0 ? ModelRegistry.format(state.ownedBytes) : "nothing downloaded"
        return state
    }

    private func fakeSessions(in library: URL) throws -> [SessionRef] {
        func lines(_ texts: [(String, String?)], locale: String, target: String?) -> [Segment] {
            texts.enumerated().map { i, pair in
                Segment(i: i, t0: Double(i) * 4, t1: Double(i) * 4 + 3.5, text: pair.0, loc: locale,
                        tr: pair.1, trLoc: pair.1 == nil ? nil : target)
            }
        }
        let now = Date()
        let a = try TranscriptStore.saveSession(
            lines([("Welcome back, everyone. Let's start with the roadmap.", "Willkommen zurück. Fangen wir mit der Roadmap an."),
                   ("The first milestone ships in March.", "Der erste Meilenstein erscheint im März.")],
                   locale: "en", target: "de"),
            locale: "en", translateTo: "de", startedAt: now.addingTimeInterval(-3_600), in: library)
        let b = try TranscriptStore.saveSession(
            lines([("Das Wetter ist heute wirklich schön.", "The weather is really nice today.")] +
                  (1..<41).map { ("Zeile \($0).", nil) }, locale: "de", target: "en"),
            locale: "de", translateTo: "en", startedAt: now.addingTimeInterval(-86_400 * 2), in: library)
        let c = try TranscriptStore.saveSession(
            lines((0..<128).map { ("Sample line \($0).", nil) }, locale: "en", target: nil),
            locale: "en", translateTo: nil, startedAt: now.addingTimeInterval(-86_400 * 9), in: library)
        func titled(_ s: SessionRef, _ title: String) -> SessionRef {
            var meta = s.meta
            meta.title = title
            return SessionRef(id: s.id, url: s.url, meta: meta)
        }
        return [titled(a, "Product sync"), b,
                titled(c, "Customer interview with a rather long title that should need to truncate somewhere")]
    }

    private final class ToolbarDelegate: NSObject, NSToolbarDelegate {
        let id = NSToolbarItem.Identifier("snapshot.sidebar")
        func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { [id] }
        func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { [id] }
        func toolbar(_ t: NSToolbar, itemForItemIdentifier i: NSToolbarItem.Identifier,
                     willBeInsertedIntoToolbar f: Bool) -> NSToolbarItem? {
            let item = NSToolbarItem(itemIdentifier: i)
            item.label = "Hide sidebar"
            item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: nil)
            item.isNavigational = true
            return item
        }
    }

    // MARK: 1. Setup window

    private enum SetupScene: String, CaseIterable {
        case start, downloading, done, error
        case permissionNeeded = "permission-needed", permissionOff = "permission-off",
             waitingForPermission = "model-ready-permission-needed"
    }

    private func setupShot(_ scene: SetupScene, _ mode: Snapshot.Mode) throws {
        try withIsolatedPreferences { preferences in
            Snapshot.prepare()
            let state = fakeState(preferences, speechInstalled: scene == .waitingForPermission)
            let model = OnboardingModel(state: state, defaults: InMemoryDefaults(),
                                        probe: { false }, requestPermission: {},
                                        isInstalled: { false }, download: { _ in }, startCaptions: {})
            let speech = SpeechModel.asset()
            var permission: AppPermission.Status = .notAsked
            switch scene {
            case .start:
                break
            case .permissionNeeded, .waitingForPermission:
                model.phase = .working
            case .permissionOff:
                // macOS was asked once and the answer was no: the row offers System Settings.
                permission = .off
                model.phase = .working
            case .downloading:
                model.phase = .working
                permission = .granted
                state.activeDownload = speech.id
                let total = speech.advertisedBytes ?? 1_000_000_000
                state.downloadProgress = DownloadProgress(fraction: 0.4, note: "Downloading…",
                                                          completed: Int64(Double(total) * 0.4), total: total)
            case .done:
                model.phase = .done
            case .error:
                model.phase = .working
                permission = .granted
                state.modelError = "Could not download the speech model: the network connection was lost."
            }
            let view = Snapshot.host(OnboardingView(model: model, onFinish: {}, permissionOverride: permission),
                                     size: OnboardingView.size)
            let rep = Snapshot.windowShot(of: view, title: "Set up Syllivra", mode: mode,
                                          styleMask: [.titled, .closable])
            #expect(Snapshot.contentFraction(of: rep) > 0.02, "blank setup render: \(scene)")
            try Snapshot.write(rep, name: "setup-\(scene.rawValue)-\(mode.rawValue)")
        }
    }

    @Test("first-run setup window, every reachable state", arguments: Snapshot.Mode.allCases)
    func setupWindow(_ mode: Snapshot.Mode) throws {
        for scene in SetupScene.allCases { try setupShot(scene, mode) }
    }

    // MARK: 2 and 5. Settings window

    private func settingsShot(_ pane: SettingsPane, _ mode: Snapshot.Mode, name: String,
                              sessions: Bool = false, advanced: Bool = false,
                              height: CGFloat? = nil,
                              configure: (AppState) -> Void = { _ in }) throws {
        try withTemporaryLibrary { library in
            try withIsolatedPreferences { preferences in
                Snapshot.prepare()
                let state = fakeState(preferences)
                state.sessions = sessions ? try fakeSessions(in: library) : []
                configure(state)
                let root = SettingsRootView(state: state, initialPane: pane, captionsShowsAdvanced: advanced)
                    .frame(minWidth: 760, minHeight: 480)
                    .background(VibrantBackground())
                var size = SettingsWindowController.defaultSize
                if let height { size.height = height }
                let view = Snapshot.host(root, size: size)
                let delegate = ToolbarDelegate()
                let toolbar = NSToolbar(identifier: "snapshot.settings")
                toolbar.delegate = delegate
                toolbar.displayMode = .iconOnly
                toolbar.insertItem(withItemIdentifier: delegate.id, at: 0)
                let rep = Snapshot.windowShot(of: view, title: pane.windowTitle, mode: mode, toolbar: toolbar)
                #expect(Snapshot.contentFraction(of: rep) > 0.02, "blank settings render: \(name)")
                try Snapshot.write(rep, name: "\(name)-\(mode.rawValue)")
            }
        }
    }

    @Test("every Settings page", arguments: Snapshot.Mode.allCases)
    func settingsPages(_ mode: Snapshot.Mode) throws {
        try settingsShot(.setup, mode, name: "settings-general")
        try settingsShot(.captions, mode, name: "settings-captions")
        try settingsShot(.captions, mode, name: "settings-captions-advanced", advanced: true, height: 2100)
        try settingsShot(.library, mode, name: "settings-models")
        try settingsShot(.transcripts, mode, name: "settings-transcripts-empty")
    }

    @Test("Settings states: full General page, model states",
          arguments: Snapshot.Mode.allCases)
    func settingsStates(_ mode: Snapshot.Mode) throws {
        try settingsShot(.setup, mode, name: "settings-general-full", height: 1500)
        try settingsShot(.library, mode, name: "settings-models-states") { state in
            let assets = ModelRegistry.assets()
            state.assets = assets.enumerated().map { index, asset in
                switch index {
                case 0: AssetStatus(asset: asset, isInstalled: true, isPartial: false,
                                    bytesOnDisk: asset.advertisedBytes ?? 0)
                case 1: AssetStatus(asset: asset, isInstalled: false, isPartial: true,
                                    bytesOnDisk: (asset.advertisedBytes ?? 0) / 3)
                default: AssetStatus(asset: asset, isInstalled: true, isPartial: false,
                                     bytesOnDisk: asset.advertisedBytes ?? 0)
                }
            }
            state.loadFailures = [assets[0].id: "Synthetic damaged model"]
            state.orphans = [OrphanedModelFiles(name: "whisper-large-v3", bytes: 1_500_000_000)]
        }
    }

    @Test("transcripts list with three sessions", arguments: Snapshot.Mode.allCases)
    func transcriptsList(_ mode: Snapshot.Mode) throws {
        try settingsShot(.transcripts, mode, name: "settings-transcripts-3-sessions", sessions: true)
    }

    // MARK: 3. Caption bubble: see BubbleSnapshotTests

    @Test("Settings: the Background slider in the Caption bubble group", arguments: Snapshot.Mode.allCases)
    func settingsBackgroundSlider(_ mode: Snapshot.Mode) throws {
        for percent in [40, 0] {
            try settingsShot(.captions, mode, name: "settings-captions-background-\(percent)") { state in
                var style = state.style
                style.backgroundOpacity = Double(percent) / 100
                state.style = style
                state.translateTo = "de"
            }
        }
    }

    // MARK: 4. Menu-bar menu

    /// The menu `StatusMenu` builds, from the same `StatusMenuModel` entries,
    /// drawn row by row.
    ///
    /// AppKit offers no way to draw an open `NSMenu` into a bitmap (menus are
    /// window-server windows), so this re-draws the model's entries (title,
    /// check mark, key equivalent with modifiers, submenu arrow, enabled,
    /// separators) in a view. Row metrics and the material are a close
    /// imitation, not the system's.
    private struct MenuReplica: View {
        let entries: [StatusMenuModel.Entry]
        @Environment(\.colorScheme) private var scheme

        private func keyText(_ key: StatusMenuModel.KeyEquivalent) -> String {
            var s = ""
            if key.modifiers.contains(.control) { s += "⌃" }
            if key.modifiers.contains(.option) { s += "⌥" }
            if key.modifiers.contains(.shift) { s += "⇧" }
            if key.modifiers.contains(.command) { s += "⌘" }
            return s + key.character.uppercased()
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                    switch entry {
                    case .separator:
                        Divider().padding(.vertical, 5).padding(.horizontal, 10)
                    case let .status(title, recording):
                        row(check: false, dot: recording, title: title, trailing: nil, enabled: false)
                    case let .action(_, title, key, enabled, checked):
                        row(check: checked, dot: false, title: title, trailing: key.map(keyText), enabled: enabled)
                    case let .submenu(title, _):
                        row(check: false, dot: false, title: title, trailing: "›", enabled: true)
                    }
                }
            }
            .padding(.vertical, 6)
            .fixedSize()
            .frame(minWidth: 240)
            .background(scheme == .dark ? Color(white: 0.18, opacity: 0.96) : Color(white: 0.96, opacity: 0.96))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.12)))
            .padding(10)
        }

        private func row(check: Bool, dot: Bool, title: String, trailing: String?, enabled: Bool) -> some View {
            HStack(spacing: 4) {
                Group {
                    if check { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)) }
                    else if dot { Circle().fill(Color.red).frame(width: 8, height: 8) }
                    else { Color.clear }
                }
                .frame(width: 14)
                Text(verbatim: title).fixedSize()
                Spacer(minLength: 28)
                if let trailing { Text(verbatim: trailing).foregroundStyle(.secondary) }
            }
            .font(.system(size: 13))
            .foregroundStyle(enabled ? .primary : .tertiary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .frame(minHeight: 22)
        }
    }

    private enum MenuScene: String, CaseIterable {
        case setupNeeded = "idle", idle = "idle-setup-done", running, error, translate = "translate-submenu"
    }

    private func menuInput(_ scene: MenuScene) -> StatusMenuModel.Input {
        var input = StatusMenuModel.Input(
            session: .idle, statusLine: String(localized: "Captions off"), recordingMinutes: nil,
            bubbleHidden: false, translateTo: nil, targets: ["en", "de", "fr"],
            needsSetup: scene == .setupNeeded, failureAction: nil,
            toggleShortcut: HotKeyCenter.Action.toggleCaptions.defaultShortcut,
            bubbleShortcut: HotKeyCenter.Action.toggleBubble.defaultShortcut)
        switch scene {
        case .running, .translate:
            input.session = .running
            input.statusLine = String(localized: "Listening")
            input.recordingMinutes = 12
            input.translateTo = "de"
        case .error:
            input.statusLine = String(localized: "Syllivra needs permission to hear your Mac. Allow it under Screen & System Audio Recording.")
            input.failureAction = .openPrivacySettings
        default:
            break
        }
        return input
    }

    private func menuShot(_ scene: MenuScene, mode: Snapshot.Mode) throws {
        Snapshot.prepare()
        let entries = StatusMenuModel.entries(menuInput(scene))
        func render(_ entries: [StatusMenuModel.Entry]) -> NSBitmapImageRep {
            let content = Snapshot.host(MenuReplica(entries: entries)
                .environment(\.colorScheme, mode == .dark ? .dark : .light), size: .zero)
            content.frame.size = content.fittingSize
            content.appearance = mode.appearance
            let window = NSWindow(contentRect: content.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = mode.appearance
            window.contentView = content
            let rep = Snapshot.bitmap(of: content)
            window.contentView = nil
            window.close()
            return rep
        }
        let menuRep = render(entries)
        var subRep: NSBitmapImageRep?
        var subIndex = 0
        if scene == .translate,
           let index = entries.firstIndex(where: { if case .submenu = $0 { true } else { false } }),
           case let .submenu(_, children) = entries[index] {
            subRep = render(children)
            subIndex = index
        }
        let width: CGFloat = 320 + menuRep.size.width + max(0, (subRep?.size.width ?? 0) - 24) + 40
        let height = max(menuRep.size.height, (subRep?.size.height ?? 0) + 120) + 100
        let stage = Snapshot.backdrop(size: NSSize(width: width, height: height), mode: mode)
        let running = menuInput(scene).session.isActive
        Snapshot.draw(into: stage) { r in
            let barHeight: CGFloat = 28
            let bar = CGRect(x: 0, y: r.height - barHeight, width: r.width, height: barHeight)
            (mode == .dark ? NSColor(white: 0.1, alpha: 0.72) : NSColor(white: 0.92, alpha: 0.72)).setFill()
            bar.fill()
            // The status item as StatusMenu.updateIcon draws it.
            let rect = CGRect(x: 330, y: r.height - barHeight + 5, width: 18, height: 18)
            NSApp.applicationIconImage?.draw(in: rect, from: .zero, operation: .sourceOver,
                                             fraction: StatusMenu.iconOpacity(running: running))
            if scene == .running || scene == .translate {
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: NSRect(x: rect.maxX - 7, y: rect.maxY - 7, width: 6, height: 6)).fill()
            }
        }
        let menuOrigin = CGPoint(x: 320, y: stage.size.height - 28 - menuRep.size.height - 4)
        Snapshot.composite(menuRep, onto: stage, at: menuOrigin)
        if let subRep {
            // Next to its row: 10 pt padding + 6 pt inset + rows of 22 / 11.
            var y = menuOrigin.y + menuRep.size.height - 16
            for entry in entries[..<subIndex] {
                if case .separator = entry { y -= 11 } else { y -= 22 }
            }
            Snapshot.composite(subRep, onto: stage,
                               at: CGPoint(x: menuOrigin.x + menuRep.size.width - 24, y: y - subRep.size.height + 10))
        }
        #expect(Snapshot.contentFraction(of: menuRep) > 0.01, "blank menu render")
        try Snapshot.write(stage, name: "menu-\(scene.rawValue)-\(mode.rawValue)")
    }

    @Test("menu-bar menu", arguments: Snapshot.Mode.allCases)
    func statusMenu(_ mode: Snapshot.Mode) throws {
        for scene in MenuScene.allCases { try menuShot(scene, mode: mode) }
    }
}
