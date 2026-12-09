import AppKit
import CoreGraphics
import ScreenCaptureKit

/// First-run state.
///
/// A versioned Int rather than a Bool, so a later release can re-run the setup
/// for a step that did not exist before without wiping what the user already
/// chose.
enum Onboarding {
    static let currentVersion = 1

    /// Also true while a setup that was under way is waiting to resume, for
    /// example after macOS's "Quit & Reopen" for Screen Recording.
    static var needsRun: Bool {
        let p = Preferences.shared
        return (p.onboardingCompletedVersion ?? 0) < currentVersion
            && ((p.onboardingDismissedVersion ?? 0) < currentVersion || p.onboardingResumeStep != nil)
    }

    static func complete(in preferences: Preferences = .shared) {
        preferences.onboardingCompletedVersion = currentVersion
        preferences.onboardingResumeStep = nil
    }

    /// Closed without finishing. Distinct from completing: it must not nag on
    /// every launch, but it also should not claim the setup was done.
    static func dismiss() {
        Preferences.shared.onboardingDismissedVersion = currentVersion
    }

    /// Re-run from Settings.
    static func reset() {
        let p = Preferences.shared
        p.onboardingCompletedVersion = nil
        p.onboardingDismissedVersion = nil
    }
}

/// Puts the app in the Dock for as long as a real window is open.
///
/// Syllivra is an `LSUIElement` agent, which means no menu bar of its own: no ⌘Q,
/// no ⌘W, no ⌘-Tab, and a window that slips behind another cannot be brought
/// back. That is survivable for a settings window the user just opened; it is
/// not survivable for setup, which sends the user to System Settings and back.
@MainActor
enum ForegroundActivation {
    private static var count = 0

    static func begin() {
        count += 1
        if count == 1 { NSApp.setActivationPolicy(.regular) }
        NSApp.activate()
    }

    static func end() {
        count = max(0, count - 1)
        if count == 0 { NSApp.setActivationPolicy(.accessory) }
    }
}

/// The Screen Recording check a caption start makes, as a value so a session
/// can be constructed against a stand-in. `system` is the real permission.
struct ScreenRecordingAccess: Sendable {
    /// True when shareable content can actually be enumerated.
    var probe: @Sendable () async -> Bool
    /// Raise the system prompt (first time only; macOS ignores it afterwards).
    var request: @Sendable () -> Void

    static let system = ScreenRecordingAccess(probe: { await ScreenRecordingPermission.probe() },
                                              request: { ScreenRecordingPermission.request() })
}

/// Screen Recording is how macOS gates system audio — there is no separate
/// system-audio permission.
enum ScreenRecordingPermission {
    /// Raises the system prompt. Only effective the first time; afterwards macOS
    /// silently ignores it and the user has to go to System Settings.
    static func request() {
        Preferences.shared.setPermissionAsked(.screenRecording)
        CGRequestScreenCaptureAccess()
    }

    /// Ground truth: actually try to enumerate shareable content. The preflight
    /// alone is what makes apps tell users to relaunch when they need not.
    static func probe() async -> Bool {
        return ((try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false))
            != nil)
    }

    /// Captions cannot hear the Mac without Screen Recording.
    struct Missing: LocalizedError {
        var errorDescription: String? {
            String(localized: "Syllivra needs permission to hear your Mac. Allow it under Screen & System Audio Recording.")
        }
    }
}
