import Foundation

enum Format {

    static func distance(_ metres: Double, metric: Bool) -> String {
        guard metric else { return "\(Int((metres * 3.280_84).rounded())) ft" }
        return metres < 10 ? String(format: "%.1f m", metres) : "\(Int(metres.rounded())) m"
    }

    static func speed(mps: Double, metric: Bool) -> String {
        metric ? "\(Int((mps * 3.6).rounded())) km/h" : "\(Int((mps * 2.236_936).rounded())) mph"
    }

    static func temperature(fahrenheit: Double, metric: Bool) -> String {
        metric ? "\(Int(((fahrenheit - 32) * 5 / 9).rounded()))°C" : "\(Int(fahrenheit.rounded()))°F"
    }

    static func duration(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60) }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    static func time(_ date: Date = Date()) -> String {
        timeFormatter.string(from: date)
    }
}
