import SwiftUI
import MapKit

private let defaultCentre = CLLocationCoordinate2D(latitude: 42.3601, longitude: -71.0589)
private let defaultSpan = MKCoordinateSpan(latitudeDelta: 0.09, longitudeDelta: 0.09)

// MARK: - Sheet

struct DriftSheet: View {
    let drift: Drift
    @Environment(\.dismiss) private var dismiss

    @State private var camera: MapCameraPosition = .region(
        MKCoordinateRegion(center: defaultCentre, span: defaultSpan)
    )
    @State private var centre = defaultCentre
    @State private var editingHost = false
    @State private var fullScreen = false
    @State private var centred = false

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Palette.inkLow, Palette.ink],
                startPoint: .topTrailing,
                endPoint: .bottomLeading
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                SheetHeader(title: "location") {
                    Task { await drift.refresh() }
                } onClose: {
                    dismiss()
                }

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        mapBlock
                            .padding(.top, 16)
                            .padding(.horizontal, 20)

                        DriftReadout(drift: drift, centre: centre)
                            .padding(.top, 16)

                        DriftControls(drift: drift, centre: centre, showStar: true)
                            .padding(.top, 18)
                            .padding(.horizontal, 24)

                        DriftPins(drift: drift, camera: $camera, centre: $centre)
                            .padding(.top, 20)
                            .padding(.horizontal, 20)

                        hostField
                            .padding(.top, 20)
                            .padding(.horizontal, 24)
                            .padding(.bottom, 28)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .fontDesign(.rounded)
        .task {
            await drift.refresh()
            guard !centred else { return }
            centred = true
            if let mine = await drift.myLocation() {
                camera = .region(MKCoordinateRegion(center: mine, span: defaultSpan))
                centre = mine
            }
        }
        .fullScreenCover(isPresented: $fullScreen) {
            DriftFullMap(drift: drift, camera: $camera, centre: $centre)
        }
    }

    private var mapBlock: some View {
        DriftCanvas(drift: drift, camera: $camera, centre: $centre)
            .frame(height: 290)
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .strokeBorder(Palette.bone.opacity(0.08), lineWidth: 1)
            }
            .overlay(alignment: .topTrailing) {
                DriftButton(icon: "arrow.up.left.and.arrow.down.right", label: "Expand the map") {
                    fullScreen = true
                }
                .padding(12)
            }
    }

    @ViewBuilder
    private var hostField: some View {
        if editingHost {
            TextField("host:port", text: Binding(get: { drift.host }, set: { drift.host = $0 }))
                .font(.system(size: 11, weight: .bold).monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .multilineTextAlignment(.center)
                .foregroundStyle(Palette.bone.opacity(0.7))
                .padding(.vertical, 10)
                .background(Palette.steel, in: Capsule())
                .onSubmit {
                    editingHost = false
                    Task { await drift.refresh() }
                }
        } else {
            Button { editingHost = true } label: {
                // The address in use, which may be one Bonjour found rather
                // than the one typed. Tapping still edits the typed fallback.
                Text(drift.endpoint)
                    .font(.system(size: 9, weight: .black).monospaced())
                    .tracking(1.1)
                    .foregroundStyle(Palette.bone.opacity(0.25))
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - Full screen (setting a location, nothing else)

struct DriftFullMap: View {
    let drift: Drift
    @Binding var camera: MapCameraPosition
    @Binding var centre: CLLocationCoordinate2D
    @Environment(\.dismiss) private var dismiss

    @State private var search = DriftLookup()
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        ZStack(alignment: .bottom) {
            // `bleed` lets the map run under the notch while every control
            // below stays inside the safe area, where a thumb can reach it.
            DriftCanvas(drift: drift, camera: $camera, centre: $centre,
                         bleed: true, buttonTopInset: 56)

            VStack(spacing: 14) {
                DriftReadout(drift: drift, centre: centre)
                DriftControls(drift: drift, centre: centre, showStar: false)
            }
            .padding(.vertical, 18)
            .padding(.horizontal, 22)
            .background {
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .fill(Palette.ink.opacity(0.93))
                    .overlay {
                        RoundedRectangle(cornerRadius: 30, style: .continuous)
                            .strokeBorder(Palette.bone.opacity(0.08), lineWidth: 1)
                    }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
        .overlay(alignment: .top) { searchBar }
        .preferredColorScheme(.dark)
        .fontDesign(.rounded)
    }

    private var searchBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                        .font(.system(size: 11, weight: .black))
                        .foregroundStyle(Palette.bone.opacity(0.4))

                    TextField("search a place", text: $query)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Palette.bone)
                        .autocorrectionDisabled()
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .onChange(of: query) { _, text in search.update(text) }

                    if !query.isEmpty {
                        Button {
                            query = ""
                            search.clear()
                        } label: {
                            Image(systemName: "xmark.circle.fill").accessibilityLabel("Clear search")
                                .font(.system(size: 13))
                                .foregroundStyle(Palette.bone.opacity(0.35))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 42)
                .background(Palette.steel.opacity(0.95), in: Capsule())

                DriftButton(icon: "arrow.down.right.and.arrow.up.left", label: "Shrink the map") {
                    dismiss()
                }
            }

            if !search.results.isEmpty {
                resultList
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
    }

    private var resultList: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 0) {
                ForEach(Array(search.results.enumerated()), id: \.offset) { _, item in
                    Button {
                        Shared.haptics.soft()
                        pick(item)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.system(size: 13, weight: .black))
                                .foregroundStyle(Palette.bone.opacity(0.9))
                            if !item.subtitle.isEmpty {
                                Text(item.subtitle)
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(Palette.bone.opacity(0.4))
                            }
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                    }
                    .buttonStyle(.plain)

                    Divider().overlay(Palette.bone.opacity(0.06))
                }
            }
        }
        .frame(maxHeight: 260)
        .background(Palette.ink.opacity(0.95), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Palette.bone.opacity(0.08), lineWidth: 1)
        }
    }

    /// Moves the map to the result. Never sets the device location.
    private func pick(_ item: MKLocalSearchCompletion) {
        searchFocused = false
        Task {
            guard let region = await search.resolve(item) else { return }
            withAnimation(.easeInOut(duration: 0.4)) {
                camera = .region(region)
            }
            centre = region.center
            query = item.title
            search.clear()
        }
    }
}

// MARK: - Map

/// Standard or satellite. `mapStyle` takes a concrete type, so the two
/// branches cannot be folded into a ternary.
private struct MapStyleToggle: ViewModifier {
    let satellite: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if satellite {
            content.mapStyle(.imagery(elevation: .flat))
        } else {
            content.mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
        }
    }
}

private struct DriftCanvas: View {
    let drift: Drift
    @Binding var camera: MapCameraPosition
    @Binding var centre: CLLocationCoordinate2D
    var bleed = false
    var buttonTopInset: CGFloat = 0

    @State private var locating = false

    var body: some View {
        ZStack {
            Map(position: $camera) { UserAnnotation() }
                .modifier(MapStyleToggle(satellite: drift.satellite))
                .onMapCameraChange(frequency: .continuous) { context in
                    centre = context.camera.centerCoordinate
                }
                .ignoresSafeArea(bleed ? .all : [])

            // Fixed pin: the map moves under it, so whatever sits beneath the
            // point is what gets sent.
            VStack(spacing: 0) {
                Image(systemName: "mappin").accessibilityHidden(true)
                    .font(.system(size: 26, weight: .black))
                    .foregroundStyle(drift.active ? Palette.redHot : Palette.bone)
                    .shadow(color: .black.opacity(0.8), radius: 3, y: 1)
                Circle()
                    .fill(Palette.redHot)
                    .frame(width: 5, height: 5)
            }
            .offset(y: -13)
            .allowsHitTesting(false)
        }
        .overlay(alignment: .topLeading) {
            VStack(spacing: 8) {
                DriftButton(icon: drift.satellite ? "globe.americas.fill" : "map.fill",
                            label: drift.satellite ? "Switch to map view" : "Switch to satellite view") {
                    drift.satellite.toggle()
                }
                DriftButton(icon: "location.fill", label: "Centre on my location", busy: locating) {
                    goToMyLocation()
                }
            }
            .padding(12)
            .padding(.top, buttonTopInset)
        }
    }

    private func goToMyLocation() {
        guard !locating else { return }
        locating = true
        Task {
            defer { locating = false }
            guard let mine = await drift.myLocation() else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                camera = .region(MKCoordinateRegion(center: mine, span: defaultSpan))
            }
            centre = mine
        }
    }
}

// MARK: - Shared pieces

private struct DriftButton: View {
    let icon: String
    let label: String
    var busy: Bool = false
    let action: () -> Void

    var body: some View {
        Button {
            Shared.haptics.soft()
            action()
        } label: {
            Image(systemName: icon)
                .accessibilityLabel(label)
                .font(.system(size: 12, weight: .black))
                .frame(width: 36, height: 36)
                .foregroundStyle(Palette.bone.opacity(busy ? 0.3 : 0.75))
                .background(Circle().fill(Palette.steel.opacity(0.95)))
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}

private struct DriftReadout: View {
    let drift: Drift
    let centre: CLLocationCoordinate2D

    var body: some View {
        VStack(spacing: 5) {
            Text(String(format: "%.5f, %.5f", centre.latitude, centre.longitude))
                .font(.system(size: 20, weight: .black).monospacedDigit())
                .foregroundStyle(Palette.bone)

            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 5, height: 5)
                Text(drift.subtitle)
                    .font(.system(size: 9, weight: .black))
                    .tracking(1.3)
                    .lineLimit(1)
                    .foregroundStyle(Palette.bone.opacity(0.4))
            }
        }
    }

    private var tint: Color {
        // A helper with no tunnel is as good as unreachable for anything you
        // might do from here, so it reads the same.
        if !drift.reachable || !drift.tunnelUp { return Palette.bone.opacity(0.25) }
        return drift.active ? Palette.redHot : Palette.bone.opacity(0.45)
    }
}

private struct DriftControls: View {
    let drift: Drift
    let centre: CLLocationCoordinate2D
    let showStar: Bool

    private var starred: Bool { drift.isStarred(centre) }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                Shared.haptics.soft()
                drift.clear()
            } label: {
                Text("clear")
                    .font(.system(size: 12, weight: .black))
                    .tracking(1.4)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .foregroundStyle(Palette.bone.opacity(drift.busy ? 0.25 : 0.65))
                    .background(Palette.steel, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(drift.busy)

            // Stays live while busy, as the way out of a request that is
            // going nowhere. Without it a phone that changed networks
            // mid-request leaves the controls dead for a minute and a half.
            Button {
                Shared.haptics.soft()
                if drift.busy {
                    drift.cancelInFlight()
                } else {
                    drift.set(centre)
                }
            } label: {
                Text(drift.busy ? "cancel" : "set")
                    .font(.system(size: 12, weight: .black))
                    .tracking(1.4)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .foregroundStyle(Palette.bone)
                    .background(drift.busy ? Palette.steel : Palette.red, in: Capsule())
                    .shadow(color: Palette.red.opacity(drift.busy ? 0 : 0.5), radius: 18)
            }
            .buttonStyle(.plain)

            if showStar {
                // Starring only remembers the spot. It never moves the device.
                Button {
                    Shared.haptics.soft()
                    let target = centre
                    if let existing = drift.places.first(where: {
                        abs($0.lat - target.latitude) < 0.0005 && abs($0.lon - target.longitude) < 0.0005
                    }) {
                        drift.remove(existing)
                    } else {
                        Task { await drift.star(target) }
                    }
                } label: {
                    Image(systemName: starred ? "star.fill" : "star").accessibilityHidden(true)
                        .font(.system(size: 14, weight: .black))
                        .frame(width: 50, height: 50)
                        .foregroundStyle(starred ? Palette.redHot : Palette.bone.opacity(0.55))
                        .background(Circle().fill(Palette.steel))
                }
                .buttonStyle(.plain)
            }
        }
        .animation(.easeOut(duration: 0.15), value: drift.busy)
    }
}

// MARK: - Starred places: one per row

private struct DriftPins: View {
    let drift: Drift
    @Binding var camera: MapCameraPosition
    @Binding var centre: CLLocationCoordinate2D

    @State private var renaming: Drift.SavedPlace?
    @State private var draft = ""

    var body: some View {
        VStack(spacing: 0) {
            if drift.places.isEmpty {
                Text("star a spot to keep it")
                    .font(.system(size: 8, weight: .black))
                    .tracking(1.2)
                    .foregroundStyle(Palette.bone.opacity(0.2))
                    .padding(.vertical, 10)
            } else {
                ForEach(Array(drift.places.enumerated()), id: \.element.id) { index, place in
                    row(place)
                    if index < drift.places.count - 1 {
                        Divider().overlay(Palette.bone.opacity(0.06))
                    }
                }
            }
        }
        .background(Palette.steel.opacity(0.4), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .alert("Rename", isPresented: Binding(
            get: { renaming != nil },
            set: { if !$0 { renaming = nil } }
        )) {
            TextField("name", text: $draft)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Save") {
                if let place = renaming { drift.rename(place, to: draft) }
                renaming = nil
            }
        }
    }

    private func row(_ place: Drift.SavedPlace) -> some View {
        HStack(spacing: 10) {
            Button {
                Shared.haptics.soft()
                // Moves the map only — you still have to hit set.
                withAnimation(.easeInOut(duration: 0.35)) {
                    camera = .region(MKCoordinateRegion(center: place.coordinate, span: defaultSpan))
                }
                centre = place.coordinate
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.name)
                        .font(.system(size: 13, weight: .black))
                        .lineLimit(1)
                        .foregroundStyle(Palette.bone.opacity(0.9))
                    Text(String(format: "%.4f, %.4f", place.lat, place.lon))
                        .font(.system(size: 9, weight: .black).monospacedDigit())
                        .tracking(1.0)
                        .foregroundStyle(Palette.bone.opacity(0.35))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                Shared.haptics.soft()
                draft = place.name
                renaming = place
            } label: {
                Image(systemName: "pencil").accessibilityLabel("Rename this spot")
                    .font(.system(size: 11, weight: .black))
                    .frame(width: 32, height: 32)
                    .foregroundStyle(Palette.bone.opacity(0.5))
                    .background(Circle().fill(Palette.ink.opacity(0.5)))
            }
            .buttonStyle(.plain)

            Button {
                Shared.haptics.soft()
                drift.remove(place)
            } label: {
                Image(systemName: "trash").accessibilityLabel("Delete this spot")
                    .font(.system(size: 11, weight: .black))
                    .frame(width: 32, height: 32)
                    .foregroundStyle(Palette.red.opacity(0.85))
                    .background(Circle().fill(Palette.ink.opacity(0.5)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}
