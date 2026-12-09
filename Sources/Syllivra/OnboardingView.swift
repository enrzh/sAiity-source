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
    @ObservationIgnored private let defaults: UserDefaults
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
        self.defaults = defaults
        self.preferences = Preferences(defaults: defaults)
        self.probe = probe
        self.requestPermission = requestPermission
        self.isInstalled = isInstalled ?? { !ASREngine.nemotron.needsDownload }
        self.download = download ?? { await state.download($0) }
        self.startCaptions = startCaptions
        wantsAutoUpdates = defaults.bool(forKey: "SUEnableAutomaticChecks")
        // Any stored step, including the old wizard's, means setup was under
        // way, typically before macOS's "Quit & Reopen".
        if preferences.onboardingResumeStep != nil { phase = .working }
    }

    /// The speech-model tier this Mac would run.
    var recognitionAsset: ModelAsset {
        let all = ASREngine.nemotron.assetDescriptors
        return all.first { $0.id == ASREngine.nemotron.activeAssetID } ?? all[0]
    }

    /// "Turn On Captions": ask for the permission and fetch the model at once.
    func begin() {
        // Sparkle reads this defaults key itself; no updater API needed.
        defaults.set(wantsAutoUpdates, forKey: "SUEnableAutomaticChecks")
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

struct OnboardingView: View {
    @Bindable var model: OnboardingModel
    let onFinish: () -> Void
    @State private var permissions = PermissionMonitor()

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
        .frame(width: 560, height: 480)
        .task { await permissions.watch() }
        .task(id: model.phase == .working) { await model.watch() }
    }

    private var header: some View {
        VStack(spacing: 6) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            Text(model.phase == .done ? "Captions are on." : "Live subtitles for anything your Mac is playing.")
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: 460)
        .padding(.top, 24)
        .padding(.bottom, 4)
    }

    private var intro: some View {
        Form {
            Section {
                Text("Everything runs on this Mac. No audio ever leaves it.")
                Text("macOS asks for Screen & System Audio Recording. Syllivra records no video and takes no screenshots.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle(isOn: $model.wantsAutoUpdates) {
                    Text("Check for updates automatically")
                    Text("About once a day. Sends no audio, text or identifiers.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var working: some View {
        Form {
            Section {
                PermissionRow(permission: .screenRecording,
                              status: permissions.status(.screenRecording))
                let asset = model.recognitionAsset
                let status = model.state.assets.first { $0.asset.id == asset.id }
                LabeledContent {
                    if status?.isInstalled == true {
                        Text("Downloaded").foregroundStyle(.secondary)
                    } else if let status {
                        AssetControl(state: model.state, status: status, prominent: true)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                } label: {
                    Text("Speech model")
                    Text(verbatim: ModelRegistry.format(asset.advertisedBytes ?? 0))
                }
                if let e = model.state.modelError {
                    Text(verbatim: e).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .task { await model.state.refreshModelsAsync(force: true) }
    }

    private var done: some View {
        Form {
            Section {
                if let shortcut = HotKeyCenter.shortcut(for: .toggleCaptions)?.displayString {
                    Text("Start captions from the Syllivra icon in the menu bar, or press \(shortcut).")
                } else {
                    Text("Start captions from the Syllivra icon in the menu bar.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var footer: some View {
        HStack {
            if model.phase == .intro {
                Text("Downloads a \(ModelRegistry.format(model.recognitionAsset.advertisedBytes ?? 0)) speech model once.")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            switch model.phase {
            case .intro:
                Button("Turn On Captions") { model.begin() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .working:
                EmptyView()
            case .done:
                Button("Done") { onFinish() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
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
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 480),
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
