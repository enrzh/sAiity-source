import CryptoKit
import Foundation
import Testing

@testable import MADLADKit

/// A fake Hugging Face: the tree listing and `resolve` with `Range` support,
/// served through URLProtocol so no test touches the network.
final class FakeHub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var files: [String: Data] = [:]
    nonisolated(unsafe) static var lyingDigest = false
    /// When set, resolve responses stop after this many bytes and never finish.
    nonisolated(unsafe) static var stallAfter: Int?
    nonisolated(unsafe) static var requests: [(url: String, range: String?)] = []
    nonisolated(unsafe) static var ignoreRange = false
    static let lock = NSLock()

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        files = [:]; lyingDigest = false; stallAfter = nil; requests = []; ignoreRange = false
    }
    static var requestLog: [(url: String, range: String?)] { lock.lock(); defer { lock.unlock() }; return requests }

    static var configuration: URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [FakeHub.self]
        return c
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        Self.lock.lock()
        Self.requests.append((url.absoluteString, request.value(forHTTPHeaderField: "Range")))
        let files = Self.files, lying = Self.lyingDigest, stall = Self.stallAfter, ignore = Self.ignoreRange
        Self.lock.unlock()

        if url.path.hasPrefix("/api/models/") {
            let items = files.map { path, data -> [String: Any] in
                let sha = lying ? String(repeating: "0", count: 64)
                                : SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                return ["type": "file", "path": path, "size": data.count,
                        "lfs": ["oid": sha, "size": data.count]]
            }
            let body = try! JSONSerialization.data(withJSONObject: items)
            respond(200, body, [:])
            return
        }
        guard let path = url.path.components(separatedBy: "/resolve/main/").last, let data = files[path] else {
            respond(404, Data(), [:]); return
        }
        var start = 0
        var status = 200
        if !ignore, let r = request.value(forHTTPHeaderField: "Range"), r.hasPrefix("bytes="),
           let n = Int(r.dropFirst(6).dropLast()) {
            start = n; status = 206
        }
        let body = data.subdata(in: start..<data.count)
        if let stall {
            respond(status, body.prefix(stall), [:], finish: false)
        } else {
            respond(status, body, [:])
        }
    }

    private func respond(_ code: Int, _ body: Data, _ headers: [String: String], finish: Bool = true) {
        let r = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        if finish { client?.urlProtocolDidFinishLoading(self) }
    }
}

@Suite(.serialized) struct MADLADDownloadTests {
    static let model = "org/model"
    static let names = ["int4/model.safetensors", "int4/config.json"]

    static func payload() -> [String: Data] {
        ["int4/model.safetensors": Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }),
         "int4/config.json": Data("{\"a\":1}".utf8),
         "int8/model.safetensors": Data(repeating: 7, count: 50_000)]
    }

    static func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("madlad-dl-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func downloader() -> HubFileDownloader {
        HubFileDownloader(endpoint: URL(string: "https://hub.test")!,
                          configuration: FakeHub.configuration, retryDelays: [])
    }

    final class Progress: @unchecked Sendable {
        private let lock = NSLock(); private var v: [Double] = []
        func add(_ x: Double) { lock.lock(); v.append(x); lock.unlock() }
        var values: [Double] { lock.lock(); defer { lock.unlock() }; return v }
    }

    @Test("downloads only the named files into the existing int4/ layout and reports progress")
    func fullDownload() async throws {
        FakeHub.reset(); FakeHub.files = Self.payload()
        let dir = Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let p = Progress()
        try await Self.downloader().download(modelId: Self.model, files: Self.names, to: dir) { p.add($0) }
        for n in Self.names {
            #expect(try Data(contentsOf: dir.appendingPathComponent(n)) == Self.payload()[n])
        }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("int8").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(".incomplete").path))
        let v = p.values
        #expect(v.first == 0 && v.last == 1)
        #expect(zip(v, v.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @Test("a complete tree makes no network request at all")
    func completeIsOffline() async throws {
        FakeHub.reset()
        let dir = Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        for n in Self.names {
            let u = dir.appendingPathComponent(n)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: u)
        }
        let p = Progress()
        try await Self.downloader().download(modelId: Self.model, files: Self.names, to: dir) { p.add($0) }
        #expect(FakeHub.requestLog.isEmpty)
        #expect(p.values == [1])
    }

    @Test("a partial file resumes with a Range request instead of starting over")
    func resumes() async throws {
        FakeHub.reset(); FakeHub.files = Self.payload()
        let dir = Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let big = Self.payload()["int4/model.safetensors"]!
        let staging = dir.appendingPathComponent(".incomplete")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try big.prefix(40_000).write(to: staging.appendingPathComponent("int4__model.safetensors.part"))
        try await Self.downloader().download(modelId: Self.model, files: Self.names, to: dir)
        #expect(try Data(contentsOf: dir.appendingPathComponent("int4/model.safetensors")) == big)
        #expect(FakeHub.requestLog.contains { $0.range == "bytes=40000-" })
    }

    @Test("a server that ignores Range restarts the file cleanly")
    func rangeIgnored() async throws {
        FakeHub.reset(); FakeHub.files = Self.payload(); FakeHub.ignoreRange = true
        let dir = Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let big = Self.payload()["int4/model.safetensors"]!
        let staging = dir.appendingPathComponent(".incomplete")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try big.prefix(40_000).write(to: staging.appendingPathComponent("int4__model.safetensors.part"))
        try await Self.downloader().download(modelId: Self.model, files: Self.names, to: dir)
        #expect(try Data(contentsOf: dir.appendingPathComponent("int4/model.safetensors")) == big)
    }

    @Test("a checksum mismatch leaves no file at the final path")
    func checksum() async throws {
        FakeHub.reset(); FakeHub.files = Self.payload(); FakeHub.lyingDigest = true
        let dir = Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        await #expect(throws: HubFileDownloader.DownloadError.self) {
            try await Self.downloader().download(modelId: Self.model, files: Self.names, to: dir)
        }
        #expect(!HubFileDownloader.isComplete(files: ["int4/model.safetensors"], in: dir))
    }

    @Test("a file missing from the repository and unsafe names are refused")
    func refusals() async throws {
        FakeHub.reset(); FakeHub.files = Self.payload()
        let dir = Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        await #expect(throws: HubFileDownloader.DownloadError.notInRepository("int4/nope.json")) {
            try await Self.downloader().download(modelId: Self.model, files: ["int4/nope.json"], to: dir)
        }
        await #expect(throws: HubFileDownloader.DownloadError.unsafePath("../x")) {
            try await Self.downloader().download(modelId: Self.model, files: ["../x"], to: dir)
        }
    }

    @Test("cancelling stops the transfer, keeps the partial file and never publishes the final one")
    func cancellation() async throws {
        FakeHub.reset(); FakeHub.files = Self.payload(); FakeHub.stallAfter = 10_000
        let dir = Self.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let dl = Self.downloader()
        let task = Task { try await dl.download(modelId: Self.model, files: Self.names, to: dir) }
        let part = dir.appendingPathComponent(".incomplete/int4__model.safetensors.part")
        for _ in 0..<200 where HubFileDownloader.size(of: part) < 10_000 { try await Task.sleep(for: .milliseconds(25)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(HubFileDownloader.size(of: part) == 10_000)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("int4/model.safetensors").path))
    }
}
