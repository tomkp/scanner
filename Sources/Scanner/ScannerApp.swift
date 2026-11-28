import AppKit
import SwiftUI

// MARK: - App

@main
struct ScannerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        let model = appDelegate.model
        Window("Scanner", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 760, minHeight: 560)
        }
        .defaultSize(width: 980, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Document") { model.requestNewDocument() }
                    .keyboardShortcut("n")
                    .disabled(model.pages.isEmpty || model.isScanning)
                Button("Open Scan…") { model.chooseScanToOpen() }
                    .keyboardShortcut("o")
                    .disabled(model.isScanning)
                Button("Make PDFs Searchable…") { model.chooseFilesToMakeSearchable() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(model.isConverting)
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save As…") { model.saveAs() }
                    .keyboardShortcut("s")
                    .disabled(model.pages.isEmpty || model.isScanning)
                Button("Export as JPEG…") { model.exportJPEGs() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(model.pages.isEmpty || model.isScanning)
                Divider()
                Button("Show in Finder") { model.showInFinder() }
                    .keyboardShortcut("r", modifiers: [.command, .option])
            }
            CommandMenu("Page") {
                Button("Rotate Left") {
                    if let id = model.selectedPage?.id { model.rotate(id, clockwise: false) }
                }
                .keyboardShortcut("l")
                .disabled(model.selectedPage == nil)
                Button("Rotate Right") {
                    if let id = model.selectedPage?.id { model.rotate(id, clockwise: true) }
                }
                .keyboardShortcut("r")
                .disabled(model.selectedPage == nil)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = ScanModel()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Holds quitting until the document is fully written, so the last scan isn't lost or left unsearchable.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !model.pages.isEmpty else { return .terminateNow }
        Task {
            await model.finishWork()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

// MARK: - Views

struct ContentView: View {
    @Bindable var model: ScanModel

    private var subtitle: String {
        let count = model.pages.count
        guard count > 0 else { return "" }
        let pages = "\(count) page\(count == 1 ? "" : "s")"
        if model.documentURL == nil { return "\(pages) · not saved" }
        return "\(pages) · \(model.isReadingText ? "reading text…" : "searchable")"
    }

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
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem(placement: .principal) {
                NameField(model: model)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    if let id = model.selectedPage?.id { model.rotate(id, clockwise: false) }
                } label: {
                    Label("Rotate Left", systemImage: "rotate.left")
                }
                .help("Rotate the page left (⌘L)")
                .disabled(model.selectedPage == nil)

                Button {
                    if let id = model.selectedPage?.id { model.rotate(id, clockwise: true) }
                } label: {
                    Label("Rotate Right", systemImage: "rotate.right")
                }
                .help("Rotate the page right (⌘R)")
                .disabled(model.selectedPage == nil)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    model.showInFinder()
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .help("Show in Finder")

                Menu {
                    Button("Save As…") { model.saveAs() }
                    Button("Export as JPEG…") { model.exportJPEGs() }
                } label: {
                    Label("Save As", systemImage: "square.and.arrow.down")
                } primaryAction: {
                    model.saveAs()
                }
                .help("Rename or move this document (⌘S)")
                .disabled(model.pages.isEmpty || model.isScanning)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let pdfs = urls.filter { $0.pathExtension.lowercased() == "pdf" }
            guard !pdfs.isEmpty, !model.isConverting else { return false }
            model.makeSearchable(pdfs)
            return true
        }
        .confirmationDialog("Discard the unsaved pages?", isPresented: $model.confirmingNewDocument) {
            Button("Discard", role: .destructive) { model.newDocument() }
        } message: {
            Text("The last autosave failed, so these pages aren't saved anywhere.")
        }
        .task { model.start() }
    }
}

/// The document's file name. Editing it renames the PDF.
struct NameField: View {
    @Bindable var model: ScanModel
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Document name", text: $model.nameDraft,
                  prompt: Text("Name this document (or let Scanner name it)"))
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 220, idealWidth: 360, maxWidth: 420)
            .focused($focused)
            .onSubmit { focused = false }
            .onChange(of: focused) { _, isFocused in
                model.isEditingName = isFocused
                if !isFocused { model.commitName() }
            }
            .help("Rename this document")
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
                    Button("Rotate Left") { model.rotate(page.id, clockwise: false) }
                    Button("Rotate Right") { model.rotate(page.id, clockwise: true) }
                    Divider()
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
                    Text("Put a page face down on the glass, lined up with the corner arrow, then press Scan (↩).\nPages are saved automatically, as one PDF per document, in Documents › Scans.\n\nTo add pages to an earlier scan, open it (⌘O).\nTo make older scanned PDFs searchable, drop them here.")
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
        // Each picker shows what will really be used: the saved choice if this
        // scanner supports it, otherwise the nearest thing it does support.
        let settings = model.settings
        HStack(spacing: 10) {
            if model.scanners.count > 1 {
                Picker("Scanner", selection: $model.selectedScannerName) {
                    ForEach(model.scanners) { Text($0.displayName).tag($0.name) }
                }
                .labelsHidden()
                .fixedSize()
                .help("Which scanner to use")
            }

            if model.availableSources.count > 1 {
                Picker("Source", selection: Binding(get: { settings.source }, set: { model.source = $0 })) {
                    ForEach(model.availableSources) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .help("Scan from the glass or the document feeder")
            }

            Picker("Colour", selection: Binding(get: { settings.colour }, set: { model.colour = $0 })) {
                ForEach(model.availableColours) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .fixedSize()

            Picker("Resolution", selection: Binding(get: { settings.dpi }, set: { model.resolution = $0 })) {
                ForEach(model.availableResolutions, id: \.self) { Text("\($0) dpi").tag($0) }
            }
            .labelsHidden()
            .fixedSize()

            Picker("Size", selection: Binding(get: { model.effectivePaper }, set: { model.paper = $0 })) {
                ForEach(model.availablePapers) { Text($0.label(for: settings.source)).tag($0) }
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
                if !model.pages.isEmpty {
                    Button("Scan New Document") { model.requestNewDocument(thenScan: true) }
                        .controlSize(.large)
                        .help("Finish this document and scan the first page of a new one")
                        .disabled(model.scanner == nil)
                }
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
                Text("Scanning page \(model.pages.count + 1)…")
            case .working(let message):
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(message)
                }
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
