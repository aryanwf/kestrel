import SwiftUI

@main
struct KestrelApp: App {
    @StateObject private var model = AppModel()
    @StateObject private var updater = UpdateChecker()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            HUDRootView()
                .environmentObject(model)
                .environmentObject(model.context)
                .environmentObject(model.intel)
                .environmentObject(model.recorder)
                .environmentObject(model.ar)
                .environmentObject(updater)
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
                .onAppear {
                    UIApplication.shared.isIdleTimerDisabled = true
                    model.start()
                    updater.checkIfDue()
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        UIApplication.shared.isIdleTimerDisabled = true
                        model.resume()
                        updater.checkIfDue()
                    case .background:
                        UIApplication.shared.isIdleTimerDisabled = false
                        model.pause()
                    default:
                        break
                    }
                }
        }
    }
}
