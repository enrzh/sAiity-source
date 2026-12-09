import AVFoundation
import AppKit
import SwiftUI

/// Permissions, startup, troubleshooting and version: whether the app is set
/// up correctly, as opposed to what it does.
struct GeneralView: View {
    @Bindable var state: AppState
    var onDetailVisibilityChanged: (Bool) -> Void = { _ in }
    @State private var permissions = PermissionMonitor()
    @State private var diagnosticsRevision = 0
    @State private var showsCredits = false

    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        guard let short else { return String(localized: "Development build") }
        return build.map { "\(short) (\($0))" } ?? short
    }

    var body: some View {
        Form {
            Section {
                ForEach(AppPermission.allCases) { permission in
                    PermissionRow(permission: permission, status: permissions.status(permission))
                }
            } header: {
                Text("Permissions")
            } footer: {
                Text("Everything runs on this Mac. Audio, text and transcripts never leave it.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Open at login", isOn: Binding(get: { state.launchAtLogin },
                                                       set: { state.setLaunchAtLogin($0) }))
                if !state.launchAtLoginNote.isEmpty {
                    Text(state.launchAtLoginNote)
                        .foregroundStyle(.orange)
                }
                Toggle(isOn: Bindable(state.preferences).automaticUpdateChecks) {
                    Text("Check for updates automatically")
                }
                LabeledContent("Updates") {
                    Button("Check Now") {
                        NotificationCenter.default.post(name: .syllivraCheckForUpdates, object: nil)
                    }
                }
                LabeledContent("Setup") {
                    Button("Run Setup Again…") {
                        Onboarding.reset()
                        OnboardingWindowController.shared.show(state: state)
                    }
                }
            }

            Section {
                ForEach(HotKeyCenter.Action.allCases, id: \.self) { action in
                    // An HStack centred on the control, not LabeledContent:
                    // an NSView has no text baseline SwiftUI can align, so
                    // the label sat at the top of a tall row.
                    HStack {
                        Text(verbatim: action.title)
                        Spacer()
                        ShortcutRecorder(action: action, state: state)
                    }
                    .accessibilityElement(children: .contain)
                }
                if let e = state.shortcutError {
                    Text(e).foregroundStyle(.orange)
                }
            } header: {
                Text("Keyboard Shortcuts")
            } footer: {
                Text("They work in every app. Start and Hide also show in the menu-bar menu.")
                    .foregroundStyle(.secondary)
            }

            troubleshooting

            Section("About") {
                LabeledContent("Version") {
                    Text(verbatim: version)
                        .textSelection(.enabled)
                }
                LabeledContent("Credits") {
                    Button("Show Credits…") { showsCredits = true }
                }
            }
        }
        .formStyle(.grouped)
        .task { await permissions.watch() }
        .task { await state.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: Diagnostics.changed)) { _ in
            diagnosticsRevision += 1
        }
        .sheet(isPresented: $showsCredits) { CreditsSheet() }
    }

    @ViewBuilder
    private var troubleshooting: some View {
        let _ = diagnosticsRevision
        Section {
            if let failure = Diagnostics.latestFailure {
                // The reason on its own lines at body size, the time beside
                // the label: a long message used to be squeezed into a
                // subtitle under "Last problem".
                LabeledContent("Last problem") {
                    Text(failure.date, format: .relative(presentation: .named))
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: failure.reason)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                LabeledContent("Last problem") {
                    Text("None")
                        .foregroundStyle(.secondary)
                }
            }
            LabeledContent {
                Button("Save Diagnostics…") { Diagnostics.save() }
            } label: {
                Text("Diagnostics")
                Text("One text file for bug reports, with timings and settings but never your words.")
            }
        } header: {
            Text("Troubleshooting")
        }
    }
}

/// The licences and credits for the models and libraries in this build.
private struct CreditsSheet: View {
    @State private var credits = ""

    var body: some View {
        SheetShell(title: "Credits",
                   subtitle: "Models and libraries used by Syllivra.",
                   width: 620, height: 520) {
            ScrollView {
                Text(verbatim: credits)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        }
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
