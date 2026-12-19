import Foundation
import Observation
import QuartzCore

@MainActor
@Observable
final class ContextModel {
    var location = LocationSnapshot()
    var weather: WeatherSnapshot?
    var cameraStats = CameraStats()

    let locationService = LocationService()
    let weatherService = WeatherService()

    nonisolated var egoSpeedMps: Double? { locationService.egoSpeedMps }

    @ObservationIgnored private var started = false
    @ObservationIgnored private var timer: Timer?

    func start(camera: CameraService) {
        guard !started else { return }
        started = true

        camera.onStats = { [weak self] stats in
            DispatchQueue.main.async { self?.handle(stats) }
        }
        locationService.onChange = { [weak self] snapshot in
            self?.handle(snapshot)
        }
        weatherService.onChange = { [weak self] snapshot in
            self?.weather = snapshot
        }
        locationService.start()

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    private func handle(_ snapshot: LocationSnapshot) {
        location = snapshot
        if snapshot.fix == .fix {
            weatherService.update(latitude: snapshot.latitude, longitude: snapshot.longitude)
        }
    }

    private func handle(_ stats: CameraStats) {
        guard stats != cameraStats else { return }
        cameraStats = stats
    }

    private func tick() {
        if location.fix == .fix, let time = location.timestamp, Date().timeIntervalSince(time) > 10 {
            location.fix = .searching
        }
    }
}
