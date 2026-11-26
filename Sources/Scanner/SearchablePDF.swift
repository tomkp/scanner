// Makes existing scanned PDFs searchable. Each page that has no text is rendered
// to an image and read; the PDF is then rebuilt from the original pages, exactly as
// they were, with the text laid invisibly on top.

import AppKit
import PDFKit

enum SearchablePDF {
    enum Failure: LocalizedError {
        case unreadable, locked, empty, renderFailed

        var errorDescription: String? {
            switch self {
            case .unreadable: "It isn't a readable PDF."
            case .locked: "It's password-protected."
            case .empty: "It has no pages."
            case .renderFailed: "A page couldn't be rendered."
            }
        }
    }

    /// A page with at least this many letters of real text is left alone.
    private static let enoughLetters = 50

    /// A searchable version of the PDF, or nil if there is nothing to add: it already
    /// contains its text (e.g. a statement downloaded from a bank), or has none to find.
    ///
    /// Pages are copied, not re-compressed, so images and vector artwork keep their
    /// quality. Title and author are carried over; bookmarks, form fields and links are not.
    static func searchableData(
        for url: URL, dpi: Int = 300,
        recognize: @escaping @Sendable (CGImage) async -> [RecognizedLine] = { await TextRecognizer.recognize(image: $0) }
    ) async throws -> Data? {
        try await Task.detached(priority: .userInitiated) { () async throws -> Data? in
            guard let document = CGPDFDocument(url as CFURL) else { throw Failure.unreadable }
            guard document.isUnlocked else { throw Failure.locked }
            guard document.numberOfPages > 0 else { throw Failure.empty }
            let original = PDFDocument(url: url)

            var found: [Int: [RecognizedLine]] = [:]
            for number in 1...document.numberOfPages {
                let existing = letters(in: original?.page(at: number - 1)?.string ?? "")
                if existing >= enoughLetters { continue }
                guard let page = document.page(at: number), let image = render(page, dpi: dpi)
                else { throw Failure.renderFailed }
                let lines = await recognize(image)
                // Skip pages that already carry (most of) what was read, e.g. ones done before.
                let read = lines.reduce(0) { $0 + letters(in: $1.text) }
                if read > 0, existing * 2 < read { found[number] = lines }
            }
            guard !found.isEmpty else { return nil }

            let output = NSMutableData()
            guard let consumer = CGDataConsumer(data: output as CFMutableData),
                  let context = CGContext(consumer: consumer, mediaBox: nil, info(from: original) as CFDictionary)
            else { throw Failure.renderFailed }
            for number in 1...document.numberOfPages {
                guard let page = document.page(at: number) else { throw Failure.renderFailed }
                var box = CGRect(origin: .zero, size: displaySize(of: page))
                context.beginPage(mediaBox: &box)
                context.saveGState()
                context.concatenate(page.getDrawingTransform(.cropBox, rect: box, rotate: 0, preserveAspectRatio: true))
                context.drawPDFPage(page)
                context.restoreGState()
                if let lines = found[number] {
                    PDFBuilder.drawInvisibleText(lines, pageSize: box.size, in: context)
                }
                context.endPage()
            }
            context.closePDF()
            return output as Data
        }.value
    }

    /// Swaps in the new PDF, moving the original to the Bin and keeping the file's dates.
    static func replace(_ url: URL, with data: Data,
                        discardOriginal: (URL) throws -> Void = {
                            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
                        }) throws {
        let fileManager = FileManager.default
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).pdf")
        try data.write(to: temp)
        do {
            try discardOriginal(url)
        } catch {
            try? fileManager.removeItem(at: temp)
            throw error
        }
        try fileManager.moveItem(at: temp, to: url)
        if let attributes {
            let dates = [FileAttributeKey.creationDate, .modificationDate]
                .reduce(into: [FileAttributeKey: Any]()) { $0[$1] = attributes[$1] }
            try? fileManager.setAttributes(dates, ofItemAtPath: url.path)
        }
    }

    private static func letters(in text: String) -> Int {
        text.reduce(0) { $1.isLetter ? $0 + 1 : $0 }
    }

    /// The page's size as displayed, i.e. after its rotation is applied.
    private static func displaySize(of page: CGPDFPage) -> CGSize {
        let box = page.getBoxRect(.cropBox)
        let sideways = page.rotationAngle % 180 != 0
        return sideways ? CGSize(width: box.height, height: box.width) : box.size
    }

    /// Title, author etc. for the new PDF, copied from the original.
    private static func info(from original: PDFDocument?) -> [CFString: Any] {
        var info: [CFString: Any] = [kCGPDFContextCreator: "Scanner"]
        guard let original else { return info }
        let attributes = original.documentAttributes ?? [:]
        let keys: [(PDFDocumentAttribute, CFString)] = [
            (.titleAttribute, kCGPDFContextTitle), (.authorAttribute, kCGPDFContextAuthor),
            (.subjectAttribute, kCGPDFContextSubject), (.creatorAttribute, kCGPDFContextCreator),
            (.keywordsAttribute, kCGPDFContextKeywords),
        ]
        for (attribute, key) in keys {
            if let value = attributes[attribute] { info[key] = value }
        }
        return info
    }

    /// Renders one page to an image at the given resolution, honouring page rotation.
    private static func render(_ page: CGPDFPage, dpi: Int) -> CGImage? {
        let size = displaySize(of: page)
        let scale = CGFloat(dpi) / 72
        let width = Int((size.width * scale).rounded())
        let height = Int((size.height * scale).rounded())
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }

        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.scaleBy(x: scale, y: scale)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size),
                                                     rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context.makeImage()
    }
}
