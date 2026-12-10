import SwiftUI

@main
struct LocationSpooferApp: App {
    @State private var spoofingState = SpoofingState()
    @State private var pairingManager = PairingManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(spoofingState)
                .environment(pairingManager)
                .onAppear {
                    LocalNetworkPermissionProbe.shared.trigger(loopbackHost: spoofingState.loopbackDeviceIP)
                }
        }
    }
}
