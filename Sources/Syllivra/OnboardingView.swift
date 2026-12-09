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

    static let size = NSSize(width: 480, height: 400)

    private var permissionStatus: AppPermission.Status {
        permissionOverride ?? permissions.status(.screenRecording)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Group {
                switch model.phase {
                case .intro: intro
                case .working: working
                case .done: done
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Divider()
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .task { await permissions.watch() }
        .task(id: model.phase == .working) { await model.watch() }
    }

    private var title: LocalizedStringKey {
        switch model.phase {
        case .intro: "Live subtitles for anything your Mac is playing."
        case .working: "Setting up captions…"
        case .done: "Captions are on."
        }
    }

    private var header: some View {
        VStack(spacing: Tokens.Space.xs) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            Text(title)
                .font(Tokens.Text.title)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 400)
        .padding(.top, Tokens.Space.xl)
        .padding(.bottom, Tokens.Space.xxs)
    }

    // MARK: Intro

    private var intro: some View {
        Form {
            Section {
                Text("Syllivra listens to what your Mac plays and shows it as captions. macOS asks once for Screen & System Audio Recording.")
                    .fixedSize(horizontal: false, vertical: true)
                Text("Everything runs on this Mac. No audio, video or text ever leaves it.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle(isOn: $model.wantsAutoUpdates) {
                    Text("Check for updates automatically")
                    Text("About once a day. Sends no audio, text or identifiers.")
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }

    // MARK: Working

    private var working: some View {
        Form {
            Section {
                PermissionRow(permission: .screenRecording, status: permissionStatus)
                downloadRow
            }
            if let error = model.state.modelError {
                Section {
                    // The error and the one thing to do about it.
                    LabeledContent {
                        Button("Try Again") {
                            model.state.modelError = nil
                            model.resume()
                        }
                    } label: {
                        Label {
                            Text(verbatim: error).fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .task { await model.state.refreshModelsAsync(force: true) }
    }

    @ViewBuilder
    private var downloadRow: some View {
        let asset = model.recognitionAsset
        let status = model.state.assets.first { $0.asset.id == asset.id }
        let downloading = model.state.activeDownload == asset.id
        if downloading {
            let row = SetupDownloadRow(progress: model.state.downloadProgress,
                                       advertisedBytes: asset.advertisedBytes)
            VStack(alignment: .leading, spacing: Tokens.Space.xs) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Speech model")
                    Spacer()
                    if let percent = row.percent {
                        Text(verbatim: percent).monospacedDigit().font(.body.weight(.medium))
                    }
                }
                ProgressView(value: row.fraction)
                    .progressViewStyle(.linear)
                    .accessibilityLabel(Text("Speech model download"))
                    .accessibilityValue(Text(verbatim: [row.percent, row.detail].compactMap { $0 }.joined(separator: ", ")))
                HStack {
                    Text(verbatim: row.detail).monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { model.state.cancelDownload() }
                        .controlSize(.small)
                }
            }
            .padding(.vertical, Tokens.Space.xxs)
        } else {
            LabeledContent {
                if status?.isInstalled == true {
                    Label("Downloaded", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                } else if model.state.modelError != nil {
                    // The error below carries the one action.
                    Text("Not downloaded").foregroundStyle(.secondary)
                } else if let status {
                    AssetControl(state: model.state, status: status, prominent: true)
                } else {
                    ProgressView().controlSize(.small)
                }
            } label: {
                Text("Speech model")
                Text(verbatim: ModelRegistry.format(asset.advertisedBytes ?? 0))
            }
        }
    }

    // MARK: Done

    private var done: some View {
        Form {
            Section {
                Label {
                    Text("Captions appear in a bubble near the bottom of the screen. Drag it anywhere.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "captions.bubble")
                }
                Label {
                    if let shortcut = HotKeyCenter.shortcut(for: .toggleCaptions)?.displayString {
                        Text("Stop, hide or translate them from the Syllivra icon in the menu bar, or press \(shortcut).")
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Stop, hide or translate them from the Syllivra icon in the menu bar.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } icon: {
                    Image(systemName: "menubar.arrow.up.rectangle")
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            if model.phase == .intro {
                Text("Downloads a \(ModelRegistry.format(model.recognitionAsset.advertisedBytes ?? 0)) speech model once.")
                    .font(Tokens.Text.secondary)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            switch model.phase {
            case .intro:
                Button("Turn On Captions") { model.begin() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .working:
                // Nothing to press: setup finishes by itself once both rows
                // are done. Keep the footer's height.
                Button("Turn On Captions") {}
                    .buttonStyle(.borderedProminent)
                    .hidden()
            case .done:
                Button("Done") { onFinish() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, Tokens.Space.l)
        .padding(.vertical, Tokens.Space.m)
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
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: OnboardingView.size),
                         styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = String(localized: "Set up Syllivra")
        // Give the native titlebar and window controls a solid system surface.
        w.makeOpaqueSettingsSurface()
        w.center()
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentViewController = NSHostingController(
            rootView: OnboardingView(model: model) { [weak self] in self?.window?.close() })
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
