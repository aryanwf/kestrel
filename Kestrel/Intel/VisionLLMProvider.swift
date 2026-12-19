import Foundation

enum VisionProviderID: String, CaseIterable, Sendable {
    case gemini
    case openRouter

    var displayName: String { self == .gemini ? "Gemini" : "OpenRouter" }

    var missingKeyText: String { self == .gemini ? "No Gemini API key" : "No OpenRouter key" }
}

struct VisionRequest {
    var system: String?
    var prompt: String
    var jpegs: [Data] = []
    var schema: JSONValue?
    var maxOutputTokens = 512
    var thinking: String?
    var mediaResolution: String?
}

struct VisionUsage {
    var prompt = 0
    var candidates = 0
    var thoughts = 0
}

struct VisionResponse {
    let text: String
    let usage: VisionUsage

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let decoder = JSONDecoder()
        if let data = text.data(using: .utf8), let value = try? decoder.decode(T.self, from: data) { return value }
        for candidate in JSONExtract.candidates(in: text) {
            if let data = candidate.data(using: .utf8), let value = try? decoder.decode(T.self, from: data) { return value }
        }
        throw VisionError.decoding
    }
}

enum VisionError: Error {
    case noKey
    case offline
    case timeout
    case rateLimited(retryAfter: Double?)
    case dailyQuota
    case badKey(String)
    case noCredits
    case verifyRequired
    case server(Int)
    case http(Int, String)
    case blocked
    case formatError(String)
    case emptyResponse
    case decoding

    var summary: String {
        switch self {
        case .noKey: return "NO KEY"
        case .offline: return "OFFLINE"
        case .timeout: return "TIMEOUT"
        case .rateLimited: return "RATE LIMITED"
        case .dailyQuota: return "DAILY QUOTA USED"
        case .badKey(let message): return message.isEmpty ? "KEY REJECTED" : "KEY REJECTED: \(message)"
        case .noCredits: return "NO CREDITS ON THE ACCOUNT"
        case .verifyRequired: return "VERIFY ACCOUNT IN AI STUDIO"
        case .server(let code): return "SERVER ERROR \(code)"
        case .http(let code, let message): return message.isEmpty ? "HTTP \(code)" : "HTTP \(code): \(message)"
        case .blocked: return "BLOCKED BY SAFETY FILTER"
        case .formatError(let message): return "API FORMAT ERROR: \(message)"
        case .emptyResponse: return "EMPTY RESPONSE"
        case .decoding: return "BAD RESPONSE"
        }
    }

    static func from(_ error: URLError) -> VisionError {
        error.code == .timedOut ? .timeout : .offline
    }
}

protocol VisionLLMProvider {
    var id: VisionProviderID { get }

    func generate(_ request: VisionRequest, model: String, apiKey: String) async throws -> VisionResponse

    func testKey(apiKey: String, model: String) async -> String
}

enum JSONExtract {
    static func stripFences(_ text: String) -> String {
        var out = text
        for fence in ["```json", "```JSON", "```"] { out = out.replacingOccurrences(of: fence, with: "") }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func candidates(in text: String) -> [String] {
        let bytes = Array(stripFences(text).utf8)
        var found: [String] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            guard byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") else {
                index += 1
                continue
            }
            if let end = balancedEnd(bytes, from: index) {
                found.append(String(decoding: bytes[index...end], as: UTF8.self))
                index = end + 1
            } else {
                index += 1
            }
        }
        return found
    }

    private static func balancedEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        var stack: [UInt8] = []
        var inString = false
        var escaped = false
        var i = start
        while i < bytes.count {
            let b = bytes[i]
            if inString {
                if escaped {
                    escaped = false
                } else if b == UInt8(ascii: "\\") {
                    escaped = true
                } else if b == UInt8(ascii: "\"") {
                    inString = false
                }
            } else {
                switch b {
                case UInt8(ascii: "\""): inString = true
                case UInt8(ascii: "{"): stack.append(UInt8(ascii: "}"))
                case UInt8(ascii: "["): stack.append(UInt8(ascii: "]"))
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    guard stack.last == b else { return nil }
                    stack.removeLast()
                    if stack.isEmpty { return i }
                default: break
                }
            }
            i += 1
        }
        return nil
    }
}
