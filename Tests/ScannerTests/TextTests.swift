import Foundation
import Testing
@testable import Scanner

@Suite struct TextTests {
    private let supported = ["en-US", "fr-FR", "de-DE", "zh-Hans", "zh-Hant", "pt-BR"]

    @Test func languagesFollowTheUsersPreferences() {
        #expect(TextRecognizer.pickLanguages(preferred: ["en-GB"], supported: supported) == ["en-US"])
        #expect(TextRecognizer.pickLanguages(preferred: ["fr-FR", "en-GB"], supported: supported) == ["fr-FR", "en-US"])
        #expect(TextRecognizer.pickLanguages(preferred: ["zh-Hant-TW"], supported: supported) == ["zh-Hant"])
        #expect(TextRecognizer.pickLanguages(preferred: ["de"], supported: supported) == ["de-DE"])
        #expect(TextRecognizer.pickLanguages(preferred: ["en-GB", "en-AU"], supported: supported) == ["en-US"])
    }

    @Test func languagesFallBackToEnglish() {
        #expect(TextRecognizer.pickLanguages(preferred: ["cy-GB"], supported: supported) == ["en-US"])
        #expect(TextRecognizer.pickLanguages(preferred: [], supported: []) == ["en-US"])
    }

    @Test func sanitizeMakesSafeFileNames() {
        #expect(DocumentNamer.sanitize("  Acme: Invoice 12/2026.pdf ") == "Acme- Invoice 12-2026")
        #expect(DocumentNamer.sanitize("\"Quoted\" *name*") == "Quoted name")
        #expect(DocumentNamer.sanitize("\n\nSecond line\nThird") == "Second line")
        #expect(DocumentNamer.sanitize("a   b\tc") == "a b c")
        #expect(DocumentNamer.sanitize(" .- ") == nil)
        #expect(DocumentNamer.sanitize("") == nil)
        #expect(DocumentNamer.sanitize(String(repeating: "x", count: 200))?.count == 80)
    }

    @Test func heuristicUsesTheBiggestLinesTopToBottom() {
        let lines = [
            RecognizedLine(text: "Dear customer, your renewal is due", box: CGRect(x: 0.1, y: 0.5, width: 0.6, height: 0.02)),
            RecognizedLine(text: "Renewal Notice", box: CGRect(x: 0.1, y: 0.7, width: 0.4, height: 0.04)),
            RecognizedLine(text: "Acme Insurance", box: CGRect(x: 0.1, y: 0.9, width: 0.5, height: 0.06)),
            RecognizedLine(text: "12", box: CGRect(x: 0.9, y: 0.95, width: 0.05, height: 0.2)),
        ]
        #expect(DocumentNamer.heuristic(lines) == "Acme Insurance Renewal Notice")
        #expect(DocumentNamer.heuristic([]) == nil)
    }
}
