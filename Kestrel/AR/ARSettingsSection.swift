import SwiftUI

struct ARSettingsSection: View {
    @AppStorage(ARKey.boxes3D) private var boxes3D = true
    @AppStorage(ARKey.dustMap) private var dustMap = false
    @AppStorage(ARKey.dotsOnly) private var dotsOnly = false
    @AppStorage(ARKey.grid) private var grid = true
    @AppStorage(ARKey.autoPulse) private var autoPulse = false
    @AppStorage(ARKey.pulseInterval) private var pulseInterval = 10.0
    @AppStorage(ARKey.intensity) private var intensity = 0.7

    var body: some View {
        Section {
            Toggle("3D boxes", isOn: $boxes3D)
            Toggle("Dust map", isOn: $dustMap)
            Toggle("Dots only", isOn: $dotsOnly)
                .disabled(!dustMap)
            Toggle("Scanning grid", isOn: $grid)
            Toggle("Auto pulse", isOn: $autoPulse)
            if autoPulse {
                Picker("Pulse interval", selection: $pulseInterval) {
                    ForEach([5.0, 10.0, 20.0, 30.0], id: \.self) { Text("\(Int($0)) s").tag($0) }
                }
                .pickerStyle(.segmented)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Effect intensity \(Int((intensity * 100).rounded()))%")
                Slider(value: $intensity, in: 0.2...1)
            }
        } header: {
            Text("AR")
        } footer: {
            Text("Tap the cube to start. AR mode uses the rear camera with ARKit world tracking. 3D boxes are pinned to the place where an object stands, so they stay put and scale with distance while you move. Objects ARKit cannot place yet keep the normal flat box. Distances come from the AR world when available. Dust map builds a glowing dot map of the world as you move, with faint dots on detected surfaces, coloured by distance. Dots only hides the camera image. The scanning grid draws on every surface ARKit finds. A scan pulse sweeps across the grid and dust on lock-on, on a double-tap, and optionally at an interval. Detection runs a little slower in AR mode to leave room for tracking.")
        }
    }
}
