import SwiftUI

struct ARSettingsSection: View {
    @AppStorage(ARKey.boxes3D) private var boxes3D = true

    var body: some View {
        Section {
            Toggle("3D boxes", isOn: $boxes3D)
        } header: {
            Text("AR")
        } footer: {
            Text("Tap the cube to start. AR mode uses the rear camera with ARKit world tracking. 3D boxes are pinned to the place where an object stands, so they stay put and scale with distance while you move. Objects ARKit cannot place yet keep the normal flat box. Distances come from the AR world when available. Detection runs a little slower in AR mode to leave room for tracking.")
        }
    }
}
