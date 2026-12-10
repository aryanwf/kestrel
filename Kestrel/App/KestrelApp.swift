import SwiftUI

@main
struct KestrelApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            HUDRootView()
                .environmentObject(model)
                .environmentObject(model.context)
                .environmentObject(model.intel)
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
                .onAppear {
                    UIApplication.shared.isIdleTimerDisabled = true
                    model.start()
                }
        }
    }
}
