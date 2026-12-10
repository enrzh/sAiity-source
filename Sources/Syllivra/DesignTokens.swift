import AppKit
import SwiftUI

/// The one spacing scale, corner-radius family and set of text styles the
/// app's own surfaces draw with: the caption bubble, the settings preview and
/// the setup window. System controls keep their own metrics; these are for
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

    /// Corner radii, smallest to largest. The bubble's own radius is a style
    /// setting (`CaptionStyle.cornerRadius`); `bubble` is its default.
    enum Radius {
        static let control: CGFloat = 6
        static let card: CGFloat = 10
        static let preview: CGFloat = 16
        static let bubble: CGFloat = 22
    }

    /// Text styles for the app's own SwiftUI surfaces.
    enum Text {
        static let title = Font.title2.weight(.semibold)
        static let headline = Font.headline
        static let body = Font.body
        static let secondary = Font.callout
        static let caption = Font.caption
    }

    /// Metrics of the caption bubble.
    enum Bubble {
        /// Left and right inset of the caption text.
        static let horizontalPadding: CGFloat = Space.xl
        /// The strip along the top that holds the status and the controls. It
        /// is reserved even while the controls are hidden, so hovering never
        /// moves the text.
        static let controlStripHeight: CGFloat = 34
        static let topPadding: CGFloat = 32
        static let bottomPadding: CGFloat = 18
        /// Between one original/translation pair and the next. Three times the
        /// gap inside a pair, so each pair reads as one unit.
        static let pairGap: CGFloat = 18
        /// Hover controls: a circular target big enough to hit without aiming.
        static let controlSize: CGFloat = 26
        static let controlSymbolSize: CGFloat = 13
        static let controlSpacing: CGFloat = 6
        /// The longest comfortable caption line, in ems of the original text.
        /// About 60–70 characters in Latin script, the range subtitle style
        /// guides recommend; wider than this the eye loses the next line.
        static let maxLineEms: CGFloat = 30
        /// Earlier pairs step back so the newest line is found at a glance.
        static let historyOpacity: CGFloat = 0.78
        /// Speaker labels sit above the line they belong to.
        static let speakerFontSize: CGFloat = 13
        static let speakerGap: CGFloat = 2

        // MARK: Background setting (see `BubbleBackdrop`)

        /// What the content view still paints once the container fades: below
        /// what the eye can see (under 1 % black), above zero, so the window
        /// server keeps treating the bubble's region as part of the window.
        static let hitFloorAlpha: CGFloat = 1.5 / 255
        /// The dark outline around each glyph with no background at all.
        static let glyphOutlineAlpha: CGFloat = 0.85
        /// The outline's total stroke width, as a percentage of the point
        /// size (half of it lies outside the glyph): about 1.8 pt at 30 pt.
        static let glyphOutlineWidthPercent: CGFloat = 12
        /// The soft shadow around the outlined glyphs with no background.
        static let haloShadowAlpha: CGFloat = 0.9
        static let haloShadowBlur: CGFloat = 3.5
        /// The dark disc behind each hover control and the pill behind the
        /// status text with no background.
        static let controlBackingAlpha: CGFloat = 0.5
        /// The faint outline that shows the bubble's extent on hover.
        static let hoverOutlineWidth: CGFloat = 1
        static let hoverOutlineLight: CGFloat = 0.7
        static let hoverOutlineDark: CGFloat = 0.45
    }
}
