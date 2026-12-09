import AppKit
import Foundation

extension Notification.Name {
    /// Posted after the saved-session catalog changes so an open Settings
    /// window can refresh only the transcript list, without coupling the
    /// transcript store to a particular view.
    static let syllivraTranscriptLibraryChanged = Notification.Name("SyllivraTranscriptLibraryChanged")
}

private struct TranscriptFileStamp: Equatable {
    let modified: Date
    let size: Int
}

#if SYLLIVRA_TEST_HOOKS
/// A disposable library for one test, addressed per task.
///
/// The retention policy deletes real directories and takes its age from each
/// session's own start date, so a test that wants to prove the policy deletes
/// an old session has to *make* an old one — which against the real library
/// means calling the sweep on a developer's or a user's actual transcripts. That
/// is not a risk a test may take: the oldest thing in someone's library is
/// usually the only record of a conversation nobody else kept.
///
/// A task local rather than a stored property, because several suites write
/// transcripts and they run in parallel: a process-wide switch hands whichever
/// suite set it last the *other* suite's directory, and the failures that
/// produces look like transcript corruption.
enum TranscriptTestLibrary {
    private static let scopedDirectory = TaskLocal<URL?>(wrappedValue: nil)
    @TaskLocal static var afterSegmentLineForTests: (@Sendable (Int) -> Void)? = nil

    /// The library this task is using, or nil for the real one.
    static var sessionsDir: URL? { scopedDirectory.wrappedValue }

    /// A forgotten task-local must never send a test to the person's library.
    static var unscopedDirectory: URL? {
        guard ProcessInfo.processInfo.processName == "swiftpm-testing-helper" else { return nil }
        return FileManager.default.temporaryDirectory.appendingPathComponent(
            "syllivra-unscoped-tests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }

    /// Create a throwaway library, run `body` against it, and remove it.
    static func withTemporaryDirectory<T>(
        _ body: (URL) async throws -> T) async throws -> T {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("syllivra-transcript-tests-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        return try await scopedDirectory.withValue(dir) { try await body(dir) }
    }
}
#endif

/// Metadata decoding is cheap for a small library, but the settings window can
/// ask for the same catalog repeatedly while a recording is being closed. Keep
/// decoded `meta.json` values keyed by a file stamp so a forced refresh still
/// notices edits without rereading unchanged files.
private final class TranscriptListCache: @unchecked Sendable {
    struct Entry {
        let stamp: TranscriptFileStamp
        let session: SessionRef
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func snapshot(names: [String], directory: URL, load: (String) -> SessionRef?) -> [SessionRef] {
        lock.lock()
        defer { lock.unlock() }

        var result: [SessionRef] = []
        var currentKeys = Set<String>()
        result.reserveCapacity(names.count)
        for name in names {
            let url = directory.appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent("meta.json")
            let key = url.deletingLastPathComponent().path
            currentKeys.insert(key)
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            guard let attributes,
                  let modified = attributes[.modificationDate] as? Date else {
                entries.removeValue(forKey: key)
                continue
            }
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            let stamp = TranscriptFileStamp(modified: modified, size: size)
            if let cached = entries[key], cached.stamp == stamp {
                result.append(cached.session)
            } else if let session = load(name) {
                entries[key] = Entry(stamp: stamp, session: session)
                result.append(session)
            } else {
                entries.removeValue(forKey: key)
            }
        }

        entries = entries.filter { currentKeys.contains($0.key) }
        return result
    }

    func remove(_ name: String) {
        lock.lock()
        entries.removeValue(forKey: TranscriptStore.sessionsDir.appendingPathComponent(name).path)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        entries.removeAll(keepingCapacity: true)
        lock.unlock()
    }
}

/// One committed line of a meeting.
struct Segment: Codable, Sendable {
    var i: Int
    var t0: Double            // seconds from session start
    var t1: Double
    var text: String
    var loc: String           // BCP-47 source locale
    var tr: String?           // translation, when enabled
    var trLoc: String?        // never set without a non-empty `tr`
    var words: [TimedWord]?
    /// A turn break in the audio clock. Optional so sessions written before
    /// the field decode unchanged.
    var turn: Bool? = nil
    /// Anonymous session-local voice id. Old speaker-* metadata still round-
    /// trips, but only new voice-* evidence is displayed as speaker labels.
    var speaker: String? = nil
    var overlappingSpeech: Bool? = nil

    private enum CodingKeys: String, CodingKey {
        case i, t0, t1, text, loc, tr, trLoc, words, turn, speaker, overlappingSpeech
    }

    init(i: Int, t0: Double, t1: Double, text: String, loc: String,
         tr: String? = nil, trLoc: String? = nil, words: [TimedWord]? = nil,
         turn: Bool? = nil, speaker: String? = nil, overlappingSpeech: Bool? = nil) {
        self.i = i
        self.t0 = t0
        self.t1 = t1
        self.text = text
        self.loc = loc
        self.tr = tr
        self.trLoc = tr?.isEmpty == false ? trLoc : nil
        self.words = words
        self.turn = turn
        self.speaker = speaker
        self.overlappingSpeech = overlappingSpeech
    }

    var speakerLabel: String? {
        CaptionSpeakerAnnotation.label(speaker: speaker, overlapping: overlappingSpeech == true)
    }

    /// A late translation. An empty one leaves no language behind.
    mutating func setTranslation(_ tr: String, language: String) {
        self.tr = tr
        trLoc = tr.isEmpty ? nil : language
    }
}

extension Segment {
    /// `i`, `t0`, `t1`, `text` and `loc` are what make a line a segment rather
    /// than a patch; everything else is optional on disk.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(i: try c.decode(Int.self, forKey: .i),
                  t0: try c.decode(Double.self, forKey: .t0),
                  t1: try c.decode(Double.self, forKey: .t1),
                  text: try c.decode(String.self, forKey: .text),
                  loc: try c.decode(String.self, forKey: .loc),
                  tr: try c.decodeIfPresent(String.self, forKey: .tr),
                  trLoc: try c.decodeIfPresent(String.self, forKey: .trLoc),
                  words: try c.decodeIfPresent([TimedWord].self, forKey: .words),
                  turn: try c.decodeIfPresent(Bool.self, forKey: .turn),
                  speaker: try c.decodeIfPresent(String.self, forKey: .speaker),
                  overlappingSpeech: try c.decodeIfPresent(Bool.self, forKey: .overlappingSpeech))
    }
}

struct SessionMeta: Codable, Sendable {
    var v = 1                 // schema version — cheap now, priceless later
    var id: String
    var startedAt: Date
    var endedAt: Date?
    var locale: String
    var translateTo: String?
    var lineCount: Int = 0
    var title: String? = nil

    private enum CodingKeys: String, CodingKey {
        case v, id, startedAt, endedAt, locale, translateTo, lineCount, title
    }
}

extension SessionMeta {
    /// A `meta.json` without `v` or `lineCount` is still a session: the count is
    /// only a hint, and the version was 1 before the field existed.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(v: try c.decodeIfPresent(Int.self, forKey: .v) ?? 1,
                  id: try c.decode(String.self, forKey: .id),
                  startedAt: try c.decode(Date.self, forKey: .startedAt),
                  endedAt: try c.decodeIfPresent(Date.self, forKey: .endedAt),
                  locale: try c.decode(String.self, forKey: .locale),
                  translateTo: try c.decodeIfPresent(String.self, forKey: .translateTo),
                  lineCount: try c.decodeIfPresent(Int.self, forKey: .lineCount) ?? 0,
                  title: try c.decodeIfPresent(String.self, forKey: .title))
    }
}

/// A saved session on disk, as listed in the menu.
struct SessionRef: Sendable, Identifiable {
    let id: String
    let url: URL
    let meta: SessionMeta
}

/// Writes meeting transcripts to disk, one directory per Start→Stop cycle.
///
/// Two decisions worth stating:
///   - **Finals only.** Volatile results are cumulative *since the last final* —
///     one observed volatile spanned four sentences and 15 seconds. Persisting
///     them would duplicate whole paragraphs. Consecutive finals are already
///     non-overlapping and monotonic, so appending them needs no de-duplication.
///   - **One session per Start→Stop.** The analyzer's audio clock restarts at
///     zero each time, so carrying an offset across restarts would be a silent
///     correctness tax for very little gain.
///
/// Recording is opt-in and off by default: live captions are ephemeral, a
/// transcript is a durable record of a conversation other people were part of.
actor TranscriptStore {
    struct RecordedSegment: Sendable {
        let session: URL
        let index: Int
    }

    private struct TranslationUpdate: Codable {
        let translationFor: Int
        let tr: String
        let trLoc: String
    }
    private struct SpeakerUpdate: Codable {
        let speakerFor: Int
        let speaker: String?
        let overlappingSpeech: Bool
    }
    static let shared = TranscriptStore()
    private static let listCache = TranscriptListCache()

    /// `~/Library/Application Support/de.aiity.saiity`
    static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        return base.appendingPathComponent("de.aiity.saiity", isDirectory: true)
    }

    #if SYLLIVRA_TEST_HOOKS
    /// Process-wide variant of `TranscriptTestLibrary.sessionsDir`, for a test
    /// that cannot wrap its work in the task-local form. A stored switch shared
    /// by suites that run in parallel is a race, so prefer the task local; this
    /// exists because the quiet-shutdown suite needs the switch to cover work it
    /// dispatches itself.
    nonisolated(unsafe) static var sessionsDirOverride: URL?
    #endif
    static var sessionsDir: URL {
        #if SYLLIVRA_TEST_HOOKS
        if let scoped = TranscriptTestLibrary.sessionsDir { return scoped }
        if let processWide = sessionsDirOverride { return processWide }
        if let unscoped = TranscriptTestLibrary.unscopedDirectory { return unscoped }
        // Route layout previews before launch retention can touch real sessions.
        if let capture = SelfCapture.directory,
           ProcessInfo.processInfo.environment["SYLLIVRA_CAPTURE_TRANSCRIPTS"] == "1" {
            return capture.appendingPathComponent("fixture-sessions", isDirectory: true)
        }
        #endif
        return root.appendingPathComponent("Sessions", isDirectory: true)
    }

    private var handle: FileHandle?
    private var dir: URL?
    private var meta: SessionMeta?
    private var index = 0
    /// The last write to the open file threw, so it may end mid-line.
    private var tornTail = false
    /// One encoder for the life of the store. An actor-isolated stored property
    /// is the only kind that is safe to reuse: no other thread can touch it.
    private let encoder = JSONEncoder()

    var isRecording: Bool { handle != nil }
    var currentLineCount: Int { index }

    #if SYLLIVRA_TEST_HOOKS
    /// The directory of the session being written, straight from the store. A
    /// test must not reach this by listing `sessionsDir` and taking `[0]` — that
    /// is a different answer the moment anything else writes into the same
    /// directory.
    var currentSessionRefForTests: URL? { dir }
    #endif

    // MARK: - Lifecycle

    func begin(locale: String, translateTo: String?) throws {
        try end()

        // POSIX locale is mandatory: otherwise a user on a non-Gregorian
        // calendar gets directory names that do not sort chronologically.
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd'T'HHmmss"
        let started = Date()
        var id = fmt.string(from: started)

        var d = Self.sessionsDir.appendingPathComponent(id, isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: d.path) {
            id = "\(fmt.string(from: started))-\(n)"
            d = Self.sessionsDir.appendingPathComponent(id, isDirectory: true)
            n += 1
        }
        // 0700 applies to every level created, not just the leaf.
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])

        let segs = d.appendingPathComponent("segments.jsonl")
        FileManager.default.createFile(atPath: segs.path, contents: nil,
                                       attributes: [.posixPermissions: 0o600])
        handle = try FileHandle(forWritingTo: segs)
        dir = d
        index = 0
        tornTail = false
        meta = SessionMeta(id: id, startedAt: started, endedAt: nil,
                           locale: locale, translateTo: translateTo)
        try writeMeta()
    }

    /// Appends one committed line. O(1) — a single write to a long-lived handle,
    /// so a two-hour meeting costs nothing per line.
    @discardableResult
    func append(_ chunk: TranscriptChunk, locale: String,
                translation: String?, translateTo: String?,
                turn: Bool = false) throws -> RecordedSegment? {
        guard let handle, let directory = dir else { return nil }
        let recorded = RecordedSegment(session: directory, index: index)
        let seg = Segment(i: index, t0: chunk.start, t1: chunk.end,
                          text: chunk.text, loc: locale,
                          tr: translation, trLoc: translateTo,
                          words: chunk.words.isEmpty ? nil : chunk.words,
                          turn: turn ? true : nil)
        var data = try encoder.encode(seg)
        data.append(0x0A)
        if tornTail { data.insert(0x0A, at: 0) }
        do {
            try handle.write(contentsOf: data)
            tornTail = false
        } catch {
            failRecording()
            throw error
        }
        index += 1
        meta?.lineCount = index
        if meta?.locale == Self.unknownLocale, locale != Self.unknownLocale, !locale.isEmpty {
            meta?.locale = locale
        }
        // Keep the session listing roughly honest even if the app never gets a
        // clean shutdown; a full rewrite per line would be wasteful.
        if index % 20 == 0 {
            do {
                try writeMeta()
            } catch {
                failRecording()
                throw error
            }
        }
        return recorded
    }

    /// Source rows are already durable. A late translation only appends a patch
    /// for that exact session and row, including after recording has closed.
    func appendTranslation(_ text: String, to recorded: RecordedSegment, target: String) throws {
        try appendUpdate(TranslationUpdate(translationFor: recorded.index, tr: text, trLoc: target), to: recorded)
    }

    func appendSpeaker(_ annotation: CaptionSpeakerAnnotation, to recorded: RecordedSegment) throws {
        try appendUpdate(SpeakerUpdate(speakerFor: recorded.index, speaker: annotation.speaker,
                                      overlappingSpeech: annotation.overlapping), to: recorded)
    }

    private func appendUpdate<T: Encodable>(_ update: T, to recorded: RecordedSegment) throws {
        let file = recorded.session.appendingPathComponent("segments.jsonl")
        guard recorded.session.deletingLastPathComponent().standardizedFileURL == Self.sessionsDir.standardizedFileURL,
              FileManager.default.fileExists(atPath: file.path) else { return }
        var data = try encoder.encode(update)
        data.append(0x0A)
        if dir == recorded.session, let handle {
            if tornTail { data.insert(0x0A, at: 0) }
            do {
                try handle.write(contentsOf: data)
                tornTail = false
            } catch {
                tornTail = true
                throw error
            }
        } else {
            try Self.appendLine(data, to: file)
        }
        NotificationCenter.default.post(name: .syllivraTranscriptLibraryChanged, object: nil)
    }

    /// Append one finished line to a closed session's file. A file whose last
    /// write was cut short does not end in a newline, and a line written
    /// straight after it would be glued onto the fragment and lost with it.
    nonisolated static func appendLine(_ line: Data, to file: URL) throws {
        let patch = try FileHandle(forUpdating: file)
        defer { try? patch.close() }
        let end = try patch.seekToEnd()
        var data = line
        if end > 0 {
            try patch.seek(toOffset: end - 1)
            if try patch.read(upToCount: 1) != Data([0x0A]) { data.insert(0x0A, at: 0) }
        }
        try patch.write(contentsOf: data)
    }

    func end() throws {
        guard let activeHandle = handle else { return }
        handle = nil
        var failure: Error?
        do { try activeHandle.close() } catch { failure = error }
        handle = nil
        meta?.endedAt = Date()
        do { try writeMeta() } catch { failure = failure ?? error }
        dir = nil
        meta = nil
        if let failure { throw failure }
    }

    /// A failed append must not leave the UI believing recording continues.
    /// Close the handle and finish the metadata best-effort so the lines that
    /// did reach disk remain a readable, bounded session.
    private func failRecording() {
        try? handle?.close()
        handle = nil
        meta?.endedAt = Date()
        try? writeMeta()
        dir = nil
        meta = nil
    }

    /// meta.json is small and rewritten rarely, so an atomic replace is cheap —
    /// and a torn write here would cost the whole session listing.
    private func writeMeta() throws {
        guard let dir, let meta else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let data = try enc.encode(meta)
        try data.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: dir.appendingPathComponent("meta.json").path)
    }

    // MARK: - Reading back

    nonisolated static func list(in directory: URL = sessionsDir) -> [SessionRef] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else {
            listCache.removeAll()
            return []
        }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let sessionsDirectory = directory
        let sessions = listCache.snapshot(names: names.sorted(by: >), directory: directory) { name in
            let d = sessionsDirectory.appendingPathComponent(name, isDirectory: true)
            guard let data = try? Data(contentsOf: d.appendingPathComponent("meta.json")),
                  let m = try? dec.decode(SessionMeta.self, from: data) else { return nil }
            return SessionRef(id: name, url: d, meta: m)
        }
        // Newest first by the session's own clock. The directory name is local
        // time, so it folds back an hour when daylight saving ends, and `-10`
        // sorts before `-2` as text. Equal starts keep the order of the names.
        return sessions.enumerated().sorted { lhs, rhs in
            let a = lhs.element, b = rhs.element
            if a.meta.startedAt != b.meta.startedAt { return a.meta.startedAt > b.meta.startedAt }
            let x = idOrder(a.id), y = idOrder(b.id)
            if x.stem != y.stem { return x.stem > y.stem }
            if x.serial != y.serial { return x.serial > y.serial }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// `2026-12-09T101010` or `2026-12-09T101010-2`: the second of a pair of
    /// sessions started in the same second is the later one, and `-10` the
    /// later of `-9`.
    nonisolated private static func idOrder(_ id: String) -> (stem: Substring, serial: Int) {
        if let dash = id.lastIndex(of: "-"), id.distance(from: id.startIndex, to: dash) > 10,
           let serial = Int(id[id.index(after: dash)...]) {
            return (id[..<dash], serial)
        }
        return (id[...], 1)
    }

    /// A session's language before any line has been identified.
    nonisolated static let unknownLocale = "auto"

    /// The first identified line language, or unknown.
    nonisolated static func sessionLocale(of segments: [Segment]) -> String {
        segments.first { $0.loc != unknownLocale && !$0.loc.isEmpty }?.loc ?? unknownLocale
    }

    /// Save an in-memory transcript as a normal library session. This is used
    /// by the subtitle bubble's Save action, so saving does not create an
    /// export file or require persistent recording to have been enabled.
    nonisolated static func saveSession(_ segments: [Segment], locale: String,
                                        translateTo: String?, startedAt: Date = Date(),
                                        in library: URL = sessionsDir) throws -> SessionRef {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd'T'HHmmss"
        let stamp = fmt.string(from: startedAt)
        var id = stamp
        var directory = library.appendingPathComponent(id, isDirectory: true)
        var suffix = 2
        while FileManager.default.fileExists(atPath: directory.path) {
            id = "\(stamp)-\(suffix)"
            directory = library.appendingPathComponent(id, isDirectory: true)
            suffix += 1
        }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let meta = SessionMeta(id: id, startedAt: startedAt, endedAt: Date(),
                               locale: locale, translateTo: translateTo,
                               lineCount: segments.count)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(meta).write(to: directory.appendingPathComponent("meta.json"),
                                       options: .atomic)

        var lines = Data()
        let segmentEncoder = JSONEncoder()
        for segment in segments {
            lines.append(try segmentEncoder.encode(segment))
            lines.append(0x0A)
        }
        try lines.write(to: directory.appendingPathComponent("segments.jsonl"), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: directory.appendingPathComponent("meta.json").path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: directory.appendingPathComponent("segments.jsonl").path)
        listCache.removeAll()
        return SessionRef(id: id, url: directory, meta: meta)
    }



    nonisolated static func search(sessions: [SessionRef], query: String,
                                  cache: SegmentCache = .shared) -> [(session: SessionRef, segment: Segment)] {
        guard !query.isEmpty, !Task.isCancelled else { return [] }
        var hits: [(session: SessionRef, segment: Segment)] = []
        for session in sessions {
            guard !Task.isCancelled else { return [] }
            for segment in segments(of: session, cache: cache, evictExisting: false) {
                guard !Task.isCancelled else { return [] }
                if segment.text.localizedCaseInsensitiveContains(query)
                    || (segment.tr?.localizedCaseInsensitiveContains(query) ?? false) {
                    hits.append((session: session, segment: segment))
                }
            }
        }
        return Task.isCancelled ? [] : hits
    }

    nonisolated static func segments(of session: SessionRef, cache: SegmentCache = .shared,
                                    evictExisting: Bool = true) -> [Segment] {
        guard !Task.isCancelled else { return [] }
        let url = session.url.appendingPathComponent("segments.jsonl")
        // Cached on (path, mtime, size). Searching across sessions calls this
        // for every session on every keystroke, and each call was a full file
        // read plus a JSON decode per line — fine for a handful of sessions,
        // quadratic-feeling by a few hundred. The stamp means an edited or
        // still-recording file is re-read rather than served stale.
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            cache.invalidate(path: url.path)
            return []
        }
        let stamp = SegmentCache.Stamp(
            modified: (attrs[.modificationDate] as? Date) ?? .distantPast,
            size: (attrs[.size] as? Int) ?? 0)
        if let hit = cache.value(for: url.path, stamp: stamp) { return hit }
        cache.invalidate(path: url.path)

        guard !Task.isCancelled else { return [] }
        guard let data = try? Data(contentsOf: url) else {
            cache.invalidate(path: url.path)
            return []
        }
        let segs = segments(from: data, checkingCancellation: true)
        guard !Task.isCancelled else { return [] }
        cache.store(segs, for: url.path, stamp: stamp, evictExisting: evictExisting)
        return segs
    }

    /// Decode a captured file without a second disk read or a cached generation.
    ///
    /// Line by line, on bytes: a crash or a full disk can leave the last line
    /// cut short, even in the middle of a UTF-8 sequence, and that line is all
    /// the damage there is. Every other line still counts.
    nonisolated static func segments(from data: Data, checkingCancellation: Bool = false) -> [Segment] {
        // Snapshot consumers must retain complete data for their write-back validation.
        if checkingCancellation, Task.isCancelled { return [] }
        let dec = JSONDecoder()
        var segs: [Segment] = []
        var positions: [Int: Int] = [:]
        #if SYLLIVRA_TEST_HOOKS
        var lineCount = 0
        #endif
        for line in data.split(separator: 0x0A) {
            if checkingCancellation, Task.isCancelled { return [] }
            let data = Data(line)
            if let segment = try? dec.decode(Segment.self, from: data) {
                positions[segment.i] = segs.count
                segs.append(segment)
            } else if let update = try? dec.decode(TranslationUpdate.self, from: data),
                      let position = positions[update.translationFor] {
                segs[position].setTranslation(update.tr, language: update.trLoc)
            } else if let update = try? dec.decode(SpeakerUpdate.self, from: data),
                      let position = positions[update.speakerFor] {
                segs[position].speaker = update.speaker
                segs[position].overlappingSpeech = update.overlappingSpeech ? true : nil
            }
            #if SYLLIVRA_TEST_HOOKS
            lineCount += 1
            if checkingCancellation { TranscriptTestLibrary.afterSegmentLineForTests?(lineCount) }
            #endif
        }
        if checkingCancellation, Task.isCancelled { return [] }
        return segs
    }

    /// Delete sessions older than `days`, counting only successful removals.
    ///
    /// A transcript is a durable record of a conversation other people were
    /// part of, and until now nothing ever expired one. Age is taken from the
    /// session's own start date rather than the file's mtime, which an export
    /// written into the session directory would otherwise reset.
    @discardableResult
    nonisolated static func deleteOlderThan(days: Int) -> (deleted: Int, failed: Int) {
        let doomed = sessionsOlderThan(days: days)
        var deleted = 0
        for s in doomed { if delete(s) { deleted += 1 } }
        if deleted > 0 {
            NSLog("Syllivra retention: removed \(deleted) session(s) older than \(days) days")
        }
        return (deleted, doomed.count - deleted)
    }

    /// What a retention setting WOULD delete. Separated from the deletion so
    /// the UI can name the number before doing it — a count after the fact is
    /// no use for a decision that cannot be undone.
    nonisolated static func sessionsOlderThan(days: Int, in directory: URL = sessionsDir) -> [SessionRef] {
        guard days > 0 else { return [] }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        return list(in: directory).filter { $0.meta.startedAt < cutoff }
    }

    /// Whether the policy would take this session, on its own dates.
    ///
    /// The predicate `sessionsOlderThan` applies, named once so a caller
    /// checking one session — the settings page counting what "Delete after 30
    /// days" means for the session in front of the user — cannot disagree with
    /// the sweep about it.
    nonisolated static func isExpired(_ session: SessionRef, days: Int) -> Bool {
        guard days > 0 else { return false }
        return session.meta.startedAt < Date().addingTimeInterval(-Double(days) * 86_400)
    }

    /// Deletion is real: the directory goes, no tombstone, nothing else refers
    /// to it.
    @discardableResult
    nonisolated static func delete(_ session: SessionRef) -> Bool {
        guard isLibrarySession(session) else { return false }
        do {
            try FileManager.default.removeItem(at: session.url)
        } catch {
            return false
        }
        listCache.remove(session.id)
        // Drop the cached lines with the file. Nothing else would: the stamp
        // check only catches a file that still EXISTS and changed, so a
        // deleted session's text would otherwise sit in memory until the app
        // quit — and be served if a new session ever reused the path.
        SegmentCache.shared.invalidate(
            path: session.url.appendingPathComponent("segments.jsonl").path)
        return true
    }

    @discardableResult
    nonisolated static func deleteAll() -> (deleted: Int, failed: Int) {
        let sessions = list()
        var deleted = 0
        for s in sessions { if delete(s) { deleted += 1 } }
        return (deleted, sessions.count - deleted)
    }

    /// Resolve paths before mutating: aliases must not escape the library or
    /// point at the library root itself.
    nonisolated private static func isLibrarySession(_ session: SessionRef) -> Bool {
        let directory = session.url.standardizedFileURL
        let root = sessionsDir.standardizedFileURL.resolvingSymlinksInPath()
        return directory.lastPathComponent == session.id
            && directory.resolvingSymlinksInPath().deletingLastPathComponent() == root
            && directory.deletingLastPathComponent().resolvingSymlinksInPath() == root
            && (try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]))
                .map { $0.isDirectory == true && $0.isSymbolicLink != true } == true
    }

    func renameSession(_ session: SessionRef, title: String?) throws {
        let raw = title ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 80, !raw.unicodeScalars.contains(where: {
            switch $0.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return true
            default: return false
            }
        }) else {
            throw NSError(domain: "Syllivra.TranscriptStore", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "Use a single-line name of at most 80 characters.")])
        }
        guard Self.isLibrarySession(session) else {
            throw NSError(domain: "Syllivra.TranscriptStore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "That transcript is no longer in the saved library.")])
        }
        let directory = session.url.standardizedFileURL.resolvingSymlinksInPath()
        let metadata = session.url.appendingPathComponent("meta.json")
        let spoken = session.url.appendingPathComponent("segments.jsonl")
        guard [metadata, spoken].allSatisfy({
            $0.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent() == directory
                && (try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]))
                    .map { $0.isRegularFile == true && $0.isSymbolicLink != true } == true
        }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        guard dir?.standardizedFileURL.resolvingSymlinksInPath() != directory else {
            throw NSError(domain: "Syllivra.TranscriptStore", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "Stop recording before renaming this transcript.")])
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var current = try decoder.decode(SessionMeta.self, from: Data(contentsOf: metadata))
        guard current.id == session.id else { throw CocoaError(.fileReadCorruptFile) }
        current.title = trimmed.isEmpty ? nil : trimmed
        let metadataEncoder = JSONEncoder()
        metadataEncoder.dateEncodingStrategy = .iso8601
        metadataEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try metadataEncoder.encode(current)
        let staging = session.url.appendingPathComponent("meta-\(UUID().uuidString).new")
        defer { try? FileManager.default.removeItem(at: staging) }
        try data.write(to: staging, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
        try Task.checkCancellation()
        // Use the private staging permissions rather than inheriting the old file's mode.
        _ = try FileManager.default.replaceItemAt(metadata, withItemAt: staging, options: .usingNewMetadataOnly)
        Self.listCache.remove(session.id)
        NotificationCenter.default.post(name: .syllivraTranscriptLibraryChanged, object: nil)
    }

    /// Compare and replace without suspending, in the same actor turn as app
    /// appends/patches. A stale run never replaces the newer spoken record.
    func publishRetranslation(_ segments: [Segment], to session: SessionRef,
                              source: Data, target: String) throws {
        guard Self.isLibrarySession(session) else {
            throw NSError(domain: "Syllivra.TranscriptStore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "That transcript is no longer in the saved library.")])
        }
        let destination = session.url.appendingPathComponent("segments.jsonl")
        let metadata = session.url.appendingPathComponent("meta.json")
        let directory = session.url.standardizedFileURL.resolvingSymlinksInPath()
        guard [destination, metadata].allSatisfy({
            $0.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent() == directory
                && (try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]))
                    .map { $0.isRegularFile == true && $0.isSymbolicLink != true } == true
        }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        guard try Data(contentsOf: destination) == source,
              dir?.standardizedFileURL.resolvingSymlinksInPath() != directory else {
            throw NSError(domain: "Syllivra.TranscriptStore", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "The transcript changed during translation. The current transcript was kept.")])
        }
        var blob = Data()
        for segment in segments {
            blob.append(try encoder.encode(segment))
            blob.append(0x0A)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var currentMeta = try decoder.decode(SessionMeta.self, from: Data(contentsOf: metadata))
        currentMeta.translateTo = target
        let metadataEncoder = JSONEncoder()
        metadataEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        metadataEncoder.dateEncodingStrategy = .iso8601
        let metadataBytes = try metadataEncoder.encode(currentMeta)
        let staging = session.url.appendingPathComponent("segments-\(UUID().uuidString).new")
        defer { try? FileManager.default.removeItem(at: staging) }
        try blob.write(to: staging, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
        try Task.checkCancellation()
        _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        // Metadata remains best-effort after the spoken file commits. Preserve
        // its latest counters/dates rather than rewriting a stale SessionRef.
        try? metadataBytes.write(to: metadata, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metadata.path)
        Self.listCache.remove(session.id)
        SegmentCache.shared.invalidate(path: destination.path)
    }
}

/// Broadcasts "the set of stored sessions changed".
///
/// This used to also be a memo of `TranscriptStore.list()`. The menu no longer
/// lists sessions, so nothing reads the cache and the only work left here is
/// the notification — which matters, because the transcripts page and the
/// retention sweep both listen for it. The name is kept because it reads
/// correctly at every call site and because renaming it would churn four files
/// to say the same thing.
@MainActor
enum SessionCatalog {
    /// Call after anything that adds, removes or closes a session.
    static func invalidate() {
        NotificationCenter.default.post(name: .syllivraTranscriptLibraryChanged, object: nil)
    }
}
