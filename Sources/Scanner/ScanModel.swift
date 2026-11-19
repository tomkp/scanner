import AppKit
import Foundation
import Observation
import SwiftUI   // for MutableCollection.move(fromOffsets:toOffset:)
import UniformTypeIdentifiers

/// One "document" is the set of pages scanned since the last New Document.
/// It is saved automatically, as a single PDF, every time a page is added,
/// removed or reordered.
@Observable @MainActor
final class ScanModel {
    enum Status: Equatable {
        case searching
        case ready(String?)
        case scanning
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
    private(set) var documentURL: URL?
    /// Only true if the last autosave failed.
    private(set) var hasUnsavedPages = false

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
    }

    func delete(_ id: ScannedPage.ID) {
        pages.removeAll { $0.id == id }
        if selection == id { selection = pages.last?.id }
        if pages.isEmpty {
            // Nothing left, so bin the file rather than leave a stale PDF behind.
            if let url = documentURL {
                try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
            documentURL = nil
            hasUnsavedPages = false
            status = .ready(nil)
        } else if autosave(), let name = documentURL?.lastPathComponent {
            status = .ready("Saved “\(name)”")
        }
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
        documentURL = nil
        hasUnsavedPages = false
        if !isScanning { status = .ready(nil) }
    }

    // MARK: Saving

    /// Writes all pages to the document's PDF, creating it on first use.
    @discardableResult
    private func autosave() -> Bool {
        guard !pages.isEmpty else { return true }
        let url = documentURL ?? Self.newDocumentURL()
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            guard let pdf = PDFBuilder.make(pages) else { throw ScanError.badImage }
            try pdf.write(to: url, options: .atomic)
            documentURL = url
            hasUnsavedPages = false
            return true
        } catch {
            hasUnsavedPages = true
            status = .failed("Couldn't save “\(url.lastPathComponent)”: \(error.localizedDescription)")
            return false
        }
    }

    private static func newDocumentURL() -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = "Scan \(formatter.string(from: .now))"
        var url = scansFolder.appendingPathComponent(base + ".pdf")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = scansFolder.appendingPathComponent("\(base) \(n).pdf")
            n += 1
        }
        return url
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
                try pages[0].jpeg.write(to: url)
                status = .ready("Exported “\(url.lastPathComponent)”")
            } else {
                let base = url.deletingPathExtension().lastPathComponent
                let folder = url.deletingLastPathComponent()
                for (index, page) in pages.enumerated() {
                    try page.jpeg.write(to: folder.appendingPathComponent("\(base) - page \(index + 1).jpg"))
                }
                status = .ready("Exported \(pages.count) JPEGs")
            }
        } catch {
            status = .failed("Couldn't export: \(error.localizedDescription)")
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
