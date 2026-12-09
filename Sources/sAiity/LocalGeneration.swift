import Foundation

/// Deadline, model-load timing and load-health bookkeeping for local models.
enum LocalGeneration {
    @TaskLocal static var deadline: ContinuousClock.Instant?
    @TaskLocal static var timingObserver: (@MainActor @Sendable (DiagnosticsRuntimeTiming) -> Void)?

    static func checkDeadline() throws {
        try Task.checkCancellation()
        if let deadline, ContinuousClock.now >= deadline { throw CancellationError() }
    }

    static func loadModel<T>(assetID: String? = nil, _ load: () async throws -> T,
                             onTiming: (@MainActor (DiagnosticsRuntimeTiming) -> Void)? = nil) async throws -> T {
        try checkDeadline()
        let started = ContinuousClock.now
        let record: @MainActor () -> Void = {
            let timing = DiagnosticsRuntimeTiming(date: Date(), operation: "model.load",
                seconds: seconds(started.duration(to: .now)), cold: true, modelLoadCount: 1)
            if let onTiming { onTiming(timing) }
            else {
                Diagnostics.recordTiming(operation: timing.operation, seconds: timing.seconds, cold: timing.cold,
                                         runID: timing.runID, modelLoadCount: timing.modelLoadCount)
            }
        }
        let model: T
        do { model = try await load() }
        catch {
            await record()
            if let assetID, LoadHealth.shouldRecordLoadFailure(error) {
                await MainActor.run {
                    LoadHealth.recordFailureIfInstalled(assetID, reason: DiagnosticsRedactor.redact(error.localizedDescription))
                }
            }
            throw error
        }
        await record()
        if let assetID { await MainActor.run { LoadHealth.clear(assetID) } }
        try checkDeadline()
        return model
    }

    @MainActor
    static func recordModelTiming(_ operation: String, since started: ContinuousClock.Instant,
                                  cold: Bool, loads: Int? = nil, calls: Int? = nil) {
        Diagnostics.recordTiming(operation: operation, seconds: seconds(started.duration(to: .now)), cold: cold,
                                 modelLoadCount: loads, modelCallCount: calls)
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
