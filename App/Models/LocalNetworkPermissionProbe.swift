import Foundation
import Network

/// Triggers iOS's Local Network permission prompt proactively using a lightweight,
/// non-blocking `NWBrowser` + UDP `NWConnection` probe that auto-cancels shortly after.
public final class LocalNetworkPermissionProbe: @unchecked Sendable {
    public static let shared = LocalNetworkPermissionProbe()

    private let queue = DispatchQueue(label: "dev.local.locationspoofer.localnetprobe", qos: .utility)
    private let sourceTag = "LocalNet"
    private var browser: NWBrowser?
    private var udpConnection: NWConnection?
    private var isProbing = false

    private init() {}

    /// Starts a short, non-blocking local network probe if one is not already active.
    public func trigger(loopbackHost: String = DVTLocationService.defaultLoopbackAddress) {
        queue.async { [weak self] in
            guard let self, !self.isProbing else { return }
            self.isProbing = true

            // 1. Bonjour browser probe (relies on NSBonjourServices + NSLocalNetworkUsageDescription)
            let params = NWParameters()
            params.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: "_apple-mobdev2._tcp", domain: "local."), using: params)
            browser.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .failed(let error):
                    DiagLog.shared.debug("Local network browser probe state: failed (\(error.localizedDescription))", source: self.sourceTag)
                case .waiting(let error):
                    DiagLog.shared.debug("Local network browser probe waiting: \(error.localizedDescription)", source: self.sourceTag)
                default:
                    break
                }
            }
            browser.browseResultsChangedHandler = { _, _ in }
            self.browser = browser
            browser.start(queue: self.queue)

            // 2. Non-blocking UDP probe toward the LocalDevVPN loopback address
            let host = NWEndpoint.Host(loopbackHost)
            let port = NWEndpoint.Port(integerLiteral: 62078)
            let conn = NWConnection(host: host, port: port, using: .udp)
            self.udpConnection = conn
            conn.stateUpdateHandler = { state in
                if case .ready = state {
                    conn.send(content: Data([0]), completion: .idempotent)
                }
            }
            conn.start(queue: self.queue)

            // Tear down both probes automatically after 1.5s
            self.queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                self.browser?.cancel()
                self.browser = nil
                self.udpConnection?.cancel()
                self.udpConnection = nil
                self.isProbing = false
            }
        }
    }
}
