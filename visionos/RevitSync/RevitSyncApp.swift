import SwiftUI

@main
struct RevitSyncApp: App {
    @State private var model = AppModel()
    /// The whole app's phase: background only once none of its windows or spaces is in use.
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup(id: AppModel.mainWindowID) {
            ContentView()
                .environment(model)
        }
        .defaultSize(width: 520, height: 720)
        .defaultWindowPlacement { _, _ in
            WindowPlacement(model.immersiveOpen ? .utilityPanel : nil)
        }
        // visionOS refuses GPU work from a background app, and RealityKit loading needs the GPU.
        .onChange(of: scenePhase) { _, phase in
            Diagnostics.log(phase == .background
                ? "App went to the background (headset off or asleep, or nothing of the app open): visionOS refuses its GPU work"
                : "App is \(phase)")
        }

        ImmersiveSpace(id: AppModel.immersiveSpaceID) {
            ImmersiveView()
                .environment(model)
        }
        .immersionStyle(selection: .constant(.mixed), in: .mixed)
    }
}
