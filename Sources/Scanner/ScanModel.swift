import AppKit
import Foundation
import Observation
import SwiftUI   // for MutableCollection.move(fromOffsets:toOffset:)
import UniformTypeIdentifiers

/// One "document" is the set of pages scanned since the last New Document.
/// It is saved automatically, as a single PDF, every time a page is added,
/// removed, reordered or rotated.
@Observable @MainActor
final class ScanModel {
    enum Status: Equatable {
        case searching
        case ready(String?)
        case scanning
        case working(String)
        case failed(String)
    }

    /// Where new documents are autosaved.
    static var scansFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Documents/Scans", isDirectory: true)

    var pages: [ScannedPage] = []
    var selection: ScannedPage.ID?
    var scanner: ScannerInfo?
    var status: Status = .searching
    var confirmingNewDocument = false

    /// The PDF the current pages are saved to; nil until the first page is scanned.
    private(set) var documentURL: URL? {
        didSet {
            if oldValue != documentURL, !isEditingName {
                nameDraft = documentName ?? (userNamed ? nameDraft : "")
            }
        }
    }
    /// Only true if the last autosave failed.
    private(set) var hasUnsavedPages = false

    /// The text in the toolbar's name field.
    var nameDraft = ""
    /// Set by the view while the name field has focus, so auto-naming doesn't type over the user.
    var isEditingName = false
    /// The user has chosen a name, so never auto-rename this document.
    @ObservationIgnored private var userNamed = false
    @ObservationIgnored private var autoNamed = false
    @ObservationIgnored private var documentID = UUID()

    var colour = ColourMode(rawValue: UserDefaults.standard.string(forKey: "colour") ?? "") ?? .colour {
        didSet { UserDefaults.standard.set(colour.rawValue, forKey: "colour") }
    }
    var resolution: Int = {
        let saved = UserDefaults.standard.integer(forKey: "resolution")
        return saved == 0 ? 300 : saved
    }() {
        didSet { UserDefaults.standard.set(resolution, forKey: "resolution") }
    }
    var paper = PaperSize(rawValue: UserDefaults.standard.string(forKey: "paper") ?? "") ?? .a4 {
        didSet { UserDefaults.standard.set(paper.rawValue, forKey: "paper") }
    }

    @ObservationIgnored private var discovery: ScannerDiscovery?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var currentJob: URL?

    var isScanning: Bool { status == .scanning }

    var selectedPage: ScannedPage? {
        pages.first { $0.id == selection } ?? pages.last
    }

    var documentName: String? {
        documentURL?.deletingPathExtension().lastPathComponent
    }

    var isReadingText: Bool {
        pages.contains { $0.lines == nil }
    }

    // MARK: Discovery

    func start() {
        guard discovery == nil else { return }
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: "scannerURL"), let url = URL(string: saved) {
            scanner = ScannerInfo(name: defaults.string(forKey: "scannerName") ?? "Scanner", baseURL: url)
            status = .ready(nil)
        }
        let discovery = ScannerDiscovery { [weak self] info in self?.found(info) }
        discovery.start()
        self.discovery = discovery

        Task {
            try? await Task.sleep(for: .seconds(8))
            if scanner == nil {
                status = .failed("No scanner found. Check the printer is on and on the same Wi-Fi.")
            }
        }
    }

    private func found(_ info: ScannerInfo) {
        if scanner == info, status != .searching { return }
        scanner = info
        UserDefaults.standard.set(info.baseURL.absoluteString, forKey: "scannerURL")
        UserDefaults.standard.set(info.name, forKey: "scannerName")
        switch status {
        case .searching, .failed: status = .ready(nil)
        default: break
        }
    }

    // MARK: Scanning

    func scan() {
        guard let scanner, !isScanning else { return }
        let settings = ScanSettings(colour: colour, dpi: resolution, paper: paper)
        let client = ESCLClient(baseURL: scanner.baseURL)
        status = .scanning

        scanTask = Task {
            defer { scanTask = nil; currentJob = nil }
            do {
                let job = try await client.startJob(settings)
                currentJob = job
                let data = try await client.fetchPage(job: job)
                guard let page = ScannedPage(jpeg: data, dpi: settings.dpi) else { throw ScanError.badImage }
                addPage(page)
            } catch {
                if let job = currentJob { await client.cancel(job: job) }
                status = Task.isCancelled ? .ready(nil) : .failed(error.localizedDescription)
            }
        }
    }

    func cancelScan() {
        scanTask?.cancel()
    }

    // MARK: Pages

    func addPage(_ page: ScannedPage) {
        pages.append(page)
        selection = page.id
        if autosave(), let name = documentURL?.lastPathComponent {
            status = .ready(pages.count == 1
                ? "Saved to “\(name)”"
                : "Page \(pages.count) added to “\(name)”")
        }
        recognizeText(on: page)
    }

    /// Reads the page's text, then re-saves so the PDF becomes searchable.
    private func recognizeText(on page: ScannedPage) {
        Task {
            let lines = await TextRecognizer.recognize(jpeg: page.jpeg, orientation: page.orientation)
            // Drop the result if the page has gone, or been rotated since.
            guard let index = pages.firstIndex(where: { $0.id == page.id }),
                  pages[index].quarterTurns == page.quarterTurns
            else { return }
            pages[index].lines = lines
            autosave()
            if index == 0 { nameFromText(lines) }
        }
    }

    /// Gives a new document a meaningful name based on its first page.
    private func nameFromText(_ lines: [RecognizedLine]) {
        guard !userNamed, !autoNamed, documentURL != nil else { return }
        autoNamed = true
        let document = documentID
        Task {
            guard let name = await DocumentNamer.suggest(from: lines),
                  document == documentID, !userNamed, !isEditingName
            else { return }
            if rename(to: name) {
                status = .ready("Named “\(name)” from its text. Click the name to change it.")
            }
        }
    }

    func delete(_ id: ScannedPage.ID) {
        pages.removeAll { $0.id == id }
        if selection == id { selection = pages.last?.id }
        if pages.isEmpty {
            // Nothing left, so bin the file rather than leave a stale PDF behind.
            if let url = documentURL {
                try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
            newDocument()
        } else if autosave(), let name = documentURL?.lastPathComponent {
            status = .ready("Saved “\(name)”")
        }
    }

    func rotate(_ id: ScannedPage.ID, clockwise: Bool) {
        guard let index = pages.firstIndex(where: { $0.id == id }) else { return }
        pages[index].rotate(clockwise: clockwise)
        autosave()
        recognizeText(on: pages[index])   // so the text layer lines up with the turned page
    }

    func movePages(from source: IndexSet, to destination: Int) {
        pages.move(fromOffsets: source, toOffset: destination)
        autosave()
    }

    func requestNewDocument() {
        if hasUnsavedPages { confirmingNewDocument = true } else { newDocument() }
    }

    func newDocument() {
        pages = []
        selection = nil
        userNamed = false
        autoNamed = false
        documentID = UUID()
        documentURL = nil
        nameDraft = ""
        hasUnsavedPages = false
        if !isScanning { status = .ready(nil) }
    }

    // MARK: Naming

    /// Called when the name field is submitted or loses focus.
    func commitName() {
        guard let name = DocumentNamer.sanitize(nameDraft) else {
            nameDraft = documentName ?? ""   // empty or unusable: put the old name back
            return
        }
        guard name != documentName else { return }
        if documentURL == nil {
            // Named before scanning: the file will be created with this name.
            userNamed = true
            nameDraft = name
        } else if rename(to: name) {
            userNamed = true
            status = .ready("Renamed to “\(documentURL!.lastPathComponent)”")
        }
    }

    @discardableResult
    private func rename(to name: String) -> Bool {
        guard let current = documentURL else { return false }
        let target = Self.uniqueURL(in: current.deletingLastPathComponent(), named: name, ignoring: current)
        do {
            try FileManager.default.moveItem(at: current, to: target)
            documentURL = target
            return true
        } catch {
            nameDraft = documentName ?? ""
            status = .failed("Couldn't rename: \(error.localizedDescription)")
            return false
        }
    }

    /// "name.pdf", or "name 2.pdf" etc. if taken by another file.
    private static func uniqueURL(in folder: URL, named name: String, ignoring current: URL? = nil) -> URL {
        func isFree(_ url: URL) -> Bool {
            if let current, url.path.lowercased() == current.path.lowercased() { return true }
            return !FileManager.default.fileExists(atPath: url.path)
        }
        var url = folder.appendingPathComponent(name + ".pdf")
        var n = 2
        while !isFree(url) {
            url = folder.appendingPathComponent("\(name) \(n).pdf")
            n += 1
        }
        return url
    }

    // MARK: Saving

    /// Writes all pages to the document's PDF, creating it on first use.
    @discardableResult
    private func autosave() -> Bool {
        guard !pages.isEmpty else { return true }
        let url = documentURL ?? Self.newDocumentURL(named: userNamed ? nameDraft : nil)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            guard let pdf = PDFBuilder.make(pages) else { throw ScanError.badImage }
            try pdf.write(to: url, options: .atomic)
            if documentURL != url { documentURL = url }
            hasUnsavedPages = false
            return true
        } catch {
            hasUnsavedPages = true
            status = .failed("Couldn't save “\(url.lastPathComponent)”: \(error.localizedDescription)")
            return false
        }
    }

    private static func newDocumentURL(named name: String?) -> URL {
        if let name { return uniqueURL(in: scansFolder, named: name) }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return uniqueURL(in: scansFolder, named: "Scan \(formatter.string(from: .now))")
    }

    /// Renames and/or moves the document; later pages keep saving to the new file.
    func saveAs() {
        guard !pages.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = documentURL?.deletingLastPathComponent() ?? Self.scansFolder
        panel.nameFieldStringValue = documentURL?.lastPathComponent ?? "Scan.pdf"
        panel.message = "Choose a name and folder. New pages will keep saving to this file."
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let previous = documentURL
        documentURL = url
        if autosave() {
            if let previous, previous.standardizedFileURL != url.standardizedFileURL {
                try? FileManager.default.removeItem(at: previous)
            }
            userNamed = true
            status = .ready("Saved as “\(url.lastPathComponent)”")
        } else {
            documentURL = previous
        }
    }

    func exportJPEGs() {
        guard !pages.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.jpeg]
        panel.directoryURL = documentURL?.deletingLastPathComponent() ?? Self.scansFolder
        panel.nameFieldStringValue = (documentName ?? "Scan") + ".jpg"
        panel.canCreateDirectories = true
        if pages.count > 1 {
            panel.message = "Each page will be saved as its own JPEG, numbered."
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            if pages.count == 1 {
                try pages[0].orientedJPEG.write(to: url)
                status = .ready("Exported “\(url.lastPathComponent)”")
            } else {
                let base = url.deletingPathExtension().lastPathComponent
                let folder = url.deletingLastPathComponent()
                for (index, page) in pages.enumerated() {
                    try page.orientedJPEG.write(to: folder.appendingPathComponent("\(base) - page \(index + 1).jpg"))
                }
                status = .ready("Exported \(pages.count) JPEGs")
            }
        } catch {
            status = .failed("Couldn't export: \(error.localizedDescription)")
        }
    }

    // MARK: Existing PDFs

    private(set) var isConverting = false

    func chooseFilesToMakeSearchable() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents")
        panel.prompt = "Make Searchable"
        panel.message = "Choose scanned PDFs to make searchable. The originals are moved to the Bin."
        guard panel.runModal() == .OK else { return }
        makeSearchable(panel.urls)
    }

    func makeSearchable(_ urls: [URL]) {
        let pdfs = urls.filter { $0.pathExtension.lowercased() == "pdf" }
        guard !pdfs.isEmpty, !isConverting else { return }
        isConverting = true

        Task {
            var converted = 0, alreadySearchable = 0
            var failures: [String] = []
            for (index, url) in pdfs.enumerated() {
                let progress = pdfs.count > 1 ? " (\(index + 1) of \(pdfs.count))" : ""
                status = .working("Reading “\(url.lastPathComponent)”\(progress)…")
                do {
                    if let data = try await SearchablePDF.searchableData(for: url) {
                        try SearchablePDF.replace(url, with: data)
                        converted += 1
                    } else {
                        alreadySearchable += 1
                    }
                } catch {
                    failures.append("“\(url.lastPathComponent)”: \(error.localizedDescription)")
                }
            }
            isConverting = false

            var summary: [String] = []
            if converted > 0 { summary.append("Made \(converted) PDF\(converted == 1 ? "" : "s") searchable") }
            if alreadySearchable > 0 {
                summary.append("\(alreadySearchable) already \(alreadySearchable == 1 ? "was" : "were")")
            }
            if failures.isEmpty {
                status = .ready(summary.joined(separator: " · ") + (converted > 0 ? " (originals in the Bin)" : ""))
            } else {
                status = .failed((summary + ["couldn't do \(failures.joined(separator: "; "))"]).joined(separator: " · "))
            }
        }
    }

    /// Reveals the current document, or opens the Scans folder if there isn't one yet.
    func showInFinder() {
        if let documentURL, FileManager.default.fileExists(atPath: documentURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([documentURL])
        } else {
            try? FileManager.default.createDirectory(at: Self.scansFolder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(Self.scansFolder)
        }
    }
}
