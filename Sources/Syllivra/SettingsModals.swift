import AppKit
import SwiftUI

/// The dialogs the settings window draws over itself: confirmations, the
/// translation language picker, renaming a transcript and the credits.
///
/// One at a time, in a `ModalShell` over the window's scrim. While one is
/// up, everything under it is disabled and hidden from VoiceOver, so Tab and
/// Full Keyboard Access stay inside the dialog; Esc or a click on the scrim
/// cancels. A destructive confirmation is the second step of a "…" action:
/// its Danger button never answers Return.
@MainActor
@Observable
final class ModalCenter {
    enum Modal {
        case confirm(Confirmation)
        case translationPicker
        case rename(RenameDraft)
        case credits
        case corrections(CorrectionsDraft)
    }

    private(set) var current: Modal?

    var isPresented: Bool { current != nil }

    func present(_ modal: Modal) { current = modal }

    /// Asks before a destructive action.
    func confirm(_ confirmation: Confirmation) { current = .confirm(confirmation) }

    /// Cancel: what Esc, the scrim and Cancel do.
    func dismiss() {
        if case let .confirm(confirmation) = current { confirmation.cancelled?() }
        current = nil
    }

    /// Closes after the dialog did its job.
    func finish() { current = nil }

    /// Esc, from the window: true when it closed a dialog.
    func handleEscape() -> Bool {
        guard isPresented else { return false }
        dismiss()
        return true
    }
}

/// The second step of a destructive action.
struct Confirmation {
    let title: String
    let line: String
    /// The Danger button: the action itself ("Delete").
    let action: String
    var perform: () -> Void
    /// The choice was put back (a select that changed before asking).
    var cancelled: (() -> Void)?
}

/// The caption corrections while their dialog is up.
@MainActor
@Observable
final class CorrectionsDraft {
    var text: String

    init(text: String) { self.text = text }
}

/// A transcript's new name while the rename dialog is up.
@MainActor
@Observable
final class RenameDraft {
    let session: SessionRef
    var name: String
    var failure: String?
    var busy = false

    static let maxLength = 80

    init(session: SessionRef) {
        self.session = session
        name = session.meta.title ?? ""
    }

    var isValid: Bool { name.trimmingCharacters(in: .whitespacesAndNewlines).count <= Self.maxLength }
}

private struct ModalCenterKey: EnvironmentKey {
    static let defaultValue: ModalCenter? = nil
}

extension EnvironmentValues {
    /// The window's dialogs, for a control that has to ask first.
    var modalCenter: ModalCenter? {
        get { self[ModalCenterKey.self] }
        set { self[ModalCenterKey.self] = newValue }
    }
}

/// `content` with the window's dialogs over it.
struct ModalHost<Content: View>: View {
    @Bindable var center: ModalCenter
    @Bindable var state: AppState
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            content
                .disabled(center.isPresented)
                .accessibilityHidden(center.isPresented)
            ModalShell(title, width: width, isPresented: center.isPresented, dismiss: center.dismiss) {
                modalContent
            } footer: {
                footer
            }
        }
        .environment(\.modalCenter, center)
        // The menu bar asks for the picker through AppState.
        .onChange(of: state.showTranslationPicker, initial: true) { _, wanted in
            guard wanted else { return }
            state.showTranslationPicker = false
            center.present(.translationPicker)
        }
    }

    private var title: String {
        switch center.current {
        case let .confirm(c): c.title
        case .translationPicker: String(localized: "Translate captions to")
        case .rename: String(localized: "Rename transcript")
        case .credits: String(localized: "Credits")
        case .corrections: String(localized: "Corrections")
        case nil: ""
        }
    }

    private var width: KitModal.Width {
        switch center.current {
        case .credits: .wide
        case .translationPicker, .corrections: .medium
        default: .narrow
        }
    }

    @ViewBuilder
    private var modalContent: some View {
        switch center.current {
        case let .confirm(c):
            ModalLine(text: c.line)
        case .translationPicker:
            TranslationTargetPicker(target: $state.translateTo) { center.finish() }
        case let .rename(draft):
            RenameFields(draft: draft)
        case .credits:
            CreditsText()
        case let .corrections(draft):
            CorrectionsFields(draft: draft)
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder
    private var footer: some View {
        switch center.current {
        case let .confirm(c):
            KitButton(String(localized: "Cancel")) { center.dismiss() }
            KitButton(c.action, kind: .danger) {
                center.finish()
                c.perform()
            }
        case let .rename(draft):
            KitButton(String(localized: "Cancel")) { center.dismiss() }
            KitButton(String(localized: "Save name"), kind: .primary) { rename(draft) }
                .disabled(draft.busy || !draft.isValid)
        case let .corrections(draft):
            KitButton(String(localized: "Cancel")) { center.dismiss() }
            KitButton(String(localized: "Save"), kind: .primary) {
                state.preferences.captionCorrections = draft.text
                center.finish()
            }
        case .translationPicker, .credits:
            KitButton(String(localized: "Done")) { center.dismiss() }
        case nil:
            EmptyView()
        }
    }

    private func rename(_ draft: RenameDraft) {
        guard !draft.busy, !CaptionSession.shared.isRunning else { return }
        draft.busy = true
        Task {
            defer { draft.busy = false }
            do {
                try await TranscriptStore.shared.renameSession(draft.session, title: draft.name)
                await state.refreshLibraryAsync(force: true)
                center.finish()
            } catch {
                draft.failure = error.localizedDescription
            }
        }
    }
}

/// A dialog's one line, on the text rail.
private struct ModalLine: View {
    let text: String
    @Environment(\.kitTheme) private var theme

    var body: some View {
        Text(verbatim: text)
            .kitType(.description)
            .foregroundStyle(theme.textMuted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, KitMetrics.rowX)
    }
}

private struct RenameFields: View {
    @Bindable var draft: RenameDraft
    @Environment(\.kitTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: KitSpace.s) {
            KitTextField(label: String(localized: "Session name"), text: $draft.name,
                         placeholder: String(localized: "Session name"))
                .disabled(draft.busy)
            Text(verbatim: draft.failure ?? String(localized: "Up to 80 characters. Leave it empty to show the date."))
                .kitType(.description)
                .foregroundStyle(draft.failure == nil ? theme.textMuted : theme.danger.fg)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, KitMetrics.rowX)
    }
}

/// "heard → shown", one rule per line.
private struct CorrectionsFields: View {
    @Bindable var draft: CorrectionsDraft
    @Environment(\.kitTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: KitSpace.s) {
            TextEditor(text: $draft.text)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(KitSpace.s)
                .frame(height: 220)
                .background(RoundedRectangle(cornerRadius: KitRadius.lg, style: .continuous).fill(theme.layer01))
                .accessibilityLabel(String(localized: "Corrections"))
            Text(verbatim: String(localized: "One rule per line: what the recognizer writes → what captions should show. For example “cloud code → Claude Code”. Also applies before translation."))
                .kitType(.description)
                .foregroundStyle(theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, KitMetrics.rowX)
    }
}

/// The licences and credits for the models and libraries in this build.
private struct CreditsText: View {
    @State private var credits = ""
    @Environment(\.kitTheme) private var theme

    var body: some View {
        KitScrollView {
            Text(verbatim: credits)
                .kitType(.mono)
                .foregroundStyle(theme.textMuted)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(KitMetrics.rowX)
        }
        .frame(height: 360)
        .background(RoundedRectangle(cornerRadius: KitRadius.lg, style: .continuous).fill(theme.layer01))
        .task {
            if let url = Bundle.main.url(forResource: "Credits", withExtension: "txt"),
               let text = try? String(contentsOf: url, encoding: .utf8) {
                credits = text
            } else {
                credits = String(localized: "Credits file missing from this build.")
            }
        }
    }
}
