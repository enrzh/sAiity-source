import AppKit
import SwiftUI

/// Choose what captions are translated into, from what the translator can
/// actually do.
///
/// The app used to offer two hardcoded lists that disagreed with each other —
/// 12 languages in the menu bar, 16 in Settings — and no way to reach anything
/// else. MADLAD alone can reach around 450, including the Asian and African
/// languages that were simply unreachable before. There is one translator, so
/// only its languages are listed.
struct TranslationTargetPicker: View {
    @Bindable var state: AppState
    @Binding var target: String?
    let title: LocalizedStringKey
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var supported: Set<String> = []
    @State private var loading = true

    private var matches: [AppLanguage] {
        LanguageCatalog.all.filter { $0.matches(query) }
    }
    private var available: [AppLanguage] { matches.filter { supported.contains($0.code) } }

    private var engine: TranslationEngine {
        TranslationEngine.visibleSelection(state.translationEngine) ?? .recommended
    }

    init(state: AppState,
         target: Binding<String?>,
         title: LocalizedStringKey = "Translate captions to") {
        self.state = state
        self._target = target
        self.title = title
    }

    var body: some View {
        SheetShell(title: title,
                   subtitle: "Using \(engine.displayName)",
                   width: 500, height: 560) {
            // A macOS .searchable installs into a toolbar, which a bare sheet
            // does not have — so the field is explicit.
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search \(LanguageCatalog.all.count) languages", text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.35), lineWidth: 0.5)
            }
            Divider()

            if loading {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            } else {
                list
            }
        }
        // The task identity cancels stale work when the engine changes. The
        // capability lookup itself is synchronous static metadata.
        .task(id: engine.rawValue) { loadSupported() }
    }

    private var list: some View {
        List {
            if !available.isEmpty {
                Section("Available with \(engine.displayName)") {
                    ForEach(available) { row($0) }
                }
            }
            if available.isEmpty {
                Text("No language matches “\(query)”.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .listStyle(.inset)
    }

    private func row(_ lang: AppLanguage) -> some View {
        // A real Button, not an onTapGesture on a passive view: gestures are
        // invisible to the keyboard and to VoiceOver, so the menu bar's "All
        // languages…" opened a sheet a keyboard user could not operate at all.
        Button {
            target = lang.code
            dismiss()
        } label: {
            HStack {
                Text(lang.displayName)
                Spacer()
                if target == lang.code {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(target == lang.code ? .isSelected : [])
        .padding(.vertical, 1)
    }

    private func loadSupported() {
        loading = true
        supported = LanguageCatalog.supportedCodes(for: engine)
        loading = false
    }
}
