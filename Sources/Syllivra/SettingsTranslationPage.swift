import SwiftUI

/// What captions are translated into, the model that does it, and whether
/// the translation shows under each line.
struct TranslationPane: View {
    @Bindable var state: AppState
    @Environment(\.modalCenter) private var modals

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
