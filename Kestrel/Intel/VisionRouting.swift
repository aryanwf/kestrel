import Foundation

struct VisionRoute {
    let provider: VisionProviderID
    let model: String
    let quotaKey: String
    let key: String

    func send(_ request: VisionRequest, strong: Bool = false) async throws -> VisionResponse {
        try await VisionRoute.provider(provider, strong: strong).generate(request, model: model, apiKey: key)
    }

    static func provider(_ id: VisionProviderID, strong: Bool) -> VisionLLMProvider {
        switch id {
        case .gemini: return strong ? GeminiProvider.strong : GeminiProvider.lite
        case .openRouter: return strong ? OpenRouterProvider.strong : OpenRouterProvider.lite
        }
    }
}

enum VisionRouting {
    static func gemini(strong: Bool = false) -> VisionRoute {
        let model = strong ? Settings.effectiveEscalationModel : Settings.geminiModel
        return VisionRoute(provider: .gemini, model: model, quotaKey: model, key: Settings.geminiApiKey)
    }

    static func openRouter() -> VisionRoute {
        let model = Settings.openRouterModel
        return VisionRoute(provider: .openRouter, model: model, quotaKey: QuotaManager.openRouterKey(for: model), key: Settings.openRouterApiKey)
    }

    static func primary(strong: Bool = false) -> VisionRoute {
        Settings.aiProvider == .openRouter ? openRouter() : gemini(strong: strong)
    }

    static var backupEnabled: Bool {
        Settings.aiProvider == .gemini && Settings.openRouterFallback && !Settings.openRouterApiKey.isEmpty
    }

    static func routes(strong: Bool = false) -> [VisionRoute] {
        var list = [primary(strong: strong)]
        if backupEnabled { list.append(openRouter()) }
        return list
    }
}
