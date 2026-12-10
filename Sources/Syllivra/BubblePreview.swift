import AppKit
import SwiftUI

/// What the inline preview in Settings → Captions draws: the live bubble's own
/// views (`BubbleSurfaceView`, `BubbleRowView`) with a two-speaker sample, as
/// the current style, text size and translation setting would show it, at a
/// fixed reduced scale so every size fits the page.
struct BubblePreviewModel: Equatable {
    /// The preview draws at this fraction of the real size. Fixed, so a
    /// bigger text size looks bigger in the preview too.
    static let scale: CGFloat = 0.6

    let style: CaptionStyle
    let accessibility: BubbleAccessibility
    let rows: [BubbleRowContent]
    let dimmed: Bool

    init(style: CaptionStyle, translating: Bool,
         reduceTransparency: Bool = false, increaseContrast: Bool = false) {
        self.style = style
        accessibility = BubbleAccessibility(reduceTransparency: reduceTransparency,
                                            increaseContrast: increaseContrast)
        let showsTranslation = translating && style.showTranslation
        rows = Self.sample.enumerated().map { index, line in
            var row = BubbleRowContent(original: line.original,
                                       translation: showsTranslation ? line.translation : nil,
                                       lead: SpeakerID(number: index + 1).map { .speaker($0) })
            row.isLatest = index == Self.sample.count - 1
            return row
        }
        dimmed = style.hidden
    }

    /// Sample content, not interface text: what captions look like. The
    /// translation is German whatever language is chosen.
    static let sample: [(original: String, translation: String)] = [
        ("So the first thing we need to figure out is where the budget is going.",
         "Zuerst müssen wir klären, wohin das Budget fließt."),
        ("And honestly, I think we can ship a week earlier.",
         "Ehrlich gesagt können wir eine Woche früher liefern."),
    ]

    var ink: BubbleInk { BubbleInk(style: style, accessibility: accessibility) }

    /// The capsule's width: the readable cap, as an automatic bubble has.
    var capsuleWidth: CGFloat { BubbleGeometry.readableWidth(fontSize: CGFloat(style.textSize)) }

    /// What VoiceOver reads for the preview as a whole.
    var accessibilityLabel: String {
        let look = style.appearance == .dark ? String(localized: "Dark") : String(localized: "Light")
        let size = Int(style.textSize.rounded())
        return rows.contains { $0.translation != nil }
            ? String(localized: "Caption preview: \(look), \(size) pt, with translation")
            : String(localized: "Caption preview: \(look), \(size) pt")
    }

    /// The bubble drawn by the live bubble's views, at full size and 2x.
    @MainActor
    func render() -> NSImage? {
        let ink = self.ink
        let textWidth = OverlayWindow.textWidth(capsuleWidth: capsuleWidth)
        let content = BubbleContentView(frame: .zero)
        content.isPreview = true
        let surface = BubbleSurfaceView(contentView: content)
        surface.apply(style: style, accessibility: accessibility)
        var y: CGFloat = 0
        var views: [(BubbleRowView, CGFloat)] = []
        for (index, row) in rows.enumerated() {
            let view = BubbleRowView(frame: .zero)
            view.textInset = BubbleContentView.haloRoom
            view.set(row, ink: ink)
            if index > 0 { y += OverlayWindow.gap(above: row) }
            views.append((view, y))
            y += view.height(width: textWidth)
        }
        let inset = Tokens.Bubble.windowInset
        let capsule = NSSize(width: capsuleWidth,
                             height: y + Tokens.Bubble.headerHeight + Tokens.Bubble.bottomPadding)
        surface.frame = NSRect(x: 0, y: 0, width: capsule.width + inset * 2, height: capsule.height + inset * 2)
        surface.layoutSubtreeIfNeeded()
        let doc = content.historyStack
        let docWidth = textWidth + BubbleContentView.haloRoom * 2
        doc.frame = NSRect(x: 0, y: 0, width: docWidth, height: max(1, y))
        for (view, top) in views {
            view.frame = NSRect(x: 0, y: top, width: docWidth, height: view.height(width: textWidth))
            doc.addSubview(view)
        }
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(surface.bounds.width * 2),
                                   pixelsHigh: Int(surface.bounds.height * 2), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        guard let rep else { return nil }
        rep.size = surface.bounds.size
        surface.cacheDisplay(in: surface.bounds, to: rep)
        let image = NSImage(size: surface.bounds.size)
        image.addRepresentation(rep)
        return image
    }
}

/// The caption bubble, drawn in Settings over a sample picture so style,
/// size and translation can be judged without starting captions. Blur is
/// shown as the capsule's translucent fill only: a preview cannot sample the
/// desktop behind the Settings window.
struct BubblePreview: View {
    let model: BubblePreviewModel

    var body: some View {
        ZStack {
            backdrop
            if let image = Self.image(for: model) {
                // At the preview scale, or smaller when a large text size
                // would not fit the page.
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: image.size.width * BubblePreviewModel.scale,
                           maxHeight: image.size.height * BubblePreviewModel.scale)
                    .opacity(model.dimmed ? 0.35 : 1)
                    .padding(.horizontal, KitSpace.l)
                    .padding(.vertical, KitSpace.l)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 200)
        .clipShape(RoundedRectangle(cornerRadius: KitRadius.lg, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: model.accessibilityLabel))
    }

    /// The last rendering: the page re-evaluates on every change in
    /// Settings, and the bubble only needs drawing when its model changes.
    @MainActor private static var cache: (model: BubblePreviewModel, image: NSImage?)?

    @MainActor private static func image(for model: BubblePreviewModel) -> NSImage? {
        if let cache, cache.model == model { return cache.image }
        let image = model.render()
        cache = (model, image)
        return image
    }

    /// A picture-like backdrop with a bright sky, so the faded backgrounds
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
}
