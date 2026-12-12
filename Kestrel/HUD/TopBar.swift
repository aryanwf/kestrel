import SwiftUI

struct TopBar: View {
    let onSettings: () -> Void
    @ObservedObject var clips: ClipRecorder

    @EnvironmentObject var context: ContextModel
    @EnvironmentObject var intel: IntelService
    @EnvironmentObject var recorder: ScreenRecorder
    @AppStorage(SettingsKey.cleanRecording) private var cleanRecording = false
    @AppStorage(SettingsKey.units) private var units = "metric"
    @AppStorage(NightVisionKey.cameraPosition) private var cameraPosition = CameraPosition.back.rawValue
    @AppStorage(NightVisionKey.nightVision) private var nightVision = false
    @AppStorage(NightVisionKey.failedSensors) private var failedSensors = ""
    @AppStorage(ARKey.enabled) private var arMode = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            statusLine
            Spacer(minLength: 8)
            controls
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 18)
        .background(
            LinearGradient(stops: [.init(color: Color.black.opacity(0.42), location: 0),
                                   .init(color: Color.black.opacity(0.22), location: 0.55),
                                   .init(color: Color.black.opacity(0), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: [.top, .horizontal])
                .allowsHitTesting(false)
        )
    }

    private var statusLine: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            Text(statusText(at: timeline.date))
                .font(HUDStyle.font(14, .medium))
                .foregroundColor(HUDStyle.fg)
                .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                .shadow(color: .black.opacity(0.3), radius: 1, y: 0)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(height: 36)
        }
        .allowsHitTesting(false)
    }

    private func statusText(at date: Date) -> String {
        let metric = units != "imperial"
        var parts = [Format.time(date)]
        if let speed = context.egoSpeedMps, speed * 3.6 >= 3 {
            parts.append(Format.speed(mps: speed, metric: metric))
        }
        if let weather = context.weather {
            let condition = weather.conditions == "UNKNOWN" ? "" : " " + DisplayText.sentence(weather.conditions)
            parts.append(Format.temperature(fahrenheit: weather.temperatureF, metric: metric) + condition)
        }
        return parts.joined(separator: " · ")
    }

    private var controls: some View {
        let hidden = cleanRecording && recorder.isRecording
        return VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 8) {
                if let issue = intel.intelIssue {
                    Button(action: onSettings) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(HUDStyle.amber)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(.ultraThinMaterial))
                    }
                    .accessibilityLabel(issue)
                    .opacity(hidden ? 0 : 1)
                }
                if recorder.isRecording, let start = recorder.startDate {
                    recordingTimer(since: start)
                } else if clips.isRecording, let start = clips.startDate {
                    recordingTimer(since: start)
                }

                if NightVisionSupport.isAvailable(at: CameraPosition(rawValue: cameraPosition) ?? .back, failures: failedSensors) {
                    Button(action: {
                        if !nightVision { arMode = false }
                        nightVision.toggle()
                    }) {
                        Image(systemName: nightVision ? "moon.stars.fill" : "moon.stars")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(nightVision ? NightVisionStyle.tint : HUDStyle.fg)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(.ultraThinMaterial))
                    }
                    .accessibilityLabel(nightVision ? "Turn off night vision" : "Turn on night vision")
                    .opacity(hidden ? 0 : 1)
                    .allowsHitTesting(!hidden)
                }
                if ARSupport.isAvailable, cameraPosition == CameraPosition.back.rawValue {
                    Button(action: toggleAR) {
                        Image(systemName: arMode ? "cube.transparent.fill" : "cube.transparent")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(arMode ? ARStyle.tint : HUDStyle.fg)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(.ultraThinMaterial))
                    }
                    .accessibilityLabel(arMode ? "Turn off AR mode" : "Turn on AR mode")
                    .opacity(hidden ? 0 : 1)
                    .allowsHitTesting(!hidden)
                }
                Button(action: flipCamera) {
                    Image(systemName: "camera.rotate.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(HUDStyle.fg)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(.ultraThinMaterial))
                }
                .accessibilityLabel("Switch camera")
                .opacity(hidden ? 0 : 1)
                .allowsHitTesting(!hidden)
                Button(action: toggleRecording) {
                    Image(systemName: isRecordingAny ? "stop.fill" : "record.circle")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(isRecordingAny ? HUDStyle.red : HUDStyle.fg)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(.ultraThinMaterial))
                }
                .accessibilityLabel(isRecordingAny ? "Stop recording" : (clips.isEnabled ? "Record a 3D clip" : "Record"))
                .opacity(hidden ? 0 : 1)
                Button(action: onSettings) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(HUDStyle.fg)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(.ultraThinMaterial))
                }
                .accessibilityLabel("Settings")
                .opacity(hidden ? 0 : 1)
                .allowsHitTesting(!hidden)
            }
            if let message = recorder.message ?? clips.message {
                Text(message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(.ultraThinMaterial))
                    .allowsHitTesting(false)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func toggleAR() {
        if !arMode { nightVision = false }
        arMode.toggle()
    }

    private var isRecordingAny: Bool { recorder.isRecording || clips.isRecording }

    private func toggleRecording() {
        if clips.isEnabled || clips.isRecording { clips.toggle() } else { recorder.toggle() }
    }

    private func flipCamera() {
        cameraPosition = cameraPosition == CameraPosition.front.rawValue ? CameraPosition.back.rawValue : CameraPosition.front.rawValue
    }

    private func recordingTimer(since start: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            HStack(spacing: 5) {
                Circle().fill(HUDStyle.red).frame(width: 7, height: 7)
                Text(Format.duration(timeline.date.timeIntervalSince(start)))
                    .font(HUDStyle.font(13, .medium))
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Capsule().fill(.ultraThinMaterial))
        }
        .allowsHitTesting(false)
    }
}
