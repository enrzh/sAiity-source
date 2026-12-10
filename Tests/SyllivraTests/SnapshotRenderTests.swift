import AppKit
import SwiftUI
import Testing

@testable import Syllivra

/// Renders the caption bubble offscreen to PNG, so the UI can be
/// inspected without Screen Recording. Disabled unless `SYLLIVRA_SNAPSHOT_DIR`
/// is set, so the normal suite is unaffected:
///
///     SYLLIVRA_SNAPSHOT_DIR=/some/dir swift test --filter Snapshot
///
/// Everything runs against in-memory preferences and a temporary transcript
/// library; no model is loaded, nothing is downloaded, no permission is asked.
/// See `Snapshot` for what offscreen rendering cannot capture.
@MainActor
@Suite("Snapshot renders", .serialized, .enabled(if: Snapshot.directory != nil))
struct SnapshotRenderTests {

    // MARK: 3. Caption bubble

    private let twoLines = [
        CaptionHistoryEntry(sentenceID: 1, original: "So the first thing we need to figure out is where the budget is going."),
        CaptionHistoryEntry(sentenceID: 2, original: "And honestly, I think we can ship that a week earlier than planned."),
    ]
    private let translated = [
        CaptionHistoryEntry(sentenceID: 1, original: "Wir müssen zuerst klären, wohin das Budget fließt.",
                            translation: "First we need to clarify where the budget is going."),
        CaptionHistoryEntry(sentenceID: 2, original: "Ehrlich gesagt können wir eine Woche früher liefern.",
                            translation: "Honestly, we can deliver a week earlier."),
    ]

    /// What the bubble is drawn over: the photo-like stage of the mode, or a
    /// flat worst case.
    private enum Stage { case photo, white, black }

    /// Renders the real overlay panel's content view over a photo-like stage.
    /// `hover` puts the bubble in its pointer-over state: controls revealed
    /// and the extent outline shown, as the tracking area does on screen.
    @discardableResult
    private func bubbleShot(name: String, mode: Snapshot.Mode, style: CaptionStyle,
                            entries: [CaptionHistoryEntry], controlsVisible: Bool = false,
                            recording: Bool = false, savedStatus: String? = nil,
                            reserveTranslation: Bool = false, hover: Bool = false,
                            stage stageKind: Stage = .photo) throws -> NSBitmapImageRep? {
        var rendered: NSBitmapImageRep?
        try withIsolatedPreferences { preferences in
            Snapshot.prepare()
            var style = style
            style.hidden = false
            preferences.captionStyle = style
            let window = OverlayWindow()
            window.appearance = mode.appearance
            window.reservesTranslationRow = reserveTranslation
            window.isRecording = recording
            if entries.isEmpty { window.reveal() } else { window.showHistory(entries) }
            // The panel is never needed on screen: its view tree renders without it.
            window.orderOut(nil)
            guard let surface = window.contentView else { Issue.record("no content view"); return }
            surface.frame = NSRect(origin: .zero, size: window.frame.size)
            // Let the deferred scroll-to-latest run, as it does on screen.
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if controlsVisible || hover { Self.revealControls(in: surface) }
            if hover { (window.surface.content as? BubbleContentView)?.setPointerInside(true, animated: false) }
            if let savedStatus { window.showTranscriptSaveStatus(savedStatus, open: {}) }
            // The content view, not the surface: `cacheDisplay` stops at the
            // surface's NSVisualEffectView and returns only its flat fill.
            let content = window.surface.content
            let bubble = Snapshot.bitmap(of: content)
            let stageSize = NSSize(width: max(bubble.size.width + 160, 1200), height: bubble.size.height + 220)
            let stage = switch stageKind {
            case .photo: Snapshot.backdrop(size: stageSize, mode: mode)
            case .white: Snapshot.flatStage(size: stageSize, color: .white)
            case .black: Snapshot.flatStage(size: stageSize, color: .black)
            }
            let origin = CGPoint(x: (stageSize.width - bubble.size.width) / 2, y: 64)
            let effective = window.effectiveStyle
            // The material fades exactly as the app tells the real one to.
            let materialAlpha = window.surface.renderedBackdrop.materialAlpha
            if effective.glassStyle == CaptionStyle.solidGlass {
                Snapshot.glassUnderlay(on: stage, frame: CGRect(origin: origin, size: bubble.size),
                                       cornerRadius: effective.cornerRadius,
                                       tint: (effective.tintColor ?? NSColor(white: 0.06, alpha: 1)),
                                       alpha: materialAlpha)
            } else {
                // Approximation of the window-server material (see `Snapshot`).
                // The scrim on top of it is the app's own, drawn by the
                // content view and therefore in the bitmap already.
                let regular = effective.glassStyle == CaptionStyle.regularGlass
                Snapshot.glassUnderlay(
                    on: stage, frame: CGRect(origin: origin, size: bubble.size),
                    cornerRadius: effective.cornerRadius,
                    tint: regular ? NSColor(white: 0.10, alpha: 0.30) : NSColor(white: 1, alpha: 0.12),
                    alpha: materialAlpha)
            }
            rendered = bubble
            Snapshot.composite(bubble, onto: stage, at: origin)
            #expect(entries.isEmpty || Snapshot.contentFraction(of: bubble) > 0.002, "blank bubble render: \(name)")
            try Snapshot.write(stage, name: "\(name)-\(mode.rawValue)")
            window.contentView = nil
            window.close()
        }
        return rendered
    }

    private static func revealControls(in view: NSView) {
        for sub in view.subviews {
            if sub is AccessibleIconButton { sub.alphaValue = 1 }
            revealControls(in: sub)
        }
    }

    @Test("caption bubble: text, translation, controls", arguments: Snapshot.Mode.allCases)
    func bubbleStates(_ mode: Snapshot.Mode) throws {
        let base = CaptionStyle()
        try bubbleShot(name: "bubble-two-lines", mode: mode, style: base, entries: twoLines)
        try bubbleShot(name: "bubble-translation", mode: mode, style: base, entries: translated)
        try bubbleShot(name: "bubble-controls", mode: mode, style: base, entries: twoLines,
                       controlsVisible: true, recording: true)
        try bubbleShot(name: "bubble-controls-saved", mode: mode, style: base, entries: twoLines,
                       controlsVisible: true, recording: true, savedStatus: "Saved to Transcripts")
        try bubbleShot(name: "bubble-empty", mode: mode, style: base, entries: [])
        try bubbleShot(name: "bubble-saving", mode: mode, style: base, entries: twoLines, recording: true)
        try bubbleShot(name: "bubble-awaiting-translation", mode: mode, style: base,
                       entries: [CaptionHistoryEntry(sentenceID: 1, original: "Wir müssen zuerst klären, wohin das Budget fließt.")],
                       reserveTranslation: true)
    }

    @Test("caption bubble: every style preset", arguments: Snapshot.Mode.allCases)
    func bubblePresets(_ mode: Snapshot.Mode) throws {
        for preset in BubbleStylePreset.allCases {
            try bubbleShot(name: "bubble-preset-\(preset.rawValue)", mode: mode,
                           style: preset.applying(to: CaptionStyle()), entries: translated)
        }
        // The largest text size, to see the line-length cap and the wrap.
        try bubbleShot(name: "bubble-large-text", mode: mode,
                       style: CaptionStyle().withTextSize(44), entries: translated)
        // A full history: older pairs step back, the newest is at full strength.
        try bubbleShot(name: "bubble-history", mode: mode, style: CaptionStyle(),
                       entries: translated + [CaptionHistoryEntry(
                           sentenceID: 3, original: "Dann schauen wir uns die Zahlen für das dritte Quartal an.",
                           translation: "Then let's look at the numbers for the third quarter.")])
    }

    /// The Background setting at 100, 50, 20 and 0 %, every look, at rest and
    /// on hover, over the bright and the dark photo; and 0 % over a flat white
    /// and a flat black frame, the worst cases for floating text.
    @Test("caption bubble: Background setting, at rest and on hover", arguments: Snapshot.Mode.allCases)
    func bubbleBackground(_ mode: Snapshot.Mode) throws {
        for preset in BubbleStylePreset.allCases {
            for percent in [100, 50, 20, 0] {
                var style = preset.applying(to: CaptionStyle())
                style.backgroundOpacity = Double(percent) / 100
                for hover in [false, true] {
                    let bubble = try bubbleShot(
                        name: "bubble-background-\(preset.rawValue)-\(percent)-\(hover ? "hover" : "rest")",
                        mode: mode, style: style, entries: translated, hover: hover)
                    // Nothing of the container is left at rest at 0 %: the
                    // control strip (no text, no recording pill) is clear but
                    // for the invisible hit floor.
                    if percent == 0, !hover, let bubble {
                        #expect(Self.maxAlpha(in: bubble, topPoints: Tokens.Bubble.controlStripHeight - 4) <= 3,
                                "a container is visible at 0 %: \(preset)")
                    }
                }
            }
        }
        var floating = CaptionStyle()
        floating.backgroundOpacity = 0
        for stage in [Stage.white, .black] {
            try bubbleShot(name: "bubble-background-0-\(stage)", mode: mode, style: floating,
                           entries: translated, stage: stage)
            try bubbleShot(name: "bubble-background-0-\(stage)-hover", mode: mode, style: floating,
                           entries: translated, recording: true, savedStatus: "Saved to Transcripts",
                           hover: true, stage: stage)
        }
    }

    /// The largest alpha in the top `topPoints` of a bubble render, in 0…255.
    private static func maxAlpha(in rep: NSBitmapImageRep, topPoints: CGFloat) -> Int {
        guard let data = rep.bitmapData else { return 255 }
        let bytes = rep.bitsPerPixel / 8
        let rows = Int(topPoints * Snapshot.scale)
        var result = 0
        // Row 0 is the top of the bitmap. Skip the rounded corners' antialiased
        // edge by staying a corner radius in from each side.
        let inset = Int(Tokens.Radius.bubble * Snapshot.scale)
        for y in 2..<min(rows, rep.pixelsHigh) {
            for x in inset..<max(inset, rep.pixelsWide - inset) {
                result = max(result, Int(data[y * rep.bytesPerRow + x * bytes + 3]))
            }
        }
        return result
    }
}
