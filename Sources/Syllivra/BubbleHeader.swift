import AppKit
import Observation
import SwiftUI

/// What the bubble's header strip shows. The strip's room is reserved at
/// rest, so the caption text never moves; what changes is what is drawn in it.
///
/// - At rest: nothing, unless a transcript is being saved (the dot and
///   "Saving transcript" stay, it is a durable record), a message is showing
///   (a small banner), or the reader has scrolled back (Jump to latest).
/// - On hover, or while VoiceOver runs: the state, the session clock and the
///   buttons.
@MainActor
@Observable
final class BubbleHeaderModel {
    enum SessionState: Equatable {
        case off, starting, live
    }

    /// A short message in the strip: a transcript save's progress or result
    /// (with Open when there is something to open), or a "Copied" hint.
    struct Banner: Equatable {
        enum Tone: Equatable { case neutral, success, danger }
        var text: String
        var tone: Tone = .neutral
        var canOpen = false
    }

    var revealed = false
    var session: SessionState = .off
    var startedAt: Date?
    var recording = false
    var showsJump = false
    var banner: Banner?
    var theme = Theme.dark
    /// The backing behind the clusters as the container fades (0 at 100 %).
    var backingAlpha: CGFloat = 0
    var reduceMotion = false

    @ObservationIgnored var onStop: (() -> Void)?
    @ObservationIgnored var onCopy: (() -> Void)?
    @ObservationIgnored var onClear: (() -> Void)?
    @ObservationIgnored var onJump: (() -> Void)?
    @ObservationIgnored var onSettings: (() -> Void)?
    @ObservationIgnored var onHide: (() -> Void)?
    @ObservationIgnored var onOpenBanner: (() -> Void)?

    /// Whether the left cluster (state or banner) is drawn.
    var showsStatus: Bool { revealed || recording || banner != nil }

    var stateText: String {
        if recording { return String(localized: "Saving transcript") }
        return switch session {
        case .off: String(localized: "Captions off")
        case .starting: String(localized: "Starting…")
        case .live: String(localized: "Live")
        }
    }

    /// `mm:ss`, or `h:mm:ss` past an hour.
    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        let h = s / 3600, m = (s % 3600) / 60, r = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, r) : String(format: "%02d:%02d", m, r)
    }
}

/// The header strip, drawn with the kit: a `StatusDot`, the state and a
/// tabular clock on the left; 28 pt ghost icon buttons on the right at the
/// capsule's concentric inset.
struct BubbleHeader: View {
    let model: BubbleHeaderModel

    /// SF Symbols names, not interface text.
    private enum Symbol {
        static let jump = "arrow.down.to.line"
        static let stop = "stop.fill"
        static let copy = "doc.on.doc"
        static let clear = "eraser"
        static let settings = "gearshape"
        static let hide = "xmark"
    }

    var body: some View {
        let theme = model.theme
        HStack(spacing: 0) {
            if model.showsStatus {
                status(theme)
                    .padding(.horizontal, KitSpace.s)
                    .frame(height: Tokens.Bubble.buttonSize)
                    .background(backing(theme))
                    .transition(.opacity)
            }
            Spacer(minLength: KitSpace.s)
            ZStack(alignment: .trailing) {
                HStack(spacing: Tokens.Bubble.buttonGap) {
                    if model.showsJump && model.revealed { jump }
                    // Mounted at rest too, only transparent, so Voice Control,
                    // Switch Control and accessibility clients always find
                    // them. At rest the window is click-through: they take no
                    // clicks until the pointer arrives, which reveals them.
                    Group {
                        if model.session != .off {
                            KitIconButton(Symbol.stop, label: String(localized: "Stop captions"),
                                          kind: .ghostMuted) { model.onStop?() }
                        }
                        KitIconButton(Symbol.copy, label: String(localized: "Copy this caption"),
                                      kind: .ghostMuted) { model.onCopy?() }
                        KitIconButton(Symbol.clear, label: String(localized: "Clear the caption"),
                                      kind: .ghostMuted) { model.onClear?() }
                        KitIconButton(Symbol.settings, label: String(localized: "Caption settings"),
                                      kind: .ghostMuted) { model.onSettings?() }
                        KitIconButton(Symbol.hide, label: String(localized: "Hide captions"),
                                      kind: .ghostMuted) { model.onHide?() }
                    }
                    .opacity(model.revealed ? 1 : 0)
                }
                .background(model.revealed ? backing(theme) : nil)
                // At rest Jump to latest stands alone in the corner.
                if model.showsJump && !model.revealed {
                    jump.background(backing(theme))
                }
            }
            .transition(.opacity)
        }
        .padding(.leading, Tokens.Bubble.buttonInset - KitSpace.xs)
        .padding(.trailing, Tokens.Bubble.buttonInset)
        .padding(.top, Tokens.Bubble.buttonInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.kitTheme, theme)
        .environment(\.colorScheme, theme.isDark ? .dark : .light)
        .animation(model.reduceMotion ? nil : .easeOut(duration: 0.1), value: model.revealed)
        .animation(model.reduceMotion ? nil : .easeOut(duration: 0.1), value: model.banner)
    }

    private var jump: some View {
        KitIconButton(Symbol.jump, label: String(localized: "Jump to latest"), kind: .ghostMuted) { model.onJump?() }
    }

    @ViewBuilder
    private func status(_ theme: Theme) -> some View {
        if let banner = model.banner {
            HStack(spacing: KitSpace.s) {
                Text(verbatim: banner.text)
                    .kitType(.strong)
                    .foregroundStyle(color(banner.tone, theme))
                    .lineLimit(1)
                if banner.canOpen {
                    KitButton(String(localized: "Open"), kind: .ghost, size: .row) { model.onOpenBanner?() }
                }
            }
            .accessibilityElement(children: .contain)
        } else {
            HStack(spacing: 6) {
                StatusDot(color: dotColor(theme), pulsing: model.session == .live && !model.reduceMotion)
                Text(verbatim: model.stateText)
                    .kitType(.strong)
                    .foregroundStyle(theme.textBase)
                    .lineLimit(1)
                if model.revealed, let started = model.startedAt, model.session != .off {
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        Text(verbatim: BubbleHeaderModel.clock(context.date.timeIntervalSince(started)))
                            .kitType(.clock)
                            .foregroundStyle(theme.textMuted)
                            .padding(.leading, KitSpace.xs)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func dotColor(_ theme: Theme) -> KitColor {
        model.session == .live || model.recording ? theme.danger.fg : theme.iconFaint
    }

    private func color(_ tone: BubbleHeaderModel.Banner.Tone, _ theme: Theme) -> KitColor {
        switch tone {
        case .neutral: theme.textBase
        case .success: theme.success.fg
        case .danger: theme.danger.fg
        }
    }

    /// Behind a cluster once the capsule fades, so it reads over any picture.
    @ViewBuilder
    private func backing(_ theme: Theme) -> some View {
        if model.backingAlpha > 0 {
            RoundedRectangle(cornerRadius: KitRadius.md, style: .continuous)
                .fill(theme.bgBase.opacity(Double(model.backingAlpha)))
        }
    }
}

/// Hosts the header. Clicks that land on the strip but not on a control fall
/// through to the bubble, which drags.
final class BubbleHeaderHostingView: NSHostingView<BubbleHeader> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point), hit !== self else { return nil }
        // Only a kit control (or a view inside one) takes the click.
        var view: NSView? = hit
        while let current = view, current !== self {
            if current is ControlSurfaceView { return current }
            view = current.superview
        }
        return nil
    }

    /// Every kit control in the header, for tests and VoiceOver reveal.
    var controls: [ControlSurfaceView] {
        func walk(_ view: NSView) -> [ControlSurfaceView] {
            view.subviews.flatMap { sub in (sub as? ControlSurfaceView).map { [$0] } ?? walk(sub) }
        }
        return walk(self)
    }
}
