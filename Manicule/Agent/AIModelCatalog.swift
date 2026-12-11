import Foundation
import Observation

/// Thinking / reasoning effort levels supported by Gemini 3/4 models (`thinkingConfig.thinkingLevel`).
enum GeminiThinkingLevel: String, CaseIterable, Identifiable, Sendable {
    case automatic = "auto"
    case minimal = "MINIMAL"
    case low = "LOW"
    case medium = "MEDIUM"
    case high = "HIGH"

    var id: String { rawValue }

    /// Value sent in `generationConfig.thinkingConfig.thinkingLevel`, or `nil` to let the model use its own default.
    var apiLevel: String? {
        self == .automatic ? nil : rawValue
    }

    var title: String {
        switch self {
        case .automatic: String(localized: "Auto")
        case .minimal: String(localized: "Minimal")
        case .low: String(localized: "Low")
        case .medium: String(localized: "Medium")
        case .high: String(localized: "High")
        }
    }

    func label(defaultLevel: GeminiThinkingLevel) -> String {
        self == defaultLevel ? String(localized: "\(title) (Default)") : title
    }

    /// Human-readable description shown alongside answers (e.g. in Ask Your Notes).
    var reasoningDescription: String {
        switch self {
        case .automatic: String(localized: "default thinking")
        case .minimal: String(localized: "minimal thinking")
        case .low: String(localized: "low thinking")
        case .medium: String(localized: "medium thinking")
        case .high: String(localized: "high thinking")
        }
    }
}

/// Each request/response AI role in the app, independent from Live Assistant voice.
enum AIUse: String, CaseIterable, Identifiable, Sendable {
    case thinkHarder
    case wolfram
    case notes
    case math

    var id: String { rawValue }

    var title: String {
        switch self {
        case .thinkHarder: String(localized: "Think Harder")
        case .wolfram: String(localized: "Wolfram Tasks")
        case .notes: String(localized: "Ask Your Notes")
        case .math: String(localized: "Read Maths")
        }
    }

    var explanation: String {
        switch self {
        case .thinkHarder:
            String(localized: "Used only when Think Harder is turned on: the live assistant hands hard problems, proofs and long derivations to this model to work through.")
        case .wolfram:
            String(localized: "Translates handwritten maths and questions into Wolfram Language for Compute, Check Maths, plots and assumption extraction.")
        case .notes:
            String(localized: "Reads relevant pages from your notebooks and answers questions in Ask Your Notes and Ask This Notebook.")
        case .math:
            String(localized: "Reads selected handwritten ink from pictures into typeset LaTeX (used for Maths as TeX, Plot, Check Maths and Compute).")
        }
    }

    var requiresPictures: Bool { self != .notes }

    var chatGPTUse: ChatGPTPin.Use {
        switch self {
        case .thinkHarder: .thinkHarder
        case .wolfram: .wolfram
        case .notes: .notes
        case .math: .math
        }
    }

    var providerKey: String {
        switch self {
        case .notes: AISettings.chatProviderKey
        case .math: AISettings.mathProviderKey
        case .thinkHarder: "ai.use.thinkHarder.provider"
        case .wolfram: "ai.use.wolfram.provider"
        }
    }

    func modelKey(for provider: AIProvider) -> String {
        if provider == .chatGPT { return chatGPTUse.modelKey }
        return "ai.use.\(rawValue).model.\(provider.rawValue)"
    }

    func defaultModel(for provider: AIProvider) -> String {
        switch provider {
        case .gemini: self == .thinkHarder ? "gemini-4-hydrogen" : "gemini-flash-latest"
        case .openAI: "gpt-5"
        case .anthropic: "claude-sonnet-5-5"
        case .chatGPT: chatGPTUse.standard.model
        case .custom, .onDevice: ""
        }
    }
}

/// One selectable model offered by a provider.
struct AIModelOption: Sendable, Hashable, Identifiable {
    var id: String
    var name: String
    var efforts: [String] = []
}

/// Cache key grouping fetched model lists by provider endpoint and capability.
enum AIModelBucket: Hashable, Sendable {
    case geminiStandard
    case geminiLive
    case chatGPT
    case openAIStandard
    case openAILive
    case anthropic
    case custom
    case customLive
}

/// Fetches, parses, and caches available models for each configured AI provider.
@MainActor
@Observable
final class AIModelCatalog {
    static let shared = AIModelCatalog()

    /// Incremented whenever credentials or server endpoints change so settings UIs refresh immediately.
    private(set) var revision = 0
    private(set) var models: [AIModelBucket: [AIModelOption]] = [:]
    private(set) var loading: Set<AIModelBucket> = []
    private(set) var errors: [AIModelBucket: String] = [:]

    @ObservationIgnored private var fetchedAt: [AIModelBucket: Date] = [:]
    @ObservationIgnored private var inFlight: Set<AIModelBucket> = []
    private static let cacheTTL: TimeInterval = 300

    func options(for bucket: AIModelBucket) -> [AIModelOption] {
        if let cached = models[bucket], !cached.isEmpty {
            return cached
        }
        return Self.fallbackOptions(for: bucket)
    }

    func hasFetched(_ bucket: AIModelBucket) -> Bool {
        !(models[bucket]?.isEmpty ?? true)
    }

    func isLoading(for buckets: [AIModelBucket]) -> Bool {
        buckets.contains { loading.contains($0) }
    }

    func error(for bucket: AIModelBucket) -> String? {
        errors[bucket]
    }

    func credentialsChanged(for provider: AIProvider? = nil, liveCustom: Bool = false) {
        revision &+= 1
        let affected = Self.buckets(for: provider, liveCustom: liveCustom)
        for bucket in affected {
            models.removeValue(forKey: bucket)
            errors.removeValue(forKey: bucket)
            fetchedAt.removeValue(forKey: bucket)
        }
        Task {
            await loadBuckets(affected, force: true)
        }
    }

    func loadAllConfigured(force: Bool = false) async {
        let all: [AIModelBucket] = [
            .geminiStandard, .geminiLive, .chatGPT, .openAIStandard, .openAILive, .anthropic, .custom, .customLive,
        ]
        await loadBuckets(all, force: force)
    }

    private static func buckets(for provider: AIProvider?, liveCustom: Bool) -> [AIModelBucket] {
        if liveCustom { return [.customLive] }
        guard let provider else {
            return [.geminiStandard, .geminiLive, .chatGPT, .openAIStandard, .openAILive, .anthropic, .custom, .customLive]
        }
        return switch provider {
        case .gemini: [.geminiStandard, .geminiLive]
        case .chatGPT: [.chatGPT]
        case .openAI: [.openAIStandard, .openAILive]
        case .anthropic: [.anthropic]
        case .custom: [.custom]
        case .onDevice: []
        }
    }

    private func loadBuckets(_ requested: [AIModelBucket], force: Bool) async {
        let set = Set(requested)
        async let geminiTask: Void = {
            if set.contains(.geminiStandard) || set.contains(.geminiLive) {
                await fetchGemini(force: force)
            }
        }()
        async let chatGPTTask: Void = {
            if set.contains(.chatGPT) {
                await fetchChatGPT(force: force)
            }
        }()
        async let openAITask: Void = {
            if set.contains(.openAIStandard) || set.contains(.openAILive) {
                await fetchOpenAI(force: force)
            }
        }()
        async let anthropicTask: Void = {
            if set.contains(.anthropic) {
                await fetchAnthropic(force: force)
            }
        }()
        async let customTask: Void = {
            if set.contains(.custom) {
                await fetchCustom(force: force)
            }
        }()
        async let customLiveTask: Void = {
            if set.contains(.customLive) {
                await fetchCustomLive(force: force)
            }
        }()
        _ = await (geminiTask, chatGPTTask, openAITask, anthropicTask, customTask, customLiveTask)
    }

    private func shouldSkip(_ buckets: [AIModelBucket], force: Bool) -> Bool {
        if buckets.allSatisfy({ inFlight.contains($0) }) { return true }
        guard !force else { return false }
        let now = Date.now
        return buckets.allSatisfy { bucket in
            guard let date = fetchedAt[bucket] else { return false }
            return now.timeIntervalSince(date) < Self.cacheTTL && !(models[bucket]?.isEmpty ?? true)
        }
    }

    private func fetchGemini(force: Bool) async {
        let buckets: [AIModelBucket] = [.geminiStandard, .geminiLive]
        guard let key = AIKeys.read(.gemini) else {
            for b in buckets { models.removeValue(forKey: b); errors.removeValue(forKey: b); fetchedAt.removeValue(forKey: b) }
            return
        }
        guard !shouldSkip(buckets, force: force) else { return }
        for b in buckets { inFlight.insert(b); loading.insert(b) }
        defer { for b in buckets { inFlight.remove(b); loading.remove(b) } }

        do {
            var rawModels: [JSONValue] = []
            var pageToken: String?
            repeat {
                var components = URLComponents(string: DeepThinker.base + "models")!
                components.queryItems = [URLQueryItem(name: "pageSize", value: "200")]
                    + (pageToken.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? [])
                let body = try await AIClient.get(components.url!, headers: ["x-goog-api-key": key])
                rawModels += body["models"]?.arrayValue ?? []
                pageToken = body["nextPageToken"]?.stringValue
            } while pageToken?.isEmpty == false

            let parsed = Self.parseGeminiModels(rawModels)
            models[.geminiStandard] = parsed.standard
            models[.geminiLive] = parsed.live
            for b in buckets {
                errors.removeValue(forKey: b)
                fetchedAt[b] = .now
            }
        } catch {
            for b in buckets { errors[b] = error.localizedDescription }
        }
    }

    private func fetchChatGPT(force: Bool) async {
        let bucket = AIModelBucket.chatGPT
        guard ChatGPTAuth.isOffered, ChatGPTAuth.saved != nil else {
            models.removeValue(forKey: bucket); errors.removeValue(forKey: bucket); fetchedAt.removeValue(forKey: bucket)
            return
        }
        guard !shouldSkip([bucket], force: force) else { return }
        inFlight.insert(bucket); loading.insert(bucket)
        defer { inFlight.remove(bucket); loading.remove(bucket) }

        do {
            let offered = try await ChatGPTPin.offered()
            models[bucket] = offered.map { AIModelOption(id: $0.slug, name: $0.name, efforts: $0.efforts) }
            errors.removeValue(forKey: bucket)
            fetchedAt[bucket] = .now
        } catch {
            errors[bucket] = error.localizedDescription
        }
    }

    private func fetchOpenAI(force: Bool) async {
        let buckets: [AIModelBucket] = [.openAIStandard, .openAILive]
        guard let key = AIKeys.read(.openAI) else {
            for b in buckets { models.removeValue(forKey: b); errors.removeValue(forKey: b); fetchedAt.removeValue(forKey: b) }
            return
        }
        guard !shouldSkip(buckets, force: force) else { return }
        for b in buckets { inFlight.insert(b); loading.insert(b) }
        defer { for b in buckets { inFlight.remove(b); loading.remove(b) } }

        do {
            let body = try await AIClient.get(URL(string: "https://api.openai.com/v1/models")!,
                                              headers: ["Authorization": "Bearer \(key)"])
            let parsed = Self.parseOpenAIModels(body["data"]?.arrayValue ?? [])
            models[.openAIStandard] = parsed.standard
            models[.openAILive] = parsed.live
            for b in buckets {
                errors.removeValue(forKey: b)
                fetchedAt[b] = .now
            }
        } catch {
            for b in buckets { errors[b] = error.localizedDescription }
        }
    }

    private func fetchAnthropic(force: Bool) async {
        let bucket = AIModelBucket.anthropic
        guard let key = AIKeys.read(.anthropic) else {
            models.removeValue(forKey: bucket); errors.removeValue(forKey: bucket); fetchedAt.removeValue(forKey: bucket)
            return
        }
        guard !shouldSkip([bucket], force: force) else { return }
        inFlight.insert(bucket); loading.insert(bucket)
        defer { inFlight.remove(bucket); loading.remove(bucket) }

        do {
            var rawModels: [JSONValue] = []
            var afterID: String?
            repeat {
                var components = URLComponents(string: "https://api.anthropic.com/v1/models")!
                components.queryItems = [URLQueryItem(name: "limit", value: "100")]
                    + (afterID.map { [URLQueryItem(name: "after_id", value: $0)] } ?? [])
                let body = try await AIClient.get(components.url!,
                                                  headers: ["x-api-key": key, "anthropic-version": "2023-06-01"])
                rawModels += body["data"]?.arrayValue ?? []
                let hasMore = body["has_more"]?.boolValue == true
                afterID = hasMore ? body["last_id"]?.stringValue : nil
            } while afterID?.isEmpty == false

            models[bucket] = Self.parseAnthropicModels(rawModels)
            errors.removeValue(forKey: bucket)
            fetchedAt[bucket] = .now
        } catch {
            errors[bucket] = error.localizedDescription
        }
    }

    private func fetchCustom(force: Bool) async {
        let bucket = AIModelBucket.custom
        guard let baseURL = AISettings.customBaseURL else {
            models.removeValue(forKey: bucket); errors.removeValue(forKey: bucket); fetchedAt.removeValue(forKey: bucket)
            return
        }
        guard !shouldSkip([bucket], force: force) else { return }
        inFlight.insert(bucket); loading.insert(bucket)
        defer { inFlight.remove(bucket); loading.remove(bucket) }

        var headers: [String: String] = [:]
        if let key = AIKeys.read(.custom) { headers["Authorization"] = "Bearer \(key)" }
        do {
            let body = try await AIClient.get(baseURL.appending(path: "models"), headers: headers)
            models[bucket] = Self.parseCustomModels(body)
            errors.removeValue(forKey: bucket)
            fetchedAt[bucket] = .now
        } catch {
            errors[bucket] = error.localizedDescription
        }
    }

    private func fetchCustomLive(force: Bool) async {
        let bucket = AIModelBucket.customLive
        guard let wsURL = TutorSettings.customLiveURL,
              let key = AIKeys.read(account: TutorSettings.liveKeyAccount),
              let modelsURL = Self.customRealtimeModelsURL(from: wsURL) else {
            models.removeValue(forKey: bucket); errors.removeValue(forKey: bucket); fetchedAt.removeValue(forKey: bucket)
            return
        }
        guard !shouldSkip([bucket], force: force) else { return }
        inFlight.insert(bucket); loading.insert(bucket)
        defer { inFlight.remove(bucket); loading.remove(bucket) }

        // Best-effort: many Realtime-compatible endpoints do not expose a sibling /models route.
        if let body = try? await AIClient.get(modelsURL, headers: ["Authorization": "Bearer \(key)"]) {
            models[bucket] = Self.parseCustomModels(body)
            fetchedAt[bucket] = .now
        }
    }

    // MARK: - Parsers & Fallbacks

    nonisolated static func normalizeGeminiID(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("models/") {
            return String(trimmed.dropFirst("models/".count))
        }
        return trimmed
    }

    nonisolated static func parseGeminiModels(_ models: [JSONValue]) -> (standard: [AIModelOption], live: [AIModelOption]) {
        let unwantedStandard = [
            "live", "tts", "audio", "image", "imagen", "veo", "embed", "aqa", "robotics", "computer", "lyria",
        ]

        func version(of id: String) -> Double {
            guard let rest = id.split(separator: "gemini-", maxSplits: 1).last else { return 0 }
            let numeric = rest.prefix { $0.isNumber || $0 == "." }
            return Double(numeric) ?? 0
        }

        func standardRank(_ id: String) -> (Double, Int, Int, String) {
            let lower = id.lowercased()
            let tier = (lower.contains("-pro") || lower.contains("-hydrogen") || lower.contains("-ultra")) ? 3
                : lower.contains("-flash-lite") ? 1
                : lower.contains("-flash") ? 2 : 0
            let stable = (lower.contains("preview") || lower.contains("exp")) ? 0 : 1
            return (version(of: lower), tier, stable, lower)
        }

        func liveRank(_ id: String) -> (Double, Int, String) {
            let lower = id.lowercased()
            let stable = (lower.contains("preview") || lower.contains("exp")) ? 0 : 1
            return (version(of: lower), stable, lower)
        }

        var standardRaw: [(id: String, displayName: String)] = []
        var liveRaw: [(id: String, displayName: String)] = []
        var seenStandard: Set<String> = []
        var seenLive: Set<String> = []

        for model in models {
            guard let rawName = model["name"]?.stringValue, rawName.hasPrefix("models/gemini-") else { continue }
            let id = normalizeGeminiID(rawName)
            let methods = Set((model["supportedGenerationMethods"]?.arrayValue ?? []).compactMap(\.stringValue))
            let rawDisplay = model["displayName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (rawDisplay?.isEmpty == false) ? rawDisplay! : id

            if methods.contains("bidiGenerateContent") {
                if seenLive.insert(id).inserted {
                    liveRaw.append((id, displayName))
                }
            }
            if methods.contains("generateContent") {
                let lower = id.lowercased()
                guard !unwantedStandard.contains(where: { lower.contains($0) }) else { continue }
                if seenStandard.insert(id).inserted {
                    standardRaw.append((id, displayName))
                }
            }
        }

        let sortedStandard = standardRaw.sorted { lhs, rhs in
            let l = standardRank(lhs.id), r = standardRank(rhs.id)
            if l.0 != r.0 { return l.0 > r.0 }
            if l.1 != r.1 { return l.1 > r.1 }
            if l.2 != r.2 { return l.2 > r.2 }
            return l.3 < r.3
        }
        let sortedLive = liveRaw.sorted { lhs, rhs in
            let l = liveRank(lhs.id), r = liveRank(rhs.id)
            if l.0 != r.0 { return l.0 > r.0 }
            if l.1 != r.1 { return l.1 > r.1 }
            return l.2 < r.2
        }

        return (disambiguated(sortedStandard), disambiguated(sortedLive))
    }

    nonisolated static func parseOpenAIModels(_ models: [JSONValue]) -> (standard: [AIModelOption], live: [AIModelOption]) {
        let excludedStandard = [
            "realtime", "audio", "transcribe", "tts", "whisper", "image", "dall-e",
            "embedding", "moderation", "instruct", "search", "sora", "diarize", "codex", "computer-use",
        ]

        func isDatedSnapshot(_ id: String) -> Bool {
            id.range(of: #"-\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
        }

        var standardEntries: [(id: String, created: Double)] = []
        var liveEntries: [(id: String, created: Double)] = []
        var seenStandard: Set<String> = []
        var seenLive: Set<String> = []

        for model in models {
            guard let id = model["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { continue }
            let lower = id.lowercased()
            let created = model["created"]?.doubleValue ?? 0

            if lower.contains("realtime") && !lower.contains("transcribe") && !lower.contains("tts") {
                if seenLive.insert(id).inserted {
                    liveEntries.append((id, created))
                }
            } else {
                let isChatFamily = lower.hasPrefix("gpt-")
                    || lower.hasPrefix("chatgpt-")
                    || (lower.first == "o" && lower.dropFirst().first?.isNumber == true)
                guard isChatFamily, !excludedStandard.contains(where: { lower.contains($0) }) else { continue }
                if seenStandard.insert(id).inserted {
                    standardEntries.append((id, created))
                }
            }
        }

        func sortEntries(_ entries: [(id: String, created: Double)]) -> [AIModelOption] {
            entries.sorted { lhs, rhs in
                let lAlias = !isDatedSnapshot(lhs.id), rAlias = !isDatedSnapshot(rhs.id)
                if lAlias != rAlias { return lAlias }
                if lhs.created != rhs.created { return lhs.created > rhs.created }
                return lhs.id < rhs.id
            }
            .map { AIModelOption(id: $0.id, name: $0.id) }
        }

        return (sortEntries(standardEntries), sortEntries(liveEntries))
    }

    nonisolated static func parseAnthropicModels(_ models: [JSONValue]) -> [AIModelOption] {
        var raw: [(id: String, displayName: String)] = []
        var seen: Set<String> = []
        for model in models {
            guard let id = model["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { continue }
            guard seen.insert(id).inserted else { continue }
            let display = model["display_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            raw.append((id, (display?.isEmpty == false) ? display! : id))
        }
        return disambiguated(raw)
    }

    nonisolated static func parseChatGPTModels(_ models: [JSONValue]) -> [AIModelOption] {
        ChatGPTPin.offered(in: models).map { AIModelOption(id: $0.slug, name: $0.name, efforts: $0.efforts) }
    }

    nonisolated static func parseCustomModels(_ body: JSONValue) -> [AIModelOption] {
        let items = body["data"]?.arrayValue ?? body["models"]?.arrayValue ?? []
        var raw: [(id: String, displayName: String)] = []
        var seen: Set<String> = []
        for item in items {
            guard let id = (item["id"]?.stringValue ?? item["name"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { continue }
            guard seen.insert(id).inserted else { continue }
            let display = (item["display_name"]?.stringValue ?? item["displayName"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            raw.append((id, (display?.isEmpty == false) ? display! : id))
        }
        return disambiguated(raw)
    }

    nonisolated static func customRealtimeModelsURL(from wsURL: URL) -> URL? {
        guard var parts = URLComponents(url: wsURL, resolvingAgainstBaseURL: false) else { return nil }
        switch parts.scheme?.lowercased() {
        case "wss": parts.scheme = "https"
        case "ws": parts.scheme = "http"
        case "https", "http": break
        default: return nil
        }
        var path = parts.path
        if path.hasSuffix("/realtime") {
            path = String(path.dropLast("/realtime".count)) + "/models"
        } else if path.hasSuffix("/") {
            path += "models"
        } else if path.isEmpty {
            path = "/v1/models"
        } else {
            path += "/models"
        }
        parts.path = path
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    nonisolated static func fallbackOptions(for bucket: AIModelBucket) -> [AIModelOption] {
        switch bucket {
        case .geminiLive:
            return [
                AIModelOption(id: "gemini-4-live", name: "Gemini 4 Live"),
                AIModelOption(id: "gemini-2.5-flash-native-audio-preview-12-2025", name: "Gemini 2.5 Flash Live"),
            ]
        case .geminiStandard:
            return [
                AIModelOption(id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen"),
                AIModelOption(id: "gemini-pro-latest", name: "Gemini Pro Latest"),
                AIModelOption(id: "gemini-flash-latest", name: "Gemini Flash Latest"),
                AIModelOption(id: "gemini-2.5-pro", name: "Gemini 2.5 Pro"),
                AIModelOption(id: "gemini-2.5-flash", name: "Gemini 2.5 Flash"),
            ]
        case .openAILive:
            return [
                AIModelOption(id: "gpt-realtime", name: "gpt-realtime"),
                AIModelOption(id: "gpt-realtime-mini", name: "gpt-realtime-mini"),
            ]
        case .openAIStandard:
            return [
                AIModelOption(id: "gpt-5", name: "gpt-5"),
                AIModelOption(id: "gpt-5-mini", name: "gpt-5-mini"),
                AIModelOption(id: "o4-mini", name: "o4-mini"),
                AIModelOption(id: "gpt-4.1", name: "gpt-4.1"),
                AIModelOption(id: "gpt-4o", name: "gpt-4o"),
            ]
        case .anthropic:
            return [
                AIModelOption(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5"),
                AIModelOption(id: "claude-opus-4-6", name: "Claude Opus 4.6"),
                AIModelOption(id: "claude-sonnet-4-6", name: "Claude Sonnet 4.6"),
                AIModelOption(id: "claude-haiku-4-5", name: "Claude Haiku 4.5"),
            ]
        case .chatGPT, .custom, .customLive:
            return []
        }
    }

    nonisolated private static func disambiguated(_ raw: [(id: String, displayName: String)]) -> [AIModelOption] {
        let counts = Dictionary(raw.map { ($0.displayName, 1) }, uniquingKeysWith: +)
        return raw.map { entry in
            let needsID = (counts[entry.displayName] ?? 0) > 1 && entry.displayName != entry.id
            let label = needsID ? "\(entry.displayName) (\(entry.id))" : entry.displayName
            return AIModelOption(id: entry.id, name: label)
        }
    }
}
