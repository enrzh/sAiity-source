import AppKit

/// The caption bubble: a borderless, click-through panel above everything,
/// holding the kit capsule (`BubbleSurfaceView` → `BubbleContentView`) and
/// the caption rows (`BubbleRowView`).
///
/// Sizing. The window is the capsule plus a transparent margin for its
/// shadow; everything below is about the CAPSULE (`BubbleGeometry`).
/// - Width: automatic (a fraction of the screen, capped at a readable line
///   length) until the user drags a side edge; from then on the dragged
///   width, up to the full screen.
/// - Height: automatic (the content, up to `maxHeight` or 80 % of the
///   screen) until the user drags the top or bottom edge; from then on the
///   dragged height fixes how much history shows, and older lines scroll.
/// - The bottom edge stays where the user put it: the bubble grows upward.
/// - Position and size persist per display configuration
///   (`BubblePlacementStore`). A double-click on an edge, or Reset Size in
///   the context menu, returns both axes to automatic.
final class OverlayWindow: NSPanel {
    let host = BubbleContentView()
    private(set) lazy var surface = BubbleSurfaceView(contentView: host)
    var scrollView: NSScrollView { host.scrollView }
    var historyStack: FlippedDocumentView { host.historyStack }
    private(set) var history = CaptionHistory()
    private(set) var rowViews: [Int: BubbleRowView] = [:]
    /// Rows that scrolled out of the history, kept for the next ones.
    private var spareRows: [BubbleRowView] = []

    /// Captured at construction, so notification callbacks read the same
    /// preferences as the code that created the window.
    private let preferences: Preferences
    private var appliedHidden: Bool

    /// The system accessibility settings, unless a test or the snapshot
    /// harness draws a particular combination.
    var accessibilityOverride: BubbleAccessibility? {
        didSet { applyStyle() }
    }

    var bubbleAccessibility: BubbleAccessibility { accessibilityOverride ?? .system }

    /// The stored style as drawn: the accessibility settings applied.
    var effectiveStyle: CaptionStyle { preferences.captionStyle.adjusted(for: bubbleAccessibility) }
    private(set) var ink: BubbleInk

    // MARK: Placement

    /// A size the user dragged, per axis; nil is automatic.
    private(set) var userWidth: CGFloat?
    private(set) var userHeight: CGFloat?
    /// The user moved the bubble (or it was restored from a placement):
    /// sizing keeps its position instead of returning to the default spot.
    private var hasCustomPosition = false
    private var displayKey: String
    private var resizeStart: NSRect?
    /// A click on an edge that does not move is not a resize: the size is
    /// adopted only once the pointer has travelled this far.
    private static let resizeSlop: CGFloat = 2
    private var resizeMoved = false

    // MARK: Callbacks

    /// Copies the current line; false when there was nothing to copy.
    var onCopy: (() -> Bool)?
    var onStop: (() -> Void)?
    var onSettings: (() -> Void)?
    var onClear: (() -> Void)?

    var contextMenu: (() -> NSMenu?)? {
        get { host.contextMenu }
        set { host.contextMenu = newValue }
    }

    var isRecording: Bool {
        get { host.header.recording }
        set { host.header.recording = newValue }
    }

    var header: BubbleHeaderModel { host.header }

    init() {
        let preferences = Preferences.shared
        self.preferences = preferences
        appliedHidden = preferences.captionStyle.hidden
        ink = BubbleInk(style: preferences.captionStyle, accessibility: .system)
        displayKey = BubblePlacementStore.currentKey
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false               // the capsule draws its own elevation
        ignoresMouseEvents = true       // resting state: click-through
        isMovable = false               // move only via performDrag
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        // No system fade: captions appear and leave with the speech.
        animationBehavior = .none
        setAccessibilityLabel(String(localized: "Caption bubble"))

        contentView = surface
        NotificationCenter.default.addObserver(self, selector: #selector(historyScrollChanged(_:)),
                                               name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)
        wireHost()
        restorePlacement()
        applyStyle()

        NotificationCenter.default.addObserver(
            forName: .syllivraCaptionStyleChanged, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.applyStyle() }
            }
        // Reduce Transparency / Increase Contrast / Reduce Motion changing
        // mid-session take effect immediately, like every other style change.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.applyStyle() }
            }
        NotificationCenter.default.addObserver(
            forName: .syllivraCaptionPreview, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.showPreview() }
            }
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    private func wireHost() {
        header.onJump = { [weak self] in self?.jumpToLatest() }
        header.onHide = { [weak self] in self?.toggleHidden() }
        header.onStop = { [weak self] in self?.onStop?() }
        header.onSettings = { [weak self] in self?.onSettings?() }
        header.onClear = { [weak self] in self?.onClear?() }
        header.onCopy = { [weak self] in
            guard let self, self.onCopy?() == true else { return }
            self.showBanner(.init(text: String(localized: "Copied"), tone: .success), dismissAfter: 1.5)
        }
        header.onOpenBanner = { [weak self] in
            self?.bannerOpen?()
            self?.dismissBanner()
        }
        host.onDragEnded = { [weak self] in self?.userMoved() }
        host.onResize = { [weak self] zone, delta, phase in self?.userResized(zone, by: delta, phase: phase) }
        host.onResetSize = { [weak self] in self?.resetSize() }
        host.bubbleMenuItems = { [weak self] in
            guard let self else { return [] }
            return [
                BubbleMenuItem(String(localized: "Reset Size"),
                               enabled: self.userWidth != nil || self.userHeight != nil) { [weak self] in
                    self?.resetSize()
                },
                BubbleMenuItem(String(localized: "Clear the caption"), enabled: !self.history.entries.isEmpty) {
                    [weak self] in self?.onClear?()
                },
            ]
        }
    }

    // MARK: - Session state

    /// What the header says about the caption session.
    var sessionState: BubbleHeaderModel.SessionState {
        get { header.session }
        set {
            guard newValue != header.session else { return }
            if newValue == .off {
                header.startedAt = nil
            } else if header.session == .off {
                header.startedAt = Date()
            }
            header.session = newValue
        }
    }

    // MARK: - Banner

    private var bannerOpen: (() -> Void)?
    private var bannerWork: DispatchWorkItem?

    /// A transcript save's progress or result as a small banner in the
    /// header strip. `open` adds an Open button. Results dismiss themselves.
    func showTranscriptSaveStatus(_ message: String, tone: BubbleHeaderModel.Banner.Tone = .neutral,
                                  inProgress: Bool = false, open: (() -> Void)? = nil) {
        bannerOpen = open
        showBanner(.init(text: message, tone: tone, canOpen: open != nil), dismissAfter: inProgress ? nil : 8)
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func showBanner(_ banner: BubbleHeaderModel.Banner, dismissAfter seconds: TimeInterval?) {
        bannerWork?.cancel()
        bannerWork = nil
        header.banner = banner
        guard let seconds else { return }
        let work = DispatchWorkItem { [weak self] in self?.dismissBanner() }
        bannerWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func dismissBanner() {
        bannerWork?.cancel()
        bannerWork = nil
        bannerOpen = nil
        header.banner = nil
    }

    // MARK: - Geometry

    /// The capsule, in screen coordinates.
    var capsuleFrame: NSRect { BubbleGeometry.capsuleFrame(in: frame) }

    private var screen0: NSScreen? { BubblePlacementStore.bestScreen(for: frame) ?? NSScreen.main }

    /// The smallest capsule: the header and one line of the original.
    var minimumCapsuleSize: NSSize {
        NSSize(width: BubbleGeometry.minWidth,
               height: Tokens.Bubble.headerHeight + Tokens.Bubble.bottomPadding + ink.originalLineHeight)
    }

    private var chromeHeight: CGFloat { Tokens.Bubble.headerHeight + Tokens.Bubble.bottomPadding }

    private func defaultCapsule(in visible: NSRect) -> NSRect {
        let width = targetWidth(in: visible)
        let height = minimumCapsuleSize.height
        return NSRect(x: visible.midX - width / 2, y: visible.minY + 90, width: width, height: height)
    }

    /// Non-zero while the app itself is moving the window.
    private var programmaticMoves = 0

    private func setCapsule(_ capsule: NSRect, display: Bool = true) {
        let target = BubbleGeometry.windowFrame(for: capsule)
        guard target != frame else { return }
        programmaticMoves += 1
        setFrame(target, display: display)
        programmaticMoves -= 1
    }

    private func restorePlacement() {
        guard let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        guard let placement = BubblePlacementStore.load(for: displayKey, from: preferences),
              let screen = BubblePlacementStore.bestScreen(for: placement.frame) else {
            hasCustomPosition = false
            userWidth = nil
            userHeight = nil
            setCapsule(defaultCapsule(in: visible), display: false)
            return
        }
        hasCustomPosition = true
        let v = screen.visibleFrame
        userWidth = placement.userWidth.map { min(CGFloat($0), v.width) }
        userHeight = placement.userHeight.map { min(CGFloat($0), v.height) }
        setCapsule(BubbleGeometry.restore(placement.frame, into: v), display: false)
    }

    @objc private func screensChanged() {
        // A display was added or removed: this configuration has its own
        // placement, or none yet.
        let key = BubblePlacementStore.currentKey
        if key != displayKey {
            displayKey = key
            restorePlacement()
        }
        sizeToFit(immediateShrink: true)
    }

    /// The capsule width, independent of what it is showing: captions and
    /// late translations never resize the bubble sideways.
    private func targetWidth(in visible: NSRect) -> CGFloat {
        if let userWidth { return BubbleGeometry.draggedWidth(userWidth, visible: visible.width) }
        let st = effectiveStyle
        return BubbleGeometry.autoWidth(visible: visible.width, fraction: CGFloat(st.widthFraction),
                                        margin: CGFloat(st.screenMargin),
                                        cap: BubbleGeometry.readableWidth(fontSize: CGFloat(st.textSize)))
    }

    /// The caption text's width inside a capsule of `width`.
    static func textWidth(capsuleWidth width: CGFloat) -> CGFloat {
        max(1, (width - Tokens.Bubble.textRail * 2).rounded(.down))
    }

    /// Grow fast, shrink slow: the next sentence's first partial replaces the
    /// previous sentence, and a three-line caption collapsing to one line and
    /// regrowing word by word reads as a pulse at every sentence. Growth is
    /// immediate; a shrink lands once the smaller need has lasted this long.
    private static let shrinkHold: TimeInterval = 1.5
    private var shrinkWork: DispatchWorkItem?
    private var allowShrink = false

    private(set) var followsLatest = true
    private var isAdjustingScroll = false
    private static let volatileRenderInterval: TimeInterval = 0.1
    private var renderWork: DispatchWorkItem?
    private var lastRenderAt = Date.distantPast
    private var volatileSentenceID: Int?
    /// Work counters: how often the bubble re-rendered, re-laid out its
    /// history and asked to be ordered in.
    private(set) var renderPassCount = 0
    private(set) var historyLayoutPassCount = 0
    private(set) var presentationRequestCount = 0

    /// Size the capsule: width from the setting or the user, height from the
    /// content or the user, bottom edge fixed. Then lay the rows out.
    ///
    /// `immediateShrink` bypasses the shrink hold, for deliberate actions
    /// (a style change, a reset, a display change).
    private func sizeToFit(immediateShrink: Bool = false) {
        guard let screen = screen0 else { return }
        let v = screen.visibleFrame
        let st = effectiveStyle
        let width = targetWidth(in: v)
        let textWidth = Self.textWidth(capsuleWidth: width)
        let minHeight = minimumCapsuleSize.height

        var height: CGFloat
        if let userHeight {
            height = BubbleGeometry.draggedHeight(userHeight, minHeight: minHeight, visible: v.height)
        } else {
            let target = BubbleGeometry.autoHeight(content: contentHeight(textWidth: textWidth), chrome: chromeHeight,
                                                   minHeight: minHeight, maxHeight: CGFloat(st.maxHeight),
                                                   visible: v.height)
            let current = capsuleFrame.height
            height = target
            if immediateShrink || allowShrink || target >= current - 0.5 {
                shrinkWork?.cancel()
                shrinkWork = nil
            } else {
                height = current
                if shrinkWork == nil {
                    let work = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.shrinkWork = nil
                        self.allowShrink = true
                        self.sizeToFit()
                        self.allowShrink = false
                    }
                    shrinkWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.shrinkHold, execute: work)
                }
            }
        }

        let current = capsuleFrame
        var f = current
        f.size = NSSize(width: width, height: height)
        // Width changes only when a setting or the user changes it; re-centre
        // on it then. origin.y is the bottom edge: the bubble grows upward.
        if abs(width - current.width) > 0.5 { f.origin.x = current.midX - width / 2 }
        if !hasCustomPosition {
            f.origin.x = v.midX - width / 2
            f.origin.y = v.minY + 90
        }
        setCapsule(BubbleGeometry.clamp(f, into: v, margin: CGFloat(st.screenMargin),
                                        respectMargin: userWidth == nil))
        layoutHistory()
    }

    /// Force the bubble back inside its screen, whatever put it outside.
    func keepOnScreen() {
        guard let screen = screen0 else { return }
        let f = BubbleGeometry.clamp(capsuleFrame, into: screen.visibleFrame,
                                     margin: CGFloat(preferences.captionStyle.screenMargin),
                                     respectMargin: userWidth == nil)
        setCapsule(f)
    }

    // MARK: - Moving and resizing

    private func userMoved() {
        hasCustomPosition = true
        keepOnScreen()
        savePlacement()
    }

    /// A resize from the content view's tracking loop: `delta` is the
    /// pointer's travel since the drag began.
    func userResized(_ zone: BubbleGeometry.Zone, by delta: CGSize, phase: BubbleContentView.ResizePhase) {
        switch phase {
        case .began:
            resizeStart = capsuleFrame
            resizeMoved = false
        case .changed, .ended:
            guard let start = resizeStart, let screen = screen0 else { return }
            resizeMoved = resizeMoved || max(abs(delta.width), abs(delta.height)) >= Self.resizeSlop
            guard resizeMoved else {
                if phase == .ended { resizeStart = nil }
                return
            }
            let resized = BubbleGeometry.resize(start, zone: zone, by: delta, minSize: minimumCapsuleSize,
                                                visible: screen.visibleFrame)
            if zone.contains(.left) || zone.contains(.right) { userWidth = resized.width }
            if zone.contains(.top) || zone.contains(.bottom) { userHeight = resized.height }
            hasCustomPosition = true
            setCapsule(resized)
            layoutHistory()
            if phase == .ended {
                resizeStart = nil
                savePlacement()
            }
        }
    }

    private func savePlacement() {
        BubblePlacementStore.save(BubblePlacement(frame: capsuleFrame, userWidth: userWidth.map(Double.init),
                                                  userHeight: userHeight.map(Double.init)),
                                  for: displayKey, in: preferences)
    }

    /// Back to automatic width and height, keeping the position.
    func resetSize() {
        userWidth = nil
        userHeight = nil
        sizeToFit(immediateShrink: true)
        if hasCustomPosition { savePlacement() }
    }

    /// Forget the position and the size for this display configuration and
    /// return to the default spot.
    func resetPosition() {
        hasCustomPosition = false
        userWidth = nil
        userHeight = nil
        BubblePlacementStore.reset(for: displayKey, in: preferences)
        sizeToFit(immediateShrink: true)
    }

    // MARK: - Style

    /// Push the persisted look onto the live window. Called on every change so
    /// the settings page is a real preview, not a promise about next launch.
    func applyStyle() {
        let accessibility = bubbleAccessibility
        let st = preferences.captionStyle
        ink = BubbleInk(style: st, accessibility: accessibility)
        surface.apply(style: st, accessibility: accessibility)
        updateRows()
        let wasHidden = appliedHidden
        appliedHidden = st.hidden
        if st.hidden {
            orderOut(nil)
        } else if !history.entries.isEmpty {
            presentIfNeeded()
        } else if wasHidden {
            reveal()
        }
        sizeToFit(immediateShrink: true)
        scrollIfFollowing()
    }

    /// Hide or show the bubble without stopping captions. The menu, the hot
    /// key, the header's close button and the URL verb all come here.
    func toggleHidden() {
        var st = preferences.captionStyle
        st.hidden.toggle()
        preferences.captionStyle = st
        if !st.hidden { reveal() }
    }

    /// Reveal an intentionally enabled bubble even before the first caption
    /// arrives.
    func reveal() {
        guard !preferences.captionStyle.hidden else { return }
        sizeToFit(immediateShrink: true)
        presentIfNeeded(allowEmpty: true)
    }

    /// Present the bubble from one place, repairing a frame left unusable by
    /// a display change first.
    private func presentIfNeeded(allowEmpty: Bool = false) {
        guard !preferences.captionStyle.hidden, allowEmpty || !history.entries.isEmpty else {
            orderOut(nil)
            return
        }
        guard let screen = screen0 else { return }
        let visible = screen.visibleFrame
        if frame.width <= 1 || frame.height <= 1 { setCapsule(defaultCapsule(in: visible), display: false) }
        setCapsule(BubbleGeometry.clamp(capsuleFrame, into: visible,
                                        margin: CGFloat(preferences.captionStyle.screenMargin),
                                        respectMargin: userWidth == nil), display: false)
        alphaValue = 1
        if !isVisible {
            presentationRequestCount += 1
            orderFrontRegardless()
        }
    }

    /// Show sample text so legibility can be judged without waiting for someone
    /// to speak.
    func showPreview() {
        let st = preferences.captionStyle
        clearHistory()
        show(text: CaptionStyle.longPreviewOriginal, isFinal: true, sentenceID: -1)
        showTranslation(st.showTranslation ? CaptionStyle.longPreviewTranslation : "", forSentenceID: -1)
        presentIfNeeded()
    }

    // MARK: - Content

    /// `text` is shown dimmed while volatile so it is visually obvious the
    /// engine may still revise it.
    func show(text: String, isFinal: Bool, sentenceID: Int? = nil) {
        let id = sentenceID ?? history.entries.last?.sentenceID ?? -1
        if !text.isEmpty {
            history.upsertOriginal(text, sentenceID: id)
            volatileSentenceID = isFinal ? nil : id
            renderHistory(immediate: isFinal)
        }
        guard !preferences.captionStyle.hidden else { orderOut(nil); return }
        presentIfNeeded()
    }

    /// Shown under the original line. `stale` dims it: the source has moved
    /// on, so this translation belongs to the previous sentence.
    func showTranslation(_ text: String, stale: Bool = false) {
        guard let id = history.entries.last?.sentenceID else { return }
        showTranslation(text, forSentenceID: id, stale: stale)
    }

    func showTranslation(_ text: String, forSentenceID sentenceID: Int, stale: Bool = false) {
        // An empty value is used when translation is switched off. Keep the
        // history intact; the style controls whether those rows are visible.
        if !text.isEmpty {
            history.upsertTranslation(text, forSentenceID: sentenceID, stale: stale)
        }
        renderHistory(immediate: true)
    }

    /// A caption line's speaker settled. See `CaptionHistory.setSpeaker`.
    func showSpeaker(_ speaker: SpeakerID?, overlapping: Bool, forSentenceID sentenceID: Int) {
        history.setSpeaker(speaker, overlapping: overlapping, forSentenceID: sentenceID)
        guard speaker != nil || overlapping else { return }
        renderHistory(immediate: true)
    }

    /// A new caption session.
    func resetSpeakers() { history.resetSpeakers() }

    /// The source moved on while this translation stayed.
    func markTranslationStale(forSentenceID sentenceID: Int) {
        history.markTranslationStale(forSentenceID: sentenceID)
        renderHistory(immediate: true)
    }

    /// Hold the translation line of the newest row (as "…") for as long as
    /// translation is enabled, so the bubble does not grow when the
    /// translation arrives and shrink at the next caption.
    var reservesTranslationRow = false {
        didSet {
            guard reservesTranslationRow != oldValue else { return }
            renderHistory(immediate: true)
        }
    }

    /// Replace the visible history, used by the recent-caption recap and the
    /// settings preview. The live transcript remains the source of truth.
    func showHistory(_ entries: [CaptionHistoryEntry]) {
        followsLatest = true
        header.showsJump = false
        volatileSentenceID = nil
        history.replace(with: entries)
        renderHistory(immediate: true)
        presentIfNeeded()
    }

    /// True only while a caption row is actually on screen.
    var hasVisibleCaption: Bool {
        !preferences.captionStyle.hidden && !history.entries.isEmpty
    }

    func clearHistory(keepVisible: Bool = false) {
        followsLatest = true
        header.showsJump = false
        volatileSentenceID = nil
        history.clear()
        renderHistory(immediate: true)
        if keepVisible {
            presentIfNeeded(allowEmpty: true)
        } else {
            orderOut(nil)
        }
    }

    func clear() { clearHistory() }

    // MARK: - Rows

    /// Names the user gave this session's speakers, by number.
    var speakerNames: [Int: String] = [:] {
        didSet { if speakerNames != oldValue { renderHistory(immediate: true) } }
    }

    /// Speaker labels appear once the session has heard a second voice.
    private var labelsShown: Bool {
        let numbered = history.entries.compactMap(\.speaker?.number).max() ?? 0
        return max(history.speakerCount, numbered) > 1
    }

    private func rowContents() -> [(Int, BubbleRowContent)] {
        let st = effectiveStyle
        let labels = labelsShown
        let last = history.entries.last?.sentenceID
        return history.entries.map { entry in
            let isLast = entry.sentenceID == last
            return (entry.sentenceID, BubbleRowContent(
                entry: entry, labelsShown: labels, showTranslation: st.showTranslation,
                reserveTranslation: reservesTranslationRow && isLast,
                isVolatile: entry.sentenceID == volatileSentenceID, isLatest: isLast,
                speakerNames: speakerNames))
        }
    }

    /// The gap above a row: a turn change is wider than a line of the same
    /// turn.
    static func gap(above content: BubbleRowContent) -> CGFloat {
        content.lead == nil ? Tokens.Bubble.lineGap : Tokens.Bubble.turnGap
    }

    /// The content's height at `textWidth`, from the rows' cached
    /// measurements.
    private func contentHeight(textWidth: CGFloat) -> CGFloat {
        var height: CGFloat = 0
        for (index, entry) in history.entries.enumerated() {
            guard let row = rowViews[entry.sentenceID] else { continue }
            if index > 0 { height += Self.gap(above: row.content) }
            height += row.height(width: textWidth)
        }
        return height
    }

    /// Bring every row up to date with the history. Rows whose content did
    /// not change are not touched; a row that gains its speaker label late
    /// grows it in.
    private func updateRows() {
        let contents = rowContents()
        let ids = Set(contents.map(\.0))
        for (id, row) in rowViews where !ids.contains(id) {
            row.removeFromSuperview()
            rowViews[id] = nil
            if spareRows.count < 8 { spareRows.append(row) }
        }
        var revealing: [BubbleRowView] = []
        for (id, content) in contents {
            if let row = rowViews[id] {
                let gainsLabel = row.content.lead == nil && content.lead != nil
                if row.set(content, ink: ink), gainsLabel, !bubbleAccessibility.reduceMotion {
                    row.labelReveal = 0
                    revealing.append(row)
                }
            } else {
                let row = spareRows.popLast() ?? BubbleRowView(frame: .zero)
                row.labelReveal = 1
                row.textInset = BubbleContentView.haloRoom
                row.set(content, ink: ink)
                historyStack.addSubview(row)
                rowViews[id] = row
            }
        }
        if !revealing.isEmpty { animateLabels(revealing) }
    }

    private var labelAnimation: Timer?

    /// A late label grows its row's height and fades in over
    /// `labelRevealDuration`, the history staying pinned to the bottom.
    private func animateLabels(_ rows: [BubbleRowView]) {
        let start = Date()
        labelAnimation?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                let t = min(1, Date().timeIntervalSince(start) / Tokens.Bubble.labelRevealDuration)
                let eased = CGFloat(1 - pow(1 - t, 3))
                for row in self.rowViews.values where row.labelReveal < 1 || rows.contains(row) {
                    row.labelReveal = max(row.labelReveal, eased)
                }
                self.sizeToFit()
                self.scrollIfFollowing()
                if t >= 1 {
                    timer.invalidate()
                    self.labelAnimation = nil
                }
            }
        }
        labelAnimation = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Place every row. Newest at the bottom; when the rows are shorter than
    /// the visible area (a user height taller than the content), they sit at
    /// the bottom of it, next to where the next line will appear.
    private func layoutHistory() {
        historyLayoutPassCount += 1
        let textWidth = Self.textWidth(capsuleWidth: capsuleFrame.width)
        let docWidth = textWidth + BubbleContentView.haloRoom * 2
        let visibleHeight = scrollView.contentView.bounds.height
        let content = contentHeight(textWidth: textWidth)
        let docHeight = max(content, visibleHeight, 1)
        var y = docHeight - content
        for (index, entry) in history.entries.enumerated() {
            guard let row = rowViews[entry.sentenceID] else { continue }
            if index > 0 { y += Self.gap(above: row.content) }
            let height = row.height(width: textWidth)
            let target = NSRect(x: 0, y: y, width: docWidth, height: max(1, height))
            if row.frame != target { row.frame = target }
            y += height
        }
        let size = NSSize(width: docWidth, height: docHeight)
        if historyStack.frame.size != size { historyStack.setFrameSize(size) }
        // A new size (a resize, a reset, a late label) keeps the newest line
        // in view; while reading back, `renderHistory` keeps the reader's line.
        scrollIfFollowing()
    }

    private func scrollToLatest() {
        isAdjustingScroll = true
        defer { isAdjustingScroll = false }
        let maxY = max(0, historyStack.bounds.height - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func scrollIfFollowing() {
        if followsLatest { scrollToLatest() }
    }

    @objc func historyScrollChanged(_ notification: Notification? = nil) {
        guard !isAdjustingScroll else { return }
        let remaining = historyStack.bounds.height - scrollView.contentView.bounds.maxY
        followsLatest = remaining <= 8
        if header.showsJump == followsLatest { header.showsJump = !followsLatest }
    }

    func jumpToLatest() {
        followsLatest = true
        header.showsJump = false
        scrollToLatest()
    }

    var isReviewingHistory: Bool { isVisible && !followsLatest }

    /// Apply the history to the rows and reflow: once per final update, at
    /// most once per `volatileRenderInterval` for partials.
    private func renderHistory(immediate: Bool = false) {
        if !immediate {
            guard renderWork == nil else { return }
            let delay = max(0, Self.volatileRenderInterval - Date().timeIntervalSince(lastRenderAt))
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.renderWork != nil else { return }
                self.renderWork = nil
                self.renderHistory(immediate: true)
            }
            renderWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return
        }
        renderWork?.cancel()
        renderWork = nil
        lastRenderAt = Date()
        renderPassCount += 1
        // Keep the line being read in place while reading back.
        let oldOffset = scrollView.contentView.bounds.minY
        let anchor = followsLatest ? nil : history.entries.lazy.compactMap { entry -> (Int, CGFloat)? in
            guard let row = self.rowViews[entry.sentenceID], row.frame.maxY > oldOffset else { return nil }
            return (entry.sentenceID, oldOffset - row.frame.minY)
        }.first
        isAdjustingScroll = true
        defer { isAdjustingScroll = false }
        updateRows()
        sizeToFit()
        if !followsLatest {
            let offset = anchor.flatMap { id, inset in rowViews[id].map { $0.frame.minY + inset } } ?? oldOffset
            let maximum = max(0, historyStack.bounds.height - scrollView.contentView.bounds.height)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(maximum, max(0, offset))))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            header.showsJump = true
            return
        }
        scrollToLatest()
    }
}
