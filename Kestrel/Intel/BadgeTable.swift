import Foundation

struct BadgeHit: Equatable {
    let make: String
    /// nil when only a make word was read.
    let model: String?
    /// The badge word that matched (never a plate).
    let text: String
}

/// Maps badge words read by OCR to make / model.
enum BadgeTable {
    /// Keys are uppercase with everything except letters and digits removed ("CR-V" -> "CRV").
    private static let models: [String: (make: String, model: String)] = {
        let rows: [(String, String, String)] = [
            ("CAMRY", "TOYOTA", "CAMRY"), ("RAV4", "TOYOTA", "RAV4"), ("COROLLA", "TOYOTA", "COROLLA"),
            ("PRIUS", "TOYOTA", "PRIUS"), ("HIGHLANDER", "TOYOTA", "HIGHLANDER"), ("TACOMA", "TOYOTA", "TACOMA"),
            ("TUNDRA", "TOYOTA", "TUNDRA"), ("4RUNNER", "TOYOTA", "4RUNNER"), ("SIENNA", "TOYOTA", "SIENNA"),
            ("SUPRA", "TOYOTA", "SUPRA"), ("TACOMA", "TOYOTA", "TACOMA"), ("SEQUOIA", "TOYOTA", "SEQUOIA"),
            ("CIVIC", "HONDA", "CIVIC"), ("ACCORD", "HONDA", "ACCORD"), ("CRV", "HONDA", "CR-V"),
            ("HRV", "HONDA", "HR-V"), ("PILOT", "HONDA", "PILOT"), ("ODYSSEY", "HONDA", "ODYSSEY"),
            ("FIT", "HONDA", "FIT"), ("RIDGELINE", "HONDA", "RIDGELINE"),
            ("F150", "FORD", "F-150"), ("F250", "FORD", "F-250"), ("F350", "FORD", "F-350"),
            ("MUSTANG", "FORD", "MUSTANG"), ("EXPLORER", "FORD", "EXPLORER"), ("ESCAPE", "FORD", "ESCAPE"),
            ("EDGE", "FORD", "EDGE"), ("FUSION", "FORD", "FUSION"), ("FOCUS", "FORD", "FOCUS"),
            ("FIESTA", "FORD", "FIESTA"), ("BRONCO", "FORD", "BRONCO"), ("RANGER", "FORD", "RANGER"),
            ("EXPEDITION", "FORD", "EXPEDITION"), ("TRANSIT", "FORD", "TRANSIT"),
            ("SILVERADO", "CHEVROLET", "SILVERADO"), ("CORVETTE", "CHEVROLET", "CORVETTE"),
            ("CAMARO", "CHEVROLET", "CAMARO"), ("MALIBU", "CHEVROLET", "MALIBU"), ("EQUINOX", "CHEVROLET", "EQUINOX"),
            ("TAHOE", "CHEVROLET", "TAHOE"), ("SUBURBAN", "CHEVROLET", "SUBURBAN"), ("COLORADO", "CHEVROLET", "COLORADO"),
            ("TRAVERSE", "CHEVROLET", "TRAVERSE"), ("IMPALA", "CHEVROLET", "IMPALA"), ("CRUZE", "CHEVROLET", "CRUZE"),
            ("SIERRA", "GMC", "SIERRA"), ("YUKON", "GMC", "YUKON"), ("ACADIA", "GMC", "ACADIA"), ("TERRAIN", "GMC", "TERRAIN"),
            ("RAM", "RAM", "RAM"), ("PROMASTER", "RAM", "PROMASTER"),
            ("CHALLENGER", "DODGE", "CHALLENGER"), ("CHARGER", "DODGE", "CHARGER"), ("DURANGO", "DODGE", "DURANGO"),
            ("JOURNEY", "DODGE", "JOURNEY"), ("VIPER", "DODGE", "VIPER"),
            ("WRANGLER", "JEEP", "WRANGLER"), ("CHEROKEE", "JEEP", "CHEROKEE"), ("COMPASS", "JEEP", "COMPASS"),
            ("RENEGADE", "JEEP", "RENEGADE"), ("GLADIATOR", "JEEP", "GLADIATOR"), ("RUBICON", "JEEP", "WRANGLER"),
            ("MODEL3", "TESLA", "MODEL 3"), ("MODELY", "TESLA", "MODEL Y"), ("MODELS", "TESLA", "MODEL S"),
            ("MODELX", "TESLA", "MODEL X"), ("CYBERTRUCK", "TESLA", "CYBERTRUCK"),
            ("ALTIMA", "NISSAN", "ALTIMA"), ("ROGUE", "NISSAN", "ROGUE"), ("SENTRA", "NISSAN", "SENTRA"),
            ("MAXIMA", "NISSAN", "MAXIMA"), ("PATHFINDER", "NISSAN", "PATHFINDER"), ("FRONTIER", "NISSAN", "FRONTIER"),
            ("TITAN", "NISSAN", "TITAN"), ("LEAF", "NISSAN", "LEAF"), ("KICKS", "NISSAN", "KICKS"), ("VERSA", "NISSAN", "VERSA"),
            ("MURANO", "NISSAN", "MURANO"),
            ("OUTBACK", "SUBARU", "OUTBACK"), ("FORESTER", "SUBARU", "FORESTER"), ("IMPREZA", "SUBARU", "IMPREZA"),
            ("CROSSTREK", "SUBARU", "CROSSTREK"), ("LEGACY", "SUBARU", "LEGACY"), ("WRX", "SUBARU", "WRX"),
            ("ASCENT", "SUBARU", "ASCENT"), ("BRZ", "SUBARU", "BRZ"),
            ("ELANTRA", "HYUNDAI", "ELANTRA"), ("SONATA", "HYUNDAI", "SONATA"), ("TUCSON", "HYUNDAI", "TUCSON"),
            ("SANTAFE", "HYUNDAI", "SANTA FE"), ("PALISADE", "HYUNDAI", "PALISADE"), ("KONA", "HYUNDAI", "KONA"),
            ("IONIQ", "HYUNDAI", "IONIQ"),
            ("SORENTO", "KIA", "SORENTO"), ("SPORTAGE", "KIA", "SPORTAGE"), ("OPTIMA", "KIA", "OPTIMA"),
            ("SOUL", "KIA", "SOUL"), ("TELLURIDE", "KIA", "TELLURIDE"), ("FORTE", "KIA", "FORTE"), ("STINGER", "KIA", "STINGER"),
            ("CX5", "MAZDA", "CX-5"), ("CX30", "MAZDA", "CX-30"), ("CX9", "MAZDA", "CX-9"), ("MAZDA3", "MAZDA", "MAZDA3"),
            ("MAZDA6", "MAZDA", "MAZDA6"), ("MIATA", "MAZDA", "MX-5 MIATA"),
            ("GOLF", "VOLKSWAGEN", "GOLF"), ("JETTA", "VOLKSWAGEN", "JETTA"), ("PASSAT", "VOLKSWAGEN", "PASSAT"),
            ("TIGUAN", "VOLKSWAGEN", "TIGUAN"), ("ATLAS", "VOLKSWAGEN", "ATLAS"), ("BEETLE", "VOLKSWAGEN", "BEETLE"),
            ("X3", "BMW", "X3"), ("X5", "BMW", "X5"), ("X1", "BMW", "X1"), ("M3", "BMW", "M3"), ("M4", "BMW", "M4"),
            ("M5", "BMW", "M5"), ("328I", "BMW", "328I"), ("330I", "BMW", "330I"), ("528I", "BMW", "528I"),
            ("RX350", "LEXUS", "RX 350"), ("IS250", "LEXUS", "IS 250"), ("MDX", "ACURA", "MDX"), ("RDX", "ACURA", "RDX"), ("TLX", "ACURA", "TLX"),
            ("TAURUS", "FORD", "TAURUS"), ("WRANGLER", "JEEP", "WRANGLER"), ("PACIFICA", "CHRYSLER", "PACIFICA"),
            ("ESCALADE", "CADILLAC", "ESCALADE"), ("ENCLAVE", "BUICK", "ENCLAVE"), ("MKZ", "LINCOLN", "MKZ"),
            ("NAVIGATOR", "LINCOLN", "NAVIGATOR"), ("MACAN", "PORSCHE", "MACAN"), ("CAYENNE", "PORSCHE", "CAYENNE"),
            ("CARRERA", "PORSCHE", "911 CARRERA"), ("COUNTRYMAN", "MINI", "COUNTRYMAN"), ("OUTLANDER", "MITSUBISHI", "OUTLANDER"),
            ("LANCER", "MITSUBISHI", "LANCER"), ("RIVIAN", "RIVIAN", "R1"), ("MUSTANGMACHE", "FORD", "MUSTANG MACH-E"),
        ]
        var dict: [String: (make: String, model: String)] = [:]
        for (key, make, model) in rows where dict[key] == nil { dict[key] = (make, model) }
        return dict
    }()

    private static let makes: [String: String] = {
        let rows: [(String, String)] = [
            ("TOYOTA", "TOYOTA"), ("HONDA", "HONDA"), ("FORD", "FORD"), ("BMW", "BMW"), ("CHEVROLET", "CHEVROLET"),
            ("CHEVY", "CHEVROLET"), ("NISSAN", "NISSAN"), ("SUBARU", "SUBARU"), ("HYUNDAI", "HYUNDAI"), ("KIA", "KIA"),
            ("MAZDA", "MAZDA"), ("VOLKSWAGEN", "VOLKSWAGEN"), ("VW", "VOLKSWAGEN"), ("AUDI", "AUDI"),
            ("MERCEDES", "MERCEDES-BENZ"), ("MERCEDESBENZ", "MERCEDES-BENZ"), ("LEXUS", "LEXUS"), ("ACURA", "ACURA"),
            ("INFINITI", "INFINITI"), ("JEEP", "JEEP"), ("DODGE", "DODGE"), ("TESLA", "TESLA"), ("VOLVO", "VOLVO"),
            ("GMC", "GMC"), ("BUICK", "BUICK"), ("CADILLAC", "CADILLAC"), ("CHRYSLER", "CHRYSLER"), ("LINCOLN", "LINCOLN"),
            ("PORSCHE", "PORSCHE"), ("MITSUBISHI", "MITSUBISHI"), ("FIAT", "FIAT"), ("MINI", "MINI"), ("GENESIS", "GENESIS"),
            ("SUZUKI", "SUZUKI"), ("MARUTI", "SUZUKI"), ("MARUTISUZUKI", "SUZUKI"), ("TATA", "TATA"),
            ("TATAMOTORS", "TATA"), ("MAHINDRA", "MAHINDRA"), ("JAGUAR", "JAGUAR"), ("RIVIAN", "RIVIAN"), ("POLESTAR", "POLESTAR"), ("PONTIAC", "PONTIAC"),
            ("LANDROVER", "LAND ROVER"), ("RANGEROVER", "LAND ROVER"), ("MASERATI", "MASERATI"), ("FERRARI", "FERRARI"),
            ("LAMBORGHINI", "LAMBORGHINI"), ("BENTLEY", "BENTLEY"), ("ALFAROMEO", "ALFA ROMEO"), ("LUCID", "LUCID"),
        ]
        return Dictionary(rows, uniquingKeysWith: { first, _ in first })
    }()

    /// Canonical make name, so "CHEVY" and "Chevrolet" compare equal.
    static func normalizeMake(_ raw: String) -> String {
        let key = strip(raw)
        return makes[key] ?? raw.uppercased().trimmingCharacters(in: .whitespaces)
    }

    static func strip(_ s: String) -> String {
        String(s.uppercased().filter { $0.isLetter || $0.isNumber })
    }

    /// Looks for badge words in OCR lines. A model hit beats a make-only hit.
    static func match(lines: [String]) -> BadgeHit? {
        var makeHit: BadgeHit?
        for line in lines {
            let tokens = line.uppercased()
                .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
                .map(String.init)
            guard !tokens.isEmpty else { continue }

            var candidates = tokens
            if tokens.count > 1 {
                for i in 0..<(tokens.count - 1) { candidates.append(tokens[i] + tokens[i + 1]) }
            }
            if tokens.count > 2 {
                for i in 0..<(tokens.count - 2) { candidates.append(tokens[i] + tokens[i + 1] + tokens[i + 2]) }
                candidates.append(tokens.joined())
            }

            for candidate in candidates {
                if let hit = models[candidate] {
                    return BadgeHit(make: hit.make, model: hit.model, text: candidate)
                }
                if makeHit == nil, let make = makes[candidate] {
                    makeHit = BadgeHit(make: make, model: nil, text: candidate)
                }
            }
        }
        return makeHit
    }
}
