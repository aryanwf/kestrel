import Foundation

struct GeminiProvider: VisionLLMProvider {
    static let lite = GeminiProvider(client: GeminiClient(timeout: 8))
    static let strong = GeminiProvider(client: GeminiClient(timeout: 16))

    let client: GeminiClient
    var id: VisionProviderID { .gemini }

    func generate(_ request: VisionRequest, model: String, apiKey: String) async throws -> VisionResponse {
        do {
            let result = try await client.generateWithUsage(
                apiKey: apiKey, model: model, system: request.system, prompt: request.prompt, jpegs: request.jpegs,
                schema: request.schema, maxOutputTokens: request.maxOutputTokens, thinkingLevel: request.thinking,
                mediaResolution: request.mediaResolution
            )
            return VisionResponse(text: result.text, usage: result.usage)
        } catch let error as GeminiError {
            throw Self.translate(error)
        }
    }

    func testKey(apiKey: String, model: String) async -> String {
        await client.testKey(apiKey: apiKey, model: model)
    }

    static func translate(_ error: GeminiError) -> VisionError {
        switch error {
        case .noKey: return .noKey
        case .offline: return .offline
        case .timeout: return .timeout
        case .rateLimited(let retryAfter, let daily): return daily ? .dailyQuota : .rateLimited(retryAfter: retryAfter)
        case .verifyRequired: return .verifyRequired
        case .server(let code): return .server(code)
        case .http(let code, let message): return error.isBadKey ? .badKey(message) : .http(code, message)
        case .blocked: return .blocked
        case .formatError(let message): return .formatError(message)
        case .emptyResponse: return .emptyResponse
        case .decoding: return .decoding
        }
    }
}
