import Foundation

public enum DVTLocationService {
    public static let serviceName = "com.apple.instruments.server.services.LocationSimulation"
    public static let simulateSelector = "simulateLocationWithLatitude:longitude:"
    public static let stopSelector = "stopLocationSimulation"
    public static let defaultLoopbackAddress = "10.7.0.1"
    public static let defaultRSDPort: UInt16 = 58783
}

public enum DVTClientError: LocalizedError {
    case missingPairingRecord(String)
    case tunnelHandshakeFailed(String)
    case rsdDiscoveryFailed(String)
    case dvtInvocationFailed(String)
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .missingPairingRecord(let path):
            return "Pairing record not found at \(path)."
        case .tunnelHandshakeFailed(let detail):
            return "CoreDeviceProxy/RSD tunnel handshake failed: \(detail)"
        case .rsdDiscoveryFailed(let detail):
            return "RSD service discovery failed: \(detail)"
        case .dvtInvocationFailed(let detail):
            return "DVT LocationSimulation call failed: \(detail)"
        case .notConnected:
            return "DVT client is not connected."
        }
    }
}

/// Protocol abstracting the CoreDeviceProxy / Remote Service Discovery (RSD) connection
/// and DVT `LocationSimulation` RPC invocations backed by the Rust `dvtbridge` XCFramework.
public protocol DVTClientProtocol: AnyObject {
    var isConnected: Bool { get }

    /// Connects over an external local loopback tunnel (e.g., LocalDevVPN) using the
    /// imported `pair_record.plist` and opens the DVT `LocationSimulation` channel.
    func connect(
        pairingRecordURL: URL,
        loopbackAddress: String,
        rsdPort: UInt16
    ) async throws

    /// Invokes `simulateLocationWithLatitude:longitude:` on the LocationSimulation service.
    func simulateLocation(latitude: Double, longitude: Double) async throws

    /// Invokes `stopLocationSimulation` on the LocationSimulation service to restore real GPS.
    func stopLocationSimulation() async throws

    /// Tears down the DVT channel and underlying RSD software tunnel.
    func disconnect() async
}

/// Factory returning the active `DVTClientProtocol` implementation.
/// When `Frameworks/DVTBridge.xcframework` is linked, uses `NativeDVTBridgeClient`;
/// otherwise falls back to `StubDVTClient` (for previews/local UI iteration).
public enum DVTClientFactory {
    public static func makeClient() -> DVTClientProtocol {
        #if canImport(DVTBridge)
        return NativeDVTBridgeClient()
        #else
        return StubDVTClient()
        #endif
    }
}

/// Fallback stub client when `DVTBridge.xcframework` is not linked.
public final class StubDVTClient: DVTClientProtocol {
    public private(set) var isConnected: Bool = false
    private let sourceTag = "DVTStub"

    public init() {}

    public func connect(
        pairingRecordURL: URL,
        loopbackAddress: String,
        rsdPort: UInt16
    ) async throws {
        guard FileManager.default.fileExists(atPath: pairingRecordURL.path) else {
            throw DVTClientError.missingPairingRecord(pairingRecordURL.path)
        }

        DiagLog.shared.warning(
            "StubDVTClient active (DVTBridge.xcframework not linked). Simulating connect to \(loopbackAddress):\(rsdPort) using \(pairingRecordURL.lastPathComponent).",
            source: sourceTag
        )
        isConnected = true
    }

    public func simulateLocation(latitude: Double, longitude: Double) async throws {
        guard isConnected else { throw DVTClientError.notConnected }
        DiagLog.shared.debug(
            "[STUB] \(DVTLocationService.serviceName) -> \(DVTLocationService.simulateSelector) (\(latitude), \(longitude))",
            source: sourceTag
        )
    }

    public func stopLocationSimulation() async throws {
        guard isConnected else { return }
        DiagLog.shared.info(
            "[STUB] \(DVTLocationService.serviceName) -> \(DVTLocationService.stopSelector)",
            source: sourceTag
        )
    }

    public func disconnect() async {
        isConnected = false
        DiagLog.shared.info("[STUB] Disconnected DVT session.", source: sourceTag)
    }
}

#if canImport(DVTBridge)
import DVTBridge

/// Native adapter calling the Rust `dvtbridge` static library (`DVTBridge.xcframework`)
/// backed by the `idevice` crate.
public final class NativeDVTBridgeClient: DVTClientProtocol, @unchecked Sendable {
    private let bridgeQueue = DispatchQueue(label: "dev.local.locationspoofer.dvtbridge", qos: .userInitiated)
    private let stateLock = NSLock()
    private var _isConnected: Bool = false
    private let sourceTag = "DVTBridge"
    private let errorBufferSize = 1024

    public var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isConnected
    }

    private func setConnected(_ connected: Bool) {
        stateLock.lock()
        _isConnected = connected
        stateLock.unlock()
    }

    public init() {}

    public func connect(
        pairingRecordURL: URL,
        loopbackAddress: String,
        rsdPort: UInt16
    ) async throws {
        guard FileManager.default.fileExists(atPath: pairingRecordURL.path) else {
            throw DVTClientError.missingPairingRecord(pairingRecordURL.path)
        }

        let pairingPath = pairingRecordURL.path
        let bufferSize = errorBufferSize

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            bridgeQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: DVTClientError.notConnected)
                    return
                }

                var errorBuffer = [CChar](repeating: 0, count: bufferSize)
                let rc: Int32 = pairingPath.withCString { pairingCStr in
                    loopbackAddress.withCString { addrCStr in
                        errorBuffer.withUnsafeMutableBufferPointer { errPtr in
                            dvt_bridge_connect(
                                pairingCStr,
                                addrCStr,
                                rsdPort,
                                errPtr.baseAddress,
                                UInt(errPtr.count)
                            )
                        }
                    }
                }

                if rc == 0 {
                    self.setConnected(true)
                    DiagLog.shared.info(
                        "Connected native DVTBridge to \(loopbackAddress) (RSD fallback port \(rsdPort)).",
                        source: self.sourceTag
                    )
                    continuation.resume()
                } else {
                    self.setConnected(false)
                    let message = String(cString: errorBuffer)
                    let detail = message.isEmpty ? "Unknown Rust bridge error (code \(rc))" : message
                    DiagLog.shared.error("DVTBridge connect failed: \(detail)", source: self.sourceTag)
                    continuation.resume(throwing: DVTClientError.tunnelHandshakeFailed(detail))
                }
            }
        }
    }

    public func simulateLocation(latitude: Double, longitude: Double) async throws {
        guard isConnected else { throw DVTClientError.notConnected }
        let bufferSize = errorBufferSize

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            bridgeQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: DVTClientError.notConnected)
                    return
                }

                var errorBuffer = [CChar](repeating: 0, count: bufferSize)
                let rc: Int32 = errorBuffer.withUnsafeMutableBufferPointer { errPtr in
                    dvt_bridge_simulate_location(
                        latitude,
                        longitude,
                        errPtr.baseAddress,
                        UInt(errPtr.count)
                    )
                }

                if rc == 0 {
                    continuation.resume()
                } else {
                    let message = String(cString: errorBuffer)
                    let detail = message.isEmpty ? "Unknown simulateLocation error (code \(rc))" : message
                    DiagLog.shared.error("DVTBridge simulateLocation failed: \(detail)", source: self.sourceTag)
                    continuation.resume(throwing: DVTClientError.dvtInvocationFailed(detail))
                }
            }
        }
    }

    public func stopLocationSimulation() async throws {
        guard isConnected else { return }
        let bufferSize = errorBufferSize

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            bridgeQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }

                var errorBuffer = [CChar](repeating: 0, count: bufferSize)
                let rc: Int32 = errorBuffer.withUnsafeMutableBufferPointer { errPtr in
                    dvt_bridge_stop_location(errPtr.baseAddress, UInt(errPtr.count))
                }

                if rc == 0 {
                    DiagLog.shared.info("Stopped location simulation via DVTBridge.", source: self.sourceTag)
                    continuation.resume()
                } else {
                    let message = String(cString: errorBuffer)
                    let detail = message.isEmpty ? "Unknown stopLocation error (code \(rc))" : message
                    DiagLog.shared.warning("DVTBridge stopLocation warning: \(detail)", source: self.sourceTag)
                    continuation.resume(throwing: DVTClientError.dvtInvocationFailed(detail))
                }
            }
        }
    }

    public func disconnect() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            bridgeQueue.async { [weak self] in
                dvt_bridge_disconnect()
                self?.setConnected(false)
                DiagLog.shared.info("Disconnected native DVTBridge session.", source: self?.sourceTag ?? "DVTBridge")
                continuation.resume()
            }
        }
    }
}
#endif
