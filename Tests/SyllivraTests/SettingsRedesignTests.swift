import AppKit
import Testing

@testable import Syllivra

/// The settings pages' pure parts: the inline bubble preview, the model row
/// subtitles and the transcript row language.
@MainActor
struct BubblePreviewModelTests {
    @Test("the preview follows the style, the text size and translation")
    func followsSettings() {
        var style = CaptionStyle()
        let plain = BubblePreviewModel(style: style, translating: false)
        #expect(plain.lines.allSatisfy { $0.translation == nil })
        let translated = BubblePreviewModel(style: style, translating: true)
        #expect(translated.lines.allSatisfy { $0.translation != nil })
        style.showTranslation = false
        #expect(BubblePreviewModel(style: style, translating: true).lines.allSatisfy { $0.translation == nil })

        let big = BubblePreviewModel(style: CaptionStyle().withTextSize(44), translating: true)
        #expect(big.originalSize == 44 * BubblePreviewModel.scale)
        #expect(big.originalSize > translated.originalSize)
        #expect(big.width > translated.width, "bigger text gets a wider readable line")
        #expect(big.translationSize < big.originalSize)
    }

    @Test("each look draws its own surface; accessibility settings force solid")
    func looks() {
        for preset in BubbleStylePreset.allCases {
            let model = BubblePreviewModel(style: preset.applying(to: CaptionStyle()), translating: true)
            #expect(model.style.preset == preset)
            #expect(model.showsShadow == (preset != .solid))
        }
        let contrast = BubblePreviewModel(style: BubbleStylePreset.liquidGlass.applying(to: CaptionStyle()),
                                          translating: false, increaseContrast: true)
        #expect(contrast.style.preset == .solid)
        var hidden = CaptionStyle()
        hidden.hidden = true
        #expect(BubblePreviewModel(style: hidden, translating: false).dimmed)
    }

    @Test("VoiceOver reads the look, the size and whether translation shows")
    func accessibilityLabel() {
        let style = BubbleStylePreset.solid.applying(to: CaptionStyle()).withTextSize(36)
        #expect(BubblePreviewModel(style: style, translating: false).accessibilityLabel
                == String(localized: "Caption preview: \(BubbleStylePreset.solid.title), \(36) pt"))
        #expect(BubblePreviewModel(style: style, translating: true).accessibilityLabel
                == String(localized: "Caption preview: \(BubbleStylePreset.solid.title), \(36) pt, with translation"))
    }
}

@MainActor
struct ModelRowSubtitleTests {
    @Test("every model row says its state, then its size; never a bare dash")
    func subtitles() {
        let asset = SpeechModel.asset()
        let installed = AssetStatus(asset: asset, isInstalled: true, isPartial: false, bytesOnDisk: 634_000_000)
        let inUse = ModelsPane.subtitle(installed, inUse: true, damaged: false)
        #expect(inUse.hasPrefix(String(localized: "In use")))
        #expect(inUse.contains(ModelRegistry.format(634_000_000)))
        #expect(ModelsPane.subtitle(installed, inUse: false, damaged: false).hasPrefix(String(localized: "Downloaded")))
        #expect(ModelsPane.subtitle(installed, inUse: true, damaged: true).hasPrefix(String(localized: "Needs downloading again")))

        let missing = AssetStatus(asset: asset, isInstalled: false, isPartial: false, bytesOnDisk: 0)
        #expect(ModelsPane.subtitle(missing, inUse: false, damaged: false).hasPrefix(String(localized: "Not downloaded")))
        let partial = AssetStatus(asset: asset, isInstalled: false, isPartial: true, bytesOnDisk: 50_000_000)
        #expect(ModelsPane.subtitle(partial, inUse: false, damaged: false).hasPrefix(String(localized: "Download interrupted")))

        for status in [installed, missing, partial] {
            for flags in [(false, false), (true, false), (false, true)] {
                let text = ModelsPane.subtitle(status, inUse: flags.0, damaged: flags.1)
                #expect(!text.isEmpty)
                #expect(!text.contains("—"))
            }
        }
    }

    @Test("transcript rows name the language instead of showing its code")
    func languageName() {
        #expect(TranscriptsPane.languageName("en-US") != "en-US")
        #expect(TranscriptsPane.languageName("zz-not-a-language-zz").isEmpty == false)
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
