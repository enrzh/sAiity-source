import AppKit
import SwiftUI
import Testing

@testable import Syllivra

/// Renders the kit gallery offscreen to PNG, light and dark:
///
///     SYLLIVRA_SNAPSHOT_DIR=…/shots/hex/kit swift test --filter KitGallery
///
/// - `kit-controls-*`: every control in every state (rest, hover, pressed,
///   keyboard focus, disabled).
/// - `kit-surfaces-*`: type roles, tags, dots, progress, keycaps, the open
///   menu, empty state, modal and capsule shells.
/// - `kit-settings-general-*`: the General pane of the Hex reference built
///   only from kit parts, at the reference's 980×760 pt, as proof the kit is
///   sufficient. Compare it with `rune-mac-settings-{dark,light}.png`.
@MainActor
@Suite("Kit gallery renders", .serialized, .enabled(if: Snapshot.directory != nil))
struct KitGallerySnapshotTests {
    @Test("every control in every state", arguments: Snapshot.Mode.allCases)
    func controls(_ mode: Snapshot.Mode) throws {
        let rep = KitTest.render(ControlsGallery(), size: CGSize(width: 1260, height: 720), mode: mode)
        #expect(Snapshot.contentFraction(of: rep) > 0.02)
        try Snapshot.write(rep, name: "kit-controls-\(mode.rawValue)")
    }

    @Test("rows, sections and headers in every state", arguments: Snapshot.Mode.allCases)
    func rows(_ mode: Snapshot.Mode) throws {
        let rep = KitTest.render(RowsGallery(), size: CGSize(width: 980, height: 2240), mode: mode)
        #expect(Snapshot.contentFraction(of: rep) > 0.02)
        try Snapshot.write(rep, name: "kit-rows-\(mode.rawValue)")
    }

    @Test("the General pane under Increase Contrast", arguments: Snapshot.Mode.allCases)
    func generalPaneHighContrast(_ mode: Snapshot.Mode) throws {
        let theme = Theme(dark: mode == .dark, increasedContrast: true)
        let rep = KitTest.render(GeneralPaneProof().environment(\.kitTheme, theme),
                                 size: CGSize(width: 980, height: 760), mode: mode)
        try Snapshot.write(rep, name: "kit-settings-general-contrast-\(mode.rawValue)")
    }

    @Test("type, status, keycaps, menu and shells", arguments: Snapshot.Mode.allCases)
    func surfaces(_ mode: Snapshot.Mode) throws {
        let rep = KitTest.render(SurfacesGallery(), size: CGSize(width: 980, height: 760), mode: mode)
        #expect(Snapshot.contentFraction(of: rep) > 0.02)
        try Snapshot.write(rep, name: "kit-surfaces-\(mode.rawValue)")
    }

    @Test("the reference's General pane, from kit parts", arguments: Snapshot.Mode.allCases)
    func generalPane(_ mode: Snapshot.Mode) throws {
        let rep = KitTest.render(GeneralPaneProof(), size: CGSize(width: 980, height: 760), mode: mode)
        #expect(rep.pixelsWide == 1960 && rep.pixelsHigh == 1520)
        try Snapshot.write(rep, name: "kit-settings-general-\(mode.rawValue)")
    }
}

// MARK: - Controls

private struct ControlsGallery: View {
    @Environment(\.kitTheme) private var theme

    private let states: [(String, ControlState?, Bool)] = [
        ("Rest", ControlState(), true),
        ("Hover", ControlState(hovered: true), true),
        ("Pressed", ControlState(hovered: true, pressed: true), true),
        ("Focus", ControlState(focused: true), true),
        ("Disabled", ControlState(), false),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: KitSpace.l) {
            header
            line("Primary") { KitButton("Start captions", kind: .primary) {} }
            line("Secondary") { KitButton("Download", symbol: "arrow.down.circle") {} }
            line("Danger") { KitButton("Delete…", kind: .danger) {} }
            line("Ghost") { KitButton("Reset", kind: .ghost) {} }
            line("Row 24") { KitButton("Allow…", size: .row) {} }
            line("Icon") {
                HStack(spacing: KitSpace.s) {
                    KitIconButton("xmark", label: "Close") {}
                    KitIconButton("ellipsis", label: "More", kind: .neutral) {}
                }
            }
            line("Switch") {
                HStack(spacing: KitSpace.m) {
                    KitSwitch(isOn: .constant(false), label: "Off")
                    KitSwitch(isOn: .constant(true), label: "On")
                }
            }
            line("Slider") { KitSlider(value: .constant(0.6), label: "Background", display: "60 %", width: 120) }
            line("Segmented") {
                KitSegmented(label: "Theme", options: [(0, "System"), (1, "Light"), (2, "Dark")], selection: .constant(1))
            }
            line("Select") {
                KitSelect(label: "Language", options: [KitOption("en", "English"), KitOption("de", "German")],
                          selection: .constant("en"))
            }
            line("Text field") {
                KitTextField(label: "Name", text: .constant("Product sync")).frame(width: 150)
            }
            line("Sidebar item") {
                VStack(spacing: 2) {
                    SidebarItem(symbol: "slider.horizontal.3", title: "General", selected: true) {}
                    SidebarItem(symbol: "captions.bubble", title: "Captions", selected: false) {}
                }
                .frame(width: 150)
            }
        }
        .padding(KitMetrics.edge)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.bgBase)
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text(verbatim: "").frame(width: 110)
            ForEach(states, id: \.0) { state in
                Text(verbatim: state.0).kitType(.smallMedium).foregroundStyle(theme.textFaint)
                    .frame(width: 224, alignment: .leading)
            }
        }
    }

    private func line<C: View>(_ name: String, @ViewBuilder _ control: () -> C) -> some View {
        let control = control()
        return HStack(spacing: 0) {
            Text(verbatim: name).kitType(.description).foregroundStyle(theme.textMuted).frame(width: 110, alignment: .leading)
            ForEach(states, id: \.0) { state in
                control
                    .environment(\.kitPreviewState, state.1)
                    .disabled(!state.2)
                    .frame(width: 224, alignment: .leading)
            }
        }
    }
}

// MARK: - Rows

private struct RowsGallery: View {
    @Environment(\.kitTheme) private var theme

    private let states: [(String, ControlState?, Bool)] = [
        ("Rest", ControlState(), true),
        ("Hover", ControlState(hovered: true), true),
        ("Pressed", ControlState(hovered: true, pressed: true), true),
        ("Focus", ControlState(focused: true), true),
        ("Disabled", ControlState(), false),
    ]

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader("Captions") {
                KitIconButton("magnifyingglass", label: "Search", size: .row) {}
                KitButton("Start captions", kind: .primary) {}
            }
            VStack(alignment: .leading, spacing: KitMetrics.sectionGap) {
                ForEach(states, id: \.0) { state in
                    KitSection(state.0) {
                        ToneTag("Lab", tone: .info)
                    } content: {
                        ToggleRow(symbol: "captions.bubble", title: "Show captions",
                                  description: "Over every app, on the screen with the pointer", isOn: .constant(true))
                        LinkRow(symbol: "waveform", title: "Speech model", value: "Nemotron") {}
                        SettingRow(symbol: "arrow.down.circle", title: "Translation model",
                                   description: "The download stopped: the network connection was lost",
                                   descriptionTone: .danger) {
                            KitButton("Retry", size: .row) {}
                        }
                    }
                    .environment(\.kitPreviewState, state.1)
                    .disabled(!state.2)
                }
            }
            .padding(KitMetrics.edge)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(theme.bgBase)
    }
}

// MARK: - Surfaces

private struct SurfacesGallery: View {
    @Environment(\.kitTheme) private var theme
    @State private var menu = MenuModel(titles: ["System default", "Built-in microphone", "Shure MV7"], selected: 0)

    private let roles: [(String, TypeRole)] = [
        ("Headline 22/600", .headline), ("Display 18/600", .display), ("Title 14/500", .title),
        ("Body 14/400", .body), ("Strong 13/530", .strong), ("Row title 13/440", .rowTitle),
        ("Label 13/530", .label), ("Description 12/440", .description), ("Meta 11/440", .meta),
        ("Small medium 11/530", .smallMedium), ("Clock 01:23:45", .clock), ("~/Library/Mono 12/400", .mono),
    ]

    var body: some View {
        HStack(alignment: .top, spacing: KitSpace.xl) {
            VStack(alignment: .leading, spacing: KitSpace.s) {
                ForEach(roles, id: \.0) { role in
                    Text(verbatim: role.0).kitType(role.1).foregroundStyle(theme.textBase)
                }
                HStack(spacing: KitSpace.s) {
                    ToneTag("Lab", tone: .info)
                    ToneTag("Ready", tone: .success)
                    ToneTag("Failed", tone: .danger)
                    ToneTag("Paused", tone: .warning)
                    ToneTag("Draft")
                }
                HStack(spacing: KitSpace.s) {
                    StatusDot(color: theme.success.fg)
                    StatusDot(color: theme.danger.fg)
                    StatusDot(color: theme.warning.fg)
                    StatusDot(color: theme.textFaint)
                    Text(verbatim: "00:12:07").kitType(.clock).foregroundStyle(theme.textMuted)
                }
                KitProgress(fraction: 0.4, label: "Download", display: "40 %").frame(width: 240)
                HStack(spacing: 4) {
                    ForEach(0..<8, id: \.self) { i in
                        Text(verbatim: "Speaker \(i + 1)").kitType(.smallMedium).foregroundStyle(theme.speakerHue(i)).fixedSize()
                    }
                }
                .frame(width: 420, alignment: .leading)
                HStack(spacing: KitSpace.m) {
                    KitKeyTray(label: "Shortcut", keys: ["⌃", "⌥", "Space"])
                    KitKeyTray(label: "Recording") {
                        KitKeycap("⌘", down: true)
                        KitKeycap("K")
                    }
                }
                KitCard {
                    KitNote("Downloads stay on this Mac")
                    KitNote("The model could not be loaded", tone: .danger)
                }
                .frame(width: 320)
                EmptyState(symbol: "text.bubble", title: "No transcripts yet",
                           line: "Transcripts of your caption sessions appear here") {
                    KitButton("Start captions", kind: .primary) {}
                }
                .frame(width: 320, height: 170)
            }
            .frame(width: 440, alignment: .leading)
            VStack(alignment: .leading, spacing: KitSpace.xl) {
                KitMenuList(rows: [MenuRow(title: "System default", detail: "Shure MV7"),
                                   MenuRow(title: "Built-in microphone"), MenuRow(title: "Shure MV7")],
                            model: menu)
                    .frame(width: 280)
                    .onAppear { menu.highlighted = 1 }
                CapsuleShell {
                    VStack(spacing: KitCapsule.rowGap) {
                        HStack(spacing: KitSpace.s) {
                            StatusDot(color: theme.danger.fg)
                            Text(verbatim: "Live captions").kitType(.strong).foregroundStyle(theme.textBase)
                            Spacer()
                            Text(verbatim: "12:04").kitType(.clock).foregroundStyle(theme.textMuted)
                        }
                        .padding(.horizontal, KitCapsule.rowX + KitCapsule.rowInset)
                        .frame(height: KitCapsule.headerHeight)
                        ForEach(["Pause captions", "Open transcripts", "Settings…"], id: \.self) { item in
                            HStack(spacing: KitSpace.s) {
                                KitIcon("circle.dashed", color: theme.iconMuted)
                                Text(verbatim: item).kitType(.rowTitle).foregroundStyle(theme.textMuted)
                                Spacer()
                            }
                            .padding(.horizontal, KitCapsule.rowX)
                            .frame(height: KitCapsule.rowHeight)
                            .background(item == "Open transcripts"
                                        ? RoundedRectangle(cornerRadius: KitRadius.lg).fill(theme.hover) : nil)
                            .padding(.horizontal, KitCapsule.rowInset)
                        }
                    }
                    .padding(.bottom, KitCapsule.rowInset)
                    .frame(width: KitCapsule.panelWidth)
                }
                ZStack {
                    theme.layer02.color
                    ModalShell("Delete this transcript?", width: .narrow, isPresented: true, dismiss: {}) {
                        Text(verbatim: "The transcript and its audio are removed from this Mac")
                            .kitType(.description).foregroundStyle(theme.textMuted)
                            .padding(.horizontal, KitMetrics.rowX)
                    } footer: {
                        KitButton("Keep") {}
                        KitButton("Delete", kind: .danger) {}
                    }
                }
                .frame(width: 500, height: 230)
                .clipped()
            }
        }
        .padding(KitMetrics.edge)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.bgBase)
    }
}

// MARK: - The reference's General pane

private struct GeneralPaneProof: View {
    @Environment(\.kitTheme) private var theme

    var body: some View {
        WindowShell(sidebarTop: 20) {
            SidebarItem(symbol: "slider.horizontal.3", title: "General", selected: true) {}
            SidebarItem(symbol: "textformat", title: "Output", selected: false) {}
            SidebarItem(symbol: "clock.arrow.circlepath", title: "History", selected: false) {}
            SidebarItem(symbol: "person.2", title: "Meetings", selected: false) {}
            SidebarItem(symbol: "waveform", title: "Voice Filter", selected: false) {}
            SidebarItem(symbol: "flask", title: "Labs", selected: false) {}
            Spacer()
            SidebarItem(symbol: "book.closed", title: "What's new", selected: false) {}
            HStack {
                Text(verbatim: "v0.0.0").kitType(.meta).foregroundStyle(theme.textMuted)
                Spacer()
                KitIcon("arrow.clockwise", color: theme.iconMuted)
                Text(verbatim: "Quit Hex").kitType(.rowTitle).foregroundStyle(theme.textMuted)
            }
            .padding(.leading, 6)
            .padding(.top, KitSpace.m)
            Text(verbatim: "Built with OpenCode").kitType(.meta).foregroundStyle(theme.textFaint)
                .padding(.leading, 6)
                .padding(.top, KitSpace.m)
        } content: {
            PaneHeader("General")
            KitScrollView {
            VStack(alignment: .leading, spacing: KitMetrics.sectionGap) {
                KitCard {
                    SettingRow(symbol: "keyboard", title: "Shortcut") {
                        KitKeyTray(label: "Shortcut", keys: ["Alt", "Space"])
                    }
                    LinkRow(symbol: "hand.raised", title: "Shortcut mode", value: "Hold or double-tap") {}
                    SettingRow(symbol: "character.bubble", title: "Language") {
                        KitSelect(label: "Language", options: [KitOption("en", "English")], selection: .constant("en"))
                    }
                    LinkRow(symbol: "waveform", title: "Speech model", value: "Parakeet Unified English") {}
                    LinkRow(symbol: "text.book.closed", title: "Vocabulary", value: "None") {}
                    SettingRow(symbol: "mic", title: "Microphone") {
                        KitSelect(label: "Microphone", options: [KitOption(0, "Alex Pods")], selection: .constant(0))
                    }
                    ToggleRow(symbol: "mic.slash", title: "Turn off the mic when not dictating",
                              description: "The mic stays ready so dictation starts instantly. Your system shows it in use.",
                              isOn: .constant(false))
                    ToggleRow(symbol: "power", title: "Launch at login", isOn: .constant(false))
                }
                KitSection("Dictation") {
                    ToggleRow(symbol: "headphones", title: "Use the Mac's microphone instead of Bluetooth",
                              description: "Keeps AirPods and other headsets out of call-quality audio",
                              isOn: .constant(true))
                    ToggleRow(symbol: "macwindow", title: "Words on screen",
                              description: "Names in the window you're dictating into help Hex spell them. Never saved",
                              isOn: .constant(true))
                    ToggleRow(symbol: "pencil", title: "Learn from corrections",
                              description: "When you fix a name in text Hex just pasted, Hex adds the corrected spelling to Vocabulary",
                              isOn: .constant(true))
                }
                KitSection("Output") { SettingRow(title: "Paste") { EmptyView() } }
            }
            .padding(KitMetrics.edge)
            }
        }
    }
}
