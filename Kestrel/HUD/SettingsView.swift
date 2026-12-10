import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage(SettingsKey.apiTier) private var apiTier = APITier.free.rawValue
    @ObservedObject private var quota = QuotaManager.shared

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
    @AppStorage(SettingsKey.boxSmoothing) private var boxSmoothing = true
    @AppStorage(SettingsKey.boxLatencyMs) private var boxLatencyMs = HUDAnimator.defaultLatencyMs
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
                    Picker("API TIER", selection: $apiTier) {
                        Text("FREE").tag(APITier.free.rawValue)
                        Text("PAID").tag(APITier.paid.rawValue)
                    }
                    .pickerStyle(.segmented)
                    if apiTier == APITier.free.rawValue {
                        Text("Free tier: Google may use submitted images to improve its products.")
                            .font(small)
                            .foregroundColor(.secondary)
                    }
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

                if apiTier == APITier.free.rawValue {
                    Section {
                        ForEach(limitModels, id: \.self) { LimitRow(model: $0) }
                        Button("OPEN AI STUDIO RATE LIMITS") {
                            if let url = URL(string: "https://aistudio.google.com/rate-limit") { openURL(url) }
                        }
                    } header: {
                        Text("GEMINI FREE TIER LIMITS")
                    } footer: {
                        Text("Copy RPM, RPD and TPM for each model from the AI Studio rate-limit page (signed in, same project as your key). Blank fields use the grey defaults, which are cautious. The app uses 70% of RPM, keeps 20% of each day for locked and watchlist cars, and turns features off as the day runs down: escalation below 30% left, scene callouts below 40%, host vehicle below 50%. gemini-4-neon is paid only.")
                            .font(small)
                    }
                }

                Section {
                    ForEach(usageModels, id: \.self) { model in
                        UsageRow(model: model, free: apiTier == APITier.free.rawValue, revision: quota.revision)
                    }
                    Text("RESETS \(quota.resetText) LOCAL // MIDNIGHT PACIFIC")
                        .font(small)
                        .foregroundColor(.secondary)
                    Button("RESET TODAY'S COUNTERS", role: .destructive) { quota.resetToday() }
                } header: {
                    Text("GEMINI USAGE TODAY")
                } footer: {
                    Text("Counted by this app only. Other apps on the same key or project use the same limits.")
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
                    Toggle("SMOOTH BOXES", isOn: $boxSmoothing)
                    Stepper("BOX LATENCY \(boxLatencyMs) MS", value: $boxLatencyMs, in: 0...150, step: 10)
                } header: {
                    Text("TRACKING")
                } footer: {
                    Text("Motion shutter caps the exposure at 1/250 s above 11 MPH in good light to cut motion blur. Tracker debug shows tentative and lost tracks, raw detections and the camera-motion readout (TRK n CMC dx,dy). Smooth boxes eases boxes between detections; turn it off to see the raw tracker. Box latency is how far behind the live camera the boxes are drawn so they line up with the preview: raise it if boxes lead a moving object, lower it if they trail.")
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

    private var free: Bool { apiTier == APITier.free.rawValue }

    /// Paid-only models are hidden on the free tier unless one is already selected.
    private func visible(_ models: [String], selected: String) -> [String] {
        let list = free ? models.filter { !Settings.paidOnlyModels.contains($0) || $0 == selected } : models
        return list.contains(selected) ? list : list + [selected]
    }

    private var escalationOptions: [String] {
        visible(Settings.escalationModels, selected: escalationModel)
    }

    private var modelOptions: [String] {
        visible(Settings.geminiModels, selected: geminiModel)
    }

    private var limitModels: [String] {
        Settings.geminiModels.filter { !Settings.paidOnlyModels.contains($0) }
    }

    private var usageModels: [String] {
        var list = [geminiModel]
        if escalationEnabled, !list.contains(escalationModel) { list.append(Settings.effectiveEscalationModel) }
        for model in Settings.geminiModels where !list.contains(model) && quota.today(model).calls > 0 { list.append(model) }
        return list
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


/// Per-model RPM / RPD / TPM entry. Blank fields fall back to the cautious defaults shown as placeholders.
private struct LimitRow: View {
    let model: String
    @State private var rpm = ""
    @State private var rpd = ""
    @State private var tpm = ""

    var body: some View {
        let defaults = Settings.defaultLimits(for: model)
        VStack(alignment: .leading, spacing: 4) {
            Text(model)
            HStack(spacing: 8) {
                field("RPM", text: $rpm, placeholder: "\(defaults.rpm)")
                field("RPD", text: $rpd, placeholder: "\(defaults.rpd)")
                field("TPM", text: $tpm, placeholder: "OFF")
            }
        }
        .onAppear {
            let entered = Settings.enteredLimits(for: model)
            rpm = entered.rpm > 0 ? "\(entered.rpm)" : ""
            rpd = entered.rpd > 0 ? "\(entered.rpd)" : ""
            tpm = entered.tpm > 0 ? "\(entered.tpm)" : ""
        }
        .onChange(of: rpm) { _, _ in save() }
        .onChange(of: rpd) { _, _ in save() }
        .onChange(of: tpm) { _, _ in save() }
    }

    private func field(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundColor(.secondary)
            TextField(placeholder, text: text)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
        }
    }

    private func save() {
        Settings.setEnteredLimits(ModelLimits(rpm: Int(rpm) ?? 0, rpd: Int(rpd) ?? 0, tpm: Int(tpm) ?? 0), for: model)
    }
}

/// Today's calls and tokens for one model.
private struct UsageRow: View {
    let model: String
    let free: Bool
    /// Changes whenever the counters do, so the row redraws.
    let revision: Int

    var body: some View {
        let u = QuotaManager.shared.today(model)
        let limits = Settings.limits(for: model)
        VStack(alignment: .leading, spacing: 2) {
            Text(model)
            if free {
                Text("CALLS \(u.calls)/\(limits.rpd) // LEFT \(max(0, limits.rpd - u.calls))" + (u.exhausted ? " // QUOTA USED" : ""))
            } else {
                Text("CALLS \(u.calls)" + (u.exhausted ? " // QUOTA USED" : ""))
            }
            Text("TOKENS IN \(Self.short(u.prompt)) OUT \(Self.short(u.candidates)) THINK \(Self.short(u.thoughts))")
                .foregroundColor(.secondary)
        }
        .font(.system(size: 11, weight: .regular, design: .monospaced))
    }

    static func short(_ n: Int) -> String {
        n >= 10_000 ? String(format: "%.1fk", Double(n) / 1000) : "\(n)"
    }
}