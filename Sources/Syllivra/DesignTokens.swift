import AppKit
import SwiftUI

/// The spacing scale and text styles the setup window draws with, and the
/// caption bubble's own metrics. System controls keep their own metrics; these are for
/// the places where the app lays things out itself, so those places agree.
enum Tokens {
    /// A 4-point scale. Anything the app spaces by hand picks one of these.
    enum Space {
        static let xxs: CGFloat = 4
        static let xs: CGFloat = 8
        static let s: CGFloat = 12
        static let m: CGFloat = 16
        static let l: CGFloat = 20
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
    }

    /// Text styles for the app's own SwiftUI surfaces.
    enum Text {
        static let title = Font.title2.weight(.semibold)
        static let headline = Font.headline
        static let body = Font.body
        static let secondary = Font.callout
        static let caption = Font.caption
    }

    /// The caption bubble's own numbers, on the kit's grammar: a capsule
    /// (`KitCapsule`) with a 36 pt header strip, caption rows on the 16 pt
    /// text rail, and the Background setting's legibility aids.
    enum Bubble {
        // MARK: Shell

        /// Transparent margin around the capsule for its shadow.
        static let windowInset: CGFloat = KitCapsule.windowInset
        static let radius: CGFloat = KitCapsule.radius
        /// The header strip. Its room is reserved at rest too, so the caption
        /// text never moves when the pointer arrives.
        static let headerHeight: CGFloat = KitCapsule.headerHeight
        /// Header buttons: 28 pt, at the concentric inset (radius 14 − 8 = 6,
        /// the icon button's own radius), 4 apart.
        static let buttonSize: CGFloat = KitCapsule.closeSize
        static let buttonInset: CGFloat = KitCapsule.buttonInset
        static let buttonGap: CGFloat = KitSpace.xs
        /// Caption text sits on the capsule text rail.
        static let textRail: CGFloat = KitMetrics.rowX
        static let bottomPadding: CGFloat = KitSpace.m
        /// The narrowest capsule: the header's state and its five buttons.
        static let minWidth: CGFloat = 320
        /// The longest comfortable caption line, in ems of the original text.
        /// About 60–70 characters in Latin script, the range subtitle style
        /// guides recommend; wider than this the eye loses the next line.
        static let maxLineEms: CGFloat = 30

        // MARK: Rows

        /// Original to its translation.
        static let pairGap: CGFloat = KitSpace.xxs
        /// Between rows of one speaker's turn, and between turns.
        static let lineGap: CGFloat = KitSpace.xs
        static let turnGap: CGFloat = KitSpace.m
        /// Speaker label line to the text under it; the label's dot.
        static let labelGap: CGFloat = KitSpace.xs
        static let labelDot: CGFloat = 6
        /// Caption line height as a multiple of the text size: room for CJK
        /// fallback glyphs and German diacritics without lines of different
        /// heights.
        static let lineHeightRatio: CGFloat = 1.3
        /// The translation is a step smaller than the original.
        static let translationScale: CGFloat = 26.0 / 30.0
        /// Inter weights (100–900): the caption is content, read at a glance.
        static let originalWeight: CGFloat = 500
        static let translationWeight: CGFloat = 440
        /// Increase Contrast.
        static let originalWeightContrast: CGFloat = 620
        static let translationWeightContrast: CGFloat = 530
        /// Earlier rows step back so the newest line is found at a glance; a
        /// line the engine may still revise is dimmer.
        static let historyOpacity: CGFloat = 0.72
        static let volatileOpacity: CGFloat = 0.72
        /// A late speaker label grows its row's height over this long.
        static let labelRevealDuration: TimeInterval = 0.18

        // MARK: Resizing

        /// The grab band along each window edge and the square at each corner.
        static let edgeGrab: CGFloat = 8
        static let cornerGrab: CGFloat = 18
        /// The grip drawn at the bottom-right corner on hover.
        static let gripSize: CGFloat = 10

        // MARK: Background setting (see `BubbleBackdrop`)

        /// The capsule's own fill under the optional blur, so the picture
        /// shows through the material while the text keeps a dark base.
        static let blurredSurfaceAlpha: CGFloat = 0.72
        /// What the bubble still paints once the container fades: below what
        /// the eye can see (under 1 % black), above zero, so the window server
        /// keeps treating the bubble's region as part of the window.
        static let hitFloorAlpha: CGFloat = 1.5 / 255
        /// The outline around each glyph with no background at all.
        static let glyphOutlineAlpha: CGFloat = 0.85
        /// The outline's total stroke width, as a percentage of the point
        /// size (half of it lies outside the glyph): about 1.8 pt at 30 pt.
        static let glyphOutlineWidthPercent: CGFloat = 12
        /// The soft halo around the outlined glyphs with no background.
        static let haloShadowAlpha: CGFloat = 0.9
        static let haloShadowBlur: CGFloat = 3.5
        /// The backing behind the header's clusters with no background.
        static let controlBackingAlpha: CGFloat = 0.6
        /// The faint outline that shows the bubble's extent on hover.
        static let hoverOutlineWidth: CGFloat = 1
        static let hoverOutlineLight: CGFloat = 0.7
        static let hoverOutlineDark: CGFloat = 0.45
    }
}
