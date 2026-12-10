import AppKit
import Carbon.HIToolbox
import SwiftUI

/// A global shortcut's recorder: the keys in the kit's keycap tray, or an
/// invitation to set one; press it (click, Space or Return) and the next
/// key chord becomes the shortcut. Delete clears it, Esc cancels.
///
/// The drawing is SwiftUI; input, focus and VoiceOver are `RecorderView`, an
/// NSView laid over it, because SwiftUI cannot intercept a raw keyDown with
/// modifiers before the system interprets it.
struct ShortcutRecorder: View {
    let action: HotKeyCenter.Action
    @Bindable var state: AppState

    @State private var recording = false
    @State private var focused = false
    /// Bumped when the shortcut changes, so the keys redraw.
    @State private var revision = 0
    @Environment(\.kitTheme) private var theme

    var body: some View {
        let assigned = HotKeyCenter.shortcut(for: action)
        let label = ShortcutRecorderChrome.label(assigned: assigned?.displayString, recording: recording)
        Group {
            if let assigned, !recording {
                KitKeyTray(label: action.title, keys: assigned.keycaps)
            } else {
                Text(verbatim: label.text)
                    .kitType(.label)
                    .foregroundStyle(label.isInvitation ? theme.textAccent : theme.textMuted)
                    .padding(.horizontal, KitSpace.s)
                    .frame(height: ShortcutRecorderChrome.height)
                    .background(RoundedRectangle(cornerRadius: KitRadius.md, style: .continuous)
                        .fill(recording ? theme.hover : KitColor(0, alpha: 0)))
                    .overlay {
                        if recording {
                            RoundedRectangle(cornerRadius: KitRadius.md, style: .continuous)
                                .strokeBorder(theme.borderFocus, lineWidth: 1)
                        }
                    }
            }
        }
        .id(revision)
        .kitFocusRing(focused && !recording, radius: KitRadius.md)
        .accessibilityHidden(true)
        .overlay(RecorderRepresentable(action: action, recording: $recording, focused: $focused) { shortcut in
            HotKeyCenter.setShortcut(shortcut, for: action)
            let registered = HotKeyCenter.shared.rebind(action)
            state.shortcutError = (!registered && shortcut != nil)
                ? String(localized: "That combination is already taken by another app.") : nil
            revision += 1
        })
        .fixedSize()
    }

    private struct RecorderRepresentable: NSViewRepresentable {
        let action: HotKeyCenter.Action
        @Binding var recording: Bool
        @Binding var focused: Bool
        let onChange: (Shortcut?) -> Void

        func makeNSView(context: Context) -> RecorderView {
            let view = RecorderView()
            update(view, context)
            return view
        }

        func updateNSView(_ view: RecorderView, context: Context) { update(view, context) }

        private func update(_ view: RecorderView, _ context: Context) {
            view.enabled = context.environment.isEnabled
            view.action = action
            view.onChange = onChange
            view.onState = { recording, focused in
                if self.recording != recording { self.recording = recording }
                if self.focused != focused { self.focused = focused }
            }
        }
    }

    /// Input, focus and accessibility for the recorder.
    final class RecorderView: NSView {
        var action: HotKeyCenter.Action = .toggleCaptions
        /// False under a dialog: no focus, no clicks.
        var enabled = true
        var onChange: ((Shortcut?) -> Void)?
        /// Recording, focused.
        var onState: ((Bool, Bool) -> Void)?
        private(set) var recording = false
        private var eventMonitor: Any?

        private func report() { onState?(recording, window?.firstResponder === self) }

        override var acceptsFirstResponder: Bool { enabled }
        override var canBecomeKeyView: Bool { enabled && NSApp.isFullKeyboardAccessEnabled }
        override func isAccessibilityEnabled() -> Bool { enabled }
        override var focusRingType: NSFocusRingType { get { .none } set {} }

        override func becomeFirstResponder() -> Bool {
            DispatchQueue.main.async { [weak self] in self?.report() }
            return true
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard enabled else { return nil }
            return super.hitTest(point) == nil ? nil : self
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { endRecording() }
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            if let newWindow {
                NotificationCenter.default.addObserver(self, selector: #selector(stopRecordingWhenWindowDeactivates(_:)),
                                                       name: NSWindow.didResignKeyNotification, object: newWindow)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        @objc private func stopRecordingWhenWindowDeactivates(_ notification: Notification) {
            endRecording()
        }

        override func mouseDown(with event: NSEvent) {
            arm()
        }

        private func arm() {
            guard !recording, let window, window.makeFirstResponder(self) else { return }
            recording = true
            HotKeyCenter.shared.setSuspended(true)
            eventMonitor = Shortcut.monitorEvents(in: self)
            report()
        }

        private func endRecording() {
            guard recording else { return }
            recording = false
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            eventMonitor = nil
            HotKeyCenter.shared.setSuspended(false)
            report()
        }

        // A real control to assistive tech: role, a label naming the action,
        // the current shortcut as the value, and an actual press action.
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .button }
        override func accessibilityLabel() -> String? { action.title }
        override func accessibilityValue() -> Any? {
            recording ? String(localized: "Press keys…")
                : HotKeyCenter.shortcut(for: action)?.displayString
                    ?? String(localized: "Not set")
        }
        override func accessibilityHelp() -> String? {
            String(localized: "Press to record a new shortcut. Delete clears it; Escape cancels.")
        }
        override func accessibilityPerformPress() -> Bool {
            arm()
            return recording
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard recording, window?.firstResponder === self else { return false }
            keyDown(with: event)
            return true
        }

        override func keyDown(with event: NSEvent) {
            // Arm from the keyboard too: Tab reaches this view.
            if !recording,
               event.keyCode == UInt16(kVK_Space) || event.keyCode == UInt16(kVK_Return) {
                arm()
                return
            }
            guard recording else { super.keyDown(with: event); return }
            if event.keyCode == UInt16(kVK_Delete) {
                endRecording(); onChange?(nil); return
            }
            if event.keyCode == UInt16(kVK_Escape) {
                endRecording(); return
            }
            let mods = Shortcut.carbonModifiers(from: event.modifierFlags)
            let s = Shortcut(keyCode: UInt32(event.keyCode), modifiers: mods)
            guard s.isUsable else { return }   // keep listening until it is valid
            endRecording()
            onChange?(s)
        }

        override func resignFirstResponder() -> Bool {
            endRecording()
            DispatchQueue.main.async { [weak self] in self?.report() }
            return true
        }
    }
}

/// The recorder's words, defined once.
///
/// An unset shortcut says what pressing does ("Click to set") in the accent
/// ink rather than reporting a status; a recording one says what to do now.
enum ShortcutRecorderChrome {
    /// As tall as the keycap tray, so a row does not change height while
    /// recording.
    static let height: CGFloat = KitKeycap.height + 2 * 3

    static func label(assigned: String?, recording: Bool) -> (text: String, isInvitation: Bool) {
        if recording { return (String(localized: "Press keys…"), false) }
        if let assigned, !assigned.isEmpty { return (assigned, false) }
        return (String(localized: "Click to set"), true)
    }
}
