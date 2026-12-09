import AppKit
import Foundation
import ServiceManagement

@MainActor
@Observable
final class AppState {

    /// Where every setting below is stored.
    @ObservationIgnored let preferences: Preferences

    var sessions: [SessionRef] = []
    var transcriptToOpen: SessionRef?
    var transcriptSegmentToReveal: Int?

    func openTranscript(_ session: SessionRef, revealing segment: Int? = nil) {
        transcriptSegmentToReveal = segment
        transcriptToOpen = session
    }

    /// Routed through the caption session rather than written directly:
    /// enabling recording has to raise the one-time notice and, if a session
    /// is already running, actually start writing. Two code paths setting this
    /// flag meant the window silently skipped both.
    var saveTranscript: Bool {
        get { preferences.saveTranscript }
        set {
            guard newValue != preferences.saveTranscript else { return }
            CaptionSession.shared.setSaveTranscript(newValue)
        }
    }

    var launchAtLogin = false
    var launchAtLoginNote = ""

    /// Optional so a fresh install can show no engine selected at all, rather
    /// than painting one segment of the picker and leaving the label underneath
    /// to admit it is not downloaded.
    var engine: ASREngine? = ASREngine.selected {
        didSet {
            guard engine != oldValue else { return }
            ASREngine.selected = engine
            enforceSettingsHonesty()
            guard let engine else { return }
            CaptionSession.shared.speechEngineChanged(engine)
        }
    }

    /// Nemotron's latency tier. A tier is a separate model, so changing it goes
    /// through the same engine-changed path as changing the engine — the
    /// running backend has to be rebuilt either way.
    var nemotronTier = NemotronEngine.selectedChunkMs {
        didSet {
            guard nemotronTier != oldValue else { return }
            NemotronEngine.selectedChunkMs = nemotronTier
            guard let engine else { return }
            CaptionSession.shared.speechEngineChanged(engine)
        }
    }

    /// Languages to offer when translating an already-recorded transcript:
    /// the current target first, then recently used ones, then what this Mac
    /// is set up for. Same sources the menu bar draws on, so the two agree.
    private func recentTargets(current: String?) -> [String] {
        var out: [String] = []
        func add(_ c: String?) {
            guard let c, !c.isEmpty, !out.contains(c) else { return }
            out.append(c)
        }
        add(current)
        // Only languages the translator can produce; the current target is
        // kept so the picker still shows what is stored.
        func addSupported(_ c: String?) {
            guard let c, MADLADLanguageProvider.nativeCode(for: c) != nil else { return }
            add(c)
        }
        preferences.recentTranslateTargets.forEach(addSupported)
        Locale.preferredLanguages.prefix(4).forEach {
            addSupported(Locale(identifier: $0).language.languageCode?.identifier)
        }
        ["en", "de"].forEach(addSupported)
        return Array(out.prefix(8))
    }

    var recentTargetsForMenu: [String] {
        recentTargets(current: translateTo)
    }

    /// Every downloadable asset with its live disk state, from one registry.
    var assets: [AssetStatus] = []
    /// Inventory and transcript discovery can touch a multi-gigabyte model root.
    /// Keep that work off the main actor and let pages show their structure while
    /// the first snapshot arrives.
    var isModelsLoading = false
    var isLibraryLoading = false
    var isRefreshing = false
    /// Whether a caption session is running right now.
    ///
    /// Settings → Captions offers the app's one primary action with an honest
    /// label: that pane configures captioning but once had no way to start it,
    /// so the only way in was learning the ⌥⌘C chord or finding the menu bar.
    /// Read from the session itself, so it says what the menu bar item says.
    var isCaptioning: Bool { CaptionSession.shared.isCaptioning }
    @ObservationIgnored private var modelsLoaded = false
    @ObservationIgnored private var libraryLoaded = false
    @ObservationIgnored private var modelRefreshGeneration = 0
    @ObservationIgnored private var libraryRefreshGeneration = 0
    @ObservationIgnored private var modelRefreshTask: Task<ModelInventory, Never>?
    @ObservationIgnored private var libraryRefreshTask: Task<[SessionRef], Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// Assets whose files are present but refused to load, by id → reason.
    /// Fed by LoadHealth; the observer keeps an open Models page truthful when
    /// a session fails in the background.
    var loadFailures: [String: String] = LoadHealth.all
    func needsModelRepair(_ status: AssetStatus) -> Bool {
        !status.isInstalled || loadFailures[status.id] != nil
    }
    @ObservationIgnored private var loadHealthObserver: NSObjectProtocol?

    @ObservationIgnored private var targetObserver: NSObjectProtocol?
    @ObservationIgnored private var transcriptObserver: NSObjectProtocol?

    init(preferences: Preferences = .shared) {
        // Before `preferences`, while the init accessor still applies: a
        // regular assignment would run `didSet` and broadcast a change.
        translateTo = preferences.translateTo
        self.preferences = preferences
        // The old speaker-labels switch was replaced by "Identify speakers"
        // (captionIdentifySpeakers). Drop its stale preference so it cannot
        // look like an active hidden mode.
        preferences.removeRetiredSpeakerLabelsPreference()
        loadHealthObserver = NotificationCenter.default.addObserver(
            forName: LoadHealth.changed, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.loadFailures = LoadHealth.all }
        }
        // The menu bar writes the same translate-target preference while the
        // Settings window is open, so follow it live rather than only on
        // reopen. Owned here, not by a root view — the toolbar-tabbed window
        // has no single SwiftUI root to hang an onReceive on.
        targetObserver = NotificationCenter.default.addObserver(
            forName: .syllivraTranslateTargetChanged, object: nil,
            queue: .main) { [weak self] note in
            let t = note.userInfo?["target"] as? String
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.adoptTarget(t)
            }
        }
        transcriptObserver = NotificationCenter.default.addObserver(
            forName: .syllivraTranscriptLibraryChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshLibraryAsync(force: true)
            }
        }
        enforceSettingsHonesty()
    }
    var ownedTotal: String = "—"
    /// Measured with the same inventory pass as `ownedTotal`, so the storage
    /// button does not rescan the model tree on every SwiftUI update.
    var ownedBytes: Int64 = 0
    /// Top-level entries under the models root that no current model owns.
    var orphans: [OrphanedModelFiles] = []
    /// The single in-flight download started by this settings state, by
    /// `ModelAsset.id`. Engine preparation also uses the shared coordinator;
    /// destructive actions re-check that coordinator before touching files.
    var activeDownload: String?
    var hasActiveDownloads: Bool { activeDownload != nil }
    var downloadProgress: DownloadProgress?
    var modelError: String?
    var translationEngine: TranslationEngine? = TranslationEngine.visibleSelection(TranslationEngine.selected) {
        didSet {
            guard translationEngine != oldValue else { return }
            TranslationEngine.selected = translationEngine
            NotificationCenter.default.post(name: .syllivraTranslateTargetChanged, object: nil,
                                            userInfo: ["target": translateTo as Any])
        }
    }
    var shortcutError: String?

    /// Live previews must be invalidated immediately when timing changes.
    var translationTiming = TranslationTiming.current {
        didSet {
            guard translationTiming != oldValue else { return }
            TranslationTiming.current = translationTiming
            CaptionSession.shared.translationTimingChanged()
        }
    }


    /// Mix the microphone into recognition — the one deliberate exception to
    /// "the microphone is never opened". Opt-in, loudly labelled, and the
    /// permission prompt only ever appears after this is switched on.
    var includeMic: Bool {
        get { preferences.includeMicrophone }
        set {
            guard newValue != preferences.includeMicrophone else { return }
            preferences.includeMicrophone = newValue
            // Live, not at the next start. Switching this off must release the
            // microphone immediately — leaving the input open after the user
            // said stop is the one thing this app cannot be seen doing.
            CaptionSession.shared.microphoneSettingChanged()
        }
    }

    struct RunningApp: Sendable {
        let bundleID: String
        let name: String
    }
    var runningApps: [RunningApp] = []

    /// Whether a pause in speech ends a sentence, and how long a pause has to
    /// be. Telling the caption session is what makes a running capture pick
    /// the change up.
    var speechGapEnabled: Bool {
        get { preferences.speechGapEnabled }
        set {
            guard newValue != preferences.speechGapEnabled else { return }
            preferences.speechGapEnabled = newValue
            CaptionSession.shared.speechGapChanged()
        }
    }
    /// A Double for the slider; stored as whole milliseconds.
    var speechGapHoldMs: Double {
        get { Double(preferences.speechGapHoldMs) }
        set {
            guard Int(newValue) != preferences.speechGapHoldMs else { return }
            preferences.speechGapHoldMs = Int(newValue)
            CaptionSession.shared.speechGapChanged()
        }
    }

    var style: CaptionStyle {
        get { preferences.captionStyle }
        set { preferences.captionStyle = newValue }
    }

    private func applyModelInventory(_ inventory: ModelInventory) {
        assets = inventory.assets
        loadFailures = LoadHealth.all
        let total = inventory.ownedBytes
        ownedBytes = total
        orphans = inventory.orphans
        ownedTotal = total > 0 ? ModelRegistry.format(total) : String(localized: "nothing downloaded")
        modelsLoaded = true
        isModelsLoading = false
        enforceSettingsHonesty()
    }

    func refreshModelsAsync(force: Bool = false) async {
        if modelsLoaded && !force { return }
        if !force, let task = modelRefreshTask {
            let generation = modelRefreshGeneration
            let inventory = await task.value
            guard generation == modelRefreshGeneration, !Task.isCancelled else { return }
            applyModelInventory(inventory)
            return
        }

        modelRefreshGeneration &+= 1
        let generation = modelRefreshGeneration
        isModelsLoading = true
        let task = Task.detached(priority: .userInitiated) {
            ModelRegistry.inventorySnapshot()
        }
        modelRefreshTask = task
        let inventory = await task.value
        guard generation == modelRefreshGeneration else { return }
        guard !Task.isCancelled else {
            modelRefreshTask = nil
            isModelsLoading = false
            return
        }
        modelRefreshTask = nil
        applyModelInventory(inventory)
    }

    func refreshLibraryAsync(force: Bool = false) async {
        if libraryLoaded && !force { return }
        if !force, let task = libraryRefreshTask {
            let generation = libraryRefreshGeneration
            let loadedSessions = await task.value
            guard generation == libraryRefreshGeneration, !Task.isCancelled else { return }
            sessions = loadedSessions
            libraryLoaded = true
            isLibraryLoading = false
            return
        }

        libraryRefreshGeneration &+= 1
        let generation = libraryRefreshGeneration
        isLibraryLoading = true
        let library = TranscriptStore.sessionsDir
        let task = Task.detached(priority: .userInitiated) {
            TranscriptStore.list(in: library)
        }
        libraryRefreshTask = task
        let loadedSessions = await task.value
        guard generation == libraryRefreshGeneration else { return }
        guard !Task.isCancelled else {
            libraryRefreshTask = nil
            isLibraryLoading = false
            return
        }
        libraryRefreshTask = nil
        sessions = loadedSessions
        libraryLoaded = true
        isLibraryLoading = false
    }

    /// Re-reads the settings that can claim work this Mac cannot do. Writes
    /// the corrected values directly because `didSet` does not run for
    /// assignments made while `AppState` is still initializing.
    @ObservationIgnored private var enforcingHonesty = false

    func enforceSettingsHonesty() {
        guard !enforcingHonesty else { return }
        enforcingHonesty = true
        defer { enforcingHonesty = false }
        if translationEngine != TranslationEngine.visibleSelection(translationEngine) {
            translationEngine = nil
        }
        let next = SettingsStateHonesty.reconcile(
            recognition: engine,
            recommendedRecognitionInstalled: !ASREngine.recommended.needsDownload)
        if engine != next.recognition {
            engine = next.recognition
            ASREngine.selected = next.recognition
        }
    }

    /// The in-flight download, so Cancel can actually cancel it. Before this a
    /// misclick on a multi-gigabyte model had no exit short of quitting the app.
    @ObservationIgnored private var downloadTask: Task<Bool, Never>?

    /// Download one asset. Progress is whatever the underlying API can honestly
    /// report — some give bytes, some a fraction, some nothing at all.
    @discardableResult
    func download(_ asset: ModelAsset) async -> Bool {
        guard !CaptionSession.shared.isRemovingModels else {
            modelError = String(localized: "Model files are being removed. Wait for that to finish.")
            return false
        }
        guard activeDownload == nil, let install = asset.install else { return false }
        if let required = asset.advertisedBytes,
           let available = ModelRegistry.availableDiskBytes(),
           available < required {
            modelError = String(localized: "Not enough free space for \(asset.title). Need about \(ModelRegistry.format(required)); only \(ModelRegistry.format(available)) is available.")
            await refreshModelsAsync(force: true)
            return false
        }
        activeDownload = asset.id
        downloadProgress = DownloadProgress(note: "Starting…")
        modelError = nil

        let id = asset.id
        let task = Task {
            do {
                // The same door the engines use, so pressing Download on a row a
                // running session is already fetching joins that transfer rather
                // than starting a second one into the same staging file.
                try await DownloadCoordinator.shared.run(id) {
                    try await install { p in
                        Task { @MainActor in self.downloadProgress = p }
                    }
                }
                // Fresh bytes supersede whatever damage was recorded against
                // the old ones. Only on success — a cancelled or failed fetch
                // changed nothing about the files the record describes.
                LoadHealth.clear(id)
                return true
            } catch is CancellationError {
                // The user pressed Cancel; not an error, so no red text.
            } catch let e as URLError where e.code == .cancelled {
                // URLSession's spelling of the same thing.
            } catch {
                self.modelError = error.localizedDescription
            }
            return false
        }
        downloadTask = task
        let installed = await task.value
        downloadTask = nil
        activeDownload = nil
        downloadProgress = nil
        await refreshModelsAsync(force: true)
        return installed
    }

    /// Delete the damaged files, then fetch fresh — the one recovery path for
    /// an asset that is present on disk but refuses to load.
    func redownload(_ asset: ModelAsset) async {
        await delete(asset)
        guard modelError == nil else { return }
        await download(asset)
    }

    /// Stop the in-flight download. Cancellation propagates through the
    /// URLSession awaits, so the transfer stops rather than running on unseen.
    func cancelDownload() {
        // Both, and in this order. Cancelling only our own await would leave the
        // shared transfer running with nobody watching it; cancelling only the
        // shared task would leave this one awaiting a task that is already gone.
        if let id = activeDownload {
            Task { await DownloadCoordinator.shared.cancel(id) }
        }
        downloadTask?.cancel()
    }

    /// Close admission through native drain, unlink and metadata updates. Selection
    /// is not ownership: an unselected model can still be warm and mapped.
    @discardableResult
    private func withModelRemoval(prepareForCleanup: (@MainActor () async -> Bool)? = nil,
                                  _ remove: () async -> Void) async -> Bool {
        modelError = nil
        let session = CaptionSession.shared
        guard !session.isRemovingModels else {
            modelError = String(localized: "Model files are being removed. Wait for that to finish.")
            return false
        }
        guard !session.isRunning else {
            modelError = String(localized: "Captions are running. Stop them first.")
            return false
        }
        guard !session.isProcessingTranscript else {
            modelError = String(localized: session.transcriptWorkMessage)
            return false
        }
        guard activeDownload == nil else {
            modelError = String(localized: "A download is still in progress.")
            return false
        }
        session.setRemovingModels(true)
        defer { session.setRemovingModels(false) }
        // Reserve removal in the same actor turn that checks transfers. A
        // separate check of active transfers would race a new download registration.
        guard await DownloadCoordinator.shared.beginModelRemoval() else {
            modelError = String(localized: "A download is still in progress.")
            return false
        }
        let ready: Bool
        if let prepareForCleanup {
            ready = await prepareForCleanup()
        } else {
            ready = await Task { @MainActor in await CaptionSession.shared.prepareForModelCleanup() }.value
        }
        if !ready {
            modelError = String(localized: "Stop captions before clearing this model's files.")
        } else {
            // Parent cancellation must not skip a gate and leave a live native
            // owner. This task is always awaited before touching the files.
            await Task { @MainActor in await session.releaseEverything() }.value
            if !Task.isCancelled { await remove() }
        }
        await DownloadCoordinator.shared.endModelRemoval()
        return ready && !Task.isCancelled
    }

    /// Delete after actual runtime owners drain. A busy session is refused;
    /// Delete never cancels the user's recording to reclaim a file.
    func delete(_ asset: ModelAsset, prepareForCleanup: (@MainActor () async -> Bool)? = nil) async {
        guard case .remove = asset.removal else { return }
        await withModelRemoval(prepareForCleanup: prepareForCleanup) {
            if !ModelRegistry.remove(asset) {
                modelError = String(localized: "Could not delete \(asset.title).")
            }
            await refreshModelsAsync(force: true)
        }
    }

    /// Remove only interrupted download state, leaving completed models alone.
    /// For each known incomplete asset this removes its incomplete destination
    /// plus `.part` and `.part.etag`; an installed asset is never included.
    /// Returns the approximate bytes reclaimed, or nil if the operation was
    /// refused or any partial could not be removed.
    @discardableResult
    func clearInterruptedDownloads() async -> Int64? {
        let partials: [AssetStatus] = assets.filter(\.isPartial)
        var freed: Int64?
        await withModelRemoval {
            var removed: Int64 = 0
            var failed = false
            for status in partials {
                if ModelRegistry.remove(status.asset) { removed += status.bytesOnDisk }
                else { failed = true }
            }
            await refreshModelsAsync(force: true)
            if failed { modelError = String(localized: "Some interrupted downloads could not be cleared.") }
            else { freed = removed }
        }
        return freed
    }

    /// Delete every listed old entry under the models root; current models
    /// stay. False when refused or when any entry could not be removed.
    @discardableResult
    func deleteOrphans() async -> Bool {
        let names = orphans.map(\.name)
        var removedAll = false
        await withModelRemoval {
            var failed = false
            for name in names where !ModelRegistry.removeOrphan(named: name) { failed = true }
            await refreshModelsAsync(force: true)
            if failed { modelError = String(localized: "Some old model files could not be deleted.") }
            removedAll = !failed
        }
        return removedAll
    }

    /// Remove every model the app downloaded. Returns the bytes freed, or nil if
    /// it refused or failed.
    @discardableResult
    func removeAllDownloads() async -> Int64? {
        var freed: Int64?
        await withModelRemoval {
            do { freed = try ModelRegistry.removeAllOwned() }
            catch { modelError = error.localizedDescription }
            await refreshModelsAsync(force: true)
        }
        return freed
    }


    /// Set when the change arrived FROM the notification, so echoing it back
    /// would be a loop rather than news.
    @ObservationIgnored private var applyingRemoteTarget = false

    /// Kept as state rather than read through: `adoptTarget` and the
    /// show-translation flip below depend on the previous value.
    var translateTo: String? {
        didSet {
            guard translateTo != oldValue else { return }
            preferences.translateTo = translateTo
            // Choosing a language from Off means "show me the translation";
            // a hidden row would make the choice look broken. Before posting,
            // because the observer sizes the bubble from this flag.
            if oldValue?.isEmpty != false, translateTo?.isEmpty == false, !style.showTranslation {
                style.showTranslation = true
            }
            guard !applyingRemoteTarget else { return }
            NotificationCenter.default.post(name: .syllivraTranslateTargetChanged, object: nil,
                                            userInfo: ["target": translateTo as Any])
        }
    }

    /// Adopt a target chosen elsewhere — the menu bar writes the same
    /// preference, and without this the window went on showing the old one.
    func adoptTarget(_ code: String?) {
        applyingRemoteTarget = true
        translateTo = code
        applyingRemoteTarget = false
    }
    /// The searchable target-language sheet, on shared state so the
    /// Translate-to row can raise it.
    var showTranslationPicker = false

    func refresh() async {
        if let task = refreshTask {
            await task.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performRefresh()
        }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func performRefresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        // Re-read selections from defaults. Without this the window shows
        // whatever was current when the AppState singleton was created, which
        // is one of the ways "selecting a model appears to do nothing".
        engine = ASREngine.selected
        translationEngine = TranslationEngine.visibleSelection(TranslationEngine.selected)
        // Was missing, so a target picked from the menu bar never appeared here.
        adoptTarget(preferences.translateTo)
        // The inventory is cached after its first pass. Model mutations call
        // `refreshModelsAsync(force: true)` explicitly, while ordinary window
        // reveals should not walk a multi-gigabyte tree again.
        await refreshModelsAsync()
        // Transcript discovery is intentionally deferred until the Transcripts
        // page is visible. Opening Captions or Models should not walk the
        // transcript directory at all.
        refreshRunningApps()
        refreshLaunchAtLogin()
    }

    /// Candidates for the capture-scope picker: ordinary windowed apps, plus
    /// the persisted choice even when that app is not running — the picker
    /// must never silently show "Everything" while capture is scoped.
    func refreshRunningApps() {
        var apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .filter { $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .compactMap { a in
                a.bundleIdentifier.map {
                    RunningApp(bundleID: $0, name: a.localizedName ?? $0)
                }
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if let chosen = preferences.captureAppBundleID, !apps.contains(where: { $0.bundleID == chosen }) {
            apps.insert(RunningApp(bundleID: chosen,
                                   name: String(localized: "\(CaptureScope.displayName(for: chosen)) (not running)")),
                        at: 0)
        }
        runningApps = apps
    }

    /// `keepNote` preserves a message set by `setLaunchAtLogin` — otherwise the
    /// status refresh immediately overwrites the real error with a generic one.
    func refreshLaunchAtLogin(keepNote: Bool = false) {
        let status = SMAppService.mainApp.status
        switch status {
        case .enabled:
            launchAtLogin = true
            if !keepNote { launchAtLoginNote = "" }
        case .requiresApproval:
            launchAtLogin = true
            if !keepNote {
                launchAtLoginNote = String(localized: "Approve Syllivra in System Settings → General → Login Items.")
            }
        case .notFound, .notRegistered:
            // Both are simply "not a login item yet" — NOT a signing failure.
            // Registering flips this straight to .enabled; only a thrown error
            // means something is actually wrong.
            launchAtLogin = false
            if !keepNote { launchAtLoginNote = "" }
        default:
            launchAtLogin = false
            if !keepNote { launchAtLoginNote = "" }
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        var failure: String?
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            let ns = error as NSError
            failure = "\(error.localizedDescription) [\(ns.domain) \(ns.code)]"
        }
        refreshLaunchAtLogin(keepNote: failure != nil)
        if let failure { launchAtLoginNote = failure }
        NSLog("Syllivra launchAtLogin request=\(on) -> status=\(SMAppService.mainApp.status.rawValue) "
              + "error=\(failure ?? "none")")
    }

}
