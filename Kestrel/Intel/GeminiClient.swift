import Foundation
import UIKit

enum JSONValue: Codable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let v = try? c.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? c.decode(Double.self) {
            self = .number(v)
        } else if let v = try? c.decode(String.self) {
            self = .string(v)
        } else if let v = try? c.decode([JSONValue].self) {
            self = .array(v)
        } else if let v = try? c.decode([String: JSONValue].self) {
            self = .object(v)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

enum Schema {
    static func string(_ description: String? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": .string("string")]
        if let description { o["description"] = .string(description) }
        return .object(o)
    }

    static func number(_ description: String? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": .string("number")]
        if let description { o["description"] = .string(description) }
        return .object(o)
    }

    static func integer(_ description: String? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": .string("integer")]
        if let description { o["description"] = .string(description) }
        return .object(o)
    }

    static func nullable(_ value: JSONValue) -> JSONValue {
        guard case .object(var fields) = value else { return value }
        fields["nullable"] = .bool(true)
        return .object(fields)
    }

    static func array(of items: JSONValue) -> JSONValue {
        .object(["type": .string("array"), "items": items])
    }

    static func object(_ properties: [(String, JSONValue)]) -> JSONValue {
        var props: [String: JSONValue] = [:]
        for (name, value) in properties { props[name] = value }
        return .object([
            "type": .string("object"),
            "properties": .object(props),
            "required": .array(properties.map { .string($0.0) }),
            "propertyOrdering": .array(properties.map { .string($0.0) }),
        ])
    }
}

enum GeminiError: Error {
    case noKey
    case offline
    case timeout

    case rateLimited(retryAfter: Double?, daily: Bool)

    case verifyRequired
    case server(Int)
    case http(Int, String)
    case blocked

    case formatError(String)
    case emptyResponse
    case decoding

    var isBadKey: Bool {
        if case .http(let code, _) = self { return code == 400 || code == 401 || code == 403 }
        return false
    }

    var summary: String {
        switch self {
        case .noKey: return "NO KEY"
        case .offline: return "OFFLINE"
        case .timeout: return "TIMEOUT"
        case .rateLimited(_, let daily): return daily ? "DAILY QUOTA USED" : "RATE LIMITED"
        case .verifyRequired: return "VERIFY ACCOUNT IN AI STUDIO"
        case .server(let code): return "SERVER ERROR \(code)"
        case .http(let code, let message): return message.isEmpty ? "HTTP \(code)" : "HTTP \(code): \(message)"
        case .blocked: return "BLOCKED BY SAFETY FILTER"
        case .formatError(let message): return "API FORMAT ERROR: \(message)"
        case .emptyResponse: return "EMPTY RESPONSE"
        case .decoding: return "BAD RESPONSE"
        }
    }
}

private struct GenerateRequest: Encodable {
    struct InlineData: Encodable {
        let mimeType: String
        let data: String
    }

    struct Part: Encodable {
        var text: String?
        var inlineData: InlineData?
    }

    struct Content: Encodable {
        let role: String
        let parts: [Part]
    }

    struct ThinkingConfig: Encodable {
        let thinkingLevel: String
    }

    struct GenerationConfig: Encodable {
        var temperature: Double
        var maxOutputTokens: Int
        var responseMimeType: String?
        var responseSchema: JSONValue?
        var thinkingConfig: ThinkingConfig?
        var mediaResolution: String?
    }

    struct SystemInstruction: Encodable {
        let parts: [Part]
    }

    let contents: [Content]
    let generationConfig: GenerationConfig
    var systemInstruction: SystemInstruction?
}

private struct GenerateResponse: Decodable {
    struct Candidate: Decodable {
        struct Content: Decodable {
            struct Part: Decodable {
                let text: String?
                let thought: Bool?
            }
            let parts: [Part]?
        }
        let content: Content?
        let finishReason: String?
    }

    struct PromptFeedback: Decodable {
        let blockReason: String?
    }

    struct UsageMetadata: Decodable {
        let promptTokenCount: Int?
        let candidatesTokenCount: Int?
        let thoughtsTokenCount: Int?
    }

    let candidates: [Candidate]?
    let promptFeedback: PromptFeedback?
    let usageMetadata: UsageMetadata?
}

private struct ErrorEnvelope: Decodable {
    struct Body: Decodable {
        let code: Int?
        let message: String?
        let status: String?
    }
    let error: Body?
}

struct GeminiClient {
    static let endpoint = "https://generativelanguage.googleapis.com/v1beta/models"

    private let session: URLSession
    let timeout: TimeInterval

    init(timeout: TimeInterval = 8) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 2
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
        self.timeout = timeout
    }

    static func isLite(_ model: String) -> Bool { model.lowercased().contains("lite") }

    static func thinkingLevel(for model: String, requested: String? = nil) -> String {
        let level = (requested ?? (isLite(model) ? "minimal" : "low")).lowercased()
        switch level {
        case "minimal": return isLite(model) ? "MINIMAL" : "LOW"
        case "low", "medium", "high": return level.uppercased()
        default: return "LOW"
        }
    }

    func generate(
        apiKey: String,
        model: String,
        prompt: String,
        jpeg: Data?,
        schema: JSONValue?,
        maxOutputTokens: Int = 512,
        mediaResolution: String? = nil
    ) async throws -> String {
        try await generate(apiKey: apiKey, model: model, system: nil, prompt: prompt, jpegs: jpeg.map { [$0] } ?? [],
                           schema: schema, maxOutputTokens: maxOutputTokens, thinkingLevel: nil, mediaResolution: mediaResolution)
    }

    private enum Feature: String { case media, thinking }

    private actor DisabledFeatures {
        private var keys: Set<String> = []

        func contains(_ feature: Feature, model: String) -> Bool {
            keys.contains("\(model)|\(feature.rawValue)")
        }

        func insert(_ feature: Feature, model: String) {
            keys.insert("\(model)|\(feature.rawValue)")
        }
    }

    private static let disabledFeatures = DisabledFeatures()

    private static func rejectedFeature(_ error: GeminiError) -> Feature? {
        guard case .http(400, let message) = error else { return nil }
        let m = message.lowercased()
        if m.contains("mediaresolution") || m.contains("media_resolution") { return .media }
        if m.contains("thinking") { return .thinking }
        return nil
    }

    static let lowRes = "MEDIA_RESOLUTION_LOW"
    static let mediumRes = "MEDIA_RESOLUTION_MEDIUM"

    static func classify(code: Int, data: Data, retryAfterHeader: String?) -> GeminiError {
        let body = String(data: data, encoding: .utf8) ?? ""
        let lower = body.lowercased()
        if code == 429 {
            var delay = retryAfterHeader.flatMap { Double($0) }
            if let regex = try? NSRegularExpression(pattern: "\"retryDelay\"\\s*:\\s*\"([0-9.]+)s\""),
               let match = regex.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
               let range = Range(match.range(at: 1), in: body), let value = Double(body[range]) {
                delay = value
            }
            let daily = lower.contains("perday") || lower.contains("per day") || lower.contains("requests_per_day")
            return .rateLimited(retryAfter: delay, daily: daily)
        }
        if code == 403, lower.contains("free_tier_verification_required") { return .verifyRequired }
        let message = (try? JSONDecoder().decode(ErrorEnvelope.self, from: data))?.error?.message ?? ""
        return .http(code, String(message.prefix(120)))
    }

    func generate(
        apiKey: String,
        model: String,
        system: String?,
        prompt: String,
        jpegs: [Data],
        schema: JSONValue?,
        maxOutputTokens: Int = 512,
        thinkingLevel: String?,
        mediaResolution: String? = nil
    ) async throws -> String {
        try await generateWithUsage(apiKey: apiKey, model: model, system: system, prompt: prompt, jpegs: jpegs, schema: schema,
                                    maxOutputTokens: maxOutputTokens, thinkingLevel: thinkingLevel, mediaResolution: mediaResolution).text
    }

    func generateWithUsage(
        apiKey: String,
        model: String,
        system: String?,
        prompt: String,
        jpegs: [Data],
        schema: JSONValue?,
        maxOutputTokens: Int = 512,
        thinkingLevel: String?,
        mediaResolution: String? = nil
    ) async throws -> (text: String, usage: VisionUsage) {
        guard !apiKey.isEmpty else { throw GeminiError.noKey }
        let mediaDisabled = await Self.disabledFeatures.contains(.media, model: model)
        let thinkingDisabled = await Self.disabledFeatures.contains(.thinking, model: model)
        var sendMedia = !jpegs.isEmpty && mediaResolution != nil && !mediaDisabled
        var sendThinking = !thinkingDisabled
        var failure: GeminiError?
        for _ in 0..<3 {
            do {
                return try await send(apiKey: apiKey, model: model, system: system, prompt: prompt, jpegs: jpegs, schema: schema,
                                      maxOutputTokens: maxOutputTokens, thinkingLevel: thinkingLevel,
                                      mediaResolution: sendMedia ? mediaResolution : nil, sendThinking: sendThinking)
            } catch let error as GeminiError {
                guard let feature = Self.rejectedFeature(error) else {
                    if failure != nil, case .http(400, _) = error { throw GeminiError.formatError(error.summary) }
                    throw error
                }
                switch feature {
                case .media:
                    guard sendMedia else { throw GeminiError.formatError(error.summary) }
                    sendMedia = false
                case .thinking:
                    guard sendThinking else { throw GeminiError.formatError(error.summary) }
                    sendThinking = false
                }
                failure = error
                await Self.disabledFeatures.insert(feature, model: model)
            }
        }
        throw GeminiError.formatError(failure?.summary ?? "")
    }

    private func send(
        apiKey: String,
        model: String,
        system: String?,
        prompt: String,
        jpegs: [Data],
        schema: JSONValue?,
        maxOutputTokens: Int,
        thinkingLevel: String?,
        mediaResolution: String?,
        sendThinking: Bool
    ) async throws -> (text: String, usage: VisionUsage) {
        guard let url = URL(string: "\(Self.endpoint)/\(model):generateContent") else { throw GeminiError.decoding }

        var parts: [GenerateRequest.Part] = []
        for (index, jpeg) in jpegs.enumerated() {
            if jpegs.count > 1 { parts.append(.init(text: "IMAGE \(index + 1) OF \(jpegs.count):", inlineData: nil)) }
            parts.append(.init(text: nil, inlineData: .init(mimeType: "image/jpeg", data: jpeg.base64EncodedString())))
        }
        parts.append(GenerateRequest.Part(text: prompt, inlineData: nil))
        var body = GenerateRequest(
            contents: [.init(role: "user", parts: parts)],
            generationConfig: .init(
                temperature: 0.1,
                maxOutputTokens: maxOutputTokens,
                responseMimeType: schema == nil ? nil : "application/json",
                responseSchema: schema,
                thinkingConfig: sendThinking ? .init(thinkingLevel: Self.thinkingLevel(for: model, requested: thinkingLevel)) : nil,
                mediaResolution: jpegs.isEmpty ? nil : mediaResolution
            )
        )
        if let system { body.systemInstruction = .init(parts: [.init(text: system, inlineData: nil)]) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff,
                 .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                throw GeminiError.offline
            case .timedOut:
                throw GeminiError.timeout
            default:
                throw GeminiError.offline
            }
        }

        guard let http = response as? HTTPURLResponse else { throw GeminiError.decoding }
        let code = http.statusCode
        if code >= 500 { throw GeminiError.server(code) }
        if code != 200 {
            throw Self.classify(code: code, data: data, retryAfterHeader: http.value(forHTTPHeaderField: "Retry-After"))
        }

        guard let decoded = try? JSONDecoder().decode(GenerateResponse.self, from: data) else { throw GeminiError.decoding }
        var usage = VisionUsage()
        if let meta = decoded.usageMetadata {
            usage = VisionUsage(prompt: meta.promptTokenCount ?? 0, candidates: meta.candidatesTokenCount ?? 0, thoughts: meta.thoughtsTokenCount ?? 0)
            await QuotaManager.shared.recordUsage(model: model, usage: usage)
        }
        if decoded.promptFeedback?.blockReason != nil { throw GeminiError.blocked }
        let text = (decoded.candidates?.first?.content?.parts ?? [])
            .filter { $0.thought != true }
            .compactMap { $0.text }
            .joined()
        if text.isEmpty { throw GeminiError.emptyResponse }
        return (text, usage)
    }

    func testKey(apiKey: String, model: String) async -> String {
        do {
            _ = try await generate(apiKey: apiKey, model: model, prompt: "Reply with the single word OK.", jpeg: nil, schema: nil, maxOutputTokens: 32)
            return "OK"
        } catch let error as GeminiError {
            return "ERROR: \(error.summary)"
        } catch {
            return "ERROR: \(error.localizedDescription)"
        }
    }

    static func jpeg(from image: CGImage, maxDimension: CGFloat, quality: CGFloat = 0.7) -> Data? {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        guard w > 0, h > 0 else { return nil }
        let scale = min(1, maxDimension / max(w, h))
        let size = CGSize(width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let rendered = renderer.image { ctx in
            UIImage(cgImage: image).draw(in: CGRect(origin: .zero, size: size))
        }
        return rendered.jpegData(compressionQuality: quality)
    }
}
