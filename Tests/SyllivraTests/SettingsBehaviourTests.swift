import AppKit
import SwiftUI
import Testing

@testable import Syllivra

/// What the redesigned settings window does, as opposed to how it looks:
/// the stored keys behind every control, the dialogs' focus trap and Esc,
/// and the saved window frame.
@MainActor
@Suite(.serialized)
struct SettingsBehaviourTests {
    /// Every setting the window shows, written through the same binding or
    /// setter its control uses, lands under the key it always used.
    @Test("every setting reads and writes its existing Preferences key")
    func preferenceKeyInventory() {
        let defaults = InMemoryDefaults()
        let preferences = Preferences(defaults: defaults)
        Preferences.$scoped.withValue(preferences) {
            let state = AppState(preferences: preferences)
            let stored = Bindable(preferences)

            // Captions › Bubble behavior
            stored.captionClickThrough.wrappedValue = false
            #expect(defaults.object(forKey: "captionClickThrough") as? Bool == false)
            stored.announceCaptions.wrappedValue = true
            #expect(defaults.object(forKey: "announceCaptions") as? Bool == true)

            // Captions › Session
            stored.speakerSeparation.wrappedValue = false
            #expect(defaults.object(forKey: "speakerSeparation") as? Bool == false)

            // Captions › Caption bubble and Bubble behavior: one JSON value,
            // written the way each row writes it.
            state.style = state.style.withTextSize(40)
            styleBinding(state, \.hidden).wrappedValue = true
            styleBinding(state, \.appearance).wrappedValue = .light
            styleBinding(state, \.backgroundOpacity).wrappedValue = 0.6
            styleBinding(state, \.blurBehind).wrappedValue = true
            styleBinding(state, \.translationTone).wrappedValue = .amber
            styleBinding(state, \.screenMargin).wrappedValue = 40
            styleBinding(state, \.maxHeight).wrappedValue = 300
            styleBinding(state, \.showTranslation).wrappedValue = false
            let data = defaults.data(forKey: "captionStyle")
            #expect(data != nil)
            let decoded = data.flatMap { try? JSONDecoder().decode(CaptionStyle.self, from: $0) }
            #expect(decoded?.textSize == 40)
            #expect(decoded?.hidden == true)
            #expect(decoded?.appearance == .light)
            #expect(decoded?.backgroundOpacity == 0.6)
            #expect(decoded?.blurBehind == true)
            #expect(decoded?.translationTone == .amber)
            #expect(decoded?.screenMargin == 40)
            #expect(decoded?.maxHeight == 300)
            #expect(decoded?.showTranslation == false)

            // Translation
            state.translateTo = "de"
            #expect(defaults.string(forKey: "translateTo") == "de")
            state.translateTo = nil
            #expect(defaults.object(forKey: "translateTo") == nil)

            // General › Transcripts
            // The toggle goes through CaptionSession (it raises the one-time
            // notice); what it stores is this key.
            stored.saveTranscript.wrappedValue = true
            #expect(defaults.object(forKey: "saveTranscript") as? Bool == true)
            #expect(state.saveTranscript)
            TranscriptRetention.days = 30
            #expect(defaults.integer(forKey: "transcriptRetentionDays") == 30)

            // General › Startup and updates
            stored.automaticUpdateChecks.wrappedValue = true
            #expect(defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool == true)

            // General › Keyboard shortcuts: one key per action.
            for action in HotKeyCenter.Action.allCases {
                HotKeyCenter.setShortcut(nil, for: action)
                #expect(defaults.object(forKey: "shortcut.\(action.rawValue)") != nil, "\(action)")
            }
        }
    }

    @Test("Esc and Cancel close a dialog; a confirmation's cancel puts the choice back")
    func modalEscape() {
        let center = ModalCenter()
        #expect(!center.handleEscape())
        var performed = false
        var cancelled = false
        center.confirm(Confirmation(title: "Delete?", line: "", action: "Delete",
                                    perform: { performed = true }, cancelled: { cancelled = true }))
        #expect(center.isPresented)
        #expect(center.handleEscape())
        #expect(!center.isPresented && cancelled && !performed)

        cancelled = false
        center.present(.credits)
        center.finish()
        #expect(!center.isPresented && !cancelled)
    }

    @Test("the window's Esc goes to the open dialog first; ⌘ and a digit pick a pane")
    func windowKeys() {
        let center = ModalCenter()
        let navigation = SettingsNavigation()
        let window = SettingsChromeWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                                          styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.onEscape = { center.handleEscape() }
        window.onPaneShortcut = { navigation.select(position: $0) }
        center.present(.credits)
        window.cancelOperation(nil)
        #expect(!center.isPresented)

        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                     windowNumber: 0, context: nil, characters: "4",
                                     charactersIgnoringModifiers: "4", isARepeat: false, keyCode: 21)!
        #expect(window.performKeyEquivalent(with: event))
        #expect(navigation.selection == .transcripts)
        window.close()
    }

    @Test("an open dialog disables everything under it and keeps its own controls")
    func modalFocusTrap() async {
        await withIsolatedPreferences { @MainActor preferences in
            let state = AppState(preferences: preferences)
            state.markModelsLoadedForTesting()
            let modals = ModalCenter()
            let root = SettingsRootView(state: state, navigation: SettingsNavigation(), modals: modals)
            let host = NSHostingView(rootView: root.frame(width: 960, height: 680))
            host.frame = NSRect(x: 0, y: 0, width: 960, height: 680)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.alphaValue = 0
            window.orderFront(nil)
            defer { window.orderOut(nil); window.close() }

            func surfaces(_ label: String) -> [ControlSurfaceView] {
                var out: [ControlSurfaceView] = []
                func walk(_ view: NSView) {
                    if let s = view as? ControlSurfaceView, s.accessibilityLabel() == label { out.append(s) }
                    view.subviews.forEach(walk)
                }
                walk(host)
                return out
            }
            try? await Task.sleep(for: .milliseconds(200))
            #expect(surfaces("Translation").first?.acceptsFirstResponder == true)

            modals.confirm(Confirmation(title: "Delete all transcripts?", line: "", action: "Delete all",
                                        perform: {}))
            try? await Task.sleep(for: .milliseconds(200))
            #expect(surfaces("Translation").allSatisfy { !$0.acceptsFirstResponder })
            #expect(surfaces("Delete all").first?.acceptsFirstResponder == true)
            #expect(surfaces("Cancel").first?.acceptsFirstResponder == true)
        }
    }

    @Test("the window restores its saved frame and keeps its minimum size")
    func windowRestoration() {
        let key = "NSWindow Frame \(SettingsWindowController.frameAutosaveName)"
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        UserDefaults.standard.removeObject(forKey: key)

        let first = SettingsWindowController.makeWindow(root: Color.clear)
        let frame = NSRect(x: 120, y: 140, width: 1000, height: 700)
        first.setFrame(frame, display: false)
        first.saveFrame(usingName: SettingsWindowController.frameAutosaveName)
        first.setFrameAutosaveName("")
        first.close()

        let second = SettingsWindowController.makeWindow(root: Color.clear)
        defer { second.setFrameAutosaveName(""); second.close() }
        #expect(second.frame.size == frame.size)
        #expect(second.contentMinSize == SettingsWindowController.minimumSize)
    }
}
