import Foundation

/// Pure-Swift port of SunCalc (https://github.com/mourner/suncalc). No state, no I/O.
enum SunCalc {
    struct Position {
        /// Degrees above the horizon (geometric, no refraction).
        let altitude: Double
        /// Degrees clockwise from true north, 0..<360.
        let azimuth: Double
    }

    struct Times {
        let solarNoon: Date
        /// Sun's upper limb touches the horizon. Nil in polar day / night.
        let sunrise: Date?
        let sunset: Date?
        /// Morning golden hour ends (sun reaches 6 degrees).
        let goldenHourEnd: Date?
        /// Evening golden hour starts (sun drops to 6 degrees).
        let goldenHour: Date?
    }

    private static let rad = Double.pi / 180
    private static let dayMs = 86_400_000.0
    private static let j1970 = 2_440_588.0
    private static let j2000 = 2_451_545.0
    private static let obliquity = rad * 23.4397
    private static let j0 = 0.0009

    // MARK: Public

    static func position(date: Date, latitude: Double, longitude: Double) -> Position {
        let lw = rad * -longitude
        let phi = rad * latitude
        let d = toDays(date)

        let m = solarMeanAnomaly(d)
        let l = eclipticLongitude(m)
        let dec = declination(l)
        let ra = rightAscension(l)

        let h = siderealTime(d, lw) - ra
        let alt = altitude(h, phi, dec)
        // SunCalc measures azimuth from south; convert to north-based clockwise.
        let azSouth = atan2(sin(h), cos(h) * sin(phi) - tan(dec) * cos(phi))
        var az = azSouth / rad + 180
        az = az.truncatingRemainder(dividingBy: 360)
        if az < 0 { az += 360 }
        return Position(altitude: alt / rad, azimuth: az)
    }

    /// Times for the solar day whose transit is nearest to `date`.
    static func times(date: Date, latitude: Double, longitude: Double) -> Times {
        let lw = rad * -longitude
        let phi = rad * latitude
        let d = toDays(date)

        let n = julianCycle(d, lw)
        let ds = approxTransit(0, lw, n)
        let m = solarMeanAnomaly(ds)
        let l = eclipticLongitude(m)
        let dec = declination(l)
        let jnoon = solarTransitJ(ds, m, l)

        func pair(_ degrees: Double) -> (rise: Date, set: Date)? {
            guard let jset = setJ(degrees * rad, lw, phi, dec, n, m, l) else { return nil }
            let jrise = jnoon - (jset - jnoon)
            return (fromJulian(jrise), fromJulian(jset))
        }

        let horizon = pair(-0.833)
        let golden = pair(6)
        return Times(
            solarNoon: fromJulian(jnoon),
            sunrise: horizon?.rise,
            sunset: horizon?.set,
            goldenHourEnd: golden?.rise,
            goldenHour: golden?.set
        )
    }

    /// 8-point compass name for degrees clockwise from north.
    static func compassPoint(_ degrees: Double) -> String {
        let names = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        var d = degrees.truncatingRemainder(dividingBy: 360)
        if d < 0 { d += 360 }
        return names[Int((d + 22.5) / 45) % 8]
    }

    // MARK: Date conversion

    private static func toJulian(_ date: Date) -> Double {
        date.timeIntervalSince1970 * 1000 / dayMs - 0.5 + j1970
    }

    private static func fromJulian(_ j: Double) -> Date {
        Date(timeIntervalSince1970: (j + 0.5 - j1970) * dayMs / 1000)
    }

    private static func toDays(_ date: Date) -> Double {
        toJulian(date) - j2000
    }

    // MARK: Astronomy

    private static func rightAscension(_ l: Double) -> Double {
        atan2(sin(l) * cos(obliquity), cos(l))
    }

    private static func declination(_ l: Double) -> Double {
        asin(sin(obliquity) * sin(l))
    }

    private static func altitude(_ h: Double, _ phi: Double, _ dec: Double) -> Double {
        asin(sin(phi) * sin(dec) + cos(phi) * cos(dec) * cos(h))
    }

    private static func siderealTime(_ d: Double, _ lw: Double) -> Double {
        rad * (280.16 + 360.9856235 * d) - lw
    }

    private static func solarMeanAnomaly(_ d: Double) -> Double {
        rad * (357.5291 + 0.98560028 * d)
    }

    private static func eclipticLongitude(_ m: Double) -> Double {
        let c = rad * (1.9148 * sin(m) + 0.02 * sin(2 * m) + 0.0003 * sin(3 * m))
        let p = rad * 102.9372
        return m + c + p + Double.pi
    }

    private static func julianCycle(_ d: Double, _ lw: Double) -> Double {
        (d - j0 - lw / (2 * Double.pi)).rounded()
    }

    private static func approxTransit(_ ht: Double, _ lw: Double, _ n: Double) -> Double {
        j0 + (ht + lw) / (2 * Double.pi) + n
    }

    private static func solarTransitJ(_ ds: Double, _ m: Double, _ l: Double) -> Double {
        j2000 + ds + 0.0053 * sin(m) - 0.0069 * sin(2 * l)
    }

    private static func hourAngle(_ h: Double, _ phi: Double, _ dec: Double) -> Double? {
        let x = (sin(h) - sin(phi) * sin(dec)) / (cos(phi) * cos(dec))
        guard x >= -1, x <= 1 else { return nil }
        return acos(x)
    }

    private static func setJ(_ h: Double, _ lw: Double, _ phi: Double, _ dec: Double,
                             _ n: Double, _ m: Double, _ l: Double) -> Double? {
        guard let w = hourAngle(h, phi, dec) else { return nil }
        let a = approxTransit(w, lw, n)
        return solarTransitJ(a, m, l)
    }
}
