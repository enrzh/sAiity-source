import AppKit
import Foundation

/// Progress from a download.
///
/// `fraction == nil` means genuinely indeterminate — some of these APIs report
/// no percentage at all. Say so rather than inventing one.
struct DownloadProgress: Sendable {
    var fraction: Double?
    var note: String
    var completed: Int64?
    var total: Int64?

    init(fraction: Double? = nil, note: String = "", completed: Int64? = nil, total: Int64? = nil) {
        self.fraction = fraction
        self.note = note
        self.completed = completed
        self.total = total
    }
}

typealias ProgressSink = @Sendable (DownloadProgress) -> Void

/// How an asset's bytes are laid out, and how "finished" is told from "started".
enum AssetStorage: Sendable {
    /// A directory we own. `markers` are paths relative to it that must ALL be
    /// present for the download to count as complete. Anything less is a
    /// partial download — which is a third state, not a synonym for missing.
    case directory(URL, markers: [String])
    /// A single file. `expectedBytes` nil means the size is genuinely unknown
    /// (a pasted URL whose server sent no Content-Length); completeness then
    /// rests on the downloader's staging, which only ever creates the
    /// destination file once a transfer finished. Comparing against zero
    /// instead would make any one-byte fragment read as complete.
    case file(URL, expectedBytes: Int64?)
}

/// What removing an asset actually means.
///
/// A closed enum rather than a `canDelete: Bool`, because two of these assets
/// genuinely cannot be removed by any app — the Speech and Translation
/// frameworks expose no uninstall API. Modelling that as a Bool is how the UI
/// ended up with a Delete button wired to a guard that could never pass.
enum AssetRemoval: Sendable {
    case remove(URL)
}

/// When deleting would pull the rug out from under a running session.
enum AssetUse: Sendable {
    case never
    case captionSpeakers
    /// One latency tier of the Nemotron model. Only the selected tier counts as
    /// in use — the other is just bytes that can be deleted freely.
    case whenNemotronTier(chunkMs: Int)
    case whenTranslator(TranslationEngine)

    /// True when this asset is the one currently selected to do its job.
    var isSelected: Bool {
        switch self {
        case .captionSpeakers: return CaptionSpeakerTracker.enabled
        case .never:
            return false
        case .whenNemotronTier(let ms):
            return (ASREngine.selected == .nemotron && NemotronEngine.selectedChunkMs == ms)
        case .whenTranslator(let t):
            return TranslationEngine.selected == t
        }
    }
}

/// One downloadable thing, described once so every surface agrees about it.
struct ModelAsset: Identifiable, Sendable {
    enum Family: Int, Sendable, Comparable {
        case recognition, translation
        static func < (a: Family, b: Family) -> Bool { a.rawValue < b.rawValue }
    }

    let id: String
    let family: Family
    let title: String
    let detail: String
    /// Worth downloading first, of the options in this family.
    ///
    /// The Models page is the only surface that lists everything together with
    /// its price and a Download button — it is where "which of these do I
    /// want?" is actually decided, and it had nothing to say. No default value:
    /// a new descriptor has to answer.
    let recommended: Bool
    /// The weights' own terms, and where they come from.
    ///
    /// These are downloaded at first use, not shipped inside the app, so this is
    /// about telling the user what they are fetching rather than a
    /// redistribution obligation. It still has to be right: the UI previously
    /// said "Apache-2.0" for translation engines and said nothing at all for the
    /// recognition engines, which are NVIDIA models under NVIDIA's own terms.
    let licence: String?
    /// What we tell the user before downloading. Nil when genuinely unknown.
    let advertisedBytes: Int64?
    let storage: AssetStorage
    let removal: AssetRemoval
    let use: AssetUse

    /// Nil for assets only macOS can install (Apple speech locales and
    /// translation pairs are requested through their own framework flows).
    let install: (@Sendable (@escaping ProgressSink) async throws -> Void)?
    /// Run by `ModelRegistry.remove` before it unlinks anything, for an asset
    /// whose runtime can be resident in memory.
    ///
    /// Synchronous because removal is: Settings calls it from a button handler,
    /// and making it `async` to await an unload would have rippled through every
    /// call site. What it still has to guarantee is that no *later* caller can
    /// reach a model whose bytes are on their way out — unlinking a file a
    /// resident CoreML model still has mapped frees nothing, and would leave the
    /// app holding hundreds of megabytes of a model the user just deleted.
    var unload: (@Sendable () -> Void)? = nil
}

/// An asset plus what is actually on disk right now.
struct AssetStatus: Identifiable, Sendable {
    let asset: ModelAsset
    let isInstalled: Bool
    /// Bytes are present but at least one completion marker is missing. The
    /// state that used to be reported as either a confident "ready" (and then
    /// failed to load) or a confident "missing" (and then re-downloaded).
    let isPartial: Bool
    let bytesOnDisk: Int64

    var id: String { asset.id }

    /// Measured once installed, advertised before that.
    var sizeText: String {
        if bytesOnDisk > 0 { return ModelRegistry.format(bytesOnDisk) }
        if let b = asset.advertisedBytes { return ModelRegistry.format(b) }
        return "—"
    }
}

/// A top-level entry under the models root that no current asset owns, such
/// as the weights of an engine this build no longer has.
struct OrphanedModelFiles: Identifiable, Sendable, Equatable {
    let name: String
    let bytes: Int64
    var id: String { name }
}

/// One coherent filesystem read used by the model settings page. Keeping the
/// totals beside the per-asset statuses prevents three independent directory
/// scans from disagreeing during a download.
struct ModelInventory: Sendable {
    let assets: [AssetStatus]
    let ownedBytes: Int64
    let strayBytes: Int64
    let orphans: [OrphanedModelFiles]
}

/// The one place that knows about every model on disk.
///
/// Before this there were six assets and five bookkeeping patterns: two engines
/// deleted themselves inline from a SwiftUI button, one had no UI at all, and
/// the nominal registry only ever covered recognition engines.
enum ModelRegistry {

    /// The root every downloaded model lives under. Note that transcripts live
    /// in a SIBLING directory, which is what makes `removeAllOwned()` safe.
    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("de.aiity.saiity/Models", isDirectory: true)
    }

    // MARK: - Measuring

    static func byteSize(of url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url,
                                                     includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let f as URL in e {
            total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Returns the capacity macOS considers safe for an important write. The
    /// model root may not exist yet on a fresh install, so ask its parent
    /// volume through the root URL rather than requiring the directory first.
    static func availableDiskBytes(at url: URL = root) -> Int64? {
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        return values.volumeAvailableCapacityForImportantUsage
            ?? values.volumeAvailableCapacity.map(Int64.init)
    }

    // MARK: - The catalogue

    static func assets() -> [ModelAsset] {
        ASREngine.allCases.flatMap(\.assetDescriptors)
            + TranslationEngine.userSelectableCases.flatMap(\.assetDescriptors)
            + [CaptionSpeakerTracker.asset]
    }

    /// Fast readiness check for failure bookkeeping. It deliberately avoids
    /// measuring the model tree or the entire models root.
    static func isInstalled(_ asset: ModelAsset) -> Bool {
        if asset.id == AssetID.nemotron(chunkMs: 1120) {
            return NemotronEngine.isDownloaded(chunkMs: 1120)
        }
        if asset.id == AssetID.nemotron(chunkMs: NemotronEngine.chunkMs) {
            return NemotronEngine.isDownloaded(chunkMs: NemotronEngine.chunkMs)
        }
        switch asset.storage {
        case .directory(let dir, let markers):
            return markers.allSatisfy {
                FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
            }
        case .file(let url, let expected):
            let bytes = Int64((try? FileManager.default.attributesOfItem(
                atPath: url.path)[.size] as? Int) ?? 0)
            guard bytes > 0 else { return false }
            guard let expected else { return true }
            return bytes == expected
        }
    }

    static func status(of asset: ModelAsset) -> AssetStatus {
        switch asset.storage {
        case .directory(let dir, _):
            let bytes = byteSize(of: dir)
            let complete = isInstalled(asset)
            return AssetStatus(asset: asset, isInstalled: complete,
                               isPartial: !complete && bytes > 0, bytesOnDisk: bytes)

        case .file(let url, _):
            let fm = FileManager.default
            let bytes = Int64((try? fm.attributesOfItem(
                atPath: url.path)[.size] as? Int) ?? 0)
            let complete = isInstalled(asset)
            // Resume state counts. A `<file>.part` can outlive a cancel or a
            // quit — and a row that says "not downloaded" while gigabytes sit beside it is
            // the same dishonesty this page was built to end. Reported as a
            // partial, which is exactly what it is, and what gives the row
            // its Resume/Remove controls.
            let partBytes = Int64((try? fm.attributesOfItem(
                atPath: url.appendingPathExtension("part").path)[.size] as? Int) ?? 0)
            if !complete, partBytes > 0 {
                return AssetStatus(asset: asset, isInstalled: false,
                                   isPartial: true, bytesOnDisk: bytes + partBytes)
            }
            return AssetStatus(asset: asset, isInstalled: complete,
                               isPartial: !complete && bytes > 0, bytesOnDisk: bytes)

        }
    }

    static func snapshot() -> [AssetStatus] {
        inventorySnapshot().assets
    }

    static func inventorySnapshot() -> ModelInventory {
        let statuses = assets().map(status(of:))
        let owned = byteSize(of: root)
        let known = statuses.reduce(Int64(0)) { $0 + $1.bytesOnDisk }
        return ModelInventory(assets: statuses,
                              ownedBytes: owned,
                              strayBytes: max(0, owned - known),
                              orphans: orphanedFiles())
    }

    // MARK: - Totals

    /// Everything the app itself put on disk. Excludes Apple's assets, which we
    /// can measure but do not own.
    static func ownedTotalBytes() -> Int64 {
        byteSize(of: root)
    }

    /// Bytes under our root belonging to no known asset — an abandoned download,
    /// a stale HuggingFace cache, a directory orphaned by a repo rename. Worth
    /// showing separately rather than folding into some model's row and
    /// overstating it.
    static func strayBytes() -> Int64 {
        inventorySnapshot().strayBytes
    }

    // MARK: - Old files

    /// Top-level names under `root` that the given assets own, including a
    /// top-level file's `.part` and `.part.etag`.
    static func ownedTopLevelNames(of assets: [ModelAsset], in root: URL) -> Set<String> {
        let base = root.standardizedFileURL.pathComponents
        var names: Set<String> = []
        for asset in assets {
            let url: URL
            switch asset.storage {
            case .directory(let u, _): url = u
            case .file(let u, _): url = u
            }
            let parts = url.standardizedFileURL.pathComponents
            guard parts.count > base.count, Array(parts.prefix(base.count)) == base else { continue }
            let name = parts[base.count]
            names.insert(name)
            if parts.count == base.count + 1 {
                names.formUnion([name + ".part", name + ".part.etag"])
            }
        }
        return names
    }

    /// Entries directly under `root` that no asset owns. Hidden entries (which
    /// include in-flight staging) and `Sessions` are never listed. Sizes do not
    /// follow symlinks.
    static func orphanedFiles(in root: URL = root, assets: [ModelAsset]? = nil) -> [OrphanedModelFiles] {
        let owned = ownedTopLevelNames(of: assets ?? Self.assets(), in: root)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.sorted().compactMap { name in
            guard !name.hasPrefix("."), name != "Sessions", !owned.contains(name) else { return nil }
            return OrphanedModelFiles(name: name, bytes: entryBytes(root.appendingPathComponent(name)))
        }
    }

    private static func entryBytes(_ url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return 0 }
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory?: return byteSize(of: url)
        case .typeRegular?: return (attributes[.size] as? NSNumber)?.int64Value ?? 0
        default: return 0
        }
    }

    /// Delete one old entry. The target is re-derived from a fresh listing, so
    /// only a single, currently unowned child of `root` can go; a symlink is
    /// removed as a link.
    @discardableResult
    static func removeOrphan(named name: String, in root: URL = root, assets: [ModelAsset]? = nil) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              orphanedFiles(in: root, assets: assets).contains(where: { $0.name == name }) else { return false }
        let target = root.appendingPathComponent(name)
        guard target.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
              target.standardizedFileURL.path != root.standardizedFileURL.path else { return false }
        do {
            try FileManager.default.removeItem(at: target)
            return true
        } catch {
            let e = error as NSError
            if e.domain == NSCocoaErrorDomain && e.code == NSFileNoSuchFileError { return true }
            NSLog("sAiity remove failed for old model files \(name): \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Removing

    @discardableResult
    static func remove(_ asset: ModelAsset) -> Bool {
        guard case .remove(let url) = asset.removal else { return false }
        // First, and for the reason on `ModelAsset.unload`: unlinking a file a
        // resident CoreML model still has mapped frees nothing, and leaves the
        // app holding hundreds of megabytes of a model the user just deleted.
        asset.unload?()
        // Whatever damage was recorded belonged to the files now leaving.
        LoadHealth.clear(asset.id)
        // Resume state goes with the asset it belongs to. Deleting a model
        // and leaving a multi-gigabyte `.part` behind — invisible to every
        // per-asset control — is a leak the user has no way to find.
        try? FileManager.default.removeItem(at: url.appendingPathExtension("part"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("part.etag"))
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            let e = error as NSError
            // Already gone is a success, not a failure.
            if e.domain == NSCocoaErrorDomain && e.code == NSFileNoSuchFileError { return true }
            NSLog("sAiity remove failed for \(asset.id): \(error.localizedDescription)")
            return false
        }
    }

    /// Wipe every model the app downloaded. Returns the bytes freed.
    ///
    /// Removing the whole root in one operation is what makes this leave no
    /// orphans — and it is only safe because transcripts are a sibling of this
    /// directory, never inside it. The precondition is there because a
    /// one-component slip upwards would delete every saved transcript.
    @discardableResult
    static func removeAllOwned() throws -> Int64 {
        let dir = root
        precondition(dir.lastPathComponent == "Models"
                     && dir.deletingLastPathComponent().lastPathComponent == "de.aiity.saiity",
                     "refusing to remove \(dir.path) — not the models root")
        let freed = byteSize(of: dir)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return freed
    }

}
