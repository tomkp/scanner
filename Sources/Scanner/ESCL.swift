// Talks to network scanners using eSCL (a.k.a. AirScan / Mopria scan):
// plain HTTP(S) + XML, supported by most modern HP, Canon, Epson and Brother devices.
//
//   GET  /eSCL/ScannerCapabilities      -> 200, XML describing what the scanner can do
//   POST /eSCL/ScanJobs                 -> 201, Location: <job url>
//   GET  <job url>/NextDocument         -> 200 image (503 while still warming up, 404 when done)
//   DELETE <job url>                    -> cancel

import Foundation

// MARK: - Settings

enum ColourMode: String, CaseIterable, Identifiable, Sendable {
    case colour, greyscale
    var id: String { rawValue }
    var label: String { self == .colour ? "Colour" : "Greyscale" }
    var escl: String { self == .colour ? "RGB24" : "Grayscale8" }
}

enum InputSource: String, CaseIterable, Identifiable, Sendable {
    case flatbed, feeder, feederDuplex
    var id: String { rawValue }
    var label: String {
        switch self {
        case .flatbed: "Flatbed"
        case .feeder: "Feeder"
        case .feederDuplex: "Feeder, both sides"
        }
    }
    var usesFeeder: Bool { self != .flatbed }
}

enum PaperSize: String, CaseIterable, Identifiable, Sendable {
    case a4, letter, legal, wholeGlass
    var id: String { rawValue }
    var label: String {
        switch self {
        case .a4: "A4"
        case .letter: "US Letter"
        case .legal: "US Legal"
        case .wholeGlass: "Whole glass"
        }
    }
    /// A feeder has no glass, so there the largest size goes by another name.
    func label(for source: InputSource) -> String {
        self == .wholeGlass && source.usesFeeder ? "Largest" : label
    }

    /// Size in 1/300ths of an inch, the unit eSCL uses for scan regions; nil means "as big as possible".
    var nominal: ScanRegion? {
        switch self {
        case .a4: ScanRegion(width: 2480, height: 3508)
        case .letter: ScanRegion(width: 2550, height: 3300)
        case .legal: ScanRegion(width: 2550, height: 4200)
        case .wholeGlass: nil
        }
    }

    /// The region to ask for, kept within what the scanner says it can do (if known).
    func region(within limit: ScanRegion?) -> ScanRegion {
        guard let nominal else { return limit ?? ScanRegion(width: 2550, height: 3508) }
        guard let limit else { return nominal }
        return ScanRegion(width: min(nominal.width, limit.width), height: min(nominal.height, limit.height))
    }

    /// Whether the paper fits a scanner with the given limits. A4 and Letter are always
    /// offered (trimmed if need be), since every flatbed is roughly that size.
    func fits(_ limit: ScanRegion?) -> Bool {
        guard self == .legal else { return true }
        guard let limit, let nominal else { return false }
        return limit.width >= nominal.width && limit.height >= nominal.height
    }
}

/// Width and height in 1/300ths of an inch.
struct ScanRegion: Equatable, Sendable {
    var width: Int
    var height: Int
}

struct ScanSettings: Equatable, Sendable {
    var colour: ColourMode
    var dpi: Int
    var source: InputSource = .flatbed
    var region: ScanRegion
    /// The eSCL version the scanner reports; echoed back, as some scanners insist on a match.
    var version = "2.62"

    var xml: String {
        let duplex = source == .feederDuplex ? "\n  <scan:Duplex>true</scan:Duplex>" : ""
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <scan:ScanSettings xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm">
          <pwg:Version>\(version)</pwg:Version>
          <scan:Intent>Document</scan:Intent>
          <pwg:ScanRegions>
            <pwg:ScanRegion>
              <pwg:ContentRegionUnits>escl:ThreeHundredthsOfInches</pwg:ContentRegionUnits>
              <pwg:XOffset>0</pwg:XOffset>
              <pwg:YOffset>0</pwg:YOffset>
              <pwg:Width>\(region.width)</pwg:Width>
              <pwg:Height>\(region.height)</pwg:Height>
            </pwg:ScanRegion>
          </pwg:ScanRegions>
          <pwg:InputSource>\(source.usesFeeder ? "Feeder" : "Platen")</pwg:InputSource>
          <scan:ColorMode>\(colour.escl)</scan:ColorMode>
          <scan:XResolution>\(dpi)</scan:XResolution>
          <scan:YResolution>\(dpi)</scan:YResolution>
          <pwg:DocumentFormat>image/jpeg</pwg:DocumentFormat>
          <scan:DocumentFormatExt>image/jpeg</scan:DocumentFormatExt>\(duplex)
        </scan:ScanSettings>
        """
    }
}

// MARK: - Capabilities

/// What a scanner says it can do (GET /eSCL/ScannerCapabilities).
struct ScannerCapabilities: Equatable, Sendable {
    struct Source: Equatable, Sendable {
        /// Largest scan region, in 1/300ths of an inch.
        var maxWidth = 0
        var maxHeight = 0
        var resolutions: [Int] = []
        var colourModes: Set<String> = []
        var formats: Set<String> = []

        var limit: ScanRegion? {
            maxWidth > 0 && maxHeight > 0 ? ScanRegion(width: maxWidth, height: maxHeight) : nil
        }
    }

    var version: String?
    var makeAndModel: String?
    var platen: Source?
    var feeder: Source?
    var feederDuplex: Source?

    init(version: String? = nil, makeAndModel: String? = nil,
         platen: Source? = nil, feeder: Source? = nil, feederDuplex: Source? = nil) {
        self.version = version
        self.makeAndModel = makeAndModel
        self.platen = platen
        self.feeder = feeder
        self.feederDuplex = feederDuplex
    }

    init?(xml: Data) {
        let reader = CapabilitiesReader()
        let parser = XMLParser(data: xml)
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        guard parser.parse(), reader.sawRoot else { return nil }
        self = reader.result
    }

    /// The input sources this scanner has, flatbed first.
    var sources: [InputSource] {
        var sources: [InputSource] = []
        if platen != nil { sources.append(.flatbed) }
        if feeder != nil { sources.append(.feeder) }
        if feederDuplex != nil { sources.append(.feederDuplex) }
        return sources.isEmpty ? [.flatbed] : sources
    }

    func source(_ input: InputSource) -> Source? {
        switch input {
        case .flatbed: platen
        case .feeder: feeder
        case .feederDuplex: feederDuplex ?? feeder
        }
    }
}

private final class CapabilitiesReader: NSObject, XMLParserDelegate {
    var result = ScannerCapabilities()
    var sawRoot = false

    private var path: [String] = []
    private var text = ""
    private var source: ScannerCapabilities.Source?
    private var range: (min: Int?, max: Int?) = (nil, nil)
    private var duplexOption = false

    private static let sourceElements = ["PlatenInputCaps", "AdfSimplexInputCaps", "AdfDuplexInputCaps"]
    private static let commonResolutions = [75, 100, 150, 200, 300, 400, 600, 1200]

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        if path.isEmpty { sawRoot = name == "ScannerCapabilities" }
        path.append(name)
        text = ""
        if Self.sourceElements.contains(name) { source = .init() }
        if name == "XResolutionRange" { range = (nil, nil) }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parent = path.dropLast().last
        path.removeLast()
        text = ""

        switch name {
        case "Version" where path.count == 1: result.version = value
        case "MakeAndModel" where path.count == 1: result.makeAndModel = value
        case "AdfOption" where value == "Duplex": duplexOption = true
        case "PlatenInputCaps": result.platen = source; source = nil
        case "AdfSimplexInputCaps": result.feeder = source; source = nil
        case "AdfDuplexInputCaps": result.feederDuplex = source; source = nil
        case "MaxWidth": if let n = Int(value) { source?.maxWidth = n }
        case "MaxHeight": if let n = Int(value) { source?.maxHeight = n }
        case "XResolution" where parent == "DiscreteResolution":
            if let n = Int(value), source?.resolutions.contains(n) == false { source?.resolutions.append(n) }
        case "Min" where parent == "XResolutionRange": range.min = Int(value)
        case "Max" where parent == "XResolutionRange": range.max = Int(value)
        case "XResolutionRange":
            if let min = range.min, let max = range.max {
                for n in Self.commonResolutions where n >= min && n <= max && source?.resolutions.contains(n) == false {
                    source?.resolutions.append(n)
                }
            }
        case "ColorMode": source?.colourModes.insert(value)
        case "DocumentFormat", "DocumentFormatExt": source?.formats.insert(value)
        case "ScannerCapabilities":
            // Some scanners only say "Duplex" as a feeder option, without separate limits.
            if duplexOption, result.feederDuplex == nil { result.feederDuplex = result.feeder }
        default: break
        }
    }
}

// MARK: - Client

enum ScanError: LocalizedError, Equatable {
    case busy
    case http(Int)
    case noJob
    case timedOut
    case badImage
    case feederEmpty
    case noCapabilities

    var errorDescription: String? {
        switch self {
        case .busy: "The scanner is busy. Try again in a moment."
        case .http(let code): "The scanner returned an error (HTTP \(code))."
        case .noJob: "The scanner didn't start the scan."
        case .timedOut: "The scan took too long."
        case .badImage: "The scanner sent an image that couldn't be read."
        case .feederEmpty: "There's no paper in the feeder."
        case .noCapabilities: "The scanner didn't say what it can do."
        }
    }
}

/// A scanner on the network. Most advertise themselves twice, over HTTP and HTTPS.
struct ScannerInfo: Equatable, Identifiable, Sendable {
    var name: String
    var secureURL: URL?   // e.g. https://HP0123456789AB.local:443/eSCL
    var plainURL: URL?    // e.g. http://HP0123456789AB.local:8080/eSCL

    var id: String { name }

    /// "HP ENVY Photo 7100 series [89ABCD] (1234)" -> "HP ENVY Photo 7100 series"
    var displayName: String {
        name.components(separatedBy: " [").first ?? name
    }

    /// Addresses to try, encrypted first.
    var candidates: [URL] {
        [secureURL, plainURL].compactMap { $0 }
    }

    init(name: String, secureURL: URL? = nil, plainURL: URL? = nil) {
        self.name = name
        self.secureURL = secureURL
        self.plainURL = plainURL
    }

    init(name: String, url: URL) {
        self.init(name: name)
        if url.scheme == "https" { secureURL = url } else { plainURL = url }
    }
}

struct ESCLClient: Sendable {
    let baseURL: URL

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 300   // high-dpi scans can take a while
        config.timeoutIntervalForResource = 600
        return URLSession(configuration: config, delegate: LocalTrust(), delegateQueue: nil)
    }()

    /// Asks the scanner what it supports.
    func capabilities() async throws -> ScannerCapabilities {
        var request = URLRequest(url: baseURL.appendingPathComponent("ScannerCapabilities"))
        request.timeoutInterval = 6
        let (data, response) = try await Self.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw ScanError.http(status) }
        guard let capabilities = ScannerCapabilities(xml: data) else { throw ScanError.noCapabilities }
        return capabilities
    }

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
        case 409 where settings.source.usesFeeder: throw ScanError.feederEmpty
        default: throw ScanError.http(status)
        }
        guard let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"),
              let jobURL = Self.jobURL(location: location, baseURL: baseURL)
        else { throw ScanError.noJob }
        return jobURL
    }

    /// The job's address, taking only the path from the scanner's Location header: some
    /// scanners put an unreachable host, an IP address or the wrong scheme in it.
    static func jobURL(location: String, baseURL: URL) -> URL? {
        guard let resolved = URL(string: location, relativeTo: baseURL)?.absoluteURL,
              var job = URLComponents(url: resolved, resolvingAgainstBaseURL: false),
              let base = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        else { return nil }
        job.scheme = base.scheme
        job.host = base.host
        job.port = base.port
        return job.url
    }

    /// Waits for and downloads the next scanned page; nil once the job has no more pages.
    func nextPage(job: URL) async throws -> Data? {
        let next = job.appendingPathComponent("NextDocument")
        for _ in 0..<120 {
            try Task.checkCancellation()
            let (data, response) = try await Self.session.data(from: next)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200 where !data.isEmpty:
                return data
            case 404, 410:   // the job has finished
                return nil
            case 503:        // still warming up
                try await Task.sleep(for: .seconds(1))
            default:
                throw ScanError.http(status)
            }
        }
        throw ScanError.timedOut
    }

    func cancel(job: URL) async {
        var request = URLRequest(url: job)
        request.httpMethod = "DELETE"
        _ = try? await Self.session.data(for: request)
    }
}

/// Scanners serve HTTPS with a certificate they sign themselves, so it can never be
/// verified against a certificate authority. This session only ever talks to devices
/// found by Bonjour on the local network, and accepts their certificates: that keeps
/// scans private from anyone listening on the network, which plain HTTP doesn't.
private final class LocalTrust: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust
        else { return (.performDefaultHandling, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }
}
