import SwiftUI

@main
struct SquawkWatchApp: App {
    @StateObject private var model = WatchModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            WatchRootView()
                .environmentObject(model)
                .tint(.yellow)
        }
        .onChange(of: scenePhase) { _, phase in
            phase == .active ? model.becameActive() : model.becameInactive()
        }
    }
}
