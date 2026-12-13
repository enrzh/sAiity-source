import AppKit
import SwiftUI

/// Live captions for what the Mac plays: start them, what they need, and
/// how the caption bubble looks and behaves.
struct CaptionsPane: View {
    @Bindable var state: AppState
    @State private var permissions = PermissionMonitor()
    @Environment(\.kitTheme) private var theme
    @Environment(\.modalCenter) private var modals

    private var stored: Bindable<Preferences> { Bindable(state.preferences) }
    private var systemKeepsBackground: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    var body: some View {
        SettingsPage(String(localized: "Captions")) {
            CaptionsStatusAction(state: state)
        } content: {
            session
            bubble
            behaviour
        }
        .task { await permissions.watch() }
        .task { await state.refreshModelsAsync() }
    }

    // MARK: Session

    private var statusLine: String {
        if CaptionSession.shared.isStopping { return String(localized: "Stopping…") }
        return state.isCaptioning
            ? String(localized: "Captions are running")
            : String(localized: "Shows what your Mac plays as text, on this Mac only")
    }

    private var session: some View {
        KitSection(String(localized: "Session")) {
            SettingRow(symbol: "captions.bubble", title: String(localized: "Live captions"), description: statusLine) {
                StatusDot(color: state.isCaptioning ? theme.success.fg : theme.iconFaint,
                          pulsing: state.isCaptioning)
            }
            if CaptionSession.shared.translationBacklogged {
                KitNote(String(localized: "Translation is falling behind, so some lines stay untranslated"),
                        tone: .warning)
            }
            ForEach(permissions.missingForCaptions()) { permission in
                PermissionRow(permission: permission, status: permissions.status(permission))
            }
            // Both are read when a session starts: a change applies to the next one.
            if HexLocalAPI.isAppInstalled() {
                SettingRow(symbol: "waveform", title: String(localized: "Speech recognition"),
                           description: Self.engineDescription(state.preferences.recognitionEngine)) {
                    KitSelect(label: String(localized: "Speech recognition"), options: engineOptions,
                              selection: stored.recognitionEngine)
                }
            }
            SettingRow(symbol: "globe", title: String(localized: "Spoken language"),
                       description: Self.languageDescription(state.preferences.spokenLanguage,
                                                             engine: state.preferences.recognitionEngine),
                       descriptionTone: Self.languageWarns(state.preferences.spokenLanguage) ? .warning : .neutral) {
                KitSelect(label: String(localized: "Spoken language"), options: languageOptions,
                          selection: spokenLanguage)
            }
            RequiredModelRow(state: state, asset: SpeechModel.asset())
            ToggleRow(symbol: "text.badge.minus", title: String(localized: "Leave out filler words"),
                      description: String(localized: "Hides hesitations like “uh”, “ähm” or “嗯” in captions, translations and transcripts"),
                      isOn: stored.captionRemoveFillers)
            LinkRow(symbol: "character.cursor.ibeam", title: String(localized: "Corrections"),
                    value: correctionsSummary) {
                modals?.present(.corrections(CorrectionsDraft(text: state.preferences.captionCorrections)))
            }
            // Read when a session starts, so a change applies to the next one.
            ToggleRow(symbol: "person.2", title: String(localized: "Identify speakers"),
                      description: String(localized: "Labels who is talking, from the next session on"),
                      isOn: stored.speakerSeparation)
            if state.preferences.speakerSeparation {
                RequiredModelRow(state: state, asset: CaptionSpeakerTracker.asset)
            }
        }
    }

    private var engineOptions: [KitOption<RecognitionEngine>] {
        [KitOption(.auto, String(localized: "Automatic")),
         KitOption(.builtIn, String(localized: "Built-in model")),
         KitOption(.hex, String(localized: "Hex"))]
    }

    static func engineDescription(_ engine: RecognitionEngine) -> String {
        switch engine {
        case .auto:
            String(localized: "Hex when it runs a model that writes while you talk, otherwise the built-in model")
        case .builtIn:
            String(localized: "NVIDIA Nemotron on this Mac, 27 languages, writes while you talk")
        case .hex:
            String(localized: "Whatever model Hex has loaded. Models that write after a pause show captions later, and speaker labels are less exact")
        }
    }

    /// Languages offered: the built-in model's, plus those only Hex models cover.
    static let spokenLanguages: [String] = Array(Set(BuiltInLanguages.codes
        + ["el", "he", "th", "id", "ms", "fa", "fil", "yue", "lv", "lt", "sl", "mt", "mk", "no"]))

    private var languageOptions: [KitOption<String>] {
        [KitOption("", String(localized: "Detect automatically"))]
            + Self.spokenLanguages
                .map { (code: $0, name: AppLanguage(code: $0).displayName) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                .map { KitOption($0.code, $0.name) }
    }

    private var spokenLanguage: Binding<String> {
        Binding(get: { state.preferences.spokenLanguage ?? "" },
                set: { state.preferences.spokenLanguage = $0.isEmpty ? nil : $0 })
    }

    static func languageWarns(_ language: String?) -> Bool {
        language.map { !BuiltInLanguages.covers($0) } ?? false
    }

    static func languageDescription(_ language: String?, engine: RecognitionEngine) -> String {
        guard let language else {
            return String(localized: "Only for talks in one language: then captions can't slip into another one")
        }
        let name = AppLanguage(code: language).displayName
        let suggested = HexModel.suggestions(for: language).map(\.name)
        if !BuiltInLanguages.covers(language) {
            let model = suggested.first ?? "Whisper large-v3-turbo"
            return String(localized: "The built-in model doesn't know \(name). In Hex, choose \(model) and set Speech recognition to Hex")
        }
        if engine == .builtIn {
            return String(localized: "The built-in model writes only \(name). Speech in other languages gets lost, so leave it on automatic for mixed conversations")
        }
        return String(localized: "The built-in model writes only \(name); other languages get lost. Hex uses the language set in Hex; for \(name) choose \(suggested.joined(separator: " or "))")
    }

    private var correctionsSummary: String {
        let count = CaptionCleanup.parse(state.preferences.captionCorrections).count
        return count == 0 ? String(localized: "None") : String(localized: "\(count) active")
    }

    // MARK: Bubble

    private var showsBubble: Binding<Bool> {
        Binding(get: { !state.style.hidden },
                set: { visible in
                    var updated = state.style
                    updated.hidden = !visible
                    state.style = updated
                })
    }

    private var bubble: some View {
        KitSection(String(localized: "Caption bubble")) {
            // The bubble worker's preview, framed as a card's first row.
            BubblePreview(model: BubblePreviewModel(
                style: state.style,
                translating: state.translateTo != nil,
                reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
                increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast))
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: KitRadius.lg, topTrailingRadius: KitRadius.lg,
                                                  style: .continuous))
            ToggleRow(symbol: "eye", title: String(localized: "Show captions on screen"),
                      description: String(localized: "Off keeps recognition and transcripts running"),
                      isOn: showsBubble)
            if showsBubble.wrappedValue {
                BubbleAppearanceRow(state: state)
                BubbleTextSizeRow(state: state)
                BubbleBackgroundRow(state: state, systemKeepsBackground: systemKeepsBackground)
                BubbleBlurRow(state: state, systemKeepsBackground: systemKeepsBackground)
                BubbleTranslationToneRow(state: state)
            }
        }
    }

    // MARK: Behaviour

    private var behaviour: some View {
        KitSection(String(localized: "Bubble behavior")) {
            ToggleRow(symbol: "cursorarrow.click", title: String(localized: "Let clicks pass through the bubble"),
                      description: String(localized: "Only the top strip can be dragged"),
                      isOn: stored.captionClickThrough)
            ToggleRow(symbol: "speaker.wave.2", title: String(localized: "Announce captions to VoiceOver"),
                      description: String(localized: "Reads each finished sentence, also on braille displays"),
                      isOn: stored.announceCaptions)
            SettingRow(symbol: "arrow.down.to.line", title: String(localized: "Gap to screen edge")) {
                KitSlider(value: styleBinding(state, \.screenMargin), in: 0...160,
                          label: String(localized: "Gap to screen edge"),
                          display: String(localized: "\(Int(state.style.screenMargin.rounded())) pt"), step: 4)
            }
            SettingRow(symbol: "arrow.up.and.down", title: String(localized: "Maximum height"),
                       description: String(localized: "Until you drag the bubble to a height of your own")) {
                KitSlider(value: styleBinding(state, \.maxHeight), in: 120...720,
                          label: String(localized: "Maximum height"),
                          display: String(localized: "\(Int(state.style.maxHeight.rounded())) pt"), step: 10)
            }
            SettingRow(symbol: "rectangle.dashed", title: String(localized: "Preview"),
                       description: String(localized: "Shows a sample caption where the bubble sits")) {
                KitButton(String(localized: "Show preview"), size: .row) {
                    NotificationCenter.default.post(name: .syllivraCaptionPreview, object: nil)
                }
            }
            SettingRow(symbol: "arrow.uturn.backward", title: String(localized: "Reset the bubble")) {
                HStack(spacing: KitSpace.s) {
                    KitButton(String(localized: "Position"), size: .row) {
                        CaptionSession.shared.resetBubblePosition()
                    }
                    KitButton(String(localized: "Appearance"), size: .row) { state.style = CaptionStyle() }
                }
            }
        }
    }
}

/// Start or Stop in the pane header: the one thing this pane is for, so
/// Start is the primary button; a running session shows its state instead.
struct CaptionsStatusAction: View {
    @Bindable var state: AppState

    var body: some View {
        if state.isCaptioning {
            KitButton(String(localized: "Stop captions"), symbol: "stop.fill") { CaptionSession.shared.toggle() }
                .disabled(CaptionSession.shared.isStopping)
        } else {
            KitButton(String(localized: "Start captions"), kind: .primary, symbol: "play.fill") {
                CaptionSession.shared.toggle()
            }
            .disabled(CaptionSession.shared.isStopping)
        }
    }
}
