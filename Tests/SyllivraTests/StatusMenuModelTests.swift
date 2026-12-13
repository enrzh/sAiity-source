import AppKit
import Carbon.HIToolbox
import Testing

@testable import Syllivra

/// The menu-bar menu, by state. The order and the conditional entries are
/// the design (ux-plan §3.1); a change here is a change to the menu.
@MainActor
struct StatusMenuModelTests {
    private func input(_ session: CaptionSessionState = .idle) -> StatusMenuModel.Input {
        StatusMenuModel.Input(
            session: session, statusLine: "Captions off", recordingMinutes: nil,
            bubbleHidden: false, translateTo: nil, targets: ["en", "de"],
            needsSetup: false, failureAction: nil,
            toggleShortcut: HotKeyCenter.Action.toggleCaptions.defaultShortcut,
            bubbleShortcut: HotKeyCenter.Action.toggleBubble.defaultShortcut)
    }

    private func titles(_ entries: [StatusMenuModel.Entry]) -> [String] {
        entries.map { $0.title ?? "—" }
    }

    private func action(_ entries: [StatusMenuModel.Entry], _ wanted: StatusMenuModel.Action)
        -> (title: String, key: StatusMenuModel.KeyEquivalent?, enabled: Bool, checked: Bool)? {
        for entry in entries {
            if case let .action(a, title, key, enabled, checked) = entry, a == wanted {
                return (title, key, enabled, checked)
            }
        }
        return nil
    }

    @Test("idle, set up: status, Start, Hide, Translate To, Transcripts, Settings, Updates, Quit")
    func idleOrder() {
        let entries = StatusMenuModel.entries(input())
        #expect(titles(entries) == [
            "Captions off", "—",
            String(localized: "Start captions"),
            String(localized: "Translate to"), "—",
            String(localized: "Transcripts…"), String(localized: "Settings…"),
            String(localized: "Check for updates…"), "—", String(localized: "Quit Syllivra"),
        ])
        // At most eight things to choose from.
        let actionable = entries.filter { if case .action = $0 { true } else if case .submenu = $0 { true } else { false } }
        #expect(actionable.count <= 8)
    }

    @Test("shortcuts are key equivalents at the right, not text in the title")
    func shortcutsAreKeyEquivalents() {
        let entries = StatusMenuModel.entries(input())
        let start = action(entries, .toggleCaptions)
        #expect(start?.title == String(localized: "Start captions"))
        #expect(start?.key == .init(character: "c", modifiers: [.option, .command]))
        #expect(action(entries, .settings)?.key == .init(character: ",", modifiers: .command))
        for title in titles(entries) { #expect(!title.contains("⌘"), "\(title) carries a shortcut") }
        // A shortcut the user cleared, or one a menu cannot show, shows nothing.
        var cleared = input()
        cleared.toggleShortcut = nil
        #expect(action(StatusMenuModel.entries(cleared), .toggleCaptions)?.key == nil)
        #expect(StatusMenuModel.keyEquivalent(for: Shortcut(keyCode: UInt32(kVK_ANSI_Grave),
                                                            modifiers: UInt32(cmdKey))) == nil)
        #expect(StatusMenuModel.keyEquivalent(for: Shortcut(keyCode: UInt32(kVK_F5),
                                                            modifiers: UInt32(controlKey)))?.modifiers == .control)
    }

    @Test("running: Stop, and a saving transcript replaces the status line")
    func runningAndRecording() {
        var running = input(.running)
        running.statusLine = "Listening"
        #expect(action(StatusMenuModel.entries(running), .toggleCaptions)?.title == String(localized: "Stop captions"))
        running.recordingMinutes = 12
        let entries = StatusMenuModel.entries(running)
        #expect(entries.first == .status(String(localized: "Saving transcript · \(12) min"), recording: true))
        // Starting is still Stop; stopping is disabled.
        #expect(action(StatusMenuModel.entries(input(.starting)), .toggleCaptions)?.title == String(localized: "Stop captions"))
        let stopping = action(StatusMenuModel.entries(input(.stopping)), .toggleCaptions)
        #expect(stopping?.title == String(localized: "Stopping…"))
        #expect(stopping?.enabled == false)
    }

    @Test("one captions row: Start, Stop, or Show while running hidden")
    func hiddenBubble() {
        var hidden = input()
        hidden.bubbleHidden = true
        // Off and hidden: Start (which shows the bubble), no separate Show.
        #expect(action(StatusMenuModel.entries(hidden), .toggleCaptions)?.title == String(localized: "Start captions"))
        #expect(action(StatusMenuModel.entries(hidden), .toggleBubble) == nil)
        hidden.session = .running
        #expect(action(StatusMenuModel.entries(hidden), .toggleBubble)?.title == String(localized: "Show captions"))
        #expect(action(StatusMenuModel.entries(hidden), .toggleCaptions) == nil)
        hidden.bubbleHidden = false
        #expect(action(StatusMenuModel.entries(hidden), .toggleCaptions)?.title == String(localized: "Stop captions"))
        #expect(action(StatusMenuModel.entries(hidden), .toggleBubble) == nil)
    }

    @Test("Translate To: Off, the recent languages with the current one checked, Other Language…")
    func translateSubmenu() throws {
        var translating = input()
        translating.translateTo = "fr"
        let entries = StatusMenuModel.entries(translating)
        let children = try #require(entries.compactMap { entry -> [StatusMenuModel.Entry]? in
            if case let .submenu(_, children) = entry { children } else { nil }
        }.first)
        #expect(action(children, .translate(nil))?.checked == false)
        #expect(action(children, .translate("fr"))?.checked == true)
        #expect(action(children, .translate("en"))?.checked == false)
        #expect(action(children, .otherLanguage) != nil)
        #expect(action(StatusMenuModel.entries(input()).flatMap { entry -> [StatusMenuModel.Entry] in
            if case let .submenu(_, c) = entry { c } else { [] }
        }, .translate(nil))?.checked == true)
    }

    @Test("one conditional action: the failure's fix wins over Finish Setup")
    func oneConditionalAction() {
        var setup = input()
        setup.needsSetup = true
        #expect(action(StatusMenuModel.entries(setup), .finishSetup) != nil)
        setup.failureAction = .openPrivacySettings
        let entries = StatusMenuModel.entries(setup)
        #expect(action(entries, .failure(.openPrivacySettings))?.title == String(localized: "Open System Settings"))
        #expect(action(entries, .finishSetup) == nil)
        #expect(action(StatusMenuModel.entries(input()), .finishSetup) == nil)
    }

    @Test("a hot key and the open menu's key equivalent toggle once, not twice")
    func onePressOneAction() {
        let center = HotKeyCenter.shared
        let t = Date(timeIntervalSinceReferenceDate: 1_000_000)
        #expect(center.claim(.toggleCaptions, now: t))
        #expect(!center.claim(.toggleCaptions, now: t.addingTimeInterval(0.1)))
        #expect(center.claim(.toggleBubble, now: t.addingTimeInterval(0.1)))
        #expect(center.claim(.toggleCaptions, now: t.addingTimeInterval(1)))
        // Only shortcuts the menu shows are de-duplicated; copy, clear and
        // recent keep acting on every press.
        #expect(StatusMenuModel.menuShownHotKeys == [.toggleCaptions, .toggleBubble])
        for case let .action(action, _, key?, _, _) in StatusMenuModel.entries(input()) {
            if let hotKey = action.hotKey { #expect(StatusMenuModel.menuShownHotKeys.contains(hotKey)) }
            _ = key
        }
    }

    @Test("built menus keep disabled items disabled")
    func builtMenuKeepsDisabledItems() {
        let status = StatusMenu(captions: CaptionPipeline())
        let menu = status.builtMenu(StatusMenuModel.entries(input(.stopping)))
        menu.update()
        #expect(!menu.autoenablesItems)
        let stopping = menu.items.first { $0.title == String(localized: "Stopping…") }
        #expect(stopping?.isEnabled == false)
        let sub = menu.items.first { $0.submenu != nil }?.submenu
        #expect(sub?.autoenablesItems == false)

        var idle = input()
        idle.session = .idle
        let bubble = status.builtMenu(StatusMenuModel.bubbleEntries(idle))
        bubble.update()
        #expect(bubble.items.first?.title == String(localized: "Save this session"))
        #expect(bubble.items.first?.isEnabled == false)
    }
}

@MainActor
struct BubbleMenuModelTests {
    @Test("the bubble's menu: save the session, hide, translate, reset, stop, settings")
    func bubbleMenu() {
        var input = StatusMenuModel.Input(
            session: .running, statusLine: "Listening", recordingMinutes: nil,
            bubbleHidden: false, translateTo: nil, targets: ["en"],
            needsSetup: false, failureAction: nil, toggleShortcut: nil, bubbleShortcut: nil)
        let titles = StatusMenuModel.bubbleEntries(input).map { $0.title ?? "—" }
        #expect(titles == [
            String(localized: "Save this session"), "—",
            String(localized: "Hide captions"), String(localized: "Translate to"),
            String(localized: "Reset position"), "—",
            String(localized: "Stop captions"), String(localized: "Settings…"),
        ])
        input.session = .idle
        guard case let .action(_, _, _, enabled, _) = StatusMenuModel.bubbleEntries(input)[0] else {
            Issue.record("first entry is not an action"); return
        }
        #expect(!enabled, "nothing to save while captions are off")
    }
}
