import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - App

@main
struct ScannerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = ScanModel()

    var body: some Scene {
        Window("Scanner", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 760, minHeight: 560)
        }
        .defaultSize(width: 980, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Scan") { model.requestClear() }
                    .keyboardShortcut("n")
                    .disabled(model.pages.isEmpty || model.isScanning)
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save as PDF…") { model.savePDF() }
                    .keyboardShortcut("s")
                    .disabled(model.pages.isEmpty || model.isScanning)
                Button("Save as JPEG…") { model.saveJPEGs() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(model.pages.isEmpty || model.isScanning)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

// MARK: - Model

@Observable @MainActor
final class ScanModel {
    enum Status: Equatable {
        case searching
        case ready(String?)
        case scanning
        case failed(String)
    }

    var pages: [ScannedPage] = []
    var selection: ScannedPage.ID?
    var scanner: ScannerInfo?
    var status: Status = .searching
    var hasUnsavedPages = false
    var confirmingClear = false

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
                pages.append(page)
                selection = page.id
                hasUnsavedPages = true
                status = .ready(pages.count == 1
                    ? "Scanned. Add another page, or save."
                    : "Page \(pages.count) added. Add another page, or save.")
            } catch {
                if let job = currentJob { await client.cancel(job: job) }
                if Task.isCancelled {
                    status = .ready(nil)
                } else {
                    status = .failed(error.localizedDescription)
                }
            }
        }
    }

    func cancelScan() {
        scanTask?.cancel()
    }

    // MARK: Pages

    func delete(_ id: ScannedPage.ID) {
        pages.removeAll { $0.id == id }
        if selection == id { selection = pages.last?.id }
        if pages.isEmpty { hasUnsavedPages = false }
    }

    func movePages(from source: IndexSet, to destination: Int) {
        pages.move(fromOffsets: source, toOffset: destination)
        hasUnsavedPages = true
    }

    func requestClear() {
        if hasUnsavedPages { confirmingClear = true } else { clear() }
    }

    func clear() {
        pages = []
        selection = nil
        hasUnsavedPages = false
        if !isScanning { status = .ready(nil) }
    }

    // MARK: Saving

    private var defaultName: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "Scan \(formatter.string(from: .now))"
    }

    func savePDF() {
        guard !pages.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = defaultName + ".pdf"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let pdf = PDFBuilder.make(pages) else { throw ScanError.badImage }
            try pdf.write(to: url)
            saved(url.lastPathComponent)
        } catch {
            status = .failed("Couldn't save: \(error.localizedDescription)")
        }
    }

    func saveJPEGs() {
        guard !pages.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.jpeg]
        panel.nameFieldStringValue = defaultName + ".jpg"
        panel.canCreateDirectories = true
        if pages.count > 1 {
            panel.message = "Each page will be saved as its own JPEG, numbered."
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            if pages.count == 1 {
                try pages[0].jpeg.write(to: url)
                saved(url.lastPathComponent)
            } else {
                let base = url.deletingPathExtension().lastPathComponent
                let folder = url.deletingLastPathComponent()
                for (index, page) in pages.enumerated() {
                    try page.jpeg.write(to: folder.appendingPathComponent("\(base) - page \(index + 1).jpg"))
                }
                saved("\(pages.count) JPEGs")
            }
        } catch {
            status = .failed("Couldn't save: \(error.localizedDescription)")
        }
    }

    private func saved(_ what: String) {
        hasUnsavedPages = false
        status = .ready("Saved \(what)")
    }
}

// MARK: - Views

struct ContentView: View {
    @Bindable var model: ScanModel

    var body: some View {
        NavigationSplitView {
            PageList(model: model)
                .navigationSplitViewColumnWidth(min: 150, ideal: 180, max: 260)
        } detail: {
            VStack(spacing: 0) {
                PreviewArea(model: model)
                Divider()
                ControlBar(model: model)
            }
        }
        .navigationTitle("Scanner")
        .navigationSubtitle(model.pages.isEmpty ? "" : "\(model.pages.count) page\(model.pages.count == 1 ? "" : "s")")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    model.requestClear()
                } label: {
                    Label("New Scan", systemImage: "trash")
                }
                .help("Discard pages and start again")
                .disabled(model.pages.isEmpty || model.isScanning)

                Menu {
                    Button("Save as PDF…") { model.savePDF() }
                    Button("Save as JPEG…") { model.saveJPEGs() }
                } label: {
                    Label("Save", systemImage: "square.and.arrow.down")
                } primaryAction: {
                    model.savePDF()
                }
                .help("Save as PDF (⌘S)")
                .disabled(model.pages.isEmpty || model.isScanning)
            }
        }
        .confirmationDialog("Discard the scanned pages?", isPresented: $model.confirmingClear) {
            Button("Discard", role: .destructive) { model.clear() }
        } message: {
            Text("They haven't been saved yet.")
        }
        .task { model.start() }
    }
}

struct PageList: View {
    @Bindable var model: ScanModel

    var body: some View {
        List(selection: $model.selection) {
            ForEach(Array(model.pages.enumerated()), id: \.element.id) { index, page in
                VStack(spacing: 6) {
                    Image(nsImage: page.thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxHeight: 150)
                        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                    Text("Page \(index + 1)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .tag(page.id)
                .contextMenu {
                    Button("Delete Page", role: .destructive) { model.delete(page.id) }
                }
            }
            .onMove { model.movePages(from: $0, to: $1) }
        }
        .onDeleteCommand {
            if let id = model.selection { model.delete(id) }
        }
        .overlay {
            if model.pages.isEmpty {
                Text("No pages yet")
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

struct PreviewArea: View {
    let model: ScanModel

    var body: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)

            if let page = model.selectedPage {
                Image(nsImage: page.image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
                    .padding(28)
                    .opacity(model.isScanning ? 0.4 : 1)
            } else if !model.isScanning {
                ContentUnavailableView {
                    Label("Ready to scan", systemImage: "scanner")
                } description: {
                    Text("Put a page face down on the glass, lined up with the corner arrow, then press Scan (↩).")
                }
            }

            if model.isScanning {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Scanning…")
                }
                .padding(20)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ControlBar: View {
    @Bindable var model: ScanModel

    var body: some View {
        HStack(spacing: 10) {
            Picker("Colour", selection: $model.colour) {
                ForEach(ColourMode.allCases) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .fixedSize()

            Picker("Resolution", selection: $model.resolution) {
                ForEach([150, 300, 600], id: \.self) { Text("\($0) dpi").tag($0) }
            }
            .labelsHidden()
            .fixedSize()

            Picker("Size", selection: $model.paper) {
                ForEach(PaperSize.allCases) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .fixedSize()

            StatusLabel(model: model)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 6)

            if model.isScanning {
                Button("Cancel") { model.cancelScan() }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.large)
            } else {
                Button {
                    model.scan()
                } label: {
                    Label(model.pages.isEmpty ? "Scan" : "Scan Next Page", systemImage: "scanner")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(model.scanner == nil)
            }
        }
        .padding(12)
    }
}

struct StatusLabel: View {
    let model: ScanModel

    var body: some View {
        Group {
            switch model.status {
            case .searching:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Looking for scanner…")
                }
            case .scanning:
                Text("Scanning on \(model.scanner?.displayName ?? "scanner")…")
            case .ready(let message?):
                Text(message)
            case .ready(nil):
                HStack(spacing: 6) {
                    Circle().fill(.green).frame(width: 7, height: 7)
                    Text(model.scanner?.displayName ?? "Scanner")
                }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .lineLimit(2)
    }
}
