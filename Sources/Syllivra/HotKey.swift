import AppKit
import Carbon.HIToolbox

/// A global keyboard shortcut.
///
/// Carbon's `RegisterEventHotKey` is used rather than
/// `NSEvent.addGlobalMonitorForEvents` deliberately: a global *keyboard* monitor
/// requires Accessibility permission, which would be a second scary prompt on
/// top of Screen Recording. Carbon hot keys need no permission at all. The API
/// is ancient but it is not deprecated and it is what every menu-bar utility
/// still uses.
struct Shortcut: Equatable, Codable, Sendable {
    var keyCode: UInt32
    var modifiers: UInt32      // Carbon modifier mask

    /// ⌥⌘C — unclaimed by macOS and by the apps this sits on top of.
    static let defaultToggle = Shortcut(keyCode: UInt32(kVK_ANSI_C),
                                        modifiers: UInt32(optionKey | cmdKey))

    var displayString: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey)  != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey)   != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey)     != 0 { s += "⌘" }
        return s + (Self.keyName(keyCode) ?? "?")
    }

    static func keyName(_ code: UInt32) -> String? {
        let map: [Int: String] = [
            kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D",
            kVK_ANSI_E: "E", kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H",
            kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
            kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P",
            kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
            kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
            kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
            kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
            kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7",
            kVK_ANSI_8: "8", kVK_ANSI_9: "9",
            kVK_Space: String(localized: "Space"), kVK_Return: "↩", kVK_Escape: "⎋", kVK_Tab: "⇥",
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5",
            kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10",
            kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14",
            kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18",
            kVK_F19: "F19", kVK_F20: "F20",
        ]
        return map[Int(code)]
    }

    /// The character an `NSMenuItem` key equivalent uses for this key, or
    /// nil for a key a menu cannot show.
    var menuCharacter: String? {
        let code = Int(keyCode)
        if let name = Self.keyName(keyCode), name.count == 1,
           name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) {
            return name.lowercased()
        }
        let function: [Int: Int] = [
            kVK_F1: NSF1FunctionKey, kVK_F2: NSF2FunctionKey, kVK_F3: NSF3FunctionKey,
            kVK_F4: NSF4FunctionKey, kVK_F5: NSF5FunctionKey, kVK_F6: NSF6FunctionKey,
            kVK_F7: NSF7FunctionKey, kVK_F8: NSF8FunctionKey, kVK_F9: NSF9FunctionKey,
            kVK_F10: NSF10FunctionKey, kVK_F11: NSF11FunctionKey, kVK_F12: NSF12FunctionKey,
            kVK_F13: NSF13FunctionKey, kVK_F14: NSF14FunctionKey, kVK_F15: NSF15FunctionKey,
            kVK_F16: NSF16FunctionKey, kVK_F17: NSF17FunctionKey, kVK_F18: NSF18FunctionKey,
            kVK_F19: NSF19FunctionKey, kVK_F20: NSF20FunctionKey,
        ]
        if let f = function[code], let scalar = UnicodeScalar(f) { return String(Character(scalar)) }
        switch code {
        case kVK_Space: return " "
        case kVK_Return: return "\r"
        case kVK_Escape: return "\u{1b}"
        case kVK_Tab: return "\t"
        default: return nil
        }
    }

    /// AppKit modifier flags -> Carbon mask, for translating a recorded event.
    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.control) { m |= UInt32(controlKey) }
        if flags.contains(.option)  { m |= UInt32(optionKey) }
        if flags.contains(.shift)   { m |= UInt32(shiftKey) }
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        return m
    }

    /// A shortcut with no modifier would fire while typing anywhere on the
    /// system. Require at least one of ⌃⌥⌘ (shift alone is not enough).
    var isUsable: Bool {
        modifiers & UInt32(controlKey | optionKey | cmdKey) != 0
            && Self.keyName(keyCode) != nil
    }

    /// Capture before menus, including Command-key releases AppKit otherwise consumes.
    @MainActor
    static func monitorEvents(in view: NSView) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak view] event in
            guard let view, let window = view.window,
                  event.window === window, window.firstResponder === view else { return event }
            switch event.type {
            case .keyDown: view.keyDown(with: event)
            case .keyUp: view.keyUp(with: event)
            case .flagsChanged: view.flagsChanged(with: event)
            default: return event
            }
            return nil
        }
    }
}

/// Registers global hot keys and routes them to handlers.
@MainActor
final class HotKeyCenter {
    static let shared = HotKeyCenter()

    enum Action: String, CaseIterable {
        case toggleCaptions
        case copyLastLine
        // Appended, never inserted: the Carbon hot-key id is this enum's
        // index, so reordering would silently re-route existing shortcuts.
        case toggleBubble
        case recentCaptions
        case clearCaption

        /// The settings row label and the control's accessibility name.
        ///
        /// Sentence case, and no slashes. The rest of the settings window labels
        /// rows in sentence case — "Show the caption bubble", "Translate to" — and
        /// these five were the only title-cased rows on the pane, sitting directly
        /// beneath them. A slash also names two actions where there is one: each
        /// of these records a *single* shortcut that toggles, so "Start / stop
        /// captions" described something the control cannot do.
        ///
        /// Menus keep their own literals in title case, which is correct there, so
        /// changing this does not touch the menu bar.
        var title: String {
            switch self {
            case .toggleCaptions: return String(localized: "Start or stop captions")
            case .copyLastLine:   return String(localized: "Copy the current caption")
            case .toggleBubble:   return String(localized: "Show or hide the caption bubble")
            case .recentCaptions: return String(localized: "Show the last few captions")
            case .clearCaption:   return String(localized: "Clear the caption")
            }
        }
        /// Bound out of the box, because an unbound shortcut is one nobody
        /// finds: these three shipped blank and the features behind them were
        /// effectively invisible. They sit on the same ⌥⌘ row as the start/stop
        /// key, which is unclaimed by macOS. A binding that another app already
        /// owns simply fails to register and logs — and any shortcut the user
        /// has set is stored, so it wins over these.
        var defaultShortcut: Shortcut? {
            switch self {
            case .toggleCaptions: return .defaultToggle
            case .copyLastLine:   return nil
            case .toggleBubble:   return Shortcut(keyCode: UInt32(kVK_ANSI_B),
                                                  modifiers: UInt32(optionKey | cmdKey))
            case .recentCaptions: return Shortcut(keyCode: UInt32(kVK_ANSI_R),
                                                  modifiers: UInt32(optionKey | cmdKey))
            case .clearCaption:   return Shortcut(keyCode: UInt32(kVK_ANSI_X),
                                                  modifiers: UInt32(optionKey | cmdKey))
            }
        }
    }

    private var refs: [Action: EventHotKeyRef] = [:]
    private var lastClaim: [Action: Date] = [:]

    /// One key press, one action. A shortcut that is also shown in the open
    /// menu can arrive twice — as the global hot key and as the menu's key
    /// equivalent. The first claim wins; a second within half a second is
    /// the same press and is dropped.
    func claim(_ action: Action, now: Date = Date()) -> Bool {
        if let last = lastClaim[action], now.timeIntervalSince(last) < 0.5 { return false }
        lastClaim[action] = now
        return true
    }
    private var handlers: [Action: () -> Void] = [:]
    private var installed = false
    private(set) var suspended = false

    /// Persisted shortcut for an action, falling back to its default. A stored
    /// empty value means the user deliberately cleared it.
    nonisolated static func shortcut(for action: Action) -> Shortcut? {
        Preferences.shared.shortcut(for: action) ?? action.defaultShortcut
    }

    nonisolated static func setShortcut(_ s: Shortcut?, for action: Action) {
        Preferences.shared.setShortcut(s, for: action)
    }

    func register(_ action: Action, handler: @escaping () -> Void) {
        handlers[action] = handler
        installHandlerIfNeeded()
        rebind(action)
    }

    /// Re-read the stored shortcut and re-register. Called after the user edits it.
    /// Returns whether the selected combination is now owned by this app. A
    /// nil or unusable shortcut is a deliberate state, not a registration error.
    @discardableResult
    func rebind(_ action: Action) -> Bool {
        guard !suspended else { return true }
        if let existing = refs[action] {
            UnregisterEventHotKey(existing)
            refs[action] = nil
        }
        guard let s = Self.shortcut(for: action), s.isUsable else { return true }

        var ref: EventHotKeyRef?
        // The signature is arbitrary but must be stable; the id indexes our table.
        let hotKeyID = EventHotKeyID(signature: OSType(0x73416974 /* 'sAit' */),
                                     id: UInt32(Action.allCases.firstIndex(of: action) ?? 0))
        let status = RegisterEventHotKey(s.keyCode, s.modifiers, hotKeyID,
                                         GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            NSLog("Syllivra hotkey registered: \(action.rawValue) = \(s.displayString)")
            refs[action] = ref
            return true
        } else {
            // Almost always means another app already owns this combination.
            NSLog("Syllivra hotkey \(action.rawValue) failed to register: \(status)")
            return false
        }
    }



    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if value {
            refs.values.forEach { UnregisterEventHotKey($0) }
            refs.removeAll()
        } else {
            for action in handlers.keys { rebind(action) }
        }
    }

    private func installHandlerIfNeeded() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let idx = Int(id.id)
            Task { @MainActor in
                guard !HotKeyCenter.shared.suspended else { return }
                guard idx < HotKeyCenter.Action.allCases.count else { return }
                let action = HotKeyCenter.Action.allCases[idx]
                NSLog("Syllivra hotkey fired: \(action.rawValue)")
                // Only shortcuts the open menu also shows can arrive twice.
                if StatusMenuModel.menuShownHotKeys.contains(action) {
                    guard HotKeyCenter.shared.claim(action) else { return }
                }
                HotKeyCenter.shared.handlers[action]?()
            }
            return noErr
        }, 1, &spec, nil, nil)
    }
}
