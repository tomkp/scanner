import Foundation
import PDFKit
import Testing
@testable import Scanner

@Suite struct PDFTests {
    private let lines = [
        RecognizedLine(text: "Quarterly statement", box: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.03)),
        RecognizedLine(text: "Account number 12345678", box: CGRect(x: 0.1, y: 0.7, width: 0.6, height: 0.02)),
    ]

    @Test func pageSizeMatchesThePaper() throws {
        // 300 dpi A4 is 2480 x 3508 pixels, i.e. 595.2 x 841.9 points.
        let pdf = try #require(PDFBuilder.make([PDFPageSource(jpeg: makeJPEG(width: 2480, height: 3508), dpi: 300)]))
        let page = try #require(PDFDocument(data: pdf)?.page(at: 0))
        let bounds = page.bounds(for: .mediaBox)
        #expect(abs(bounds.width - 595.2) < 0.5)
        #expect(abs(bounds.height - 841.92) < 0.5)
    }

    @Test func longLinesStayOnThePage() throws {
        // A line in a tall, narrow box: at its natural width it would run off the page.
        let sentence = "The quick brown fox jumps over the lazy dog, twice over, to be certain of enough letters."
        let line = RecognizedLine(text: sentence, box: CGRect(x: 0.05, y: 0.8, width: 0.5, height: 0.03))
        let pdf = try #require(PDFBuilder.make([PDFPageSource(jpeg: makeJPEG(width: 620, height: 877), dpi: 75, lines: [line])]))
        #expect(PDFDocument(data: pdf)?.page(at: 0)?.string == sentence)
    }

    @Test func textLayerIsSearchable() throws {
        let source = PDFPageSource(jpeg: makeJPEG(width: 620, height: 877), dpi: 75, lines: lines)
        let pdf = try #require(PDFBuilder.make([source]))
        let text = try #require(PDFDocument(data: pdf)?.string)
        #expect(text.contains("Quarterly statement"))
        #expect(text.contains("12345678"))
    }

    @Test func turnedPagesSwapWidthAndHeight() throws {
        let jpeg = makeJPEG(width: 600, height: 300)
        let pdf = try #require(PDFBuilder.make([
            PDFPageSource(jpeg: jpeg, dpi: 150),
            PDFPageSource(jpeg: jpeg, dpi: 150, quarterTurns: 1),
        ]))
        let document = try #require(PDFDocument(data: pdf))
        #expect(document.page(at: 0)?.bounds(for: .mediaBox).size == CGSize(width: 288, height: 144))
        #expect(document.page(at: 1)?.bounds(for: .mediaBox).size == CGSize(width: 144, height: 288))
    }

    @Test func reopeningGivesBackTheSamePages() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let jpegs = [makeJPEG(width: 600, height: 300), makeJPEG(width: 300, height: 400),
                     makeJPEG(width: 640, height: 480), makeJPEG(width: 200, height: 500)]
        let sources = jpegs.enumerated().map { index, jpeg in
            PDFPageSource(jpeg: jpeg, dpi: [150, 300, 75, 600][index], quarterTurns: index, lines: lines)
        }
        let url = folder.appendingPathComponent("scan.pdf")
        try #require(PDFBuilder.make(sources)).write(to: url)

        let reopened = try PDFImporter.pages(from: url)
        #expect(reopened.count == 4)
        for (original, copy) in zip(sources, reopened) {
            #expect(copy.jpeg == original.jpeg)   // lifted out untouched, never re-compressed
            #expect(copy.dpi == original.dpi)
            #expect(copy.quarterTurns == original.quarterTurns)
        }
    }

    @Test func documentsThatAreNotScansAreRefused() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("letter.pdf")
        try makeTextPDF(pages: ["A letter typed on a computer, not scanned."]).write(to: url)
        #expect(throws: PDFImporter.Failure.self) { try PDFImporter.pages(from: url) }

        let junk = folder.appendingPathComponent("junk.pdf")
        try Data("not a pdf".utf8).write(to: junk)
        #expect(throws: PDFImporter.Failure.self) { try PDFImporter.pages(from: junk) }
    }
}

@Suite struct SearchablePDFTests {
    private let sentence = "The quick brown fox jumps over the lazy dog, twice over, to be certain of enough letters."

    private func reader(_ text: String) -> @Sendable (CGImage) async -> [RecognizedLine] {
        { _ in [RecognizedLine(text: text, box: CGRect(x: 0.1, y: 0.8, width: 0.8, height: 0.03))] }
    }

    @Test func addsTextToAScanWithoutTouchingItsImages() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let jpegs = [makeJPEG(width: 620, height: 877), makeJPEG(width: 877, height: 620)]
        let url = folder.appendingPathComponent("scan.pdf")
        try #require(PDFBuilder.make(jpegs.map { PDFPageSource(jpeg: $0, dpi: 75) })).write(to: url)

        let data = try #require(try await SearchablePDF.searchableData(for: url, dpi: 72, recognize: reader(sentence)))
        let document = try #require(PDFDocument(data: data))
        #expect(document.pageCount == 2)
        #expect(letters(document.page(at: 0)?.string) == letters(sentence))
        #expect(letters(document.page(at: 1)?.string) == letters(sentence))
        let turned = try #require(document.page(at: 1)).bounds(for: .mediaBox).size
        #expect(abs(turned.width - 841.92) < 0.01 && abs(turned.height - 595.2) < 0.01)

        // The scans themselves are carried over byte for byte.
        let converted = folder.appendingPathComponent("converted.pdf")
        try data.write(to: converted)
        #expect(try PDFImporter.pages(from: converted).map(\.jpeg) == jpegs)
    }

    @Test func leavesAlreadySearchablePDFsAlone() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("statement.pdf")
        try makeTextPDF(pages: [sentence, sentence]).write(to: url)
        let data = try await SearchablePDF.searchableData(for: url, dpi: 72, recognize: reader(sentence))
        #expect(data == nil)
    }

    @Test func convertingTwiceAddsNothingMore() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let short = "Paid, thanks"   // too short to count as "already has text" on its own
        let url = folder.appendingPathComponent("receipt.pdf")
        try #require(PDFBuilder.make([PDFPageSource(jpeg: makeJPEG(width: 620, height: 877), dpi: 75)])).write(to: url)
        let once = try #require(try await SearchablePDF.searchableData(for: url, dpi: 72, recognize: reader(short)))
        try once.write(to: url)
        #expect(try await SearchablePDF.searchableData(for: url, dpi: 72, recognize: reader(short)) == nil)
    }

    @Test func blankPagesNeedNothing() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("blank.pdf")
        try #require(PDFBuilder.make([PDFPageSource(jpeg: makeJPEG(width: 620, height: 877), dpi: 75)])).write(to: url)
        #expect(try await SearchablePDF.searchableData(for: url, dpi: 72, recognize: { _ in [] }) == nil)
    }

    @Test func onlyPagesWithoutTextAreRead() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Page 1 is typed, page 2 says too little to count as text: only page 2 should be read.
        let url = folder.appendingPathComponent("mixed.pdf")
        try makeTextPDF(pages: [sentence, "p2"], title: "Mixed").write(to: url)

        let data = try #require(try await SearchablePDF.searchableData(for: url, dpi: 72, recognize: reader("Scanned appendix words")))
        let document = try #require(PDFDocument(data: data))
        #expect(letters(document.page(at: 0)?.string) == letters(sentence))
        #expect(document.page(at: 1)?.string?.contains("Scanned appendix words") == true)

        #expect(document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String == "Mixed")
    }

    @Test func replaceKeepsTheFilesDates() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("old.pdf")
        try Data("old".utf8).write(to: url)
        let created = Date(timeIntervalSince1970: 1_500_000_000)
        try FileManager.default.setAttributes([.creationDate: created, .modificationDate: created], ofItemAtPath: url.path)

        var discarded: URL?
        try SearchablePDF.replace(url, with: Data("new".utf8)) {
            discarded = $0
            try FileManager.default.removeItem(at: $0)
        }
        #expect(discarded == url)
        #expect(try Data(contentsOf: url) == Data("new".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.modificationDate] as? Date == created)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["old.pdf"])
    }

    @Test func replaceLeavesTheOriginalIfItCannotBeBinned() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("old.pdf")
        try Data("old".utf8).write(to: url)
        #expect(throws: CocoaError.self) {
            try SearchablePDF.replace(url, with: Data("new".utf8)) { _ in throw CocoaError(.fileWriteNoPermission) }
        }
        #expect(try Data(contentsOf: url) == Data("old".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["old.pdf"])
    }
}
