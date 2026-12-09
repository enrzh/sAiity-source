import Foundation

@testable import Syllivra

/// Runs `body` with `Preferences.shared` backed by a private, empty suite,
/// so a test never writes the user's real preferences domain. The suite is
/// deleted afterwards. Task-local: parallel tests each see their own.
func withIsolatedPreferences<R>(_ body: (Preferences) throws -> R) rethrows -> R {
    let (preferences, suite) = makeIsolatedPreferences()
    defer { preferences.defaults.removePersistentDomain(forName: suite) }
    return try Preferences.$overrideForTests.withValue(preferences) { try body(preferences) }
}

@MainActor
func withIsolatedPreferences<R>(_ body: @MainActor (Preferences) async throws -> R) async rethrows -> R {
    let (preferences, suite) = makeIsolatedPreferences()
    defer { preferences.defaults.removePersistentDomain(forName: suite) }
    return try await Preferences.$overrideForTests.withValue(preferences) { try await body(preferences) }
}

private func makeIsolatedPreferences() -> (Preferences, String) {
    let suite = "SyllivraTests.Preferences.\(UUID().uuidString)"
    // A fresh suite name cannot fail to open.
    let defaults = UserDefaults(suiteName: suite)!
    return (Preferences(defaults: defaults), suite)
}
