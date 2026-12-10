import AppKit
import Carbon.HIToolbox
import SwiftUI

// MARK: - Permissions

/// Live permission state for a settings page or the setup window.
///
/// macOS posts no notification when a privacy switch changes, and the user
/// flips it in another app. Polling once a second while a page is visible is
/// the only way the row can turn to "Allowed" while they are still looking.
@MainActor
@Observable
final class PermissionMonitor {
    private(set) var statuses: [AppPermission: AppPermission.Status] = [:]

    func status(_ permission: AppPermission) -> AppPermission.Status {
        statuses[permission] ?? permission.status
    }

    func refresh() async {
        for permission in AppPermission.allCases {
            var value = permission.status
            // The preflight can stay false after the user allows access, until
            // a relaunch. Only probe once asked: probing earlier may prompt.
            if permission == .screenRecording, value == .off,
               await ScreenRecordingPermission.probe() {
                value = .granted
            }
            if statuses[permission] != value { statuses[permission] = value }
        }
    }

    /// Runs for as long as the calling view's task does.
    func watch() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func missingForCaptions() -> [AppPermission] {
        AppPermission.requiredForCaptions.filter { status($0) != .granted }
    }
}

/// One permission as a settings row: name and purpose, then its Allow /
/// Allowed control.
struct PermissionRow: View {
    let permission: AppPermission
    let status: AppPermission.Status

    var body: some View {
        SettingRow(symbol: "waveform", title: permission.title, description: permission.purpose) {
            PermissionControl(permission: permission, status: status)
        }
    }
}

/// "Allowed" with a check once granted, otherwise the one action that
/// changes it: Allow (macOS still prompts) or System Settings.
struct PermissionControl: View {
    let permission: AppPermission
    let status: AppPermission.Status

    @Environment(\.kitTheme) private var theme

    var body: some View {
        switch status {
        case .granted:
            HStack(spacing: KitSpace.xs) {
                KitIcon("checkmark", color: theme.success.fg, size: 12)
                Text(verbatim: String(localized: "Allowed")).kitType(.label).foregroundStyle(theme.textMuted)
            }
            .accessibilityElement(children: .combine)
        case .notAsked:
            KitButton(String(localized: "Allow…"), size: .row) { permission.request() }
        case .off:
            KitButton(String(localized: "Open System Settings"), size: .row) { permission.request() }
        }
    }
}

// MARK: - Models

/// A model the current choice depends on but that is not on this Mac yet, as
/// a row with its download control. Empty when everything is in place.
struct RequiredModelRow: View {
    @Bindable var state: AppState
    let asset: ModelAsset

    var body: some View {
        let status = state.assets.first(where: { $0.id == asset.id }) ?? ModelRegistry.status(of: asset)
        if state.needsModelRepair(status) {
            let size = asset.advertisedBytes.map(ModelRegistry.format)
            SettingRow(symbol: "arrow.down.circle", title: asset.title,
                       description: !status.isInstalled ? size.map { String(localized: "Needs a download of \($0).") } : nil) {
                AssetControl(state: state, status: status)
            }
        }
    }
}

// MARK: - Bubble appearance

/// Writes one field of the caption style back as a whole new style, so the
/// live bubble and the preview both hear about it.
@MainActor
func styleBinding<Value>(_ state: AppState, _ keyPath: WritableKeyPath<CaptionStyle, Value>) -> Binding<Value> {
    Binding(
        get: { state.style[keyPath: keyPath] },
        set: { newValue in
            var updated = state.style
            updated[keyPath: keyPath] = newValue
            state.style = updated
        })
}

/// The bubble's look as one select. Every stored style resolves to one of
/// the looks (`CaptionStyle.preset`), so the select always names what is drawn.
struct BubbleStyleRow: View {
    @Bindable var state: AppState

    private var selection: Binding<BubbleStylePreset> {
        Binding(get: { state.style.preset },
                set: { preset in state.style = preset.applying(to: state.style) })
    }

    var body: some View {
        SettingRow(symbol: "paintpalette", title: String(localized: "Style"), description: state.style.preset.summary) {
            KitSelect(label: String(localized: "Style"),
                      options: BubbleStylePreset.allCases.map { KitOption($0, $0.title) },
                      selection: selection)
        }
    }
}

/// Text size for both lines of a bubble, which always change together.
struct BubbleTextSizeRow: View {
    @Bindable var state: AppState

    static let range: ClosedRange<Double> = 16...54

    var body: some View {
        let size = Binding(get: { state.style.original.fontSize },
                           set: { state.style = state.style.withTextSize($0.rounded()) })
        SettingRow(symbol: "textformat.size", title: String(localized: "Text size")) {
            KitSlider(value: size, in: Self.range, label: String(localized: "Text size"),
                      display: String(localized: "\(Int(state.style.original.fontSize.rounded())) pt"), step: 1)
        }
    }
}

/// How much of the bubble's background is drawn, for every look: 100 % is
/// the look as designed, 0 % leaves only the text over the picture.
struct BubbleBackgroundRow: View {
    @Bindable var state: AppState
    /// Reduce Transparency or Increase Contrast is on: the system keeps an
    /// opaque backing, so the slider is disabled and says why.
    var systemKeepsBackground = false

    var body: some View {
        let opacity = Binding(
            get: { systemKeepsBackground ? 1 : state.style.backgroundOpacity },
            set: { value in
                var updated = state.style
                updated.backgroundOpacity = CaptionStyle.clampedBackgroundOpacity(value)
                state.style = updated
            })
        let percent = Int((opacity.wrappedValue * 100).rounded())
        SettingRow(symbol: "square.dashed", title: String(localized: "Background"),
                   description: systemKeepsBackground
                       ? String(localized: "Reduce Transparency or Increase Contrast keeps it solid")
                       : String(localized: "Lower it to let the text float over the picture")) {
            KitSlider(value: opacity, in: 0...1, label: String(localized: "Background"),
                      display: String(localized: "\(percent)%"),
                      spoken: String(localized: "\(percent) percent"), step: 0.05)
        }
        .disabled(systemKeepsBackground)
        // The longer reason, on hover.
        .help(systemKeepsBackground
              ? String(localized: "Reduce Transparency or Increase Contrast is on in System Settings, so the bubble keeps its background.")
              : String(localized: "Lower it to let the text float over the picture. The bubble can still be moved and resized."))
    }
}

// MARK: - Shortcut keys

extension Shortcut {
    /// The shortcut as keycap legends: one per modifier, then the key.
    var keycaps: [String] {
        var keys: [String] = []
        if modifiers & UInt32(controlKey) != 0 { keys.append("⌃") }
        if modifiers & UInt32(optionKey) != 0 { keys.append("⌥") }
        if modifiers & UInt32(shiftKey) != 0 { keys.append("⇧") }
        if modifiers & UInt32(cmdKey) != 0 { keys.append("⌘") }
        keys.append(Self.keyName(keyCode) ?? "?")
        return keys
    }
}

