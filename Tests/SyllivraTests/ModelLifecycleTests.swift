import AVFoundation
import Testing

@testable import Syllivra

// AppDelegate preparation observes the process-wide CaptionSession admission.
// Keep its tests in the same serial namespace as model-removal operations.
extension SavedTranscriptOperationTests {
@MainActor
@Suite struct ModelLifecycleTests {
    @Test("Post-eviction evidence and reacquisition wait for actual native release acknowledgement")
    func evictionEvidenceWaitsForNativeRelease() async throws {
        final class ReleaseGate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Never>?
            var entered: Bool { lock.withLock { continuation != nil } }
            func wait() async {
                await withCheckedContinuation { value in lock.withLock { continuation = value } }
            }
            func open() {
                let value = lock.withLock { let value = continuation; continuation = nil; return value }
                value?.resume()
            }
        }
        let gate = ReleaseGate(), backend = FakeLifecycleBackend()
        backend.onRelease = { await gate.wait() }
        let pool = ASRBackendPool(makeBackend: { backend }, idleEvictionDelay: .milliseconds(5))
        try await pool.prepare(locale: Locale(identifier: "en")) { _ in }
        let deadline = ContinuousClock.now + .seconds(2)
        while !gate.entered, ContinuousClock.now < deadline { await Task.yield() }
        try #require(gate.entered)
        #expect(!pool.isPrepared)
        var acquired = false
        let next = Task {
            let lease = try await pool.acquire(locale: Locale(identifier: "en")) { _ in }
            acquired = true
            return lease
        }
        try await Task.sleep(for: .milliseconds(15))
        #expect(!acquired && backend.prepares == 1)
        gate.open()
        let lease = try await next.value
        #expect(acquired && backend.prepares == 2 && pool.isPrepared)
        backend.onRelease = nil
        await pool.release(lease, discard: true)
    }
    @Test("preparation state follows acquisition and confirmed idle eviction")
    func actualWarmState() async throws {
        let backend = FakeLifecycleBackend()
        let pool = ASRBackendPool(makeBackend: { backend }, idleEvictionDelay: .milliseconds(20))
        #expect(!pool.isPrepared)
        let lease = try await pool.acquire(locale: Locale(identifier: "en")) { _ in }
        #expect(pool.isPrepared)
        await pool.release(lease, discard: false)
        let deadline = ContinuousClock.now + .seconds(2)
        while backend.releases < 1, ContinuousClock.now < deadline { await Task.yield() }
        #expect(backend.releases == 1, "an idle backend was never evicted")
        #expect(!pool.isPrepared)
        let second = try await pool.acquire(locale: Locale(identifier: "en")) { _ in }
        #expect(pool.isPrepared && backend.prepares == 2)
        await pool.release(second, discard: true)
        #expect(!pool.isPrepared && backend.releases == 2)
    }
    @Test("changing a supported target keeps the same resident translation model and native leases")
    func targetChangeKeepsResidentTranslator() {
        let runtime = TranslationRuntime()
        let translator = TranslationProcedureTests.Engine()
        runtime.active = translator
        runtime.engine = .madlad
        runtime.ready = true
        runtime.preparedTarget = "de"
        runtime.beginUse()
        #expect(runtime.retargetPreparedModel(to: "en"))
        #expect(runtime.preparedTarget == "en")
        #expect(runtime.active === translator)
        #expect(runtime.users == 1)
        #expect(!runtime.retargetPreparedModel(to: "unsupported-language"))
        #expect(runtime.preparedTarget == "en")
        runtime.endUse()
        runtime.ready = false
        #expect(!runtime.retargetPreparedModel(to: "de"))
    }

    @Test("An expired waiter cannot acquire a model whose earlier shared load finishes later")
    func existingLoadStillHonorsWaiterDeadline() async throws {
        let gate = ContinuationGate(), backend = FakeLifecycleBackend()
        backend.preparationGate = gate
        let pool = ASRBackendPool(makeBackend: { backend })
        let loading = Task { try await pool.prepare(locale: Locale(identifier: "en")) { _ in } }
        let waitingUntil = ContinuousClock.now + .seconds(2)
        while !gate.entered, ContinuousClock.now < waitingUntil { await Task.yield() }
        try #require(gate.entered)
        // Fixed before the task exists: computed inside it, a late-scheduled
        // task would get a fresh 5 ms and acquire the finished load.
        let deadline = ContinuousClock.now + .milliseconds(5)
        let expired = Task {
            try await LocalGeneration.$deadline.withValue(deadline) {
                try await pool.acquire(locale: Locale(identifier: "en")) { _ in }
            }
        }
        try await Task.sleep(for: .milliseconds(15))
        gate.open()
        try await loading.value
        do {
            let unexpected = try await expired.value
            Issue.record("Expired waiter acquired the native model")
            await pool.release(unexpected, discard: false)
        } catch { #expect(error is CancellationError) }
        #expect(backend.prepares == 1 && backend.releases == 0 && !pool.hasActiveLeaseForTests)
        let lease = try await pool.acquire(locale: Locale(identifier: "en")) { _ in }
        await pool.release(lease, discard: true)
    }
    @Test("translator lifetime waits for every native user before allowing teardown")
    func translatorWaitsForAllUsers() async {
        let runtime = TranslationRuntime()
        runtime.beginUse()
        runtime.beginUse()
        var finished = false
        let wait = Task { @MainActor in await runtime.waitUntilIdle(); finished = true }
        await Task.yield()
        runtime.endUse()
        await Task.yield()
        #expect(!finished)
        #expect(runtime.users == 1)
        runtime.endUse()
        await wait.value
        #expect(finished)
        #expect(runtime.users == 0)
    }

    @Test("caption teardown returns its lease once and retains warm model weights")
    func captionResourcesReturnLease() async throws {
        let backend = FakeLifecycleBackend()
        let resources = CaptionSessionResources(makeBackend: { backend })
        resources.backend = try await resources.pool.acquire(locale: Locale(identifier: "en")) { _ in }
        await resources.stopAudio()
        await resources.stopAudio()
        #expect(backend.stops == 1)
        #expect(backend.releases == 0)
        #expect(resources.backend == nil)
        #expect(resources.pool.preparedForTests)
        #expect(!resources.pool.hasActiveLeaseForTests)
        await resources.pool.invalidate()
    }
    final class FakeLifecycleBackend: TranscriptionBackend, @unchecked Sendable {
        let name = "Lifecycle test backend"
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        var prepares = 0
        var starts = 0
        var stops = 0
        var releases = 0
        var preparationGate: ContinuationGate?
        var onRelease: (@Sendable () async -> Void)?

        var inputFormat: AVAudioFormat? { get async { format } }

        func prepare(locale: Locale,
                     progress: @escaping @Sendable (String) -> Void) async throws {
            prepares += 1
            if let preparationGate { await preparationGate.wait() }
        }

        func start(onChunk: @escaping @Sendable (TranscriptChunk) -> Void) async throws {
            starts += 1
        }

        func feed(_ buffer: AVAudioPCMBuffer) {}

        func stop() async {
            stops += 1
        }

        func release() async {
            releases += 1
            await onRelease?()
        }
    }

    @Test("captions reuse a prewarmed backend")
    func warmBackendIsShared() async throws {
        var created = 0
        let backend = FakeLifecycleBackend()
        let pool = ASRBackendPool(
            makeBackend: {
                created += 1
                return backend
            },
            idleEvictionDelay: .seconds(5))

        try await pool.prepare(locale: Locale(identifier: "en-US")) { _ in }
        let captionBackend = try await pool.acquire(locale: Locale(identifier: "en-US")) { _ in }
        await pool.release(captionBackend, discard: false)

        #expect(created == 1)
        #expect(backend.prepares == 1)
        #expect(backend.releases == 0)
    }

    @Test("a second ASR consumer cannot acquire while the first is active")
    func activeLeaseIsExclusive() async throws {
        let pool = ASRBackendPool(makeBackend: { FakeLifecycleBackend() },
                                  idleEvictionDelay: .seconds(5))
        let first = try await pool.acquire(locale: Locale(identifier: "en-US")) { _ in }

        await #expect(throws: ASRBackendPool.Error.busy) {
            _ = try await pool.acquire(locale: Locale(identifier: "en-US")) { _ in }
        }

        await pool.release(first, discard: false)
    }

    @Test("invalidating a shared pool does not steal an active lease")
    func invalidationDoesNotReleaseActiveLease() async throws {
        let backend = FakeLifecycleBackend()
        let pool = ASRBackendPool(makeBackend: { backend },
                                  idleEvictionDelay: .seconds(5))
        let lease = try await pool.acquire(locale: Locale(identifier: "en-US")) { _ in }

        await pool.invalidate()

        #expect(backend.releases == 0)
        await pool.release(lease, discard: true)
        #expect(backend.releases == 1)
    }

    @Test("idle ASR eviction releases the model after the grace period")
    func idleASREvictionReleasesModel() async throws {
        let backend = FakeLifecycleBackend()
        let pool = ASRBackendPool(makeBackend: { backend },
                                  idleEvictionDelay: .milliseconds(100))
        let lease = try await pool.acquire(locale: Locale(identifier: "en-US")) { _ in }
        await pool.release(lease, discard: false)
        for _ in 0..<40 {
            if backend.releases == 1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(backend.releases == 1)
    }

    @Test("cancelling idle eviction keeps the resource warm")
    func cancellingIdleEvictionKeepsResourceWarm() async throws {
        let evictor = IdleEviction()
        var evictions = 0
        evictor.schedule(after: .milliseconds(100), shouldEvict: { true }) { evictions += 1 }
        evictor.cancel()
        try await Task.sleep(for: .milliseconds(300))

        #expect(evictions == 0)
    }

    @Test("idle eviction runs only when the resource is still idle")
    func idleEvictionChecksEligibility() async throws {
        let evictor = IdleEviction()
        var evictions = 0
        evictor.schedule(after: .milliseconds(100), shouldEvict: { false }) { evictions += 1 }
        try await Task.sleep(for: .milliseconds(300))

        #expect(evictions == 0)
    }

    @Test("critical memory pressure cancels a pending translator eviction")
    func criticalPressureCancelsTranslatorEviction() async throws {
        let app = CaptionPipeline()
        app.translation.armEvictionForTests(after: .milliseconds(100))

        #expect(app.translation.evictionScheduledForTests)
        app.translation.handleMemoryPressure(.critical)
        try await Task.sleep(for: .milliseconds(300))

        #expect(!app.translation.evictionScheduledForTests)
        #expect(!app.translation.readyForTests)
    }
}
}

final class ContinuationGate: @unchecked Sendable {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false

    func wait() async {
        entered = true
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func open() {
        continuation?.resume()
        continuation = nil
    }
}
