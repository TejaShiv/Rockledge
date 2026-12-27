import Foundation
import Network

/// Finds the Mac helper on the local network, so the app stops depending on
/// an address somebody typed.
///
/// A typed address goes stale the moment the Mac moves — a fresh DHCP lease at
/// home, or the Mac hopping onto this phone's own hotspot, both change it
/// without announcing it. Worse, the app cannot tell a stale address from a
/// helper that is switched off: both just time out. The helper publishes
/// itself over Bonjour, so this asks the network where it went.
enum DriftDiscovery {

    /// Must match what the helper registers with dns-sd.
    static let serviceType = "_drift._tcp"

    private static let queue = DispatchQueue(label: "drift.discovery")

    /// One lookup. Returns "host:port", or nil when nothing answered in time.
    ///
    /// Browsing hands back a service name, never an address. The only route
    /// Network offers to the address behind it is to open a connection and
    /// read the resolved path back off it, which is what `resolve` does.
    static func find(timeout: TimeInterval = 4) async -> String? {
        await withCheckedContinuation { continuation in
            let once = Once()
            let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil),
                                    using: NWParameters())

            @Sendable func stop(_ value: String?) {
                guard once.claim() else { return }
                browser.cancel()
                continuation.resume(returning: value)
            }

            browser.browseResultsChangedHandler = { results, _ in
                guard let endpoint = results.first?.endpoint else { return }
                resolve(endpoint) { stop($0) }
            }

            browser.stateUpdateHandler = { state in
                switch state {
                case .failed, .cancelled: stop(nil)
                default: break
                }
            }

            browser.start(queue: queue)
            // Never leave the caller hanging on a network that has nothing
            // to say; the sheet is waiting on this before it can draw.
            queue.asyncAfter(deadline: .now() + timeout) { stop(nil) }
        }
    }

    /// Connects to the advertised endpoint purely to learn its address.
    ///
    /// IPv4 is forced: the result goes straight into a URL, and an IPv6
    /// literal would need brackets and a percent-escaped scope id to survive
    /// that trip.
    private static func resolve(_ endpoint: NWEndpoint,
                                then done: @escaping @Sendable (String?) -> Void) {
        let parameters = NWParameters.tcp
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }

        let connection = NWConnection(to: endpoint, using: parameters)
        let once = Once()

        @Sendable func finish(_ value: String?) {
            guard once.claim() else { return }
            connection.cancel()
            done(value)
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(address(of: connection))
            case .failed, .cancelled: finish(nil)
            default: break
            }
        }

        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 3) { finish(nil) }
    }

    /// "192.168.1.242:8765" from a connection that has resolved.
    private static func address(of connection: NWConnection) -> String? {
        guard case let .hostPort(host, port) = connection.currentPath?.remoteEndpoint else {
            return nil
        }
        switch host {
        case .ipv4(let four):
            return "\(dotted(four)):\(port.rawValue)"
        case .name(let name, _):
            return "\(name):\(port.rawValue)"
        default:
            return nil
        }
    }

    /// IPv4Address prints itself for debugging, not for use, so the four
    /// bytes are read out and joined by hand.
    private static func dotted(_ address: IPv4Address) -> String {
        [UInt8](address.rawValue).map(String.init).joined(separator: ".")
    }

    /// Lets exactly one of several racing paths finish the job: a result, a
    /// failure and a timeout can all arrive, and a continuation may be
    /// resumed only once.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }
}
