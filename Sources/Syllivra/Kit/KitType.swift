import AppKit
import CoreText
import SwiftUI

/// The kit's typefaces and type roles.
///
/// `KitFonts.registerBundled()` runs once at launch and makes Inter (variable)
/// and IBM Plex Mono available to this process; tests call
/// `KitFonts.register(directory:)` with the repository's `Resources/Fonts`.
/// If a face is missing, every role falls back to the system font at the same
/// size and weight, so nothing breaks, it only looks less like the reference.
///
/// Views never pick sizes or weights: they name a `TypeRole` and apply it with
/// `.kitType(.rowTitle)`, which sets the font (Inter at its exact variable
/// weight, e.g. 440 or 530), the tracking and the line height.
enum KitFonts {
    /// The family name Inter registers under.
    static let interFamily = "Inter"
    static let monoFamily = "IBM Plex Mono"
    static let files = ["InterVariable.ttf", "IBMPlexMono-Regular.ttf", "IBMPlexMono-Medium.ttf"]

    /// Registers the faces the app bundle carries in `Contents/Resources/Fonts`.
    @discardableResult
    static func registerBundled() -> Bool {
        guard let directory = Bundle.main.resourceURL?.appendingPathComponent("Fonts", isDirectory: true) else {
            return false
        }
        return register(directory: directory)
    }

    /// Registers every kit face found in `directory` for this process.
    /// Faces already registered count as registered. Returns whether Inter is
    /// usable afterwards.
    @discardableResult
    static func register(directory: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        for file in files {
            let url = directory.appendingPathComponent(file)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            var error: Unmanaged<CFError>?
            if !CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
                // Registering the same file twice is not a failure.
                let code = error.map { CFErrorGetCode($0.takeRetainedValue()) }
                if code != CTFontManagerError.alreadyRegistered.rawValue { continue }
            }
        }
        cache.removeAll()
        return interAvailable
    }

    static var interAvailable: Bool { NSFont(name: "Inter", size: 13) != nil || hasFamily(interFamily) }

    private static func hasFamily(_ family: String) -> Bool {
        NSFontManager.shared.availableFontFamilies.contains(family)
    }

    /// Inter (or Plex Mono) at `size` and an exact variable `weight`
    /// (100–900), with tabular figures on request. Falls back to the system
    /// font when the face is not registered.
    static func font(size: CGFloat, weight: CGFloat, mono: Bool = false, tabular: Bool = false) -> NSFont {
        let key = CacheKey(size: size, weight: weight, mono: mono, tabular: tabular)
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache[key] { return hit }
        let made = make(key)
        cache[key] = made
        return made
    }

    private struct CacheKey: Hashable {
        let size: CGFloat, weight: CGFloat, mono: Bool, tabular: Bool
    }

    nonisolated(unsafe) private static var cache: [CacheKey: NSFont] = [:]
    private static let lock = NSLock()

    /// `wght` as a four-character OpenType axis tag.
    private static let weightAxis = 0x7767_6874
    /// Inter's optical size axis. Pinned to its 14 pt default (the text
    /// design the reference renders with) so 18 and 22 pt do not switch to
    /// the tighter display cut.
    private static let opticalSizeAxis = 0x6f70_737a

    private static func make(_ key: CacheKey) -> NSFont {
        var attributes: [CFString: Any] = [:]
        if key.mono {
            attributes[kCTFontFamilyNameAttribute] = monoFamily
            attributes[kCTFontTraitsAttribute] = [kCTFontWeightTrait: key.weight >= 500 ? 0.23 : 0.0]
        } else {
            attributes[kCTFontFamilyNameAttribute] = interFamily
            attributes[kCTFontVariationAttribute] = [weightAxis: key.weight, opticalSizeAxis: 14]
        }
        if key.tabular {
            attributes[kCTFontFeatureSettingsAttribute] = [[
                kCTFontFeatureTypeIdentifierKey: kNumberSpacingType,
                kCTFontFeatureSelectorIdentifierKey: kMonospacedNumbersSelector,
            ]]
        }
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        let font = CTFontCreateWithFontDescriptor(descriptor, key.size, nil) as NSFont
        let wanted = key.mono ? monoFamily : interFamily
        if font.familyName == wanted { return font }
        // Not registered: the system face at the nearest named weight.
        let system = key.mono
            ? NSFont.monospacedSystemFont(ofSize: key.size, weight: systemWeight(key.weight))
            : NSFont.systemFont(ofSize: key.size, weight: systemWeight(key.weight))
        guard key.tabular else { return system }
        let tabular = system.fontDescriptor.addingAttributes([.featureSettings: [[
            NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
            NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector,
        ]]])
        return NSFont(descriptor: tabular, size: key.size) ?? system
    }

    private static func systemWeight(_ weight: CGFloat) -> NSFont.Weight {
        switch weight {
        case ..<450: .regular
        case ..<550: .medium
        case ..<650: .semibold
        default: .bold
        }
    }
}

/// A named text style: size, variable weight, line height and tracking, as
/// the design system's type table gives them.
struct TypeRole: Equatable, Sendable {
    let size: CGFloat
    let weight: CGFloat
    let lineHeight: CGFloat
    /// Letter spacing in points.
    let tracking: CGFloat
    var tabular = false
    var mono = false

    /// 22/600/28, tracking −0.3: a document title leading its own column.
    static let headline = TypeRole(size: 22, weight: 600, lineHeight: 28, tracking: -0.3)
    /// 18/600/24: a user-content detail title, a stat number.
    static let display = TypeRole(size: 18, weight: 600, lineHeight: 24, tracking: 0)
    /// 14/500/21: pane title, modal title.
    static let title = TypeRole(size: 14, weight: 500, lineHeight: 21, tracking: 0)
    /// 14/400/21: document body (transcripts, summaries).
    static let body = TypeRole(size: 14, weight: 400, lineHeight: 21, tracking: 0)
    /// 13/530/16: section label above a card, a row's value.
    static let label = TypeRole(size: 13, weight: 530, lineHeight: 16, tracking: -0.04)
    /// 13/530/20: headings inside a detail, list titles, buttons.
    static let strong = TypeRole(size: 13, weight: 530, lineHeight: 20, tracking: -0.04)
    /// 13/440/20: row title, sidebar item.
    static let rowTitle = TypeRole(size: 13, weight: 440, lineHeight: 20, tracking: -0.04)
    /// 12/440/16: row description, note, empty-state hint.
    static let description = TypeRole(size: 12, weight: 440, lineHeight: 16, tracking: 0)
    /// 11/440/12: list meta, sidebar footer.
    static let meta = TypeRole(size: 11, weight: 440, lineHeight: 12, tracking: 0.05)
    /// 11/530/12: group label, speaker label, tag.
    static let smallMedium = TypeRole(size: 11, weight: 530, lineHeight: 12, tracking: 0.05)
    /// `strong` with tabular figures: timers, elapsed time, countdowns.
    static let clock = TypeRole(size: 13, weight: 530, lineHeight: 20, tracking: -0.04, tabular: true)
    /// IBM Plex Mono 12/400/18: code, paths, commands only.
    static let mono = TypeRole(size: 12, weight: 400, lineHeight: 18, tracking: 0, mono: true)

    /// The same role with tabular figures, for numbers that change in place.
    var tabularFigures: TypeRole {
        var copy = self
        copy.tabular = true
        return copy
    }

    var nsFont: NSFont { KitFonts.font(size: size, weight: weight, mono: mono, tabular: tabular) }
    var font: Font { Font(nsFont as CTFont) }

    /// Extra space between lines so a wrapped paragraph keeps `lineHeight`.
    var lineSpacing: CGFloat {
        let f = nsFont
        return max(0, lineHeight - (f.ascender - f.descender + f.leading))
    }

    /// AppKit attributes: font, tracking, colour and the line height.
    func attributes(color: NSColor) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        return [.font: nsFont, .kern: tracking, .foregroundColor: color, .paragraphStyle: paragraph]
    }
}

extension View {
    /// Sets `role`'s font, tracking and line height. A single line occupies
    /// exactly `role.lineHeight`, with the extra split above and below as CSS
    /// half-leading does.
    func kitType(_ role: TypeRole) -> some View {
        modifier(KitTypeModifier(role: role))
    }
}

private struct KitTypeModifier: ViewModifier {
    let role: TypeRole

    func body(content: Content) -> some View {
        let spacing = role.lineSpacing
        content
            .font(role.font)
            .tracking(role.tracking)
            .lineSpacing(spacing)
            .padding(.vertical, spacing / 2)
    }
}
