import AppKit
import SwiftUI

/// First run on one screen.
///
/// One button asks macOS for Screen Recording and starts the speech-model
/// download together, so the download runs while the user is in System
/// Settings. When both are done, captions start and closing the window
/// leaves them running.
@MainActor
@Observable
final class OnboardingModel {
    enum Phase { case intro, working, done }

    var phase: Phase = .intro
    var wantsAutoUpdates: Bool

    let state: AppState
    /// Sparkle reads its own `SUEnableAutomaticChecks` key from here.
    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private let probe: @MainActor () async -> Bool
    @ObservationIgnored private let requestPermission: @MainActor () -> Void
    @ObservationIgnored private let isInstalled: @MainActor () -> Bool
    @ObservationIgnored private let download: @MainActor (ModelAsset) async -> Void
    @ObservationIgnored private let startCaptions: @MainActor () -> Void
    @ObservationIgnored private var downloadTask: Task<Void, Never>?

    init(state: AppState,
         defaults: UserDefaults = .standard,
         probe: @escaping @MainActor () async -> Bool = { await ScreenRecordingPermission.probe() },
         requestPermission: @escaping @MainActor () -> Void = { AppPermission.screenRecording.request() },
         isInstalled: (@MainActor () -> Bool)? = nil,
         download: (@MainActor (ModelAsset) async -> Void)? = nil,
         startCaptions: @escaping @MainActor () -> Void = { CaptionSession.shared.startAfterSetup() }) {
        self.state = state
        self.preferences = Preferences(defaults: defaults)
        self.probe = probe
        self.requestPermission = requestPermission
        self.isInstalled = isInstalled ?? { SpeechModel.isInstalled() }
        self.download = download ?? { await state.download($0) }
        self.startCaptions = startCaptions
        wantsAutoUpdates = preferences.automaticUpdateChecks
        // Any stored step, including the old wizard's, means setup was under
        // way, typically before macOS's "Quit & Reopen".
        if preferences.onboardingResumeStep != nil { phase = .working }
    }

    /// The speech model setup downloads.
    var recognitionAsset: ModelAsset { SpeechModel.asset() }

    /// "Turn On Captions": ask for the permission and fetch the model at once.
    func begin() {
        preferences.automaticUpdateChecks = wantsAutoUpdates
        preferences.onboardingResumeStep = "working"
        phase = .working
        requestPermission()
        resume()
    }

    /// Fetch the model if it is still missing; a no-op while a fetch runs.
    func resume() {
        guard phase == .working, downloadTask == nil, !isInstalled() else { return }
        let asset = recognitionAsset
        downloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.download(asset)
            self.downloadTask = nil
            await self.finishIfReady()
        }
    }

    /// Start captions exactly once, when the model is on disk and macOS
    /// allows the app to hear the Mac.
    func finishIfReady() async {
        guard phase == .working, isInstalled() else { return }
        guard await probe(), phase == .working else { return }
        phase = .done
        Onboarding.complete(in: preferences)
        startCaptions()
    }

    /// Polls while working: macOS posts nothing when the user flips the
    /// switch in System Settings.
    func watch() async {
        resume()
        while !Task.isCancelled, phase == .working {
            await finishIfReady()
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

/// The download row in setup, as text and numbers. Pure, so it is tested.
struct SetupDownloadRow: Equatable {
    /// 0...1, or nil while the size is not known yet.
    let fraction: Double?
    /// "40 %", or nil without a fraction.
    let percent: String?
    /// "254 MB of 634 MB", or the total alone before bytes arrive.
    let detail: String

    init(progress: DownloadProgress?, advertisedBytes: Int64?) {
        let total = progress?.total ?? advertisedBytes
        let fraction = progress?.fraction.map { min(max($0, 0), 1) }
        self.fraction = fraction
        percent = fraction.map { $0.formatted(.percent.precision(.fractionLength(0))) }
        if let done = progress?.completed, let total {
            detail = String(localized: "\(ModelRegistry.format(done)) of \(ModelRegistry.format(total))")
        } else {
            detail = ModelRegistry.format(total ?? 0)
        }
    }
}

struct OnboardingView: View {
    @Bindable var model: OnboardingModel
    let onFinish: () -> Void
    /// Fixes the permission row's state instead of reading macOS. Nil in the
    /// app; set by snapshot renders, which cannot change the real permission.
    var permissionOverride: AppPermission.Status? = nil
    @State private var permissions = PermissionMonitor()
    @Environment(\.kitTheme) private var theme

    static let size = NSSize(width: 640, height: 600)
    /// The centred column: header, card and button.
    static let columnWidth: CGFloat = 440

    private var permissionStatus: AppPermission.Status {
        permissionOverride ?? permissions.status(.screenRecording)
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: KitSpace.xxxl)
            VStack(spacing: KitSpace.xl) {
                header
                KitCard { rows }
                action
            }
            .frame(width: Self.columnWidth)
            Spacer(minLength: KitSpace.xl)
            privacy
                .padding(.bottom, KitSpace.xl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.bgDeep)
        .task { await permissions.watch() }
        .task(id: model.phase == .working) { await model.watch() }
    }

    // MARK: Header

    private var heading: String {
        switch model.phase {
        case .intro: String(localized: "Live captions for your Mac")
        case .working: String(localized: "Setting up captions…")
        case .done: String(localized: "Captions are on")
        }
    }

    private var line: String {
        switch model.phase {
        case .intro: String(localized: "Syllivra writes what your Mac plays as captions on screen.")
        case .working: String(localized: "Captions start on their own once both are ready.")
        case .done: String(localized: "They show in a bubble near the bottom of the screen.")
        }
    }

    private var header: some View {
        VStack(spacing: KitSpace.m) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            VStack(spacing: KitSpace.s) {
                Text(verbatim: heading)
                    .kitType(.headline)
                    .foregroundStyle(theme.textBase)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: line)
                    .kitType(.body)
                    .foregroundStyle(theme.textMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Card

    @ViewBuilder
    private var rows: some View {
        switch model.phase {
        case .intro:
            SettingRow(symbol: "waveform", title: AppPermission.screenRecording.title,
                       description: String(localized: "macOS asks once. Nothing is recorded")) {
                EmptyView()
            }
            SettingRow(symbol: "arrow.down.circle", title: String(localized: "Speech model"),
                       description: String(localized: "One download of \(ModelRegistry.format(model.recognitionAsset.advertisedBytes ?? 0))")) {
                EmptyView()
            }
            ToggleRow(symbol: "arrow.triangle.2.circlepath", title: String(localized: "Check for updates automatically"),
                      description: String(localized: "About once a day. Sends no audio, text or identifiers."),
                      isOn: $model.wantsAutoUpdates)
        case .working:
            SettingRow(symbol: "waveform", title: AppPermission.screenRecording.title,
                       description: AppPermission.screenRecording.purpose) {
                PermissionControl(permission: .screenRecording, status: permissionStatus)
            }
            downloadRow
        case .done:
            SettingRow(symbol: "hand.draw", title: String(localized: "Move the bubble"),
                       description: String(localized: "Drag it anywhere; it remembers the spot")) {
                EmptyView()
            }
            SettingRow(symbol: "menubar.rectangle", title: String(localized: "Stop, hide or translate"),
                       description: String(localized: "From the Syllivra icon in the menu bar")) {
                if let shortcut = HotKeyCenter.shortcut(for: .toggleCaptions) {
                    KitKeyTray(label: shortcut.displayString, keys: shortcut.keycaps)
                }
            }
        }
    }

    @ViewBuilder
    private var downloadRow: some View {
        let asset = model.recognitionAsset
        let status = model.state.assets.first { $0.asset.id == asset.id }
        if model.state.activeDownload == asset.id {
            let row = SetupDownloadRow(progress: model.state.downloadProgress,
                                       advertisedBytes: asset.advertisedBytes)
            SettingRow(symbol: "arrow.down.circle", title: String(localized: "Speech model"),
                       description: row.detail) {
                HStack(spacing: KitSpace.s) {
                    KitProgress(fraction: row.fraction ?? 0, label: String(localized: "Speech model download"),
                                display: [row.percent, row.detail].compactMap { $0 }.joined(separator: ", "))
                        .frame(width: 96)
                    Text(verbatim: row.percent ?? "")
                        .kitType(TypeRole.label.tabularFigures)
                        .foregroundStyle(theme.textBase)
                        .frame(width: 40, alignment: .trailing)
                        .accessibilityHidden(true)
                    KitButton(String(localized: "Cancel"), size: .row) { model.state.cancelDownload() }
                }
            }
        } else if let error = model.state.modelError {
            // The error and the one thing to do about it.
            SettingRow(symbol: "exclamationmark.triangle", title: String(localized: "Speech model"),
                       description: error, descriptionTone: .danger) {
                KitButton(String(localized: "Try again"), size: .row) {
                    model.state.modelError = nil
                    model.resume()
                }
            }
        } else {
            SettingRow(symbol: "arrow.down.circle", title: String(localized: "Speech model"),
                       description: ModelRegistry.format(asset.advertisedBytes ?? 0)) {
                if status?.isInstalled == true {
                    HStack(spacing: KitSpace.xs) {
                        KitIcon("checkmark", color: theme.success.fg, size: 12)
                        Text(verbatim: String(localized: "Downloaded")).kitType(.label).foregroundStyle(theme.textMuted)
                    }
                    .accessibilityElement(children: .combine)
                } else if let status {
                    AssetControl(state: model.state, status: status)
                }
            }
        }
    }

    // MARK: Action

    @ViewBuilder
    private var action: some View {
        switch model.phase {
        case .intro:
            KitButton(String(localized: "Turn on captions"), kind: .primary) { model.begin() }
        case .working:
            // Nothing to press: setup finishes by itself. Keep the height.
            KitButton(String(localized: "Turn on captions"), kind: .primary) {}.hidden()
        case .done:
            KitButton(String(localized: "Done"), kind: .primary) { onFinish() }
        }
    }

    private var privacy: some View {
        HStack(spacing: KitSpace.s) {
            KitIcon("lock", color: theme.iconMuted, size: 12)
            Text(verbatim: String(localized: "Everything runs on this Mac. No audio, video or text leaves it."))
                .kitType(.description)
                .foregroundStyle(theme.textMuted)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Hosts setup in a real window, and puts the app in the Dock while it is
/// up — see `ForegroundActivation` for why an agent app has to.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    static let shared = OnboardingWindowController()
    private var window: NSWindow?

    func show(state: AppState) {
        if let w = window {
            NSApp.activate()
            w.makeKeyAndOrderFront(nil)
            return
        }
        let model = OnboardingModel(state: state)
        let w = SettingsChromeWindow(contentRect: NSRect(origin: .zero, size: OnboardingView.size),
                                     styleMask: [.titled, .closable, .fullSizeContentView],
                                     backing: .buffered, defer: false)
        w.title = String(localized: "Set up Syllivra")
        // The kit draws to the edges; the traffic lights stay.
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.backgroundColor = .kit(\.bgDeep)
        w.center()
        w.isReleasedWhenClosed = false
        w.delegate = self
        let modals = ModalCenter()
        w.onEscape = { modals.handleEscape() }
        w.contentViewController = NSHostingController(
            rootView: ModalHost(center: modals, state: state) {
                OnboardingView(model: model) { [weak self] in self?.window?.close() }
            }
            .ignoresSafeArea())
        window = w
        ForegroundActivation.begin()
        w.makeKeyAndOrderFront(nil)
    }

    /// Only a close the user asked for; quitting (as macOS's "Quit & Reopen"
    /// does) leaves the resume marker so setup picks up after the relaunch.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        Preferences.shared.onboardingResumeStep = nil
        return true
    }

    func windowWillClose(_ notification: Notification) {
        // Closing without finishing is a decision, not a completion. Closing
        // never stops captions that setup started.
        if Onboarding.needsRun { Onboarding.dismiss() }
        ForegroundActivation.end()
        window = nil
    }
}
