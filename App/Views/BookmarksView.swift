import SwiftUI

struct BookmarksView: View {
    @Environment(SpoofingState.self) private var state
    var onTeleport: () -> Void = {}

    @State private var showAddSheet = false
    @State private var newName = ""
    @State private var newLat = ""
    @State private var newLon = ""
    @State private var validationError: String?

    var body: some View {
        NavigationStack {
            List {
                Section("Saved Bookmarks") {
                    if state.bookmarks.isEmpty {
                        ContentUnavailableView(
                            "No Bookmarks Yet",
                            systemImage: "star.slash",
                            description: Text("Save favorite coordinates from the Map tab or tap + to add one.")
                        )
                    } else {
                        ForEach(state.bookmarks) { item in
                            locationRow(item)
                        }
                        .onDelete { offsets in
                            for idx in offsets {
                                state.removeBookmark(id: state.bookmarks[idx].id)
                            }
                        }
                    }
                }

                if !state.recentHistory.isEmpty {
                    Section("Recent Locations") {
                        ForEach(state.recentHistory) { item in
                            locationRow(item)
                        }
                    }
                }
            }
            .navigationTitle("Bookmarks")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        newName = ""
                        newLat = ""
                        newLon = ""
                        validationError = nil
                        showAddSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showAddSheet) {
                addBookmarkSheet
            }
        }
    }

    private func locationRow(_ item: SavedLocation) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.body.weight(.medium))
                Text(item.coordinate.formatted)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task {
                    await state.startSimulation(at: item.coordinate, label: item.name)
                    onTeleport()
                }
            } label: {
                Label("Teleport", systemImage: "location.fill")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
    }

    private var addBookmarkSheet: some View {
        NavigationStack {
            Form {
                Section("Location Details") {
                    TextField("Name (e.g. Tokyo Tower)", text: $newName)
                    TextField("Latitude", text: $newLat)
                        .keyboardType(.numbersAndPunctuation)
                    TextField("Longitude", text: $newLon)
                        .keyboardType(.numbersAndPunctuation)
                }

                if let error = validationError {
                    Section {
                        Text(error)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Add Bookmark")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showAddSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveNewBookmark()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func saveNewBookmark() {
        guard let lat = Double(newLat.trimmingCharacters(in: .whitespaces)),
              let lon = Double(newLon.trimmingCharacters(in: .whitespaces)) else {
            validationError = "Enter valid numeric latitude and longitude."
            return
        }
        let coord = GeoCoordinate(latitude: lat, longitude: lon)
        guard coord.isValid else {
            validationError = "Coordinates out of range."
            return
        }
        state.addBookmark(name: newName, coordinate: coord)
        showAddSheet = false
    }
}
