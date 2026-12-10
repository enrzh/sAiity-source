import AppKit
import SwiftUI

/// Text entry and shortcut keys.
///
/// `KitTextField` is a 28 pt field on the input elevation with a 1 pt
/// `border_focus` outline while editing. Saving when typing pauses is the
/// caller's job (debounce the binding). `KitKeyTray` shows a shortcut's keys
/// in a recessed tray as tall as a button; a recorder puts one live
/// `KitKeycap` per key in it and sinks a key while it is held.
struct KitTextField: View {
    let label: String
    @Binding var text: String
    var placeholder: String?
    /// IBM Plex Mono, for paths and commands.
    var mono = false

    init(label: String, text: Binding<String>, placeholder: String? = nil, mono: Bool = false) {
        self.label = label
        _text = text
        self.placeholder = placeholder
        self.mono = mono
    }

    static let height: CGFloat = 28

    @Environment(\.kitTheme) private var theme
    @Environment(\.isEnabled) private var enabled
    @FocusState private var editing: Bool
    @Environment(\.kitPreviewState) private var preview
    private var focused: Bool { preview?.focused ?? editing }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: KitRadius.md, style: .continuous)
        let role: TypeRole = mono ? .mono : .rowTitle
        TextField(text: $text, prompt: placeholder.map { Text(verbatim: $0).foregroundStyle(theme.textFaint) }) {
            Text(verbatim: label)
        }
        .textFieldStyle(.plain)
        .font(role.font)
        .tracking(role.tracking)
        .foregroundStyle(theme.textBase)
        .focused($editing)
        .focusEffectDisabled()
        .padding(.horizontal, KitSpace.s)
        .frame(height: Self.height)
        .background(shape.fill(theme.bgBase))
        .kitElevation(.input, radius: KitRadius.md)
        .overlay {
            if focused {
                shape.strokeBorder(theme.borderFocus, lineWidth: 1).allowsHitTesting(false)
            }
        }
        .opacity(enabled ? 1 : 0.5)
        .accessibilityLabel(Text(verbatim: label))
    }
}

/// One low-profile key: a face on a cap whose skirt shows below it. While
/// `down`, the face sinks into the skirt; the key's bounds never change.
struct KitKeycap: View {
    let label: String
    var down = false

    init(_ label: String, down: Bool = false) {
        self.label = label
        self.down = down
    }

    static let height: CGFloat = 22
    static let skirt: CGFloat = 1.5
    static let rim: CGFloat = 0.5
    static let faceRadius: CGFloat = 4
    static let legend = TypeRole(size: 11, weight: 400, lineHeight: 14, tracking: 0)

    @Environment(\.kitTheme) private var theme

    var body: some View {
        let m = KeyMaterial(theme)
        let travel = down ? Self.skirt - Self.rim : 0
        let faceHeight = Self.height - Self.rim - Self.skirt
        let face = RoundedRectangle(cornerRadius: Self.faceRadius, style: .continuous)
        let cap = RoundedRectangle(cornerRadius: Self.faceRadius + Self.rim, style: .continuous)
        Text(verbatim: label)
            .kitType(Self.legend)
            .foregroundStyle(m.ink)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .frame(minWidth: Self.height - 2 * Self.rim, minHeight: faceHeight, maxHeight: faceHeight)
            .background(face.fill(m.face))
            .overlay(face.fill(LinearGradient(colors: [theme.white(down ? 0 : 0.03).color,
                                                       theme.black(down ? 0.08 : 0.02).color],
                                              startPoint: .top, endPoint: .bottom)))
            .padding(.horizontal, Self.rim)
            .padding(.top, Self.rim)
            .padding(.bottom, Self.skirt - travel)
            .background(cap.fill(LinearGradient(colors: [m.capTop.color, m.capBottom.color],
                                                startPoint: .top, endPoint: .bottom)))
            .shadow(color: theme.black(m.contact).color, radius: 0.25, x: 0, y: 0.5)
            .shadow(color: theme.black(m.cast * (down ? 0 : 1)).color, radius: Self.skirt, x: 0, y: Self.skirt)
            .padding(.top, travel)
            .frame(height: Self.height)
            .kitAnimation(KitMotion.control, value: down)
    }
}

/// The keys of one shortcut in a recessed well.
struct KitKeyTray<Keys: View>: View {
    let label: String
    @ViewBuilder let keys: Keys

    init(label: String, @ViewBuilder keys: () -> Keys) {
        self.label = label
        self.keys = keys()
    }

    /// Shows a shortcut's keys at rest.
    init(label: String, keys names: [String]) where Keys == ForEach<[String], String, KitKeycap> {
        self.label = label
        self.keys = ForEach(names, id: \.self) { KitKeycap($0) }
    }

    static var padding: CGFloat { 3 }
    static var gap: CGFloat { 3 }

    @Environment(\.kitTheme) private var theme

    var body: some View {
        let radius = KitKeycap.faceRadius + KitKeycap.rim + Self.padding
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let (top, bottom, rim, well): (KitColor, KitColor, KitColor, Double) = theme.isDark
            ? (theme.bgDeep, theme.layer01.mix(theme.bgBase, 0.3), theme.white(0.07), 0.6)
            : (theme.layer04.mix(theme.layer03, 0.35), theme.layer03.mix(theme.layer02, 0.6), theme.black(0.07), 0.14)
        HStack(spacing: Self.gap) { keys }
            .padding(Self.padding)
            .background(shape.fill(LinearGradient(colors: [top.color, bottom.color], startPoint: .top, endPoint: .bottom)))
            .overlay(shape.strokeBorder(rim, lineWidth: KitMetrics.hair))
            .kitInnerShadow(shape, color: theme.black(well), y: 1, blur: 2.5)
            .clipShape(shape)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: label))
    }
}

/// The keys' material, from the theme: in light a warm off-white face on a
/// cap shading to warm grey, in dark a space-black face on a cap that falls
/// to the deepest background.
private struct KeyMaterial {
    let capTop: KitColor
    let capBottom: KitColor
    let face: KitColor
    let ink: KitColor
    let contact: Double
    let cast: Double

    init(_ t: Theme) {
        if t.isDark {
            capTop = t.layer03.mix(t.layer04, 0.35)
            capBottom = t.bgDeep
            face = t.bgBase.mix(t.layer01, 0.6)
            ink = t.textBase.mix(t.textFaint, 0.15)
            contact = 0.8
            cast = 0.5
        } else {
            capTop = KitColor(0xffffff)
            capBottom = t.layer04.mix(t.textFaint, 0.28).mix(t.warning.fg, 0.05)
            face = t.layer02.mix(t.warning.bg, 0.35)
            ink = t.textBase.mix(t.textMuted, 0.15)
            contact = 0.2
            cast = 0.12
        }
    }
}

extension KitColor {
    /// `amount` of `other` mixed into this colour (both opaque).
    func mix(_ other: KitColor, _ amount: Double) -> KitColor {
        other.opacity(amount).over(self)
    }
}

extension View {
    /// An inset shadow along the inside of `shape`, as CSS `inset` draws it.
    func kitInnerShadow<S: InsettableShape>(_ shape: S, color: KitColor, y: CGFloat, blur: CGFloat) -> some View {
        overlay(
            shape.strokeBorder(color, lineWidth: blur * 2)
                .offset(y: y)
                .blur(radius: blur / 2)
                .mask(shape)
                .allowsHitTesting(false)
        )
    }
}
