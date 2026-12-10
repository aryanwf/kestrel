import Foundation
import CoreGraphics

/// String formatting for HUD readouts.
enum Format {
    /// Zero padded integer, for example `pad(7) == "007"`.
    static func pad(_ value: Int, _ width: Int = 3) -> String {
        let text = String(max(0, value))
        return text.count >= width ? text : String(repeating: "0", count: width - text.count) + text
    }

    /// `RNG~ 6.5M` (metric) or `RNG~ 21FT` (imperial).
    static func range(_ metres: Double, metric: Bool) -> String {
        if metric { return String(format: "RNG~ %.1fM", metres) }
        return "RNG~ \(Int((metres * 3.280_84).rounded()))FT"
    }

    /// `6.5M` or `21FT`, without the prefix.
    static func distance(_ metres: Double, metric: Bool) -> String {
        metric ? String(format: "%.1fM", metres) : "\(Int((metres * 3.280_84).rounded()))FT"
    }

    /// `CLOSING 3MPH` / `OPENING 6KMH`; nil when the speed rounds to zero.
    static func closing(mps: Double, metric: Bool) -> String? {
        let value = metric ? mps * 3.6 : mps * 2.236_936
        let rounded = Int(abs(value).rounded())
        guard rounded >= 1 else { return nil }
        return (value > 0 ? "CLOSING " : "OPENING ") + "\(rounded)" + (metric ? "KMH" : "MPH")
    }

    /// `00:03.0` (minutes, seconds, tenths).
    static func track(_ seconds: Double) -> String {
        let s = max(0, seconds)
        return String(format: "%02d:%04.1f", Int(s) / 60, s.truncatingRemainder(dividingBy: 60))
    }

    /// `00:02.99` (minutes, seconds, centiseconds).
    static func mmsscs(_ seconds: Double) -> String {
        let s = max(0, seconds)
        return String(format: "%02d:%05.2f", Int(s) / 60, s.truncatingRemainder(dividingBy: 60))
    }

    /// `01:02:15`.
    static func hms(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// `02:19:26`.
    static func clock(_ date: Date = Date()) -> String {
        clockFormatter.string(from: date)
    }

    /// `X0931 Y0552 W0224 H0139`: a normalized rect in frame pixels.
    static func pixelRect(_ rect: CGRect, frameSize: CGSize) -> String {
        let x = Int((rect.minX * frameSize.width).rounded())
        let y = Int((rect.minY * frameSize.height).rounded())
        let w = Int((rect.width * frameSize.width).rounded())
        let h = Int((rect.height * frameSize.height).rounded())
        return "X\(pad(x, 4)) Y\(pad(y, 4)) W\(pad(w, 4)) H\(pad(h, 4))"
    }
}
