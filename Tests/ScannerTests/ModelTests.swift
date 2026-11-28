import Foundation
import PDFKit
import Testing
@testable import Scanner

/// These share `ScanModel.scansFolder`, so they run one at a time.
@Suite(.serialized) @MainActor struct ModelTests {
    private func makeModel() -> (ScanModel, URL) {
        let folder = temporaryFolder()
        ScanModel.scansFolder = folder.appendingPathComponent("Scans")
        // Text recognition is stubbed: Vision takes minutes to load on a CI machine.
        let model = ScanModel(defaults: UserDefaults(suiteName: "ScannerTests-\(UUID().uuidString)")!,
                              readText: { _, _ in [RecognizedLine(text: "Stub", box: CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.03))] })
        return (model, folder)
    }

    private func page(_ width: Int = 620, _ height: Int = 877) -> ScannedPage {
        ScannedPage(jpeg: makeJPEG(width: width, height: height), dpi: 75)!
    }

    @Test func pagesAreSavedToOnePDF() async throws {
        let (model, folder) = makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }

        model.addPage(page())
        model.addPage(page())
        await model.finishWork()

        let url = try #require(model.documentURL)
        #expect(url.deletingLastPathComponent().path == ScanModel.scansFolder.path)
        #expect(url.lastPathComponent.hasPrefix("Scan "))
        #expect(PDFDocument(url: url)?.pageCount == 2)
        #expect(!model.hasUnsavedPages)
        #expect(!model.isReadingText)
        #expect(PDFDocument(url: url)?.string?.contains("Stub") == true)   // the text layer was saved too
        #expect(try FileManager.default.contentsOfDirectory(atPath: ScanModel.scansFolder.path).count == 1)
    }

    @Test func editsAreSaved() async throws {
        let (model, folder) = makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }

        let wide = page(600, 300), tall = page(300, 600), third = page()
        [wide, tall, third].forEach(model.addPage)
        model.movePages(from: IndexSet(integer: 0), to: 3)   // wide goes last
        model.rotate(tall.id, clockwise: true)
        model.delete(third.id)
        await model.finishWork()

        let saved = try PDFImporter.pages(from: try #require(model.documentURL))
        #expect(saved.map(\.jpeg) == [tall.jpeg, wide.jpeg])
        #expect(saved.map(\.quarterTurns) == [1, 0])
    }

    @Test func renamingMovesTheFile() async throws {
        let (model, folder) = makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }

        model.addPage(page())
        await model.finishWork()
        let original = try #require(model.documentURL)

        model.nameDraft = "Gas bill: March/2026"
        model.commitName()
        while model.documentURL == original { await Task.yield() }

        let renamed = try #require(model.documentURL)
        #expect(renamed.lastPathComponent == "Gas bill- March-2026.pdf")
        #expect(FileManager.default.fileExists(atPath: renamed.path))
        #expect(!FileManager.default.fileExists(atPath: original.path))

        // Later pages keep going to the renamed file.
        model.addPage(page())
        await model.finishWork()
        #expect(model.documentURL == renamed)
        #expect(PDFDocument(url: renamed)?.pageCount == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: ScanModel.scansFolder.path).count == 1)
    }

    @Test func aNameChosenBeforeScanningIsUsed() async throws {
        let (model, folder) = makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }

        model.nameDraft = "Passport"
        model.commitName()
        model.addPage(page())
        await model.finishWork()
        #expect(model.documentURL?.lastPathComponent == "Passport.pdf")

        // A second document of the same name doesn't overwrite the first.
        model.newDocument()
        model.nameDraft = "Passport"
        model.commitName()
        model.addPage(page())
        await model.finishWork()
        #expect(model.documentURL?.lastPathComponent == "Passport 2.pdf")
    }

    @Test func saveAsMovesTheDocument() async throws {
        let (model, folder) = makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }

        model.addPage(page())
        await model.finishWork()
        let original = try #require(model.documentURL)
        let target = folder.appendingPathComponent("Elsewhere.pdf")

        await model.save(as: target)
        #expect(model.documentURL == target)
        #expect(PDFDocument(url: target)?.pageCount == 1)
        #expect(!FileManager.default.fileExists(atPath: original.path))
    }

    @Test func aFailedSaveIsReported() async throws {
        let (model, folder) = makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }
        // A file where the Scans folder should be, so nothing can be written into it.
        try Data().write(to: ScanModel.scansFolder)

        model.addPage(page())
        await model.settle()
        #expect(model.hasUnsavedPages)
        guard case .failed = model.status else {
            Issue.record("expected a failure, got \(model.status)")
            return
        }
        model.requestNewDocument()
        #expect(model.confirmingNewDocument)
    }

    @Test func scanNewDocumentStartsAFreshDocument() async throws {
        let (model, folder) = makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }
        model.addPage(page())
        await model.settle()
        let first = try #require(model.documentURL)

        model.requestNewDocument(thenScan: true)
        #expect(model.pages.isEmpty)
        #expect(model.documentURL == nil)
        #expect(!model.isScanning)   // no scanner here, so nothing starts
        #expect(FileManager.default.fileExists(atPath: first.path))
    }

    @Test func anEarlierScanCanBeOpenedAndAddedTo() async throws {
        let (model, folder) = makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = makeJPEG(width: 600, height: 300), second = makeJPEG(width: 300, height: 600)
        let url = folder.appendingPathComponent("Earlier scan.pdf")
        try #require(PDFBuilder.make([PDFPageSource(jpeg: first, dpi: 150),
                                      PDFPageSource(jpeg: second, dpi: 150, quarterTurns: 3)])).write(to: url)

        await model.open(url)
        #expect(model.pages.count == 2)
        #expect(model.documentURL == url)
        #expect(model.nameDraft == "Earlier scan")

        let added = page()
        model.addPage(added)
        await model.finishWork()

        #expect(model.documentURL == url)   // still the same file, not renamed
        let saved = try PDFImporter.pages(from: url)
        #expect(saved.map(\.jpeg) == [first, second, added.jpeg])
        #expect(saved.map(\.quarterTurns) == [0, 3, 0])
    }

    @Test func openingSomethingElseLeavesTheCurrentDocumentAlone() async throws {
        let (model, folder) = makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }
        let typed = folder.appendingPathComponent("typed.pdf")
        try makeTextPDF(pages: ["Typed, not scanned"]).write(to: typed)

        model.addPage(page())
        await model.finishWork()
        let current = model.documentURL

        await model.open(typed)
        #expect(model.documentURL == current)
        #expect(model.pages.count == 1)
        guard case .failed = model.status else {
            Issue.record("expected a failure, got \(model.status)")
            return
        }
    }

    @Test func httpAndHttpsAdvertsAreOneScanner() {
        let (model, folder) = makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Port 9 on this machine refuses at once, so nothing waits on the network.
        let plain = DiscoveredService(name: "Office [ABCDEF]", url: URL(string: "http://127.0.0.1:9/eSCL")!, secure: false)
        let secure = DiscoveredService(name: "Office [ABCDEF]", url: URL(string: "https://127.0.0.1:9/eSCL")!, secure: true)
        let other = DiscoveredService(name: "Hall", url: URL(string: "http://127.0.0.1:9/other")!, secure: false)

        model.discovered([plain])
        #expect(model.scanner?.name == "Office [ABCDEF]")
        model.discovered([plain, secure, other])
        #expect(model.scanners.map(\.name) == ["Hall", "Office [ABCDEF]"])
        #expect(model.scanner?.candidates.map(\.scheme) == ["https", "http"])

        model.selectedScannerName = "Hall"
        #expect(model.scanner?.name == "Hall")

        // A scanner that drops off the network stays chosen.
        model.discovered([plain, secure])
        #expect(model.scanner?.name == "Hall")
        #expect(model.scanners.map(\.name) == ["Hall", "Office [ABCDEF]"])
    }

    @Test func uniqueNames() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appendingPathComponent("Bill.pdf"))
        try Data().write(to: folder.appendingPathComponent("Bill 2.pdf"))
        #expect(ScanModel.uniqueURL(in: folder, named: "Bill").lastPathComponent == "Bill 3.pdf")
        #expect(ScanModel.uniqueURL(in: folder, named: "Other").lastPathComponent == "Other.pdf")
        // Renaming a file to its own name (or a different capitalisation) is allowed.
        let current = folder.appendingPathComponent("Bill.pdf")
        #expect(ScanModel.uniqueURL(in: folder, named: "bill", ignoring: current).lastPathComponent == "bill.pdf")
    }
}
