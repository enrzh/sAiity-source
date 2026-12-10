import SwiftUI

/// Status that is never clickable.
///
/// `ToneTag` names a kind ("Lab", "Downloaded") in a small tinted tag;
/// `StatusDot` marks a live or recorded state beside text that says it (pass
/// `pulsing` for something happening now; it holds still under Reduce
/// Motion); `KitProgress` is a determinate bar; `KitNote` is one short line
/// under a control inside a card; `EmptyState` fills a pane with nothing to
/// show.
enum Tone {
    case neutral, success, danger, warning, info

    func colors(_ t: Theme) -> (fill: KitColor, border: KitColor, ink: KitColor) {
        switch self {
        case .neutral: (t.layer02, t.borderBase, t.textMuted)
        case .success: (t.success.bg, t.success.border, t.success.fg)
        case .danger: (t.danger.bg, t.danger.border, t.danger.fg)
        case .warning: (t.warning.bg, t.warning.border, t.warning.fg)
        case .info: (t.info.bg, t.info.border, t.info.fg)
        }
    }

    /// The ink alone, for dots and notes.
    func ink(_ t: Theme) -> KitColor {
        switch self {
        case .neutral: t.textFaint
        default: colors(t).ink
        }
    }
}

struct ToneTag: View {
    let label: String
    var tone: Tone = .neutral

    init(_ label: String, tone: Tone = .neutral) {
        self.label = label
        self.tone = tone
    }

    @Environment(\.kitTheme) private var theme

    var body: some View {
        let c = tone.colors(theme)
        let shape = RoundedRectangle(cornerRadius: KitRadius.xs, style: .continuous)
        Text(verbatim: label)
            .kitType(.smallMedium)
            .foregroundStyle(c.ink)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(shape.fill(c.fill))
            .overlay(shape.strokeBorder(c.border, lineWidth: KitMetrics.hair))
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityAddTraits(.isStaticText)
    }
}

struct StatusDot: View {
    let color: KitColor
    var pulsing = false

    static let size: CGFloat = 8

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: Self.size, height: Self.size)
            .opacity(dim ? 0.45 : 1)
            .accessibilityHidden(true)
            .onAppear { updatePulse() }
            .onChange(of: pulsing) { updatePulse() }
            .onChange(of: reduceMotion) { updatePulse() }
    }

    private func updatePulse() {
        guard pulsing, !reduceMotion else {
            withAnimation(nil) { dim = false }
            return
        }
        withAnimation(.easeInOut(duration: 1).repeatForever(autoreverses: true)) { dim = true }
    }
}

struct KitProgress: View {
    /// 0…1.
    let fraction: Double
    let label: String
    /// What VoiceOver reads as the value ("40 %, 1.2 of 3 GB").
    let display: String

    static let height: CGFloat = 8

    @Environment(\.kitTheme) private var theme

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(theme.layer02)
                Capsule().fill(theme.bgAccent)
                    .frame(width: max(Self.height, proxy.size.width * CGFloat(fraction).clamped))
                    .opacity(fraction > 0 ? 1 : 0)
                Capsule().strokeBorder(theme.borderMuted, lineWidth: 1)
            }
        }
        .frame(height: Self.height)
        .kitAnimation(KitMotion.control, value: fraction)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityValue(Text(verbatim: display))
    }
}

struct KitNote: View {
    let text: String
    var tone: Tone = .neutral

    init(_ text: String, tone: Tone = .neutral) {
        self.text = text
        self.tone = tone
    }

    @Environment(\.kitTheme) private var theme

    var body: some View {
        Text(verbatim: text)
            .kitType(.description)
            .foregroundStyle(tone == .neutral ? theme.textMuted : tone.ink(theme))
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, KitMetrics.rowX)
            .padding(.vertical, KitSpace.s)
    }
}

struct EmptyState<Action: View>: View {
    let symbol: String
    let title: String
    let line: String
    @ViewBuilder var action: Action

    init(symbol: String, title: String, line: String, @ViewBuilder action: () -> Action) {
        self.symbol = symbol
        self.title = title
        self.line = line
        self.action = action()
    }

    @Environment(\.kitTheme) private var theme

    var body: some View {
        VStack(spacing: KitSpace.m) {
            KitIcon(symbol, color: theme.iconMuted)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: KitRadius.lg, style: .continuous).fill(theme.layer02))
            VStack(spacing: KitSpace.xs) {
                Text(verbatim: title).kitType(.strong).foregroundStyle(theme.textBase)
                Text(verbatim: line).kitType(.description).foregroundStyle(theme.textMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: KitMetrics.copyWidth)
            .accessibilityElement(children: .combine)
            action
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension EmptyState where Action == EmptyView {
    init(symbol: String, title: String, line: String) {
        self.init(symbol: symbol, title: title, line: line) { EmptyView() }
    }
}
