import AppKit
import SwiftUI

/// Everything this app has recorded, as a list + detail pane: the saved
/// sessions (or, while searching, the lines that match) on the left, the
/// selected transcript on the right with its export, rename and delete.
struct TranscriptsPane: View {
    @Bindable var state: AppState
    @State private var selectedID: String?
    /// Cross-session search. Non-empty replaces the session list with the
    /// matching lines.
    @State private var query = ""
    @State private var hits: [TranscriptSearchHit] = []
    @State private var isSearching = false
    /// Export All's progress while it writes every session.
    @State private var exportProgress: (done: Int, total: Int)?
    /// The outcome of the last library action, under the list.
    @State private var note: (text: String, tone: Tone)?
    @State private var libraryRevision = 0
    @Environment(\.modalCenter) private var modals
    @Environment(\.kitTheme) private var theme

    static let listWidth: CGFloat = 320

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private var selected: SessionRef? {
        state.sessions.first { $0.id == selectedID } ?? state.sessions.first
    }

    var body: some View {
        Group {
            if state.sessions.isEmpty {
                PaneHeader(String(localized: "Transcripts"))
                empty
            } else {
                PaneHeader(String(localized: "Transcripts")) { libraryActions }
                HStack(spacing: 0) {
                    list
                        .frame(width: Self.listWidth)
                    Rectangle().fill(theme.borderMuted).frame(width: KitMetrics.hair)
                    if let selected {
                        TranscriptDetail(session: selected, query: trimmedQuery,
                                         reveal: state.transcriptSegmentToReveal,
                                         revision: libraryRevision,
                                         onDeleted: { deleted(selected, ok: $0) })
                            .id(selected.id)
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .task { await state.refreshLibraryAsync() }
        .task(id: "\(trimmedQuery)|\(state.sessions.map(\.id))|\(state.sessions.map(\.meta.title))|\(libraryRevision)") {
            await refreshSearch()
        }
        .onReceive(NotificationCenter.default.publisher(for: .syllivraTranscriptLibraryChanged)) { _ in
            libraryRevision += 1
        }
        .onChange(of: state.transcriptToOpen?.id, initial: true) { _, id in
            guard let id else { return }
            selectedID = id
            state.transcriptToOpen = nil
        }
    }

    // MARK: Empty

    private var empty: some View {
        EmptyState(symbol: "text.document",
                   title: String(localized: "No transcripts yet"),
                   line: state.saveTranscript
                       ? String(localized: "Each captioned session appears here")
                       : String(localized: "Turn on saving and each captioned session appears here")) {
            if !state.saveTranscript {
                KitButton(String(localized: "Save transcripts"), kind: .primary) { state.saveTranscript = true }
            }
        }
    }

    // MARK: List

    private var list: some View {
        VStack(spacing: 0) {
            KitSearchField(label: String(localized: "Search transcripts"), text: $query)
                .padding([.horizontal, .top], KitMetrics.edge)
                .padding(.bottom, KitSpace.s)
            KitScrollView {
                LazyVStack(spacing: KitSpace.xxs) {
                    if trimmedQuery.isEmpty {
                        ForEach(state.sessions, id: \.id) { session in
                            KitListItem(title: Self.title(session), meta: Self.meta(session),
                                        time: Self.time(session.meta.startedAt),
                                        selected: session.id == selected?.id,
                                        step: { move($0) }) {
                                state.transcriptSegmentToReveal = nil
                                selectedID = session.id
                            }
                        }
                    } else {
                        searchResults
                    }
                }
                .padding(.horizontal, KitMetrics.edge)
                .padding(.bottom, KitMetrics.edge)
            }
            if let p = exportProgress {
                KitProgress(fraction: Double(p.done) / Double(max(p.total, 1)),
                            label: String(localized: "Exporting transcripts"),
                            display: "\(p.done)/\(p.total)")
                    .padding(KitMetrics.edge)
            } else if let note {
                KitNote(note.text, tone: note.tone)
                    .padding(.horizontal, KitSpace.s)
            }
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        if isSearching && hits.isEmpty {
            KitGroupLabel(String(localized: "Searching…"))
        } else if hits.isEmpty {
            KitGroupLabel(String(localized: "No matches"))
        } else {
            KitGroupLabel(String(localized: "\(hits.count) matches"))
            ForEach(hits) { hit in
                KitListItem(title: hit.segment.text, meta: Self.title(hit.session),
                            time: Self.clock(hit.segment.t0),
                            selected: hit.session.id == selected?.id
                                && state.transcriptSegmentToReveal == hit.segment.i) {
                    state.transcriptSegmentToReveal = hit.segment.i
                    selectedID = hit.session.id
                }
            }
        }
    }

    /// ↑/↓ on a focused item: the next or previous session.
    private func move(_ by: Int) {
        let ids = state.sessions.map(\.id)
        guard let current = selected.flatMap({ ids.firstIndex(of: $0.id) }) else { return }
        selectedID = ids[min(ids.count - 1, max(0, current - by))]
    }

    // MARK: Library actions

    @ViewBuilder
    private var libraryActions: some View {
        KitMenuButton("square.and.arrow.up", label: String(localized: "Export all")) {
            [KitMenuItem(String(localized: "Export all as text…")) { exportLibrary("txt") },
             KitMenuItem(String(localized: "Export all as SRT…")) { exportLibrary("srt") }]
        }
        .disabled(exportProgress != nil)
        KitMenuButton("ellipsis", label: String(localized: "More")) {
            [KitMenuItem(String(localized: "Delete all…"), destructive: true) { confirmDeleteAll() }]
        }
        .disabled(exportProgress != nil)
    }

    private func confirmDeleteAll() {
        let count = state.sessions.count
        modals?.confirm(Confirmation(
            title: String(localized: "Delete all transcripts?"),
            line: String(localized: "Removes \(count) sessions from this Mac."),
            action: String(localized: "Delete all"),
            perform: {
                let result = TranscriptStore.deleteAll()
                note = Self.deletionNote(result)
                SessionCatalog.invalidate()
                Task { await state.refreshLibraryAsync(force: true) }
            }))
    }

    private func deleted(_ session: SessionRef, ok: Bool) {
        if !ok { note = (String(localized: "Could not delete this transcript."), .warning) }
        let ids = state.sessions.map(\.id)
        if let index = ids.firstIndex(of: session.id) {
            let rest = ids.filter { $0 != session.id }
            selectedID = rest.isEmpty ? nil : rest[min(index, rest.count - 1)]
        }
        Task { await state.refreshLibraryAsync(force: true) }
    }

    static func deletionNote(_ result: (deleted: Int, failed: Int)) -> (text: String, tone: Tone) {
        result.failed == 0
            ? (String(localized: "Deleted \(result.deleted) transcripts."), .neutral)
            : (String(localized: "Deleted \(result.deleted) transcripts; \(result.failed) could not be removed."), .warning)
    }

    private func exportLibrary(_ format: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Export")
        panel.message = String(localized: "Choose a folder for every saved transcript.")
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        // Off the main actor: this reads, formats and writes every session.
        let sessions = state.sessions
        exportProgress = (0, sessions.count)
        Task {
            let r = await Task.detached(priority: .userInitiated) {
                Export.writeLibrary(sessions, format: format, to: dir)
            }.value
            exportProgress = nil
            note = r.failed == 0
                ? (String(localized: "Exported \(r.written) transcripts."), .neutral)
                : (String(localized: "Exported \(r.written); \(r.failed) could not be written."), .warning)
            NSWorkspace.shared.activateFileViewerSelecting([dir])
        }
    }

    // MARK: Search

    /// Search runs off the main actor and is restarted by `.task(id:)`, so a
    /// fast typist never decodes every saved meeting on each keystroke. The
    /// previous results stay until the new ones are in.
    private func refreshSearch() async {
        let q = trimmedQuery
        guard !q.isEmpty else {
            hits = []
            isSearching = false
            return
        }
        isSearching = true
        let sessions = state.sessions
        let worker = Task.detached(priority: .userInitiated) {
            TranscriptStore.search(sessions: sessions, query: q).map {
                TranscriptSearchHit(session: $0.session, segment: $0.segment)
            }
        }
        let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled else { return }
        hits = result
        isSearching = false
    }

    // MARK: Text

    static func title(_ s: SessionRef) -> String {
        s.meta.title ?? s.meta.startedAt.formatted(date: .abbreviated, time: .shortened)
    }

    /// "42 lines · English → German".
    static func meta(_ s: SessionRef) -> String {
        var languages = languageName(s.meta.locale)
        if let target = s.meta.translateTo { languages += " → " + languageName(target) }
        return String(localized: "\(s.meta.lineCount) lines · \(languages)")
    }

    /// The time for today, otherwise the date.
    static func time(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day().month(.abbreviated))
    }

    /// "en-US" → "English (United States)", in the interface language. A
    /// code the system does not know is shown as stored.
    static func languageName(_ code: String) -> String {
        let interface = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
        return interface.localizedString(forIdentifier: code) ?? code
    }

    /// Seconds from the session start as "04:12", or "1:04:12" past an hour.
    static func clock(_ seconds: Double) -> String {
        let t = max(0, Int(seconds.isFinite ? seconds : 0))
        return t >= 3600
            ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
            : String(format: "%02d:%02d", t / 60, t % 60)
    }
}

struct TranscriptSearchHit: Identifiable, Sendable {
    let session: SessionRef
    let segment: Segment
    var id: String { "\(session.id)#\(segment.i)" }
}

// MARK: - Detail

/// One transcript: its title and facts, its actions, and every line with
/// its time and translation.
struct TranscriptDetail: View {
    let session: SessionRef
    /// The list's search: matching lines are marked.
    let query: String
    /// A line to scroll to and mark (opened from a search hit).
    let reveal: Int?
    let revision: Int
    /// After a delete; false when the files could not be removed.
    let onDeleted: (Bool) -> Void

    @State private var segments: [Segment] = []
    @State private var loaded = false
    @State private var readingSize: CGFloat = 14
    @Environment(\.modalCenter) private var modals
    @Environment(\.kitTheme) private var theme

    static let readingSizes: [CGFloat] = [14, 16, 20, 26]
    static let padding: CGFloat = 24

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding([.horizontal, .top], Self.padding)
                .padding(.bottom, KitSpace.l)
            ScrollViewReader { proxy in
                KitScrollView {
                    LazyVStack(alignment: .leading, spacing: KitSpace.l) {
                        ForEach(segments, id: \.i) { segment in
                            line(segment).id(segment.i)
                        }
                        if loaded && segments.isEmpty {
                            Text(verbatim: String(localized: "This session has no lines."))
                                .kitType(.description).foregroundStyle(theme.textMuted)
                        }
                    }
                    .padding(.horizontal, Self.padding)
                    .padding(.bottom, Self.padding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: reveal, initial: false) { _, target in scroll(proxy, to: target) }
                .task(id: "\(session.id)|\(revision)") {
                    await Self.load(session: session) { segments = $0 }
                    loaded = true
                    await Task.yield()
                    scroll(proxy, to: reveal)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Decodes the session off the main actor, then hands its lines over.
    static func load(session: SessionRef, content: @MainActor ([Segment]) -> Void) async {
        let lines = await Task.detached(priority: .userInitiated) {
            TranscriptStore.segments(of: session)
        }.value
        content(lines)
    }

    private func scroll(_ proxy: ScrollViewProxy, to index: Int?) {
        guard let index, segments.contains(where: { $0.i == index }) else { return }
        proxy.scrollTo(index, anchor: .center)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: KitSpace.s) {
            VStack(alignment: .leading, spacing: KitSpace.xs) {
                Text(verbatim: TranscriptsPane.title(session))
                    .kitType(.display)
                    .foregroundStyle(theme.textBase)
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: facts)
                    .kitType(TypeRole.description.tabularFigures)
                    .foregroundStyle(theme.textMuted)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: KitSpace.l)
            HStack(spacing: KitSpace.xs) {
                KitMenuButton("textformat.size", label: String(localized: "Text size")) {
                    Self.readingSizes.map { size in
                        KitMenuItem(String(localized: "\(Int(size)) pt"), checked: size == readingSize) {
                            readingSize = size
                        }
                    }
                }
                KitMenuButton("square.and.arrow.up", label: String(localized: "Export")) {
                    [KitMenuItem(String(localized: "Plain text (.txt)")) { export("txt") },
                     KitMenuItem(String(localized: "Subtitles (.srt)")) { export("srt") }]
                }
                KitMenuButton("ellipsis", label: String(localized: "More")) {
                    [KitMenuItem(String(localized: "Rename…"), enabled: !CaptionSession.shared.isRunning) {
                        modals?.present(.rename(RenameDraft(session: session)))
                     },
                     KitMenuItem(String(localized: "Show in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([session.url])
                     },
                     KitMenuItem(String(localized: "Delete…"), destructive: true) { confirmDelete() }]
                }
            }
            .padding(.trailing, -KitSpace.xs)
        }
    }

    /// "12 Dec 2026 at 14:05 · 38 min · English → German".
    private var facts: String {
        var parts = [session.meta.startedAt.formatted(date: .abbreviated, time: .shortened)]
        if let end = session.meta.endedAt {
            let minutes = max(1, Int((end.timeIntervalSince(session.meta.startedAt) / 60).rounded()))
            parts.append(String(localized: "\(minutes) min"))
        }
        parts.append(TranscriptsPane.meta(session))
        return parts.joined(separator: " · ")
    }

    private func line(_ segment: Segment) -> some View {
        let marked = segment.i == reveal || (!query.isEmpty && matches(segment))
        let role = TypeRole(size: readingSize, weight: TypeRole.body.weight,
                            lineHeight: (readingSize * 1.5).rounded(), tracking: 0)
        return VStack(alignment: .leading, spacing: KitSpace.xs) {
            HStack(spacing: KitSpace.s) {
                Text(verbatim: TranscriptsPane.clock(segment.t0))
                    .kitType(TypeRole.meta.tabularFigures)
                    .foregroundStyle(theme.textFaint)
                if let label = segment.speakerLabel {
                    Text(verbatim: label)
                        .kitType(TypeRole.meta)
                        .foregroundStyle(speakerColor(segment))
                }
            }
            Text(verbatim: segment.text)
                .kitType(role)
                .foregroundStyle(theme.textBase)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let tr = segment.tr, !tr.isEmpty {
                Text(verbatim: tr)
                    .kitType(role)
                    .foregroundStyle(theme.textMuted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // A turn break reads as a pause.
        .padding(.top, segment.turn == true ? KitSpace.s : 0)
        .padding(.horizontal, marked ? KitSpace.s : 0)
        .padding(.vertical, marked ? KitSpace.xs : 0)
        .background {
            if marked { RoundedRectangle(cornerRadius: KitRadius.md, style: .continuous).fill(theme.layer01) }
        }
        .padding(.horizontal, marked ? -KitSpace.s : 0)
        .accessibilityElement(children: .combine)
    }

    /// The speaker's hue, as in the bubble; overlapping voices stay quiet.
    private func speakerColor(_ segment: Segment) -> KitColor {
        guard let speaker = segment.speaker, segment.overlappingSpeech != true else { return theme.textMuted }
        return theme.speakerHue(speaker.paletteIndex)
    }

    private func matches(_ segment: Segment) -> Bool {
        segment.text.localizedCaseInsensitiveContains(query)
            || (segment.tr?.localizedCaseInsensitiveContains(query) ?? false)
    }

    private func export(_ kind: String) {
        let srt = kind == "srt"
        let text = srt ? Export.srt(segments) : Export.txt(segments, meta: session.meta)
        if let url = Export.write(text, named: "transcript.\(srt ? "srt" : "txt")", in: session.url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func confirmDelete() {
        let session = session
        modals?.confirm(Confirmation(
            title: String(localized: "Delete this transcript?"),
            line: String(localized: "It is removed from this Mac."),
            action: String(localized: "Delete"),
            perform: {
                let ok = TranscriptStore.delete(session)
                if ok { SessionCatalog.invalidate() }
                onDeleted(ok)
            }))
    }
}
