import Foundation

/// Turns the upper case strings used inside the app into plain text for the screen.
enum DisplayText {
    /// `STREET LAMP` -> `Street lamp`. Only the first letter is a capital.
    static func sentence(_ text: String) -> String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let first = value.first else { return "" }
        return first.uppercased() + value.dropFirst()
    }

    /// Keeps `Part: detail` out of the old `PART // DETAIL` form: `NATURE // DECIDUOUS` -> `Deciduous`.
    static func plain(_ text: String) -> String {
        let last = text.components(separatedBy: "//").last ?? text
        return sentence(last)
    }

    /// Name for a tracked class: `CAR` -> `Car`, `SIGNAL` -> `Traffic light`. `label` is nil when the class vote is split.
    static func className(_ label: String?, _ category: TrackCategory) -> String {
        if let label {
            switch label {
            case "MOTO": return "Motorcycle"
            case "SIGNAL": return "Traffic light"
            case "METER": return "Parking meter"
            case "HYDRANT": return "Fire hydrant"
            default: return sentence(label)
            }
        }
        switch category {
        case .veh: return "Vehicle"
        case .ped: return "Person"
        case .cyc: return "Cyclist"
        case .sig: return "Traffic light"
        case .sgn: return "Sign"
        case .anm: return "Animal"
        case .obj: return "Object"
        }
    }
}

/// Brand and model spelling for the screen. The fusion code keeps everything upper case.
enum CarName {
    private static let makes: [String: String] = [
        "BMW": "BMW", "GMC": "GMC", "MG": "MG", "AMG": "AMG", "BYD": "BYD", "DS": "DS", "VW": "VW", "SEAT": "SEAT",
        "MINI": "MINI", "NIO": "NIO", "GAC": "GAC", "SAIC": "SAIC", "FAW": "FAW", "TVR": "TVR", "DAF": "DAF",
        "MCLAREN": "McLaren", "CITROEN": "Citroën", "SKODA": "Škoda", "DEVEL": "Devel",
    ]

    private static let acronyms: Set<String> = [
        "GT", "GTI", "GTR", "GTS", "GLA", "GLB", "GLC", "GLE", "GLS", "GLK", "CLA", "CLS", "SLC", "SLK", "SL", "SLS",
        "AMG", "SUV", "EV", "RS", "ST", "SS", "SRT", "TRD", "XLT", "XL", "SE", "LE", "XLE", "SEL", "LX", "EX", "DX", "SI",
        "RT", "SX", "SV", "SR", "SRS", "LS", "LT", "LTZ", "CTS", "ATS", "XTS", "CT", "ES", "IS", "GS", "RC", "NX", "RX",
        "UX", "GX", "LC", "MDX", "RDX", "TLX", "ILX", "RLX", "NSX", "WRX", "STI", "BRZ", "FR", "CR", "HR", "CX", "MX",
        "CV", "HV", "PHEV", "HEV", "TDI", "TSI", "AWD", "FWD", "RWD", "NV", "ZX", "GR", "CC", "XC", "EQ", "QX", "UV",
        "XT", "XE", "XF", "XJ", "DB", "DBX", "MKZ", "MKX", "MKC", "MKS", "MKT", "LFA", "GLI", "SVT", "SHO", "FX", "JK",
        "JL", "TJ", "TRX", "SQ", "RSQ", "TT", "TTS", "RCF", "ZR", "HS", "ZS", "ID", "CRX", "MPV", "SVR",
    ]

    private static let words: [String: String] = [
        "4RUNNER": "4Runner", "MCLAREN": "McLaren", "ECOSPORT": "EcoSport", "ECOBOOST": "EcoBoost",
    ]

    /// `TOYOTA` -> `Toyota`, `BMW` -> `BMW`, `MERCEDES-BENZ` -> `Mercedes-Benz`.
    static func make(_ raw: String) -> String {
        join(raw) { word in
            makes[word] ?? capitalised(word)
        }
    }

    /// `CAMRY` -> `Camry`, `3 SERIES` -> `3 Series`, `RAV4` -> `RAV4`, `GT-R` -> `GT-R`.
    static func model(_ raw: String) -> String {
        join(raw) { part in
            if let word = words[part] { return word }
            if acronyms.contains(part) { return part }
            if part.contains(where: { $0.isNumber }) { return part }
            if part.count == 1 { return part }
            return capitalised(part)
        }
    }

    /// A make and model in one string: `DODGE CHALLENGER` -> `Dodge Challenger`, `BMW 3 SERIES` -> `BMW 3 Series`.
    static func full(_ raw: String) -> String {
        join(raw) { part in model(part) }
    }

    private static func capitalised(_ word: String) -> String {
        guard let first = word.first else { return word }
        return first.uppercased() + word.dropFirst().lowercased()
    }

    /// Applies `transform` to every word, and to every part of a hyphenated word.
    private static func join(_ raw: String, _ transform: (String) -> String) -> String {
        let spaced = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return spaced.split(separator: " ", omittingEmptySubsequences: true).map { word in
            let whole = String(word)
            if let known = makes[whole] { return known }
            return whole.split(separator: "-", omittingEmptySubsequences: false).map { transform(String($0)) }.joined(separator: "-")
        }.joined(separator: " ")
    }
}
