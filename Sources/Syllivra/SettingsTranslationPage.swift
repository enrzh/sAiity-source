import SwiftUI

/// The three languages (spoken, translated into, understood), then the
/// translation model and whether the translation shows under each line.
struct TranslationPane: View {
    @Bindable var state: AppState
    @Environment(\.modalCenter) private var modals
    @State private var understood = Preferences.shared.understoodLanguages

    var body: some View {
        SettingsPage(String(localized: "Translation")) {
            KitSection(String(localized: "Languages")) {
                // Read when a session starts: a change applies to the next one.
                SettingRow(symbol: "globe", title: String(localized: "Spoken language"),
                           description: Self.spokenDescription(state.preferences.spokenLanguage)) {
                    KitSelect(label: String(localized: "Spoken language"), options: spokenOptions,
                              selection: spokenSelection)
                }
                SettingRow(symbol: "character.bubble", title: String(localized: "Translate to")) {
                    KitSelect(label: String(localized: "Translate to"), options: targetOptions,
                              selection: targetSelection)
                }
                if state.translateTo != nil {
                    SettingRow(symbol: "person.2.wave.2", title: String(localized: "Languages you understand"),
                               description: String(localized: "Left untranslated. In a conversation between two languages, only the one you don't read is translated; short replies follow the language their speaker uses")) {
                        KitMenuButton("plus", label: String(localized: "Add language")) { addItems }
                    }
                    ForEach(understood, id: \.self) { code in
                        let name = AppLanguage(code: code).displayName
                        SettingRow(title: name) {
                            KitIconButton("xmark", label: String(localized: "Remove \(name)"), size: .row) {
                                setUnderstood(Self.toggled(understood, code))
                            }
                        }
                    }
                }
            }
            if state.translateTo != nil {
                KitSection(String(localized: "Translation")) {
                    ToggleRow(symbol: "text.below.photo", title: String(localized: "Show translation on screen"),
                              description: String(localized: "Off keeps it in saved transcripts only"),
                              isOn: styleBinding(state, \.showTranslation))
                    RequiredModelRow(state: state, asset: TranslationModel.asset)
                }
            }
        }
        .task { await state.refreshModelsAsync() }
    }

    /// The select's ids: "" is Off, a language code, or `more`.
    static let more = "__more__"

    static func spokenDescription(_ language: String?) -> String {
        guard let language else {
            return String(localized: "Only for talks in one language: then captions can't slip into another one")
        }
        let name = AppLanguage(code: language).displayName
        return String(localized: "The built-in model writes only \(name). Speech in other languages gets lost, so leave it on automatic for mixed conversations")
    }

    private var spokenOptions: [KitOption<String>] {
        [KitOption("", String(localized: "Detect automatically"))]
            + BuiltInLanguages.codes
                .map { (code: $0, name: AppLanguage(code: $0).displayName) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                .map { KitOption($0.code, $0.name) }
    }

    private var spokenSelection: Binding<String> {
        Binding(get: { state.preferences.spokenLanguage ?? "" },
                set: { state.preferences.spokenLanguage = $0.isEmpty ? nil : $0 })
    }

    private var targetOptions: [KitOption<String>] {
        var codes = state.recentTargetsForMenu
        if let target = state.translateTo, !codes.contains(target) { codes.insert(target, at: 0) }
        return [KitOption("", String(localized: "Off"))]
            + codes.map { KitOption($0, AppLanguage(code: $0).displayName) }
            + [KitOption(Self.more, String(localized: "Other language…"))]
    }

    /// Languages still offered for "Languages you understand": not the
    /// target (it is translated into) and not already chosen, by name.
    static func understoodCandidates(target: String?, understood: [String]) -> [String] {
        let base = target.map(TranslationLanguage.baseCode)
        return BuiltInLanguages.codes.filter { $0 != base && !understood.contains($0) }
            .sorted { AppLanguage(code: $0).displayName.localizedCaseInsensitiveCompare(AppLanguage(code: $1).displayName) == .orderedAscending }
    }

    /// The list with `code` added, or removed when it is already in.
    static func toggled(_ understood: [String], _ code: String) -> [String] {
        understood.contains(code) ? understood.filter { $0 != code } : understood + [code]
    }

    private var addItems: [KitMenuItem] {
        Self.understoodCandidates(target: state.translateTo, understood: understood).map { code in
            KitMenuItem(AppLanguage(code: code).displayName) { setUnderstood(Self.toggled(understood, code)) }
        }
    }

    private func setUnderstood(_ codes: [String]) {
        understood = codes
        Preferences.shared.understoodLanguages = codes
    }

    private var targetSelection: Binding<String> {
        Binding(
            get: { state.translateTo ?? "" },
            set: { value in
                if value == Self.more {
                    modals?.present(.translationPicker)
                } else {
                    state.translateTo = value.isEmpty ? nil : value
                }
            })
    }
}
