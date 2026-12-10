import AppKit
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

/// One permission as a form row: name and purpose on the left, its state or
/// the one action that changes it on the right.
struct PermissionRow: View {
    let permission: AppPermission
    let status: AppPermission.Status

    var body: some View {
        LabeledContent {
            switch status {
            case .granted:
                Text("Allowed")
                    .foregroundStyle(.secondary)
            case .notAsked:
                Button("Allow…") { permission.request() }
            case .off:
                Button("Open System Settings") { permission.request() }
            }
        } label: {
            Text(verbatim: permission.title)
            Text(verbatim: permission.purpose)
        }
    }
}

// MARK: - Translation target

/// "Translate to" as one menu: Off, the languages used recently, and the full
/// searchable list. The old row was a button, a second Off button and a
/// separate on/off checkbox for the same decision.
struct TranslationTargetRow: View {
    let title: LocalizedStringKey
    @Binding var target: String?
    let recent: [String]
    let showAll: () -> Void

    private static let more = "__more__"

    private var selection: Binding<String> {
        Binding(
            get: { target ?? "" },
            set: { value in
                if value == Self.more {
                    showAll()
                } else {
                    target = value.isEmpty ? nil : value
                }
            })
    }

    private var choices: [String] {
        var codes = recent
        if let target, !codes.contains(target) { codes.insert(target, at: 0) }
        return codes
    }

    var body: some View {
        Picker(title, selection: selection) {
            Text("Off").tag("")
            Divider()
            ForEach(choices, id: \.self) { code in
                Text(verbatim: AppLanguage(code: code).displayName).tag(code)
            }
            Divider()
            Text("Other Language…").tag(Self.more)
        }
    }
}

/// A model the current choice depends on but that is not on this Mac yet, as
/// a row with its download control. Empty when everything is in place.
struct RequiredModelRow: View {
    @Bindable var state: AppState
    let asset: ModelAsset

    var body: some View {
        let status = state.assets.first(where: { $0.id == asset.id }) ?? ModelRegistry.status(of: asset)
        if state.needsModelRepair(status) {
            LabeledContent {
                AssetControl(state: state, status: status)
            } label: {
                Text(verbatim: asset.title)
                if !status.isInstalled, let bytes = asset.advertisedBytes {
                    Text("Needs a download of \(ModelRegistry.format(bytes)).")
                }
            }
        }
    }
}

// MARK: - Bubble appearance

/// The bubble's look as one menu. Every stored style resolves to one of the
/// looks (`CaptionStyle.preset`), so the picker always names what is drawn.
struct BubbleStylePicker: View {
    @Binding var style: CaptionStyle

    private var selection: Binding<BubbleStylePreset> {
        Binding(
            get: { style.preset },
            set: { preset in style = preset.applying(to: style) })
    }

    var body: some View {
        Picker(selection: selection) {
            ForEach(BubbleStylePreset.allCases, id: \.self) { preset in
                Text(verbatim: preset.title).tag(preset)
            }
        } label: {
            Text("Style")
            Text(verbatim: style.preset.summary)
        }
    }
}

/// Text size for both lines of a bubble, which always change together.
struct BubbleTextSizeSlider: View {
    @Binding var style: CaptionStyle

    static let range: ClosedRange<Double> = 16...54

    private var size: Binding<Double> {
        Binding(
            get: { style.original.fontSize },
            set: { value in style = style.withTextSize(value) })
    }

    var body: some View {
        LabeledContent("Text size") {
            HStack(spacing: Tokens.Space.xs) {
                Image(systemName: "textformat.size.smaller")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Slider(value: size, in: Self.range)
                    .frame(maxWidth: 200)
                    .accessibilityValue(Text("\(Int(style.original.fontSize.rounded())) pt"))
                Image(systemName: "textformat.size.larger")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("\(Int(style.original.fontSize.rounded())) pt")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .trailing)
            }
        }
    }
}

/// How much of the bubble's background is drawn, for every look: 100 % is
/// the look as designed, 0 % leaves only the text floating over the picture.
/// Applied while dragging, to the preview above and to the live bubble.
struct BubbleBackgroundSlider: View {
    @Binding var style: CaptionStyle
    /// Reduce Transparency or Increase Contrast is on: the system keeps an
    /// opaque backing, so the slider is disabled and says why.
    var systemKeepsBackground = false

    private var opacity: Binding<Double> {
        Binding(
            get: { systemKeepsBackground ? 1 : style.backgroundOpacity },
            set: { value in
                var updated = style
                updated.backgroundOpacity = CaptionStyle.clampedBackgroundOpacity(value)
                style = updated
            })
    }

    private var percent: Int { Int((opacity.wrappedValue * 100).rounded()) }

    var body: some View {
        LabeledContent {
            HStack(spacing: Tokens.Space.xs) {
                Image(systemName: "square.dashed")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Slider(value: opacity, in: 0...1)
                    .frame(maxWidth: 200)
                    .accessibilityLabel(Text("Background"))
                    .accessibilityValue(Text("\(percent) percent"))
                Image(systemName: "square.fill")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("\(percent)%")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        } label: {
            Text("Background")
            if systemKeepsBackground {
                Text("Reduce Transparency or Increase Contrast is on in System Settings, so the bubble keeps its background.")
            } else {
                Text("Lower it to let the text float over the picture. The bubble can still be moved and resized.")
            }
        }
        .disabled(systemKeepsBackground)
    }
}

// MARK: - Confirmation

/// Deleting a model is a multi-hundred-megabyte download to undo, so the
/// settings pages ask first. AssetControl itself stays immediate for the
/// places that already confirm.
enum ModelDeletion {
    @MainActor
    static func confirm(_ asset: ModelAsset, size: Int64) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete \(asset.title)?")
        alert.informativeText = size > 0
            ? String(localized: "This frees \(ModelRegistry.format(size)). You can download it again later.")
            : String(localized: "You can download it again later.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// A real `NSSearchField`: the magnifier, the clear button, Escape clears,
/// and VoiceOver announces a search field rather than a text field.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        field.setAccessibilityLabel(prompt)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != text { field.stringValue = text }
        field.placeholderString = prompt
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSSearchField else { return }
            text.wrappedValue = field.stringValue
        }
    }
}
