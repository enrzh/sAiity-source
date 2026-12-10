import AppKit
import SwiftUI
import Testing

@testable import Syllivra

/// The kit's contract: tokens equal the reference digest, text is legible,
/// the fonts are real Inter at real variable weights, and every control has
/// a role, a label and works from the keyboard.
@MainActor
@Suite("Design kit", .serialized)
struct KitTests {
    // MARK: Tokens

    @Test("dark tokens equal the reference digest")
    func darkTokens() {
        let t = Theme.dark
        let expected: [(KitColor, String)] = [
            (t.bgDeep, "#080808ff"), (t.bgBase, "#161616ff"), (t.layer01, "#242424ff"), (t.layer02, "#2e2e2eff"),
            (t.layer03, "#3a3a3aff"), (t.layer04, "#5c5c5cff"), (t.bgInverse, "#ffffffff"), (t.bgAccent, "#3b5cf6ff"),
            (t.buttonNeutral, "#ffffff0f"), (t.textBase, "#fafafaff"), (t.textMuted, "#aeaeaeff"),
            (t.textFaint, "#808080ff"), (t.textAccent, "#a2bcffff"), (t.iconBase, "#dbdbdbff"),
            (t.iconMuted, "#808080ff"), (t.iconFaint, "#5c5c5cff"), (t.borderMuted, "#ffffff14"),
            (t.borderBase, "#ffffff1a"), (t.borderStrong, "#ffffff33"), (t.borderFocus, "#a2bcffff"),
            (t.hover, "#ffffff0f"), (t.pressed, "#ffffff1a"), (t.scrim, "#00000099"), (t.knob, "#f2f2f2ff"),
            (t.success.bg, "#14361dff"), (t.success.fg, "#6bd586ff"), (t.danger.bg, "#461516ff"),
            (t.danger.fg, "#f17471ff"), (t.danger.border, "#97252bff"), (t.warning.bg, "#4b4025ff"),
            (t.warning.fg, "#f2cf76ff"), (t.info.bg, "#021945ff"), (t.info.fg, "#7698fdff"), (t.brand, "#fc533aff"),
        ]
        for (color, hex) in expected { #expect(color.hex == hex) }
        #expect(t.speakerHues.map(\.hex) == ["#ff917bff", "#51a8ffff", "#9dde99ff", "#dca2e0ff",
                                             "#f1a10dff", "#dbdda0ff", "#e2a8a0ff", "#89b5ffff"])
    }

    @Test("light tokens equal the reference digest")
    func lightTokens() {
        let t = Theme.light
        let expected: [(KitColor, String)] = [
            (t.bgDeep, "#fafafaff"), (t.bgBase, "#ffffffff"), (t.layer01, "#fafafaff"), (t.layer02, "#f2f2f2ff"),
            (t.layer03, "#eeeeeeff"), (t.layer04, "#dbdbdbff"), (t.bgInverse, "#161616ff"), (t.bgAccent, "#3b5cf6ff"),
            (t.buttonNeutral, "#ffffffff"), (t.textBase, "#161616ff"), (t.textMuted, "#5c5c5cff"),
            (t.textFaint, "#808080ff"), (t.textAccent, "#3b5cf6ff"), (t.iconBase, "#3a3a3aff"),
            (t.iconMuted, "#808080ff"), (t.iconFaint, "#aeaeaeff"), (t.borderMuted, "#00000014"),
            (t.borderBase, "#0000001a"), (t.borderStrong, "#00000033"), (t.borderFocus, "#7698fdff"),
            (t.hover, "#0000000a"), (t.pressed, "#00000014"), (t.scrim, "#00000066"), (t.knob, "#f2f2f2ff"),
            (t.success.bg, "#e7f9eaff"), (t.success.fg, "#198b43ff"), (t.danger.bg, "#fcecebff"),
            (t.danger.fg, "#b82d35ff"), (t.danger.border, "#f2bbb7ff"), (t.warning.bg, "#fefaecff"),
            (t.warning.fg, "#cb9f34ff"), (t.info.bg, "#ecf1feff"), (t.info.fg, "#3250dfff"), (t.brand, "#fc533aff"),
        ]
        for (color, hex) in expected { #expect(color.hex == hex) }
        #expect(t.speakerHues.map(\.hex) == ["#da3319ff", "#0069dbff", "#318430ff", "#95429cff",
                                             "#ad5700ff", "#7c7c2cff", "#9c665fff", "#1251ecff"])
        #expect(t.speakerHue(8) == t.speakerHue(0))
    }

    @Test("text and muted text reach WCAG AA on bg_base in every appearance",
          arguments: [Theme.dark, .light, Theme(dark: true, increasedContrast: true),
                      Theme(dark: false, increasedContrast: true)])
    func contrast(_ t: Theme) {
        #expect(t.textBase.contrast(on: t.bgBase) >= 4.5)
        #expect(t.textMuted.contrast(on: t.bgBase) >= 4.5)
        #expect(t.textMuted.contrast(on: t.bgDeep) >= 4.5)
    }

    @Test("Increase Contrast strengthens borders and secondary text")
    func increasedContrast() {
        for dark in [true, false] {
            let normal = Theme(dark: dark, increasedContrast: false)
            let strong = Theme(dark: dark, increasedContrast: true)
            #expect(strong.borderMuted.opacity > normal.borderMuted.opacity)
            #expect(strong.borderBase.opacity > normal.borderBase.opacity)
            #expect(strong.textMuted.contrast(on: strong.bgBase) > normal.textMuted.contrast(on: normal.bgBase))
            #expect(strong.textFaint.contrast(on: strong.bgBase) > normal.textFaint.contrast(on: normal.bgBase))
        }
    }

    @Test("an NSAppearance picks the matching theme")
    func appearance() {
        #expect(Theme(appearance: NSAppearance(named: .darkAqua)!).isDark)
        #expect(!Theme(appearance: NSAppearance(named: .aqua)!).isDark)
        var resolved = NSColor.black
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
            resolved = NSColor.kit(\.bgBase).usingColorSpace(.sRGB)!
        }
        #expect(Int((resolved.redComponent * 255).rounded()) == 0x16)
    }

    // MARK: Elevation

    @Test("elevations carry the theme file's layers: ring first, then drops")
    func elevations() {
        let dark = Elevation.raised.layers(.dark)
        #expect(dark.count == 4)
        #expect(dark[0] == Elevation.Layer(color: KitColor(0xffffff, alpha: 0x0f), x: 0, y: -0.5, blur: 0, spread: 0,
                                           inset: false))
        #expect(dark[1].spread == 0.5 && dark[1].blur == 0)
        #expect(dark[3].y == 2 && dark[3].blur == 4)
        // Light drops the transparent first layer and keeps the negative spread.
        let light = Elevation.raised.layers(.light)
        #expect(light.count == 3 && light[1].spread == -1)
        #expect(Elevation.switchOn.layers(.light).allSatisfy { $0.inset })
        for e in Elevation.allCases { #expect(!e.layers(.dark).isEmpty && !e.layers(.light).isEmpty) }
    }

    @Test("a raised card's ring is one device pixel at 2x, with drops below it")
    func ringIsAHairline() {
        let t = Theme.dark
        let card = RoundedRectangle(cornerRadius: 8).fill(t.bgBase).frame(width: 100, height: 40)
            .kitElevation(.raised, radius: 8).padding(20).background(t.bgDeep)
        let rep = KitTest.render(card, size: CGSize(width: 140, height: 80), mode: .dark)
        // The card's left edge is at x = 20 pt = 40 px; the ring sits just outside.
        #expect(KitTest.pixel(rep, 37, 80) == [8, 8, 8, 255])
        #expect(KitTest.pixel(rep, 39, 80)[0] > 30)
        #expect(KitTest.pixel(rep, 40, 80) == [22, 22, 22, 255])
        // Under the card the drops darken the deep background.
        #expect(KitTest.pixel(rep, 140, 122)[0] < 8)
    }

    @Test("Increase Contrast doubles the hairline rings")
    func contrastRings() {
        let normal = Elevation.raised.layers(.dark)[1]
        let strong = Elevation.raised.layers(Theme(dark: true, increasedContrast: true))[1]
        #expect(strong.color.opacity == min(1, normal.color.opacity * 2))
        #expect(Elevation.raised.layers(Theme(dark: true, increasedContrast: true))[2] == Elevation.raised.layers(.dark)[2])
    }

    @Test("a kit scroll view rests its scroll bars hidden")
    func overlayScrollers() {
        let hosted = KitTest.host(KitScrollView { Color.clear.frame(height: 2000) }, size: CGSize(width: 200, height: 200))
        defer { hosted.close() }
        func all(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(all) }
        let scroll = all(hosted.host).compactMap { $0 as? NSScrollView }.first
        #expect(scroll?.scrollerStyle == .overlay)
        #expect(scroll?.autohidesScrollers == true)
    }

    // MARK: Fonts

    @Test("the bundled fonts register and resolve as Inter and IBM Plex Mono")
    func fontsRegister() {
        #expect(KitTest.registerFonts())
        #expect(TypeRole.rowTitle.nsFont.familyName == "Inter")
        #expect(TypeRole.mono.nsFont.familyName == "IBM Plex Mono")
        #expect(FileManager.default.fileExists(
            atPath: Snapshot.repoRoot.appendingPathComponent("Resources/Fonts/Inter-LICENSE.txt").path))
    }

    @Test("440 and 530 are real axis weights, distinct from 400 and 500")
    func variableWeights() {
        KitTest.registerFonts()
        let sample = "Hold or double-tap Parakeet Unified English" as NSString
        func width(_ weight: CGFloat) -> CGFloat {
            sample.size(withAttributes: [.font: KitFonts.font(size: 13, weight: weight)]).width
        }
        let widths = [400, 440, 500, 530].map { width($0) }
        #expect(widths == widths.sorted())
        #expect(Set(widths.map { ($0 * 100).rounded() }).count == 4, "\(widths)")
        // Tabular figures make every digit the same width.
        let tabular = TypeRole.clock.nsFont
        let one = ("1" as NSString).size(withAttributes: [.font: tabular]).width
        let eight = ("8" as NSString).size(withAttributes: [.font: tabular]).width
        #expect(abs(one - eight) < 0.01)
    }

    // MARK: Controls

    final class Counter { var presses = 0 }

    @Test("every control exposes a role and a label")
    func accessibility() throws {
        let gallery = VStack {
            KitButton("Save") {}
            KitIconButton("xmark", label: "Close") {}
            KitSwitch(isOn: .constant(true), label: "Captions")
            KitSlider(value: .constant(0.5), label: "Background", display: "50 %")
            KitSegmented(label: "Theme", options: [(0, "Light"), (1, "Dark")], selection: .constant(0))
            KitSelect(label: "Language", options: [KitOption("en", "English")], selection: .constant("en"))
            ToggleRow(title: "Launch at login", isOn: .constant(false))
            LinkRow(title: "Speech model", value: "Nemotron") {}
            SidebarItem(symbol: "gear", title: "General", selected: true) {}
        }
        let hosted = KitTest.host(gallery, size: CGSize(width: 400, height: 600))
        defer { hosted.close() }
        let surfaces = hosted.surfaces
        let described = surfaces.map { "\($0.accessibilityRole()?.rawValue ?? "-"):\($0.accessibilityLabel() ?? "")" }
        #expect(described == [
            "AXButton:Save", "AXButton:Close", "AXCheckBox:Captions", "AXSlider:Background",
            "AXRadioButton:Light", "AXRadioButton:Dark", "AXPopUpButton:Language", "AXCheckBox:Launch at login",
            "AXButton:Speech model", "AXRadioButton:General",
        ])
        #expect(surfaces[2].accessibilitySubrole() == .switch)
        #expect(surfaces[2].accessibilityValue() as? String == "1")
        #expect(surfaces[3].accessibilityValue() as? String == "50 %")
        #expect(surfaces[6].accessibilityValue() as? String == "English")
    }

    @Test("Space and Return press a button; a disabled one ignores them")
    func keyboardButton() {
        let counter = Counter()
        let hosted = KitTest.host(VStack {
            KitButton("Save") { counter.presses += 1 }
            KitButton("Off") { counter.presses += 100 }.disabled(true)
        }, size: CGSize(width: 200, height: 100))
        defer { hosted.close() }
        let save = hosted.surfaces[0], off = hosted.surfaces[1]
        hosted.press(keyCode: 49, on: save)
        hosted.press(keyCode: 36, on: save)
        #expect(counter.presses == 2)
        hosted.press(keyCode: 49, on: off)
        #expect(counter.presses == 2)
        #expect(!off.acceptsFirstResponder)
        #expect(save.accessibilityPerformPress())
        #expect(counter.presses == 3)
    }

    @Test("Space flips a switch and a toggle row; arrows step a slider and segments")
    func keyboardChoices() {
        final class Model {
            var on = false
            var row = false
            var level = 0.5
            var segment = 0
        }
        let m = Model()
        func bind<T>(_ key: ReferenceWritableKeyPath<Model, T>) -> Binding<T> {
            Binding(get: { m[keyPath: key] }, set: { m[keyPath: key] = $0 })
        }
        let hosted = KitTest.host(VStack {
            KitSwitch(isOn: bind(\.on), label: "Switch")
            ToggleRow(title: "Row", isOn: bind(\.row))
            KitSlider(value: bind(\.level), label: "Level", display: "", step: 0.1)
            KitSegmented(label: "Pick", options: [(0, "A"), (1, "B"), (2, "C")], selection: bind(\.segment))
        }, size: CGSize(width: 400, height: 300))
        defer { hosted.close() }
        let s = hosted.surfaces
        hosted.press(keyCode: 49, on: s[0])
        #expect(m.on)
        hosted.press(keyCode: 36, on: s[1])
        #expect(m.row)
        hosted.press(keyCode: 124, on: s[2])
        #expect(abs(m.level - 0.6) < 1e-9)
        #expect(s[2].accessibilityPerformDecrement())
        #expect(abs(m.level - 0.5) < 1e-9)
        hosted.press(keyCode: 124, on: s[3])
        #expect(m.segment == 1)
        hosted.press(keyCode: 49, on: s[5])
        #expect(m.segment == 2)
    }

    @Test("a select opens its own menu; Down and Return choose, and the menu closes")
    func selectMenu() throws {
        final class Model { var language = "en" }
        let m = Model()
        let binding = Binding(get: { m.language }, set: { m.language = $0 })
        let hosted = KitTest.host(KitSelect(label: "Language",
                                            options: [KitOption("en", "English"), KitOption("de", "German"),
                                                      KitOption("fr", "French")],
                                            selection: binding), size: CGSize(width: 200, height: 60))
        defer { hosted.close() }
        hosted.surfaces[0].activate()
        let panel = try #require(hosted.window.childWindows?.first as? KitMenuPanel)
        #expect(panel.isVisible)
        // Right-aligned with its trigger (the panel keeps 24 pt around the
        // surface for the shadow); above or below it depending on room.
        let trigger = hosted.window.convertToScreen(hosted.surfaces[0].convert(hosted.surfaces[0].bounds, to: nil))
        #expect(abs(panel.frame.maxX - 24 - trigger.maxX) < 0.5)
        for code: UInt16 in [125, 36] {
            panel.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: panel.windowNumber, context: nil, characters: "",
                                                 charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
        }
        #expect(m.language == "de")
        #expect(!panel.isVisible)
        // Esc closes without choosing; typing jumps.
        hosted.surfaces[0].activate()
        let again = try #require(hosted.window.childWindows?.first as? KitMenuPanel)
        again.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: again.windowNumber, context: nil, characters: "f",
                                             charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3)!)
        again.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: again.windowNumber, context: nil, characters: "",
                                             charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53)!)
        #expect(m.language == "de")
        #expect(!again.isVisible)
    }

    @Test("an open menu moves with the arrows and jumps by typing")
    func menuModel() {
        let model = MenuModel(titles: ["English", "Deutsch", "Español", "Français"], selected: 1)
        #expect(model.highlighted == 1)
        model.move(1)
        model.move(5)
        #expect(model.highlighted == 3)
        model.move(-10)
        #expect(model.highlighted == 0)
        let t0 = Date()
        model.type("e", at: t0)
        #expect(model.highlighted == 0)
        model.type("s", at: t0.addingTimeInterval(0.2))
        #expect(model.highlighted == 2) // "es" matches Español
        model.type("f", at: t0.addingTimeInterval(2))
        #expect(model.highlighted == 3) // a pause starts a new search
        model.moveToEnd(false)
        #expect(model.highlighted == 0)
    }
}

extension KitTest {
    /// A kit view live in an invisible window, for driving its controls.
    @MainActor
    struct Hosted {
        let window: NSWindow
        let host: NSView

        /// The control surfaces in layout order (top to bottom, left to right).
        var surfaces: [ControlSurfaceView] {
            func all(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(all) }
            return all(host).compactMap { $0 as? ControlSurfaceView }.sorted {
                let a = $0.convert($0.bounds, to: nil), b = $1.convert($1.bounds, to: nil)
                return a.maxY != b.maxY ? a.maxY > b.maxY : a.minX < b.minX
            }
        }

        /// Focuses `surface` and sends it one key press.
        func press(keyCode: UInt16, on surface: NSView) {
            window.makeFirstResponder(surface)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, characters: "",
                                             charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode)!
                window.sendEvent(event)
            }
            surface.window?.displayIfNeeded()
        }

        func close() {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
    }

    static func host<V: View>(_ view: V, size: CGSize) -> Hosted {
        registerFonts()
        Snapshot.prepare()
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = RetinaWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFront(nil)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        return Hosted(window: window, host: host)
    }
}
