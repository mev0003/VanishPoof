import Foundation

public struct DiagEntry: Codable, Identifiable, Equatable, Sendable {
    public enum Level: String, Codable, Sendable {
        case debug = "DBG"
        case info = "INF"
        case warning = "WRN"
        case error = "ERR"
    }

    public let id: UUID
    public let timestamp: Date
    public let source: String
    public let level: Level
    public let message: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        source: String,
        level: Level,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.source = source
        self.level = level
        self.message = message
    }

    public var formattedLine: String {
        let ts = DiagLog.timestampFormatter.string(from: timestamp)
        return "[\(ts)] [\(level.rawValue)] [\(source)] \(message)"
    }
}

/// Thread-safe ring-buffer diagnostic logger persisted in app storage
/// (with a `UserDefaults` fallback for previews/simulators).
public final class DiagLog {
    public static let shared = DiagLog()

    fileprivate static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private let capacity: Int
    private let queue = DispatchQueue(label: "dev.local.locationspoofer.diaglog", qos: .utility)
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let fallbackKey = "diag.ringBuffer"

    public init(capacity: Int = 250) {
        self.capacity = capacity
    }

    public func log(
        _ message: String,
        level: DiagEntry.Level = .info,
        source: String
    ) {
        let entry = DiagEntry(source: source, level: level, message: message)
        queue.sync {
            var entries = readEntriesLocked()
            entries.append(entry)
            if entries.count > capacity {
                entries.removeFirst(entries.count - capacity)
            }
            writeEntriesLocked(entries)
        }
    }

    public func debug(_ message: String, source: String) {
        log(message, level: .debug, source: source)
    }

    public func info(_ message: String, source: String) {
        log(message, level: .info, source: source)
    }

    public func warning(_ message: String, source: String) {
        log(message, level: .warning, source: source)
    }

    public func error(_ message: String, source: String) {
        log(message, level: .error, source: source)
    }

    public func readAll() -> [DiagEntry] {
        queue.sync {
            readEntriesLocked()
        }
    }

    public func clear() {
        queue.sync {
            writeEntriesLocked([])
        }
    }

    public func exportText() -> String {
        readAll().map(\.formattedLine).joined(separator: "\n")
    }

    private func readEntriesLocked() -> [DiagEntry] {
        if let url = AppGroup.diagLogFileURL {
            var result: [DiagEntry] = []
            let coordinator = NSFileCoordinator()
            var coordError: NSError?
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordError) { readURL in
                guard let data = try? Data(contentsOf: readURL),
                      let decoded = try? decoder.decode([DiagEntry].self, from: data) else {
                    return
                }
                result = decoded
            }
            return result
        }

        guard let data = AppGroup.sharedDefaults.data(forKey: fallbackKey),
              let decoded = try? decoder.decode([DiagEntry].self, from: data) else {
            return []
        }
        return decoded
    }

    private func writeEntriesLocked(_ entries: [DiagEntry]) {
        guard let data = try? encoder.encode(entries) else { return }

        if let url = AppGroup.diagLogFileURL {
            let coordinator = NSFileCoordinator()
            var coordError: NSError?
            coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordError) { writeURL in
                try? data.write(to: writeURL, options: .atomic)
            }
            return
        }

        AppGroup.sharedDefaults.set(data, forKey: fallbackKey)
    }
}
