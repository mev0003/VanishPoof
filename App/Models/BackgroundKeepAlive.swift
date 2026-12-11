import CoreLocation
import Foundation

/// Keeps the app and Rust Tokio runtime alive in the background while a DVT
/// location simulation session is active by maintaining a low-power CoreLocation
/// background update stream (`UIBackgroundModes` -> `location`).
@MainActor
public final class BackgroundKeepAlive: NSObject {
    public static let shared = BackgroundKeepAlive()

    private let manager: CLLocationManager
    private let sourceTag = "BgKeepAlive"
    private var isRunning = false

    private override init() {
        self.manager = CLLocationManager()
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = false
    }

    public func start() {
        isRunning = true

        switch manager.authorizationStatus {
        case .notDetermined:
            DiagLog.shared.info("Requesting Always location authorization for background keepalive.", source: sourceTag)
            manager.requestAlwaysAuthorization()
        case .authorizedWhenInUse:
            DiagLog.shared.info("Starting background keepalive (WhenInUse) and requesting Always upgrade.", source: sourceTag)
            manager.requestAlwaysAuthorization()
            manager.startUpdatingLocation()
        case .authorizedAlways:
            DiagLog.shared.info("Starting background location keepalive (Always).", source: sourceTag)
            manager.startUpdatingLocation()
        case .denied, .restricted:
            DiagLog.shared.warning(
                "Location permission denied/restricted; iOS may suspend simulation in the background. Enable Always in Settings.",
                source: sourceTag
            )
        @unknown default:
            manager.requestAlwaysAuthorization()
        }
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        manager.stopUpdatingLocation()
        DiagLog.shared.info("Stopped background location keepalive.", source: sourceTag)
    }
}

extension BackgroundKeepAlive: CLLocationManagerDelegate {
    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self, self.isRunning else { return }
            switch status {
            case .authorizedAlways, .authorizedWhenInUse:
                self.manager.startUpdatingLocation()
                DiagLog.shared.info("Background keepalive location updates started after authorization change.", source: self.sourceTag)
            case .denied, .restricted:
                DiagLog.shared.warning("Location authorization denied; background keepalive inactive.", source: self.sourceTag)
            default:
                break
            }
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Intentionally empty: active CoreLocation updates keep the process and Tokio runtime awake.
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        DiagLog.shared.debug("Background keepalive CLLocationManager error: \(error.localizedDescription)", source: "BgKeepAlive")
    }
}
