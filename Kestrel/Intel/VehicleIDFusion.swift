import Foundation

// MARK: - Value types

enum VehicleStage: Int, Equatable {
    case pending = 0
    case unresolved
    case makeOnly
    case model
    case generation
    case confirmed
}

struct VehicleSpec: Equatable {
    var engine = ""
    var hp = ""
    var drivetrain = ""

    var isEmpty: Bool { engine.isEmpty && hp.isEmpty && drivetrain.isEmpty }

    /// `6.2L V8 // 430HP // RWD`
    var line: String {
        var parts: [String] = []
        if !engine.isEmpty { parts.append(engine.uppercased()) }
        if !hp.isEmpty { parts.append(hp.uppercased().hasSuffix("HP") ? hp.uppercased() : hp.uppercased() + "HP") }
        if !drivetrain.isEmpty { parts.append(drivetrain.uppercased()) }
        return parts.joined(separator: " // ")
    }
}

struct VehicleAlternative: Equatable {
    let make: String
    let model: String
    let generation: String
    let confidence: Double

    var label: String { "\(make) \(model)".trimmingCharacters(in: .whitespaces) }
}

/// One piece of evidence about a vehicle from one source.
struct VehicleEvidence {
    enum Source: String {
        case geminiLite, geminiStrong, openRouter, classifier, badge, modelNumber, onDevice, reid
    }

    /// Sources in the same group are not independent of each other.
    enum Group: String {
        case geminiLite, geminiStrong, openRouter, classifier, text, onDevice, reid
    }

    var source: Source
    var make: String
    /// Empty when the source only knows the make.
    var model = ""
    var generation = ""
    var years: ClosedRange<Int>?
    /// The source's own confidence, 0...1.
    var confidence: Double
    /// An alternative (runner-up) rather than the source's main answer.
    var secondary = false
    /// The source was shown the classifier's answer, so agreement with the classifier is partly an echo.
    var hinted = false
    /// Which answer of its source this came from (Gemini can answer several times).
    var answer = 0
    var trim = ""
    var body = ""
    var color = ""
    var spec: VehicleSpec?

    var group: Group {
        switch source {
        case .geminiLite: return .geminiLite
        case .geminiStrong: return .geminiStrong
        case .openRouter: return .openRouter
        case .classifier: return .classifier
        case .badge, .modelNumber: return .text
        case .onDevice: return .onDevice
        case .reid: return .reid
        }
    }

    /// How far a source's own confidence is trusted.
    static func reliability(_ source: Source) -> Double {
        switch source {
        case .geminiLite: return 0.80
        case .geminiStrong: return 0.92
        case .openRouter: return VehicleIDFusion.openRouterWeight
        case .classifier: return 0.85
        case .badge: return 0.78
        case .modelNumber: return 0.65
        case .onDevice: return 0.50
        case .reid: return 0.80
        }
    }

    var weight: Double {
        var w = min(max(confidence, 0), 0.98) * Self.reliability(source)
        if hinted { w *= 0.9 }
        if secondary { w *= 0.5 }
        return w
    }
}

struct FusedVehicleID: Equatable {
    var stage: VehicleStage = .pending
    var make = ""
    var model = ""
    var trim = ""
    var generation = ""
    var years = ""
    /// Confidence in the generation / years alone (0 when there is none).
    var generationConfidence: Double = 0
    var body = ""
    var color = ""
    var spec: VehicleSpec?
    /// Calibrated confidence in the make+model (or in the make alone for `.makeOnly`).
    var confidence: Double = 0
    var alternatives: [VehicleAlternative] = []
    /// Number of independent source groups that back the winning model.
    var agreeing = 0
    var display = "ID PENDING"
    var boxLine = "ID PENDING"

    var confirmed: Bool { stage == .confirmed }
}

// MARK: - Model name helpers

enum ModelCanon {
    /// Turns badge-style model codes into the model family: BMW `330i` -> `3 SERIES`, Mercedes `C300` ->
    /// `C-CLASS`, Lexus `ES350` -> `ES`. The original code is returned as the trim hint.
    static func canonical(make: String, model raw: String) -> (model: String, trim: String) {
        var model = raw.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        while model.contains("  ") { model = model.replacingOccurrences(of: "  ", with: " ") }
        guard !model.isEmpty else { return ("", "") }
        func matches(_ pattern: String) -> Bool { model.range(of: pattern, options: .regularExpression) != nil }

        switch make {
        case "BMW":
            if matches(#"^M?[2-8]\d{2}[A-Z]{0,2}$"#), let digit = model.first(where: { $0.isNumber }) {
                return ("\(digit) SERIES", model)
            }
            if matches(#"^[1-8][ -]?(SERIES|ER)$"#), let digit = model.first {
                return ("\(digit) SERIES", "")
            }
        case "MERCEDES-BENZ":
            if matches(#"^[ACEGS][ -]?CLASS$"#), let letter = model.first { return ("\(letter)-CLASS", "") }
            if matches(#"^[ACEGS][ -]?\d{2,3}[A-Z]*$"#), let letter = model.first { return ("\(letter)-CLASS", model) }
            if matches(#"^GL[ABCES][ -]?\d*[A-Z]*$"#) { return (String(model.prefix(3)), String(model.dropFirst(3)).trimmingCharacters(in: .whitespaces)) }
        case "LEXUS":
            if matches(#"^(ES|IS|GS|LS|RC|NX|RX|UX|GX|LX|LC)[ -]?\d{3}[A-Z]*$"#) {
                let series = String(model.prefix(2))
                return (series, String(model.dropFirst(2)).trimmingCharacters(in: CharacterSet(charactersIn: " -")))
            }
        default:
            break
        }
        return (model, "")
    }

    /// Two model names describe the same model when one is the other plus a suffix (`CAMRY` / `CAMRY HYBRID`).
    static func agree(_ a: String, _ b: String) -> Bool {
        let x = BadgeTable.strip(a)
        let y = BadgeTable.strip(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let (short, long) = x.count <= y.count ? (x, y) : (y, x)
        guard short.count >= 2, long.hasPrefix(short) else { return false }
        // `A4` is not `A45`, `M3` is not `M340I`.
        if let last = short.last, last.isNumber, let next = long.dropFirst(short.count).first, next.isNumber { return false }
        return true
    }

    static func cleanGeneration(_ text: String?) -> String {
        let value = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch value.lowercased() {
        case "", "unknown", "n/a", "none", "null", "unsure", "?": return ""
        default: return value.uppercased()
        }
    }
}

/// Model numbers on trunk lids: `330i`, `F-150`, `RAV4`, `C300`, `ES 350`.
enum ModelNumberParser {
    struct Hit: Equatable {
        let make: String
        let model: String
        let trim: String
        let text: String
    }

    private struct Rule {
        let regex: NSRegularExpression
        let build: ([String]) -> (make: String, model: String, trim: String)?
    }

    private static let rules: [Rule] = {
        func rule(_ pattern: String, _ build: @escaping ([String]) -> (make: String, model: String, trim: String)?) -> Rule? {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return Rule(regex: regex, build: build)
        }
        let all: [Rule?] = [
            rule(#"\b(M?)([2-8])(\d{2})(XI|XD|LI|LD|IS|I|D|E)\b"#) { g in
                ("BMW", "\(g[2]) SERIES", g[1] + g[2] + g[3] + g[4])
            },
            rule(#"\bGL([ABCES])[ -]?(\d{3})\b"#) { g in
                ("MERCEDES-BENZ", "GL" + g[1], g[2])
            },
            rule(#"\b([ACES])[ -]?([1-6]\d{2})\b"#) { g in
                ("MERCEDES-BENZ", g[1] + "-CLASS", g[1] + g[2])
            },
            rule(#"\bG[ -]?(5\d{2}|63|65)\b"#) { g in
                ("MERCEDES-BENZ", "G-CLASS", "G" + g[1])
            },
            rule(#"\b(ES|IS|GS|LS|RC|NX|RX|UX|GX|LX|LC)[ -]?(\d{3}H?)\b"#) { g in
                ("LEXUS", g[1], g[2])
            },
            rule(#"\b(Q50|Q60|Q70|QX30|QX50|QX55|QX60|QX80)\b"#) { g in
                ("INFINITI", g[1], "")
            },
            rule(#"\bF[ -]?(150|250|350|450|550)\b"#) { g in
                ("FORD", "F-" + g[1], "")
            },
            rule(#"\bRAV[ -]?4\b"#) { _ in ("TOYOTA", "RAV4", "") },
            rule(#"\bGR[ -]?(86|SUPRA|COROLLA|YARIS)\b"#) { g in
                ("TOYOTA", "GR " + g[1], "")
            },
            rule(#"\bC[ -]?HR\b"#) { _ in ("TOYOTA", "C-HR", "") },
            rule(#"\bBZ[ -]?4X\b"#) { _ in ("TOYOTA", "BZ4X", "") },
            rule(#"\b(A[3-8]|S[3-8]|RS[ -]?[3-7]|Q[2-8]|SQ[5-8]|R8)\b"#) { g in
                ("AUDI", g[1].replacingOccurrences(of: "-", with: " "), "")
            },
            rule(#"\b(911|718|CAYMAN|BOXSTER|TAYCAN|PANAMERA|CAYENNE|MACAN)\b"#) { g in
                ("PORSCHE", g[1], "")
            },
            rule(#"\b(XC40|XC60|XC90|S60|S90|V60|V90|C40|EX30|EX90)\b"#) { g in
                ("VOLVO", g[1], "")
            },
            rule(#"\bEV[ -]?([69])\b"#) { g in ("KIA", "EV" + g[1], "") },
            rule(#"\bIONIQ[ -]?([56])\b"#) { g in ("HYUNDAI", "IONIQ " + g[1], "") },
        ]
        return all.compactMap { $0 }
    }()

    private static func normalise(_ line: String) -> String {
        String(line.uppercased().map { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" ? $0 : " " })
    }

    static func parse(lines: [String]) -> [Hit] {
        var hits: [Hit] = []
        for line in lines {
            let text = normalise(line)
            let ns = text as NSString
            for rule in rules {
                guard let match = rule.regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { continue }
                var groups: [String] = []
                for i in 0..<match.numberOfRanges {
                    let range = match.range(at: i)
                    groups.append(range.location == NSNotFound ? "" : ns.substring(with: range))
                }
                guard let built = rule.build(groups) else { continue }
                if !hits.contains(where: { $0.make == built.make && ModelCanon.agree($0.model, built.model) }) {
                    hits.append(Hit(make: built.make, model: built.model, trim: built.trim, text: groups.first ?? ""))
                }
            }
        }
        return hits
    }
}

// MARK: - Fusion

/// Weighted vote over every source at make, model and generation level.
///
/// Each source gives a vote of strength `confidence x reliability`. Within a source group only the strongest vote
/// counts (plus a small bonus when it repeats itself); groups are then combined like independent witnesses
/// (`1 - prod(1 - strength)`), and opposing votes from other candidates reduce the result by up to 70%.
/// Gemini Lite and Gemini strong share most of their blind spots, so the weaker of the two is discounted by 20%.
enum VehicleIDFusion {
    static let openRouterWeight = 0.75
    static let modelThreshold = 0.5
    static let makeThreshold = 0.4
    static let generationThreshold = 0.45
    static let confirmThreshold = 0.85

    private static func pooled(_ items: [VehicleEvidence]) -> Double {
        var best: [VehicleEvidence.Group: Double] = [:]
        var answers: [VehicleEvidence.Group: Set<Int>] = [:]
        for e in items {
            let w = e.weight
            guard w > 0 else { continue }
            best[e.group] = max(best[e.group] ?? 0, w)
            if !e.secondary { answers[e.group, default: []].insert(e.answer) }
        }
        var strengths: [VehicleEvidence.Group: Double] = [:]
        for (group, w) in best {
            let repeats = max(0, (answers[group]?.count ?? 1) - 1)
            strengths[group] = min(0.98, w + min(0.15, 0.06 * Double(repeats)))
        }
        if let lite = strengths[.geminiLite], let strong = strengths[.geminiStrong] {
            if lite < strong { strengths[.geminiLite] = lite * 0.8 } else { strengths[.geminiStrong] = strong * 0.8 }
        }
        var miss = 1.0
        for s in strengths.values { miss *= 1 - s }
        return 1 - miss
    }

    private static func combine(supports: [VehicleEvidence], opposes: [VehicleEvidence]) -> Double {
        let s = pooled(supports)
        guard s > 0 else { return 0 }
        return s * (1 - 0.7 * pooled(opposes))
    }

    private static func yearsOverlap(_ a: ClosedRange<Int>?, _ b: ClosedRange<Int>?) -> Bool {
        guard let a, let b else { return false }
        let low = max(a.lowerBound, b.lowerBound)
        let high = min(a.upperBound, b.upperBound)
        guard high >= low else { return false }
        let shorter = min(a.count, b.count)
        return Double(high - low + 1) >= 0.6 * Double(shorter)
    }

    private struct Candidate {
        var make: String
        var model: String
        var confidence: Double
        var supports: [VehicleEvidence]
    }

    static func fuse(_ all: [VehicleEvidence], geminiAnswers: Int) -> FusedVehicleID {
        var out = FusedVehicleID()
        let evidence = all.filter { !$0.make.isEmpty }
        guard !evidence.isEmpty else {
            if geminiAnswers > 0 { out.stage = .unresolved; out.display = "UNRESOLVED"; out.boxLine = "UNRESOLVED" }
            return out
        }

        // Make level.
        var makes: [String] = []
        for e in evidence where !makes.contains(e.make) { makes.append(e.make) }
        var makeConfidence: [String: Double] = [:]
        for make in makes {
            makeConfidence[make] = combine(
                supports: evidence.filter { $0.make == make },
                opposes: evidence.filter { $0.make != make && !$0.secondary }
            )
        }

        // Model level.
        var names: [(make: String, model: String)] = []
        for e in evidence where !e.model.isEmpty {
            if !names.contains(where: { $0.make == e.make && ModelCanon.agree($0.model, e.model) }) {
                names.append((e.make, e.model))
            }
        }
        var candidates: [Candidate] = []
        for name in names {
            let supports = evidence.filter { $0.make == name.make && !$0.model.isEmpty && ModelCanon.agree($0.model, name.model) }
            let opposes = evidence.filter {
                !$0.secondary && ($0.make != name.make || (!$0.model.isEmpty && !ModelCanon.agree($0.model, name.model)))
            }
            let raw = combine(supports: supports, opposes: opposes)
            let capped = min(raw, makeConfidence[name.make] ?? raw)
            let label = supports.max(by: { $0.weight < $1.weight })?.model ?? name.model
            candidates.append(Candidate(make: name.make, model: label, confidence: capped, supports: supports))
        }
        candidates.sort { $0.confidence > $1.confidence }

        for other in candidates.dropFirst().prefix(3) where other.confidence >= 0.08 {
            let gen = other.supports.filter { !$0.secondary }.max(by: { $0.weight < $1.weight })?.generation ?? ""
            out.alternatives.append(VehicleAlternative(make: other.make, model: other.model, generation: gen, confidence: other.confidence))
        }

        guard let best = candidates.first, best.confidence >= modelThreshold else {
            let top = makes.max(by: { (makeConfidence[$0] ?? 0) < (makeConfidence[$1] ?? 0) })
            if let top, let conf = makeConfidence[top], conf >= makeThreshold {
                out.stage = .makeOnly
                out.make = top
                out.confidence = conf
                out.display = "\(top) ?"
                out.boxLine = out.display
                // The weak model candidates are the alternatives.
                out.alternatives = candidates.prefix(3).filter { $0.confidence >= 0.08 }.map {
                    VehicleAlternative(make: $0.make, model: $0.model, generation: "", confidence: $0.confidence)
                }
            } else if geminiAnswers > 0 {
                out.stage = .unresolved
                out.display = "UNRESOLVED"
                out.boxLine = "UNRESOLVED"
            }
            return out
        }

        out.make = best.make
        out.model = best.model
        out.confidence = best.confidence

        // Details come from the strongest supporting answers.
        let primaries = best.supports.filter { !$0.secondary }.sorted { $0.weight > $1.weight }
        out.body = primaries.first(where: { !$0.body.isEmpty })?.body ?? ""
        out.color = primaries.first(where: { !$0.color.isEmpty })?.color ?? ""
        if best.confidence >= 0.6 { out.trim = primaries.first(where: { !$0.trim.isEmpty })?.trim ?? "" }
        if best.confidence >= 0.8, let withSpec = primaries.first(where: { ($0.spec?.isEmpty == false) && $0.confidence >= 0.75 }) {
            out.spec = withSpec.spec
        }

        // Generation level.
        var generationText = ""
        if best.confidence >= 0.55 {
            struct Cluster {
                var names: Set<String> = []
                var years: ClosedRange<Int>?
                var items: [VehicleEvidence] = []
            }
            var clusters: [Cluster] = []
            for e in best.supports where !e.generation.isEmpty || e.years != nil {
                let key = BadgeTable.strip(e.generation)
                if let i = clusters.firstIndex(where: { (!key.isEmpty && $0.names.contains(key)) || yearsOverlap($0.years, e.years) }) {
                    if !key.isEmpty { clusters[i].names.insert(key) }
                    if clusters[i].years == nil { clusters[i].years = e.years }
                    clusters[i].items.append(e)
                } else {
                    clusters.append(Cluster(names: key.isEmpty ? [] : [key], years: e.years, items: [e]))
                }
            }
            var bestCluster: (cluster: Cluster, confidence: Double)?
            for (i, cluster) in clusters.enumerated() {
                let others = clusters.enumerated().filter { $0.offset != i }.flatMap { $0.element.items }.filter { !$0.secondary }
                let conf = min(combine(supports: cluster.items, opposes: others), best.confidence)
                if bestCluster == nil || conf > bestCluster!.confidence { bestCluster = (cluster, conf) }
            }
            if let bestCluster, bestCluster.confidence >= generationThreshold {
                out.generationConfidence = bestCluster.confidence
                let items = bestCluster.cluster.items.sorted { $0.weight > $1.weight }
                out.generation = items.first(where: { !$0.generation.isEmpty })?.generation ?? ""
                if let range = items.first(where: { $0.years != nil })?.years {
                    out.years = CarLabel.formatYears(range.lowerBound, range.upperBound) ?? ""
                }
                var pieces: [String] = []
                if !out.generation.isEmpty { pieces.append(out.generation) }
                if !out.years.isEmpty { pieces.append(out.years) }
                generationText = pieces.joined(separator: " // ")
            }
        }

        // Independent confirmation.
        var groups = Set<VehicleEvidence.Group>()
        for e in primaries where e.group != .reid && e.weight >= 0.35 { groups.insert(e.group) }
        out.agreeing = groups.count

        let name = "\(out.make) \(out.model)"
        if best.confidence >= confirmThreshold, groups.count >= 2 {
            out.stage = .confirmed
            out.display = name + (generationText.isEmpty ? "" : " // " + generationText) + " // CONFIRMED"
            out.boxLine = name + " // CONFIRMED"
        } else if !generationText.isEmpty {
            out.stage = .generation
            out.display = name + " // " + generationText
            out.boxLine = name + (out.years.isEmpty ? "" : " // " + out.years)
        } else {
            out.stage = .model
            out.display = name
            out.boxLine = name
        }
        return out
    }
}

// MARK: - Evidence builders

extension VehicleEvidence {
    /// The classifier's averaged top predictions as evidence: the best model is the answer, the next two are runners-up.
    static func fromClassifier(_ predictions: [ClassifierPrediction]) -> [VehicleEvidence] {
        guard !predictions.isEmpty else { return [] }
        struct Bucket {
            var make: String
            var model: String
            var total: Float
            var top: ClassifierPrediction
        }
        var buckets: [String: Bucket] = [:]
        var order: [String] = []
        for p in predictions {
            let canon = ModelCanon.canonical(make: p.label.make, model: p.label.model).model
            let key = p.label.make + "|" + BadgeTable.strip(canon)
            if var b = buckets[key] {
                b.total += p.probability
                buckets[key] = b
            } else {
                buckets[key] = Bucket(make: p.label.make, model: canon, total: p.probability, top: p)
                order.append(key)
            }
        }
        let ranked = order.compactMap { buckets[$0] }.sorted { $0.total > $1.total }
        var out: [VehicleEvidence] = []
        for (i, b) in ranked.prefix(3).enumerated() {
            guard b.total >= 0.1 else { continue }
            var e = VehicleEvidence(source: .classifier, make: b.make, model: b.model, confidence: Double(min(b.total, 0.98)))
            e.secondary = i > 0
            // Only trust the generation when the top label holds most of the model's probability.
            if i == 0, b.top.probability / max(b.total, 0.0001) >= 0.5 {
                e.generation = b.top.label.generation
                if let start = b.top.label.yearStart {
                    e.years = start...(b.top.label.yearEnd ?? start)
                }
            }
            out.append(e)
        }
        return out
    }

    /// Badge OCR as evidence: a table hit gives make and model, a make word only gives the make.
    static func fromBadge(_ hit: BadgeHit) -> VehicleEvidence {
        let canon = hit.model.map { ModelCanon.canonical(make: hit.make, model: $0).model } ?? ""
        return VehicleEvidence(source: .badge, make: hit.make, model: canon, confidence: hit.model == nil ? 0.6 : 0.85)
    }

    static func fromModelNumber(_ hit: ModelNumberParser.Hit) -> VehicleEvidence {
        var e = VehicleEvidence(source: .modelNumber, make: hit.make, model: hit.model, confidence: 0.8)
        e.trim = hit.trim
        return e
    }

    static func fromCache(_ cached: CachedVehicleID) -> VehicleEvidence {
        var e = VehicleEvidence(source: .reid, make: cached.make, model: cached.model, confidence: min(0.95, cached.confidence) * 0.95)
        e.generation = cached.generation
        e.trim = cached.trim
        let parsed = CarLabel.parseYears(cached.years)
        if let start = parsed.0 { e.years = start...(parsed.1 ?? start) }
        return e
    }
}
