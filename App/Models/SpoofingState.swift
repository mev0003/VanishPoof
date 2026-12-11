import CoreLocation
import Foundation
import Observation

public enum SpoofingStatus: Equatable {
    case off
    case connecting
    case active
    case error(String)

    public var label: String {
        switch self {
        case .off: return "Off"
        case .connecting: return "Connecting…"
        case .active: return "Simulating"
        case .error(let msg): return "Error: \(msg)"
        }
    }

    public var isActive: Bool {
        if case .active = self { return true }
        return false
    }
}

@MainActor
@Observable
public final class SpoofingState {
    public private(set) var status: SpoofingStatus = .off
    public var activeCoordinate: GeoCoordinate?
    public var bookmarks: [SavedLocation] = []
    public var recentHistory: [SavedLocation] = []
    public var routeWaypoints: [RouteWaypoint] = []
    public var routeSpeedPreset: RouteSpeedPreset = .walk
    public var routeLoopEnabled: Bool = false
    public var killswitchDuration: KillswitchDuration = .disabled
    public var killswitchExpiresAt: Date?
    public var loopbackDeviceIP: String = DVTLocationService.defaultLoopbackAddress

    // Route playback state
    public private(set) var isRouteRunning: Bool = false
    public private(set) var isRoutePaused: Bool = false
    public private(set) var currentRouteSegmentIndex: Int = 0
    public private(set) var routeProgress: Double = 0.0

    private let config: LocationConfiguration
    private let dvtClient: DVTClientProtocol
    private let sourceTag = "AppState"
    @ObservationIgnored nonisolated(unsafe) private var keepaliveTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var routeTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var killswitchTask: Task<Void, Never>?

    public init(
        config: LocationConfiguration = .shared,
        dvtClient: DVTClientProtocol = DVTClientFactory.makeClient()
    ) {
        self.config = config
        self.dvtClient = dvtClient
        loadFromConfig()
    }

    deinit {
        keepaliveTask?.cancel()
        routeTask?.cancel()
        killswitchTask?.cancel()
    }

    public func loadFromConfig() {
        activeCoordinate = config.activeCoordinate
        bookmarks = config.bookmarks
        recentHistory = config.recentHistory
        routeWaypoints = config.routeWaypoints
        routeSpeedPreset = config.routeSpeedPreset
        routeLoopEnabled = config.routeLoopEnabled
        killswitchDuration = config.killswitchDuration
        killswitchExpiresAt = config.killswitchExpiresAt
        loopbackDeviceIP = config.loopbackDeviceIP
    }

    public func updateLoopbackDeviceIP(_ ip: String) {
        loopbackDeviceIP = ip
        config.loopbackDeviceIP = ip
    }

    // MARK: - Direct DVT Simulation Lifecycle

    public func startSimulation(at coordinate: GeoCoordinate, label: String? = nil) async {
        guard coordinate.isValid else {
            status = .error("Invalid coordinates")
            return
        }

        activeCoordinate = coordinate
        config.activeCoordinate = coordinate
        config.recordHistory(name: label ?? coordinate.formatted, coordinate: coordinate)
        recentHistory = config.recentHistory
        config.armKillswitchIfConfigured()
        killswitchExpiresAt = config.killswitchExpiresAt
        scheduleKillswitchMonitor()

        if status == .active && dvtClient.isConnected {
            await sendCoordinateToDVT(coordinate)
            return
        }

        guard let pairingURL = AppGroup.pairingFileURL,
              FileManager.default.fileExists(atPath: pairingURL.path) else {
            let msg = "Import pair_record.plist in Settings first"
            DiagLog.shared.error(msg, source: sourceTag)
            status = .error(msg)
            return
        }

        let trimmedIP = loopbackDeviceIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetIP = trimmedIP.isEmpty ? DVTLocationService.defaultLoopbackAddress : trimmedIP

        status = .connecting
        LocalNetworkPermissionProbe.shared.trigger(loopbackHost: targetIP)
        DiagLog.shared.info("Connecting to DVT bridge at \(targetIP) for \(coordinate.formatted)", source: sourceTag)

        do {
            try await dvtClient.connect(
                pairingRecordURL: pairingURL,
                loopbackAddress: targetIP,
                rsdPort: DVTLocationService.defaultRSDPort
            )

            try await dvtClient.simulateLocation(
                latitude: coordinate.latitude,
                longitude: coordinate.longitude
            )

            status = .active
            BackgroundKeepAlive.shared.start()
            startKeepaliveLoop()
            DiagLog.shared.info("Location simulation active at \(coordinate.formatted).", source: sourceTag)
        } catch {
            DiagLog.shared.error("DVT startup failed: \(error.localizedDescription)", source: sourceTag)
            stopKeepaliveLoop()
            BackgroundKeepAlive.shared.stop()
            await dvtClient.disconnect()
            status = .error(error.localizedDescription)
        }
    }

    public func resetToRealGPS() async {
        stopRoute()
        stopKeepaliveLoop()
        BackgroundKeepAlive.shared.stop()
        config.clearKillswitchExpiration()
        killswitchExpiresAt = nil
        killswitchTask?.cancel()
        killswitchTask = nil

        DiagLog.shared.info("Resetting to real GPS and disconnecting DVT session.", source: sourceTag)

        if dvtClient.isConnected {
            do {
                try await dvtClient.stopLocationSimulation()
            } catch {
                DiagLog.shared.warning("stopLocationSimulation error during teardown: \(error.localizedDescription)", source: sourceTag)
            }
        }

        await dvtClient.disconnect()
        status = .off
    }

    public func updateKillswitch(_ duration: KillswitchDuration) {
        killswitchDuration = duration
        config.killswitchDuration = duration
        if status == .active {
            config.armKillswitchIfConfigured()
            killswitchExpiresAt = config.killswitchExpiresAt
            scheduleKillswitchMonitor()
        } else {
            config.clearKillswitchExpiration()
            killswitchExpiresAt = nil
        }
    }

    // MARK: - 5-Second Anti-Snapback Keepalive Loop

    private func startKeepaliveLoop() {
        stopKeepaliveLoop()

        let interval = config.keepaliveIntervalSeconds // defaults to 5.0s
        DiagLog.shared.info("Started \(Int(interval))s anti-snapback keepalive loop.", source: sourceTag)

        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { break }
                guard self.status == .active, self.dvtClient.isConnected else { break }

                if let expiresAt = self.killswitchExpiresAt, Date() >= expiresAt {
                    DiagLog.shared.warning("Killswitch timer expired during keepalive; resetting to real GPS.", source: self.sourceTag)
                    await self.resetToRealGPS()
                    break
                }

                guard let coord = self.activeCoordinate ?? self.config.activeCoordinate else { continue }

                do {
                    try await self.dvtClient.simulateLocation(
                        latitude: coord.latitude,
                        longitude: coord.longitude
                    )
                } catch {
                    DiagLog.shared.error("Keepalive simulateLocation failed: \(error.localizedDescription)", source: self.sourceTag)
                }
            }
        }
    }

    private func stopKeepaliveLoop() {
        keepaliveTask?.cancel()
        keepaliveTask = nil
    }

    private func sendCoordinateToDVT(_ coordinate: GeoCoordinate) async {
        guard dvtClient.isConnected else { return }
        do {
            try await dvtClient.simulateLocation(
                latitude: coordinate.latitude,
                longitude: coordinate.longitude
            )
        } catch {
            DiagLog.shared.error("Live location update failed: \(error.localizedDescription)", source: sourceTag)
            status = .error(error.localizedDescription)
            stopKeepaliveLoop()
            BackgroundKeepAlive.shared.stop()
            await dvtClient.disconnect()
        }
    }

    // MARK: - Bookmarks

    public func addBookmark(name: String, coordinate: GeoCoordinate) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        config.addBookmark(name: trimmed.isEmpty ? coordinate.formatted : trimmed, coordinate: coordinate)
        bookmarks = config.bookmarks
    }

    public func removeBookmark(id: UUID) {
        config.removeBookmark(id: id)
        bookmarks = config.bookmarks
    }

    // MARK: - Route Builder & Playback

    public func addWaypoint(_ coordinate: GeoCoordinate, label: String = "") {
        let nextIndex = routeWaypoints.count + 1
        let name = label.isEmpty ? "Point \(nextIndex)" : label
        routeWaypoints.append(RouteWaypoint(label: name, coordinate: coordinate))
        config.routeWaypoints = routeWaypoints
    }

    public func removeWaypoints(at offsets: IndexSet) {
        routeWaypoints.remove(atOffsets: offsets)
        config.routeWaypoints = routeWaypoints
    }

    public func moveWaypoints(from source: IndexSet, to destination: Int) {
        routeWaypoints.move(fromOffsets: source, toOffset: destination)
        config.routeWaypoints = routeWaypoints
    }

    public func clearWaypoints() {
        stopRoute()
        routeWaypoints.removeAll()
        config.routeWaypoints = []
    }

    public func setRouteSpeed(_ preset: RouteSpeedPreset) {
        routeSpeedPreset = preset
        config.routeSpeedPreset = preset
    }

    public func setRouteLoop(_ enabled: Bool) {
        routeLoopEnabled = enabled
        config.routeLoopEnabled = enabled
    }

    public func startRoute() {
        guard routeWaypoints.count >= 2 else { return }
        routeTask?.cancel()
        isRouteRunning = true
        isRoutePaused = false
        currentRouteSegmentIndex = 0
        routeProgress = 0.0

        DiagLog.shared.info("Starting route simulation (\(routeWaypoints.count) waypoints, \(routeSpeedPreset.subtitle), loop=\(routeLoopEnabled)).", source: sourceTag)

        routeTask = Task { [weak self] in
            guard let self else { return }
            let tickSeconds: Double = 1.0

            if let first = routeWaypoints.first {
                await startSimulation(at: first.coordinate, label: first.label)
            }

            guard status == .active else {
                isRouteRunning = false
                isRoutePaused = false
                return
            }

            while !Task.isCancelled && isRouteRunning && status == .active {
                let points = routeWaypoints
                guard points.count >= 2 else { break }

                for segIndex in 0..<(points.count - 1) {
                    if Task.isCancelled || !isRouteRunning || status != .active { break }
                    currentRouteSegmentIndex = segIndex

                    let start = points[segIndex].coordinate
                    let end = points[segIndex + 1].coordinate
                    let segmentDistance = max(1.0, start.distance(to: end))
                    var traveled: Double = 0.0

                    while traveled < segmentDistance && !Task.isCancelled && isRouteRunning && status == .active {
                        if isRoutePaused {
                            try? await Task.sleep(for: .milliseconds(250))
                            continue
                        }

                        let stepMeters = routeSpeedPreset.rawValue * tickSeconds
                        traveled = min(segmentDistance, traveled + stepMeters)
                        let fraction = traveled / segmentDistance

                        let lat = start.latitude + (end.latitude - start.latitude) * fraction
                        let lon = start.longitude + (end.longitude - start.longitude) * fraction
                        let interpolated = GeoCoordinate(latitude: lat, longitude: lon)

                        activeCoordinate = interpolated
                        config.activeCoordinate = interpolated
                        await sendCoordinateToDVT(interpolated)

                        let totalSegments = Double(points.count - 1)
                        routeProgress = (Double(segIndex) + fraction) / totalSegments

                        try? await Task.sleep(for: .seconds(tickSeconds))
                    }
                }

                if !routeLoopEnabled {
                    break
                }
            }

            if !Task.isCancelled {
                isRouteRunning = false
                isRoutePaused = false
                if status == .active {
                    routeProgress = 1.0
                    DiagLog.shared.info("Route simulation completed.", source: sourceTag)
                }
            }
        }
    }

    public func toggleRoutePause() {
        guard isRouteRunning else { return }
        isRoutePaused.toggle()
        DiagLog.shared.info(isRoutePaused ? "Route simulation paused." : "Route simulation resumed.", source: sourceTag)
    }

    public func stopRoute() {
        routeTask?.cancel()
        routeTask = nil
        isRouteRunning = false
        isRoutePaused = false
        routeProgress = 0.0
    }

    // MARK: - Killswitch Monitor

    private func scheduleKillswitchMonitor() {
        killswitchTask?.cancel()
        guard let expiresAt = killswitchExpiresAt else { return }

        killswitchTask = Task { [weak self] in
            guard let self else { return }
            let remaining = expiresAt.timeIntervalSinceNow
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
            if !Task.isCancelled && status == .active {
                DiagLog.shared.warning("Killswitch timer expired; resetting to real GPS.", source: sourceTag)
                await resetToRealGPS()
            }
        }
    }
}
