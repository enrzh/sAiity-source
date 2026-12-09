import Foundation

@testable import Syllivra

/// Runs `body` with `Preferences.shared` backed by a private, empty,
/// in-memory store, so a test never writes the user's real preferences
/// domain and leaves nothing on disk. Task-local: parallel tests each see
/// their own.
func withIsolatedPreferences<R>(_ body: (Preferences) throws -> R) rethrows -> R {
    let preferences = Preferences(defaults: InMemoryDefaults())
    return try Preferences.$overrideForTests.withValue(preferences) { try body(preferences) }
}

@MainActor
func withIsolatedPreferences<R>(_ body: @MainActor (Preferences) async throws -> R) async rethrows -> R {
    let preferences = Preferences(defaults: InMemoryDefaults())
    return try await Preferences.$overrideForTests.withValue(preferences) { try await body(preferences) }
}

/// A `UserDefaults` that keeps its values in memory.
///
/// A real suite cannot be cleaned up reliably: `removePersistentDomain`
/// empties it, but cfprefsd writes an empty plist into ~/Library/Preferences
/// later, even after the file was deleted. Foundation's typed accessors
/// (`bool(forKey:)`, `set(_:Int, forKey:)`, …) all go through these three
/// primitives, so reads and writes behave as they do on disk.
final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    private let lock = NSLock()

    init() {
        // Never written: every primitive below is overridden.
        super.init(suiteName: "SyllivraTests.InMemoryPreferences")!
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.withLock { values[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock { values[defaultName] = value }
    }

    override func removeObject(forKey defaultName: String) {
        lock.withLock { values[defaultName] = nil }
    }
}
