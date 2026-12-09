import Testing
import Foundation

@testable import Syllivra

@MainActor
struct OnboardingTests {
    final class Calls {
        var requests = 0
        var downloads = 0
        var starts = 0
    }

    private func isolated() throws -> (UserDefaults, String) {
        let suite = "syllivra-onboarding-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    private func model(_ defaults: UserDefaults, calls: Calls,
                       granted: @escaping () -> Bool, installed: @escaping () -> Bool) -> OnboardingModel {
        OnboardingModel(state: AppState(), defaults: defaults,
                        probe: { granted() },
                        requestPermission: { calls.requests += 1 },
                        isInstalled: installed,
                        download: { _ in calls.downloads += 1 },
                        startCaptions: { calls.starts += 1 })
    }

    @Test("a fresh setup opens on the one explanation screen")
    func freshSetupStartsAtIntro() throws {
        let (defaults, suite) = try isolated()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(model(defaults, calls: Calls(), granted: { false }, installed: { false }).phase == .intro)
    }

    @Test("a setup under way, including an old wizard step, resumes working after a relaunch",
          arguments: ["working", "permission", "setup", "finish", "welcome"])
    func resumeAfterRelaunch(_ stored: String) throws {
        let (defaults, suite) = try isolated()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(stored, forKey: "onboardingResumeStep")
        #expect(model(defaults, calls: Calls(), granted: { false }, installed: { false }).phase == .working)
        // Kept until setup completes, so a second Quit & Reopen still resumes.
        #expect(defaults.string(forKey: "onboardingResumeStep") != nil)
    }

    @Test("rerunning setup preserves the existing automatic-update choice")
    func updatePreferenceIsPreserved() throws {
        let (defaults, suite) = try isolated()
        defer { defaults.removePersistentDomain(forName: suite) }
        for enabled in [true, false] {
            defaults.set(enabled, forKey: "SUEnableAutomaticChecks")
            #expect(model(defaults, calls: Calls(), granted: { false }, installed: { false })
                .wantsAutoUpdates == enabled)
        }
    }

    @Test("one button asks for the permission and starts the download together")
    func beginRequestsAndDownloads() async throws {
        let (defaults, suite) = try isolated()
        defer { defaults.removePersistentDomain(forName: suite) }
        let calls = Calls()
        let m = model(defaults, calls: calls, granted: { false }, installed: { false })
        m.wantsAutoUpdates = true
        m.begin()
        #expect(m.phase == .working)
        #expect(calls.requests == 1)
        #expect(defaults.bool(forKey: "SUEnableAutomaticChecks"))
        #expect(defaults.string(forKey: "onboardingResumeStep") != nil)
        for _ in 0..<50 where calls.downloads == 0 { await Task.yield() }
        #expect(calls.downloads == 1)
        #expect(calls.starts == 0)
    }

    @Test("captions start exactly once, only when the model is on disk and access is granted")
    func captionsStartOnceWhenReady() async throws {
        let (defaults, suite) = try isolated()
        defer { defaults.removePersistentDomain(forName: suite) }
        let calls = Calls()
        var granted = false
        var installed = true
        let m = model(defaults, calls: calls, granted: { granted }, installed: { installed })
        m.begin()
        #expect(calls.downloads == 0)
        await m.finishIfReady()
        #expect(m.phase == .working)
        granted = true
        installed = false
        await m.finishIfReady()
        #expect(m.phase == .working)
        installed = true
        await m.finishIfReady()
        await m.finishIfReady()
        #expect(m.phase == .done)
        #expect(calls.starts == 1)
        #expect(defaults.integer(forKey: "onboardingCompletedVersion") == Onboarding.currentVersion)
        #expect(defaults.string(forKey: "onboardingResumeStep") == nil)
    }
}
