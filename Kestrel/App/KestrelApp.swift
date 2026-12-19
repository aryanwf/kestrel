import SwiftUI

@main
struct KestrelApp: App {
    @State private var model = AppModel()
    @State private var updater = UpdateChecker()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            HUDRootView()
                .environment(model)
                .environment(model.context)
                .environment(model.intel)
                .environment(model.recorder)
                .environment(model.ar)
                .environment(model.benchmark)
                .environment(updater)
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
