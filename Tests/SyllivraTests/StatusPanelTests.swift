import AppKit
import Testing

@testable import Syllivra

/// The menu-bar panel: keyboard navigation over the model's entries,
/// submenu push, type-ahead, key equivalents, and where it opens.
@MainActor
struct StatusPanelTests {
    private func input(_ session: CaptionSessionState = .idle, translateTo: String? = nil,
                       failure: CaptionPipeline.StartFailureAction? = nil) -> StatusMenuModel.Input {
        StatusMenuModel.Input(
            session: session, statusLine: "Captions off", recordingMinutes: nil,
            bubbleHidden: false, translateTo: translateTo, targets: ["en", "de"],
            needsSetup: false, failureAction: failure,
            toggleShortcut: HotKeyCenter.Action.toggleCaptions.defaultShortcut,
            bubbleShortcut: HotKeyCenter.Action.toggleBubble.defaultShortcut)
    }

    private func model(_ input: StatusMenuModel.Input) -> StatusPanelModel {
        StatusPanelModel(entries: StatusMenuModel.entries(input))
    }

    private func highlightedTitle(_ m: StatusPanelModel) -> String? {
        m.highlighted.flatMap { m.rows[$0].title }
    }

    @Test("the status line is the header, not a row; the lead row is Start")
    func headerAndRows() {
        let m = model(input())
        #expect(m.status?.title == "Captions off")
        #expect(m.rows.first?.title == String(localized: "Start captions"))
        #expect(!m.rows.contains { if case .status = $0 { true } else { false } })
    }

    @Test("↓ and ↑ skip separators, wrap, and start from nothing like a menu")
    func arrowKeys() {
        let m = model(input())
        #expect(m.highlighted == nil)
        m.move(+1)
        #expect(highlightedTitle(m) == String(localized: "Start captions"))
        m.move(-1)
        #expect(highlightedTitle(m) == String(localized: "Quit Syllivra"))
        m.move(+1)
        #expect(highlightedTitle(m) == String(localized: "Start captions"))
        m.move(+1); m.move(+1)
        #expect(highlightedTitle(m) == String(localized: "Translate to"))
        m.moveToEnd(last: true)
        #expect(highlightedTitle(m) == String(localized: "Quit Syllivra"))
        m.moveToEnd(last: false)
        #expect(highlightedTitle(m) == String(localized: "Start captions"))
        for index in m.rows.indices where m.highlighted == index {
            #expect(m.isSelectable(index))
        }
    }

    @Test("a disabled row is skipped and does nothing")
    func disabledRows() {
        let m = model(input(.stopping))
        let stopping = m.rows.firstIndex { $0.title == String(localized: "Stopping…") }
        #expect(stopping != nil)
        #expect(m.isSelectable(stopping!) == false)
        #expect(m.activate(stopping!) == .nothing)
        m.move(+1)
        #expect(m.highlighted != stopping)
    }

    @Test("Return runs the highlighted action")
    func returnPerforms() {
        let m = model(input())
        m.move(+1)
        #expect(m.activate() == .perform(.toggleCaptions))
    }

    @Test("Translate to pushes a page on the current choice; ← and Esc go back to its row")
    func submenuPush() {
        let m = model(input(translateTo: "de"))
        let row = m.rows.firstIndex { $0.title == String(localized: "Translate to") }!
        m.highlighted = row
        #expect(m.openSubmenu())
        #expect(m.pushed?.title == String(localized: "Translate to"))
        #expect(highlightedTitle(m) == AppLanguage(code: "de").displayName)
        #expect(m.activate() == .perform(.translate("de")))
        #expect(m.back())
        #expect(m.pushed == nil)
        #expect(m.highlighted == row)
        #expect(!m.back())
    }

    @Test("an open submenu follows new entries without closing")
    func liveUpdate() {
        let m = model(input(translateTo: nil))
        m.highlighted = m.rows.firstIndex { $0.title == String(localized: "Translate to") }
        _ = m.openSubmenu()
        m.update(StatusMenuModel.entries(input(.running, translateTo: "en")), startedAt: Date())
        #expect(m.pushed != nil)
        let checked = m.rows.compactMap { entry -> String? in
            if case let .action(_, title, _, _, true) = entry { title } else { nil }
        }
        #expect(checked == [AppLanguage(code: "en").displayName])
        #expect(m.startedAt != nil)
    }

    @Test("type-ahead finds rows by their first letters and cycles on repeats")
    func typeAhead() {
        let m = model(input())
        let now = Date()
        m.typeAhead("s", now: now)
        #expect(highlightedTitle(m) == String(localized: "Start captions"))
        m.typeAhead("s", now: now.addingTimeInterval(2))
        #expect(highlightedTitle(m) == String(localized: "Settings…"))
        m.typeAhead("q", now: now.addingTimeInterval(4))
        #expect(highlightedTitle(m) == String(localized: "Quit Syllivra"))
    }

    @Test("key equivalents shown in the panel resolve to their actions")
    func keyEquivalents() {
        let m = model(input())
        #expect(m.action(forKey: ",", modifiers: .command) == .settings)
        #expect(m.action(forKey: "q", modifiers: .command) == .quit)
        #expect(m.action(forKey: "q", modifiers: [.command, .shift]) == nil)
        if let key = StatusMenuModel.keyEquivalent(for: HotKeyCenter.Action.toggleCaptions.defaultShortcut) {
            #expect(m.action(forKey: key.character, modifiers: key.modifiers) == .toggleCaptions)
        }
    }

    @Test("every panel row has a glyph, and key hints read as keycaps")
    func symbolsAndKeycaps() {
        for entry in StatusMenuModel.entries(input(failure: .openPrivacySettings)) {
            if case let .action(action, _, _, _, _) = entry { #expect(action.symbol != nil) }
        }
        #expect(StatusPanelView.keycaps(.init(character: ",", modifiers: .command)) == ["⌘", ","])
        #expect(StatusPanelView.keycaps(.init(character: "c", modifiers: [.control, .option])) == ["⌃", "⌥", "C"])
        #expect(StatusPanelView.clock(65) == "1:05")
        #expect(StatusPanelView.clock(3_725) == "1:02:05")
    }

    @Test("placement: under the item, inside the screen, near the right edge and on a second display")
    func placement() {
        let size = NSSize(width: 260, height: 400)
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 875)   // visible frame under a 25 pt bar
        let item = NSRect(x: 600, y: 875, width: 24, height: 24)
        let frame = StatusPanelPlacement.frame(size: size, anchor: item, visible: screen)
        #expect(frame.minX == item.minX - KitCapsule.windowInset)
        #expect(frame.maxY <= item.minY + KitCapsule.windowInset)
        #expect(frame.size == size)

        let edge = NSRect(x: 1420, y: 875, width: 24, height: 24)
        let pushed = StatusPanelPlacement.frame(size: size, anchor: edge, visible: screen)
        #expect(pushed.maxX <= screen.maxX + KitCapsule.windowInset)

        let second = NSRect(x: 1440, y: -200, width: 1920, height: 1055)
        let item2 = NSRect(x: 3000, y: 855, width: 24, height: 24)
        let there = StatusPanelPlacement.frame(size: size, anchor: item2, visible: second)
        #expect(second.insetBy(dx: -KitCapsule.windowInset, dy: -KitCapsule.windowInset).contains(there))

        let tall = StatusPanelPlacement.frame(size: NSSize(width: 260, height: 2000), anchor: item, visible: screen)
        #expect(tall.minY >= screen.minY)
    }
}
