// Finds eSCL scanners on the local network with Bonjour: `_uscan._tcp` (HTTP)
// and `_uscans._tcp` (HTTPS).

import Foundation
import Network
import dnssd

/// One advertised way of reaching a scanner.
struct DiscoveredService: Equatable, Sendable {
    var name: String
    var url: URL
    var secure: Bool
}

@MainActor
final class ScannerDiscovery {
    private struct Key: Hashable {
        var name: String
        var type: String
        var domain: String
    }

    private static let types = ["_uscan._tcp", "_uscans._tcp"]

    private var browsers: [NWBrowser] = []
    private var resolvers: [Key: ServiceResolver] = [:]
    private var resolved: [Key: DiscoveredService] = [:]
    private let onChange: ([DiscoveredService]) -> Void

    /// `onChange` is called with every service currently on the network, each time that changes.
    init(onChange: @escaping ([DiscoveredService]) -> Void) {
        self.onChange = onChange
    }

    func start() {
        guard browsers.isEmpty else { return }
        for type in Self.types {
            let browser = NWBrowser(for: .bonjour(type: type, domain: "local."), using: NWParameters())
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                MainActor.assumeIsolated { self?.update(type: type, results: results) }
            }
            browser.start(queue: .main)
            browsers.append(browser)
        }
    }

    private func update(type: String, results: Set<NWBrowser.Result>) {
        var present: Set<Key> = []
        for result in results {
            guard case let .service(name, _, domain, _) = result.endpoint else { continue }
            present.insert(Key(name: name, type: type, domain: domain))
        }

        // Scanners that have gone away.
        var changed = false
        for key in Set(resolvers.keys).union(resolved.keys) where key.type == type && !present.contains(key) {
            resolvers[key] = nil
            if resolved.removeValue(forKey: key) != nil { changed = true }
        }
        // New ones: look up their host name and port.
        for key in present where resolvers[key] == nil && resolved[key] == nil {
            resolvers[key] = ServiceResolver(name: key.name, type: key.type, domain: key.domain) { [weak self] target in
                self?.didResolve(key, target)
            }
        }
        if changed { publish() }
    }

    private func didResolve(_ key: Key, _ target: ServiceResolver.Target?) {
        guard resolvers[key] != nil else { return }   // went away while resolving
        resolvers[key] = nil
        let secure = key.type == "_uscans._tcp"
        guard let target,
              let url = Self.url(host: target.host, port: target.port, path: target.path, secure: secure)
        else { return }
        resolved[key] = DiscoveredService(name: key.name, url: url, secure: secure)
        publish()
    }

    private func publish() {
        onChange(resolved.values.sorted { ($0.name, $0.url.absoluteString) < ($1.name, $1.url.absoluteString) })
    }

    /// The scanner's eSCL address. `path` is the service's "rs" TXT value, "eSCL" on nearly every device.
    nonisolated static func url(host: String, port: UInt16, path: String?, secure: Bool) -> URL? {
        let host = host.hasSuffix(".") ? String(host.dropLast()) : host
        let root = path?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) ?? ""
        guard !host.isEmpty, port > 0 else { return nil }
        return URL(string: "\(secure ? "https" : "http")://\(host):\(port)/\(root.isEmpty ? "eSCL" : root)")
    }
}

/// Resolves one Bonjour service to a host name and port. A host name (rather than
/// the IP address `NWConnection` would give) keeps working when the address changes,
/// and avoids IPv6 link-local addresses, which can't be written in a URL reliably.
private final class ServiceResolver {
    struct Target {
        var host: String
        var port: UInt16
        var path: String?
    }

    private var ref: DNSServiceRef?
    private let completion: (Target?) -> Void

    init?(name: String, type: String, domain: String, completion: @escaping (Target?) -> Void) {
        self.completion = completion
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: DNSServiceResolveReply = { _, _, _, error, _, host, port, txtLength, txt, context in
            guard let context else { return }
            let resolver = Unmanaged<ServiceResolver>.fromOpaque(context).takeUnretainedValue()
            guard error == kDNSServiceErr_NoError, let host else {
                resolver.finish(nil)
                return
            }
            var path: String?
            var length: UInt8 = 0
            if let txt, let value = TXTRecordGetValuePtr(txtLength, txt, "rs", &length), length > 0 {
                path = String(decoding: UnsafeRawBufferPointer(start: value, count: Int(length)), as: UTF8.self)
            }
            resolver.finish(Target(host: String(cString: host), port: UInt16(bigEndian: port), path: path))
        }
        guard DNSServiceResolve(&ref, 0, 0, name, type, domain, callback, context) == kDNSServiceErr_NoError,
              let ref
        else { return nil }
        DNSServiceSetDispatchQueue(ref, .main)
    }

    deinit { stop() }

    private func stop() {
        if let ref { DNSServiceRefDeallocate(ref) }
        ref = nil
    }

    private func finish(_ target: Target?) {
        guard ref != nil else { return }
        stop()
        completion(target)
    }
}
