import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var apiKey = Settings.geminiApiKey
    @AppStorage(SettingsKey.geminiModel) private var geminiModel = Settings.defaultGeminiModel
    @AppStorage(SettingsKey.escalationEnabled) private var escalationEnabled = true
    @AppStorage(SettingsKey.escalationModel) private var escalationModel = Settings.defaultEscalationModel
    @AppStorage(SettingsKey.unitName) private var unitName = Settings.defaultUnitName
    @AppStorage(SettingsKey.intelEnabled) private var intelEnabled = true
    @AppStorage(SettingsKey.sceneCalloutsEnabled) private var sceneCallouts = true
    @AppStorage(SettingsKey.showPlates) private var showPlates = true
    @AppStorage(SettingsKey.maskPlates) private var maskPlates = false
    @AppStorage(SettingsKey.perfProfile) private var perfProfile = PerfProfile.balanced.rawValue
    @AppStorage(SettingsKey.balancedUsesM) private var balancedUsesM = false
    @AppStorage(SettingsKey.perfDebug) private var perfDebug = false
    @ObservedObject private var bench = DetectorBenchmark.shared
    @AppStorage(SettingsKey.units) private var units = "imperial"
    @AppStorage(SettingsKey.cameraLens) private var cameraLens = "wide"
    @AppStorage(SettingsKey.cleanRecording) private var cleanRecording = false
    @AppStorage(SettingsKey.recordMic) private var recordMic = false
    @AppStorage(SettingsKey.hostVehicleMode) private var hostVehicleMode = false
    @AppStorage(SettingsKey.motionShutter) private var motionShutter = true
    @AppStorage(SettingsKey.trackerDebug) private var trackerDebug = false
    @AppStorage(SettingsKey.watchlist) private var watchlistJSON = "[]"
    @AppStorage(SettingsKey.strictDisplay) private var strictDisplay = true
    @AppStorage(SettingsKey.displayThreshold) private var displayThreshold = Settings.defaultDisplayThreshold
    @AppStorage(SettingsKey.vehicleIDThreshold) private var vehicleIDThreshold = Settings.defaultVehicleIDThreshold
    @AppStorage(SettingsKey.ignoreTiny) private var ignoreTiny = true

    @State private var watchlist: [WatchItem] = []
    @State private var testResult: String?
    @State private var testing = false
    @State private var logCount = 0

    private let mono = Font.system(size: 13, weight: .semibold, design: .monospaced)
    private let small = Font.system(size: 11, weight: .regular, design: .monospaced)

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("INTEL ENABLED", isOn: $intelEnabled)
                    Toggle("SCENE CALLOUTS", isOn: $sceneCallouts)
                    Toggle("HOST VEHICLE MODE", isOn: $hostVehicleMode)
                    SecureField("GEMINI API KEY", text: $apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("MODEL", selection: $geminiModel) {
                        ForEach(modelOptions, id: \.self) { Text(Settings.modelLabel($0)).tag($0) }
                    }
                    Toggle("ESCALATE UNSURE CARS", isOn: $escalationEnabled)
                    if escalationEnabled {
                        Picker("ESCALATION MODEL", selection: $escalationModel) {
                            ForEach(escalationOptions, id: \.self) { Text(Settings.modelLabel($0)).tag($0) }
                        }
                    }
                    HStack {
                        Button(testing ? "TESTING..." : "TEST KEY") { testKey() }
                            .disabled(testing || apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                        Spacer()
                        if let testResult {
                            Text(testResult)
                                .foregroundColor(testResult == "OK" ? .green : .red)
                                .lineLimit(2)
                        }
                    }
                } header: {
                    Text("INTEL // GEMINI")
                } footer: {
                    Text("Key from aistudio.google.com/apikey. Stored on this device only. Plate text is never requested. Host vehicle mode sends a camera frame every few seconds to identify the car you are sitting in. Each car is first identified with MODEL from up to 2 views; unsure, locked or watchlist cars are asked again with the escalation model (up to 3 calls per car). gemini-4-neon needs a paid key.")
                        .font(small)
                }

                Section {
                    ForEach($watchlist) { $item in
                        VStack(alignment: .leading, spacing: 4) {
                            TextField("DESCRIPTION, E.G. SILVER C6 CORVETTE", text: $item.description)
                            TextField("LABEL (OPTIONAL)", text: $item.label)
                                .textInputAutocapitalization(.characters)
                                .foregroundColor(.secondary)
                        }
                    }
                    .onDelete { watchlist.remove(atOffsets: $0) }
                    Button("+ ADD WATCHLIST ENTRY") { watchlist.append(WatchItem(description: "")) }
                } header: {
                    Text("WATCHLIST")
                } footer: {
                    Text("A match becomes the red TARGET. Tap a vehicle box to lock it by hand.")
                        .font(small)
                }

                Section("HUD") {
                    TextField("UNIT NAME", text: $unitName)
                        .textInputAutocapitalization(.characters)
                    Toggle("SHOW PLATES", isOn: $showPlates)
                    Toggle("MASK PLATES", isOn: $maskPlates)
                    Picker("UNITS", selection: $units) {
                        Text("IMPERIAL").tag("imperial")
                        Text("METRIC").tag("metric")
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    Toggle("STRICT DISPLAY", isOn: $strictDisplay)
                    if strictDisplay {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(format: "DISPLAY CONFIDENCE %.2f", displayThreshold))
                            Slider(value: $displayThreshold, in: 0.3...0.9, step: 0.05)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(format: "VEHICLE ID CONFIDENCE %.2f", vehicleIDThreshold))
                            Slider(value: $vehicleIDThreshold, in: 0.5...0.95, step: 0.05)
                        }
                        Toggle("IGNORE TINY OBJECTS", isOn: $ignoreTiny)
                    }
                } header: {
                    Text("CONFIDENCE")
                } footer: {
                    Text("Strict display shows only objects the app is sure about: a box needs 4 confident detections in a row and a smoothed confidence at the threshold (signs and signals +0.05, other objects +0.10), then stays until it drops 0.1 below. Class, colour, signal state and range are omitted unless steady. Car make and model appear only above the vehicle ID confidence; generation, years and spec need 0.85 or a CONFIRMED ID. Scene callouts and the host vehicle need Gemini's confidence at the threshold. Off shows everything. Tracker debug still draws hidden tracks (dim, dashed).")
                        .font(small)
                }

                Section {
                    ShareLink(item: SessionLogCSV(log: .shared), preview: SharePreview("kestrel-session.csv")) {
                        Text("EXPORT CSV")
                    }
                    ShareLink(item: SessionLogJSON(log: .shared), preview: SharePreview("kestrel-session.json")) {
                        Text("EXPORT JSON")
                    }
                    Button("CLEAR LOG", role: .destructive) {
                        SessionLog.shared.clear()
                        logCount = 0
                    }
                } header: {
                    Text("SESSION LOG // \(logCount) TRACKS")
                } footer: {
                    Text("Per-track summaries only. No plate text, no images.")
                        .font(small)
                }

                Section {
                    Toggle("CLEAN RECORDING", isOn: $cleanRecording)
                    Toggle("RECORD MICROPHONE", isOn: $recordMic)
                } header: {
                    Text("RECORDING")
                } footer: {
                    Text("Clean hides the gear and REC buttons while recording; tap where REC was to stop. Press REC on the HUD to start; when you stop, iOS lets you save the clip to Photos.")
                        .font(small)
                }

                Section {
                    Picker("LENS", selection: $cameraLens) {
                        Text("1X // WIDE").tag("wide")
                        Text("0.5X // ULTRA").tag("ultraWide")
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("CAMERA")
                } footer: {
                    Text("Ultra-wide fits more cars in frame but shortens detection range. Switches live.")
                        .font(small)
                }

                Section {
                    Toggle("MOTION SHUTTER", isOn: $motionShutter)
                    Toggle("TRACKER DEBUG", isOn: $trackerDebug)
                } header: {
                    Text("TRACKING")
                } footer: {
                    Text("Motion shutter caps the exposure at 1/250 s above 11 MPH in good light to cut motion blur. Tracker debug shows tentative and lost tracks, raw detections and the camera-motion readout (TRK n CMC dx,dy).")
                        .font(small)
                }

                Section {
                    Picker("PROFILE", selection: $perfProfile) {
                        ForEach(PerfProfile.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    if perfProfile == PerfProfile.balanced.rawValue {
                        Picker("BALANCED DETECTOR", selection: $balancedUsesM) {
                            Text("S // YOLO26S").tag(false)
                            Text("M // YOLO26M").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                    Toggle("PERF LINE IN FOOTER", isOn: $perfDebug)
                    Button(bench.running ? bench.status : "BENCHMARK") { bench.start() }
                        .disabled(bench.running)
                    if !bench.running, !bench.status.isEmpty, bench.status != "DONE" {
                        Text(bench.status).foregroundColor(.red)
                    }
                    if let report = bench.report {
                        Text(report.text)
                            .font(small)
                            .textSelection(.enabled)
                        HStack {
                            Button("APPLY RECOMMENDATION") { bench.applyRecommendation() }
                            Spacer()
                            ShareLink(item: report.text) { Text("SHARE") }
                        }
                    }
                } header: {
                    Text("PERFORMANCE")
                } footer: {
                    Text("FAST: 1080p60 camera, YOLO26n. Coolest and lowest latency. BALANCED (default): 1080p45, YOLO26s or m. The extra 5.5 ms per frame buys plates on 5 vehicles, an always-accurate target lock and more vehicle-ID crops; detection drops to 30 Hz when the phone is hot. MAX: 1080p30, YOLO26m on every frame, plates every frame, the most ID crops; falls back to YOLO26s when hot and runs warm. Switches live. BENCHMARK times the three detectors on live frames for about 3 s each (camera running, phone held still); send the result text back to tune the profiles.")
                        .font(small)
                }
            }
            .font(mono)
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .listRowBackground(Color(white: 0.1))
            .tint(HUDStyle.amber)
            .navigationTitle("KESTREL // SETTINGS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("DONE") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            watchlist = Settings.decodeWatchlist(watchlistJSON)
            logCount = SessionLog.shared.count
        }
        .onChange(of: apiKey) { _, value in
            Settings.geminiApiKey = value
        }
        .onChange(of: watchlist) { _, items in
            watchlistJSON = Settings.encodeWatchlist(items)
        }
    }

    private var escalationOptions: [String] {
        Settings.escalationModels.contains(escalationModel) ? Settings.escalationModels : Settings.escalationModels + [escalationModel]
    }

    private var modelOptions: [String] {
        Settings.geminiModels.contains(geminiModel) ? Settings.geminiModels : Settings.geminiModels + [geminiModel]
    }

    private func testKey() {
        testing = true
        testResult = nil
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = geminiModel
        Task {
            let result = await GeminiClient(timeout: 10).testKey(apiKey: key, model: model)
            await MainActor.run {
                testResult = result
                testing = false
            }
        }
    }
}
