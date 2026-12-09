import CryptoKit
import Foundation

/// Fetches a fixed list of files from a Hugging Face model repository into a
/// plain directory tree: `<directory>/<path in repo>`.
///
/// This is Syllivra's own code (not vendored). It replaces the downloader that
/// used to come from speech-swift and keeps its on-disk contract so existing
/// installs are recognised:
///
/// - A file only ever appears at its final path after it is complete, size and
///   (for LFS files) SHA-256 verified, and renamed into place. A file that is
///   already there is trusted and never re-fetched, so a complete tree needs no
///   network at all, not even the repository listing.
/// - Partial transfers live in `<directory>/.incomplete/` and resume with an
///   HTTP `Range` request after a cancellation, a dropped connection or a
///   relaunch.
/// - Progress is the fraction of all bytes of the requested files.
/// - Cancelling the calling task cancels the transfer and keeps the partial
///   file for the next run.
public struct HubFileDownloader: Sendable {
    public enum DownloadError: Error, LocalizedError, Equatable {
        case unsafePath(String)
        case notInRepository(String)
        case http(String, Int)
        case sizeMismatch(file: String, expected: Int64, actual: Int64)
        case checksumMismatch(String)
        case malformedListing(String)

        public var errorDescription: String? {
            switch self {
            case .unsafePath(let p): return "Refusing to write unsafe file name: \(p)"
            case .notInRepository(let p): return "Not present in the repository: \(p)"
            case .http(let p, let code): return "\(p): HTTP \(code)"
            case .sizeMismatch(let f, let e, let a): return "\(f): wrote \(a) bytes, expected \(e)"
            case .checksumMismatch(let f): return "Checksum mismatch for \(f)"
            case .malformedListing(let m): return "Malformed repository listing: \(m)"
            }
        }
    }

    public let endpoint: URL
    public let configuration: URLSessionConfiguration
    /// Seconds to wait before each further attempt after a network failure.
    public let retryDelays: [Double]

    public init(endpoint: URL = URL(string: "https://huggingface.co")!,
                configuration: URLSessionConfiguration = .default,
                retryDelays: [Double] = [2, 5, 15]) {
        self.endpoint = endpoint
        self.configuration = configuration
        self.retryDelays = retryDelays
    }

    static let stagingName = ".incomplete"

    /// True when every file is already at its final path.
    public static func isComplete(files: [String], in directory: URL) -> Bool {
        files.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    public func download(modelId: String,
                         files: [String],
                         to directory: URL,
                         progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let safe = try files.map(Self.validatedRelativePath)
        if Self.isComplete(files: safe, in: directory) {
            progress?(1)
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let listing = try await listRepository(modelId)
        var plan: [RepoFile] = []
        for path in safe {
            guard let entry = listing[path] else { throw DownloadError.notInRepository(path) }
            plan.append(entry)
        }
        let total = max(plan.reduce(Int64(0)) { $0 + $1.size }, 1)
        let reporter = ProgressReporter(total: total, sink: progress)
        reporter.report(done: 0)

        var completed: Int64 = 0
        for file in plan {
            try Task.checkCancellation()
            let final = directory.appendingPathComponent(file.path)
            if Self.size(of: final) == file.size {
                completed += file.size
                reporter.report(done: completed)
                continue
            }
            try await fetchWithRetry(file, modelId: modelId, directory: directory, final: final,
                                     before: completed, reporter: reporter)
            completed += file.size
            reporter.report(done: completed)
        }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(Self.stagingName))
        progress?(1)
    }

    // MARK: Listing

    struct RepoFile: Sendable { let path: String; let size: Int64; let sha256: String? }

    func listRepository(_ modelId: String) async throws -> [String: RepoFile] {
        var comps = URLComponents(url: endpoint.appendingPathComponent("api/models/\(modelId)/tree/main"),
                                  resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "recursive", value: "true")]
        var next: URL? = comps.url
        var out: [String: RepoFile] = [:]
        var pages = 0
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        while let url = next, pages < 20 {
            pages += 1
            let (data, response) = try await session.data(for: URLRequest(url: url))
            guard let http = response as? HTTPURLResponse else { throw DownloadError.malformedListing("no HTTP response") }
            guard http.statusCode == 200 else { throw DownloadError.http("\(modelId) listing", http.statusCode) }
            guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw DownloadError.malformedListing(modelId)
            }
            for item in items where (item["type"] as? String) == "file" {
                guard let path = item["path"] as? String else { continue }
                let lfs = item["lfs"] as? [String: Any]
                let size = (lfs?["size"] as? NSNumber)?.int64Value ?? (item["size"] as? NSNumber)?.int64Value ?? 0
                var oid = lfs?["oid"] as? String
                if let o = oid, o.hasPrefix("sha256:") { oid = String(o.dropFirst(7)) }
                out[path] = RepoFile(path: path, size: size, sha256: oid)
            }
            next = Self.nextPage(http.value(forHTTPHeaderField: "Link"))
        }
        return out
    }

    static func nextPage(_ header: String?) -> URL? {
        guard let header else { return nil }
        for part in header.split(separator: ",") where part.contains("rel=\"next\"") {
            if let l = part.firstIndex(of: "<"), let r = part.firstIndex(of: ">"), l < r {
                return URL(string: String(part[part.index(after: l)..<r]))
            }
        }
        return nil
    }

    // MARK: Transfer

    private func fetchWithRetry(_ file: RepoFile, modelId: String, directory: URL, final: URL,
                                before: Int64, reporter: ProgressReporter) async throws {
        var attempt = 0
        while true {
            do {
                try await fetch(file, modelId: modelId, directory: directory, final: final,
                                before: before, reporter: reporter)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as URLError where attempt < retryDelays.count {
                _ = error
                try await Task.sleep(for: .seconds(retryDelays[attempt]))
                attempt += 1
            }
        }
    }

    private func fetch(_ file: RepoFile, modelId: String, directory: URL, final: URL,
                       before: Int64, reporter: ProgressReporter) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(Self.stagingName, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let part = staging.appendingPathComponent(file.path.replacingOccurrences(of: "/", with: "__") + ".part")

        var have = Self.size(of: part)
        if have > file.size { try? fm.removeItem(at: part); have = 0 }
        if have < file.size {
            if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
            var url = endpoint
            for piece in (modelId + "/resolve/main/" + file.path).split(separator: "/") {
                url.appendPathComponent(String(piece))
            }
            var request = URLRequest(url: url)
            if have > 0 { request.setValue("bytes=\(have)-", forHTTPHeaderField: "Range") }
            let transfer = Transfer(part: part, resumeAt: have) { written in
                reporter.report(done: before + written)
            }
            let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let task = session.dataTask(with: request)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    transfer.start(task, c)
                }
            } onCancel: { task.cancel() }
            if let code = transfer.failedStatus { throw DownloadError.http("\(modelId)/\(file.path)", code) }
        }

        let written = Self.size(of: part)
        guard written == file.size else {
            try? fm.removeItem(at: part)
            throw DownloadError.sizeMismatch(file: file.path, expected: file.size, actual: written)
        }
        if let expected = file.sha256, try Self.sha256(of: part) != expected.lowercased() {
            try? fm.removeItem(at: part)
            throw DownloadError.checksumMismatch(file.path)
        }
        try? fm.removeItem(at: final)
        try fm.moveItem(at: part, to: final)
    }

    // MARK: Helpers

    static func size(of url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? -1
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func validatedRelativePath(_ path: String) throws -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !parts.isEmpty else { throw DownloadError.unsafePath(path) }
        for p in parts {
            guard !p.isEmpty, p != ".", p != "..",
                  p.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil
            else { throw DownloadError.unsafePath(path) }
        }
        return path
    }
}

private final class ProgressReporter: @unchecked Sendable {
    private let total: Int64
    private let sink: (@Sendable (Double) -> Void)?
    private let lock = NSLock()
    private var last = -1.0
    init(total: Int64, sink: (@Sendable (Double) -> Void)?) { self.total = total; self.sink = sink }
    func report(done: Int64) {
        guard let sink else { return }
        let f = min(max(Double(done) / Double(total), 0), 1)
        lock.lock()
        let emit = f - last >= 0.002 || f == 0 || f == 1
        if emit { last = f }
        lock.unlock()
        if emit { sink(f) }
    }
}

/// Streams one response body to the end of a partial file.
private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let part: URL
    private let resumeAt: Int64
    private let onBytes: @Sendable (Int64) -> Void
    private var handle: FileHandle?
    private var continuation: CheckedContinuation<Void, Error>?
    private var written: Int64 = 0
    private var failure: Error?
    private(set) var failedStatus: Int?

    init(part: URL, resumeAt: Int64, onBytes: @escaping @Sendable (Int64) -> Void) {
        self.part = part; self.resumeAt = resumeAt; self.onBytes = onBytes
    }

    func start(_ task: URLSessionDataTask, _ c: CheckedContinuation<Void, Error>) {
        continuation = c
        task.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else { failure = URLError(.badServerResponse); completionHandler(.cancel); return }
        do {
            switch http.statusCode {
            case 206:
                handle = try FileHandle(forWritingTo: part)
                try handle?.seekToEnd()
                written = resumeAt
            case 200:
                // The server ignored the range: start over.
                handle = try FileHandle(forWritingTo: part)
                try handle?.truncate(atOffset: 0)
                written = 0
            default:
                failedStatus = http.statusCode
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try handle?.write(contentsOf: data)
            written += Int64(data.count)
            onBytes(written)
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        let c = continuation
        continuation = nil
        if failedStatus != nil { c?.resume(); return }
        if let failure { c?.resume(throwing: failure) }
        else if let error { c?.resume(throwing: error) }
        else { c?.resume() }
    }
}
