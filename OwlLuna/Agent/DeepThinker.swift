import Foundation

/// Think Harder. Gemini's live model stops calling its tools once it is set to think, so the live connection stays quick
/// and hands a hard question to a stronger Gemini model that thinks at length; what comes back is what the live model
/// writes on the page or shows in the panel.
struct DeepThinker: Sendable {
    let apiKey: String

    static let base = "https://generativelanguage.googleapis.com/v1beta/"
    /// The model chosen last time, and when, so the list of models is read about once a day.
    static let chosenKey = "tutor.thinker.model"
    static let chosenAtKey = "tutor.thinker.chosenAt"
    /// Tried first: the model the user picked for thinking. If the key can't use it, the strongest in the key's list is.
    static let preferredModel = "models/gemini-4-hydrogen"
    /// Used when the list of models can't be read.
    static let fallbackModel = "models/gemini-pro-latest"

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// What the thinking model is told about its job.
    static let brief = """
    You answer questions for a live voice assistant that works beside a physicist's handwritten notes on an iPad. Think the \
    question through carefully and answer it completely and correctly: give the derivation, proof or calculation with its \
    steps, and the result last. Your answer goes onto the user's page or into a panel exactly as you write it, so lay it \
    out to read like good notes: a short title on its own line, short paragraphs separated by a blank line, each key \
    equation displayed on its own line as $$…$$, inline maths as $…$, steps numbered "1.", "2.". Plain text only, no Markdown: \
    no #, no **, no tables. Be concise: no preamble, no restating the question, no offers of further help. Pictures of the user's handwritten pages \
    may come with the question, each with a grey strip across the top naming its page; the question says which they are.
    """

    // MARK: Choosing the model

    /// The strongest model for thinking among those the key may use: the newest Gemini version, Pro before Flash, a
    /// stable release before a preview, and nothing made for live audio, speech, pictures or embeddings.
    static func choose(from models: [JSONValue]) -> String? { ranked(models).first }

    /// The usable models, strongest first.
    static func ranked(_ models: [JSONValue]) -> [String] {
        let unwanted = ["live", "tts", "audio", "image", "embed", "aqa", "lite", "robotics", "computer", "nano", "learnlm", "gemma"]
        func version(_ name: String) -> Double {
            let rest = name.split(separator: "gemini-").last.map(String.init) ?? ""
            return Double(rest.prefix { $0.isNumber || $0 == "." }) ?? 0
        }
        let usable = models.compactMap { model -> String? in
            guard let name = model["name"]?.stringValue, name.hasPrefix("models/gemini-"),
                  model["supportedGenerationMethods"]?.arrayValue?.contains(.string("generateContent")) == true,
                  !unwanted.contains(where: { name.contains($0) }) else { return nil }
            return name
        }
        func rank(_ name: String) -> (Double, Int, Int, Int) {
            let tier = name.contains("-pro") ? 2 : name.contains("-flash") ? 1 : 0
            let stable = name.contains("preview") || name.contains("exp") ? 0 : 1
            // "gemini-pro-latest" names no version but follows the newest Pro.
            let latest = name.hasSuffix("-latest") ? 1 : 0
            return (version(name), tier, stable, latest)
        }
        return usable.sorted { rank($0) > rank($1) }
    }

    /// The model an error says to use instead, as in "…no longer available to new users. Please update your code to
    /// use models/gemini-4-carbon…".
    static func suggested(in message: String) -> String? {
        guard let use = message.range(of: "use "),
              let range = message.range(of: #"models/[A-Za-z0-9._-]*[A-Za-z0-9]"#, options: .regularExpression,
                                        range: use.upperBound..<message.endIndex) else { return nil }
        return String(message[range])
    }

    /// Whether an error means this model can't be used, so another should be tried.
    static func isGone(_ message: String) -> Bool {
        ["no longer available", "not found", "is not supported", "deprecated", "has been shut down", "not available",
         "permission", "does not have access"]
            .contains { message.localizedCaseInsensitiveContains($0) }
    }

    /// The models to try: the one that last worked, if that was under a day ago; else the preferred model, then the key's
    /// list, strongest first.
    func candidates() async -> [String] {
        let defaults = UserDefaults.standard
        if let chosen = defaults.string(forKey: Self.chosenKey),
           let at = defaults.object(forKey: Self.chosenAtKey) as? Date, Date.now.timeIntervalSince(at) < 86_400 {
            return [chosen]
        }
        var models: [JSONValue] = []
        var page: String?
        repeat {
            var components = URLComponents(string: Self.base + "models")!
            components.queryItems = [URLQueryItem(name: "pageSize", value: "200")] + (page.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? [])
            guard let url = components.url, let body = try? await get(url) else { break }
            models += body["models"]?.arrayValue ?? []
            page = body["nextPageToken"]?.stringValue
        } while page?.isEmpty == false
        let ranked = Self.ranked(models)
        return [Self.preferredModel] + (ranked.isEmpty ? [Self.fallbackModel] : ranked)
    }

    private func remember(_ model: String?) {
        UserDefaults.standard.set(model, forKey: Self.chosenKey)
        UserDefaults.standard.set(model == nil ? nil : Date.now, forKey: Self.chosenAtKey)
    }

    // MARK: Asking

    /// The request for one question: the brief, the question with what the live model knows of the conversation, the
    /// pictures of the notes (`seen` says which they are), and as much thinking as the model allows.
    static func request(question: String, context: String, pictures: [Data], seen: String = "", thinks: Bool = true) -> JSONValue {
        var parts: [JSONValue] = pictures.map {
            .object(["inlineData": .object(["mimeType": .string("image/jpeg"), "data": .string($0.base64EncodedString())])])
        }
        var asked = question
        if !context.isEmpty { asked += "\n\nWhat the conversation so far makes relevant:\n\(context)" }
        if !pictures.isEmpty, !seen.isEmpty { asked += "\n\n\(seen)" }
        parts.append(.object(["text": .string(asked)]))
        var generation: [String: JSONValue] = [:]
        if thinks { generation["thinkingConfig"] = .object(["thinkingLevel": .string("HIGH")]) }
        return .object([
            "systemInstruction": .object(["parts": .array([.object(["text": .string(brief)])])]),
            "contents": .array([.object(["role": .string("user"), "parts": .array(parts)])]),
            "generationConfig": .object(generation),
        ])
    }

    /// The answer's text, leaving out any thought summaries.
    static func text(of response: JSONValue) -> String? {
        let parts = response["candidates"]?.arrayValue?.first?["content"]?["parts"]?.arrayValue ?? []
        let text = parts.compactMap { part -> String? in
            guard part["thought"]?.boolValue != true else { return nil }
            return part["text"]?.stringValue
        }.joined()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Asks the strongest model that answers. A model Google has retired is passed over for the one its error names,
    /// or the next in the list; the one that answers is remembered for a day.
    func answer(question: String, context: String, pictures: [Data], seen: String) async throws -> (text: String, model: String) {
        var queue = await candidates(), tried: Set<String> = [], cached = queue.count == 1
        var lastFailure: Error = Failure(message: "No Gemini model to think with.")
        while let model = queue.first, tried.count < 5 {
            queue.removeFirst()
            guard tried.insert(model).inserted else { continue }
            do {
                let answer = try await ask(model, question: question, context: context, pictures: pictures, seen: seen)
                remember(model)
                return answer
            } catch let failure as Failure where Self.isGone(failure.message) {
                await TutorLog.write("\(model) can't be used: \(failure.message.prefix(160))")
                lastFailure = failure
                remember(nil)
                if let next = Self.suggested(in: failure.message) { queue.insert(next, at: 0) }
                if cached {
                    // The remembered model went away: read the list again.
                    cached = false
                    queue += await candidates()
                }
            }
        }
        throw lastFailure
    }

    /// Asks one model. A model that won't take the thinking setting is asked again without it.
    private func ask(_ model: String, question: String, context: String, pictures: [Data], seen: String) async throws -> (text: String, model: String) {
        guard let url = URL(string: Self.base + model + ":generateContent") else { throw Failure(message: "Bad model name \(model)") }
        do {
            let reply = try await post(url, Self.request(question: question, context: context, pictures: pictures, seen: seen))
            guard let text = Self.text(of: reply) else { throw Failure(message: "\(model) gave no answer.") }
            return (text, model)
        } catch let failure as Failure where failure.message.localizedCaseInsensitiveContains("thinking") {
            let reply = try await post(url, Self.request(question: question, context: context, pictures: pictures, seen: seen, thinks: false))
            guard let text = Self.text(of: reply) else { throw Failure(message: "\(model) gave no answer.") }
            return (text, model)
        }
    }

    // MARK: On a ChatGPT plan

    /// The model Codex offers first on the user's plan: the list is ordered by priority, and only listed models count.
    static func chooseChatGPT(from models: [JSONValue]) -> String? {
        models.enumerated()
            .filter { ($0.element["visibility"]?.stringValue).map { $0.lowercased() == "list" } ?? true }
            .compactMap { item -> (slug: String, priority: Double, order: Int)? in
                guard let slug = item.element["slug"]?.stringValue, !slug.isEmpty else { return nil }
                return (slug, item.element["priority"]?.doubleValue ?? .infinity, item.offset)
            }
            .min { ($0.priority, $0.order) < ($1.priority, $1.order) }?.slug
    }

    /// The request for one question on a ChatGPT plan, in the Responses form Codex uses, at high reasoning.
    static func chatGPTRequest(model: String, question: String, context: String, pictures: [Data], seen: String) -> JSONValue {
        var asked = question
        if !context.isEmpty { asked += "\n\nWhat the conversation so far makes relevant:\n\(context)" }
        if !pictures.isEmpty, !seen.isEmpty { asked += "\n\n\(seen)" }
        let content: [JSONValue] = pictures.map {
            .object(["type": .string("input_image"), "image_url": .string("data:image/jpeg;base64,\($0.base64EncodedString())")])
        } + [.object(["type": .string("input_text"), "text": .string(asked)])]
        return .object([
            "model": .string(model),
            "instructions": .string(brief),
            "input": .array([.object(["role": .string("user"), "content": .array(content)])]),
            "reasoning": .object(["effort": .string("high")]),
            "store": .bool(false),
            "stream": .bool(true),
        ])
    }

    /// The answer's text from Codex's event stream.
    static func chatGPTText(ofStream stream: String) -> String? {
        var deltas = "", done: [String] = []
        for line in stream.split(whereSeparator: \.isNewline) where line.hasPrefix("data: ") {
            guard let data = line.dropFirst(6).data(using: .utf8), let event = try? JSONDecoder().decode(JSONValue.self, from: data) else { continue }
            switch event["type"]?.stringValue {
            case "response.output_text.delta": deltas += event["delta"]?.stringValue ?? ""
            case "response.output_text.done": if let text = event["text"]?.stringValue { done.append(text) }
            default: break
            }
        }
        let text = (deltas.isEmpty ? done.joined(separator: "\n") : deltas).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// The model that answered and the reasoning effort it was given, as Codex's event stream reports them when the
    /// response is created and completed.
    static func chatGPTModel(ofStream stream: String) -> (model: String?, effort: String?) {
        var model: String?, effort: String?
        for line in stream.split(whereSeparator: \.isNewline) where line.hasPrefix("data: ") {
            guard let data = line.dropFirst(6).data(using: .utf8), let event = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let response = event["response"] else { continue }
            if let named = response["model"]?.stringValue, !named.isEmpty { model = named }
            if let level = response["reasoning"]?["effort"]?.stringValue, !level.isEmpty { effort = level }
        }
        return (model, effort)
    }

    /// Asks the model Codex offers first on the user's ChatGPT plan.
    static func answerWithChatGPT(question: String, context: String, pictures: [Data], seen: String) async throws -> (text: String, model: String) {
        let tokens = try await ChatGPTAuth.current()
        func authorized(_ request: inout URLRequest) {
            request.setValue("Bearer \(tokens.access)", forHTTPHeaderField: "Authorization")
            if let account = tokens.accountID, !account.isEmpty { request.setValue(account, forHTTPHeaderField: "ChatGPT-Account-Id") }
        }
        var components = URLComponents(string: ChatGPTAuth.modelsEndpoint)!
        components.queryItems = [URLQueryItem(name: "client_version", value: ChatGPTAuth.clientVersion)]
        var list = URLRequest(url: components.url!, timeoutInterval: 20)
        authorized(&list)
        let (listData, _) = try await URLSession.shared.data(for: list)
        let models = (try? JSONDecoder().decode(JSONValue.self, from: listData))?["models"]?.arrayValue ?? []
        guard let model = chooseChatGPT(from: models) else { throw Failure(message: "ChatGPT offered no model for this plan.") }

        var request = URLRequest(url: URL(string: ChatGPTAuth.responsesEndpoint)!, timeoutInterval: 240)
        request.httpMethod = "POST"
        authorized(&request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(chatGPTRequest(model: model, question: question, context: context, pictures: pictures, seen: seen))
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let body = (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
            let message = body["detail"]?.stringValue ?? body["error"]?["message"]?.stringValue ?? "HTTP \(status)"
            throw Failure(message: status == 429 ? "The ChatGPT plan's limit is reached: \(message)" : message)
        }
        guard let text = chatGPTText(ofStream: String(decoding: data, as: UTF8.self)) else { throw Failure(message: "\(model) gave no answer.") }
        return (text, model)
    }

    /// Asks the model chosen for chatting in Settings › AI Models.
    static func answerWithChatModel(question: String, context: String, pictures: [Data], seen: String) async throws -> (text: String, model: String) {
        let client = AIClient(AISettings.chatProvider)
        var asked = question
        if !context.isEmpty { asked += "\n\nWhat the conversation so far makes relevant:\n\(context)" }
        if !pictures.isEmpty, !seen.isEmpty, client.provider.seesPictures { asked += "\n\n\(seen)" }
        let shown = client.provider.seesPictures ? pictures : []
        let text = try await client.reply(system: brief, messages: [AIMessage(role: .user, text: asked, pictures: shown)], maxTokens: 16_000)
        return (text, client.label)
    }

    private func get(_ url: URL) async throws -> JSONValue {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        return try await send(request)
    }

    private func post(_ url: URL, _ body: JSONValue) async throws -> JSONValue {
        // Thinking hard on a long derivation can take a couple of minutes.
        var request = URLRequest(url: url, timeoutInterval: 240)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> JSONValue {
        let (data, response) = try await URLSession.shared.data(for: request)
        let body = (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw Failure(message: body["error"]?["message"]?.stringValue ?? "HTTP \(status)")
        }
        return body
    }
}
