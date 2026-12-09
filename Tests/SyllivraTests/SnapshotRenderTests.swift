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
        // Replicas: the real view reads the live macOS permission, which a
        // test cannot force, so these re-compose its working step.
        case permissionNeeded = "permission-needed-replica", permissionOff = "permission-off-replica",
             waitingForPermission = "model-ready-permission-needed-replica"
    }

    /// OnboardingView's working step with a chosen permission state (header,
    /// form and footer metrics copied; the icon is a stand-in).
    private struct SetupWorkingReplica: View {
        let state: AppState
        let status: AppPermission.Status
        let installed: Bool
        var body: some View {
            VStack(spacing: 0) {
                VStack(spacing: 6) {
                    Image(systemName: "app.fill").resizable().frame(width: 64, height: 64)
                    Text("Live subtitles for anything your Mac is playing.")
                        .font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                }
                .frame(maxWidth: 460).padding(.top, 24).padding(.bottom, 4)
                Form {
                    Section {
                        PermissionRow(permission: .screenRecording, status: status)
                        let asset = SpeechModel.asset()
                        LabeledContent {
                            if installed {
                                Text("Downloaded").foregroundStyle(.secondary)
                            } else if let st = state.assets.first(where: { $0.asset.id == asset.id }) {
                                AssetControl(state: state, status: st, prominent: true)
                            }
                        } label: {
                            Text("Speech model")
                            Text(verbatim: ModelRegistry.format(asset.advertisedBytes ?? 0))
                        }
                    }
                }
                .formStyle(.grouped)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                Divider()
                HStack { Spacer() }.padding(.horizontal, 20).padding(.vertical, 14)
            }
            .frame(width: 560, height: 480)
        }
    }

    private func setupShot(_ scene: SetupScene, _ mode: Snapshot.Mode) throws {
        try withIsolatedPreferences { preferences in
            Snapshot.prepare()
            let state = fakeState(preferences, speechInstalled: scene == .waitingForPermission)
            let model = OnboardingModel(state: state, defaults: InMemoryDefaults(),
                                        probe: { false }, requestPermission: {},
                                        isInstalled: { false }, download: { _ in }, startCaptions: {})
            let speech = SpeechModel.asset()
            switch scene {
            case .start:
                break
            case .permissionNeeded, .waitingForPermission:
                model.phase = .working
            case .permissionOff:
                // macOS was asked once and the answer was no: the row offers System Settings.
                preferences.setPermissionAsked(.screenRecording)
                model.phase = .working
            case .downloading:
                model.phase = .working
                state.activeDownload = speech.id
                let total = speech.advertisedBytes ?? 1_000_000_000
                state.downloadProgress = DownloadProgress(fraction: 0.4, note: "Downloading…",
                                                          completed: Int64(Double(total) * 0.4), total: total)
            case .done:
                model.phase = .done
            case .error:
                model.phase = .working
                state.modelError = "Could not download the speech model: the network connection was lost."
            }
            let replica: (AppPermission.Status, Bool)? = switch scene {
            case .permissionNeeded: (.notAsked, false)
            case .permissionOff: (.off, false)
            case .waitingForPermission: (.notAsked, true)
            default: nil
            }
            let view: NSView
            if let (status, installed) = replica {
                view = Snapshot.host(SetupWorkingReplica(state: state, status: status, installed: installed),
                                     size: CGSize(width: 560, height: 480))
            } else {
                view = Snapshot.host(OnboardingView(model: model, onFinish: {}), size: CGSize(width: 560, height: 480))
            }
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
                              sessions: Bool = false) throws {
        try withTemporaryLibrary { library in
            try withIsolatedPreferences { preferences in
                Snapshot.prepare()
                let state = fakeState(preferences)
                state.sessions = sessions ? try fakeSessions(in: library) : []
                let root = SettingsRootView(state: state, initialPane: pane)
                    .frame(minWidth: 760, minHeight: 480)
                    .background(VibrantBackground())
                let view = Snapshot.host(root, size: SettingsWindowController.defaultSize)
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
        try settingsShot(.library, mode, name: "settings-models")
        try settingsShot(.transcripts, mode, name: "settings-transcripts-empty")
    }

    @Test("transcripts list with three sessions", arguments: Snapshot.Mode.allCases)
    func transcriptsList(_ mode: Snapshot.Mode) throws {
        try settingsShot(.transcripts, mode, name: "settings-transcripts-3-sessions", sessions: true)
    }

    // MARK: 3. Caption bubble

    private let twoLines = [
        CaptionHistoryEntry(sentenceID: 1, original: "So the first thing we need to figure out is where the budget is going."),
        CaptionHistoryEntry(sentenceID: 2, original: "And honestly, I think we can ship that a week earlier than planned."),
    ]
    private let translated = [
        CaptionHistoryEntry(sentenceID: 1, original: "Wir müssen zuerst klären, wohin das Budget fließt.",
                            translation: "First we need to clarify where the budget is going."),
        CaptionHistoryEntry(sentenceID: 2, original: "Ehrlich gesagt können wir eine Woche früher liefern.",
                            translation: "Honestly, we can deliver a week earlier."),
    ]
    private let speakers = [
        CaptionHistoryEntry(sentenceID: 1, original: "Can everyone see the slides?", speakerLabel: "Speaker 1"),
        CaptionHistoryEntry(sentenceID: 2, original: "Yes, but the text is a little small.", speakerLabel: "Speaker 2"),
    ]

    /// Renders the real overlay panel's content view over a photo-like stage.
    private func bubbleShot(name: String, mode: Snapshot.Mode, style: CaptionStyle,
                            entries: [CaptionHistoryEntry], controlsVisible: Bool = false,
                            recording: Bool = false, savedStatus: String? = nil,
                            reserveTranslation: Bool = false) throws {
        try withIsolatedPreferences { preferences in
            Snapshot.prepare()
            var style = style
            style.hidden = false
            preferences.captionStyle = style
            let window = OverlayWindow()
            window.appearance = mode.appearance
            window.reservesTranslationRow = reserveTranslation
            window.isRecording = recording
            if entries.isEmpty { window.reveal() } else { window.showHistory(entries) }
            // The panel is never needed on screen: its view tree renders without it.
            window.orderOut(nil)
            guard let surface = window.contentView else { Issue.record("no content view"); return }
            surface.frame = NSRect(origin: .zero, size: window.frame.size)
            // Let the deferred scroll-to-latest run, as it does on screen.
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if controlsVisible { Self.revealControls(in: surface) }
            if let savedStatus { window.showTranscriptSaveStatus(savedStatus, open: {}) }
            // The content view, not the surface: `cacheDisplay` stops at the
            // surface's NSVisualEffectView and returns only its flat fill.
            let content = window.surface.content
            let bubble = Snapshot.bitmap(of: content)
            let stageSize = NSSize(width: max(bubble.size.width + 160, 1200), height: bubble.size.height + 220)
            let stage = Snapshot.backdrop(size: stageSize, mode: mode)
            let origin = CGPoint(x: (stageSize.width - bubble.size.width) / 2, y: 64)
            let effective = window.effectiveStyle
            if effective.glassStyle == CaptionStyle.solidGlass {
                Snapshot.glassUnderlay(on: stage, frame: CGRect(origin: origin, size: bubble.size),
                                       cornerRadius: effective.cornerRadius,
                                       tint: (effective.tintColor ?? NSColor(white: 0.06, alpha: 1)))
            } else {
                // Approximation of the window-server material (see `Snapshot`).
                // The scrim on top of it is the app's own, drawn by the
                // content view and therefore in the bitmap already.
                let regular = effective.glassStyle == CaptionStyle.regularGlass
                Snapshot.glassUnderlay(
                    on: stage, frame: CGRect(origin: origin, size: bubble.size),
                    cornerRadius: effective.cornerRadius,
                    tint: regular ? NSColor(white: 0.10, alpha: 0.30) : NSColor(white: 1, alpha: 0.12))
            }
            Snapshot.composite(bubble, onto: stage, at: origin)
            #expect(entries.isEmpty || Snapshot.contentFraction(of: bubble) > 0.002, "blank bubble render: \(name)")
            try Snapshot.write(stage, name: "\(name)-\(mode.rawValue)")
            window.contentView = nil
            window.close()
        }
    }

    private static func revealControls(in view: NSView) {
        for sub in view.subviews {
            if sub is AccessibleIconButton { sub.alphaValue = 1 }
            revealControls(in: sub)
        }
    }

    @Test("caption bubble: text, translation, speakers, controls", arguments: Snapshot.Mode.allCases)
    func bubbleStates(_ mode: Snapshot.Mode) throws {
        let base = CaptionStyle()
        try bubbleShot(name: "bubble-two-lines", mode: mode, style: base, entries: twoLines)
        try bubbleShot(name: "bubble-translation", mode: mode, style: base, entries: translated)
        try bubbleShot(name: "bubble-speakers", mode: mode, style: base, entries: speakers)
        try bubbleShot(name: "bubble-controls", mode: mode, style: base, entries: twoLines,
                       controlsVisible: true, recording: true)
        try bubbleShot(name: "bubble-controls-saved", mode: mode, style: base, entries: twoLines,
                       controlsVisible: true, recording: true, savedStatus: "Saved to Transcripts")
        try bubbleShot(name: "bubble-empty", mode: mode, style: base, entries: [])
        try bubbleShot(name: "bubble-saving", mode: mode, style: base, entries: twoLines, recording: true)
        try bubbleShot(name: "bubble-awaiting-translation", mode: mode, style: base,
                       entries: [CaptionHistoryEntry(sentenceID: 1, original: "Wir müssen zuerst klären, wohin das Budget fließt.")],
                       reserveTranslation: true)
    }

    @Test("caption bubble: every style preset", arguments: Snapshot.Mode.allCases)
    func bubblePresets(_ mode: Snapshot.Mode) throws {
        for preset in BubbleStylePreset.allCases {
            try bubbleShot(name: "bubble-preset-\(preset.rawValue)", mode: mode,
                           style: preset.applying(to: CaptionStyle()), entries: translated)
        }
        // The largest text size, to see the line-length cap and the wrap.
        try bubbleShot(name: "bubble-large-text", mode: mode,
                       style: CaptionStyle().withTextSize(44), entries: translated)
        // A full history: older pairs step back, the newest is at full strength.
        try bubbleShot(name: "bubble-history", mode: mode, style: CaptionStyle(),
                       entries: translated + [CaptionHistoryEntry(
                           sentenceID: 3, original: "Dann schauen wir uns die Zahlen für das dritte Quartal an.",
                           translation: "Then let's look at the numbers for the third quarter.")])
    }

    // MARK: 4. Menu-bar menu

    /// The real menu `StatusMenu.rebuild()` builds, drawn row by row.
    ///
    /// AppKit offers no way to draw an open `NSMenu` into a bitmap (menus are
    /// window-server windows), so this reads the real `NSMenu` and re-draws
    /// its items (title, symbol, shortcut, enabled, separators) in a view.
    /// Row metrics and the material are a close imitation, not the system's.
    private struct MenuReplica: View {
        let items: [NSMenuItem]
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    if item.isSeparatorItem {
                        Divider().padding(.vertical, 5).padding(.horizontal, 10)
                    } else if !item.isHidden {
                        HStack(spacing: 6) {
                            Group {
                                if let image = item.image {
                                    Image(nsImage: image).renderingMode(.template)
                                } else {
                                    Color.clear
                                }
                            }
                            .frame(width: 16)
                            Text(verbatim: item.title)
                            Spacer(minLength: 24)
                            if !item.keyEquivalent.isEmpty {
                                Text(verbatim: "⌘" + item.keyEquivalent.uppercased()).foregroundStyle(.secondary)
                            }
                        }
                        .font(.system(size: 13))
                        .foregroundStyle(item.isEnabled ? .primary : .tertiary)
                        .padding(.horizontal, 10)
                        .frame(height: 22)
                    }
                }
            }
            .padding(.vertical, 6)
            .frame(width: 300)
            .background(scheme == .dark ? Color(white: 0.18, opacity: 0.96) : Color(white: 0.96, opacity: 0.96))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.12)))
            .padding(10)
        }
    }

    private static var retained: [AnyObject] = []

    private func menuShot(name: String, mode: Snapshot.Mode, finishSetup: Bool) throws {
        try withIsolatedPreferences { preferences in
            Snapshot.prepare()
            if !finishSetup { Onboarding.complete(in: preferences) }
            let pipeline = CaptionPipeline(screenRecording: .init(probe: { false }, request: {}))
            let status = StatusMenu(captions: pipeline)
            // `install()` is the only way to give `rebuild()` an item to fill;
            // the item is removed again below, after the menu is read.
            status.install()
            // Kept alive for the rest of the run: tearing down the status item
            // and its Sparkle updater mid-run crashes the test host.
            Self.retained.append(status)
            status.rebuild()
            guard let item = Self.statusItem(of: status), let menu = item.menu else {
                Issue.record("StatusMenu built no menu")
                return
            }
            let icon = item.button?.image
            let content = Snapshot.host(MenuReplica(items: menu.items).environment(\.colorScheme, mode == .dark ? .dark : .light),
                                        size: .zero)
            content.frame.size = content.fittingSize
            content.appearance = mode.appearance
            let window = NSWindow(contentRect: content.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = mode.appearance
            window.contentView = content
            let menuRep = Snapshot.bitmap(of: content)
            window.contentView = nil
            window.close()

            let stage = Snapshot.backdrop(size: NSSize(width: 520, height: menuRep.size.height + 100), mode: mode)
            // A menu bar strip with the status item in it.
            Snapshot.draw(into: stage) { r in
                let barHeight: CGFloat = 28
                let bar = CGRect(x: 0, y: r.height - barHeight, width: r.width, height: barHeight)
                (mode == .dark ? NSColor(white: 0.1, alpha: 0.72) : NSColor(white: 0.92, alpha: 0.72)).setFill()
                bar.fill()
                if let icon {
                    let tinted = icon.copy() as! NSImage
                    tinted.isTemplate = true
                    let size = NSSize(width: 18, height: 18)
                    let rect = CGRect(x: r.width - 220, y: r.height - barHeight + 5, width: size.width, height: size.height)
                    NSGraphicsContext.saveGraphicsState()
                    (mode == .dark ? NSColor.white : NSColor.black).setFill()
                    let mask = NSImage(size: size, flipped: false) { rect in
                        tinted.draw(in: rect); return true
                    }
                    mask.draw(in: rect)
                    NSGraphicsContext.restoreGraphicsState()
                }
            }
            Snapshot.composite(menuRep, onto: stage,
                               at: CGPoint(x: stage.size.width - menuRep.size.width - 190, y: stage.size.height - 28 - menuRep.size.height - 4))
            #expect(Snapshot.contentFraction(of: menuRep) > 0.01, "blank menu render")
            try Snapshot.write(stage, name: "\(name)-\(mode.rawValue)")
        }
    }

    /// `StatusMenu.statusItem` is private; read it reflectively rather than
    /// widening the app's API for a test.
    private static func statusItem(of menu: StatusMenu) -> NSStatusItem? {
        Mirror(reflecting: menu).children.first { $0.label == "statusItem" }
            .flatMap { child in
                let inner = Mirror(reflecting: child.value)
                return (inner.displayStyle == .optional ? inner.children.first?.value : child.value) as? NSStatusItem
            }
    }

    @Test("menu-bar menu", arguments: Snapshot.Mode.allCases)
    func statusMenu(_ mode: Snapshot.Mode) throws {
        try menuShot(name: "menu-idle", mode: mode, finishSetup: false)
        try menuShot(name: "menu-idle-setup-done", mode: mode, finishSetup: true)
    }
}
