import SwiftUI

/// What captions are translated into, the model that does it, and whether
/// the translation shows under each line.
struct TranslationPane: View {
    @Bindable var state: AppState
    @Environment(\.modalCenter) private var modals
    @State private var understood = Preferences.shared.understoodLanguages

    var body: some View {
        SettingsPage(String(localized: "Translation")) {
            KitSection(String(localized: "Translation")) {
                SettingRow(symbol: "character.bubble", title: String(localized: "Translate to")) {
                    KitSelect(label: String(localized: "Translate to"), options: targetOptions,
                              selection: targetSelection)
                }
                if state.translateTo != nil {
                    ToggleRow(symbol: "text.below.photo", title: String(localized: "Show translation on screen"),
                              description: String(localized: "Off keeps it in saved transcripts only"),
                              isOn: styleBinding(state, \.showTranslation))
                    SettingRow(symbol: "person.2.wave.2", title: String(localized: "Languages you understand"),
                               description: String(localized: "Left untranslated. In a conversation between two languages, only the one you don't read is translated; short replies follow the language their speaker uses")) {
                        KitSelect(label: String(localized: "Languages you understand"), options: understoodOptions,
                                  selection: understoodSelection)
                    }
                    RequiredModelRow(state: state, asset: TranslationModel.asset)
                }
            }
        }
        .task { await state.refreshModelsAsync() }
    }

    /// The select's ids: "" is Off, a language code, or `more`.
    static let more = "__more__"

    private var targetOptions: [KitOption<String>] {
        var codes = state.recentTargetsForMenu
        if let target = state.translateTo, !codes.contains(target) { codes.insert(target, at: 0) }
        return [KitOption("", String(localized: "Off"))]
            + codes.map { KitOption($0, AppLanguage(code: $0).displayName) }
            + [KitOption(Self.more, String(localized: "Other language…"))]
    }

    /// "" shows the current choice; any other id toggles that language.
    private var understoodOptions: [KitOption<String>] {
        let target = state.translateTo.map(TranslationLanguage.baseCode)
        let names = understood.map { AppLanguage(code: $0).displayName }
        let summary = names.isEmpty ? String(localized: "None") : names.joined(separator: ", ")
        let codes = CaptionsPane.spokenLanguages.filter { $0 != target }
            .sorted { AppLanguage(code: $0).displayName < AppLanguage(code: $1).displayName }
        return [KitOption("", summary)] + codes.map {
            KitOption($0, AppLanguage(code: $0).displayName, detail: understood.contains($0) ? "✓" : nil)
        }
    }

    private var understoodSelection: Binding<String> {
        Binding(
            get: { "" },
            set: { code in
                guard !code.isEmpty else { return }
                if let index = understood.firstIndex(of: code) { understood.remove(at: index) }
                else { understood.append(code) }
                Preferences.shared.understoodLanguages = understood
            })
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
