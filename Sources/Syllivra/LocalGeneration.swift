import Foundation

/// Deadline and load-health bookkeeping for local models.
enum LocalGeneration {
    @TaskLocal static var deadline: ContinuousClock.Instant?

    static func checkDeadline() throws {
        try Task.checkCancellation()
        if let deadline, ContinuousClock.now >= deadline { throw CancellationError() }
    }

    static func loadModel<T>(assetID: String? = nil, _ load: () async throws -> T) async throws -> T {
        try checkDeadline()
        let model: T
        do { model = try await load() }
        catch {
            if let assetID, LoadHealth.shouldRecordLoadFailure(error) {
                await MainActor.run {
                    LoadHealth.recordFailureIfInstalled(assetID, reason: DiagnosticsRedactor.redact(error.localizedDescription))
                }
            }
            throw error
        }
        if let assetID { await MainActor.run { LoadHealth.clear(assetID) } }
        try checkDeadline()
        return model
    }
}
