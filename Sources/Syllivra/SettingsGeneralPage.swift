import AppKit
import SwiftUI

/// Whether the app is set up and how it behaves around the Mac: permissions,
/// startup and updates, shortcuts, what is kept, and help.
struct GeneralPane: View {
    @Bindable var state: AppState
    @State private var permissions = PermissionMonitor()
    @State private var reportCopied = false
    @State private var retentionDays = TranscriptRetention.days
    @State private var retentionNote: String?
    @Environment(\.modalCenter) private var modals

    var body: some View {
        SettingsPage(String(localized: "General")) {
            KitSection(String(localized: "Permissions")) {
                ForEach(AppPermission.allCases) { permission in
                    PermissionRow(permission: permission, status: permissions.status(permission))
                }
            }
            startup
            shortcuts
            transcripts
            help
        }
        .task { await permissions.watch() }
        .task { await state.refresh() }
    }

    // MARK: Startup and updates

    private var startup: some View {
        KitSection(String(localized: "Startup and updates")) {
            ToggleRow(symbol: "power", title: String(localized: "Open at login"),
                      isOn: Binding(get: { state.launchAtLogin }, set: { state.setLaunchAtLogin($0) }))
            if !state.launchAtLoginNote.isEmpty {
                KitNote(state.launchAtLoginNote, tone: .warning)
            }
            ToggleRow(symbol: "arrow.triangle.2.circlepath", title: String(localized: "Check for updates automatically"),
                      description: String(localized: "About once a day. Sends no audio, text or identifiers."),
                      isOn: Bindable(state.preferences).automaticUpdateChecks)
            SettingRow(symbol: "arrow.down.app", title: String(localized: "Updates")) {
                KitButton(String(localized: "Check now"), size: .row) {
                    NotificationCenter.default.post(name: .syllivraCheckForUpdates, object: nil)
                }
            }
        }
    }

    // MARK: Shortcuts

    private var shortcuts: some View {
        KitSection(String(localized: "Keyboard shortcuts")) {
            ForEach(HotKeyCenter.Action.allCases, id: \.self) { action in
                SettingRow(title: action.title) {
                    ShortcutRecorder(action: action, state: state)
                }
            }
            if let error = state.shortcutError {
                KitNote(error, tone: .warning)
            }
        }
    }

    // MARK: Transcripts

    private var transcripts: some View {
        KitSection(String(localized: "Transcripts")) {
            ToggleRow(symbol: "square.and.arrow.down", title: String(localized: "Save transcripts"),
                      description: String(localized: "Keeps each captioned session on this Mac, with its translation"),
                      isOn: $state.saveTranscript)
            SettingRow(symbol: "calendar.badge.clock", title: String(localized: "Keep transcripts")) {
                KitSelect(label: String(localized: "Keep transcripts"),
                          options: TranscriptRetention.choices.map { KitOption($0, TranscriptRetention.label($0)) },
                          selection: retentionSelection)
            }
            if let retentionNote {
                KitNote(retentionNote)
            }
        }
    }

    /// Choosing a shorter period deletes everything already older than it,
    /// at once, so that choice asks first and goes back on Cancel.
    private var retentionSelection: Binding<Int> {
        Binding(
            get: { retentionDays },
            set: { new in
                let old = retentionDays
                retentionDays = new
                let doomed = TranscriptStore.sessionsOlderThan(days: new)
                guard !doomed.isEmpty else {
                    TranscriptRetention.days = new
                    return
                }
                modals?.confirm(Confirmation(
                    title: String(localized: "Delete \(doomed.count) transcripts now?"),
                    line: String(localized: "They are older than \(new) days. Later sessions are deleted once they reach that age."),
                    action: String(localized: "Delete and keep setting"),
                    perform: {
                        TranscriptRetention.days = new
                        Task {
                            let result = await TranscriptRetention.sweep()
                            retentionNote = result.failed == 0
                                ? String(localized: "Deleted \(result.deleted) transcripts.")
                                : String(localized: "Deleted \(result.deleted) transcripts; \(result.failed) could not be removed.")
                            await state.refreshLibraryAsync(force: true)
                        }
                    },
                    cancelled: { retentionDays = old }))
            })
    }

    // MARK: Help

    private var help: some View {
        KitSection(String(localized: "Help")) {
            SettingRow(symbol: "doc.on.clipboard", title: String(localized: "Problem report"),
                       description: reportCopied
                           ? String(localized: "Copied. Paste it into your bug report.")
                           : String(localized: "Version, Mac, models and the last error. Never your words.")) {
                KitButton(String(localized: "Copy"), size: .row) { reportCopied = Diagnostics.copyProblemReport() }
            }
            SettingRow(symbol: "sparkles", title: String(localized: "Setup")) {
                KitButton(String(localized: "Run setup again…"), size: .row) {
                    Onboarding.reset()
                    OnboardingWindowController.shared.show(state: state)
                }
            }
            SettingRow(symbol: "text.book.closed", title: String(localized: "Credits")) {
                KitButton(String(localized: "Show credits…"), size: .row) { modals?.present(.credits) }
            }
        }
    }
}
