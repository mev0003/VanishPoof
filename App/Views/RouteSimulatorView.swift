import MapKit
import SwiftUI

struct RouteSimulatorView: View {
    @Environment(SpoofingState.self) private var state

    @State private var cameraPosition: MapCameraPosition = .region(
        MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 37.3346, longitude: -122.0090),
            span: MKCoordinateSpan(latitudeDelta: 0.03, longitudeDelta: 0.03)
        )
    )

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                routeMap
                    .frame(height: 270)

                List {
                    Section("Playback Controls") {
                        Picker("Speed", selection: Binding(
                            get: { state.routeSpeedPreset },
                            set: { state.setRouteSpeed($0) }
                        )) {
                            ForEach(RouteSpeedPreset.allCases) { preset in
                                Text("\(preset.title) (\(preset.subtitle))").tag(preset)
                            }
                        }
                        .pickerStyle(.segmented)

                        Toggle("Loop Route", isOn: Binding(
                            get: { state.routeLoopEnabled },
                            set: { state.setRouteLoop($0) }
                        ))

                        if state.isRouteRunning {
                            VStack(alignment: .leading, spacing: 6) {
                                ProgressView(value: state.routeProgress)
                                HStack {
                                    Text(state.isRoutePaused ? "Paused" : "Running segment \(state.currentRouteSegmentIndex + 1)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text("\(Int(state.routeProgress * 100))%")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        HStack(spacing: 12) {
                            if !state.isRouteRunning {
                                Button {
                                    state.startRoute()
                                } label: {
                                    Label("Start Route", systemImage: "play.fill")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(state.routeWaypoints.count < 2)
                            } else {
                                Button {
                                    state.toggleRoutePause()
                                } label: {
                                    Label(
                                        state.isRoutePaused ? "Resume" : "Pause",
                                        systemImage: state.isRoutePaused ? "play.fill" : "pause.fill"
                                    )
                                    .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)

                                Button(role: .destructive) {
                                    state.stopRoute()
                                } label: {
                                    Label("Stop", systemImage: "stop.fill")
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }

                    Section {
                        if state.routeWaypoints.isEmpty {
                            Text("Tap anywhere on the map above to add route waypoints (at least 2 points required).")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(state.routeWaypoints.enumerated()), id: \.element.id) { index, waypoint in
                                HStack {
                                    Text("\(index + 1)")
                                        .font(.caption.bold())
                                        .frame(width: 24, height: 24)
                                        .background(.blue.opacity(0.15), in: Circle())
                                        .foregroundStyle(.blue)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(waypoint.label)
                                            .font(.subheadline.weight(.medium))
                                        Text(waypoint.coordinate.formatted)
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .onDelete { offsets in
                                state.removeWaypoints(at: offsets)
                            }
                            .onMove { source, destination in
                                state.moveWaypoints(from: source, to: destination)
                            }
                        }
                    } header: {
                        HStack {
                            Text("Waypoints (\(state.routeWaypoints.count))")
                            Spacer()
                            Text(formattedTotalDistance)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Route Simulator")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear", role: .destructive) {
                        state.clearWaypoints()
                    }
                    .disabled(state.routeWaypoints.isEmpty)
                }
            }
            .onAppear {
                if let first = state.routeWaypoints.first?.coordinate ?? state.activeCoordinate {
                    cameraPosition = .region(
                        MKCoordinateRegion(
                            center: first.clCoordinate,
                            span: MKCoordinateSpan(latitudeDelta: 0.03, longitudeDelta: 0.03)
                        )
                    )
                }
            }
        }
    }

    private var routeMap: some View {
        MapReader { proxy in
            Map(position: $cameraPosition) {
                if state.routeWaypoints.count >= 2 {
                    MapPolyline(coordinates: state.routeWaypoints.map(\.coordinate.clCoordinate))
                        .stroke(.blue, lineWidth: 4)
                }

                ForEach(Array(state.routeWaypoints.enumerated()), id: \.element.id) { idx, point in
                    Marker("\(idx + 1)", coordinate: point.coordinate.clCoordinate)
                        .tint(idx == 0 ? .green : (idx == state.routeWaypoints.count - 1 ? .red : .blue))
                }

                if let active = state.activeCoordinate, state.isRouteRunning {
                    Annotation("Current", coordinate: active.clCoordinate) {
                        Circle()
                            .fill(.orange)
                            .frame(width: 14, height: 14)
                            .overlay(Circle().stroke(.white, lineWidth: 2))
                    }
                }
            }
            .onTapGesture { point in
                if let coord = proxy.convert(point, from: .local) {
                    state.addWaypoint(GeoCoordinate(coord))
                }
            }
        }
    }

    private var formattedTotalDistance: String {
        guard state.routeWaypoints.count >= 2 else { return "0 m" }
        var total: Double = 0
        for i in 0..<(state.routeWaypoints.count - 1) {
            total += state.routeWaypoints[i].coordinate.distance(to: state.routeWaypoints[i + 1].coordinate)
        }
        if total >= 1000 {
            return String(format: "%.2f km", total / 1000.0)
        }
        return String(format: "%.0f m", total)
    }
}
