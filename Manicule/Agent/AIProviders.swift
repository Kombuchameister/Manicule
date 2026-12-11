import Foundation
import Security
#if canImport(FoundationModels)
import FoundationModels
#endif

/// The language models the app can ask, beside the live voice assistant: for chatting across notes, reading handwritten
/// maths as TeX, and anything else that sends text and pictures and gets text back.
enum AIProvider: String, CaseIterable, Identifiable, Sendable {
    /// Google's Gemini, on the same API key as the live assistant.
    case gemini
    /// A model from Codex's list on the user's ChatGPT Plus or Pro plan, after signing in: the one `ChatGPTPin` names.
    case chatGPT
    /// OpenAI's API, on an API key.
    case openAI
    /// Anthropic's Claude, on an API key.
    case anthropic
    /// Any server that speaks OpenAI's Chat Completions: OpenRouter, Ollama, LM Studio, Groq, Mistral, xAI and the like.
    case custom
    /// Apple's model on the iPad. Text only, and nothing leaves the device.
    case onDevice

    var id: String { rawValue }

    /// The providers this build offers: the ChatGPT plan only where it is built in.
    static var offered: [AIProvider] { allCases.filter { $0 != .chatGPT || ChatGPTAuth.isOffered } }

    var title: String {
        switch self {
        case .gemini: String(localized: "Gemini")
        case .chatGPT: String(localized: "ChatGPT Plan")
        case .openAI: String(localized: "OpenAI API")
        case .anthropic: String(localized: "Claude (Anthropic)")
        case .custom: String(localized: "Other (OpenAI-Compatible)")
        case .onDevice: String(localized: "On This iPad")
        }
    }

    /// Whether the model can be shown pictures, as reading handwritten maths needs.
    var seesPictures: Bool { self != .onDevice }

    /// Whether it is reached with an API key kept in the keychain.
    var usesKey: Bool {
        switch self {
        case .gemini, .openAI, .anthropic, .custom: true
        case .chatGPT, .onDevice: false
        }
    }

    /// The model used when none is set. Empty for providers that pick their own.
    var defaultModel: String {
        switch self {
        case .gemini: "gemini-flash-latest"
        case .openAI: "gpt-5"
        case .anthropic: "claude-sonnet-5-5"
        case .chatGPT: ChatGPTPin.notes.model
        case .custom, .onDevice: ""
        }
    }

    /// Whether it is ready to be asked, as far as can be told without asking it.
    var isConfigured: Bool {
        switch self {
        case .gemini, .openAI, .anthropic: AIKeys.read(self) != nil
        case .custom: AISettings.customBaseURL != nil
        case .chatGPT: ChatGPTAuth.isOffered && ChatGPTAuth.saved != nil
        case .onDevice: StudyGuide.status == .ready
        }
    }
}

/// API keys, in this device's keychain. Gemini's is the one the live assistant has always used.
enum AIKeys {
    private static let service = "com.manicule.tutor"

    private static func account(_ provider: AIProvider) -> String? {
        switch provider {
        case .gemini: "gemini-api-key"
        case .openAI: "openai-api-key"
        case .anthropic: "anthropic-api-key"
        case .custom: "custom-api-key"
        case .chatGPT, .onDevice: nil
        }
    }

    /// Keys for the live voice providers that aren't also chat providers live beside them.
    static func read(account: String) -> String? {
        var request: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                      kSecAttrAccount as String: account]
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    @discardableResult
    static func save(_ key: String, account: String) -> Bool {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        SecItemDelete(query as CFDictionary)
        guard !trimmed.isEmpty else { return true }
        var item = query
        item[kSecValueData as String] = Data(trimmed.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func read(_ provider: AIProvider) -> String? {
        account(provider).flatMap { read(account: $0) }
    }

    @discardableResult
    static func save(_ key: String, for provider: AIProvider) -> Bool {
        guard let account = account(provider) else { return false }
        return save(key, account: account)
    }
}

/// Which provider and model each job uses, as set in Settings › AI Models.
enum AISettings {
    static let chatProviderKey = "ai.chat.provider"
    static let mathProviderKey = "ai.math.provider"
    static let customBaseURLKey = "ai.custom.baseURL"
    static func modelKey(_ provider: AIProvider) -> String { "ai.model.\(provider.rawValue)" }

    /// Eligible providers for `use` (whether configured or not).
    static func eligibleProviders(for use: AIUse) -> [AIProvider] {
        AIProvider.offered.filter { use.requiresPictures ? $0.seesPictures : true }
    }

    /// Providers configured in Settings › AI Providers that support `use`.
    static func configuredProviders(for use: AIUse) -> [AIProvider] {
        eligibleProviders(for: use).filter(\.isConfigured)
    }

    /// The provider chosen for `use`, migrating legacy settings or picking the first configured provider when unset.
    static func provider(for use: AIUse) -> AIProvider {
        let eligible = eligibleProviders(for: use)
        if let raw = UserDefaults.standard.string(forKey: use.providerKey),
           let stored = AIProvider(rawValue: raw),
           eligible.contains(stored) {
            return stored
        }
        if use == .math {
            return defaultMathProvider
        }
        if use == .thinkHarder, let legacy = UserDefaults.standard.string(forKey: "tutor.thinker") {
            switch legacy {
            case "gemini": return .gemini
            case "chatGPT": return ChatGPTAuth.isOffered ? .chatGPT : .gemini
            case "chatModel":
                let chat = provider(for: .notes)
                if chat.seesPictures { return chat }
            default: break
            }
        }
        if use == .wolfram, let legacy = UserDefaults.standard.string(forKey: "tutor.wolfram.model") {
            switch legacy {
            case "geminiFlash", "geminiPro": return .gemini
            case "chatGPT": return ChatGPTAuth.isOffered ? .chatGPT : .gemini
            case "chatModel":
                let chat = provider(for: .notes)
                if chat.seesPictures { return chat }
            default: break
            }
        }
        let configured = eligible.filter(\.isConfigured)
        if configured.contains(.gemini) { return .gemini }
        if configured.contains(.chatGPT) { return .chatGPT }
        if let first = configured.first { return first }
        return .gemini
    }

    static func setProvider(_ provider: AIProvider, for use: AIUse) {
        UserDefaults.standard.set(provider.rawValue, forKey: use.providerKey)
    }

    /// Who answers questions about the notes.
    static var chatProvider: AIProvider { provider(for: .notes) }

    /// Who reads handwritten maths when none is chosen: the ChatGPT plan where the build offers it, as it reads maths best
    /// and isn't throttled like Gemini's free tier; Gemini otherwise.
    static var defaultMathProvider: AIProvider { ChatGPTAuth.isOffered ? .chatGPT : .gemini }

    /// Who reads handwritten maths: the one chosen, and no other, so handwriting never goes to (or is charged by) a
    /// provider that wasn't picked for it. Nil until that one is set up.
    static var mathProvider: AIProvider? {
        let chosen = UserDefaults.standard.string(forKey: mathProviderKey).flatMap(AIProvider.init) ?? defaultMathProvider
        return chosen.seesPictures && chosen.isConfigured ? chosen : nil
    }

    /// The model set for `use` under `provider`, or its default.
    static func model(for use: AIUse, provider: AIProvider? = nil) -> String {
        let chosen = provider ?? Self.provider(for: use)
        if chosen == .onDevice { return "" }
        if chosen == .chatGPT { return use.chatGPTUse.pin.model }
        func clean(_ key: String) -> String? {
            let value = UserDefaults.standard.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !value.isEmpty else { return nil }
            return chosen == .gemini ? AIModelCatalog.normalizeGeminiID(value) : value
        }
        if let set = clean(use.modelKey(for: chosen)) { return set }
        if (use == .notes || use == .math), let legacy = clean(modelKey(chosen)) { return legacy }
        if use == .wolfram, chosen == .gemini {
            if UserDefaults.standard.string(forKey: "tutor.wolfram.model") == "geminiPro" {
                return "gemini-4-hydrogen"
            }
            if let legacy = clean(modelKey(.gemini)) { return legacy }
        }
        return use.defaultModel(for: chosen)
    }

    static func setModel(_ model: String, for use: AIUse, provider: AIProvider) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = provider == .gemini ? AIModelCatalog.normalizeGeminiID(trimmed) : trimmed
        if provider == .chatGPT {
            let key = use.chatGPTUse.modelKey
            UserDefaults.standard.set(normalized == use.chatGPTUse.standard.model || normalized.isEmpty ? nil : normalized, forKey: key)
            return
        }
        UserDefaults.standard.set(normalized.isEmpty ? nil : normalized, forKey: use.modelKey(for: provider))
    }

    /// The model set for a provider (for Ask Your Notes), or its default.
    static func model(for provider: AIProvider) -> String {
        model(for: .notes, provider: provider)
    }

    static func geminiThinkingKey(for use: AIUse) -> String {
        "ai.use.\(use.rawValue).gemini.thinking"
    }

    static func defaultGeminiThinkingLevel(for use: AIUse) -> GeminiThinkingLevel {
        use == .thinkHarder ? .high : .automatic
    }

    static func geminiThinkingLevel(for use: AIUse) -> GeminiThinkingLevel {
        UserDefaults.standard.string(forKey: geminiThinkingKey(for: use))
            .flatMap(GeminiThinkingLevel.init) ?? defaultGeminiThinkingLevel(for: use)
    }

    static func setGeminiThinkingLevel(_ level: GeminiThinkingLevel, for use: AIUse) {
        UserDefaults.standard.set(
            level == defaultGeminiThinkingLevel(for: use) ? nil : level.rawValue,
            forKey: geminiThinkingKey(for: use)
        )
    }

    /// The base address of an OpenAI-compatible server, such as https://openrouter.ai/api/v1 or http://192.168.1.5:11434/v1.
    static var customBaseURL: URL? {
        guard let text = UserDefaults.standard.string(forKey: customBaseURLKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, let url = URL(string: text), url.scheme == "https" || url.scheme == "http", url.host() != nil else { return nil }
        return url
    }
}

/// One message of a conversation with a model. Pictures are JPEG.
struct AIMessage: Sendable, Hashable {
    enum Role: String, Sendable { case user, assistant }
    var role: Role
    var text: String
    var pictures: [Data] = []
}

/// A model's reply, with the model that gave it, as the provider names it, and how hard it was asked to reason.
struct AIAnswer: Sendable, Hashable {
    var text: String
    /// The model that answered: the provider's own name for it where the reply gives one, such as the dated release an
    /// alias like gemini-flash-latest stood for; else the one asked for. Empty when the provider doesn't say.
    var model: String
    /// The reasoning effort or thinking level asked for, or the provider's default where none was set; nil where the
    /// model doesn't reason.
    var reasoning: String?
}

struct AIFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Asks one provider for a reply to a conversation. Every provider is reached by plain HTTPS from the device, with the
/// user's own key or sign-in; nothing goes through a server of ours.
struct AIClient: Sendable {
    let provider: AIProvider
    var model: String
    let use: AIUse
    let chatGPTPin: ChatGPTPin

    init(_ provider: AIProvider, model: String? = nil, use: AIUse = .notes) {
        self.provider = provider
        self.use = use
        self.chatGPTPin = use.chatGPTUse.pin
        self.model = model ?? AISettings.model(for: use, provider: provider)
    }

    /// A short name for the model, to show beside its answers.
    var label: String { Self.label(provider, model: model) }

    static func label(_ provider: AIProvider, model: String) -> String {
        model.isEmpty ? provider.title : "\(provider.title) · \(model.replacingOccurrences(of: "models/", with: ""))"
    }

    /// What the app sets, or leaves to the provider, for how hard the model reasons, before a reply says more.
    var reasoning: String? {
        switch provider {
        case .chatGPT: String(localized: "\(chatGPTPin.effort) reasoning")
        case .gemini: AISettings.geminiThinkingLevel(for: use).reasoningDescription
        case .openAI: Self.reasons(model) ? String(localized: "default reasoning") : nil
        case .anthropic, .custom, .onDevice: nil
        }
    }

    /// OpenAI's reasoning models: GPT-5 and the o-series. Each reasons at medium effort when none is asked for.
    static func reasons(_ model: String) -> Bool {
        let name = model.lowercased()
        return name.hasPrefix("gpt-5") || (name.first == "o" && name.dropFirst().first?.isNumber == true)
    }

    /// The model's reply. `json` asks for a JSON object where the provider can be held to it.
    func reply(system: String, messages: [AIMessage], json: Bool = false, maxTokens: Int = 4096) async throws -> String {
        try await answer(system: system, messages: messages, json: json, maxTokens: maxTokens).text
    }

    /// The model's reply, with the model that gave it and the reasoning it was asked for.
    func answer(system: String, messages: [AIMessage], json: Bool = false, maxTokens: Int = 4096) async throws -> AIAnswer {
        #if DEBUG
        if let scripted = LaunchOptions.value("-scriptedAIReply") {
            return AIAnswer(text: scripted, model: LaunchOptions.value("-scriptedAIModel") ?? model, reasoning: reasoning)
        }
        #endif
        guard messages.last?.role == .user else { throw AIFailure(message: "Nothing to answer.") }
        let started = Date.now
        do {
            let outcome: (answer: AIAnswer?, inputTokens: Int?, outputTokens: Int?) = switch provider {
            case .gemini: try await gemini(system: system, messages: messages, json: json, maxTokens: maxTokens)
            case .chatGPT: try await chatGPT(system: system, messages: messages)
            case .openAI: try await chatCompletions(base: URL(string: "https://api.openai.com/v1")!, key: AIKeys.read(.openAI),
                                                    system: system, messages: messages, json: json, maxTokens: maxTokens)
            case .custom:
                try await chatCompletions(base: AISettings.customBaseURL, key: AIKeys.read(.custom), system: system, messages: messages, json: false, maxTokens: maxTokens)
            case .anthropic: try await anthropic(system: system, messages: messages, maxTokens: maxTokens)
            case .onDevice: (try await onDevice(system: system, messages: messages), nil, nil)
            }
            guard var reply = outcome.answer else {
                throw AIFailure(message: String(localized: "\(label) gave no answer."))
            }
            reply.text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reply.text.isEmpty else {
                throw AIFailure(message: String(localized: "\(label) gave no answer."))
            }
            AIUsageLog.log(AIUsageEntry(
                feature: use.title,
                provider: provider.title,
                model: AIModelCatalog.normalizeGeminiID(reply.model),
                durationSeconds: Date.now.timeIntervalSince(started),
                inputTokens: outcome.inputTokens,
                outputTokens: outcome.outputTokens,
                outcome: .succeeded
            ))
            return reply
        } catch {
            AIUsageLog.log(AIUsageEntry(
                feature: use.title,
                provider: provider.title,
                model: AIModelCatalog.normalizeGeminiID(model),
                durationSeconds: Date.now.timeIntervalSince(started),
                outcome: .failed,
                error: error.localizedDescription
            ))
            throw error
        }
    }

    /// An answer from `text`, named for the model the reply says answered, or the one asked for.
    private func answered(_ text: String?, by named: String? = nil, reasoning: String? = nil) -> AIAnswer? {
        text.map { AIAnswer(text: $0, model: named.flatMap { $0.isEmpty ? nil : $0 } ?? model, reasoning: reasoning ?? self.reasoning) }
    }

    // MARK: Gemini

    static func geminiRequest(system: String, messages: [AIMessage], json: Bool, maxTokens: Int, thinkingLevel: String? = nil) -> JSONValue {
        let contents: [JSONValue] = messages.map { message in
            let pictures: [JSONValue] = message.pictures.map {
                .object(["inlineData": .object(["mimeType": .string("image/jpeg"), "data": .string($0.base64EncodedString())])])
            }
            return .object(["role": .string(message.role == .user ? "user" : "model"),
                            "parts": .array(pictures + [.object(["text": .string(message.text)])])])
        }
        var generation: [String: JSONValue] = ["maxOutputTokens": .number(Double(maxTokens))]
        if json { generation["responseMimeType"] = .string("application/json") }
        if let thinkingLevel { generation["thinkingConfig"] = .object(["thinkingLevel": .string(thinkingLevel)]) }
        return .object([
            "systemInstruction": .object(["parts": .array([.object(["text": .string(system)])])]),
            "contents": .array(contents),
            "generationConfig": .object(generation),
        ])
    }

    private func gemini(system: String, messages: [AIMessage], json: Bool, maxTokens: Int) async throws -> (AIAnswer?, Int?, Int?) {
        guard let key = AIKeys.read(.gemini) else { throw AIFailure(message: String(localized: "Add a Gemini API key in Settings › AI Providers.")) }
        let name = model.hasPrefix("models/") ? model : "models/" + model
        guard let url = URL(string: DeepThinker.base + name + ":generateContent") else { throw AIFailure(message: "Bad model name \(model)") }
        let thinkingLevel = AISettings.geminiThinkingLevel(for: use).apiLevel
        let reply: JSONValue
        do {
            reply = try await Self.post(
                url,
                Self.geminiRequest(system: system, messages: messages, json: json, maxTokens: maxTokens, thinkingLevel: thinkingLevel),
                headers: ["x-goog-api-key": key]
            )
        } catch let failure as AIFailure where thinkingLevel != nil && failure.message.localizedCaseInsensitiveContains("thinking") {
            reply = try await Self.post(
                url,
                Self.geminiRequest(system: system, messages: messages, json: json, maxTokens: maxTokens, thinkingLevel: nil),
                headers: ["x-goog-api-key": key]
            )
        }
        let usage = reply["usageMetadata"]
        let inputTokens = usage?["promptTokenCount"]?.intValue
        let outputTokens = usage?["candidatesTokenCount"]?.intValue
        // An alias such as gemini-flash-latest is answered by a release the reply names.
        return (answered(DeepThinker.text(of: reply), by: reply["modelVersion"]?.stringValue), inputTokens, outputTokens)
    }

    // MARK: ChatGPT plan

    static func chatGPTRequest(_ pin: ChatGPTPin, system: String, messages: [AIMessage]) -> JSONValue {
        let input: [JSONValue] = messages.map { message in
            let kind = message.role == .user ? "input_text" : "output_text"
            let pictures: [JSONValue] = message.role == .user ? message.pictures.map {
                .object(["type": .string("input_image"), "image_url": .string("data:image/jpeg;base64,\($0.base64EncodedString())")])
            } : []
            return .object(["role": .string(message.role.rawValue),
                            "content": .array(pictures + [.object(["type": .string(kind), "text": .string(message.text)])])])
        }
        return .object([
            "model": .string(pin.model),
            "instructions": .string(system),
            "input": .array(input),
            "reasoning": .object(["effort": .string(pin.effort)]),
            "store": .bool(false),
            "stream": .bool(true),
        ])
    }

    /// Asks the model pinned for the current use, at its effort, once Codex's list shows the plan has it.
    private func chatGPT(system: String, messages: [AIMessage]) async throws -> (AIAnswer?, Int?, Int?) {
        let pin = chatGPTPin
        let headers = try await ChatGPTAuth.headers()
        try await pin.check(headers: headers)
        var request = URLRequest(url: URL(string: ChatGPTAuth.responsesEndpoint)!, timeoutInterval: 180)
        request.httpMethod = "POST"
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(Self.chatGPTRequest(pin, system: system, messages: messages))
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw AIFailure(message: pin.refusal(Self.problem(in: data, status: 0), status: status)) }
        let stream = String(decoding: data, as: UTF8.self)
        let said = DeepThinker.chatGPTModel(ofStream: stream)
        let usage = DeepThinker.chatGPTUsage(ofStream: stream)
        let answer = DeepThinker.chatGPTText(ofStream: stream).map {
            AIAnswer(text: $0, model: said.model ?? pin.model, reasoning: String(localized: "\(said.effort ?? pin.effort) reasoning"))
        }
        return (answer, usage.inputTokens, usage.outputTokens)
    }

    // MARK: OpenAI and compatible servers

    static func chatCompletionsRequest(model: String, system: String, messages: [AIMessage], json: Bool, maxTokens: Int) -> JSONValue {
        var list: [JSONValue] = [.object(["role": .string("system"), "content": .string(system)])]
        for message in messages {
            if message.pictures.isEmpty || message.role == .assistant {
                list.append(.object(["role": .string(message.role.rawValue), "content": .string(message.text)]))
            } else {
                let pictures: [JSONValue] = message.pictures.map {
                    .object(["type": .string("image_url"), "image_url": .object(["url": .string("data:image/jpeg;base64,\($0.base64EncodedString())")])])
                }
                list.append(.object(["role": .string("user"),
                                     "content": .array(pictures + [.object(["type": .string("text"), "text": .string(message.text)])])]))
            }
        }
        var body: [String: JSONValue] = ["model": .string(model), "messages": .array(list),
                                         "max_completion_tokens": .number(Double(maxTokens))]
        if json { body["response_format"] = .object(["type": .string("json_object")]) }
        return .object(body)
    }

    private func chatCompletions(base: URL?, key: String?, system: String, messages: [AIMessage], json: Bool, maxTokens: Int) async throws -> (AIAnswer?, Int?, Int?) {
        guard let base else { throw AIFailure(message: String(localized: "Set the server's address in Settings › AI Providers.")) }
        if provider == .openAI, key == nil { throw AIFailure(message: String(localized: "Add an OpenAI API key in Settings › AI Providers.")) }
        guard !model.isEmpty else { throw AIFailure(message: String(localized: "Choose a model in Settings › AI Models.")) }
        var headers: [String: String] = [:]
        if let key { headers["Authorization"] = "Bearer \(key)" }
        let url = base.appending(path: "chat/completions")
        var body = Self.chatCompletionsRequest(model: model, system: system, messages: messages, json: json, maxTokens: maxTokens)
        func answer(_ reply: JSONValue) -> (AIAnswer?, Int?, Int?) {
            let named = reply["model"]?.stringValue
            let usage = reply["usage"]
            let inputTokens = usage?["prompt_tokens"]?.intValue ?? usage?["input_tokens"]?.intValue
            let outputTokens = usage?["completion_tokens"]?.intValue ?? usage?["output_tokens"]?.intValue
            return (answered(Self.chatCompletionsText(reply), by: named,
                             reasoning: provider == .openAI && Self.reasons(named ?? model) ? String(localized: "default reasoning") : nil),
                    inputTokens, outputTokens)
        }
        do {
            return answer(try await Self.post(url, body, headers: headers))
        } catch let failure as AIFailure where failure.message.contains("max_completion_tokens") {
            // Older servers know only max_tokens.
            if case .object(var object) = body {
                object["max_completion_tokens"] = nil
                object["max_tokens"] = .number(Double(maxTokens))
                body = .object(object)
            }
            return answer(try await Self.post(url, body, headers: headers))
        }
    }

    static func chatCompletionsText(_ reply: JSONValue) -> String? {
        let message = reply["choices"]?.arrayValue?.first?["message"]
        if let text = message?["content"]?.stringValue { return text }
        // Some servers send the content as parts.
        return message?["content"]?.arrayValue?.compactMap { $0["text"]?.stringValue }.joined()
    }

    // MARK: Anthropic

    static func anthropicRequest(model: String, system: String, messages: [AIMessage], maxTokens: Int) -> JSONValue {
        let list: [JSONValue] = messages.map { message in
            let pictures: [JSONValue] = message.pictures.map {
                .object(["type": .string("image"), "source": .object(["type": .string("base64"), "media_type": .string("image/jpeg"),
                                                                       "data": .string($0.base64EncodedString())])])
            }
            return .object(["role": .string(message.role.rawValue),
                            "content": .array(pictures + [.object(["type": .string("text"), "text": .string(message.text)])])])
        }
        return .object(["model": .string(model), "max_tokens": .number(Double(maxTokens)), "system": .string(system), "messages": .array(list)])
    }

    private func anthropic(system: String, messages: [AIMessage], maxTokens: Int) async throws -> (AIAnswer?, Int?, Int?) {
        guard let key = AIKeys.read(.anthropic) else { throw AIFailure(message: String(localized: "Add an Anthropic API key in Settings › AI Providers.")) }
        let reply = try await Self.post(URL(string: "https://api.anthropic.com/v1/messages")!,
                                        Self.anthropicRequest(model: model, system: system, messages: messages, maxTokens: maxTokens),
                                        headers: ["x-api-key": key, "anthropic-version": "2023-06-01"])
        let text = reply["content"]?.arrayValue?.compactMap { $0["type"]?.stringValue == "text" ? $0["text"]?.stringValue : nil }.joined()
        let usage = reply["usage"]
        return (answered(text, by: reply["model"]?.stringValue), usage?["input_tokens"]?.intValue, usage?["output_tokens"]?.intValue)
    }

    // MARK: On the device

    private func onDevice(system: String, messages: [AIMessage]) async throws -> AIAnswer? {
        #if canImport(FoundationModels)
        guard #available(iOS 26, *), StudyGuide.status == .ready else {
            throw AIFailure(message: String(localized: "Apple Intelligence isn't ready on this iPad."))
        }
        // The model on the device starts each session afresh, so the conversation so far is given as text.
        let earlier = messages.dropLast().map { "\($0.role == .user ? "User" : "You"): \($0.text)" }.joined(separator: "\n\n")
        let session = LanguageModelSession(instructions: system)
        let prompt = earlier.isEmpty ? messages.last!.text : "The conversation so far:\n\(earlier)\n\nThe user now asks:\n\(messages.last!.text)"
        return answered(try await session.respond(to: prompt).content)
        #else
        throw AIFailure(message: String(localized: "Apple Intelligence isn't available on this iPad."))
        #endif
    }

    // MARK: HTTP

    static func post(_ url: URL, _ body: JSONValue, headers: [String: String]) async throws -> JSONValue {
        var request = URLRequest(url: url, timeoutInterval: 180)
        request.httpMethod = "POST"
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try await send(request)
    }

    static func get(_ url: URL, headers: [String: String]) async throws -> JSONValue {
        var request = URLRequest(url: url, timeoutInterval: 20)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        return try await send(request)
    }

    private static func send(_ request: URLRequest) async throws -> JSONValue {
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw AIFailure(message: problem(in: data, status: status)) }
        return (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
    }

    /// The message in an error reply, in any of the shapes the providers send.
    static func problem(in data: Data, status: Int) -> String {
        let body = (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
        let message = body["error"]?["message"]?.stringValue ?? body["error"]?.stringValue ?? body["detail"]?.stringValue
            ?? body["message"]?.stringValue
        let text = message ?? (String(data: data.prefix(300), encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)")
        return status == 429 ? String(localized: "The provider's limit is reached: \(text)") : text
    }

    /// Takes the JSON object out of a reply that may have wrapped it in a code fence or words.
    static func jsonObject(in text: String) -> JSONValue? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: Data(text[start...end].utf8))
    }
}

/// What a ChatGPT plan is asked with, for each use: a model by its slug in Codex's list, and a reasoning effort, as set in
/// Settings or else the defaults here. The model is never swapped for another: when the plan's list doesn't have it, or
/// ChatGPT turns it down, the answer fails with the model's name.
struct ChatGPTPin: Sendable, Hashable {
    let model: String
    let effort: String

    /// The uses of the plan, each with its own model and effort.
    enum Use: String, CaseIterable, Sendable {
        /// Ask Your Notes, on Home and as Ask This Notebook….
        case notes
        /// Read Maths (handwriting to TeX).
        case math
        /// Think Harder, when the live assistant hands it a problem.
        case thinkHarder
        /// Wolfram code generation, maths checks, and assumption extraction.
        case wolfram

        var standard: ChatGPTPin {
            switch self {
            case .notes, .math: ChatGPTPin(model: "gpt-6-luna", effort: "medium")
            case .thinkHarder: ChatGPTPin(model: "gpt-6.2-sol", effort: "high")
            case .wolfram: ChatGPTPin(model: "gpt-6-luna", effort: "medium")
            }
        }
        var modelKey: String { "ai.chatgpt.\(rawValue).model" }
        var effortKey: String { "ai.chatgpt.\(rawValue).effort" }

        /// The model and effort set in Settings, or the standard ones.
        var pin: ChatGPTPin {
            func set(_ key: String) -> String? {
                UserDefaults.standard.string(forKey: key).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
            }
            if self == .math {
                let fallback = Use.notes.pin
                return ChatGPTPin(model: set(modelKey) ?? fallback.model, effort: set(effortKey) ?? fallback.effort)
            }
            return ChatGPTPin(model: set(modelKey) ?? standard.model, effort: set(effortKey) ?? standard.effort)
        }
    }

    static var notes: ChatGPTPin { Use.notes.pin }
    static var math: ChatGPTPin { Use.math.pin }
    static var thinkHarder: ChatGPTPin { Use.thinkHarder.pin }
    static var wolfram: ChatGPTPin { Use.wolfram.pin }

    /// A model in the plan's list: its slug, the name to show, and the reasoning efforts it offers.
    struct Offered: Sendable, Hashable, Identifiable {
        var slug: String
        var name: String
        var efforts: [String]
        var id: String { slug }
    }

    /// The models the plan's Codex list shows, in its order; hidden ones are left out.
    static func offered(in models: [JSONValue]) -> [Offered] {
        models.filter { $0["visibility"]?.stringValue != "hide" }
            .sorted { ($0["priority"]?.doubleValue ?? .infinity) < ($1["priority"]?.doubleValue ?? .infinity) }
            .compactMap { model in
                guard let slug = model["slug"]?.stringValue, !slug.isEmpty else { return nil }
                let efforts = (model["supported_reasoning_levels"]?.arrayValue ?? []).compactMap { $0["effort"]?.stringValue ?? $0.stringValue }
                return Offered(slug: slug, name: model["display_name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? slug, efforts: efforts)
            }
    }

    /// The signed-in plan's models, read from Codex's list.
    static func offered() async throws -> [Offered] {
        offered(in: try await list(headers: ChatGPTAuth.headers())["models"]?.arrayValue ?? [])
    }

    private static func list(headers: [String: String]) async throws -> JSONValue {
        var components = URLComponents(string: ChatGPTAuth.modelsEndpoint)!
        components.queryItems = [URLQueryItem(name: "client_version", value: ChatGPTAuth.clientVersion)]
        return try await AIClient.get(components.url!, headers: headers)
    }

    /// Why the plan whose Codex list is `models` can't be asked for this model at this effort, or nil when it can.
    func problem(in models: [JSONValue]) -> String? {
        guard let listed = models.first(where: { $0["slug"]?.stringValue == model }) else {
            return String(localized: "\(model) isn't among the models your ChatGPT plan offers, so it wasn't asked.")
        }
        let efforts = (listed["supported_reasoning_levels"]?.arrayValue ?? []).compactMap { $0["effort"]?.stringValue ?? $0.stringValue }
        if !efforts.isEmpty, !efforts.contains(effort) {
            return String(localized: "\(model) doesn't offer \(effort) reasoning on your ChatGPT plan, so it wasn't asked.")
        }
        return nil
    }

    /// Reads Codex's list of models for the plan, and fails, naming the model, unless it is there at this effort.
    func check(headers: [String: String]) async throws {
        let list: JSONValue
        do {
            list = try await Self.list(headers: headers)
        } catch {
            throw AIFailure(message: String(localized: "ChatGPT's list of models couldn't be read to find \(model): \(error.localizedDescription)"))
        }
        if let problem = problem(in: list["models"]?.arrayValue ?? []) { throw AIFailure(message: problem) }
    }

    /// What to say when ChatGPT answers a request for this model with an error.
    func refusal(_ message: String, status: Int) -> String {
        status == 429 ? String(localized: "The ChatGPT plan's limit is reached for \(model): \(message)")
                      : String(localized: "ChatGPT turned down \(model) at \(effort) reasoning: \(message)")
    }
}
