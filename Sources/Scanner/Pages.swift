// Talks to network scanners using eSCL (a.k.a. AirScan / Mopria scan):
// plain HTTP + XML, supported by most modern HP, Canon, Epson and Brother devices.
//
//   POST /eSCL/ScanJobs                 -> 201, Location: <job url>
//   GET  <job url>/NextDocument         -> 200 image (503 while still warming up)
//   DELETE <job url>                    -> cancel

import AppKit
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Settings

enum ColourMode: String, CaseIterable, Identifiable, Sendable {
    case colour, greyscale
    var id: String { rawValue }
    var label: String { self == .colour ? "Colour" : "Greyscale" }
    var escl: String { self == .colour ? "RGB24" : "Grayscale8" }
}

enum PaperSize: String, CaseIterable, Identifiable, Sendable {
    case a4, letter, wholeGlass
    var id: String { rawValue }
    var label: String {
        switch self {
        case .a4: "A4"
        case .letter: "US Letter"
        case .wholeGlass: "Whole glass"
        }
    }
    /// Size in 1/300ths of an inch, the unit eSCL uses for scan regions.
    var region: (width: Int, height: Int) {
        switch self {
        case .a4: (2480, 3508)
        case .letter: (2550, 3300)
        case .wholeGlass: (2550, 3508)
        }
    }
}

struct ScanSettings: Sendable {
    var colour: ColourMode
    var dpi: Int
    var paper: PaperSize

    var xml: String {
        let r = paper.region
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <scan:ScanSettings xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm">
          <pwg:Version>2.62</pwg:Version>
          <scan:Intent>Document</scan:Intent>
          <pwg:ScanRegions>
            <pwg:ScanRegion>
              <pwg:ContentRegionUnits>escl:ThreeHundredthsOfInches</pwg:ContentRegionUnits>
              <pwg:XOffset>0</pwg:XOffset>
              <pwg:YOffset>0</pwg:YOffset>
              <pwg:Width>\(r.width)</pwg:Width>
              <pwg:Height>\(r.height)</pwg:Height>
            </pwg:ScanRegion>
          </pwg:ScanRegions>
          <pwg:InputSource>Platen</pwg:InputSource>
          <scan:ColorMode>\(colour.escl)</scan:ColorMode>
          <scan:XResolution>\(dpi)</scan:XResolution>
          <scan:YResolution>\(dpi)</scan:YResolution>
          <pwg:DocumentFormat>image/jpeg</pwg:DocumentFormat>
          <scan:DocumentFormatExt>image/jpeg</scan:DocumentFormatExt>
        </scan:ScanSettings>
        """
    }
}

// MARK: - Client

enum ScanError: LocalizedError {
    case busy
    case http(Int)
    case noJob
    case timedOut
    case badImage

    var errorDescription: String? {
        switch self {
        case .busy: "The scanner is busy. Try again in a moment."
        case .http(let code): "The scanner returned an error (HTTP \(code))."
        case .noJob: "The scanner didn't start the scan."
        case .timedOut: "The scan took too long."
        case .badImage: "The scanner sent an image that couldn't be read."
        }
    }
}

struct ScannerInfo: Equatable, Sendable {
    var name: String
    var baseURL: URL   // e.g. http://HP0123456789AB.local:8080/eSCL

    /// "HP ENVY Photo 7100 series [89ABCD] (1234)" -> "HP ENVY Photo 7100 series"
    var displayName: String {
        name.components(separatedBy: " [").first ?? name
    }
}

struct ESCLClient: Sendable {
    let baseURL: URL

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 300   // high-dpi scans can take a while
        config.timeoutIntervalForResource = 600
        return URLSession(configuration: config)
    }()

    /// Starts a scan and returns the job URL.
    func startJob(_ settings: ScanSettings) async throws -> URL {
        var request = URLRequest(url: baseURL.appendingPathComponent("ScanJobs"))
        request.httpMethod = "POST"
        request.setValue("text/xml", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(settings.xml.utf8)

        let (_, response) = try await Self.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 201: break
        case 503: throw ScanError.busy
        default: throw ScanError.http(status)
        }
        guard let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"),
              let jobURL = URL(string: location, relativeTo: baseURL)?.absoluteURL
        else { throw ScanError.noJob }
        return jobURL
    }

    /// Waits for and downloads the scanned page.
    func fetchPage(job: URL) async throws -> Data {
        let next = job.appendingPathComponent("NextDocument")
        for _ in 0..<120 {
            try Task.checkCancellation()
            let (data, response) = try await Self.session.data(from: next)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200, !data.isEmpty { return data }
            if status == 503 {   // still warming up
                try await Task.sleep(for: .seconds(1))
                continue
            }
            throw ScanError.http(status)
        }
        throw ScanError.timedOut
    }

    func cancel(job: URL) async {
        var request = URLRequest(url: job)
        request.httpMethod = "DELETE"
        _ = try? await Self.session.data(for: request)
    }
}

// MARK: - Discovery (Bonjour _uscan._tcp)

@MainActor
final class ScannerDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var resolving: [NetService] = []
    private let onFound: (ScannerInfo) -> Void

    init(onFound: @escaping (ScannerInfo) -> Void) {
        self.onFound = onFound
        super.init()
    }

    func start() {
        browser.delegate = self
        browser.searchForServices(ofType: "_uscan._tcp.", inDomain: "local.")
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated {
            service.delegate = self
            resolving.append(service)
            service.resolve(withTimeout: 10)
        }
    }

    nonisolated func netServiceDidResolveAddress(_ service: NetService) {
        guard let host = service.hostName, service.port > 0 else { return }
        var path = "eSCL"
        if let txt = service.txtRecordData(),
           let raw = NetService.dictionary(fromTXTRecord: txt)["rs"],
           let rs = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
           !rs.isEmpty {
            path = rs
        }
        let hostName = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard let url = URL(string: "http://\(hostName):\(service.port)/\(path)") else { return }
        let info = ScannerInfo(name: service.name, baseURL: url)
        MainActor.assumeIsolated { onFound(info) }
    }
}

// MARK: - Pages & PDF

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

    init?(jpeg: Data, dpi: Int) {
        guard let (image, thumbnail) = Self.images(from: jpeg) else { return nil }
        self.jpeg = jpeg
        self.dpi = dpi
        self.image = image
        self.thumbnail = thumbnail
    }

    var orientation: CGImagePropertyOrientation {
        [.up, .right, .down, .left][quarterTurns]
    }

    /// The JPEG with its orientation tag set, so other apps show it the right way up.
    /// Only the metadata changes; the image data is copied as-is.
    var orientedJPEG: Data {
        guard quarterTurns != 0,
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil)
        else { return jpeg }
        let output = NSMutableData()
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

enum PDFBuilder {
    /// Builds a PDF with one page per scan, sized to the real paper size.
    /// The JPEG data is embedded as-is (no re-compression), so files stay small.
    static func make(_ pages: [ScannedPage]) -> Data? {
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
    private static func drawInvisibleText(_ lines: [RecognizedLine], pageSize: CGSize, in context: CGContext) {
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
            // Stretch each line horizontally so it covers the words it came from.
            context.textMatrix = CGAffineTransform(scaleX: rect.width / width, y: 1)
            context.textPosition = CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.2)
            CTLineDraw(ctLine, context)
        }
        context.restoreGState()
    }
}
