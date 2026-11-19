// Makes existing scanned PDFs searchable: each page is rendered to an image,
// its text recognised, and the PDF rebuilt with an invisible text layer.

import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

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

    /// A searchable version of the PDF, or nil if it already contains text
    /// (e.g. a statement downloaded from a bank), which would only get worse.
    static func searchableData(for url: URL, dpi: Int = 300) async throws -> Data? {
        let rendered: [Data]? = try await Task.detached(priority: .userInitiated) {
            guard let document = CGPDFDocument(url as CFURL) else { throw Failure.unreadable }
            guard document.isUnlocked else { throw Failure.locked }
            guard document.numberOfPages > 0 else { throw Failure.empty }
            if let text = PDFDocument(url: url)?.string, text.filter(\.isLetter).count >= 50 {
                return nil
            }
            return try (1...document.numberOfPages).map { number in
                guard let page = document.page(at: number),
                      let jpeg = render(page, dpi: dpi)
                else { throw Failure.renderFailed }
                return jpeg
            }
        }.value
        guard let rendered else { return nil }

        var pages: [ScannedPage] = []
        for jpeg in rendered {
            guard var page = ScannedPage(jpeg: jpeg, dpi: dpi) else { throw Failure.renderFailed }
            page.lines = await TextRecognizer.recognize(jpeg: jpeg)
            pages.append(page)
        }
        guard let pdf = PDFBuilder.make(pages) else { throw Failure.renderFailed }
        return pdf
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

    /// Renders one page to a JPEG at the given resolution, honouring page rotation.
    private static func render(_ page: CGPDFPage, dpi: Int) -> Data? {
        let box = page.getBoxRect(.mediaBox)
        let sideways = page.rotationAngle % 180 != 0
        let size = sideways ? CGSize(width: box.height, height: box.width) : box.size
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
        context.concatenate(page.getDrawingTransform(.mediaBox, rect: CGRect(origin: .zero, size: size),
                                                     rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)

        guard let image = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.8,
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
