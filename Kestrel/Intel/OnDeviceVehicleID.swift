import CoreGraphics

#if canImport(FoundationModels) && KESTREL_FM_IMAGE
import FoundationModels

@available(iOS 27.0, *)
@Generable
struct OnDeviceHostAnswer {
    @Guide(description: "Make of the car, for example Dodge. Empty if unknown.")
    var make: String
    @Guide(description: "Model of the car, for example Challenger. Empty if unknown.")
    var model: String
    @Guide(description: "Production years such as 2015-23. Empty if unknown.")
    var generation: String
    @Guide(description: "Up to 4 short interior clues visible in the image, like PART // DETAIL in capitals, at most 28 characters.")
    var clues: [String]
    @Guide(description: "Confidence from 0 to 1. Use 0 if the interior is not visible.")
    var confidence: Double
}
#endif

/// Offline fallback for host vehicle mode: Apple's on-device model with image input (iOS 27 Foundation
/// Models). Only compiled when the build sets `KESTREL_FM_IMAGE` (iOS 27 SDK); otherwise it reports unavailable.
enum OnDeviceVehicleID {
    static var isAvailable: Bool {
        #if canImport(FoundationModels) && KESTREL_FM_IMAGE
        if #available(iOS 27.0, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    /// Runs on device. `frame` must already be masked (plates and other vehicles blacked out).
    static func identify(_ frame: CGImage) async throws -> HostGuess? {
        #if canImport(FoundationModels) && KESTREL_FM_IMAGE
        if #available(iOS 27.0, *) {
            let session = LanguageModelSession()
            let response = try await session.respond(generating: OnDeviceHostAnswer.self) {
                """
                This frame comes from a phone mounted inside a car, looking forward through the windshield. \
                Identify the car the phone is sitting in using only interior clues: dashboard, steering wheel and \
                its logo, gauge cluster, infotainment screen, vents, shifter, door panel, seats. \
                Ignore other vehicles outside. Black rectangles are masked areas. \
                If the interior is not visible, leave make and model empty and use confidence 0. Do not guess.
                """
                Attachment(frame)
            }
            let answer = response.content
            return HostGuess(make: answer.make, model: answer.model, generation: answer.generation,
                             clues: answer.clues, confidence: answer.confidence)
        }
        #endif
        return nil
    }
}
