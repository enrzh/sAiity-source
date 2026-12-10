import Foundation
import Testing

@testable import Syllivra

/// Property tests for `TranscriptStore`'s on-disk format: `Segment` and
/// `SessionMeta` coding, patch replay in `segments(from:)`, torn files and the
/// order of the session list. Everything runs on `Data` or in a temporary
/// directory; nothing touches Application Support.
struct TranscriptStorePropertyTests {

    // MARK: - Model

    enum Item {
        case segment(Segment)
        case translation(index: Int, tr: String, trLoc: String)
        /// A late speaker patch. Values this build cannot name (a legacy
        /// `speaker-0`) read as nobody.
        case speaker(index: Int, speaker: String?, overlapping: Bool)
    }

    static let words = ["hello", "world", "日本語", "😀", "e\u{301}", "tab\tbed", "quote\"d", "back\\slash", "line\nbreak", "\u{2028}", ""]

    static func randomText(_ r: inout SeededRandom) -> String {
        (0..<r.int(in: 0...5)).map { _ in r.element(of: words) }.joined(separator: " ")
    }

    static func randomSegment(_ r: inout SeededRandom, index: Int) -> Segment {
        let tr: String? = r.element(of: [nil, nil, "", "Hallo", "übersetzt 日本"])
        return Segment(i: index, t0: r.double(in: 0...1000), t1: r.double(in: 0...1000), text: randomText(&r), loc: r.element(of: ["en", "de-DE", "ja"]),
                       tr: tr, trLoc: r.element(of: [nil, "de", "en"]),
                       words: r.bool(0.3) ? [TimedWord(start: 0, end: 1, text: " hi")] : nil,
                       turn: r.bool(0.2) ? true : nil,
                       speaker: r.bool(0.2) ? SpeakerID(number: r.int(in: 1...12)) : nil,
                       overlappingSpeech: r.bool(0.1) ? true : nil)
    }

    static func randomItems(_ r: inout SeededRandom, size: Int, emptyTranslations: Bool = false) -> [Item] {
        var next = 0
        return r.array(count: 0...max(1, size)) { r in
            switch r.int(in: 0...5) {
            case 0, 1, 2:
                // sometimes reuse an index, as an edited or replayed file would
                let index = r.bool(0.15) ? max(0, next - 1) : next
                next += 1
                return .segment(randomSegment(&r, index: index))
            case 3: return .translation(index: r.int(in: 0...max(0, next)), tr: r.element(of: emptyTranslations ? ["Hallo", "", "neu"] : ["Hallo", "neu"]), trLoc: "de")
            default: return .speaker(index: r.int(in: 0...max(0, next)), speaker: r.element(of: [nil, "voice-1", "voice-3", "speaker-0", "voice-1,2"]), overlapping: r.bool(0.3))
            }
        }
    }

    static func line(_ item: Item) throws -> Data {
        switch item {
        case .segment(let segment): return try JSONEncoder().encode(segment)
        case .translation(let index, let tr, let trLoc):
            return try JSONSerialization.data(withJSONObject: ["translationFor": index, "tr": tr, "trLoc": trLoc])
        case .speaker(let index, let speaker, let overlapping):
            var object: [String: Any] = ["speakerFor": index, "overlappingSpeech": overlapping]
            if let speaker { object["speaker"] = speaker }
            return try JSONSerialization.data(withJSONObject: object)
        }
    }

    /// The transcript the items describe: the last patch per row wins, a patch
    /// for a row that has not appeared yet is ignored, and a row index that is
    /// written twice belongs to the later line.
    static func model(_ items: [Item]) -> [Segment] {
        var rows: [Segment] = []
        var position: [Int: Int] = [:]
        for item in items {
            switch item {
            case .segment(let s):
                position[s.i] = rows.count
                rows.append(s)
            case .translation(let index, let tr, let trLoc):
                if let p = position[index] {
                    rows[p].tr = tr
                    rows[p].trLoc = tr.isEmpty ? nil : trLoc
                }
            case .speaker(let index, let speaker, let overlapping):
                if let p = position[index] {
                    rows[p].speaker = speaker.flatMap(SpeakerID.init(storageValue:))
                    rows[p].overlappingSpeech = overlapping ? true : nil
                }
            }
        }
        return rows
    }

    static func fingerprint(_ segments: [Segment]) throws -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try segments.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
    }

    static func file(_ items: [Item], terminator: String = "\n") throws -> Data {
        var data = Data()
        for item in items { data.append(try line(item)); data.append(contentsOf: Array(terminator.utf8)) }
        return data
    }

    // MARK: - I54, I56

    @Test("I56 patches reach exactly one row, the last wins, unknown rows are ignored")
    func patchReplayMatchesModel() {
        Property.check("store-patch-replay", maxSize: 40) { r, size in
            let items = Self.randomItems(&r, size: size)
            let data = try Self.file(items)
            try require(try Self.fingerprint(TranscriptStore.segments(from: data)) == Self.fingerprint(Self.model(items)),
                        "replay differs from the model")
        }
    }

    @Test("B46 a translation patch with empty text leaves no language behind")
    func emptyTranslationPatch() {
        Property.check("store-empty-translation-patch", maxSize: 40) { r, size in
            let items = Self.randomItems(&r, size: size, emptyTranslations: true)
            let rows = TranscriptStore.segments(from: try Self.file(items))
            try require(rows.allSatisfy { $0.trLoc == nil || $0.tr?.isEmpty == false }, "a language without a translation")
            try require(try Self.fingerprint(rows) == Self.fingerprint(Self.model(items)), "replay differs from the model")
        }
    }

    @Test("I54 a torn tail, garbage lines, blank lines and CRLF cost only the damaged lines")
    func tornFilesKeepEveryCompleteLine() {
        Property.check("store-torn-file", maxSize: 40) { r, size in
            let items = Self.randomItems(&r, size: size)
            let expected = try Self.fingerprint(Self.model(items))
            var lines = try items.map(Self.line)
            // garbage between complete lines
            for _ in 0..<r.int(in: 0...3) {
                let junk = Data((0..<r.int(in: 1...30)).map { _ in UInt8(truncatingIfNeeded: r.int(in: 0...255)) }.filter { $0 != 0x0A })
                lines.insert(junk, at: r.int(in: 0...lines.count))
            }
            var data = Data()
            let terminator = r.bool(0.2) ? Data("\r\n".utf8) : Data("\n".utf8)
            for line in lines { data.append(line); data.append(terminator); if r.bool(0.1) { data.append(0x0A) } }
            // a final line cut anywhere, including inside a UTF-8 sequence
            let victim = try Self.line(.segment(Self.randomSegment(&r, index: 9_999)))
            switch r.int(in: 0...3) {
            case 0: data.append(victim.prefix(r.int(in: 1...max(1, victim.count - 1))))
            case 1: data.append(contentsOf: [0x7B, 0x22, 0xC3])
            case 2: data.append(contentsOf: Array(#"{"i":9999,"t0":0,"t1":1,"text":"日"#.utf8) + [0xE6, 0x97])
            default: break
            }
            // a recorded line the garbage happened to decode as would be a different bug
            let decoded = try Self.fingerprint(TranscriptStore.segments(from: data))
            try require(decoded == expected, "lost or invented lines: \(decoded.count) rows instead of \(expected.count)")
        }
    }

    @Test("I54 the reported torn byte: one stray 0xC3 after complete lines no longer empties the transcript")
    func singleTornByte() throws {
        let good = Segment(i: 0, t0: 0, t1: 1, text: "hi", loc: "en")
        var data = try JSONEncoder().encode(good)
        data.append(0x0A)
        data.append(contentsOf: [0x7B, 0x22, 0xC3])
        #expect(TranscriptStore.segments(from: data).map(\.text) == ["hi"])
    }

    @Test("I54 appending to a file with a torn tail never glues the new line onto it")
    func appendAfterTornTail() {
        Property.check("store-append-after-tear", maxSize: 30) { r, size in
            let items = Self.randomItems(&r, size: size)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prop-append-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("segments.jsonl")
            var data = try Self.file(items)
            let clean = data
            let torn: [Data] = [Data(), Data([0x7B, 0x22, 0xC3]), Data(#"{"i":7,"t0":"#.utf8), Data("{".utf8)]
            let tail = r.element(of: torn)
            data.append(tail)
            try data.write(to: file)
            let patchIndex = r.int(in: 0...max(0, items.count))
            let patch = Item.translation(index: patchIndex, tr: "Patched", trLoc: "de")
            let patchLine = try Self.line(patch) + Data("\n".utf8)
            try TranscriptStore.appendLine(patchLine, to: file)
            let after = try Data(contentsOf: file)
            try require(tail.isEmpty ? after == clean + patchLine : after.starts(with: data),
                        "existing bytes were rewritten: tail \(tail.count) bytes, file \(String(decoding: after, as: UTF8.self).debugDescription)")
            let expected = Self.model(items + [patch])
            try require(try Self.fingerprint(TranscriptStore.segments(from: after)) == Self.fingerprint(expected),
                        "patch after a torn tail was lost")
        }
    }

    @Test("I54 through the store: a patch to a closed session with a torn tail lands and keeps every earlier line")
    func storePatchAfterTornTail() async throws {
        try await TranscriptTestLibrary.withTemporaryDirectory { _ in
            var r = SeededRandom(seed: 54)
            for round in 0..<12 {
                let store = TranscriptStore()
                try await store.begin(locale: "en", translateTo: "de")
                var recorded: [TranscriptStore.RecordedSegment] = []
                for k in 0..<3 {
                    let chunk = TranscriptChunk(text: "line \(round)-\(k) 日本", isFinal: true, start: Double(k), end: Double(k) + 1)
                    recorded.append(try #require(try await store.append(chunk, locale: "en", translation: nil, translateTo: nil)))
                }
                try await store.end()
                let file = recorded[0].session.appendingPathComponent("segments.jsonl")
                let handle = try FileHandle(forWritingTo: file)
                try handle.seekToEnd()
                try handle.write(contentsOf: r.element(of: [Data([0x7B, 0x22, 0xC3]), Data(#"{"i":3,"t0":0"#.utf8), Data("{".utf8)]))
                try handle.close()
                try await store.appendTranslation("Zeile", to: recorded[1], target: "de")
                let session = try #require(TranscriptStore.list().first { $0.url == recorded[0].session })
                let rows = TranscriptStore.segments(of: session)
                try #require(rows.count == 3, "lines after a torn tail: \(rows.count)")
                #expect(rows.map(\.text) == (0..<3).map { "line \(round)-\($0) 日本" })
                #expect(rows.map(\.tr) == [nil, "Zeile", nil])
            }
        }
    }

    // MARK: - I52, B46

    @Test("I52 Segment survives encode and decode; a non-finite time cannot be written at all")
    func segmentRoundTrip() {
        Property.check("store-segment-roundtrip", maxSize: 20) { r, _ in
            let s = Self.randomSegment(&r, index: r.int(in: 0...1000))
            let data = try JSONEncoder().encode(s)
            let back = try JSONDecoder().decode(Segment.self, from: data)
            try require(try Self.fingerprint([back]) == Self.fingerprint([s]), "round trip changed the segment")
            for bad in [Double.nan, .infinity, -.infinity] {
                var broken = s
                broken.t0 = bad
                try require((try? JSONEncoder().encode(broken)) == nil, "\(bad) encoded")
            }
        }
    }

    @Test("B46 EXHAUSTIVE over tr and trLoc in {nil, empty, value}: a language never outlives its translation")
    func trLocNeedsTranslation() throws {
        let trs: [String?] = [nil, "", "Hallo"], locs: [String?] = [nil, "", "de"]
        for tr in trs {
            for loc in locs {
                let built = Segment(i: 0, t0: 0, t1: 1, text: "x", loc: "en", tr: tr, trLoc: loc)
                #expect(built.trLoc == nil || built.tr?.isEmpty == false, "init: \(String(describing: tr)) / \(String(describing: loc))")
                var json: [String: Any] = ["i": 0, "t0": 0, "t1": 1, "text": "x", "loc": "en"]
                if let tr { json["tr"] = tr }
                if let loc { json["trLoc"] = loc }
                let decoded = try JSONDecoder().decode(Segment.self, from: JSONSerialization.data(withJSONObject: json))
                #expect(decoded.trLoc == nil || decoded.tr?.isEmpty == false, "decode: \(String(describing: tr)) / \(String(describing: loc))")
                #expect(decoded.trLoc == built.trLoc && decoded.tr == built.tr)
                if tr?.isEmpty == false { #expect(built.trLoc == loc) }
            }
        }
        var patched = Segment(i: 0, t0: 0, t1: 1, text: "x", loc: "en", tr: "a", trLoc: "de")
        patched.setTranslation("", language: "fr")
        #expect(patched.trLoc == nil)
    }

    @Test("B46 append(translation: nil, translateTo:) writes no language without a translation")
    func appendWithoutTranslationWritesNoLanguage() async throws {
        try await TranscriptTestLibrary.withTemporaryDirectory { _ in
            for translation in [nil, "", "Hallo"] as [String?] {
                for target in [nil, "de"] as [String?] {
                    let store = TranscriptStore()
                    try await store.begin(locale: "en", translateTo: target)
                    let chunk = TranscriptChunk(text: "hi", isFinal: true, start: 0, end: 1)
                    let recorded = try #require(try await store.append(chunk, locale: "en", translation: translation, translateTo: target))
                    try await store.end()
                    let text = try String(contentsOf: recorded.session.appendingPathComponent("segments.jsonl"), encoding: .utf8)
                    let hasLanguage = text.contains("\"trLoc\"")
                    #expect(hasLanguage == (translation?.isEmpty == false && target != nil), "\(String(describing: translation)) / \(String(describing: target)): \(text)")
                }
            }
        }
    }

    // MARK: - I53

    @Test("I53 EXHAUSTIVE over all 2^8 key subsets: only id, startedAt and locale are required in meta.json")
    func metaDecodesLeniently() throws {
        let all: [(String, Any)] = [
            ("v", 1), ("id", "2026-12-09T101010"), ("startedAt", "2026-12-09T10:10:10Z"), ("endedAt", "2026-12-09T11:00:00Z"),
            ("locale", "en"), ("translateTo", "de"), ("lineCount", 7), ("title", "Weekly"),
        ]
        let required: Set<String> = ["id", "startedAt", "locale"]
        for mask in 0..<(1 << all.count) {
            var object: [String: Any] = ["unknownKey": "ignored"]
            for (bit, entry) in all.enumerated() where mask & (1 << bit) != 0 { object[entry.0] = entry.1 }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let data = try JSONSerialization.data(withJSONObject: object)
            let meta = try? decoder.decode(SessionMeta.self, from: data)
            let hasRequired = required.isSubset(of: Set(object.keys))
            #expect((meta != nil) == hasRequired, "keys \(object.keys.sorted())")
            if let meta {
                #expect(meta.v == (object["v"] as? Int ?? 1))
                #expect(meta.lineCount == (object["lineCount"] as? Int ?? 0))
                #expect(meta.title == object["title"] as? String && meta.translateTo == object["translateTo"] as? String)
            }
        }
    }

    @Test("I53 a session whose meta.json lacks v or lineCount is listed")
    func sessionWithOlderMetaIsListed() throws {
        let library = FileManager.default.temporaryDirectory.appendingPathComponent("prop-meta-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: library) }
        let dir = library.appendingPathComponent("2026-12-09T101010")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"id":"2026-12-09T101010","startedAt":"2026-12-09T10:10:10Z","locale":"en"}"#.utf8).write(to: dir.appendingPathComponent("meta.json"))
        #expect(TranscriptStore.list(in: library).map(\.id) == ["2026-12-09T101010"])
    }

    // MARK: - I55

    static func stamp(_ date: Date, zone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "yyyy-MM-dd'T'HHmmss"
        return f.string(from: date)
    }

    static func writeSession(_ id: String, startedAt: Date, in library: URL) throws {
        let dir = library.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let iso = ISO8601DateFormatter().string(from: startedAt)
        try Data(#"{"v":1,"id":"\#(id)","startedAt":"\#(iso)","locale":"en","lineCount":0}"#.utf8).write(to: dir.appendingPathComponent("meta.json"))
    }

    @Test("I55 sessions are listed newest first by start time, across DST folds and past -9")
    func listIsNewestFirst() {
        let berlin = TimeZone(identifier: "Europe/Berlin")!
        // 2026-10-25: local 02:00-03:00 happens twice, so ids fold back
        let foldStart = Date(timeIntervalSince1970: 1_792_890_000 - 7200)   // before the fold
        Property.check("store-list-order", maxSize: 30) { r, size in
            let library = FileManager.default.temporaryDirectory.appendingPathComponent("prop-order-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: library) }
            var created: [String] = []
            var second = 0.0
            var used = Set<String>()
            for _ in 0..<r.int(in: 1...max(2, size / 2)) {
                second += r.element(of: [0, 0, 0, 1, 3, 600, 1800, 3600])
                let started = Date(timeIntervalSince1970: foldStart.timeIntervalSince1970 + second)
                let base = Self.stamp(started, zone: berlin)
                // the app's rule: the first is bare, then -2, -3, ...
                var id = base, n = 2
                while used.contains(id) || FileManager.default.fileExists(atPath: library.appendingPathComponent(id).path) { id = "\(base)-\(n)"; n += 1 }
                used.insert(id)
                try Self.writeSession(id, startedAt: Date(timeIntervalSince1970: started.timeIntervalSince1970.rounded(.down)), in: library)
                created.append(id)
            }
            try require(TranscriptStore.list(in: library).map(\.id) == created.reversed(), "order \(TranscriptStore.list(in: library).map(\.id)) != reversed creation \(created.reversed())")
        }
    }

    @Test("I55 -10 follows -9 and a session after the DST fold sorts above one before it")
    func orderingExamples() throws {
        let library = FileManager.default.temporaryDirectory.appendingPathComponent("prop-order-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: library) }
        let t = Date(timeIntervalSince1970: 1_761_000_000)
        for id in ["2026-12-09T101010", "2026-12-09T101010-2", "2026-12-09T101010-9", "2026-12-09T101010-10"] {
            try Self.writeSession(id, startedAt: t, in: library)
        }
        #expect(TranscriptStore.list(in: library).map(\.id) == ["2026-12-09T101010-10", "2026-12-09T101010-9", "2026-12-09T101010-2", "2026-12-09T101010"])
        let fold = FileManager.default.temporaryDirectory.appendingPathComponent("prop-fold-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: fold) }
        try Self.writeSession("2026-10-25T023000", startedAt: Date(timeIntervalSince1970: 1_792_888_200), in: fold)  // 02:30 CEST = 00:30Z
        try Self.writeSession("2026-10-25T021000", startedAt: Date(timeIntervalSince1970: 1_792_890_600), in: fold)  // 02:10 CET = 01:10Z
        #expect(TranscriptStore.list(in: fold).map(\.id) == ["2026-10-25T021000", "2026-10-25T023000"])
    }

    // MARK: - B48

    @Test("B48 retention counts from meta.startedAt, never from file dates, and never for days <= 0")
    func retentionUsesStartDate() {
        Property.check("store-retention", maxSize: 20) { r, size in
            let library = FileManager.default.temporaryDirectory.appendingPathComponent("prop-ret-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: library) }
            let days = r.int(in: -2...40)
            let now = Date()
            var expected = Set<String>()
            for k in 0..<r.int(in: 0...max(1, size / 2)) {
                let ageDays = r.double(in: 0...80)
                let started = now.addingTimeInterval(-ageDays * 86_400)
                if days > 0, abs(ageDays - Double(days)) > 0.01, ageDays > Double(days) { expected.insert("2026-01-01T0000\(String(format: "%02d", k))") }
                if days > 0, abs(ageDays - Double(days)) <= 0.01 { continue }
                try Self.writeSession("2026-01-01T0000\(String(format: "%02d", k))", startedAt: started, in: library)
            }
            let old = Set(TranscriptStore.sessionsOlderThan(days: days, in: library).map(\.id))
            try require(old == expected, "older than \(days) days: \(old.sorted()) != \(expected.sorted())")
        }
    }

    @Test("B48 sessions saved in the same second get distinct ids and are all listed")
    func sameSecondIDsAreUnique() throws {
        let library = FileManager.default.temporaryDirectory.appendingPathComponent("prop-ids-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: library) }
        let started = Date(timeIntervalSince1970: 1_761_000_000)
        var ids: [String] = []
        for _ in 0..<15 {
            ids.append(try TranscriptStore.saveSession([Segment(i: 0, t0: 0, t1: 1, text: "x", loc: "en")], locale: "en", translateTo: nil, startedAt: started, in: library).id)
        }
        #expect(Set(ids).count == 15)
        #expect(TranscriptStore.list(in: library).map(\.id) == ids.reversed())
    }

    @Test("B48 delete refuses a directory outside the library and leaves it alone")
    func deleteRefusesOutsideLibrary() async throws {
        try await TranscriptTestLibrary.withTemporaryDirectory { library in
            let outside = FileManager.default.temporaryDirectory.appendingPathComponent("prop-outside-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: outside) }
            let session = try TranscriptStore.saveSession([Segment(i: 0, t0: 0, t1: 1, text: "keep", loc: "en")], locale: "en", translateTo: nil, in: outside)
            #expect(TranscriptStore.delete(session) == false)
            #expect(FileManager.default.fileExists(atPath: session.url.path))
            let inside = try TranscriptStore.saveSession([Segment(i: 0, t0: 0, t1: 1, text: "go", loc: "en")], locale: "en", translateTo: nil, in: library)
            #expect(TranscriptStore.delete(inside) == true)
            #expect(!FileManager.default.fileExists(atPath: inside.url.path))
        }
    }
}
