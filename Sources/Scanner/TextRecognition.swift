// On-device text recognition (Vision) and document naming (Apple Intelligence,
// falling back to simple heuristics). Nothing leaves the Mac.

import Foundation
import FoundationModels
import Vision

struct RecognizedLine: Sendable {
    let text: String
    /// Normalised (0–1) bounding box, origin bottom-left — same orientation as PDF space.
    let box: CGRect
}

enum TextRecognizer {
    /// `orientation` says which way up to read the page; boxes are relative to the page that way up.
    static func recognize(jpeg: Data, orientation: CGImagePropertyOrientation = .up) async -> [RecognizedLine] {
        await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            // Fixed language: automatic detection adds ~55 s of model loading on every launch.
            request.recognitionLanguages = ["en-GB"]
            do {
                try VNImageRequestHandler(data: jpeg, orientation: orientation).perform([request])
            } catch {
                return []
            }
            return (request.results ?? []).compactMap { observation in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                return RecognizedLine(text: candidate.string, box: observation.boundingBox)
            }
        }.value
    }
}

enum DocumentNamer {
    /// Suggests a file name from the text of a document's first page.
    static func suggest(from lines: [RecognizedLine]) async -> String? {
        let text = lines.map(\.text).joined(separator: "\n")
        guard text.filter(\.isLetter).count >= 20 else { return nil }
        if let name = await askModel(String(text.prefix(2500))) { return name }
        return heuristic(lines)
    }

    private static func askModel(_ text: String) async -> String? {
        guard case .available = SystemLanguageModel.default.availability else { return nil }
        let session = LanguageModelSession(instructions: """
            You name scanned documents. Given the text of a document's first page, reply with \
            only a short file name: who it is from, what kind of document it is, and the month \
            and year if one is shown. Use at most 7 words. No file extension, quotes or \
            explanation. Example: Acme Insurance Renewal Notice March 2026
            """)
        do {
            let response = try await session.respond(to: text)
            return sanitize(response.content)
        } catch {
            return nil
        }
    }

    /// Fallback: the two largest lines of text, plus the first date found.
    static func heuristic(_ lines: [RecognizedLine]) -> String? {
        let titles = lines
            .filter { $0.text.filter(\.isLetter).count >= 3 }
            .sorted { $0.box.height > $1.box.height }
            .prefix(2)
            .sorted { $0.box.maxY > $1.box.maxY }   // top to bottom
            .map(\.text)
        guard !titles.isEmpty else { return nil }
        var name = titles.joined(separator: " ")
        if let date = firstDate(in: lines.map(\.text).joined(separator: "\n")) {
            let formatter = DateFormatter()
            formatter.dateFormat = "MMMM yyyy"
            name += " " + formatter.string(from: date)
        }
        return sanitize(name)
    }

    private static func firstDate(in text: String) -> Date? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)
        return detector?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))?.date
    }

    /// Makes a string safe and tidy as a file name.
    static func sanitize(_ raw: String) -> String? {
        var name = raw.components(separatedBy: .newlines).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        name = name.replacingOccurrences(of: "[/:\\\\]", with: "-", options: .regularExpression)
        name = name.replacingOccurrences(of: "[\"“”‘’`*]", with: "", options: .regularExpression)
        name = name.replacingOccurrences(of: "\\.pdf$", with: "", options: [.regularExpression, .caseInsensitive])
        name = name.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: " .-"))
        if name.count > 80 { name = String(name.prefix(80)).trimmingCharacters(in: .whitespaces) }
        return name.isEmpty ? nil : name
    }
}
