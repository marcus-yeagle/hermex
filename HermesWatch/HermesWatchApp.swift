import SwiftUI

@main
struct HermesWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var client = WatchSessionClient()
    @State private var path: [WatchRoute] = []

    var body: some Scene {
        WindowGroup {
            WatchHomeView(client: client, path: $path)
                .onAppear {
                    client.activate()
                }
                .onOpenURL { url in
                    handleOpenURL(url)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        client.sceneDidBecomeActive()
                    } else {
                        client.sceneDidLeaveActive()
                    }
                }
        }
    }

    private func handleOpenURL(_ url: URL) {
        guard WatchRelayProtocol.isRecordDeepLink(url) else { return }
        client.clearActiveTurn()
        path = [.record(.newChat(profile: client.defaultProfile))]
    }
}
