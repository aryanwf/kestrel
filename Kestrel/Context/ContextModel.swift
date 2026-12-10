import Foundation
import QuartzCore

/// Aggregates location, weather, sun and camera stats into preformatted HUD strings.
/// All @Published values are mutated on the main thread only.
final class ContextModel: ObservableObject {
    @Published var locLine = "LOC // NO GPS FIX"
    @Published var envLine = "ENV // NO DATA"
    @Published var sunLine = "SUN // NO LOCATION"
    @Published var camLine = "CAM // --"

    @Published var location = LocationSnapshot()
    @Published var weather: WeatherSnapshot?
    @Published var cameraStats = CameraStats()

    let locationService = LocationService()
    let weatherService = WeatherService()

    /// Ego speed in m/s from GPS; nil when unknown or stale. Safe to read from any thread.
    var egoSpeedMps: Double? { locationService.egoSpeedMps }

    private var started = false
    private var timer: Timer?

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
            self?.refreshEnv()
        }
        locationService.start()

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    // MARK: Clock

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    /// "2026-12-10 14:02:33.47" in local time, with centiseconds.
    func clock(_ date: Date = Date()) -> String {
        let centis = min(99, Int(date.timeIntervalSince1970.truncatingRemainder(dividingBy: 1) * 100))
        return String(format: "%@.%02d", Self.clockFormatter.string(from: date), centis)
    }

    // MARK: Updates

    private func handle(_ snapshot: LocationSnapshot) {
        location = snapshot
        refreshLoc()
        refreshSun()
        if snapshot.fix == .fix {
            weatherService.update(latitude: snapshot.latitude, longitude: snapshot.longitude)
        }
    }

    private func handle(_ stats: CameraStats) {
        guard stats != cameraStats else { return }
        cameraStats = stats
        var line = "CAM // \(stats.lensLabel) ISO \(Int(stats.iso.rounded())) \(stats.shutterLabel)"
        if let kelvin = stats.whiteBalanceKelvin { line += " WB \(kelvin)K" }
        if !stats.formatLabel.isEmpty { line += "  \(stats.formatLabel)" }
        if stats.fieldOfView > 0 { line += " FOV \(Int(stats.fieldOfView.rounded()))°" }
        set(\.camLine, line)
    }

    private func tick() {
        // A fix older than 10 s counts as lost (e.g. tunnel).
        if location.fix == .fix, let time = location.timestamp, Date().timeIntervalSince(time) > 10 {
            location.fix = .searching
        }
        refreshLoc()
        refreshSun()
    }

    private func set(_ path: ReferenceWritableKeyPath<ContextModel, String>, _ value: String) {
        // Published properties are private(set); this helper keeps redundant publishes away.
        guard self[keyPath: path] != value else { return }
        self[keyPath: path] = value
    }

    // MARK: Formatting

    private func refreshLoc() {
        guard location.fix == .fix else {
            set(\.locLine, "LOC // NO GPS FIX")
            return
        }
        let lat = location.latitude, lon = location.longitude
        var line = String(format: "LOC // %.4f%@ %.4f%@", abs(lat), lat >= 0 ? "N" : "S", abs(lon), lon >= 0 ? "E" : "W")
        if let acc = location.horizontalAccuracy { line += " ±\(Int(acc.rounded()))M" }
        if let speed = egoSpeedMps { line += "  \(Int((speed * 2.23694).rounded()))MPH" }
        if let heading = location.heading ?? location.course {
            let deg = Int(heading.rounded()) % 360
            line += String(format: "  HDG %03d° ", deg) + SunCalc.compassPoint(heading)
        }
        set(\.locLine, line)
    }

    private func refreshEnv() {
        guard let w = weather else {
            set(\.envLine, "ENV // NO DATA")
            return
        }
        var line = "ENV // \(Int(w.temperatureF.rounded()))°F \(w.conditions)"
        if let chance = w.precipChance { line += "  PRECIP \(chance)%" }
        line += "  WIND \(Int(w.windMph.rounded()))MPH"
        set(\.envLine, line)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    private func refreshSun() {
        guard location.fix == .fix else {
            // Keep the last line if we ever had a fix; otherwise show the placeholder.
            return
        }
        let now = Date()
        let lat = location.latitude, lon = location.longitude
        let pos = SunCalc.position(date: now, latitude: lat, longitude: lon)
        let times = SunCalc.times(date: now, latitude: lat, longitude: lon)
        let timeText = { (d: Date) in Self.timeFormatter.string(from: d) }

        let up = pos.altitude > -0.833
        if up {
            var line = String(format: "SUN // ELEV %.1f°  AZ %03d° %@", pos.altitude, Int(pos.azimuth.rounded()) % 360,
                              SunCalc.compassPoint(pos.azimuth))
            if let sunset = times.sunset, sunset > now {
                line += "  SUNSET \(timeText(sunset)) (\(Self.remaining(sunset.timeIntervalSince(now))))"
            }
            set(\.sunLine, line)
        } else {
            var line = "SUN // BELOW HORIZON"
            var rise = times.sunrise
            if rise == nil || rise! <= now {
                rise = SunCalc.times(date: now.addingTimeInterval(86_400), latitude: lat, longitude: lon).sunrise
            }
            if let rise, rise > now { line += "  SUNRISE \(timeText(rise))" }
            set(\.sunLine, line)
        }
    }

    private static func remaining(_ seconds: TimeInterval) -> String {
        let minutes = max(0, Int((seconds / 60).rounded()))
        return minutes >= 60 ? "\(minutes / 60)H\(String(format: "%02d", minutes % 60))M" : "\(minutes)M"
    }
}
