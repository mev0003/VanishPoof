import CoreLocation
import Foundation

public enum AppGroup {
    public static let identifier = "group.dev.local.locationspoofer"
    public static let pairingFileName = "pair_record.plist"
    public static let diagLogFileName = "diag_log.json"

    public static var sharedDefaults: UserDefaults {
        .standard
    }

    public static var containerURL: URL? {
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let dir = appSupport.appendingPathComponent("LocationSpoofer", isDirectory: true)
            if !FileManager.default.fileExists(atPath: dir.path) {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            return dir
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    public static var pairingFileURL: URL? {
        containerURL?.appendingPathComponent(pairingFileName)
    }

    public static var diagLogFileURL: URL? {
        containerURL?.appendingPathComponent(diagLogFileName)
    }
}

public struct GeoCoordinate: Codable, Equatable, Hashable, Sendable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    public init(_ coordinate: CLLocationCoordinate2D) {
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
    }

    public var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    public var formatted: String {
        String(format: "%.6f, %.6f", latitude, longitude)
    }

    public var isValid: Bool {
        (-90.0...90.0).contains(latitude) && (-180.0...180.0).contains(longitude)
    }

    public func distance(to other: GeoCoordinate) -> CLLocationDistance {
        let a = CLLocation(latitude: latitude, longitude: longitude)
        let b = CLLocation(latitude: other.latitude, longitude: other.longitude)
        return a.distance(from: b)
    }
}

public struct SavedLocation: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var coordinate: GeoCoordinate
    public var createdAt: Date

    public init(id: UUID = UUID(), name: String, coordinate: GeoCoordinate, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.coordinate = coordinate
        self.createdAt = createdAt
    }
}

public struct RouteWaypoint: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var label: String
    public var coordinate: GeoCoordinate

    public init(id: UUID = UUID(), label: String = "", coordinate: GeoCoordinate) {
        self.id = id
        self.label = label
        self.coordinate = coordinate
    }
}

public enum KillswitchDuration: Int, CaseIterable, Codable, Identifiable, Sendable {
    case disabled = 0
    case minutes15 = 900
    case minutes30 = 1800
    case hour1 = 3600
    case hours2 = 7200

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .disabled: return "Off"
        case .minutes15: return "15 min"
        case .minutes30: return "30 min"
        case .hour1: return "1 hour"
        case .hours2: return "2 hours"
        }
    }

    public var timeInterval: TimeInterval? {
        rawValue > 0 ? TimeInterval(rawValue) : nil
    }
}

public enum RouteSpeedPreset: Double, CaseIterable, Codable, Identifiable, Sendable {
    case walk = 1.4
    case bike = 5.0
    case drive = 15.0

    public var id: Double { rawValue }

    public var title: String {
        switch self {
        case .walk: return "Walk"
        case .bike: return "Bike"
        case .drive: return "Drive"
        }
    }

    public var subtitle: String {
        switch self {
        case .walk: return "1.4 m/s"
        case .bike: return "5 m/s"
        case .drive: return "15 m/s"
        }
    }

    public var systemImage: String {
        switch self {
        case .walk: return "figure.walk"
        case .bike: return "bicycle"
        case .drive: return "car.fill"
        }
    }
}

/// Persists active coordinates, bookmarks, recent history, route waypoints, and killswitch settings
/// in `UserDefaults`.
public final class LocationConfiguration {
    public static let shared = LocationConfiguration()

    private enum Keys {
        static let activeCoordinate = "loc.activeCoordinate"
        static let bookmarks = "loc.bookmarks"
        static let recentHistory = "loc.recentHistory"
        static let routeWaypoints = "loc.routeWaypoints"
        static let routeSpeedPreset = "loc.routeSpeedPreset"
        static let routeLoopEnabled = "loc.routeLoopEnabled"
        static let killswitchDuration = "loc.killswitchDuration"
        static let killswitchExpiresAt = "loc.killswitchExpiresAt"
        static let keepaliveIntervalSeconds = "loc.keepaliveIntervalSeconds"
        static let loopbackDeviceIP = "loc.loopbackDeviceIP"
    }

    private let defaults: UserDefaults
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let maxHistoryItems = 25

    public init(defaults: UserDefaults = AppGroup.sharedDefaults) {
        self.defaults = defaults
    }

    public var activeCoordinate: GeoCoordinate? {
        get { load(GeoCoordinate.self, forKey: Keys.activeCoordinate) }
        set { save(newValue, forKey: Keys.activeCoordinate) }
    }

    public var bookmarks: [SavedLocation] {
        get { load([SavedLocation].self, forKey: Keys.bookmarks) ?? [] }
        set { save(newValue, forKey: Keys.bookmarks) }
    }

    public var recentHistory: [SavedLocation] {
        get { load([SavedLocation].self, forKey: Keys.recentHistory) ?? [] }
        set { save(Array(newValue.prefix(maxHistoryItems)), forKey: Keys.recentHistory) }
    }

    public var routeWaypoints: [RouteWaypoint] {
        get { load([RouteWaypoint].self, forKey: Keys.routeWaypoints) ?? [] }
        set { save(newValue, forKey: Keys.routeWaypoints) }
    }

    public var routeSpeedPreset: RouteSpeedPreset {
        get {
            let raw = defaults.double(forKey: Keys.routeSpeedPreset)
            return RouteSpeedPreset(rawValue: raw) ?? .walk
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.routeSpeedPreset)
        }
    }

    public var routeLoopEnabled: Bool {
        get { defaults.bool(forKey: Keys.routeLoopEnabled) }
        set { defaults.set(newValue, forKey: Keys.routeLoopEnabled) }
    }

    public var killswitchDuration: KillswitchDuration {
        get {
            let raw = defaults.integer(forKey: Keys.killswitchDuration)
            return KillswitchDuration(rawValue: raw) ?? .disabled
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.killswitchDuration)
        }
    }

    public var killswitchExpiresAt: Date? {
        get {
            let ts = defaults.double(forKey: Keys.killswitchExpiresAt)
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            if let date = newValue {
                defaults.set(date.timeIntervalSince1970, forKey: Keys.killswitchExpiresAt)
            } else {
                defaults.removeObject(forKey: Keys.killswitchExpiresAt)
            }
        }
    }

    public var keepaliveIntervalSeconds: TimeInterval {
        get {
            let value = defaults.double(forKey: Keys.keepaliveIntervalSeconds)
            return value > 0 ? value : 5.0
        }
        set {
            defaults.set(max(1.0, newValue), forKey: Keys.keepaliveIntervalSeconds)
        }
    }

    public var loopbackDeviceIP: String {
        get {
            let raw = defaults.string(forKey: Keys.loopbackDeviceIP)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return raw.isEmpty ? DVTLocationService.defaultLoopbackAddress : raw
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                defaults.removeObject(forKey: Keys.loopbackDeviceIP)
            } else {
                defaults.set(trimmed, forKey: Keys.loopbackDeviceIP)
            }
        }
    }

    public func armKillswitchIfConfigured(from startDate: Date = Date()) {
        if let interval = killswitchDuration.timeInterval {
            killswitchExpiresAt = startDate.addingTimeInterval(interval)
        } else {
            killswitchExpiresAt = nil
        }
    }

    public func clearKillswitchExpiration() {
        killswitchExpiresAt = nil
    }

    public func recordHistory(name: String, coordinate: GeoCoordinate) {
        var items = recentHistory
        items.removeAll {
            abs($0.coordinate.latitude - coordinate.latitude) < 0.00001 &&
            abs($0.coordinate.longitude - coordinate.longitude) < 0.00001
        }
        items.insert(SavedLocation(name: name, coordinate: coordinate), at: 0)
        recentHistory = items
    }

    public func addBookmark(name: String, coordinate: GeoCoordinate) {
        var items = bookmarks
        items.insert(SavedLocation(name: name, coordinate: coordinate), at: 0)
        bookmarks = items
    }

    public func removeBookmark(id: UUID) {
        var items = bookmarks
        items.removeAll { $0.id == id }
        bookmarks = items
    }

    private func save<T: Encodable>(_ value: T?, forKey key: String) {
        guard let value else {
            defaults.removeObject(forKey: key)
            return
        }
        if let data = try? encoder.encode(value) {
            defaults.set(data, forKey: key)
        }
    }

    private func load<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? decoder.decode(type, from: data)
    }
}
