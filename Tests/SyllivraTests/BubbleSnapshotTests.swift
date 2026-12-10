import AppKit
import Testing

@testable import Syllivra

/// The caption bubble rendered offscreen to PNG at 2x, over a bright and a
/// dark busy picture, for every state worth looking at. Disabled unless
/// `SYLLIVRA_SNAPSHOT_DIR` is set (see `Snapshot`).
///
/// The blur behind the capsule is composed by the window server and cannot be
/// captured offscreen; where it is on, a blurred copy of the stage stands in
/// for it at the alpha the app gives the real material.
@MainActor
@Suite("Bubble snapshots", .serialized, .enabled(if: Snapshot.directory != nil))
struct BubbleSnapshotTests {
    private enum Stage: String { case bright, dark, white, black }

    private static func speaker(_ n: Int) -> SpeakerID { SpeakerID(number: n)! }

    private static func entry(_ id: Int, _ original: String, _ translation: String? = nil,
                              speaker: Int? = nil, turn: Bool = false, overlap: Bool = false) -> CaptionHistoryEntry {
        CaptionHistoryEntry(sentenceID: id, original: original, translation: translation,
                            speaker: speaker.map(Self.speaker), overlapping: overlap, startsTurn: turn,
                            speakerSettled: speaker != nil || overlap)
    }

    private static let translated = [
        entry(1, "So the first thing we need to figure out is where the budget is going.",
              "Zuerst müssen wir klären, wohin das Budget fließt."),
        entry(2, "And honestly, I think we can ship that a week earlier than planned.",
              "Ehrlich gesagt können wir das eine Woche früher liefern als geplant."),
    ]

    private static let twoSpeakers = [
        entry(1, "So the first thing we need to figure out is where the budget is going.",
              "Zuerst müssen wir klären, wohin das Budget fließt.", speaker: 1, turn: true),
        entry(2, "Marketing took most of it last quarter.", "Das Marketing hat letztes Quartal das meiste bekommen.",
              speaker: 1),
        entry(3, "Honestly, I think we can ship a week earlier.", "Ehrlich gesagt können wir eine Woche früher liefern.",
              speaker: 2, turn: true),
    ]

    private static let threeSpeakers = [
        entry(1, "Can everyone hear me?", speaker: 1, turn: true),
        entry(2, "Yes, loud and clear.", speaker: 2, turn: true),
        entry(3, "Wait, I have a question —", overlap: true),
        entry(4, "Go ahead, the floor is yours.", speaker: 3, turn: true),
        entry(5, "Thanks. It is about the timeline for the second phase.", speaker: 3),
    ]

    /// Three speakers, then two more turns: more than an automatic bubble shows.
    private static let longHistory = threeSpeakers + twoSpeakers.map {
        entry($0.sentenceID + 10, $0.original, $0.translation, speaker: $0.speaker.map { $0.number + 3 },
              turn: $0.startsTurn)
    }

    private static let tall: CaptionStyle = {
        var style = CaptionStyle()
        style.maxHeight = 400
        return style
    }()

    private struct Shot {
        var style = CaptionStyle()
        var entries: [CaptionHistoryEntry]? = nil
        var accessibility = BubbleAccessibility(reduceMotion: true)
        var hover = false
        var recording = false
        var banner: String?
        var reserveTranslation = false
        var live = false
        /// How long the run loop turns before drawing.
        var settle: TimeInterval = 0.15
        /// Applied to the window before it is drawn (resizing, streaming).
        var prepare: ((OverlayWindow) -> Void)?
    }

    @discardableResult
    private func render(_ name: String, _ shot: Shot, stages: [Stage] = [.bright, .dark]) throws -> NSBitmapImageRep? {
        var rendered: NSBitmapImageRep?
        try withIsolatedPreferences { preferences in
            Snapshot.prepare()
            var style = shot.style
            style.hidden = false
            preferences.captionStyle = style
            let window = OverlayWindow()
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            window.accessibilityOverride = shot.accessibility
            window.reservesTranslationRow = shot.reserveTranslation
            window.isRecording = shot.recording
            if shot.live {
                window.sessionState = .live
                window.header.startedAt = Date().addingTimeInterval(-754)
            }
            let entries = shot.entries ?? Self.translated
            if entries.isEmpty { window.reveal() } else { window.showHistory(entries) }
            shot.prepare?(window)
            window.orderOut(nil)
            if let banner = shot.banner {
                window.showTranscriptSaveStatus(banner, tone: .success, open: {})
            }
            if shot.hover { window.host.setPointerInside(true, animated: false) }
            RunLoop.main.run(until: Date().addingTimeInterval(shot.settle))
            let surface = window.surface
            surface.frame = NSRect(origin: .zero, size: window.frame.size)
            // The material cannot be captured; it is stood in for below.
            let blurAlpha = surface.backdrop.blurAlpha
            surface.blur.isHidden = true
            let bubble = Snapshot.bitmap(of: surface)
            rendered = bubble
            for stageKind in stages {
                let size = NSSize(width: max(bubble.size.width + 160, 1000), height: bubble.size.height + 160)
                let stage = switch stageKind {
                case .bright: Snapshot.backdrop(size: size, mode: .light)
                case .dark: Snapshot.backdrop(size: size, mode: .dark)
                case .white: Snapshot.flatStage(size: size, color: .white)
                case .black: Snapshot.flatStage(size: size, color: .black)
                }
                let origin = CGPoint(x: (size.width - bubble.size.width) / 2, y: 64)
                if blurAlpha > 0 {
                    let capsule = BubbleGeometry.capsuleFrame(in: CGRect(origin: origin, size: bubble.size))
                    Snapshot.glassUnderlay(on: stage, frame: capsule, cornerRadius: Tokens.Bubble.radius,
                                           tint: surface.theme.isDark ? NSColor(white: 0.12, alpha: 0.35)
                                                                      : NSColor(white: 0.96, alpha: 0.35),
                                           alpha: blurAlpha)
                }
                Snapshot.composite(bubble, onto: stage, at: origin)
                #expect(entries.isEmpty || Snapshot.contentFraction(of: bubble) > 0.002, "blank render: \(name)")
                try Snapshot.write(stage, name: "\(name)-\(stageKind.rawValue)")
            }
        }
        return rendered
    }

    @Test("rest and hover, header states")
    func restAndHover() throws {
        try render("rest", Shot(live: true))
        try render("hover", Shot(hover: true, live: true))
        try render("hover-recording-banner", Shot(hover: true, recording: true, banner: "Saved to Transcripts", live: true))
        try render("rest-recording", Shot(recording: true, live: true))
        try render("empty", Shot(entries: []))
        try render("scrolled-back", Shot(style: { var s = CaptionStyle(); s.maxHeight = 200; return s }(),
                                         entries: Self.longHistory, prepare: { window in
                                             window.scrollHistoryForTests(to: 0)
                                         }))
    }

    @Test("Background 100, 50, 20, 0 %, blur on and off")
    func background() throws {
        for percent in [100, 50, 20, 0] {
            for blur in [false, true] {
                var style = CaptionStyle()
                style.maxHeight = 400
                style.backgroundOpacity = Double(percent) / 100
                style.blurBehind = blur
                let bubble = try render("background-\(percent)\(blur ? "-blur" : "")",
                                        Shot(style: style, entries: Self.twoSpeakers))
                if percent == 0, let bubble {
                    // Nothing of the container at rest: the header strip is
                    // clear but for the hit floor.
                    #expect(Self.maxAlpha(in: bubble, topPoints: Tokens.Bubble.headerHeight - 4) <= 3)
                }
            }
            var style = CaptionStyle()
            style.maxHeight = 400
            style.backgroundOpacity = Double(percent) / 100
            try render("background-\(percent)-hover", Shot(style: style, entries: Self.twoSpeakers, hover: true,
                                                            live: true))
        }
        var floating = CaptionStyle()
        floating.backgroundOpacity = 0
        floating.maxHeight = 400
        try render("background-0-flat", Shot(style: floating, entries: Self.twoSpeakers), stages: [.white, .black])
    }

    @Test("speakers: one, two, three with overlap; a late label")
    func speakers() throws {
        try render("speakers-1", Shot(entries: Self.translated.map {
            var e = $0; e.speaker = Self.speaker(1); e.startsTurn = $0.sentenceID == 1; e.speakerSettled = true; return e
        }))
        try render("speakers-2", Shot(style: Self.tall, entries: Self.twoSpeakers))
        try render("speakers-3-overlap", Shot(entries: Self.threeSpeakers))
        var light = CaptionStyle()
        light.appearance = .light
        try render("speakers-3-light", Shot(style: light, entries: Self.threeSpeakers))
        var faded = CaptionStyle()
        faded.backgroundOpacity = 0
        try render("speakers-3-background-0", Shot(style: faded, entries: Self.threeSpeakers))
        // A second voice arrives: the earlier turn gains its label late.
        for (name, wait) in [("late-label-growing", 0.06), ("late-label-done", 0.4)] {
            try render("speakers-\(name)", Shot(entries: [], accessibility: BubbleAccessibility(), settle: 0,
                                                 prepare: { window in
                window.show(text: "So the first thing we need to figure out is where the budget is going.",
                            isFinal: true, sentenceID: 1)
                window.showSpeaker(Self.speaker(1), overlapping: false, forSentenceID: 1)
                window.show(text: "Marketing took most of it last quarter.", isFinal: true, sentenceID: 2)
                window.showSpeaker(Self.speaker(1), overlapping: false, forSentenceID: 2)
                window.show(text: "Honestly, I think we can ship a week earlier.", isFinal: true, sentenceID: 3)
                window.showSpeaker(Self.speaker(2), overlapping: false, forSentenceID: 3)
                RunLoop.main.run(until: Date().addingTimeInterval(wait))
            }))
        }
    }

    @Test("translation, awaiting translation, scripts")
    func content() throws {
        try render("translation", Shot())
        try render("awaiting-translation", Shot(entries: [Self.entry(1, "Wir müssen zuerst klären, wohin das Budget fließt.")],
                                                reserveTranslation: true))
        try render("partial", Shot(entries: [], prepare: { window in
            window.show(text: "Final line of the previous sentence.", isFinal: true, sentenceID: 1)
            window.show(text: "And this one is still being", isFinal: false, sentenceID: 2)
            // The coalesced render is a main-queue block this synchronous
            // test cannot drain; a style pass draws the same rows.
            window.applyStyle()
        }))
        try render("german-compounds", Shot(entries: [
            Self.entry(1, "Die Donaudampfschifffahrtsgesellschaftskapitänsmütze liegt neben der Rindfleischetikettierungsüberwachungsaufgabenübertragungsgesetzesvorlage.",
                       "The Danube steamship company captain's cap lies next to the beef labelling supervision bill."),
        ]))
        try render("cjk", Shot(entries: [
            Self.entry(1, "今日はいい天気ですね。散歩に行きましょうか？", "今天天气很好。我们去散步吧？"),
            Self.entry(2, "我们需要先弄清楚预算的去向，然后再讨论时间表。", "まず予算の行方を明確にしてから、スケジュールについて話し合う必要があります。"),
        ]))
        try render("large-text", Shot(style: CaptionStyle().withTextSize(54)))
        try render("small-text", Shot(style: CaptionStyle().withTextSize(16)))
    }

    @Test("sizes: minimum, wide and tall user size")
    func sizes() throws {
        try render("size-min", Shot(entries: Self.twoSpeakers, hover: true, live: true, prepare: { window in
            window.userResized(.topRight, by: .zero, phase: .began)
            window.userResized(.topRight, by: CGSize(width: -4000, height: -4000), phase: .ended)
        }))
        try render("size-wide-tall", Shot(entries: Self.longHistory, hover: true, live: true, prepare: { window in
            window.userResized(.left, by: .zero, phase: .began)
            window.userResized(.left, by: CGSize(width: -300, height: 0), phase: .ended)
            window.userResized(.top, by: .zero, phase: .began)
            window.userResized(.top, by: CGSize(width: 0, height: 260), phase: .ended)
        }))
    }

    @Test("light appearance, Increase Contrast, Reduce Transparency")
    func accessibility() throws {
        var light = CaptionStyle()
        light.appearance = .light
        try render("light", Shot(style: light, entries: Self.twoSpeakers))
        try render("light-hover", Shot(style: light, entries: Self.twoSpeakers, hover: true, live: true))
        var faded = CaptionStyle()
        faded.backgroundOpacity = 0.2
        faded.blurBehind = true
        try render("increase-contrast", Shot(style: faded, entries: Self.twoSpeakers,
                                             accessibility: BubbleAccessibility(increaseContrast: true, reduceMotion: true),
                                             hover: true, live: true))
        try render("reduce-transparency", Shot(style: faded, entries: Self.twoSpeakers,
                                               accessibility: BubbleAccessibility(reduceTransparency: true,
                                                                                  reduceMotion: true)))
        var amber = CaptionStyle()
        amber.translationTone = .amber
        try render("tone-amber", Shot(style: amber))
    }

    /// The largest alpha in the capsule's top `topPoints`, in 0…255, away
    /// from the rounded corners and the shadow margin.
    private static func maxAlpha(in rep: NSBitmapImageRep, topPoints: CGFloat) -> Int {
        guard let data = rep.bitmapData else { return 255 }
        let bytes = rep.bitsPerPixel / 8
        let margin = Int((Tokens.Bubble.windowInset + 1) * Snapshot.scale)
        let rows = Int(topPoints * Snapshot.scale) + margin
        let inset = Int((Tokens.Bubble.radius + Tokens.Bubble.windowInset) * Snapshot.scale)
        var result = 0
        for y in margin..<min(rows, rep.pixelsHigh) {
            for x in inset..<max(inset, rep.pixelsWide - inset) {
                result = max(result, Int(data[y * rep.bytesPerRow + x * bytes + 3]))
            }
        }
        return result
    }
}
