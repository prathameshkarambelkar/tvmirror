import SwiftUI
import MirrorCore

@main
struct TVMirrorMobileApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .task { await model.refreshTVs() }
                .onChange(of: phase) { _, now in
                    if now == .active {
                        model.startPolling()
                        if !model.isMirroring { Task { await model.refreshTVs() } }
                    } else {
                        model.stopPolling()
                    }
                }
        }
    }
}
