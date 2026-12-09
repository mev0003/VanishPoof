import MapKit
import SwiftUI

struct MapPickerView: View {
    @Environment(SpoofingState.self) private var state
    @Environment(PairingManager.self) private var pairing

    @State private var cameraPosition: MapCameraPosition = .region(
        MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 37.3346, longitude: -122.0090),
            span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
        )
    )
    @State private var selectedCoordinate: GeoCoordinate = GeoCoordinate(latitude: 37.3346, longitude: -122.0090)
    @State private var selectedLabel: String = "Cupertino"

    // Search
    @State private var searchQuery: String = ""
    @State private var searchResults: [MKMapItem] = []
    @State private var isSearching: Bool = false

    // Coordinate input sheet
    @State private var showCoordinateSheet: Bool = false
    @State private var latInput: String = ""
    @State private var lonInput: String = ""
    @State private var coordinateInputError: String?

    // Bookmark alert
    @State private var showBookmarkPrompt: Bool = false
    @State private var bookmarkName: String = ""

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                MapReader { proxy in
                    Map(position: $cameraPosition) {
                        Marker(selectedLabel, coordinate: selectedCoordinate.clCoordinate)
                            .tint(.red)

                        if let active = state.activeCoordinate, state.status.isActive {
                            Annotation("Active", coordinate: active.clCoordinate) {
                                ZStack {
                                    Circle()
                                        .fill(.blue.opacity(0.25))
                                        .frame(width: 34, height: 34)
                                    Circle()
                                        .fill(.blue)
                                        .frame(width: 14, height: 14)
                                        .overlay(Circle().stroke(.white, lineWidth: 2))
                                }
                            }
                        }
                    }
                    .mapControls {
                        MapCompass()
                        MapScaleView()
                    }
                    .onTapGesture { screenPoint in
                        if let coord = proxy.convert(screenPoint, from: .local) {
                            let geo = GeoCoordinate(coord)
                            selectedCoordinate = geo
                            selectedLabel = geo.formatted
                            searchResults = []
                        }
                    }
                }
                .ignoresSafeArea(edges: .bottom)

                VStack(spacing: 8) {
                    statusPill
                    searchBar

                    if !searchResults.isEmpty {
                        searchResultsList
                    }
                }
                .padding(.horizontal)
                .padding(.top, 8)
            }
            .safeAreaInset(edge: .bottom) {
                bottomControlCard
            }
            .navigationTitle("Location Picker")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        latInput = String(format: "%.6f", selectedCoordinate.latitude)
                        lonInput = String(format: "%.6f", selectedCoordinate.longitude)
                        coordinateInputError = nil
                        showCoordinateSheet = true
                    } label: {
                        Image(systemName: "number.square")
                    }
                    .accessibilityLabel("Enter Coordinates")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        bookmarkName = selectedLabel
                        showBookmarkPrompt = true
                    } label: {
                        Image(systemName: "star.badge.plus")
                    }
                    .accessibilityLabel("Save Bookmark")
                }
            }
            .onAppear {
                if let active = state.activeCoordinate {
                    selectedCoordinate = active
                    selectedLabel = active.formatted
                    centerMap(on: active)
                }
            }
            .sheet(isPresented: $showCoordinateSheet) {
                coordinateInputSheet
            }
            .alert("Save Bookmark", isPresented: $showBookmarkPrompt) {
                TextField("Location name", text: $bookmarkName)
                Button("Save") {
                    state.addBookmark(name: bookmarkName, coordinate: selectedCoordinate)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(selectedCoordinate.formatted)
            }
        }
    }

    private var statusPill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)

            Text(state.status.label)
                .font(.caption.weight(.semibold))

            if let active = state.activeCoordinate, state.status.isActive {
                Text("• \(active.formatted)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if !pairing.isReady {
                Spacer(minLength: 4)
                Label("No Pairing", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .shadow(radius: 2)
    }

    private var statusColor: Color {
        switch state.status {
        case .off: return .gray
        case .connecting: return .orange
        case .active: return .green
        case .error: return .red
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search place or address…", text: $searchQuery)
                .textInputAutocapitalization(.words)
                .submitLabel(.search)
                .onSubmit {
                    Task { await performSearch() }
                }

            if isSearching {
                ProgressView()
                    .controlSize(.small)
            } else if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                    searchResults = []
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .shadow(radius: 2)
    }

    private var searchResultsList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(searchResults, id: \.self) { item in
                    Button {
                        let coord = GeoCoordinate(item.placemark.coordinate)
                        selectedCoordinate = coord
                        selectedLabel = item.name ?? coord.formatted
                        centerMap(on: coord)
                        searchResults = []
                        searchQuery = ""
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name ?? "Unknown Place")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            if let title = item.placemark.title {
                                Text(title)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                    Divider()
                }
            }
        }
        .frame(maxHeight: 200)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .shadow(radius: 3)
    }

    private var bottomControlCard: some View {
        VStack(spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(selectedLabel)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(selectedCoordinate.formatted)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    state.addWaypoint(selectedCoordinate, label: selectedLabel)
                } label: {
                    Label("+ Route", systemImage: "plus.circle")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
            }

            HStack(spacing: 10) {
                Button {
                    Task {
                        await state.startSimulation(at: selectedCoordinate, label: selectedLabel)
                    }
                } label: {
                    Label(
                        state.status.isActive ? "Teleport Here" : "Start Simulation",
                        systemImage: "location.fill"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.status == .connecting)

                if state.status.isActive || state.status == .connecting {
                    Button(role: .destructive) {
                        Task { await state.resetToRealGPS() }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding()
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private var coordinateInputSheet: some View {
        NavigationStack {
            Form {
                Section("Coordinates (Decimal Degrees)") {
                    TextField("Latitude (-90 to 90)", text: $latInput)
                        .keyboardType(.numbersAndPunctuation)
                    TextField("Longitude (-180 to 180)", text: $lonInput)
                        .keyboardType(.numbersAndPunctuation)
                }

                if let error = coordinateInputError {
                    Section {
                        Text(error)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Enter Coordinates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showCoordinateSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        applyManualCoordinates()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func applyManualCoordinates() {
        guard let lat = Double(latInput.trimmingCharacters(in: .whitespaces)),
              let lon = Double(lonInput.trimmingCharacters(in: .whitespaces)) else {
            coordinateInputError = "Please enter valid decimal numbers."
            return
        }
        let geo = GeoCoordinate(latitude: lat, longitude: lon)
        guard geo.isValid else {
            coordinateInputError = "Latitude must be -90…90 and longitude -180…180."
            return
        }
        selectedCoordinate = geo
        selectedLabel = geo.formatted
        centerMap(on: geo)
        showCoordinateSheet = false
    }

    private func centerMap(on coordinate: GeoCoordinate) {
        cameraPosition = .region(
            MKCoordinateRegion(
                center: coordinate.clCoordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
            )
        )
    }

    private func performSearch() async {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        isSearching = true
        defer { isSearching = false }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmed
        do {
            let response = try await MKLocalSearch(request: request).start()
            searchResults = response.mapItems
        } catch {
            DiagLog.shared.warning("MKLocalSearch failed: \(error.localizedDescription)", source: "MapSearch")
            searchResults = []
        }
    }
}
