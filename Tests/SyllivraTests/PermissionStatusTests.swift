import Foundation
import Testing

@testable import Syllivra

@Suite struct PermissionStatusTests {
    @Test("Screen Recording reads Not asked until the app has asked, then Off until granted")
    func screenRecordingStatus() {
        #expect(AppPermission.screenRecordingStatus(granted: false, asked: false) == .notAsked)
        #expect(AppPermission.screenRecordingStatus(granted: false, asked: true) == .off)
        #expect(AppPermission.screenRecordingStatus(granted: true, asked: false) == .granted)
        #expect(AppPermission.screenRecordingStatus(granted: true, asked: true) == .granted)
    }

    @Test("the asked flag is read per permission from the stored key")
    func askedFlagUsesStoredKey() throws {
        let suite = "PermissionStatusTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        #expect(!AppPermission.screenRecording.wasAsked(in: preferences))
        defaults.set(true, forKey: "permissionAsked.screenRecording")
        #expect(AppPermission.screenRecording.wasAsked(in: preferences))
        #expect(!AppPermission.microphone.wasAsked(in: preferences))
    }
}
