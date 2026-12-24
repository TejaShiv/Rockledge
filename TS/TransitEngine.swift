import CoreLocation
import Foundation

// MARK: - One location fix, on demand

/// Asks for a single fix, and asks for permission the first time it is used.
///
/// Deliberately not started at launch and deliberately when-in-use: the only
/// caller is the transit screen, which needs to know where you are at the
/// moment you open it and never otherwise.
@Observable
final class LocationFinder: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var waiting: CheckedContinuation<CLLocationCoordinate2D?, Never>?
    private var deciding: CheckedContinuation<Void, Never>?

    /// Long enough for a cold fix, short enough that the screen is not left
    /// hanging on it. Falling back is a perfectly good answer.
    private let patience: Duration = .seconds(8)

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    /// The fix iOS is already holding, or nil. Never prompts and never asks
    /// for a new one, so it is safe somewhere that must not interrupt — the
    /// home screen may know where you are, but it may not ask.
    var cachedCoordinate: CLLocationCoordinate2D? {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            return manager.location?.coordinate
        default:
            return nil
        }
    }

    var isDenied: Bool {
        let status = manager.authorizationStatus
        return status == .denied || status == .restricted
    }

    /// nil means refused, unavailable, or too slow — all of which mean the
    /// caller should use the home stop.
    func coordinate() async -> CLLocationCoordinate2D? {
        guard !isDenied else { return nil }

        // The permission prompt waits for a person, so it gets no deadline.
        // Timing it out means a moment's hesitation reads as a refusal and
        // the screen says location is off when it is not.
        if manager.authorizationStatus == .notDetermined {
            await withCheckedContinuation { continuation in
                deciding = continuation
                manager.requestWhenInUseAuthorization()
            }
            guard !isDenied else { return nil }
        }

        // The fix itself does get a deadline: that is the part that can hang.
        return await withCheckedContinuation { continuation in
            waiting = continuation
            manager.requestLocation()

            Task { [weak self, patience] in
                try? await Task.sleep(for: patience)
                self?.finish(nil)
            }
        }
    }

    private func finish(_ coordinate: CLLocationCoordinate2D?) {
        guard let waiting else { return }
        self.waiting = nil
        waiting.resume(returning: coordinate)
    }

    private func settle() {
        guard let deciding else { return }
        self.deciding = nil
        deciding.resume()
    }

    // MARK: Delegate

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        // Still on screen, waiting for an answer.
        guard manager.authorizationStatus != .notDetermined else { return }

        settle()
        if isDenied { finish(nil) }
    }

    func locationManager(_ manager: CLLocationManager,
                         didUpdateLocations locations: [CLLocation]) {
        finish(locations.last?.coordinate)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        finish(nil)
    }
}

// MARK: - The transit engine

/// Owns the arrivals shown on the home card and the transit screen.
///
/// Every successful fetch is written to kalla.json, and the last one is read
/// back at launch, so a failed refresh can show real arrivals with an honest
/// timestamp instead of a spinner or a dash.
@Observable
final class Transit {
    /// The nearest stop, or the home stop when location is off. This is what
    /// the home card shows and the only stop that is ever cached.
    private(set) var baseStop: TransitStop?

    /// A stop picked by hand on the transit screen. Deliberately not stored
    /// and not cached: it lasts for one visit and is cleared on the way out.
    private(set) var selectedStop: TransitStop?

    var stop: TransitStop? { selectedStop ?? baseStop }
    /// True when the home stop is either side of what is showing, so the
    /// star reads the same whichever side of the road the pair is named for.
    var isOnHomeStop: Bool {
        stop?.queryIDs.contains(TransitStop.fallback.id) == true
    }

    /// Bus stops around you, nearest first, for the picker.
    private(set) var nearbyStops: [TransitStop] = []

    /// What `nearbyStops` is sorted and measured from, so the distances shown
    /// agree with the order rather than being taken from a different point.
    private(set) var origin: TransitPoint?

    /// Live positions for the routes serving the selected stop. Never cached.
    private(set) var vehicles: [TransitVehicle] = []

    /// The routes that call at the stop being shown. What the map draws, and
    /// what the screen says it is drawing.
    private(set) var servingRoutes: [String] = []

    private(set) var arrivals: [TransitArrival] = []
    private(set) var alerts: [TransitAlert] = []
    private(set) var fetchedAt: Date?

    // MARK: The home card
    //
    // Pinned to the home stop and nothing else. It never asks where you are,
    // so opening the app cannot raise a location prompt.

    private(set) var homeArrivals: [TransitArrival] = []
    private(set) var homeFetchedAt: Date?
    private(set) var homeIsStale = false

    /// True when the fix iOS already has puts you outside the system. The home
    /// stop is real and its buses are really running; they are just a thousand
    /// miles from here, and showing their times as though they were yours is
    /// the one thing this card must not do.
    private(set) var homeOutOfArea = false

    /// The journey the card is actually for.
    static let homeRoutes = ["23", "28"]
    static let homeDestination = "Ruggles"

    private var pollTask: Task<Void, Never>?

    /// Often enough to see a bus move, rarely enough not to cook the battery.
    private let pollEvery: Duration = .seconds(12)

    /// Both sides of a road are separate stops, so a useful list needs room
    /// for pairs. Thirty covers roughly a quarter-mile in Roxbury and every
    /// stop within the search radius somewhere quieter.
    private static let stopsShown = 30

    /// Showing the home stop because location was refused or unavailable.
    private(set) var usedFallback = false

    /// A fix came back fine, but the MBTA has no stop within the search
    /// radius of it — you are outside the system, not missing a location.
    /// Distinct from `usedFallback`, which blames the fix: telling someone
    /// in North Carolina that location is off sends them to Settings to
    /// fix something that is not broken.
    private(set) var outOfArea = false

    /// The last refresh failed and everything on screen is from the one
    /// before it. Not an error state: the screen stays useful.
    private(set) var isStale = false

    private(set) var isLoading = false

    private let finder = LocationFinder()

    init() {
        let cached = Store.document.transit
        baseStop = cached.stop
        arrivals = cached.arrivals
        alerts = cached.alerts
        fetchedAt = cached.fetchedAt
        usedFallback = cached.usedFallback
        isStale = cached.fetchedAt != nil

        reloadFromStore()
    }

    /// Re-reads everything cached, for when the document is replaced wholesale
    /// by an import.
    func reloadFromStore() {
        let dashboard = Store.document.transit
        baseStop = dashboard.stop
        selectedStop = nil
        arrivals = dashboard.arrivals
        alerts = dashboard.alerts
        fetchedAt = dashboard.fetchedAt
        usedFallback = dashboard.usedFallback
        outOfArea = false
        isStale = dashboard.fetchedAt != nil

        let home = Store.document.transitHome
        homeArrivals = home.arrivals
        homeFetchedAt = home.fetchedAt
        homeIsStale = home.fetchedAt != nil
        homeOutOfArea = Self.outOfArea(finder.cachedCoordinate, from: TransitStop.fallback)
    }

    // MARK: The home card

    /// The next 23 and the next 28 towards Ruggles, soonest first.
    ///
    /// With only one of them running, that one shows alone. With neither, it
    /// falls back to whatever else is heading that way, because the journey
    /// matters more than the route number.
    var homeLines: [TransitArrival] {
        Self.homeLines(from: homeArrivals)
    }

    /// Pure, so it can be exercised without the document underneath it: the
    /// tests run inside the app, which fetches real arrivals into the same
    /// slice while they run.
    static func homeLines(from arrivals: [TransitArrival],
                          now: Date = Date()) -> [TransitArrival] {
        let thatWay = arrivals
            .filter { $0.time > now }
            .filter { $0.headsign.localizedCaseInsensitiveContains(homeDestination) }
            .sorted { $0.time < $1.time }

        let preferred = homeRoutes
            .compactMap { route in thatWay.first { $0.route == route } }
            .sorted { $0.time < $1.time }

        return preferred.isEmpty ? Array(thatWay.prefix(2)) : preferred
    }

    /// Reads the home stop and nothing else. Never asks for a location, though
    /// it will use one iOS already has to tell whether the answer is worth
    /// fetching at all.
    func refreshHomeStop() async {
        let stop = TransitStop.fallback
        homeOutOfArea = Self.outOfArea(finder.cachedCoordinate, from: stop)

        // Nowhere near the system: no request to make, and nothing its answer
        // could usefully say.
        guard !homeOutOfArea else { return }

        do {
            homeArrivals = try await MBTA.arrivals(at: stop.queryIDs)
            homeFetchedAt = Date()
            homeIsStale = false

            let snapshot = TransitSnapshot(
                stop: stop, arrivals: homeArrivals, alerts: [],
                fetchedAt: homeFetchedAt, usedFallback: false
            )
            Store.mutate { $0.transitHome = snapshot }
        } catch {
            // Keep the last known times and mark them as old.
            homeIsStale = true
        }
    }

    // MARK: Reading

    /// Far enough from the home stop that no MBTA service reaches you.
    /// Unknown location is not out of area: without a fix the honest answer is
    /// the home stop, which is what this card has always shown.
    static func outOfArea(_ here: CLLocationCoordinate2D?, from stop: TransitStop) -> Bool {
        guard let here else { return false }
        return MBTA.distance(here.latitude, here.longitude,
                             stop.latitude, stop.longitude) > TransitStop.serviceRadiusMetres
    }

    /// Arrivals still in the future. A cached set goes out of date just by
    /// sitting there, and a bus that has already gone is worse than nothing.
    var upcoming: [TransitArrival] {
        let now = Date()
        return arrivals.filter { $0.time > now }
    }

    var next: TransitArrival? { upcoming.first }

    /// Arrivals grouped by where they are actually going, soonest group
    /// first.
    ///
    /// Not by direction_id: that is numbered per route, so route 66's "0" and
    /// route 28's "0" have nothing to do with each other, and a section
    /// headed with the first arrival's destination would misdescribe the
    /// rest. The headsign is the one thing that means the same for everyone.
    var byDestination: [(destination: String, arrivals: [TransitArrival])] {
        Self.grouped(arrivals)
    }

    /// The same grouping, for predictions that are not this screen's stop —
    /// the map's stop panel asks about whichever pin was tapped, and the two
    /// must read identically.
    nonisolated static func grouped(
        _ arrivals: [TransitArrival],
        now: Date = Date()
    ) -> [(destination: String, arrivals: [TransitArrival])] {
        Dictionary(grouping: arrivals.filter { $0.time > now }, by: \.headsign)
            .map { (destination: $0.key, arrivals: $0.value.sorted { $0.time < $1.time }) }
            .sorted { lhs, rhs in
                (lhs.arrivals.first?.time ?? .distantFuture)
                    < (rhs.arrivals.first?.time ?? .distantFuture)
            }
    }

    // MARK: Refreshing

    /// Used by the transit screen. Asks where you are, which is the only
    /// place in the app that does.
    ///
    /// Always goes back to the nearest stop: a stop picked by hand lasts for
    /// one visit, so opening the screen starts from where you actually are.
    func locate() async {
        selectedStop = nil
        await load(locating: true)
    }

    private func load(locating: Bool) async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        var fellBack = false
        var target = baseStop
        outOfArea = false

        if locating {
            if let here = await finder.coordinate() {
                // A move of a few streets changes the answer, so the nearest
                // stop is resolved fresh every time the screen opens.
                async let nearby = try? MBTA.stops(near: here.latitude, here.longitude)
                let found = try? await MBTA.nearestStop(to: here.latitude, here.longitude)
                nearbyStops = await nearby ?? []
                origin = TransitPoint(latitude: here.latitude, longitude: here.longitude)
                sortNearby()

                if let found {
                    finish(stop: found.stop, arrivals: found.arrivals, fallback: false)
                    return
                }
                // A fix, and nothing around it. The home stop is about to go
                // on screen, and it is a thousand miles away: whatever else
                // happens, it must not be labelled as near you.
                if nearbyStops.isEmpty {
                    outOfArea = true
                    fellBack = true
                }
            } else {
                fellBack = true
            }
        }

        if target == nil {
            // Never resolved a stop, so the home stop is the best guess and
            // the screen says as much.
            target = .fallback
            fellBack = true
        }
        guard let target else { return }

        // With no location there is no "near you", so the picker lists what is
        // around the stop being shown instead. The banner says why.
        if nearbyStops.isEmpty {
            nearbyStops = (try? await MBTA.stops(near: target.latitude, target.longitude)) ?? []
            origin = TransitPoint(latitude: target.latitude, longitude: target.longitude)
            sortNearby()
        }

        do {
            let found = try await MBTA.arrivals(at: target.queryIDs)
            finish(stop: target, arrivals: found, fallback: fellBack || usedFallback)
        } catch {
            // Keep whatever is already on screen and mark it as old.
            isStale = true
            if fellBack { usedFallback = true }
        }
    }

    /// The API sorts by its own distance metric, which disagrees with ours by
    /// a metre or two and puts the list out of order against the numbers shown
    /// beside it. Sorting by what is displayed keeps the two honest.
    private func sortNearby() {
        guard let origin else { return }
        nearbyStops.sort {
            MBTA.distance(origin.latitude, origin.longitude, $0.latitude, $0.longitude)
                < MBTA.distance(origin.latitude, origin.longitude, $1.latitude, $1.longitude)
        }
        // Cut the list down only after it is in order, so the cap drops the
        // furthest stops rather than whichever ones the server ranked last.
        nearbyStops = Array(nearbyStops.prefix(Self.stopsShown))
    }

    // MARK: Picking a stop

    /// Shows a stop chosen by hand. Nothing here is cached, so leaving the
    /// screen and coming back lands on the nearest stop again.
    func select(_ stop: TransitStop) async {
        guard stop.id != self.stop?.id else { return }

        selectedStop = stop
        vehicles = []
        servingRoutes = []

        do {
            let found = try await MBTA.arrivals(at: stop.queryIDs)
            arrivals = found
            fetchedAt = Date()
            isStale = false
            await loadRoutes(for: stop)
            await loadAlerts(for: found)
            await loadVehicles()
        } catch {
            isStale = true
        }
    }

    /// The star in the header: straight to the home stop from anywhere.
    func selectHomeStop() async {
        await select(.fallback)
    }

    private func finish(stop: TransitStop, arrivals: [TransitArrival], fallback: Bool) {
        self.baseStop = stop
        self.arrivals = arrivals
        self.usedFallback = fallback
        self.fetchedAt = Date()
        self.isStale = false

        // Only the nearest stop is cached. A hand-picked one must not become
        // what the home card shows next launch.
        persist()
        Task {
            await loadRoutes(for: stop)
            await loadAlerts(for: arrivals)
            await loadVehicles()
        }
    }

    private func loadRoutes(for stop: TransitStop) async {
        servingRoutes = (try? await MBTA.routes(serving: stop.queryIDs)) ?? []
    }

    // MARK: Live buses

    /// Polled rather than streamed, and only while the screen is up.
    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.loadVehicles()
                guard let every = self?.pollEvery else { return }
                try? await Task.sleep(for: every)
            }
        }
    }

    /// Called when the screen goes away or the app leaves the foreground.
    /// Nothing keeps running in the background.
    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func loadVehicles() async {
        // Every route that calls here, not just the ones with something due.
        // A route can be running buses past with no prediction at the stop,
        // and overnight there are no predictions at all.
        guard !servingRoutes.isEmpty else {
            vehicles = []
            return
        }

        if let found = try? await MBTA.vehicles(routes: servingRoutes, matching: arrivals) {
            // A jump every twelve seconds is honest about what is known; an
            // interpolated glide would be inventing positions.
            vehicles = found
        }
    }

    /// Alerts are a second call, so they are fetched after the arrivals are
    /// already on screen rather than holding them up.
    private func loadAlerts(for arrivals: [TransitArrival]) async {
        let routes = Array(Set(arrivals.map(\.route)))
        guard !routes.isEmpty else {
            alerts = []
            persist()
            return
        }

        if let found = try? await MBTA.alerts(routes: routes) {
            alerts = found
            persist()
        }
    }

    /// Writes the nearest stop only. A stop picked by hand is never cached,
    /// so it cannot leak into the home card or survive a relaunch.
    private func persist() {
        guard selectedStop == nil, let baseStop else { return }

        let snapshot = TransitSnapshot(
            stop: baseStop, arrivals: arrivals, alerts: alerts,
            fetchedAt: fetchedAt, usedFallback: usedFallback
        )
        Store.mutate { $0.transit = snapshot }
    }
}
