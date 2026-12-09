import AppKit
import AVFoundation
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import SwiftUI
import UniformTypeIdentifiers

struct BubbleSurfaceControls: View {
    @Binding var style: CaptionStyle
    var includePositioning = false

    var body: some View {
        Group {
            LabeledToggle("Transparent background",
                          "Use a translucent background. Turn off for a solid background. macOS accessibility settings take precedence.",
                          isOn: styleBinding(\.backgroundIsTransparent))
            if includePositioning {
                Picker("Sizing", selection: styleBinding(\.autoResize)) {
                    Text("Auto adjust").tag(true)
                    Text("Drag to resize").tag(false)
                }
                .pickerStyle(.segmented)
                if style.autoResize {
                    Text("The bubble adapts to the display automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Drag any bubble edge to choose its width.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                surfaceSlider("Gap to screen edge", styleBinding(\.screenMargin), 0...160, "%.0f")
                surfaceSlider("Maximum height", styleBinding(\.maxHeight), 120...720, "%.0f")
            } else {
                surfaceSlider("Maximum result height", styleBinding(\.maxHeight), 120...420, "%.0f")
            }
            Label {
                Text(verbatim: layoutSummary)
            } icon: {
                Image(systemName: "ruler")
            }
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var layoutSummary: String {
        if includePositioning {
            let sizing = String(localized: style.autoResize ? "Auto width" : "Drag to resize")
            let format = String(localized: "%@ · max height %d pt · %d pt edge")
            return String(format: format, sizing, Int(style.maxHeight), Int(style.screenMargin))
        }
        let format = String(localized: "Preset width · max result height %d pt")
        return String(format: format, Int(style.maxHeight))
    }

    private func styleBinding<Value>(_ keyPath: WritableKeyPath<CaptionStyle, Value>) -> Binding<Value> {
        Binding(
            get: { style[keyPath: keyPath] },
            set: { newValue in
                var updated = style
                updated[keyPath: keyPath] = newValue
                style = updated
            })
    }

    @ViewBuilder
    private func surfaceSlider(_ title: LocalizedStringKey, _ value: Binding<Double>,
                               _ range: ClosedRange<Double>, _ format: String,
                               scale: Double = 1) -> some View {
        LabeledContent(title) {
            HStack {
                Slider(value: value, in: range)
                Text(String(format: format, value.wrappedValue * scale))
                    .monospacedDigit()
                    .fixedSize()
                    .frame(width: 62, alignment: .trailing)
            }
        }
    }
}

/// A compact toggle that keeps its explanation available as hover help.
struct LabeledToggle: View {
    // Both are LocalizedStringKey. As String they would reach Text's verbatim
    // overload, which is how every one of these explanations stayed English
    // in the German build while the surrounding section was translated.
    let title: LocalizedStringKey
    let note: LocalizedStringKey
    let showsNote: Bool
    @Binding var isOn: Bool

    init(_ title: LocalizedStringKey,
         _ note: LocalizedStringKey,
         showsNote: Bool = false,
         isOn: Binding<Bool>) {
        self.title = title
        self.note = note
        self.showsNote = showsNote
        self._isOn = isOn
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle(title, isOn: $isOn)
                .help(note)
            if showsNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Shortcuts

/// Click to arm, then the next keypress becomes the shortcut. Implemented as an
/// NSView because SwiftUI has no way to intercept a raw keyDown with modifiers
/// before the system interprets it.
struct ShortcutRecorder: NSViewRepresentable {
    let action: HotKeyCenter.Action
    @Bindable var state: AppState

    func makeNSView(context: Context) -> RecorderView {
        let v = RecorderView()
        v.action = action
        v.onChange = { s in
            HotKeyCenter.setShortcut(s, for: action)
            let registered = HotKeyCenter.shared.rebind(action)
            state.shortcutError = (!registered && s != nil)
                ? String(localized: "That combination is already taken by another app.") : nil
        }
        return v
    }

    func updateNSView(_ v: RecorderView, context: Context) {
        v.refresh()
    }

    /// The control's own size; without it a form row offers the full row
    /// height and the chord floats below the label.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: RecorderView, context: Context) -> CGSize? {
        CGSize(width: 130, height: 28)
    }

    final class RecorderView: NSView {
        var action: HotKeyCenter.Action = .toggleCaptions
        var onChange: ((Shortcut?) -> Void)?
        private var recording = false
        private var eventMonitor: Any?
        private let label = NSTextField(labelWithString: "")

        override init(frame: NSRect) {
            super.init(frame: frame)
            label.alignment = .center
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: centerXAnchor),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
                // Fixed, not a minimum, so the control is the size of a key
                // chord rather than the width of the pane.
                widthAnchor.constraint(equalToConstant: 130),
                heightAnchor.constraint(equalToConstant: 28),
            ])
            wantsLayer = true
            layer?.cornerRadius = ShortcutRecorderChrome.cornerRadius
            refresh()
        }
        required init?(coder: NSCoder) { fatalError() }

        func refresh() {
            let assigned = HotKeyCenter.shortcut(for: action)?.displayString
            let text = ShortcutRecorderChrome.label(assigned: assigned, recording: recording)
            label.stringValue = text.text
            label.textColor = text.isInvitation
                ? NSColor.controlAccentColor
                : NSColor.labelColor
            layer?.backgroundColor = ShortcutRecorderChrome.fill(
                recording: recording, assigned: assigned != nil)
            layer?.borderWidth = ShortcutRecorderChrome.borderWidth(recording: recording)
            layer?.borderColor = ShortcutRecorderChrome.border(
                recording: recording, assigned: assigned != nil)
        }

        override var acceptsFirstResponder: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? {
            super.hitTest(point) == nil ? nil : self
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { endRecording() }
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            if let newWindow {
                NotificationCenter.default.addObserver(self, selector: #selector(stopRecordingWhenWindowDeactivates(_:)),
                                                       name: NSWindow.didResignKeyNotification, object: newWindow)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        @objc private func stopRecordingWhenWindowDeactivates(_ notification: Notification) {
            endRecording()
        }

        override func mouseDown(with event: NSEvent) {
            arm()
        }

        private func arm() {
            guard !recording, let window, window.makeFirstResponder(self) else { return }
            recording = true
            HotKeyCenter.shared.setSuspended(true)
            eventMonitor = Shortcut.monitorEvents(in: self)
            refresh()
        }

        private func endRecording() {
            guard recording else { return }
            recording = false
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            eventMonitor = nil
            HotKeyCenter.shared.setSuspended(false)
            refresh()
        }

        // The ring is what tells a Full Keyboard Access user that Tab landed
        // here; without it the control is focusable but looks inert.
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() {
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }

        // A real control to assistive tech: role, a label naming the action,
        // the current shortcut as the value, and an actual press action.
        // Ironic history: the one control that exists to serve keyboard users
        // was mouse-armed and invisible to VoiceOver.
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .button }
        override func accessibilityLabel() -> String? { action.title }
        override func accessibilityValue() -> Any? {
            recording ? String(localized: "Press keys…")
                : HotKeyCenter.shortcut(for: action)?.displayString
                    ?? String(localized: "Not set")
        }
        override func accessibilityHelp() -> String? {
            String(localized: "Press to record a new shortcut. Delete clears it; Escape cancels.")
        }
        override func accessibilityPerformPress() -> Bool {
            arm()
            return recording
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard recording, window?.firstResponder === self else { return false }
            keyDown(with: event)
            return true
        }

        override func keyDown(with event: NSEvent) {
            // Arm from the keyboard too: Tab reaches this view, but recording
            // used to start only in mouseDown — a keyboard user could focus
            // the control and then do nothing with it.
            if !recording,
               event.keyCode == UInt16(kVK_Space) || event.keyCode == UInt16(kVK_Return) {
                arm()
                return
            }
            guard recording else { super.keyDown(with: event); return }
            // ⌫ clears.
            if event.keyCode == UInt16(kVK_Delete) {
                endRecording(); onChange?(nil); refresh(); return
            }
            if event.keyCode == UInt16(kVK_Escape) {
                endRecording(); return
            }
            let mods = Shortcut.carbonModifiers(from: event.modifierFlags)
            let s = Shortcut(keyCode: UInt32(event.keyCode), modifiers: mods)
            guard s.isUsable else { return }   // keep listening until it is valid
            endRecording()
            onChange?(s)
            refresh()
        }

        override func resignFirstResponder() -> Bool {
            endRecording()
            return true
        }
    }
}

// MARK: - Transcripts

/// Everything this app has recorded: whether it records at all, the sessions
/// on disk, a search across all of them, and the reader.
///
/// Split out of the old combined "Library" page. Recording and reading back a
/// conversation is a task in its own right — a person opening this looks for a
/// transcript, not for a permission status, and the two had nothing to do with
/// each other beyond both being "stuff the app keeps".
struct TranscriptsView: View {
    @Bindable var state: AppState
    /// Cross-session search. Non-empty replaces the session list with the
    /// matching lines — "what was said about X in yesterday's call" used to
    /// require exporting to Markdown and searching in another app.
    @State private var query = ""
    @State private var searchHits: [SearchHit] = []
    @State private var isSearching = false
    @State private var retentionDays = TranscriptRetention.days
    @State private var retranslator = Retranslator()
    @State private var retranslateProgress: Retranslator.Progress?
    @State private var retranslateNote: String?
    @State private var retranslating: SessionRef?
    @State private var libraryRevision = 0
    @State private var renamingSession: SessionRef?
    @State private var nameDraft = ""
    @State private var renameFailure: String?
    @State private var renameBusy = false

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $state.saveTranscript) {
                    Text("Save transcripts")
                    Text("Each captioned session is kept on this Mac, with its translation.")
                }
                Picker("Keep transcripts", selection: $retentionDays) {
                    ForEach(TranscriptRetention.choices, id: \.self) { d in
                        Text(TranscriptRetention.label(d)).tag(d)
                    }
                }
                .disabled(CaptionSession.shared.isProcessingTranscript)
                .onChange(of: retentionDays) { old, new in
                    // Ask first: choosing a shorter period deletes everything
                    // already older than it, immediately and irreversibly.
                    let doomed = TranscriptStore.sessionsOlderThan(days: new)
                    guard !doomed.isEmpty else {
                        TranscriptRetention.days = new
                        return
                    }
                    let a = NSAlert()
                    a.messageText = String(localized: "Delete \(doomed.count) transcripts now?")
                    a.informativeText = String(localized: "Keeping transcripts for \(new) days means \(doomed.count) already older than that are deleted immediately, and any future session is deleted once it reaches that age. This cannot be undone.")
                    a.alertStyle = .warning
                    a.addButton(withTitle: String(localized: "Delete and Keep Setting"))
                    a.addButton(withTitle: String(localized: "Cancel"))
                    guard a.runModal() == .alertFirstButtonReturn else {
                        retentionDays = old      // put the control back
                        return
                    }
                    TranscriptRetention.days = new
                    Task {
                        let result = await TranscriptRetention.sweep()
                        retranslateNote = result.failed == 0
                            ? "✓ " + String(localized: "Deleted \(result.deleted) transcripts.")
                            : String(localized: "Deleted \(result.deleted) transcripts; \(result.failed) could not be removed.")
                        await state.refreshLibraryAsync(force: true)
                    }
                }
            }

            Section {
                if state.sessions.isEmpty {
                    ContentUnavailableView(
                        "Nothing saved yet",
                        systemImage: "text.document",
                        description: Text("Turn on “Save transcripts” and every captioned session appears here."))
                        .frame(maxWidth: .infinity)
                } else {
                    SearchField(text: $query, prompt: String(localized: "Search all transcripts"))
                }
                if !state.sessions.isEmpty, !trimmedQuery.isEmpty {
                    if isSearching {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Searching saved transcripts…")
                                .foregroundStyle(.secondary)
                        }
                    } else if searchHits.isEmpty {
                        ContentUnavailableView.search(text: query)
                    }
                    ForEach(searchHits) { hit in
                        Button {
                            state.openTranscript(hit.session, revealing: hit.seg.i)
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: hit.session.meta.title ?? hit.session.meta.startedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(hit.seg.text).lineLimit(2)
                                if let tr = hit.seg.tr, !tr.isEmpty {
                                    Text(tr).font(.caption)
                                        .foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Open this transcript")
                    }
                    // Keep a running session and its Cancel reachable during search.
                    if let s = retranslating { sessionRow(s) }
                } else if !state.sessions.isEmpty {
                    ForEach(state.sessions, id: \.id) { s in
                        sessionRow(s)
                    }
                }
                if let p = retranslateProgress, retranslating == nil {
                    TranscriptProgressRow(label: "\(p.note) \(p.done)/\(p.total)",
                                          done: p.done, total: p.total)
                }
                if let note = retranslateNote {
                    Text(verbatim: note)
                        .foregroundStyle(note.hasPrefix("✓")
                                         ? AnyShapeStyle(.secondary)
                                         : AnyShapeStyle(Color.orange))
                }
            } header: {
                Text("Saved sessions")
            }

            if !state.sessions.isEmpty, trimmedQuery.isEmpty {
                Section {
                    LabeledContent("Export") {
                        Menu("Export All…") {
                            Button("Plain text") { exportLibrary("txt") }
                            Button("Markdown") { exportLibrary("md") }
                            Button("SRT") { exportLibrary("srt") }
                            Button("WebVTT") { exportLibrary("vtt") }
                        }
                        .fixedSize()
                        .disabled(retranslateProgress != nil || retranslating != nil)
                    }
                    LabeledContent("Delete") {
                        Button("Delete All…", role: .destructive) {
                            let a = NSAlert()
                            a.messageText = String(localized: "Delete all transcripts?")
                            a.informativeText = String(localized: "Permanently removes \(state.sessions.count) sessions.")
                            a.addButton(withTitle: String(localized: "Delete All"))
                            a.addButton(withTitle: String(localized: "Cancel"))
                            a.alertStyle = .warning
                            if a.runModal() == .alertFirstButtonReturn {
                                let result = TranscriptStore.deleteAll()
                                retranslateNote = result.failed == 0
                                    ? "✓ " + String(localized: "Deleted \(result.deleted) transcripts.")
                                    : String(localized: "Deleted \(result.deleted) transcripts; \(result.failed) could not be removed.")
                                SessionCatalog.invalidate()
                                Task { await state.refreshLibraryAsync(force: true) }
                            }
                        }
                        .disabled(CaptionSession.shared.isProcessingTranscript || retranslating != nil)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task(id: "\(trimmedQuery)|\(state.sessions.map(\.id))|\(state.sessions.map(\.meta.title))|\(libraryRevision)") {
            await refreshSearch()
        }
        .onReceive(NotificationCenter.default.publisher(for: .syllivraTranscriptLibraryChanged)) { _ in
            libraryRevision += 1
        }
        .sheet(item: $renamingSession) { session in
            SheetShell(title: "Rename Transcript", subtitle: "Only the session name changes. Spoken lines stay unchanged.",
                       width: 480, height: 230, dismissTitle: "Cancel", dismissIsDefaultAction: false) {
                VStack(alignment: .leading, spacing: 12) {
                    TextField("Session name", text: $nameDraft).textFieldStyle(.roundedBorder)
                        .disabled(renameBusy)
                    Text("Up to 80 characters. Leave blank to show the date.")
                        .font(.callout).foregroundStyle(.secondary)
                    if let renameFailure {
                        Label(renameFailure, systemImage: "exclamationmark.triangle").font(.callout)
                            .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                    Button("Save Name") { rename(session) }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(renameBusy || nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).count > 80 || CaptionSession.shared.isProcessingTranscript)
                }.padding(16)
            }
        }
        .sheet(item: $state.transcriptToOpen, onDismiss: { state.transcriptSegmentToReveal = nil }) { s in
            TranscriptViewerSheet(
                session: s,
                initialSegmentIndex: state.transcriptSegmentToReveal)
        }
    }

    private func sessionRow(_ s: SessionRef) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button { state.openTranscript(s) } label: {
                    // Every row the same shape: name (or the date when
                    // unnamed), the date under a name, then size and language.
                    VStack(alignment: .leading, spacing: 2) {
                        let date = s.meta.startedAt.formatted(date: .abbreviated, time: .shortened)
                        Text(verbatim: s.meta.title ?? date)
                            .font(.body.weight(.medium))
                            .lineLimit(1).truncationMode(.tail)
                        if s.meta.title != nil {
                            Text(verbatim: date)
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Text("\(s.meta.lineCount) lines · \(Self.languageName(s.meta.locale))")
                            .font(.callout).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open this transcript")
                Menu {
                    Menu("Export") {
                        Button("SRT") { export(s, "srt") }
                        Button("WebVTT") { export(s, "vtt") }
                        Button("Markdown") { export(s, "md") }
                    }
                    Menu("Translate") {
                        ForEach(state.recentTargetsForMenu, id: \.self) { code in
                            Button(AppLanguage(code: code).displayName) { startRetranslate(s, to: code) }
                        }
                    }
                    .disabled(retranslateProgress != nil || retranslating != nil || CaptionSession.shared.isProcessingTranscript)
                    Button("Rename…") {
                        nameDraft = s.meta.title ?? ""
                        renameFailure = nil
                        renamingSession = s
                    }
                    .disabled(CaptionSession.shared.isRunning || CaptionSession.shared.isProcessingTranscript)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([s.url]) }
                    Divider()
                    Button("Delete…", role: .destructive) {
                        guard retranslating?.id != s.id else { return }
                        let a = NSAlert()
                        a.messageText = String(localized: "Delete this transcript?")
                        a.informativeText = String(localized: "It is removed from this Mac. This cannot be undone.")
                        a.alertStyle = .warning
                        a.addButton(withTitle: String(localized: "Delete"))
                        a.addButton(withTitle: String(localized: "Cancel"))
                        guard a.runModal() == .alertFirstButtonReturn else { return }
                        guard TranscriptStore.delete(s) else {
                            retranslateNote = String(localized: "Could not delete this transcript.")
                            Task { await state.refreshLibraryAsync(force: true) }
                            return
                        }
                        SessionCatalog.invalidate()
                        Task { await state.refreshLibraryAsync(force: true) }
                    }
                    .disabled(retranslating?.id == s.id)
                } label: {
                    Label("Session actions", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 28, minHeight: 28)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Session actions")
            }
            if let p = retranslateProgress, retranslating?.id == s.id {
                TranscriptProgressRow(
                    label: "Translating \(s.meta.startedAt.formatted(date: .abbreviated, time: .shortened))… \(p.done)/\(p.total)",
                    done: p.done, total: p.total,
                    cancel: { Task { await retranslator.cancelAndWait() } })
            }
        }
    }

    /// "en-US" → "English (United States)", in the interface language. A
    /// code the system does not know is shown as stored.
    static func languageName(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: code) ?? code
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespaces)
    }

    private struct SearchHit: Identifiable, Sendable {
        let id: String
        let session: SessionRef
        let seg: Segment
    }

    /// Search runs off the main actor and is restarted by `.task(id:)`, so a
    /// fast typist never makes SwiftUI decode every saved meeting on each
    /// keystroke. The previous results stay visible until the new query has
    /// finished, which keeps the page responsive instead of flashing empty.
    private func refreshSearch() async {
        let q = trimmedQuery
        guard !q.isEmpty else {
            searchHits = []
            isSearching = false
            return
        }

        isSearching = true
        let sessions = state.sessions
        let worker = Task.detached(priority: .userInitiated) {
            Self.search(sessions: sessions, query: q)
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled else { return }
        searchHits = result
        isSearching = false
    }

    nonisolated private static func search(sessions: [SessionRef], query: String) -> [SearchHit] {
        TranscriptStore.search(sessions: sessions, query: query).map { hit in
            SearchHit(id: "\(hit.session.id)#\(hit.segment.i)", session: hit.session, seg: hit.segment)
        }
    }

    private func startRetranslate(_ s: SessionRef, to code: String) {
        guard retranslating == nil, retranslateProgress == nil else { return }
        retranslateNote = nil
        retranslating = s
        Task {
            await retranslator.run(session: s, target: code) { p in
                retranslateProgress = p
            } onFinish: { err in
                retranslateProgress = nil
                retranslating = nil
                if let err {
                    retranslateNote = s.meta.startedAt.formatted(date: .abbreviated, time: .shortened) + ": " + err
                } else {
                    retranslateNote = "✓ " + s.meta.startedAt.formatted(date: .abbreviated, time: .shortened) + ": " + String(localized: "Translated into \(AppLanguage(code: code).displayName).")
                    Task { await state.refreshLibraryAsync(force: true) }
                }
            }
        }
    }

    private func rename(_ session: SessionRef) {
        guard !renameBusy, !CaptionSession.shared.isRunning, !CaptionSession.shared.isProcessingTranscript else { return }
        let title = nameDraft
        renameBusy = true
        Task {
            defer { renameBusy = false }
            do {
                try await TranscriptStore.shared.renameSession(session, title: title)
                await state.refreshLibraryAsync(force: true)
                renamingSession = nil
            } catch {
                renameFailure = error.localizedDescription
            }
        }
    }

    private func exportLibrary(_ format: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Export")
        panel.message = String(localized: "Choose a folder for every saved transcript.")
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        // Off the main actor: this reads, formats and writes every saved
        // session, and a library of a few hundred long meetings would freeze
        // the window for the duration with no way to tell it was working.
        let sessions = state.sessions
        retranslateProgress = Retranslator.Progress(
            done: 0, total: sessions.count, note: String(localized: "Exporting…"))
        Task {
            let r = await Task.detached(priority: .userInitiated) {
                Export.writeLibrary(sessions, format: format, to: dir)
            }.value
            retranslateProgress = nil
            retranslateNote = r.failed == 0
                ? "✓ " + String(localized: "Exported \(r.written) transcripts.")
                : String(localized: "Exported \(r.written); \(r.failed) could not be written.")
            NSWorkspace.shared.activateFileViewerSelecting([dir])
        }
    }

    private func export(_ s: SessionRef, _ kind: String) {
        let segs = TranscriptStore.segments(of: s)
        let text: String
        switch kind {
        case "srt": text = Export.srt(segs)
        case "vtt": text = Export.vtt(segs)
        default: text = Export.markdown(segs, meta: s.meta)
        }
        if let url = Export.write(text, named: "transcript.\(kind)", in: s.url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}

private struct TranscriptProgressRow: View {
    let label: LocalizedStringKey
    let done: Int
    let total: Int
    var cancel: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: Double(done), total: Double(max(total, 1)))
                .accessibilityLabel(Text(label))
            HStack {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let cancel {
                    Button("Cancel", action: cancel).buttonStyle(.bordered)
                }
            }
        }
    }
}

struct TranscriptViewerSheet: View {
    let session: SessionRef
    var initialSegmentIndex: Int? = nil
    @State private var segments: [Segment] = []
    @State private var query = ""
    @State private var reloadRevision = 0
    @State private var readingSize = 13.0
    @FocusState private var searchFocused: Bool

    private var shown: [Segment] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return segments }
        return segments.filter {
            $0.text.localizedCaseInsensitiveContains(q)
                || ($0.tr?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        SheetShell(title: "Transcript — \(session.meta.title ?? session.meta.startedAt.formatted(date: .abbreviated, time: .shortened))",
                   subtitle: "Times count from the session start. Text can be selected and copied.",
                   width: 640, height: 680, minimumSize: CGSize(width: 560, height: 480),
                   headerAccessory: {
                       Menu {
                           ForEach([13.0, 16.0, 20.0, 26.0], id: \.self) { size in
                               Button(String(format: "%.0f pt", size)) { readingSize = size }
                           }
                       } label: {
                           Label("Text size", systemImage: "textformat.size").labelStyle(.iconOnly)
                       }
                       .help("Text size")
                       Button { searchFocused = true } label: {
                           Label("Search", systemImage: "magnifyingglass").labelStyle(.iconOnly)
                       }
                       .keyboardShortcut("f", modifiers: .command)
                       .help("Search")
                       TextField("Search", text: $query)
                           .textFieldStyle(.roundedBorder)
                           .frame(width: 160)
                           .focused($searchFocused)
                   }) {
            ScrollViewReader { proxy in
            List {
                if shown.isEmpty, !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
                ForEach(shown, id: \.i) { seg in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(Export.clock(seg.t0))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            if let label = seg.speakerLabel {
                                Text(verbatim: label).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(seg.text).font(.system(size: readingSize)).textSelection(.enabled)
                            if let tr = seg.tr, !tr.isEmpty {
                                Text(tr).font(.system(size: readingSize)).foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    // Extra air above a turn break — the reader sees the pause.
                    .padding(.top, seg.turn == true ? 12 : 1)
                    .padding(.bottom, 1)
                    .id(seg.i)
                    .listRowBackground(initialSegmentIndex == seg.i
                                       ? Color(nsColor: .findHighlightColor).opacity(0.2) : Color.clear)
                }
            }
            .task(id: "\(session.id)|\(reloadRevision)") {
                // A full read plus a JSON decode per line, off the main actor.
                // The viewer is a sheet the user can leave open, so a long
                // session must not freeze the UI on first open.
                await reload {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    if let initialSegmentIndex, segments.contains(where: { $0.i == initialSegmentIndex }) {
                        proxy.scrollTo(initialSegmentIndex, anchor: .center)
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .syllivraTranscriptLibraryChanged)) { _ in
                reloadRevision += 1
            }
            }
        }
        .presentationSizing(.fitted)
    }

    private func reload(afterContentLoaded: @escaping () async -> Void) async {
        let session = session
        await Self.load(session: session, content: { lines in
            segments = lines
            await afterContentLoaded()
        })
    }

    @MainActor
    static func load(session: SessionRef,
                     content: ([Segment]) async -> Void) async {
        let reading = Task.detached(priority: .userInitiated) { () -> [Segment] in
            TranscriptStore.segments(of: session)
        }
        let loaded = await withTaskCancellationHandler {
            await reading.value
        } onCancel: { reading.cancel() }
        guard !Task.isCancelled else { return }
        await content(loaded)
    }
}
