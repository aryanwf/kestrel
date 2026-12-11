import Foundation

struct OpenRouterProvider: VisionLLMProvider {
    static let endpoint = "https://openrouter.ai/api/v1/chat/completions"
    static let referer = "https://github.com/aryanwf/kestrel"
    static let title = "Kestrel"
    static let temperature = 0.1
    static let maxTokensCap = 1600

    static let lite = OpenRouterProvider(timeout: 12)
    static let strong = OpenRouterProvider(timeout: 24)

    private let session: URLSession
    let timeout: TimeInterval
    var id: VisionProviderID { .openRouter }

    init(timeout: TimeInterval) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 2
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
        self.timeout = timeout
    }


    private enum Mode: Int {
        case schema = 0
        case object
        case prompt

        var next: Mode { Mode(rawValue: rawValue + 1) ?? .prompt }
    }

    private static let stateLock = NSLock()
    private static var modes: [String: Mode] = [:]
    private static var reasoningRejected: Set<String> = []

    private static func mode(for model: String) -> Mode {
        stateLock.lock(); defer { stateLock.unlock() }
        return modes[model] ?? .schema
    }

    private static func setMode(_ mode: Mode, for model: String) {
        stateLock.lock(); defer { stateLock.unlock() }
        modes[model] = mode
    }

    private static func sendsReasoning(for model: String) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return !reasoningRejected.contains(model)
    }

    private static func rejectReasoning(for model: String) {
        stateLock.lock(); defer { stateLock.unlock() }
        reasoningRejected.insert(model)
    }


    func generate(_ request: VisionRequest, model: String, apiKey: String) async throws -> VisionResponse {
        guard !apiKey.isEmpty else { throw VisionError.noKey }
        var mode: Mode = request.schema == nil ? .prompt : Self.mode(for: model)
        var reasoning = Self.sendsReasoning(for: model)
        var failure: VisionError?
        for _ in 0..<4 {
            do {
                return try await send(request, model: model, apiKey: apiKey, mode: mode, sendReasoning: reasoning)
            } catch let error as VisionError {
                guard case .formatError(let message) = error else { throw error }
                let text = message.lowercased()
                if reasoning, text.contains("reasoning") {
                    reasoning = false
                    Self.rejectReasoning(for: model)
                } else if request.schema != nil, mode != .prompt,
                          text.isEmpty || ["response_format", "json", "schema", "structured", "parameter"].contains(where: { text.contains($0) }) {
                    mode = mode.next
                    Self.setMode(mode, for: model)
                } else {
                    throw error
                }
                failure = error
            }
        }
        throw failure ?? VisionError.formatError("")
    }

    func testKey(apiKey: String, model: String) async -> String {
        do {
            let answer = try await generate(VisionRequest(prompt: "Reply with the single word OK.", maxOutputTokens: 32), model: model, apiKey: apiKey)
            return answer.text.isEmpty ? "ERROR: EMPTY RESPONSE" : "OK"
        } catch let error as VisionError {
            return "ERROR: \(error.summary)"
        } catch {
            return "ERROR: \(error.localizedDescription)"
        }
    }

    private func send(_ request: VisionRequest, model: String, apiKey: String, mode: Mode, sendReasoning: Bool) async throws -> VisionResponse {
        guard let url = URL(string: Self.endpoint) else { throw VisionError.decoding }
        let body = Self.body(for: request, model: model, mode: mode, sendReasoning: sendReasoning)

        var urlRequest = URLRequest(url: url, timeoutInterval: timeout)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(Self.referer, forHTTPHeaderField: "HTTP-Referer")
        urlRequest.setValue(Self.title, forHTTPHeaderField: "X-Title")
        urlRequest.httpBody = try JSONEncoder().encode(body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch let error as URLError {
            throw VisionError.from(error)
        }
        guard let http = response as? HTTPURLResponse else { throw VisionError.decoding }
        if http.statusCode != 200 {
            throw Self.classify(code: http.statusCode, data: data, retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                                reset: http.value(forHTTPHeaderField: "X-RateLimit-Reset"))
        }

        guard let decoded = try? JSONDecoder().decode(ChatResponse.self, from: data) else { throw VisionError.decoding }
        if let error = decoded.error { throw Self.classify(code: error.code ?? 502, info: error, retryAfter: nil, reset: nil) }
        guard let choice = decoded.choices?.first else { throw VisionError.emptyResponse }
        if choice.finishReason == "error" { throw VisionError.server(502) }

        var usage = VisionUsage()
        if let u = decoded.usage {
            let reasoningTokens = u.completionTokensDetails?.reasoningTokens ?? 0
            usage = VisionUsage(prompt: u.promptTokens ?? 0, candidates: max(0, (u.completionTokens ?? 0) - reasoningTokens), thoughts: reasoningTokens)
            QuotaManager.shared.recordUsage(model: QuotaManager.openRouterKey(for: model), usage: usage)
        }
        var text = (choice.message?.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { throw VisionError.emptyResponse }
        if let schema = request.schema, Self.isArrayRoot(schema) { text = Self.unwrapItems(text) }
        return VisionResponse(text: text, usage: usage)
    }


    private static func body(for request: VisionRequest, model: String, mode: Mode, sendReasoning: Bool) -> JSONValue {
        let schemaRoot = request.schema.map { Self.rootSchema($0) }

        var system = request.system
        if let schemaRoot {
            let hint: String
            if mode == .schema {
                hint = "Answer with JSON only."
            } else {
                hint = "Reply with one JSON object only (no Markdown, no commentary) that matches this JSON Schema:\n" + compactJSON(schemaRoot)
            }
            system = [request.system, hint].compactMap { $0 }.joined(separator: "\n\n")
        }

        var messages: [JSONValue] = []
        if let system { messages.append(.object(["role": .string("system"), "content": .string(system)])) }

        var parts: [JSONValue] = []
        for (index, jpeg) in request.jpegs.enumerated() {
            if request.jpegs.count > 1 {
                parts.append(.object(["type": .string("text"), "text": .string("IMAGE \(index + 1) OF \(request.jpegs.count):")]))
            }
            parts.append(.object([
                "type": .string("image_url"),
                "image_url": .object(["url": .string("data:image/jpeg;base64," + jpeg.base64EncodedString())]),
            ]))
        }
        parts.append(.object(["type": .string("text"), "text": .string(request.prompt)]))
        messages.append(.object(["role": .string("user"), "content": .array(parts)]))

        var body: [String: JSONValue] = [
            "model": .string(model),
            "messages": .array(messages),
            "temperature": .number(temperature),
            "max_tokens": .number(Double(min(request.maxOutputTokens, maxTokensCap))),
            "stream": .bool(false),
        ]
        if sendReasoning { body["reasoning"] = .object(["enabled": .bool(false)]) }
        if let schemaRoot, mode != .prompt {
            if mode == .schema {
                body["response_format"] = .object([
                    "type": .string("json_schema"),
                    "json_schema": .object(["name": .string("kestrel_answer"), "strict": .bool(true), "schema": schemaRoot]),
                ])
            } else {
                body["response_format"] = .object(["type": .string("json_object")])
            }
            body["provider"] = .object(["require_parameters": .bool(true)])
        }
        return .object(body)
    }

    private static func compactJSON(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }


    static func isArrayRoot(_ schema: JSONValue) -> Bool {
        if case .object(let fields) = schema, fields["type"] == JSONValue.string("array") { return true }
        return false
    }

    static func rootSchema(_ schema: JSONValue) -> JSONValue {
        let standard = standardSchema(schema)
        guard isArrayRoot(schema) else { return standard }
        return .object([
            "type": .string("object"),
            "properties": .object(["items": standard]),
            "required": .array([.string("items")]),
            "additionalProperties": .bool(false),
        ])
    }

    static func standardSchema(_ value: JSONValue) -> JSONValue {
        guard case .object(var fields) = value else { return value }
        let nullable = fields["nullable"] == JSONValue.bool(true)
        fields["nullable"] = nil
        fields["propertyOrdering"] = nil
        if case .object(let properties)? = fields["properties"] {
            fields["properties"] = .object(properties.mapValues { standardSchema($0) })
            fields["additionalProperties"] = .bool(false)
        }
        if let items = fields["items"] { fields["items"] = standardSchema(items) }
        if nullable, case .string(let type)? = fields["type"] { fields["type"] = .array([.string(type), .string("null")]) }
        return .object(fields)
    }

    private static func unwrapItems(_ text: String) -> String {
        for candidate in JSONExtract.candidates(in: text) {
            guard let data = candidate.data(using: .utf8), let value = try? JSONSerialization.jsonObject(with: data) else { continue }
            if value is [Any] { return candidate }
            if let object = value as? [String: Any], let items = object["items"] as? [Any],
               let out = try? JSONSerialization.data(withJSONObject: items), let string = String(data: out, encoding: .utf8) {
                return string
            }
        }
        return text
    }


    static func classify(code: Int, data: Data, retryAfter: String?, reset: String?, now: Date = Date()) -> VisionError {
        let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: data)
        let info = envelope?.error ?? ErrorEnvelope.Body(code: code, message: String(data: data.prefix(200), encoding: .utf8), metadata: nil)
        return classify(code: code, info: info, retryAfter: retryAfter, reset: reset, now: now)
    }

    static func classify(code: Int, info: ErrorEnvelope.Body, retryAfter: String?, reset: String?, now: Date = Date()) -> VisionError {
        let message = String((info.message ?? "").prefix(160))
        let lower = (message + " " + info.rawText).lowercased()
        switch code {
        case 401:
            return .badKey(message)
        case 402:
            return .noCredits
        case 403:
            if lower.contains("moderation") || lower.contains("flagged") { return .blocked }
            return .badKey(message)
        case 408:
            return .timeout
        case 429:
            var delay = retryAfter.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if delay == nil, let stamp = reset.flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }) {
                let seconds = stamp > 1e11 ? stamp / 1000 : stamp
                let wait = seconds - now.timeIntervalSince1970
                if wait > 0, wait < 172_800 { delay = wait }
            }
            let perDay = lower.contains("per-day") || lower.contains("per day") || (info.providerName == nil && (delay ?? 0) > 900)
            return perDay ? .dailyQuota : .rateLimited(retryAfter: delay)
        case 400, 404, 422:
            return .formatError(message)
        case 500...:
            return .server(code)
        default:
            return .http(code, message)
        }
    }

    struct ErrorEnvelope: Decodable {
        struct Body: Decodable {
            let code: Int?
            let message: String?
            let metadata: [String: JSONValue]?

            enum CodingKeys: String, CodingKey { case code, message, metadata }

            init(code: Int?, message: String?, metadata: [String: JSONValue]?) {
                self.code = code
                self.message = message
                self.metadata = metadata
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                if let number = try? c.decode(Int.self, forKey: .code) {
                    code = number
                } else if let text = try? c.decode(String.self, forKey: .code) {
                    code = Int(text)
                } else {
                    code = nil
                }
                message = try? c.decode(String.self, forKey: .message)
                metadata = try? c.decode([String: JSONValue].self, forKey: .metadata)
            }

            var providerName: String? {
                if case .string(let name)? = metadata?["provider_name"] { return name }
                return nil
            }

            var rawText: String {
                if case .string(let raw)? = metadata?["raw"] { return String(raw.prefix(300)) }
                return ""
            }
        }

        let error: Body?
    }
}

private struct ChatResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable {
            struct Part: Decodable { let text: String? }

            let content: String?

            enum CodingKeys: String, CodingKey { case content }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                if let text = try? c.decode(String.self, forKey: .content) {
                    content = text
                } else if let parts = try? c.decode([Part].self, forKey: .content) {
                    content = parts.compactMap { $0.text }.joined()
                } else {
                    content = nil
                }
            }
        }

        let message: Message?
        let finishReason: String?

        enum CodingKeys: String, CodingKey {
            case message
            case finishReason = "finish_reason"
        }
    }

    struct Usage: Decodable {
        struct Details: Decodable {
            let reasoningTokens: Int?

            enum CodingKeys: String, CodingKey { case reasoningTokens = "reasoning_tokens" }
        }

        let promptTokens: Int?
        let completionTokens: Int?
        let completionTokensDetails: Details?

        enum CodingKeys: String, CodingKey {
            case promptTokens = "prompt_tokens"
            case completionTokens = "completion_tokens"
            case completionTokensDetails = "completion_tokens_details"
        }
    }

    let choices: [Choice]?
    let usage: Usage?
    let error: OpenRouterProvider.ErrorEnvelope.Body?
}
