import Foundation
import MapKit

/// Type-ahead place search, the same completion source Maps uses.
/// Picking a result only moves the map — setting the device location stays a
/// separate, deliberate tap.
@MainActor
@Observable
final class DriftLookup {
    private(set) var results: [MKLocalSearchCompletion] = []
    private(set) var resolving = false

    private let completer = MKLocalSearchCompleter()
    private var delegate: Delegate?

    init() {
        completer.resultTypes = [.address, .pointOfInterest]
        let box = Delegate { [weak self] items in
            self?.results = items
        }
        delegate = box
        completer.delegate = box
    }

    func update(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            results = []
            return
        }
        completer.queryFragment = trimmed
    }

    func clear() {
        results = []
        completer.queryFragment = ""
    }

    /// The region a result covers — a city gets a city-sized box, a cafe a
    /// small one, which is what you want when the map flies there.
    func resolve(_ completion: MKLocalSearchCompletion) async -> MKCoordinateRegion? {
        resolving = true
        defer { resolving = false }
        let request = MKLocalSearch.Request(completion: completion)
        guard let response = try? await MKLocalSearch(request: request).start() else { return nil }
        return response.boundingRegion
    }

    /// Kept off the main class so the delegate callbacks stay simple.
    private final class Delegate: NSObject, MKLocalSearchCompleterDelegate {
        private let onResults: @MainActor ([MKLocalSearchCompletion]) -> Void

        init(onResults: @escaping @MainActor ([MKLocalSearchCompletion]) -> Void) {
            self.onResults = onResults
        }

        func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
            let items = completer.results
            MainActor.assumeIsolated { onResults(items) }
        }

        func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
            MainActor.assumeIsolated { onResults([]) }
        }
    }
}
