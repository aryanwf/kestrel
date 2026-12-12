import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @EnvironmentObject var intel: IntelService
    @AppStorage(SettingsKey.apiTier) private var apiTier = APITier.free.rawValue
    @ObservedObject private var quota = QuotaManager.shared

    @State private var apiKey = Settings.geminiApiKey
    @AppStorage(SettingsKey.aiProvider) private var aiProvider = VisionProviderID.gemini.rawValue
    @AppStorage(SettingsKey.openRouterModel) private var openRouterModel = Settings.defaultOpenRouterModel
    @State private var openRouterKey = Settings.openRouterApiKey
    @State private var openRouterFallback = Settings.openRouterFallback
    @State private var openRouterTestResult: String?
    @State private var openRouterTesting = false
    @AppStorage(SettingsKey.geminiModel) private var geminiModel = Settings.defaultGeminiModel
    @AppStorage(SettingsKey.escalationEnabled) private var escalationEnabled = true
    @AppStorage(SettingsKey.escalationModel) private var escalationModel = Settings.defaultEscalationModel
    @AppStorage(SettingsKey.intelEnabled) private var intelEnabled = true
    @AppStorage(SettingsKey.sceneCalloutsEnabled) private var sceneCallouts = false
    @AppStorage(SettingsKey.showPlates) private var showPlates = true
    @AppStorage(SettingsKey.maskPlates) private var maskPlates = false
    @AppStorage(SettingsKey.visualStyle) private var visualStyle = VisualStyle.futuristic.rawValue
    @AppStorage(SettingsKey.showTrails) private var showTrails = true
    @AppStorage(SettingsKey.showSilhouette) private var showSilhouette = true
    @AppStorage(SettingsKey.followLock) private var followLock = false
    @AppStorage(SettingsKey.perfProfile) private var perfProfile = PerfProfile.balanced.rawValue
    @AppStorage(SettingsKey.perfDebug) private var perfDebug = false
    @ObservedObject private var bench = DetectorBenchmark.shared
    @AppStorage(SettingsKey.units) private var units = "metric"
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
    @AppStorage(SettingsKey.autoUpdateCheck) private var autoUpdateCheck = true
    @AppStorage(SettingsKey.showUpdateBanner) private var showUpdateBanner = true
    @AppStorage(SettingsKey.autoDownloadUpdates) private var autoDownloadUpdates = true
    @AppStorage(SettingsKey.updatesWifiOnly) private var updatesWifiOnly = true
    @EnvironmentObject private var updater: UpdateChecker
    @State private var showInstallSheet = false

    @State private var watchlist: [WatchItem] = []
    @State private var testResult: String?
    @State private var testing = false
    @State private var logCount = 0

    var body: some View {
        NavigationStack {
            Form {
                detectionSection
                displaySection
                if NightVisionSupport.isAvailable { NightVisionSettingsSection() }
                if ARSupport.isAvailable { ARSettingsSection() }
                carIDSection
                openRouterSection
                if apiTier == APITier.free.rawValue, usesGemini { limitsSection }
                if openRouterBucket == QuotaManager.openRouterFreeKey { openRouterLimitsSection }
                usageSection
                watchlistSection
                recordingSection
                advancedSection
                aboutSection
            }
            .tint(HUDStyle.accent)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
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
        .onChange(of: openRouterKey) { _, value in
            Settings.openRouterApiKey = value
            if !Settings.openRouterFallbackIsSet { openRouterFallback = Settings.openRouterFallback }
        }
        .onChange(of: openRouterFallback) { _, value in
            Settings.openRouterFallback = value
        }
        .onChange(of: watchlist) { _, items in
            watchlistJSON = Settings.encodeWatchlist(items)
        }
    }

    private var detectionSection: some View {
        Section {
            Picker("Profile", selection: $perfProfile) {
                ForEach(PerfProfile.allCases, id: \.rawValue) { Text($0.title.capitalized).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            Toggle("Only show confident detections", isOn: $strictDisplay)
            if strictDisplay {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Object confidence \(Int((displayThreshold * 100).rounded()))%")
                    Slider(value: $displayThreshold, in: 0.3...0.9, step: 0.05)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Car ID confidence \(Int((vehicleIDThreshold * 100).rounded()))%")
                    Slider(value: $vehicleIDThreshold, in: 0.5...0.95, step: 0.05)
                }
                Toggle("Ignore tiny, far away objects", isOn: $ignoreTiny)
            }
            Picker("Camera", selection: $cameraLens) {
                Text("Wide 1×").tag("wide")
                Text("Ultra wide 0.5×").tag("ultraWide")
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Detection")
        } footer: {
            Text("Fast: 1080p60 camera, YOLO26n. Coolest and lowest latency. Balanced (default): 1080p45, YOLO26l. Max: 1080p30, YOLO26l on every frame, the most car ID crops. Confident-only mode shows a box after 4 confident detections in a row, and a car make and model only above the car ID confidence. Ultra wide fits more in frame but shortens detection range.")
        }
    }

    private var displaySection: some View {
        Section {
            Picker("Visual style", selection: $visualStyle) {
                ForEach(VisualStyle.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            Toggle("Motion trails", isOn: $showTrails)
                .disabled(visualStyle == VisualStyle.minimal.rawValue)
            Toggle("Target silhouette", isOn: $showSilhouette)
                .disabled(visualStyle == VisualStyle.minimal.rawValue)
            Toggle("Follow locked target", isOn: $followLock)
            Picker("Units", selection: $units) {
                Text("Metric").tag("metric")
                Text("Imperial").tag("imperial")
            }
            .pickerStyle(.segmented)
            Toggle("Outline licence plates", isOn: $showPlates)
        } header: {
            Text("Display")
        } footer: {
            Text("Trails and the silhouette are part of the Futuristic style. Follow zooms and pans the preview to keep a locked target in frame.")
        }
    }

    private var carIDSection: some View {
        Section {
            Toggle("Identify cars with cloud AI", isOn: $intelEnabled)
            if let issue = intel.intelIssue {
                Label(issue, systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(HUDStyle.amber)
            }
            Picker("AI provider", selection: $aiProvider) {
                Text("Gemini").tag(VisionProviderID.gemini.rawValue)
                Text("OpenRouter").tag(VisionProviderID.openRouter.rawValue)
            }
            .pickerStyle(.segmented)
            if usesGemini {
                SecureField("Gemini API key", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("API tier", selection: $apiTier) {
                    Text("Free").tag(APITier.free.rawValue)
                    Text("Paid").tag(APITier.paid.rawValue)
                }
                .pickerStyle(.segmented)
                if apiTier == APITier.free.rawValue {
                    Text("Free tier: Google may use submitted images to improve its products.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Picker("Model", selection: $geminiModel) {
                    ForEach(modelOptions, id: \.self) { Text(Settings.modelLabel($0)).tag($0) }
                }
                Toggle("Ask again when unsure", isOn: $escalationEnabled)
                if escalationEnabled {
                    Picker("Second opinion model", selection: $escalationModel) {
                        ForEach(escalationOptions, id: \.self) { Text(Settings.modelLabel($0)).tag($0) }
                    }
                }
                HStack {
                    Button(testing ? "Testing…" : "Test key") { testKey() }
                        .disabled(testing || apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    Spacer()
                    if let testResult {
                        Text(testResult)
                            .foregroundColor(testResult == "OK" ? .green : .red)
                            .lineLimit(2)
                    }
                }
            } else {
                Text("Cars, locked objects and scene callouts are identified by the OpenRouter model set below.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("Car ID")
        } footer: {
            Text(usesGemini
                 ? "Get a key at aistudio.google.com/apikey. It is stored on this device only. Plate text is never requested. Each car is first identified from up to 2 views; unsure, locked or watchlist cars are asked again with the second opinion model (up to 3 calls per car). gemini-4-neon needs a paid key."
                 : "Plate text is never requested. Each car is identified from up to 2 views. OpenRouter has one model here, so there is no second opinion step.")
        }
    }

    private var openRouterSection: some View {
        Section {
            SecureField("OpenRouter API key", text: $openRouterKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Model ID", text: $openRouterModel, prompt: Text(Settings.defaultOpenRouterModel))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if usesGemini {
                Toggle("Use OpenRouter as backup when Gemini is rate limited or out of quota", isOn: $openRouterFallback)
            }
            HStack {
                Button(openRouterTesting ? "Testing…" : "Test key") { testOpenRouterKey() }
                    .disabled(openRouterTesting || openRouterKey.trimmingCharacters(in: .whitespaces).isEmpty)
                Spacer()
                if let openRouterTestResult {
                    Text(openRouterTestResult)
                        .foregroundColor(openRouterTestResult == "OK" ? .green : .red)
                        .lineLimit(2)
                }
            }
        } header: {
            Text("OpenRouter")
        } footer: {
            Text("Get a key at openrouter.ai/settings/keys. It is kept in the Keychain on this device. The default model nvidia/nemotron-3.5-super-vl:free costs nothing, but the free endpoint may log and train on the prompts and images you send. Free limits are 20 requests a minute and 50 a day, or 1000 a day once you have bought 10 credits.")
        }
    }

    private var openRouterLimitsSection: some View {
        Section {
            LimitRow(model: QuotaManager.openRouterFreeKey, title: "OpenRouter free models (shared)", showsTokens: false)
        } header: {
            Text("OpenRouter free limits")
        } footer: {
            Text("All :free models share one limit. The default is the cautious 20 per minute and 50 per day. If you have bought 10 credits or more, enter 1000 per day. Counted by this app only; the day resets at 00:00 UTC.")
        }
    }

    private var limitsSection: some View {
        Section {
            ForEach(limitModels, id: \.self) { LimitRow(model: $0) }
            Button("Open AI Studio rate limits") {
                if let url = URL(string: "https://aistudio.google.com/rate-limit") { openURL(url) }
            }
        } header: {
            Text("Car ID free tier limits")
        } footer: {
            Text("Copy RPM, RPD and TPM for each model from the AI Studio rate-limit page (signed in, same project as your key). Blank fields use the grey defaults, which are cautious. The app uses 70% of RPM, keeps 20% of each day for locked and watchlist cars, and turns features off as the day runs down: second opinions below 30% left, scene callouts below 40%, host vehicle below 50%.")
        }
    }

    private var usageSection: some View {
        Section {
            ForEach(usageModels, id: \.self) { model in
                UsageRow(model: model, free: quota.limited(model), revision: quota.revision)
            }
            if usesGemini {
                Text("Gemini resets at \(quota.resetText) local time (midnight Pacific).")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            if openRouterBucket != nil {
                Text("OpenRouter resets at \(quota.resetTime(for: QuotaManager.openRouterFreeKey)) local time (midnight UTC).")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            Button("Reset today's counters", role: .destructive) { quota.resetToday() }
        } header: {
            Text("Car ID usage today")
        } footer: {
            Text("Counted by this app only. Other apps on the same key or project use the same limits.")
        }
    }

    private var watchlistSection: some View {
        Section {
            ForEach($watchlist) { $item in
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Describe the car, e.g. silver C6 Corvette", text: $item.description)
                    TextField("Name on the lock card (optional)", text: $item.label)
                        .foregroundColor(.secondary)
                }
            }
            .onDelete { watchlist.remove(atOffsets: $0) }
            Button("Add watchlist entry") { watchlist.append(WatchItem(description: "")) }
        } header: {
            Text("Lock and watchlist")
        } footer: {
            Text("Tap a box to lock it, tap empty space to lock what is under your finger, or drag a rectangle. Double-tap or tap ✕ on the card to unlock. A car that matches a watchlist entry is locked automatically when nothing else is locked.")
        }
    }

    private var recordingSection: some View {
        Section {
            Toggle("Hide buttons while recording", isOn: $cleanRecording)
            Toggle("Record microphone", isOn: $recordMic)
        } header: {
            Text("Recording")
        } footer: {
            Text("With the buttons hidden, tap where the record button was to stop. When you stop, iOS lets you save the clip to Photos.")
        }
    }

    private var aboutSection: some View {
        Section("About") {
            LabeledContent("Version", value: "\(BuildInfo.version) (build \(BuildInfo.build))")
            LabeledContent("Commit", value: BuildInfo.shortCommit)
            LabeledContent("Device", value: NightVisionSupport.hardwareIdentifier)
            LabeledContent("Depth sensors", value: NightVisionSupport.detectedDescription)
            Toggle("Check for updates automatically", isOn: $autoUpdateCheck)
            Toggle("Show update banner", isOn: $showUpdateBanner)
            if updater.installer.support.isAvailable {
                Toggle("Download updates automatically", isOn: $autoDownloadUpdates)
                if autoDownloadUpdates {
                    Toggle("Only on Wi-Fi", isOn: $updatesWifiOnly)
                }
            }
            Button(updater.checking ? "Checking…" : "Check for updates") {
                Task { await updater.check() }
            }
            .disabled(updater.checking)
            if let update = updater.updateAvailable {
                Button("Update to \(update.version ?? "build \(update.build)")") { updater.install { showInstallSheet = true } }
                if let notes = update.notes, !notes.isEmpty {
                    Text(notes).font(.footnote).foregroundColor(.secondary)
                }
            } else if updater.checkedOnce, !updater.checking {
                Text("You are up to date.").font(.footnote).foregroundColor(.secondary)
            }
        }
        .updateInstallSheet(isPresented: $showInstallSheet)
    }

    private var advancedSection: some View {
        Section {
            Toggle("Tracker debug", isOn: $trackerDebug)
            Toggle("Performance line", isOn: $perfDebug)
            Toggle("Smooth boxes", isOn: $boxSmoothing)
            Stepper("Box latency \(boxLatencyMs) ms", value: $boxLatencyMs, in: 0...150, step: 10)
            Toggle("Motion shutter", isOn: $motionShutter)
            Toggle("Scene callouts", isOn: $sceneCallouts)
            Toggle("Host vehicle mode", isOn: $hostVehicleMode)
            Toggle("Mask plates", isOn: $maskPlates)
            Button(bench.running ? bench.status : "Run benchmark") { bench.start() }
                .disabled(bench.running)
            if !bench.running, !bench.status.isEmpty, bench.status != "Done" {
                Text(bench.status).foregroundColor(.red)
            }
            if let report = bench.report {
                Text(report.text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                HStack {
                    Button("Apply recommendation") { bench.applyRecommendation() }
                    Spacer()
                    ShareLink(item: report.text) { Text("Share") }
                }
            }
            ShareLink(item: SessionLogCSV(log: .shared), preview: SharePreview("kestrel-session.csv")) {
                Text("Export session log (CSV)")
            }
            ShareLink(item: SessionLogJSON(log: .shared), preview: SharePreview("kestrel-session.json")) {
                Text("Export session log (JSON)")
            }
            Button("Clear session log (\(logCount) tracks)", role: .destructive) {
                SessionLog.shared.clear()
                logCount = 0
            }
        } header: {
            Text("Advanced")
        } footer: {
            Text("Tracker debug and the performance line add a small text block at the bottom of the screen, and tracker debug draws tentative and lost tracks (dashed). Box latency is how far behind the live camera the boxes are drawn so they line up with the preview: raise it if boxes lead a moving object, lower it if they trail. Motion shutter caps the exposure at 1/250 s in good light above about 18 km/h. Scene callouts and host vehicle mode send camera frames to Gemini every few seconds and are off by default. Mask plates blacks out plates on the screen and in car crops. The session log has per-track summaries only: no plate text, no images. The benchmark times the five detectors on live frames for about 3 s each; hold the phone still.")
        }
    }

    private var free: Bool { apiTier == APITier.free.rawValue }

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

    private var usesGemini: Bool { aiProvider != VisionProviderID.openRouter.rawValue }

    private var openRouterBucket: String? {
        let key = QuotaManager.openRouterKey(for: Settings.openRouterModel)
        let inUse = !usesGemini || !openRouterKey.trimmingCharacters(in: .whitespaces).isEmpty || quota.today(key).calls > 0
        return inUse ? key : nil
    }

    private var usageModels: [String] {
        var list: [String] = []
        if usesGemini {
            list.append(geminiModel)
            if escalationEnabled, !list.contains(escalationModel) { list.append(Settings.effectiveEscalationModel) }
            for model in Settings.geminiModels where !list.contains(model) && quota.today(model).calls > 0 { list.append(model) }
        }
        if let bucket = openRouterBucket { list.append(bucket) }
        return list
    }

    private func testOpenRouterKey() {
        openRouterTesting = true
        openRouterTestResult = nil
        let key = openRouterKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = Settings.openRouterModel
        Task {
            let result = await OpenRouterProvider(timeout: 20).testKey(apiKey: key, model: model)
            await MainActor.run {
                openRouterTestResult = result
                openRouterTesting = false
            }
        }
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

private struct LimitRow: View {
    let model: String
    var title: String?
    var showsTokens = true
    @State private var rpm = ""
    @State private var rpd = ""
    @State private var tpm = ""

    var body: some View {
        let defaults = Settings.defaultLimits(for: model)
        VStack(alignment: .leading, spacing: 4) {
            Text(title ?? model)
            HStack(spacing: 8) {
                field("RPM", text: $rpm, placeholder: "\(defaults.rpm)")
                field("RPD", text: $rpd, placeholder: "\(defaults.rpd)")
                if showsTokens { field("TPM", text: $tpm, placeholder: "Off") }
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

private struct UsageRow: View {
    let model: String
    let free: Bool

    let revision: Int

    var body: some View {
        let u = QuotaManager.shared.today(model)
        let limits = Settings.limits(for: model)
        VStack(alignment: .leading, spacing: 2) {
            Text(QuotaManager.isOpenRouter(model) ? "OpenRouter" + (model == QuotaManager.openRouterFreeKey ? " free models" : " " + String(model.dropFirst(3))) : model)
            if free {
                Text("\(u.calls) of \(limits.rpd) calls, \(max(0, limits.rpd - u.calls)) left" + (u.exhausted ? " · limit reached" : ""))
                    .font(.footnote)
            } else {
                Text("\(u.calls) calls" + (u.exhausted ? " · limit reached" : ""))
                    .font(.footnote)
            }
            Text("Tokens in \(Self.short(u.prompt)), out \(Self.short(u.candidates)), thinking \(Self.short(u.thoughts))")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    static func short(_ n: Int) -> String {
        n >= 10_000 ? String(format: "%.1fk", Double(n) / 1000) : "\(n)"
    }
}
