import AppKit
import SwiftUI

/// Live captions for what the Mac plays: start them, get the speech model,
/// choose a translation, and set how the caption bubble looks.
struct CaptionsView: View {
    @Bindable var state: AppState
    /// Settings stored as they are, bound straight to `Preferences`.
    private var stored: Bindable<Preferences> { Bindable(state.preferences) }
    var onDetailVisibilityChanged: (Bool) -> Void = { _ in }
    @State private var permissions = PermissionMonitor()
    @State private var showsAdvanced: Bool

    init(state: AppState, showsAdvanced: Bool = false) {
        self.state = state
        _showsAdvanced = State(initialValue: showsAdvanced)
    }

    /// Top to bottom: what a new user needs (start, see, translate), then
    /// everything else behind one Show Advanced control. Nothing above that
    /// control has to be touched for captions to work.
    var body: some View {
        Form {
            essentials
            bubble
            translation
            advancedHeader
            if showsAdvanced {
                bubbleBehaviour
            }
        }
        .formStyle(.grouped)
        .task { await permissions.watch() }
        .task { await state.refreshModelsAsync() }
        .sheet(isPresented: $state.showTranslationPicker) {
            TranslationTargetPicker(state: state,
                                    target: $state.translateTo,
                                    title: "Translate captions to")
        }
    }

    // MARK: Essentials

    private var statusText: String {
        if CaptionSession.shared.isStopping { return String(localized: "Stopping…") }
        return state.isCaptioning
            ? String(localized: "Captions are running.")
            : String(localized: "Shows what your Mac is playing as text, on this Mac only.")
    }

    @ViewBuilder
    private var essentials: some View {
        Section {
            LabeledContent {
                Button {
                    CaptionSession.shared.toggle()
                } label: {
                    Text(state.isCaptioning ? String(localized: "Stop Captions") : String(localized: "Start Captions"))
                        .frame(minWidth: 110)
                }
                .buttonStyle(.borderedProminent)
                .disabled(CaptionSession.shared.isStopping)
            } label: {
                Text("Captions")
                Text(verbatim: statusText)
            }
            if CaptionSession.shared.translationBacklogged {
                Text("Translation is falling behind; some lines stay untranslated.")
                    .foregroundStyle(.orange)
            }
            ForEach(permissions.missingForCaptions()) { permission in
                PermissionRow(permission: permission, status: permissions.status(permission))
            }
            RequiredModelRow(state: state, asset: SpeechModel.asset())
            Toggle(isOn: stored.speakerSeparation) {
                Text("Identify speakers")
                Text("Labels voices in captions and transcripts. Applies to the next session.")
            }
            if state.preferences.speakerSeparation {
                RequiredModelRow(state: state, asset: CaptionSpeakerTracker.asset)
            }
        }
    }

    // MARK: Translation

    private var showsTranslation: Binding<Bool> {
        Binding(get: { state.style.showTranslation },
                set: { visible in
                    var updated = state.style
                    updated.showTranslation = visible
                    state.style = updated
                })
    }

    @ViewBuilder
    private var translation: some View {
        Section {
            TranslationTargetRow(title: "Translate to",
                                 target: $state.translateTo,
                                 recent: state.recentTargetsForMenu) {
                state.showTranslationPicker = true
            }
            if state.translateTo != nil {
                RequiredModelRow(state: state, asset: TranslationModel.asset)
                Toggle("Show translation on screen", isOn: showsTranslation)
            }
        } header: {
            Text("Translation")
        }
    }

    // MARK: Bubble

    private var showsBubble: Binding<Bool> {
        Binding(get: { !state.style.hidden },
                set: { visible in
                    var updated = state.style
                    updated.hidden = !visible
                    state.style = updated
                })
    }

    @ViewBuilder
    private var bubble: some View {
        Section {
            BubblePreview(model: BubblePreviewModel(
                style: state.style,
                translating: state.translateTo != nil,
                reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
                increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast))
                .listRowInsets(EdgeInsets())
            Toggle(isOn: showsBubble) {
                Text("Show captions on screen")
                Text("Off keeps recognition and transcripts running with nothing on screen.")
            }
            if showsBubble.wrappedValue {
                BubbleStylePicker(style: $state.style)
                BubbleTextSizeSlider(style: $state.style)
                BubbleBackgroundSlider(
                    style: $state.style,
                    systemKeepsBackground: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
                        || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
            }
        } header: {
            Text("Caption bubble")
        }
    }

    // MARK: Advanced

    /// A section header with a text button, like Finder's "Show More": it
    /// reads as a control, not as one more row to fill in.
    private var advancedHeader: some View {
        Section {
        } header: {
            HStack {
                Text("Advanced")
                Spacer()
                Button(showsAdvanced ? String(localized: "Hide Advanced") : String(localized: "Show Advanced")) {
                    showsAdvanced.toggle()
                }
                .buttonStyle(.link)
                .font(.callout)
                .accessibilityHint(Text("Bubble behavior"))
            }
        }
    }

    /// The only advanced group left, so it needs no header of its own: the
    /// Advanced header above names it.
    @ViewBuilder
    private var bubbleBehaviour: some View {
        Section {
            Toggle(isOn: stored.captionClickThrough) {
                Text("Let clicks pass through the bubble")
                Text("Only the top strip can be dragged; the rest clicks through to what is underneath.")
            }
            Toggle(isOn: stored.announceCaptions) {
                Text("Announce captions to VoiceOver")
                Text("Each finished sentence is read out, and reaches braille displays.")
            }
            BubbleSurfaceControls(style: $state.style, includePositioning: true)
            LabeledContent("Bubble") {
                HStack {
                    Button("Show Preview") {
                        NotificationCenter.default.post(name: .syllivraCaptionPreview, object: nil)
                    }
                    Button("Reset Position") {
                        CaptionSession.shared.resetBubblePosition()
                    }
                    Button("Reset Appearance") { state.style = CaptionStyle() }
                }
            }
        }
    }
}
