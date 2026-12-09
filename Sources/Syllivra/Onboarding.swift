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

    private static let completedKey = "onboardingCompletedVersion"
    private static let dismissedKey = "onboardingDismissedVersion"
    static let resumeKey = "onboardingResumeStep"

    /// Also true while a setup that was under way is waiting to resume, for
    /// example after macOS's "Quit & Reopen" for Screen Recording.
    static var needsRun: Bool {
        if TestHooks.forceOnboarding { return true }
        let d = UserDefaults.standard
        return d.integer(forKey: completedKey) < currentVersion
            && (d.integer(forKey: dismissedKey) < currentVersion || d.string(forKey: resumeKey) != nil)
    }

    static func complete(in defaults: UserDefaults = .standard) {
        defaults.set(currentVersion, forKey: completedKey)
        defaults.removeObject(forKey: resumeKey)
    }

    /// Closed without finishing. Distinct from completing: it must not nag on
    /// every launch, but it also should not claim the setup was done.
    static func dismiss() {
        UserDefaults.standard.set(currentVersion, forKey: dismissedKey)
    }

    /// Re-run from Settings.
    static func reset() {
        let d = UserDefaults.standard
        d.removeObject(forKey: completedKey)
        d.removeObject(forKey: dismissedKey)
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

/// Screen Recording is how macOS gates system audio — there is no separate
/// system-audio permission.
enum ScreenRecordingPermission {
    /// Raises the system prompt. Only effective the first time; afterwards macOS
    /// silently ignores it and the user has to go to System Settings.
    static func request() {
        #if SYLLIVRA_TEST_HOOKS
        if let requestOverride { requestOverride(); return }
        #endif
        UserDefaults.standard.set(true, forKey: AppPermission.screenRecording.askedKey)
        CGRequestScreenCaptureAccess()
    }

    /// Ground truth: actually try to enumerate shareable content. The preflight
    /// alone is what makes apps tell users to relaunch when they need not.
    static func probe() async -> Bool {
        #if SYLLIVRA_TEST_HOOKS
        if let probeOverride { return await probeOverride() }
        #endif
        return ((try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false))
            != nil)
    }

    #if SYLLIVRA_TEST_HOOKS
    nonisolated(unsafe) static var probeOverride: (@Sendable () async -> Bool)?
    nonisolated(unsafe) static var requestOverride: (@Sendable () -> Void)?
    #endif

    /// Captions cannot hear the Mac without Screen Recording.
    struct Missing: LocalizedError {
        var errorDescription: String? {
            String(localized: "Syllivra needs permission to hear your Mac. Allow it under Screen & System Audio Recording.")
        }
    }
}
