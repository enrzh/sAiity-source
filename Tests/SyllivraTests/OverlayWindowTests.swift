import AppKit
import Testing

@testable import Syllivra

@MainActor
@Suite struct OverlayWindowTests {
    @Test("a caption update lays the history out once, reuses its rows and never reorders the window")
    func captionUpdatesAvoidRepeatedLayoutAndPresentation() {
        withIsolatedPreferences { _ in
            var style = CaptionStyle.current
            style.hidden = false
            CaptionStyle.current = style
            let window = OverlayWindow()
            defer { window.orderOut(nil) }
            window.showHistory((0..<40).map { CaptionHistoryEntry(sentenceID: $0, original: "Synthetic caption \($0).") })
            let rows = Set(window.rowViewsForTests.map(ObjectIdentifier.init))
            let layouts = window.historyLayoutPassesForTests
            let presentations = window.presentationRequestsForTests
            let began = ContinuousClock.now
            for index in 0..<200 { window.show(text: "Synthetic caption updated \(index).", isFinal: true, sentenceID: 39) }
            // One pass per update, plus at most one more when the newest row
            // changes its height (two lines become three).
            let passes = window.historyLayoutPassesForTests - layouts
            #expect(passes >= 200 && passes <= 202, "\(passes) layout passes for 200 updates")
            #expect(window.presentationRequestsForTests == presentations)
            #expect(Set(window.rowViewsForTests.map(ObjectIdentifier.init)) == rows, "rows were rebuilt")
            #expect(window.historyEntriesForTests.count == 40)
            #expect(window.historyEntriesForTests.last?.original == "Synthetic caption updated 199.")
            print("SYLLIVRA_PERF bubble updates=200 rows=40 layouts=\(passes) presentations=\(window.presentationRequestsForTests - presentations) elapsed=\(began.duration(to: .now))")
        }
    }

    @Test("the surface fades its container, blur included, and never the content")
    func surfaceFadesContainerOnly() {
        let content = BubbleContentView(frame: .zero)
        let surface = BubbleSurfaceView(contentView: content)
        surface.frame = NSRect(x: 0, y: 0, width: 420, height: 120)
        var style = CaptionStyle()
        surface.apply(style: style, accessibility: BubbleAccessibility())
        #expect(!surface.blurShownForTests && surface.contentAttachedForTests)
        style.blurBehind = true
        style.backgroundOpacity = 0.5
        surface.apply(style: style, accessibility: BubbleAccessibility())
        #expect(surface.blurShownForTests && surface.blur.alphaValue == 0.5)
        #expect(content.alphaValue == 1 && surface.contentAttachedForTests)
        #expect(surface.blur.frame == BubbleGeometry.capsuleFrame(in: surface.bounds))
        surface.apply(style: style, accessibility: BubbleAccessibility(reduceTransparency: true))
        #expect(!surface.blurShownForTests && surface.backdrop.isFull)
    }

    @Test("the saved-transcript banner offers Open and dismisses; a save in progress has no Open")
    func saveBanner() throws {
        withIsolatedPreferences { _ in
            let window = OverlayWindow()
            var opened = 0
            window.showTranscriptSaveStatus(String(localized: "Saving transcript…"), inProgress: true)
            #expect(window.header.banner?.canOpen == false)
            window.showTranscriptSaveStatus(String(localized: "Saved to Transcripts"), tone: .success) { opened += 1 }
            #expect(window.header.banner?.canOpen == true && window.header.showsStatus)
            window.header.onOpenBanner?()
            #expect(opened == 1)
            #expect(window.header.banner == nil, "Open dismisses the banner")
            window.orderOut(nil)
        }
    }

    @Test("the header is drawn on hover; its room is reserved, so the text never moves")
    func headerRevealKeepsText() {
        withIsolatedPreferences { _ in
            var style = CaptionStyle.current
            style.hidden = false
            CaptionStyle.current = style
            let window = OverlayWindow()
            window.show(text: "A line that stays put.", isFinal: true, sentenceID: 1)
            let host = window.host
            let rest = host.scrollView.frame
            #expect(!window.header.revealed || NSWorkspace.shared.isVoiceOverEnabled)
            host.setPointerInside(true, animated: false)
            #expect(window.header.revealed)
            #expect(host.scrollView.frame == rest)
            #expect(rest.maxY <= host.headerRect.minY, "text sits under the header strip")
            host.setPointerInside(false, animated: false)
            window.orderOut(nil)
        }
    }

    @Test("reading history survives incoming captions and translation until Jump to latest")
    func readerControlsScrolling() async throws {
        try await withIsolatedPreferences { _ in
            var style = CaptionStyle.current
            style.hidden = false
            style.maxHeight = 180
            CaptionStyle.current = style
            let window = OverlayWindow()
            window.showHistory((0..<30).map {
                CaptionHistoryEntry(sentenceID: $0, original: "Earlier caption number \($0).")
            })
            window.jumpToLatest()
            try #require(window.historyScrollMaximumForTests > 100)
            #expect(window.followsLatestForTests)
            window.scrollHistoryForTests(to: 40)
            #expect(!window.followsLatestForTests)
            #expect(window.header.showsJump)
            let offset = window.historyScrollOffsetForTests
            window.show(text: "New speech at the bottom.", isFinal: true, sentenceID: 30)
            window.showTranslation("Earlier translated caption.", forSentenceID: 25)
            await Task.yield(); await Task.yield()
            #expect(!window.followsLatestForTests)
            #expect(abs(window.historyScrollOffsetForTests - offset) <= 1)
            window.jumpToLatest()
            #expect(window.followsLatestForTests && !window.header.showsJump)
            #expect(abs(window.historyScrollOffsetForTests - window.historyScrollMaximumForTests) <= 1)
            window.scrollHistoryForTests(to: 0)
            window.clearHistory(keepVisible: true)
            #expect(window.followsLatestForTests)
            window.orderOut(nil)
        }
    }

    @Test("text size changes reach the live bubble for both lines")
    func textSizeReachesTheBubble() {
        withIsolatedPreferences { _ in
            CaptionStyle.current = CaptionStyle().withTextSize(38)
            let window = OverlayWindow()
            #expect(window.ink.originalFont.pointSize == 38)
            #expect(window.ink.translationFont.pointSize == CGFloat(CaptionStyle().withTextSize(38).translationSize))
            window.orderOut(nil)
        }
    }

    @Test("explicitly revealing the subtitle bubble works before the first caption")
    func revealBeforeFirstCaption() {
        withIsolatedPreferences { _ in
            var style = CaptionStyle.current
            style.hidden = false
            CaptionStyle.current = style
            let window = OverlayWindow()
            window.reveal()
            #expect(window.isVisible)
            window.orderOut(nil)
        }
    }

    @Test("subtitle bubble presents its first caption at least the minimum size")
    func firstCaptionPresentation() {
        withIsolatedPreferences { _ in
            var style = CaptionStyle.current
            style.hidden = false
            CaptionStyle.current = style
            let window = OverlayWindow()
            window.show(text: "Ich denke we should ship this today.", isFinal: true, sentenceID: 1)
            window.showTranslation("Ich denke, wir sollten das heute versenden.", forSentenceID: 1)
            #expect(window.isVisible)
            #expect(window.capsuleFrame.width >= BubbleGeometry.minWidth)
            #expect(window.capsuleFrame.height >= window.minimumCapsuleSize.height)
            window.clearHistory(keepVisible: true)
            #expect(window.isVisible)
            #expect(!window.hasVisibleCaption)
            window.orderOut(nil)
        }
    }

    @Test("clear is only for a caption that is on screen")
    func clearRequiresAVisibleCaption() {
        withIsolatedPreferences { _ in
            var style = CaptionStyle.current
            style.hidden = false
            CaptionStyle.current = style
            let window = OverlayWindow()
            #expect(!window.hasVisibleCaption)
            window.show(text: "A caption is showing.", isFinal: true, sentenceID: 1)
            #expect(window.hasVisibleCaption)
            style.hidden = true
            CaptionStyle.current = style
            #expect(!window.hasVisibleCaption)
            window.orderOut(nil)
        }
    }

    @Test("volatile caption updates coalesce renders")
    func volatileUpdatesCoalesce() async throws {
        let window = OverlayWindow()
        let before = window.renderPassesForTests
        for index in 0..<8 {
            window.show(text: "Hello revision \(index)", isFinal: false, sentenceID: 1)
        }
        try await Task.sleep(nanoseconds: 180_000_000)
        #expect(window.renderPassesForTests - before <= 2)
        window.orderOut(nil)
    }

    @Test("the session clock starts with the session and the header says so")
    func sessionState() {
        withIsolatedPreferences { _ in
            let window = OverlayWindow()
            #expect(window.header.stateText == String(localized: "Captions off"))
            window.sessionState = .starting
            let started = window.header.startedAt
            #expect(started != nil)
            window.sessionState = .live
            #expect(window.header.startedAt == started, "the clock runs from the start, not from live")
            #expect(window.header.stateText == String(localized: "Live"))
            window.isRecording = true
            #expect(window.header.stateText == String(localized: "Saving transcript") && window.header.showsStatus)
            window.sessionState = .off
            #expect(window.header.startedAt == nil)
            #expect(BubbleHeaderModel.clock(65) == "01:05" && BubbleHeaderModel.clock(3725) == "1:02:05")
            window.orderOut(nil)
        }
    }
}

@Suite struct BubbleAccessibilityTests {
    @MainActor
    @Test("the header's buttons are labelled kit controls with tooltips")
    func headerControlsAreLabelled() {
        let content = BubbleContentView(frame: NSRect(x: 0, y: 0, width: 600, height: 160))
        content.header.session = .live
        // At rest too: accessibility clients find the buttons without a pointer.
        content.headerView.layoutSubtreeIfNeeded()
        let controls = content.headerView.controls
        let labels = Set(controls.map(\.behavior.label))
        for label in ["Stop captions", "Copy this caption", "Clear the caption", "Caption settings", "Hide captions"] {
            #expect(labels.contains(String(localized: String.LocalizationValue(label))), "\(label) missing")
        }
        #expect(controls.allSatisfy { $0.toolTip == $0.behavior.label && !$0.behavior.label.isEmpty })
    }

    @MainActor
    @Test("the menu bar icon says whether captions are running")
    func statusItemSaysWhetherCaptionsRun() {
        #expect(StatusMenu.statusItemDescription(running: false, recording: false)
                == String(localized: "Syllivra, captions off"))
        #expect(StatusMenu.iconOpacity(running: false) < StatusMenu.iconOpacity(running: true))
        #expect(StatusMenu.statusItemDescription(running: true, recording: false)
                == String(localized: "Syllivra, captions on"))
        #expect(StatusMenu.statusItemDescription(running: true, recording: true)
                == String(localized: "Syllivra, recording"))
    }
}
