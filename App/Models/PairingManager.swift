import Foundation
import Observation

public enum PairingStatus: Equatable {
    case missing
    case valid(PairingSummary)
    case invalid(String)
}

public struct PairingSummary: Equatable {
    public let udid: String
    public let hostID: String
    public let importedAt: Date
    public let fileSizeBytes: Int
}

@MainActor
@Observable
public final class PairingManager {
    public private(set) var status: PairingStatus = .missing

    private let sourceTag = "Pairing"
    private let requiredKeys = [
        "HostCertificate",
        "HostPrivateKey",
        "DeviceCertificate",
        "RootCertificate",
        "HostID",
        "SystemBUID"
    ]

    public init() {
        refreshStatus()
    }

    public var isReady: Bool {
        if case .valid = status { return true }
        return false
    }

    public func refreshStatus() {
        guard let destinationURL = AppGroup.pairingFileURL else {
            status = .invalid("App storage container unavailable.")
            return
        }

        guard FileManager.default.fileExists(atPath: destinationURL.path) else {
            status = .missing
            return
        }

        do {
            let data = try Data(contentsOf: destinationURL)
            let summary = try validatePairingData(data, fileURL: destinationURL)
            status = .valid(summary)
        } catch {
            status = .invalid(error.localizedDescription)
        }
    }

    public func importPairingFile(from sourceURL: URL) throws {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: sourceURL)
        _ = try validatePairingData(data, fileURL: sourceURL)

        guard let destinationURL = AppGroup.pairingFileURL else {
            let err = NSError(
                domain: "PairingManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "App storage directory is not accessible."]
            )
            DiagLog.shared.error(err.localizedDescription, source: sourceTag)
            throw err
        }

        try data.write(to: destinationURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        DiagLog.shared.info("Imported valid pair_record.plist (\(data.count) bytes) into app storage.", source: sourceTag)
        refreshStatus()
    }

    public func removePairingFile() {
        guard let url = AppGroup.pairingFileURL else { return }
        try? FileManager.default.removeItem(at: url)
        DiagLog.shared.info("Removed pair_record.plist from app storage.", source: sourceTag)
        refreshStatus()
    }

    private func validatePairingData(_ data: Data, fileURL: URL) throws -> PairingSummary {
        let plistObject = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = plistObject as? [String: Any] else {
            throw PairingValidationError.notADictionary
        }

        let missingKeys = requiredKeys.filter { dict[$0] == nil }
        if !missingKeys.isEmpty {
            throw PairingValidationError.missingKeys(missingKeys)
        }

        for certKey in ["HostCertificate", "HostPrivateKey", "DeviceCertificate", "RootCertificate"] {
            guard let blob = dict[certKey] as? Data, !blob.isEmpty else {
                throw PairingValidationError.invalidFieldType(certKey)
            }
        }

        let udid = (dict["UDID"] as? String) ?? "Unknown UDID"
        let hostID = (dict["HostID"] as? String) ?? "Unknown HostID"
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let modDate = (attrs?[.modificationDate] as? Date) ?? Date()

        return PairingSummary(
            udid: udid,
            hostID: hostID,
            importedAt: modDate,
            fileSizeBytes: data.count
        )
    }
}

public enum PairingValidationError: LocalizedError {
    case notADictionary
    case missingKeys([String])
    case invalidFieldType(String)

    public var errorDescription: String? {
        switch self {
        case .notADictionary:
            return "File is not a valid plist dictionary."
        case .missingKeys(let keys):
            return "Missing required pairing keys: \(keys.joined(separator: ", "))."
        case .invalidFieldType(let key):
            return "Expected binary certificate/key data for '\(key)'."
        }
    }
}
