import AVFoundation
import AppKit
import CoreGraphics

/// The macOS permissions Syllivra can need, described once.
///
/// Setup, General settings and Captions each used to carry their own copy of
/// these checks, with different wording and different buttons.
enum AppPermission: String, CaseIterable, Identifiable, Sendable {
    case microphone, screenRecording

    var id: String { rawValue }

    /// The name System Settings uses, so the user can find the same row there.
    var title: String {
        switch self {
        case .microphone: String(localized: "Microphone")
        case .screenRecording: String(localized: "Screen & System Audio Recording")
        }
    }

    /// What Syllivra does with it, in one short sentence.
    var purpose: String {
        switch self {
        case .microphone: String(localized: "Adds your voice to the captions when Include my microphone is on.")
        case .screenRecording: String(localized: "Hears what your Mac plays, for captions. Nothing is recorded.")
        }
    }

    /// Captions cannot run without these. The microphone is optional: it is
    /// only opened when "Include my microphone" is on.
    static let requiredForCaptions: [AppPermission] = [.screenRecording]

    enum Status: Equatable, Sendable {
        case granted
        /// macOS has not asked yet, so asking shows its prompt.
        case notAsked
        /// Turned off, or macOS will not prompt again: only System Settings
        /// can change it.
        case off
    }

    var status: Status {
        switch self {
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: .granted
            case .notDetermined: .notAsked
            default: .off
            }
        case .screenRecording:
            Self.screenRecordingStatus(granted: CGPreflightScreenCaptureAccess(),
                                       asked: wasAsked())
        }
    }

    /// macOS cannot say whether it has prompted for Screen Recording, so the
    /// app remembers its own request. Not asked yet means "Allow…" can still
    /// show the system prompt.
    static func screenRecordingStatus(granted: Bool, asked: Bool) -> Status {
        granted ? .granted : (asked ? .off : .notAsked)
    }

    func wasAsked(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: askedKey)
    }

    var askedKey: String { "permissionAsked.\(rawValue)" }

    /// Asks macOS, and from the second time on also opens the right list in
    /// System Settings.
    ///
    /// The request runs every time, not just the first: it is what puts *this*
    /// build into the System Settings list. A list entry left behind by an
    /// earlier copy of the app looks switched on but belongs to that copy's
    /// signature, and only a fresh request replaces it. macOS shows its own
    /// prompt at most once and then stays silent, which is why later requests
    /// also open System Settings instead of appearing to do nothing.
    @MainActor
    func request(defaults: UserDefaults = .standard) {
        if self == .microphone {
            if status == .notAsked {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
            } else {
                openSettings()
            }
            return
        }
        let askedBefore = wasAsked(defaults: defaults)
        defaults.set(true, forKey: askedKey)
        let granted: Bool
        switch self {
        case .screenRecording:
            granted = CGRequestScreenCaptureAccess()
        case .microphone:
            granted = true
        }
        if askedBefore, !granted { openSettings() }
    }

    var settingsURL: URL? {
        let pane = switch self {
        case .microphone: "Privacy_Microphone"
        case .screenRecording: "Privacy_ScreenCapture"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }

    @MainActor
    func openSettings() {
        if let settingsURL { NSWorkspace.shared.open(settingsURL) }
    }
}
