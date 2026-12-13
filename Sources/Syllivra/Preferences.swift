import Foundation
import Observation

/// Every setting the app persists, typed, in one place.
///
/// This is the only type that knows preference key names and their default
/// values. Key names and stored formats are those earlier builds wrote, so
/// existing users keep their settings; nothing here migrates anything.
///
/// Not tied to an actor: hot keys and the speech-gap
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

    /// Preferences for work inside one task tree, in place of `standard`.
    /// Task-local and read-only: a caller scopes it with `$scoped.withValue`,
    /// and nothing outside that scope can see or change it. Nil everywhere in
    /// the app itself.
    @TaskLocal static var scoped: Preferences?

    /// The preferences in effect: `standard`, unless the task scoped its own.
    static var shared: Preferences { scoped ?? standard }

    /// Key names, exactly as stored. Changing one loses that setting for
    /// every existing user.
    enum Key {
        // Captions
        static let captionClickThrough = "captionClickThrough"
        static let announceCaptions = "announceCaptions"
        /// Not `captionIdentifySpeakers`: LegacyDefaults version 4 removes
        /// that name (and `speakerLabelsEnabled`) once, from the build that
        /// had no speaker labels.
        static let speakerSeparation = "speakerSeparation"
        /// Read only to carry an explicit "off" over to `recognitionEngine`.
        static let useHexRecognition = "useHexRecognition"
        static let recognitionEngine = "recognitionEngine"
        static let spokenLanguage = "spokenLanguage"
        static let understoodLanguages = "understoodLanguages"
        static let captionRemoveFillers = "captionRemoveFillers"
        static let captionCorrections = "captionCorrections"
        static let captionStyle = "captionStyle"
        /// Read until the first save of `captionPlacements`, then removed.
        static let captionFrame = "captionFrame"
        static let captionUserWidth = "captionUserWidth"
        static let captionPlacements = "captionPlacements"

        // Translation
        static let translateTo = "translateTo"

        // Transcripts
        static let saveTranscript = "saveTranscript"
        static let recordingNoticeShown = "recordingNoticeShown"
        static let transcriptRetentionDays = "transcriptRetentionDays"

        // App state
        static let assetLoadFailures = "assetLoadFailures"
        static let onboardingCompletedVersion = "onboardingCompletedVersion"
        static let onboardingDismissedVersion = "onboardingDismissedVersion"
        static let onboardingResumeStep = "onboardingResumeStep"
        /// Sparkle's own key; Sparkle reads it directly.
        static let automaticUpdateChecks = "SUEnableAutomaticChecks"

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

    /// Label who is speaking in captions and transcripts. Defaults ON; an
    /// explicit "off" wins.
    var speakerSeparation: Bool {
        get { read(\.speakerSeparation) { $0.object(forKey: Key.speakerSeparation) as? Bool ?? true } }
        set { write(\.speakerSeparation) { $0.set(newValue, forKey: Key.speakerSeparation) } }
    }

    /// Which recognizer captions use. Until chosen, an explicit "off" of the
    /// earlier Hex switch reads as the built-in model, anything else as auto.
    var recognitionEngine: RecognitionEngine {
        get {
            read(\.recognitionEngine) { defaults in
                if let raw = defaults.string(forKey: Key.recognitionEngine),
                   let engine = RecognitionEngine(rawValue: raw) { return engine }
                return defaults.object(forKey: Key.useHexRecognition) as? Bool == false ? .builtIn : .auto
            }
        }
        set { write(\.recognitionEngine) { $0.set(newValue.rawValue, forKey: Key.recognitionEngine) } }
    }

    /// Whether Hex may recognize: auto or Hex itself.
    var useHexRecognition: Bool { recognitionEngine != .builtIn }

    /// The language spoken in what the Mac plays, as a base code ("ja"); nil
    /// means the built-in model works it out itself.
    var spokenLanguage: String? {
        get { read(\.spokenLanguage) { $0.string(forKey: Key.spokenLanguage) } }
        set { write(\.spokenLanguage) { $0.set(newValue, forKey: Key.spokenLanguage) } }
    }

    /// Hesitations ("uh", "ähm", "嗯") are left out of captions.
    var captionRemoveFillers: Bool {
        get { read(\.captionRemoveFillers) { $0.object(forKey: Key.captionRemoveFillers) as? Bool ?? true } }
        set { write(\.captionRemoveFillers) { $0.set(newValue, forKey: Key.captionRemoveFillers) } }
    }

    /// "heard → shown" rules, one per line, as the user typed them.
    var captionCorrections: String {
        get { read(\.captionCorrections) { $0.string(forKey: Key.captionCorrections) ?? "" } }
        set { write(\.captionCorrections) { $0.set(newValue, forKey: Key.captionCorrections) } }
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

    /// The caption bubble's place and user-chosen size per display
    /// configuration (`BubblePlacementStore`). JSON; anything that does not
    /// decode reads as no placements.
    var captionPlacements: [String: BubblePlacement] {
        get {
            read(\.captionPlacements) {
                $0.data(forKey: Key.captionPlacements)
                    .flatMap { try? JSONDecoder().decode([String: BubblePlacement].self, from: $0) } ?? [:]
            }
        }
        set {
            write(\.captionPlacements) {
                if newValue.isEmpty { $0.removeObject(forKey: Key.captionPlacements) }
                else if let data = try? JSONEncoder().encode(newValue) { $0.set(data, forKey: Key.captionPlacements) }
            }
        }
    }

    /// Where the caption bubble's window was left, as `NSStringFromRect`, by
    /// versions before `captionPlacements`.
    var captionFrame: NSRect? {
        get { read(\.captionFrame) { $0.string(forKey: Key.captionFrame).map(NSRectFromString) } }
        set {
            write(\.captionFrame) {
                if let newValue { $0.set(NSStringFromRect(newValue), forKey: Key.captionFrame) }
                else { $0.removeObject(forKey: Key.captionFrame) }
            }
        }
    }

    /// A bubble width the user chose by dragging an edge, by versions before
    /// `captionPlacements`; nil when none.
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

    // MARK: - Translation

    /// BCP-47 caption translation target; nil means off (the key is removed).
    var translateTo: String? {
        get { read(\.translateTo) { $0.string(forKey: Key.translateTo) } }
        set { write(\.translateTo) { $0.set(newValue, forKey: Key.translateTo) } }
    }

    /// Base codes of languages the viewer reads (besides the target): lines
    /// in them are left untranslated, so in a conversation between two
    /// languages only the one they don't read is translated.
    var understoodLanguages: [String] {
        get { read(\.understoodLanguages) { $0.stringArray(forKey: Key.understoodLanguages) ?? [] } }
        set { write(\.understoodLanguages) { $0.set(newValue, forKey: Key.understoodLanguages) } }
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

    /// Sparkle checks for updates on its own. Sparkle reads the key itself,
    /// so no updater API is needed.
    var automaticUpdateChecks: Bool {
        get { read(\.automaticUpdateChecks) { $0.bool(forKey: Key.automaticUpdateChecks) } }
        set { write(\.automaticUpdateChecks) { $0.set(newValue, forKey: Key.automaticUpdateChecks) } }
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
