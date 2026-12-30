import Foundation
import CoreLocation

/// Drives device-wide location active through the helper running
/// on the Mac. Nothing here can move the device on its own — iOS gives every
/// app its own CoreLocation feed, so the override has to come from outside.
@Observable
@MainActor
final class Drift {
    private static let hostKey = "driftHost"
    private static let fallbackHost = "192.168.1.242:8765"
    private static let placesKey = "driftPins"
    private static let satelliteKey = "driftSatellite"

    var host: String {
        didSet { UserDefaults.standard.set(host, forKey: Self.hostKey) }
    }

    private(set) var active = false
    private(set) var coord: CLLocationCoordinate2D?
    private(set) var note = ""
    private(set) var reachable = false

    /// Whether the helper currently holds a tunnel to this phone. The helper
    /// answers on its port whether or not it does, so a reply no longer means
    /// a location can be set. Starts true so the controls are not greyed out
    /// before the first reply arrives.
    private(set) var tunnelUp = true

    /// The address Bonjour last found the helper at. Preferred over the typed
    /// one, and left alone until a call actually fails, so a working setup is
    /// never disturbed by a lookup.
    private(set) var discovered: String?

    var busy = false

    /// A place you starred. Tapping one only moves the map — setting the
    /// device location always stays a separate, deliberate tap.
    struct SavedPlace: Identifiable, Codable, Equatable {
        var id = UUID()
        var name: String
        var lat: Double
        var lon: Double

        var coordinate: CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
    }

    private(set) var places: [SavedPlace] = []

    /// Standard or satellite. Those are the only two.
    var satellite: Bool {
        didSet { UserDefaults.standard.set(satellite, forKey: Self.satelliteKey) }
    }

    /// Reuses the same one-shot finder the transit screen uses, so there is
    /// no second permission story. Note that while a drift is live this
    /// returns the spoofed position — that is the point of the drift.
    private let finder = LocationFinder()

    func myLocation() async -> CLLocationCoordinate2D? {
        await finder.coordinate()
    }

    init() {
        host = UserDefaults.standard.string(forKey: Self.hostKey) ?? Self.fallbackHost
        satellite = UserDefaults.standard.bool(forKey: Self.satelliteKey)
        if let data = UserDefaults.standard.data(forKey: Self.placesKey),
           let saved = try? JSONDecoder().decode([SavedPlace].self, from: data) {
            places = saved
        }
    }

    // MARK: - Starred places

    func star(_ target: CLLocationCoordinate2D) async {
        let name = await Self.placeName(for: target)
        places.append(SavedPlace(name: name, lat: target.latitude, lon: target.longitude))
        persistPlaces()
    }

    func remove(_ place: SavedPlace) {
        places.removeAll { $0.id == place.id }
        persistPlaces()
    }

    func rename(_ place: SavedPlace, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = places.firstIndex(where: { $0.id == place.id }) else { return }
        places[index].name = trimmed
        persistPlaces()
    }

    func isStarred(_ target: CLLocationCoordinate2D) -> Bool {
        places.contains { place in
            abs(place.lat - target.latitude) < 0.0005 && abs(place.lon - target.longitude) < 0.0005
        }
    }

    private func persistPlaces() {
        guard let data = try? JSONEncoder().encode(places) else { return }
        UserDefaults.standard.set(data, forKey: Self.placesKey)
    }

    /// Best-effort label. Falls back to coordinates when offline or at sea.
    private static func placeName(for target: CLLocationCoordinate2D) async -> String {
        let location = CLLocation(latitude: target.latitude, longitude: target.longitude)
        if let marks = try? await CLGeocoder().reverseGeocodeLocation(location),
           let mark = marks.first {
            let candidates = [mark.name, mark.locality, mark.administrativeArea, mark.country]
            if let label = candidates.compactMap({ $0 }).first, !label.isEmpty {
                return label
            }
        }
        return String(format: "%.3f, %.3f", target.latitude, target.longitude)
    }

    /// Where calls actually go: whatever Bonjour found, else what you typed.
    var endpoint: String { Self.endpoint(discovered: discovered, typed: host) }

    /// Kept pure so the preference can be checked without a network.
    static func endpoint(discovered: String?, typed: String) -> String {
        guard let discovered, !discovered.isEmpty else { return typed }
        return discovered
    }

    /// What the health tile shows.
    var tileText: String { active ? "on" : "—" }

    var subtitle: String {
        if !reachable { return note.isEmpty ? "daemon unreachable" : note }
        // Before the coordinate, because a drift the helper can no longer
        // reach is not a location you are holding.
        if !tunnelUp { return "phone not reachable" }
        if let coord { return String(format: "%.4f, %.4f", coord.latitude, coord.longitude) }
        return "real location"
    }

    // MARK: - Calls

    func refresh() async {
        await run(timeout: 12) { client in
            let status = try await client.status()
            self.active = status.active
            self.coord = status.coord.map {
                CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon)
            }
            // An older helper sends no tunnel at all; treat that as up, so
            // this stays no worse than before it reported one.
            self.tunnelUp = status.tunnel?.alive ?? true
            self.note = status.device.name
        }
    }

    func set(_ target: CLLocationCoordinate2D) {
        launch { client in
            try await client.set(latitude: target.latitude, longitude: target.longitude)
            self.active = true
            self.coord = target
            self.tunnelUp = true     // it answered, so it had one
            self.note = "moved"
        }
    }

    func clear() {
        launch { client in
            try await client.clear()
            self.active = false
            self.coord = nil
            self.tunnelUp = true
            self.note = "cleared"
        }
    }

    /// Runs the call, and when it fails asks Bonjour whether the helper has
    /// moved, then tries once more at the address it gives back.
    ///
    /// A helper that is genuinely off costs one failed call, one lookup and
    /// one more failed call. That is the price of never having to retype an
    /// address after the Mac takes a new lease or joins a hotspot, and it is
    /// only paid on the failing path.
    private func attempt(_ timeout: TimeInterval,
                         _ body: (Client) async throws -> Void) async throws {
        let first = endpoint
        do {
            try await body(Client(host: first, timeout: timeout))
        } catch {
            guard let found = await DriftDiscovery.find(), found != first else { throw error }
            discovered = found
            try await body(Client(host: found, timeout: timeout))
        }
    }

    private func run(timeout: TimeInterval = 90,
                     _ body: (Client) async throws -> Void) async {
        busy = true
        defer { busy = false }
        do {
            try await attempt(timeout, body)
            reachable = true
        } catch {
            reachable = false
            note = error.localizedDescription
        }
    }

    /// Abandons a request that is going nowhere, instead of holding the
    /// controls until the timeout runs out. A phone that changed networks
    /// mid-request can otherwise sit disabled for a minute and a half.
    func cancelInFlight() {
        inFlight?.cancel()
        inFlight = nil
        busy = false
        note = "cancelled"
    }

    private var inFlight: Task<Void, Never>?

    private func launch(_ body: @escaping (Client) async throws -> Void) {
        inFlight?.cancel()
        inFlight = Task { [weak self] in
            guard let self else { return }
            self.busy = true
            defer { self.busy = false }
            do {
                try await self.attempt(90, body)
                self.reachable = true
            } catch is CancellationError {
                return
            } catch {
                guard (error as NSError).code != NSURLErrorCancelled else { return }
                self.reachable = false
                self.note = error.localizedDescription
            }
        }
    }

    // MARK: - Transport

    struct Status: Decodable {
        struct Device: Decodable { let name: String }
        struct Coord: Decodable { let lat: Double; let lon: Double }
        struct Tunnel: Decodable { let alive: Bool }
        let device: Device
        let active: Bool
        let coord: Coord?
        /// Optional so a helper that predates this field still decodes.
        let tunnel: Tunnel?
        /// Why there is no tunnel, in the helper's words. Separate from the
        /// errors about holding a coordinate.
        let lastStartError: String?

        enum CodingKeys: String, CodingKey {
            case device, active, coord, tunnel
            case lastStartError = "last_start_error"
        }
    }

    struct Client {
        let host: String
        /// Asking how things are should fail fast. Setting a location may
        /// have to wait out a tunnel restart, so it gets room.
        var timeout: TimeInterval = 90

        private var session: URLSession {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = timeout
            config.timeoutIntervalForResource = timeout
            // Fail now rather than queue until the network comes back.
            config.waitsForConnectivity = false
            return URLSession(configuration: config)
        }

        private func url(_ path: String) throws -> URL {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            let withScheme = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
            guard var parts = URLComponents(string: withScheme), parts.host != nil else {
                throw Failure.badHost
            }
            parts.path = path
            guard let url = parts.url else { throw Failure.badHost }
            return url
        }

        @discardableResult
        private func send(_ request: URLRequest) async throws -> Data {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return data }
            guard (200..<300).contains(http.statusCode) else {
                throw Failure.server(Self.explain(data, status: http.statusCode))
            }
            return data
        }

        /// FastAPI puts errors in `detail`, as a string or a list of objects.
        private static func explain(_ data: Data, status: Int) -> String {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let detail = object["detail"] else { return "HTTP \(status)" }
            if let text = detail as? String { return text }
            if let items = detail as? [[String: Any]] {
                let messages = items.compactMap { $0["msg"] as? String }
                if !messages.isEmpty { return messages.joined(separator: "\n") }
            }
            return "HTTP \(status)"
        }

        func status() async throws -> Status {
            let data = try await send(URLRequest(url: try url("/status")))
            return try JSONDecoder().decode(Status.self, from: data)
        }

        func set(latitude: Double, longitude: Double) async throws {
            var request = URLRequest(url: try url("/location"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["lat": latitude, "lon": longitude])
            try await send(request)
        }

        func clear() async throws {
            var request = URLRequest(url: try url("/clear"))
            request.httpMethod = "POST"
            try await send(request)
        }
    }

    enum Failure: LocalizedError {
        case badHost
        case server(String)

        var errorDescription: String? {
            switch self {
            case .badHost: return "bad daemon address"
            case .server(let message): return message
            }
        }
    }
}
