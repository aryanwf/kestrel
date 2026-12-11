import Foundation
import CoreGraphics

// MARK: - Answer

/// A cloud model's answer about one vehicle (Gemini or OpenRouter). Every field is optional and numbers may arrive as text, so decoding never fails on shape.
struct GeminiVehicleAnswer: Decodable {
    struct Spec: Decodable {
        var engine: String?
        var hp: String?
        var drivetrain: String?

        enum CodingKeys: String, CodingKey { case engine, hp, drivetrain }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            engine = c.text(.engine)
            hp = c.text(.hp)
            drivetrain = c.text(.drivetrain)
        }
    }

    struct Alternative: Decodable {
        var make: String?
        var model: String?
        var generation: String?
        var confidence: Double?

        enum CodingKeys: String, CodingKey { case make, model, generation, confidence }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            make = c.text(.make)
            model = c.text(.model)
            generation = c.text(.generation)
            confidence = c.number(.confidence)
        }
    }

    var make: String?
    var model: String?
    var trim: String?
    var generationName: String?
    var yearStart: Int?
    var yearEnd: Int?
    var body: String?
    var color: String?
    var distinguishingFeatures: [String]?
    var badgeTextSeen: [String]?
    var spec: Spec?
    var confidence: Double?
    var alternatives: [Alternative]?
    var watchlistMatch: Int?
    var watchlistReason: String?

    enum CodingKeys: String, CodingKey {
        case make, model, trim, body, color, spec, confidence, alternatives
        case generationName = "generation_name"
        case yearStart = "year_start"
        case yearEnd = "year_end"
        case distinguishingFeatures = "distinguishing_features"
        case badgeTextSeen = "badge_text_seen"
        case watchlistMatch = "watchlist_match"
        case watchlistReason = "watchlist_reason"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        make = c.text(.make)
        model = c.text(.model)
        trim = c.text(.trim)
        generationName = c.text(.generationName)
        yearStart = c.whole(.yearStart)
        yearEnd = c.whole(.yearEnd)
        body = c.text(.body)
        color = c.text(.color)
        distinguishingFeatures = (try? c.decodeIfPresent([String].self, forKey: .distinguishingFeatures)) ?? nil
        badgeTextSeen = (try? c.decodeIfPresent([String].self, forKey: .badgeTextSeen)) ?? nil
        spec = (try? c.decodeIfPresent(Spec.self, forKey: .spec)) ?? nil
        confidence = c.number(.confidence)
        alternatives = (try? c.decodeIfPresent([Alternative].self, forKey: .alternatives)) ?? nil
        watchlistMatch = c.whole(.watchlistMatch)
        watchlistReason = c.text(.watchlistReason)
    }

    /// 0...1 (a model that answers on a 0...100 scale is corrected).
    var reportedConfidence: Double {
        var value = confidence ?? 0
        if value > 1, value <= 100 { value /= 100 }
        return min(max(value, 0), 1)
    }
}

private extension KeyedDecodingContainer {
    /// String, or a number written as text. Placeholder words like "unknown" become nil.
    func text(_ key: Key) -> String? {
        var value: String?
        if let s = try? decodeIfPresent(String.self, forKey: key) {
            value = s
        } else if let d = try? decodeIfPresent(Double.self, forKey: key) {
            value = d == d.rounded() ? String(Int(d)) : String(d)
        }
        let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "", "unknown", "n/a", "none", "null", "unsure", "?", "nil": return nil
        default: return trimmed
        }
    }

    func number(_ key: Key) -> Double? {
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return d }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    func whole(_ key: Key) -> Int? {
        if let i = try? decodeIfPresent(Int.self, forKey: key) { return i }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return Int(d) }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return Int(s.filter { $0.isNumber }.prefix(4)) }
        return nil
    }
}

// MARK: - Request

enum VehicleTier: String {
    case lite
    case strong
}

enum VehicleQuery {
    struct Context {
        /// Raw text lines read by badge OCR.
        var ocrLines: [String] = []
        var modelNumbers: [String] = []
        var classifier: [ClassifierPrediction] = []
        var colour: String?
        var watch: [WatchItem] = []
    }

    static let system = """
    You are the vehicle identification module of a traffic camera heads-up display. You get 1 to 3 crops of ONE road vehicle, taken at different moments or from different angles, with about 10% margin around it. Identify its exact make, model, generation and, only when visible, its trim.

    Region: the camera is on a car in India. Indian-market models and naming are likely (Maruti Suzuki, Tata, Mahindra, Hyundai India, Kia India, Toyota Kirloskar, Honda Cars India, Renault and Nissan India, MG, Skoda and Volkswagen India), alongside imported and luxury cars (BMW, Mercedes-Benz, Audi, Land Rover, Porsche and similar). Prefer the Indian-market name and generation when it differs from the global one (for example Maruti Suzuki Swift, Baleno, Brezza, Ertiga; Tata Nexon, Harrier; Mahindra Scorpio, Thar, XUV700). Use the make "Maruti Suzuki" for Maruti cars. Do not assume a US or European model when an Indian one looks the same.

    Method: reason from physical evidence: grille shape and mesh, headlight and daytime-running-light signature, taillight signature, bumper and fog-lamp layout, badges and model lettering, roofline, beltline, C-pillar and rear glass shape, wheel designs, mirror shape and placement, door handles, antenna and roof rails. Combine all images; they show the same vehicle.

    Rules:
    - generation_name is the common generation or chassis code (for example C6, W205, XV70, F30, MK7, 991.2). If no code is in common use give the generation number such as "8th gen". year_start and year_end are the production years of that generation (facelift included), not the model year of this one car. Use null when unknown.
    - Never invent a trim. Give trim only when a badge, a trim-specific part or an unmistakable feature shows it; otherwise null.
    - Confidence is your honest probability that make AND model are right. Use 0.9 or more only with a legible badge or an unmistakable signature. Use 0.6 to 0.8 when you are fairly sure but nothing confirms it. Use below 0.5 when you are choosing between several look-alikes, and lower again when the view is far, dark, blurred, partly hidden or only shows the side.
    - alternatives: up to 3 other plausible make/model/generation answers, most likely first, each with its own confidence. Empty list when you are sure.
    - badge_text_seen: only text you can actually read on badges, emblems and model lettering. Never read, transcribe, guess or mention licence plates or any plate text.
    - spec (engine, hp, drivetrain): only when you are confident of the exact variant, otherwise null.
    - distinguishing_features: up to 4 short phrases naming the visible cues you relied on.
    - Hints from badge OCR and from an on-device classifier are unverified and may be wrong. Use them only when the images support them.
    - Works for cars, SUVs, vans, pickups, trucks, buses and motorcycles; give the make and model if you know them.
    Answer with the JSON object only.
    """

    static func prompt(_ ctx: Context, imageCount: Int) -> String {
        var text = "Identify this vehicle. \(imageCount) image\(imageCount == 1 ? "" : "s") of the same vehicle follow above."
        if let colour = ctx.colour, !colour.isEmpty {
            text += "\nMeasured body colour: \(colour.lowercased())."
        }
        if !ctx.ocrLines.isEmpty {
            text += "\nBadge OCR read (noisy, unverified): " + ctx.ocrLines.prefix(8).joined(separator: " | ")
        }
        if !ctx.modelNumbers.isEmpty {
            text += "\nModel numbers matched in that text: " + ctx.modelNumbers.joined(separator: ", ")
        }
        if !ctx.classifier.isEmpty {
            let list = ctx.classifier.prefix(5).map { p -> String in
                var name = "\(p.label.make) \(p.label.model)"
                if !p.label.generation.isEmpty { name += " \(p.label.generation)" }
                if let years = p.label.years { name += " (\(years))" }
                return "\(name) \(Int((p.probability * 100).rounded()))%"
            }
            text += "\nOn-device classifier top 5 (unverified, may be wrong): " + list.joined(separator: "; ")
        }
        if ctx.watch.isEmpty {
            text += "\nThere is no watchlist: set watchlist_match to -1 and watchlist_reason to an empty string."
        } else {
            text += "\nWatchlist (index: description):\n"
            for (index, item) in ctx.watch.enumerated() { text += "\(index): \(item.description)\n" }
            text += "Set watchlist_match to the index of the watchlist entry this vehicle clearly matches, otherwise -1. watchlist_reason is a short reason."
        }
        return text
    }

    static let schema: JSONValue = {
        let spec = Schema.object([
            ("engine", Schema.nullable(Schema.string("for example 6.2L V8"))),
            ("hp", Schema.nullable(Schema.integer())),
            ("drivetrain", Schema.nullable(Schema.string("FWD, RWD, AWD or 4WD"))),
        ])
        let alternative = Schema.object([
            ("make", Schema.string()),
            ("model", Schema.string()),
            ("generation", Schema.nullable(Schema.string())),
            ("confidence", Schema.number("0 to 1")),
        ])
        return Schema.object([
            ("make", Schema.string()),
            ("model", Schema.string()),
            ("trim", Schema.nullable(Schema.string())),
            ("generation_name", Schema.nullable(Schema.string("generation or chassis code, for example C6"))),
            ("year_start", Schema.nullable(Schema.integer())),
            ("year_end", Schema.nullable(Schema.integer())),
            ("body", Schema.string()),
            ("color", Schema.string()),
            ("distinguishing_features", Schema.array(of: Schema.string())),
            ("badge_text_seen", Schema.array(of: Schema.string())),
            ("spec", Schema.nullable(spec)),
            ("confidence", Schema.number("0 to 1")),
            ("alternatives", Schema.array(of: alternative)),
            ("watchlist_match", Schema.integer("watchlist index or -1")),
            ("watchlist_reason", Schema.string()),
        ])
    }()

    /// Sends the crops (long side 640 px, JPEG 0.8) in one request.
    static func run(route: VisionRoute, tier: VehicleTier, thinking: String?,
                    images: [CGImage], context: Context, media: String? = nil) async throws -> GeminiVehicleAnswer {
        let jpegs = images.compactMap { GeminiClient.jpeg(from: $0, maxDimension: 640, quality: 0.8) }
        guard !jpegs.isEmpty else { throw VisionError.decoding }
        let request = VisionRequest(
            system: system, prompt: prompt(context, imageCount: jpegs.count), jpegs: jpegs, schema: schema,
            maxOutputTokens: tier == .lite ? 1400 : 3200, thinking: thinking, mediaResolution: media
        )
        return try await route.send(request, strong: tier == .strong).decode(GeminiVehicleAnswer.self)
    }

    // MARK: Answer -> evidence

    static func evidenceSource(tier: VehicleTier, provider: VisionProviderID) -> VehicleEvidence.Source {
        if provider == .openRouter { return .openRouter }
        return tier == .lite ? .geminiLite : .geminiStrong
    }

    /// Primary answer plus runners-up as evidence for the fusion engine.
    static func evidence(from answer: GeminiVehicleAnswer, tier: VehicleTier, provider: VisionProviderID = .gemini,
                         hinted: Bool, answerID: Int) -> [VehicleEvidence] {
        let source = evidenceSource(tier: tier, provider: provider)
        var out: [VehicleEvidence] = []

        let make = BadgeTable.normalizeMake(answer.make ?? "")
        if !make.isEmpty {
            let canon = ModelCanon.canonical(make: make, model: answer.model ?? "")
            var e = VehicleEvidence(source: source, make: make, model: canon.model, confidence: answer.reportedConfidence)
            e.generation = ModelCanon.cleanGeneration(answer.generationName)
            if let start = answer.yearStart, (1950...2100).contains(start) {
                var end = start
                if let last = answer.yearEnd, last >= start, last <= 2100 { end = last }
                e.years = start...end
            }
            e.hinted = hinted
            e.answer = answerID
            e.trim = (answer.trim ?? "").uppercased()
            if e.trim.isEmpty, !canon.trim.isEmpty { e.trim = canon.trim }
            e.body = (answer.body ?? "").uppercased()
            e.color = (answer.color ?? "").uppercased()
            if let s = answer.spec {
                let spec = VehicleSpec(engine: s.engine ?? "", hp: s.hp ?? "", drivetrain: s.drivetrain ?? "")
                if !spec.isEmpty { e.spec = spec }
            }
            out.append(e)
        }

        for alt in (answer.alternatives ?? []).prefix(3) {
            let altMake = BadgeTable.normalizeMake(alt.make ?? "")
            guard !altMake.isEmpty, let altModel = alt.model, !altModel.isEmpty else { continue }
            let canon = ModelCanon.canonical(make: altMake, model: altModel)
            var e = VehicleEvidence(source: source, make: altMake, model: canon.model, confidence: min(max(alt.confidence ?? 0.2, 0), 1))
            e.generation = ModelCanon.cleanGeneration(alt.generation)
            e.secondary = true
            e.hinted = hinted
            e.answer = answerID
            // The same model as the main answer adds nothing as a runner-up.
            if let main = out.first, main.make == e.make, ModelCanon.agree(main.model, e.model) { continue }
            out.append(e)
        }
        return out
    }
}
