// Scanned pages, and the PDFs they are written to and read back from.

import AppKit
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Pages

/// Everything needed to write one page to a PDF. Unlike `ScannedPage` it holds no
/// images for display, so it can be handed to a background task.
struct PDFPageSource: Sendable {
    var jpeg: Data
    var dpi: Int
    /// Quarter turns clockwise (0–3) to show the page the right way up.
    var quarterTurns = 0
    var lines: [RecognizedLine]?
}

struct ScannedPage: Identifiable {
    let id = UUID()
    /// The scanner's JPEG, untouched: rotating never re-compresses it.
    let jpeg: Data
    let dpi: Int
    /// Quarter turns clockwise (0–3) to show the page the right way up.
    private(set) var quarterTurns = 0
    private(set) var image: NSImage
    private(set) var thumbnail: NSImage
    /// Text found on the page, positioned for its current rotation; nil until recognition has finished.
    var lines: [RecognizedLine]?

    init?(jpeg: Data, dpi: Int, quarterTurns: Int = 0) {
        let turns = ((quarterTurns % 4) + 4) % 4
        guard let (image, thumbnail) = Self.images(from: Self.oriented(jpeg, quarterTurns: turns)) else { return nil }
        self.jpeg = jpeg
        self.dpi = dpi
        self.quarterTurns = turns
        self.image = image
        self.thumbnail = thumbnail
    }

    init?(_ source: PDFPageSource) {
        self.init(jpeg: source.jpeg, dpi: source.dpi, quarterTurns: source.quarterTurns)
        lines = source.lines
    }

    var source: PDFPageSource {
        PDFPageSource(jpeg: jpeg, dpi: dpi, quarterTurns: quarterTurns, lines: lines)
    }

    var orientation: CGImagePropertyOrientation {
        Self.orientation(quarterTurns: quarterTurns)
    }

    private static func orientation(quarterTurns: Int) -> CGImagePropertyOrientation {
        [.up, .right, .down, .left][quarterTurns]
    }

    /// The JPEG with its orientation tag set, so other apps show it the right way up.
    /// Only the metadata changes; the image data is copied as-is.
    var orientedJPEG: Data {
        Self.oriented(jpeg, quarterTurns: quarterTurns)
    }

    private static func oriented(_ jpeg: Data, quarterTurns: Int) -> Data {
        guard quarterTurns != 0,
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil)
        else { return jpeg }
        let output = NSMutableData()
        let orientation = orientation(quarterTurns: quarterTurns)
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil),
              CGImageDestinationCopyImageSource(destination, source,
                                                [kCGImageDestinationOrientation: orientation.rawValue] as CFDictionary, nil)
        else { return jpeg }
        return output as Data
    }

    mutating func rotate(clockwise: Bool) {
        quarterTurns = (quarterTurns + (clockwise ? 1 : 3)) % 4
        lines = nil   // the text has moved, so it's read again
        if let (image, thumbnail) = Self.images(from: orientedJPEG) {
            self.image = image
            self.thumbnail = thumbnail
        }
    }

    /// Full-size image and sidebar thumbnail, both honouring the JPEG's orientation tag.
    private static func images(from jpeg: Data) -> (NSImage, NSImage)? {
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 360,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary),
              let image = NSImage(data: jpeg)
        else { return nil }
        return (image, NSImage(cgImage: thumb, size: .zero))
    }
}

// MARK: - Writing PDFs

enum PDFBuilder {
    /// Builds a PDF with one page per scan, sized to the real paper size.
    /// The JPEG data is embedded as-is (no re-compression), so files stay small.
    static func make(_ pages: [PDFPageSource]) -> Data? {
        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output as CFMutableData) else { return nil }
        let info = [kCGPDFContextCreator as String: "Scanner"] as CFDictionary
        guard let context = CGContext(consumer: consumer, mediaBox: nil, info) else { return nil }

        for page in pages {
            guard let provider = CGDataProvider(data: page.jpeg as CFData),
                  let image = CGImage(jpegDataProviderSource: provider, decode: nil,
                                      shouldInterpolate: true, intent: .defaultIntent)
            else { continue }
            let pointsPerPixel = 72.0 / Double(page.dpi)
            let imageRect = CGRect(x: 0, y: 0,
                                   width: Double(image.width) * pointsPerPixel,
                                   height: Double(image.height) * pointsPerPixel)
            let sideways = page.quarterTurns % 2 == 1
            let box = sideways ? CGRect(x: 0, y: 0, width: imageRect.height, height: imageRect.width) : imageRect
            let boxData = withUnsafeBytes(of: box) { Data($0) }
            context.beginPDFPage([kCGPDFContextMediaBox as String: boxData] as CFDictionary)
            context.saveGState()
            context.concatenate(turn(imageRect.size, quarterTurns: page.quarterTurns))
            context.draw(image, in: imageRect)
            context.restoreGState()
            if let lines = page.lines {
                drawInvisibleText(lines, pageSize: box.size, in: context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return output as Data
    }

    /// Maps an image of the given size, drawn at the origin, onto a page
    /// that shows it turned clockwise by `quarterTurns` quarter turns.
    private static func turn(_ size: CGSize, quarterTurns: Int) -> CGAffineTransform {
        let (w, h) = (size.width, size.height)
        return switch quarterTurns {
        case 1: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        case 2: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 3: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        default: .identity
        }
    }

    /// Lays recognised text over the image in invisible ink, so the PDF can be
    /// searched, indexed by Spotlight, and its text selected and copied.
    static func drawInvisibleText(_ lines: [RecognizedLine], pageSize: CGSize, in context: CGContext) {
        context.saveGState()
        context.setTextDrawingMode(.invisible)
        for line in lines {
            let rect = CGRect(x: line.box.minX * pageSize.width, y: line.box.minY * pageSize.height,
                              width: line.box.width * pageSize.width, height: line.box.height * pageSize.height)
            guard rect.width > 1, rect.height > 1 else { continue }
            let font = CTFontCreateWithName("Helvetica" as CFString, rect.height * 0.85, nil)
            let string = NSAttributedString(string: line.text,
                                            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            let ctLine = CTLineCreateWithAttributedString(string)
            let width = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
            guard width > 0 else { continue }
            // Stretch each line horizontally so it covers the words it came from. The page
            // itself is scaled, not the text matrix: Core Text positions glyphs by their
            // natural widths regardless, so a scaled text matrix leaves long lines running
            // off the edge of the page, where they can't be found.
            context.saveGState()
            context.translateBy(x: rect.minX, y: rect.minY + rect.height * 0.2)
            context.scaleBy(x: rect.width / width, y: 1)
            context.textMatrix = .identity
            context.textPosition = .zero
            CTLineDraw(ctLine, context)
            context.restoreGState()
        }
        context.restoreGState()
    }
}

// MARK: - Reading PDFs

/// Reads a scanned PDF back into pages, so more can be added to it.
///
/// Only PDFs whose every page is a single full-page JPEG are accepted, which is what
/// this app (and most scanning software) writes. The JPEGs are lifted out untouched,
/// so opening and re-saving a document never degrades it. Anything else is refused
/// rather than flattened into pictures.
enum PDFImporter {
    enum Failure: LocalizedError {
        case unreadable, locked, notAScan

        var errorDescription: String? {
            switch self {
            case .unreadable: "It isn't a readable PDF."
            case .locked: "It's password-protected."
            case .notAScan: "It isn't a scanned document, so pages can't be added to it."
            }
        }
    }

    static func pages(from url: URL) throws -> [PDFPageSource] {
        guard let document = CGPDFDocument(url as CFURL) else { throw Failure.unreadable }
        guard document.isUnlocked else { throw Failure.locked }
        guard document.numberOfPages > 0 else { throw Failure.notAScan }
        return try (1...document.numberOfPages).map { number in
            guard let page = document.page(at: number), let source = scan(on: page) else { throw Failure.notAScan }
            return source
        }
    }

    /// The page's JPEG and how it's turned, if the page is nothing but one full-page JPEG.
    static func scan(on page: CGPDFPage) -> PDFPageSource? {
        guard let resources = resources(of: page) else { return nil }
        var xObjects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xObjects), let xObjects,
              CGPDFDictionaryGetCount(xObjects) == 1
        else { return nil }

        var stream: CGPDFStreamRef?
        CGPDFDictionaryApplyBlock(xObjects, { _, object, _ in
            CGPDFObjectGetValue(object, .stream, &stream)
            return true
        }, nil)
        guard let stream, let info = CGPDFStreamGetDictionary(stream) else { return nil }

        var subtype: UnsafePointer<CChar>?
        var pixelWidth: CGPDFInteger = 0
        guard CGPDFDictionaryGetName(info, "Subtype", &subtype), let subtype, String(cString: subtype) == "Image",
              CGPDFDictionaryGetInteger(info, "Width", &pixelWidth), pixelWidth > 0
        else { return nil }

        var format = CGPDFDataFormat.raw
        guard let data = CGPDFStreamCopyData(stream, &format), format == .jpegEncoded else { return nil }

        // Where the image is drawn: it must be drawn once, and fill the page.
        let placements = imagePlacements(on: page)
        guard placements.count == 1, let placement = placements.first else { return nil }
        let box = page.getBoxRect(.mediaBox)
        let drawn = CGRect(x: 0, y: 0, width: 1, height: 1).applying(placement)
        guard abs(drawn.minX - box.minX) < 2, abs(drawn.minY - box.minY) < 2,
              abs(drawn.width - box.width) < 2, abs(drawn.height - box.height) < 2
        else { return nil }

        let turns: Int
        if abs(placement.a) >= abs(placement.b) {
            guard placement.a != 0, (placement.a > 0) == (placement.d > 0) else { return nil }   // mirrored
            turns = placement.a > 0 ? 0 : 2
        } else {
            guard (placement.b > 0) != (placement.c > 0) else { return nil }
            turns = placement.b < 0 ? 1 : 3
        }
        let pointsWide = hypot(placement.a, placement.b)
        guard pointsWide > 0 else { return nil }
        let dpi = Int((Double(pixelWidth) * 72 / pointsWide).rounded())
        guard dpi > 0 else { return nil }
        let rotation = ((Int(page.rotationAngle) / 90) % 4 + 4) % 4
        return PDFPageSource(jpeg: data as Data, dpi: dpi, quarterTurns: (turns + rotation) % 4)
    }

    /// A page's resources, which may be inherited from its parents.
    private static func resources(of page: CGPDFPage) -> CGPDFDictionaryRef? {
        var node = page.dictionary
        for _ in 0..<16 {
            guard let current = node else { return nil }
            var resources: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(current, "Resources", &resources), let resources { return resources }
            var parent: CGPDFDictionaryRef?
            CGPDFDictionaryGetDictionary(current, "Parent", &parent)
            node = parent
        }
        return nil
    }

    private final class Placements {
        var matrix = CGAffineTransform.identity
        var saved: [CGAffineTransform] = []
        var drawn: [CGAffineTransform] = []
    }

    /// The transform in effect each time the page draws an image (or other XObject):
    /// it maps the unit square onto the area of the page the image covers.
    private static func imagePlacements(on page: CGPDFPage) -> [CGAffineTransform] {
        guard let table = CGPDFOperatorTableCreate() else { return [] }
        defer { CGPDFOperatorTableRelease(table) }

        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            let state = Unmanaged<Placements>.fromOpaque(info!).takeUnretainedValue()
            state.saved.append(state.matrix)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            let state = Unmanaged<Placements>.fromOpaque(info!).takeUnretainedValue()
            if let matrix = state.saved.popLast() { state.matrix = matrix }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            let state = Unmanaged<Placements>.fromOpaque(info!).takeUnretainedValue()
            var values = [CGPDFReal](repeating: 0, count: 6)
            for index in (0..<6).reversed() {
                guard CGPDFScannerPopNumber(scanner, &values[index]) else { return }
            }
            let matrix = CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3],
                                           tx: values[4], ty: values[5])
            state.matrix = matrix.concatenating(state.matrix)
        }
        CGPDFOperatorTableSetCallback(table, "Do") { _, info in
            let state = Unmanaged<Placements>.fromOpaque(info!).takeUnretainedValue()
            state.drawn.append(state.matrix)
        }

        let placements = Placements()
        let content = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(content) }
        let scanner = CGPDFScannerCreate(content, table, Unmanaged.passUnretained(placements).toOpaque())
        defer { CGPDFScannerRelease(scanner) }
        guard CGPDFScannerScan(scanner) else { return [] }
        return placements.drawn
    }
}
