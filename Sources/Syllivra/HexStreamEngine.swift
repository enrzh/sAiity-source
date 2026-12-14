import AppKit
import Foundation

/// Hex's authenticated local API, found through the discovery file the
/// running Hex app writes (`docs/streams.md` in anomalyco/hex).
///
/// The token is read from that owner-only file and sent only to 127.0.0.1;
/// it is never logged or stored.
struct HexLocalAPI: Sendable {
    let baseURL: URL
    let token: String

    static var discoveryFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/hex/local-api.json")
    }

    /// Cheap and synchronous: whether Hex has ever published its local API on
    /// this Mac. Says nothing about whether it is running now.
    static func isInstalled(discoveryFile: URL = discoveryFile) -> Bool {
        FileManager.default.isReadableFile(atPath: discoveryFile.path)
    }

    static let bundleIdentifier = "anomaly.hex"

    /// Whether the Hex app is on this Mac, running or not. Hex removes its
    /// discovery file when it quits, so the file alone hides a quit Hex.
    @MainActor
    static func isAppInstalled(discoveryFile: URL = discoveryFile) -> Bool {
        isInstalled(discoveryFile: discoveryFile)
            || NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) != nil
    }

    static func discover(discoveryFile: URL = discoveryFile) throws -> HexLocalAPI {
        guard let data = try? Data(contentsOf: discoveryFile) else { throw HexEngineError.notInstalled }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> HexLocalAPI {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = object["token"] as? String, !token.isEmpty,
              let port = (object["port"] as? NSNumber)?.intValue, (1...65_535).contains(port),
              let url = URL(string: "http://127.0.0.1:\(port)") else {
            throw HexEngineError.notInstalled
        }
        return HexLocalAPI(baseURL: url, token: token)
    }
}

enum HexEngineError: LocalizedError, Equatable {
    case notInstalled
    case notRunning
    case streamsUnavailable
    case modelNotLoaded
    case noLivePartials(model: String)
    case busy
    case streamEnded(String)
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .notInstalled: return String(localized: "Hex is not installed.")
        case .notRunning: return String(localized: "Hex is not running.")
        case .streamsUnavailable: return String(localized: "This version of Hex cannot transcribe for other apps.")
        case .modelNotLoaded: return String(localized: "Hex has no speech model loaded.")
        case .noLivePartials(let model):
            return String(localized: "Hex's model \(model) only writes after a pause, which is too slow for live captions.")
        case .busy: return String(localized: "Hex is already transcribing for another app.")
        case .streamEnded(let code): return String(localized: "Hex ended the transcription (\(code)).")
        case .http(let status, let code): return "Hex local API \(status) \(code)"
        }
    }
}

/// The text of a Hex stream as one cumulative, append-only transcript.
///
/// `StreamingASRBackend` expects a cumulative callback, and its reconciler
/// permanently ignores a callback that rewrites text it has already committed
/// (a speech-gap flush commits everything shown). Hex revises: a partial's
/// `tentative` words change, and a window's final `segment` adds casing and
/// punctuation the partials lacked. So only text that can never be taken back
/// reaches the callback:
///
///   - partials contribute their `stable` part only;
///   - a later version of a window only ever appends to what was shown for it
///     (`extend`), keeping the shown words and taking the new tail and a final
///     sentence mark;
///   - once a later window has shown text, earlier windows are frozen.
struct HexWindowTranscript: Equatable {
    private(set) var windows: [(segment: Int, text: String)] = []
    private(set) var droppedLateUpdates = 0

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.text == rhs.text }

    var text: String { CaptionTextMerger.join(windows.map(\.text)) }

    /// Returns true when the cumulative text changed.
    @discardableResult
    mutating func update(segment: Int, text candidate: String) -> Bool {
        let candidate = Self.normalize(candidate)
        if let last = windows.last, segment == last.segment {
            let extended = Self.extend(last.text, with: candidate)
            guard extended != last.text else { return false }
            windows[windows.count - 1].text = extended
            return true
        }
        if let last = windows.last, segment < last.segment {
            // The newest window is the only one still growing on screen.
            // An earlier one changing now would rewrite committed text.
            if !last.text.isEmpty {
                droppedLateUpdates += 1
                return false
            }
            if let index = windows.firstIndex(where: { $0.segment == segment }) {
                // Every later window is still empty; it is safe to grow.
                let extended = Self.extend(windows[index].text, with: candidate)
                guard extended != windows[index].text else { return false }
                windows[index].text = extended
                return true
            }
            droppedLateUpdates += 1
            return false
        }
        windows.append((segment, candidate))
        return !candidate.isEmpty
    }

    mutating func reset() {
        windows.removeAll()
        droppedLateUpdates = 0
    }

    static func normalize(_ value: String) -> String {
        value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// `previous` followed by whatever `candidate` says beyond it. Never
    /// returns text that does not start with `previous`.
    static func extend(_ previous: String, with candidate: String) -> String {
        if previous.isEmpty { return candidate }
        if candidate.hasPrefix(previous) { return candidate }
        let spaced = previous.contains(" ") || candidate.contains(" ")
        let old = tokens(previous, spaced: spaced)
        let new = tokens(candidate, spaced: spaced)
        // Words shown already stay; the candidate's words beyond their count
        // are the new tail, even when it re-cased or re-punctuated the start.
        guard new.count >= old.count else { return previous }
        let tail = new[old.count...]
        if tail.isEmpty {
            // Same words. Take a closing sentence mark the final pass added:
            // it is what lets the caption close the sentence now.
            if let mark = candidate.last, ".!?。！？…".contains(mark),
               let ownLast = previous.last, !".!?。！？…,，;；:：".contains(ownLast),
               key(old.last ?? "") == key(new.last ?? "") {
                return previous + String(mark)
            }
            return previous
        }
        return CaptionTextMerger.join([previous, tail.joined(separator: spaced ? " " : "")])
    }

    private static func tokens(_ text: String, spaced: Bool) -> [String] {
        spaced ? text.split(separator: " ").map(String.init) : text.map(String.init)
    }

    private static func key(_ word: String) -> String {
        word.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

/// Hex's live transcription (`/streams`) as a Syllivra recogniser.
///
/// Hex owns the model and its loading; Syllivra still records the audio and
/// does sentences, speakers and translation. One stream per caption session:
/// it is created on the first audio after `reset()` and cancelled by the
/// next `reset()`. Hex allows one live stream and puts its own dictation
/// first, so captions pause while the user dictates and then catch up.
final class HexStreamEngine: FluidStreamingEngine, @unchecked Sendable {
    let sampleRate: Double = 16_000
    /// Refuse models that only write at pauses: captions would lag by up to
    /// a whole window (25 s).
    let requiresLivePartials: Bool

    private let discoveryFile: URL
    private let session: URLSession
    private let lock = NSLock()
    private var api: HexLocalAPI?
    private var stream: (id: Int, owner: String)?
    private var events: Task<Void, Never>?
    private var transcript = HexWindowTranscript()
    private var partialCallback: (@Sendable (String) -> Void)?
    private var failure: HexEngineError?
    private(set) var modelName: String?

    /// Hex reads one audio request within 5 s and caps it at 256 KiB.
    static let maximumSamplesPerRequest = 256 * 1024 / MemoryLayout<Float>.size

    init(discoveryFile: URL = HexLocalAPI.discoveryFile, requiresLivePartials: Bool = true) {
        self.discoveryFile = discoveryFile
        self.requiresLivePartials = requiresLivePartials
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        configuration.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: configuration)
    }

    /// Whether Hex answers on its local API right now, within half a second.
    static func isReachable(discoveryFile: URL = HexLocalAPI.discoveryFile) async -> Bool {
        guard let api = try? HexLocalAPI.discover(discoveryFile: discoveryFile),
              let url = URL(string: "/capabilities", relativeTo: api.baseURL) else { return false }
        var request = URLRequest(url: url, timeoutInterval: 0.5)
        request.setValue("Bearer \(api.token)", forHTTPHeaderField: "Authorization")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["streams"] as? Bool == true
    }

    // MARK: - FluidStreamingEngine

    func load(progress: @escaping @Sendable (String) -> Void) async throws {
        progress(String(localized: "Connecting to Hex…"))
        let api = try HexLocalAPI.discover(discoveryFile: discoveryFile)
        lock.withLock { self.api = api }
        let capabilities: [String: Any]
        do {
            capabilities = try await json(try request(api, "GET", "/capabilities"))
        } catch let error as URLError where Self.isConnectionFailure(error) {
            throw HexEngineError.notRunning
        }
        guard capabilities["streams"] as? Bool == true else { throw HexEngineError.streamsUnavailable }
        // A stream answers what the loaded model can do; nothing else does.
        let created = try await createStream(api)
        _ = try? await send(try request(api, "POST", "/streams/\(created.id)/cancel", owner: created.owner))
        lock.withLock { modelName = created.model }
        if requiresLivePartials, !created.partials {
            throw HexEngineError.noLivePartials(model: created.model)
        }
        NSLog("Syllivra Hex: using model %@ (live partials %@)", created.model, created.partials ? "yes" : "no")
    }

    func reset() async {
        let (api, stream, events) = lock.withLock { () -> (HexLocalAPI?, (id: Int, owner: String)?, Task<Void, Never>?) in
            defer {
                self.stream = nil
                self.events = nil
                transcript.reset()
                failure = nil
            }
            return (self.api, self.stream, self.events)
        }
        events?.cancel()
        if let api, let stream {
            _ = try? await send(try request(api, "POST", "/streams/\(stream.id)/cancel", owner: stream.owner))
        }
    }

    func setPartial(_ callback: @escaping @Sendable (String) -> Void) async {
        lock.withLock { partialCallback = callback }
    }

    func process(_ samples: [Float]) async throws {
        if let failure = lock.withLock({ failure }) { throw failure }
        guard !samples.isEmpty else { return }
        guard let api = lock.withLock({ api }) else { throw HexEngineError.notRunning }
        let stream: (id: Int, owner: String)
        if let open = lock.withLock({ self.stream }) {
            stream = open
        } else {
            let created = try await createStream(api)
            stream = (created.id, created.owner)
            lock.withLock { self.stream = stream }
            startEvents(api, stream: stream)
        }
        var start = 0
        while start < samples.count {
            let end = min(samples.count, start + Self.maximumSamplesPerRequest)
            let body = samples[start..<end].withUnsafeBytes { Data($0) }
            var request = try request(api, "POST", "/streams/\(stream.id)/audio", owner: stream.owner)
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            let (status, data) = try await send(request)
            if status == 404 || status == 409 {
                let code = Self.code(data) ?? "stream-not-found"
                let error = HexEngineError.streamEnded(code)
                lock.withLock { failure = error }
                throw error
            }
            // 429 backlog-full: Hex is behind (dictation in progress). The
            // audio is dropped rather than failing the whole session.
            guard status == 204 || status == 429 else {
                throw HexEngineError.http(status, Self.code(data) ?? "")
            }
            start = end
        }
    }

    func finishSession() async -> String? {
        let (api, stream) = lock.withLock { (self.api, self.stream) }
        guard let api, let stream else { return lock.withLock { transcript.text } }
        var request = try? self.request(api, "POST", "/streams/\(stream.id)/finish", owner: stream.owner)
        request?.timeoutInterval = 30
        if let request, let (status, data) = try? await send(request), status == 200,
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            apply(segments: object["segments"] as? [[String: Any]] ?? [], notify: false)
        }
        return lock.withLock {
            self.events?.cancel()
            self.events = nil
            self.stream = nil
            return transcript.text
        }
    }

    func teardown() async {
        await reset()
        lock.withLock {
            api = nil
            partialCallback = nil
        }
    }

    // MARK: - Stream

    private struct CreatedStream {
        let id: Int
        let owner: String
        let model: String
        let partials: Bool
    }

    private func createStream(_ api: HexLocalAPI) async throws -> CreatedStream {
        var request = try request(api, "POST", "/streams")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"sampleFormat":"f32le","sampleRate":16000}"#.utf8)
        let status: Int
        let data: Data
        do {
            (status, data) = try await send(request)
        } catch let error as URLError where Self.isConnectionFailure(error) {
            throw HexEngineError.notRunning
        }
        switch status {
        case 201:
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = (object["id"] as? NSNumber)?.intValue,
                  let owner = object["ownerToken"] as? String else {
                throw HexEngineError.http(status, "bad-create-response")
            }
            return CreatedStream(id: id, owner: owner,
                                 model: object["model"] as? String ?? "?",
                                 partials: object["partials"] as? Bool ?? false)
        case 409 where Self.code(data) == "stream-busy":
            throw HexEngineError.busy
        case 503 where Self.code(data) == "model-not-loaded":
            throw HexEngineError.modelNotLoaded
        case 503:
            throw HexEngineError.streamsUnavailable
        default:
            throw HexEngineError.http(status, Self.code(data) ?? "")
        }
    }

    private func startEvents(_ api: HexLocalAPI, stream: (id: Int, owner: String)) {
        let task = Task.detached { [weak self, session] in
            guard var request = try? self?.request(api, "GET", "/streams/\(stream.id)/events", owner: stream.owner) else { return }
            request.timeoutInterval = 24 * 60 * 60
            do {
                let (bytes, _) = try await session.bytes(for: request)
                for try await line in bytes.lines {
                    if Task.isCancelled { return }
                    guard line.hasPrefix("data:"),
                          let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces).data(using: .utf8),
                          let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    self?.handle(event, stream: stream.id)
                }
            } catch {
                if !Task.isCancelled {
                    NSLog("Syllivra Hex: event stream closed: %@",
                          DiagnosticsRedactor.redact(error.localizedDescription))
                }
            }
        }
        lock.withLock { events = task }
    }

    func handle(_ event: [String: Any], stream id: Int) {
        guard lock.withLock({ stream?.id == id }) else { return }
        switch event["type"] as? String {
        case "partial":
            guard let segment = (event["segment"] as? NSNumber)?.intValue else { return }
            update(segment: segment, text: event["stable"] as? String ?? "", notify: true)
        case "segment":
            guard let segment = (event["segment"] as? NSNumber)?.intValue else { return }
            update(segment: segment, text: event["text"] as? String ?? "", notify: true)
        case "final":
            apply(segments: event["segments"] as? [[String: Any]] ?? [], notify: true)
        case "error":
            let code = event["code"] as? String ?? "error"
            NSLog("Syllivra Hex: stream ended with %@", code)
            lock.withLock { failure = .streamEnded(code) }
        case "cancelled":
            lock.withLock { failure = .streamEnded("cancelled") }
        default:
            break
        }
    }

    private func apply(segments: [[String: Any]], notify: Bool) {
        for segment in segments {
            guard let index = (segment["segment"] as? NSNumber)?.intValue else { continue }
            update(segment: index, text: segment["text"] as? String ?? "", notify: notify)
        }
    }

    private func update(segment: Int, text: String, notify: Bool) {
        let (changed, cumulative, callback) = lock.withLock { () -> (Bool, String, (@Sendable (String) -> Void)?) in
            let changed = transcript.update(segment: segment, text: text)
            return (changed, transcript.text, partialCallback)
        }
        if changed, notify, !cumulative.isEmpty { callback?(cumulative) }
    }

    // MARK: - HTTP

    private func request(_ api: HexLocalAPI, _ method: String, _ path: String, owner: String? = nil) throws -> URLRequest {
        guard let url = URL(string: path, relativeTo: api.baseURL) else { throw HexEngineError.notRunning }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(api.token)", forHTTPHeaderField: "Authorization")
        if let owner { request.setValue(owner, forHTTPHeaderField: "X-Hex-Stream-Token") }
        if method == "POST" { request.httpBody = Data() }
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Int, Data) {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw HexEngineError.notRunning }
        return (status, data)
    }

    private func json(_ request: URLRequest) async throws -> [String: Any] {
        let (status, data) = try await send(request)
        guard status == 200, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HexEngineError.http(status, Self.code(data) ?? "")
        }
        return object
    }

    private static func code(_ data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? String
    }

    private static func isConnectionFailure(_ error: URLError) -> Bool {
        [.cannotConnectToHost, .networkConnectionLost, .timedOut, .cannotFindHost].contains(error.code)
    }
}

/// Hex first, Syllivra's own model when Hex can't serve live captions.
///
/// The choice is made once, at load: the pool keeps the loaded backend warm,
/// and a session never switches engines halfway through.
final class PreferredEngine: FluidStreamingEngine, ReloadableEngine, @unchecked Sendable {
    private let primary: any FluidStreamingEngine
    private let fallback: any FluidStreamingEngine
    private let lock = NSLock()
    private var usesFallback = false
    private(set) var primaryFailure: String?
    private var primaryWasAbsent = false
    private let primaryIsReachable: @Sendable () async -> Bool

    init(primary: any FluidStreamingEngine, fallback: any FluidStreamingEngine,
         primaryIsReachable: @escaping @Sendable () async -> Bool = { await HexStreamEngine.isReachable() }) {
        precondition(primary.sampleRate == fallback.sampleRate)
        self.primaryIsReachable = primaryIsReachable
        self.primary = primary
        self.fallback = fallback
    }

    var sampleRate: Double { primary.sampleRate }
    var isUsingFallback: Bool { lock.withLock { usesFallback } }
    var restartsMidSession: Bool { active.restartsMidSession }
    private var active: any FluidStreamingEngine { lock.withLock { usesFallback ? fallback : primary } }

    func load(progress: @escaping @Sendable (String) -> Void) async throws {
        do {
            try await primary.load(progress: progress)
            lock.withLock { usesFallback = false; primaryFailure = nil; primaryWasAbsent = false }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let reason = DiagnosticsRedactor.redact(error.localizedDescription)
            NSLog("Syllivra: Hex unavailable (%@), using the built-in model", reason)
            let absent = (error as? HexEngineError).map { [.notInstalled, .notRunning].contains($0) } ?? false
            lock.withLock { usesFallback = true; primaryFailure = reason; primaryWasAbsent = absent }
            try await fallback.load(progress: progress)
        }
    }

    /// Before a session: Hex was chosen but has gone, or the built-in model
    /// stood in only because Hex was not running and now it is.
    func wantsReload() async -> Bool {
        let (fallback, absent) = lock.withLock { (usesFallback, primaryWasAbsent) }
        if fallback { return absent ? await primaryIsReachable() : false }
        return !(await primaryIsReachable())
    }

    func reset() async { await active.reset() }
    func setPartial(_ callback: @escaping @Sendable (String) -> Void) async { await active.setPartial(callback) }
    func process(_ samples: [Float]) async throws { try await active.process(samples) }
    func finishSession() async -> String? { await active.finishSession() }
    func teardown() async { await active.teardown() }
    func detectedLanguage() async -> String? { await active.detectedLanguage() }
}

/// An engine that can tell, before a session, that its load-time choice no
/// longer holds and the pool should load it again.
protocol ReloadableEngine {
    func wantsReload() async -> Bool
}

/// What Hex can do for captions right now, for the settings to explain which
/// recognizer captions use and why.
enum HexAvailability: Equatable, Sendable {
    case notInstalled
    case notRunning
    /// Hex serves live captions with this model.
    case ready(model: String)
    /// Hex runs, but its model only writes after a pause.
    case noLiveText(model: String)
    /// Hex runs but can't take a stream now (busy, no model, old version).
    case unavailable(String)

    /// Asks Hex the way a caption session does: opens a stream and cancels it
    /// at once. Don't call while captions are running through Hex — Hex
    /// allows one stream and would answer busy.
    static func probe(discoveryFile: URL = HexLocalAPI.discoveryFile) async -> HexAvailability {
        guard HexLocalAPI.isInstalled(discoveryFile: discoveryFile) else { return .notRunning }
        let engine = HexStreamEngine(discoveryFile: discoveryFile)
        defer { Task { await engine.teardown() } }
        do {
            try await engine.load { _ in }
            return .ready(model: engine.modelName ?? "?")
        } catch let error as HexEngineError {
            switch error {
            case .notInstalled: return .notInstalled
            case .notRunning: return .notRunning
            case .noLivePartials(let model): return .noLiveText(model: model)
            default: return .unavailable(error.localizedDescription)
            }
        } catch {
            return .unavailable(DiagnosticsRedactor.redact(error.localizedDescription))
        }
    }
}
