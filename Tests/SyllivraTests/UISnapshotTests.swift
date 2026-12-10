import AppKit
import SwiftUI
import Testing

@testable import Syllivra

/// Renders the settings window, its dialogs and setup offscreen to PNG,
/// light and dark:
///
///     SYLLIVRA_SNAPSHOT_DIR=…/shots/hex/ui swift test --filter UISnapshot
///
/// Everything runs against in-memory preferences, invented model state and a
/// temporary transcript library; nothing is downloaded and no permission is
/// asked. The window chrome (traffic lights) is the system's and is not in
/// these renders; the content under it is.
@MainActor
@Suite("UI renders", .serialized, .enabled(if: Snapshot.directory != nil))
struct UISnapshotTests {
    // MARK: Fixtures

    private func withTemporaryLibrary<R>(_ body: (URL) async throws -> R) async throws -> R {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("syllivra-ui-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: library) }
        return try await TranscriptStore.$scopedSessionsDir.withValue(library) { try await body(library) }
    }

    /// The registry's real descriptors with invented disk state.
    private func fakeState(_ preferences: Preferences, speechInstalled: Bool = true) -> AppState {
        let state = AppState(preferences: preferences)
        state.markModelsLoadedForTesting()
        state.assets = ModelRegistry.assets().enumerated().map { index, asset in
            let installed = index == 0 ? speechInstalled : index == 2
            return AssetStatus(asset: asset, isInstalled: installed, isPartial: false,
                               bytesOnDisk: installed ? (asset.advertisedBytes ?? 0) : 0)
        }
        state.ownedBytes = state.assets.reduce(0) { $0 + $1.bytesOnDisk }
        state.ownedTotal = ModelRegistry.format(state.ownedBytes)
        return state
    }

    private func fakeSessions(in library: URL) throws -> [SessionRef] {
        func lines(_ texts: [(String, String?)], locale: String, target: String?) -> [Segment] {
            texts.enumerated().map { i, pair in
                Segment(i: i, t0: Double(i) * 6, t1: Double(i) * 6 + 5, text: pair.0, loc: locale,
                        tr: pair.1, trLoc: pair.1 == nil ? nil : target)
            }
        }
        let now = Date()
        let a = try TranscriptStore.saveSession(
            lines([("Welcome back, everyone. Let's start with the roadmap.",
                    "Willkommen zurück. Fangen wir mit der Roadmap an."),
                   ("The first milestone ships in March, if the review goes well.",
                    "Der erste Meilenstein erscheint im März, wenn die Prüfung gut läuft."),
                   ("Budget questions go to Priya before Friday.",
                    "Budgetfragen gehen bis Freitag an Priya."),
                   ("Any blockers on the design side?", "Gibt es Hindernisse beim Design?"),
                   ("Only the onboarding copy, which we review tomorrow.",
                    "Nur die Texte für die Einrichtung, die wir morgen prüfen.")],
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
            meta.endedAt = meta.startedAt.addingTimeInterval(38 * 60)
            // On disk too: the pane re-lists the (temporary) library.
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try? encoder.encode(meta).write(to: s.url.appendingPathComponent("meta.json"))
            return SessionRef(id: s.id, url: s.url, meta: meta)
        }
        return [titled(a, "Product sync"), b,
                titled(c, "Customer interview with a rather long title that should need to truncate somewhere")]
    }

    /// `view` at 2x after the main actor has run its tasks (a transcript's
    /// lines load in one).
    private func render<V: View>(_ view: V, size: CGSize, mode: Snapshot.Mode, settle: Duration = .milliseconds(500))
        async -> NSBitmapImageRep {
        KitTest.registerFonts()
        Snapshot.prepare()
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = RetinaWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = mode.appearance
        window.contentView = host
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFront(nil)
        // Lets the views' tasks (a transcript's lines) run and land.
        try? await Task.sleep(for: settle)
        window.layoutIfNeeded()
        let rep = Snapshot.bitmap(of: host)
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        return rep
    }

    // MARK: Settings

    private func settingsShot(_ pane: SettingsPane, _ mode: Snapshot.Mode, name: String,
                              sessions: Bool = false, height: CGFloat? = nil,
                              configure: (AppState, ModalCenter) throws -> Void = { _, _ in }) async throws {
        try await withTemporaryLibrary { library in
            try await withIsolatedPreferences { @MainActor preferences in
                let state = fakeState(preferences)
                state.sessions = sessions ? try fakeSessions(in: library) : []
                let navigation = SettingsNavigation()
                navigation.selection = pane
                let modals = ModalCenter()
                try configure(state, modals)
                var size = SettingsWindowController.defaultSize
                if let height { size.height = height }
                let rep = await render(SettingsRootView(state: state, navigation: navigation, modals: modals),
                                 size: size, mode: mode)
                #expect(Snapshot.contentFraction(of: rep) > 0.02, "blank settings render: \(name)")
                try Snapshot.write(rep, name: "\(name)-\(mode.rawValue)")
            }
        }
    }

    @Test("every settings pane", arguments: Snapshot.Mode.allCases)
    func panes(_ mode: Snapshot.Mode) async throws {
        try await settingsShot(.captions, mode, name: "settings-captions")
        try await settingsShot(.captions, mode, name: "settings-captions-full", height: 1640)
        try await settingsShot(.translation, mode, name: "settings-translation-off")
        try await settingsShot(.translation, mode, name: "settings-translation-on") { state, _ in state.translateTo = "de" }
        try await settingsShot(.library, mode, name: "settings-models")
        try await settingsShot(.transcripts, mode, name: "settings-transcripts", sessions: true)
        try await settingsShot(.transcripts, mode, name: "settings-transcripts-empty")
        try await settingsShot(.general, mode, name: "settings-general")
        try await settingsShot(.general, mode, name: "settings-general-full", height: 1500)
    }

    @Test("settings states: models, download, captions off-screen", arguments: Snapshot.Mode.allCases)
    func states(_ mode: Snapshot.Mode) async throws {
        try await settingsShot(.library, mode, name: "settings-models-states", height: 1000) { state, _ in
            let assets = ModelRegistry.assets()
            state.assets = assets.enumerated().map { index, asset in
                switch index {
                case 0: AssetStatus(asset: asset, isInstalled: true, isPartial: false,
                                    bytesOnDisk: asset.advertisedBytes ?? 0)
                case 1: AssetStatus(asset: asset, isInstalled: false, isPartial: true,
                                    bytesOnDisk: (asset.advertisedBytes ?? 0) / 3)
                default: AssetStatus(asset: asset, isInstalled: false, isPartial: false, bytesOnDisk: 0)
                }
            }
            state.loadFailures = [assets[0].id: "Synthetic damaged model"]
            state.orphans = [OrphanedModelFiles(name: "whisper-large-v3", bytes: 1_500_000_000)]
        }
        try await settingsShot(.library, mode, name: "settings-models-downloading") { state, _ in
            let asset = ModelRegistry.assets()[1]
            state.activeDownload = asset.id
            let total = asset.advertisedBytes ?? 1_000_000_000
            state.downloadProgress = DownloadProgress(fraction: 0.42, note: "", completed: Int64(Double(total) * 0.42),
                                                      total: total)
        }
        for percent in [40, 0] {
            try await settingsShot(.captions, mode, name: "settings-captions-background-\(percent)") { state, _ in
                var style = state.style
                style.backgroundOpacity = Double(percent) / 100
                state.style = style
                state.translateTo = "de"
            }
        }
        try await settingsShot(.captions, mode, name: "settings-captions-hidden") { state, _ in
            var style = state.style
            style.hidden = true
            state.style = style
        }
    }

    @Test("dialogs over the window", arguments: Snapshot.Mode.allCases)
    func dialogs(_ mode: Snapshot.Mode) async throws {
        try await settingsShot(.library, mode, name: "modal-confirm-delete") { _, modals in
            modals.confirm(Confirmation(title: "Delete Parakeet TDT 0.6B?",
                                        line: "This frees 634 MB. You can download it again later.",
                                        action: "Delete", perform: {}))
        }
        try await settingsShot(.translation, mode, name: "modal-translation-picker") { state, modals in
            state.translateTo = "de"
            modals.present(.translationPicker)
        }
        try await settingsShot(.transcripts, mode, name: "modal-rename", sessions: true) { state, modals in
            modals.present(.rename(RenameDraft(session: state.sessions[0])))
        }
        try await settingsShot(.general, mode, name: "modal-credits") { _, modals in modals.present(.credits) }
    }

    // MARK: Setup

    private enum SetupScene: String, CaseIterable {
        case start, downloading, done, error
        case permissionNeeded = "permission-needed", permissionOff = "permission-off",
             waitingForPermission = "model-ready-permission-needed"
    }

    @Test("setup, every reachable state", arguments: Snapshot.Mode.allCases)
    func setup(_ mode: Snapshot.Mode) async throws {
        for scene in SetupScene.allCases {
            try await withIsolatedPreferences { @MainActor preferences in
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
                    permission = .off
                    model.phase = .working
                case .downloading:
                    model.phase = .working
                    permission = .granted
                    state.activeDownload = speech.id
                    let total = speech.advertisedBytes ?? 1_000_000_000
                    state.downloadProgress = DownloadProgress(fraction: 0.4, note: "",
                                                              completed: Int64(Double(total) * 0.4), total: total)
                case .done:
                    model.phase = .done
                case .error:
                    model.phase = .working
                    permission = .granted
                    state.modelError = "The network connection was lost."
                }
                let rep = await render(OnboardingView(model: model, onFinish: {}, permissionOverride: permission),
                                       size: OnboardingView.size, mode: mode, settle: .milliseconds(100))
                #expect(Snapshot.contentFraction(of: rep) > 0.02, "blank setup render: \(scene)")
                try Snapshot.write(rep, name: "setup-\(scene.rawValue)-\(mode.rawValue)")
            }
        }
    }

    // MARK: Menu-bar panel

    @Test("menu-bar panel: idle, running, submenu, failure", arguments: Snapshot.Mode.allCases)
    func menuPanel(_ mode: Snapshot.Mode) async throws {
        func input(_ session: CaptionSessionState, status: String, recording: Int? = nil,
                   failure: CaptionPipeline.StartFailureAction? = nil) -> StatusMenuModel.Input {
            StatusMenuModel.Input(session: session, statusLine: status, recordingMinutes: recording,
                                  bubbleHidden: false, translateTo: "de", targets: ["en", "de", "ja"],
                                  needsSetup: false, failureAction: failure,
                                  toggleShortcut: HotKeyCenter.Action.toggleCaptions.defaultShortcut,
                                  bubbleShortcut: HotKeyCenter.Action.toggleBubble.defaultShortcut)
        }
        let scenes: [(String, StatusMenuModel.Input, Date?, (StatusPanelModel) -> Void)] = [
            ("idle", input(.idle, status: "Captions off"), nil, { _ in }),
            ("running", input(.running, status: "Listening · German"), Date().addingTimeInterval(-754), { m in
                m.highlighted = 1 }),
            ("recording", input(.running, status: "Listening", recording: 12), Date().addingTimeInterval(-754), { _ in }),
            ("submenu", input(.idle, status: "Captions off"), nil, { m in
                m.highlighted = m.rows.firstIndex { $0.title == String(localized: "Translate to") }
                _ = m.openSubmenu() }),
            ("failure", input(.idle, status: "Screen & System Audio Recording is off",
                              failure: .openPrivacySettings), nil, { _ in }),
            ("stopping", input(.stopping, status: "Stopping…"), nil, { _ in }),
        ]
        for (name, input, started, configure) in scenes {
            let model = StatusPanelModel(entries: StatusMenuModel.entries(input), startedAt: started)
            configure(model)
            let view = StatusPanelView(model: model) { _ in }
            let host = NSHostingView(rootView: view)
            let size = host.fittingSize
            let rep = await render(view, size: size, mode: mode, settle: .milliseconds(50))
            #expect(Snapshot.contentFraction(of: rep) > 0.02, "blank panel render: \(name)")
            try Snapshot.write(rep, name: "menu-panel-\(name)-\(mode.rawValue)")
        }
    }

    // MARK: Other languages

    /// German and Japanese renders of one pane, through the real catalog:
    /// compiled the way `build-app.sh` compiles it and served in place of
    /// the test host's (empty) main bundle.
    @Test("General and Captions in German and Japanese", arguments: ["de", "ja"])
    func localized(_ language: String) async throws {
        let compiled = try LocalizedMainBundle.compileCatalog()
        defer { try? FileManager.default.removeItem(at: compiled) }
        LocalizedMainBundle.use(compiled.appendingPathComponent("\(language).lproj"))
        defer { LocalizedMainBundle.use(nil) }
        #expect(String(localized: "General") != "General", "catalog not in effect for \(language)")
        try await settingsShot(.general, .light, name: "settings-general-\(language)", height: 1500)
        try await settingsShot(.captions, .dark, name: "settings-captions-\(language)")
    }
}

/// The test host's main bundle, answering from a compiled catalog while a
/// localized render runs. `String(localized:)` reads `Bundle.main`.
final class LocalizedMainBundle: Bundle, @unchecked Sendable {
    nonisolated(unsafe) private static var lproj: Bundle?
    nonisolated(unsafe) private static var original: AnyClass?

    /// Serves `directory`'s strings from `Bundle.main`; nil restores it.
    static func use(_ directory: URL?) {
        if let directory {
            lproj = Bundle(url: directory)
            if original == nil { original = object_getClass(Bundle.main) }
            object_setClass(Bundle.main, LocalizedMainBundle.self)
        } else {
            lproj = nil
            if let original { object_setClass(Bundle.main, original) }
        }
    }

    private func lookup(_ key: String, _ value: String?, _ table: String?) -> String {
        Self.lproj?.localizedString(forKey: key, value: value, table: table) ?? value ?? key
    }

    override func localizedString(forKey key: String, value: String?, table tableName: String?) -> String {
        lookup(key, value, tableName)
    }

    // The entry points `String(localized:)` takes on this OS.
    override func __localizedString(forKey key: String, value: String?, table: String?,
                                    localizations: [String]?) -> String {
        lookup(key, value, table)
    }

    @objc(_localizedStringForKey:value:table:localizations:)
    func privateLocalizedString(_ key: String, value: String?, table: String?, localizations: [String]?) -> String {
        lookup(key, value, table)
    }

    @objc(localizedStringForKey:value:table:localization:)
    func localizedStringForLocalization(_ key: String, value: String?, table: String?,
                                        localization: String?) -> String {
        lookup(key, value, table)
    }

    /// `Resources/Localizable.xcstrings` compiled into `<lang>.lproj`
    /// folders in a temporary directory.
    static func compileCatalog() throws -> URL {
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("syllivra-strings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["xcstringstool", "compile",
                             Snapshot.repoRoot.appendingPathComponent("Resources/Localizable.xcstrings").path,
                             "--output-directory", out.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        return out
    }
}
