import AppKit
import SwiftUI

/// What the inline preview in Settings → Captions draws: the bubble as the
/// current style, text size and translation setting would show it, at a
/// fixed reduced scale so every size fits the page. Pure, so it is tested
/// apart from the view.
struct BubblePreviewModel: Equatable {
    struct Line: Equatable {
        var speaker: String?
        var original: String
        var translation: String?
    }

    /// The preview draws at this fraction of the real size. Fixed, so a
    /// bigger text size looks bigger in the preview too.
    static let scale: CGFloat = 0.6

    let style: CaptionStyle
    let lines: [Line]
    let dimmed: Bool

    init(style: CaptionStyle, translating: Bool,
         reduceTransparency: Bool = false, increaseContrast: Bool = false) {
        let effective = style.adjusted(reduceTransparency: reduceTransparency,
                                       increaseContrast: increaseContrast)
        self.style = effective
        let showsTranslation = translating && style.showTranslation
        lines = Self.sample.map { line in
            Line(speaker: line.speaker, original: line.original,
                 translation: showsTranslation ? line.translation : nil)
        }
        dimmed = style.hidden
    }

    /// Sample content, not interface text: what captions look like.
    static let sample: [Line] = [
        Line(speaker: nil,
             original: "So the first thing we need to figure out is where the budget is going.",
             translation: "Zuerst müssen wir klären, wohin das Budget fließt."),
        Line(speaker: nil,
             original: "And honestly, I think we can ship a week earlier.",
             translation: "Ehrlich gesagt können wir eine Woche früher liefern."),
    ]

    var originalSize: CGFloat { CGFloat(style.original.fontSize) * Self.scale }
    var translationSize: CGFloat { CGFloat(style.translation.fontSize) * Self.scale }
    var cornerRadius: CGFloat { CGFloat(style.cornerRadius) * Self.scale }
    var lineGap: CGFloat { CGFloat(style.lineGap) * Self.scale }
    var pairGap: CGFloat { Tokens.Bubble.pairGap * Self.scale }
    var padding: CGFloat { Tokens.Bubble.horizontalPadding * Self.scale }
    /// The bubble's width in the preview: the readable cap, scaled.
    var width: CGFloat {
        BubbleGeometry.readableWidth(fontSize: CGFloat(style.original.fontSize)) * Self.scale
    }
    /// How much of the container the live bubble draws, from the same
    /// `BubbleBackdrop` it uses.
    var backdrop: BubbleBackdrop { BubbleBackdrop(style: style) }
    /// The Background setting as drawn, 0…1 (1 under Reduce Transparency or
    /// Increase Contrast).
    var backgroundOpacity: Double { backdrop.opacity }
    var materialOpacity: Double { Double(backdrop.materialAlpha) }
    var showsShadow: Bool {
        BubbleLegibility.textShadow(for: style.glassStyle, backgroundOpacity: style.backgroundOpacity) != nil
    }
    var scrimOpacity: Double { Double(backdrop.scrimAlpha) }
    /// The glyph outline's alpha; SwiftUI has no stroked text, so the preview
    /// draws it as a tight dark shadow.
    var outlineOpacity: Double { Double(backdrop.glyphOutlineAlpha) }
    var shadowOpacity: Double {
        Double(BubbleLegibility.textShadow(for: style.glassStyle, backgroundOpacity: style.backgroundOpacity)?
            .shadowColor?.alphaComponent ?? 0)
    }
    var shadowRadius: CGFloat {
        (BubbleLegibility.textShadow(for: style.glassStyle, backgroundOpacity: style.backgroundOpacity)?
            .shadowBlurRadius ?? 0) * Self.scale
    }

    /// What VoiceOver reads for the preview as a whole.
    var accessibilityLabel: String {
        let look = style.preset.title
        let size = Int(style.original.fontSize.rounded())
        return lines.contains { $0.translation != nil }
            ? String(localized: "Caption preview: \(look), \(size) pt, with translation")
            : String(localized: "Caption preview: \(look), \(size) pt")
    }
}

/// The caption bubble, drawn in Settings over a sample picture so style,
/// size and translation can be judged without starting captions.
struct BubblePreview: View {
    let model: BubblePreviewModel

    private func color(_ hex: String, _ opacity: Double) -> Color {
        Color(nsColor: CaptionStyle.color(fromHex: hex) ?? .white).opacity(opacity)
    }

    var body: some View {
        ZStack {
            backdrop
            bubble
                .opacity(model.dimmed ? 0.35 : 1)
                .padding(.horizontal, Tokens.Space.m)
                .padding(.vertical, Tokens.Space.l)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 200)
        .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: model.accessibilityLabel))
    }

    /// A picture-like backdrop with a bright sky, so the translucent looks
    /// are judged against their worst case, not a flat grey.
    private var backdrop: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(colors: [Color(red: 0.43, green: 0.60, blue: 0.80),
                                    Color(red: 0.85, green: 0.88, blue: 0.90),
                                    Color(red: 0.96, green: 0.84, blue: 0.68)],
                           startPoint: .top, endPoint: .bottom)
            Color(red: 0.16, green: 0.22, blue: 0.20).frame(height: 46)
        }
    }

    @ViewBuilder
    private var surface: some View {
        let shape = RoundedRectangle(cornerRadius: model.cornerRadius)
        // The material fades with the Background setting; the scrim is
        // already scaled by it, so it sits outside the fade.
        switch model.style.glassStyle {
        case CaptionStyle.solidGlass:
            shape.fill(Color(nsColor: model.style.tintColor ?? NSColor(white: 0.06, alpha: 1)))
                .opacity(model.materialOpacity)
        case CaptionStyle.liquidGlass, CaptionStyle.clearGlass:
            if model.backdrop.isFull {
                shape.fill(Color.black.opacity(model.scrimOpacity))
                    .glassEffect(.regular, in: shape)
            } else {
                faded(shape)
            }
        default:
            ZStack {
                shape.fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                    .opacity(model.materialOpacity)
                shape.fill(Color.black.opacity(model.scrimOpacity))
            }
        }
    }

    /// Liquid Glass below the full background: the glass fades on its own,
    /// with the (already scaled) scrim over it.
    private func faded(_ shape: RoundedRectangle) -> some View {
        ZStack {
            Color.clear.glassEffect(.regular, in: shape)
                .opacity(model.materialOpacity)
            shape.fill(Color.black.opacity(model.scrimOpacity))
        }
    }

    private var bubble: some View {
        VStack(spacing: model.pairGap) {
            ForEach(Array(model.lines.enumerated()), id: \.offset) { index, line in
                VStack(spacing: model.lineGap) {
                    Text(verbatim: line.original)
                        .font(.system(size: model.originalSize,
                                      weight: Font.Weight(nsWeight: model.style.original.weight)))
                        .foregroundStyle(color(model.style.original.colorHex, model.style.original.opacity))
                    if let translation = line.translation {
                        Text(verbatim: translation)
                            .font(.system(size: model.translationSize,
                                          weight: Font.Weight(nsWeight: model.style.translation.weight)))
                            .foregroundStyle(color(model.style.translation.colorHex,
                                                   model.style.translation.opacity))
                    }
                }
                .opacity(index == model.lines.count - 1 ? 1 : Double(Tokens.Bubble.historyOpacity))
            }
        }
        .multilineTextAlignment(.center)
        // The glyph outline as two tight shadows (each darkens the edge the
        // previous one drew), then the soft halo.
        .shadow(color: .black.opacity(model.outlineOpacity), radius: 0.5)
        .shadow(color: .black.opacity(model.outlineOpacity), radius: 1)
        .shadow(color: .black.opacity(model.showsShadow ? model.shadowOpacity : 0),
                radius: model.backdrop.isFull ? 1.5 : max(1.5, model.shadowRadius),
                y: model.backdrop.isFull ? 1 : 0)
        .padding(.horizontal, model.padding)
        .padding(.top, Tokens.Bubble.topPadding * BubblePreviewModel.scale)
        .padding(.bottom, Tokens.Bubble.bottomPadding * BubblePreviewModel.scale)
        .frame(maxWidth: model.width)
        .background(surface)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private extension Font.Weight {
    /// `TextStyle.weight` is an NSFont weight; map it to the nearest SwiftUI one.
    init(nsWeight w: Double) {
        switch w {
        case ..<(-0.5): self = .ultraLight
        case ..<(-0.3): self = .thin
        case ..<(-0.1): self = .light
        case ..<0.1: self = .regular
        case ..<0.27: self = .medium
        case ..<0.35: self = .semibold
        case ..<0.5: self = .bold
        default: self = .heavy
        }
    }
}
