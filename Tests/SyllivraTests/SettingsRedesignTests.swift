import AppKit
import Testing

@testable import Syllivra

/// The settings pages' pure parts: the inline bubble preview, the model row
/// subtitles and the transcript row language.
@MainActor
struct BubblePreviewModelTests {
    @Test("the preview follows the style, the text size and translation, with two speakers")
    func followsSettings() {
        var style = CaptionStyle()
        let plain = BubblePreviewModel(style: style, translating: false)
        #expect(plain.rows.allSatisfy { $0.translation == nil })
        let translated = BubblePreviewModel(style: style, translating: true)
        #expect(translated.rows.allSatisfy { $0.translation != nil })
        #expect(translated.rows.map(\.lead) == [SpeakerID(number: 1), SpeakerID(number: 2)].map { .speaker($0!) })
        style.showTranslation = false
        #expect(BubblePreviewModel(style: style, translating: true).rows.allSatisfy { $0.translation == nil })

        let big = BubblePreviewModel(style: CaptionStyle().withTextSize(44), translating: true)
        #expect(big.ink.textSize == 44)
        #expect(big.capsuleWidth > translated.capsuleWidth, "bigger text gets a wider readable line")
        #expect(big.ink.translationSize < big.ink.textSize)
    }

    @Test("the preview draws the live bubble's views; accessibility settings force the full capsule")
    func rendersTheBubble() throws {
        var style = CaptionStyle()
        style.backgroundOpacity = 0.2
        style.blurBehind = true
        let model = BubblePreviewModel(style: style, translating: true)
        let image = try #require(model.render())
        #expect(image.size.width == model.capsuleWidth + Tokens.Bubble.windowInset * 2)
        let contrast = BubblePreviewModel(style: style, translating: false, increaseContrast: true)
        #expect(contrast.ink.backdrop.isFull && !contrast.ink.backdrop.blur)
        var hidden = CaptionStyle()
        hidden.hidden = true
        #expect(BubblePreviewModel(style: hidden, translating: false).dimmed)
    }

    @Test("VoiceOver reads the appearance, the size and whether translation shows")
    func accessibilityLabel() {
        let style = CaptionStyle().withTextSize(36)
        let dark = String(localized: "Dark")
        #expect(BubblePreviewModel(style: style, translating: false).accessibilityLabel
                == String(localized: "Caption preview: \(dark), \(36) pt"))
        #expect(BubblePreviewModel(style: style, translating: true).accessibilityLabel
                == String(localized: "Caption preview: \(dark), \(36) pt, with translation"))
    }
}

@MainActor
struct ModelRowSubtitleTests {
    @Test("every model row says its state, then its size; never a bare dash")
    func subtitles() {
        let asset = SpeechModel.asset()
        let installed = AssetStatus(asset: asset, isInstalled: true, isPartial: false, bytesOnDisk: 634_000_000)
        let inUse = ModelsView.subtitle(installed, inUse: true, damaged: false)
        #expect(inUse.hasPrefix(String(localized: "In use")))
        #expect(inUse.contains(ModelRegistry.format(634_000_000)))
        #expect(ModelsView.subtitle(installed, inUse: false, damaged: false).hasPrefix(String(localized: "Downloaded")))
        #expect(ModelsView.subtitle(installed, inUse: true, damaged: true).hasPrefix(String(localized: "Needs downloading again")))

        let missing = AssetStatus(asset: asset, isInstalled: false, isPartial: false, bytesOnDisk: 0)
        #expect(ModelsView.subtitle(missing, inUse: false, damaged: false).hasPrefix(String(localized: "Not downloaded")))
        let partial = AssetStatus(asset: asset, isInstalled: false, isPartial: true, bytesOnDisk: 50_000_000)
        #expect(ModelsView.subtitle(partial, inUse: false, damaged: false).hasPrefix(String(localized: "Download interrupted")))

        for status in [installed, missing, partial] {
            for flags in [(false, false), (true, false), (false, true)] {
                let text = ModelsView.subtitle(status, inUse: flags.0, damaged: flags.1)
                #expect(!text.isEmpty)
                #expect(!text.contains("—"))
            }
        }
    }

    @Test("transcript rows name the language instead of showing its code")
    func languageName() {
        #expect(TranscriptsView.languageName("en-US") != "en-US")
        #expect(TranscriptsView.languageName("zz-not-a-language-zz").isEmpty == false)
    }
}

@MainActor
struct SetupDownloadRowTests {
    @Test("setup's download row: percent, bytes of total, and the total before bytes arrive")
    func downloadRow() {
        let total: Int64 = 664_100_000
        let row = SetupDownloadRow(progress: DownloadProgress(fraction: 0.4, note: "", completed: 265_640_000,
                                                              total: total),
                                   advertisedBytes: total)
        #expect(row.fraction == 0.4)
        #expect(row.percent == 0.4.formatted(.percent.precision(.fractionLength(0))))
        #expect(row.detail == String(localized: "\(ModelRegistry.format(265_640_000)) of \(ModelRegistry.format(total))"))

        let starting = SetupDownloadRow(progress: nil, advertisedBytes: total)
        #expect(starting.fraction == nil)
        #expect(starting.percent == nil)
        #expect(starting.detail == ModelRegistry.format(total))

        let overshoot = SetupDownloadRow(progress: DownloadProgress(fraction: 1.2, note: ""), advertisedBytes: nil)
        #expect(overshoot.fraction == 1)
    }
}
