import Foundation
import Observation

/// Every setting the app persists, typed, in one place.
///
/// This is the only type that knows preference key names and their default
/// values. Key names and stored formats are those earlier builds wrote, so
/// existing users keep their settings; nothing here migrates anything.
///
/// Not tied to an actor: hot keys, the caption vocabulary and the speech-gap
/// detector read their settings off the main thread. The only stored state is
/// the `UserDefaults` itself (thread-safe) and the decoded-style cache, which
/// has its own lock. Every accessor reports reads and writes to Observation,
/// so a SwiftUI binding that reads through it invalidates on change.
///
/// Sparkle's `SU…` keys, AppKit autosave keys and `LegacyDefaults` are
/// deliberately not here.
@Observable
final class Preferences: @unchecked Sendable {
    @ObservationIgnored let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The app's own preferences, in `UserDefaults.standard`.
    static let standard = Preferences()

    #if SYLLIVRA_TEST_HOOKS
    /// Lets a test run against a private suite without touching the user's
    /// real domain. Task-local, so parallel tests cannot see each other's.
    @TaskLocal static var overrideForTests: Preferences?
    #endif

    /// The preferences in effect: `standard`, unless a test installed its own.
    static var shared: Preferences {
        #if SYLLIVRA_TEST_HOOKS
        if let overrideForTests { return overrideForTests }
        #endif
        return standard
    }

    /// Key names, exactly as stored. Changing one loses that setting for
    /// every existing user.
    enum Key {
        // Captions
        static let captionClickThrough = "captionClickThrough"
        static let announceCaptions = "announceCaptions"
        static let captionIdentifySpeakers = "captionIdentifySpeakers"
        static let captionStyle = "captionStyle"
        static let captionFrame = "captionFrame"
        static let captionUserWidth = "captionUserWidth"
        // The caption vocabulary predates the removal of dictation; it keeps
        // the dictation-era names so existing lists survive.
        static let vocabulary = "dictationVocabulary"
        static let vocabularyCorrections = "dictationCorrections"

        // Translation
        static let translateTo = "translateTo"
        static let recentTranslateTargets = "recentTranslateTargets"
        static let translationTiming = "translationTiming"

        // Capture
        static let includeMicrophone = "includeMicrophone"
        static let captureAppBundleID = "captureAppBundleID"
        static let speechGapEnabled = "speechGapEnabled"
        static let speechGapHoldMs = "speechGapHoldMs"

        // Transcripts
        static let saveTranscript = "saveTranscript"
        static let recordingNoticeShown = "recordingNoticeShown"
        static let transcriptRetentionDays = "transcriptRetentionDays"

        // App state
        static let assetLoadFailures = "assetLoadFailures"
        static let onboardingCompletedVersion = "onboardingCompletedVersion"
        static let onboardingDismissedVersion = "onboardingDismissedVersion"
        static let onboardingResumeStep = "onboardingResumeStep"
        static let suppressMoveToApplications = "suppressMoveToApplications"
        static let settingsSidebarVisible = "syllivra.settings.sidebarVisible"
        /// Sparkle's own key; Sparkle reads it directly.
        static let automaticUpdateChecks = "SUEnableAutomaticChecks"
        /// Replaced by `captionIdentifySpeakers`; only ever removed.
        static let speakerLabelsEnabled = "speakerLabelsEnabled"

        static func shortcut(_ action: HotKeyCenter.Action) -> String { "shortcut.\(action.rawValue)" }
        static func permissionAsked(_ permission: AppPermission) -> String {
            "permissionAsked.\(permission.rawValue)"
        }
    }

    // MARK: - Captions

    /// Clicks on the caption text pass through to what is underneath.
    ///
    /// Defaults ON: the bubble sits about 90 pt above the bottom of the
    /// screen, which is exactly where a video player puts its scrubber, and
    /// defaulting to off meant the subtitles quietly swallowed every click
    /// there. An explicit "off" still wins.
    var captionClickThrough: Bool {
        get {
            read(\.captionClickThrough) {
                $0.object(forKey: Key.captionClickThrough) == nil ? true : $0.bool(forKey: Key.captionClickThrough)
            }
        }
        set { write(\.captionClickThrough) { $0.set(newValue, forKey: Key.captionClickThrough) } }
    }

    /// Speak each finished sentence through VoiceOver.
    var announceCaptions: Bool {
        get { read(\.announceCaptions) { $0.bool(forKey: Key.announceCaptions) } }
        set { write(\.announceCaptions) { $0.set(newValue, forKey: Key.announceCaptions) } }
    }

    /// Label caption lines by speaker.
    var captionIdentifySpeakers: Bool {
        get { read(\.captionIdentifySpeakers) { $0.bool(forKey: Key.captionIdentifySpeakers) } }
        set { write(\.captionIdentifySpeakers) { $0.set(newValue, forKey: Key.captionIdentifySpeakers) } }
    }

    /// The caption bubble's look. JSON-encoded `CaptionStyle`; anything that
    /// does not decode reads as the default style.
    ///
    /// The decoded value is cached, so the caption render path does not pay a
    /// UserDefaults round trip through `cfprefsd` plus a full `JSONDecoder`
    /// decode several times a second. Every writer goes through the setter,
    /// which drops the cache and tells the live bubble.
    var captionStyle: CaptionStyle {
        get {
            access(keyPath: \.captionStyle)
            styleLock.lock()
            defer { styleLock.unlock() }
            if let cachedStyle { return cachedStyle }
            guard let d = defaults.data(forKey: Key.captionStyle),
                  let s = try? JSONDecoder().decode(CaptionStyle.self, from: d) else {
                return CaptionStyle()
            }
            cachedStyle = s
            return s
        }
        set {
            withMutation(keyPath: \.captionStyle) {
                styleLock.withLock {
                    cachedStyle = nil
                    if let d = try? JSONEncoder().encode(newValue) {
                        defaults.set(d, forKey: Key.captionStyle)
                    }
                }
            }
            NotificationCenter.default.post(name: .syllivraCaptionStyleChanged, object: nil)
        }
    }
    @ObservationIgnored private let styleLock = NSLock()
    @ObservationIgnored private var cachedStyle: CaptionStyle?

    /// Where the caption bubble was last left, as `NSStringFromRect`.
    var captionFrame: NSRect? {
        get { read(\.captionFrame) { $0.string(forKey: Key.captionFrame).map(NSRectFromString) } }
        set {
            write(\.captionFrame) {
                if let newValue { $0.set(NSStringFromRect(newValue), forKey: Key.captionFrame) }
                else { $0.removeObject(forKey: Key.captionFrame) }
            }
        }
    }

    /// A bubble width the user chose by dragging an edge; nil when none.
    var captionUserWidth: Double? {
        get {
            read(\.captionUserWidth) {
                $0.object(forKey: Key.captionUserWidth) == nil ? nil : $0.double(forKey: Key.captionUserWidth)
            }
        }
        set {
            write(\.captionUserWidth) {
                if let newValue { $0.set(newValue, forKey: Key.captionUserWidth) }
                else { $0.removeObject(forKey: Key.captionUserWidth) }
            }
        }
    }

    /// Names and terms whose spelling captions protect. nil when never set.
    var vocabulary: [String]? {
        get { read(\.vocabulary) { $0.array(forKey: Key.vocabulary) as? [String] } }
        set { write(\.vocabulary) { $0.set(newValue, forKey: Key.vocabulary) } }
    }

    /// "Heard → replacement" pairs, JSON-encoded. Undecodable data reads empty.
    var vocabularyCorrections: [CaptionVocabulary.Correction] {
        get {
            read(\.vocabularyCorrections) {
                $0.data(forKey: Key.vocabularyCorrections)
                    .flatMap { try? JSONDecoder().decode([CaptionVocabulary.Correction].self, from: $0) } ?? []
            }
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            write(\.vocabularyCorrections) { $0.set(data, forKey: Key.vocabularyCorrections) }
        }
    }

    // MARK: - Translation

    /// BCP-47 caption translation target; nil means off (the key is removed).
    var translateTo: String? {
        get { read(\.translateTo) { $0.string(forKey: Key.translateTo) } }
        set { write(\.translateTo) { $0.set(newValue, forKey: Key.translateTo) } }
    }

    /// Whole sentences or live. Stored by raw value; an unrecognised value
    /// reads as the default.
    var translationTiming: TranslationTiming {
        get {
            read(\.translationTiming) {
                $0.string(forKey: Key.translationTiming).flatMap(TranslationTiming.init(rawValue:)) ?? .sentence
            }
        }
        set { write(\.translationTiming) { $0.set(newValue.rawValue, forKey: Key.translationTiming) } }
    }

    /// Recently used translation targets, newest first. Written by earlier
    /// builds; read to seed the target pickers.
    var recentTranslateTargets: [String] {
        read(\.recentTranslateTargets) { $0.stringArray(forKey: Key.recentTranslateTargets) ?? [] }
    }

    // MARK: - Capture

    /// Mix the microphone into recognition. Off by default.
    var includeMicrophone: Bool {
        get { read(\.includeMicrophone) { $0.bool(forKey: Key.includeMicrophone) } }
        set { write(\.includeMicrophone) { $0.set(newValue, forKey: Key.includeMicrophone) } }
    }

    /// Bundle id of the single app to capture, or nil for the whole mix.
    var captureAppBundleID: String? {
        get { read(\.captureAppBundleID) { $0.string(forKey: Key.captureAppBundleID) } }
        set { write(\.captureAppBundleID) { $0.set(newValue, forKey: Key.captureAppBundleID) } }
    }

    /// Whether a pause in speech ends a sentence.
    var speechGapEnabled: Bool {
        get { read(\.speechGapEnabled) { $0.object(forKey: Key.speechGapEnabled) as? Bool ?? true } }
        set { write(\.speechGapEnabled) { $0.set(newValue, forKey: Key.speechGapEnabled) } }
    }

    /// Milliseconds of quiet that end a sentence.
    var speechGapHoldMs: Int {
        get {
            read(\.speechGapHoldMs) {
                $0.object(forKey: Key.speechGapHoldMs) as? Int ?? SpeechGap.defaultHoldMs
            }
        }
        set { write(\.speechGapHoldMs) { $0.set(newValue, forKey: Key.speechGapHoldMs) } }
    }

    // MARK: - Transcripts

    /// Write each caption session to disk. Off by default.
    var saveTranscript: Bool {
        get { read(\.saveTranscript) { $0.bool(forKey: Key.saveTranscript) } }
        set { write(\.saveTranscript) { $0.set(newValue, forKey: Key.saveTranscript) } }
    }

    /// The one-time "transcripts are saved to this Mac" notice was shown.
    var recordingNoticeShown: Bool {
        get { read(\.recordingNoticeShown) { $0.bool(forKey: Key.recordingNoticeShown) } }
        set { write(\.recordingNoticeShown) { $0.set(newValue, forKey: Key.recordingNoticeShown) } }
    }

    /// Days to keep transcripts; 0 keeps everything.
    var transcriptRetentionDays: Int {
        get { read(\.transcriptRetentionDays) { $0.integer(forKey: Key.transcriptRetentionDays) } }
        set { write(\.transcriptRetentionDays) { $0.set(newValue, forKey: Key.transcriptRetentionDays) } }
    }

    // MARK: - App state

    /// The stored shortcut for an action: `.none` when the user never set one
    /// (the action's default applies), `.some(nil)` when they cleared it.
    /// Stored as JSON; an empty value is the explicit "none".
    func shortcut(for action: HotKeyCenter.Action) -> Shortcut?? {
        guard let data = defaults.data(forKey: Key.shortcut(action)) else { return .none }
        if data.isEmpty { return .some(nil) }
        return .some(try? JSONDecoder().decode(Shortcut.self, from: data))
    }

    func setShortcut(_ shortcut: Shortcut?, for action: HotKeyCenter.Action) {
        if let shortcut, let data = try? JSONEncoder().encode(shortcut) {
            defaults.set(data, forKey: Key.shortcut(action))
        } else {
            defaults.set(Data(), forKey: Key.shortcut(action))   // explicit "none"
        }
    }

    /// Assets whose files are present but refused to load, by id → reason.
    var assetLoadFailures: [String: String] {
        get { read(\.assetLoadFailures) { $0.dictionary(forKey: Key.assetLoadFailures) as? [String: String] ?? [:] } }
        set { write(\.assetLoadFailures) { $0.set(newValue, forKey: Key.assetLoadFailures) } }
    }

    /// Setup version last completed; nil when never.
    var onboardingCompletedVersion: Int? {
        get { read(\.onboardingCompletedVersion) { $0.object(forKey: Key.onboardingCompletedVersion) == nil ? nil : $0.integer(forKey: Key.onboardingCompletedVersion) } }
        set { write(\.onboardingCompletedVersion) { $0.set(newValue, forKey: Key.onboardingCompletedVersion) } }
    }

    /// Setup version last closed without finishing; nil when never.
    var onboardingDismissedVersion: Int? {
        get { read(\.onboardingDismissedVersion) { $0.object(forKey: Key.onboardingDismissedVersion) == nil ? nil : $0.integer(forKey: Key.onboardingDismissedVersion) } }
        set { write(\.onboardingDismissedVersion) { $0.set(newValue, forKey: Key.onboardingDismissedVersion) } }
    }

    /// Set while setup is under way, so it resumes after "Quit & Reopen".
    var onboardingResumeStep: String? {
        get { read(\.onboardingResumeStep) { $0.string(forKey: Key.onboardingResumeStep) } }
        set { write(\.onboardingResumeStep) { $0.set(newValue, forKey: Key.onboardingResumeStep) } }
    }

    /// Whether the app has asked macOS for a permission before.
    func permissionAsked(_ permission: AppPermission) -> Bool {
        defaults.bool(forKey: Key.permissionAsked(permission))
    }

    func setPermissionAsked(_ permission: AppPermission) {
        defaults.set(true, forKey: Key.permissionAsked(permission))
    }

    /// "Do not ask again" on the move-to-Applications offer.
    var suppressMoveToApplications: Bool {
        get { read(\.suppressMoveToApplications) { $0.bool(forKey: Key.suppressMoveToApplications) } }
        set { write(\.suppressMoveToApplications) { $0.set(newValue, forKey: Key.suppressMoveToApplications) } }
    }

    /// Sparkle checks for updates on its own. Sparkle reads the key itself,
    /// so no updater API is needed.
    var automaticUpdateChecks: Bool {
        get { read(\.automaticUpdateChecks) { $0.bool(forKey: Key.automaticUpdateChecks) } }
        set { write(\.automaticUpdateChecks) { $0.set(newValue, forKey: Key.automaticUpdateChecks) } }
    }

    /// The settings window's sidebar is shown. Defaults on.
    var settingsSidebarVisible: Bool {
        get { read(\.settingsSidebarVisible) { $0.object(forKey: Key.settingsSidebarVisible) as? Bool ?? true } }
        set { write(\.settingsSidebarVisible) { $0.set(newValue, forKey: Key.settingsSidebarVisible) } }
    }

    /// Drops the retired speaker-labels switch so it cannot look like an
    /// active hidden mode.
    func removeRetiredSpeakerLabelsPreference() {
        defaults.removeObject(forKey: Key.speakerLabelsEnabled)
    }

    // MARK: - Helpers

    private func read<T>(_ keyPath: KeyPath<Preferences, T>, _ body: (UserDefaults) -> T) -> T {
        access(keyPath: keyPath)
        return body(defaults)
    }

    private func write<T>(_ keyPath: KeyPath<Preferences, T>, _ body: (UserDefaults) -> Void) {
        withMutation(keyPath: keyPath) { body(defaults) }
    }
}
