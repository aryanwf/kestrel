import Foundation

struct PipelinePolicy: Equatable {
    static let seriousGrace = 15.0
    static let nightHz = 10
    static let nightLitThreshold: Float = 0.12
    static let nightDarkThreshold: Float = 0.08

    static func arMaxHz(thermal: ProcessInfo.ThermalState) -> Int {
        thermal == .nominal ? 45 : 30
    }

    var profile: PerfProfile
    var thermal: ProcessInfo.ThermalState
    var thermalSince: CFTimeInterval
    var nightActive = false
    var nightLit = true
    var arActive = false
    var scanActive = false
    var pausesVehicleJobs = false

    func effectiveThermal(at now: CFTimeInterval) -> ProcessInfo.ThermalState {
        if thermal == .serious, now - thermalSince < Self.seriousGrace { return .fair }
        return thermal
    }

    mutating func setThermal(_ state: ProcessInfo.ThermalState, at now: CFTimeInterval) {
        if state != thermal { thermalSince = now }
        thermal = state
    }

    mutating func setSceneLight(_ value: Float) {
        if value > Self.nightLitThreshold {
            nightLit = true
        } else if value < Self.nightDarkThreshold {
            nightLit = false
        }
    }

    var wantedDetector: DetectorChoice {
        nightActive ? .s : profile.detector(thermal: thermal)
    }

    var allowsDetector: Bool {
        !(nightActive && !nightLit) && !scanActive
    }

    static func cappedHz(profile: PerfProfile, arActive: Bool, thermal: ProcessInfo.ThermalState, adaptiveHalved: Bool) -> Int {
        let profileHz = profile.detectHz(thermal: thermal, adaptiveHalved: adaptiveHalved)
        return arActive ? min(profileHz, arMaxHz(thermal: thermal)) : profileHz
    }

    func detectHz(thermal: ProcessInfo.ThermalState, adaptiveHalved: Bool) -> Int {
        if nightActive { return Self.nightHz }
        return Self.cappedHz(profile: profile, arActive: arActive, thermal: thermal, adaptiveHalved: adaptiveHalved)
    }

    func nightStatus(model: DetectorChoice) -> String? {
        guard nightActive else { return nil }
        return nightLit ? "DET \(model.letter) NIGHT \(Self.nightHz)HZ" : "DET PAUSED DARK"
    }

    func allowsAdaptiveRate(inputInterval: Double) -> Bool {
        profile != .maximum && profile != .ultra && inputInterval < 1.0 / (Double(profile.cameraFPS) * 0.75)
    }

    var tracksDetectorBudget: Bool { profile == .ultra }
}
