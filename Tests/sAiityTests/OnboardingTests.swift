import Testing
import Foundation

@testable import sAiity

struct OnboardingTests {
    @MainActor @Test("setup resume is consumed from its supplied preference domain")
    func dupResumeUsesIsolatedDefaults() throws {
        let suite = "saiity-resume-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(OnboardingStep.permission.rawValue, forKey: "onboardingResumeStep")
        #expect(OnboardingModel(state: AppState(), defaults: defaults).step == .permission)
        #expect(defaults.object(forKey: "onboardingResumeStep") == nil)
    }

    @MainActor @Test("rerunning setup preserves the existing automatic-update choice")
    func updatePreferenceIsPreserved() throws {
        let suite = "saiity-onboarding-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState()
        for enabled in [true, false] {
            defaults.set(enabled, forKey: "SUEnableAutomaticChecks")
            #expect(OnboardingModel(state: state, defaults: defaults).wantsAutoUpdates == enabled)
        }
    }
    @Test("onboarding asks for setup before contextual permissions")
    func setupComesFirst() {
        #expect(OnboardingStep.allCases == [.setup, .permission, .finish])
    }
}
