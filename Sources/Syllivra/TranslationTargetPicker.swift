import AppKit
import SwiftUI

/// Choose what captions are translated into, from what the translator can
/// actually do: a search field over every language MADLAD can reach, in a
/// dialog. There is one translator, so only its languages are listed.
struct TranslationTargetPicker: View {
    @Binding var target: String?
    let done: () -> Void

    @State private var query = ""
    @Environment(\.kitTheme) private var theme

    private var available: [AppLanguage] {
        let supported = TranslationModel.canonicalCodes
        return LanguageCatalog.all.filter { supported.contains($0.code) && $0.matches(query) }
    }

    static let listHeight: CGFloat = 320

    var body: some View {
        let languages = available
        VStack(alignment: .leading, spacing: KitSpace.s) {
            KitSearchField(label: String(localized: "Search \(languages.count) languages"), text: $query)
                .onSubmit { if let first = languages.first { choose(first) } }
            KitScrollView {
                LazyVStack(spacing: KitSpace.xxs) {
                    ForEach(languages) { language in
                        LanguageRow(title: language.displayName, selected: target == language.code) {
                            choose(language)
                        }
                    }
                    if languages.isEmpty {
                        Text(verbatim: String(localized: "No language matches “\(query)”."))
                            .kitType(.description)
                            .foregroundStyle(theme.textMuted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, KitListItem.textInset)
                            .padding(.vertical, KitSpace.s)
                    }
                }
            }
            .frame(height: Self.listHeight)
        }
        .padding(.horizontal, KitMetrics.rowX)
    }

    private func choose(_ language: AppLanguage) {
        target = language.code
        done()
    }
}

/// One language: 28 pt, a hover fill, a check on the current one.
private struct LanguageRow: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    @Environment(\.kitTheme) private var theme
    @State private var live = ControlState()

    var body: some View {
        HStack(spacing: KitSpace.s) {
            Text(verbatim: title).kitType(.rowTitle).foregroundStyle(theme.textBase).lineLimit(1)
            Spacer(minLength: 0)
            KitIcon("checkmark", color: theme.iconBase, size: 12).opacity(selected ? 1 : 0)
        }
        .padding(.horizontal, KitListItem.textInset)
        .frame(height: KitMetrics.rowHeightCompact)
        .background {
            let shape = RoundedRectangle(cornerRadius: KitRadius.sm, style: .continuous)
            if live.pressed { shape.fill(theme.pressed) } else if live.hovered { shape.fill(theme.hover) }
        }
        .kitFocusRing(live.focused, radius: KitRadius.sm, offset: 0)
        .controlSurface(ControlBehavior(role: .radioButton, label: title, value: selected ? "1" : "0",
                                        press: action), state: $live)
    }
}
