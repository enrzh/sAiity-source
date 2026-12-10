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
    /// A directory we own: the unit to measure and delete.
    let directory: URL
    /// Paths relative to `directory` that must ALL be present for the
    /// download to count as complete. Anything less is a partial download —
    /// which is a third state, not a synonym for missing.
    let markers: [String]

    /// Nil for an asset the app cannot install itself. Every asset in the
    /// current catalogue has an installer.
    let install: (@Sendable (@escaping ProgressSink) async throws -> Void)?
    /// The entries directly inside `directory` that belong to this asset. Nil
    /// means the whole directory does. Anything else found there is listed as
    /// old model files — the way a file an earlier release needed (and this
    /// one never opens) gets back to the user.
    var ownedEntries: [String]? = nil
    /// File-name suffixes of an interrupted transfer's staging files inside
    /// the asset's owned entries (a `.partial` and its validator). They are
    /// interrupted-download data even inside a complete model, and the only
    /// thing "Clear interrupted downloads" may remove from one.
    var stagingSuffixes: [String] = []
    /// True when this asset is what its feature runs right now; the Models
    /// page badges it "In use".
    var isInUse: @Sendable () -> Bool = { false }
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
    /// Bytes of interrupted-transfer staging files inside the asset, counted
    /// in `bytesOnDisk` too. For an installed asset this is all that
    /// "Clear interrupted downloads" removes.
    var stagingBytes: Int64 = 0

    var id: String { asset.id }

    /// What "Interrupted downloads" counts for this asset: the whole partial
    /// download, or only the staging leftovers inside a complete one.
    var interruptedBytes: Int64 { isPartial ? bytesOnDisk : (isInstalled ? stagingBytes : 0) }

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
        [SpeechModel.asset(), TranslationModel.asset, CaptionSpeakerTracker.asset]
    }

    /// Fast readiness check for failure bookkeeping. It deliberately avoids
    /// measuring the model tree or the entire models root.
    static func isInstalled(_ asset: ModelAsset) -> Bool {
        asset.markers.allSatisfy {
            FileManager.default.fileExists(atPath: asset.directory.appendingPathComponent($0).path)
        }
    }

    static func status(of asset: ModelAsset) -> AssetStatus {
        // Only what the asset owns: an obsolete file beside it is counted
        // once, as old model files, not twice.
        let bytes = asset.ownedEntries.map { entries in
            entries.reduce(0) { $0 + entryBytes(asset.directory.appendingPathComponent($1)) }
        } ?? byteSize(of: asset.directory)
        let complete = isInstalled(asset)
        let staging = stagingFiles(of: asset).reduce(Int64(0)) { $0 + entryBytes($1) }
        return AssetStatus(asset: asset, isInstalled: complete,
                           isPartial: !complete && bytes > 0, bytesOnDisk: bytes,
                           stagingBytes: staging)
    }

    // MARK: - Interrupted transfers

    /// Staging files of an interrupted transfer inside the asset's owned
    /// entries (the whole directory when it owns all of it). Regular files
    /// only, found through real directories, never through a symlink.
    static func stagingFiles(of asset: ModelAsset) -> [URL] {
        guard !asset.stagingSuffixes.isEmpty else { return [] }
        let fm = FileManager.default
        let starts: [URL] = asset.ownedEntries.map { $0.map { asset.directory.appendingPathComponent($0) } }
            ?? ((try? fm.contentsOfDirectory(atPath: asset.directory.path)) ?? [])
                .map { asset.directory.appendingPathComponent($0) }
        var found: [URL] = []
        func visit(_ url: URL) {
            guard let type = (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType else { return }
            if type == .typeRegular {
                if asset.stagingSuffixes.contains(where: { url.lastPathComponent.hasSuffix($0) }) { found.append(url) }
            } else if type == .typeDirectory {
                for name in ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).sorted() {
                    visit(url.appendingPathComponent(name))
                }
            }
        }
        starts.forEach(visit)
        return found
    }

    /// Remove only the staging files of an interrupted transfer, never the
    /// files a model loads. False when any of them could not be removed.
    @discardableResult
    static func removeStagingFiles(of asset: ModelAsset) -> Bool {
        var ok = true
        for url in stagingFiles(of: asset) {
            do { try FileManager.default.removeItem(at: url) }
            catch {
                let e = error as NSError
                if !(e.domain == NSCocoaErrorDomain && e.code == NSFileNoSuchFileError) { ok = false }
            }
        }
        return ok
    }

    static func snapshot() -> [AssetStatus] {
        inventorySnapshot().assets
    }

    static func inventorySnapshot() -> ModelInventory {
        let statuses = assets().map(status(of:))
        return ModelInventory(assets: statuses,
                              ownedBytes: byteSize(of: root),
                              orphans: orphanedFiles())
    }

    // MARK: - Old files

    /// What one asset owns, as path components relative to `root`.
    private struct Ownership {
        let directory: [String]
        let entries: [String]?
    }

    private static func ownership(of assets: [ModelAsset], in root: URL) -> [Ownership] {
        let base = root.standardizedFileURL.pathComponents
        return assets.compactMap { asset in
            let parts = asset.directory.standardizedFileURL.pathComponents
            guard parts.count > base.count, Array(parts.prefix(base.count)) == base else { return nil }
            return Ownership(directory: Array(parts.dropFirst(base.count)), entries: asset.ownedEntries)
        }
    }

    /// Top-level names under `root` that the given assets own, including a
    /// top-level entry's `.part` and `.part.etag`.
    static func ownedTopLevelNames(of assets: [ModelAsset], in root: URL) -> Set<String> {
        var names: Set<String> = []
        for owner in ownership(of: assets, in: root) {
            let name = owner.directory[0]
            names.insert(name)
            if owner.directory.count == 1 {
                names.formUnion([name + ".part", name + ".part.etag"])
            }
        }
        return names
    }

    private enum Claim { case owned, descend, none }

    /// How the assets regard the entry at `path` (components relative to the
    /// root): owned outright, an ancestor of something owned (look inside), or
    /// nobody's.
    private static func claim(_ path: [String], by owners: [Ownership]) -> Claim {
        var descend = false
        for owner in owners {
            let dir = owner.directory
            if path.count < dir.count {
                if Array(dir.prefix(path.count)) == path { descend = true }
                continue
            }
            if path.count == dir.count {
                if Array(path.dropLast()) == Array(dir.dropLast()),
                   [dir.last!, dir.last! + ".part", dir.last! + ".part.etag"].contains(path.last!) {
                    if path == dir, owner.entries != nil { descend = true; continue }
                    return .owned
                }
                continue
            }
            if path.count == dir.count + 1, Array(path.prefix(dir.count)) == dir {
                if owner.entries?.contains(path.last!) ?? true { return .owned }
            }
        }
        return descend ? .descend : .none
    }

    /// Entries under `root` that no asset owns, as paths relative to it.
    /// Hidden entries (which include in-flight staging) and `Sessions` are
    /// never listed. Directories are descended only where an asset lives
    /// deeper inside them, and never through a symlink. Sizes do not follow
    /// symlinks.
    static func orphanedFiles(in root: URL = root, assets: [ModelAsset]? = nil) -> [OrphanedModelFiles] {
        let owners = ownership(of: assets ?? Self.assets(), in: root)
        var found: [OrphanedModelFiles] = []
        func walk(_ path: [String]) {
            let dir = path.reduce(root) { $0.appendingPathComponent($1) }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
            for name in names.sorted() {
                guard !name.hasPrefix("."), !(path.isEmpty && name == "Sessions") else { continue }
                let child = path + [name]
                let url = dir.appendingPathComponent(name)
                switch claim(child, by: owners) {
                case .owned: continue
                case .descend where isRealDirectory(url): walk(child)
                case .descend, .none:
                    found.append(OrphanedModelFiles(name: child.joined(separator: "/"), bytes: entryBytes(url)))
                }
            }
        }
        walk([])
        return found
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory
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
    /// only an entry that is currently listed — and therefore inside `root`,
    /// reached through real directories, and owned by no asset — can go; a
    /// symlink is removed as a link.
    @discardableResult
    static func removeOrphan(named name: String, in root: URL = root, assets: [ModelAsset]? = nil) -> Bool {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              orphanedFiles(in: root, assets: assets).contains(where: { $0.name == name }) else { return false }
        let target = parts.reduce(root) { $0.appendingPathComponent($1) }
        let rootPath = root.standardizedFileURL.path
        guard target.standardizedFileURL.path.hasPrefix(rootPath + "/") else { return false }
        do {
            try FileManager.default.removeItem(at: target)
            return true
        } catch {
            let e = error as NSError
            if e.domain == NSCocoaErrorDomain && e.code == NSFileNoSuchFileError { return true }
            NSLog("Syllivra remove failed for old model files \(name): \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Removing

    @discardableResult
    static func remove(_ asset: ModelAsset) -> Bool {
        let url = asset.directory
        // Resident models were released by the caller (`AppState.delete`
        // quiesces the caption session first): unlinking a file a resident
        // CoreML model still has mapped frees nothing.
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
            NSLog("Syllivra remove failed for \(asset.id): \(error.localizedDescription)")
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
