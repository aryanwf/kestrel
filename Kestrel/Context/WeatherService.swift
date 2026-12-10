import CoreLocation
import Foundation

struct WeatherSnapshot {
    var temperatureF: Double
    var conditions: String
    /// Percent, nil if unavailable.
    var precipChance: Int?
    var windMph: Double
    var isDay: Bool
}

/// Open-Meteo current conditions. Use on the main thread.
final class WeatherService {
    /// Called on the main thread with each new snapshot.
    var onChange: ((WeatherSnapshot) -> Void)?

    private var lastFetch: Date?
    private var lastLocation: CLLocation?
    private var inFlight = false

    private let refreshInterval: TimeInterval = 600
    private let refreshDistance: CLLocationDistance = 2000
    private let retryInterval: TimeInterval = 60

    /// Call with every location update. Fetches when due (10 min, or moved more than 2 km).
    func update(latitude: Double, longitude: Double) {
        guard !inFlight else { return }
        let here = CLLocation(latitude: latitude, longitude: longitude)
        if let last = lastFetch, let lastLocation {
            let age = Date().timeIntervalSince(last)
            let moved = here.distance(from: lastLocation) > refreshDistance
            if age < refreshInterval && !moved { return }
        }
        fetch(here)
    }

    private func fetch(_ location: CLLocation) {
        var comps = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        comps.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.4f", location.coordinate.latitude)),
            URLQueryItem(name: "longitude", value: String(format: "%.4f", location.coordinate.longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code,precipitation,cloud_cover,wind_speed_10m,is_day"),
            URLQueryItem(name: "hourly", value: "precipitation_probability"),
            URLQueryItem(name: "forecast_days", value: "1"),
            URLQueryItem(name: "temperature_unit", value: "fahrenheit"),
            URLQueryItem(name: "wind_speed_unit", value: "mph"),
            URLQueryItem(name: "timezone", value: "auto"),
        ]
        guard let url = comps.url else { return }

        inFlight = true
        // Failed fetches retry after a minute rather than waiting the full interval.
        lastFetch = Date().addingTimeInterval(retryInterval - refreshInterval)
        lastLocation = location

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            var result: WeatherSnapshot?
            if let data, let reply = try? JSONDecoder().decode(Reply.self, from: data) {
                result = Self.snapshot(from: reply)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight = false
                if let result {
                    self.lastFetch = Date()
                    self.onChange?(result)
                }
            }
        }.resume()
    }

    // MARK: Decoding

    private struct Reply: Decodable {
        struct Current: Decodable {
            let time: String
            let temperature_2m: Double
            let weather_code: Int
            let wind_speed_10m: Double
            let is_day: Int
        }
        struct Hourly: Decodable {
            let precipitation_probability: [Int?]
        }
        let current: Current
        let hourly: Hourly?
    }

    private static func snapshot(from reply: Reply) -> WeatherSnapshot {
        // current.time looks like "2026-12-10T14:00"; the hour indexes the hourly arrays.
        var chance: Int?
        if let hourly = reply.hourly, reply.current.time.count >= 13 {
            let start = reply.current.time.index(reply.current.time.startIndex, offsetBy: 11)
            let end = reply.current.time.index(start, offsetBy: 2)
            if let hour = Int(reply.current.time[start..<end]), hour < hourly.precipitation_probability.count {
                chance = hourly.precipitation_probability[hour]
            }
        }
        return WeatherSnapshot(
            temperatureF: reply.current.temperature_2m,
            conditions: conditions(forCode: reply.current.weather_code),
            precipChance: chance,
            windMph: reply.current.wind_speed_10m,
            isDay: reply.current.is_day == 1
        )
    }

    /// WMO weather interpretation codes as used by Open-Meteo.
    static func conditions(forCode code: Int) -> String {
        switch code {
        case 0: return "CLEAR"
        case 1: return "MOSTLY CLEAR"
        case 2: return "PARTLY CLOUDY"
        case 3: return "OVERCAST"
        case 45, 48: return "FOG"
        case 51, 53, 55: return "DRIZZLE"
        case 56, 57: return "FREEZING DRIZZLE"
        case 61, 63, 65: return "RAIN"
        case 66, 67: return "FREEZING RAIN"
        case 71, 73, 75, 77: return "SNOW"
        case 80, 81, 82: return "SHOWERS"
        case 85, 86: return "SNOW SHOWERS"
        case 95: return "THUNDERSTORM"
        case 96, 99: return "THUNDERSTORM HAIL"
        default: return "UNKNOWN"
        }
    }
}
