import AppKit

/// Where the caption bubble was left and the size the user gave it, for one
/// display configuration. Capsule coordinates (see `BubbleGeometry`).
struct BubblePlacement: Codable, Equatable, Sendable {
    /// The capsule's last frame, wherever its size came from.
    var frame: NSRect
    /// A width or height the user chose by dragging an edge; nil means
    /// automatic in that axis.
    var userWidth: Double?
    var userHeight: Double?

    var hasUserSize: Bool { userWidth != nil || userHeight != nil }

    private enum CodingKeys: String, CodingKey { case x, y, width, height, userWidth, userHeight }

    init(frame: NSRect, userWidth: Double? = nil, userHeight: Double? = nil) {
        self.frame = frame
        self.userWidth = userWidth
        self.userHeight = userHeight
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        frame = NSRect(x: try c.decode(Double.self, forKey: .x), y: try c.decode(Double.self, forKey: .y),
                       width: try c.decode(Double.self, forKey: .width),
                       height: try c.decode(Double.self, forKey: .height))
        userWidth = (try? c.decodeIfPresent(Double.self, forKey: .userWidth)) ?? nil
        userHeight = (try? c.decodeIfPresent(Double.self, forKey: .userHeight)) ?? nil
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Double(frame.minX), forKey: .x)
        try c.encode(Double(frame.minY), forKey: .y)
        try c.encode(Double(frame.width), forKey: .width)
        try c.encode(Double(frame.height), forKey: .height)
        try c.encodeIfPresent(userWidth, forKey: .userWidth)
        try c.encodeIfPresent(userHeight, forKey: .userHeight)
    }
}

/// The bubble's placements, one per display configuration
/// (`BubbleGeometry.displayKey`), under `Preferences.captionPlacements`.
enum BubblePlacementStore {
    /// The displays attached now.
    @MainActor static var currentKey: String {
        BubbleGeometry.displayKey(NSScreen.screens.map(\.frame))
    }

    static func load(for key: String, from preferences: Preferences = .shared) -> BubblePlacement? {
        if let placement = preferences.captionPlacements[key] { return placement }
        // A bubble placed before placements were per display: the frame it was
        // left at and the width an edge drag chose, read until the first save.
        guard let window = preferences.captionFrame, window.width > 1, window.height > 1 else { return nil }
        return BubblePlacement(frame: BubbleGeometry.capsuleFrame(in: window),
                               userWidth: preferences.captionUserWidth.flatMap { $0 > 1 ? $0 : nil })
    }

    static func save(_ placement: BubblePlacement, for key: String, in preferences: Preferences = .shared) {
        var all = preferences.captionPlacements
        all[key] = placement
        preferences.captionPlacements = all
        clearLegacy(in: preferences)
    }

    /// Forget this configuration's placement (Reset position).
    static func reset(for key: String, in preferences: Preferences = .shared) {
        var all = preferences.captionPlacements
        all[key] = nil
        preferences.captionPlacements = all
        clearLegacy(in: preferences)
    }

    private static func clearLegacy(in preferences: Preferences) {
        if preferences.captionFrame != nil { preferences.captionFrame = nil }
        if preferences.captionUserWidth != nil { preferences.captionUserWidth = nil }
    }

    /// The screen a frame is on, decided by its CENTRE rather than by which
    /// display it overlaps most.
    ///
    /// Overlap area is not stable under resize: a bubble straddling two
    /// displays can flip to the other one purely by growing a line taller, and
    /// since the automatic width is derived from the screen, it would then
    /// jump width for no reason the user can see. A centre point cannot flip
    /// unless the bubble is actually moved.
    @MainActor static func bestScreen(for frame: NSRect) -> NSScreen? {
        let c = NSPoint(x: frame.midX, y: frame.midY)
        if let hit = NSScreen.screens.first(where: { NSPointInRect(c, $0.frame) }) { return hit }
        // Centre is off every display (a monitor was unplugged): fall back to
        // whichever still overlaps, then to the primary.
        var best: NSScreen?
        var bestArea: CGFloat = 0
        for s in NSScreen.screens {
            let a = s.visibleFrame.intersection(frame)
            let area = a.isNull ? 0 : a.width * a.height
            if area > bestArea { bestArea = area; best = s }
        }
        return best ?? NSScreen.main
    }
}
