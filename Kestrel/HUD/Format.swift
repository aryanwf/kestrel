import Foundation

/// String formatting for HUD readouts.
enum Format {
    /// Zero padded integer, for example `pad(7) == "007"`.
    static func pad(_ value: Int, _ width: Int = 3) -> String {
        let text = String(max(0, value))
        return text.count >= width ? text : String(repeating: "0", count: width - text.count) + text
    }

    /// `12 m` (metric) or `39 ft`; one decimal under 10 m.
    static func distance(_ metres: Double, metric: Bool) -> String {
        guard metric else { return "\(Int((metres * 3.280_84).rounded())) ft" }
        return metres < 10 ? String(format: "%.1f m", metres) : "\(Int(metres.rounded())) m"
    }

    /// `42 km/h` or `26 mph`.
    static func speed(mps: Double, metric: Bool) -> String {
        metric ? "\(Int((mps * 3.6).rounded())) km/h" : "\(Int((mps * 2.236_936).rounded())) mph"
    }

    /// `18°C` or `64°F`, from a temperature in Fahrenheit.
    static func temperature(fahrenheit: Double, metric: Bool) -> String {
        metric ? "\(Int(((fahrenheit - 32) * 5 / 9).rounded()))°C" : "\(Int(fahrenheit.rounded()))°F"
    }

    /// `0:14`, `12:05` or `1:02:05`.
    static func duration(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60) }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    /// `02:19:26`.
    static func clock(_ date: Date = Date()) -> String {
        clockFormatter.string(from: date)
    }

    /// `14:02`.
    static func time(_ date: Date = Date()) -> String {
        timeFormatter.string(from: date)
    }
}
