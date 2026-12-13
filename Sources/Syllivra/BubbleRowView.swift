import AppKit

/// Everything a caption row's drawing depends on besides its text: the
/// theme, the text sizes and weights, and the Background setting's halo.
/// Rows rebuild their attributed strings only when this or their text changes.
struct BubbleInk: Equatable {
    let theme: Theme
    let backdrop: BubbleBackdrop
    let textSize: CGFloat
    let translationSize: CGFloat
    let tone: TranslationTone
    /// Increase Contrast: heavier weights, no dimming.
    let contrast: Bool

    init(style: CaptionStyle, accessibility: BubbleAccessibility) {
        let st = style.adjusted(for: accessibility)
        theme = Theme(dark: st.appearance == .dark, increasedContrast: accessibility.increaseContrast)
        backdrop = BubbleBackdrop(style: st)
        textSize = CGFloat(st.textSize)
        translationSize = CGFloat(st.translationSize)
        tone = st.translationTone
        contrast = accessibility.increaseContrast
    }

    var originalFont: NSFont {
        KitFonts.font(size: textSize, weight: contrast ? Tokens.Bubble.originalWeightContrast
                                                       : Tokens.Bubble.originalWeight)
    }

    var translationFont: NSFont {
        KitFonts.font(size: translationSize, weight: contrast ? Tokens.Bubble.translationWeightContrast
                                                              : Tokens.Bubble.translationWeight)
    }

    var labelFont: NSFont { TypeRole.smallMedium.nsFont }

    static func lineHeight(_ size: CGFloat) -> CGFloat { (size * Tokens.Bubble.lineHeightRatio).rounded() }
    var originalLineHeight: CGFloat { Self.lineHeight(textSize) }
    var translationLineHeight: CGFloat { Self.lineHeight(translationSize) }
    /// The speaker label's line: the 11 pt label with room for its outline.
    static let labelLineHeight: CGFloat = KitSpace.l

    var originalColor: NSColor { theme.textBase.nsColor }
    var translationColor: NSColor { tone.color(theme).nsColor }
    var overlapColor: NSColor { theme.textFaint.nsColor }
    func speakerColor(_ speaker: SpeakerID) -> NSColor { theme.speakerHue(speaker.paletteIndex).nsColor }

    /// Earlier rows step back unless Increase Contrast is on.
    func rowOpacity(isLatest: Bool) -> CGFloat {
        isLatest || contrast ? 1 : Tokens.Bubble.historyOpacity
    }

    /// The original while the engine may still revise it.
    var volatileOpacity: CGFloat { contrast ? 1 : Tokens.Bubble.volatileOpacity }
    /// A translation of the previous sentence that arrived late.
    var staleOpacity: CGFloat { contrast ? 1 : 0.55 }
}

/// What one caption row shows. Equatable, so an update that changes nothing
/// does nothing.
struct BubbleRowContent: Equatable {
    enum Lead: Equatable {
        case speaker(SpeakerID)
        case overlap
    }

    var original: String
    /// Nil hides the translation line.
    var translation: String?
    /// The line is held for a translation still on its way ("…").
    var translationPending = false
    var translationStale = false
    /// A label line above the text: who starts speaking here, or the overlap
    /// marker. Nil: the row continues the turn above.
    var lead: Lead?
    /// The name the user gave the lead's speaker.
    var speakerName: String?
    var isVolatile = false
    var isLatest = true

    /// The row as the bubble draws it from a history entry.
    ///
    /// `labelsShown` is false while the session has had one speaker at most:
    /// a single voice needs no names. A row whose speaker has not settled yet
    /// reads as continuing the turn above.
    init(entry: CaptionHistoryEntry, labelsShown: Bool, showTranslation: Bool, reserveTranslation: Bool,
         isVolatile: Bool, isLatest: Bool, speakerNames: [Int: String] = [:]) {
        original = entry.original
        let text = entry.translation ?? ""
        if showTranslation, !text.isEmpty {
            translation = text
        } else if showTranslation, reserveTranslation {
            translation = Self.pendingTranslation
            translationPending = true
        }
        translationStale = entry.translationIsStale
        if entry.overlapping, labelsShown {
            lead = .overlap
        } else if labelsShown, entry.startsTurn, let speaker = entry.speaker {
            lead = .speaker(speaker)
            speakerName = speakerNames[speaker.number]
        }
        self.isVolatile = isVolatile
        self.isLatest = isLatest
    }

    init(original: String, translation: String? = nil, lead: Lead? = nil) {
        self.original = original
        self.translation = translation
        self.lead = lead
    }

    /// The held translation line says a translation is coming. A glyph, not a
    /// word: it reads the same in every language and VoiceOver skips it.
    static let pendingTranslation = "…"
}

/// Measures caption text with the same engine, attributes and width it is
/// drawn with, and remembers the answer by (text, width, font).
@MainActor
enum BubbleText {
    private static let cache: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 2048
        return cache
    }()

    /// How many measurements missed the cache; the benchmark reads it.
    private(set) static var measurements = 0

    static let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]

    /// Wrapped text with a fixed line height, so a line of CJK fallback
    /// glyphs is exactly as tall as a Latin one.
    static func attributes(font: NSFont, lineHeight: CGFloat, color: NSColor) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineBreakStrategy = .standard
        paragraph.alignment = .natural
        // Centre the glyphs in the line instead of sitting them on its floor.
        let natural = font.ascender - font.descender
        return [.font: font, .foregroundColor: color, .paragraphStyle: paragraph,
                .baselineOffset: max(0, (lineHeight - natural) / 2 - 0.5)]
    }

    static func height(_ string: NSAttributedString, width: CGFloat, lineHeight: CGFloat) -> CGFloat {
        guard string.length > 0, width > 1 else { return 0 }
        let font = string.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let key = "\(Int(width))|\(font?.fontName ?? "")|\(font?.pointSize ?? 0)|\(lineHeight)|\(string.string)" as NSString
        if let hit = cache.object(forKey: key) { return CGFloat(hit.doubleValue) }
        measurements += 1
        let rect = string.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                       options: options)
        // Whole lines: the fixed line height makes every line the same.
        let lines = max(1, (rect.height / lineHeight).rounded())
        let height = lines * lineHeight
        cache.setObject(NSNumber(value: Double(height)), forKey: key)
        return height
    }
}

/// One caption row: an optional speaker label line, the original, and the
/// translation under it. Draws its own text (no text fields), so an update
/// costs one measurement of the changed text and one redraw of this row.
///
/// Flipped; frame-managed by `OverlayWindow`.
final class BubbleRowView: NSView {
    private(set) var content = BubbleRowContent(original: "")
    private var ink: BubbleInk?
    private var original = NSAttributedString()
    private var translation: NSAttributedString?
    private var label: NSAttributedString?
    /// Room left and right of the text for the glyph outline and halo,
    /// which a view's own drawing cannot extend past.
    var textInset: CGFloat = 0 {
        didSet { if textInset != oldValue { needsDisplay = true } }
    }
    /// 0…1 while a late label grows in; 1 otherwise.
    var labelReveal: CGFloat = 1 {
        didSet { if labelReveal != oldValue { needsDisplay = true } }
    }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // Moving a row (scrolling, a new row above) must not redraw it.
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Takes new content. Returns whether anything visible changed.
    @discardableResult
    func set(_ new: BubbleRowContent, ink newInk: BubbleInk) -> Bool {
        guard new != content || newInk != ink else { return false }
        let textChanged = new.original != content.original || newInk != ink
            || new.isVolatile != content.isVolatile
        let translationChanged = new.translation != content.translation
            || new.translationStale != content.translationStale || new.translationPending != content.translationPending
            || newInk != ink
        let leadChanged = new.lead != content.lead || new.speakerName != content.speakerName || newInk != ink
        content = new
        ink = newInk
        if textChanged {
            let color = new.isVolatile ? newInk.originalColor.withAlphaComponent(newInk.volatileOpacity)
                                       : newInk.originalColor
            original = NSAttributedString(string: new.original, attributes: BubbleText.attributes(
                font: newInk.originalFont, lineHeight: newInk.originalLineHeight, color: color))
        }
        if translationChanged {
            translation = new.translation.map { text in
                let alpha: CGFloat = new.translationPending ? 0.5 : (new.translationStale ? newInk.staleOpacity : 1)
                return NSAttributedString(string: text, attributes: BubbleText.attributes(
                    font: newInk.translationFont, lineHeight: newInk.translationLineHeight,
                    color: newInk.translationColor.withAlphaComponent(alpha)))
            }
        }
        if leadChanged {
            label = new.lead.map { lead in
                let (text, color): (String, NSColor) = switch lead {
                case .speaker(let id): (id.label(named: new.speakerName), newInk.speakerColor(id))
                case .overlap: (Segment.speakerLabel(nil, overlapping: true) ?? "", newInk.overlapColor)
                }
                return NSAttributedString(string: text, attributes: [
                    .font: newInk.labelFont, .foregroundColor: color,
                    .kern: TypeRole.smallMedium.tracking,
                ])
            }
        }
        alphaValue = newInk.rowOpacity(isLatest: new.isLatest)
        needsDisplay = true
        updateAccessibility()
        return true
    }

    // MARK: Layout

    struct Metrics: Equatable {
        var label: CGFloat = 0
        var original: CGFloat = 0
        var translation: CGFloat = 0
        var total: CGFloat { label + original + translation }
    }

    /// The row's parts at `width`, with the label line grown in by `reveal`.
    static func metrics(_ content: BubbleRowContent, ink: BubbleInk, width: CGFloat,
                        original: NSAttributedString? = nil, translation: NSAttributedString? = nil,
                        reveal: CGFloat = 1) -> Metrics {
        var m = Metrics()
        if content.lead != nil {
            m.label = ((BubbleInk.labelLineHeight + Tokens.Bubble.labelGap) * reveal).rounded()
        }
        let o = original ?? NSAttributedString(string: content.original, attributes: BubbleText.attributes(
            font: ink.originalFont, lineHeight: ink.originalLineHeight, color: ink.originalColor))
        m.original = BubbleText.height(o, width: width, lineHeight: ink.originalLineHeight)
        if let text = content.translation {
            let t = translation ?? NSAttributedString(string: text, attributes: BubbleText.attributes(
                font: ink.translationFont, lineHeight: ink.translationLineHeight, color: ink.translationColor))
            m.translation = Tokens.Bubble.pairGap
                + BubbleText.height(t, width: width, lineHeight: ink.translationLineHeight)
        }
        return m
    }

    /// This row's height with its text `width` wide, from its own strings.
    func height(width: CGFloat) -> CGFloat {
        guard let ink else { return 0 }
        return Self.metrics(content, ink: ink, width: width, original: original,
                            translation: translation, reveal: labelReveal).total
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ink, let context = NSGraphicsContext.current?.cgContext else { return }
        let area = bounds.insetBy(dx: textInset, dy: 0)
        let m = Self.metrics(content, ink: ink, width: area.width, original: original,
                             translation: translation, reveal: labelReveal)
        let outline = ink.backdrop.glyphOutlineAlpha
        let labelOutline = ink.backdrop.labelOutlineAlpha
        let halo = BubbleLegibility.textShadow(for: ink.backdrop)
        let haloColor = BubbleLegibility.haloColor(dark: ink.backdrop.dark)

        func text(_ string: NSAttributedString, in rect: NSRect, outline: CGFloat = outline) {
            if outline > 0 {
                // The outline under the glyphs: the text stroked, half of it
                // outside each glyph, in one transparency layer so overlapping
                // strokes do not darken twice; the halo comes with it.
                let stroked = NSMutableAttributedString(attributedString: string)
                let all = NSRange(location: 0, length: stroked.length)
                let percent = Tokens.Bubble.glyphOutlineWidthPercent
                stroked.addAttributes([.strokeColor: haloColor, .strokeWidth: percent,
                                       .foregroundColor: haloColor], range: all)
                context.saveGState()
                context.setLineJoin(.round)
                context.setAlpha(outline)
                halo?.set()
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                stroked.draw(with: rect, options: BubbleText.options, context: nil)
                context.endTransparencyLayer()
                context.restoreGState()
            }
            string.draw(with: rect, options: BubbleText.options, context: nil)
        }

        var y: CGFloat = 0
        if let label, m.label > 0 {
            let line = BubbleInk.labelLineHeight
            context.saveGState()
            context.setAlpha(labelReveal)
            context.clip(to: NSRect(x: 0, y: 0, width: bounds.width, height: m.label))
            var x: CGFloat = area.minX
            if case .speaker(let id) = content.lead {
                let d = Tokens.Bubble.labelDot
                let dot = NSRect(x: area.minX, y: (line - d) / 2, width: d, height: d)
                if labelOutline > 0 {
                    haloColor.withAlphaComponent(labelOutline).setFill()
                    NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
                }
                ink.speakerColor(id).setFill()
                NSBezierPath(ovalIn: dot).fill()
                x = area.minX + d + KitSpace.s - 2
            }
            let size = label.size()
            text(label, in: NSRect(x: x, y: (line - size.height) / 2, width: area.maxX - x, height: size.height),
                 outline: labelOutline)
            context.restoreGState()
            y = m.label
        }
        text(original, in: NSRect(x: area.minX, y: y, width: area.width, height: m.original))
        y += m.original
        if let translation, m.translation > 0 {
            y += Tokens.Bubble.pairGap
            text(translation, in: NSRect(x: area.minX, y: y, width: area.width,
                                         height: m.translation - Tokens.Bubble.pairGap))
        }
    }

    // MARK: Accessibility

    private let translationElement = NSAccessibilityElement()

    private func updateAccessibility() {
        let speaker: String? = switch content.lead {
        case .speaker(let id): id.label(named: content.speakerName)
        case .overlap: Segment.speakerLabel(nil, overlapping: true)
        case nil: nil
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(speaker ?? String(localized: "Live caption"))
        setAccessibilityValue(content.original)
        if let text = content.translation, !content.translationPending {
            translationElement.setAccessibilityRole(.staticText)
            translationElement.setAccessibilityLabel(String(localized: "Translation"))
            translationElement.setAccessibilityValue(text)
            translationElement.setAccessibilityParent(self)
            translationElement.setAccessibilityFrameInParentSpace(bounds)
            setAccessibilityChildren([translationElement])
        } else {
            setAccessibilityChildren([])
        }
    }
}
