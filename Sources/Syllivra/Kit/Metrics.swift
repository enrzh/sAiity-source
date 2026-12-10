import SwiftUI

/// Every size the kit lays out with. A number a view needs that is not here
/// becomes a new named token here, never a literal in the view.
///
/// Spacing steps are 2, 4, 8, 12, 16, 24, 32, 48 only. Two rails per side:
/// the page's edge (16), where titles, section labels and cards sit, and the
/// text rail (32), where a row's icon, text and control sit inside its card.
enum KitSpace {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
    static let xxxl: CGFloat = 48
    static let scale: [CGFloat] = [xxs, xs, s, m, l, xl, xxl, xxxl]
}

/// Corner radii. Inner shapes follow `inner = outer − inset`.
enum KitRadius {
    static let xs: CGFloat = 2    // badge, tone tag
    static let sm: CGFloat = 4    // sidebar item, small button, value button
    static let md: CGFloat = 6    // push button, select, text field, list row
    static let lg: CGFloat = 8    // card, content panel
    static let xl: CGFloat = 10   // modal, picker
    static let capsule: CGFloat = 14

    /// The radius of a shape `inset` points inside one of radius `outer`.
    static func concentric(_ outer: CGFloat, inset: CGFloat) -> CGFloat { max(0, outer - inset) }
}

/// Window and settings layout.
enum KitMetrics {
    /// Text rail: row icons, text and controls inside cards; modal titles.
    static let gutter: CGFloat = 32
    /// Row inset inside a card.
    static let rowX: CGFloat = 16
    /// The page's edge: pane title, section labels, cards, fields.
    static let edge: CGFloat = gutter - rowX
    static let sectionGap: CGFloat = 24
    /// Section label to its card.
    static let labelGap: CGFloat = 8
    static let headerHeight: CGFloat = 52
    /// Sidebar item, menu row.
    static let rowHeightCompact: CGFloat = 28
    /// One-line setting row.
    static let rowHeight: CGFloat = 48
    /// Title + description setting row.
    static let rowHeightDescribed: CGFloat = 60
    /// Vertical padding inside a setting row.
    static let rowY: CGFloat = 8
    /// Title to description.
    static let titleGap: CGFloat = 2
    /// Leading icon and its column.
    static let icon: CGFloat = 16
    static let iconLead: CGFloat = 28
    /// Height of a control inside a row (select, value, row button).
    static let rowControlHeight: CGFloat = 24
    /// Minimum width of a row's text before its control wraps below it.
    static let copyMinWidth: CGFloat = 160
    /// Sidebar width and the gap between its items.
    static let sidebarWidth: CGFloat = 220
    static let sidebarGap: CGFloat = 4
    /// Sidebar top inset under the traffic lights.
    static let sidebarTop: CGFloat = 40
    /// The content panel's clearance from the window edge.
    static let panelInset: CGFloat = 8
    /// Centred empty-state copy width.
    static let copyWidth: CGFloat = 280
    /// A select's menu: minimum width and the most rows shown before it scrolls.
    static let menuMinWidth: CGFloat = 200
    static let menuMaxRows = 8
    /// Hairline width in points at the 2x scale of every Mac the app runs on.
    static let hair: CGFloat = 0.5
}

/// Modal shell sizes and vertical rhythm.
enum KitModal {
    enum Width: CGFloat { case narrow = 460, medium = 560, wide = 640 }
    static let top: CGFloat = 20
    static let bottom: CGFloat = 16
    static let gap: CGFloat = 16
    /// Clearance from the window edges.
    static let margin: CGFloat = 24
    static let enterScale: CGFloat = 0.96
}

/// Capsule shell numbers (menu-bar panel, caption bubble, floating pills).
enum KitCapsule {
    static let radius: CGFloat = KitRadius.capsule
    /// Transparent margin between a capsule and its window's edge.
    static let windowInset: CGFloat = 4
    static let chipInset: CGFloat = 4     // → radius 10
    static let rowInset: CGFloat = 6      // → radius 8
    static let buttonInset: CGFloat = 8   // → radius 6
    static let rowX: CGFloat = 10
    static let headerHeight: CGFloat = 36
    static let rowHeight: CGFloat = 44
    static let rowGap: CGFloat = 2
    static let islandHeight: CGFloat = 40
    static let bannerHeight: CGFloat = 44
    static let closeSize: CGFloat = 28
    static let panelWidth: CGFloat = 252
}

/// Motion. Hover is instant; controls ~0.2 s, overlays ~0.24 s, both
/// critically damped. Every animation goes through `kitAnimation`, which
/// returns nil under Reduce Motion.
enum KitMotion {
    static let control = Animation.spring(duration: 0.2, bounce: 0)
    static let overlay = Animation.spring(duration: 0.24, bounce: 0)
}

extension View {
    /// Animates `value` changes with `animation`, or not at all under Reduce Motion.
    func kitAnimation<V: Equatable>(_ animation: Animation, value: V) -> some View {
        modifier(KitAnimationModifier(animation: animation, value: value))
    }
}

private struct KitAnimationModifier<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let animation: Animation
    let value: V

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}
