import SwiftUI

struct ContentView: View {
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            MapPickerView()
                .tabItem {
                    Label("Map", systemImage: "map.fill")
                }
                .tag(0)

            RouteSimulatorView()
                .tabItem {
                    Label("Route", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
                .tag(1)

            BookmarksView(onTeleport: {
                selectedTab = 0
            })
            .tabItem {
                Label("Bookmarks", systemImage: "star.fill")
            }
            .tag(2)

            SettingsView()
                .tabItem {
                    Label("Settings", systemImage: "gearshape.fill")
                }
                .tag(3)
        }
    }
}
