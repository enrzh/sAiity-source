import Foundation
import Testing

@testable import Syllivra

// All dictionary-mutating tests belong here: serialization is suite-local,
// and a locked setter cannot isolate another test's entire arrange/assert flow.
@Suite(.serialized) struct CaptionVocabularyTests {
    @Test("readers use one correction generation while settings replaces the cache")
    func concurrentCacheReplacement() {
        let old = CaptionVocabulary.corrections
        defer { CaptionVocabulary.corrections = old }
        let short: [CaptionVocabulary.Correction] = [.init(heard: "raceAlpha", replacement: "short")]
        let long: [CaptionVocabulary.Correction] = [
            .init(heard: "raceAlpha", replacement: "longA"),
            .init(heard: "raceBeta", replacement: "longB"),
            .init(heard: "raceGamma", replacement: "longC")
        ]
        CaptionVocabulary.corrections = short
        let lock = NSLock()
        var unexpected: [String] = []
        DispatchQueue.concurrentPerform(iterations: 400) { index in
            if index % 3 == 0 { CaptionVocabulary.corrections = index % 2 == 0 ? short : long }
            let output = CaptionVocabulary.preservingSpelling(in: "raceAlpha raceBeta raceGamma")
            if !["short raceBeta raceGamma", "longA longB longC"].contains(output) {
                lock.withLock { unexpected.append(output) }
            }
        }
        #expect(unexpected.isEmpty)
        let saved = UserDefaults.standard.data(forKey: "dictationCorrections")!
        #expect((try? JSONDecoder().decode([CaptionVocabulary.Correction].self, from: saved))
                == CaptionVocabulary.corrections)
    }

    @MainActor
    @Test("cross-chunk dictionary corrections are applied once and survive timed subtitle export")
    func correctedSentenceExport() throws {
        let old = CaptionVocabulary.corrections
        defer { CaptionVocabulary.corrections = old }
        CaptionVocabulary.corrections = [
            .init(heard: "Ube Eats", replacement: "Uber Eats"),
            .init(heard: "Uber Eats", replacement: "Another company")
        ]
        let app = AppDelegate()
        app.openSentenceForTests(["Please call Ube", "Eats today."], words: [
            .init(start: 0, end: 0.5, text: "Please call Ube "),
            .init(start: 0.5, end: 1, text: "Eats today.")
        ])
        #expect(SentenceAssembler.joinClauses(app.pendingSentenceForTests) == "Please call Uber Eats today.")
        app.closeSentenceForTests()
        let saved = try #require(app.sessionLinesForTests.first)
        #expect(saved.text == "Please call Uber Eats today.")
        #expect(saved.words == nil)
        #expect(Export.srt([saved]).contains("Uber Eats"))
        #expect(!Export.srt([saved]).contains("Another company"))
    }

    @Test("approved corrections match whole phrases once and preserve punctuation and scripts")
    func explicitCorrections() {
        let old = CaptionVocabulary.corrections
        defer { CaptionVocabulary.corrections = old }
        CaptionVocabulary.corrections = [
            .init(heard: "Ube", replacement: "Other"),
            .init(heard: "Ube Eats", replacement: "Uber Eats"),
            .init(heard: "Uber Eats", replacement: "Something else"),
            .init(heard: "错字", replacement: "正确")
        ]
        #expect(CaptionVocabulary.applyingCorrections(in: "Call UBE EATS, not Über or UbeEats.")
                == "Call Uber Eats, not Über or UbeEats.")
        #expect(CaptionVocabulary.applyingCorrections(in: "你好，错字。call Ube Eats!")
                == "你好，正确。call Uber Eats!")
        #expect(CaptionVocabulary.applyingCorrections(in: "Unrelated wording stays here.")
                == "Unrelated wording stays here.")
    }

    @Test("corrections reject invalid entries, escape regex text and stay bounded")
    func correctionStorageAndBoundaries() {
        let old = CaptionVocabulary.corrections
        let oldTerms = CaptionVocabulary.terms
        defer { CaptionVocabulary.corrections = old; CaptionVocabulary.terms = oldTerms }
        CaptionVocabulary.terms = ["C++", ".NET"]
        #expect(CaptionVocabulary.terms == ["C++", ".NET"])
        CaptionVocabulary.corrections = [
            .init(heard: " C++ ", replacement: "C#"),
            .init(heard: "C++", replacement: "Duplicate"),
            .init(heard: "", replacement: "Empty"),
            .init(heard: "same", replacement: "same"),
            .init(heard: "bad\nphrase", replacement: "Bad"),
            .init(heard: String(repeating: "x", count: 65), replacement: "Too long")
        ]
        #expect(CaptionVocabulary.corrections == [.init(heard: "C++", replacement: "C#")])
        #expect(CaptionVocabulary.applyingCorrections(in: "Use C++ (C++) and C+++; XC++ remains.")
                == "Use C# (C#) and C#+; XC++ remains.")
        CaptionVocabulary.corrections = (0..<80).map { .init(heard: "Term \($0)", replacement: "Name \($0)") }
        #expect(CaptionVocabulary.corrections.count == 50)
    }

    @Test("vocabulary is bounded, normalized, and locally persisted")
    func vocabularyStorage() {
        let oldTerms = CaptionVocabulary.terms
        let old = UserDefaults.standard.object(forKey: "dictationVocabulary")
        defer {
            CaptionVocabulary.terms = oldTerms
            if let old { UserDefaults.standard.set(old, forKey: "dictationVocabulary") }
            else { UserDefaults.standard.removeObject(forKey: "dictationVocabulary") }
        }

        CaptionVocabulary.serialized = " SwiftUI, swiftui; Syllivra\n"
        #expect(CaptionVocabulary.terms == ["SwiftUI", "Syllivra"])
        #expect(CaptionVocabulary.serialized == "SwiftUI, Syllivra")
        // Existing users' lists live under the original key name.
        #expect(UserDefaults.standard.array(forKey: "dictationVocabulary") as? [String] == ["SwiftUI", "Syllivra"])
    }

    @Test("caption vocabulary preserves exact spelling without inventing terms")
    func captionSpelling() {
        let oldTerms = CaptionVocabulary.terms
        let old = UserDefaults.standard.object(forKey: "dictationVocabulary")
        defer {
            CaptionVocabulary.terms = oldTerms
            if let old { UserDefaults.standard.set(old, forKey: "dictationVocabulary") }
            else { UserDefaults.standard.removeObject(forKey: "dictationVocabulary") }
        }

        CaptionVocabulary.serialized = "SwiftUI, Syllivra"
        #expect(CaptionVocabulary.key == "dictationVocabulary")
        #expect(CaptionVocabulary.correctionsKey == "dictationCorrections")
        #expect(UserDefaults.standard.array(forKey: "dictationVocabulary") as? [String] == ["SwiftUI", "Syllivra"])
        #expect(CaptionVocabulary.preservingSpelling(in: "I use swiftui with syllivra")
            == "I use SwiftUI with Syllivra")
        #expect(CaptionVocabulary.preservingSpelling(in: "unrelated words")
            == "unrelated words")
    }
}
