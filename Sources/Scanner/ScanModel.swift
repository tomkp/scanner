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
    var status: Status = .searching
    var confirmingNewDocument = false
    /// Set while a new document was asked for by "Scan New Document", so the scan follows it.
    private var scanAfterNewDocument = false

    /// Every scanner on the network, plus the chosen one if it's currently out of sight.
    private(set) var scanners: [ScannerInfo] = []
    /// The scanner in use.
    private(set) var scanner: ScannerInfo?
    /// What the scanner in use can do; nil until it has answered (or if it never does).
    private(set) var capabilities: ScannerCapabilities?
    /// The address of the scanner that last answered.
    @ObservationIgnored private var baseURL: URL?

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
    private(set) var isScanning = false

    /// The text in the toolbar's name field.
    var nameDraft = ""
    /// Set by the view while the name field has focus, so auto-naming doesn't type over the user.
    var isEditingName = false
    /// The user has chosen a name, so never auto-rename this document.
    @ObservationIgnored private var userNamed = false
    @ObservationIgnored private var autoNamed = false
    @ObservationIgnored private var documentID = UUID()

    var colour: ColourMode {
        didSet { defaults.set(colour.rawValue, forKey: "colour") }
    }
    var resolution: Int {
        didSet { defaults.set(resolution, forKey: "resolution") }
    }
    var paper: PaperSize {
        didSet { defaults.set(paper.rawValue, forKey: "paper") }
    }
    var source: InputSource {
        didSet { defaults.set(source.rawValue, forKey: "source") }
    }

    @ObservationIgnored private let defaults: UserDefaults
    /// Reads the text on a page. Replaceable, so tests needn't wait on Vision.
    typealias Reader = @Sendable (_ jpeg: Data, _ orientation: CGImagePropertyOrientation) async -> [RecognizedLine]
    @ObservationIgnored private let readText: Reader
    @ObservationIgnored private var discovery: ScannerDiscovery?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var currentJob: URL?

    init(defaults: UserDefaults = .standard,
         readText: @escaping Reader = { await TextRecognizer.recognize(jpeg: $0, orientation: $1) }) {
        self.defaults = defaults
        self.readText = readText
        colour = ColourMode(rawValue: defaults.string(forKey: "colour") ?? "") ?? .colour
        let saved = defaults.integer(forKey: "resolution")
        resolution = saved == 0 ? 300 : saved
        paper = PaperSize(rawValue: defaults.string(forKey: "paper") ?? "") ?? .a4
        source = InputSource(rawValue: defaults.string(forKey: "source") ?? "") ?? .flatbed
    }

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
        if let saved = defaults.string(forKey: "scannerURL"), let url = URL(string: saved) {
            // Ready at once with the scanner used last time; discovery confirms it shortly.
            scanner = ScannerInfo(name: defaults.string(forKey: "scannerName") ?? "Scanner", url: url)
            scanners = [scanner].compactMap { $0 }
            baseURL = url
            status = .ready(nil)
            connect()
        }
        let discovery = ScannerDiscovery { [weak self] in self?.discovered($0) }
        discovery.start()
        self.discovery = discovery

        Task {
            try? await Task.sleep(for: .seconds(8))
            if scanner == nil {
                status = .failed("No scanner found. Check the printer is on and on the same Wi-Fi.")
            }
        }
    }

    /// Called with everything on the network each time it changes.
    func discovered(_ services: [DiscoveredService]) {
        var byName: [String: ScannerInfo] = [:]
        for service in services {
            var info = byName[service.name] ?? ScannerInfo(name: service.name)
            if service.secure { info.secureURL = service.url } else { info.plainURL = service.url }
            byName[service.name] = info
        }
        var found = byName.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        if let current = scanner {
            if let fresh = byName[current.name] {
                if fresh != current {
                    scanner = fresh
                    connect()
                }
            } else {
                found.insert(current, at: 0)   // switched off or asleep: keep it chosen
            }
        } else if let first = byName[defaults.string(forKey: "scannerName") ?? ""] ?? found.first {
            select(first)
        }
        scanners = found
    }

    /// The chosen scanner's name, for the picker shown when there's more than one.
    var selectedScannerName: String {
        get { scanner?.name ?? "" }
        set {
            guard newValue != scanner?.name, let info = scanners.first(where: { $0.name == newValue }) else { return }
            select(info)
        }
    }

    private func select(_ info: ScannerInfo) {
        scanner = info
        baseURL = nil
        capabilities = nil
        defaults.set(info.name, forKey: "scannerName")
        switch status {
        case .searching, .failed: status = .ready(nil)
        default: break
        }
        connect()
    }

    /// Finds an address the scanner answers on (encrypted first) and learns what it can do.
    private func connect() {
        connectTask?.cancel()
        guard let scanner else { return }
        connectTask = Task {
            for url in scanner.candidates {
                guard let answer = try? await ESCLClient(baseURL: url).capabilities() else { continue }
                guard !Task.isCancelled, self.scanner?.name == scanner.name else { return }
                baseURL = url
                capabilities = answer
                defaults.set(url.absoluteString, forKey: "scannerURL")
                return
            }
            guard !Task.isCancelled, self.scanner?.name == scanner.name else { return }
            // No answer: carry on with defaults, as the scanner may only be slow to wake.
            if let baseURL, scanner.candidates.contains(baseURL) { return }
            baseURL = scanner.plainURL ?? scanner.secureURL
        }
    }

    // MARK: Settings

    var availableSources: [InputSource] {
        capabilities?.sources ?? [.flatbed]
    }

    /// The source in use: the chosen one, if this scanner has it.
    var effectiveSource: InputSource {
        availableSources.contains(source) ? source : (availableSources.first ?? .flatbed)
    }

    private var sourceCapabilities: ScannerCapabilities.Source? {
        capabilities?.source(effectiveSource)
    }

    var availableResolutions: [Int] {
        Self.resolutionChoices(supported: sourceCapabilities?.resolutions)
    }

    /// The everyday resolutions the scanner supports, or all it has if it supports none of them.
    nonisolated static func resolutionChoices(supported: [Int]?) -> [Int] {
        guard let supported, !supported.isEmpty else { return [150, 300, 600] }
        let everyday = [150, 300, 600].filter(supported.contains)
        return everyday.isEmpty ? supported.sorted() : everyday
    }

    var availablePapers: [PaperSize] {
        let limit = sourceCapabilities?.limit
        return PaperSize.allCases.filter { $0.fits(limit) }
    }

    /// The paper size in use: the chosen one, if it fits this scanner.
    var effectivePaper: PaperSize {
        availablePapers.contains(paper) ? paper : .wholeGlass
    }

    var availableColours: [ColourMode] {
        guard let modes = sourceCapabilities?.colourModes, !modes.isEmpty else { return ColourMode.allCases }
        let supported = ColourMode.allCases.filter { modes.contains($0.escl) }
        return supported.isEmpty ? ColourMode.allCases : supported
    }

    /// What will be asked of the scanner: the user's choices, kept within what it supports.
    var settings: ScanSettings {
        let resolutions = availableResolutions
        let dpi = resolutions.contains(resolution)
            ? resolution
            : resolutions.min { abs($0 - resolution) < abs($1 - resolution) } ?? resolution
        let colours = availableColours
        return ScanSettings(
            colour: colours.contains(colour) ? colour : (colours.first ?? colour),
            dpi: dpi,
            source: effectiveSource,
            region: effectivePaper.region(within: sourceCapabilities?.limit),
            version: capabilities?.version ?? "2.62")
    }

    // MARK: Scanning

    func scan() {
        guard let scanner, !isScanning,
              let url = baseURL ?? scanner.plainURL ?? scanner.secureURL
        else { return }
        let settings = settings
        // If the encrypted address fails outright, the plain one is tried before giving up.
        let fallback = url.scheme == "https" ? scanner.plainURL : nil
        isScanning = true
        status = .scanning

        scanTask = Task {
            defer { scanTask = nil; currentJob = nil; isScanning = false }
            var client = ESCLClient(baseURL: url)
            var added = 0
            do {
                let job: URL
                do {
                    job = try await client.startJob(settings)
                } catch let error as URLError where error.code != .cancelled && fallback != nil {
                    client = ESCLClient(baseURL: fallback!)
                    job = try await client.startJob(settings)
                    baseURL = fallback
                }
                currentJob = job
                // The flatbed gives one page per job; a feeder keeps going until it's empty.
                while let data = try await client.nextPage(job: job) {
                    guard let page = ScannedPage(jpeg: data, dpi: settings.dpi) else { throw ScanError.badImage }
                    addPage(page)
                    added += 1
                    if !settings.source.usesFeeder { break }
                }
                if added == 0 { throw settings.source.usesFeeder ? ScanError.feederEmpty : ScanError.noJob }
                status = .ready(savedMessage(added: added))
            } catch {
                if let job = currentJob { await client.cancel(job: job) }
                if Task.isCancelled {
                    status = .ready(added > 0 ? savedMessage(added: added) : nil)
                } else {
                    status = .failed(error.localizedDescription)
                }
            }
        }
    }

    private func savedMessage(added: Int) -> String? {
        guard let name = documentURL?.lastPathComponent else { return nil }
        if pages.count == added {
            return added == 1 ? "Saved to “\(name)”" : "\(added) pages saved to “\(name)”"
        }
        return added == 1 ? "Page \(pages.count) added to “\(name)”" : "\(added) pages added to “\(name)”"
    }

    func cancelScan() {
        scanTask?.cancel()
    }

    // MARK: Pages

    func addPage(_ page: ScannedPage) {
        pages.append(page)
        selection = page.id
        autosave()
        recognizeText(on: page)
    }

    /// Reads the page's text, then re-saves so the PDF becomes searchable.
    private func recognizeText(on page: ScannedPage) {
        Task {
            let lines = await readText(page.jpeg, page.orientation)
            guard let index = setLines(lines, on: page) else { return }
            autosave()
            if index == 0 { nameFromText(lines) }
        }
    }

    /// Stores a page's text, unless the page has gone or been rotated since it was read.
    private func setLines(_ lines: [RecognizedLine], on page: ScannedPage) -> Int? {
        guard let index = pages.firstIndex(where: { $0.id == page.id }),
              pages[index].quarterTurns == page.quarterTurns
        else { return nil }
        pages[index].lines = lines
        return index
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
            if await rename(to: name), document == documentID {
                status = .ready("Named “\(name)” from its text. Click the name to change it.")
            }
        }
    }

    func delete(_ id: ScannedPage.ID) {
        pages.removeAll { $0.id == id }
        if selection == id { selection = pages.last?.id }
        if pages.isEmpty {
            // Nothing left, so bin the file rather than leave a stale PDF behind.
            let url = documentURL
            newDocument()
            if let url {
                Task {
                    await settle()
                    try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
                }
            }
        } else {
            autosave()
            if let name = documentURL?.lastPathComponent { status = .ready("Saved “\(name)”") }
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

    /// Starts a new document, asking first if the current pages aren't saved anywhere.
    /// With `thenScan`, the first page of the new document is scanned straight away.
    func requestNewDocument(thenScan: Bool = false) {
        scanAfterNewDocument = thenScan
        if hasUnsavedPages { confirmingNewDocument = true } else { newDocument() }
    }

    func newDocument() {
        let thenScan = scanAfterNewDocument
        scanAfterNewDocument = false
        pages = []
        selection = nil
        userNamed = false
        autoNamed = false
        documentID = UUID()
        documentURL = nil
        nameDraft = ""
        hasUnsavedPages = false
        if !isScanning { status = .ready(nil) }
        if thenScan { scan() }
    }

    // MARK: Naming

    /// Called when the name field is submitted or loses focus.
    func commitName() {
        guard let name = DocumentNamer.sanitize(nameDraft) else {
            nameDraft = documentName ?? ""   // empty or unusable: put the old name back
            return
        }
        guard name != documentName else { return }
        // Decided now, so automatic naming can't slip in while the rename waits for a save.
        userNamed = true
        if documentURL == nil {
            // Named before scanning: the file will be created with this name.
            nameDraft = name
            return
        }
        Task {
            if await rename(to: name), let url = documentURL {
                status = .ready("Renamed to “\(url.lastPathComponent)”")
            }
        }
    }

    @discardableResult
    private func rename(to name: String) async -> Bool {
        await settle()   // never move the file while it's being written
        guard let current = documentURL else { return false }
        let target = Self.uniqueURL(in: current.deletingLastPathComponent(), named: name, ignoring: current)
        guard target != current else { return true }
        do {
            if FileManager.default.fileExists(atPath: current.path) {
                try FileManager.default.moveItem(at: current, to: target)
            }
            documentURL = target
            if hasUnsavedPages { autosave() }
            return true
        } catch {
            nameDraft = documentName ?? ""
            status = .failed("Couldn't rename: \(error.localizedDescription)")
            return false
        }
    }

    /// "name.pdf", or "name 2.pdf" etc. if taken by another file.
    nonisolated static func uniqueURL(in folder: URL, named name: String, ignoring current: URL? = nil) -> URL {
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

    /// Set when the pages have changed since the last write began.
    @ObservationIgnored private var needsSave = false
    @ObservationIgnored private var saver: Task<Void, Never>?

    /// Schedules a save of all pages to the document's PDF, choosing its name on first use.
    ///
    /// The PDF is built and written in the background, one write at a time. Changes made
    /// during a write are folded into the next one, so a burst of edits costs one more write.
    private func autosave() {
        guard !pages.isEmpty else { return }
        if documentURL == nil {
            documentURL = Self.newDocumentURL(named: userNamed ? nameDraft : nil)
        }
        needsSave = true
        if saver == nil {
            saver = Task { await saveLoop() }
        }
    }

    private func saveLoop() async {
        while needsSave, let url = documentURL, !pages.isEmpty {
            needsSave = false
            let document = documentID
            let sources = pages.map(\.source)
            let failure: String? = await Task.detached(priority: .userInitiated) {
                do {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    guard let pdf = PDFBuilder.make(sources) else { throw ScanError.badImage }
                    try pdf.write(to: url, options: .atomic)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            guard document == documentID else { continue }   // a new document was started meanwhile
            hasUnsavedPages = failure != nil
            if let failure {
                status = .failed("Couldn't save “\(url.lastPathComponent)”: \(failure)")
            }
        }
        needsSave = false
        saver = nil
    }

    /// Returns once every scheduled save has been written.
    func settle() async {
        while let saver { await saver.value }
    }

    /// Returns once the document is fully on disk, text included (or `timeout` has passed).
    /// Used before quitting, so a scan made seconds ago isn't left unsearchable.
    func finishWork(timeout: Duration = .seconds(20)) async {
        let deadline = ContinuousClock.now + timeout
        while !pages.isEmpty, isReadingText, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        await settle()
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
        Task { await save(as: url) }
    }

    func save(as url: URL) async {
        await settle()
        guard !pages.isEmpty else { return }
        let previous = documentURL
        documentURL = url
        autosave()
        await settle()
        if hasUnsavedPages {
            documentURL = previous   // back to the old file, which is now behind
            autosave()
            return
        }
        if let previous, previous.standardizedFileURL != url.standardizedFileURL {
            try? FileManager.default.removeItem(at: previous)
        }
        userNamed = true
        status = .ready("Saved as “\(url.lastPathComponent)”")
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

    // MARK: Opening an earlier scan

    func chooseScanToOpen() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = Self.scansFolder
        panel.prompt = "Open"
        panel.message = "Choose a scanned PDF to add pages to, or to reorder, rotate or remove its pages."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await open(url) }
    }

    /// Makes an earlier scan the current document, so new pages are added to it.
    func open(_ url: URL) async {
        guard !isScanning else { return }
        guard !hasUnsavedPages else {
            status = .failed("The current document couldn't be saved. Use Save As first.")
            return
        }
        await settle()
        let name = url.lastPathComponent
        do {
            let sources = try await Task.detached(priority: .userInitiated) {
                try PDFImporter.pages(from: url)
            }.value
            let opened = sources.compactMap { ScannedPage($0) }
            guard opened.count == sources.count else { throw PDFImporter.Failure.notAScan }

            newDocument()
            pages = opened
            selection = opened.first?.id
            userNamed = true   // it already has a name; leave it alone
            autoNamed = true
            documentURL = url
            status = .ready("Opened “\(name)”. New pages will be added to it.")
            recognizeText(inOpened: opened)
        } catch {
            status = .failed("Couldn't open “\(name)”: \(error.localizedDescription)")
        }
    }

    /// Reads an opened document's text one page at a time, saving once at the end.
    private func recognizeText(inOpened opened: [ScannedPage]) {
        let document = documentID
        Task {
            for page in opened {
                guard document == documentID else { return }
                let lines = await readText(page.jpeg, page.orientation)
                guard document == documentID else { return }
                _ = setLines(lines, on: page)
            }
            if document == documentID { autosave() }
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
